#!/usr/bin/bash
# One-time transition from the compacted three-partition layout. Never writes GPT.
set -Eeuo pipefail
export LC_ALL=C
cd /
exec 9>/run/homelab-storage.lock
flock -n 9
exec 8>/run/homelab-docker-migration.lock
flock -n 8
mode=${1:?stage, cutover, or retire}
project=${2:?absolute checkout path}
[[ $project =~ ^/var/home/[^/]+/[^/]+$ && $(realpath -e "$project") == "$project" ]]
mgmt=/var/lib/homelab-mgmt
old=/var/lib/homelab-db
assets=/var/lib/homelab-vm
backup=/var/lib/homelab-topology-backup
keys=/etc/cryptsetup-keys.d
disk=/dev/disk/by-id/nvme-eui.6479a7abdac0063f
vm=k3s-node
vm_dir=/var/tmp/homelab-libvirt
router=/var/mnt/nvme/homelab
images=$project/terraform/layers/03-compute/images
adguard=$project/terraform/layers/02-dns/adguard-managed
binds=("$vm_dir" "$router" "$images" /var/lib/docker /var/lib/containerd /var/lib/homelab "$adguard")
services=(virtqemud virtstoraged)
v() { virsh -c qemu:///system "$@"; }
source_is() { [[ $(findmnt -nro SOURCE -M "$1") == "$2" ]]; }
part_is() { [[ $(pvs --noheadings -o pv_name -S "vg_name=$1" | xargs) -ef $disk-part$2 ]]; }
mark() { touch "$backup/$1"; sync -f "$backup"; printf '%s %s\n' "$(date -Is)" "$1"; }
die() { echo "$*" >&2; exit 1; }

[[ $(blockdev --getsize64 "$disk") == 1000204886016 ]]
[[ $(findmnt -nro FSTYPE -T /var/lib) == btrfs && $(findmnt -nro SOURCE -T /var/lib) == /dev/mapper/luks-* ]]
install -d -m 0700 "$backup"
[[ ! -L $backup && $(stat -c %u:%a "$backup") == 0:700 ]]

verify_layout() {
    part_is vg_mgmt 2
    part_is vg_db 1
    part_is vg_vm 3
    source_is "$mgmt" /dev/mapper/homelab_mgmt
    [[ $(cryptsetup status homelab_mgmt | awk '$1=="device:"{print $2}') -ef /dev/vg_mgmt/homelab_mgmt ]]
    local path source
    for path in "${binds[@]}"; do
        source=$(findmnt -nro SOURCE -M "$path")
        if [[ $source != /dev/mapper/homelab_mgmt\[/*\] ]]; then
            echo "Wrong backing device at $path: $source" >&2
            return 1
        fi
    done
    [[ $(v vol-path --pool homelab-dir k3s-pvc.raw) == "$vm_dir/k3s-pvc.raw" ]]
}

mount_binds() {
    local path
    for path in "${binds[@]}"; do
        if ! mountpoint -q "$path"; then mount "$path"; fi
    done
}
unmount_binds() {
    local i
    for ((i=${#binds[@]}-1;i>=0;i--)); do
        if mountpoint -q "${binds[i]}"; then umount "${binds[i]}"; fi
    done
}
start_docker() {
    systemctl start containerd.service docker.socket docker.service
    local id
    while read -r id; do
        if [[ $(docker inspect -f '{{.State.Running}}' "$id") != true ]]; then docker start "$id"; fi
    done < "$backup/docker-running"
    systemctl start trilium-backup.timer
}
start_pool() {
    if ! grep -Fxq "$1" <<< "$(v pool-list --name)"; then v pool-start "$1"; fi
    v pool-refresh "$1"
}

verify_tree() {
    local delta
    delta=$(rsync -aHAXxnci --filter='-x security.selinux' --delete --numeric-ids "$1/" "$2/")
    [[ -z $delta ]] || die "Tree differs: $1 → $2: $delta"
}
copy_tree() {
    rsync -aHAXSx --delete --numeric-ids "$1/" "$2/"
    verify_tree "$1" "$2"
}
check_original() {
    part_is vg_mgmt 1 && part_is vg_k3s 2 && part_is vg_vm 3
    source_is "$mgmt" /dev/mapper/homelab_mgmt
    source_is "$old" /dev/mapper/homelab_db
    source_is "$assets" /dev/mapper/homelab_vm
    [[ $(v list --all --name) == "$vm" && $(v domstate "$vm") == running ]]
    [[ $(v domuuid "$vm") == 420e9e9a-66ad-482b-831d-be8adb02d483 ]]
    [[ -z $(v snapshot-list "$vm" --name) && $(v domblklist "$vm" --inactive | awk '$1=="vdb"{print $2}') == k3s-pvc.raw ]]
    [[ $(v vol-path --pool homelab-db k3s-pvc.raw) == "$old/pool/k3s-pvc.raw" ]]
    [[ $(stat -c %s "$old/pool/k3s-pvc.raw") == 34359738368 && ! -e $old/node/k3s-pvc.raw ]]
    [[ $(df -B1 --output=avail "$old" | tail -1) -gt 45000000000 ]]
}

stage() {
    if [[ -f $backup/staged ]]; then return; fi
    check_original
    [[ $(df -B1 --output=avail /var/lib | tail -1) -gt 45000000000 ]]
    for leaf in router images; do
        [[ ! -L $old/$leaf ]]
        rsync -aHAXSx --delete --numeric-ids "$assets/$leaf/" "$old/$leaf/"
        verify_tree "$assets/$leaf" "$old/$leaf"
    done
    for leaf in docker containerd homelab adguard-managed; do
        [[ ! -L $old/$leaf ]]
        rc=0
        rsync -aHAXSx --delete --numeric-ids "$mgmt/$leaf/" "$old/$leaf/" || rc=$?
        [[ $rc == 0 || $rc == 24 ]]
    done
    mark staged
}

restore_original() {
    local status=$1
    trap - ERR
    set +e
    echo 'Cutover failed before starting the VM; restoring original mounts and domain.' >&2
    if [[ $(v domstate "$vm") == running ]]; then
        echo "VM is running. Do not restore the old copies. Inspect $backup." >&2
        exit "$status"
    fi
    systemctl stop trilium-backup.timer docker.socket docker.service containerd.service
    for pool in homelab-dir homelab-pool; do
        if grep -Fxq "$pool" <<< "$(v pool-list --name)"; then v pool-destroy "$pool"; fi
    done
    unmount_binds || exit "$status"
    for path in "$mgmt" "$old"; do
        if mountpoint -q "$path"; then umount "$path" || exit "$status"; fi
    done
    for map in homelab_mgmt homelab_db; do
        if [[ -b /dev/mapper/$map ]]; then cryptsetup close "$map" || exit "$status"; fi
    done
    if part_is vg_mgmt 2; then
        if lvs vg_mgmt/homelab_mgmt &>/dev/null; then lvrename vg_mgmt homelab_mgmt homelab_db || exit "$status"; fi
        vgrename vg_mgmt vg_k3s || exit "$status"
    fi
    if part_is vg_db 1; then vgrename vg_db vg_mgmt || exit "$status"; fi
    part_is vg_mgmt 1 && part_is vg_k3s 2 || exit "$status"
    cp -a "$backup/fstab" "$backup/crypttab" /etc/ || exit "$status"
    cp -a "$backup/homelab_mgmt.key" "$keys/" || exit "$status"
    cryptsetup open --allow-discards --key-file "$keys/homelab_mgmt.key" /dev/vg_mgmt/homelab_mgmt homelab_mgmt || exit "$status"
    cryptsetup open --allow-discards --key-file "$keys/homelab_db.key" /dev/vg_k3s/homelab_db homelab_db || exit "$status"
    mount "$mgmt" && mount "$old" || exit "$status"
    if [[ -f $old/node/k3s-pvc.raw && ! -e $old/pool/k3s-pvc.raw ]]; then
        mv -T "$old/node/k3s-pvc.raw" "$old/pool/k3s-pvc.raw" || exit "$status"
    fi
    for service in "${services[@]}"; do
        cp -a "$backup/$service.conf" "/etc/systemd/system/$service.service.d/homelab-storage.conf" || exit "$status"
    done
    systemctl daemon-reload
    mount_binds || exit "$status"
    for pool in homelab-dir homelab-db homelab-pool; do start_pool "$pool"; done
    start_docker
    v define "$backup/domain.xml" --validate && v autostart "$vm" && v start "$vm"
    exit "$status"
}

cutover() {
    if [[ -f $backup/switched ]]; then verify_layout; return; fi
    [[ -f $backup/staged ]]
    check_original
    [[ ! -e $backup/cutover-in-progress ]] || die "Inspect previous cutover in $backup before retrying"
    [[ ! -e /dev/vg_db && ! -e $old/models ]]
    cp -a /etc/fstab /etc/crypttab "$keys/homelab_mgmt.key" "$backup/"
    for service in "${services[@]}"; do
        cp -a "/etc/systemd/system/$service.service.d/homelab-storage.conf" "$backup/$service.conf"
    done
    v dumpxml --inactive "$vm" > "$backup/domain.xml"
    v pool-dumpxml homelab-db > "$backup/homelab-db.xml"
    for vg in vg_mgmt vg_k3s vg_vm; do vgcfgbackup -f "$backup/$vg.conf" "$vg"; done
    docker ps -q > "$backup/docker-running"
    if systemctl is-active --quiet trilium-backup.service; then die 'Trilium is backing up'; fi
    mark cutover-in-progress
    trap 'restore_original $?' ERR
    v autostart --disable "$vm"
    v shutdown "$vm"
    for i in {1..90}; do
        if [[ $(v domstate "$vm") == 'shut off' ]]; then break; fi
        sleep 2
    done
    [[ $(v domstate "$vm") == 'shut off' ]]
    # Back up the stopped VM and verify sparse images before changing paths.
    for leaf in node pool; do
        rsync -aHAXSx --filter='-x security.selinux' --numeric-ids "$old/$leaf/" "$backup/$leaf/"
        verify_tree "$old/$leaf" "$backup/$leaf"
    done
    qemu-img check "$backup/node/k3s-node.qcow2"
    sync -f "$backup"
    systemctl stop trilium-backup.timer docker.socket docker.service containerd.service
    for leaf in docker containerd homelab adguard-managed; do copy_tree "$mgmt/$leaf" "$old/$leaf"; done
    for pool in homelab-dir homelab-db homelab-pool; do v pool-destroy "$pool"; done
    unmount_binds
    umount "$mgmt"
    mv -T "$old/pool/k3s-pvc.raw" "$old/node/k3s-pvc.raw"
    umount "$old"
    cryptsetup close homelab_mgmt
    cryptsetup close homelab_db
    vgrename vg_mgmt vg_db
    vgrename vg_k3s vg_mgmt
    lvrename vg_mgmt homelab_db homelab_mgmt
    install -m 0600 "$keys/homelab_db.key" "$keys/homelab_mgmt.key"
    restorecon "$keys/homelab_mgmt.key"
    cryptsetup open --allow-discards --key-file "$keys/homelab_mgmt.key" /dev/vg_mgmt/homelab_mgmt homelab_mgmt
    uuid=$(cryptsetup luksUUID /dev/vg_mgmt/homelab_mgmt)
    awk -v uuid="$uuid" '$1=="homelab_db" {print "homelab_mgmt UUID=" uuid " /etc/cryptsetup-keys.d/homelab_mgmt.key luks,discard,nofail"; n++ ;next} $1=="homelab_mgmt" {next} {print} END {if(n!=1)exit 1}' "$backup/crypttab" > "$backup/crypttab.next"
    awk '$1=="/dev/mapper/homelab_db"{next} $2=="/var/tmp/homelab-libvirt" || $2=="/var/mnt/nvme/homelab" || $1=="/var/lib/homelab-vm/images" {
        sub(/^\/var\/lib\/homelab-(db|vm)\//,"/var/lib/homelab-mgmt/",$1); sub(/homelab-(db|vm)/,"homelab-mgmt",$4); n++
    } {print} END {if(n!=3)exit 1}' "$backup/fstab" > "$backup/fstab.next"
    install -m 0600 "$backup/crypttab.next" /etc/crypttab
    install -m 0644 "$backup/fstab.next" /etc/fstab
    restorecon /etc/fstab /etc/crypttab
    systemctl daemon-reload
    mount "$mgmt"
    source_is "$mgmt" /dev/mapper/homelab_mgmt
    [[ -d $mgmt/pool && -z $(ls -A "$mgmt/pool") ]]
    install -d -m 0700 -o "$(stat -c %u "$project")" -g "$(stat -c %g "$project")" "$mgmt/models"
    semanage fcontext -a -t container_var_lib_t "$mgmt/models(/.*)?"
    restorecon "$mgmt/models"
    semanage fcontext -a -t virt_image_t "$mgmt/node(/.*)?"
    restorecon -R "$mgmt/node"
    for service in "${services[@]}"; do
        cat > "/etc/systemd/system/$service.service.d/homelab-storage.conf" <<EOF
[Unit]
RequiresMountsFor=$mgmt $vm_dir $router
AssertPathIsMountPoint=$mgmt
AssertPathIsMountPoint=$vm_dir
AssertPathIsMountPoint=$router
EOF
    done
    systemctl daemon-reload
    mount_binds
    for pool in homelab-dir homelab-pool; do start_pool "$pool"; done
    python3 - "$backup/domain.xml" "$backup/domain.next.xml" <<'PY'
import sys
from xml.etree import ElementTree as ET

tree = ET.parse(sys.argv[1])
disk = tree.find('./devices/disk/target[@dev="vdb"]/..')
if disk is None or disk.findtext('serial') != 'homelab-pvc':
    sys.exit('Unexpected vdb serial')
source = disk.find('source')
if source is None or source.get('pool') != 'homelab-db' or source.get('volume') != 'k3s-pvc.raw':
    sys.exit('Unexpected vdb source')
source.set('pool', 'homelab-dir')
tree.write(sys.argv[2], encoding='unicode')
PY
    v define "$backup/domain.next.xml" --validate
    verify_layout
    start_docker
    v start "$vm"
    trap - ERR
    v autostart "$vm"
    rmdir "$mgmt/pool"
    mark switched
}

retire() {
    [[ -f $backup/switched ]]
    verify_layout
    [[ $(v domstate "$vm") == running ]]
    [[ -f $mgmt/models/.migrated && -d $mgmt/models/storage ]]
    if [[ -f $backup/retired ]]; then return; fi
    # Retire only the two superseded LVs, after the Ansible health checks.
    [[ $(lvs --noheadings -o lv_name vg_db | xargs) == homelab_mgmt ]]
    [[ $(lvs --noheadings -o lv_name vg_vm | xargs) == homelab_vm ]]
    source_is "$assets" /dev/mapper/homelab_vm
    awk -v path="$assets" '$2==path {n++; next} {print} END{if(n!=1)exit 1}' /etc/fstab > "$backup/fstab.retire"
    awk '$1=="homelab_vm" {n++; next} {print} END{if(n!=1)exit 1}' /etc/crypttab > "$backup/crypttab.retire"
    umount "$assets"
    cryptsetup close homelab_vm
    [[ -z $(lsblk -nro MOUNTPOINTS "$disk-part1" | tr -d '[:space:]') ]]
    [[ -z $(lsblk -nro MOUNTPOINTS "$disk-part3" | tr -d '[:space:]') ]]
    install -m 0644 "$backup/fstab.retire" /etc/fstab
    install -m 0600 "$backup/crypttab.retire" /etc/crypttab
    restorecon /etc/fstab /etc/crypttab
    systemctl daemon-reload
    if v pool-info homelab-db >/dev/null 2>&1; then v pool-undefine homelab-db; fi
    lvremove --yes /dev/vg_db/homelab_mgmt /dev/vg_vm/homelab_vm
    for vg in vg_db vg_vm; do [[ -z $(lvs --noheadings -o lv_name "$vg") ]]; done
    install -m 0600 "$keys/homelab_db.key" "$backup/homelab_db.key"
    install -m 0600 "$keys/homelab_vm.key" "$backup/homelab_vm.key"
    rm -- "$keys/homelab_db.key" "$keys/homelab_vm.key"
    mark retired
    vgs -o vg_name,vg_size,vg_free,lv_count
}

case "$mode" in
    stage) stage ;;
    migrate) stage; cutover ;;
    cutover) cutover ;;
    retire) retire ;;
    *) die "Unknown phase: $mode" ;;
esac

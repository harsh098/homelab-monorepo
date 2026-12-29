#!/usr/bin/env bash
# One-time transition from the original 80/240/480 GiB LVs. Run via storage.yml.
# Restart only at a completed checkpoint. Never force a failed filesystem check.
set -Eeuo pipefail
export LC_ALL=C
exec > >(tee >(systemd-cat -t homelab-compact)) 2>&1
cd /
exec 9>/run/homelab-storage.lock
flock -n 9
exec 8>/run/homelab-docker-migration.lock
flock -n 8
save=/var/lib/homelab-compact-backup
disk=/dev/disk/by-id/nvme-eui.6479a7abdac0063f
roles=(unused mgmt db vm)
vg_size=(0 16 100 40)
lv_size=(0 15 99 39)
old_size=(0 80 240 480)
parts=(0 2048 195311616 781250560)
ids=(0 2e5da39c-34d5-4cb7-9955-32e9411213fa 0ffa60f2-6d3f-4ab2-b127-82bacafe92e0 684182cf-4d75-4563-aa5c-c380ab79eff0)
node=/var/lib/homelab-db/node
src=/var/lib/homelab-vm/pool
pvc=/var/lib/homelab-db/pool/k3s-pvc.raw
v() { virsh -c qemu:///system "$@"; }
trap 'echo "Stopped at line $LINENO. Check $save before resuming; never boot a partial copy." >&2' ERR
[[ $(blockdev --getsize64 "$disk") == 1000204886016 && $(blockdev --getss "$disk") == 512 ]]
[[ $(lsblk -ndro TYPE "$disk") == disk && $(lsblk -nro TYPE "$disk" | grep -cx part) == 3 ]]
[[ $(findmnt -nro FSTYPE -T /var/lib) == btrfs && $(findmnt -nro SOURCE -T /var/lib) == /dev/mapper/luks-* ]]
install -d -m 0700 "$save"
if [[ -f $save/complete ]]; then echo 'Layout already migrated'; exit 0; fi

vars() {
    role=${roles[$1]}; vg=vg_$role; name=homelab_$role
    part=$disk-part$1; dir=/var/lib/homelab-$role
    lv=/dev/$vg/$name; map=/dev/mapper/$name; key=/etc/cryptsetup-keys.d/$name.key
}
checkfs() {
    local rc=0
    e2fsck -fp "$1" || rc=$?
    ((rc <= 1))
}
fsbytes() {
    dumpe2fs -h "$1" 2>/dev/null | awk '/^Block count:/ {n=$3} /^Block size:/ {b=$3} END {if(!n||!b)exit 1;printf "%.0f\n",n*b}'
}
copy_tree() {
    local delta
    # Btrfs assigns default SELinux labels and blocks fremovexattr(security.selinux).
    # Skip security.selinux here and restore policy labels explicitly on ext4 targets.
    rsync -aHAXSx --filter='-x security.selinux' --numeric-ids "$1/" "$2/"
    delta=$(rsync -aHAXxnci --filter='-x security.selinux' --delete --numeric-ids "$1/" "$2/")
    [[ -z $delta ]] || { echo "Verification failed: $delta" >&2; exit 1; }
}
mark() { sync; touch "$save/$1"; sync -f "$save"; echo "$(date -Is) $1"; }
if [[ ! -f $save/offline ]]; then
    [[ $(df -B1 --output=avail /var/lib | tail -1) -gt 80000000000 ]]
    [[ ! -e $node && $src -ef /var/tmp/homelab-libvirt ]]
    [[ $(v list --all --name) == k3s-node ]]
    [[ $(v domuuid k3s-node) == 420e9e9a-66ad-482b-831d-be8adb02d483 ]]
    [[ $(stat -c %s "$pvc") == 137438953472 ]]
    [[ $(lvs --noheadings -o vg_name | xargs -n1 | sort | xargs) == 'vg_db vg_mgmt vg_vm' ]]
    for i in 1 2 3; do
        vars "$i"
        [[ $(lsblk -ndro START "$part") == "${parts[$i]}" && $(lsblk -ndro PARTUUID "$part") == "${ids[$i]}" ]]
        [[ $(pvs --noheadings -o pv_name -S "vg_name=$vg" | xargs) -ef $part ]]
        [[ $(lvs --noheadings -o devices "$lv" | xargs) == "$(readlink -f "$part")(0)" ]]
        [[ $(blockdev --getsize64 "$lv") == $((old_size[i]<<30)) ]]
        [[ $(findmnt -nro SOURCE -M "$dir") -ef $map ]]
        [[ $(cryptsetup status "$name" | awk '$1=="device:" {print $2}') -ef $lv ]]
        cryptsetup open --test-passphrase --key-file "$key" "$lv"
        if [[ ! -s $save/$name.header ]]; then
            cryptsetup luksHeaderBackup "$lv" --header-backup-file "$save/$name.header"
        fi
        vgcfgbackup -f "$save/$vg.before" "$vg"
    done
    cp -a /etc/fstab /etc/crypttab "$save/"
    sfdisk --dump "$disk" > "$save/gpt.before"
    v dumpxml --inactive k3s-node > "$save/k3s.xml"
    awk '$1 ~ /^\/var\/lib\/homelab-/ && $4 ~ /^bind,/ {print $2}' /etc/fstab > "$save/binds"
    [[ $(wc -l < "$save/binds") == 7 ]]
    if systemctl is-active --quiet trilium-backup.service; then exit 1; fi
    v shutdown k3s-node
    for ((i=0;i<120;i++)); do [[ $(v domstate k3s-node) == 'shut off' ]] && break; sleep 2; done
    [[ $(v domstate k3s-node) == 'shut off' ]]
    v autostart --disable k3s-node
    systemctl stop trilium-backup.timer docker.socket docker.service
    systemctl stop containerd.service
    for pool in homelab-dir homelab-db homelab-pool; do v pool-destroy "$pool"; done
    mark offline
fi
if [[ ! -f $save/verified ]]; then
    for i in 1 2 3; do
        vars "$i"
        [[ $(findmnt -nro SOURCE -M "$dir") -ef $map ]]
        copy_tree "$dir" "$save/$role"
    done
    qemu-img check "$save/vm/pool/k3s-node.qcow2"
    mark verified
fi
if [[ ! -f $save/consolidated ]]; then
    # Only modify a new copy. Preserve the UUID required by the guest's fstab.
    copy_tree "$src" "$node"
    semanage fcontext -a -t virt_image_t "$node(/.*)?" 2>/dev/null || true
    restorecon -R "$node"
    compact=$pvc.compact
    rm -f "$compact"
    cp --sparse=always --preserve=all "$save/db/pool/k3s-pvc.raw" "$compact"
    checkfs "$compact"
    resize2fs "$compact" 32G
    [[ $(fsbytes "$compact") == 34359738368 ]]
    truncate -s 32G "$compact"
    checkfs "$compact"
    [[ $(blkid -p -s UUID -o value "$compact") == e50a8b32-b1b3-4b7d-b800-ce0d7a6d81c7 ]]
    mv -T "$compact" "$pvc"
    restorecon "$pvc"
    mark consolidated
fi
if [[ ! -f $save/unmounted ]]; then
    while read -r path; do
        if mountpoint -q "$path"; then umount "$path"; fi
    done < "$save/binds"
    for i in 1 2 3; do vars "$i"; if mountpoint -q "$dir"; then umount "$dir"; fi; done
    mark unmounted
fi
for i in 1 2 3; do
    vars "$i"
    [[ ! -f $save/$role.reduced ]] || continue
    [[ -z $(lsblk -nro MOUNTPOINTS "$part" | tr -d '[:space:]') ]]
    if [[ $(blockdev --getsize64 "$lv") == $((old_size[i]<<30)) ]]; then
        if [[ ! -b $map ]]; then cryptsetup open --key-file "$key" "$lv" "$name"; fi
        [[ $(cryptsetup status "$name" | awk '$1=="device:" {print $2}') -ef $lv ]]
        checkfs "$map"
        resize2fs "$map" "$((lv_size[i]-1))G"
        checkfs "$map"
        [[ $(fsbytes "$map") == $(((lv_size[i]-1)<<30)) ]]
        [[ $(( $(blockdev --getsize64 "$lv") - $(blockdev --getsize64 "$map") )) == 16777216 ]]
        cryptsetup close "$name"
        lvreduce --yes --fs ignore -L "${lv_size[i]}G" "$lv"
    fi
    [[ $(blockdev --getsize64 "$lv") == $((lv_size[i]<<30)) ]]
    pvresize --yes --setphysicalvolumesize "$((vg_size[i]*1024+1))m" "$part"
    [[ $(pvs --noheadings -o pv_pe_count "$part" | xargs) == $((vg_size[i]*256)) ]]
    vgcfgbackup -f "$save/$vg.reduced" "$vg"
    mark "$role.reduced"
done
if [[ ! -f $save/partitioned ]]; then
    for i in 1 2 3; do vars "$i"; vgchange -an "$vg"; done
    [[ $(lsblk -nro TYPE "$disk" | xargs) == 'disk part part part' ]]
    awk '/ : start=/ {n++; size=(n==1?16:n==2?100:40)*2097152+2048; sub(/size= *[0-9]+/,sprintf("size=%.0f",size))} {print} END{if(n!=3)exit 1}' "$save/gpt.before" > "$save/gpt.after"
    for i in 1 2 3; do
        vars "$i"
        grep -Fi "uuid=${ids[$i]}" "$save/gpt.after" | grep -E "start= *${parts[$i]}, size=$((vg_size[i]*2097152+2048)),"
    done
    sfdisk --no-act --wipe never --wipe-partitions never "$disk" < "$save/gpt.after"
    sfdisk --lock=yes --wipe never --wipe-partitions never "$disk" < "$save/gpt.after"
    udevadm settle
    sfdisk --verify "$disk"
    for i in 1 2 3; do
        vars "$i"
        [[ $(lsblk -ndro START "$part") == "${parts[$i]}" && $(lsblk -ndro PARTUUID "$part") == "${ids[$i]}" ]]
        [[ $(blockdev --getsize64 "$part") == $(((vg_size[i]<<30)+1048576)) ]]
    done
    mark partitioned
fi
if vgs vg_db &>/dev/null; then vgrename vg_db vg_k3s; fi
for i in 1 2 3; do
    vars "$i"
    if [[ $role == db ]]; then vg=vg_k3s; lv=/dev/vg_k3s/$name; fi
    vgchange -ay "$vg"
    if [[ ! -b $map ]]; then cryptsetup open --allow-discards --key-file "$key" "$lv" "$name"; fi
    if ! mountpoint -q "$dir"; then
        checkfs "$map"
        resize2fs "$map"
        checkfs "$map"
        mount "$dir"
    fi
    [[ $(findmnt -nro SOURCE -M "$dir") -ef $map ]]
done
if [[ ! -f $save/rebound ]]; then
    next=$(mktemp /etc/fstab.compact.XXXXXXXX)
    cp -a /etc/fstab "$next"
    awk '$2=="/var/tmp/homelab-libvirt" {$1="/var/lib/homelab-db/node"; sub(/homelab-vm/,"homelab-db",$4);n++} {print} END{if(n!=1)exit 1}' /etc/fstab > "$next"
    mv -T "$next" /etc/fstab
    systemctl daemon-reload
    while read -r path; do if ! mountpoint -q "$path"; then mount "$path"; fi; done < "$save/binds"
    [[ /var/tmp/homelab-libvirt -ef $node ]]
    for role in vm db mgmt; do
        dir=/var/lib/homelab-$role
        changes=$(rsync -aHAXxnci --filter='-x security.selinux' --no-times --exclude=/lost+found --exclude=/pool/k3s-pvc.raw "$save/$role/" "$dir/")
        [[ -z $changes ]] || { echo "$changes"; exit 1; }
    done
    qemu-img check "$node/k3s-node.qcow2"
    if [[ -d $src ]]; then
        delta=$(rsync -aHAXxnci --no-times --filter='-x security.selinux' --delete "$src/" "$node/")
        [[ -z $delta ]]
        # Only retire the redundant staging tree after both copies match.
        rsync -aHAXSc --filter='-x security.selinux' --remove-source-files "$src/" "$save/vm/pool/"
        rmdir "$src"
    fi
    mark rebound
fi
systemctl start containerd.service docker.socket docker.service trilium-backup.timer
for pool in homelab-dir homelab-db homelab-pool; do
    if ! grep -Fxq "$pool" <<< "$(v pool-list --name)"; then v pool-start "$pool"; fi
    v pool-refresh "$pool"
done
if [[ $(v domstate k3s-node) == 'shut off' ]]; then v start k3s-node; fi
v autostart k3s-node
vgs
sfdisk --list-free "$disk"
mark complete

#!/usr/bin/env bash
# Preserve the directory pool and OpenTofu volume IDs. A temporary independent
# disk lets QEMU release the old path before it becomes the new mount point.
set -euo pipefail
export LC_ALL=C
cd /
exec 9>/run/homelab-storage.lock
flock -n 9
vm=k3s-node
src=/var/tmp/homelab-libvirt
root=/var/lib/homelab-vm
dst=$root/pool
bridge=$root/bridge.qcow2
old=/var/lib/homelab-vm-rollback
image=k3s-node.qcow2
iso=k3s-cloudinit.iso
entry="$dst $src none bind,nofail,x-systemd.requires-mounts-for=$root 0 0"
v() { virsh -c qemu:///system "$@"; }
disk() { v domblklist "$vm" "$@" | awk '$1=="vda" {print $2}'; }
mirror() {
    local target=$1
    [[ ! -e $target && ! -L $target ]]
    echo "$(date -Is) live blockcopy to $target"
    v blockcopy "$vm" vda "$target" --format qcow2 --transient-job --bandwidth 256 --wait --pivot
    [[ $(disk) == "$target" ]]
    echo "$(date -Is) pivoted; domain ID $(v domid "$vm")"
}
[[ $(findmnt -nro SOURCE -M "$root") -ef /dev/mapper/homelab_vm ]]
[[ $(v domstate "$vm") == running ]]
id=$(v domid "$vm")
if mountpoint -q "$src" && [[ $dst -ef $src && $(disk) != "$bridge" ]]; then
    grep -Fxq "$entry" /etc/fstab
    [[ $(disk) == "$image" || $(disk) == "$src/$image" ]]
    echo 'VM disk already migrated'
    exit 0
fi
if [[ $(disk) != "$bridge" ]]; then
    [[ $(disk) == "$image" && $(disk --inactive) == "$image" ]]
    [[ $(v vol-path --pool homelab-dir "$image") == "$src/$image" ]]
    [[ ! -e $old && ! -e $bridge && ! -L $src && -z $(ls -A "$dst") ]]
    ! mountpoint -q "$src" || exit 1
    ! awk -v d="$src" '$2==d {found=1} END{exit !found}' /etc/fstab || exit 1
    [[ $(v list --all --name) == "$vm" ]]
    [[ -z $(v snapshot-list "$vm" --name) ]]
    install -d -m 0700 "$old"
    v dumpxml --inactive "$vm" > "$old/domain.xml"
    rsync -aHAXS --numeric-ids --exclude="/$image" "$src/" "$dst/"
    [[ -z $(rsync -aHAXnci --numeric-ids --exclude="/$image" "$src/" "$dst/") ]]
    restorecon -R "$dst"
    sync -f "$dst"
    # Never autostart from a stale source if power fails between pivots.
    v autostart --disable "$vm"
    trap 'if [[ $(disk) == "$image" ]]; then v autostart "$vm"; fi' EXIT
    mirror "$bridge"
    trap - EXIT
fi
[[ -s $old/domain.xml && $(disk) == "$bridge" ]]
if ! mountpoint -q "$src"; then
    if [[ ! -d $old/pool ]]; then mv --no-copy -T "$src" "$old/pool"; fi
    mkdir -p "$src"
    [[ -z $(ls -A "$src") ]]
    mount --bind "$dst" "$src"
fi
[[ $dst -ef $src ]]
if ! grep -Fxq "$entry" /etc/fstab; then printf '\n%s\n' "$entry" >> /etc/fstab; fi
systemctl daemon-reload
v pool-refresh homelab-dir
mirror "$src/$image"
v pool-refresh homelab-dir
v define "$old/domain.xml" --validate
[[ $(disk --inactive) == "$image" && $(v domid "$vm") == "$id" ]]
v autostart "$vm"
# The seed CD is read-only, but its old file descriptor must also be released.
v change-media "$vm" hdd --eject --live
v change-media "$vm" hdd "$src/$iso" --insert --live
[[ $(disk) == "$src/$image" && $dst/$image -ef $src/$image ]]
if ! fuser -s "$bridge"; then rm -- "$bridge"; fi
v domblkinfo "$vm" vda
findmnt -M "$src"

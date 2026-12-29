#!/usr/bin/env bash
set -euo pipefail
cd /
exec 9>/run/homelab-storage.lock
flock -n 9
root=/var/lib/homelab-vm
checkout=${1:?absolute checkout path required}
[[ $checkout =~ ^/[a-zA-Z0-9_./-]+$ && $(realpath -e "$checkout") == "$checkout" ]]
[[ $(findmnt -nro SOURCE -M "$root") -ef /dev/mapper/homelab_vm ]]
uid=$(stat -c %u "$checkout")
[[ $uid -gt 0 ]]

# Keep both the router image's absolute backing path and the checkout path.
move_tree() {
    local src=$1 dst=$root/$2 rollback=$3 line
    line="$dst $src none bind,nofail,x-systemd.requires-mounts-for=$root 0 0"
    if mountpoint -q "$src"; then
        [[ $src -ef $dst ]] && grep -Fxq "$line" /etc/fstab || exit 1
        return
    fi
    [[ -d $src && ! -L $src && ! -e $dst && ! -e $rollback ]]
    [[ -z $(awk -v d="$src" '$2==d' /etc/fstab) ]]
    if fuser -s "$src"/*; then echo "In use: $src" >&2; exit 1; fi
    rsync -aHAXS --numeric-ids "$src/" "$dst/"
    changes=$(rsync -aHAXnci --numeric-ids "$src/" "$dst/")
    [[ -z $changes ]]
    sync -f "$dst"
    mv --no-copy -T "$src" "$rollback"
    mkdir -m 0700 "$src"
    mount --bind "$dst" "$src"
    printf '\n%s\n' "$line" >> /etc/fstab
}
move_tree /var/mnt/nvme/homelab router /var/lib/homelab-vm-rollback/router
move_tree "$checkout/terraform/layers/03-compute/images" images "${checkout%/*}/.homelab-images-rollback"
systemctl daemon-reload
virsh -c qemu:///system pool-refresh homelab-pool

# Keep this separate from the desktop toolbox's store and API socket.
if [[ ! -d $root/models ]]; then
    install -d -m 0700 -o "$uid" -g "$(stat -c %g "$checkout")" "$root/models"
    semanage fcontext -a -t container_var_lib_t "$root/models(/.*)?"
    restorecon "$root/models"
fi
[[ $(stat -c %u "$root/models") == "$uid" ]]

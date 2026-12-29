#!/usr/bin/env bash
# Called by storage.yml on the Bluefin host. Never initialize an existing LV.
set -euo pipefail
export LC_ALL=C
cd /
exec 9>/run/homelab-storage.lock
flock -n 9
corsair=/dev/disk/by-id/nvme-eui.6479a7abdac0063f
keys=/etc/cryptsetup-keys.d
install -d -m 0700 "$keys"

entry() {
    local file=$1 field=$2 value=$3 line=$4
    if ! grep -Fxq "$line" "$file"; then
        if awk -v n="$field" -v key="$value" '$n==key {found=1} END {exit !found}' "$file"; then
            echo "Conflicting entry for $value in $file" >&2
            exit 1
        fi
        printf '\n%s\n' "$line" >> "$file"
    fi
}

volume() {
    local part=$2 size=$3 vg=$4 name=homelab_$1 dir=/var/lib/homelab-$1
    local dev=/dev/$vg/$name map=/dev/mapper/$name key=$keys/$name.key uuid pv
    pv=$(pvs --noheadings -o pv_name -S "vg_name=$vg" | xargs)
    [[ $pv -ef $corsair-part$part ]] || { echo "Wrong PV for $vg: $pv" >&2; exit 1; }
    if ! lvs "$vg/$name" &>/dev/null; then
        [[ ! -e $key && ! -e $map && ! -e $dev ]]
        lvcreate --yes -L "${size}G" -n "$name" "$vg"
        (umask 077; set -C; head -c 64 /dev/urandom > "$key")
        restorecon "$key"
        cryptsetup luksFormat --batch-mode --type luks2 --key-file "$key" "$dev"
        cryptsetup open --allow-discards --key-file "$key" "$dev" "$name"
        mkfs.ext4 -q -m 1 -L "$name" "$map"
    fi
    [[ $(stat -c '%u:%a:%s' "$key") == 0:600:64 ]]
    uuid=$(cryptsetup luksUUID "$dev")
    cryptsetup open --test-passphrase --key-file "$key" "$dev"
    if [[ ! -b $map ]]; then
        cryptsetup open --allow-discards --key-file "$key" "$dev" "$name"
    fi
    [[ $(cryptsetup status "$name" | awk '$1=="device:" {print $2}') -ef $dev ]]
    [[ $(blkid -s LABEL -o value "$map") == "$name" ]]
    entry /etc/crypttab 1 "$name" "$name UUID=$uuid $key luks,discard,nofail"
    entry /etc/fstab 2 "$dir" "$map $dir ext4 defaults,nofail,x-systemd.device-timeout=90s 0 2"
    if ! mountpoint -q "$dir"; then
        mkdir -p "$dir"
        [[ -z $(ls -A "$dir") ]]
        mount "$dir"
    fi
    [[ $(findmnt -nro SOURCE -M "$dir") -ef $map ]]
    findmnt -M "$dir" -o SOURCE,TARGET,FSTYPE
}

volume mgmt 1 15 vg_mgmt
volume db 2 99 vg_k3s
volume vm 3 39 vg_vm
for dir in /var/lib/homelab-db/{pool,node}; do
    if [[ ! -d $dir ]]; then
        install -d -m 0755 "$dir"
        semanage fcontext -a -t virt_image_t "$dir(/.*)?"
        restorecon "$dir"
    fi
done
for service in virtqemud virtstoraged; do
    drop=/etc/systemd/system/$service.service.d
    mkdir -p "$drop"
    printf '[Unit]\nRequiresMountsFor=/var/lib/homelab-vm /var/lib/homelab-db /var/tmp/homelab-libvirt /var/mnt/nvme/homelab\n' > "$drop/homelab-storage.conf"
done
systemctl daemon-reload
virsh -c qemu:///system pool-info homelab-db >/dev/null 2>&1 ||
    virsh -c qemu:///system pool-define-as homelab-db dir --target /var/lib/homelab-db/pool
grep -Fq '<path>/var/lib/homelab-db/pool</path>' <<< "$(virsh -c qemu:///system pool-dumpxml homelab-db)"
if ! grep -Fxq homelab-db <<< "$(virsh -c qemu:///system pool-list --name)"; then
    virsh -c qemu:///system pool-start homelab-db
fi
virsh -c qemu:///system pool-autostart homelab-db

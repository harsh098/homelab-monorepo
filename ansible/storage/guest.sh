#!/usr/bin/env bash
set -euo pipefail

# Run as root via bash -s. The original tree stays on the guest's root disk.
disk=/dev/vdb
bytes=$((128 * 1024 * 1024 * 1024))
parent=/var/lib/rancher/k3s
storage=$parent/storage
backup=$storage.pre-homelab-pvc
identity=$parent/.homelab-pvc.uuid
stage=/run/homelab-pvc
dropin=/etc/systemd/system/k3s.service.d/storage.conf

fail() { echo "ERROR: $*" >&2; exit 1; }

check_source() {
    local tree=$1 pvc
    local -a pvcs=("$tree"/pvc-*)
    [[ -d $tree && ! -L $tree && ${#pvcs[@]} == 4 ]] || fail "Expected four PVCs in $tree"
    for pvc in "${pvcs[@]}"; do
        [[ -d $pvc && ! -L $pvc ]] || fail "Unexpected PVC path: $pvc"
    done
    for name in openbao keycloak spire; do
        [[ ${pvcs[*]} == *"$name"* ]] || fail "Missing $name PVC in $tree"
    done
    printf 'Source: %s\n' "${pvcs[@]}"
}

check_mount() {
    [[ $(findmnt -rn -M "$1" -o MAJ:MIN,FSROOT,FSTYPE) == "$device / ext4" ]] ||
        fail "Expected the root of $disk at $1"
}

empty_dir() {
    [[ -d $1 && ! -L $1 ]] || fail "Unsafe directory: $1"
    local contents
    contents=$(find "$1" -mindepth 1 -maxdepth 1 -print -quit)
    [[ -z $contents ]] || fail "Would hide data in $1"
}

quiesce() {
    local ids
    if systemctl is-active --quiet k3s.service; then
        # Give the stateful containers a normal SIGTERM shutdown while CRI is up.
        ids=$(k3s crictl ps -q --name '^(postgres|openbao|spire-server)$')
        if [[ -n $ids ]]; then
            xargs -r -P 4 -n 1 k3s crictl --timeout 90s stop --timeout 60 <<< "$ids"
        fi
    fi
    systemctl stop k3s.service
    # Stopping the service alone leaves containerd shims and pods running.
    /usr/local/bin/k3s-killall.sh
    [[ $(systemctl show -p ActiveState --value k3s.service) == inactive ]] || fail 'K3s still active'
    if grep -qs '/kubepods' /proc/[0-9]*/cgroup; then
        fail 'Kubernetes processes still running; refusing to copy live PVCs'
    fi
    sync
}

migrate() {
    [[ $EUID == 0 ]] || fail 'Root required'
    exec 9>/run/lock/homelab-pvc.lock
    flock -n 9 || fail 'Another guest migration is running'
    [[ -b $disk && $(< /sys/class/block/vdb/serial) == homelab-pvc ]] || fail 'Wrong virtio disk serial'
    [[ $(blockdev --getsize64 "$disk") == "$bytes" ]] || fail 'Expected a 128 GiB disk'
    [[ $(lsblk -nrpo NAME "$disk") == "$disk" ]] || fail 'Disk has partitions or holders'
    device=$(< /sys/class/block/vdb/dev)
    [[ ! -L $storage && ! -L $backup && ! -L $identity ]] || fail 'Unexpected symlink'

    if [[ ! -e $identity ]]; then
        [[ ! -e $backup ]] || fail "Unrecognized backup at $backup"
        uuid=$(< /proc/sys/kernel/random/uuid)
    else
        uuid=$(< "$identity")
        [[ $uuid =~ ^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$ ]] || fail "Invalid $identity"
    fi
    entry="UUID=$uuid $storage ext4 defaults 0 2"
    config="[Unit]
RequiresMountsFor=$storage
AssertPathIsMountPoint=$storage

[Service]
ExecStartPre=/usr/bin/findmnt -rn -M $storage -S UUID=$uuid -t ext4"
    if [[ -e $dropin || -L $dropin ]]; then
        [[ -f $dropin && ! -L $dropin && $(< "$dropin") == "$config" ]] || fail "Conflicting $dropin"
    fi
    existing=$(awk -v dir="$storage" -v disk="$disk" -v uuid="UUID=$uuid" '$2 == dir || $1 == disk || $1 == uuid' /etc/fstab)
    [[ -z $existing || $existing == "$entry" ]] || fail 'Conflicting /etc/fstab entry'

    if [[ -z $existing ]]; then
        mounts=$(awk -v dev="$device" -v dir="$storage" -v old="$backup" -v tmp="$stage" '
            ($3 == dev && $5 != tmp) || $5 == dir || index($5, dir "/") == 1 ||
            $5 == old || index($5, old "/") == 1 || index($5, tmp "/") == 1 {print $5}' /proc/self/mountinfo)
        [[ -z $mounts ]] || fail "Unexpected mounts: $mounts"
        if [[ -e $backup ]]; then
            check_source "$backup"
            [[ ! -e $storage ]] || empty_dir "$storage"
        else
            check_source "$storage"
        fi
    fi

    signatures=$(wipefs -n --noheadings --output TYPE "$disk")
    if [[ -z $signatures ]]; then
        [[ -z $existing && ! -e $backup && ! -e $dropin ]] || fail 'Previously provisioned disk is blank'
        echo "Checking every byte of $disk before formatting (K3s remains online)"
        cmp -n "$bytes" "$disk" /dev/zero || fail 'Disk is not blank'
        printf '%s\n' "$uuid" > "$identity"
        sync -f "$identity"
        mkfs.ext4 -F -U "$uuid" -L homelab-pvc "$disk"
        udevadm settle
    fi
    [[ -f $identity && $(blkid -p -s TYPE -o value "$disk") == ext4 &&
        $(blkid -p -s UUID -o value "$disk") == "$uuid" ]] || fail 'Unrecognized filesystem; refusing to use it'
    [[ $(readlink -f "/dev/disk/by-uuid/$uuid") == "$disk" ]] || fail 'UUID does not resolve to the expected disk'

    if [[ -z $existing ]]; then
        mkdir -p "$stage"
        [[ ! -L $stage ]] || fail "Unsafe staging path: $stage"
        if ! mountpoint -q "$stage"; then
            empty_dir "$stage"
            mount -t ext4 "UUID=$uuid" "$stage"
        fi
        check_mount "$stage"
        if [[ ! -e $backup ]]; then
            contents=$(find "$stage" -mindepth 1 -maxdepth 1 ! -name lost+found -print -quit)
            [[ -z $contents ]] || fail 'Destination is not empty'
        fi

        # Block K3s on reboot or manual restart until the verified disk is mounted.
        mkdir -p "${dropin%/*}"
        printf '%s\n' "$config" > "$dropin"
        systemctl daemon-reload
        sync -f "$dropin"
        echo "Stopping K3s; retaining rollback source at $backup"
        quiesce
        if [[ ! -e $backup ]]; then
            mv -T "$storage" "$backup"
        fi
        mkdir -p "$storage"
        empty_dir "$storage"
        sync -f "$backup"
        # On resume never overwrite existing files. Only a clean checksum and
        # metadata comparison, including detection of extras, permits cutover.
        opts=(-aHAX --numeric-ids --exclude=/lost+found)
        rsync "${opts[@]}" --ignore-existing "$backup/" "$stage/"
        sync -f "$stage"
        changes=$(rsync "${opts[@]}" --dry-run --checksum --itemize-changes --delete "$backup/" "$stage/")
        [[ -z $changes ]] || fail "Offline verification failed: $changes"
        echo 'Offline PVC checksum verification passed'
        umount "$stage"
        printf '\n%s\n' "$entry" >> /etc/fstab
        sync -f /etc/fstab
    fi

    [[ -d $backup && -f $dropin ]] || fail 'Incomplete migration state'
    systemctl daemon-reload
    if ! mountpoint -q "$storage"; then
        empty_dir "$storage"
        mount "$storage"
    fi
    check_mount "$storage"
    systemctl start k3s.service
    echo "K3s started with $storage on UUID=$uuid; rollback source: $backup"
}

trap 'if (( $? != 0 )); then echo "Migration stopped. Correct the error and rerun; do not start K3s on an empty directory. Original PVCs: $backup if moved, otherwise $storage." >&2; fi' EXIT
migrate </dev/null

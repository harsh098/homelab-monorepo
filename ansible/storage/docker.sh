#!/usr/bin/env bash
set -euo pipefail

# Run as root with the absolute checkout path. Originals stay on their own
# filesystems; keep the AdGuard rollback tree (including secrets) outside Git.
root=/var/lib/homelab-mgmt
mapper=/dev/mapper/homelab_mgmt
project=${1:?absolute checkout path required}
paths=(/var/lib/docker /var/lib/containerd /var/lib/homelab "$project/terraform/layers/02-dns/adguard-managed")
units=(containerd.service docker.socket docker.service trilium-backup.service)
dropin=90-homelab-mgmt.conf
marker='# homelab-mgmt Docker bind mounts'

die() { echo "Docker storage: $*" >&2; exit 1; }
absent() { [[ ! -e $1 && ! -L $1 ]]; }
check_root() {
    [[ -b $mapper && $(findmnt -nro FSTYPE,FSROOT -M "$root" -S "$mapper") == 'ext4 /' ]] ||
        die "expected $mapper mounted as ext4 at $root"
}

(( EUID == 0 )) || die 'root required'
[[ $project =~ ^/[a-zA-Z0-9_./-]+$ && $(realpath -e "$project") == "$project" ]] || die 'noncanonical checkout path'
exec 9>/run/homelab-docker-migration.lock
flock -n 9 || die 'migration already running'
check_root

for i in "${!paths[@]}"; do
    path=${paths[i]}
    dest[i]=$root/${path##*/}
    old[i]=$path.pre-homelab-mgmt
    entries[i]="${dest[i]} $path none bind,nofail,x-systemd.requires-mounts-for=$root 0 0"
done
old[3]=${project%/*}/.adguard-managed.pre-homelab-mgmt

requirements() {
    local mounts=("$root" "${paths[@]}")
    case $1 in
        containerd.service) mounts=("$root" "${paths[1]}") ;;
        trilium-backup.service) mounts=("$root" "${paths[2]}") ;;
    esac
    printf '[Unit]\nRequiresMountsFor=%s\n' "${mounts[*]}"
    printf 'AssertPathIsMountPoint=%s\n' "${mounts[@]}"
}

bound() {
    mountpoint -q "$1" && [[ -d $2 && ! -L $2 && $1 -ef $2 ]]
}

installed=false
if grep -Fxq "$marker" /etc/fstab; then installed=true; fi
for i in "${!paths[@]}"; do
    path=${paths[i]}
    [[ -d $path && $(realpath -e "$path") == "$path" ]] || die "inspect missing or redirected source $path (rollback: ${old[i]})"
    entry=$(awk -v p="$path" -v d="${dest[i]}" '$2==p || $1==d || $2==d' /etc/fstab)
    if $installed; then
        [[ $entry == "${entries[i]}" ]] || die "conflicting or missing fstab entry for $path"
        bound "$path" "${dest[i]}" || die "restore the bind from ${dest[i]} to $path before starting Docker"
    else
        [[ -z $entry ]] && ! mountpoint -q "$path" || die "unexpected mount or fstab entry: $path"
        absent "${dest[i]}" && absent "${old[i]}" || die "inspect ${dest[i]} and ${old[i]} before retrying; refusing to overwrite"
    fi
done
for unit in "${units[@]}"; do
    guard=/etc/systemd/system/$unit.d/$dropin
    if $installed; then
        requirements "$unit" | cmp -s - "$guard" || die "inspect missing or changed $guard"
    else
        absent "$guard" || die "inspect existing $guard before retrying"
    fi
done
if $installed; then
    echo 'Docker storage already mounted and guarded'
    exit 0
fi

# Seed while DNS is live. Only the private seed is reconciled with --delete;
# even superseded seed files go to the transaction's backup directory.
[[ $(docker info --format '{{.DockerRootDir}} {{.LiveRestoreEnabled}}') == '/var/lib/docker false' ]] || die 'unexpected Docker root or live restore enabled'
for unit in docker.socket docker.service containerd.service; do systemctl is-active --quiet "$unit" || die "$unit is not active"; done
stage=$(mktemp -d "$root/.docker-migration.XXXXXXXX")
echo "Docker migration journal and superseded seed files: $stage"
copy=(rsync -aHAXSx --numeric-ids)
for path in "${paths[@]}"; do
    "${copy[@]}" "$path/" "$stage/${path##*/}/" || { rc=$?; (( rc == 24 )) || exit "$rc"; }
done
cp -a /etc/fstab "$stage/fstab.before"
next=$(mktemp /etc/fstab.homelab.XXXXXXXX)
cp -a /etc/fstab "$next"
printf '\n%s\n' "$marker" "${entries[@]}" >> "$next"

# Stopping the daemon, not individual containers, preserves unless-stopped.
# Record stopped containers too: an 'always' policy can start one on restart.
inventory() { docker ps -a --no-trunc --format '{{.ID}} {{.Names}} {{.State}}' | sort; }
inventory > "$stage/containers.before"
awk '$3!="exited" && $3!="created" && $3!="running" {exit 1}' "$stage/containers.before" || die 'unexpected container state'
for name in adguardhome trilium-trilium-1 trilium-cloudflared-1; do
    grep -Fq " $name running" "$stage/containers.before" || die "$name is not running"
done

restore_services() {
    local id name state current
    systemctl start containerd.service docker.socket docker.service || return 1
    while read -r id name state; do
        current=$(docker inspect --format '{{.State.Status}}' "$id") || return 1
        if [[ $state == running && $current == exited ]]; then
            docker start "$id" || return 1
        elif [[ $state == exited && $current == running ]]; then
            docker stop "$id" || return 1
        fi
    done < "$stage/containers.before"
    inventory > "$stage/containers.after" || return 1
    diff -u "$stage/containers.before" "$stage/containers.after"
}

# Before the atomic fstab rename no new workload has run. Undo only this
# transaction's mounts, renames and guards. After it, never roll back writes.
rollback() {
    local i path unit guard
    for i in "${!paths[@]}"; do
        path=${paths[i]}
        if [[ -d ${old[i]} ]]; then
            if mountpoint -q "$path"; then
                bound "$path" "${dest[i]}" && umount "$path" || return 1
            fi
            mv --no-copy -T "${old[i]}" "$path" || return 1
        fi
        if [[ -d ${dest[i]} ]]; then
            mv --no-copy -T "${dest[i]}" "$stage/${path##*/}" || return 1
        fi
    done
    for unit in "${units[@]}"; do
        guard=/etc/systemd/system/$unit.d/$dropin
        if [[ -f $guard ]]; then
            requirements "$unit" | cmp -s - "$guard" && mv -T "$guard" "$stage/$unit.conf" || return 1
        fi
    done
    systemctl daemon-reload
}

timer=false
stopping=false
recover() {
    local rc=$?
    trap - EXIT INT TERM HUP
    echo "Migration interrupted; inspect $stage and /etc/fstab. Rollback sources: ${old[*]}" >&2
    if grep -Fxq "$marker" /etc/fstab; then
        echo 'Cutover persisted. Keep the binds; reload systemd, start containerd and Docker and compare containers.before.' >&2
    elif $stopping; then
        rollback && restore_services || { echo 'Recovery incomplete. Check mounts and restore original directories before starting Docker.' >&2; exit 1; }
    fi
    if $timer; then systemctl start trilium-backup.timer; fi
    exit "$rc"
}
trap recover EXIT
trap 'exit 1' INT TERM HUP
if systemctl is-active --quiet trilium-backup.timer; then
    timer=true
    systemctl stop trilium-backup.timer
fi
if systemctl is-active --quiet trilium-backup.service; then die 'Trilium backup in progress'; fi
stopping=true
systemctl stop docker.socket docker.service
systemctl stop containerd.service
for unit in docker.socket docker.service containerd.service; do
    [[ $(systemctl show -p ActiveState --value "$unit") == inactive ]] || die "$unit did not stop"
done
check_root
targets=$(findmnt -rno TARGET)
for path in "${paths[@]}"; do
    [[ $'\n'$targets$'\n' != *$'\n'"$path/"* ]] && ! mountpoint -q "$path" || die "still mounted at or below $path"
    "${copy[@]}" --checksum --delete-delay --backup --backup-dir="$stage/superseded/${path##*/}" \
        "$path/" "$stage/${path##*/}/"
done
sync -f "$stage"

# A power loss between renames must not let Docker initialize empty roots.
for unit in "${units[@]}"; do
    guard=/etc/systemd/system/$unit.d/$dropin
    mkdir -p "${guard%/*}"
    requirements "$unit" > "$guard"
    restorecon "$guard"
done
systemctl daemon-reload
for i in "${!paths[@]}"; do
    path=${paths[i]}
    mv --no-copy -T "$stage/${path##*/}" "${dest[i]}"
    mv --no-copy -T "$path" "${old[i]}"
    mkdir -m 0700 "$path"
    mount --bind "${dest[i]}" "$path"
    bound "$path" "${dest[i]}" || die "bind failed: $path"
done
cmp -s /etc/fstab "$stage/fstab.before" || die 'fstab changed concurrently'
mv --no-copy -T "$next" /etc/fstab
systemctl daemon-reload
restore_services
if $timer; then systemctl start trilium-backup.timer; fi
trap - EXIT INT TERM HUP
printf 'Docker storage migrated. Retained rollback sources:\n'
printf '  %s\n' "${old[@]}"

#!/usr/bin/bash
# Run as root via trilium-storage.yml; stdin is the rendered backup unit.
set -euo pipefail
export LC_ALL=C
umask 077
cd /
exec 9>/run/homelab-storage.lock
flock -n 9
repo=${1:?absolute checkout required}
disk=/dev/disk/by-id/nvme-eui.6479a7abdac0063f
old=/var/lib/homelab/apps/trilium
root=/var/lib/homelab-trilium
data=$root/data
lv=/dev/vg_vm/trilium
map=/dev/mapper/homelab_trilium
key=/etc/cryptsetup-keys.d/homelab_trilium.key
saved=/var/lib/trilium-storage-backup
deploy=/opt/homelab/apps/trilium
container=trilium-trilium-1
backup_unit=/etc/systemd/system/trilium-backup.service
old_dropin=$backup_unit.d/90-homelab-mgmt.conf
compose=(docker compose --project-name trilium --project-directory "$deploy" -f "$deploy/compose.yaml")
die() { printf '%s\n' "$*" >&2; exit 1; }
source_of() {
    docker inspect -f '{{range .Mounts}}{{if eq .Destination "/home/node/trilium-data"}}{{.Source}}{{end}}{{end}}' "$container"
}
append_entry() {
    local path=$1 field=$2 value=$3 entry=$4
    if grep -Fxq "$entry" "$path"; then return; fi
    if awk -v key="$value" -v n="$field" '$n==key {found=1} END {exit !found}' "$path"; then
        die "Conflicting entry for $value in $path"
    fi
    printf '\n%s\n' "$entry" >> "$path"
}

[[ $(blockdev --getsize64 "$disk") == 1000204886016 ]]
[[ $(pvs --noheadings -o pv_name -S vg_name=vg_vm | xargs) -ef $disk-part3 ]]
[[ $(findmnt -nro SOURCE -T /var/lib) == /dev/mapper/luks-* ]]
[[ ! -L $saved ]]
install -d -m 0700 "$saved"
[[ $(stat -c '%u:%a' "$saved") == 0:700 ]]
cat > "$saved/backup.next"
grep -Fq -- "--data-dir $data " "$saved/backup.next"
docker compose -f "$repo/apps/trilium/compose.yaml" config --format json | jq -e --arg data "$data" \
    '.services.trilium.volumes | any(.source == $data and .target == "/home/node/trilium-data" and .bind.create_host_path == false)' >/dev/null

current=$(source_of)
[[ $current == "$old" || $current == "$data" ]] || die "Unexpected Trilium data source: $current"
[[ $(docker inspect -f '{{index .Config.Labels "com.docker.compose.project"}}' "$container") == trilium ]]
if ! lvs "$lv" &>/dev/null; then
    [[ $current == "$old" && ! -e $key && ! -e $map && ! -e $root ]]
    lvcreate --yes -L 1G -n trilium vg_vm
    (set -C; head -c 64 /dev/urandom > "$key")
    restorecon "$key"
    cryptsetup luksFormat --batch-mode --type luks2 --key-file "$key" "$lv"
    cryptsetup open --allow-discards --key-file "$key" "$lv" homelab_trilium
    mkfs.ext4 -q -m 1 -L homelab_trilium "$map"
fi
[[ $(stat -c '%u:%a:%s' "$key") == 0:600:64 ]]
[[ $(blockdev --getsize64 "$lv") == 1073741824 ]]
if [[ ! -b $map ]]; then
    cryptsetup open --allow-discards --key-file "$key" "$lv" homelab_trilium
fi
[[ $(cryptsetup status homelab_trilium | awk '$1=="device:" {print $2}') -ef $lv ]]
[[ $(blkid -s LABEL -o value "$map") == homelab_trilium ]]
append_entry /etc/crypttab 1 homelab_trilium "homelab_trilium UUID=$(cryptsetup luksUUID "$lv") $key luks,discard,nofail"
append_entry /etc/fstab 2 "$root" "$map $root ext4 defaults,nofail,x-systemd.device-timeout=15s 0 2"
[[ ! -L $root ]]
if ! mountpoint -q "$root"; then
    install -d -m 0755 "$root"
    [[ -z $(ls -A "$root") ]]
    mount "$root"
fi
findmnt -rn -M "$root" -S "$map" -t ext4 >/dev/null
install -D -m 0644 "$repo/ansible/systemd/trilium-storage.conf" /etc/systemd/system/docker.service.d/95-trilium-storage.conf
systemctl daemon-reload

if [[ $current == "$old" ]]; then
    [[ -f $old/document.db && ! -L $old && $(findmnt -nro SOURCE -T "$old") == '/dev/mapper/homelab_mgmt[/homelab]' ]]
    if findmnt -rno TARGET | awk -v src="$old" '$0==src || index($0,src"/")==1 {found=1} END{exit !found}'; then
        die 'Unexpected mount inside original Trilium data'
    fi
    [[ ! -e $saved/copied || -d $saved/data ]]
    systemctl stop trilium-backup.timer
    if systemctl is-active --quiet trilium-backup.service; then
        systemctl start trilium-backup.timer
        die 'Wait for the active Trilium backup to finish'
    fi
    original=$(docker inspect -f '{{.Id}}' "$container")
    rollback() {
        if [[ $(docker inspect -f '{{.Id}}' "$container" 2>/dev/null) == "$original" ]]; then
            if [[ -f $saved/compose.before.yaml ]]; then
                cp -a "$saved/compose.before.yaml" "$deploy/compose.yaml"
            fi
            docker start "$original"
            systemctl start trilium-backup.timer
        else
            echo "Inspect the recreated Trilium container; prior data is preserved at $saved/data" >&2
        fi
    }
    trap rollback EXIT
    docker stop --timeout 30 "$original"
    [[ $(docker inspect -f '{{.State.ExitCode}}' "$original") != 137 ]]
    rsync -aHAXSx --numeric-ids --filter='-x security.selinux' --delete "$old/" "$data/"
    rsync -aHAXSx --numeric-ids --filter='-x security.selinux' --delete "$old/" "$saved/data/"
    for path in "$data" "$saved/data"; do
        changes=$(rsync -aHAXxnci --numeric-ids --filter='-x security.selinux' --delete "$old/" "$path/")
        [[ -z $changes ]] || die "Trilium copy differs at $path: $changes"
    done
    python3 - "$data/document.db" <<'PY'
import sqlite3
import sys
from pathlib import Path

with sqlite3.connect(Path(sys.argv[1]).as_uri() + '?mode=ro', uri=True) as db:
    if db.execute('PRAGMA quick_check').fetchall() != [('ok',)]:
        sys.exit('Trilium database quick_check failed')
PY
    sync -f "$root"
    sync -f "$saved"
    touch "$saved/copied"
    [[ -f $deploy/compose.yaml ]]
    if [[ ! -e $saved/compose.before.yaml ]]; then cp -a "$deploy/compose.yaml" "$saved/compose.before.yaml"; fi
    install -m 0644 "$repo/apps/trilium/compose.yaml" "$deploy/compose.yaml"
    "${compose[@]}" up -d --no-deps --pull never trilium
    trap - EXIT
fi

[[ $(source_of) == "$data" && -f $saved/copied && -f $data/document.db ]]
for _ in {1..45}; do
    if curl --noproxy '*' --max-time 2 -fsS http://127.0.0.1:8080/api/health-check -o /dev/null; then break; fi
    sleep 2
done
curl --noproxy '*' --max-time 5 -fsS http://127.0.0.1:8080/api/health-check -o /dev/null
if [[ ! -e $saved/backup.before ]]; then cp -a "$backup_unit" "$saved/backup.before"; fi
if [[ -f $old_dropin ]]; then mv -T "$old_dropin" "$saved/backup-dropin.before"; fi
install -m 0644 "$saved/backup.next" "$backup_unit"
restorecon "$backup_unit" /etc/systemd/system/docker.service.d/95-trilium-storage.conf
systemctl daemon-reload
systemctl start trilium-backup.timer
if [[ -d $old ]]; then
    [[ $(findmnt -nro SOURCE -T "$old") == '/dev/mapper/homelab_mgmt[/homelab]' && ! -L $old ]]
    changes=$(rsync -aHAXxnci --numeric-ids --filter='-x security.selinux' --delete "$old/" "$saved/data/")
    [[ -z $changes ]] || die 'Old Trilium data changed since the verified backup; not removing it'
    rm -rf --one-file-system -- "$old"
fi
findmnt -M "$root" -o TARGET,SOURCE,FSTYPE
lvs -o vg_name,lv_name,lv_size "$lv"

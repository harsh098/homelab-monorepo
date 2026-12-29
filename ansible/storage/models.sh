#!/usr/bin/env bash
# Run as the owner of the stopped services, not root. Leave the toolbox store intact.
set -euo pipefail
base=/var/lib/homelab-vm/models
[[ $(findmnt -nro SOURCE -M /var/lib/homelab-vm) -ef /dev/mapper/homelab_vm ]]
[[ -O $base && ! -L $base && $UID != 0 ]]
exec 9>"$base/migrate.lock"
flock -n 9
unset CONTAINERS_STORAGE_CONF CONTAINERS_CONF_OVERRIDE
runtime=${XDG_RUNTIME_DIR:?}/homelab-models
cat > "$base/storage.conf" <<EOF
[storage]
driver = "overlay"
runroot = "$runtime/storage"
graphroot = "$base/storage"
EOF
cat > "$base/containers.conf" <<EOF
[engine]
tmp_dir = "$runtime/tmp"
EOF
new() {
    CONTAINERS_STORAGE_CONF=$base/storage.conf CONTAINERS_CONF_OVERRIDE=$base/containers.conf podman "$@"
}
[[ $(new info --format '{{.Store.GraphRoot}}') == "$base/storage" ]]
[[ $(podman info --format '{{.Store.GraphRoot}}') == "$HOME/.local/share/containers/storage" ]]
if [[ -e $base/.migrated ]]; then exit 0; fi
for container in assistant-ollama-1 whisper-whisper-1; do
    [[ $(podman inspect --format '{{.State.Status}}' "$container") == exited ]]
    image=$(podman inspect --format '{{.ImageName}}' "$container")
    id=$(podman inspect --format '{{.Image}}' "$container")
    [[ $(podman image inspect --format '{{.Id}}' "$image") == "$id" ]]
    if ! new image exists "$image"; then
        podman unshare skopeo copy "containers-storage:$image" \
            "containers-storage:[overlay@$base/storage+$runtime/storage]$image"
    fi
    [[ $(new image inspect --format '{{.Id}}' "$image") == "$id" ]]
done
for volume in assistant_models whisper_encoder-cache ollama_webui-data; do
    source=$(podman volume inspect -f '{{.Mountpoint}}' "$volume")
    new volume create --ignore "$volume"
    dest=$(new volume inspect -f '{{.Mountpoint}}' "$volume")
    [[ $dest == "$base/storage/volumes/$volume/_data" ]]
    podman unshare rsync -aHA --ignore-existing --numeric-ids "$source/" "$dest/"
    diff=$(podman unshare rsync -aHAnci --delete --numeric-ids "$source/" "$dest/")
    [[ -z $diff ]] || { echo "Volume $volume differs; inspect before proceeding" >&2; exit 1; }
done
touch "$base/.migrated"

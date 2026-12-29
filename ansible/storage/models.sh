#!/usr/bin/env bash
# Run as root (e.g. via model-storage.yml) to copy the stopped Ollama/Whisper
# images and volumes from the isolated rootless store into standard system
# Podman (/var/lib/containers/storage) so Cockpit System view sees them.
set -euo pipefail
export LC_ALL=C
umask 077

old_base=/var/lib/homelab-mgmt/models
sys_graph=/var/lib/containers/storage
marker=$old_base/.podman-system-migrated
ollama_image='docker.io/ollama/ollama@sha256:5e5802d3c018ecdee7c7dff32a7e3b10ca9a2c4b3a461392cff97c313c2af0fc'
whisper_image='localhost/homelab-whisper:1.9.5-large-v3-turbo-openvino-2026.3.0'
volumes=(assistant_models whisper_encoder-cache ollama_webui-data)

die() { printf 'Model storage: %s\n' "$*" >&2; exit 1; }

[[ $EUID == 0 ]] || die 'run as root'
[[ $(findmnt -nro FSTYPE,FSROOT -M /var/lib/homelab-mgmt -S /dev/mapper/homelab_mgmt) == 'ext4 /' ]] ||
    die 'expected /dev/mapper/homelab_mgmt mounted as ext4 at /var/lib/homelab-mgmt'
[[ $(findmnt -nro FSTYPE,FSROOT -M "$sys_graph" -S '/dev/mapper/homelab_mgmt[/podman]') == 'ext4 /podman' ]] ||
    die "expected /dev/mapper/homelab_mgmt[/podman] mounted as ext4 at $sys_graph"

sys_podman() {
    env -u CONTAINERS_STORAGE_CONF -u CONTAINERS_CONF_OVERRIDE -u STORAGE_DRIVER -u STORAGE_OPTS \
        -u CONTAINER_HOST -u CONTAINER_CONNECTION \
        podman --remote=false "$@"
}

[[ $(sys_podman info --format '{{.Store.GraphRoot}}') == "$sys_graph" ]] ||
    die "unexpected system Podman graphroot"

if [[ -e $marker || -L $marker ]]; then
    [[ -f $marker && ! -L $marker ]] || die "unexpected marker at $marker"
    count=0
    while read -r image id; do
        [[ -n $image && $id =~ ^[0-9a-f]{64}$ ]] || die "invalid record in $marker"
        [[ $(sys_podman image inspect --format '{{.Id}}' "$image") == "$id" ]] ||
            die "system image differs from migration record: $image"
        count=$((count + 1))
    done < "$marker"
    [[ $count == 2 ]] || die "incomplete migration record at $marker"
    for vol in "${volumes[@]}"; do
        mp=$(sys_podman volume inspect --format '{{.Mountpoint}}' "$vol")
        [[ $mp == "$sys_graph/volumes/$vol/_data" && -d $mp ]] ||
            die "missing or unexpected system volume $vol: $mp"
    done
    echo 'System Podman model store already migrated'
    exit 0
fi

[[ -d $old_base && ! -L $old_base && -f $old_base/.migrated ]] ||
    die "expected completed rootless store at $old_base"
uid=$(stat -c '%u' "$old_base")
owner=$(id -nu "$uid")
[[ $uid != 0 ]] || die "expected non-root owner on $old_base"
runtime_dir=/run/user/$uid
[[ -d $runtime_dir && $(stat -c '%u' "$runtime_dir") == "$uid" ]] ||
    die "expected active user runtime dir at $runtime_dir for $owner"

exec 9>"$old_base/system-migrate.lock"
flock -n 9 || die 'model migration already running'

old_podman() {
    runuser -u "$owner" -- env \
        XDG_RUNTIME_DIR="$runtime_dir" \
        CONTAINERS_STORAGE_CONF="$old_base/storage.conf" \
        CONTAINERS_CONF_OVERRIDE="$old_base/containers.conf" \
        CONTAINER_HOST= CONTAINER_CONNECTION= \
        podman --remote=false "$@"
}

[[ -z $(old_podman ps --quiet) ]] || die 'stop source model containers before migrating'
for container in assistant-ollama-1 whisper-whisper-1; do
    status=$(old_podman container inspect --format '{{.State.Status}}' "$container")
    [[ $status == created || $status == exited || $status == stopped ]] ||
        die "source container must be stopped: $container ($status)"
done

ollama_id=$(old_podman image inspect --format '{{.Id}}' "$ollama_image")
whisper_id=$(old_podman image inspect --format '{{.Id}}' "$whisper_image")
[[ $ollama_id =~ ^[0-9a-f]{64}$ && $whisper_id =~ ^[0-9a-f]{64}$ ]] ||
    die 'failed to read pinned source image IDs'

if ! sys_podman image exists "$ollama_image"; then
    sys_podman pull "$ollama_image"
fi
[[ $(sys_podman image inspect --format '{{.Id}}' "$ollama_image") == "$ollama_id" ]] ||
    die "system Ollama image ID mismatch for $ollama_image"

if ! sys_podman image exists "$whisper_image"; then
    old_podman save "$whisper_image" | sys_podman load
fi
[[ $(sys_podman image inspect --format '{{.Id}}' "$whisper_image") == "$whisper_id" ]] ||
    die "system Whisper image ID mismatch for $whisper_image"

stage=$(mktemp -d "$old_base/.sys-migrate.XXXXXXXX")
trap 'rm -rf -- "$stage"' EXIT

for vol in "${volumes[@]}"; do
    src=$(old_podman volume inspect --format '{{.Mountpoint}}' "$vol")
    [[ $src == "$old_base/storage/volumes/$vol/_data" && -d $src ]] ||
        die "unexpected source volume path for $vol: $src"
    sys_podman volume create --ignore "$vol" >/dev/null
    dst=$(sys_podman volume inspect --format '{{.Mountpoint}}' "$vol")
    [[ $dst == "$sys_graph/volumes/$vol/_data" && -d $dst ]] ||
        die "unexpected system volume path for $vol: $dst"
    if [[ -z $(ls -A "$dst") ]]; then
        old_podman unshare tar -C "$src" -cpf - . | tar -C "$dst" --numeric-owner -xpf -
        restorecon -R "$dst"
    fi
    old_podman unshare python3 - "$src" > "$stage/$vol.src" <<'PY'
import hashlib, os, stat, sys
root = sys.argv[1]
for base, dirs, files in os.walk(root):
    dirs.sort()
    files.sort()
    rel_base = os.path.relpath(base, root)
    for d in dirs:
        p = os.path.join(base, d)
        st = os.lstat(p)
        print(f"D {os.path.join(rel_base, d)} {stat.S_IMODE(st.st_mode):o} {st.st_uid}:{st.st_gid}")
    for f in files:
        p = os.path.join(base, f)
        st = os.lstat(p)
        if stat.S_ISLNK(st.st_mode):
            digest = os.readlink(p)
        else:
            h = hashlib.sha256()
            with open(p, 'rb') as fh:
                for chunk in iter(lambda: fh.read(1 << 20), b''):
                    h.update(chunk)
            digest = h.hexdigest()
        print(f"F {os.path.join(rel_base, f)} {stat.S_IMODE(st.st_mode):o} {st.st_uid}:{st.st_gid} {st.st_size} {digest}")
PY
    python3 - "$dst" > "$stage/$vol.dst" <<'PY'
import hashlib, os, stat, sys
root = sys.argv[1]
for base, dirs, files in os.walk(root):
    dirs.sort()
    files.sort()
    rel_base = os.path.relpath(base, root)
    for d in dirs:
        p = os.path.join(base, d)
        st = os.lstat(p)
        print(f"D {os.path.join(rel_base, d)} {stat.S_IMODE(st.st_mode):o} {st.st_uid}:{st.st_gid}")
    for f in files:
        p = os.path.join(base, f)
        st = os.lstat(p)
        if stat.S_ISLNK(st.st_mode):
            digest = os.readlink(p)
        else:
            h = hashlib.sha256()
            with open(p, 'rb') as fh:
                for chunk in iter(lambda: fh.read(1 << 20), b''):
                    h.update(chunk)
            digest = h.hexdigest()
        print(f"F {os.path.join(rel_base, f)} {stat.S_IMODE(st.st_mode):o} {st.st_uid}:{st.st_gid} {st.st_size} {digest}")
PY
    cmp -s "$stage/$vol.src" "$stage/$vol.dst" ||
        die "copied volume $vol differs from source"
done

printf '%s %s\n%s %s\n' "$ollama_image" "$ollama_id" "$whisper_image" "$whisper_id" > "$stage/marker"
sync -f "$sys_graph"
mv -T -- "$stage/marker" "$marker"
sync -f "$old_base"
echo 'Migrated model images and volumes to system Podman'

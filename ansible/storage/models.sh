#!/usr/bin/env bash
# Run as the owner of the stopped services, not root. Never open the desktop store.
set -euo pipefail
umask 077
old_mount=/var/lib/homelab-vm
mount=/var/lib/homelab-mgmt
old_base=$old_mount/models
base=$mount/models
runtime=${XDG_RUNTIME_DIR:?run from a rootless login session}/homelab-mgmt-models
graph=$base/storage
marker=$base/.migrated
containers=(assistant-ollama-1 whisper-whisper-1)
volumes=(assistant_models whisper_encoder-cache ollama_webui-data)

die() { echo "Model storage: $*" >&2; exit 1; }
check_mount() {
    [[ $(findmnt -nro FSTYPE,FSROOT -M "$1" -S "/dev/mapper/homelab_$2") == 'ext4 /' ]] ||
        die "expected /dev/mapper/homelab_$2 mounted as ext4 at $1"
}
model_podman() {
    local config=$1
    shift
    CONTAINERS_STORAGE_CONF=$config/storage.conf CONTAINERS_CONF_OVERRIDE=$config/containers.conf \
        podman --remote=false "$@"
}
old() { model_podman "$old_base" "$@"; }
new() { model_podman "$base" "$@"; }
store_format='{{.Store.GraphDriverName}} {{.Store.GraphRoot}} {{.Store.RunRoot}} {{.Store.VolumePath}}'
image_format='{{.Id}} {{.Digest}} {{json .RepoTags}} {{json .RepoDigests}}'
volume_format='{{.Driver}} {{.Mountpoint}} {{json .Options}}'
volume_path() {
    local podman=$1 root=$2 name=$3 path info
    path=$root/volumes/$name/_data
    info=$("$podman" volume inspect -f "$volume_format" "$name")
    [[ $info == "local $path null" || $info == "local $path {}" ]] ||
        die "unexpected configuration for $name in $root: $info"
    [[ -d $path && $(realpath -e "$path") == "$path" &&
        $(findmnt -nro TARGET -T "$path") == "${root%/models/storage}" ]] ||
        die "missing or redirected volume: $path"
    printf '%s\n' "$path"
}

[[ $EUID != 0 && $XDG_RUNTIME_DIR == "/run/user/$UID" && -O $XDG_RUNTIME_DIR ]] ||
    die 'run from the rootless login session that owns both stores'
check_mount "$mount" mgmt
[[ -d $base && -O $base && ! -L $base && $(findmnt -nro TARGET -T "$base") == "$mount" ]] ||
    die "expected the user-owned model directory on $mount"
[[ ! -L $base/migrate.lock ]] || die 'unexpected migration lock symlink'
exec 9>"$base/migrate.lock"
flock -n 9 || die 'migration already running'
unset STORAGE_DRIVER STORAGE_OPTS

put_config() {
    local dest=$1 text=$2 tmp
    if [[ -e $dest || -L $dest ]]; then
        [[ -f $dest && ! -L $dest ]] && cmp -s "$dest" <<< "$text" ||
            die "unexpected content at $dest"
    else
        tmp=$(mktemp "$base/.config.XXXXXXXX")
        printf '%s\n' "$text" > "$tmp"
        mv -T -- "$tmp" "$dest"
    fi
}

check_config() {
    local dir=$1 run=$2 conf
    for conf in storage.conf containers.conf; do
        [[ -f $dir/$conf && ! -L $dir/$conf ]] || die "missing or redirected config: $dir/$conf"
    done
    grep -Fxq "graphroot = \"$dir/storage\"" "$dir/storage.conf" &&
        grep -Fxq "runroot = \"$run/storage\"" "$dir/storage.conf" &&
        grep -Fxq "tmp_dir = \"$run/tmp\"" "$dir/containers.conf" ||
        die "unexpected storage or runtime paths in $dir"
    [[ ! -L $dir/storage && ! -L $run && ! -L $run/storage && ! -L $run/tmp ]] ||
        die "redirected graphroot or runtime for $dir"
    [[ ! -e $dir/storage || $(findmnt -nro TARGET -T "$dir/storage") == "${dir%/models}" ]] ||
        die "graphroot is not on the expected filesystem for $dir"
}

verify_store() {
    local actual
    check_config "$base" "$runtime"
    actual=$(new info --format "$store_format")
    [[ $actual == "overlay $graph $runtime/storage $graph/volumes" ]] ||
        die "unexpected destination store: $actual"
}

if [[ -e $marker || -L $marker ]]; then
    [[ -f $marker && ! -L $marker ]] || die "unexpected marker at $marker"
    verify_store
    count=0
    while read -r image id; do
        [[ -n $image && $id =~ ^(sha256:)?[0-9a-f]{64}$ ]] || die "invalid record in $marker"
        [[ $(new image inspect --format '{{.Id}}' "$image") == "${id#sha256:}" ]] ||
            die "image differs from migration record: $image"
        count=$((count + 1))
    done < "$marker"
    [[ $count == "${#containers[@]}" ]] || die "incomplete migration record at $marker"
    for volume in "${volumes[@]}"; do volume_path new "$graph" "$volume" >/dev/null; done
    echo 'Model store already migrated'
    exit 0
fi

check_mount "$old_mount" vm
[[ -d $old_base && -O $old_base && ! -L $old_base && $(findmnt -nro TARGET -T "$old_base") == "$old_mount" ]] ||
    die "expected the migrated source at $old_base"
old_graph=$old_base/storage
old_runtime=$XDG_RUNTIME_DIR/homelab-models
[[ -d $old_graph && ! -L $old_graph && $(findmnt -nro TARGET -T "$old_graph") == "$old_mount" ]] ||
    die "missing or redirected source graphroot: $old_graph"
check_config "$old_base" "$old_runtime"
actual=$(old info --format "$store_format")
[[ $actual == "overlay $old_graph $old_runtime/storage $old_graph/volumes" ]] ||
    die "unexpected source store: $actual"
running=$(old ps --quiet)
[[ -z $running ]] || die 'the source model store must stay stopped'

stage=$(mktemp -d "$base/.migrate.XXXXXXXX")
trap 'rm -rf -- "$stage"' EXIT
repo=$(realpath -e -- "$(dirname -- "${BASH_SOURCE[0]}")/../..")
for container in "${containers[@]}"; do
    row=$(old container inspect --format '{{.State.Status}} {{.Image}}' "$container")
    read -r status id <<< "$row"
    [[ $status == exited || $status == created || $status == configured || $status == stopped ]] ||
        die "source container must be stopped: $container ($status)"
    # Verify the exact ref compose will use, not a tag inferred from image inspect.
    image=$(awk '$1 == "image:" { print $2 }' "$repo/apps/${container%%-*}/compose.yaml")
    [[ -n $image && $image != *[[:space:]]* ]] || die "expected one compose image for $container"
    [[ $id =~ ^(sha256:)?[0-9a-f]{64}$ && $(old image inspect --format '{{.Id}}' "$image") == "${id#sha256:}" ]] ||
        die "source reference does not resolve to the container image: $image"
    printf '%s %s\n' "$image" "${id#sha256:}" >> "$stage/verified"
done
for volume in "${volumes[@]}"; do volume_path old "$old_graph" "$volume" >/dev/null; done

# Reuse the source's overlay options, replacing only the model store paths.
for config in storage.conf containers.conf; do
    text=$(<"$old_base/$config")
    text=${text//"$old_base"/"$base"}
    text=${text//"$old_runtime"/"$runtime"}
    put_config "$base/$config" "$text"
done
verify_store
existing=$(new ps --all --quiet)
[[ -z $existing ]] || die 'destination containers were created before model migration completed'

# Recompressing exported layers can change the manifest of a digest-pinned
# image. Keep the native overlay image records, manifests, and parent layers
# verbatim; never import application containers, libpod DB, or runroot.
python3 - "$old_graph" "$stage" <<'PY'
import json
import os
import re
import sys
from pathlib import Path

source, stage = map(Path, sys.argv[1:])
image_ids = {row.split()[1] for row in (stage / "verified").read_text().splitlines()}
images = [
    image for image in json.loads((source / "overlay-images/images.json").read_text())
    if image["id"] in image_ids
]
if {image["id"] for image in images} != image_ids:
    raise SystemExit("Model storage: missing native image records")

layers = {layer["id"]: layer for layer in json.loads((source / "overlay-layers/layers.json").read_text())}
selected = {}
for image in images:
    for top in [image["layer"], *image.get("mapped-layers", [])]:
        while top and top not in selected:
            if not re.fullmatch(r"[0-9a-f]{64}", top) or top not in layers:
                raise SystemExit(f"Model storage: missing or invalid native image layer {top}")
            layer = layers[top]
            selected[top] = layer
            top = layer.get("parent")

paths = [f"overlay-images/{image}/" for image in sorted(image_ids)]
for layer in selected:
    link = (source / "overlay" / layer / "link").read_text().strip()
    if not re.fullmatch(r"[A-Z2-7]{26}", link) or os.readlink(source / "overlay/l" / link) != f"../{layer}/diff":
        raise SystemExit(f"Model storage: invalid overlay link for layer {layer}")
    paths.extend((f"overlay/{layer}/", f"overlay/l/{link}"))
    for entry in (f"overlay-layers/{layer}/", f"overlay-layers/{layer}.tar-split.gz"):
        if (source / entry).exists():
            paths.append(entry)

(stage / "paths").write_bytes(b"".join(os.fsencode(path) + b"\0" for path in paths))
(stage / "images.json").write_text(json.dumps(images))
(stage / "layers.json").write_text(json.dumps(list(selected.values())))
PY

for index in layers images; do
    dest=$graph/overlay-$index/$index.json
    # A fresh store has no index or an empty one. Do not overwrite other images.
    [[ ! -L $dest ]] || die "redirected index at $dest"
    if [[ -e $dest ]]; then
        jq -es --slurpfile expected "$stage/$index.json" '. == [] or . == [[]] or . == $expected' "$dest" >/dev/null ||
            die "unexpected existing index at $dest"
    fi
done

# Podman creates this driver marker for each store. Its bytes, not its mtime, must agree.
driver_marker=overlay/.has-mount-program
if [[ -e $old_graph/$driver_marker || -e $graph/$driver_marker ]]; then
    cmp -s "$old_graph/$driver_marker" "$graph/$driver_marker" ||
        die 'overlay mount-program settings differ between model stores'
fi

# Keep overlay xattrs and ACLs; new files inherit the destination SELinux label.
copy=(rsync -aHAXSx --numeric-ids --filter='-x security.selinux')
image_paths=(-r --from0 --no-implied-dirs --files-from="$stage/paths")
new unshare "${copy[@]}" --ignore-existing "${image_paths[@]}" "$old_graph/" "$graph/"
delta=$(new unshare "${copy[@]}" -nci --delete "${image_paths[@]}" "$old_graph/" "$graph/")
[[ -z $delta ]] || die "image files differ: $delta"
for index in layers images; do
    mv -T -- "$stage/$index.json" "$graph/overlay-$index/$index.json"
done
while read -r image id; do
    expected=$(old image inspect --format "$image_format" "$image")
    actual=$(new image inspect --format "$image_format" "$image")
    [[ $actual == "$expected" && ${actual%% *} == "$id" ]] || die "image identity differs: $image"
done < "$stage/verified"
for volume in "${volumes[@]}"; do
    source=$(volume_path old "$old_graph" "$volume")
    new volume create --ignore "$volume"
    dest=$(volume_path new "$graph" "$volume")
    new unshare "${copy[@]}" --ignore-existing "$source/" "$dest/"
    delta=$(new unshare "${copy[@]}" -nci --delete "$source/" "$dest/")
    [[ -z $delta ]] || die "volume $volume differs: $delta"
done
running=$(old ps --quiet)
[[ -z $running ]] || die 'source services started during the migration'
sync -f "$base"
mv -T -- "$stage/verified" "$marker"
sync -f "$base"
echo 'Model images and named volumes migrated and verified; no containers started'

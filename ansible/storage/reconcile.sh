#!/usr/bin/env bash
# Run after the Bluefin storage cutover, with other compute state writers stopped.
set +x
set -euo pipefail
umask 077
export LC_ALL=C
unset TF_LOG TF_LOG_CORE TF_LOG_PROVIDER TF_LOG_PATH
unset TF_CLI_ARGS TF_CLI_ARGS_version TF_CLI_ARGS_workspace_show
unset TF_CLI_ARGS_state_pull TF_CLI_ARGS_state_rm TF_CLI_ARGS_import TF_CLI_ARGS_plan

fail() { printf '%s\n' "$*" >&2; exit 1; }
v() { virsh --readonly -c qemu:///system "$@"; }

repo=$(realpath -- "$(dirname -- "${BASH_SOURCE[0]}")/../..")
[[ $# == 0 && $EUID != 0 && $(pwd -P) == "$repo/terraform/layers/03-compute" ]] ||
    fail 'Run this script without arguments as the desktop user from terraform/layers/03-compute.'

address=libvirt_volume.k3s_data
name=k3s-pvc.raw
size=34359738368
old_id=/var/lib/homelab-db/pool/$name
new_pool=homelab-dir
pool_dir=/var/tmp/homelab-libvirt
new_id=$pool_dir/$name
node=k3s-node
uuid=420e9e9a-66ad-482b-831d-be8adb02d483
vars=(-var=libvirt_uri=qemu:///system "-var=pool_name=$new_pool" "-var=node_name=$node")

jq -e '.backend | .type == "gcs" and .config.bucket == "hmx-tf-bucket" and
    .config.prefix == "terraform/homelab/rebuild/layers/03-compute"' \
    "${TF_DATA_DIR:-.terraform}/terraform.tfstate" >/dev/null ||
    fail 'Initialize the expected compute GCS backend before reconciling state.'
[[ $(tofu workspace show) == default ]] || fail 'Expected the default compute workspace.'
tofu version -json | jq -e '.provider_selections["registry.opentofu.org/dmacvicar/libvirt"] == "0.7.6"' >/dev/null ||
    fail 'Expected the pinned dmacvicar/libvirt 0.7.6 provider.'

findmnt -rn -M "$pool_dir" -S /dev/mapper/homelab_mgmt -t ext4 >/dev/null ||
    fail "$pool_dir is not mounted from the encrypted management filesystem."
# In 0.7.6 volume import passes the ID to lookup-by-key; Read sets the real
# pool, name, capacity and format, even when it is not the default pool.
v vol-dumpxml --pool "$new_pool" "$name" | python3 -c '
import sys
import xml.etree.ElementTree as ET

name, key, size = sys.argv[1:]
vol = ET.parse(sys.stdin).getroot()
capacity = vol.find("capacity")
if (vol.get("type") != "file" or vol.findtext("name") != name
        or vol.findtext("key") != key or vol.findtext("target/path") != key
        or vol.find("target/format[@type=\"raw\"]") is None
        or capacity is None or capacity.get("unit") != "bytes" or capacity.text != size):
    sys.exit("Unexpected destination volume identity, format or capacity")
' "$name" "$new_id" "$size"

[[ $(v domstate "$node") == running ]] || fail 'Start the cutover domain before reconciling state.'
check_vdb() {
    v dumpxml "$node" "$@" | python3 -c '
import sys
import xml.etree.ElementTree as ET

name, uuid, pool, volume = sys.argv[1:]
domain = ET.parse(sys.stdin).getroot()
disks = domain.findall("devices/disk/target[@dev=\"vdb\"]/..")
if domain.findtext("name") != name or domain.findtext("uuid") != uuid or len(disks) != 1:
    sys.exit("Unexpected K3s domain identity or vdb count")
disk = disks[0]
source = disk.find("source")
if (disk.get("type") != "volume" or disk.get("device") != "disk"
        or disk.find("target[@bus=\"virtio\"]") is None
        or disk.find("driver[@type=\"raw\"]") is None
        or disk.findtext("serial") != "homelab-pvc"
        or source is None or source.get("pool") != pool or source.get("volume") != volume):
    sys.exit("Unexpected K3s vdb attachment")
' "$node" "$uuid" "$new_pool" "$name"
}
check_vdb --inactive
check_vdb

# This state contains the mail archive password. Keep plaintext snapshots off
# the checkout and off temporary filesystems, on the desktop user's LUKS disk.
backup_dir=$(realpath -- "$HOME")/.homelab-pvc-reconcile
if [[ ! -e $backup_dir && ! -L $backup_dir ]]; then mkdir -m 700 -- "$backup_dir"; fi
[[ -d $backup_dir && ! -L $backup_dir && -O $backup_dir && $(stat -c %a -- "$backup_dir") == 700 ]] ||
    fail "Expected a private directory owned by this user: $backup_dir"
source_dev=$(findmnt -nro SOURCE -T "$backup_dir")
source_dev=${source_dev%%\[*}  # Btrfs adds the mounted subvolume in brackets.
[[ -b $source_dev && $(lsblk -ndo TYPE -- "$source_dev") == crypt ]] ||
    fail "State snapshot directory is not on a dm-crypt device: $backup_dir"
exec 9<"$backup_dir"
flock -n 9 || fail 'Another PVC state reconciliation is in progress.'
before=$backup_dir/before.tfstate
current=$(mktemp "$backup_dir/.state.XXXXXXXX")
trap 'rm -f -- "$current"' EXIT
pull() { tofu state pull > "$current"; }

inspect() {
    jq -er --arg node "$node" --arg uuid "$uuid" --arg name "$name" --argjson size "$size" \
        --arg old "$old_id" --arg new "$new_id" --arg pool "$new_pool" '
        def target: .module == null and .mode == "managed" and .type == "libvirt_volume" and .name == "k3s_data";
        def singleton: length == 1 and all(.[]; .index_key == null and .deposed == null and .status == null);
        [.resources[] | select(.module == null and .mode == "managed" and .type == "libvirt_domain"
            and .name == "k8s_node") | .instances[]] as $domain |
        [.resources[] | select(target) | .instances[]] as $disks |
        if .version != 4 or (.lineage | type) != "string" or .lineage == "" or (.serial | type) != "number" then
            error("Unexpected compute state format")
        elif ($domain | singleton | not) or $domain[0].attributes.id != $uuid
                or $domain[0].attributes.name != $node then
            error("Unexpected K3s domain state identity")
        elif any(.resources[] | select(.mode == "managed" and .type == "libvirt_volume" and (target | not))
                | .instances[]; .attributes.id == $old or .attributes.id == $new) then
            error("PVC volume key is bound to an unexpected resource address")
        elif ($disks | length) == 0 then "missing"
        elif ($disks | singleton | not) then error("Expected one unindexed, untainted PVC disk instance")
        else $disks[0].attributes |
            if .name != $name or .format != "raw" or .size != $size then
                error("Unexpected PVC disk attributes in state")
            elif .id == $old and .pool == "homelab-db" then "old"
            elif .id == $new and .pool == $pool then "new"
            else error("Unexpected PVC volume key or pool in state") end
        end' "$1"
}

pull
binding=$(inspect "$current")
if [[ $binding != new && ( -e $before || -L $before ) ]]; then
    [[ -f $before && ! -L $before && -O $before && $(stat -c %a -- "$before") == 600 ]] ||
        fail "Unexpected PVC state backup file: $before"
fi
if [[ $binding == old ]]; then
    if [[ -e $before ]]; then
        cmp -s -- "$current" "$before" || fail "Compute state no longer matches the saved snapshot: $before"
    else
        mv -T -- "$current" "$before"
        current=$(mktemp "$backup_dir/.state.XXXXXXXX")
    fi
    sync -f "$backup_dir"
    printf 'Saved pre-cutover compute state to %s\n' "$before"
    tofu state rm -lock-timeout=30s "$address"
    pull
    binding=$(inspect "$current")
    [[ $binding == missing ]] || fail 'The old PVC state binding was not removed as expected.'
fi
if [[ $binding == missing ]]; then
    # An interrupted invocation can continue only from its verified old binding
    # and immediately following GCS serial, never from unrelated missing state.
    [[ -f $before && $(inspect "$before") == old ]] ||
        fail "PVC binding is absent without a valid pre-cutover snapshot: $before"
    jq -e --slurpfile before "$before" \
        '.lineage == $before[0].lineage and .serial == ($before[0].serial + 1)' "$current" >/dev/null ||
        fail 'The backend has changed since the PVC state binding was removed.'
    tofu import -input=false -lock-timeout=30s "${vars[@]}" "$address" "$new_id" ||
        fail "PVC import failed. Keep the cutover disk in place and rerun this script; do not apply. Snapshot: $before"
    pull
    [[ $(inspect "$current") == new ]] || fail 'Imported PVC state does not match the destination volume.'
fi

# The protected domain stays bound. Its regular refresh reads the current vdb
# volume key from live XML; there is no domain import or apply.
tofu plan -input=false -lock-timeout=30s -detailed-exitcode "${vars[@]}" ||
    fail 'Expected a no-change compute plan. Do not apply or retire rollback storage.'

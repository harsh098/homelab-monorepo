#!/usr/bin/env bash
set -euo pipefail
v() { virsh -c qemu:///system "$@"; }
file=/var/lib/homelab-db/pool/k3s-pvc.raw
[[ $(findmnt -nro SOURCE -M /var/lib/homelab-db) == /dev/mapper/homelab_db ]]
[[ $(v vol-path --pool homelab-db k3s-pvc.raw) == "$file" ]]
[[ $(v domstate k3s-node) == running ]]
for scope in config live; do
    query=()
    if [[ $scope == config ]]; then query=(--inactive); fi
    source=$(v domblklist k3s-node "${query[@]}" | awk '$1=="vdb" {print $2}')
    if [[ -z $source ]]; then
        v attach-device k3s-node /dev/stdin "--$scope" <<XML
<disk type='volume' device='disk'>
  <driver name='qemu' type='raw' discard='unmap'/>
  <source pool='homelab-db' volume='k3s-pvc.raw'/>
  <target dev='vdb' bus='virtio'/>
  <serial>homelab-pvc</serial>
</disk>
XML
    fi
    v dumpxml k3s-node "${query[@]}" | python3 -c '
import sys, xml.etree.ElementTree as ET
root = ET.parse(sys.stdin)
disk = root.find("./devices/disk/target[@dev=\"vdb\"]/..")
if (disk is None or disk.findtext("serial") != "homelab-pvc" or
        disk.find("source").get("pool") != "homelab-db" or
        disk.find("source").get("volume") != "k3s-pvc.raw"):
    sys.exit("Unexpected vdb; refusing to touch guest storage")'
done

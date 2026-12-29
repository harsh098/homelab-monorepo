#!/usr/bin/env python3
"""Match the declared Corsair layout to Bluefin's UDisks2 and mount facts."""

import json
import os
from pathlib import Path
import subprocess
import sys


UDISKS = 'org.freedesktop.UDisks2'


def read_json(*argv):
    return json.loads(subprocess.check_output(argv, text=True))


def interface(objects, name):
    key = f'{UDISKS}.{name}'
    return {
        path: {prop: value['data'] for prop, value in interfaces[key].items()}
        for path, interfaces in objects.items() if key in interfaces
    }


def device_name(block):
    return os.fsdecode(bytes(block['Device']).rstrip(b'\0'))


def expect(actual, wanted, label):
    if actual != wanted:
        raise ValueError(f'{label}: expected {wanted!r}, found {actual!r}')


def one(items, label):
    if len(items) != 1:
        raise ValueError(f'{label}: expected one match, found {len(items)}')
    return items[0]


def map_topology(config, layout, objects, mounts):
    block = interface(objects, 'Block')
    disk = config['disk']
    device = str(Path(disk['path']).resolve(strict=True))
    disk_path = one([path for path, props in block.items() if device_name(props) == device], device)
    expect(block[disk_path]['Size'], disk['bytes'], f'{device} disk size in bytes')
    expect(interface(objects, 'PartitionTable')[disk_path]['Type'], 'gpt', f'{device} partition table')

    assignments = config['layouts'][layout]
    specs = config['partitions']
    partitions = {
        part['Number']: (path, part)
        for path, part in interface(objects, 'Partition').items() if part['Table'] == disk_path
    }
    expect(sorted(partitions), sorted(specs[role]['number'] for role in assignments),
           f'{layout} partition numbers on {device}')

    pvs = interface(objects, 'PhysicalVolume')
    vgs = interface(objects, 'VolumeGroup')
    memberships = {}
    group_paths = {}
    report = {'layout': layout, 'disk': disk['path'], 'device': device, 'groups': {}}
    for role, vg in assignments.items():
        spec = specs[role]
        path, part = partitions[spec['number']]
        label = f'{role} ({device_name(block[path])})'
        expect(part['Offset'], spec['offset_bytes'], f'{label} partition start in bytes')
        expect(part['Size'], spec['bytes'], f'{label} partition size in bytes')
        if 'partuuid' in spec:
            expect(part['UUID'].lower(), spec['partuuid'], f'{label} PARTUUID')
        if path not in pvs:
            raise ValueError(f'{label}: not an LVM physical volume')
        group_path = pvs[path]['VolumeGroup']
        if group_path not in vgs:
            raise ValueError(f'{label}: not assigned to an LVM volume group')
        group = vgs[group_path]
        expect(group['Name'], vg, f'{label} volume group')
        if vg in group_paths:
            expect(group_path, group_paths[vg], f'{vg} group identity')
        group_paths[vg] = group_path
        memberships.setdefault(vg, set()).add(path)
        entry = report['groups'].setdefault(vg, {
            'bytes': group['Size'], 'free_bytes': group['FreeSize'], 'pvs': [], 'lvs': [],
        })
        entry['pvs'].append({'device': device_name(block[path]), 'role': role})

    lvs = interface(objects, 'LogicalVolume')
    lv_devices = interface(objects, 'Block.LVM2')
    encrypted = interface(objects, 'Encrypted')
    for vg, group_path in group_paths.items():
        expect(vgs[group_path]['MissingPhysicalVolumes'], [], f'{vg} missing PVs')
        members = {path for path, pv in pvs.items() if pv['VolumeGroup'] == group_path}
        expect(sorted(members), sorted(memberships[vg]), f'{vg} PV membership')
        actual = {props['Name']: (path, props) for path, props in lvs.items()
                  if props['VolumeGroup'] == group_path}
        expected = [volume for volume in config['volumes'] if assignments[volume['partition']] == vg]
        expect(sorted(actual), sorted(volume['name'] for volume in expected), f'{vg} logical volumes')
        for volume in expected:
            name = volume['name']
            label = f'{vg}/{name}'
            lv_path, props = actual[name]
            expect(props['Size'], volume['bytes'], f'{label} size in bytes')
            backing = one([path for path, lv in lv_devices.items() if lv['LogicalVolume'] == lv_path],
                          f'{label} active block device')
            if backing not in encrypted:
                raise ValueError(f'{label}: expected an encrypted block device')
            cleartext = one([props for props in block.values() if props['CryptoBackingDevice'] == backing],
                            f'{label} unlocked mapper')
            mapper = Path(volume['mapper']).resolve(strict=True)
            expect(Path(device_name(cleartext)).resolve(strict=True), mapper, f'{label} mapper device')
            active_mounts = [
                mount for mount in volume['mounts']
                if 'layouts' not in mount or layout in mount['layouts']
            ]
            for mount in active_mounts:
                target = mount['target']
                row = one([row for row in mounts if row['target'] == target], target)
                source = Path(row['source'].split('[', 1)[0]).resolve(strict=True)
                expect(source, mapper, f'{target} backing device')
                expect(row['fstype'], 'ext4', f'{target} filesystem')
                expect(row['fsroot'], mount['root'], f'{target} filesystem root')
            report['groups'][vg]['lvs'].append({
                'name': name, 'bytes': props['Size'], 'mapper': volume['mapper'],
                'mounts': [mount['target'] for mount in active_mounts],
            })
    return report


def main():
    config = json.load(sys.stdin)
    layout = sys.argv[1]
    objects, = read_json('busctl', '--system', '--auto-start=no', '--json=short', 'call', UDISKS,
                         '/org/freedesktop/UDisks2', 'org.freedesktop.DBus.ObjectManager',
                         'GetManagedObjects')['data']
    mounts = read_json('findmnt', '--json', '--list', '--output', 'TARGET,SOURCE,FSTYPE,FSROOT')['filesystems']
    print(json.dumps(map_topology(config, layout, objects, mounts)))


if __name__ == '__main__':
    try:
        main()
    except (ValueError, KeyError, OSError, subprocess.CalledProcessError) as error:
        sys.exit(f'Storage map failed: {error}')

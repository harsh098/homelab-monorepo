# Corsair SSD Partition and Volume Group Runbooks

Use these procedures to add partitions and LVM storage to the Corsair SSD on Bluefin.

---

## Rules and Scope

- Follow the steps in exact sequence.
- Run one command at a time.
- Stop if any command returns an error or an unexpected value.
- Keep `/var/lib/homelab-mgmt` and `/var/lib/homelab-trilium` mounted during these procedures.

---

## Terminology

| Term | Meaning |
| --- | --- |
| Disk | The physical 1 TB Corsair NVMe drive (`/dev/disk/by-id/nvme-eui.6479a7abdac0063f`). |
| Partition | One contiguous byte range on the GPT partition table. |
| PV | LVM Physical Volume initialized on one partition. |
| VG | LVM Volume Group made of one or more PVs. |
| LV | LVM Logical Volume carved out of one VG. |

---

## Prerequisites

- SSH or terminal access to Bluefin as user `harsh`.
- `sudo` privileges on Bluefin.
- A current backup of your off-device data and `/etc/cryptsetup-keys.d/*.key` files.

---

## Runbook 1: Inspect the Disk and Choose Free Space

Use this runbook before every partition change.

1. Set the target disk variable in your shell.

   ```bash
   disk=/dev/disk/by-id/nvme-eui.6479a7abdac0063f
   ```

2. Verify the disk model and total byte size (`1000204886016` bytes).

   ```bash
   lsblk -b -o NAME,MODEL,START,SIZE,FSTYPE,PARTUUID "$disk"
   ```

3. List all unpartitioned gaps on the disk.

   ```bash
   sudo sfdisk --list-free "$disk"
   ```

4. List the current PVs, VGs, and LVs.

   ```bash
   sudo pvs
   sudo vgs
   sudo lvs
   ```

5. Save a backup of the current GPT partition table to your home directory.

   ```bash
   sudo sfdisk --dump "$disk" > "$HOME/corsair-gpt.backup"
   ```

6. Choose the next unused partition number from Step 2 (for example, `4`).
7. Choose one `Start` sector from Step 3 that has enough space for your new partition.
   - Example: The largest gap at the end of the disk starts at sector `865138688` (519 GiB free).
8. Set shell variables for the new partition number, start sector, size, and label.

   ```bash
   part_num=4
   start_sector=865138688
   part_size="+64G"
   part_label="vm-pv"
   ```

---

## Runbook 2: Create a Partition and Initialize a PV

WARNING: Writing an incorrect partition number or start sector can destroy existing data. Always preview the GPT change first.

1. Preview the new GPT layout in memory without writing to the disk.

   ```bash
   sudo sgdisk --pretend \
     --new="${part_num}:${start_sector}:${part_size}" \
     --typecode="${part_num}:8e00" \
     --change-name="${part_num}:${part_label}" \
     --print "$disk"
   ```

2. Check the preview output carefully.
   - Confirm that partitions `1`, `2`, and `3` have identical start sectors, sizes, and types.
   - Confirm that the new partition uses type `8E00` (`Linux LVM`).
   - Stop here if any existing partition changed.

3. Write the new partition to the disk.

   ```bash
   sudo sgdisk \
     --new="${part_num}:${start_sector}:${part_size}" \
     --typecode="${part_num}:8e00" \
     --change-name="${part_num}:${part_label}" \
     "$disk"
   ```

4. Wait for udev to create the new device link.

   ```bash
   sudo udevadm settle
   ```

5. Verify that the kernel sees the new partition.

   ```bash
   pv_dev="${disk}-part${part_num}"
   lsblk -b -o NAME,START,SIZE,FSTYPE,PARTUUID "$pv_dev"
   ```

6. If `lsblk` reports that the partition device does not exist, update the kernel table for that partition only.

   ```bash
   sudo partx --add --nr "$part_num" "$disk"
   sudo udevadm settle
   lsblk -b -o NAME,START,SIZE,FSTYPE,PARTUUID "$pv_dev"
   ```

7. Verify that the new partition contains no filesystem or LVM signature.

   ```bash
   sudo wipefs --no-act "$pv_dev"
   ```

   - Stop immediately if `wipefs` shows any existing signature.

8. Initialize the new partition as an LVM PV.

   ```bash
   sudo pvcreate "$pv_dev"
   ```

9. Confirm that the new PV appears with no VG assigned.

   ```bash
   sudo pvs "$pv_dev"
   ```

---

## Runbook 3: Create a New VG or Extend an Existing VG

Use **Option A** to create a separate VG (for example, `vg_vm`).
Use **Option B** to add capacity to an existing VG (for example, `vg_db`).

### Option A: Create a New VG

1. Set the new VG name.

   ```bash
   vg_name=vg_vm
   ```

2. Confirm that the VG name does not already exist.

   ```bash
   sudo vgs "$vg_name"
   ```

   - Continue only if this command reports `Volume group "vg_vm" not found`.

3. Create the new VG on the new PV.

   ```bash
   sudo vgcreate "$vg_name" "$pv_dev"
   ```

4. Verify the new VG and PV size.

   ```bash
   sudo vgs "$vg_name"
   sudo pvs "$pv_dev"
   ```

### Option B: Extend an Existing VG

1. Set the existing VG name.

   ```bash
   vg_name=vg_db
   ```

2. Back up the VG metadata before you modify it.

   ```bash
   sudo vgcfgbackup "$vg_name"
   ```

3. Add the new PV to the existing VG.

   ```bash
   sudo vgextend "$vg_name" "$pv_dev"
   ```

4. Verify that the VG now contains both PVs and shows the added free space.

   ```bash
   sudo vgs "$vg_name"
   sudo pvs -S "vg_name=$vg_name"
   ```

---

## Runbook 4: Add an Encrypted LV and Mount It (Optional)

Run this procedure only when you want an encrypted ext4 filesystem inside the VG. Stop if you only want raw empty VG space.

1. Set the LV, mapper, keyfile, and mount variables.

   ```bash
   lv_name=vm_pool
   lv_size="32G"
   map_name=homelab_vm_pool
   mount_dir=/var/lib/homelab-vm-pool
   key_file="/etc/cryptsetup-keys.d/${map_name}.key"
   ```

2. Confirm that the LV, mapper, keyfile, and mount directory do not exist.

   ```bash
   test ! -e "/dev/${vg_name}/${lv_name}"
   test ! -e "/dev/mapper/${map_name}"
   sudo test ! -e "$key_file"
   test ! -e "$mount_dir"
   ```

3. Create the LV.

   ```bash
   sudo lvcreate -L "$lv_size" -n "$lv_name" "$vg_name"
   ```

4. Create a root-only 64-byte random unlock key and apply its SELinux label.

   ```bash
   sudo install -d -m 0700 /etc/cryptsetup-keys.d
   sudo sh -c "umask 077 && head -c 64 /dev/urandom > '$key_file'"
   sudo restorecon "$key_file"
   ```

   WARNING: Save a secure off-device copy of `"$key_file"`. If you lose the system SSD and have no key backup, you cannot unlock this LV.

5. Format the LV with LUKS2 encryption.

   ```bash
   sudo cryptsetup luksFormat --batch-mode --type luks2 --key-file "$key_file" "/dev/${vg_name}/${lv_name}"
   ```

6. Open the encrypted LV.

   ```bash
   sudo cryptsetup open --allow-discards --key-file "$key_file" "/dev/${vg_name}/${lv_name}" "$map_name"
   ```

7. Format the unlocked mapper device as ext4.

   ```bash
   sudo mkfs.ext4 -m 1 -L "$map_name" "/dev/mapper/${map_name}"
   ```

8. Record the LUKS UUID and add it to `/etc/crypttab`.

   ```bash
   luks_uuid=$(sudo cryptsetup luksUUID "/dev/${vg_name}/${lv_name}")
   printf '\n%s UUID=%s %s luks,discard,nofail\n' "$map_name" "$luks_uuid" "$key_file" | sudo tee -a /etc/crypttab
   ```

9. Create the mount directory, add the `/etc/fstab` line, and mount the filesystem.

   ```bash
   sudo install -d -m 0755 "$mount_dir"
   printf '\n/dev/mapper/%s %s ext4 defaults,nofail,x-systemd.device-timeout=90s 0 2\n' "$map_name" "$mount_dir" | sudo tee -a /etc/fstab
   sudo systemctl daemon-reload
   sudo mount "$mount_dir"
   ```

10. Verify the active mount and permissions.

    ```bash
    findmnt -M "$mount_dir" -o SOURCE,TARGET,FSTYPE
    ```

---

## Runbook 5: Record the Change in Ansible IaC and Verify

Always update `ansible/storage/layouts.yml` after you change partitions, VGs, or LVs.

1. Read the exact byte offset, byte size, and `PARTUUID` of the new partition.

   ```bash
   lsblk -b -o NAME,START,SIZE,PARTUUID "$pv_dev"
   ```

2. Compute `offset_bytes` by multiplying `START` by `512`.

   ```bash
   python3 -c 'start = int(input("START sector: ")); print("offset_bytes:", start * 512)'
   ```

3. Read the exact LV byte size if you ran Runbook 4.

   ```bash
   lsblk -b -o NAME,SIZE "/dev/${vg_name}/${lv_name}"
   ```

4. Open `ansible/storage/layouts.yml` and add the new partition entry under `partitions:`.
   - Use an unused role key (for example, `virtual_machines:` for a new `vg_vm`, or `database_extra:` for a second `vg_db` PV).
   - Enter the exact `number`, `vg`, `offset_bytes`, `bytes`, and lowercase `partuuid`.

5. If you created a new LV in Runbook 4, add it under `volumes:` in `ansible/storage/layouts.yml`.
   - Set `partition` to the role key from Step 4.
   - Set `name`, `mapper`, `bytes`, and `mounts`.

6. Run the read-only Ansible topology check.

   ```bash
   ansible-playbook -i ansible/inventory.ini ansible/storage-map.yml --check
   ```

7. Confirm that `storage-map.yml` completes with `failed=0` and prints the updated VG and LV summary.

8. Update the knowledge graph and commit only your changed files.

   ```bash
   graphify update .
   ```

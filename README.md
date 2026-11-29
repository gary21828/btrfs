# btrfs-setup

Interactive bash script that partitions a disk, formats it with a 1 GiB EFI System Partition + Btrfs, creates a standard set of Btrfs subvolumes, and mounts them for a NixOS (or similar) installation.

**WARNING: This script will completely erase the selected disk.**

## Layout produced

```
Disk (GPT)
├── Partition 1: EFI (1 GiB, FAT32) → /boot
└── Partition 2: Btrfs
    ├── @root → /
    ├── @home → /home
    ├── @nix  → /nix
    └── @log  → /var/log
```

Mount options default to `compress=zstd,noatime` (configurable).

## Requirements

- Bash 4.4+
- Root privileges
- UEFI boot (can be overridden)
- Tools: `parted`, `mkfs.fat`, `mkfs.btrfs`, `btrfs`, `mount`, `umount`, `lsblk`, `findmnt`, `readlink`, `tr`

## Usage

```bash
chmod +x btrfs-setup.sh
./btrfs-setup.sh /dev/nvme0n1   # or /dev/sda, /dev/disk/by-id/..., etc.
```

You will be shown the disk details and must type `YES` (or the value of `CONFIRM_WORD`) to proceed.

After the script finishes, the filesystems are mounted under `$DEST` (default `/mnt`) and you can continue with your installer, for example:

```bash
nixos-generate-config --root /mnt
# edit /mnt/etc/nixos/configuration.nix
nixos-install
```

## Configuration

Override defaults with environment variables:

| Variable          | Default                  | Description                                      |
|-------------------|--------------------------|--------------------------------------------------|
| `DEST`            | `/mnt`                   | Staging mount point                              |
| `EFI_START`       | `1MiB`                   | Start of EFI partition                           |
| `EFI_END`         | `1025MiB`                | End of EFI / start of Btrfs                      |
| `EFI_LABEL`       | `BOOT`                   | FAT32 volume label                               |
| `BTRFS_LABEL`     | `nixos`                  | Btrfs filesystem label                           |
| `BTRFS_OPTS`      | `compress=zstd,noatime`  | Extra Btrfs mount options (do **not** include `subvol=`) |
| `CONFIRM_WORD`    | `YES`                    | String that must be typed to confirm             |
| `SKIP_UEFI_CHECK` | `0`                      | Set to `1` to skip the UEFI check                |

Example:

```bash
DEST=/mnt/install EFI_END=2049MiB BTRFS_OPTS="compress=zstd:3,noatime" ./btrfs-setup.sh /dev/nvme0n1
```

## Safety features

- Requires explicit confirmation
- Refuses to run on a partition (must be a whole disk)
- Refuses if the disk (or any of its partitions) is mounted
- Refuses if `DEST` is `/`, already a mount point, or non-empty
- Refuses if `BTRFS_OPTS` contains `subvol=`
- Automatic cleanup of partial mounts on error or interrupt
- Final verification that the expected subvolumes are mounted

## License

Use at your own risk. This script is provided as-is with no warranty.

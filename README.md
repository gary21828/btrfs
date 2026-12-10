# btrfs-setup

Interactive bash script that partitions a disk, formats it with a 1 GiB EFI System Partition + Btrfs, creates a standard set of Btrfs subvolumes, and mounts them for a NixOS (or similar) installation.

**WARNING: This script will completely erase the selected disk.**

## Default layout

```
Disk (GPT)
├── Partition 1: EFI (1 GiB, FAT32) → /boot
└── Partition 2: Btrfs
    ├── @root → /
    ├── @home → /home
    ├── @nix  → /nix
    └── @log  → /var/log
```

Btrfs mount options default to `compress=zstd,noatime` (configurable). The EFI partition is mounted with `umask=0077`. Configure swap separately if needed.

## Requirements

- Bash 4.4+
- Root privileges
- UEFI boot (the check can be overridden)
- `util-linux` (including `sfdisk`), `dosfstools`, `btrfs-progs`, GNU coreutils, and GNU findutils
- On NixOS, `nixos-generate-config` and `awk`

## Usage

```bash
sudo bash btrfs-setup.sh /dev/nvme0n1   # or /dev/sda, /dev/disk/by-id/..., etc.
```

You will be shown the disk details and must type `YES` (or the value of `CONFIRM_WORD`) to proceed.

After setup, the filesystems are mounted under `$DEST` (default `/mnt`). When run from the NixOS installer, the script generates the configuration under `$DEST/etc/nixos` and imports `filesystem-layout.nix`. That module uses filesystem UUIDs and preserves the mount options for reboot.

Review and edit `/mnt/etc/nixos/configuration.nix`, then run `sudo nixos-install`. If you set `DEST` to a different directory, pass `--root` with that directory to `nixos-install`.

## Configuration

Override defaults with environment variables:

| Variable          | Default                  | Description                                      |
|-------------------|--------------------------|--------------------------------------------------|
| `DEST`            | `/mnt`                   | Absolute staging path. On NixOS, use ASCII letters, digits, or `_./+-`. |
| `EFI_START`       | `1MiB`                   | Start of the EFI partition, as an integer MiB offset from the start of the disk |
| `EFI_END`         | `1025MiB`                | End of the EFI partition and start of Btrfs, as an integer MiB offset |
| `EFI_LABEL`       | `BOOT`                   | FAT32 volume label                               |
| `BTRFS_LABEL`     | `nixos`                  | Btrfs filesystem label                           |
| `BTRFS_OPTS`      | `compress=zstd,noatime`  | Comma-separated Btrfs mount options. Set to an empty string for filesystem defaults. The script sets the subvolume. |
| `CONFIRM_WORD`    | `YES`                    | String that must be typed to confirm             |
| `SKIP_UEFI_CHECK` | `0`                      | Set to `1` to skip the UEFI check                |

To customize the EFI size and compression level, pass the overrides through `sudo`.

```bash
sudo env DEST=/mnt/install EFI_END=2049MiB BTRFS_OPTS="compress=zstd:3,noatime" \
  bash btrfs-setup.sh /dev/nvme0n1
```

## Safety features

- Requires explicit confirmation
- Requires a whole disk and checks for read-only devices, active mounts, swap, and storage layers using the disk
- Requires `DEST` to resolve to an empty, unmounted directory or a path that can be created
- Verifies the new partitions by GPT UUID before formatting
- Attempts to unmount filesystems it mounted if setup fails or is interrupted
- Verifies the expected Btrfs subvolumes and EFI mount before reporting success

## License

Use at your own risk. This script is provided as-is with no warranty. See [LICENSE](LICENSE).

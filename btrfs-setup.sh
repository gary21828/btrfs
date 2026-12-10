#!/usr/bin/env bash
# btrfs-setup.sh
# Automates the partitioning + subvolume + mount steps for a Btrfs install.
# WARNING: This will completely erase the selected disk.
#
# Configurable through environment variables (defaults in parentheses):
#   DEST (/mnt)              staging mount point
#   EFI_START (1MiB)         start of the EFI partition
#   EFI_END (1025MiB)        end of the EFI partition / start of Btrfs
#   EFI_LABEL (BOOT)         FAT32 volume label
#   BTRFS_LABEL (nixos)      Btrfs filesystem label
#   BTRFS_OPTS (compress=zstd,noatime)  extra Btrfs mount options
#   CONFIRM_WORD (YES)       confirmation token
#   SKIP_UEFI_CHECK (0)      set to 1 to bypass the UEFI firmware check
#
# When run on NixOS, nixos-generate-config is invoked for DEST and the generated
# hardware-configuration.nix gets compress=zstd,noatime added to every Btrfs
# subvolume mount.

set -Eeuo pipefail

# --- Error handling ---------------------------------------------------------
die() { printf 'Error: %s\n' "$*" >&2; exit 1; }

on_error() {
  local status=$?
  printf '\nERROR: command failed (exit %d) at line %s: %s\n' \
    "$status" "$1" "$BASH_COMMAND" >&2
  exit "$status"
}
trap 'on_error "$LINENO"' ERR

MOUNTED_PATHS=()
rollback() {
  (( ${#MOUNTED_PATHS[@]} )) || return 0
  printf '\nCleaning up partial mounts...\n' >&2
  local i
  for (( i = ${#MOUNTED_PATHS[@]} - 1; i >= 0; i-- )); do
    umount "${MOUNTED_PATHS[i]}" >/dev/null 2>&1 || true
  done
  MOUNTED_PATHS=()
}

on_exit() {
  local status=$?
  if (( status != 0 )) && (( ${#MOUNTED_PATHS[@]} )); then
    rollback
    printf 'Partial mounts were cleaned up. The target disk may already have been repartitioned or formatted.\n' >&2
  fi
}
trap on_exit EXIT
trap 'printf "\nInterrupted by user.\n" >&2; exit 130' INT
trap 'printf "\nTerminated.\n" >&2; exit 143' TERM

# --- Configuration ----------------------------------------------------------
DEST="${DEST:-/mnt}"
EFI_START="${EFI_START:-1MiB}"
EFI_END="${EFI_END:-1025MiB}"
EFI_LABEL="${EFI_LABEL:-BOOT}"
BTRFS_LABEL="${BTRFS_LABEL:-nixos}"
BTRFS_OPTS="${BTRFS_OPTS:-compress=zstd,noatime}"
CONFIRM_WORD="${CONFIRM_WORD:-YES}"
SKIP_UEFI_CHECK="${SKIP_UEFI_CHECK:-0}"

if (( BASH_VERSINFO[0] < 4 || (BASH_VERSINFO[0] == 4 && BASH_VERSINFO[1] < 4) )); then
  die "Bash 4.4 or newer is required."
fi
[[ "$DEST" == /* ]] || die "DEST must be an absolute path."
[[ "$DEST" != "/" ]] || die "DEST must not be / (would mount over the running system)."
[[ "$BTRFS_OPTS" != *"subvol="* ]] || die "BTRFS_OPTS must not contain 'subvol=' (it is added automatically)."

# DEST must not exist, or must be an empty directory (and not a mount point).
if [[ -e "$DEST" ]]; then
  [[ -d "$DEST" ]] || die "DEST exists but is not a directory: $DEST"
  if mountpoint -q "$DEST" 2>/dev/null; then
    die "DEST is already a mount point: $DEST"
  fi
  if [[ -n "$(find "$DEST" -mindepth 1 -maxdepth 1 -print -quit 2>/dev/null)" ]]; then
    die "DEST is not empty: $DEST"
  fi
fi

# --- Preflight checks -------------------------------------------------------
[[ $EUID -eq 0 ]] || die "This script must be run as root."

if [[ "$SKIP_UEFI_CHECK" != 1 && ! -d /sys/firmware/efi ]]; then
  die "Not booted in UEFI mode (set SKIP_UEFI_CHECK=1 to override)."
fi

if [[ $# -ne 1 ]]; then
  printf 'Usage: %s /dev/disk\n' "$0" >&2
  printf 'Example: %s /dev/nvme0n1\n' "$0" >&2
  printf 'Example: %s /dev/sda\n' "$0" >&2
  exit 1
fi

# Resolve symlinks (e.g. /dev/disk/by-id/...) to the underlying block device.
DISK="$(readlink -f -- "$1")"
[[ -b "$DISK" ]] || die "$DISK is not a block device."

# Never touch a partition or a disk whose partitions are in use.
[[ ! -e "/sys/class/block/${DISK##*/}/partition" ]] || die "$DISK is a partition, not a whole disk."
if [[ -n "$(lsblk -n -o MOUNTPOINT "$DISK" | tr -d '[:space:]')" ]]; then
  die "$DISK (or one of its partitions) is mounted or in use. Unmount it first."
fi

REQUIRED_CMDS=(parted mkfs.fat mkfs.btrfs btrfs mount umount lsblk findmnt readlink tr)
missing=""
for cmd in "${REQUIRED_CMDS[@]}"; do
  command -v "$cmd" >/dev/null 2>&1 || missing+="$cmd "
done
[[ -z "$missing" ]] || die "Missing required command(s): ${missing% }"

# --- Confirmation -----------------------------------------------------------
printf '=== WARNING ===\n'
printf 'This will COMPLETELY ERASE %s and create a new GPT layout:\n' "$DISK"
printf '  - EFI (FAT32) %s..%s → %s/boot\n' "$EFI_START" "$EFI_END" "$DEST"
printf '  - Rest of disk Btrfs with subvolumes:\n'
printf '      @root → /\n'
printf '      @home → /home\n'
printf '      @nix  → /nix\n'
printf '      @log  → /var/log\n'
printf '\n'
lsblk -o NAME,SIZE,TYPE,FSTYPE,MODEL "$DISK" || true
printf '\n'
confirm=""
read -rp "Type $CONFIRM_WORD to continue: " confirm || die "No confirmation received."
[[ "$confirm" == "$CONFIRM_WORD" ]] || { printf 'Aborted.\n'; exit 1; }

# --- Partitioning -----------------------------------------------------------
# A single --script invocation avoids parted's interactive "destroy label?"
# prompt, which otherwise hangs or fails on a re-run with an existing label.
printf '=== Creating GPT partition table ===\n'
parted --script "$DISK" -- \
  mklabel gpt \
  mkpart ESP fat32 "$EFI_START" "$EFI_END" \
  set 1 esp on \
  mkpart primary "$EFI_END" 100%
udevadm settle >/dev/null 2>&1 || true

# Discover the actual partition device names from the kernel instead of
# guessing a suffix: this works for sda, nvme0n1, mmcblk0, loop0, ...
# Use -l (list format) so lsblk does not emit tree characters (├─, └─, etc.).
detect_partitions() {
  local base="${DISK%/*}" i
  local -a parts=()
  for (( i = 0; i < 10; i++ )); do
    # -l = list format (no tree). Strip any residual tree chars just in case.
    mapfile -t parts < <(lsblk -n -l -o NAME "$DISK" 2>/dev/null | tail -n +2 | sed 's/^[\u251c\u2514\u2500| ]*//')
    if (( ${#parts[@]} >= 2 )); then
      BOOT="${base}/${parts[0]}"
      ROOT="${base}/${parts[1]}"
      # Sanity: both must be block devices
      if [[ -b "$BOOT" && -b "$ROOT" ]]; then
        return 0
      fi
    fi
    sleep 1
  done
  die "Could not detect the new partitions on $DISK (kernel did not re-read the table)."
}
detect_partitions

# --- Formatting -------------------------------------------------------------
printf '=== Formatting ===\n'
mkfs.fat -F 32 -n "$EFI_LABEL" "$BOOT"
mkfs.btrfs -f -L "$BTRFS_LABEL" "$ROOT"

# --- Subvolumes -------------------------------------------------------------
printf '=== Creating Btrfs subvolumes ===\n'
# Mount the top-level subvolume (no subvol=) so we can create the named ones.
# On a freshly formatted Btrfs only the top-level (subvolid 5) exists.
top_opts="${BTRFS_OPTS:-defaults}"
mkdir -p "$DEST"
mount -o "$top_opts" "$ROOT" "$DEST"
MOUNTED_PATHS+=("$DEST")

btrfs subvolume create "$DEST/@root"
btrfs subvolume create "$DEST/@home"
btrfs subvolume create "$DEST/@nix"
btrfs subvolume create "$DEST/@log"
btrfs subvolume list "$DEST"

umount "$DEST"
MOUNTED_PATHS=()
# Double-check that the temporary top-level mount is really gone before
# remounting the individual subvolumes.
if mountpoint -q "$DEST"; then
  die "Failed to unmount $DEST after creating the subvolumes."
fi

# --- Mounting ---------------------------------------------------------------
printf '=== Mounting subvolumes ===\n'
mount_subvol() {
  # Declare each variable in its own 'local' statement. With 'set -u', bash
  # expands the right-hand sides of a 'local' declaration before performing
  # its assignments, so referring to ${subvol} in the same 'local' statement
  # that declares it raises "unbound variable".
  local subvol="$1"
  local target="$2"
  local opts="subvol=${subvol}"
  [[ -z "$BTRFS_OPTS" ]] || opts="${BTRFS_OPTS},${opts}"
  mount -o "$opts" "$ROOT" "$target"
  MOUNTED_PATHS+=("$target")
}

# Now that the subvolumes exist, mount @root as the root of DEST.
root_opts="subvol=@root"
[[ -z "$BTRFS_OPTS" ]] || root_opts="${BTRFS_OPTS},subvol=@root"
mount -o "$root_opts" "$ROOT" "$DEST"
MOUNTED_PATHS+=("$DEST")
mkdir -p "$DEST"/{home,nix,boot,var/log}

mount_subvol @home "$DEST/home"
mount_subvol @nix "$DEST/nix"
mount_subvol @log "$DEST/var/log"
mount "$BOOT" "$DEST/boot"
MOUNTED_PATHS+=("$DEST/boot")

# --- Verify the final layout ------------------------------------------------
verify_layout() {
  local subvol target opts source
  while IFS='|' read -r subvol target; do
    [[ -n "$subvol" ]] || continue
    opts="$(findmnt -n -o OPTIONS -T "$target")"
    # Kernels may render the option as 'subvol=@root' or 'subvol=/@root'.
    if [[ "$opts" != *"subvol=${subvol}"* && "$opts" != *"subvol=/${subvol}"* ]]; then
      die "Verification failed: $target is not using subvol=${subvol}."
    fi
  done <<EOF
@root|$DEST
@home|$DEST/home
@nix|$DEST/nix
@log|$DEST/var/log
EOF
  source="$(findmnt -n -o SOURCE -T "$DEST/boot")"
  [[ "$source" == "$BOOT" ]] || die "Verification failed: $DEST/boot is not mounted from $BOOT."
}
verify_layout

# --- NixOS configuration (optional) -----------------------------------------
# On NixOS (including the live ISO), generate the configuration for the mounted
# target and make sure every Btrfs subvolume is mounted with compress=zstd and
# noatime on boot. No swap partition is created; use zram
# (zramSwap.enable = true) in configuration.nix if swap is needed.
NIXOS_CONFIGURED=0
if [[ -e /etc/NIXOS ]]; then
  printf '=== Generating NixOS configuration ===\n'
  command -v nixos-generate-config >/dev/null 2>&1 \
    || die "nixos-generate-config not found, but this system looks like NixOS."

  # The script already requires root, so sudo is only a fallback.
  if [[ $EUID -eq 0 ]]; then
    nixos-generate-config --root "$DEST"
  else
    sudo nixos-generate-config --root "$DEST"
  fi

  hw_config="$DEST/etc/nixos/hardware-configuration.nix"
  if [[ -f "$hw_config" ]]; then
    printf 'Adding compress=zstd and noatime to Btrfs mounts in %s\n' "$hw_config"
    hw_tmp="$(mktemp "${hw_config}.XXXXXX")"
    if ! awk '
      function addopt(line, opt) {
        if (index(line, "\"" opt "\"")) return line
        sub(/[[:space:]]*\]/, " \"" opt "\" ]", line)
        return line
      }
      /^[[:space:]]*fileSystems\./ { inblock = 1; is_btrfs = 0 }
      inblock && /fsType[[:space:]]*=[[:space:]]*"btrfs"/ { is_btrfs = 1 }
      inblock && is_btrfs && /options[[:space:]]*=/ {
        line = addopt($0, "compress=zstd")
        line = addopt(line, "noatime")
        print line
        next
      }
      inblock && /^[[:space:]]*};[[:space:]]*$/ { inblock = 0; is_btrfs = 0 }
      { print }
    ' "$hw_config" > "$hw_tmp"; then
      rm -f -- "$hw_tmp"
      die "Failed to update $hw_config."
    fi
    mv -- "$hw_tmp" "$hw_config"

    # Verify that every Btrfs fileSystems entry carries both options.
    if ! awk '
      /^[[:space:]]*fileSystems\./ { inblock = 1; is_btrfs = 0; saw_opts = 0; ok = 0 }
      inblock && /fsType[[:space:]]*=[[:space:]]*"btrfs"/ { is_btrfs = 1 }
      inblock && is_btrfs && /options[[:space:]]*=/ {
        saw_opts = 1
        if ($0 ~ /"compress=zstd"/ && $0 ~ /"noatime"/) ok = 1
      }
      inblock && /^[[:space:]]*};[[:space:]]*$/ {
        if (is_btrfs && (!saw_opts || !ok)) missing++
        inblock = 0; is_btrfs = 0
      }
      END { exit (missing ? 1 : 0) }
    ' "$hw_config"; then
      die "Verification failed: not every Btrfs mount has compress=zstd,noatime."
    fi
    NIXOS_CONFIGURED=1
  else
    printf 'Warning: %s was not created; skipping mount option update.\n' \
      "$hw_config" >&2
  fi
fi

printf '=== Final layout ===\n'
findmnt -R "$DEST"

printf '\n'
printf 'Done. The filesystems are mounted under %s.\n' "$DEST"
if [[ "$NIXOS_CONFIGURED" -eq 1 ]]; then
  printf 'NixOS configuration generated under %s/etc/nixos.\n' "$DEST"
else
  printf 'You can now continue with your installer (e.g. nixos-generate-config --root %s).\n' "$DEST"
fi

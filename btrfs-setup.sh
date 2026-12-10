#!/usr/bin/env bash
# Prepare a whole disk for a UEFI NixOS install. The selected disk is erased.
# Usage: sudo bash btrfs-setup.sh /dev/disk/by-id/<disk>
# Environment overrides (defaults): DEST=/mnt, EFI_START=1MiB, EFI_END=1025MiB,
# EFI_LABEL=BOOT, BTRFS_LABEL=nixos, BTRFS_OPTS=compress=zstd,noatime,
# CONFIRM_WORD=YES, SKIP_UEFI_CHECK=0. EFI boundaries are integer MiB offsets.
# An empty BTRFS_OPTS uses filesystem defaults. No swap partition is created.
set -Eeuo pipefail
export LC_ALL=C

die() { printf 'Error: %s\n' "$*" >&2; exit 1; }

mounted=()
destructive=0
config_tmp=
cleanup() {
  local status=$? idx
  if (( status == 0 )); then return; fi
  if [[ -n $config_tmp ]]; then rm -f -- "$config_tmp" || true; fi
  for (( idx=${#mounted[@]} - 1; idx >= 0; idx-- )); do
    umount -- "${mounted[idx]}" ||
      printf 'Could not unmount %s. Check it manually.\n' "${mounted[idx]}" >&2
  done
  if (( destructive )); then
    printf 'Setup failed after disk changes began. The previous layout may be gone.\n' >&2
  fi
}
trap cleanup EXIT
trap 'printf "Command failed at line %s (exit %s).\n" "$LINENO" "$?" >&2' ERR
trap 'exit 130' INT
trap 'exit 143' TERM

usage() { printf 'Usage: %s /dev/disk\n' "${0##*/}"; }
if [[ $# == 1 && $1 == --help ]]; then usage; exit 0; fi
[[ $# == 1 ]] || { usage >&2; exit 1; }
(( EUID == 0 )) || die 'Run this script as root.'
[[ ${SKIP_UEFI_CHECK:-0} == 1 || -d /sys/firmware/efi ]] ||
  die 'Boot the installer in UEFI mode or explicitly set SKIP_UEFI_CHECK=1.'

DEST=${DEST:-/mnt}
EFI_START=${EFI_START:-1MiB}
EFI_END=${EFI_END:-1025MiB}
EFI_LABEL=${EFI_LABEL:-BOOT}
BTRFS_LABEL=${BTRFS_LABEL:-nixos}
BTRFS_OPTS=${BTRFS_OPTS-compress=zstd,noatime}
CONFIRM_WORD=${CONFIRM_WORD:-YES}

subvols=(@root @home @nix @log)
paths=(/ /home /nix /var/log)
options=()
commands=(realpath find mountpoint lsblk blockdev flock sfdisk blkid
          mkfs.fat mkfs.btrfs btrfs mkdir mount umount findmnt sleep)
if [[ -e /etc/NIXOS ]]; then commands+=(nixos-generate-config awk mktemp chmod mv rm); fi
missing=()
for cmd in "${commands[@]}"; do
  command -v "$cmd" >/dev/null || missing+=("$cmd")
done
(( ${#missing[@]} == 0 )) || die "Missing required commands: ${missing[*]}"

[[ $DEST == /* ]] || die 'DEST must be an absolute path.'
DEST=$(realpath -m -- "$DEST")
[[ $DEST != / ]] || die 'DEST resolves to /.'
if [[ -e /etc/NIXOS && ! $DEST =~ ^/[A-Za-z0-9_./+-]+$ ]]; then
  die 'Use a DEST path without spaces or shell metacharacters with nixos-generate-config.'
fi
check_destination() {
  local entry status=0
  [[ -e $DEST ]] || return 0
  [[ -d $DEST ]] || die "DEST is not a directory: $DEST"
  mountpoint -q -- "$DEST" || status=$?
  [[ $status == 32 ]] || die "DEST is mounted or could not be checked: $DEST"
  entry=$(find "$DEST" -mindepth 1 -maxdepth 1 -printf x -quit)
  [[ -z $entry ]] || die "DEST is not empty: $DEST"
}

if [[ -n $BTRFS_OPTS ]]; then
  option_pattern='^[A-Za-z0-9_.:/=+-]+(,[A-Za-z0-9_.:/=+-]+)*$'
  [[ $BTRFS_OPTS =~ $option_pattern ]] || die 'Invalid BTRFS_OPTS list.'
  IFS=, read -r -a options <<< "$BTRFS_OPTS"
  for option in "${options[@]}"; do
    case ${option%%=*} in
      subvol|subvolid|device|ro|bind|rbind|move|remount|loop|offset|sizelimit)
        die "BTRFS_OPTS cannot include $option." ;;
    esac
  done
fi

fat_label_pattern='^[[:print:]]{1,11}$'
[[ $EFI_LABEL =~ $fat_label_pattern && $EFI_LABEL != ' '* ]] ||
  die 'EFI_LABEL must be a valid FAT label of up to 11 ASCII bytes.'
case $EFI_LABEL in
  *['"*+.,/:;<=>?[]\|']*) die 'EFI_LABEL contains a character forbidden by FAT.' ;;
esac
[[ ${#BTRFS_LABEL} -le 255 && $BTRFS_LABEL != */* && $BTRFS_LABEL != *[[:cntrl:]]* ]] ||
  die 'BTRFS_LABEL must be at most 255 bytes and contain no slash or control character.'

DISK=$(realpath -e -- "$1")
[[ -b $DISK ]] || die "Not a block device: $DISK"
disk_info=$(lsblk -dnro KNAME,TYPE -- "$DISK")
read -r disk_name disk_type <<< "$disk_info"
[[ $disk_type == disk || $disk_type == loop ]] || die "Select a whole disk: $DISK"
disk_sys=$(realpath -e -- "/sys/class/block/$disk_name")
disk_sequence=
if [[ -r $disk_sys/diskseq ]]; then disk_sequence=$(<"$disk_sys/diskseq"); fi

check_disk() {
  local used node holder fs
  [[ -b $DISK && -d $disk_sys ]] || die "Disk disappeared: $DISK"
  [[ $(lsblk -dnro KNAME,TYPE -- "$DISK") == "$disk_info" ]] ||
    die "Disk identity changed: $DISK"
  if [[ -n $disk_sequence ]]; then
    [[ $(<"$disk_sys/diskseq") == "$disk_sequence" ]] || die "Disk was replaced: $DISK"
  fi
  [[ $(blockdev --getro "$DISK") == 0 ]] || die "Disk is read-only: $DISK"
  used=$(lsblk -nr -o MOUNTPOINTS -- "$DISK")
  [[ -z ${used//[[:space:]]/} ]] || die "Disk or a child is mounted or used as swap: $DISK"
  for node in "$disk_sys" "$disk_sys"/*; do
    [[ $node == "$disk_sys" || -f $node/partition ]] || continue
    for holder in "$node"/holders/*; do
      [[ ! -e $holder ]] || die "${node##*/} is in use by ${holder##*/}."
    done
    for fs in /sys/fs/btrfs/*; do
      [[ ! -e $fs/devices/${node##*/} ]] ||
        die "${node##*/} belongs to an active Btrfs filesystem."
    done
  done
}

# Serialize invocations while leaving the device lock available to sfdisk and udev.
exec {setup_lock}>/run/btrfs-setup.lock
flock -n "$setup_lock" || die 'Another btrfs-setup instance is running.'
check_destination
check_disk

mib_pattern='^([0-9]{1,12})MiB$'
[[ $EFI_START =~ $mib_pattern ]] || die 'EFI_START must be an integer MiB offset.'
start_mib=$(( 10#${BASH_REMATCH[1]} ))
[[ $EFI_END =~ $mib_pattern ]] || die 'EFI_END must be an integer MiB offset.'
end_mib=$(( 10#${BASH_REMATCH[1]} ))
sector_size=$(blockdev --getss "$DISK")
disk_bytes=$(blockdev --getsize64 "$DISK")
(( start_mib >= 1 && end_mib > start_mib && end_mib * 1048576 < disk_bytes )) ||
  die 'EFI boundaries are outside the usable disk range.'
start_sector=$(( start_mib * 1048576 / sector_size ))
efi_sectors=$(( (end_mib - start_mib) * 1048576 / sector_size ))
(( efi_sectors >= 67000 )) || die 'The EFI partition is too small for FAT32.'
(( disk_bytes - end_mib * 1048576 >= 129 * 1048576 )) ||
  die 'Leave at least 129 MiB after the EFI partition for Btrfs and the backup GPT.'

read -r boot_partuuid </proc/sys/kernel/random/uuid
read -r root_partuuid </proc/sys/kernel/random/uuid
layout=$(printf 'label: gpt\nunit: sectors\nstart=%s, size=%s, type=uefi, uuid=%s, name="ESP"\nstart=%s, type=linux, uuid=%s, name="nixos"\n' \
  "$start_sector" "$efi_sectors" "$boot_partuuid" "$(( start_sector + efi_sectors ))" "$root_partuuid")
sfdisk --no-act --wipe always --wipe-partitions always -- "$DISK" <<< "$layout" >/dev/null

lsblk -o NAME,SIZE,TYPE,FSTYPE,MODEL -- "$DISK"
printf '\nThis will ERASE %s. EFI (%s to %s) will be mounted at %s/boot.\n' \
  "$DISK" "$EFI_START" "$EFI_END" "$DEST"
printf 'Btrfs mounts: /, /home, /nix, /var/log.\n'
IFS= read -r -p "Type $CONFIRM_WORD to continue: " confirm || die 'No confirmation received.'
[[ $confirm == "$CONFIRM_WORD" ]] || die 'Aborted.'

check_destination
check_disk
destructive=1
sfdisk --lock=yes --wipe always --wipe-partitions always -- "$DISK" <<< "$layout"

# Match each direct child by kernel partition number and its freshly written GPT UUID.
for (( attempt=0; attempt<15; attempt++ )); do
  BOOT=''
  ROOT=''
  for part in "$disk_sys"/*/partition; do
    [[ -f $part ]] || continue
    part_name=${part%/partition}
    dev=/dev/${part_name##*/}
    [[ -b $dev ]] || continue
    partuuid=$(blkid -p -s PART_ENTRY_UUID -o value -- "$dev") || continue
    case "$(<"$part"):$partuuid" in
      "1:$boot_partuuid") BOOT=$dev ;;
      "2:$root_partuuid") ROOT=$dev ;;
    esac
  done
  [[ -n $BOOT && -n $ROOT ]] && break
  sleep 1
done
[[ -n $BOOT && -n $ROOT ]] || die 'The kernel did not expose both new GPT partitions.'
check_disk

mkfs.fat -F 32 -n "$EFI_LABEL" -- "$BOOT"
mkfs.btrfs -L "$BTRFS_LABEL" -- "$ROOT"
mkdir -p -- "$DEST"
mount -t btrfs -o subvolid=5 -- "$ROOT" "$DEST"
mounted+=("$DEST")
for subvol in "${subvols[@]}"; do btrfs subvolume create "$DEST/$subvol"; done
umount -- "$DEST"
mounted=()

for idx in "${!subvols[@]}"; do
  target=$DEST${paths[idx]%/}
  mkdir -p -- "$target"
  mount -t btrfs -o "${BTRFS_OPTS:+$BTRFS_OPTS,}subvol=${subvols[idx]}" -- "$ROOT" "$target"
  mounted+=("$target")
  actual=$(findmnt -rn -M "$target" -S "$ROOT" -t btrfs -o FSROOT)
  [[ $actual == "/${subvols[idx]}" ]] || die "Unexpected Btrfs subvolume at $target: $actual"
done
mkdir -p -- "$DEST/boot"
mount -t vfat -o umask=0077 -- "$BOOT" "$DEST/boot"
mounted+=("$DEST/boot")
findmnt -rn -M "$DEST/boot" -S "$BOOT" -t vfat >/dev/null

nixos_config() {
  local dir=$DEST/etc/nixos root_uuid boot_uuid idx option
  root_uuid=$(blkid -p -s UUID -o value -- "$ROOT")
  boot_uuid=$(blkid -p -s UUID -o value -- "$BOOT")
  [[ $root_uuid =~ ^[[:xdigit:]-]+$ && $boot_uuid =~ ^[[:xdigit:]-]+$ ]] ||
    die 'Could not read the filesystem UUIDs.'
  nixos-generate-config --no-filesystems --root "$DEST" --dir "$dir"

  {
    printf '{\n'
    for idx in "${!subvols[@]}"; do
      printf '  fileSystems."%s" = {\n    device = "/dev/disk/by-uuid/%s";\n    fsType = "btrfs";\n' \
        "${paths[idx]}" "$root_uuid"
      printf '    options = [ "subvol=%s"' "${subvols[idx]}"
      for option in "${options[@]}"; do printf ' "%s"' "$option"; done
      printf ' ];\n  };\n'
    done
    printf '  fileSystems."/boot" = {\n    device = "/dev/disk/by-uuid/%s";\n' "$boot_uuid"
    printf '    fsType = "vfat";\n    options = [ "umask=0077" ];\n  };\n}\n'
  } > "$dir/filesystem-layout.nix"

  config_tmp=$(mktemp "$dir/configuration.nix.XXXXXX")
  if ! awk '
    { print }
    /^[[:space:]]*\.\/hardware-configuration\.nix[[:space:]]*$/ {
      match($0, /^[[:space:]]*/)
      print substr($0, 1, RLENGTH) "./filesystem-layout.nix"
      count++
    }
    END { if (count != 1) exit 1 }
  ' "$dir/configuration.nix" > "$config_tmp"; then
    die "Could not add the filesystem module to $dir/configuration.nix."
  fi
  chmod --reference="$dir/configuration.nix" "$config_tmp"
  mv -- "$config_tmp" "$dir/configuration.nix"
  config_tmp=
  printf 'NixOS configuration generated under %s.\n' "$dir"
}

if [[ -e /etc/NIXOS ]]; then nixos_config; fi
findmnt -R -- "$DEST"
printf 'Filesystems are mounted under %s.\n' "$DEST"

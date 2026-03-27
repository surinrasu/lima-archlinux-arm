#!/usr/bin/env bash

set -euo pipefail

TEXT_RED=$'\e[31m'
TEXT_GREEN=$'\e[32m'
TEXT_YELLOW=$'\e[33m'
FORMAT_RESET=$'\e[0m'

log() {
    printf '%s%s%s\n' "$TEXT_GREEN" "$1" "$FORMAT_RESET"
}

warn() {
    printf '%s%s%s\n' "$TEXT_YELLOW" "$1" "$FORMAT_RESET"
}

fail() {
    printf '%s%s%s\n' "$TEXT_RED" "$1" "$FORMAT_RESET" >&2
    exit 1
}

usage() {
    cat <<'EOF'
Usage: ./create-image.sh [options]

Options:
  --arch <aarch64|x86_64>   Target guest architecture (default: aarch64)
  --build-timestamp <ts>    Timestamp used in output filenames (default: UTC now)
  --compress <0|1>          Compress output images with xz (default: 1)
  --output-dir <dir>        Output directory (default: /tmp/lima/output)
  --metadata <path>         Write build metadata JSON to this path
  -h, --help                Show this help message
EOF
}

normalize_arch() {
    case "$1" in
    aarch64 | arm64) echo "aarch64" ;;
    x86_64 | amd64) echo "x86_64" ;;
    *) echo "$1" ;;
    esac
}

TARGET_ARCH="${TARGET_ARCH:-aarch64}"
BUILD_TIMESTAMP="${BUILD_TIMESTAMP:-$(date -u '+%Y%m%d%H%M%S')}"
COMPRESS="${COMPRESS:-1}"
WORKDIR="${WORKDIR:-/tmp/lima/output}"
METADATA_PATH="${METADATA_PATH:-}"

while [[ $# -gt 0 ]]; do
    case "$1" in
    --arch)
        TARGET_ARCH="$2"
        shift 2
        ;;
    --build-timestamp)
        BUILD_TIMESTAMP="$2"
        shift 2
        ;;
    --compress)
        COMPRESS="$2"
        shift 2
        ;;
    --output-dir)
        WORKDIR="$2"
        shift 2
        ;;
    --metadata)
        METADATA_PATH="$2"
        shift 2
        ;;
    -h | --help)
        usage
        exit 0
        ;;
    *)
        fail "Unknown option: $1"
        ;;
    esac
done

TARGET_ARCH="$(normalize_arch "$TARGET_ARCH")"
HOST_ARCH="$(normalize_arch "$(uname -m)")"

if [[ "$(uname)" == "Darwin" ]]; then
    fail "This script must run inside Linux. Use build.sh on macOS hosts."
fi

if ! { [[ -f /etc/lsb-release ]] || command -v apt-get >/dev/null 2>&1; }; then
    fail "This script supports Debian/Ubuntu build environments only."
fi

case "$TARGET_ARCH" in
    aarch64)
        REQUIRED_HOST_ARCH="aarch64"
        KEYRING_NAME="archlinuxarm"
        KEYRING_PACKAGE="archlinuxarm-keyring"
        BOOT_ENTRY_KEY="efi"
        BOOT_EFI_BINARY="systemd-bootaa64.efi"
        BOOT_EFI_FALLBACK="BOOTAA64.EFI"
        BOOT_CONSOLE="ttyAMA0"
        TARGET_PACKAGES=(
            base
            linux-aarch64
            archlinuxarm-keyring
            cloud-guest-utils
            cloud-init
            dhclient
            iptables
            mkinitcpio
            openssh
        )
        TARGET_REPOS=(core extra alarm)
        ;;
    x86_64)
        REQUIRED_HOST_ARCH="x86_64"
        KEYRING_NAME="archlinux"
        KEYRING_PACKAGE="archlinux-keyring"
        BOOT_ENTRY_KEY="linux"
        BOOT_EFI_BINARY="systemd-bootx64.efi"
        BOOT_EFI_FALLBACK="BOOTX64.EFI"
        BOOT_CONSOLE="ttyS0"
        TARGET_PACKAGES=(
            base
            linux
            linux-firmware
            archlinux-keyring
            cloud-guest-utils
            cloud-init
            dhclient
            iptables
            mkinitcpio
            openssh
        )
        TARGET_REPOS=(core extra)
        ;;
    *)
        fail "Unsupported --arch value: $TARGET_ARCH"
        ;;
esac

if [[ "$HOST_ARCH" != "$REQUIRED_HOST_ARCH" ]]; then
    fail "Host architecture $HOST_ARCH does not match target architecture $TARGET_ARCH. Use a native runner/VM for this target."
fi

declare -A pkg_map=(
    ["arch-chroot"]="arch-install-scripts"
    ["bsdtar"]="libarchive-tools"
    ["curl"]="curl"
    ["losetup"]="util-linux"
    ["makepkg"]="makepkg"
    ["mkfs.ext4"]="e2fsprogs"
    ["mkfs.fat"]="dosfstools"
    ["pacman"]="pacman-package-manager"
    ["pacman-key"]="pacman-package-manager"
    ["pacstrap"]="arch-install-scripts"
    ["parted"]="parted"
    ["qemu-img"]="qemu-utils"
    ["udevadm"]="udev"
    ["xz"]="xz-utils"
)

install_missing_packages() {
    local missing_pkgs=()
    local -A seen_pkgs=()
    local cmd pkg
    for cmd in "${!pkg_map[@]}"; do
        pkg="${pkg_map[$cmd]}"
        if ! command -v "$cmd" >/dev/null 2>&1; then
            if [[ -z "${seen_pkgs[$pkg]:-}" ]]; then
                missing_pkgs+=("$pkg")
                seen_pkgs["$pkg"]=1
            fi
        fi
    done

    if [[ "${#missing_pkgs[@]}" -eq 0 ]]; then
        return
    fi

    warn "Installing missing packages: ${missing_pkgs[*]}"
    retry_command 3 sudo apt-get update
    retry_command 3 sudo apt-get install --yes -qq --no-install-recommends "${missing_pkgs[@]}"
}

ensure_archlinuxarm_keyring() {
    local pacman_keyring_dir="/usr/share/pacman/keyrings"
    local system_keyring_dir="/usr/share/keyrings"
    local base_url="https://raw.githubusercontent.com/archlinuxarm/PKGBUILDs/master/core/archlinuxarm-keyring"
    local file

    sudo install -d -m 0755 "$pacman_keyring_dir" "$system_keyring_dir"
    for file in archlinuxarm.gpg archlinuxarm-trusted archlinuxarm-revoked; do
        log "Refreshing Arch Linux ARM host keyring file $file"
        retry_command 3 sudo curl -fsSL "$base_url/$file" -o "$pacman_keyring_dir/$file"
    done

    sudo install -m 0644 "$pacman_keyring_dir/archlinuxarm.gpg" "$system_keyring_dir/archlinuxarm.gpg"
}

ensure_archlinux_keyring() {
    local pacman_keyring_dir="/usr/share/pacman/keyrings"
    local system_keyring_dir="/usr/share/keyrings"
    local file

    sudo install -d -m 0755 "$pacman_keyring_dir" "$system_keyring_dir"

    if ! sudo test -f "$pacman_keyring_dir/archlinux.gpg"; then
        warn "Installing missing Arch Linux host keyring package"
        retry_command 3 sudo apt-get install --yes -qq --no-install-recommends archlinux-keyring
    fi

    for file in archlinux.gpg archlinux-trusted archlinux-revoked; do
        if ! sudo test -f "$pacman_keyring_dir/$file" && sudo test -f "$system_keyring_dir/$file"; then
            sudo install -m 0644 "$system_keyring_dir/$file" "$pacman_keyring_dir/$file"
        fi
        sudo test -f "$pacman_keyring_dir/$file" || fail "Missing $pacman_keyring_dir/$file. Ensure pacman-package-manager provides the Arch Linux keyring on this builder."
    done

    sudo install -m 0644 "$pacman_keyring_dir/archlinux.gpg" "$system_keyring_dir/archlinux.gpg"
}

PACMAN_STATE_DIR="${PACMAN_STATE_DIR:-$(mktemp -d "${TMPDIR:-/tmp}/arch-pacman-${TARGET_ARCH}-${BUILD_TIMESTAMP}-XXXXXX")}"
PACMAN_DB_DIR="$PACMAN_STATE_DIR/db"
PACMAN_CACHE_DIR="$PACMAN_STATE_DIR/cache"
PACMAN_GPG_DIR="$PACMAN_STATE_DIR/gnupg"
PACMAN_HOOK_DIR="$PACMAN_STATE_DIR/hooks"
PACMAN_MIRRORLIST="$PACMAN_STATE_DIR/mirrorlist"
PACMAN_CONF="$PACMAN_STATE_DIR/pacman.conf"
PACMAN_LOCK_FILE="$PACMAN_DB_DIR/db.lck"
LOOPDEV=""
BOOT_LOOPDEV=""
ROOT_LOOPDEV=""
MOUNT_ROOT=""

write_mirrorlist() {
    local mirrorlist_path="${1:-$PACMAN_MIRRORLIST}"

    sudo install -d -m 0755 "$(dirname "$mirrorlist_path")"

    if [[ "$TARGET_ARCH" == "aarch64" ]]; then
        sudo tee "$mirrorlist_path" >/dev/null <<EOF
Server = http://mirror.archlinuxarm.org/\$arch/\$repo
EOF
        return
    fi

    sudo tee "$mirrorlist_path" >/dev/null <<'EOF'
Server = https://geo.mirror.pkgbuild.com/$repo/os/$arch
Server = https://mirror.rackspace.com/archlinux/$repo/os/$arch
Server = https://mirror.pit.teraswitch.com/archlinux/$repo/os/$arch
EOF
}

write_pacman_conf() {
    local repo

    sudo install -d -m 0755 "$PACMAN_DB_DIR" "$PACMAN_CACHE_DIR" "$PACMAN_GPG_DIR" "$PACMAN_HOOK_DIR"
    sudo tee "$PACMAN_CONF" >/dev/null <<EOF
[options]
Architecture = $TARGET_ARCH
Color
ParallelDownloads = 1
CheckSpace
DBPath = $PACMAN_DB_DIR
CacheDir = $PACMAN_CACHE_DIR
GPGDir = $PACMAN_GPG_DIR
HookDir = $PACMAN_HOOK_DIR
LogFile = $PACMAN_STATE_DIR/pacman.log
SigLevel = Required DatabaseOptional TrustAll
LocalFileSigLevel = Optional

EOF

    for repo in "${TARGET_REPOS[@]}"; do
        sudo tee -a "$PACMAN_CONF" >/dev/null <<EOF
[$repo]
Include = $PACMAN_MIRRORLIST

EOF
    done
}

clear_pacman_lock() {
    if sudo test -f "$PACMAN_LOCK_FILE"; then
        log "Removing stale pacman database lock"
        sudo rm -f "$PACMAN_LOCK_FILE"
    fi
}

retry_command() {
    local attempts="$1"
    shift

    local attempt exit_code
    for ((attempt = 1; attempt <= attempts; attempt++)); do
        if "$@"; then
            return 0
        fi

        exit_code="$?"
        if (( attempt == attempts )); then
            return "$exit_code"
        fi

        warn "Command failed (attempt $attempt/$attempts), retrying: $*"
        clear_pacman_lock
        sleep $((attempt * 5))
    done
}

refresh_keyring_seed_from_repo() {
    local extract_dir keyring_dir keyring_pkg keyring_file target_name

    log "Refreshing $KEYRING_PACKAGE seed files from upstream package"
    clear_pacman_lock
    retry_command 3 sudo pacman --config "$PACMAN_CONF" --sync --downloadonly --noconfirm "$KEYRING_PACKAGE" >/dev/null

    keyring_pkg="$(find "$PACMAN_CACHE_DIR" -maxdepth 1 -type f -name "${KEYRING_PACKAGE}-*.pkg.tar.*" ! -name '*.sig' | sort | tail -n 1)"
    [[ -n "$keyring_pkg" ]] || fail "Unable to locate downloaded $KEYRING_PACKAGE package in $PACMAN_CACHE_DIR."

    extract_dir="$(mktemp -d "${TMPDIR:-/tmp}/arch-keyring-${KEYRING_NAME}-${BUILD_TIMESTAMP}-XXXXXX")"
    keyring_dir="$extract_dir/usr/share/pacman/keyrings"

    sudo bsdtar -xf "$keyring_pkg" -C "$extract_dir"
    sudo test -d "$keyring_dir" || fail "Downloaded $KEYRING_PACKAGE package did not contain keyring seed files."

    while IFS= read -r -d '' keyring_file; do
        target_name="$(basename "$keyring_file")"
        sudo install -m 0644 "$keyring_file" "/usr/share/pacman/keyrings/$target_name"
        if [[ "$target_name" == "${KEYRING_NAME}.gpg" ]]; then
            sudo install -m 0644 "$keyring_file" "/usr/share/keyrings/$target_name"
        fi
    done < <(find "$keyring_dir" -maxdepth 1 -type f -name "${KEYRING_NAME}*" -print0)

    sudo rm -rf "$extract_dir"
}

init_pacman_keyring() {
    log "Initializing pacman keyring for $TARGET_ARCH builder state"
    clear_pacman_lock
    if [[ ! -f "$PACMAN_GPG_DIR/pubring.kbx" && ! -f "$PACMAN_GPG_DIR/pubring.gpg" ]]; then
        sudo pacman-key --config "$PACMAN_CONF" --gpgdir "$PACMAN_GPG_DIR" --init
    fi
    sudo pacman-key --config "$PACMAN_CONF" --gpgdir "$PACMAN_GPG_DIR" --populate "$KEYRING_NAME"
    clear_pacman_lock
    retry_command 3 sudo pacman --config "$PACMAN_CONF" --sync --refresh --noconfirm >/dev/null
    refresh_keyring_seed_from_repo
    sudo pacman-key --config "$PACMAN_CONF" --gpgdir "$PACMAN_GPG_DIR" --populate "$KEYRING_NAME"
}

cleanup_mounts() {
    if [[ -z "${MOUNT_ROOT:-}" ]]; then
        return
    fi

    if mountpoint -q "$MOUNT_ROOT/boot"; then
        sudo umount "$MOUNT_ROOT/boot" || sudo umount -l "$MOUNT_ROOT/boot"
    fi

    if mountpoint -q "$MOUNT_ROOT"; then
        sudo umount "$MOUNT_ROOT" || sudo umount -l "$MOUNT_ROOT"
    fi
}

cleanup_loopdev() {
    local dev

    for dev in "${ROOT_LOOPDEV:-}" "${BOOT_LOOPDEV:-}" "${LOOPDEV:-}"; do
        if [[ -n "$dev" ]]; then
            sudo losetup --detach "$dev" 2>/dev/null || true
        fi
    done
}

cleanup_mount_root() {
    if [[ -n "${MOUNT_ROOT:-}" && -d "$MOUNT_ROOT/boot" ]]; then
        sudo rmdir "$MOUNT_ROOT/boot" 2>/dev/null || true
    fi

    if [[ -n "${MOUNT_ROOT:-}" && -d "$MOUNT_ROOT" ]]; then
        sudo rmdir "$MOUNT_ROOT" 2>/dev/null || true
    fi
}

cleanup_pacman_state() {
    if [[ -n "${PACMAN_STATE_DIR:-}" && -d "$PACMAN_STATE_DIR" ]]; then
        sudo rm -rf "$PACMAN_STATE_DIR" 2>/dev/null || rm -rf "$PACMAN_STATE_DIR" 2>/dev/null || true
    fi
}

cleanup() {
    local exit_code="$1"

    cleanup_mounts
    cleanup_loopdev
    cleanup_mount_root
    cleanup_pacman_state

    return "$exit_code"
}

install_missing_packages

if [[ "$TARGET_ARCH" == "aarch64" ]]; then
    ensure_archlinuxarm_keyring
else
    ensure_archlinux_keyring
fi

write_mirrorlist
write_pacman_conf
init_pacman_keyring

IMAGE_STEM="archlinux-${BUILD_TIMESTAMP}-${TARGET_ARCH}"
RAW_IMG="$WORKDIR/${IMAGE_STEM}.img"
QCOW2_IMG="$WORKDIR/${IMAGE_STEM}.qcow2"
VMDK_IMG="$WORKDIR/${IMAGE_STEM}.vmdk"

mkdir -p "$WORKDIR"
rm -f "$RAW_IMG" "$RAW_IMG.xz" "$QCOW2_IMG" "$QCOW2_IMG.xz" "$VMDK_IMG" "$VMDK_IMG.xz"

MOUNT_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/arch-root-${TARGET_ARCH}-${BUILD_TIMESTAMP}-XXXXXX")"
trap 'cleanup "$?"' EXIT

log "Creating raw disk image $RAW_IMG"
truncate -s 4G "$RAW_IMG"

log "Partitioning image"
LOOPDEV="$(sudo losetup -fP --show "$RAW_IMG")"
sudo parted -s "$LOOPDEV" mklabel gpt
sudo parted -s "$LOOPDEV" mkpart ESP fat32 1MiB 513MiB
sudo parted -s "$LOOPDEV" set 1 boot on
sudo parted -s "$LOOPDEV" set 1 esp on
sudo parted -s "$LOOPDEV" mkpart primary ext4 513MiB 100%
sudo parted -s "$LOOPDEV" name 1 BOOT
sudo parted -s "$LOOPDEV" name 2 ROOT

BOOT_OFFSET=$((1024 * 1024))
BOOT_SIZE=$((512 * 1024 * 1024))
ROOT_OFFSET=$((513 * 1024 * 1024))

sudo partprobe "$LOOPDEV" 2>/dev/null || true
sudo partx -u "$LOOPDEV" 2>/dev/null || true
sudo udevadm settle 2>/dev/null || true

BOOT_LOOPDEV="$(sudo losetup -f --show -o "$BOOT_OFFSET" --sizelimit "$BOOT_SIZE" "$RAW_IMG")"
ROOT_LOOPDEV="$(sudo losetup -f --show -o "$ROOT_OFFSET" "$RAW_IMG")"
BOOTP="$BOOT_LOOPDEV"
ROOTP="$ROOT_LOOPDEV"

log "Formatting partitions"
sudo mkfs.fat -F32 "$BOOTP"
sudo mkfs.ext4 -E lazy_itable_init=1,lazy_journal_init=1 "$ROOTP"

log "Mounting target filesystem"
sudo mount "$ROOTP" "$MOUNT_ROOT"
sudo mkdir -p "$MOUNT_ROOT/boot"
sudo mount "$BOOTP" "$MOUNT_ROOT/boot"
sudo install -d -m 0755 "$MOUNT_ROOT/etc" "$MOUNT_ROOT/etc/pacman.d"
printf 'KEYMAP=us\n' | sudo tee "$MOUNT_ROOT/etc/vconsole.conf" >/dev/null
write_mirrorlist "$MOUNT_ROOT/etc/pacman.d/mirrorlist"

ROOT_UUID="$(sudo blkid -s UUID -o value "$ROOTP")"
BOOT_UUID="$(sudo blkid -s UUID -o value "$BOOTP")"

log "Installing base system for $TARGET_ARCH"
clear_pacman_lock
retry_command 3 sudo pacstrap -C "$PACMAN_CONF" "$MOUNT_ROOT" "${TARGET_PACKAGES[@]}"

if [[ "$TARGET_ARCH" == "aarch64" && -f "$MOUNT_ROOT/boot/Image" ]]; then
    sudo mv "$MOUNT_ROOT/boot/Image" "$MOUNT_ROOT/boot/vmlinuz-linux"
fi

log "Configuring installed system"
sudo arch-chroot "$MOUNT_ROOT" /bin/bash -s -- "$KEYRING_NAME" "$BOOT_ENTRY_KEY" "$BOOT_CONSOLE" "$ROOT_UUID" "$BOOT_UUID" "$BOOT_EFI_BINARY" "$BOOT_EFI_FALLBACK" <<'CHROOT'
set -euo pipefail

KEYRING_NAME="$1"
BOOT_ENTRY_KEY="$2"
BOOT_CONSOLE="$3"
ROOT_UUID="$4"
BOOT_UUID="$5"
BOOT_EFI_BINARY="$6"
BOOT_EFI_FALLBACK="$7"

ln -sf /usr/share/zoneinfo/UTC /etc/localtime
hwclock --systohc

echo "en_US.UTF-8 UTF-8" >/etc/locale.gen
echo "LANG=en_US.UTF-8" >/etc/locale.conf
locale-gen

echo "archlinux" >/etc/hostname
echo "KEYMAP=us" >/etc/vconsole.conf

cat >/etc/fstab <<EOF
UUID=$ROOT_UUID  /       ext4    defaults,noatime    0 1
UUID=$BOOT_UUID  /boot   vfat    defaults,nodev,nosuid,noexec,fmask=0177,dmask=0077    0 2
EOF

pacman-key --init
pacman-key --populate "$KEYRING_NAME"

mkinitcpio -P

boot_efi_source="/usr/lib/systemd/boot/efi/$BOOT_EFI_BINARY"
if [[ -f "${boot_efi_source}.signed" ]]; then
    boot_efi_source="${boot_efi_source}.signed"
fi

install -d /boot/EFI/systemd /boot/EFI/BOOT
install -m 0644 "$boot_efi_source" "/boot/EFI/systemd/$BOOT_EFI_BINARY"
install -m 0644 "$boot_efi_source" "/boot/EFI/BOOT/$BOOT_EFI_FALLBACK"

mkdir -p /boot/loader/entries
cat >/boot/loader/loader.conf <<EOF
default arch
timeout 0
console-mode max
EOF

cat >/boot/loader/entries/arch.conf <<EOF
title   Arch Linux
$BOOT_ENTRY_KEY /vmlinuz-linux
initrd  /initramfs-linux.img
options root=UUID=$ROOT_UUID rw console=$BOOT_CONSOLE rootwait
EOF

mkdir -p /etc/pacman.d/hooks
cat >/etc/pacman.d/hooks/95-systemd-boot.hook <<'EOF'
[Trigger]
Type = Package
Operation = Upgrade
Target = systemd

[Action]
Description = Gracefully upgrading systemd-boot...
When = PostTransaction
Exec = /usr/bin/systemctl restart systemd-boot-update.service
EOF

systemctl enable cloud-init-main.service
systemctl enable cloud-final.service

mkdir -p /etc/systemd/network
cat >/etc/systemd/network/20-wired.network <<'EOF'
[Match]
Name=e*

[Network]
DHCP=yes
DNSSEC=no
EOF

systemctl enable systemd-networkd.service
systemctl enable systemd-resolved.service
systemctl enable sshd.service

mkdir -p /var/cache/pacman/pkg /var/lib/pacman/sync
find /var/cache/pacman/pkg -mindepth 1 -delete
find /var/lib/pacman/sync -mindepth 1 -delete
CHROOT

log "Zeroing free space for better compression"
sudo dd if=/dev/zero of="$MOUNT_ROOT/zero.fill" bs=1M status=none || true
sudo sync
sudo rm -f "$MOUNT_ROOT/zero.fill"

cleanup_mounts
cleanup_loopdev
cleanup_mount_root
LOOPDEV=""
BOOT_LOOPDEV=""
ROOT_LOOPDEV=""
MOUNT_ROOT=""
trap - EXIT

log "Converting image formats"
sudo qemu-img convert -p -O qcow2 "$RAW_IMG" "$QCOW2_IMG"
sudo qemu-img convert -p -O vmdk "$RAW_IMG" "$VMDK_IMG"

FINAL_RAW="$RAW_IMG"
FINAL_QCOW2="$QCOW2_IMG"
FINAL_VMDK="$VMDK_IMG"

if [[ "$COMPRESS" == "1" ]]; then
    log "Compressing image artifacts"
    sudo xz -T 0 --force "$RAW_IMG"
    sudo xz -T 0 --force "$QCOW2_IMG"
    sudo xz -T 0 --force "$VMDK_IMG"
    FINAL_RAW="$RAW_IMG.xz"
    FINAL_QCOW2="$QCOW2_IMG.xz"
    FINAL_VMDK="$VMDK_IMG.xz"
fi

if [[ -n "$METADATA_PATH" ]]; then
    cat >"$METADATA_PATH" <<EOF
{
  "arch": "$TARGET_ARCH",
  "build_timestamp": "$BUILD_TIMESTAMP",
  "image_stem": "$IMAGE_STEM",
  "raw_asset": "$(basename "$FINAL_RAW")",
  "qcow2_asset": "$(basename "$FINAL_QCOW2")",
  "vmdk_asset": "$(basename "$FINAL_VMDK")"
}
EOF
fi

log "Build finished"
printf '  Raw:   %s\n' "$FINAL_RAW"
printf '  QCOW2: %s\n' "$FINAL_QCOW2"
printf '  VMDK:  %s\n' "$FINAL_VMDK"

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
Usage: ./build.sh [options]

Options:
  -a, --arch <aarch64|x86_64>  Target guest architecture (default: host arch)
  -c, --compress <0|1>         Compress output images (default: 1)
  -k, --kill                   Force delete the existing build-arch Lima VM
  -s, --sid                    Use Debian Sid as the build VM template
  -t, --timestamp <ts>         Override the build timestamp used in filenames
  -h, --help                   Show this help message
EOF
}

normalize_arch() {
    case "$1" in
    aarch64 | arm64) echo "aarch64" ;;
    x86_64 | amd64) echo "x86_64" ;;
    *) echo "$1" ;;
    esac
}

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
HOST_ARCH="$(normalize_arch "$(uname -m)")"
TARGET_ARCH="$HOST_ARCH"
BUILD_TIMESTAMP="$(date -u '+%Y%m%d%H%M%S')"
COMPRESS="1"
USE_DEBIAN_SID="0"
VM_NAME="build-arch"
WORKDIR="/tmp/lima/output"

while [[ $# -gt 0 ]]; do
    case "$1" in
    -a | --arch)
        TARGET_ARCH="$(normalize_arch "$2")"
        shift 2
        ;;
    -c | --compress)
        COMPRESS="$2"
        shift 2
        ;;
    -k | --kill)
        if limactl list 2>/dev/null | awk '{print $1}' | grep -qx "$VM_NAME"; then
            log "Deleting existing $VM_NAME VM"
            limactl delete --force "$VM_NAME"
        fi
        shift
        ;;
    -s | --sid)
        USE_DEBIAN_SID="1"
        shift
        ;;
    -t | --timestamp)
        BUILD_TIMESTAMP="$2"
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

if [[ -f /run/lima-boot-done || -n "${LIMA_INSTANCE:-}" ]]; then
    fail "Run build.sh on the host, not inside a Lima VM."
fi

command -v limactl >/dev/null 2>&1 || fail "limactl is not installed or not in PATH."

if [[ "$TARGET_ARCH" != "$HOST_ARCH" ]]; then
    fail "Local builds currently require host arch $HOST_ARCH to match target arch $TARGET_ARCH. Use CI/native runners for cross-arch builds."
fi

mkdir -p "$WORKDIR"

build_vm_state="$(limactl list 2>/dev/null || true)"
vm_state="$(printf '%s\n' "$build_vm_state" | awk -v vm="$VM_NAME" '$1 == vm {print $2}')"

if [[ -z "$vm_state" ]]; then
    log "Creating $VM_NAME Lima VM"
    if [[ "$USE_DEBIAN_SID" == "1" ]]; then
        limactl start --yes --containerd none --cpus 12 --memory 16 --disk 10 --name "$VM_NAME" template://experimental/debian-sid --mount "$WORKDIR":w
    else
        limactl start --yes --containerd none --cpus 12 --memory 16 --disk 10 --name "$VM_NAME" template://ubuntu --mount "$WORKDIR":w
    fi
elif [[ "$vm_state" == "Running" ]]; then
    warn "$VM_NAME is already running"
elif [[ "$vm_state" == "Stopped" ]]; then
    log "Starting stopped $VM_NAME VM"
    limactl start "$VM_NAME"
else
    fail "Unknown VM state for $VM_NAME: $vm_state"
fi

log "Building $TARGET_ARCH image inside $VM_NAME"
limactl shell --workdir "$SCRIPT_DIR" "$VM_NAME" \
    env \
    BUILD_TIMESTAMP="$BUILD_TIMESTAMP" \
    COMPRESS="$COMPRESS" \
    TARGET_ARCH="$TARGET_ARCH" \
    WORKDIR="$WORKDIR" \
    ./create-image.sh --arch "$TARGET_ARCH" --build-timestamp "$BUILD_TIMESTAMP" --compress "$COMPRESS" --output-dir "$WORKDIR"

QCOW2_CANDIDATE="$WORKDIR/archlinux-${BUILD_TIMESTAMP}-${TARGET_ARCH}.qcow2.xz"
if [[ ! -f "$QCOW2_CANDIDATE" ]]; then
    QCOW2_CANDIDATE="$WORKDIR/archlinux-${BUILD_TIMESTAMP}-${TARGET_ARCH}.qcow2"
fi

[[ -f "$QCOW2_CANDIDATE" ]] || fail "Unable to find built qcow2 artifact for $TARGET_ARCH."

log "Generating local Lima templates"
./create-archlinux-template.sh \
    --arch "$TARGET_ARCH" \
    --vm-type qemu \
    --image-location "$QCOW2_CANDIDATE" \
    --output "archlinux-${BUILD_TIMESTAMP}-${TARGET_ARCH}-qemu.yaml"

if [[ "$TARGET_ARCH" == "aarch64" ]]; then
    ./create-archlinux-template.sh \
        --arch aarch64 \
        --vm-type vz \
        --image-location "$QCOW2_CANDIDATE" \
        --output "archlinux-${BUILD_TIMESTAMP}-aarch64-vz.yaml"

    ./create-archlinux-template.sh \
        --arch aarch64 \
        --vm-type vz \
        --rosetta \
        --image-location "$QCOW2_CANDIDATE" \
        --output "archlinux-${BUILD_TIMESTAMP}-aarch64-vz-rosetta.yaml"
fi

log "Local build finished"

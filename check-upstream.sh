#!/usr/bin/env bash

set -euo pipefail

usage() {
    cat <<'EOF'
Usage: ./check-upstream.sh [--output <path>]
EOF
}

OUTPUT_PATH=""

while [[ $# -gt 0 ]]; do
    case "$1" in
    --output)
        OUTPUT_PATH="$2"
        shift 2
        ;;
    -h | --help)
        usage
        exit 0
        ;;
    *)
        printf 'Unknown option: %s\n' "$1" >&2
        exit 1
        ;;
    esac
done

hash_url() {
    local headers

    headers="$(
        curl --connect-timeout 20 --max-time 30 --retry 2 --retry-delay 2 -fsSLI "$1" |
            tr -d '\r' |
            awk '
                BEGIN { IGNORECASE = 1 }
                /^etag:/ || /^last-modified:/ || /^content-length:/ { print tolower($0) }
            '
    )" || return 1

    if [[ -z "$headers" ]]; then
        headers="$(
            curl --connect-timeout 20 --max-time 30 --retry 2 --retry-delay 2 -fsSLI "$1" |
                tr -d '\r' |
                awk '
                BEGIN { IGNORECASE = 1 }
                !/^date:/ { print tolower($0) }
                '
        )" || return 1
    fi

    printf '%s\n' "$headers" | sha256sum | awk '{print $1}'
}

ARCH_X86_CORE_URL="https://geo.mirror.pkgbuild.com/core/os/x86_64/core.db"
ARCH_X86_EXTRA_URL="https://geo.mirror.pkgbuild.com/extra/os/x86_64/extra.db"

ALARM_AARCH64_CORE_URL="http://mirror.archlinuxarm.org/aarch64/core/core.db"
ALARM_AARCH64_EXTRA_URL="http://mirror.archlinuxarm.org/aarch64/extra/extra.db"
ALARM_AARCH64_ALARM_URL="http://mirror.archlinuxarm.org/aarch64/alarm/alarm.db"

ARCH_X86_CORE_HASH="$(hash_url "$ARCH_X86_CORE_URL")"
ARCH_X86_EXTRA_HASH="$(hash_url "$ARCH_X86_EXTRA_URL")"
ALARM_AARCH64_CORE_HASH="$(hash_url "$ALARM_AARCH64_CORE_URL")"
ALARM_AARCH64_EXTRA_HASH="$(hash_url "$ALARM_AARCH64_EXTRA_URL")"
ALARM_AARCH64_ALARM_HASH="$(hash_url "$ALARM_AARCH64_ALARM_URL")"

ARCH_X86_COMBINED_HASH="$(
    printf '%s\n%s\n' "$ARCH_X86_CORE_HASH" "$ARCH_X86_EXTRA_HASH" |
        sha256sum | awk '{print $1}'
)"

ALARM_AARCH64_COMBINED_HASH="$(
    printf '%s\n%s\n%s\n' "$ALARM_AARCH64_CORE_HASH" "$ALARM_AARCH64_EXTRA_HASH" "$ALARM_AARCH64_ALARM_HASH" |
        sha256sum | awk '{print $1}'
)"

COMBINED_HASH="$(
    printf '%s\n%s\n' "$ALARM_AARCH64_COMBINED_HASH" "$ARCH_X86_COMBINED_HASH" |
        sha256sum | awk '{print $1}'
)"

JSON_PAYLOAD="$(cat <<EOF
{
  "generated_at": "$(date -u '+%Y-%m-%dT%H:%M:%SZ')",
  "architectures": {
    "aarch64": {
      "source": "archlinuxarm",
      "repo_db_urls": [
        "$ALARM_AARCH64_CORE_URL",
        "$ALARM_AARCH64_EXTRA_URL",
        "$ALARM_AARCH64_ALARM_URL"
      ],
      "combined_sha256": "$ALARM_AARCH64_COMBINED_HASH"
    },
    "x86_64": {
      "source": "archlinux",
      "repo_db_urls": [
        "$ARCH_X86_CORE_URL",
        "$ARCH_X86_EXTRA_URL"
      ],
      "combined_sha256": "$ARCH_X86_COMBINED_HASH"
    }
  },
  "combined_sha256": "$COMBINED_HASH"
}
EOF
)"

if [[ -n "$OUTPUT_PATH" ]]; then
    mkdir -p "$(dirname "$OUTPUT_PATH")"
    printf '%s\n' "$JSON_PAYLOAD" >"$OUTPUT_PATH"
fi

printf '%s\n' "$JSON_PAYLOAD"

#!/bin/bash
# normalize_remote_pccs_url lives in setup_tdx.sh, which installs TDX when
# executed. Load only that function.
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
fn="$(awk '
    /^normalize_remote_pccs_url\(\)/ { capture = 1 }
    capture { print }
    capture && /^}$/ { exit }
' "${root}/scripts/setup_tdx.sh")"
# shellcheck disable=SC1090
source /dev/stdin <<<"$fn"

expect() {
    local input="$1"
    local want="$2"
    local got
    got="$(normalize_remote_pccs_url "$input")"
    if [ "$got" != "$want" ]; then
        echo "normalize_remote_pccs_url ${input}" >&2
        echo "  got:  ${got}" >&2
        echo "  want: ${want}" >&2
        exit 1
    fi
}

expect "https://pccs.example:8081" "https://pccs.example:8081"
expect "https://pccs.example:8081/" "https://pccs.example:8081"
expect "https://pccs.example:8081/sgx/certification/v4" "https://pccs.example:8081"
expect "https://pccs.example:8081/sgx/certification/v4/" "https://pccs.example:8081"
expect "https://pccs.example:8081/sgx/certification/v4/platforms" "https://pccs.example:8081"
expect "https://pccs.example:8081/sgx/certification/v4/pckcert" "https://pccs.example:8081"

reject() {
    if normalize_remote_pccs_url "$1" >/dev/null 2>&1; then
        echo "accepted unexpected URL: $1" >&2
        exit 1
    fi
}

reject "http://pccs.example:8081"
reject "https://pccs.example:8081/other"

echo "ok"

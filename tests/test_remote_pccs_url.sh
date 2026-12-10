#!/bin/bash
# normalize_remote_pccs_url lives in setup_tdx.sh, which installs TDX when
# executed. Load only that function.
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
load_fn() {
    awk -v name="$1" '
        $0 ~ "^" name "\\(\\)" { capture = 1 }
        capture { print }
        capture && /^}$/ { exit }
    ' "${root}/scripts/setup_tdx.sh"
}
# shellcheck disable=SC1090
source /dev/stdin <<<"$(load_fn normalize_remote_pccs_url)"
# shellcheck disable=SC1090
source /dev/stdin <<<"$(load_fn site_qcnl_url)"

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

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

not_site() {
    if site_qcnl_url "$1" >/dev/null 2>&1; then
        echo "treated as site PCCS: $1" >&2
        exit 1
    fi
}

not_site "${tmp}/missing.conf"
printf 'PCCS_URL=https://localhost:8081/sgx/certification/v4/\n' > "${tmp}/local.conf"
not_site "${tmp}/local.conf"
printf 'PCCS_URL=https://127.0.0.1:8081/sgx/certification/v4/\n' > "${tmp}/loop.conf"
not_site "${tmp}/loop.conf"

printf 'PCCS_URL=https://pccs.example:8081/sgx/certification/v4/\n' > "${tmp}/site.conf"
got="$(site_qcnl_url "${tmp}/site.conf")"
want="https://pccs.example:8081/sgx/certification/v4/"
if [ "$got" != "$want" ]; then
    echo "site_qcnl_url" >&2
    echo "  got:  ${got}" >&2
    echo "  want: ${want}" >&2
    exit 1
fi

cat > "${tmp}/site.json" <<'EOF'
{
  "pccs_url": "https://pccs.example:8081/sgx/certification/v4/",
  "use_secure_cert": true
}
EOF
got="$(site_qcnl_url "${tmp}/site.json")"
if [ "$got" != "$want" ]; then
    echo "site_qcnl_url json" >&2
    echo "  got:  ${got}" >&2
    echo "  want: ${want}" >&2
    exit 1
fi

cat > "${tmp}/local.json" <<'EOF'
{
  "pccs_url": "https://localhost:8081/sgx/certification/v4/",
  "use_secure_cert": false
}
EOF
not_site "${tmp}/local.json"

echo "ok"

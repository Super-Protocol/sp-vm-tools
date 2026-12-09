#!/bin/bash
# Switch this host's apt to a local Ubuntu mirror, or put the previous sources back.
# The previous Ubuntu archive sources are kept in /var/lib/sp-vm/apt-mirror-backup.
set -euo pipefail

BACKUP=/var/lib/sp-vm/apt-mirror-backup
MIRROR_LIST=/etc/apt/sources.list.d/sp-vm-ubuntu-mirror.sources
LEGACY_DISABLED=/etc/apt/sp-vm-disabled

usage() {
    cat <<EOF
Usage: sudo $0 set http://mirror.example
       sudo $0 restore

set      Switch apt to that Ubuntu mirror for this machine's release.
         main and universe come from URL/archive and URL/security.
         URL/healthz must return ok. Previous Ubuntu sources are saved.
restore  Put the saved apt sources back and remove the mirror.
EOF
}

fetch_url() {
    local url="$1"
    if command -v curl >/dev/null 2>&1; then
        curl -fsS --max-time 20 -o /dev/null "$url"
    elif command -v wget >/dev/null 2>&1; then
        wget -q -O /dev/null --timeout=20 "$url"
    elif command -v python3 >/dev/null 2>&1; then
        python3 -c 'import sys, urllib.request; urllib.request.urlopen(sys.argv[1], timeout=20).close()' "$url"
    else
        echo "ERROR: curl, wget, or python3 is required to verify the apt mirror" >&2
        return 1
    fi
}

is_ubuntu_archive_list() {
    grep -Eq 'https?://([^[:space:]]+\.)?(archive|security)\.ubuntu\.com' "$1"
}

save_originals() {
    local stage entry base
    [[ -d "$BACKUP" ]] && return 0
    mkdir -p /var/lib/sp-vm
    stage=$(mktemp -d /var/lib/sp-vm/apt-mirror-backup.XXXXXX)
    mkdir -p "${stage}/sources.list.d"
    if [[ -f /etc/apt/sources.list ]]; then
        sed 's/^# sp-vm-mirror //' /etc/apt/sources.list > "${stage}/sources.list"
    fi
    shopt -s nullglob
    for entry in /etc/apt/sources.list.d/*; do
        [[ -f "$entry" ]] || continue
        base="$(basename "$entry")"
        [[ "$base" == "sp-vm-ubuntu-mirror.sources" ]] && continue
        if [[ "$base" == *.sp-vm-disabled ]]; then
            mv "$entry" "${stage}/sources.list.d/${base%.sp-vm-disabled}"
        elif is_ubuntu_archive_list "$entry"; then
            mv "$entry" "${stage}/sources.list.d/${base}"
        fi
    done
    if [[ -d "$LEGACY_DISABLED" ]]; then
        for entry in "$LEGACY_DISABLED"/*; do
            [[ -f "$entry" ]] || continue
            base="$(basename "$entry")"
            base="${base%.sp-vm-disabled}"
            mv "$entry" "${stage}/sources.list.d/${base}"
        done
        rmdir "$LEGACY_DISABLED" 2>/dev/null || rm -rf "$LEGACY_DISABLED"
    fi
    shopt -u nullglob
    if [[ -f /etc/apt/sources.list ]]; then
        sed -i -E '/^deb(-src)?[[:space:]]+https?:\/\/([^[:space:]]+\.)?(archive|security)\.ubuntu\.com/s|^|# sp-vm-mirror |' \
            /etc/apt/sources.list
    fi
    mv "$stage" "$BACKUP"
}

set_mirror() {
    local mirror="${1%/}"
    local codename suite
    [[ "$mirror" =~ ^https?://[^[:space:]/]+$ ]] || {
        echo "ERROR: mirror must be an http(s) origin such as http://mirror.example" >&2
        exit 1
    }
    [[ -f /etc/os-release ]] || { echo "ERROR: /etc/os-release is missing" >&2; exit 1; }
    # shellcheck disable=SC1091
    codename=$(. /etc/os-release && echo "${VERSION_CODENAME:-}")
    [[ -n "$codename" ]] || { echo "ERROR: Ubuntu VERSION_CODENAME is missing" >&2; exit 1; }

    echo "Checking ${mirror} for ${codename}"
    for suite in \
        "${mirror}/healthz" \
        "${mirror}/archive/dists/${codename}/InRelease" \
        "${mirror}/archive/dists/${codename}-updates/InRelease" \
        "${mirror}/security/dists/${codename}-security/InRelease"
    do
        fetch_url "$suite" || {
            echo "ERROR: ${suite} is not ready" >&2
            exit 1
        }
    done

    save_originals
    mkdir -p /etc/apt/sources.list.d
    cat > "$MIRROR_LIST" <<EOF
Types: deb
URIs: ${mirror}/archive
Suites: ${codename} ${codename}-updates
Components: main universe
Architectures: amd64
Signed-By: /usr/share/keyrings/ubuntu-archive-keyring.gpg

Types: deb
URIs: ${mirror}/security
Suites: ${codename}-security
Components: main universe
Architectures: amd64
Signed-By: /usr/share/keyrings/ubuntu-archive-keyring.gpg
EOF
    echo "Apt mirror set to ${mirror}"
    echo "Previous Ubuntu sources: ${BACKUP}"
}

restore_mirror() {
    local entry base
    mkdir -p /etc/apt/sources.list.d
    rm -f "$MIRROR_LIST"

    if [[ -d "$BACKUP" ]]; then
        if [[ -f "${BACKUP}/sources.list" ]]; then
            cp "${BACKUP}/sources.list" /etc/apt/sources.list
        fi
        shopt -s nullglob
        for entry in "${BACKUP}/sources.list.d/"*; do
            [[ -f "$entry" ]] || continue
            mv "$entry" "/etc/apt/sources.list.d/$(basename "$entry")"
        done
        shopt -u nullglob
        rm -rf "$BACKUP" "$LEGACY_DISABLED"
        echo "Restored apt sources from ${BACKUP}"
        return 0
    fi

    # Hosts switched before the backup directory existed.
    if [[ -f /etc/apt/sources.list ]]; then
        sed -i 's/^# sp-vm-mirror //' /etc/apt/sources.list
    fi
    shopt -s nullglob
    for entry in "$LEGACY_DISABLED"/* /etc/apt/sources.list.d/*.sp-vm-disabled; do
        [[ -f "$entry" ]] || continue
        base="$(basename "$entry")"
        base="${base%.sp-vm-disabled}"
        mv "$entry" "/etc/apt/sources.list.d/${base}"
    done
    shopt -u nullglob
    rmdir "$LEGACY_DISABLED" 2>/dev/null || rm -rf "$LEGACY_DISABLED"
    echo "Restored apt sources disabled by the previous mirror switch"
}

if [[ "${1:-}" == "-h" || "${1:-}" == "--help" ]]; then
    usage
    exit 0
fi
if [[ $# -eq 0 ]]; then
    usage >&2
    exit 1
fi
[[ "$(id -u)" -eq 0 ]] || { echo "ERROR: run as root" >&2; exit 1; }

action="$1"
shift
case "$action" in
    set)
        [[ $# -eq 1 ]] || { usage >&2; exit 1; }
        set_mirror "$1"
        ;;
    restore)
        [[ $# -eq 0 ]] || { usage >&2; exit 1; }
        restore_mirror
        ;;
    *)
        echo "ERROR: unknown action '${action}'" >&2
        usage >&2
        exit 1
        ;;
esac

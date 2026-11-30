#!/bin/bash
# Put back the apt sources saved by apt-mirror.sh.
set -euo pipefail

BACKUP=/var/lib/sp-vm/apt-mirror-backup
MIRROR_LIST=/etc/apt/sources.list.d/sp-vm-ubuntu-mirror.sources
LEGACY_DISABLED=/etc/apt/sp-vm-disabled

if [[ "${1:-}" == "-h" || "${1:-}" == "--help" ]]; then
    echo "Usage: sudo $0"
    echo "Restore apt sources from ${BACKUP} and remove the local Ubuntu mirror."
    exit 0
fi
[[ $# -eq 0 ]] || { echo "Usage: sudo $0" >&2; exit 1; }
[[ "$(id -u)" -eq 0 ]] || { echo "ERROR: run as root" >&2; exit 1; }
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
    exit 0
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

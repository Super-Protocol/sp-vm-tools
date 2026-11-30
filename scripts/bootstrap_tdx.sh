#!/bin/bash
set -e

source_common() {
    local script_dir="$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")"
    source "${script_dir}/common.sh"
    source "${script_dir}/setup_libvirt_host.sh"
}

usage() {
    cat <<EOF
Usage: sudo $0 [--gpu-mode auto|cc|ppcie] [--apt-mirror URL]

  auto    Detect the platform from PCI/VPD data (default).
  cc      Force regular CC mode (standalone/PCIe GPUs and Blackwell NVLink).
  ppcie   Force Protected PCIe mode (Hopper NVSwitch multi-GPU only).

  --apt-mirror URL
          Ubuntu mirror origin, for example http://mirror.example.
          Apt uses the running release: URL/archive (CODENAME and
          CODENAME-updates) and URL/security (CODENAME-security), main
          and universe only. Pinned 24.04 kernel debs are downloaded
          from URL/archive as well. Intel and Launchpad repositories
          stay on their own hosts. URL/healthz must answer 200.
          The same mirror is reused when this script is run again
          without the option.

Intel PCS uses anonymous access by default. To use your own subscription key:
  export PCCS_API_KEY=<your-key>
  sudo --preserve-env=PCCS_API_KEY $0 [--gpu-mode auto|cc|ppcie]

The mirror can also be passed through the environment:
  export APT_MIRROR=http://mirror.example
  sudo --preserve-env=APT_MIRROR $0
EOF
}

parse_args() {
    GPU_MODE="auto"
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --gpu-mode)
                [[ $# -ge 2 ]] || { echo "ERROR: --gpu-mode requires a value"; return 1; }
                GPU_MODE="$2"
                shift 2
                ;;
            --gpu-mode=*)
                GPU_MODE="${1#*=}"
                shift
                ;;
            --apt-mirror)
                [[ $# -ge 2 ]] || { echo "ERROR: --apt-mirror requires a URL"; return 1; }
                APT_MIRROR="$2"
                shift 2
                ;;
            --apt-mirror=*)
                APT_MIRROR="${1#*=}"
                shift
                ;;
            -h|--help)
                usage
                exit 0
                ;;
            *)
                echo "ERROR: Unknown argument: $1"
                usage
                return 1
                ;;
        esac
    done

    case "${GPU_MODE}" in
        auto|cc|ppcie) ;;
        *) echo "ERROR: Invalid --gpu-mode '${GPU_MODE}'"; return 1 ;;
    esac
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
        echo "ERROR: curl, wget, or python3 is required to verify the apt mirror"
        return 1
    fi
}

disable_upstream_ubuntu_sources() {
    local entry base dest=/etc/apt/sp-vm-disabled
    mkdir -p "$dest"
    if [ -f /etc/apt/sources.list ]; then
        sed -i -E '/^deb(-src)?[[:space:]]+https?:\/\/([^[:space:]]+\.)?(archive|security)\.ubuntu\.com/s|^|# sp-vm-mirror |' \
            /etc/apt/sources.list
    fi
    shopt -s nullglob
    for entry in /etc/apt/sources.list.d/*; do
        [ -f "$entry" ] || continue
        base="$(basename "$entry")"
        case "$base" in
            sp-vm-ubuntu-mirror.sources) continue ;;
        esac
        # Keep disabled lists outside sources.list.d. Apt prints a notice for
        # every other filename extension left in that directory.
        if [[ "$base" == *.sp-vm-disabled ]] || \
           grep -Eq 'https?://([^[:space:]]+\.)?(archive|security)\.ubuntu\.com' "$entry"; then
            mv "$entry" "${dest}/${base}"
            echo "Disabled upstream Ubuntu source ${entry}"
        fi
    done
    shopt -u nullglob
}

configure_ubuntu_mirror() {
    local mirror="${1%/}"
    local suite
    if [[ ! "$mirror" =~ ^https?://[^[:space:]/]+$ ]]; then
        echo "ERROR: --apt-mirror must be an http(s) origin such as http://mirror.example"
        return 1
    fi

    # The host release, not a hardcoded noble. A 26.04 machine cannot
    # install qemu from noble without breaking library dependencies.
    local codename=""
    if [ -f /etc/os-release ]; then
        codename=$(. /etc/os-release && echo "${VERSION_CODENAME:-}")
    fi
    if [ -z "$codename" ]; then
        echo "ERROR: could not read Ubuntu VERSION_CODENAME"
        return 1
    fi

    echo "Checking Ubuntu mirror ${mirror} for ${codename}"
    for suite in \
        "${mirror}/healthz" \
        "${mirror}/archive/dists/${codename}/InRelease" \
        "${mirror}/archive/dists/${codename}-updates/InRelease" \
        "${mirror}/security/dists/${codename}-security/InRelease"
    do
        fetch_url "$suite" || {
            echo "ERROR: ${suite} is not ready. Wait until ${mirror}/healthz returns ok."
            return 1
        }
    done

    export UBUNTU_ARCHIVE_URL="${mirror}/archive"
    mkdir -p /etc/apt/sources.list.d
    cat > /etc/apt/sources.list.d/sp-vm-ubuntu-mirror.sources <<EOF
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
    disable_upstream_ubuntu_sources
    echo "Apt mirror set to ${mirror}"
}

use_apt_mirror() {
    local mirror="${APT_MIRROR:-}"
    local existing="/etc/apt/sources.list.d/sp-vm-ubuntu-mirror.sources"
    if [ -z "$mirror" ] && [ -f "$existing" ]; then
        mirror=$(sed -n 's|^URIs: \(https\?://[^ ]*\)/archive$|\1|p' "$existing" | head -1)
        if [ -n "$mirror" ]; then
            echo "Reusing apt mirror ${mirror}"
        fi
    fi
    if [ -z "$mirror" ]; then
        return 0
    fi
    configure_ubuntu_mirror "$mirror"
}

bootstrap() {
    parse_args "$@"
    check_os_version "24.04"
    get_supported_ubuntu_version || return 1

    # Check if the script is running as root
    print_section_header "Privilege Check"
    if [ "$(id -u)" -ne 0 ]; then
        echo "This script must be run as root. Please run with sudo."
        exit 1
    fi

    # Install the pinned Canonical HWE kernel, project TDX QEMU and host
    # attestation runtime.
    print_section_header "TDX Host Setup"
    TMP_DIR=$(mktemp -d)

    use_apt_mirror || return 1

    echo "Installing required tools..."
    apt update && apt install -y unzip wget

    local script_dir="$(dirname "${BASH_SOURCE[0]}")"
    if [ -f "${script_dir}/setup_tdx.sh" ]; then
        echo "Running TDX setup script..."
        # setup_tdx.sh runs from TMP_DIR and sources common.sh, so copy both.
        cp "${script_dir}/setup_tdx.sh" "${script_dir}/common.sh" "${TMP_DIR}/"
        chmod +x "${TMP_DIR}/setup_tdx.sh"
        local rc=0
        "${TMP_DIR}/setup_tdx.sh" "${TMP_DIR}" || rc=$?
        if [ "$rc" -eq 2 ]; then
            # Kernel installed but not booted yet — stop and ask for a reboot.
            print_section_header "Reboot required"
            echo "Reboot into the TDX kernel, then re-run this script to finish setup."
            rm -rf "${TMP_DIR}"
            exit 0
        elif [ "$rc" -ne 0 ]; then
            echo -e "${RED}ERROR: TDX setup failed${NC}"
            exit 1
        fi
    else
        echo -e "${RED}ERROR: setup_tdx.sh not found${NC}"
        exit 1
    fi

    setup_libvirt_host tdx || {
        echo -e "${RED}ERROR: libvirt host setup failed${NC}"
        return 1
    }
    install_spvm_launcher_prerequisites "${TMP_DIR}" || return 1

    print_section_header "Hardware Configuration"
    if command -v lspci >/dev/null; then
        echo "Checking NVIDIA GPU configuration..."
        setup_nvidia_gpus "${TMP_DIR}" "${GPU_MODE}"
        setup_cx7_bridge_vfio "intel_iommu=on"
        verify_cx7_vfio_setup
    else
        echo "Skipping NVIDIA GPU check (lspci not found)"
    fi    

    # Clean up temporary directory
    print_section_header "Cleanup"
    echo "Cleaning up..."
    rm -rf "${TMP_DIR}"

    print_section_header "Installation Status"
    echo "TDX host installation complete."
    echo "System reboot required to activate TDX."
    echo "After reboot, re-run this bootstrap to finish validation."
}

source_common

if [[ "${BASH_SOURCE[0]}" != "${0}" ]]; then
  echo "Script was sourced"
else
  bootstrap "$@"
fi

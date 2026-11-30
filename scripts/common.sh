# Color definitions
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
NC='\033[0m' # No Color

# Modify status indicators:
SUCCESS="[${GREEN}✓${NC}]"
FAILURE="[${RED}✗${NC}]"

# Shared by every script that installs Ubuntu packages.
#   --apt-mirror URL    or    APT_MIRROR=URL
apt_mirror_help() {
    cat <<'EOF'
  --apt-mirror URL           Ubuntu mirror origin. Same as APT_MIRROR.
                             Apt uses URL/archive (this release and -updates)
                             and URL/security (-security), main and universe.
                             URL/healthz must answer 200. A mirror configured
                             once is reused on the next run as root.
EOF
}

take_apt_mirror_option() {
    case "${1:-}" in
        --apt-mirror)
            [[ $# -ge 2 && -n "${2:-}" ]] || { echo "ERROR: --apt-mirror requires a URL" >&2; return 1; }
            APT_MIRROR="$2"
            export APT_MIRROR
            APT_MIRROR_SHIFT=2
            return 0
            ;;
        --apt-mirror=*)
            APT_MIRROR="${1#*=}"
            [[ -n "${APT_MIRROR}" ]] || { echo "ERROR: --apt-mirror requires a URL" >&2; return 1; }
            export APT_MIRROR
            APT_MIRROR_SHIFT=1
            return 0
            ;;
        *)
            return 1
            ;;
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
        echo "ERROR: curl, wget, or python3 is required to verify the apt mirror" >&2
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
    local suite codename=""
    if [[ ! "$mirror" =~ ^https?://[^[:space:]/]+$ ]]; then
        echo "ERROR: --apt-mirror must be an http(s) origin such as http://mirror.example" >&2
        return 1
    fi
    if [ "$(id -u)" -ne 0 ]; then
        echo "ERROR: --apt-mirror requires root" >&2
        return 1
    fi

    if [ -f /etc/os-release ]; then
        codename=$(. /etc/os-release && echo "${VERSION_CODENAME:-}")
    fi
    if [ -z "$codename" ]; then
        echo "ERROR: could not read Ubuntu VERSION_CODENAME" >&2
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
            echo "ERROR: ${suite} is not ready. Wait until ${mirror}/healthz returns ok." >&2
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
    if [ -z "$mirror" ] && [ "$(id -u)" -eq 0 ] && [ -f "$existing" ]; then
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

print_section_header() {
    echo -e "\n${BLUE}=== $1 ===${NC}"
    echo -e "${BLUE}$(printf '=%.0s' {1..40})${NC}"
}

# Shared Ubuntu 24.04 confidential-computing stack. Both Intel TDX and AMD
# SEV-SNP use the same signed Canonical kernel and the same upstream QEMU
# binary. The concrete versions and every downloaded artifact are pinned.
NOBLE_KERNEL_ABI="7.0.0-31-generic"
NOBLE_KERNEL_PACKAGE_VERSION="7.0.0-31.31~24.04.1"
NOBLE_QEMU_RELEASE_REPO="Super-Protocol/sp-vm-tools"
NOBLE_QEMU_RELEASE_TAG="46-qemu-ubuntu24"
NOBLE_QEMU_RELEASE_ASSET="qemu-ubuntu24.tar.gz"
NOBLE_QEMU_RELEASE_ASSET_SHA256="12e571708fbd6b77d4dbe526313252f7c3c4e4d6a9bfc829ea9d2ecf4519cbfa"
NOBLE_QEMU_INSTALL_PREFIX="/opt/sp-qemu-tdx-10.2"

download_pinned_package() {
    local output="$1"
    local url="$2"
    local expected_sha256="$3"
    local actual_sha256

    wget -O "${output}" "${url}"
    actual_sha256=$(sha256sum "${output}" | awk '{print $1}')
    if [ "${actual_sha256}" != "${expected_sha256}" ]; then
        echo "ERROR: SHA-256 mismatch for $(basename "${output}")" >&2
        echo "Expected: ${expected_sha256}" >&2
        echo "Actual:   ${actual_sha256}" >&2
        rm -f "${output}"
        return 1
    fi
}

install_spvm_launcher_prerequisites() {
    local work="${1:?private bootstrap work directory required}"
    local requirement program package
    local missing=()
    [[ "${work}" == /* && "${work}" != / && -d "${work}" && ! -L "${work}" ]] || {
        echo 'ERROR: existing absolute bootstrap work directory required' >&2
        return 1
    }
    [[ $(id -u) == 0 ]] || { echo 'ERROR: launcher preparation requires root' >&2; return 1; }
    for requirement in curl:curl jq:jq zstd:zstd unzip:unzip nc:netcat-openbsd wget:wget; do
        program="${requirement%%:*}"; package="${requirement#*:}"
        command -v "${program}" >/dev/null 2>&1 || missing+=("${package}")
    done
    if [[ ${#missing[@]} -gt 0 ]]; then
        apt-get update || return 1
        DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=l apt-get install -y \
            --no-upgrade --no-install-recommends "${missing[@]}" || return 1
    fi
    if ! command -v uplink >/dev/null 2>&1; then
        # The privileged launch helper cannot install into its read-only /usr.
        # Reuse the version/hash already tested by the non-CC bootstrap.
        mkdir -p "${work}/spvm-launcher" || return 1
        download_pinned_package "${work}/spvm-launcher/uplink.zip" \
            'https://github.com/storj/storj/releases/download/v1.165.6/uplink_linux_amd64.zip' \
            '6998d64c7671393898b6be839911b1e7b22d4e1b0a0646631c57a62f9b0ee966' || return 1
        unzip -q "${work}/spvm-launcher/uplink.zip" -d "${work}/spvm-launcher/unpacked" || return 1
        install -m 0755 "${work}/spvm-launcher/unpacked/uplink" /usr/local/bin/uplink || return 1
    fi
    # First-run analytics consent must not block an unattended bootstrap.
    # Keep stdin closed as well so a future prompt fails rather than waiting.
    uplink version --interactive=false --analytics=false </dev/null >/dev/null || {
        echo 'ERROR: installed Uplink is not executable' >&2
        return 1
    }
}

install_noble_stable_kernel() {
    local work="$1"
    # bootstrap_tdx.sh sets this when --apt-mirror points at a local noble mirror.
    local archive="${UBUNTU_ARCHIVE_URL:-https://archive.ubuntu.com/ubuntu}"
    archive="${archive%/}"
    local pinned_libc_version="6.8.0-139.139"
    local installed_libc_version=""
    local candidate_libc_version=""
    local libc_package="${work}/linux-libc-dev_${pinned_libc_version}_amd64.deb"
    local kernel_packages=()

    mkdir -p "${work}"
    installed_libc_version=$(dpkg-query -W -f='${Version}' linux-libc-dev 2>/dev/null || true)
    # apt-cache policy treats a manually installed higher version as Candidate
    # even when no configured repository provides it. madison lists repository
    # versions only, which lets us distinguish Ubuntu packages from old custom
    # kernel builds.
    candidate_libc_version=$(apt-cache madison linux-libc-dev 2>/dev/null | awk 'NR == 1 {print $3; exit}')

    # linux-libc-dev is produced by Noble's GA kernel source and therefore has
    # an independent 6.8 package version even though the installed HWE ABI is 7.0.
    download_pinned_package \
        "${work}/linux-image-${NOBLE_KERNEL_ABI}_${NOBLE_KERNEL_PACKAGE_VERSION}_amd64.deb" \
        "${archive}/pool/main/l/linux-signed-hwe-7.0/linux-image-${NOBLE_KERNEL_ABI}_${NOBLE_KERNEL_PACKAGE_VERSION}_amd64.deb" \
        "df803cb70c2a3b0899987390cf6483fbeb05c3610855d10d3a7050a01eeecd19"
    download_pinned_package \
        "${work}/linux-modules-${NOBLE_KERNEL_ABI}_${NOBLE_KERNEL_PACKAGE_VERSION}_amd64.deb" \
        "${archive}/pool/main/l/linux-hwe-7.0/linux-modules-${NOBLE_KERNEL_ABI}_${NOBLE_KERNEL_PACKAGE_VERSION}_amd64.deb" \
        "45f19f8e9aec61b57236925b9db5ee14469a854b1f631004443aa453880124ce"
    download_pinned_package \
        "${work}/linux-hwe-7.0-headers-7.0.0-31_${NOBLE_KERNEL_PACKAGE_VERSION}_all.deb" \
        "${archive}/pool/main/l/linux-hwe-7.0/linux-hwe-7.0-headers-7.0.0-31_${NOBLE_KERNEL_PACKAGE_VERSION}_all.deb" \
        "3b2e3548a42e29e64f277e42e9248557f3cbb65071de6c384a4514145a1ab4a2"
    download_pinned_package \
        "${work}/linux-headers-${NOBLE_KERNEL_ABI}_${NOBLE_KERNEL_PACKAGE_VERSION}_amd64.deb" \
        "${archive}/pool/main/l/linux-hwe-7.0/linux-headers-${NOBLE_KERNEL_ABI}_${NOBLE_KERNEL_PACKAGE_VERSION}_amd64.deb" \
        "b4bff6ea35a6432482508908af5da5f35171a914cb31dcac5beecef19b81afd2"
    CURRENT_KERNEL=$(uname -r)
    NEW_KERNEL_VERSION="${NOBLE_KERNEL_ABI}"

    # linux-libc-dev provides userspace UAPI headers and does not have to match
    # the booted kernel ABI. Keep a newer package only when it is also the
    # version selected by the configured Ubuntu repositories. A foreign/custom
    # package (for example the legacy 6.9.0-rc7 build) is replaced with our
    # pinned Ubuntu package; downgrade permission is scoped to this one package.
    if [ -n "${installed_libc_version}" ] && \
       [ "${installed_libc_version}" = "${candidate_libc_version}" ] && \
       dpkg --compare-versions "${installed_libc_version}" ge "${pinned_libc_version}"; then
        echo "Keeping repository linux-libc-dev ${installed_libc_version} (validated minimum: ${pinned_libc_version})"
    else
        download_pinned_package \
            "${libc_package}" \
            "${archive}/pool/main/l/linux/linux-libc-dev_${pinned_libc_version}_amd64.deb" \
            "f8292b3414cac372ec28ba484a45e3f18b3ac5fc7872ca82661835286f1c5865"
        DEBIAN_FRONTEND=noninteractive apt-get install -y --allow-downgrades "${libc_package}"
    fi

    kernel_packages+=( \
        "${work}/linux-hwe-7.0-headers-7.0.0-31_${NOBLE_KERNEL_PACKAGE_VERSION}_all.deb" \
        "${work}/linux-headers-${NOBLE_KERNEL_ABI}_${NOBLE_KERNEL_PACKAGE_VERSION}_amd64.deb" \
        "${work}/linux-modules-${NOBLE_KERNEL_ABI}_${NOBLE_KERNEL_PACKAGE_VERSION}_amd64.deb" \
        "${work}/linux-image-${NOBLE_KERNEL_ABI}_${NOBLE_KERNEL_PACKAGE_VERSION}_amd64.deb" \
    )
    DEBIAN_FRONTEND=noninteractive apt-get install -y "${kernel_packages[@]}"

    [ -s "/boot/vmlinuz-${NEW_KERNEL_VERSION}" ] || {
        echo "ERROR: installed kernel image /boot/vmlinuz-${NEW_KERNEL_VERSION} is missing" >&2
        return 1
    }
    [ -d "/lib/modules/${NEW_KERNEL_VERSION}" ] || {
        echo "ERROR: installed kernel modules /lib/modules/${NEW_KERNEL_VERSION} are missing" >&2
        return 1
    }
    [ -d "/usr/src/linux-headers-${NEW_KERNEL_VERSION}" ] || {
        echo "ERROR: installed kernel headers for ${NEW_KERNEL_VERSION} are missing" >&2
        return 1
    }
}

install_noble_coco_qemu() {
    local work="$1"
    local url="https://github.com/${NOBLE_QEMU_RELEASE_REPO}/releases/download/${NOBLE_QEMU_RELEASE_TAG}/${NOBLE_QEMU_RELEASE_ASSET}"
    local qemu_deb qemu_binary

    mkdir -p "${work}"
    echo "Installing QEMU from ${NOBLE_QEMU_RELEASE_REPO}@${NOBLE_QEMU_RELEASE_TAG}..."
    download_pinned_package \
        "${work}/${NOBLE_QEMU_RELEASE_ASSET}" "${url}" \
        "${NOBLE_QEMU_RELEASE_ASSET_SHA256}"
    tar -xzf "${work}/${NOBLE_QEMU_RELEASE_ASSET}" -C "${work}"

    if [ ! -s "${work}/SHA256SUMS" ]; then
        echo "ERROR: ${NOBLE_QEMU_RELEASE_ASSET} does not contain SHA256SUMS" >&2
        return 1
    fi
    (
        cd "${work}"
        sha256sum --check SHA256SUMS
    ) || {
        echo "ERROR: QEMU package checksum validation failed" >&2
        return 1
    }

    # Release 46 retains the historical sp-qemu-tdx package name, but the
    # installed upstream binary is verified below for both TDX and SEV-SNP.
    qemu_deb=$(find "${work}" -maxdepth 1 -type f -name 'sp-qemu-tdx*.deb' -print -quit)
    if [ -z "${qemu_deb}" ]; then
        echo "ERROR: ${NOBLE_QEMU_RELEASE_ASSET} does not contain sp-qemu-tdx" >&2
        return 1
    fi
    DEBIAN_FRONTEND=noninteractive apt-get install -y "${qemu_deb}"

    qemu_binary="${NOBLE_QEMU_INSTALL_PREFIX}/bin/qemu-system-x86_64"
    [ -x "${qemu_binary}" ] || {
        echo "ERROR: installed QEMU binary is missing: ${qemu_binary}" >&2
        return 1
    }
    "${qemu_binary}" -object help | grep -q 'tdx-guest' || {
        echo "ERROR: installed QEMU does not provide tdx-guest" >&2
        return 1
    }
    "${qemu_binary}" -object help | grep -q 'sev-snp-guest' || {
        echo "ERROR: installed QEMU does not provide sev-snp-guest" >&2
        return 1
    }
}

detect_nvidia_cc_mode() {
  local requested_mode="${1:-auto}"
  local pci_root="${PCI_SYSFS_ROOT:-/sys/bus/pci/devices}"
  local dev_path vendor device vpd_file

  DETECTED_NVSWITCH_BDFS=()
  DETECTED_CX7_BRIDGE_BDFS=()

  for dev_path in "${pci_root}"/*/; do
    [[ -d "${dev_path}" ]] || continue
    [[ -r "${dev_path}vendor" && -r "${dev_path}device" ]] || continue

    vendor=$(<"${dev_path}vendor")
    device=$(<"${dev_path}device")
    vendor="${vendor,,}"
    device="${device,,}"

    # Hopper HGX exposes its third-generation NVSwitches as NVIDIA PCI
    # devices.  PPCIe mode is required for confidential multi-GPU use.
    if [[ "${vendor}" == "0x10de" && "${device}" == "0x22a3" ]]; then
      DETECTED_NVSWITCH_BDFS+=("$(basename "${dev_path}")")
      continue
    fi

    # HGX B200 exposes four ConnectX-7 switch-management PFs.  The SW_MNG
    # VPD marker distinguishes them from ordinary ConnectX-7 NICs.  Blackwell
    # uses encrypted NVLink and must remain in regular CC mode, not PPCIe.
    vpd_file="${dev_path}vpd"
    if [[ "${vendor}" == "0x15b3" && "${device}" == "0x1021" && -f "${vpd_file}" ]] \
      && grep -a -q "SW_MNG" "${vpd_file}" 2>/dev/null; then
      DETECTED_CX7_BRIDGE_BDFS+=("$(basename "${dev_path}")")
    fi
  done

  case "${requested_mode}" in
    auto)
      if (( ${#DETECTED_NVSWITCH_BDFS[@]} > 0 && ${#DETECTED_CX7_BRIDGE_BDFS[@]} > 0 )); then
        echo "ERROR: Both Hopper NVSwitch and Blackwell CX7 fabric devices were detected."
        echo "Re-run with --gpu-mode cc or --gpu-mode ppcie after verifying the platform."
        return 1
      elif (( ${#DETECTED_NVSWITCH_BDFS[@]} > 0 )); then
        NVIDIA_CC_MODE="ppcie"
        NVIDIA_FABRIC_TYPE="hopper-nvswitch"
      elif (( ${#DETECTED_CX7_BRIDGE_BDFS[@]} > 0 )); then
        NVIDIA_CC_MODE="cc"
        NVIDIA_FABRIC_TYPE="blackwell-cx7"
      else
        NVIDIA_CC_MODE="cc"
        NVIDIA_FABRIC_TYPE="none"
      fi
      ;;
    cc|ppcie)
      NVIDIA_CC_MODE="${requested_mode}"
      if (( ${#DETECTED_NVSWITCH_BDFS[@]} > 0 )); then
        NVIDIA_FABRIC_TYPE="hopper-nvswitch"
      elif (( ${#DETECTED_CX7_BRIDGE_BDFS[@]} > 0 )); then
        NVIDIA_FABRIC_TYPE="blackwell-cx7"
      else
        NVIDIA_FABRIC_TYPE="none"
      fi
      ;;
    *)
      echo "ERROR: Invalid GPU mode '${requested_mode}'. Expected auto, cc, or ppcie."
      return 1
      ;;
  esac

  echo "Detected NVIDIA fabric: ${NVIDIA_FABRIC_TYPE}"
  echo "Selected confidential GPU mode: ${NVIDIA_CC_MODE} (requested: ${requested_mode})"

  if [[ "${requested_mode}" != "auto" ]]; then
    if [[ "${NVIDIA_FABRIC_TYPE}" == "blackwell-cx7" && "${NVIDIA_CC_MODE}" == "ppcie" ]]; then
      echo "WARNING: PPCIe was forced on a Blackwell/CX7 platform; NVIDIA recommends regular CC mode."
    elif [[ "${NVIDIA_FABRIC_TYPE}" == "hopper-nvswitch" && "${NVIDIA_CC_MODE}" == "cc" ]]; then
      echo "WARNING: Regular CC mode was forced on a Hopper NVSwitch platform; multi-GPU requires PPCIe."
    fi
  fi
}

setup_nvidia_gpus() {
  local TMP_DIR=$1
  local requested_mode="${2:-auto}"

  echo "Checking for NVIDIA GPUs..."
  if ! command -v lspci >/dev/null; then
    echo "lspci not found, skipping NVIDIA GPU configuration"
    return 0
  fi

  echo "Determining PCI IDs for your NVIDIA GPU(s)..."
  
  # Get GPU devices (only actual GPUs, not bridges/switches)
  gpu_list=$(lspci -nnk -d 10de: | grep -E '3D controller|VGA compatible controller' || true)
  # Get all other NVIDIA devices for reference
  all_nvidia_devices=$(lspci -d 10de: | wc -l)
  other_nvidia_devices=$((all_nvidia_devices - $(echo "$gpu_list" | wc -l)))

  if [ -z "$gpu_list" ]; then
    echo "No NVIDIA GPUs found, skipping configuration"
    return 0
  fi

  # Count actual GPUs
  gpu_count=$(echo "$gpu_list" | wc -l)

  echo "Found NVIDIA devices:"
  echo "- GPUs: $gpu_count"
  echo "- Other NVIDIA devices (NVLink/bridges): $other_nvidia_devices"
  echo "- Total: $all_nvidia_devices"
  echo ""
  echo "GPU details:"
  echo "$gpu_list"

  detect_nvidia_cc_mode "${requested_mode}" || return 1

  # Do not modify the host until GPU mode selection has been validated.
  echo "Blacklisting NVIDIA and Nouveau drivers..."
  tee /etc/modprobe.d/blacklist-nvidia.conf << EOF
blacklist nvidia
blacklist nvidia_drm
blacklist nouveau
blacklist nvidia_uvm
blacklist nvidia_modeset
EOF

  # Remove Nouveau from modules if present
  sed -i '/nouveau/d' /etc/modules

  # Clone gpu-admin-tools
  sudo rm -rf "${TMP_DIR}/gpu-admin-tools" 2>/dev/null || true
  git clone -b v2026.06.05 --single-branch --depth 1 --no-tags https://github.com/NVIDIA/gpu-admin-tools.git "${TMP_DIR}/gpu-admin-tools"
  pushd "${TMP_DIR}/gpu-admin-tools"

  local gpu_bdfs gpu_bdf device_bdf
  gpu_bdfs=$(echo "$gpu_list" | awk '{print $1}')

  if [[ "${NVIDIA_CC_MODE}" == "ppcie" ]]; then
    # Hopper PPCIe and regular CC are mutually exclusive.  Disable CC on the
    # GPUs first, then enable PPCIe on every GPU and Hopper NVSwitch.
    echo "Configuring Hopper GPUs and NVSwitches for Protected PCIe mode..."
    for gpu_bdf in $gpu_bdfs; do
      echo "Disabling regular CC mode for GPU ${gpu_bdf}"
      python3 ./nvidia_gpu_tools.py --gpu-bdf="${gpu_bdf}" \
        --set-cc-mode=off --reset-after-cc-mode-switch || {
          echo "ERROR: Failed to disable regular CC mode for GPU ${gpu_bdf}"
          popd
          return 1
        }
    done

    for device_bdf in $gpu_bdfs "${DETECTED_NVSWITCH_BDFS[@]}"; do
      echo "Enabling PPCIe mode for NVIDIA device ${device_bdf}"
      python3 ./nvidia_gpu_tools.py --devices="${device_bdf}" \
        --set-ppcie-mode=on --reset-after-ppcie-mode-switch || {
          echo "ERROR: Failed to enable PPCIe mode for NVIDIA device ${device_bdf}"
          popd
          return 1
        }
      python3 ./nvidia_gpu_tools.py --devices="${device_bdf}" --query-ppcie-settings
    done
  else
    # Single-GPU, PCIe-only multi-GPU, and Blackwell NVLink systems use
    # regular CC mode.  Clear stale PPCIe state before enabling CC.
    echo "Configuring GPUs for regular Confidential Computing mode..."
    for device_bdf in $gpu_bdfs "${DETECTED_NVSWITCH_BDFS[@]}"; do
      echo "Disabling PPCIe mode for NVIDIA device ${device_bdf}"
      if ! python3 ./nvidia_gpu_tools.py --devices="${device_bdf}" \
        --set-ppcie-mode=off --reset-after-ppcie-mode-switch; then
        if [[ "${NVIDIA_FABRIC_TYPE}" == "hopper-nvswitch" ]]; then
          echo "ERROR: Failed to disable PPCIe mode for Hopper device ${device_bdf}"
          popd
          return 1
        fi
        echo "WARNING: Failed to disable PPCIe mode for ${device_bdf}; the device may not support PPCIe"
      fi
    done

    for gpu_bdf in $gpu_bdfs; do
      echo "Enabling CC mode for GPU ${gpu_bdf}"
      python3 ./nvidia_gpu_tools.py --gpu-bdf="${gpu_bdf}" \
        --set-cc-mode=on --reset-after-cc-mode-switch || {
          echo "ERROR: Failed to enable CC mode for GPU ${gpu_bdf}"
          popd
          return 1
        }
      python3 ./nvidia_gpu_tools.py --gpu-bdf="${gpu_bdf}" --query-cc-settings
    done
  fi

  popd

  # Step 3: Configure VFIO-PCI for GPU passthrough
  echo "Configuring VFIO-PCI for GPU passthrough..."
  
  # Get PCI IDs for GPUs only
  new_pci_ids=$(echo "$gpu_list" | grep -oP '\[\K[0-9a-f]{4}:[0-9a-f]{4}(?=\])' | sort -u | tr '\n' ',' | sed 's/,$//')
  
  if [ -z "$new_pci_ids" ]; then
    echo "ERROR: No PCI IDs found for NVIDIA GPUs!"
    exit 1
  fi

  # Merge with existing PCI IDs if any
  existing_pci_ids=""
  if [ -f /etc/modprobe.d/vfio.conf ]; then
    existing_pci_ids=$(grep -oP '(?<=ids=)[^ ]+' /etc/modprobe.d/vfio.conf | tr ',' '\n' | sort -u | tr '\n' ',' | sed 's/,$//')
  fi

  if [ -n "$existing_pci_ids" ]; then
    combined_pci_ids=$(echo -e "${existing_pci_ids}\n${new_pci_ids}" | tr ',' '\n' | sort -u | tr '\n' ',' | sed 's/,$//')
  else
    combined_pci_ids="$new_pci_ids"
  fi

  echo "Updating VFIO-PCI configuration with GPU IDs: $combined_pci_ids"
  sudo bash -c "echo 'options vfio-pci ids=$combined_pci_ids' > /etc/modprobe.d/vfio.conf"

  # Ensure VFIO-PCI module is loaded
  echo "Configuring VFIO-PCI module loading..."
  if [ ! -f /etc/modules-load.d/vfio-pci.conf ]; then
    sudo bash -c "echo 'vfio-pci' > /etc/modules-load.d/vfio-pci.conf"
    echo "Created /etc/modules-load.d/vfio-pci.conf"
  else
    if ! grep -q '^vfio-pci$' /etc/modules-load.d/vfio-pci.conf; then
      sudo bash -c "echo 'vfio-pci' >> /etc/modules-load.d/vfio-pci.conf"
      echo "Added vfio-pci to modules-load.d"
    else
      echo "vfio-pci module already configured"
    fi
  fi

  # Regenerate initramfs
  echo "Regenerating kernel initramfs..."
  sudo update-initramfs -u

  echo "NVIDIA GPU configuration completed successfully"
  echo "GPUs configured for ${NVIDIA_CC_MODE} mode: $gpu_count"
  echo "Total NVIDIA devices in system: $all_nvidia_devices"
  echo "VFIO-PCI configured with IDs: $combined_pci_ids"
  
  echo ""
  echo "GPU Status Summary:"
  for gpu_bdf in $(echo "$gpu_list" | awk '{print $1}'); do
    echo "- $gpu_bdf: ${NVIDIA_CC_MODE} mode enabled, VFIO ready"
  done

  echo ""
  echo "IMPORTANT: GPU configuration is persistent across reboots."
  echo "To revert changes, run the following commands:"
  echo "cd ${TMP_DIR}/gpu-admin-tools"
  if [[ "${NVIDIA_CC_MODE}" == "ppcie" ]]; then
    for device_bdf in $gpu_bdfs "${DETECTED_NVSWITCH_BDFS[@]}"; do
      echo "sudo python3 ./nvidia_gpu_tools.py --devices=${device_bdf} --set-ppcie-mode=off --reset-after-ppcie-mode-switch"
    done
  else
    for gpu_bdf in $gpu_bdfs; do
      echo "sudo python3 ./nvidia_gpu_tools.py --gpu-bdf=${gpu_bdf} --set-cc-mode=off --reset-after-cc-mode-switch"
    done
  fi
  
  return 0
}

setup_cx7_bridge_vfio() {
    local iommu_param="$1"

    if [[ "$iommu_param" != "intel_iommu=on" && "$iommu_param" != "amd_iommu=on" ]]; then
        echo "Invalid IOMMU parameter '${iommu_param}'. Expected intel_iommu=on or amd_iommu=on."
        return 1
    fi

    echo "Setting up CX7 Bridge devices for VFIO passthrough..."

    # Check IOMMU
    if [ ! -d "/sys/kernel/iommu_groups" ] || [ -z "$(find /sys/kernel/iommu_groups/ -type l 2>/dev/null)" ]; then
        echo "IOMMU not enabled. Adding platform-specific IOMMU options to GRUB..."

        ensure_cmdline_param "$iommu_param"
        ensure_cmdline_param "iommu=pt"
        update-grub2 || update-grub

        echo "⚠️  IOMMU options added to GRUB (${iommu_param} iommu=pt). Reboot required."
        return 1
    fi

    # Find CX7 Bridge devices
    echo "Scanning for CX7 Bridge devices..."
    cx7_devices=()
    for dev_path in /sys/bus/pci/devices/*/; do
        dev_bdf=$(basename "$dev_path")
        vpd_file="${dev_path}vpd"
        
        if [[ -f "$vpd_file" ]] && grep -q "SW_MNG" "$vpd_file" 2>/dev/null; then
            device_info=$(lspci -s "$dev_bdf" 2>/dev/null || echo "Unknown")
            if [[ $device_info == *"Mellanox"* && $device_info == *"ConnectX-7"* ]]; then
                cx7_devices+=("$dev_bdf")
                echo "Found: $dev_bdf"
            fi
        fi
    done

    if [ ${#cx7_devices[@]} -eq 0 ]; then
        echo "No CX7 Bridge devices found (not a B200 system?)"
        return 0
    fi

    # Get PCI ID for CX7 (all should have same vendor:device ID)
    dev_bdf="${cx7_devices[0]}"
    vendor_id=$(cat "/sys/bus/pci/devices/$dev_bdf/vendor" | sed 's/0x//')
    device_id=$(cat "/sys/bus/pci/devices/$dev_bdf/device" | sed 's/0x//')
    cx7_pci_id="${vendor_id}:${device_id}"

    echo "CX7 Bridge PCI ID: $cx7_pci_id"

    # Update VFIO configuration - simply add CX7 PCI ID
    existing_ids=""
    if [ -f /etc/modprobe.d/vfio.conf ]; then
        existing_ids=$(grep -oP '(?<=ids=)[^ ]+' /etc/modprobe.d/vfio.conf 2>/dev/null || true)
    fi

    if [[ -n "$existing_ids" && "$existing_ids" != *"$cx7_pci_id"* ]]; then
        # Add CX7 ID to existing
        new_ids="${existing_ids},${cx7_pci_id}"
    elif [[ -z "$existing_ids" ]]; then
        # No existing IDs, just add CX7
        new_ids="$cx7_pci_id"  
    else
        # Already contains CX7 ID
        new_ids="$existing_ids"
    fi

    echo "options vfio-pci ids=$new_ids" > /etc/modprobe.d/vfio.conf
    echo "Updated /etc/modprobe.d/vfio.conf with: $new_ids"

    # Ensure VFIO modules load
    echo 'vfio-pci' > /etc/modules-load.d/vfio-pci.conf

    # Update initramfs
    update-initramfs -u

    echo "${SUCCESS} CX7 Bridge VFIO setup complete"
    echo "Found ${#cx7_devices[@]} CX7 Bridge devices: ${cx7_devices[*]}"
    echo "After reboot, these will be bound to vfio-pci automatically"

    return 0
}

verify_cx7_vfio_setup() {
    echo "Verifying CX7 Bridge VFIO setup..."
    
    # Check if VFIO modules are loaded
    echo "VFIO modules status:"
    for module in vfio vfio_iommu_type1 vfio_pci; do
        if lsmod | grep -q "^$module"; then
            echo "  ✓ $module: loaded"
        else
            echo "  ✗ $module: not loaded"
        fi
    done
    
    # Check VFIO configuration
    echo ""
    echo "VFIO configuration:"
    if [ -f /etc/modprobe.d/vfio.conf ]; then
        echo "  ✓ /etc/modprobe.d/vfio.conf exists:"
        cat /etc/modprobe.d/vfio.conf | sed 's/^/    /'
    else
        echo "  ✗ /etc/modprobe.d/vfio.conf not found"
    fi
    
    # Check for CX7 Bridge devices
    echo ""
    echo "CX7 Bridge devices status:"
    found_cx7=false
    for dev_path in /sys/bus/pci/devices/*/; do
        dev_bdf=$(basename "$dev_path")
        vpd_file="${dev_path}vpd"
        
        if [[ -f "$vpd_file" ]] && grep -q "SW_MNG" "$vpd_file" 2>/dev/null; then
            found_cx7=true
            current_driver=""
            if [ -L "${dev_path}driver" ]; then
                current_driver=$(readlink "${dev_path}driver" | xargs basename)
            fi
            
            iommu_group=""
            if [ -f "${dev_path}iommu_group/group" ]; then
                iommu_group=$(cat "${dev_path}iommu_group/group")
            fi
            
            echo "  - $dev_bdf: driver=$current_driver, IOMMU group=$iommu_group"
        fi
    done
    
    if [ "$found_cx7" = false ]; then
        echo "  No CX7 Bridge devices found"
    fi
    
    return 0
}

detect_raid_config() {
    echo "Detecting RAID configuration..."
    
    # Check active arrays
    if [ -f "/proc/mdstat" ]; then
        echo "Found RAID arrays:"
        cat /proc/mdstat | grep ^md
        
        if grep -q "^md" /proc/mdstat; then
            echo "✓ Active RAID arrays detected"
            return 0
        fi
    fi
    
    # Check mdadm configuration
    if [ -f "/etc/mdadm/mdadm.conf" ] && grep -q "ARRAY" /etc/mdadm/mdadm.conf; then
        echo "✓ RAID configuration found in mdadm.conf"
        return 0
    fi
    
    # Check for any RAID devices
    if lsblk | grep -q "raid"; then
        echo "✓ RAID devices found in system"
        return 0
    fi
    
    echo "No RAID configuration detected"
    return 1
}

setup_raid_modules() {
    local new_kernel="$1"
    local current_kernel="$2"
    echo "Setting up RAID configuration for kernel ${new_kernel}"

    # Create new mdadm configuration
    echo "Creating new RAID configuration..."
    if ! mdadm --examine --scan > "/dev/null" 2>&1; then
        echo "No RAID arrays found, skipping RAID configuration"
        return 0
    fi

    mdadm --detail --scan | grep -v "^mdadm:" > "/etc/mdadm/mdadm.conf.new"
    
    if [ -s "/etc/mdadm/mdadm.conf.new" ]; then
        
        # Replace the current config with the new one
        if ! mv "/etc/mdadm/mdadm.conf.new" "/etc/mdadm/mdadm.conf"; then
            echo "Failed to update mdadm configuration"
            return 1
        fi
        
        # Update initramfs
        echo "Updating initramfs with new RAID configuration..."
        if ! update-initramfs -u -k "${new_kernel}"; then
            echo "Failed to update initramfs"
            return 1
        fi
        
        echo "✓ RAID configuration completed successfully"
    else
        echo "No valid RAID configuration found"
        rm -f "/etc/mdadm/mdadm.conf.new"
    fi

    return 0
}

get_kernel_version() {
    local deb_file="$1"
    local version=""
    local basename_file="$(basename "$deb_file")"

    # Method 1: Extract from linux-image-VERSION_something format
    if [[ $basename_file =~ linux-image-([0-9]+\.[0-9]+\.[0-9]+-rc[0-9]+\+) ]]; then
        version="${BASH_REMATCH[1]}"
    elif [[ $basename_file =~ linux-image-([0-9]+\.[0-9]+\.[0-9]+-[^_]+) ]]; then
        version="${BASH_REMATCH[1]}"
    fi

    # Method 2: Check package info if method 1 failed
    if [ -z "$version" ]; then
        version=$(dpkg-deb -f "$deb_file" Package | grep -oP 'linux-image-\K.*' || true)
    fi
    
    printf "%s" "$version"
}

check_os_version() {
    local min_version="${1:-25.04}"
    local min_num
    min_num=$(echo "$min_version" | awk -F. '{printf "%d%02d", $1, $2}')

    if [ ! -f /etc/os-release ]; then
        echo -e "${RED}ERROR: Could not determine OS version${NC}"
        echo "This script is designed for Ubuntu ${min_version} or higher."
        exit 1
    fi

    . /etc/os-release
    
    if [ "$ID" != "ubuntu" ]; then
        echo -e "${RED}ERROR: Unsupported operating system${NC}"
        echo "This script requires Ubuntu ${min_version} or higher."
        echo "Current OS: $PRETTY_NAME"
        exit 1
    fi

    local version_num
    version_num=$(echo "$VERSION_ID" | awk -F. '{printf "%d%02d", $1, $2}')
    
    if [ "$version_num" -lt "$min_num" ]; then
        echo -e "${RED}ERROR: Unsupported Ubuntu version${NC}"
        echo "This script requires Ubuntu ${min_version} or higher."
        echo "Current version: $PRETTY_NAME"
        echo "Please upgrade your system to continue."
        exit 1
    fi
}

# Main installation function
install_debs() {
    local DEB_DIR="$1"
    echo "Checking current kernel installation..."
    
    # Get current kernel version
    CURRENT_KERNEL=$(uname -r)
    echo "Current kernel version: ${CURRENT_KERNEL}"
    
    # Try to detect version from kernel package before installation
    NEW_KERNEL_VERSION=""
    for deb in "${DEB_DIR}"/*linux-image*.deb; do
        if [ -f "$deb" ]; then
            NEW_KERNEL_VERSION=$(get_kernel_version "$deb")
            echo "Detected kernel version in package: $NEW_KERNEL_VERSION"
            break
        fi
    done
    
    # Check if this kernel is already running
    if [ -n "$NEW_KERNEL_VERSION" ] && [ "$NEW_KERNEL_VERSION" = "$CURRENT_KERNEL" ]; then
        echo "Kernel version ${NEW_KERNEL_VERSION} is already running"
        echo "Skipping kernel installation..."
        return 0
    fi
    
    echo "Installing kernel and dependencies..."
    
    # Show directory contents
    echo "Contents of ${DEB_DIR}:"
    ls -la "${DEB_DIR}"
    
    # Check for RAID configuration
    RAID_ACTIVE=false
    if detect_raid_config; then
        RAID_ACTIVE=true
        echo "✓ RAID configuration detected, will build modules for new kernel"
    fi
    
    # Install dependencies
    apt update && DEBIAN_FRONTEND=noninteractive apt install -y libslirp0
    
    # Install kernel headers first
    echo "Installing kernel headers..."
    for deb in "${DEB_DIR}"/*kernel-headers*.deb; do
        if [ -f "$deb" ]; then
            echo "Installing: $(basename "$deb")"
            DEBIAN_FRONTEND=noninteractive dpkg -i "$deb"
        fi
    done

    echo "Installing kernel image..."
    for deb in "${DEB_DIR}"/*linux-image*.deb; do
        if [ -f "$deb" ]; then
            echo "Installing: $(basename "$deb")"
            DEBIAN_FRONTEND=noninteractive dpkg -i "$deb"
            break
        fi
    done

    # Install remaining packages
    echo "Installing remaining packages..."
    for deb in "${DEB_DIR}"/*.deb; do
        if [[ "$deb" != *"kernel-image"* ]] && [[ "$deb" != *"kernel-headers"* ]] && [ -f "$deb" ]; then
            echo "Installing: $(basename "$deb")"
            DEBIAN_FRONTEND=noninteractive dpkg -i "$deb"
        fi
    done

    # Verify kernel version was detected
    if [ -z "$NEW_KERNEL_VERSION" ]; then
        echo -e "${RED}ERROR: Failed to determine kernel version${NC}"
        return 1
    fi

    # Setup RAID if needed
    if [ "$RAID_ACTIVE" = true ]; then
        if ! setup_raid_modules "$NEW_KERNEL_VERSION" "$CURRENT_KERNEL"; then
            echo "! RAID setup failed"
            return 1
        fi
    fi

    # Print installation summary
    echo "Installation Summary:"
    echo "- Previous kernel: $CURRENT_KERNEL"
    echo "- New kernel: $NEW_KERNEL_VERSION"
    echo "- RAID enabled: $RAID_ACTIVE"
    echo "- Kernel files:"
    echo "  - /lib/modules/${NEW_KERNEL_VERSION}"
    echo "  - /boot/vmlinuz-${NEW_KERNEL_VERSION}"

    if [ "$RAID_ACTIVE" = true ]; then
        echo "RAID Configuration:"
        echo "- Module path: /lib/modules/${NEW_KERNEL_VERSION}/kernel/drivers/md/"
        echo "- Config backup: /etc/mdadm/mdadm.conf.${NEW_KERNEL_VERSION}"
        echo
        echo "Post-reboot verification steps:"
        echo "1. Check /proc/mdstat"
        echo "2. Run mdadm --detail /dev/mdX"
        echo "3. Verify /etc/mdadm/mdadm.conf"
    fi

    return 0
}

# Append a single token to GRUB_CMDLINE_LINUX_DEFAULT only if it is not already
# present (whole-word match), so re-runs / overlapping setups don't create
# duplicates like "nohibernate nohibernate".
ensure_cmdline_param() {
    local param="$1"
    if grep -q '^GRUB_CMDLINE_LINUX_DEFAULT=' /etc/default/grub; then
        local current
        current=$(grep '^GRUB_CMDLINE_LINUX_DEFAULT=' /etc/default/grub | head -1 \
            | sed -E 's/^GRUB_CMDLINE_LINUX_DEFAULT="?([^"]*)"?.*/\1/')
        case " ${current} " in
            *" ${param} "*) return 0 ;;  # already present
        esac
        sed -i "s|\(GRUB_CMDLINE_LINUX_DEFAULT=\"[^\"]*\)|\1 ${param}|" /etc/default/grub
    else
        echo "GRUB_CMDLINE_LINUX_DEFAULT=\"${param}\"" >> /etc/default/grub
    fi
}

setup_grub() {
    local new_kernel="$1"
    local type=$2
    local grub_entry="Advanced options for Ubuntu>Ubuntu, with Linux ${new_kernel}"
    local ubuntu_version=""

    if [ -r /etc/os-release ]; then
        ubuntu_version=$(. /etc/os-release && printf '%s' "${VERSION_ID:-}")
    fi

    if [ -z "$ubuntu_version" ]; then
        echo "Unable to determine the Ubuntu version for GRUB setup" >&2
        return 1
    fi

    if [[ "$type" != "tdx" && "$type" != "snp" ]]; then
        echo "Invalid type: $type. Must be 'tdx' or 'snp'." >&2
        return 1
    fi

    echo "Setting up GRUB for kernel ${new_kernel}..."
    
    # Ensure GRUB directory exists
    mkdir -p /boot/grub
    
    # Backup current GRUB config
    if [ -f /etc/default/grub ]; then
        cp /etc/default/grub "/etc/default/grub.backup.$(date +%Y%m%d_%H%M%S)"
    fi

    # Keep the base default release-neutral. The drop-in below selects the
    # requested custom kernel only while this Ubuntu release is installed.
    sed -i '/^GRUB_DEFAULT=/d' /etc/default/grub
    echo 'GRUB_DEFAULT=0' > /etc/default/grub.new
    cat /etc/default/grub >> /etc/default/grub.new
    mv /etc/default/grub.new /etc/default/grub
    
    if [[ "$type" == "tdx" ]]; then
        # Add each required kernel parameter independently (idempotent).
        ensure_cmdline_param "nohibernate"
        ensure_cmdline_param "kvm_intel.tdx=on"
    fi

    if [[ "$type" == "snp" ]]; then
        if grep -q '^GRUB_CMDLINE_LINUX=".*\biommu=pt\b.*"' /etc/default/grub; then
            sed -i '/^GRUB_CMDLINE_LINUX=".*"/ s/\biommu=pt\b//' /etc/default/grub
        fi
    fi
    
    # Force menu to always show and set reasonable timeout
    sed -i 's/^GRUB_TIMEOUT_STYLE=.*/GRUB_TIMEOUT_STYLE=menu/' /etc/default/grub
    sed -i 's/^GRUB_TIMEOUT=.*/GRUB_TIMEOUT=5/' /etc/default/grub
    
    # Remove any hidden timeout settings
    sed -i '/^GRUB_HIDDEN_TIMEOUT=/d' /etc/default/grub
    
    # Ensure GRUB_RECORDFAIL_TIMEOUT is set
    if ! grep -q '^GRUB_RECORDFAIL_TIMEOUT=' /etc/default/grub; then
        echo 'GRUB_RECORDFAIL_TIMEOUT=5' >> /etc/default/grub
    fi

    # Select the exact kernel instead of assuming it sorts as menu entry zero.
    # Limit the override to this Ubuntu release so a future release upgrade
    # automatically returns to its newer distro kernel.
    mkdir -p /etc/default/grub.d
    {
        echo "# Custom kernel selection for Ubuntu ${ubuntu_version}"
        echo '[ -r /etc/os-release ] && . /etc/os-release'
        echo "if [ \"\${VERSION_ID:-}\" = \"${ubuntu_version}\" ]; then"
        echo "    GRUB_DEFAULT=\"${grub_entry}\""
        echo 'fi'
    } > "/etc/default/grub.d/99-${type}-kernel.cfg"
    
    # Force regeneration of grub.cfg and initramfs
    update-initramfs -u -k "${new_kernel}"
    update-grub2 || update-grub

    if ! grep -Fq "menuentry 'Ubuntu, with Linux ${new_kernel}'" /boot/grub/grub.cfg; then
        echo "Failed to find the requested kernel in GRUB: ${new_kernel}" >&2
        return 1
    fi

    # For UEFI systems, ensure the boot entry is updated
    if [ -d /sys/firmware/efi ]; then
        if command -v efibootmgr >/dev/null 2>&1; then
            # Get the current boot order
            current_order=$(efibootmgr | grep BootOrder: | cut -d: -f2 | tr -d ' ')
            
            # Get Ubuntu's boot entry
            ubuntu_entry=$(efibootmgr | grep -i ubuntu | grep -v -i windows | head -n1 | cut -c5-8)
            
            if [ -n "$ubuntu_entry" ] && [ -n "$current_order" ]; then
                # Move Ubuntu's entry to the front if it's not already there
                if [ "${current_order:0:4}" != "$ubuntu_entry" ]; then
                    new_order="${ubuntu_entry},${current_order}"
                    efibootmgr -o "${new_order}"
                fi
            fi
        fi
    fi

    # Use the exact submenu entry for both persistent and one-shot selection.
    if command -v grub-set-default >/dev/null 2>&1; then
        grub-set-default "${grub_entry}"
        echo "Set default boot entry using grub-set-default"
    fi

    if command -v grub-reboot >/dev/null 2>&1; then
        grub-reboot "${grub_entry}"
        echo "Set next boot entry using grub-reboot"
    fi

    echo "GRUB configuration completed successfully for kernel ${new_kernel}"
    return 0
}

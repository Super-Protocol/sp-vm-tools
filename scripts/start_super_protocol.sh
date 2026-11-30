#!/bin/bash

set -euo pipefail;

# Add error handler
trap 'exit_handler $? $LINENO' ERR

exit_handler() {
    local exit_code=$1
    local line_number=$2
    echo "Error on line $line_number: Command exited with status $exit_code"
    exit $exit_code
}

# Partially written decompression output. Tracked globally so that an interrupt
# or an early exit does not leave a stale multi-gigabyte .part file behind.
DECOMPRESS_TMP_FILE=""

cleanup_decompress_tmp() {
    if [[ -n "${DECOMPRESS_TMP_FILE}" ]]; then
        rm -f "${DECOMPRESS_TMP_FILE}"
        DECOMPRESS_TMP_FILE=""
    fi
}

trap 'cleanup_decompress_tmp' EXIT
trap 'cleanup_decompress_tmp; exit 130' INT
trap 'cleanup_decompress_tmp; exit 143' TERM

# Default values
SCRIPT_DIR=$( cd "$( dirname "$0" )" && pwd )
# shellcheck disable=SC1091
source "${SCRIPT_DIR}/common.sh"

STORJ_TOKEN="1UXqNMwov41q9TgHmyopNg5q2giQ8aTdh1gjKWKjfbWPFrcrnhenp6QZfd5ukyVnYXDx9Cok6RtnQMMnXmoZPrSUMNGZGF9KuLCzvRNmQYHowX14C2xAxtJeH6VCuNX39ist4bRE9L5VT3k41frDVh3cG1gZvsqh4EaDeaJyV6U4xVaqXqULnSb9PozqU97VVLWhfwdnj6XgUM59Wzq7yo7vn8RxwSyn8H74TEiLNGUPPA3frsYZuoqWQkNzbiYev5ByWeLro1TXo7DogD4WALCKfEmpwHs9j9rsX5WZvvZ13ourTiuZp5vTTZkByB2ibxUJqkSoZSpCNVtmDToNVKkMREVySe"
RELEASE_REPO="Super-Protocol/sp-vm"
RELEASE_ASSET="vm.json"

DEFAULT_CORES=$(( $(nproc) - 2 )) # All cores minus 2
DEFAULT_MEM=$(( $(free -g | awk '/^Mem:/{print $2}') - 8 ))
DEFAULT_CACHE="${HOME}/.cache/superprotocol" # Default cache path

DEFAULT_IP_ADDRESS="0.0.0.0"
DEFAULT_SSH_PORT=2222
DEFAULT_WG_PORT=51820
DEFAULT_SWARM_DB_GOSSIP_PORT=7946
DEFAULT_DNS_PORT=53
DEFAULT_PKI_VM_MEASURE_PORT=9180
DEFAULT_GUEST_CID=3

DEFAULT_NETDEV_MODE="user"       # user | tap
DEFAULT_BRIDGE="swarmbr0"
NETDEV_MODE="${DEFAULT_NETDEV_MODE}"
BRIDGE="${DEFAULT_BRIDGE}"
TAP_IFACE=""

LOG_FILE=""
DEFAULT_MAC_PREFIX="52:54:00:12:34"
DEFAULT_MAC_SUFFIX="56"
QEMU_PATH=""
QEMU_MAJOR_VERSION=0
QEMU_MINOR_VERSION=0
TDX_MODERN_STACK=false
QEMU_FIRMWARE_PARAMS=""
DEFAULT_DEBUG=false
LOCAL_BUILD_DIR=""

# VM mode
VM_MODE=""
DEFAULT_VM_MODE="untrusted"  # Can be "untrusted", "tdx", or "sev-snp"
TDX_SUPPORT=$(lscpu | grep -i tdx || echo "")
SEV_SNP_SUPPORT=$(lscpu | grep -i sev_snp || echo "")

# Function to get the next available guest-cid and nic_id numbers
get_next_available_id() {
    local base_id=$1
    local check_type=$2
    local max_id=10
    for (( id=$base_id; id<=$max_id; id++ )); do
        if [[ "$check_type" == "guest-cid" ]]; then
            if ! lsof -i :$id &>/dev/null; then
                echo $id
                return
            fi
        elif [[ "$check_type" == "nic_id" ]]; then
            if ! ip link show nic_id$id &>/dev/null; then
                echo $id
                return
            fi
        fi
    done
    echo "No available ID found for $check_type"
    exit 1
}

# Function to display usage
usage() {
    echo "Usage: $0 [OPTIONS]"
    echo ""
    echo "Options:"
    echo "  --cores <number>               Number of CPU cores (default: ${DEFAULT_CORES})"
    echo "  --mem <size>                   Amount of memory (default: ${DEFAULT_MEM})"
    echo "  --gpu <gpu_id>                 Specify GPU(s) (default: all available gpu, specify --gpu none to disable gpu passthrough)"
    echo "  --state_disk_path <path>       Path to state disk image (default: <cache>/state_disk.qcow2)"
    echo "  --state_disk_size <size>       Size of state disk (default: autodetermining, but no less than 512G)"
    echo "  --provider_config_disk_path    <path> Path to temp privider config disk image (default: <cache>/provider_config.img)"
    echo "  --cache <path>                 Cache directory (default: ${DEFAULT_CACHE})"
    echo "  --provider_config <file>       Provider configuration file (default: no)"
    echo "  --mac_address <address>        MAC address (default: ${DEFAULT_MAC_PREFIX}:${DEFAULT_MAC_SUFFIX})"
    echo "  --ip_address <address>         IP address (default: ${DEFAULT_IP_ADDRESS})"
    echo "  --ssh_port <port>              SSH port (default: ${DEFAULT_SSH_PORT})"
    echo "  --wg_port <port>               WireGuard port (default: ${DEFAULT_WG_PORT})"
    echo "  --http_port <port>             HTTP port (default: no port forward)"
    echo "  --https_port <port>            HTTPS port (default: no port forward)"
    echo "  --pki_port <port>              PKI port (default: no port forward)"
    echo "  --pki_vm_measure_port <port>   Forward VM measurement endpoint /api/v1/getMeasure (default: no port forward; guest port: ${DEFAULT_PKI_VM_MEASURE_PORT})"
    echo "  --swarm_db_gossip_port <port>  Swarm DB Gossip Port (default: ${DEFAULT_SWARM_DB_GOSSIP_PORT})"
    echo "  --dns_port <port>              DNS port (default: ${DEFAULT_DNS_PORT})"
    echo "  --log_file <file>              Log file (default: no)"
    echo "  --debug <true|false>           Enable debug mode (default: ${DEFAULT_DEBUG})"
    echo "  --release <name>               Release name (default: latest)"
    echo "  --mode <mode>                  VM mode: untrusted, tdx, sev-snp (default: ${DEFAULT_VM_MODE})"
    echo "  --guest-cid <id>               Guest CID for vsock (default: ${DEFAULT_GUEST_CID})"
    echo "  --build_dir <path>             Path to the local builded kata container (default: no)"
    echo "  --netdev_mode <user|tap>       QEMU netdev backend (default: ${DEFAULT_NETDEV_MODE})"
    echo "  --bridge <name>                Bridge to attach tap to in tap mode (default: ${DEFAULT_BRIDGE})"
    echo "  --tap_iface <name>             Explicit tap interface name (default: sw-tap<nic_id>)"
    echo "  --apt-mirror <url>             Ubuntu package mirror (or set APT_MIRROR)"
    echo ""
}

# Initialize parameters
VM_CPU=${DEFAULT_CORES}
VM_RAM=${DEFAULT_MEM}
USED_GPUS=() # List of used GPUs (to be filled dynamically)
GUEST_CID=${DEFAULT_GUEST_CID}
CACHE=${DEFAULT_CACHE}
STATE_DISK_PATH=""
STATE_DISK_SIZE=0
MAC_ADDRESS=${DEFAULT_MAC_PREFIX}:${DEFAULT_MAC_SUFFIX}
PROVIDER_CONFIG=""
DEBUG_MODE=${DEFAULT_DEBUG}
VM_IP=""
SPNET_GW=""
SPNET_MAC=""
RELEASE=""
RELEASE_FILEPATH=""

IP_ADDRESS=${DEFAULT_IP_ADDRESS}
SSH_PORT=${DEFAULT_SSH_PORT}
WG_PORT=${DEFAULT_WG_PORT}
HTTP_PORT=""
HTTPS_PORT=""
PKI_PORT=""
PKI_VM_MEASURE_PORT=""
SWARM_DB_GOSSIP_PORT=${DEFAULT_SWARM_DB_GOSSIP_PORT}
DNS_PORT=${DEFAULT_DNS_PORT}
BASE_CID=$(get_next_available_id 2 guest-cid)
BASE_NIC=$(get_next_available_id 0 nic_id)

BIOS_PATH=""
IMAGE_PATH=""
ROOTFS_HASH_PATH=""
KERNEL_PATH=""
PROVIDER_CONFIG_DISK_PATH=""
SNP_VCPU="EPYC-v4"
PHYS_BITS=48

parse_args() {
    # Parse arguments
    while [[ "$#" -gt 0 ]]; do
        case $1 in
            --cores) VM_CPU=$2; shift ;;
            --mem) VM_RAM=$(echo $2 | sed 's/G//'); shift ;;
            --gpu) USED_GPUS+=("${2#0000:}"); shift ;;
            --state_disk_path) STATE_DISK_PATH=$2; shift ;;
            --state_disk_size) STATE_DISK_SIZE=$2; shift ;;
            --provider_config_disk_path) PROVIDER_CONFIG_DISK_PATH=$2; shift ;;
            --cache) CACHE=$2; shift ;;
            --provider_config) PROVIDER_CONFIG=$2; shift ;;
            --mac_address) MAC_ADDRESS=$2; shift ;;
            --ip_address) IP_ADDRESS=$2; shift ;;
            --ssh_port) SSH_PORT=$2; shift ;;
            --wg_port) WG_PORT=$2; shift ;;
            --http_port) HTTP_PORT=$2; shift ;;
            --https_port) HTTPS_PORT=$2; shift ;;
            --pki_port) PKI_PORT=$2; shift ;;
            --pki_vm_measure_port) PKI_VM_MEASURE_PORT=$2; shift ;;
            --swarm_db_gossip_port) SWARM_DB_GOSSIP_PORT=$2; shift;;
            --dns_port) DNS_PORT=$2; shift ;;
            --log_file) LOG_FILE=$2; shift ;;
            --debug) DEBUG_MODE=$2; shift ;;
            --release) RELEASE=$2; shift ;;
            --mode) VM_MODE=$2; shift ;;
            --guest-cid) GUEST_CID=$2; shift ;;
            --build_dir) LOCAL_BUILD_DIR=$2; shift ;;
            --netdev_mode) NETDEV_MODE=$2; shift ;;
            --bridge) BRIDGE=$2; shift ;;
            --tap_iface) TAP_IFACE=$2; shift ;;
            --apt-mirror|--apt-mirror=*)
                take_apt_mirror_option "$@" || exit 1
                if [[ "$APT_MIRROR_SHIFT" -eq 2 ]]; then
                    shift
                fi
                ;;
            --help) usage; exit 0;;
            *) echo "Unknown parameter: $1"; usage ; exit 1 ;;
        esac
        shift
    done
}

get_cbitpos() {
    modprobe cpuid
    EBX=$(dd if=/dev/cpu/0/cpuid ibs=16 count=32 skip=134217728 | tail -c 16 | od -An -t u4 -j 4 -N 4 | sed -re 's|^ *||')
    CBITPOS=$((EBX & 0x3f))
    echo "Detected cbitpos: $CBITPOS"
}

detect_cpu_type() {
    if [[ -n "$VM_MODE" ]]; then
        echo "CPU type was overwritten by '--mode' cmd arg. value: '$VM_MODE'";
        return;
    fi

    if [[ -n "$TDX_SUPPORT" ]]; then
        VM_MODE="tdx";
    elif [[ -n "$SEV_SNP_SUPPORT" ]]; then
        VM_MODE="sev-snp";
    fi

    if [[ -z "$VM_MODE" ]]; then
        echo "failed to detect CPU type, using default: '$DEFAULT_VM_MODE'";
        VM_MODE="$DEFAULT_VM_MODE";
    else
        echo "detected CPU type: $VM_MODE";
    fi
}

detect_snp_vCPU() {
    CPU_MODEL=$(lscpu | grep "^Model name:" | sed 's/Model name: *//')
    if [[ ! "$CPU_MODEL" =~ "AMD" ]]; then
        echo "ERROR: This function is only intended for AMD processors."
        exit 1
    fi
    AMD_GEN="unknown"
    if [[ "$CPU_MODEL" =~ ^AMD[[:space:]]*EPYC[[:space:]]*7[0-9]{2}3.*$ ]]; then
        echo "AMD Milan CPU Found"
        AMD_GEN="Milan"
        SNP_VCPU="EPYC-v3"
    elif [[ "$CPU_MODEL" =~ ^AMD[[:space:]]*EPYC[[:space:]]*9[0-9]{2}4.*$ ]]; then
        echo "This processor is AMD Genoa."
        AMD_GEN="Genoa"
        SNP_VCPU="EPYC-v4"
    elif [[ "$CPU_MODEL" =~ ^AMD[[:space:]]*EPYC[[:space:]]*9[0-9]{2}5.*$ ]]; then
        echo "This processor is AMD Turin."
        AMD_GEN="Turin"
        SNP_VCPU="EPYC-v4"
    else
        echo "Unknown AMD CPU model: $CPU_MODEL. Defaulting to vCPU: $SNP_VCPU"
    fi
}

detect_phys_bits() {
    # Parse the "Address sizes" line from lscpu and extract the virtual bits number.
    # Example line: "Address sizes:                        43 bits physical, 48 bits virtual"
    local line virtual_bits
    line=$(lscpu | grep "Address sizes" || true)
    if [[ -z "$line" ]]; then
        echo "Warning: could not detect address sizes via lscpu"
        return 0
    fi

    # Extract the number that precedes "bits virtual" (portable approach)
    virtual_bits=$(echo "$line" | grep -oE '[0-9]+ bits virtual' | grep -oE '[0-9]+' || true)
    if [[ -z "$virtual_bits" ]]; then
        echo "Warning: failed to parse virtual bits from: $line"
        return 0
    fi

    echo "Detected virtual address bits: $virtual_bits"
    # Cap the value at 52 as requested
    if (( virtual_bits > 52 )); then
        echo "Capping physical bits to 52"
        PHYS_BITS=52
    else
        PHYS_BITS=$virtual_bits
    fi
}

find_qemu_path() {
    local qemu_locations=(
        "/opt/sp-qemu-tdx-10.2/bin/qemu-system-x86_64"
        "/opt/sp-qemu-tdx-9.2/bin/qemu-system-x86_64"
        "/usr/local/bin/qemu-system-x86_64"
        "/usr/bin/qemu-system-x86_64"
        "/bin/qemu-system-x86_64"
        "/usr/local/sbin/qemu-system-x86_64"
        "/usr/sbin/qemu-system-x86_64"
    )
    
    for location in "${qemu_locations[@]}"; do
        if [[ -x "$location" ]]; then
            QEMU_PATH="$location"
            echo "Found QEMU at: $QEMU_PATH"
            return 0
        fi
    done
    
    echo "Error: Could not find qemu-system-x86_64 executable"
    exit 1
}

check_qemu_version() {
    local min_major=9
    local ver major minor
    ver=$("${QEMU_PATH}" --version 2>/dev/null | head -1)
    major=$(echo "${ver}" | sed -nE 's/.*version ([0-9]+).*/\1/p')
    minor=$(echo "${ver}" | sed -nE 's/.*version [0-9]+\.([0-9]+).*/\1/p')
    if [[ -z "${major}" ]]; then
        echo "Error: could not parse QEMU version from: '${ver}'"
        exit 1
    fi
    QEMU_MAJOR_VERSION=${major}
    QEMU_MINOR_VERSION=${minor:-0}
    if (( major < min_major )); then
        echo "Error: QEMU major version ${major} is too old (need >= ${min_major})."
        echo "Found: ${ver} at ${QEMU_PATH}"
        echo "iommufd-based passthrough requires QEMU >= 9.0."
        echo "Re-run the bootstrap script matching this host (bootstrap_tdx.sh or bootstrap_snp.sh)."
        exit 1
    fi
    # QEMU 9.2 from Canonical and QEMU 10+ use the upstream TDX KVM UAPI
    # (typed KVM_X86_TDX_VM, supported_xfam and guest_memfd).  Older Intel
    # QEMU 9.0 snapshots use the incompatible v20 development UAPI.
    if (( major > 9 || (major == 9 && QEMU_MINOR_VERSION >= 2) )); then
        TDX_MODERN_STACK=true
    fi

    # The standalone /opt build intentionally does not bundle generic PC ROMs.
    # Reuse the complete ROM set installed with sp-qemu-tdx (including
    # efi-virtio.rom); confidential firmware is still selected with -bios.
    if [[ "${QEMU_PATH}" == /opt/sp-qemu-tdx-9.2/* ]]; then
        QEMU_FIRMWARE_PARAMS="-L /usr/local/share/qemu"
    fi

    echo "QEMU version OK: ${ver} (${QEMU_PATH}, modern_tdx=${TDX_MODERN_STACK})"
}

download_release() {
    RELEASE_NAME=$1
    ASSET_NAME=$2
    TARGET_DIR=$3
    REPO=$4

    if [[ -z "${LOCAL_BUILD_DIR}" ]]; then
        # Check if release name is provided or not
        if [[ -z "${RELEASE_NAME}" ]]; then
            echo "No release name provided. Fetching the latest release..."
            LATEST_TAG=$(curl -s https://api.github.com/repos/$REPO/releases/latest | jq -r '.tag_name')
            if [[ -z "${LATEST_TAG}" ]]; then
                echo "Failed to fetch the latest release tag."
                exit 1
            fi
            RELEASE_NAME=${LATEST_TAG}
            RELEASE=${LATEST_TAG}
        fi

        echo "Fetching release: ${RELEASE_NAME}"
        RELEASE_URL="https://api.github.com/repos/${REPO}/releases/tags/${RELEASE_NAME}"

        # Fetch the release information
        RESPONSE=$(curl -s $RELEASE_URL)

        # Check if the release was fetched correctly
        if [[ $(echo "$RESPONSE" | jq -r '.message') == "Not Found" ]]; then
            echo "Release not found!"
            exit 1
        fi

        # Extract the browser_download_url of the specified asset
        ASSET_URL=$(echo "${RESPONSE}" | jq -r ".assets[] | select(.name == \"${ASSET_NAME}\") | .browser_download_url")

        # Check if the asset exists
        if [[ -z "${ASSET_URL}" ]]; then
            echo "Asset \"${ASSET_NAME}\" not found!"
            exit 1
        fi

        # Create the target directory if it doesn't exist
        TARGET_DIR="${TARGET_DIR}/${RELEASE_NAME}"
        mkdir -p "${TARGET_DIR}"

        # Download the asset to the specified directory
        echo "Downloading ${ASSET_NAME} to ${TARGET_DIR}..."
        curl -L "${ASSET_URL}" -o "${TARGET_DIR}/${ASSET_NAME}"

        if [[ -f "${TARGET_DIR}/${ASSET_NAME}" && -s "${TARGET_DIR}/${ASSET_NAME}" ]]; then
            echo "Download complete! File saved to ${TARGET_DIR}/${ASSET_NAME}"
        else
            echo "Download failed or the file is empty!"
            exit 1
        fi
    else
        TARGET_DIR="${LOCAL_BUILD_DIR}";
    fi
    RELEASE_FILEPATH="${TARGET_DIR}/${ASSET_NAME}"
}

# Verify a file against an expected sha256 and, optionally, an expected size.
# Returns non-zero on mismatch instead of exiting, so callers can re-download.
verify_file() {
    local path=$1
    local expected_sha256=$2
    local expected_size=$3

    if [[ -n "${expected_size}" ]]; then
        local actual_size
        actual_size=$(stat -c%s "$path")
        if [[ "${actual_size}" != "${expected_size}" ]]; then
            echo "Size mismatch for $(basename "$path"): expected ${expected_size}, got ${actual_size}."
            return 1
        fi
    fi

    local actual_sha256
    actual_sha256=$(sha256sum "$path" | awk '{print $1}')
    if [[ "${actual_sha256}" != "${expected_sha256}" ]]; then
        echo "Checksum mismatch for $(basename "$path"): expected ${expected_sha256}, got ${actual_sha256}."
        return 1
    fi

    return 0
}

# Fail early if a directory cannot hold the given number of bytes.
# A missing or unknown size is treated as "nothing to check".
check_free_space() {
    local directory=$1
    local needed=$2
    local what=$3

    [[ -n "${needed}" ]] || return 0

    local available
    available=$(df --output=avail -B1 "${directory}" | tail -n1 | tr -d ' ')
    [[ -n "${available}" ]] || return 0

    if (( available < needed )); then
        echo "Error: not enough free space in ${directory} to ${what}: need ${needed} bytes, have ${available}."
        exit 1
    fi
}

# Stream-decompress an archive into its target path, verifying the result.
# Nothing is written to the final path until the checks pass.
decompress_release_file() {
    local archive=$1
    local target=$2
    local compression=$3
    local expected_sha256=$4
    local expected_size=$5
    local tmp_target="${target}.part"

    if [[ "${compression}" != "zstd" ]]; then
        echo "Error: unsupported compression '${compression}' (supported: zstd)"
        exit 1
    fi

    if ! command -v zstd &> /dev/null; then
        echo "Error: zstd is required to unpack $(basename "$archive") but is not installed."
        exit 1
    fi

    # Re-checked here because the archive itself now occupies part of the space
    # that the earlier pre-download check saw as free.
    check_free_space "$(dirname "$target")" "${expected_size}" "unpack $(basename "$archive")"

    echo "Unpacking $(basename "$archive") to ${target}..."
    # Also clears a .part left over by a previous run that was killed outright.
    rm -f "$tmp_target"
    DECOMPRESS_TMP_FILE="$tmp_target"
    if ! zstd -dc -- "$archive" > "$tmp_target"; then
        echo "Error: Failed to unpack $(basename "$archive")"
        cleanup_decompress_tmp
        exit 1
    fi

    if ! verify_file "$tmp_target" "$expected_sha256" "$expected_size"; then
        echo "Error: Verification failed for $(basename "$target") after unpacking."
        cleanup_decompress_tmp
        exit 1
    fi

    mv "$tmp_target" "$target"
    DECOMPRESS_TMP_FILE=""
    echo "Successfully unpacked and verified $(basename "$target")."
}

parse_and_download_release_files() {
    RELEASE_JSON=$1
    DOWNLOAD_DIR=$(dirname ${RELEASE_JSON})

    echo "Parsing release JSON at: ${RELEASE_JSON}"

    # First, validate that we can read all required entries from JSON
    required_keys=()
    if [[ "${VM_MODE}" == "sev-snp" ]]; then
        required_keys=("image" "bios_amd" "kernel" "rootfs_hash")
    elif [[ "${TDX_MODERN_STACK}" == true ]]; then
        required_keys=("image" "bios_tdx" "kernel" "rootfs_hash")
    else
        required_keys=("image" "bios" "kernel" "rootfs_hash")
    fi

    for key in "${required_keys[@]}"; do
        if ! jq -e ".${key}" "${RELEASE_JSON}" > /dev/null; then
            echo "Error: Required key '${key}' not found in release JSON"
            exit 1
        fi
    done

    while read -r entry <&3; do
        key=$(echo "$entry" | jq -r '.key')
        bucket=$(echo "$entry" | jq -r '.value.bucket')
        prefix=$(echo "$entry" | jq -r '.value.prefix')
        filename=$(echo "$entry" | jq -r '.value.filename')
        sha256=$(echo "$entry" | jq -r '.value.sha256')
        compression=$(echo "$entry" | jq -r '.value.compression // empty')
        unc_filename=$(echo "$entry" | jq -r '.value.uncompressed_filename // empty')
        unc_sha256=$(echo "$entry" | jq -r '.value.uncompressed_sha256 // empty')
        unc_size=$(echo "$entry" | jq -r '.value.uncompressed_size // empty')

        echo "Processing entry - key: ${key}, filename: ${filename}"

        local_path="$DOWNLOAD_DIR/$filename"

        # The format is taken from the release JSON, never guessed from the file name.
        case "${compression}" in
            "")
                # Legacy build: the downloaded file is used as is.
                target_path="$local_path"
                ;;
            zstd)
                if [[ -z "${unc_filename}" ]] || [[ -z "${unc_sha256}" ]]; then
                    echo "Error: entry '${key}': compression=zstd but uncompressed_filename/uncompressed_sha256 is missing"
                    exit 1
                fi
                target_path="$DOWNLOAD_DIR/$unc_filename"
                ;;
            *)
                echo "Error: entry '${key}': unsupported compression '${compression}' (supported: zstd)"
                exit 1
                ;;
        esac

        case $key in
            image) IMAGE_PATH=$target_path; echo "Set IMAGE_PATH to ${target_path}" ;;
            kernel) KERNEL_PATH=$target_path; echo "Set KERNEL_PATH to ${target_path}" ;;
            rootfs_hash) ROOTFS_HASH_PATH=$target_path; echo "Set ROOTFS_HASH_PATH to ${target_path}" ;;
            bios)
                if [[ "${VM_MODE}" != "sev-snp" ]] && [[ "${TDX_MODERN_STACK}" != true ]]; then
                    BIOS_PATH=$target_path
                    echo "Set BIOS_PATH to ${target_path} (QEMU ${QEMU_MAJOR_VERSION})"
                fi
                ;;
            bios_tdx)
                if [[ "${VM_MODE}" != "sev-snp" ]] && [[ "${TDX_MODERN_STACK}" == true ]]; then
                    BIOS_PATH=$target_path
                    echo "Set BIOS_PATH to ${target_path} (QEMU ${QEMU_MAJOR_VERSION})"
                fi
                ;;
            bios_amd)
                if [[ "${VM_MODE}" == "sev-snp" ]]; then
                    BIOS_PATH=$target_path
                    echo "Set BIOS_PATH to ${target_path}"
                fi
                ;;
            *) echo "Warning: Unknown key ${key} in release JSON" ;;
        esac

        # Skip downloading firmware files not needed for this mode/version
        if [[ "$key" == "bios" ]] && { [[ "${VM_MODE}" == "sev-snp" ]] || [[ "${TDX_MODERN_STACK}" == true ]]; }; then
            echo "Skipping $filename (mode=${VM_MODE}, qemu=${QEMU_MAJOR_VERSION})"
            continue
        fi
        if [[ "$key" == "bios_tdx" ]] && { [[ "${VM_MODE}" == "sev-snp" ]] || [[ "${TDX_MODERN_STACK}" != true ]]; }; then
            echo "Skipping $filename (mode=${VM_MODE}, qemu=${QEMU_MAJOR_VERSION})"
            continue
        fi
        if [[ "$key" == "bios_amd" ]] && [[ "${VM_MODE}" != "sev-snp" ]]; then
            echo "Skipping $filename (mode=${VM_MODE})"
            continue
        fi

        # For compressed entries: a valid decompressed file means nothing has to be fetched at all
        if [[ -n "${compression}" ]] && [[ -f "$target_path" ]]; then
            if verify_file "$target_path" "$unc_sha256" "$unc_size"; then
                echo "File $unc_filename already exists and checksum is valid. Skipping download."
                continue
            fi
            if [[ -n "${LOCAL_BUILD_DIR}" ]]; then
                echo "Error: Checksum mismatch for existing file $unc_filename builded locally."
                exit 1
            fi
            echo "Warning: Checksum mismatch for existing file $unc_filename. Unpacking again."
            rm -f "$target_path"
        fi

        # Fail before spending bandwidth on an archive that cannot be unpacked here.
        if [[ -n "${compression}" ]]; then
            check_free_space "$DOWNLOAD_DIR" "$unc_size" "download and unpack $filename"
        fi

        # Check existing downloaded file
        need_download=true
        if [[ -f "$local_path" ]]; then
            if verify_file "$local_path" "$sha256" ""; then
                if [[ -z "${compression}" ]]; then
                    echo "File $filename already exists and checksum is valid. Skipping download."
                    continue
                fi
                echo "File $filename already exists and checksum is valid. Skipping download."
                need_download=false
            else
                if [[ -z "${LOCAL_BUILD_DIR}" ]]; then
                    echo "Warning: Checksum mismatch for existing file $filename. Downloading again."
                    rm -f "$local_path"
                else
                    echo "Error: Checksum mismatch for existing file $filename builded locally."
                    exit 1;
                fi
            fi
        fi

        if [[ "${need_download}" == true ]]; then
            echo "Downloading $filename from sj://$bucket/$prefix/$filename to $local_path..."
            uplink cp --parallelism 16 --interactive=false --analytics=false --progress --access ${STORJ_TOKEN} "sj://$bucket/$prefix/$filename" "$local_path"

            computed_sha256=$(sha256sum "$local_path" | awk '{print $1}')
            if [[ "$computed_sha256" != "$sha256" ]]; then
                echo "Error: Checksum mismatch for $filename after download. Expected $sha256, got $computed_sha256."
                exit 1
            else
                echo "Successfully downloaded and verified $filename."
            fi
        fi

        if [[ -n "${compression}" ]]; then
            decompress_release_file "$local_path" "$target_path" "$compression" "$unc_sha256" "$unc_size"
            if [[ -z "${LOCAL_BUILD_DIR}" ]]; then
                rm -f "$local_path"
            fi
        fi
    done 3< <(jq -c 'to_entries[]' "$RELEASE_JSON")

    # Verify that all required paths are set
    if [[ -z "${IMAGE_PATH}" ]] || [[ -z "${BIOS_PATH}" ]] || [[ -z "${ROOTFS_HASH_PATH}" ]] || [[ -z "${KERNEL_PATH}" ]]; then
        echo "Error: Not all required files were processed successfully"
        echo "IMAGE_PATH: ${IMAGE_PATH}"
        echo "BIOS_PATH: ${BIOS_PATH}"
        echo "ROOTFS_HASH_PATH: ${ROOTFS_HASH_PATH}"
        echo "KERNEL_PATH: ${KERNEL_PATH}"
        exit 1
    fi
}

check_packages() {
    if [[ "$EUID" -ne 0 ]]; then
        echo "This script must be run as root. Please use sudo."
        exit 1
    fi

    # Check for uplink binary
    if ! command -v uplink &> /dev/null; then
        echo "Uplink is not installed. Installing..."
        curl -L https://github.com/storj/storj/releases/latest/download/uplink_linux_amd64.zip -o uplink_linux_amd64.zip
        apt update && apt install -y unzip
        unzip -o uplink_linux_amd64.zip
        sudo install uplink /usr/local/bin/uplink
        # cleanup
        rm uplink_linux_amd64.zip
        rm uplink
    fi

    # Check nc
    if ! command -v nc &> /dev/null; then
        echo "nc is not installed. Installing..."
        apt update && apt install -y netcat-openbsd;
    fi

    # Check zstd (needed to unpack compressed VM images)
    if ! command -v zstd &> /dev/null; then
        echo "zstd is not installed. Installing..."
        apt update && apt install -y zstd;
    fi

}

prepare_gpus_for_vfio() {
    local gpu_ids=("$@")

    # Detect NVSwitch devices (old code for compatibility)
    local nvswitch_ids=($(lspci -mm -n -d 10de:22a3 | cut -d' ' -f1))
    echo "Debug: Found NVSwitch devices: ${nvswitch_ids[@]}"

    # Detect CX7 Bridge devices for NVLink management
    local cx7_bridge_ids=()
    echo "Scanning for CX7 Bridge devices..."
    for dev_path in /sys/bus/pci/devices/*/; do
        dev_bdf=$(basename "$dev_path")
        vpd_file="${dev_path}vpd"
        
        # Check if device has VPD file and contains SW_MNG marker
        if [[ -f "$vpd_file" ]] && grep -q "SW_MNG" "$vpd_file" 2>/dev/null; then
            # Get device info to confirm it's ConnectX-7
            device_info=$(lspci -s "$dev_bdf" 2>/dev/null || echo "Unknown device")
            if [[ $device_info == *"Mellanox"* && $device_info == *"ConnectX-7"* ]]; then
                # Remove 0000: prefix for consistency with other device arrays
                dev_short=${dev_bdf#0000:}
                cx7_bridge_ids+=("$dev_short")
                echo "Found CX7 Bridge device: $dev_short"
            fi
        fi
    done
    
    echo "Debug: Found CX7 Bridge devices: ${cx7_bridge_ids[@]}"

    echo "Loading VFIO modules..."
    modprobe vfio
    modprobe vfio-pci

    # Function to bind device to vfio-pci
    bind_to_vfio() {
        local device=$1
        local device_type=$2

        echo "Preparing $device_type $device for VFIO passthrough"

        # Check current driver
        local current_driver=$(lspci -k -s "$device" | grep "Kernel driver in use:" | awk '{print $5}')
        echo "Current driver for $device_type $device: $current_driver"

        if [[ "$current_driver" != "vfio-pci" ]]; then
            # Unbind from current driver if bound
            if [[ -e "/sys/bus/pci/devices/0000:$device/driver" ]]; then
                echo "Unbinding from current driver"
                echo "0000:$device" > /sys/bus/pci/devices/0000:$device/driver/unbind 2>/dev/null || true
            fi

            # Add to vfio-pci
            echo "Adding device to vfio-pci"
            echo "vfio-pci" > /sys/bus/pci/devices/0000:$device/driver_override
            echo "0000:$device" > /sys/bus/pci/drivers/vfio-pci/bind 2>/dev/null || true
        else
            echo "$device_type $device is already bound to vfio-pci"
        fi

        # Verify binding
        current_driver=$(lspci -k -s "$device" | grep "Kernel driver in use:" | awk '{print $5}')
        if [[ "$current_driver" != "vfio-pci" ]]; then
            echo "Error: Failed to bind $device_type $device to vfio-pci (current driver: $current_driver)"
            exit 1
        fi
    }

    # Process GPUs
    for gpu in "${gpu_ids[@]}"; do
        bind_to_vfio "$gpu" "GPU"
    done

    # Process NVSwitch devices (for older systems)
    for nvswitch in "${nvswitch_ids[@]}"; do
        bind_to_vfio "$nvswitch" "NVSwitch"
    done

    # Process CX7 Bridge devices (for B200 systems)
    for cx7_bridge in "${cx7_bridge_ids[@]}"; do
        bind_to_vfio "$cx7_bridge" "CX7-Bridge"
    done

    # Final verification
    echo "Verifying device bindings..."
    for gpu in "${gpu_ids[@]}"; do
        current_driver=$(lspci -k -s "$gpu" | grep "Kernel driver in use:" | awk '{print $5}')
        echo "GPU $gpu is using driver: $current_driver"
    done
    for nvswitch in "${nvswitch_ids[@]}"; do
        current_driver=$(lspci -k -s "$nvswitch" | grep "Kernel driver in use:" | awk '{print $5}')
        echo "NVSwitch $nvswitch is using driver: $current_driver"
    done
    for cx7_bridge in "${cx7_bridge_ids[@]}"; do
        current_driver=$(lspci -k -s "$cx7_bridge" | grep "Kernel driver in use:" | awk '{print $5}')
        echo "CX7-Bridge $cx7_bridge is using driver: $current_driver"
    done
}

validate_yaml_files() {
    local dir="$1"
    local has_errors=false

    # Check if python3 and PyYAML are installed
    if ! command -v python3 &> /dev/null; then
        echo "Error: python3 is required for YAML validation"
        exit 1
    fi

    if ! python3 -c "import yaml" &> /dev/null; then
        echo "Installing PyYAML..."
        apt-get update && apt-get install -y python3-yaml
    fi

    # Create a temporary Python script for YAML validation
    local tmp_script=$(mktemp)
    cat > "$tmp_script" << 'EOF'
import sys
import yaml

def validate_yaml(file_path):
    try:
        with open(file_path, 'r') as f:
            yaml.safe_load(f)
        return True
    except yaml.YAMLError as e:
        print(f"Error in {file_path}:")
        print(e)
        return False

if __name__ == "__main__":
    if not validate_yaml(sys.argv[1]):
        sys.exit(1)
EOF

    # Find all yaml files recursively and validate each one
    local yaml_files=$(find "$dir" -type f \( -name "*.yaml" -o -name "*.yml" \))
    if [ -z "$yaml_files" ]; then
        echo "No YAML files found in $dir"
        rm "$tmp_script"
        return 0
    fi

    echo "Validating YAML files in $dir..."

    while IFS= read -r file; do
        echo "Checking $file..."
        if ! python3 "$tmp_script" "$file"; then
            has_errors=true
            echo "❌ Invalid YAML: $file"
        else
            echo "✓ Valid YAML: $file"
        fi
    done <<< "$yaml_files"

    # Cleanup
    rm "$tmp_script"

    if [ "$has_errors" = true ]; then
        echo "YAML validation failed. Please fix the errors above."
        return 1
    fi

    echo "All YAML files are valid."
    return 0
}

load_spnet_from_provider_config() {
    local config_file="${PROVIDER_CONFIG}/swarm/config.yaml"

    if [[ ! -f "${config_file}" ]]; then
        echo "Error: tap mode requires ${config_file} with spnet.mac/spnet.ip/spnet.gw"
        exit 1
    fi

    local spnet_values
    if ! spnet_values="$(python3 - "${config_file}" <<'EOF'
import sys
import yaml

path = sys.argv[1]
with open(path, "r", encoding="utf-8") as f:
    data = yaml.safe_load(f) or {}

spnet = data.get("spnet") or {}
missing = [key for key in ("mac", "ip", "gw") if not spnet.get(key)]
if missing:
    print("missing:" + ",".join(missing), file=sys.stderr)
    sys.exit(2)

print(str(spnet["mac"]))
print(str(spnet["ip"]))
print(str(spnet["gw"]))
EOF
    )"; then
        echo "Error: failed to read spnet.mac/spnet.ip/spnet.gw from ${config_file}"
        exit 1
    fi

    SPNET_MAC="$(printf '%s\n' "${spnet_values}" | sed -n '1p')"
    VM_IP="$(printf '%s\n' "${spnet_values}" | sed -n '2p')"
    SPNET_GW="$(printf '%s\n' "${spnet_values}" | sed -n '3p')"

    local cli_mac="${MAC_ADDRESS,,}"
    local config_mac="${SPNET_MAC,,}"
    if [[ "${cli_mac}" != "${config_mac}" ]]; then
        echo "Error: --mac_address (${MAC_ADDRESS}) does not match provider_config spnet.mac (${SPNET_MAC})"
        exit 1
    fi
}

check_params() {
    # Collect system info
    TOTAL_CPUS=$(nproc)
    TOTAL_RAM=$(free -g | awk '/^Mem:/{print $2}')

    # Get list of all NVIDIA GPUs and NVSwitch devices.  lspci prints the PCI
    # domain on some hosts and omits it on others, and users may pass either
    # form, so strip a leading "0000:" everywhere and compare short BDFs.
    AVAILABLE_GPUS=($( { lspci -nnk -d 10de: | grep -E '3D controller' | awk '{sub(/^0000:/, "", $1); print $1}'; } || echo))
    AVAILABLE_NVSWITCHES=($( { lspci -mm -n -d 10de:22a3 | awk '{sub(/^0000:/, "", $1); print $1}'; } || echo))

    echo "Debug: Found GPUs: ${AVAILABLE_GPUS[@]}"

    # Process GPU list
    if [[ " ${USED_GPUS[@]} " =~ " none " ]]; then
        USED_GPUS=()
    elif [[ ${#USED_GPUS[@]} -eq 0 ]]; then
        USED_GPUS=("${AVAILABLE_GPUS[@]}")
    fi

    # Remove duplicates efficiently
    declare -A UNIQUE_GPUS
    for GPU in "${USED_GPUS[@]}"; do
        UNIQUE_GPUS["$GPU"]=1
    done
    USED_GPUS=("${!UNIQUE_GPUS[@]}")

    # Verify GPUs
    for GPU in "${USED_GPUS[@]}"; do
        if [[ " ${AVAILABLE_GPUS[*]} " =~ " ${GPU} " ]]; then
            echo "GPU $GPU is available."
        else
            echo "GPU $GPU is NOT available."
            exit 1
        fi
    done

    echo "• Used GPUs for VM / available GPUs on host: ${USED_GPUS[@]:-None} / ${AVAILABLE_GPUS[*]}"

    if [[ -z "$STATE_DISK_PATH" ]]; then
        STATE_DISK_PATH="$CACHE/state.qcow2"
    fi
    if [[ -z "$PROVIDER_CONFIG_DISK_PATH" ]]; then
        PROVIDER_CONFIG_DISK_PATH="$CACHE/provider_config.img"
    fi

    if [[ "${REUSE_DISKS:-false}" == "true" ]]; then
        if [[ ! -f "${STATE_DISK_PATH}" || ! -f "${PROVIDER_CONFIG_DISK_PATH}" ]]; then
            echo "Error: --reuse-disks requires existing state and provider disks" >&2
            exit 1
        fi
        echo "Reusing existing state and provider disks..."
    else
        echo "Removing old state disk..."
        rm -f "${STATE_DISK_PATH}"
        echo "Creating new state disk directory..."
        mkdir -p "$(dirname "${STATE_DISK_PATH}")"
        echo "Initializing state disk..."
        touch "${STATE_DISK_PATH}"
    fi


    if [[ -n "$HTTP_PORT" ]]; then
        echo "Checking http port aviability..."
        if nc -z "$IP_ADDRESS" "$HTTP_PORT"; then
            echo "http port $HTTP_PORT already bound!"
            exit 1
        fi
    fi
    if [[ -n "$HTTPS_PORT" ]]; then
        echo "Checking https port aviability..."
        if nc -z "$IP_ADDRESS" "$HTTPS_PORT"; then
            echo "https port $HTTPS_PORT already bound!"
            exit 1
        fi
    fi
    if [[ -n "$PKI_PORT" ]]; then
        echo "Checking pki port aviability..."
        if nc -z "$IP_ADDRESS" "$PKI_PORT"; then
            echo "pki port $PKI_PORT already bound!"
            exit 1
        fi
    fi
    if [[ -n "$PKI_VM_MEASURE_PORT" ]]; then
        echo "Checking pki vm measure port aviability..."
        if nc -z "$IP_ADDRESS" "$PKI_VM_MEASURE_PORT"; then
            echo "pki vm measure port $PKI_VM_MEASURE_PORT already bound!"
            exit 1
        fi
    fi


    echo "Checking mount point..."
    MOUNT_POINT=$(df --output=target "${STATE_DISK_PATH}" | tail -n 1)

    # Check if MOUNT_POINT is empty
    if [ -z "${MOUNT_POINT}" ]; then
        echo "Could not determine the mount point for ${STATE_DISK_PATH}"
        exit 1
    fi

    # Get the size of the mount point
    MOUNT_SIZE_AVAIL=$(( $(df --block-size=1G --output=avail "${MOUNT_POINT}" | tail -n 1) ))
    MOUNT_SIZE_TOTAL=$(( $(df --block-size=1G --output=size "${MOUNT_POINT}" | tail -n 1) ))

    if [ "${STATE_DISK_SIZE}" -eq 0 ]; then
        STATE_DISK_SIZE=$((MOUNT_SIZE_TOTAL - 64))
        echo "Autodetected disk size ${STATE_DISK_SIZE}G"
        if [ "$STATE_DISK_SIZE" -lt 512 ]; then
            echo "The autodetected disk size must be greater than 512Gb"
            exit 1
        fi
    fi

    if [[ "${REUSE_DISKS:-false}" != "true" &&
          "${STATE_DISK_SIZE}" -gt "${MOUNT_SIZE_AVAIL}" ]]; then
        echo "No free space to create virtual disk with ${STATE_DISK_SIZE}Gb"
        exit 1
    fi

    echo "• VM disk size / total available space on host: ${STATE_DISK_SIZE} Gb / ${MOUNT_SIZE_TOTAL} Gb"

    echo "• Cache directory: ${CACHE}"

    if [[ -z "${PROVIDER_CONFIG}" ]]; then
        echo "Error: <provider_config> option must be passed"
        exit 1
    fi

    if [[ -d "${PROVIDER_CONFIG}" ]]; then
        echo "• Provider config: ${PROVIDER_CONFIG}"

        # Validate all yamls
        validate_yaml_files "${PROVIDER_CONFIG}"

        if [[ "${NETDEV_MODE}" == "tap" ]]; then
            load_spnet_from_provider_config
        fi

        # Check if authorized_keys doesn't exist in provider_config
        if [[ ! -f "${PROVIDER_CONFIG}/authorized_keys" ]]; then
            if [[ -f "${HOME}/.ssh/authorized_keys" ]]; then
                cp "${HOME}/.ssh/authorized_keys" "${PROVIDER_CONFIG}/authorized_keys"
                echo "Copied keys file from ~/.ssh/authorized_keys"
            fi
        fi

        # Setting proper rights and ownership to authorized_keys
        chown root:root "${PROVIDER_CONFIG}"
        chown root:root "${PROVIDER_CONFIG}/authorized_keys"
        chmod 400 "${PROVIDER_CONFIG}/authorized_keys"
    else
        echo "Folder ${PROVIDER_CONFIG} does not exist."
        exit 1
    fi

    if [[ "${MAC_ADDRESS}" =~ ^([0-9A-Fa-f]{2}[:-]){5}([0-9A-Fa-f]{2})$ ]]; then
        echo "• Mac address: ${MAC_ADDRESS}"
    else
        echo "Error: MAC-address $MAC_ADDRESS has invalid format"
        exit 1
    fi
    if [[ "${NETDEV_MODE}" == "tap" ]]; then
        echo "• Tap network config: ${VM_IP} via ${SPNET_GW} (from provider_config spnet)"
    fi

    if [[ "${DEBUG_MODE}" == "true" || "${DEBUG_MODE}" == "false" ]]; then
        echo "• Debug mode: ${DEBUG_MODE}"
    else
        echo "Error: <debug> option must be true or false"
        exit 1
    fi

    if [[ ${DEBUG_MODE} == "true" ]]; then
        echo "   SSH Port: $SSH_PORT"
        echo "   WireGuard Port: $WG_PORT"
        echo "   Swarm DB Gossip Port: $SWARM_DB_GOSSIP_PORT"
        echo "   DNS Port: $DNS_PORT"
        if [[ -n "$HTTP_PORT" ]]; then
            echo "   HTTP Port: $HTTP_PORT"
        fi
        if [[ -n "$HTTPS_PORT" ]]; then
            echo "   HTTPS Port: $HTTPS_PORT"
        fi
        if [[ -n "$PKI_PORT" ]]; then
            echo "   PKI Port: $PKI_PORT"
        fi
        if [[ -n "$PKI_VM_MEASURE_PORT" ]]; then
            echo "   PKI VM Measure Port: $PKI_VM_MEASURE_PORT"
        fi

        if [[ -z "${LOG_FILE}" ]]; then
            echo "Error: <log_file> option can't be empty in debug mode"
            exit 1
        fi
        echo "   Log file: ${LOG_FILE}"
    else
        if [[ -n "${LOG_FILE}" ]]; then
            echo "Error: <log_file> option available only in debug mode"
            exit 1
        fi
    fi
    echo "• Superprotocol release: ${RELEASE:-latest}"
    echo "• VM Mode: ${VM_MODE}"
}

main() {
    check_params
    check_packages

    # Prepare GPUs for VFIO passthrough
    prepare_gpus_for_vfio "${USED_GPUS[@]}"

    # Find QEMU path before using it
    find_qemu_path
    check_qemu_version

    mkdir -p "${CACHE}"
    download_release "${RELEASE}" "${RELEASE_ASSET}" "${CACHE}" "${RELEASE_REPO}"
    parse_and_download_release_files ${RELEASE_FILEPATH}

    # Prepare QEMU command with GPU passthrough
    GPU_PASSTHROUGH=""
    CHASSIS=1

    # Add single fw_cfg setting before GPU loop
    GPU_PASSTHROUGH+=" -fw_cfg name=opt/ovmf/X-PciMmio64,string=262144"

    # Add GPUs
    for GPU in "${USED_GPUS[@]}"; do
        echo "Debug: Adding GPU to QEMU: $GPU with chassis $CHASSIS"
        if [[ "${VM_MODE}" == "tdx" ]]  || [[ "${VM_MODE}" == "sev-snp" ]]; then
            GPU_PASSTHROUGH+=" -object iommufd,id=iommufd$CHASSIS"
            GPU_PASSTHROUGH+=" -device pcie-root-port,id=pci.$CHASSIS,bus=pcie.0,chassis=$CHASSIS"
            GPU_PASSTHROUGH+=" -device vfio-pci,host=$GPU,bus=pci.$CHASSIS,iommufd=iommufd$CHASSIS,romfile="
        else
            GPU_PASSTHROUGH+=" -device pcie-root-port,id=pci.$CHASSIS,bus=pcie.0,chassis=$CHASSIS"
            GPU_PASSTHROUGH+=" -device vfio-pci,host=$GPU,bus=pci.$CHASSIS"
        fi
        CHASSIS=$((CHASSIS + 1))
    done

    # Add NVSwitch devices (for older systems)
    for NVSWITCH in "${AVAILABLE_NVSWITCHES[@]}"; do
        echo "Debug: Adding NVSwitch to QEMU: $NVSWITCH with chassis $CHASSIS"
        if [[ "${VM_MODE}" == "tdx" ]] || [[ "${VM_MODE}" == "sev-snp" ]]; then
            GPU_PASSTHROUGH+=" -object iommufd,id=iommufd$CHASSIS"
            GPU_PASSTHROUGH+=" -device pcie-root-port,id=pci.$CHASSIS,bus=pcie.0,chassis=$CHASSIS"
            GPU_PASSTHROUGH+=" -device vfio-pci,host=$NVSWITCH,bus=pci.$CHASSIS,iommufd=iommufd$CHASSIS"
        else
            GPU_PASSTHROUGH+=" -device pcie-root-port,id=pci.$CHASSIS,bus=pcie.0,chassis=$CHASSIS"
            GPU_PASSTHROUGH+=" -device vfio-pci,host=$NVSWITCH,bus=pci.$CHASSIS"
        fi
        CHASSIS=$((CHASSIS + 1))
    done

    # Add CX7 Bridge devices (for B200 systems)
    # Get CX7 Bridge devices that were processed in prepare_gpus_for_vfio
    AVAILABLE_CX7_BRIDGES=()
    echo "Scanning for CX7 Bridge devices for QEMU passthrough..."
    for dev_path in /sys/bus/pci/devices/*/; do
        dev_bdf=$(basename "$dev_path")
        vpd_file="${dev_path}vpd"

        # Check if device has VPD file and contains SW_MNG marker
        if [[ -f "$vpd_file" ]] && grep -q "SW_MNG" "$vpd_file" 2>/dev/null; then
            # Get device info to confirm it's ConnectX-7
            device_info=$(lspci -s "$dev_bdf" 2>/dev/null || echo "Unknown device")
            if [[ $device_info == *"Mellanox"* && $device_info == *"ConnectX-7"* ]]; then
                # Remove 0000: prefix for consistency with other device arrays
                dev_short=${dev_bdf#0000:}
                AVAILABLE_CX7_BRIDGES+=("$dev_short")
                echo "Found CX7 Bridge for passthrough: $dev_short"
            fi
        fi
    done

    # Add CX7 bridges with individual iommufd for each device
    for CX7_BRIDGE in "${AVAILABLE_CX7_BRIDGES[@]}"; do
        echo "Debug: Adding CX7 Bridge to QEMU: $CX7_BRIDGE with chassis $CHASSIS"
        if [[ "${VM_MODE}" == "tdx" ]] || [[ "${VM_MODE}" == "sev-snp" ]]; then
            GPU_PASSTHROUGH+=" -object iommufd,id=iommufd$CHASSIS"
            GPU_PASSTHROUGH+=" -device pcie-root-port,id=pci.$CHASSIS,bus=pcie.0,chassis=$CHASSIS"
            GPU_PASSTHROUGH+=" -device vfio-pci,host=$CX7_BRIDGE,bus=pci.$CHASSIS,iommufd=iommufd$CHASSIS"
        else
            GPU_PASSTHROUGH+=" -device pcie-root-port,id=pci.$CHASSIS,bus=pcie.0,chassis=$CHASSIS"
            GPU_PASSTHROUGH+=" -device vfio-pci,host=$CX7_BRIDGE,bus=pci.$CHASSIS"
        fi
        CHASSIS=$((CHASSIS + 1))
    done

    # Initialize machine parameters based on mode
    MACHINE_PARAMS=""
    CPU_PARAMS="-cpu host"
    CC_PARAMS=""
    CC_SPECIFIC_PARAMS=""

    case ${VM_MODE} in
        "tdx")
            if [[ ! $TDX_SUPPORT ]]; then
                echo "Error: TDX is not supported on this system"
                exit 1
            fi
            CC_PARAMS+=" -object memory-backend-ram,id=mem0,size=${VM_RAM}G "
            MACHINE_PARAMS="q35,kernel_irqchip=split,confidential-guest-support=tdx,memory-backend=mem0"
            CC_SPECIFIC_PARAMS=" -object '{\"qom-type\":\"tdx-guest\",\"id\":\"tdx\",\"quote-generation-socket\":{\"type\":\"unix\",\"path\":\"/var/run/tdx-qgs/qgs.socket\"}}'"
            if [[ "${TDX_MODERN_STACK}" == true ]]; then
                # Granite Rapids advertises AVX10, but current TDX modules do
                # not expose it to TD guests.  Avoid one warning per vCPU.
                CPU_PARAMS="-cpu host,-avx10"
            fi
            ;;
        "sev-snp")
            if [[ ! $SEV_SNP_SUPPORT ]]; then
                echo "Error: SEV is not supported on this system"
                exit 1
            fi
            get_cbitpos
            detect_snp_vCPU
            detect_phys_bits
            
            MACHINE_PARAMS="q35,confidential-guest-support=sev0,vmport=off"
            CPU_PARAMS="-cpu ${SNP_VCPU},phys-bits=${PHYS_BITS}"
            CC_SPECIFIC_PARAMS=" -object sev-snp-guest,id=sev0,cbitpos=${CBITPOS},reduced-phys-bits=1,policy=0x30000,kernel-hashes=on"
            ;;
        "untrusted")
            MACHINE_PARAMS="q35,kernel_irqchip=split"
            CPU_PARAMS="-cpu host,-kvm-steal-time,pmu=off"
            ;;
        *)
            echo "Error: Invalid mode '${VM_MODE}'. Must be 'untrusted', 'tdx', or 'sev-snp'."
            exit 1
            ;;
    esac

if [[ "${NETDEV_MODE}" == "tap" ]]; then
        if [[ -z "${TAP_IFACE}" ]]; then
            TAP_IFACE="sw-tap${BASE_NIC}"
        fi

        if ! ip link show "${BRIDGE}" &>/dev/null; then
            echo "Error: bridge ${BRIDGE} does not exist. Run 'swarm-cluster.sh ensure-network' first."
            exit 1
        fi

        if ! ip link show "${TAP_IFACE}" &>/dev/null; then
            ip tuntap add dev "${TAP_IFACE}" mode tap user root
        fi
        ip link set "${TAP_IFACE}" master "${BRIDGE}"
        ip link set "${TAP_IFACE}" up

        NETWORK_SETTINGS=" -device virtio-net-pci,netdev=nic_id$BASE_NIC,mac=$MAC_ADDRESS"
        NETWORK_SETTINGS+=" -netdev tap,id=nic_id$BASE_NIC,ifname=${TAP_IFACE},script=no,downscript=no"

    else
        NETWORK_SETTINGS=" -device virtio-net-pci,netdev=nic_id$BASE_NIC,mac=$MAC_ADDRESS"
        NETWORK_SETTINGS+=" -netdev user,id=nic_id$BASE_NIC"
        if [[ -n "$HTTP_PORT" ]]; then
            NETWORK_SETTINGS+=",hostfwd=tcp:$IP_ADDRESS:$HTTP_PORT-:80"
        fi
        if [[ -n "$HTTPS_PORT" ]]; then
            NETWORK_SETTINGS+=",hostfwd=tcp:$IP_ADDRESS:$HTTPS_PORT-:443"
        fi
        if [[ -n "$PKI_PORT" ]]; then
            NETWORK_SETTINGS+=",hostfwd=tcp:$IP_ADDRESS:$PKI_PORT-:9443"
        fi
        if [[ -n "$PKI_VM_MEASURE_PORT" ]]; then
            NETWORK_SETTINGS+=",hostfwd=tcp:$IP_ADDRESS:$PKI_VM_MEASURE_PORT-:${DEFAULT_PKI_VM_MEASURE_PORT}"
        fi
        NETWORK_SETTINGS+=",hostfwd=udp:$IP_ADDRESS:$WG_PORT-:51820"
        NETWORK_SETTINGS+=",hostfwd=udp:$IP_ADDRESS:$SWARM_DB_GOSSIP_PORT-:7946"
        NETWORK_SETTINGS+=",hostfwd=tcp:$IP_ADDRESS:$SWARM_DB_GOSSIP_PORT-:7946"
        NETWORK_SETTINGS+=",hostfwd=udp:$IP_ADDRESS:$DNS_PORT-:53"
        NETWORK_SETTINGS+=",hostfwd=tcp:$IP_ADDRESS:$DNS_PORT-:53"
    fi
    
    DEBUG_PARAMS=""
    KERNEL_CMD_LINE=""
    ROOTFS_HASH="$(cat "$ROOTFS_HASH_PATH")";

    CLEARCPUID_PARAM=" " # Space is important
    SNP_ADDITIONAL_PARAMS=""
    VSOCK_CID=""

    if [[ "${VM_MODE}" == "tdx" ]]; then
        CLEARCPUID_PARAM=" clearcpuid=mtrr " # Space before and after is important
        VSOCK_CID="-device vhost-vsock-pci,guest-cid=${GUEST_CID}"
    fi

    if [[ "${VM_MODE}" == "sev-snp" ]]; then
        SNP_ADDITIONAL_PARAMS=" build=$RELEASE pci=realloc,nocrs"
    fi

    KERNEL_CMD_LINE="root=LABEL=rootfs${CLEARCPUID_PARAM}rootfs_verity.scheme=dm-verity rootfs_verity.hash=${ROOTFS_HASH}${SNP_ADDITIONAL_PARAMS}"

    if [[ ${DEBUG_MODE} == true ]]; then
        if [[ "${NETDEV_MODE}" == "tap" ]]; then
            local dbg_nic=$(( BASE_NIC + 100 ))
            NETWORK_SETTINGS+=" -device virtio-net-pci,netdev=nic_dbg${dbg_nic}"
            NETWORK_SETTINGS+=" -netdev user,id=nic_dbg${dbg_nic},hostfwd=tcp:127.0.0.1:${SSH_PORT}-:22"
            echo "DEBUG: SSH forwarded on 127.0.0.1:${SSH_PORT} via secondary user-mode NIC"
        else
            NETWORK_SETTINGS+=",hostfwd=tcp:127.0.0.1:$SSH_PORT-:22"
        fi
        KERNEL_CMD_LINE+=" console=ttyS0 systemd.log_level=trace systemd.log_target=log"
    fi

    QEMU_COMMAND="${QEMU_PATH} \
        ${QEMU_FIRMWARE_PARAMS} \
        -enable-kvm \
        -append \"${KERNEL_CMD_LINE}\" \
        -drive file=${IMAGE_PATH},if=virtio,format=raw,readonly=on \
        -drive file=${STATE_DISK_PATH},if=virtio,format=qcow2 \
        -drive file=${PROVIDER_CONFIG_DISK_PATH},if=virtio,format=raw,readonly=on \
        -kernel ${KERNEL_PATH} \
        -smp cores=${VM_CPU} \
        -m ${VM_RAM}G \
        ${CPU_PARAMS} \
        -machine ${MACHINE_PARAMS} \
        ${CC_SPECIFIC_PARAMS} \
        ${NETWORK_SETTINGS} \
        -nographic \
        ${CC_PARAMS} \
        -bios ${BIOS_PATH} \
        -vga none \
        -nodefaults \
        -serial stdio \
        -device vhost-vsock-pci,guest-cid=${GUEST_CID} \
        ${GPU_PASSTHROUGH} \
        "

    # Create VM state disk
    rm -f ${STATE_DISK_PATH}
    qemu-img create -f qcow2 ${STATE_DISK_PATH} ${STATE_DISK_SIZE}G
    echo "Starting QEMU with the following command:"

    # Create provider config disk
    rm -f ${PROVIDER_CONFIG_DISK_PATH}
    dd if=/dev/zero "of=${PROVIDER_CONFIG_DISK_PATH}" bs=1M count=1;
    mkfs.ext4 -O ^has_journal,^huge_file,^meta_bg,^ext_attr -L provider_config "$PROVIDER_CONFIG_DISK_PATH";
    # The image embeds the provider config verbatim -- on a swarm-cloud host that means the
    # GitHub token, the PowerDNS API key and the marketplace OAuth client secret. dd creates
    # it under the caller's umask (0644 under the usual 022), so it was readable without
    # sudo by every shell user on the host.
    chmod 600 "$PROVIDER_CONFIG_DISK_PATH";
    PROVIDER_CONFIG_LOOP_DEVICE="$(losetup --find --show --partscan "$PROVIDER_CONFIG_DISK_PATH")";
    PROVIDER_CONFIG_TEMP_MOUNT_POINT="$(mktemp -d)";
    mount "$PROVIDER_CONFIG_LOOP_DEVICE" "$PROVIDER_CONFIG_TEMP_MOUNT_POINT";
    cp -r $PROVIDER_CONFIG/* "$PROVIDER_CONFIG_TEMP_MOUNT_POINT";
    rm -rf "$PROVIDER_CONFIG_TEMP_MOUNT_POINT/lost+found";
    umount "$PROVIDER_CONFIG_TEMP_MOUNT_POINT";
    losetup -d "$PROVIDER_CONFIG_LOOP_DEVICE";
    rm -r "$PROVIDER_CONFIG_TEMP_MOUNT_POINT";

    NORMALIZED_COMMAND=$(echo "$QEMU_COMMAND" | tr -s ' ')
    # Replace " -" with a newline
    ARGS_SPLIT=$(echo "$NORMALIZED_COMMAND" | sed 's/ -/\n-/g')
    # Output each argument on a new line
    echo -e "$ARGS_SPLIT"

    eval $QEMU_COMMAND
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    parse_args "$@"
    use_apt_mirror || exit 1
    detect_cpu_type
    main
fi

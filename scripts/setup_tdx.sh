#!/bin/bash

set -e

# Pull in shared helpers (setup_grub and host setup helpers).
# bootstrap_tdx.sh copies common.sh next to this script.
SCRIPT_DIR="$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")"
source "${SCRIPT_DIR}/common.sh"

# A direct run as a user must keep the site PCCS variables across sudo.
# Otherwise an empty PCCS_URL installs a local PCCS that calls Intel PCS.
if [ "$(id -u)" -ne 0 ]; then
    exec sudo --preserve-env=PCCS_URL,PCCS_CA_FILE,PCCS_USER_TOKEN,PCCS_API_KEY -- "$0" "$@"
fi

# Color definitions
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
NC='\033[0m' # No Color

# Modify status indicators:
SUCCESS="[${GREEN}✓${NC}]"
FAILURE="[${RED}✗${NC}]"
WARNING="[${YELLOW}!${NC}]"

print_section_header() {
    echo -e "\n${BLUE}=== $1 ===${NC}"
    echo -e "${BLUE}$(printf '=%.0s' {1..40})${NC}"
}

# Function for error handling
check_error() {
    if [ $? -ne 0 ]; then
        echo -e "${RED}Error: $1${NC}"
        exit 1
    fi
}

# sudo clears the child environment. The sudo process itself still has the
# caller's variables, so recover them before deciding local vs site PCCS.
restore_pccs_env_from_sudo() {
    local pid="$PPID"
    local comm=""
    local envfile=""
    local var=""
    local value=""
    local hops=0

    while [ "$hops" -lt 5 ] && [ -n "$pid" ] && [ "$pid" -gt 1 ]; do
        comm=$(ps -o comm= -p "$pid" 2>/dev/null | tr -d '[:space:]' || true)
        if [ "$comm" = "sudo" ]; then
            envfile="/proc/${pid}/environ"
            [ -r "$envfile" ] || return 0
            for var in PCCS_URL PCCS_CA_FILE PCCS_USER_TOKEN PCCS_API_KEY; do
                if [ -n "${!var:-}" ]; then
                    continue
                fi
                value=$(tr '\0' '\n' < "$envfile" | sed -n "s/^${var}=//p" | head -n 1)
                if [ -n "$value" ]; then
                    printf -v "$var" '%s' "$value"
                    export "$var"
                fi
            done
            return 0
        fi
        pid=$(ps -o ppid= -p "$pid" 2>/dev/null | tr -d '[:space:]' || true)
        hops=$((hops + 1))
    done
}

# PCKIDRetrievalTool appends /sgx/certification/v4/platforms to the origin.
# The guest config stores the full certification URL, so accept either form.
normalize_remote_pccs_url() {
    local url="${1%/}"

    # Origin, or the same certification URL the guest stores, including a
    # longer path such as /pckcert. Anything else is rejected so write_qcnl
    # cannot append /sgx/certification/v4/ a second time.
    if [[ "$url" =~ ^(https://[^/]+)(/sgx/certification/v[0-9]+.*)?$ ]]; then
        printf '%s\n' "${BASH_REMATCH[1]}"
        return 0
    fi
    echo "Error: PCCS_URL must be an https origin or a .../sgx/certification/vN URL" >&2
    return 1
}

# Print the configured PCCS URL when this host is already pointed at a site
# cache. A localhost URL and a missing file are the local-PCCS case.
site_qcnl_url() {
    local conf="$1"
    local url=""
    local host=""

    [ -f "$conf" ] || return 1
    # qgsd reads JSON. A host configured before that still has PCCS_URL=.
    url=$(sed -n 's/^[[:space:]]*"pccs_url"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' "$conf" | head -n 1)
    if [ -z "$url" ]; then
        url=$(sed -n 's/^PCCS_URL=//p' "$conf" | head -n 1 | tr -d '[:space:]')
    fi
    [ -n "$url" ] || return 1
    host="${url#https://}"
    host="${host%%/*}"
    host="${host%%:*}"
    case "$host" in
        localhost|127.0.0.1) return 1 ;;
    esac
    printf '%s\n' "$url"
}

get_current_kernel_log() {
    local kernel_log=""

    # The live dmesg ring buffer can wrap on noisy hardware (for example when
    # an HBA repeatedly logs errors).  Journald keeps the early boot messages
    # that contain the TDX/PAMT initialization result.
    if command -v journalctl >/dev/null 2>&1; then
        kernel_log=$(journalctl -k -b --no-pager 2>/dev/null \
            | grep -E 'virt/tdx|PAMT' || true)
    fi
    if [ -z "${kernel_log}" ]; then
        kernel_log=$(dmesg 2>/dev/null | grep -E 'virt/tdx|PAMT' || true)
    fi

    printf '%s\n' "${kernel_log}"
}

# Configuration variables
# Intel PCS supports anonymous requests. A private subscription key is optional
# (dedicated quota); never ship a shared key that may expire and cause HTTP 401.
restore_pccs_env_from_sudo
PCCS_API_KEY="${PCCS_API_KEY:-}"
PCCS_PORT="8081"
# Empty PCCS_URL keeps the local LAZY PCCS. A value is the site PCCS origin
# or the same full certification URL the guest stores. The suffix is stripped
# so QCNL and the retrieval tool are not given the path twice.
# A site URL also requires PCCS_CA_FILE and PCCS_USER_TOKEN.
PCCS_CA_FILE="${PCCS_CA_FILE:-}"
PCCS_USER_TOKEN="${PCCS_USER_TOKEN:-}"
REMOTE_PCCS=0
if [ -n "${PCCS_URL:-}" ]; then
    PCCS_URL="$(normalize_remote_pccs_url "${PCCS_URL}")"
    if [ -z "${PCCS_CA_FILE}" ] || [ ! -f "${PCCS_CA_FILE}" ]; then
        echo -e "${RED}Error: PCCS_URL is set but PCCS_CA_FILE is missing${NC}" >&2
        exit 1
    fi
    if [ -z "${PCCS_USER_TOKEN}" ]; then
        echo -e "${RED}Error: PCCS_URL is set but PCCS_USER_TOKEN is missing${NC}" >&2
        exit 1
    fi
    REMOTE_PCCS=1
else
    PCCS_URL="https://localhost:${PCCS_PORT}"
    # A previous run may already have pointed QCNL at a site cache. Dropping
    # PCCS_URL must not silently install a local PCCS that calls Intel PCS.
    site_url=""
    if site_url=$(site_qcnl_url /etc/sgx_default_qcnl.conf); then
        echo -e "${RED}Error: this host already uses site PCCS ${site_url}, but PCCS_URL is unset.${NC}" >&2
        echo "Refusing to install a local PCCS that calls Intel PCS." >&2
        echo "Export PCCS_URL, PCCS_CA_FILE and PCCS_USER_TOKEN, or remove /etc/sgx_default_qcnl.conf to switch back." >&2
        exit 1
    fi
fi
# Intel PCS (upstream), used to tell a PCCS-side problem from a real
# registration error when the local PCCS cannot serve a PCK certificate.
INTEL_PCS_URL="https://api.trustedservices.intel.com/sgx/certification/v4"
PCCS_PASSWORD="pccspassword123"
# Generate SHA512 hash of the password
USER_TOKEN=$(echo -n "${PCCS_PASSWORD}" | sha512sum | awk '{print $1}')

check_all_bios_settings() {
    local results=()
    local all_passed=true
    local kernel_log
    local tdx_enabled=false

    kernel_log=$(get_current_kernel_log)
    if [ "$(cat /sys/module/kvm_intel/parameters/tdx 2>/dev/null)" = "Y" ]; then
        # This is the authoritative runtime signal: kvm_intel exposes Y only
        # after host TDX initialization has succeeded.
        tdx_enabled=true
    fi
    
    print_section_header "BIOS Configuration Check Results"
    echo "Checking all settings..."

    results+=("CPU PA Settings:")
    PA_BITS=$(cpuid -l 0x80000008 | grep "maximum physical address bits" | head -n1 | awk '{print $NF}' | tr -d '()' || echo "0")
    
    if [ "$PA_BITS" -gt "46" ]; then
        results+=("${SUCCESS} CPU PA limit properly configured${NC}")
    else
        results+=("${FAILURE} CPU PA limit to 46 bit must be disabled${NC}")
        results+=("  Location: Uncore General Configuration")
        all_passed=false
    fi

    # SMT check
    results+=("SMT Settings:")
    if [ "$(cat /sys/devices/system/cpu/smt/active)" = "1" ]; then
        results+=("${SUCCESS} SMT enabled${NC}")
    else
        results+=("${FAILURE} SMT not enabled in BIOS${NC}")
        results+=("  Required: Enable SMT in BIOS")
        all_passed=false
    fi

    # TME Check - checks both CPU support and actual enablement
    results+=("TME Settings:")
    
    # Check CPU support and actual TME status
    cpu_tme_support=false
    tme_active=false
    
    # Check CPU TME support
    if cat /proc/cpuinfo | grep -q "tme"; then
        cpu_tme_support=true
    fi
    
    # Check if TME is actually enabled via TDX initialization
    # (Modern TDX systems don't show direct TME messages, TME status is confirmed via TDX)
    if $tdx_enabled || grep -q "virt/tdx.*module initialized" <<< "${kernel_log}"; then
        tme_active=true
    fi
    
    # Final TME assessment
    if $cpu_tme_support && $tme_active; then
        results+=("${SUCCESS} Memory encryption (TME) enabled${NC}")
    elif $cpu_tme_support && ! $tme_active; then
        results+=("${WARNING} TME supported but not active${NC}")
        results+=("  Required: Enable TME and TDX in BIOS")
        # Uncomment next line if TME is mandatory
        # all_passed=false
    else
        results+=("${FAILURE} Memory encryption not supported or enabled${NC}")
        all_passed=false
    fi

    # TME-MT Check - checks Multi-Tenant TME support and enablement
    results+=("TME-MT Settings:")
    
    # Check if TME-MT is active via TDX module initialization and PAMT allocation
    # In modern TDX implementations, PAMT allocation indicates TME-MT is working
    tme_mt_active=false
    
    # Check if PAMT is allocated (confirms TME-MT is working)
    if grep -q "virt/tdx.*KB allocated for PAMT" <<< "${kernel_log}"; then
        tme_mt_active=true
        # Extract PAMT allocation info
        pamt_info=$(grep "virt/tdx.*KB allocated for PAMT" <<< "${kernel_log}" | head -1 | sed 's/.*virt\/tdx: //' | sed 's/ KB allocated for PAMT//')
        results+=("  PAMT allocation: ${pamt_info} KB")
    elif $tdx_enabled; then
        # PAMT and TME-MT are prerequisites for successful host TDX
        # initialization.  The detailed allocation line may have aged out of
        # dmesg and may be unavailable when journald is not persistent.
        tme_mt_active=true
        results+=("  PAMT allocation: active TDX confirms initialization (boot message unavailable)")
    fi
    
    # Final TME-MT assessment
    if $tdx_enabled && $tme_mt_active; then
        results+=("${SUCCESS} Multi-Tenant Memory encryption (TME-MT) enabled${NC}")
    else
        results+=("${FAILURE} TME-MT not enabled${NC}")
        if ! $tdx_enabled; then
            results+=("  Issue: TDX not enabled in KVM")
        fi
        if ! $tme_mt_active; then
            results+=("  Issue: PAMT not allocated")
        fi
        results+=("  Required: Enable TME-MT in BIOS and set non-zero key split")
        all_passed=false
    fi
    
    # SGX Check remains unchanged
    results+=("SGX Settings:")
    if grep -q "sgx" /proc/cpuinfo && [ -c "/dev/sgx_enclave" -o -c "/dev/sgx/enclave" ]; then
        results+=("${SUCCESS} SGX enabled and configured${NC}")
    else
        results+=("${FAILURE} SGX not properly configured${NC}")
        all_passed=false
    fi

    # Intel TXT is useful for TXT/tboot measured-launch workflows, but it is
    # not a prerequisite for Intel TDX. Always report its status without
    # making the TDX host validation fail.
    results+=("TXT Settings (optional for TDX):")

    local sinit_base=""
    local senter_en=""

    # 0) Does the CPU support SMX/TXT at all?
    if ! grep -qw smx /proc/cpuinfo; then
        results+=("${WARNING} CPU does not support SMX/TXT${NC}")
        results+=("  TXT is not required for TDX; continuing")
    else
        # 1) Read SINIT.BASE directly from TXT public config space:
        #    0xFED30000 + 0x270 (this is what txt-stat used to do)
        sinit_base=$(od -An -tx4 -j $((0xFED30270)) -N4 /dev/mem 2>/dev/null | tr -d ' ' || true)
        [ -n "$sinit_base" ] && sinit_base="0x${sinit_base}"

        if [ -n "$sinit_base" ] && [ "$sinit_base" != "0x0" ] && \
           [ "$sinit_base" != "0x00000000" ] && [ "$sinit_base" != "0xffffffff" ]; then
            results+=("${SUCCESS} TXT enabled (SINIT.BASE = $sinit_base)${NC}")
        else
            # 2) Fallback: IA32_FEATURE_CONTROL MSR (0x3A), bit 15 = SENTER
            #    global enable. Check it for every invalid/unavailable
            #    SINIT.BASE value, not only when /dev/mem returned no output.
            modprobe msr 2>/dev/null || true
            if command -v rdmsr >/dev/null 2>&1; then
                senter_en=$(rdmsr -f 15:15 0x3a 2>/dev/null || true)
            fi

            if [ "$senter_en" = "1" ]; then
                results+=("${SUCCESS} TXT enabled (SENTER enabled in IA32_FEATURE_CONTROL)${NC}")
            else
                results+=("${WARNING} TXT not enabled or could not be verified${NC}")
                results+=("  SINIT.BASE: ${sinit_base:-unavailable}")
                results+=("  IA32_FEATURE_CONTROL.SENTER: ${senter_en:-unavailable}")
                results+=("  TXT is not required for TDX; continuing")
            fi
        fi
    fi
    results+=("SEAM Settings:")
    if $tdx_enabled; then
        results+=("${SUCCESS} SEAM loader enabled and functioning${NC}")
        local tdx_cap_msr=$(rdmsr -X 0x982 2>/dev/null || echo "0")
        results+=("  MSR 0x982: ${tdx_cap_msr} (for reference only)")
    else
        results+=("${FAILURE} SEAM loader not enabled or not functioning properly${NC}")
        results+=("  Required: Enable SEAM Loader in BIOS")
        all_passed=false
    fi

    results+=("TDX Settings:")
    if $tdx_enabled; then
        results+=("${SUCCESS} TDX supported and initialized${NC}")
        
        local pamt_alloc
        pamt_alloc=$(grep -i "KB allocated for PAMT" <<< "${kernel_log}" || true)
        if [ ! -z "$pamt_alloc" ]; then
            results+=("${SUCCESS} PAMT allocation successful: $(echo $pamt_alloc | grep -o '[0-9]* KB')${NC}")
        fi
        
        if grep -q "virt/tdx: module initialized" <<< "${kernel_log}"; then
            results+=("${SUCCESS} TDX module initialized${NC}")
        else
            results+=("${SUCCESS} TDX module active (confirmed by kvm_intel.tdx=Y)${NC}")
        fi
    else
        results+=("${FAILURE} TDX not properly configured on host${NC}")
        results+=("  Required: Enable TDX in BIOS")
        all_passed=false
    fi
    
    # Check if tdx kernel module is loaded
    if [ -e "/sys/firmware/acpi/tables/TDEL" ] && ! lsmod | grep -q "^tdx"; then
        results+=("${FAILURE} TDX kernel module not loaded${NC}")
        all_passed=false
    fi
        
    # List only settings that can fail the TDX validation. TXT is intentionally
    # omitted because it is diagnostic-only for this setup.
    results+=("${YELLOW}Required BIOS Configuration:${NC}")
    results+=("• Core Security:")
    results+=("  - CPU PA: Limit to 46 bits Disable")
    results+=("  - SGX: Enable")
    results+=("  - SMT: Enable")
    results+=("• Memory Protection:")
    results+=("  - TME: Enable")
    results+=("  - TME Multi-Tenant: Enable")
    results+=("  - KeyIDs configuration: Present")
    results+=("• TDX Components:")
    results+=("  - TDX: Enable")
    results+=("  - SEAM Loader: Enable")

    print_section_header "Status"
    for result in "${results[@]}"; do
        echo -e "$result"
    done
    if [ "$all_passed" = true ]; then
        echo -e "\n${SUCCESS} All settings properly configured${NC}"
        return 0
    else
        echo -e "\n${FAILURE} Some settings need attention${NC}"
        return 1
    fi
}

# Whether the CURRENTLY RUNNING kernel has Intel TDX host support. The BIOS/TDX
# flag verification relies on a TDX-capable running kernel (dmesg "virt/tdx",
# kvm_intel.tdx, ...). On a freshly bootstrapped host the TDX kernel is only
# installed (not yet booted), so this returns false until the reboot.
# True only when TDX is active in the running kernel right now (KVM can create
# TDs). kvm_intel sets tdx=Y exactly when the kernel booted with kvm_intel.tdx=on
# (added by setup_grub) AND the TDX module initialized. Any other value -- "N" or
# the file missing -- means TDX is not usable yet (typically a reboot into the
# patched cmdline is still needed; e.g. dmesg "initialization failed: Hibernation
# support is enabled" before nohibernate takes effect).
tdx_active() {
    [ "$(cat /sys/module/kvm_intel/parameters/tdx 2>/dev/null)" = "Y" ]
}

check_bios_settings() {
    echo "Performing comprehensive BIOS configuration check..."
    echo "Installing components..."
    apt-get update && apt-get install -y msr-tools cpuid
    
    # Load the msr module if not loaded
    if ! lsmod | grep -q "^msr"; then
        echo "Loading MSR module..."
        modprobe msr
    fi

    # Run all checks at once
    check_all_bios_settings
    return $?
}

# Verify the host is actually TDX-ready: the running kernel must have active TDX
# support and the BIOS must be configured. Aborts with exit 2 ("reboot required")
# or exit 1 ("fix BIOS"). Comment out the single call site to bypass this on
# hardware without TDX (e.g. when testing the install flow on a plain VM).
verify_tdx_hardware() {
    print_section_header "BIOS Configuration Verification"
    if ! check_bios_settings; then
        echo -e "${RED}ERROR: Required BIOS settings are not properly configured${NC}"
        echo "Please configure BIOS settings according to the instructions above and try again"
        exit 1
    fi
    if ! tdx_active; then
        echo -e "${RED}Running kernel $(uname -r) has no active TDX support.${NC}"
        echo "The TDX kernel is installed but not booted yet."
        echo "Reboot into the TDX kernel and re-run the bootstrap to continue"
        echo "(BIOS verification, attestation and PCCS registration)."
        exit 2   # distinct code: "reboot required", not a failure
    fi
}

write_qcnl() {
    local secure="false"
    local api="${PCCS_URL%/}/sgx/certification/v4/"
    if [ "$REMOTE_PCCS" -eq 1 ]; then
        secure="true"
    fi
    # libsgx-dcap-default-qpl parses only this JSON object. A PCCS_URL= file
    # is left unread and qgsd keeps its compiled-in localhost cache.
    # pccs_api_version 3.1 is the QPL response format (raw DER CRLs, not the
    # HEX DER of 3.0). The /sgx/certification/v4/ path is the certification
    # API. Both values match Intel's sample sgx_default_qcnl.conf.
    print_section_header "Configuring QCNL..."
    cat > /etc/sgx_default_qcnl.conf << EOL
{
  "pccs_url": "${api}",
  "use_secure_cert": ${secure},
  "pccs_api_version": "3.1",
  "retry_times": 6,
  "retry_delay": 10,
  "pck_cache_expire_hours": 168,
  "verify_collateral_cache_expire_hours": 168
}
EOL
    check_error "Failed to create QCNL configuration"
}

install_remote_pccs_ca() {
    if [ -z "${PCCS_CA_FILE}" ] || [ ! -f "${PCCS_CA_FILE}" ]; then
        echo -e "${RED}Error: PCCS_URL is set but PCCS_CA_FILE is missing${NC}" >&2
        exit 1
    fi
    if [ -z "${PCCS_USER_TOKEN}" ]; then
        echo -e "${RED}Error: PCCS_URL is set but PCCS_USER_TOKEN is missing${NC}" >&2
        exit 1
    fi
    # QCNL has no private CA path. USE_SECURE_CERT=true verifies the site
    # through the system trust store, so the CA has to be installed there.
    # Confirm this file authenticates this URL before it becomes a trust anchor.
    print_section_header "Checking site PCCS certificate..."
    if ! curl --cacert "${PCCS_CA_FILE}" -sS -o /dev/null \
        --connect-timeout 15 --max-time 30 \
        "${PCCS_URL}/sgx/certification/v4/"; then
        echo -e "${RED}Error: could not authenticate ${PCCS_URL} with ${PCCS_CA_FILE}${NC}" >&2
        exit 1
    fi
    print_section_header "Installing site PCCS CA..."
    mkdir -p /usr/local/share/ca-certificates
    cp "${PCCS_CA_FILE}" /usr/local/share/ca-certificates/pccs-site.crt
    update-ca-certificates
    check_error "Failed to install the site PCCS CA"
}

remove_site_pccs_ca() {
    local cert="/usr/local/share/ca-certificates/pccs-site.crt"
    if [ ! -f "$cert" ]; then
        return 0
    fi
    print_section_header "Removing site PCCS CA..."
    rm -f "$cert"
    update-ca-certificates
    check_error "Failed to remove the site PCCS CA"
}

pccs_secure_cert_flag() {
    if [ "$REMOTE_PCCS" -eq 1 ]; then
        echo true
    else
        echo false
    fi
}

pccs_registration_token() {
    if [ "$REMOTE_PCCS" -eq 1 ]; then
        echo "${PCCS_USER_TOKEN}"
    else
        echo "${PCCS_PASSWORD}"
    fi
}

# Configure PCCS: write its config + QCNL, install Node deps and SSL keys
# (Intel-repo path only), and fix ownership. Grouped into one function to keep
# the top-level flow readable.
# NOTE: the `<< EOL` heredoc bodies (and their closing EOL) stay flush-left on
# purpose -- indenting them would change the written config files.
configure_pccs() {
    # Create PCCS config directory
    mkdir -p /opt/intel/sgx-dcap-pccs/config/

    # Create PCCS configuration
    print_section_header "Creating PCCS configuration..."
    cat > /opt/intel/sgx-dcap-pccs/config/default.json << EOL
{
    "HTTPS_PORT" : ${PCCS_PORT},
    "hosts" : "127.0.0.1",
    "uri": "https://api.trustedservices.intel.com/sgx/certification/v4/",
    "ApiKey" : "${PCCS_API_KEY}",
    "proxy" : "",
    "RefreshSchedule": "0 0 1 * *",
    "UserTokenHash" : "${USER_TOKEN}",
    "AdminTokenHash" : "${USER_TOKEN}",
    "CachingFillMode" : "LAZY",
    "LogLevel" : "debug",
    "DB_CONFIG" : "sqlite",
    "sqlite" : {
        "database" : "database",
        "username" : "username",
        "password" : "password",
        "options" : {
            "host": "localhost",
            "dialect": "sqlite",
            "pool": {
                "max": 5,
                "min": 0,
                "acquire": 30000,
                "idle": 10000
            },
            "define": {
                "freezeTableName": true
            },
            "logging" : false,
            "storage": "pckcache.db"
        }
    }
}
EOL

    write_qcnl

    # On the Intel SGX repo path (Ubuntu >= 25.10, incl. 26.04) the sgx-dcap-pccs
    # package was installed with DEBIAN_FRONTEND=noninteractive, so its interactive
    # install.sh was skipped. Reproduce here what install.sh would have done:
    # install the Node.js dependencies and generate the HTTPS SSL keys. The
    # Ubuntu 24.04 receives the same setting from its attestation packages.
    if [ "$USE_INTEL_REPO" -eq 1 ]; then
        # Install PCCS Node.js dependencies. Without node_modules pccs_server.js
        # fails to start with "Cannot find package 'config'".
        print_section_header "Installing PCCS npm dependencies..."
        (
            cd /opt/intel/sgx-dcap-pccs/
            npm config set engine-strict true
            npm install
        )
        check_error "Failed to install PCCS npm dependencies"

        # Generate self-signed SSL keys for the PCCS HTTPS endpoint. Without
        # ssl_key/private.pem + ssl_key/file.crt PCCS cannot start its HTTPS server.
        print_section_header "Generating PCCS SSL keys..."
        mkdir -p /opt/intel/sgx-dcap-pccs/ssl_key
        (
            cd /opt/intel/sgx-dcap-pccs/ssl_key
            openssl genrsa -out private.pem 2048
            openssl req -new -key private.pem -out csr.pem -subj '/CN=localhost'
            openssl x509 -req -days 365 -in csr.pem -signkey private.pem -out file.crt
        )
        check_error "Failed to generate PCCS SSL keys"
    fi

    configure_pccs_anonymous_access

    # Set correct permissions
    print_section_header "Setting permissions..."
    chown -R pccs:pccs /opt/intel/sgx-dcap-pccs/
    chmod -R 750 /opt/intel/sgx-dcap-pccs/
}

# Older PCCS versions send an empty subscription header when ApiKey is empty.
# Intel rejects that header with 401; anonymous access requires omitting it.
# Normalize headers centrally so both pckcert and pckcerts requests work.
configure_pccs_anonymous_access() {
    print_section_header "Configuring optional Intel PCS authentication..."
    python3 - <<'PY'
from pathlib import Path
import shutil

path = Path('/opt/intel/sgx-dcap-pccs/pcs_client/pcs_client.js')
source = path.read_text()
marker = '// SPVM: omit empty PCS subscription headers for anonymous access'
anchor = '        const response = await got(url, options);'
if marker not in source:
    if source.count(anchor) != 1:
        raise SystemExit('Unsupported PCCS client: cannot safely patch request headers')
    replacement = '''        // SPVM: omit empty PCS subscription headers for anonymous access
        if (options.headers) {
            for (const name of Object.keys(options.headers)) {
                if (name.toLowerCase() === 'ocp-apim-subscription-key' &&
                    !options.headers[name]) {
                    delete options.headers[name];
                }
            }
        }

''' + anchor
    backup = path.with_suffix('.js.before-spvm-anonymous')
    if not backup.exists():
        shutil.copy2(path, backup)
    path.write_text(source.replace(anchor, replacement))
PY
    check_error "Failed to configure anonymous Intel PCS requests"
    node --check /opt/intel/sgx-dcap-pccs/pcs_client/pcs_client.js
    check_error "PCCS client syntax check failed"
}

# Libvirt's native TDX launch security connects QEMU to QGS through the standard
# Unix socket. Leaving "port" unset selects this transport on the QGS packages
# used by both supported Ubuntu releases. Both launchers use the same socket.
configure_qgs() {
    print_section_header "Configuring QGS (Unix socket)..."
    cat > /etc/qgs.conf << EOL
number_threads = 4
EOL

    install -d -m 0755 /etc/systemd/system/qgsd.service.d
    cat > /etc/systemd/system/qgsd.service.d/socket.conf << EOL
[Service]
RuntimeDirectory=tdx-qgs
RuntimeDirectoryMode=0755
# qgs creates the socket using its process umask.  The package default is
# commonly 0755, which leaves libvirt-qemu unable to connect even when it is a
# member of the qgsd group.  /run is recreated on every boot, so enforce the
# access mode after every qgsd start instead of relying on a one-off chmod.
ExecStartPost=/bin/chown qgsd:qgsd /run/tdx-qgs/qgs.socket
ExecStartPost=/bin/chmod 0660 /run/tdx-qgs/qgs.socket
EOL
    systemctl daemon-reload
}

# Resolve the TDX SEAM module version to install for the host CPU.
# Prints the version string (e.g. "2.0.14") to stdout; all human-readable
# progress goes to stderr so callers can capture the version cleanly.
# Returns non-zero on an unsupported (older / non-Intel) CPU.
detect_tdx_module_version() {
  local vendor family model codename version
  # Newest known TDX module branch. Used as the fallback for unrecognized CPUs
  # that appear to be newer than anything in the map below.
  local TDX_MODULE_LATEST="2.0.14"

  vendor=$(awk -F: '/^vendor_id/{gsub(/ /,"",$2);print $2;exit}' /proc/cpuinfo)
  family=$(awk -F: '/^cpu family/{gsub(/ /,"",$2);print $2;exit}' /proc/cpuinfo)
  # Match the bare "model\t\t: N" line, not "model name".
  model=$(awk -F: '/^model[[:space:]]*:/{gsub(/ /,"",$2);print $2;exit}' /proc/cpuinfo)

  if [ "$vendor" != "GenuineIntel" ]; then
    echo "ERROR: Unsupported CPU vendor '${vendor}' (Intel TDX requires GenuineIntel)" >&2
    return 1
  fi

  if [ -z "$family" ] || [ -z "$model" ]; then
    echo "ERROR: Could not determine CPU family/model from /proc/cpuinfo" >&2
    return 1
  fi

  # Anything beyond family 6 is necessarily newer than the current map.
  if [ "$family" -gt 6 ]; then
    echo "WARNING: Unrecognized newer CPU (family ${family} model ${model}); using latest TDX module ${TDX_MODULE_LATEST}" >&2
    echo "${TDX_MODULE_LATEST}"
    return 0
  fi

  if [ "$family" -ne 6 ]; then
    echo "ERROR: Unsupported CPU (family ${family} model ${model}); Intel TDX requires Sapphire Rapids or newer" >&2
    return 1
  fi

  case "$model" in
    143) codename="Sapphire Rapids"; version="1.5.24" ;;  # 0x8F
    207) codename="Emerald Rapids";  version="1.5.24" ;;  # 0xCF
    175) codename="Sierra Forest";   version="1.5.25" ;;  # 0xAF
    173) codename="Granite Rapids";  version="2.0.14" ;;  # 0xAD
    *)
      if [ "$model" -gt 175 ]; then
        echo "WARNING: Unrecognized newer CPU (family 6 model ${model}); using latest TDX module ${TDX_MODULE_LATEST}" >&2
        echo "${TDX_MODULE_LATEST}"
        return 0
      fi
      echo "ERROR: Unsupported CPU (family 6 model ${model})." >&2
      echo "Supported: Sapphire Rapids (143), Emerald Rapids (207), Sierra Forest (175), Granite Rapids (173)." >&2
      return 1
      ;;
  esac

  echo "Detected CPU: ${codename} (family ${family} model ${model}) -> TDX module ${version}" >&2
  echo "${version}"
}

update_tdx_module() {
  local TMP_DIR=$1
  local version
  version=$(detect_tdx_module_version) || exit 1
  echo "Updating TDX-module to ${version}..."
  pushd "${TMP_DIR}"
  wget "https://github.com/intel/confidential-computing.tdx.tdx-module/releases/download/TDX_MODULE_${version}/intel_tdx_module.tar.gz"
  tar -xvzf intel_tdx_module.tar.gz
  mkdir -p /boot/efi/EFI/TDX/
  cp -vf TDX-Module/intel_tdx_module.so /boot/efi/EFI/TDX/TDX-SEAM.so
  cp -vf TDX-Module/intel_tdx_module.so.sigstruct /boot/efi/EFI/TDX/TDX-SEAM.so.sigstruct
  popd
}

install_tdx_release_packages() {
  local tmp_dir="$1"

  # Noble gets its signed, pinned HWE kernel from Ubuntu and sp-qemu-tdx from
  # the dedicated Ubuntu 24.04 project release. Newer Ubuntu releases use their
  # complete distro kernel/QEMU stack instead.
  local ubuntu_version=""
  [ -f /etc/os-release ] && ubuntu_version=$(. /etc/os-release && echo "$VERSION_ID")
  if [ "$ubuntu_version" != "24.04" ]; then
    echo "Ubuntu ${ubuntu_version:-unknown}: skipping pinned Noble kernel/QEMU setup (distro stack is used)"
    return 0
  fi

  local work="${tmp_dir}/tdx-pkg"
  local kernel_work="${work}/kernel"
  local qemu_work="${work}/qemu"

  echo "Installing Canonical Noble kernel ${NOBLE_KERNEL_ABI}..."
  install_noble_stable_kernel "${kernel_work}"

  install_noble_coco_qemu "${qemu_work}"
}

TMP_DIR=$1

check_tdx_os_version() {
    local min_version="24.04"
    local min_num
    min_num=$(echo "$min_version" | awk -F. '{printf "%d%02d", $1, $2}')

    if [ ! -f /etc/os-release ]; then
        echo -e "${RED}ERROR: Could not determine OS version${NC}"
        echo "This script requires Ubuntu ${min_version} or higher."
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

cleanup_legacy_canonical_apt_policy() {
    # Older bootstrap revisions ran canonical/tdx helpers, which left a global
    # priority-4000 pin and enabled unattended package downgrades. Remove those
    # settings before any package operation. Repository entries may remain at
    # normal APT priority for the attestation packages used below.
    rm -f \
        /etc/apt/preferences.d/kobuk-tdx-kobuk-team-tdx-release-pin-4000 \
        /etc/apt/preferences.d/kobuk-tdx-kobuk-team-tdx-attestation-release-pin-4000 \
        /etc/apt/apt.conf.d/99unattended-upgrades-kobuk-tdx-release \
        /etc/apt/apt.conf.d/99unattended-upgrades-kobuk-tdx-attestation-release
}

check_tdx_os_version
cleanup_legacy_canonical_apt_policy

# Determine package source based on Ubuntu version
UBUNTU_VERSION=$(. /etc/os-release && echo "$VERSION_ID")
UBUNTU_NUM=$(echo "$UBUNTU_VERSION" | awk -F. '{printf "%d%02d", $1, $2}')
CODENAME=$(lsb_release -cs)

if [ "$UBUNTU_NUM" -ge 2510 ]; then
    USE_INTEL_REPO=1
    echo "Ubuntu ${UBUNTU_VERSION}: using Intel SGX repository"
else
    USE_INTEL_REPO=0
    echo "Ubuntu ${UBUNTU_VERSION}: using pinned Canonical HWE kernel, project TDX QEMU, and the Canonical attestation PPA"
fi

if [ "$USE_INTEL_REPO" -eq 1 ]; then
    # Ubuntu 25.10+: TDX host support is already in the running stock generic
    # kernel, and the Ubuntu archive ships a modern QEMU (>= 10) with TDX +
    # iommufd. So we skip the canonical/tdx repo, setup-tdx-host.sh and the kobuk
    # PPA entirely (kobuk has no build for these releases anyway) and just install
    # QEMU from the archive -- same approach as bootstrap_snp.sh. No kernel (the
    # host already runs a TDX-capable generic kernel) and no ovmf (the guest
    # firmware ships in the sp-vm release; qemu-system-x86 pulls ovmf anyway).
    print_section_header "Installing QEMU from Ubuntu archive..."
    apt-get update
    DEBIAN_FRONTEND=noninteractive apt-get install -y qemu-system-x86 qemu-utils
    check_error "Failed to install QEMU"
else
    # Ubuntu 24.04 uses the pinned Canonical HWE kernel and project QEMU. Do not
    # run Canonical's setup-tdx-host.sh: it globally pins its PPA at priority
    # 4000 and explicitly permits downgrades of QEMU and libvirt.
    print_section_header "Installing TDX kernel and QEMU..."
    install_tdx_release_packages "${TMP_DIR}"
fi

# Update the Intel TDX SEAM module (downloaded straight from Intel; independent
# of the kernel/QEMU source above).
update_tdx_module "${TMP_DIR}"

# Configure GRUB for TDX on every release: enable TDX in KVM (kvm_intel.tdx=on)
# and add nohibernate, then regenerate grub.cfg/initramfs. Canonical's stock
# generic kernel (25.10+) does not enable tdx in kvm_intel by default, and the
# -intel kernel does -- but setting the flag is harmless either way. The kernel
# whose initramfs we regenerate / make default is the pinned HWE kernel on 24.04
# (NEW_KERNEL_VERSION, set by install_noble_stable_kernel) and the running
# distro kernel elsewhere.
print_section_header "Configuring GRUB for TDX..."
setup_grub "${NEW_KERNEL_VERSION:-$(uname -r)}" tdx

print_section_header "Configuring package repositories..."

if [ "$USE_INTEL_REPO" -eq 1 ]; then
    # Add Intel SGX repository
    mkdir -p /etc/apt/keyrings
    curl -fsSL https://download.01.org/intel-sgx/sgx_repo/ubuntu/intel-sgx-deb.key \
        -o /etc/apt/keyrings/intel-sgx-keyring.asc
    check_error "Failed to download Intel SGX repository key"

    tee /etc/apt/sources.list.d/intel-sgx.list > /dev/null <<EOF
deb [signed-by=/etc/apt/keyrings/intel-sgx-keyring.asc arch=amd64] https://download.01.org/intel-sgx/sgx_repo/ubuntu ${CODENAME} main
EOF
else
    apt-get install -y software-properties-common
    if grep -Rqs 'kobuk-team/tdx-release' /etc/apt/sources.list.d/; then
        echo "Removing obsolete kobuk-team/tdx-release PPA"
        add-apt-repository -y --remove ppa:kobuk-team/tdx-release
        check_error "Failed to remove the obsolete TDX host PPA"
    fi
    if ! grep -Rqs 'kobuk-team/tdx-attestation-release' /etc/apt/sources.list.d/; then
        add-apt-repository -y ppa:kobuk-team/tdx-attestation-release
        check_error "Failed to add the TDX attestation PPA"
    fi
fi

apt-get update
check_error "Failed to update package lists"

verify_tdx_hardware

# Function to wait for service
wait_for_service() {
    local service=$1
    local max_attempts=30
    local attempt=1

    while [ $attempt -le $max_attempts ]; do
        if systemctl is-active --quiet $service; then
            echo -e "${GREEN}$service is up${NC}"
            return 0
        fi
        echo -n "."
        sleep 1
        attempt=$((attempt + 1))
    done
    echo -e "${RED}$service failed to start${NC}"
    return 1
}

register_platform() {
    local csv_file="pckid_retrieval.csv"
    
    if [ ! -f "$csv_file" ]; then
        echo -e "${RED}PCK ID retrieval file not found${NC}"
        return 1
    fi

    # The tool puts -user_token on its command line. Omit the flag and answer
    # the password prompt on stdin so the token is not visible in ps.
    echo -e "${GREEN}Registering with PCCS...${NC}"
    printf '%s\n' "$(pccs_registration_token)" | PCKIDRetrievalTool \
        -url "${PCCS_URL}" \
        -use_secure_cert "$(pccs_secure_cert_flag)"

    return $?
}

# Read this platform's PCK identity (encrypted PPID + SVNs) into globals
# EPPID/PCEID/CPUSVN/PCESVN/QEID. The encrypted PPID is PCS-encrypted (no -url),
# which is what both the local PCCS and Intel PCS expect. Returns non-zero if
# the tool produced no data (SGX not available / not configured).
get_pck_identity() {
    local csv=/tmp/pckid_retrieval.csv
    rm -f "$csv"
    PCKIDRetrievalTool -f "$csv" >/tmp/pckid_tool.out 2>&1 || true
    if [ ! -s "$csv" ]; then
        echo "PCK ID retrieval produced no data" >&2
        return 1
    fi
    IFS=, read -r EPPID PCEID CPUSVN PCESVN QEID _ < "$csv" || true
}

# HTTP code for this platform's PCK cert from the LOCAL PCCS (200 = available).
pccs_pckcert_code() {
    local curl_tls=(-k)
    if [ "$REMOTE_PCCS" -eq 1 ]; then
        curl_tls=(--cacert "${PCCS_CA_FILE}")
    fi
    curl -s "${curl_tls[@]}" -o /dev/null -w '%{http_code}' \
        "${PCCS_URL%/}/sgx/certification/v4/pckcert?qeid=${QEID}&encrypted_ppid=${EPPID}&cpusvn=${CPUSVN}&pcesvn=${PCESVN}&pceid=${PCEID}"
}

# HTTP code from Intel PCS directly, using the configured ApiKey. This bypasses
# PCCS, so it tells us whether the platform is actually registered (200), the
# authentication was rejected (401), or the platform was not found (404).
intel_pcs_pckcert_code() {
    local headers=()
    if [ -n "${PCCS_API_KEY}" ]; then
        headers=(-H "Ocp-Apim-Subscription-Key: ${PCCS_API_KEY}")
    fi
    curl -s -o /dev/null -w '%{http_code}' \
        "${headers[@]}" \
        "${INTEL_PCS_URL}/pckcert?qeid=${QEID}&encrypted_ppid=${EPPID}&cpusvn=${CPUSVN}&pcesvn=${PCESVN}&pceid=${PCEID}"
}

# Confirm the platform is usable (PCK cert retrievable via PCCS). If not, try to
# register once, then distinguish a PCCS-side problem from a real registration
# error by querying Intel PCS directly.
ensure_platform_registered() {
    print_section_header "Verifying platform registration..."

    if ! get_pck_identity; then
        echo -e "${FAILURE} Could not read platform PCK identity (SGX not available?)${NC}"
        return 1
    fi

    # Already served by the local PCCS?
    if [ "$(pccs_pckcert_code)" = "200" ]; then
        echo -e "${SUCCESS} Platform PCK cert available in PCCS${NC}"
        return 0
    fi

    # Try one (re)registration via PCCS, then recheck.
    echo "PCK cert not in PCCS yet, attempting registration..."
    printf '%s\n' "$(pccs_registration_token)" | PCKIDRetrievalTool -url "$PCCS_URL" -use_secure_cert "$(pccs_secure_cert_flag)" || true
    if [ "$(pccs_pckcert_code)" = "200" ]; then
        echo -e "${SUCCESS} Platform registered (PCK cert now in PCCS)${NC}"
        return 0
    fi

    if [ "$REMOTE_PCCS" -eq 1 ]; then
        echo -e "${FAILURE} Site PCCS did not serve the PCK cert after registration.${NC}"
        return 1
    fi

    # Still failing through PCCS. Ask Intel PCS directly to tell a PCCS problem
    # apart from a genuine registration error.
    local pcs_code
    pcs_code=$(intel_pcs_pckcert_code)
    echo "PCCS cannot serve the PCK cert; Intel PCS direct check = HTTP ${pcs_code}"
    case "$pcs_code" in
        200)
            echo -e "${FAILURE} PCCS problem: the platform IS registered (Intel PCS has the cert), but PCCS will not serve it.${NC}"
            echo "This is not a registration error. Likely a stale/invalid PCCS ApiKey or cache. Check:"
            echo "  - sudo systemctl restart pccs        (reload config)"
            echo "  - journalctl -u pccs -n 50           (look for 'invalid subscription key')"
            echo "  - ApiKey in /opt/intel/sgx-dcap-pccs/config/default.json"
            ;;
        401)
            echo -e "${FAILURE} Intel PCS rejected authentication (HTTP 401).${NC}"
            if [ -n "${PCCS_API_KEY}" ]; then
                echo "Remove the invalid PCCS_API_KEY to use anonymous access, or supply a valid private subscription key."
            else
                echo "Anonymous access was rejected; check the Intel PCS endpoint/proxy or supply a valid private subscription key."
            fi
            echo "Re-run bootstrap_tdx to update PCCS configuration."
            ;;
        404)
            echo -e "${FAILURE} Registration error: the platform is NOT registered (Intel PCS returned 404).${NC}"
            echo -e "${YELLOW}Reboot into BIOS and set:${NC}"
            echo "  - SGX Factory Reset        -> Enable"
            echo "  - SGX Auto MP Registration -> Enable"
            echo "Then reboot and re-run the bootstrap."
            ;;
        *)
            echo -e "${FAILURE} Could not determine status (Intel PCS HTTP ${pcs_code}). Check network/proxy and PCCS logs.${NC}"
            ;;
    esac
    return 1
}

remove_pccs() {
    print_section_header "Removing existing PCCS installation..."

    # Check package state in dpkg database (any state: ii, iF, iU, rc...)
    local state
    state=$(dpkg-query -W -f='${db:Status-Abbrev}' sgx-dcap-pccs 2>/dev/null || true)

    if [ -n "$state" ] && [ "$state" != "un " ]; then
        echo "Found sgx-dcap-pccs in state '${state}', purging..."

        # Try normal purge first
        if ! dpkg --purge --force-all sgx-dcap-pccs 2>/dev/null; then
            # Maintainer scripts are failing — neutralize them and retry
            echo "Purge failed, neutralizing maintainer scripts..."
            local f
            for f in /var/lib/dpkg/info/sgx-dcap-pccs.{prerm,postrm,postinst,preinst}; do
                if [ -f "$f" ]; then
                    printf '#!/bin/sh\nexit 0\n' > "$f"
                    chmod +x "$f"
                fi
            done
            dpkg --purge --force-all sgx-dcap-pccs
        fi

        # Verify it's actually gone
        state=$(dpkg-query -W -f='${db:Status-Abbrev}' sgx-dcap-pccs 2>/dev/null || true)
        if [ -n "$state" ] && [ "$state" != "un " ]; then
            echo -e "${RED}ERROR: Failed to purge sgx-dcap-pccs (state: ${state})${NC}"
            exit 1
        fi
        echo "Package purged successfully"
    else
        echo "Package sgx-dcap-pccs not installed, skipping purge"
    fi

    # Always remove the directory: PCCS generates files dpkg doesn't track
    # (pckcache.db, logs, node_modules, retrieval CSVs)
    if [ -d /opt/intel/sgx-dcap-pccs ]; then
        echo "Removing /opt/intel/sgx-dcap-pccs..."
        rm -rf /opt/intel/sgx-dcap-pccs
    fi
}

print_section_header "Starting clean PCCS installation and setup..."

# Check if running as root
if [ "$EUID" -ne 0 ]; then
    echo -e "${RED}Please run as root${NC}"
    exit 1
fi

# Stop and disable all services first (ignore missing units)
print_section_header "Stopping all services..."
for svc in pccs qgsd mpa_registration_tool; do
    if systemctl list-unit-files "${svc}.service" --no-legend 2>/dev/null | grep -q .; then
        systemctl stop "$svc" 2>/dev/null || true
        systemctl disable "$svc" 2>/dev/null || true
    else
        echo "Service ${svc} not found, skipping"
    fi
done

print_section_header "Removing existing packages..."
remove_pccs

# Clean up old configurations
print_section_header "Cleaning up old configurations..."
rm -f /etc/sgx_default_qcnl.conf

# Install packages
print_section_header "Installing packages..."

attestation_packages=(
    tdx-qgs
    libsgx-dcap-default-qpl
    sgx-ra-service
    sgx-pck-id-retrieval-tool
)
if [ "$REMOTE_PCCS" -eq 0 ]; then
    attestation_packages=(sgx-dcap-pccs "${attestation_packages[@]}")
fi

if [ "$USE_INTEL_REPO" -eq 1 ]; then
    # Intel SGX repo: install attestation packages directly.
    # Top-level packages only; lib* deps (urts, enclave-common, pce/tdx-logic,
    # ae-*) are pulled in automatically.
    #   - sgx-dcap-pccs, tdx-qgs       : PCCS caching service + Quote Generation
    #   - libsgx-dcap-default-qpl      : Intel Quote Provider library (QPL)
    #   - sgx-ra-service               : direct (RA) registration method
    #   - sgx-pck-id-retrieval-tool    : indirect registration method
    # DEBIAN_FRONTEND=noninteractive: sgx-dcap-pccs postinst otherwise launches
    # an interactive install.sh; noninteractive makes it skip that (we write the
    # PCCS config ourselves below) and the package configures cleanly.
    # A site PCCS_URL skips sgx-dcap-pccs: this host must not run its own cache.
    DEBIAN_FRONTEND=noninteractive apt-get install -y "${attestation_packages[@]}"
    check_error "Failed to install packages"
else
    # Install the same host attestation components used by Canonical, but do it
    # directly and without their global PPA pin or --allow-downgrades.
    DEBIAN_FRONTEND=noninteractive apt-get install -y --no-remove "${attestation_packages[@]}"
    check_error "Failed to install attestation packages"
fi

if [ "$REMOTE_PCCS" -eq 1 ]; then
    install_remote_pccs_ca
    write_qcnl
    print_section_header "Enabling quote generation..."
    systemctl enable qgsd
    systemctl daemon-reload
else
    # A switch back to the local cache must drop the site trust anchor.
    remove_site_pccs_ca
    # Configure PCCS (config + QCNL + npm/SSL + permissions); defined above.
    configure_pccs

    # Enable and start services
    print_section_header "Enabling and starting services..."
    systemctl enable pccs qgsd mpa_registration_tool
    systemctl daemon-reload

    # Start PCCS first. Use restart (not start): if pccs is already running from a
    # previous run / boot it would keep its stale in-memory config and ignore the
    # freshly written default.json (e.g. an updated ApiKey), causing 401s from Intel
    # PCS. restart forces it to reload the current config.
    print_section_header "Starting PCCS..."
    systemctl restart pccs
    wait_for_service pccs
    check_error "Failed to start PCCS"
    sleep 5
fi

# Get platform info and register
if [ "$REMOTE_PCCS" -eq 1 ]; then
    cd /tmp
else
    cd /opt/intel/sgx-dcap-pccs/
fi
print_section_header "Running PCKIDRetrievalTool..."
rm -f pckid_retrieval.csv
PCKIDRetrievalTool
check_error "PCKIDRetrievalTool failed"

print_section_header "Registering platform with PCCS..."
register_platform
check_error "Failed to register platform"

# Start remaining services. Use restart (not start) so they reload the freshly
# written config: qgsd re-reads /etc/sgx_default_qcnl.conf, and the one-shot
# mpa_registration_tool re-runs the registration flow.
print_section_header "Starting remaining services..."
configure_qgs   # select the Unix socket before (re)starting qgsd
systemctl restart qgsd
wait_for_service qgsd
if [ ! -S /run/tdx-qgs/qgs.socket ]; then
    echo -e "${RED}Error: QGS Unix socket was not created${NC}" >&2
    exit 1
fi
if [ "$(stat -Lc '%a %U:%G' /run/tdx-qgs/qgs.socket)" != "660 qgsd:qgsd" ]; then
    echo -e "${RED}Error: QGS Unix socket must be mode 0660 and owned by qgsd:qgsd${NC}" >&2
    stat -Lc 'Actual QGS socket: mode=%a owner=%U:%G path=%n' \
        /run/tdx-qgs/qgs.socket >&2
    exit 1
fi
if [ "$REMOTE_PCCS" -eq 0 ]; then
    systemctl restart mpa_registration_tool
fi

# Check services status
print_section_header "Checking services status..."
status_services=(qgsd)
if [ "$REMOTE_PCCS" -eq 0 ]; then
    status_services=(pccs qgsd)
fi
for service in "${status_services[@]}"; do
    echo -e "\n${YELLOW}${service} Status:${NC}"
    if ! systemctl is-active --quiet $service; then
        echo -e "${RED}Error: $service is not running${NC}"
        systemctl status $service --no-pager
        exit 1
    else
        echo -e "${GREEN}$service is running${NC}"
        systemctl status $service --no-pager
    fi
done

if [ "$REMOTE_PCCS" -eq 0 ]; then
    # Separately handle mpa_registration_tool since it's expected to exit
    echo -e "\n${YELLOW}mpa_registration_tool Status:${NC}"
    if systemctl is-enabled --quiet mpa_registration_tool; then
        echo -e "${GREEN}mpa_registration_tool was properly configured${NC}"
        systemctl status mpa_registration_tool --no-pager || true
    else
        echo -e "${RED}Error: mpa_registration_tool is not properly configured${NC}"
        exit 1
    fi
fi

# All components installed and started — confirm the platform is registered.
if ! ensure_platform_registered; then
    exit 1
fi

print_section_header "Installation and setup completed!"
echo -e "${YELLOW}To check logs use:${NC}"
echo "PCCS logs: journalctl -u pccs -f"
echo "QGSD logs: journalctl -u qgsd -f"
echo "MPA Registration logs: cat /var/log/mpa_registration.log"

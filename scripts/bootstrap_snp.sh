#!/bin/bash
set -e

source_common() {
    local script_dir="$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")"
    source "${script_dir}/common.sh"
    source "${script_dir}/setup_libvirt_host.sh"
}

get_kernel_log() {
    if command -v journalctl >/dev/null 2>&1; then
        journalctl -k -b 2>/dev/null
    else
        dmesg 2>/dev/null
    fi
}

check_snp_status() {
    print_section_header "SNP Status Validation"
    
    local all_good=true
    
    echo "Checking KVM AMD parameters..."
    for param in sev sev_es sev_snp; do
        local param_file="/sys/module/kvm_amd/parameters/$param"
        if [ -f "$param_file" ]; then
            local value=$(cat "$param_file" 2>/dev/null || echo "N")
            printf "  %-12s: %s" "kvm_amd.$param" "$value"
            if [ "$value" = "Y" ]; then
                echo " ✓"
            else
                echo " ✗ FAILED"
                all_good=false
            fi
        else
            echo "  kvm_amd.$param: FILE NOT FOUND ✗"
            all_good=false
        fi
    done
    
    echo ""
    local klog
    klog="$(get_kernel_log)"

    echo ""
    echo "Checking SEV-SNP kernel log messages..."

    if echo "$klog" | grep -q "SEV-SNP: RMP table physical range"; then
        local rmp_range=$(echo "$klog" | grep "SEV-SNP: RMP table physical range" | tail -1)
        echo "  RMP Table: ✓ ($rmp_range)"
    else
        echo "  RMP Table: ✗ FAILED - No RMP table found"
        all_good=false
    fi

    if echo "$klog" | grep -q "SEV API:"; then
        local sev_api
        sev_api=$(echo "$klog" | grep "SEV API:" | grep -v "SEV-SNP API:" \
            | sed -n 's/.*SEV API:\([0-9.]*\).*/\1/p' | tail -1)
        echo "  SEV API: ✓ (version $sev_api)"
    else
        echo "  SEV API: ✗ FAILED - No SEV API info"
        all_good=false
    fi

    # SEV-SNP API
    if echo "$klog" | grep -q "SEV-SNP API:"; then
        local snp_api
        snp_api=$(echo "$klog" | grep "SEV-SNP API:" \
            | sed -n 's/.*SEV-SNP API:\([0-9.]*\).*/\1/p' | tail -1)
        echo "  SEV-SNP API: ✓ (version $snp_api)"
    else
        echo "  SEV-SNP API: ✗ FAILED - No SEV-SNP API info"
        all_good=false
    fi

    if echo "$klog" | grep -q "SEV-SNP enabled"; then
        local snp_asids
        snp_asids=$(echo "$klog" | grep "SEV-SNP enabled" | tail -1 \
            | sed 's/.*(\(ASIDs.*\))/\1/')
        echo "  SEV-SNP ASIDs: ✓ ($snp_asids)"
    else
        echo "  SEV-SNP ASIDs: ✗ FAILED - No ASID allocation found"
        all_good=false
    fi
    
    if [ "$all_good" = "true" ]; then
        echo ""
        echo "✓ All SNP checks passed"
        return 0
    else
        echo ""
        echo "✗ Some SNP checks failed"
        return 1
    fi
}

check_iommu_configuration() {
    print_section_header "IOMMU Configuration Check"
    
    local all_good=true
    
    if [ -d "/sys/kernel/iommu_groups" ]; then
        local group_count=$(ls /sys/kernel/iommu_groups/ | wc -l)
        echo "  IOMMU Groups: ✓ ($group_count groups found)"
    else
        echo "  IOMMU Groups: ✗ FAILED - IOMMU not enabled"
        all_good=false
    fi
    
    if dmesg | grep -q "AMD-Vi:"; then
        echo "  AMD-Vi: ✓ (AMD IOMMU detected)"
    else
        echo "  AMD-Vi: ⚠ WARNING - No AMD-Vi messages found"
    fi
    
    if lsmod | grep -q vfio; then
        echo "  VFIO Modules: ✓ (VFIO loaded)"
        lsmod | grep vfio | while read line; do
            echo "    - $line"
        done
    else
        echo "  VFIO Modules: ⚠ WARNING - VFIO not loaded"
    fi
    
    return 0
}

check_cpu_performance_settings() {
    print_section_header "CPU Performance Settings"
    
    echo "Checking CPU governor settings..."
    local governors_ok=true
    for cpu in /sys/devices/system/cpu/cpu[0-9]*; do
        if [ -f "$cpu/cpufreq/scaling_governor" ]; then
            local cpu_num=$(basename "$cpu")
            local governor=$(cat "$cpu/cpufreq/scaling_governor")
            if [ "$governor" = "performance" ]; then
                echo "  $cpu_num: ✓ $governor"
            else
                echo "  $cpu_num: ⚠ $governor (recommended: performance)"
                governors_ok=false
            fi
        fi
    done
    
    if [ "$governors_ok" = "false" ]; then
        echo ""
        echo "To set performance governor:"
        echo "  echo performance | sudo tee /sys/devices/system/cpu/cpu*/cpufreq/scaling_governor"
    fi
    
    echo ""
    echo "Checking C-State configuration..."
    if [ -f "/sys/module/intel_idle/parameters/max_cstate" ]; then
        local max_cstate=$(cat /sys/module/intel_idle/parameters/max_cstate)
        echo "  Intel max_cstate: $max_cstate"
    elif [ -d "/sys/devices/system/cpu/cpu0/cpuidle" ]; then
        echo "  AMD cpuidle states detected"
        local state_count=$(ls /sys/devices/system/cpu/cpu0/cpuidle/ | grep state | wc -l)
        echo "  Available idle states: $state_count"
    else
        echo "  C-State info: Not available"
    fi
}

check_memory_configuration() {
    print_section_header "Memory Configuration for SNP"
    
    echo "Checking huge pages configuration..."
    if [ -f "/proc/meminfo" ]; then
        local hugepages_total=$(grep HugePages_Total /proc/meminfo | awk '{print $2}')
        local hugepages_free=$(grep HugePages_Free /proc/meminfo | awk '{print $2}')
        local hugepage_size=$(grep Hugepagesize /proc/meminfo | awk '{print $2}')
        
        echo "  HugePages Total: $hugepages_total"
        echo "  HugePages Free: $hugepages_free"
        echo "  HugePage Size: ${hugepage_size}kB"
        
        if [ "$hugepages_total" -gt 0 ]; then
            echo "  ✓ Huge pages configured"
        else
            echo "  ⚠ No huge pages configured (may impact VM performance)"
        fi
    fi
    
    local total_mem=$(free -g | awk '/^Mem:/{print $2}')
    local available_mem=$(free -g | awk '/^Mem:/{print $7}')
    echo "  Total Memory: ${total_mem}GB"
    echo "  Available Memory: ${available_mem}GB"
}

check_gpu_passthrough_readiness() {
    print_section_header "GPU Passthrough Readiness"
    
    local all_good=true
    echo "Scanning for NVIDIA GPUs..."
    if command -v lspci >/dev/null; then
        local nvidia_count=$(lspci | grep -i nvidia | wc -l)
        if [ "$nvidia_count" -gt 0 ]; then
            echo "  NVIDIA GPUs found: $nvidia_count"
            lspci | grep -i nvidia | while read line; do
                echo "    - $line"
            done
        else
            echo "  NVIDIA GPUs: ⚠ No NVIDIA GPUs detected"
        fi
    else
        echo "  GPU Detection: ✗ lspci not available"
        all_good=false
    fi
    
    if [ -d "/sys/kernel/iommu_groups" ]; then
        echo ""
        echo "Checking GPU IOMMU groups..."
        local gpu_found=false
        for d in /sys/kernel/iommu_groups/*/devices/*; do 
            if [ -e "$d" ]; then
                local device_id=$(basename "$d")
                local device_info=$(lspci -s "$device_id" 2>/dev/null)
                if echo "$device_info" | grep -qi nvidia; then
                    local group_num=$(echo "$d" | sed 's|.*/iommu_groups/\([0-9]*\)/.*|\1|')
                    echo "  GPU in IOMMU Group $group_num: $device_info"
                    gpu_found=true
                    
                    echo "    Group $group_num devices:"
                    for group_device in /sys/kernel/iommu_groups/$group_num/devices/*; do
                        if [ -e "$group_device" ]; then
                            local gd_id=$(basename "$group_device")
                            local gd_info=$(lspci -s "$gd_id" 2>/dev/null)
                            echo "      - $gd_info"
                        fi
                    done
                fi
            fi
        done
        
        if [ "$gpu_found" = "false" ]; then
            echo "  ⚠ No NVIDIA GPUs found in IOMMU groups"
        fi
    fi
    
    return 0
}

run_comprehensive_snp_gpu_check() {
    echo "========================================"
    echo "SNP GPU Passthrough Comprehensive Check"
    echo "========================================"
    echo ""
    
    check_snp_status
    local snp_status=$?
    
    check_iommu_configuration
    check_gpu_passthrough_readiness
    check_cpu_performance_settings
    check_memory_configuration
    
    echo ""
    print_section_header "Summary"
    if [ $snp_status -eq 0 ]; then
        echo "✓ SNP is properly configured and ready"
        echo "✓ System appears ready for confidential GPU computing"
        echo ""
        echo "Next steps:"
        echo "1. Configure VM with GPU passthrough"
        echo "2. Ensure host NVIDIA drivers are blacklisted for passthrough GPU"
        echo "3. Test VM boot with SEV-SNP + GPU passthrough"
    else
        echo "✗ SNP configuration issues detected"
        echo "✗ Please resolve SNP issues before proceeding with GPU passthrough"
    fi
    
    return $snp_status
}

install_noble_snp_stack() {
    local tmp_dir="$1"
    local work="${tmp_dir}/snp-pkg"
    local kernel_work="${work}/kernel"
    local qemu_work="${work}/qemu"

    echo "Installing Canonical Noble kernel ${NOBLE_KERNEL_ABI} for SEV-SNP..."
    install_noble_stable_kernel "${kernel_work}"
    install_noble_coco_qemu "${qemu_work}"
}

install_prerequisites() {
    local tmp_dir="$1"
    local ubuntu_version=""

    print_section_header "Installing SNP Hypervisor Stack"
    CURRENT_KERNEL=$(uname -r)
    NEW_KERNEL_VERSION="${CURRENT_KERNEL}"

    [ -f /etc/os-release ] && ubuntu_version=$(. /etc/os-release && echo "$VERSION_ID")
    if [ "$ubuntu_version" = "24.04" ]; then
        # TDX and SEV-SNP share the same pinned Canonical kernel and upstream
        # QEMU package on Noble. AMD firmware and guest bios_amd stay separate.
        install_noble_snp_stack "${tmp_dir}"
        setup_grub "${NEW_KERNEL_VERSION:-$(uname -r)}" snp
    else
        echo "Ubuntu ${ubuntu_version:-unknown}: using distro kernel and QEMU"
        apt update && DEBIAN_FRONTEND=noninteractive apt install -y qemu-system-x86 qemu-utils
    fi
}

update_snp_firmware() {
    TMP_DIR=$1
    local model=$2

    local firmware_name=""
    local destination_filename=""
    if [[ "$model" == "Milan" ]]; then
        firmware_name="amd_sev_fam19h_model0xh_1.55.36"
        destination_filename="amd_sev_fam19h_model0xh.sbin"
    elif [[ "$model" == "Genoa" ]]; then
        firmware_name="amd_sev_fam19h_model1xh_1.55.49"
        destination_filename="amd_sev_fam19h_model1xh.sbin"
    elif [[ "$model" == "Turin" ]]; then
        firmware_name="amd_sev_fam1ah_model0xh_1.55.65"
        destination_filename="amd_sev_fam1ah_model0xh.sbin"
    else
        echo "Skipping firmware update: Model is not Milan, Genoa or Turin."
        return 0
    fi

    if ! command -v unzip &> /dev/null ; then
        apt-get update && apt-get install -y unzip || return 1
    fi

    pushd "${TMP_DIR}"
    wget "https://download.amd.com/developer/eula/sev/${firmware_name}.zip"
    if [ $? -ne 0 ]; then
        echo "Failed to download ${firmware_name}.zip"
        return 1
    fi
    mkdir -p /lib/firmware/amd
    unzip "${firmware_name}.zip"
    cp -vf "${firmware_name}.sbin" "/lib/firmware/amd/${destination_filename}"

    # reload modules to pick up new firmware without reboot
    rmmod kvm_amd || echo "Warning: Failed to unload kvm_amd"
    rmmod ccp || echo "Warning: Failed to unload ccp"
    modprobe ccp || { echo "Failed to load ccp"; return 1; }
    modprobe kvm_amd || { echo "Failed to load kvm_amd"; return 1; }

    popd
}

usage() {
    cat <<EOF
Usage: sudo $0 [--apt-mirror URL]

Prepare an Ubuntu host as an AMD SEV-SNP hypervisor.
EOF
    apt_mirror_help
}

bootstrap() {
    while [[ $# -gt 0 ]]; do
        if take_apt_mirror_option "$@"; then
            shift "$APT_MIRROR_SHIFT"
            continue
        fi
        case "$1" in
            -h|--help)
                usage
                exit 0
                ;;
            *)
                echo "ERROR: Unknown argument: $1" >&2
                usage
                return 1
                ;;
        esac
    done

    check_os_version "24.04"
    get_supported_ubuntu_version || return 1

    CPU_MODEL=$(lscpu | grep "^Model name:" | sed 's/Model name: *//')

    if [[ ! "$CPU_MODEL" =~ "AMD" ]]; then
        echo "ERROR: This script is only intended for AMD processors."
        exit 1
    fi

    AMD_GEN="unknown"
    if [[ "$CPU_MODEL" =~ ^AMD[[:space:]]*EPYC[[:space:]]*7[0-9]{2}3.*$ ]]; then
        echo "AMD Milan CPU Found"
        AMD_GEN="Milan"
    elif [[ "$CPU_MODEL" =~ ^AMD[[:space:]]*EPYC[[:space:]]*9[0-9]{2}4.*$ ]]; then
        echo "This processor is AMD Genoa."
        AMD_GEN="Genoa"
    elif [[ "$CPU_MODEL" =~ ^AMD[[:space:]]*EPYC[[:space:]]*9[0-9]{2}5.*$ ]]; then
        echo "This processor is AMD Turin."
        AMD_GEN="Turin"
    else
        echo "Unknown CPU model: <$CPU_MODEL>"
        read -p "Do you want to continue? (y/n): " choice
        if [[ "$choice" != "y" ]]; then
            echo "Exiting script."
            exit 1
        fi
    fi

    # Check if the script is running as root
    print_section_header "Privilege Check"
    if [ "$(id -u)" -ne 0 ]; then
        echo "This script must be run as root. Please run with sudo."
        exit 1
    fi

    TMP_DIR=$(mktemp -d)

    use_apt_mirror || return 1

    echo "Installing required tools..."
    apt update && apt install -y unzip wget

    install_prerequisites "${TMP_DIR}"

    print_section_header "SNP Firmware Update"
    echo "Updating SNP firmware..."
    update_snp_firmware "${TMP_DIR}" "${AMD_GEN}"

    # On Ubuntu 24.04 the SNP-capable kernel is only active after rebooting into it.
    # Stop before BIOS/SNP validation so the checks run against the right kernel.
    if [ -n "${NEW_KERNEL_VERSION:-}" ] && [ "${NEW_KERNEL_VERSION}" != "${CURRENT_KERNEL:-$(uname -r)}" ]; then
        print_section_header "Reboot Required"
        echo "Installed SEV-SNP kernel ${NEW_KERNEL_VERSION}; currently running ${CURRENT_KERNEL}."
        echo "Reboot into the new kernel, then re-run this script to complete SNP setup."
        rm -rf "${TMP_DIR}"
        exit 0
    fi

    if [ -f "$(dirname "${BASH_SOURCE[0]}")/setup_snp.sh" ]; then
        echo "Running SEV_SNP setup script..."
        cp "$(dirname "${BASH_SOURCE[0]}")/setup_snp.sh" "${TMP_DIR}/"
        chmod +x "${TMP_DIR}/setup_snp.sh"
        if ! "${TMP_DIR}/setup_snp.sh"; then
            echo -e "${RED}ERROR: SEV_SNP setup failed${NC}"
            exit 1
        fi
    else 
        echo -e "${RED}ERROR: setup_snp.sh not found${NC}"
        exit 1
    fi

    print_section_header "SNP GPU Compatibility Check"
    if [ $? -ne 0 ]; then
        echo -e "${RED}ERROR: SNP GPU compatibility check failed${NC}"
        read -p "Continue anyway? (y/N): " continue_choice
        if [[ "$continue_choice" != "y" && "$continue_choice" != "Y" ]]; then
            exit 1
        fi
    fi

    setup_libvirt_host sev-snp || {
        echo -e "${RED}ERROR: libvirt host setup failed${NC}"
        return 1
    }
    install_spvm_launcher_prerequisites "${TMP_DIR}" || return 1

    print_section_header "Hardware Configuration"
    if command -v lspci >/dev/null; then
        echo "Checking NVIDIA GPU configuration..."
        setup_nvidia_gpus "${TMP_DIR}" "auto"
        setup_cx7_bridge_vfio "amd_iommu=on"
        verify_cx7_vfio_setup
    else
        echo "Skipping NVIDIA GPU check (lspci not found)"
    fi    

    run_comprehensive_snp_gpu_check

    # Clean up temporary directory
    print_section_header "Cleanup"
    echo "Cleaning up..."
    rm -rf "${TMP_DIR}"

    print_section_header "Installation Status"
    echo "Installation complete."
}

source_common

if [[ "${BASH_SOURCE[0]}" != "${0}" ]]; then
  echo "Script was sourced"
else
  bootstrap "$@"
fi

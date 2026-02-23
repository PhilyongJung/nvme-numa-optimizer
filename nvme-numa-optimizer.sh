#!/usr/bin/env bash
#
# nvme-numa-optimizer.sh — NVMe NUMA-Aware IRQ Affinity Optimizer
#
# Diagnoses NVMe queue-pair IRQ-to-CPU affinity on multi-NUMA Linux servers,
# recommends optimal mappings based on NUMA distance, and generates
# a Mermaid topology report + an apply script.
#
# Usage: ./nvme-numa-optimizer.sh [OPTIONS]
#
set -euo pipefail

###############################################################################
# Section 1: Argument Parsing & Utilities
###############################################################################

VERSION="1.0.0"
SCRIPT_NAME="$(basename "$0")"

# Defaults
NO_COLOR=false
REPORT_ONLY=false
APPLY_NOW=false
OUTPUT_DIR="."
RUN_SECTION=""
HELP=false

# Parse arguments
while [[ $# -gt 0 ]]; do
    case "$1" in
        --no-color)   NO_COLOR=true; shift ;;
        --report-only) REPORT_ONLY=true; shift ;;
        --apply)      APPLY_NOW=true; shift ;;
        --output-dir)
            if [[ -z "${2:-}" ]]; then
                echo "Error: --output-dir requires a directory argument" >&2
                exit 1
            fi
            OUTPUT_DIR="$2"; shift 2 ;;
        --section)
            if [[ -z "${2:-}" ]]; then
                echo "Error: --section requires a name (numa|pcie|nvme|nic|irq|summary|mermaid)" >&2
                exit 1
            fi
            RUN_SECTION="$2"; shift 2 ;;
        --help|-h)    HELP=true; shift ;;
        *)
            echo "Unknown option: $1" >&2
            echo "Try '$SCRIPT_NAME --help' for usage." >&2
            exit 1 ;;
    esac
done

# ── Color functions ──────────────────────────────────────────────────────────

if [[ "$NO_COLOR" == true ]] || [[ ! -t 1 ]]; then
    _R="" _G="" _Y="" _B="" _M="" _C="" _W="" _BOLD="" _DIM="" _RST=""
else
    _R=$'\e[31m'  _G=$'\e[32m'  _Y=$'\e[33m'  _B=$'\e[34m'
    _M=$'\e[35m'  _C=$'\e[36m'  _W=$'\e[37m'
    _BOLD=$'\e[1m' _DIM=$'\e[2m' _RST=$'\e[0m'
fi

cprint()         { local c="$1"; shift; printf "%s%s%s\n" "$c" "$*" "$_RST"; }
section_header() { printf "\n%s══════════════════════════════════════════════════════════════%s\n" "$_BOLD$_C" "$_RST"
                   printf "%s  %s%s\n" "$_BOLD$_C" "$*" "$_RST"
                   printf "%s══════════════════════════════════════════════════════════════%s\n" "$_BOLD$_C" "$_RST"; }
kv()             { printf "  ${_BOLD}%-24s${_RST} %s\n" "$1:" "$2"; }
warn()           { printf "  ${_Y}⚠ %s${_RST}\n" "$*"; }
info()           { printf "  ${_G}✓ %s${_RST}\n" "$*"; }
err()            { printf "  ${_R}✗ %s${_RST}\n" "$*"; }

# ── Help ─────────────────────────────────────────────────────────────────────

show_help() {
    cat <<EOF
${_BOLD}NVMe NUMA-Aware IRQ Affinity Optimizer v${VERSION}${_RST}

Analyzes NVMe/NIC IRQ-to-CPU affinity and recommends NUMA-optimal mappings.

${_BOLD}USAGE${_RST}
    $SCRIPT_NAME [OPTIONS]

${_BOLD}OPTIONS${_RST}
    --no-color          Disable ANSI color output
    --report-only       Analysis only; do not generate apply script
    --apply             Apply optimizations immediately (requires root)
    --output-dir DIR    Output directory for reports (default: .)
    --section NAME      Run specific section only:
                          numa, pcie, nvme, nic, irq, summary, mermaid
    --help, -h          Show this help

${_BOLD}EXAMPLES${_RST}
    # Diagnostic only (no root needed):
    $SCRIPT_NAME --report-only

    # Full analysis with colored output:
    sudo $SCRIPT_NAME

    # Apply optimizations immediately:
    sudo $SCRIPT_NAME --apply

    # Output reports to /tmp:
    sudo $SCRIPT_NAME --output-dir /tmp

${_BOLD}OUTPUT FILES${_RST}
    topology-report.md      Mermaid diagrams + topology report
    apply-irq-affinity.sh   Optimization commands (unless --report-only)

EOF
}

if [[ "$HELP" == true ]]; then
    show_help
    exit 0
fi

# ── Tool detection ───────────────────────────────────────────────────────────

declare -A TOOL_AVAILABLE
for tool in numactl lspci nvme ethtool lscpu irqbalance systemctl; do
    if command -v "$tool" &>/dev/null; then
        TOOL_AVAILABLE[$tool]=true
    else
        TOOL_AVAILABLE[$tool]=false
    fi
done

# ── Pre-flight checks ───────────────────────────────────────────────────────

IS_ROOT=false
[[ $EUID -eq 0 ]] && IS_ROOT=true

if [[ "$APPLY_NOW" == true && "$IS_ROOT" == false ]]; then
    cprint "$_R" "Error: --apply requires root privileges. Re-run with sudo."
    exit 1
fi

mkdir -p "$OUTPUT_DIR"

REPORT_FILE="$OUTPUT_DIR/topology-report.md"
APPLY_FILE="$OUTPUT_DIR/apply-irq-affinity.sh"

# Print banner
cprint "$_BOLD$_C" "╔══════════════════════════════════════════════════════════════╗"
cprint "$_BOLD$_C" "║    NVMe NUMA-Aware IRQ Affinity Optimizer  v${VERSION}          ║"
cprint "$_BOLD$_C" "╚══════════════════════════════════════════════════════════════╝"
echo ""
kv "Date" "$(date '+%Y-%m-%d %H:%M:%S')"
kv "Hostname" "$(hostname)"
kv "Kernel" "$(uname -r)"
kv "Running as root" "$IS_ROOT"
kv "Report-only mode" "$REPORT_ONLY"

# Report available tools
echo ""
for tool in numactl lspci nvme ethtool lscpu; do
    if [[ "${TOOL_AVAILABLE[$tool]}" == true ]]; then
        info "$tool found: $(command -v "$tool")"
    else
        warn "$tool not found — using sysfs fallback"
    fi
done

should_run() {
    [[ -z "$RUN_SECTION" ]] || [[ "$RUN_SECTION" == "$1" ]]
}

###############################################################################
# Section 2: NUMA Topology Collection
###############################################################################

declare -A NUMA_CPUS NUMA_CPULIST NUMA_MEM_MB NUMA_DIST
NUMA_NODES=()
TOTAL_SOCKETS=0
TOTAL_CORES=0
TOTAL_THREADS=0

collect_numa_topology() {
    section_header "Section 2: NUMA Topology"

    # Discover NUMA nodes
    local node_dir="/sys/devices/system/node"
    if [[ ! -d "$node_dir" ]]; then
        warn "No NUMA sysfs found — assuming single-node system"
        NUMA_NODES=(0)
        # Fallback: all online CPUs belong to node 0
        if [[ -f /sys/devices/system/cpu/online ]]; then
            NUMA_CPULIST[0]="$(cat /sys/devices/system/cpu/online)"
        else
            NUMA_CPULIST[0]="0"
        fi
        NUMA_MEM_MB[0]="unknown"
        NUMA_DIST["0,0"]=10
    else
        for ndir in "$node_dir"/node[0-9]*; do
            local n
            n="$(basename "$ndir")"
            n="${n#node}"
            NUMA_NODES+=("$n")

            # CPU list
            if [[ -f "$ndir/cpulist" ]]; then
                NUMA_CPULIST[$n]="$(cat "$ndir/cpulist")"
            else
                NUMA_CPULIST[$n]=""
            fi

            # Memory (MemTotal in kB → MiB)
            if [[ -f "$ndir/meminfo" ]]; then
                local mem_kb
                mem_kb=$(awk '/MemTotal/ {print $4}' "$ndir/meminfo" 2>/dev/null || echo 0)
                NUMA_MEM_MB[$n]=$(( mem_kb / 1024 ))
            else
                NUMA_MEM_MB[$n]=0
            fi

            # Distance row
            if [[ -f "$ndir/distance" ]]; then
                local idx=0
                for d in $(cat "$ndir/distance"); do
                    NUMA_DIST["$n,$idx"]="$d"
                    idx=$((idx + 1))
                done
            fi
        done
    fi

    # Expand CPU lists into arrays for later use
    for n in "${NUMA_NODES[@]}"; do
        NUMA_CPUS[$n]="$(expand_cpulist "${NUMA_CPULIST[$n]}")"
    done

    # lscpu info
    if [[ "${TOOL_AVAILABLE[lscpu]}" == true ]]; then
        TOTAL_SOCKETS=$(lscpu | awk -F: '/^Socket\(s\)/ {gsub(/ /,"",$2); print $2}')
        TOTAL_CORES=$(lscpu | awk -F: '/^Core\(s\) per socket/ {gsub(/ /,"",$2); print $2}')
        TOTAL_THREADS=$(lscpu | awk -F: '/^CPU\(s\)/ {gsub(/ /,"",$2); print $2; exit}')
    fi

    # Print
    kv "NUMA Nodes" "${#NUMA_NODES[@]}"
    [[ $TOTAL_SOCKETS -gt 0 ]] && kv "Sockets" "$TOTAL_SOCKETS"
    [[ $TOTAL_CORES -gt 0 ]]   && kv "Cores/Socket" "$TOTAL_CORES"
    [[ $TOTAL_THREADS -gt 0 ]] && kv "Total Threads" "$TOTAL_THREADS"
    echo ""

    for n in "${NUMA_NODES[@]}"; do
        local mem="${NUMA_MEM_MB[$n]}"
        local mem_display
        if [[ "$mem" == "unknown" ]]; then
            mem_display="unknown"
        elif [[ "$mem" -ge 1024 ]]; then
            mem_display="$(( mem / 1024 )) GiB"
        else
            mem_display="${mem} MiB"
        fi
        printf "  ${_BOLD}Node %d${_RST}:  CPUs=[%s]  Memory=%s\n" "$n" "${NUMA_CPULIST[$n]}" "$mem_display"
    done

    # Distance matrix
    if [[ ${#NUMA_NODES[@]} -gt 1 ]]; then
        echo ""
        printf "  ${_BOLD}NUMA Distance Matrix:${_RST}\n"
        printf "  %8s" ""
        for dst in "${NUMA_NODES[@]}"; do
            printf " %6s" "Node$dst"
        done
        echo ""
        for src in "${NUMA_NODES[@]}"; do
            printf "  %8s" "Node$src"
            for dst in "${NUMA_NODES[@]}"; do
                local d="${NUMA_DIST["$src,$dst"]:-?}"
                if [[ "$src" == "$dst" ]]; then
                    printf " ${_G}%6s${_RST}" "$d"
                else
                    printf " ${_Y}%6s${_RST}" "$d"
                fi
            done
            echo ""
        done
    fi
}

# Expand a cpulist like "0-3,8-11" into space-separated "0 1 2 3 8 9 10 11"
expand_cpulist() {
    local input="$1"
    local result=""
    IFS=',' read -ra ranges <<< "$input"
    for range in "${ranges[@]}"; do
        if [[ "$range" == *-* ]]; then
            local start="${range%-*}"
            local end="${range#*-}"
            for ((i=start; i<=end; i++)); do
                result+="$i "
            done
        else
            result+="$range "
        fi
    done
    echo "$result" | xargs  # trim
}

# Check if a CPU belongs to a NUMA node
cpu_in_node() {
    local cpu="$1" node="$2"
    local cpus="${NUMA_CPUS[$node]:-}"
    for c in $cpus; do
        [[ "$c" == "$cpu" ]] && return 0
    done
    return 1
}

# Find which NUMA node a CPU belongs to
find_cpu_node() {
    local cpu="$1"
    for n in "${NUMA_NODES[@]}"; do
        if cpu_in_node "$cpu" "$n"; then
            echo "$n"
            return
        fi
    done
    echo "-1"
}

###############################################################################
# Section 3: PCIe Topology Collection
###############################################################################

declare -A PCIE_CLASS PCIE_VENDOR PCIE_DEVICE PCIE_NUMA PCIE_LINK_SPEED PCIE_LINK_WIDTH
declare -A PCIE_MAX_SPEED PCIE_MAX_WIDTH PCIE_DRIVER
PCIE_BDFS=()

collect_pcie_topology() {
    section_header "Section 3: PCIe Topology"

    if [[ "${TOOL_AVAILABLE[lspci]}" == true ]]; then
        info "PCIe tree from lspci -tv:"
        echo ""
        lspci -tv 2>/dev/null | head -60 | while IFS= read -r line; do
            printf "    %s\n" "$line"
        done
        echo ""
    fi

    local pci_dir="/sys/bus/pci/devices"
    if [[ ! -d "$pci_dir" ]]; then
        warn "No PCI sysfs found"
        return
    fi

    for dev_path in "$pci_dir"/0000:*; do
        [[ -d "$dev_path" ]] || continue
        local bdf
        bdf="$(basename "$dev_path")"
        PCIE_BDFS+=("$bdf")

        # Class
        PCIE_CLASS[$bdf]="$(cat "$dev_path/class" 2>/dev/null || echo "0x000000")"
        # NUMA node
        PCIE_NUMA[$bdf]="$(cat "$dev_path/numa_node" 2>/dev/null || echo "-1")"
        # Link info
        PCIE_LINK_SPEED[$bdf]="$(cat "$dev_path/current_link_speed" 2>/dev/null || echo "unknown")"
        PCIE_LINK_WIDTH[$bdf]="$(cat "$dev_path/current_link_width" 2>/dev/null || echo "unknown")"
        PCIE_MAX_SPEED[$bdf]="$(cat "$dev_path/max_link_speed" 2>/dev/null || echo "unknown")"
        PCIE_MAX_WIDTH[$bdf]="$(cat "$dev_path/max_link_width" 2>/dev/null || echo "unknown")"

        # Vendor/device names via lspci or sysfs
        if [[ "${TOOL_AVAILABLE[lspci]}" == true ]]; then
            PCIE_VENDOR[$bdf]="$(lspci -s "$bdf" -nn 2>/dev/null | sed 's/.*: //' | cut -d'[' -f1 | xargs || echo "unknown")"
        else
            local vid did
            vid="$(cat "$dev_path/vendor" 2>/dev/null || echo "?")"
            did="$(cat "$dev_path/device" 2>/dev/null || echo "?")"
            PCIE_VENDOR[$bdf]="$vid:$did"
        fi

        # Driver
        if [[ -L "$dev_path/driver" ]]; then
            PCIE_DRIVER[$bdf]="$(basename "$(readlink "$dev_path/driver")")"
        else
            PCIE_DRIVER[$bdf]="none"
        fi
    done

    # Print NVMe & NIC devices found
    local nvme_count=0 nic_count=0
    for bdf in "${PCIE_BDFS[@]}"; do
        local cls="${PCIE_CLASS[$bdf]}"
        # NVMe: class 0x010802
        if [[ "$cls" == "0x010802" ]]; then
            nvme_count=$((nvme_count + 1))
        fi
        # Network: class 0x02xxxx
        if [[ "$cls" == 0x02* ]]; then
            nic_count=$((nic_count + 1))
        fi
    done
    kv "Total PCI devices" "${#PCIE_BDFS[@]}"
    kv "NVMe controllers" "$nvme_count"
    kv "Network adapters" "$nic_count"
}

###############################################################################
# Section 4: NVMe Device Enumeration & IRQ Mapping Analysis (★ Core)
###############################################################################

# Per-NVMe data
declare -A NVME_BDF NVME_NUMA NVME_MODEL NVME_SERIAL NVME_FW
declare -A NVME_LINK_SPEED NVME_LINK_WIDTH
NVME_DEVICES=()

# Per-queue data: NVME_Q_IRQ[dev,qN], NVME_Q_AFFINITY[dev,qN],
#                 NVME_Q_EFF_AFFINITY[dev,qN], NVME_Q_STATUS[dev,qN]
declare -A NVME_Q_IRQ NVME_Q_AFFINITY NVME_Q_EFF_AFFINITY NVME_Q_STATUS NVME_Q_TARGET_CPU
NVME_QUEUES=()  # "dev,qN" entries

# Recommended mapping: NVME_REC[dev,qN] = target_cpu
declare -A NVME_REC

collect_nvme_irq() {
    section_header "Section 4: NVMe Device Enumeration & IRQ Analysis"

    local nvme_sysfs="/sys/class/nvme"
    if [[ ! -d "$nvme_sysfs" ]]; then
        warn "No NVMe devices found (/sys/class/nvme missing)"
        return
    fi

    for ndev in "$nvme_sysfs"/nvme[0-9]*; do
        [[ -d "$ndev" ]] || continue
        local devname
        devname="$(basename "$ndev")"
        NVME_DEVICES+=("$devname")

        # Resolve BDF from symlink
        local real_path
        real_path="$(readlink -f "$ndev")"
        local bdf=""
        # Path like /sys/devices/pci.../0000:XX:YY.Z/nvme/nvmeN
        if [[ "$real_path" =~ (0000:[0-9a-f]{2}:[0-9a-f]{2}\.[0-9a-f]) ]]; then
            bdf="${BASH_REMATCH[1]}"
        fi
        NVME_BDF[$devname]="$bdf"

        # NUMA node
        if [[ -n "$bdf" && -f "/sys/bus/pci/devices/$bdf/numa_node" ]]; then
            NVME_NUMA[$devname]="$(cat "/sys/bus/pci/devices/$bdf/numa_node")"
        else
            NVME_NUMA[$devname]="-1"
        fi
        # Fix -1 NUMA (common on single-socket)
        if [[ "${NVME_NUMA[$devname]}" == "-1" ]]; then
            NVME_NUMA[$devname]=0
        fi

        # Model
        if [[ -f "$ndev/model" ]]; then
            NVME_MODEL[$devname]="$(cat "$ndev/model" | xargs)"
        elif [[ -n "$bdf" && -f "/sys/bus/pci/devices/$bdf/device/model" ]]; then
            NVME_MODEL[$devname]="$(cat "/sys/bus/pci/devices/$bdf/device/model" | xargs)"
        else
            NVME_MODEL[$devname]="unknown"
        fi

        # Serial
        if [[ -f "$ndev/serial" ]]; then
            NVME_SERIAL[$devname]="$(cat "$ndev/serial" | xargs)"
        else
            NVME_SERIAL[$devname]="unknown"
        fi

        # Firmware
        if [[ -f "$ndev/firmware_rev" ]]; then
            NVME_FW[$devname]="$(cat "$ndev/firmware_rev" | xargs)"
        else
            NVME_FW[$devname]="unknown"
        fi

        # PCIe link
        if [[ -n "$bdf" ]]; then
            NVME_LINK_SPEED[$devname]="${PCIE_LINK_SPEED[$bdf]:-unknown}"
            NVME_LINK_WIDTH[$devname]="${PCIE_LINK_WIDTH[$bdf]:-unknown}"
        fi

        # Print device summary
        echo ""
        cprint "$_BOLD$_W" "  ┌─ $devname ─────────────────────────────────────────"
        kv "  BDF" "${NVME_BDF[$devname]}"
        kv "  NUMA Node" "${NVME_NUMA[$devname]}"
        kv "  Model" "${NVME_MODEL[$devname]}"
        kv "  Serial" "${NVME_SERIAL[$devname]}"
        kv "  Firmware" "${NVME_FW[$devname]}"
        kv "  PCIe Link" "${NVME_LINK_SPEED[$devname]} x${NVME_LINK_WIDTH[$devname]}"

        # Extract queues from /proc/interrupts
        local dev_numa="${NVME_NUMA[$devname]}"
        local local_cpus="${NUMA_CPUS[$dev_numa]:-}"
        local optimal=0 suboptimal=0

        echo ""
        printf "  ${_DIM}  %-8s %-6s %-20s %-20s %-10s${_RST}\n" "QUEUE" "IRQ" "CONFIGURED_CPU" "EFFECTIVE_CPU" "STATUS"

        # grep /proc/interrupts for this device's queues
        while IFS= read -r line; do
            # line format: " IRQ_NUM: ... nvmeXqY"
            local irq_num queue_name
            irq_num="$(echo "$line" | awk -F: '{gsub(/ /,"",$1); print $1}')"
            queue_name="$(echo "$line" | grep -oP "${devname}q\d+" || true)"

            [[ -z "$queue_name" ]] && continue
            local qid="${queue_name#${devname}}"  # e.g., "q1"

            NVME_QUEUES+=("$devname,$qid")
            NVME_Q_IRQ["$devname,$qid"]="$irq_num"

            # Read affinity
            local aff_file="/proc/irq/$irq_num/smp_affinity_list"
            local eff_file="/proc/irq/$irq_num/effective_affinity_list"
            local aff="?" eff="?"
            [[ -r "$aff_file" ]] && aff="$(cat "$aff_file" 2>/dev/null || echo "?")"
            [[ -r "$eff_file" ]] && eff="$(cat "$eff_file" 2>/dev/null || echo "?")"

            NVME_Q_AFFINITY["$devname,$qid"]="$aff"
            NVME_Q_EFF_AFFINITY["$devname,$qid"]="$eff"

            # Determine status: check if configured CPU(s) are in local NUMA
            local status="?"
            local first_cpu
            first_cpu="$(echo "$aff" | cut -d',' -f1 | cut -d'-' -f1)"
            if [[ "$first_cpu" =~ ^[0-9]+$ ]]; then
                local cpu_node
                cpu_node="$(find_cpu_node "$first_cpu")"
                if [[ "$cpu_node" == "$dev_numa" ]]; then
                    status="LOCAL"
                    optimal=$((optimal + 1))
                else
                    status="REMOTE(NUMA$cpu_node)"
                    suboptimal=$((suboptimal + 1))
                fi
            fi
            NVME_Q_STATUS["$devname,$qid"]="$status"

            # Print row
            local status_color
            if [[ "$status" == "LOCAL" ]]; then
                status_color="${_G}✓ Local${_RST}"
            elif [[ "$status" == *REMOTE* ]]; then
                status_color="${_R}✗ $status${_RST}"
            else
                status_color="${_Y}? Unknown${_RST}"
            fi
            printf "    %-8s %-6s %-20s %-20s %s\n" "$qid" "$irq_num" "$aff" "$eff" "$status_color"

        done < <(grep "${devname}q" /proc/interrupts 2>/dev/null || true)

        local total=$((optimal + suboptimal))
        echo ""
        if [[ $total -gt 0 ]]; then
            if [[ $suboptimal -eq 0 ]]; then
                info "$devname: All $total queues optimally mapped (NUMA ${dev_numa})"
            else
                err "$devname: $suboptimal/$total queues cross-NUMA! ($optimal local, $suboptimal remote)"
            fi
        else
            warn "$devname: No IRQ entries found in /proc/interrupts"
        fi
    done

    if [[ ${#NVME_DEVICES[@]} -eq 0 ]]; then
        warn "No NVMe devices detected"
    else
        echo ""
        kv "Total NVMe devices" "${#NVME_DEVICES[@]}"
        kv "Total NVMe queues" "${#NVME_QUEUES[@]}"
    fi
}

###############################################################################
# Section 5: NIC Device Enumeration & IRQ Mapping Analysis
###############################################################################

declare -A NIC_BDF NIC_NUMA NIC_DRIVER NIC_SPEED NIC_OPERSTATE
NIC_DEVICES=()
NIC_QUEUES=()
declare -A NIC_Q_IRQ NIC_Q_AFFINITY NIC_Q_EFF_AFFINITY NIC_Q_STATUS
declare -A NIC_REC

collect_nic_irq() {
    section_header "Section 5: NIC Enumeration & IRQ Analysis"

    local net_sysfs="/sys/class/net"
    if [[ ! -d "$net_sysfs" ]]; then
        warn "No network sysfs found"
        return
    fi

    for iface_dir in "$net_sysfs"/*/; do
        local iface
        iface="$(basename "$iface_dir")"

        # Skip loopback and virtual interfaces
        [[ "$iface" == "lo" ]] && continue
        [[ ! -d "$iface_dir/device" ]] && continue

        # Get BDF from uevent
        local bdf=""
        if [[ -f "$iface_dir/device/uevent" ]]; then
            bdf="$(grep '^PCI_SLOT_NAME=' "$iface_dir/device/uevent" 2>/dev/null | cut -d= -f2 || true)"
        fi
        [[ -z "$bdf" ]] && continue

        NIC_DEVICES+=("$iface")
        NIC_BDF[$iface]="$bdf"

        # NUMA node
        if [[ -f "/sys/bus/pci/devices/$bdf/numa_node" ]]; then
            NIC_NUMA[$iface]="$(cat "/sys/bus/pci/devices/$bdf/numa_node")"
        else
            NIC_NUMA[$iface]="-1"
        fi
        [[ "${NIC_NUMA[$iface]}" == "-1" ]] && NIC_NUMA[$iface]=0

        # Driver
        if [[ -L "$iface_dir/device/driver" ]]; then
            NIC_DRIVER[$iface]="$(basename "$(readlink "$iface_dir/device/driver")")"
        else
            NIC_DRIVER[$iface]="unknown"
        fi

        # Speed & state
        NIC_OPERSTATE[$iface]="$(cat "$iface_dir/operstate" 2>/dev/null || echo "unknown")"
        local raw_speed
        raw_speed="$(cat "$iface_dir/speed" 2>/dev/null || echo "-1")"
        if [[ "$raw_speed" =~ ^[0-9]+$ && "$raw_speed" -gt 0 ]]; then
            if [[ "$raw_speed" -ge 1000 ]]; then
                NIC_SPEED[$iface]="$(( raw_speed / 1000 )) Gbps"
            else
                NIC_SPEED[$iface]="${raw_speed} Mbps"
            fi
        else
            NIC_SPEED[$iface]="unknown"
        fi

        echo ""
        cprint "$_BOLD$_W" "  ┌─ $iface ─────────────────────────────────────────"
        kv "  BDF" "$bdf"
        kv "  NUMA Node" "${NIC_NUMA[$iface]}"
        kv "  Driver" "${NIC_DRIVER[$iface]}"
        kv "  Speed" "${NIC_SPEED[$iface]}"
        kv "  State" "${NIC_OPERSTATE[$iface]}"

        # Extract NIC IRQs from /proc/interrupts
        local dev_numa="${NIC_NUMA[$iface]}"
        local optimal=0 suboptimal=0 qcount=0

        echo ""
        printf "  ${_DIM}  %-12s %-6s %-20s %-20s %-10s${_RST}\n" "QUEUE" "IRQ" "CONFIGURED_CPU" "EFFECTIVE_CPU" "STATUS"

        # NIC IRQs may use patterns like: eth0-TxRx-0, iface-rx-0, mlx5_comp0, etc.
        while IFS= read -r line; do
            local irq_num irq_name
            irq_num="$(echo "$line" | awk -F: '{gsub(/ /,"",$1); print $1}')"
            # Extract the last field (IRQ name)
            irq_name="$(echo "$line" | awk '{print $NF}')"

            [[ -z "$irq_name" ]] && continue
            qcount=$((qcount + 1))
            local qid="q${qcount}"

            NIC_QUEUES+=("$iface,$qid")
            NIC_Q_IRQ["$iface,$qid"]="$irq_num"

            local aff_file="/proc/irq/$irq_num/smp_affinity_list"
            local eff_file="/proc/irq/$irq_num/effective_affinity_list"
            local aff="?" eff="?"
            [[ -r "$aff_file" ]] && aff="$(cat "$aff_file" 2>/dev/null || echo "?")"
            [[ -r "$eff_file" ]] && eff="$(cat "$eff_file" 2>/dev/null || echo "?")"

            NIC_Q_AFFINITY["$iface,$qid"]="$aff"
            NIC_Q_EFF_AFFINITY["$iface,$qid"]="$eff"

            local status="?"
            local first_cpu
            first_cpu="$(echo "$aff" | cut -d',' -f1 | cut -d'-' -f1)"
            if [[ "$first_cpu" =~ ^[0-9]+$ ]]; then
                local cpu_node
                cpu_node="$(find_cpu_node "$first_cpu")"
                if [[ "$cpu_node" == "$dev_numa" ]]; then
                    status="LOCAL"
                    optimal=$((optimal + 1))
                else
                    status="REMOTE(NUMA$cpu_node)"
                    suboptimal=$((suboptimal + 1))
                fi
            fi
            NIC_Q_STATUS["$iface,$qid"]="$status"

            local status_color
            if [[ "$status" == "LOCAL" ]]; then
                status_color="${_G}✓ Local${_RST}"
            elif [[ "$status" == *REMOTE* ]]; then
                status_color="${_R}✗ $status${_RST}"
            else
                status_color="${_Y}? Unknown${_RST}"
            fi
            printf "    %-12s %-6s %-20s %-20s %s\n" "$irq_name" "$irq_num" "$aff" "$eff" "$status_color"

        done < <(grep -E "${iface}[-_]|${NIC_DRIVER[$iface]}" /proc/interrupts 2>/dev/null | grep -v "^$" || true)

        local total=$((optimal + suboptimal))
        echo ""
        if [[ $total -gt 0 ]]; then
            if [[ $suboptimal -eq 0 ]]; then
                info "$iface: All $total queues optimally mapped (NUMA ${dev_numa})"
            else
                err "$iface: $suboptimal/$total queues cross-NUMA! ($optimal local, $suboptimal remote)"
            fi
        else
            warn "$iface: No IRQ entries found in /proc/interrupts"
        fi
    done

    if [[ ${#NIC_DEVICES[@]} -eq 0 ]]; then
        warn "No PCI-backed network interfaces detected"
    else
        echo ""
        kv "Total NIC interfaces" "${#NIC_DEVICES[@]}"
        kv "Total NIC queues" "${#NIC_QUEUES[@]}"
    fi
}

###############################################################################
# Section 6: Optimal IRQ Affinity Calculation & Recommendation
###############################################################################

APPLY_COMMANDS=()

calculate_optimal_affinity() {
    section_header "Section 6: Optimal IRQ Affinity Calculation"

    # ── irqbalance check ─────────────────────────────────────────────────────
    local irqbalance_running=false
    if [[ "${TOOL_AVAILABLE[systemctl]}" == true ]]; then
        if systemctl is-active irqbalance &>/dev/null; then
            irqbalance_running=true
            warn "irqbalance is ACTIVE — it will override manual IRQ affinity settings"
            echo "    ${_Y}Recommendation: Stop irqbalance before applying:${_RST}"
            echo "      sudo systemctl stop irqbalance"
            echo "      sudo systemctl disable irqbalance"
            echo ""
        else
            info "irqbalance is not running"
        fi
    elif pgrep -x irqbalance &>/dev/null 2>&1; then
        irqbalance_running=true
        warn "irqbalance process detected — it will override manual affinity"
        echo "    ${_Y}Kill it: sudo killall irqbalance${_RST}"
        echo ""
    fi

    # ── NVMe IRQ optimization ────────────────────────────────────────────────
    if [[ ${#NVME_DEVICES[@]} -gt 0 ]]; then
        cprint "$_BOLD" "  NVMe IRQ Optimization Plan:"
        echo ""

        for devname in "${NVME_DEVICES[@]}"; do
            local dev_numa="${NVME_NUMA[$devname]}"
            local local_cpus_str="${NUMA_CPUS[$dev_numa]:-}"
            local -a local_cpus_arr
            read -ra local_cpus_arr <<< "$local_cpus_str"
            local num_local=${#local_cpus_arr[@]}

            cprint "$_W" "    $devname (NUMA $dev_numa, $num_local local cores available):"

            # Collect queues for this device, sorted
            local -a dev_queues=()
            for qentry in "${NVME_QUEUES[@]}"; do
                if [[ "$qentry" == "$devname,"* ]]; then
                    dev_queues+=("${qentry#$devname,}")
                fi
            done

            # Sort queues: q0 first, then q1, q2, ...
            IFS=$'\n' dev_queues=($(sort -t'q' -k2 -n <<< "${dev_queues[*]}")); unset IFS

            local num_io_queues=$(( ${#dev_queues[@]} - 1 ))  # exclude admin queue q0 if present
            local has_admin=false
            for q in "${dev_queues[@]}"; do
                [[ "$q" == "q0" ]] && has_admin=true
            done
            if [[ "$has_admin" == false ]]; then
                num_io_queues=${#dev_queues[@]}
            fi

            if [[ $num_io_queues -gt $num_local && $num_local -gt 0 ]]; then
                warn "$devname: $num_io_queues I/O queues > $num_local local cores → round-robin"
            fi

            local core_idx=0
            for qid in "${dev_queues[@]}"; do
                local irq="${NVME_Q_IRQ["$devname,$qid"]:-}"
                [[ -z "$irq" ]] && continue

                local target_cpu
                if [[ "$qid" == "q0" ]]; then
                    # Admin queue → first core of the NUMA node
                    target_cpu="${local_cpus_arr[0]}"
                else
                    if [[ $num_local -gt 0 ]]; then
                        target_cpu="${local_cpus_arr[$(( core_idx % num_local ))]}"
                        core_idx=$((core_idx + 1))
                    else
                        target_cpu="0"
                        warn "No local CPUs for NUMA $dev_numa; defaulting to CPU 0"
                    fi
                fi

                NVME_REC["$devname,$qid"]="$target_cpu"
                NVME_Q_TARGET_CPU["$devname,$qid"]="$target_cpu"

                local current="${NVME_Q_AFFINITY["$devname,$qid"]:-?}"
                local change_marker=""
                if [[ "$current" != "$target_cpu" ]]; then
                    change_marker="${_Y} ← change${_RST}"
                    APPLY_COMMANDS+=("echo $target_cpu > /proc/irq/$irq/smp_affinity_list    # ${devname}${qid} → Core $target_cpu (NUMA $dev_numa)")
                else
                    change_marker="${_G} (already optimal)${_RST}"
                fi

                printf "      %-6s IRQ %-5s → Core %-4s %s\n" "$qid" "$irq" "$target_cpu" "$change_marker"
            done

            # rq_affinity recommendation
            local rq_glob
            rq_glob=(/sys/block/${devname}n*/queue/rq_affinity)
            for ns in "${rq_glob[@]}"; do
                [[ -e "$ns" ]] || continue
                if [[ -f "$ns" ]]; then
                    local current_rq
                    current_rq="$(cat "$ns" 2>/dev/null || echo "?")"
                    local ns_name
                    ns_name="$(basename "$(dirname "$(dirname "$ns")")")"
                    if [[ "$current_rq" != "2" ]]; then
                        warn "$ns_name: rq_affinity=$current_rq (recommend 2 for strict completion on submission core)"
                        APPLY_COMMANDS+=("echo 2 > $ns    # ${ns_name} rq_affinity → 2")
                    else
                        info "$ns_name: rq_affinity=2 (optimal)"
                    fi
                fi
            done
            echo ""
        done
    fi

    # ── NIC IRQ optimization ─────────────────────────────────────────────────
    if [[ ${#NIC_DEVICES[@]} -gt 0 ]]; then
        cprint "$_BOLD" "  NIC IRQ Optimization Plan:"
        echo ""

        for iface in "${NIC_DEVICES[@]}"; do
            local dev_numa="${NIC_NUMA[$iface]}"
            local local_cpus_str="${NUMA_CPUS[$dev_numa]:-}"
            local -a local_cpus_arr
            read -ra local_cpus_arr <<< "$local_cpus_str"
            local num_local=${#local_cpus_arr[@]}

            cprint "$_W" "    $iface (NUMA $dev_numa, $num_local local cores available):"

            local -a iface_queues=()
            for qentry in "${NIC_QUEUES[@]}"; do
                if [[ "$qentry" == "$iface,"* ]]; then
                    iface_queues+=("${qentry#$iface,}")
                fi
            done

            if [[ ${#iface_queues[@]} -gt $num_local && $num_local -gt 0 ]]; then
                warn "$iface: ${#iface_queues[@]} queues > $num_local local cores → round-robin"
            fi

            local core_idx=0
            for qid in "${iface_queues[@]}"; do
                local irq="${NIC_Q_IRQ["$iface,$qid"]:-}"
                [[ -z "$irq" ]] && continue

                local target_cpu
                if [[ $num_local -gt 0 ]]; then
                    target_cpu="${local_cpus_arr[$(( core_idx % num_local ))]}"
                    core_idx=$((core_idx + 1))
                else
                    target_cpu="0"
                fi

                NIC_REC["$iface,$qid"]="$target_cpu"

                local current="${NIC_Q_AFFINITY["$iface,$qid"]:-?}"
                local change_marker=""
                if [[ "$current" != "$target_cpu" ]]; then
                    change_marker="${_Y} ← change${_RST}"
                    APPLY_COMMANDS+=("echo $target_cpu > /proc/irq/$irq/smp_affinity_list    # ${iface}:${qid} → Core $target_cpu (NUMA $dev_numa)")
                else
                    change_marker="${_G} (already optimal)${_RST}"
                fi

                printf "      %-6s IRQ %-5s → Core %-4s %s\n" "$qid" "$irq" "$target_cpu" "$change_marker"
            done
            echo ""
        done
    fi

    # ── Generate apply script ────────────────────────────────────────────────
    if [[ "$REPORT_ONLY" == false ]]; then
        if [[ ${#APPLY_COMMANDS[@]} -gt 0 ]]; then
            {
                echo "#!/usr/bin/env bash"
                echo "#"
                echo "# apply-irq-affinity.sh — Generated by nvme-numa-optimizer.sh"
                echo "# Date: $(date '+%Y-%m-%d %H:%M:%S')"
                echo "# Host: $(hostname)"
                echo "#"
                echo "# Review these commands, then run: sudo bash $APPLY_FILE"
                echo "#"
                echo "set -euo pipefail"
                echo ""
                echo "# Verify root"
                echo 'if [[ $EUID -ne 0 ]]; then'
                echo '    echo "Error: This script requires root privileges." >&2'
                echo '    exit 1'
                echo 'fi'
                echo ""
                echo "# Stop irqbalance if running"
                echo 'if systemctl is-active irqbalance &>/dev/null 2>&1; then'
                echo '    echo "Stopping irqbalance..."'
                echo '    systemctl stop irqbalance'
                echo 'elif pgrep -x irqbalance &>/dev/null 2>&1; then'
                echo '    echo "Killing irqbalance..."'
                echo '    killall irqbalance'
                echo 'fi'
                echo ""
                echo "echo 'Applying IRQ affinity settings...'"
                echo ""
                for cmd in "${APPLY_COMMANDS[@]}"; do
                    echo "$cmd"
                done
                echo ""
                echo "echo 'Done. Re-run nvme-numa-optimizer.sh to verify.'"
            } > "$APPLY_FILE"
            chmod +x "$APPLY_FILE"
            info "Apply script written: $APPLY_FILE"
            kv "Commands to apply" "${#APPLY_COMMANDS[@]}"
        else
            info "No changes needed — all affinities are already optimal"
        fi
    fi

    # ── Apply now if requested ───────────────────────────────────────────────
    if [[ "$APPLY_NOW" == true && ${#APPLY_COMMANDS[@]} -gt 0 ]]; then
        echo ""
        cprint "$_BOLD$_Y" "  Applying optimizations now..."

        # Stop irqbalance first
        if [[ "$irqbalance_running" == true ]]; then
            if [[ "${TOOL_AVAILABLE[systemctl]}" == true ]]; then
                systemctl stop irqbalance 2>/dev/null && info "Stopped irqbalance" || true
            else
                killall irqbalance 2>/dev/null && info "Killed irqbalance" || true
            fi
        fi

        local applied=0 failed=0
        for cmd in "${APPLY_COMMANDS[@]}"; do
            # Extract just the command part (before the comment)
            local exec_cmd
            exec_cmd="$(echo "$cmd" | cut -d'#' -f1 | xargs)"
            if eval "$exec_cmd" 2>/dev/null; then
                applied=$((applied + 1))
            else
                failed=$((failed + 1))
                err "Failed: $exec_cmd"
            fi
        done
        echo ""
        info "Applied: $applied, Failed: $failed"
    fi
}

###############################################################################
# Section 7: Summary Tables
###############################################################################

print_summary() {
    section_header "Section 7: Summary"

    # ── Current State ────────────────────────────────────────────────────────
    cprint "$_BOLD" "  Current IRQ Affinity State:"
    echo ""
    printf "  ${_BOLD}%-10s %-18s %-6s %-8s %-6s %-14s %-20s${_RST}\n" \
        "DEVICE" "BDF" "NUMA" "QUEUE" "IRQ" "CURRENT_CPU" "STATUS"
    printf "  %s\n" "$(printf '─%.0s' {1..85})"

    for qentry in "${NVME_QUEUES[@]}"; do
        local devname="${qentry%%,*}"
        local qid="${qentry#*,}"
        local bdf="${NVME_BDF[$devname]:-?}"
        local numa="${NVME_NUMA[$devname]:-?}"
        local irq="${NVME_Q_IRQ[$qentry]:-?}"
        local aff="${NVME_Q_AFFINITY[$qentry]:-?}"
        local status="${NVME_Q_STATUS[$qentry]:-?}"

        local status_display
        if [[ "$status" == "LOCAL" ]]; then
            status_display="${_G}✓ Local${_RST}"
        elif [[ "$status" == *REMOTE* ]]; then
            status_display="${_R}✗ $status${_RST}"
        else
            status_display="${_Y}? Unknown${_RST}"
        fi
        printf "  %-10s %-18s %-6s %-8s %-6s %-14s %s\n" \
            "$devname" "$bdf" "$numa" "$qid" "$irq" "$aff" "$status_display"
    done

    for qentry in "${NIC_QUEUES[@]}"; do
        local iface="${qentry%%,*}"
        local qid="${qentry#*,}"
        local bdf="${NIC_BDF[$iface]:-?}"
        local numa="${NIC_NUMA[$iface]:-?}"
        local irq="${NIC_Q_IRQ[$qentry]:-?}"
        local aff="${NIC_Q_AFFINITY[$qentry]:-?}"
        local status="${NIC_Q_STATUS[$qentry]:-?}"

        local status_display
        if [[ "$status" == "LOCAL" ]]; then
            status_display="${_G}✓ Local${_RST}"
        elif [[ "$status" == *REMOTE* ]]; then
            status_display="${_R}✗ $status${_RST}"
        else
            status_display="${_Y}? Unknown${_RST}"
        fi
        printf "  %-10s %-18s %-6s %-8s %-6s %-14s %s\n" \
            "$iface" "$bdf" "$numa" "$qid" "$irq" "$aff" "$status_display"
    done

    # ── Optimized State (projection) ─────────────────────────────────────────
    echo ""
    cprint "$_BOLD" "  Projected Optimal State:"
    echo ""
    printf "  ${_BOLD}%-10s %-18s %-6s %-8s %-6s %-14s %-20s${_RST}\n" \
        "DEVICE" "BDF" "NUMA" "QUEUE" "IRQ" "TARGET_CPU" "STATUS"
    printf "  %s\n" "$(printf '─%.0s' {1..85})"

    for qentry in "${NVME_QUEUES[@]}"; do
        local devname="${qentry%%,*}"
        local qid="${qentry#*,}"
        local bdf="${NVME_BDF[$devname]:-?}"
        local numa="${NVME_NUMA[$devname]:-?}"
        local irq="${NVME_Q_IRQ[$qentry]:-?}"
        local target="${NVME_REC[$qentry]:-${NVME_Q_AFFINITY[$qentry]:-?}}"

        printf "  %-10s %-18s %-6s %-8s %-6s %-14s ${_G}✓ Local${_RST}\n" \
            "$devname" "$bdf" "$numa" "$qid" "$irq" "$target"
    done

    for qentry in "${NIC_QUEUES[@]}"; do
        local iface="${qentry%%,*}"
        local qid="${qentry#*,}"
        local bdf="${NIC_BDF[$iface]:-?}"
        local numa="${NIC_NUMA[$iface]:-?}"
        local irq="${NIC_Q_IRQ[$qentry]:-?}"
        local target="${NIC_REC[$qentry]:-${NIC_Q_AFFINITY[$qentry]:-?}}"

        printf "  %-10s %-18s %-6s %-8s %-6s %-14s ${_G}✓ Local${_RST}\n" \
            "$iface" "$bdf" "$numa" "$qid" "$irq" "$target"
    done

    # ── Statistics ───────────────────────────────────────────────────────────
    local total_queues=$(( ${#NVME_QUEUES[@]} + ${#NIC_QUEUES[@]} ))
    local local_count=0 remote_count=0
    for qentry in "${NVME_QUEUES[@]}"; do
        [[ "${NVME_Q_STATUS[$qentry]:-}" == "LOCAL" ]] && local_count=$((local_count + 1)) || remote_count=$((remote_count + 1))
    done
    for qentry in "${NIC_QUEUES[@]}"; do
        [[ "${NIC_Q_STATUS[$qentry]:-}" == "LOCAL" ]] && local_count=$((local_count + 1)) || remote_count=$((remote_count + 1))
    done

    echo ""
    printf "  %s\n" "$(printf '─%.0s' {1..50})"
    kv "Total queues analyzed" "$total_queues"
    kv "Currently optimal" "${_G}$local_count${_RST}"
    kv "Currently suboptimal" "${_R}$remote_count${_RST}"
    kv "Changes needed" "${#APPLY_COMMANDS[@]}"

    if [[ ${#APPLY_COMMANDS[@]} -gt 0 && "$REPORT_ONLY" == false ]]; then
        echo ""
        cprint "$_Y" "  To apply optimizations:"
        echo "    sudo bash $APPLY_FILE"
    fi
}

###############################################################################
# Section 8: Mermaid Diagram Generation
###############################################################################

generate_mermaid_report() {
    section_header "Section 8: Mermaid Topology Report"

    {
        echo "# NVMe NUMA Topology Report"
        echo ""
        echo "**Generated:** $(date '+%Y-%m-%d %H:%M:%S')  "
        echo "**Hostname:** $(hostname)  "
        echo "**Kernel:** $(uname -r)  "
        echo ""

        # ── Diagram 1: NUMA-PCIe Topology Overview ───────────────────────────
        echo "## Diagram 1: NUMA-PCIe Topology Overview"
        echo ""
        echo '```mermaid'
        echo "flowchart TB"

        for n in "${NUMA_NODES[@]}"; do
            local mem="${NUMA_MEM_MB[$n]:-0}"
            local mem_display
            if [[ "$mem" == "unknown" ]]; then
                mem_display="? GiB"
            elif [[ "$mem" -ge 1024 ]]; then
                mem_display="$(( mem / 1024 )) GiB"
            else
                mem_display="${mem} MiB"
            fi

            local cpulist="${NUMA_CPULIST[$n]:-?}"
            echo ""
            echo "    subgraph NUMA${n}[\"NUMA Node $n ($mem_display)\"]"
            echo "        subgraph S${n}[\"CPUs: $cpulist\"]"

            # Chunk CPUs into groups of 4 for display
            local cpus_str="${NUMA_CPUS[$n]:-}"
            local -a cpu_arr
            read -ra cpu_arr <<< "$cpus_str"
            local group_idx=0
            local i=0
            while [[ $i -lt ${#cpu_arr[@]} ]]; do
                local chunk=""
                local j=0
                while [[ $j -lt 4 && $((i + j)) -lt ${#cpu_arr[@]} ]]; do
                    [[ -n "$chunk" ]] && chunk+=","
                    chunk+="${cpu_arr[$((i + j))]}"
                    j=$((j + 1))
                done
                echo "            CG${n}_${group_idx}[\"Core $chunk\"]"
                group_idx=$((group_idx + 1))
                i=$((i + j))
            done
            echo "        end"

            # NVMe devices on this NUMA node
            local has_pci_devices=false
            for devname in "${NVME_DEVICES[@]}"; do
                if [[ "${NVME_NUMA[$devname]}" == "$n" ]]; then
                    has_pci_devices=true
                    break
                fi
            done
            for iface in "${NIC_DEVICES[@]}"; do
                if [[ "${NIC_NUMA[$iface]}" == "$n" ]]; then
                    has_pci_devices=true
                    break
                fi
            done

            if [[ "$has_pci_devices" == true ]]; then
                echo "        subgraph PCI${n}[\"PCIe Devices\"]"
                for devname in "${NVME_DEVICES[@]}"; do
                    if [[ "${NVME_NUMA[$devname]}" == "$n" ]]; then
                        local model="${NVME_MODEL[$devname]:-unknown}"
                        # Sanitize model name for Mermaid (remove quotes)
                        model="${model//\"/}"
                        echo "            ${devname}[\"${devname} - ${model}\"]"
                    fi
                done
                for iface in "${NIC_DEVICES[@]}"; do
                    if [[ "${NIC_NUMA[$iface]}" == "$n" ]]; then
                        local driver="${NIC_DRIVER[$iface]:-unknown}"
                        local speed="${NIC_SPEED[$iface]:-?}"
                        echo "            ${iface}[\"${iface} - ${driver} (${speed})\"]"
                    fi
                done
                echo "        end"
            fi

            echo "    end"
        done

        # Inter-NUMA connections
        echo ""
        local num_nodes=${#NUMA_NODES[@]}
        for ((i=0; i<num_nodes; i++)); do
            for ((j=i+1; j<num_nodes; j++)); do
                local src="${NUMA_NODES[$i]}"
                local dst="${NUMA_NODES[$j]}"
                local dist="${NUMA_DIST["$src,$dst"]:-?}"
                echo "    NUMA${src} <-->|\"Distance: ${dist}\"| NUMA${dst}"
            done
        done
        echo '```'
        echo ""

        # ── Diagram 2: NVMe IRQ-to-Core Mapping (Before/After) ──────────────
        echo "## Diagram 2: NVMe IRQ-to-Core Mapping"
        echo ""

        for devname in "${NVME_DEVICES[@]}"; do
            local dev_numa="${NVME_NUMA[$devname]}"

            # ── Before optimization ──
            echo "### ${devname} — Current State"
            echo ""
            echo '```mermaid'
            echo "flowchart LR"
            echo "    classDef optimal fill:#90EE90,stroke:#333,color:#000"
            echo "    classDef suboptimal fill:#FFB6C6,stroke:#333,color:#000"
            echo "    classDef device fill:#87CEEB,stroke:#333,color:#000"
            echo ""
            echo "    DEV_${devname}[\"${devname}<br/>NUMA ${dev_numa}<br/>${NVME_MODEL[$devname]:-}\"]:::device"
            echo ""

            for qentry in "${NVME_QUEUES[@]}"; do
                if [[ "$qentry" == "$devname,"* ]]; then
                    local qid="${qentry#$devname,}"
                    local irq="${NVME_Q_IRQ[$qentry]:-?}"
                    local aff="${NVME_Q_AFFINITY[$qentry]:-?}"
                    local status="${NVME_Q_STATUS[$qentry]:-?}"
                    local first_cpu
                    first_cpu="$(echo "$aff" | cut -d',' -f1 | cut -d'-' -f1)"

                    local class_name="optimal"
                    [[ "$status" == *REMOTE* ]] && class_name="suboptimal"
                    [[ "$status" == "?" ]] && class_name="suboptimal"

                    local cpu_node
                    cpu_node="$(find_cpu_node "$first_cpu" 2>/dev/null || echo "?")"

                    echo "    ${devname}_${qid}_cur[\"${qid}<br/>IRQ ${irq}\"]:::device --> CPU_${devname}_${qid}_cur[\"Core ${first_cpu}<br/>NUMA ${cpu_node}\"]:::${class_name}"
                fi
            done
            echo '```'
            echo ""

            # ── After optimization ──
            echo "### ${devname} — Optimized State"
            echo ""
            echo '```mermaid'
            echo "flowchart LR"
            echo "    classDef optimal fill:#90EE90,stroke:#333,color:#000"
            echo "    classDef device fill:#87CEEB,stroke:#333,color:#000"
            echo ""
            echo "    DEV_${devname}_opt[\"${devname}<br/>NUMA ${dev_numa}<br/>${NVME_MODEL[$devname]:-}\"]:::device"
            echo ""

            for qentry in "${NVME_QUEUES[@]}"; do
                if [[ "$qentry" == "$devname,"* ]]; then
                    local qid="${qentry#$devname,}"
                    local irq="${NVME_Q_IRQ[$qentry]:-?}"
                    local target="${NVME_REC[$qentry]:-${NVME_Q_AFFINITY[$qentry]:-?}}"

                    echo "    ${devname}_${qid}_opt[\"${qid}<br/>IRQ ${irq}\"]:::device --> CPU_${devname}_${qid}_opt[\"Core ${target}<br/>NUMA ${dev_numa}\"]:::optimal"
                fi
            done
            echo '```'
            echo ""
        done

        # ── Diagram 3: Resource Allocation Summary ───────────────────────────
        echo "## Diagram 3: Resource Allocation Summary"
        echo ""
        echo '```mermaid'
        echo "block-beta"
        echo "    columns ${#NUMA_NODES[@]}"
        echo ""

        for n in "${NUMA_NODES[@]}"; do
            local cpulist="${NUMA_CPULIST[$n]:-?}"
            echo "    block:BLOCK_NUMA${n}[\"NUMA Node $n\"]"
            echo "        N${n}_CPUS[\"CPUs: ${cpulist}\"]"

            # NVMe assignments on this node
            for devname in "${NVME_DEVICES[@]}"; do
                if [[ "${NVME_NUMA[$devname]}" == "$n" ]]; then
                    local assignments=""
                    for qentry in "${NVME_QUEUES[@]}"; do
                        if [[ "$qentry" == "$devname,"* ]]; then
                            local qid="${qentry#$devname,}"
                            local target="${NVME_REC[$qentry]:-?}"
                            [[ -n "$assignments" ]] && assignments+="<br/>"
                            assignments+="${qid}→Core${target}"
                        fi
                    done
                    if [[ -n "$assignments" ]]; then
                        echo "        N${n}_${devname}[\"${devname}<br/>${assignments}\"]"
                    else
                        echo "        N${n}_${devname}[\"${devname}\"]"
                    fi
                fi
            done

            # NIC assignments on this node
            for iface in "${NIC_DEVICES[@]}"; do
                if [[ "${NIC_NUMA[$iface]}" == "$n" ]]; then
                    local assignments=""
                    local count=0
                    for qentry in "${NIC_QUEUES[@]}"; do
                        if [[ "$qentry" == "$iface,"* ]]; then
                            local qid="${qentry#$iface,}"
                            local target="${NIC_REC[$qentry]:-?}"
                            count=$((count + 1))
                            [[ $count -le 4 ]] && {
                                [[ -n "$assignments" ]] && assignments+="<br/>"
                                assignments+="${qid}→Core${target}"
                            }
                        fi
                    done
                    [[ $count -gt 4 ]] && assignments+="<br/>... +$((count - 4)) more"
                    if [[ -n "$assignments" ]]; then
                        echo "        N${n}_${iface}[\"${iface}<br/>${assignments}\"]"
                    else
                        echo "        N${n}_${iface}[\"${iface}\"]"
                    fi
                fi
            done

            echo "    end"
        done

        echo '```'
        echo ""

        # ── Summary table (plain text for report) ────────────────────────────
        echo "## Summary"
        echo ""
        echo "### Current State"
        echo ""
        echo "| Device | BDF | NUMA | Queue | IRQ | Current CPU | Status |"
        echo "|--------|-----|------|-------|-----|-------------|--------|"
        for qentry in "${NVME_QUEUES[@]}"; do
            local devname="${qentry%%,*}"
            local qid="${qentry#*,}"
            local status="${NVME_Q_STATUS[$qentry]:-?}"
            local status_md
            if [[ "$status" == "LOCAL" ]]; then
                status_md="✓ Local"
            elif [[ "$status" == *REMOTE* ]]; then
                status_md="✗ $status"
            else
                status_md="? Unknown"
            fi
            echo "| $devname | ${NVME_BDF[$devname]:-?} | ${NVME_NUMA[$devname]:-?} | $qid | ${NVME_Q_IRQ[$qentry]:-?} | ${NVME_Q_AFFINITY[$qentry]:-?} | $status_md |"
        done
        for qentry in "${NIC_QUEUES[@]}"; do
            local iface="${qentry%%,*}"
            local qid="${qentry#*,}"
            local status="${NIC_Q_STATUS[$qentry]:-?}"
            local status_md
            if [[ "$status" == "LOCAL" ]]; then
                status_md="✓ Local"
            elif [[ "$status" == *REMOTE* ]]; then
                status_md="✗ $status"
            else
                status_md="? Unknown"
            fi
            echo "| $iface | ${NIC_BDF[$iface]:-?} | ${NIC_NUMA[$iface]:-?} | $qid | ${NIC_Q_IRQ[$qentry]:-?} | ${NIC_Q_AFFINITY[$qentry]:-?} | $status_md |"
        done
        echo ""

        echo "### Optimized State (Projected)"
        echo ""
        echo "| Device | BDF | NUMA | Queue | IRQ | Target CPU | Status |"
        echo "|--------|-----|------|-------|-----|------------|--------|"
        for qentry in "${NVME_QUEUES[@]}"; do
            local devname="${qentry%%,*}"
            local qid="${qentry#*,}"
            local target="${NVME_REC[$qentry]:-${NVME_Q_AFFINITY[$qentry]:-?}}"
            echo "| $devname | ${NVME_BDF[$devname]:-?} | ${NVME_NUMA[$devname]:-?} | $qid | ${NVME_Q_IRQ[$qentry]:-?} | $target | ✓ Local |"
        done
        for qentry in "${NIC_QUEUES[@]}"; do
            local iface="${qentry%%,*}"
            local qid="${qentry#*,}"
            local target="${NIC_REC[$qentry]:-${NIC_Q_AFFINITY[$qentry]:-?}}"
            echo "| $iface | ${NIC_BDF[$iface]:-?} | ${NIC_NUMA[$iface]:-?} | $qid | ${NIC_Q_IRQ[$qentry]:-?} | $target | ✓ Local |"
        done
        echo ""

        # ── Apply commands reference ─────────────────────────────────────────
        if [[ ${#APPLY_COMMANDS[@]} -gt 0 ]]; then
            echo "## Optimization Commands"
            echo ""
            echo '```bash'
            for cmd in "${APPLY_COMMANDS[@]}"; do
                echo "$cmd"
            done
            echo '```'
            echo ""
        fi

        echo "---"
        echo "*Generated by nvme-numa-optimizer.sh v${VERSION}*"

    } > "$REPORT_FILE"

    info "Topology report written: $REPORT_FILE"
    kv "Report size" "$(wc -c < "$REPORT_FILE") bytes"
}

###############################################################################
# Main Execution
###############################################################################

main() {
    if should_run "numa";    then collect_numa_topology; fi
    if should_run "pcie";    then collect_pcie_topology; fi
    if should_run "nvme";    then collect_nvme_irq; fi
    if should_run "nic";     then collect_nic_irq; fi
    if should_run "irq";     then calculate_optimal_affinity; fi
    if should_run "summary"; then print_summary; fi
    if should_run "mermaid"; then generate_mermaid_report; fi

    echo ""
    cprint "$_BOLD$_G" "  Done. $(date '+%H:%M:%S')"
    echo ""
}

main

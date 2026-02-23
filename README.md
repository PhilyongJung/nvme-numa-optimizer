# nvme-numa-optimizer

NVMe NUMA-Aware IRQ Affinity Optimizer for Linux servers.

Diagnoses NVMe/NIC queue-pair IRQ-to-CPU affinity on multi-NUMA systems, recommends optimal NUMA-local mappings, and generates a Mermaid topology report.

## Problem

On multi-socket servers with many NVMe SSDs, the kernel or `irqbalance` may assign NVMe I/O queue IRQs to CPU cores on a **remote NUMA node**. This causes cross-NUMA memory access penalties, degrading I/O throughput and latency by 10-30%.

## What This Tool Does

1. **Collects** NUMA topology, PCIe layout, and NVMe/NIC device information
2. **Analyzes** each NVMe queue IRQ's CPU affinity vs. the device's NUMA node
3. **Flags** cross-NUMA (suboptimal) mappings with `✗ Remote` markers
4. **Recommends** optimal 1:1 queue-to-core assignments within the local NUMA node
5. **Generates** an apply script and a Mermaid topology report

## Quick Start

```bash
# One-liner install & run
curl -fsSL https://raw.githubusercontent.com/PhilyongJung/nvme-numa-optimizer/main/nvme-numa-optimizer.sh -o /tmp/nvme-numa-optimizer.sh
chmod +x /tmp/nvme-numa-optimizer.sh
sudo /tmp/nvme-numa-optimizer.sh
```

Or clone the repository:

```bash
git clone https://github.com/PhilyongJung/nvme-numa-optimizer.git
cd nvme-numa-optimizer
sudo ./nvme-numa-optimizer.sh
```

## Usage

```
./nvme-numa-optimizer.sh [OPTIONS]

Options:
  --no-color          Disable ANSI color output
  --report-only       Analysis only; do not generate apply script
  --apply             Apply optimizations immediately (requires root)
  --output-dir DIR    Output directory for reports (default: .)
  --section NAME      Run specific section only:
                        numa, pcie, nvme, nic, irq, summary, mermaid
  --help, -h          Show help
```

### Examples

```bash
# Diagnostic only (no root needed)
./nvme-numa-optimizer.sh --report-only

# Full analysis with report
sudo ./nvme-numa-optimizer.sh

# Apply optimizations immediately
sudo ./nvme-numa-optimizer.sh --apply

# Output to specific directory
sudo ./nvme-numa-optimizer.sh --output-dir /var/log/numa-report

# Analyze only NUMA topology
./nvme-numa-optimizer.sh --section numa
```

## Output

### Terminal

Colored summary table showing each NVMe/NIC queue's IRQ affinity status:

```
DEVICE    BDF              NUMA  QUEUE  IRQ   CURRENT_CPU  STATUS
nvme0     0000:04:00.0     0     q1     35    4            ✓ Local
nvme0     0000:04:00.0     0     q2     36    18           ✗ Remote(NUMA1)
nvme1     0000:85:00.0     1     q1     52    20           ✓ Local
```

### Generated Files

| File | Description |
|------|-------------|
| `topology-report.md` | Mermaid diagrams + full topology report |
| `apply-irq-affinity.sh` | Ready-to-run optimization commands |

### Mermaid Diagrams

The report includes three diagrams:

1. **NUMA-PCIe Topology Overview** — Node layout with CPU cores and attached devices
2. **NVMe IRQ-to-Core Mapping** — Before/after visualization per device (green=local, red=remote)
3. **Resource Allocation Summary** — Which cores handle which device IRQs per NUMA node

## Requirements

- **OS:** Linux (kernel 2.6.32+)
- **Shell:** Bash 4.0+
- **Root:** Optional for read-only analysis; required for `--apply`

### Optional Tools

The script uses sysfs/procfs fallbacks when these are unavailable:

| Tool | Used For | Fallback |
|------|----------|----------|
| `numactl` | NUMA info | sysfs `/sys/devices/system/node/` |
| `lspci` | PCIe tree | sysfs `/sys/bus/pci/devices/` |
| `lscpu` | CPU layout | sysfs `/sys/devices/system/cpu/` |
| `ethtool` | NIC details | sysfs driver symlink |

## How It Works

```
/proc/interrupts          →  Extract IRQ numbers for nvmeXqY
/proc/irq/N/smp_affinity_list  →  Current CPU assignment
/sys/class/nvme/nvmeX/    →  Resolve PCIe BDF address
/sys/bus/pci/devices/BDF/numa_node  →  Device's NUMA node
/sys/devices/system/node/nodeN/cpulist  →  NUMA-local CPU cores
```

The optimizer assigns each I/O queue to a core on the **same NUMA node** as the NVMe device, using 1:1 round-robin distribution. Admin queues (q0) are pinned to the first local core.

## Tips

- **Disable irqbalance** before applying — it will override manual settings
- Set **`rq_affinity=2`** for strict I/O completion on the submission core
- Run **`fio`** benchmarks before/after to measure improvement
- Re-run the script after applying to verify all queues show `✓ Local`

## License

MIT License. See [LICENSE](LICENSE).

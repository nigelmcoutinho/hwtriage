# hwtriage: vendor-agnostic hardware triage

Finds **hardware causes of high CPU / slow servers** on Dell, HPE, Supermicro, Lenovo or
any other x86 server running Ubuntu 22.04 (also works on 20.04/24.04 and RHEL-family).

It's made of two parts:

* `hw_triage.sh` is a standalone, **read-only** bash script. You can run it by hand on one box.
* the `hwtriage.yml` playbook and `roles/hwtriage` role install the generic tools, run the script on the
  hosts you choose, fetch every report back and print a fleet summary with FAIL and WARN hosts listed first.

```
hwtriage/
├── hw_triage.sh              # the checks (single source of truth)
├── hwtriage.yml              # playbook
├── ansible.cfg
├── inventory.example.ini     # copy to inventory.ini
└── roles/hwtriage/
    ├── defaults/main.yml     # all tunables
    ├── meta/main.yml
    └── tasks/main.yml
```

## How it stays vendor-agnostic

All core checks use only **standard interfaces every server has**: IPMI (via the BMC, which iDRAC,
iLO, Supermicro and XClarity all speak), kernel EDAC/MCE/AER, `/proc`, `/sys`, SMART and lm-sensors.
The script detects the vendor from SMBIOS (`dmidecode`) and adds **vendor extras only if those tools
are already installed**:

| Vendor | Extra tools used if present (never installed by the role) |
|---|---|
| Dell | `omreport` (OMSA), `racadm` (local iDRAC), `perccli` |
| HPE | `hpasmcli`, `ssacli`/`hpssacli`, `ilorest` (IML) |
| Any LSI/Broadcom RAID | `storcli64`/`storcli` |

If a tool is missing, that check shows as **SKIP** and the run carries on. On **VMs** (detected with
`systemd-detect-virt`), IPMI and SMART are skipped cleanly. On bare metal without a BMC (no SMBIOS
type 38), IPMI is skipped too.

## What it checks

| Area | Source | FAIL | WARN |
|---|---|---|---|
| CPU breakdown | `/proc/stat` sampled over N s | | sys ≥ 30%, irq+softirq ≥ 15%, iowait ≥ 20%, steal ≥ 10% |
| Busy processes / kernel threads | `/proc/*/stat` deltas | | ksoftirqd, kipmi0, kworker, kswapd, irq/*, kacpid hogging CPU |
| **Throttling** | `turbostat` busy clock vs base, cpufreq `bios_limit`, thermal_throttle counters | busy cores below 80% of base clock; BIOS limiting frequency; throttling during the sample | throttled earlier since boot; scaling_max below hardware max |
| Interrupts | `/proc/interrupts`, `/proc/softirqs` deltas | MCE interrupts during sample | single IRQ ≥ 50k/s, TRM (thermal) or THR (corrected error) interrupts |
| Kernel log | `journalctl -k` (last 24h) or `dmesg` | uncorrected errors, hwpoison, lockups/RCU stalls | corrected MCE/EDAC, AER, thermal/power-limit, IRQ disabled, I/O errors, hung tasks |
| Memory | EDAC sysfs, `edac-util`, `ras-mc-ctl`, `dmidecode -t 17`, `/proc/meminfo` | UE > 0, HardwareCorrupted > 0, rasdaemon uncorrected | CE > 0 (lists DIMM label), OS sees < 85% of installed RAM (DIMM disabled) |
| PCIe | AER sysfs counters | fatal errors | non-fatal errors, ≥ 100 corrected per device |
| BMC (IPMI) | `ipmitool sel elist`, `sdr elist`, `sdr type`, `dcmi` | recent PSU failure / AC lost / redundancy lost, uncorrectable ECC, thermal trip, IERR; sensors in cr/nr | recent correctable ECC, threshold crossings; sensors in nc; SEL ≥ 90% full; **DCMI power cap active** |
| OS sensors | `sensors -u` | temp ≥ crit | temp ≥ high, alarms |
| Storage | `/proc/diskstats`, `/proc/mdstat`, `smartctl` (incl. disks behind megaraid) | SMART failed, NVMe critical warning, md degraded | reallocated or pending sectors, NVMe media errors or ≥ 90% wear, disk ≥ 90% busy or > 100 ms latency, md resync |
| Vendor extras | see table above | Critical / Failed / Degraded VD | Non-Critical / Rebuilding / Predictive |

SEL events are "recent" if they fall within the last 7 days (`-d`). Older and undated (`Pre-Init`)
events are listed for history but don't affect the status.

**How to read it for high CPU:** if `cpu-frequency` says busy cores run below base clock, or
`bios_limit`/DCMI power cap is active, the CPU% is high because the box is **slowed down**, usually by
a PSU fault or redundancy loss (PROCHOT), a power cap, or cooling. If `sys`/`softirq` is high, look at
`interrupts`, `pcie-aer` and `memory` (error handling storms). If it's all `user` and clocks are
normal, the cause is most likely the workload rather than the hardware.

## Safety

The script is read-only and safe to run on production:
it never clears the SEL or any log, never runs stress tests or SMART self-tests, and never changes
BIOS, BMC or OS settings. It runs at `nice 10` and `ionice idle`, and every external command has a 60s timeout.

There are two small side effects:
* It may load the `ipmi_devintf`/`ipmi_si` modules, but only if SMBIOS says a BMC exists. `turbostat` loads `msr`.
  Use `-n` (or `hwtriage_allow_modprobe: false`) to prevent this.
* The role's package install enables the **rasdaemon** service, which records MCE/EDAC/AER events from
  that point on. Its history starts at install time.

## Running by hand

```bash
sudo apt install ipmitool rasdaemon edac-utils smartmontools sysstat lm-sensors dmidecode pciutils nvme-cli \
                 linux-tools-common linux-tools-$(uname -r)      # optional but recommended
sudo ./hw_triage.sh                 # 5s sample, report in /tmp
sudo ./hw_triage.sh -s 15 -H 72 -d 30 -p   # longer sample, 72h kernel log, 30d SEL, perf profile
echo $?                             # 0 OK, 1 WARN, 2 FAIL
```

Options: `-o DIR` report dir, `-s SECS` sample window, `-H HOURS` kernel log lookback,
`-d DAYS` SEL lookback, `-p` perf profile, `-n` no module loading, `-q` quiet, `-V`, `-h`.

The report is written to `/tmp/hwtriage-<host>-<YYYYmmdd-HHMMSS>.txt`. It starts with the system
identity, the OVERALL status and the list of findings, followed by the skipped checks and the full
details (SEL lines, sensor tables, top processes, IRQ rates and so on). The last stdout line is
machine-readable:

```
HWTRIAGE status=FAIL fail=2 warn=3 vendor=dell virt=none report=/tmp/hwtriage-db01-20261126-201010.txt
```

## Running with Ansible

```bash
cp inventory.example.ini inventory.ini     # edit hosts/groups
ansible-playbook hwtriage.yml                         # all hosts in group 'hwtriage'
ansible-playbook hwtriage.yml -e target=hpe           # one group
ansible-playbook hwtriage.yml --limit 'db01,db02'     # specific hosts
ansible-playbook hwtriage.yml -e hwtriage_install_deps=false   # don't touch packages
ansible-playbook hwtriage.yml -e hwtriage_fail_on=warn         # non-zero exit if any host WARN/FAIL (cron/CI)
```

The playbook uses `become: true`, so the SSH user needs sudo. Reports land in `./reports/<host>/`, and a fleet
summary is printed at the end and saved as `./reports/summary-<timestamp>.txt`:

```
FAIL   dl380-db02.example.net      hpe        [FAIL] ipmi-bmc: sensor PS2 Status reading=Presence detected, Failure detected
WARN   r740-db01.example.net       dell       [WARN] memory: 14 corrected memory errors since boot - a DIMM is degrading
OK     r640-app03.example.net      dell
NO RESULT smc-build01.example.net  -          (unreachable or task failed)
```

Main variables (see `roles/hwtriage/defaults/main.yml`):

| Variable | Default | Meaning |
|---|---|---|
| `hwtriage_install_deps` | `true` | apt/dnf install generic tools |
| `hwtriage_install_turbostat` | `true` | best-effort `linux-tools-<kernel>` (bare metal only) |
| `hwtriage_sample_seconds` | `10` | live sampling window |
| `hwtriage_log_hours` / `hwtriage_sel_days` | `24` / `7` | lookbacks |
| `hwtriage_perf` | `false` | add perf profile |
| `hwtriage_allow_modprobe` | `true` | allow ipmi/msr module loading |
| `hwtriage_local_report_dir` | `./reports` | where reports are fetched |
| `hwtriage_fail_on` | `none` | `none`, `warn` or `fail` |
| `hwtriage_timeout` | `900` | per-host run timeout (s) |

Tested with ansible-core 2.20. It uses only `ansible.builtin` modules and features available since
2.10, so Ubuntu 22.04's packaged Ansible should work too, but that version hasn't been tested.

## Notes and limits

* **HPE and firmware-first platforms:** memory and PCIe errors often go to the BMC (iLO IML/SEL) rather
  than the OS, so EDAC shows "no driver" and the SEL is the real source. That's expected.
* `kipmi0` at high CPU is a known IPMI KCS polling issue. You can set
  `options ipmi_si kipmid_max_busy_us=100` in `/etc/modprobe.d/`, or check whether the BMC is hung.
* Vendor tools have to come from vendor repos (Dell OpenManage, HPE MCP/SDR), so the role never installs them.
* Thresholds are at the top of `hw_triage.sh` (`CE_WARN`, `AER_COR_WARN`, `IRQ_RATE_WARN`, …).

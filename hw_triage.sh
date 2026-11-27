#!/usr/bin/env bash
# hw_triage.sh - vendor-agnostic, READ-ONLY hardware triage for Linux servers.
#
# Looks for hardware causes of high CPU / poor performance: memory (ECC/EDAC/MCE),
# PSU and power capping, thermal / PROCHOT throttling, PCIe AER storms, interrupt
# storms, failing disks and degraded RAID. Generic tools first (ipmitool, EDAC
# sysfs, rasdaemon, kernel log, turbostat, smartctl, /proc); vendor tools
# (Dell racadm/omreport/perccli, HPE ssacli/hpasmcli/ilorest, storcli) are used
# only when already installed.
#
# Safe on production: never clears logs/SEL, never runs stress or self-tests,
# never changes settings. The only side effect besides the report is that it may
# load the ipmi_devintf/ipmi_si (only if SMBIOS advertises a BMC) and msr
# (via turbostat) kernel modules. Disable module loading with -n.
#
# Exit codes: 0 = OK, 1 = WARN, 2 = FAIL, 3 = usage error.
#
# Usage: sudo ./hw_triage.sh [-o DIR] [-s SECS] [-H HOURS] [-d DAYS] [-p] [-n] [-q]

set -u
set -o pipefail

VERSION="1.0.0"
OUTDIR="/tmp"
SAMPLE=5            # seconds of live sampling (CPU, IRQ, throttle, disk)
LOG_HOURS=24        # kernel log lookback
SEL_DAYS=7          # IPMI SEL lookback for "recent" events
CE_WARN=1           # corrected memory errors that trigger WARN
AER_COR_WARN=100    # corrected PCIe errors per device that trigger WARN
IRQ_RATE_WARN=50000 # interrupts/sec on a single IRQ line that trigger WARN
CMD_TIMEOUT=60      # per external command
DO_PERF=0
ALLOW_MODPROBE=1
QUIET=0

usage() {
  cat <<EOF
hw_triage.sh v${VERSION} - read-only hardware triage

  -o DIR    directory for the report (default: /tmp)
  -s SECS   live sampling window in seconds (default: ${SAMPLE})
  -H HOURS  kernel log lookback in hours (default: ${LOG_HOURS})
  -d DAYS   IPMI SEL lookback in days for "recent" events (default: ${SEL_DAYS})
  -p        also take a short 'perf' CPU profile (needs linux-tools)
  -n        never load kernel modules (ipmi_si/ipmi_devintf/msr)
  -q        quiet: print only the final result line
  -V        print version
  -h        this help

Exit codes: 0 OK, 1 WARN, 2 FAIL. Report: DIR/hwtriage-<host>-<date>.txt
EOF
}

while getopts ":o:s:H:d:pnqVh" opt; do
  case "$opt" in
    o) OUTDIR=$OPTARG ;;
    s) SAMPLE=$OPTARG ;;
    H) LOG_HOURS=$OPTARG ;;
    d) SEL_DAYS=$OPTARG ;;
    p) DO_PERF=1 ;;
    n) ALLOW_MODPROBE=0 ;;
    q) QUIET=1 ;;
    V) echo "$VERSION"; exit 0 ;;
    h) usage; exit 0 ;;
    *) usage >&2; exit 3 ;;
  esac
done
for v in SAMPLE LOG_HOURS SEL_DAYS; do
  if ! [[ ${!v} =~ ^[0-9]+$ ]] || [ "${!v}" -lt 1 ]; then
    echo "invalid value for $v: ${!v}" >&2; exit 3
  fi
done

export LC_ALL=C
export PATH="$PATH:/usr/sbin:/sbin:/usr/local/sbin:/opt/dell/srvadmin/bin:/opt/dell/srvadmin/sbin:/opt/MegaRAID/storcli:/opt/MegaRAID/perccli:/opt/hp/hp-health/bin"

HOST=$(hostname -s 2>/dev/null || hostname)
STAMP=$(date +%Y%m%d-%H%M%S)
mkdir -p "$OUTDIR" || { echo "cannot create $OUTDIR" >&2; exit 3; }
REPORT="${OUTDIR%/}/hwtriage-${HOST}-${STAMP}.txt"
WORK=$(mktemp -d /tmp/hwtriage.XXXXXX) || exit 3
BODY="$WORK/body"
: >"$BODY"
trap 'rm -rf "$WORK"' EXIT

# Be gentle on a box that is already struggling.
renice -n 10 -p $$ >/dev/null 2>&1 || true
ionice -c 3 -p $$ >/dev/null 2>&1 || true

# ---------------------------------------------------------------- helpers --
WORST=0
NFAIL=0
NWARN=0
FINDINGS=()
SKIPS=()
SECTION="general"

have() { command -v "$1" >/dev/null 2>&1; }
t() { timeout "$CMD_TIMEOUT" "$@"; }   # run with timeout

section() {
  SECTION=$1
  printf '\n==================== %s ====================\n' "$1" >>"$BODY"
}
note() { printf '%s\n' "$*" >>"$BODY"; }
ok()   { printf '[OK]   %s\n' "$*" >>"$BODY"; }
info() { printf '[INFO] %s\n' "$*" >>"$BODY"; }
skip() { printf '[SKIP] %s\n' "$*" >>"$BODY"; SKIPS+=("[SKIP] ${SECTION}: $*"); }
warn() {
  printf '[WARN] %s\n' "$*" >>"$BODY"; FINDINGS+=("[WARN] ${SECTION}: $*")
  NWARN=$((NWARN + 1)); [ "$WORST" -lt 1 ] && WORST=1
}
fail() {
  printf '[FAIL] %s\n' "$*" >>"$BODY"; FINDINGS+=("[FAIL] ${SECTION}: $*")
  NFAIL=$((NFAIL + 1)); WORST=2
}
# raw "title" cmd args...  -> append command output to the report body
raw() {
  local title=$1 rc; shift
  printf -- '--- %s\n' "$title" >>"$BODY"
  t "$@" >>"$BODY" 2>&1; rc=$?
  [ "$rc" -eq 124 ] && note "(timed out after ${CMD_TIMEOUT}s)"
  return "$rc"
}
readf() { [ -r "$1" ] && cat "$1" 2>/dev/null; }
lower() { tr '[:upper:]' '[:lower:]'; }

# ------------------------------------------------------------ system info --
IS_ROOT=0; [ "$(id -u)" -eq 0 ] && IS_ROOT=1
dmi() { # dmi <dmidecode-keyword> <sysfs-file>
  local v=""
  [ "$IS_ROOT" -eq 1 ] && have dmidecode && v=$(dmidecode -s "$1" 2>/dev/null | grep -v '^#' | head -1)
  [ -z "$v" ] && v=$(readf "/sys/class/dmi/id/$2")
  printf '%s' "${v:-unknown}" | sed 's/[[:space:]]*$//'
}
SYS_VENDOR=$(dmi system-manufacturer sys_vendor)
SYS_PRODUCT=$(dmi system-product-name product_name)
SYS_SERIAL=$(dmi system-serial-number product_serial)
BIOS_VER=$(dmi bios-version bios_version)
VIRT=$(systemd-detect-virt 2>/dev/null); VIRT=${VIRT:-unknown}
case "$(printf '%s' "$SYS_VENDOR" | lower)" in
  *dell*) VENDOR=dell ;;
  *hpe*|*hewlett*|hp|*" hp"*) VENDOR=hpe ;;
  *supermicro*) VENDOR=supermicro ;;
  *lenovo*|*ibm*) VENDOR=lenovo ;;
  *cisco*) VENDOR=cisco ;;
  *fujitsu*) VENDOR=fujitsu ;;
  *) VENDOR=other ;;
esac
OS_NAME=$(sed -n 's/^PRETTY_NAME="\{0,1\}\([^"]*\)"\{0,1\}$/\1/p' /etc/os-release 2>/dev/null)
NCPU=$(nproc 2>/dev/null || echo 1)
CLK=$(getconf CLK_TCK 2>/dev/null || echo 100)

section "environment"
info "host=$HOST vendor='$SYS_VENDOR' ($VENDOR) model='$SYS_PRODUCT' virt=$VIRT"
info "os='${OS_NAME:-unknown}' kernel=$(uname -r) cpus=$NCPU uptime='$(uptime -p 2>/dev/null)'"
info "load average: $(cut -d' ' -f1-3 /proc/loadavg)"
if [ "$IS_ROOT" -ne 1 ]; then
  warn "not running as root - dmidecode, kernel log, IPMI, SMART and vendor checks are reduced (run with sudo)"
fi

# ---------------------------------------------------- snapshot / sampling --
snap_throttle() {
  local f s=0
  for f in /sys/devices/system/cpu/cpu*/thermal_throttle/core_throttle_count \
           /sys/devices/system/cpu/cpu*/thermal_throttle/package_throttle_count; do
    [ -r "$f" ] && s=$((s + $(cat "$f" 2>/dev/null || echo 0)))
  done
  echo "$s"
}
snapshot() { # snapshot A|B
  cat /proc/stat >"$WORK/stat.$1" 2>/dev/null
  cat /proc/interrupts >"$WORK/irq.$1" 2>/dev/null
  cat /proc/softirqs >"$WORK/softirq.$1" 2>/dev/null
  cat /proc/diskstats >"$WORK/disk.$1" 2>/dev/null
  # shellcheck disable=SC2046
  cat /proc/[0-9]*/stat >"$WORK/pstat.$1" 2>/dev/null
  snap_throttle >"$WORK/thr.$1"
}

TURBO_OK=0
snapshot A
if [ "$VIRT" = "none" ] && have turbostat && [ "$IS_ROOT" -eq 1 ] && \
   { [ "$ALLOW_MODPROBE" -eq 1 ] || [ -e /dev/cpu/0/msr ]; }; then
  # turbostat doubles as the sampling sleep; it measures real (busy) clocks.
  if timeout $((SAMPLE + 20)) turbostat --quiet --interval "$SAMPLE" --num_iterations 1 \
       >"$WORK/turbostat" 2>"$WORK/turbostat.err" && [ -s "$WORK/turbostat" ]; then
    TURBO_OK=1
  else
    sleep "$SAMPLE"
  fi
else
  sleep "$SAMPLE"
fi
if [ "$DO_PERF" -eq 1 ] && have perf && [ "$IS_ROOT" -eq 1 ]; then
  timeout $((SAMPLE + 30)) perf record -q -a -g -F 99 -o "$WORK/perf.data" -- sleep "$SAMPLE" \
    >/dev/null 2>&1 || true
fi
snapshot B

# ------------------------------------------------------- CPU utilisation --
section "cpu-usage"
read -r C_USER C_SYS C_IDLE C_IOW C_IRQ C_SIRQ C_STEAL < <(
  { awk '/^cpu /{print $2+$3, $4, $5, $6, $7, $8, $9; exit}' "$WORK/stat.A"
    awk '/^cpu /{print $2+$3, $4, $5, $6, $7, $8, $9; exit}' "$WORK/stat.B"; } |
  awk 'NR==1{for(i=1;i<=7;i++)a[i]=$i; next}
       {t=0; for(i=1;i<=7;i++){d[i]=$i-a[i]; t+=d[i]} if(t<=0)t=1;
        for(i=1;i<=7;i++) printf "%d ", d[i]*100/t + 0.5; print ""}')
BUSY=$((100 - ${C_IDLE:-100}))
info "cpu over ${SAMPLE}s: busy=${BUSY}% user=${C_USER:-?}% sys=${C_SYS:-?}% iowait=${C_IOW:-?}% irq=${C_IRQ:-?}% softirq=${C_SIRQ:-?}% steal=${C_STEAL:-?}%"
[ "${C_SYS:-0}" -ge 30 ] && warn "high kernel (sys) CPU ${C_SYS}% - check kernel threads / interrupts / MCE handling below"
[ $(( ${C_IRQ:-0} + ${C_SIRQ:-0} )) -ge 15 ] && warn "high irq+softirq CPU $(( C_IRQ + C_SIRQ ))% - possible interrupt storm (NIC, PCIe AER, failing device)"
[ "${C_IOW:-0}" -ge 20 ] && warn "high iowait ${C_IOW}% - check storage section (slow/failing disk, degraded RAID)"
[ "${C_STEAL:-0}" -ge 10 ] && warn "CPU steal ${C_STEAL}% - hypervisor contention (VM)"
if [ "$BUSY" -ge 80 ] && [ "${C_USER:-0}" -ge 60 ]; then
  info "CPU is mostly userspace - usually workload, unless clocks are throttled (see cpu-frequency)"
fi

# per-process CPU over the window, kernel threads marked [k]
awk -v hz="$CLK" -v secs="$SAMPLE" '
  function parse(line, x,   l, r, rest, f) {
    l = index(line, "("); r = length(line)
    while (r > 0 && substr(line, r, 1) != ")") r--
    x["pid"] = substr(line, 1, l - 2); x["comm"] = substr(line, l + 1, r - l - 1)
    rest = substr(line, r + 2); split(rest, f, " ")
    x["ppid"] = f[2]; x["t"] = f[12] + f[13]
  }
  FNR == NR { parse($0, x); b[x["pid"]] = x["t"]; next }
  { parse($0, x)
    if (x["pid"] in b) {
      pct = (x["t"] - b[x["pid"]]) * 100 / (hz * secs)
      if (pct >= 1) printf "%7.1f %8s %s%s\n", pct, x["pid"],
        ((x["ppid"] == 2 || x["pid"] == 2) ? "[k] " : ""), x["comm"]
    } }' "$WORK/pstat.A" "$WORK/pstat.B" 2>/dev/null | sort -rn | head -20 >"$WORK/topproc"
note "--- top processes over ${SAMPLE}s (%CPU of one core, [k] = kernel thread)"
note "   %CPU      PID COMMAND"
cat "$WORK/topproc" >>"$BODY"

kpct() { # sum %cpu of kernel threads matching regex
  awk -v re="$1" '$3 == "[k]" && $4 ~ re { s += $1 } END { printf "%d", s + 0.5 }' "$WORK/topproc"
}
v=$(kpct '^ksoftirqd'); [ "$v" -ge 20 ] && warn "ksoftirqd using ${v}% CPU - softirq overload (network/block/timer storm)"
v=$(kpct '^kipmi');     [ "$v" -ge 10 ] && warn "kipmi0 using ${v}% CPU - IPMI KCS polling (known issue; consider ipmi_si kipmid_max_busy_us=100, or BMC unresponsive)"
v=$(kpct '^kworker');   [ "$v" -ge 50 ] && warn "kworker threads using ${v}% CPU - kernel work queues busy (often error handling: AER/EDAC/MCE/ACPI)"
v=$(kpct '^kswapd');    [ "$v" -ge 20 ] && warn "kswapd using ${v}% CPU - memory pressure (check whether a DIMM was disabled: memory section)"
v=$(kpct '^irq/');      [ "$v" -ge 20 ] && warn "threaded IRQ handlers using ${v}% CPU - interrupt storm"
v=$(kpct '^(acpi|kacpi)'); [ "$v" -ge 10 ] && warn "ACPI kernel threads using ${v}% CPU - ACPI/GPE storm (often BIOS/firmware or power events)"

# ------------------------------------------------------- CPU frequency ----
section "cpu-frequency"
CF=/sys/devices/system/cpu/cpu0/cpufreq
KHZ_MAX=$(readf "$CF/cpuinfo_max_freq"); KHZ_SMAX=$(readf "$CF/scaling_max_freq")
KHZ_BASE=$(readf "$CF/base_frequency"); KHZ_BIOS=$(readf "$CF/bios_limit")
DRIVER=$(readf "$CF/scaling_driver"); GOV=$(readf "$CF/scaling_governor")
MODEL=$(awk -F': ' '/^model name/{print $2; exit}' /proc/cpuinfo)
if [ -z "$KHZ_BASE" ]; then  # e.g. "Intel(R) Xeon(R) Gold 6130 CPU @ 2.10GHz"
  ghz=$(printf '%s' "$MODEL" | sed -n 's/.*@ *\([0-9.]*\)GHz.*/\1/p')
  [ -n "$ghz" ] && KHZ_BASE=$(awk -v g="$ghz" 'BEGIN{printf "%d", g*1000000}')
fi
AVG_MHZ=$(awk -F': ' '/^cpu MHz/{s+=$2; n++} END{if(n) printf "%d", s/n}' /proc/cpuinfo)
mhz() { [ -n "$1" ] && echo "$(( $1 / 1000 ))MHz" || echo "n/a"; }
info "model='$MODEL' driver=${DRIVER:-none} governor=${GOV:-n/a}"
info "base=$(mhz "$KHZ_BASE") max=$(mhz "$KHZ_MAX") scaling_max=$(mhz "$KHZ_SMAX") bios_limit=$(mhz "$KHZ_BIOS") avg_now=${AVG_MHZ:-n/a}MHz"

if [ -z "$KHZ_MAX" ]; then
  skip "no cpufreq driver exposed (VM, or BIOS set to 'OS control' off) - frequency caps not visible from OS"
else
  if [ -n "$KHZ_BIOS" ] && [ "$KHZ_BIOS" -lt $(( KHZ_MAX * 95 / 100 )) ]; then
    fail "platform/BIOS is capping CPU frequency: bios_limit $(mhz "$KHZ_BIOS") < max $(mhz "$KHZ_MAX") (typical of PSU fault/redundancy loss, BMC power cap or thermal event)"
  fi
  if [ -n "$KHZ_SMAX" ] && [ "$KHZ_SMAX" -lt $(( KHZ_MAX * 95 / 100 )) ]; then
    warn "scaling_max_freq $(mhz "$KHZ_SMAX") is below hardware max $(mhz "$KHZ_MAX") - frequency limited by OS/firmware"
  fi
  [ "$GOV" = "powersave" ] && [ "$DRIVER" = "acpi-cpufreq" ] && info "governor 'powersave' with acpi-cpufreq pins CPUs to minimum clock"
fi

THR_A=$(cat "$WORK/thr.A"); THR_B=$(cat "$WORK/thr.B")
if [ -e /sys/devices/system/cpu/cpu0/thermal_throttle ]; then
  info "thermal throttle events since boot (all cpus): $THR_B"
  if [ "$THR_B" -gt "$THR_A" ]; then
    fail "CPU is thermally/power throttling RIGHT NOW: $((THR_B - THR_A)) new throttle events in ${SAMPLE}s (cooling, fans, PSU/PROCHOT)"
  elif [ "$THR_B" -gt 0 ]; then
    warn "CPU has throttled since boot ($THR_B events) - not during this sample"
  else
    ok "no thermal throttle events since boot"
  fi
fi

if [ "$TURBO_OK" -eq 1 ]; then
  note "--- turbostat summary (${SAMPLE}s)"
  head -2 "$WORK/turbostat" | column -t >>"$BODY" 2>/dev/null || head -2 "$WORK/turbostat" >>"$BODY"
  read -r T_BUSY T_BZY T_TSC T_PKGTMP T_PKGW < <(awk '
    NR==1 { for (i=1;i<=NF;i++) c[$i]=i; next }
    NR==2 { printf "%s %s %s %s %s\n", (("Busy%" in c)?$c["Busy%"]:"-"), (("Bzy_MHz" in c)?$c["Bzy_MHz"]:"-"),
            (("TSC_MHz" in c)?$c["TSC_MHz"]:"-"), (("PkgTmp" in c)?$c["PkgTmp"]:"-"), (("PkgWatt" in c)?$c["PkgWatt"]:"-"); exit }' "$WORK/turbostat")
  info "turbostat: busy=${T_BUSY}% busy_clock=${T_BZY}MHz base(TSC)=${T_TSC}MHz pkg_temp=${T_PKGTMP}C pkg_power=${T_PKGW}W"
  if [[ "$T_BZY" =~ ^[0-9.]+$ && "$T_TSC" =~ ^[0-9.]+$ && "$T_BUSY" =~ ^[0-9.]+$ ]]; then
    if awk -v b="$T_BZY" -v t="$T_TSC" -v u="$T_BUSY" 'BEGIN{exit !(u >= 10 && b < t * 0.80)}'; then
      fail "busy cores run at ${T_BZY}MHz, below base clock ${T_TSC}MHz - hardware throttling (PROCHOT from PSU/VR fault, power cap or thermal); work takes longer so CPU% rises"
    else
      ok "busy cores run at or above base clock"
    fi
  fi
elif [ "$VIRT" = "none" ]; then
  if have turbostat; then
    skip "turbostat failed: $(head -c 200 "$WORK/turbostat.err" 2>/dev/null | tr '\n' ' ')"
  else
    skip "turbostat not installed (apt install linux-tools-common linux-tools-\$(uname -r)) - cannot measure real busy clocks"
  fi
  if [ -n "$KHZ_BASE" ] && [ -n "$AVG_MHZ" ] && [ "$BUSY" -ge 70 ] && \
     [ "$AVG_MHZ" -lt $(( KHZ_BASE * 60 / 100000 )) ]; then
    warn "CPUs ${BUSY}% busy but average clock ${AVG_MHZ}MHz is far below base $(mhz "$KHZ_BASE") - likely throttled"
  fi
fi

# ----------------------------------------------------- interrupts ---------
section "interrupts"
irqsum() { # label<TAB>sum<TAB>description
  awk 'NR==1 { n = NF; next }
       { lab = $1; sub(":", "", lab); s = 0; i = 2
         while (i <= n + 1 && $i ~ /^[0-9]+$/) { s += $i; i++ }
         d = ""; for (; i <= NF; i++) d = d " " $i
         printf "%s\t%s\t%s\n", lab, s, d }' "$1"
}
irqsum "$WORK/irq.A" >"$WORK/irqs.A"; irqsum "$WORK/irq.B" >"$WORK/irqs.B"
awk -F'\t' -v secs="$SAMPLE" 'FNR==NR { a[$1] = $2; next }
  ($1 in a) { r = ($2 - a[$1]) / secs; printf "%s\t%d\t%s\n", $1, r, $3 }' \
  "$WORK/irqs.A" "$WORK/irqs.B" | sort -t "$(printf '\t')" -k2,2nr >"$WORK/irqrate"
note "--- top interrupt sources (per second, all CPUs)"
head -15 "$WORK/irqrate" | awk -F'\t' '{ printf "%10s/s  %-6s %s\n", $2, $1, $3 }' >>"$BODY"
irq_rate() { awk -F'\t' -v l="$1" '$1 == l { print $2; f=1 } END { if (!f) print 0 }' "$WORK/irqrate"; }
v=$(irq_rate MCE); [ "$v" -gt 0 ] && fail "machine check exceptions firing during sample (${v}/s) - hardware error (CPU/memory/bus)"
v=$(irq_rate THR); [ "$v" -gt 0 ] && warn "threshold APIC interrupts firing (${v}/s) - corrected hardware errors exceeding threshold"
v=$(irq_rate TRM); [ "$v" -gt 0 ] && warn "thermal event interrupts firing (${v}/s) - CPU crossing thermal/power limits"
awk -F'\t' -v lim="$IRQ_RATE_WARN" '$1 ~ /^[0-9]+$/ && $2 >= lim' "$WORK/irqrate" | while IFS=$'\t' read -r l r d; do
  printf '%s\t%s\t%s\n' "$l" "$r" "$d"
done >"$WORK/irqstorm"
while IFS=$'\t' read -r l r d; do
  warn "IRQ $l at ${r}/s (${d# }) - possible interrupt storm"
done <"$WORK/irqstorm"
[ -s "$WORK/irqstorm" ] || ok "no single IRQ line above ${IRQ_RATE_WARN}/s"
irqsum "$WORK/softirq.A" >"$WORK/sirq.A" 2>/dev/null; irqsum "$WORK/softirq.B" >"$WORK/sirq.B" 2>/dev/null
note "--- softirq rates (per second)"
awk -F'\t' -v secs="$SAMPLE" 'FNR==NR { a[$1] = $2; next } ($1 in a) { printf "%10d/s  %s\n", ($2 - a[$1]) / secs, $1 }' \
  "$WORK/sirq.A" "$WORK/sirq.B" | sort -rn >>"$BODY"

# ------------------------------------------------------- kernel log -------
section "kernel-log"
KLOG="$WORK/klog"
if [ "$IS_ROOT" -eq 1 ] && have journalctl && journalctl -k --since "-${LOG_HOURS}h" --no-pager -q -o short-iso >"$KLOG" 2>/dev/null && [ -s "$KLOG" ]; then
  info "source: journalctl -k, last ${LOG_HOURS}h ($(wc -l <"$KLOG") lines)"
elif dmesg -T >"$KLOG" 2>/dev/null && [ -s "$KLOG" ]; then
  info "source: dmesg ring buffer (whole boot; may have wrapped)"
else
  : >"$KLOG"; skip "kernel log not readable (need root)"
fi
KHIT=0
if [ -s "$KLOG" ]; then
  klog_check() { # level label regex
    local lvl=$1 label=$2 re=$3 n
    n=$(grep -Eic -- "$re" "$KLOG")
    if [ "$n" -gt 0 ]; then
      [ "$lvl" != info ] && KHIT=1
      "$lvl" "$label: $n kernel log lines"
      grep -Ei -- "$re" "$KLOG" | tail -5 | sed 's/^/      /' >>"$BODY"
    fi
  }
  klog_check fail "uncorrected hardware errors"  'uncorrect|severity: *fatal|severity=fatal|fatal (hardware )?error|EDAC.* UE |[^ ]*mce: \[Hardware Error\].*(PCC|UC)'
  klog_check fail "memory pages poisoned/offlined" 'Memory failure:|hwpoison|soft offline'
  klog_check fail "CPU lockups / stalls"         'soft lockup|hard LOCKUP|self-detected stall|rcu_(sched|preempt) detected stall|NMI watchdog: BUG'
  klog_check warn "corrected hardware errors (MCE/EDAC/GHES)" 'mce: \[Hardware Error\]|Machine check events logged|EDAC.* CE |corrected error|\[Hardware Error\]'
  klog_check warn "PCIe AER errors"              'AER:|PCIe Bus Error'
  klog_check warn "thermal/power throttling"     'temperature above threshold|clock throttled|Power limit notification|PROCHOT|thermal.*critical'
  klog_check warn "IRQ problems"                 'nobody cared|Disabling IRQ|irq.*storm|spurious (interrupt|APIC)'
  klog_check warn "disk / controller I/O errors" 'I/O error|blk_update_request|critical medium error|Sense Key|nvme.*(timeout|reset controller)|ata[0-9.]+: (exception|failed command|hard resetting)|megaraid_sas.*(fault|reset)|hpsa.*(abort|reset)'
  klog_check warn "hung tasks"                   'blocked for more than [0-9]+ seconds'
  klog_check info "IPMI driver messages"         'ipmi.*(error|timeout|not responding)'
  [ "$KHIT" -eq 0 ] && ok "no hardware-related kernel messages"
fi

# ------------------------------------------------------- memory / EDAC ----
section "memory"
MEMTOTAL_KB=$(awk '/^MemTotal:/{print $2}' /proc/meminfo)
HWCORRUPT_KB=$(awk '/^HardwareCorrupted:/{print $2}' /proc/meminfo)
info "MemTotal=$(( MEMTOTAL_KB / 1024 ))MiB HardwareCorrupted=${HWCORRUPT_KB:-0}kB"
[ "${HWCORRUPT_KB:-0}" -gt 0 ] && fail "kernel has offlined ${HWCORRUPT_KB}kB of memory due to hardware errors (bad DIMM)"

if [ "$IS_ROOT" -eq 1 ] && have dmidecode && [ "$VIRT" = "none" ]; then
  dmidecode -t 17 2>/dev/null | awk -F': ' '
    /^Memory Device/ { if (sz != "") print sz "|" loc "|" pn "|" sp; sz=""; loc=""; pn=""; sp="" }
    /^\tSize:/ { sz=$2 } /^\tLocator:/ { loc=$2 } /^\tPart Number:/ { pn=$2 } /^\tConfigured (Memory|Clock) Speed:/ { sp=$2 }
    END { if (sz != "") print sz "|" loc "|" pn "|" sp }' >"$WORK/dimms"
  INSTALLED_MB=$(awk -F'|' '
    $1 ~ /^[0-9]+ GB/ { split($1, a, " "); s += a[1] * 1024 }
    $1 ~ /^[0-9]+ MB/ { split($1, a, " "); s += a[1] }
    $1 ~ /^[0-9]+ TB/ { split($1, a, " "); s += a[1] * 1048576 }
    END { printf "%d", s }' "$WORK/dimms")
  NDIMM=$(grep -Evc '^No Module|^Not Installed|^0 ' "$WORK/dimms")
  NSLOT=$(wc -l <"$WORK/dimms")
  info "DIMMs populated: $NDIMM of $NSLOT slots, installed=${INSTALLED_MB}MiB"
  note "--- populated DIMMs (size | slot | part | configured speed)"
  grep -Ev '^No Module|^Not Installed' "$WORK/dimms" | sed 's/^/      /' >>"$BODY"
  if [ "$INSTALLED_MB" -gt 0 ] && [ $(( MEMTOTAL_KB / 1024 )) -lt $(( INSTALLED_MB * 85 / 100 )) ]; then
    warn "OS sees $(( MEMTOTAL_KB / 1024 ))MiB but ${INSTALLED_MB}MiB is installed - a DIMM may be disabled/mapped out by BIOS (check BMC log)"
  fi
fi

EDAC=/sys/devices/system/edac/mc
if ls -d "$EDAC"/mc[0-9]* >/dev/null 2>&1; then
  TOT_CE=0; TOT_UE=0
  for mc in "$EDAC"/mc[0-9]*; do
    ce=$(readf "$mc/ce_count"); ue=$(readf "$mc/ue_count")
    TOT_CE=$(( TOT_CE + ${ce:-0} )); TOT_UE=$(( TOT_UE + ${ue:-0} ))
    for d in "$mc"/dimm[0-9]* "$mc"/rank[0-9]*; do
      [ -d "$d" ] || continue
      dce=$(readf "$d/dimm_ce_count"); due=$(readf "$d/dimm_ue_count")
      if [ "${dce:-0}" -gt 0 ] || [ "${due:-0}" -gt 0 ]; then
        note "      $(basename "$mc")/$(basename "$d") label='$(readf "$d/dimm_label")' loc='$(readf "$d/dimm_location")' CE=${dce:-0} UE=${due:-0}"
      fi
    done
  done
  info "EDAC driver: $(readf "$EDAC/mc0/mc_name") totals since boot: CE=$TOT_CE UE=$TOT_UE"
  if [ "$TOT_UE" -gt 0 ]; then fail "$TOT_UE uncorrectable memory errors (see DIMM list above / BMC SEL for slot)"; fi
  if [ "$TOT_CE" -ge "$CE_WARN" ]; then warn "$TOT_CE corrected memory errors since boot - a DIMM is degrading (error handling costs CPU)"; fi
  [ "$TOT_UE" -eq 0 ] && [ "$TOT_CE" -lt "$CE_WARN" ] && ok "no EDAC memory errors"
else
  skip "no EDAC memory-controller driver loaded - common with firmware-first error handling (HPE, some Dell BIOS settings); rely on BMC SEL / vendor logs"
fi
if have edac-util && ls -d "$EDAC"/mc[0-9]* >/dev/null 2>&1; then raw "edac-util -v" edac-util -v; fi

if have ras-mc-ctl && [ "$IS_ROOT" -eq 1 ]; then
  systemctl is-active --quiet rasdaemon 2>/dev/null \
    || info "rasdaemon service is not active - historical MCE/EDAC/AER events are not being recorded"
  t ras-mc-ctl --summary >"$WORK/ras" 2>&1
  note "--- ras-mc-ctl --summary"; cat "$WORK/ras" >>"$BODY"
  if grep -Eiq '(uncorrect|fatal).*errors?:? *[1-9]' "$WORK/ras"; then
    fail "rasdaemon has recorded uncorrected/fatal errors (see ras-mc-ctl --errors)"
  elif grep -Eq '(errors?:? *[1-9]|^[[:space:]]*[1-9][0-9]* )' "$WORK/ras"; then
    warn "rasdaemon has recorded hardware error events (see ras-mc-ctl --summary/--errors in report)"
  fi
  raw "ras-mc-ctl --errors (last 40 lines)" bash -c 'ras-mc-ctl --errors 2>&1 | tail -40'
else
  skip "rasdaemon (ras-mc-ctl) not installed - no persistent MCE/memory/AER history"
fi

# ------------------------------------------------------- PCIe AER ---------
section "pcie-aer"
AER_FOUND=0
for dev in /sys/bus/pci/devices/*; do
  [ -r "$dev/aer_dev_correctable" ] || continue
  AER_FOUND=1
  cor=$(awk '/^TOTAL_ERR_COR/{print $2}' "$dev/aer_dev_correctable" 2>/dev/null)
  nf=$(awk '/^TOTAL_ERR_NONFATAL/{print $2}' "$dev/aer_dev_nonfatal" 2>/dev/null)
  fat=$(awk '/^TOTAL_ERR_FATAL/{print $2}' "$dev/aer_dev_fatal" 2>/dev/null)
  cor=${cor:-0}; nf=${nf:-0}; fat=${fat:-0}
  if [ "$cor" -gt 0 ] || [ "$nf" -gt 0 ] || [ "$fat" -gt 0 ]; then
    bdf=$(basename "$dev")
    name=$(lspci -s "$bdf" 2>/dev/null | cut -d' ' -f2-)
    msg="$bdf ${name:-?}: correctable=$cor nonfatal=$nf fatal=$fat"
    if [ "$fat" -gt 0 ]; then fail "PCIe fatal errors on $msg"
    elif [ "$nf" -gt 0 ]; then warn "PCIe non-fatal errors on $msg"
    elif [ "$cor" -ge "$AER_COR_WARN" ]; then warn "many corrected PCIe errors on $msg (reseat card/riser, check firmware)"
    else note "      $msg"; fi
  fi
done
if [ "$AER_FOUND" -eq 0 ]; then skip "no AER counters in sysfs (VM, AER disabled, or firmware-first)"
else ok "PCIe AER counters scanned"; fi

# ------------------------------------------------------- IPMI / BMC -------
section "ipmi-bmc"
ipmi_dev() { [ -e /dev/ipmi0 ] || [ -e /dev/ipmi/0 ] || [ -e /dev/ipmidev/0 ]; }
IPMI_OK=0
if [ "$VIRT" != "none" ]; then
  skip "virtualised ($VIRT) - no BMC; IPMI checks skipped"
elif ! have ipmitool; then
  skip "ipmitool not installed (apt install ipmitool)"
elif [ "$IS_ROOT" -ne 1 ]; then
  skip "IPMI needs root"
else
  if ! ipmi_dev && [ "$ALLOW_MODPROBE" -eq 1 ] && dmidecode -t 38 2>/dev/null | grep -q 'IPMI Device Information'; then
    modprobe -q ipmi_devintf 2>/dev/null; timeout 60 modprobe -q ipmi_si 2>/dev/null
    sleep 1
  fi
  if ipmi_dev; then IPMI_OK=1; else skip "no local BMC interface (/dev/ipmi0 missing; SMBIOS type 38 absent or driver not loaded)"; fi
fi

if [ "$IPMI_OK" -eq 1 ]; then
  raw "ipmitool mc info" bash -c "ipmitool mc info 2>&1 | grep -E 'Manufacturer Name|Firmware Revision|Product Name'"
  # --- SEL
  t ipmitool sel info >"$WORK/selinfo" 2>&1
  pct=$(awk -F': *' '/Percent Used/{gsub(/[^0-9]/,"",$2); print $2}' "$WORK/selinfo")
  ent=$(awk -F': *' '/^Entries/{print $2}' "$WORK/selinfo")
  info "SEL entries=${ent:-?} used=${pct:-?}%"
  [ -n "$pct" ] && [ "$pct" -ge 90 ] && warn "SEL ${pct}% full - new events may be dropped (review, then clear via BMC; this script never clears it)"
  t ipmitool sel elist >"$WORK/sel" 2>/dev/null
  CUTOFF=$(date -d "-${SEL_DAYS} days" +%s)
  BENIGN='Log area reset|Log Cleared|Presence detected *\| *Asserted|Device Present|Drive Present|Initiated by|Timestamp Clock Sync|OS Boot|System Restart|Power off/down|Power cycle|Fully Redundant *\| *Asserted|OEM record'
  SEL_FAIL_RE='Uncorrectable|Failure detected|Predictive [Ff]ailure|AC lost|Input Lost|Thermal Trip|IERR|Non-[Rr]ecoverable|Redundancy Lost|Redundancy Degraded|Non-Redundant|Fully Redundant *\| *Deasserted|Machine Check|Bus Fatal|Bus Uncorrectable|Critical (Interrupt|going high|going low)|Configuration [Ee]rror|Memory Device Disabled|Correctable ECC logging limit reached|Fault'
  SEL_WARN_RE='Correctable ECC|Correctable Machine|Upper Non-critical|Lower Non-critical|Upper Critical|Lower Critical|Throttl|Bus Correctable|Predictive|Transition to (Degraded|Non-recoverable|Critical)|Watchdog'
  : >"$WORK/sel.recent"; OLDBAD=0
  tail -500 "$WORK/sel" | while IFS= read -r line; do
    printf '%s\n' "$line" | grep -Eq -- "$BENIGN" && continue
    printf '%s\n' "$line" | grep -Eq -- "$SEL_FAIL_RE|$SEL_WARN_RE" || continue
    d=$(printf '%s' "$line" | awk -F'|' '{gsub(/^ +| +$/,"",$2); gsub(/^ +| +$/,"",$3); print $2" "$3}')
    ts=$(date -d "$d" +%s 2>/dev/null || echo 0)
    if [ "$ts" -ge "$CUTOFF" ]; then echo "R|$line"; else echo "O|$line"; fi
  done >"$WORK/sel.class"
  grep '^R|' "$WORK/sel.class" | cut -d'|' -f2- >"$WORK/sel.recent"
  OLDBAD=$(grep -c '^O|' "$WORK/sel.class")
  nf=$(grep -Ec -- "$SEL_FAIL_RE" "$WORK/sel.recent"); nw=$(grep -Evc -- "$SEL_FAIL_RE" "$WORK/sel.recent")
  [ "$nf" -gt 0 ] && fail "$nf critical BMC SEL events in last ${SEL_DAYS}d (PSU/ECC/thermal/CPU) - see SEL list"
  [ "$nw" -gt 0 ] && warn "$nw warning BMC SEL events in last ${SEL_DAYS}d (corrected ECC, threshold crossings, throttling)"
  [ "$nf" -eq 0 ] && [ "$nw" -eq 0 ] && ok "no notable SEL events in last ${SEL_DAYS}d"
  [ "$OLDBAD" -gt 0 ] && info "$OLDBAD notable SEL events older than ${SEL_DAYS}d (or undated) - listed for history"
  note "--- notable SEL events, last ${SEL_DAYS}d (newest last, max 30)"
  tail -30 "$WORK/sel.recent" | sed 's/^/      /' >>"$BODY"
  note "--- notable older/undated SEL events (newest last, max 15)"
  grep '^O|' "$WORK/sel.class" | cut -d'|' -f2- | tail -15 | sed 's/^/      /' >>"$BODY"

  # --- SDR (all sensors): status column cr/nr = critical, nc = warning
  t ipmitool sdr elist >"$WORK/sdr" 2>/dev/null
  awk -F'|' '{ for (i=1;i<=NF;i++) gsub(/^ +| +$/, "", $i) }
    $3 ~ /^(cr|nr|lcr|ucr|lnr|unr)$/ { print "FAIL|" $1 " status=" $3 " reading=" $5 }
    $3 ~ /^(nc|lnc|unc)$/            { print "WARN|" $1 " status=" $3 " reading=" $5 }
    $3 == "ok" && $5 ~ /Failure detected|Predictive Failure|AC lost|Input Lost|Config Error|Redundancy Lost|Non-Redundant|Thermal Trip|Fault/ { print "FAIL|" $1 " reading=" $5 }
    $3 == "ok" && $5 ~ /Throttl|Degraded/ { print "WARN|" $1 " reading=" $5 }' "$WORK/sdr" >"$WORK/sdr.bad"
  while IFS='|' read -r lvl msg; do
    if [ "$lvl" = "FAIL" ]; then fail "sensor $msg"; else warn "sensor $msg"; fi
  done <"$WORK/sdr.bad"
  [ -s "$WORK/sdr.bad" ] || ok "all BMC sensors report ok ($(wc -l <"$WORK/sdr") sensors)"
  raw "ipmitool sdr type 'Power Supply'" ipmitool sdr type "Power Supply"
  raw "ipmitool sdr type 'Power Unit'" ipmitool sdr type "Power Unit"
  raw "ipmitool sdr type Temperature" ipmitool sdr type Temperature
  raw "ipmitool sdr type Fan" ipmitool sdr type Fan
  raw "ipmitool sdr type Current/Voltage" bash -c 'ipmitool sdr type Current; ipmitool sdr type Voltage'
  # --- power / DCMI power capping
  if t ipmitool dcmi power reading >"$WORK/dcmi" 2>&1; then
    note "--- ipmitool dcmi power reading"; grep -E 'Instantaneous|Minimum|Maximum|Average' "$WORK/dcmi" >>"$BODY"
    if t ipmitool dcmi power get_limit >"$WORK/dcmilim" 2>&1; then
      grep -E 'Limit State|Power Limit|Exception' "$WORK/dcmilim" >>"$BODY"
      if grep -E 'Limit State' "$WORK/dcmilim" | grep -viq 'no active'; then
        warn "BMC power cap is ACTIVE - CPUs may be held below full speed"
      fi
    fi
  else
    info "DCMI power reading not supported by this BMC"
  fi
fi

# ------------------------------------------------------- sensors (OS) -----
section "os-sensors"
if have sensors; then
  sensors -u 2>/dev/null | awk '
    /^Adapter:/ { next }
    /^[^ ].*:$/ { lab = $0; sub(/:$/, "", lab); next }
    /^[^ ]/ { chip = $0; next }
    { gsub(/^ +/, ""); split($0, kv, ": "); k = kv[1]; v = kv[2] + 0
      if (k ~ /^temp[0-9]+_input$/) { n = k; sub(/_input/, "", n); cur[chip"/"lab] = v; key[chip"/"lab] = 1 }
      if (k ~ /^temp[0-9]+_crit$/ && v > 0) crit[chip"/"lab] = v
      if (k ~ /^temp[0-9]+_max$/ && v > 0)  hi[chip"/"lab] = v
      if (k ~ /_alarm$/ && v > 0) print "WARN|alarm " k " on " chip "/" lab }
    END { for (s in key) {
            if ((s in crit) && cur[s] >= crit[s]) printf "FAIL|%s at %.0fC >= critical %.0fC\n", s, cur[s], crit[s]
            else if ((s in hi) && cur[s] >= hi[s]) printf "WARN|%s at %.0fC >= high %.0fC\n", s, cur[s], hi[s] } }' >"$WORK/sens.bad"
  while IFS='|' read -r lvl msg; do
    if [ "$lvl" = "FAIL" ]; then fail "$msg"; else warn "$msg"; fi
  done <"$WORK/sens.bad"
  [ -s "$WORK/sens.bad" ] || ok "lm-sensors: no temperatures over high/crit, no alarms"
  raw "sensors" sensors
else
  skip "lm-sensors not installed"
fi

# ------------------------------------------------------- storage ----------
section "storage"
# live disk utilisation from /proc/diskstats over the sample window
awk -v secs="$SAMPLE" 'FNR==NR { r[$3]=$4; rt[$3]=$7; w[$3]=$8; wt[$3]=$11; io[$3]=$13; next }
  ($3 in r) { ops = ($4-r[$3]) + ($8-w[$3]); tms = ($7-rt[$3]) + ($11-wt[$3])
              util = ($13-io[$3]) / (secs*10); aw = (ops > 0) ? tms/ops : 0
              printf "%s %d %.1f %d\n", $3, util, aw, ops/secs }' "$WORK/disk.A" "$WORK/disk.B" >"$WORK/diskrate"
note "--- disk activity over ${SAMPLE}s (device util% await_ms iops)"
while read -r dev util aw iops; do
  [ -e "/sys/block/$dev" ] || continue
  case "$dev" in loop*|ram*|sr*|fd*|zram*) continue ;; esac
  note "      $dev util=${util}% await=${aw}ms iops=$iops"
  if [ "$util" -ge 90 ]; then warn "$dev is ${util}% busy (await ${aw}ms)"; fi
  if [ "$iops" -ge 2 ] && awk -v a="$aw" 'BEGIN{exit !(a > 100)}'; then warn "$dev slow: average I/O latency ${aw}ms"; fi
done <"$WORK/diskrate"

if [ -r /proc/mdstat ] && grep -q '^md' /proc/mdstat; then
  note "--- /proc/mdstat"; cat /proc/mdstat >>"$BODY"
  if grep -Eq '\[[U]*_[U_]*\]|\(F\)' /proc/mdstat; then fail "software RAID (md) array degraded or has failed members"; fi
  grep -Eq 'recovery|resync|reshape' /proc/mdstat && warn "md array rebuilding/resyncing (heavy I/O)"
fi

if [ "$VIRT" != "none" ]; then
  skip "virtualised - SMART not meaningful"
elif ! have smartctl; then
  skip "smartmontools not installed (apt install smartmontools)"
elif [ "$IS_ROOT" -ne 1 ]; then
  skip "SMART needs root"
else
  t smartctl --scan-open 2>/dev/null | grep -v '^#' | sed 's/ *#.*//' >"$WORK/smartscan"
  [ -s "$WORK/smartscan" ] || info "smartctl found no devices (drives behind an unsupported RAID controller? see vendor section)"
  while read -r sdev _ stype _; do
    [ -n "$sdev" ] || continue
    label="$sdev${stype:+ ($stype)}"
    t smartctl -H -A -i ${stype:+-d "$stype"} "$sdev" >"$WORK/smart.out" 2>&1 </dev/null; src=$?
    model=$(awk -F': *' '/^(Device Model|Model Number|Product):/{print $2; exit}' "$WORK/smart.out")
    if grep -Eq 'overall-health.*FAILED|SMART Health Status: *(FAIL|[^O ])' "$WORK/smart.out" || \
       { [ $(( src & 8 )) -ne 0 ] && ! grep -q 'SMART Health Status: OK' "$WORK/smart.out"; }; then
      fail "disk $label ${model}: SMART health FAILED"
    fi
    attrs=$(awk '$2 ~ /^(Reallocated_Sector_Ct|Current_Pending_Sector|Offline_Uncorrectable|Reported_Uncorrect)$/ && $10+0 > 0 { printf "%s=%s ", $2, $10 }' "$WORK/smart.out")
    [ -n "$attrs" ] && warn "disk $label ${model}: $attrs"
    cw=$(awk -F': *' '/^Critical Warning:/{print $2}' "$WORK/smart.out")
    [ -n "$cw" ] && [ "$cw" != "0x00" ] && fail "NVMe $label ${model}: critical warning $cw"
    me=$(awk -F': *' '/^Media and Data Integrity Errors:/{gsub(/,/,"",$2); print $2}' "$WORK/smart.out")
    [ "${me:-0}" -gt 0 ] && warn "NVMe $label ${model}: $me media/data integrity errors"
    pu=$(awk -F': *' '/^Percentage Used:/{gsub(/%/,"",$2); print $2}' "$WORK/smart.out")
    [ "${pu:-0}" -ge 90 ] && warn "NVMe $label ${model}: ${pu}% of rated endurance used"
    gd=$(awk -F': *' '/^Elements in grown defect list:/{print $2}' "$WORK/smart.out")
    [ "${gd:-0}" -gt 0 ] && warn "disk $label ${model}: $gd grown defects"
    note "      checked $label ${model:-?} (smartctl rc=$src)"
  done <"$WORK/smartscan"
fi
if have iostat; then raw "iostat -x (averages since boot)" iostat -x; fi

# ------------------------------------------------------- vendor extras ----
section "vendor-tools"
info "vendor detected: $VENDOR ($SYS_VENDOR) - vendor tools are optional and used only if installed"
ANY_VENDOR_TOOL=0
vcheck() { # file fail_regex warn_regex label
  local f=$1 fre=$2 wre=$3 label=$4 n
  n=$(grep -v '=' "$f" | grep -Eic -- "$fre")
  if [ "$n" -gt 0 ]; then fail "$label: $n critical/failed lines"; grep -v '=' "$f" | grep -Ei -- "$fre" | head -5 | sed 's/^/      /' >>"$BODY"; return; fi
  [ -n "$wre" ] || return
  n=$(grep -v '=' "$f" | grep -Eic -- "$wre")
  if [ "$n" -gt 0 ]; then warn "$label: $n warning lines"; grep -v '=' "$f" | grep -Ei -- "$wre" | head -5 | sed 's/^/      /' >>"$BODY"; fi
}
if [ "$IS_ROOT" -eq 1 ]; then
  # Dell OpenManage Server Administrator
  if have omreport; then
    ANY_VENDOR_TOOL=1
    t omreport chassis >"$WORK/om" 2>&1; note "--- omreport chassis"; cat "$WORK/om" >>"$BODY"
    vcheck "$WORK/om" '^ *Critical *:' '^ *Non-Critical *:' "Dell OMSA chassis"
    raw "omreport chassis pwrsupplies" omreport chassis pwrsupplies
    raw "omreport chassis memory" omreport chassis memory
  fi
  # Dell iDRAC local racadm
  if have racadm; then
    ANY_VENDOR_TOOL=1
    t racadm getsensorinfo >"$WORK/racs" 2>&1; note "--- racadm getsensorinfo (problems only)"
    grep -Ei 'critical|failed|failure|non-recoverable|warning|absent' "$WORK/racs" | grep -vi 'ok ' | head -30 >>"$BODY"
    vcheck "$WORK/racs" '\b(Critical|Failed|Failure|Non-Recoverable)\b' '\bWarning\b' "Dell iDRAC sensors"
    raw "racadm getsel (last 20)" bash -c 'racadm getsel 2>&1 | tail -60'
  fi
  # HPE
  if have hpasmcli; then
    ANY_VENDOR_TOOL=1
    t hpasmcli -s "show server; show health; show powersupply; show dimm; show temp" >"$WORK/hpasm" 2>&1
    note "--- hpasmcli"; cat "$WORK/hpasm" >>"$BODY"
    vcheck "$WORK/hpasm" 'Failed|Not Redundant|Status *: *(Failed|Degraded)' 'Degraded|Caution' "HPE hpasmcli"
  fi
  if have ilorest; then
    ANY_VENDOR_TOOL=1
    t ilorest --nologo serverlogs --selectlog=IML >"$WORK/iml" 2>&1
    note "--- ilorest IML (critical/caution, last 20)"
    grep -Ei 'critical|caution' "$WORK/iml" | tail -20 >>"$BODY"
    vcheck "$WORK/iml" '"?Severity"?[: ]+"?Critical' '"?Severity"?[: ]+"?Caution' "HPE IML"
    t ilorest --nologo logout >/dev/null 2>&1
  fi
  if have ssacli || have hpssacli; then
    ANY_VENDOR_TOOL=1
    SSA=$(command -v ssacli || command -v hpssacli)
    t "$SSA" ctrl all show status >"$WORK/ssa" 2>&1
    t "$SSA" ctrl all show config >>"$WORK/ssa" 2>&1
    note "--- $SSA status/config"; cat "$WORK/ssa" >>"$BODY"
    vcheck "$WORK/ssa" 'Failed|Interim Recovery|Not Redundant|Status: (Failed|Not OK)' 'Predictive Failure|Rebuilding|Recovering|Degraded|Not Configured' "HPE Smart Array"
  fi
  # Broadcom/LSI (also Dell PERC via perccli)
  for tool in storcli64 storcli perccli64 perccli; do
    if have "$tool"; then
      ANY_VENDOR_TOOL=1
      t "$tool" /call show >"$WORK/stor" 2>&1
      t "$tool" /call/vall show >>"$WORK/stor" 2>&1
      t "$tool" /call/eall/sall show >>"$WORK/stor" 2>&1
      note "--- $tool controllers / VDs / PDs"; cat "$WORK/stor" >>"$BODY"
      vcheck "$WORK/stor" '\b(Dgrd|Pdgd|OfLn|UBad|Failed)\b' '\b(Rbld|Rebuild|Predictive)\b' "$tool RAID"
      break
    fi
  done
fi
[ "$ANY_VENDOR_TOOL" -eq 0 ] && skip "no vendor tools installed (omreport/racadm/hpasmcli/ilorest/ssacli/storcli/perccli) - generic checks only"

# ------------------------------------------------------- perf (optional) --
if [ "$DO_PERF" -eq 1 ]; then
  section "perf-profile"
  if [ -s "$WORK/perf.data" ]; then
    raw "perf report (top symbols, ${SAMPLE}s system-wide)" bash -c \
      "perf report -i '$WORK/perf.data' --stdio --no-children --sort comm,dso,sym 2>/dev/null | grep -v '^#' | grep -v '^$' | head -60"
  else
    skip "perf not available or failed (apt install linux-tools-common linux-tools-\$(uname -r))"
  fi
fi

# ------------------------------------------------------- report -----------
case "$WORST" in 0) STATUS=OK ;; 1) STATUS=WARN ;; *) STATUS=FAIL ;; esac
{
  echo "hw_triage.sh v${VERSION} report"
  echo "host:    $HOST"
  echo "date:    $(date -Is)"
  echo "system:  $SYS_VENDOR / $SYS_PRODUCT  serial=$SYS_SERIAL  bios=$BIOS_VER"
  echo "os:      ${OS_NAME:-unknown}  kernel=$(uname -r)  virt=$VIRT"
  echo
  echo "OVERALL: $STATUS   (fail=$NFAIL warn=$NWARN)"
  echo
  if [ "${#FINDINGS[@]}" -gt 0 ]; then
    echo "Findings (FAIL first):"
    printf '  %s\n' "${FINDINGS[@]}" | sort -k1,1 -s | sed 's/^  \[FAIL\]/  [FAIL]/'
  else
    echo "Findings: none"
  fi
  if [ "${#SKIPS[@]}" -gt 0 ]; then
    echo
    echo "Checks skipped / not available:"
    printf '  %s\n' "${SKIPS[@]}"
  fi
  echo
  echo "################################ DETAILS ################################"
  cat "$BODY"
} >"$REPORT"
chmod 0640 "$REPORT" 2>/dev/null

if [ "$QUIET" -eq 0 ]; then
  sed -n '1,/^#\{10,\} DETAILS/p' "$REPORT" | sed '$d'
fi
# Machine-readable last line (parsed by the Ansible role)
echo "HWTRIAGE status=$STATUS fail=$NFAIL warn=$NWARN vendor=$VENDOR virt=$VIRT report=$REPORT"
exit "$WORST"

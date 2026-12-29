#!/usr/bin/env bash
# phone-cpuwatch.sh [minutes] [widen|nowiden] [status-seconds] [miner options...]
# How often does Android take CPUs away from a miner, and how fast / hot / throttled is the phone under load?
# Runs a benchmark on all CPUs (a pool only with pool=URL, which accepts just the user's local stratum): ~/ccminer/ccminer-verus (termux-install.sh) if present, else
# the newest binary built by verus-ref-bench.sh. Samples every 10 s: the foreground/top-app cpusets, the CPUs
# the miner is allowed, the CPU each miner thread last ran on, the screen state (via root, if available).
# Changes are logged with timestamps; a status line every status-seconds (default 300) with the hashrate,
# each CPU's current clock (MHz), the clock caps below the hardware maximum, the CPU temperatures, the hottest
# CPU zone and the active cooling devices; at the end a "thermal:" summary line (kH/s per degree, throttled share).
# "widen" (default) first sets the foreground cpuset to all CPUs ONCE (root) and restores it at the end.
# MODE may be "widen,cap1794" / "nowiden,cap1794": also cap the fast cores' clock (root; restored at the end).
# Extra miner options (e.g. --cpu-priority 1) are passed through. Refuses to run while another ccminer runs.
# SEL check (reviewer 2026-12-24): with VERUS_SEL=N or expectsel=N, every multi-nonce thread must log SEL N ("VerusHash
# 2.3, K nonces per step (SEL N)", or the 2.2 line); otherwise "SEL CHECK FAILED" and exit 1 before the measurement.
# With VERUS_SEL1=N or expectsel1=N, every single-nonce thread (A53 / A55) must log "single-nonce lane code, SEL N" and
# every miner thread must have logged which code it runs (Astra round 4, 2026-12-25).
# expectbuild=SHA (7+ hex) also checks the build stamp termux-install writes after a successful build (ccminer-verus.commit).
# Options of the form VERUS_NAME=value (VERUS_SEL, VERUS_SEL1, VERUS_LANES, VERUS_PRE1) are set in the miner's
# environment instead (variant comparisons with one binary). Option bin=NAME runs ccminer-NAME from the newest
# bench build (~/verus-runs/work-bench-*/bin/, e.g. bin=baseline = the unmodified miner) instead of ~/ccminer.
# WATCH_LITE=1: light monitoring. The normal loop starts ~60 short processes (awk, grep, sort, ...) every 10 s, and
# they compete with the miner for the CPUs. The light loop wakes up once per status-seconds and reads clocks, caps,
# temperatures, cooling devices and the cpuset with shell builtins only (no process except one sleep).
# Its status lines also show the miner's memory (VmRSS) and thread count.
# Both modes take one root snapshot 5 min after the start and one at the end, and report from the difference: CPU
# time per CPU and per process (this script included), interrupts, and each CPU's mean clock (cpufreq time_in_state).
# S8: the M2 cores' own sensor is "mngs-thermal" (APOLLO is the A53s'); logs before PR #48 show APOLLO only. The
# kernel caps the M2 clock from 55 C on mngs-thermal (about 57 C on APOLLO) and releases it at 54 C.
# WATCH_THERMAL=N (1-60): thermal log for a phone that throttles for no visible reason. Read-only, needs root to see
# everything. One shell process (builtins + sleep) records every N seconds, from before the miner starts to the end:
# every thermal zone without a name filter, every active cooling device, the clock limits of each cpufreq policy and the
# clock the fastest cluster really used, battery temperature / status, and every change of a trip point. It also prints
# all settings of the zones (trip points, bound cooling devices, governor) before the start and at the end.
# start=termux|shell (WATCH_LITE=1 only): how the miner is started. "termux": as always, a child of Termux. "shell": as
# from "adb shell": a copy in /data/local/tmp runs as Android's shell user (uid 2000) in adbd's core group, scheduler
# group and oom score, so Android does not treat it as part of an app. Placed there by root before the miner pins its
# threads (moving a process to another core group later drops the pins). Both print which CPUs each thread may use.
# screen=on|off: wake the screen once, or keep it off (the verusProxy watchdog wakes it every 3 min; a loop turns it off
# again). fg=LIST (with nowiden): set the foreground core group to LIST for the run, e.g. fg=0-2,4-7 = a stock S8.
set -u
MIN="${1:-120}"; MODE="${2:-widen}"; CAPMHZ=""
# MODE may carry ",capNNNN": cap the fast cores (all CPUs above the slowest cluster) at NNNN MHz (root)
CAPTOP=0; LOWCAP=""; LOWON=0; LOWOFF=0
# ",caplowNNNN": cap only the slowest cluster (the S8's A53s) at NNNN MHz. ",caplowNNNN:A:B": A seconds capped, then B
# seconds at full clock, repeated (an average between two clock steps). A root loop of its own holds this cap and
# writes the hardware maximum back when the run ends, when this script dies for any reason, or after MIN + 10 min.
case "$MODE" in *,caplow*) LOWCAP="${MODE##*,caplow}"; MODE="${MODE%%,*}"
	case "$LOWCAP" in *:*:*) LOWOFF="${LOWCAP##*:}"; LOWON="${LOWCAP%:*}"; LOWON="${LOWON#*:}"; LOWCAP="${LOWCAP%%:*}";; esac
	case "$LOWCAP$LOWON$LOWOFF" in *[!0-9]*) echo "bad caplow value"; exit 2;; esac
	[ -n "$LOWCAP" ] && [ -n "$LOWON" ] && [ -n "$LOWOFF" ] && [ "$LOWON" -le 30 ] && [ "$LOWOFF" -le 30 ] || { echo "bad caplow value"; exit 2; };;
esac
case "$MODE" in *,captop*) CAPMHZ="${MODE##*,captop}"; MODE="${MODE%%,*}"; CAPTOP=1;; *,capmid*) CAPMHZ="${MODE##*,capmid}"; MODE="${MODE%%,*}"; CAPTOP=2;; *,cap*) CAPMHZ="${MODE##*,cap}"; MODE="${MODE%%,*}";; esac
# ",capmidNNNN": cap only the middle cluster(s) (e.g. the S20's A76: at full clock it halves the A55s' throughput)
# ",captopNNNN": cap only the fastest cluster (highest cpuinfo_max_freq), e.g. the S10's Mongoose M4
case "$CAPMHZ" in *[!0-9]*) echo "bad cap value $CAPMHZ"; exit 2;; esac
 STS="${3:-300}"; shift $(( $# < 3 ? $# : 3 ))
case "$STS" in ''|*[!0-9]*|0) STS=300;; esac
case "$MIN" in ''|*[!0-9]*) echo "minutes must be a number"; exit 2;; esac
MOPTS=(); WANTBIN=""; EXPECTSEL=""; EXPECTSEL1=""; EXPECTBUILD=""
POOL=""; WORKER=""; STUNE=0; LITE=0; THERM=0; START=""; SCREEN=""; FGSET=""
for o in "$@"; do
	case "$o" in
		VERUS_SELMAP=*)
			case "${o#*=}" in ''|*[!0-9a-fA-F:=,]*) echo "bad value in $o"; exit 2;; esac; export "$o";;
		VERUS_KEYPICK=pack) export "$o";;   # one packed block, no startup probe
		VERUS_SEL=*|VERUS_SEL1=*|VERUS_LANES=*|VERUS_PRE1=*|VERUS_X3=*|VERUS_SORT=*|VERUS_V23=*|VERUS_EXACT_TARGET=*|VERUS_KEYPICK=*)
			case "${o#*=}" in ''|*[!0-9]*) echo "bad value in $o"; exit 2;; esac; export "$o";;
		VERUS_PIN=*)   # miner thread i on the i-th listed CPU, e.g. VERUS_PIN=0,1,2,3,4,6,7 with -t 7
			case "${o#*=}" in ''|*[!0-9,]*) echo "bad value in $o"; exit 2;; esac; export "$o";;
		VERUS_X4=*|VERUS_X5=*)   # 0, 1, or 0xMASK (four or five lanes on those CPUs only)
			case "${o#*=}" in 0|1|0x[0-9a-fA-F]|0x[0-9a-fA-F][0-9a-fA-F]) export "$o";; *) echo "bad value in $o"; exit 2;; esac;;
		start=termux|start=shell) START=${o#*=};;
		screen=on|screen=off) SCREEN=${o#*=};;
		fg=*) case "${o#*=}" in ''|*[!0-9,-]*) echo "bad value in $o"; exit 2;; esac; FGSET=${o#*=};;
		WATCH_LITE=[01]) LITE=${o#*=};;
		WATCH_THERMAL=[1-9]|WATCH_THERMAL=[1-5][0-9]|WATCH_THERMAL=60) THERM=${o#*=};;
		stune) STUNE=1;;   # apply the scheduler settings of github.com/iSonik/S9-Tweak- (root; restored at the end)
		pool=*) # a real pool session on a local-network stratum, only at the user's explicit request
			# only a stratum on the local network (private IPv4 address): test phones never mine on a public pool
			case "${o#pool=}" in
				stratum+tcp://192.168.[0-9]*:[0-9]*|stratum+tcp://10.[0-9]*:[0-9]*|stratum+tcp://172.1[6-9].[0-9]*:[0-9]*|stratum+tcp://172.2[0-9].[0-9]*:[0-9]*|stratum+tcp://172.3[01].[0-9]*:[0-9]*) POOL="${o#pool=}";;
				*) echo "pool not allowed (local network addresses only): ${o#pool=}"; exit 2;;
			esac;;
		worker=*) case "${o#worker=}" in ''|*[!A-Za-z0-9.]*) echo "bad worker name"; exit 2;; esac; WORKER="${o#worker=}";;
		bin=*) case "${o#bin=}" in ''|*[!a-z0-9-]*) echo "bad binary name in $o"; exit 2;; esac; WANTBIN="${o#bin=}";;
		expectsel=*) case "${o#*=}" in ''|*[!0-9]*) echo "bad value in $o"; exit 2;; esac; EXPECTSEL="${o#*=}";;
		expectsel1=*) case "${o#*=}" in ''|*[!0-9]*) echo "bad value in $o"; exit 2;; esac; EXPECTSEL1="${o#*=}";;
		expectbuild=*) case "${o#*=}" in [0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f]*) ;; *) echo "bad value in $o"; exit 2;; esac
			case "${o#*=}" in *[!0-9a-f]*) echo "bad value in $o"; exit 2;; esac; EXPECTBUILD="${o#*=}";;
		*) MOPTS+=("$o");;
	esac
done
set -- ${MOPTS[@]+"${MOPTS[@]}"}
[ -z "$START$SCREEN$FGSET" ] || { [ $LITE = 1 ] && [ -z "$POOL" ]; } || { echo "start= / screen= / fg= need WATCH_LITE=1 and no pool"; exit 2; }
[ -z "$FGSET" ] || [ "$MODE" = nowiden ] || { echo "fg= needs nowiden"; exit 2; }
F=/dev/cpuset/foreground/cpus
SU=""
for s in /system/bin/su /system/xbin/su /sbin/su /debug_ramdisk/su /data/adb/magisk/su; do [ -x "$s" ] && { SU=$s; break; }; done
other_miner() { local p; for p in /proc/[0-9]*; do case "$(cat "$p/comm" 2>/dev/null)" in ccminer*) echo "${p#/proc/}"; return 0;; esac; done; return 1; }
# verusProxy's watchdog (~/.termux/boot/verusproxy-setup, lock ~/.verusproxy/boot.lock) keeps the phone's miner running.
# It checks every 60 s for a job under ~/verus-runs/, then stops the miner, writes ~/.verusproxy/miner.paused and
# starts the miner again after the job. So with a live watchdog, wait for it (up to 180 s) instead of failing.
VPW=/data/data/com.termux/files/home/.verusproxy
if op=$(other_miner); then
	wd=$(cat "$VPW/boot.lock/pid" 2>/dev/null)
	if [ -n "$wd" ] && kill -0 "$wd" 2>/dev/null; then
		echo "$(date '+%F %T') ccminer pid $op runs under the verusProxy watchdog (pid $wd): waiting for it to pause the miner"
		for i in $(seq 36); do sleep 5; op=$(other_miner) || break; done
		[ -f "$VPW/miner.paused" ] && echo "$(date '+%F %T') watchdog paused the miner ($VPW/miner.paused); it restarts it after this job"
	fi
fi
if op=$(other_miner); then
	echo "another ccminer is running (pid $op: $(tr '\0' ' ' < /proc/$op/cmdline | cut -c1-80)); stop it first"; exit 1
fi
BIN=""
if [ -n "$WANTBIN" ] && [ -x "$HOME/ccminer-test/ccminer-$WANTBIN" ]; then BIN="$HOME/ccminer-test/ccminer-$WANTBIN"   # termux-install --test-dir
elif [ -n "$WANTBIN" ] && [ -x "$HOME/ccminer/ccminer-$WANTBIN" ]; then BIN="$HOME/ccminer/ccminer-$WANTBIN"   # e.g. bin=verus-zipmix (termux-install --zipmix)
elif [ -n "$WANTBIN" ]; then
	BIN=$(ls -t "$HOME"/verus-runs/work-bench-*/bin/ccminer-"$WANTBIN" 2>/dev/null | head -1)
	[ -x "${BIN:-}" ] || { echo "no bench build ccminer-$WANTBIN found under ~/verus-runs (run a bench job with -v $WANTBIN)"; exit 1; }
fi
[ -n "$BIN" ] || { [ -x "$HOME/ccminer/ccminer-verus" ] && BIN="$HOME/ccminer/ccminer-verus"; }
[ -n "$BIN" ] || BIN=$(ls -t "$HOME"/verus-runs/work-bench-*/bin/ccminer-x2percorep-jt4 2>/dev/null | head -1)
[ -n "$BIN" ] || BIN=$(ls -t "$HOME"/verus-runs/work-bench-*/bin/ccminer-x2percorep 2>/dev/null | head -1)
[ -x "${BIN:-}" ] || { echo "no benchmark binary found under ~/verus-runs (run a bench job first)"; exit 1; }
# run a private copy: verusProxy's watchdog kills every process started as its own miner path (~/ccminer/ccminer-verus)
# while a job runs, and that would end the benchmark after its first minute
if [ "$BIN" = "$HOME/ccminer/ccminer-verus" ]; then
	mkdir -p "$HOME/verus-runs/cpuwatch-bin" && cp -f "$BIN" "$HOME/verus-runs/cpuwatch-bin/ccminer-verus" && BIN="$HOME/verus-runs/cpuwatch-bin/ccminer-verus"
fi
NCPU=$(grep -c ^processor /proc/cpuinfo); ALL=$(cat /sys/devices/system/cpu/present 2>/dev/null || echo "0-$((NCPU-1))")
ts() { date '+%F %T'; }
C=/sys/devices/system/cpu
# CPU time each miner thread got since the previous call, as "lastcpu:percent of one core", busiest first.
# A worker pinned to a core that shows ~50% is being held back by the kernel (idle injection, core sparing).
TL_PREV="$HOME/verus-runs/.tload"; rm -f "$TL_PREV" "$TL_PREV.t"
tload() {
	local now cur TL_T; now=$(date +%s); TL_T=$(cat "$TL_PREV.t" 2>/dev/null || echo 0); cur=$(for f in /proc/$MP/task/*/stat; do awk '{n = split($0, a, ") "); split(a[n], b, " "); print $1, b[37], b[12] + b[13]}' "$f" 2>/dev/null; done)
	if [ -f "$TL_PREV" ] && [ "$TL_T" -gt 0 ] && [ "$now" -gt "$TL_T" ]; then
		echo "$cur" | awk -v dt=$((now - TL_T)) -v hz="$(getconf CLK_TCK 2>/dev/null || echo 100)" 'NR == FNR { p[$1] = $3; next } ($1 in p) { printf "%s:%.0f\n", $2, 100 * ($3 - p[$1]) / hz / dt }' "$TL_PREV" - | sort -t: -k2,2nr | head -10 | tr '\n' ' '
	fi
	echo "$cur" > "$TL_PREV"; echo "$now" > "$TL_PREV.t"
}

# battery power in mW (|current| x voltage): only the battery's share; reads ~0 while a charger feeds the phone directly
pwr() { local b=/sys/class/power_supply/battery i v; i=$(cat $b/current_now 2>/dev/null); v=$(cat $b/voltage_now 2>/dev/null)
	[ -n "$i" ] && [ -n "$v" ] || { echo ""; return; }; awk -v i="$i" -v v="$v" 'BEGIN { if (i < 0) i = -i; if (v > 100000) v /= 1000; if (i > 20000) i /= 1000; printf "%d", i * v / 1000 }'; }   # uA or mA, uV or mV
freqs() { local o="" c; for c in $C/cpu[0-9]*; do o="$o $(( $(cat $c/cpufreq/scaling_cur_freq 2>/dev/null || echo 0) / 1000 ))"; done; echo "${o# }"; }
caps() { local o="" c mx sm; for c in $C/cpu[0-9]*; do mx=$(cat $c/cpufreq/cpuinfo_max_freq 2>/dev/null); sm=$(cat $c/cpufreq/scaling_max_freq 2>/dev/null)
	[ -n "$mx" ] && [ -n "$sm" ] && [ "$sm" -lt "$mx" ] && o="$o ${c##*/}:$((sm/1000))/$((mx/1000))"; done; echo "${o# }"; }
temps() { local o="" z t v n=0; for z in /sys/class/thermal/thermal_zone*; do t=$(cat $z/type 2>/dev/null); v=$(cat $z/temp 2>/dev/null)
	case "$t" in *[Cc][Pp][Uu]*|*[Bb][Ii][Gg]*|*[Ll][Ii][Tt][Tt][Ll][Ee]*|*[Mm][Ii][Dd]*|*AP*|*ap_*|*soc*|*SOC*|*MNGS*|*mngs*|*[Mm][Oo][Nn][Gg]*|*ATLAS*) ;; *) continue;; esac
	[ -n "$v" ] || continue; [ "$v" -gt 1000 ] && v=$((v/1000)); o="$o $t=${v}C"; n=$((n+1)); [ $n -ge 6 ] && break; done; echo "${o# }"; }
# hottest CPU-type thermal zone in whole degrees C (empty if none readable)
tmax() { temps | tr ' ' '\n' | sed -n 's/.*=\([0-9-]*\)C$/\1/p' | sort -n | tail -1; }
# cooling devices that are active (cur_state > 0), as "type:cur/max"; thermal throttling shows up here and in caps
cooling() { local o="" d c; for d in /sys/class/thermal/cooling_device*; do c=$(cat $d/cur_state 2>/dev/null); [ -n "$c" ] && [ "$c" -gt 0 ] 2>/dev/null || continue
	o="$o $(cat $d/type 2>/dev/null):$c/$(cat $d/max_state 2>/dev/null)"; done; echo "${o# }"; }
screen() { [ -n "$SU" ] || { echo "?"; return; }
	timeout 10 "$SU" -c "/system/bin/dumpsys power" </dev/null 2>/dev/null | grep -m1 -oE 'mWakefulness=[A-Za-z]+' | cut -d= -f2; }
# --- CPU time snapshots: who used the CPUs between two moments (root sees all processes; without root only our own)
SNAP="$HOME/verus-runs/.cpusnap"; rm -f "$SNAP".[12]
SNAPCMD='echo @uptime; cat /proc/uptime; echo @stat; grep "^cpu[0-9]" /proc/stat; echo @irq; cat /proc/interrupts; for c in /sys/devices/system/cpu/cpu[0-9]*; do echo "@freq ${c##*/}"; cat $c/cpufreq/stats/time_in_state; done; echo @proc; cat /proc/[0-9]*/stat'
snap() { # 1|2
	if [ -n "$SU" ]; then timeout 20 "$SU" -c "$SNAPCMD" </dev/null > "$SNAP.$1" 2>/dev/null
	else sh -c "$SNAPCMD" </dev/null > "$SNAP.$1" 2>/dev/null; fi; }
snap_report() {
	[ -s "$SNAP.1" ] && [ -s "$SNAP.2" ] || { echo "$(ts) cpu time report: n/a (needs a run of more than 5 min)"; return; }
	echo "$(ts) cpu time report, from 5 min after the start to the end (percent of one CPU):"
	awk -v self=$$ -v hz="$(getconf CLK_TCK 2>/dev/null || echo 100)" -v lite="$LITE" '
		FNR == 1 { fi++ }
		/^@/ { sec = $1; cpu = $2; next }
		sec == "@uptime" { up[fi] = $1; next }
		sec == "@stat" { if (fi == 2 && !($1 in cs)) { cs[$1] = 1; cn[++nc] = $1 }; for (i = 2; i <= 8; i++) st[fi, $1, i] = $i; next }
		sec == "@freq" { if ($1 + 0 > 0) { if (fi == 1) f0[cpu, $1] = $2; else { d = $2 - f0[cpu, $1]; ft[cpu] += d; fs[cpu] += d * $1 } } next }
		sec == "@irq" { if ($1 !~ /:$/) { ncol = NF; next }
			for (i = 2; i <= ncol + 1 && i <= NF; i++) { if ($i !~ /^[0-9]+$/) break
				if (fi == 1) q[$1, i] = $i; else { d = $i - q[$1, i]; qt[i] += d; if (i == 2) { q0[$1] = d; qn[$1] = $(ncol + 2) " " $NF } } } next }
		sec == "@proc" { a = index($0, "("); b = match($0, /\)[^)]*$/); if (!a || !b) next
			nm = substr($0, a + 1, b - a - 1); n = split(substr($0, b + 2), r, " "); if (n < 20) next
			k = $1 + 0 SUBSEP r[20]; o = r[12] + r[13]; c = r[14] + r[15]
			if (fi == 1) { po[k] = o; pc[k] = c } else { dn[++np] = nm; dp[np] = $1 + 0; d1[np] = o - po[k]; d2[np] = c - pc[k] } }
		END {
			w = up[2] - up[1]; if (w <= 0) { print "  n/a"; exit }
			printf "  window %.0f s\n", w
			for (j = 1; j <= nc; j++) { c = cn[j]; for (i = 2; i <= 8; i++) v[i] = (st[2, c, i] - st[1, c, i]) / hz / w * 100
				printf "  %s: user %.1f system %.1f irq %.1f softirq %.1f iowait %.1f idle %.1f | interrupts %.0f/s | mean clock %s\n", c, v[2] + v[3], v[4], v[7], v[8], v[6], v[5], qt[substr(c, 4) + 2] / w, (ft[c] > 0 ? sprintf("%.0f MHz", fs[c] / ft[c] / 1000) : "n/a") }
			for (i = 1; i <= np; i++) if (dp[i] == self) printf "  monitoring (this script + its commands, %s): %.2f%% of one CPU\n", (lite ? "WATCH_LITE" : "normal"), (d1[i] + d2[i]) / hz / w * 100
			printf "  top processes (own time + time of finished child processes):"
			for (t = 1; t <= 16; t++) { m = 0; for (i = 1; i <= np; i++) if (!(i in u) && (!m || d1[i] + d2[i] > d1[m] + d2[m])) m = i
				if (!m || d1[m] + d2[m] <= 0) break; u[m] = 1; printf "%s %s%s %.2f+%.2f", (t > 1 ? "," : ""), dn[m], (dp[m] == self ? " [this script]" : ""), d1[m] / hz / w * 100, d2[m] / hz / w * 100 }
			printf "\n  top interrupts on cpu0 (per second):"
			for (t = 1; t <= 6; t++) { m = ""; for (i in q0) if (!(i in uq) && (m == "" || q0[i] > q0[m])) m = i
				if (m == "" || q0[m] <= 0) break; uq[m] = 1; printf "%s %s %s %.0f", (t > 1 ? "," : ""), m, qn[m], q0[m] / w }
			printf "\n" }' "$SNAP.1" "$SNAP.2"
	rm -f "$SNAP".[12]
}
# --- light sampling: shell builtins only, results in the variables L_*
L_ZONES=(); L_ZNAMES=()
lite_init() { local z t; for z in /sys/class/thermal/thermal_zone*; do t=""; read -r t < "$z/type"; [ -n "$t" ] || continue
	case "$t" in *[Cc][Pp][Uu]*|*[Bb][Ii][Gg]*|*[Ll][Ii][Tt][Tt][Ll][Ee]*|*[Mm][Ii][Dd]*|*AP*|*ap_*|*soc*|*SOC*|*MNGS*|*mngs*|*[Mm][Oo][Nn][Gg]*|*ATLAS*) ;; *) continue;; esac
	L_ZONES+=("$z/temp"); L_ZNAMES+=("$t"); [ ${#L_ZONES[@]} -ge 6 ] && break; done; } 2>/dev/null
lite_sample() {
	local c v mx i m x
	L_MHZ=""; L_CAPS=""; L_TEMPS=""; L_TMAX=""; L_COOL=""; L_FG=""; L_AL=""; L_RSS=""; L_THR=""
	for c in "$C"/cpu[0-9]*; do
		v=0; read -r v < "$c/cpufreq/scaling_cur_freq"; L_MHZ="$L_MHZ $((v / 1000))"
		mx=""; v=""; read -r mx < "$c/cpufreq/cpuinfo_max_freq"; read -r v < "$c/cpufreq/scaling_max_freq"
		[ -n "$mx" ] && [ -n "$v" ] && [ "$v" -lt "$mx" ] && L_CAPS="$L_CAPS ${c##*/}:$((v / 1000))/$((mx / 1000))"
	done
	for i in ${L_ZONES[@]+"${!L_ZONES[@]}"}; do v=""; read -r v < "${L_ZONES[$i]}"; [ -n "$v" ] || continue
		[ "$v" -gt 1000 ] && v=$((v / 1000)); L_TEMPS="$L_TEMPS ${L_ZNAMES[$i]}=${v}C"; { [ -z "$L_TMAX" ] || [ "$v" -gt "$L_TMAX" ]; } && L_TMAX=$v; done
	for c in /sys/class/thermal/cooling_device*; do v=""; read -r v < "$c/cur_state"; [ -n "$v" ] && [ "$v" -gt 0 ] || continue
		m=""; x=""; read -r x < "$c/type"; read -r m < "$c/max_state"; L_COOL="$L_COOL $x:$v/$m"; done
	read -r L_FG < "$F"
	while read -r i v; do case "$i" in VmRSS:) L_RSS=${v%% *};; Threads:) L_THR=$v;; Cpus_allowed_list:) L_AL=$v; break;; esac; done < "/proc/$MP/status"
	L_MHZ=${L_MHZ# }; L_CAPS=${L_CAPS# }; L_TEMPS=${L_TEMPS# }; L_COOL=${L_COOL# }
} 2>/dev/null
# --- WATCH_THERMAL: both parts run in Android's sh as root (or our own sh without root) and only read
THLOG="$HOME/verus-runs/.thermal"; rm -f "$THLOG" "$THLOG.stop"
THINFO='
cd /sys/class/thermal || exit
for z in thermal_zone*; do
	echo "  $z:"
	for f in $z/*; do [ -f $f ] || continue; case $f in */uevent|*/emul_temp) continue;; esac
		v=$(cat $f 2>/dev/null) && echo "${f##*/}=$v"; done | tr "\n" " " | cut -c1-1500 | sed "s/^/    /"; echo
	for l in $z/cdev[0-9]*; do [ -d $l ] && echo "    ${l##*/} -> $(cat $l/type) trip $(cat ${l}_trip_point 2>/dev/null) weight $(cat ${l}_weight 2>/dev/null)"; done
done
for d in cooling_device*; do echo "  $d: $(cat $d/type) $(cat $d/cur_state)/$(cat $d/max_state)"; done
for p in /sys/devices/system/cpu/cpufreq/policy*; do echo "  ${p##*/}: cpus $(cat $p/related_cpus) gov $(cat $p/scaling_governor) limits $(cat $p/scaling_min_freq)-$(cat $p/scaling_max_freq) of $(cat $p/cpuinfo_min_freq)-$(cat $p/cpuinfo_max_freq)"; done
for f in /sys/power/cpufreq_max_limit /sys/power/cpufreq_min_limit /sys/class/power_supply/battery/siop_level; do [ -r $f ] && echo "  $f=$(cat $f)"; done
for f in /sys/class/hwmon/hwmon*/temp*_input; do [ -r $f ] && echo "  $f ($(cat ${f%/*}/name))=$(cat $f)"; done
echo "  battery: $(for f in temp temp_adc temp_ambient status health online charge_type current_now voltage_now; do [ -r /sys/class/power_supply/battery/$f ] && echo "$f=$(cat /sys/class/power_supply/battery/$f)"; done | tr "\n" " ")"
echo "  thermal processes: $(ps -A 2>/dev/null | grep -iE "therm|siop|ssrm" | tr -s " " | cut -c1-90 | tr "\n" ";")"
echo "  properties: $(getprop 2>/dev/null | grep -iE "therm|siop|ssrm" | tr "\n" " " | cut -c1-600)"
echo "  kernel log:"; dmesg 2>/dev/null | grep -iE "therm|tmu|throttl|siop" | tail -25 | cut -c1-180 | sed "s/^/    /"
'
# $1 = start (epoch s), $2 = step (s), $3 = longest run (s), $4 = stop file. No process per sample except sleep.
THLOOP='
t0=$1; st=$2; mx=$3; stop=$4; s0=$SECONDS; T=/sys/class/thermal; P=""; hi=0
for p in /sys/devices/system/cpu/cpufreq/policy*; do m=0; read -r m < $p/cpuinfo_max_freq; [ "$m" -ge "$hi" ] && { hi=$m; P=$p; }; done
otr=""; ots=""; n=0
while [ ! -e "$stop" ] && [ $((SECONDS - s0)) -lt $mx ]; do
	z=""; tr=""; for d in $T/thermal_zone*; do y="?"; v="?"; read -r y < $d/type; read -r v < $d/temp; z="$z $y=$v"
		for f in $d/trip_point_*_temp; do v=""; read -r v < $f && { i=${f##*trip_point_}; tr="$tr $y.${i%_temp}=$v"; }; done; done
	c=""; for d in $T/cooling_device*; do v=0; read -r v < $d/cur_state; [ "$v" -gt 0 ] && { y=""; read -r y < $d/type; c="$c $y:$v"; }; done
	l=""; for p in /sys/devices/system/cpu/cpufreq/policy*; do a="?"; b="?"; read -r a < $p/scaling_cur_freq; read -r b < $p/scaling_max_freq; l="$l ${p##*/policy}:${a%000}/${b%000}"; done
	b=""; for f in temp status siop_level; do v=""; read -r v < /sys/class/power_supply/battery/$f; b="$b $f=$v"; done
	ts=""; r=""; while read -r a v; do ts="$ts $a:$v"; for o in $ots; do [ "${o%%:*}" = "$a" ] && [ "$v" -gt "${o##*:}" ] && r="$r ${a%000}:$((v - ${o##*:}))"; done; done < $P/stats/time_in_state
	ots=$ts
	[ "$tr" != "$otr" ] && { echo "$((t0 + SECONDS - s0)) TRIPS$tr"; otr=$tr; }
	echo "$((t0 + SECONDS - s0)) |$z | cur/limit$l | fast cluster MHz:ticks$r | cooling${c:- none} | battery$b"
	n=$((n + 1)); w=$((s0 + n * st - SECONDS)); [ $w -gt 0 ] && sleep $w
done
'
therm_root() { if [ -n "$SU" ]; then "$SU" -c "$1" </dev/null 2>/dev/null; else sh -c "$1" </dev/null 2>/dev/null; fi; }
therm_info() { echo "$(ts) thermal settings, $1 ($([ -n "$SU" ] && echo root || echo "no root, may be incomplete")):"; therm_root "$THINFO"; }
therm_start() { therm_root "set -- $(date +%s) $THERM $((MIN * 60 + 120)) $THLOG.stop; $THLOOP" > "$THLOG" & }
therm_report() { local t r; touch "$THLOG.stop"; echo "$(ts) thermal log, one line every $THERM s (temperatures in the unit of the kernel):"
	while read -r t r; do printf '%(%T)T %s\n' "$t" "$r"; done < "$THLOG"; therm_info "end"; }
ORIG=$(cat "$F" 2>/dev/null)
echo "$(ts) binary $BIN; extra options: ${*:-none}"
echo "$(ts) binary sha256 $(sha256sum "$BIN" 2>/dev/null | cut -c1-64), mtime $(date -r "$BIN" "+%F %T" 2>/dev/null)"
T_IDLE=$(tmax)
echo "$(ts) idle: MHz $(freqs) | caps $(c=$(caps); echo "${c:-none}") | $(temps) | max ${T_IDLE:-?}C | cooling $(c=$(cooling); echo "${c:-none}")"
echo "$(ts) cpus present $ALL; foreground=$ORIG top-app=$(cat /dev/cpuset/top-app/cpus 2>/dev/null) background=$(cat /dev/cpuset/background/cpus 2>/dev/null); su=${SU:-none}; screen=$(screen)"
[ -n "$SU" ] && echo "$(ts) clock limits read as root:$(timeout 15 "$SU" -c 'for p in /sys/devices/system/cpu/cpufreq/policy*; do echo " ${p##*/} $(cat $p/scaling_max_freq) of $(cat $p/cpuinfo_max_freq)"; done' </dev/null 2>/dev/null | tr '\n' ';')"
if [ "$MODE" = widen ]; then
	[ -n "$SU" ] || { echo "widen needs root (Android su)"; exit 1; }
	timeout 15 "$SU" -c "echo $ALL > $F" </dev/null && echo "$(ts) foreground cpuset set ONCE to $(cat $F) (no repeat loop)"
fi
[ -z "$START$SCREEN$FGSET" ] || [ -n "$SU" ] || { echo "start= / screen= / fg= need root (Android su)"; exit 1; }
# --- start=shell / screen= / fg=
SHD=/data/local/tmp/verus-start; SCRSTOP="$HOME/verus-runs/.screen.stop"; RP=""
shell_prep() { # copy the miner and the Termux libraries it needs to where the shell user can read them
	local re q=("$BIN") files=("$BIN") i=0 n; re=$(command -v readelf || command -v llvm-readelf) || { echo "start=shell: no readelf"; exit 1; }
	while [ $i -lt ${#q[@]} ]; do
		for n in $("$re" -d "${q[$i]}" 2>/dev/null | sed -n 's/.*(\{0,1\}NEEDED)\{0,1\}.*\[\(.*\)\].*/\1/p'); do
			[ -f "$PREFIX/lib/$n" ] || continue; case " ${q[*]} " in *" $PREFIX/lib/$n "*) continue;; esac; q+=("$PREFIX/lib/$n"); files+=("$PREFIX/lib/$n"); done
		i=$((i + 1)); done
	{ echo '#!/system/bin/sh'; echo 'PATH=/system/bin; export PATH'; echo "cd $SHD || exit 1; echo \$\$ > pid; i=0"
	  echo 'while [ ! -e go ]; do i=$((i + 1)); [ $i -gt 150 ] && exit 1; sleep 0.2; done'
	  echo "unset LD_PRELOAD; export LD_LIBRARY_PATH=$SHD HOME=$SHD"
	  env | grep -E '^VERUS_(SEL|SEL1|LANES|PRE1|X3|X4|X5|SELMAP|SORT|V23|KEYPICK|PIN|EXACT_TARGET)=' | sed 's/^/export /'
	  echo "exec ./ccminer-verus -a verus --benchmark -t $NCPU --no-color $*"; } > "$HOME/verus-runs/.shell-run.sh"
	timeout 60 "$SU" -c "rm -rf $SHD && mkdir $SHD && cp -L ${files[*]} $SHD/ && { [ -f $SHD/ccminer-verus ] || mv $SHD/${BIN##*/} $SHD/ccminer-verus; } && cp $HOME/verus-runs/.shell-run.sh $SHD/run.sh && chown -R 2000:2000 $SHD && chmod -R 755 $SHD" </dev/null || { echo "start=shell: copying to $SHD failed"; exit 1; }
	echo "$(ts) start=shell: $((${#files[@]} - 1)) Termux libraries copied next to the miner in $SHD"
}
# as root, before the miner starts: put it where an ADB shell's children live, then let it go
SHPLACE='
cd '$SHD' || exit 1; i=0; while [ ! -s pid ]; do i=$((i + 1)); [ $i -gt 100 ] && { echo "no pid"; exit 1; }; sleep 0.1; done
p=$(cat pid); PATH=$PATH:/system/bin; a=$(pidof adbd | cut -d" " -f1); [ -n "$a" ] || { echo "adbd is not running"; exit 1; }
g=$(sed -n "s/^[0-9]*:cpuset://p" /proc/$a/cgroup); echo $p > /dev/cpuset$g/tasks || { echo "cannot move pid $p to group $g"; exit 1; }
b=$(sed -n "s/^[0-9]*:schedtune://p" /proc/$a/cgroup); [ -n "$b" ] && echo $p > /dev/stune$b/tasks
cat /proc/$a/oom_score_adj > /proc/$p/oom_score_adj
echo "adbd:  $(tr "\n" " " < /proc/$a/cgroup)"; echo "miner: $(tr "\n" " " < /proc/$p/cgroup)"; : > go
'
shell_place() { local o; o=$(timeout 30 "$SU" -c "$SHPLACE" </dev/null 2>&1) || { echo "start=shell failed: $o; miner log: $(tail -n 3 "$LOG")"; exit 1; }
	echo "$o" | sed "s/^/$(ts) start=shell groups of /"; RP=$("$SU" -c "cat $SHD/pid" </dev/null); case "$RP" in ''|*[!0-9]*) echo "start=shell: no pid"; exit 1;; esac; }
shell_stop() { [ "$START" = shell ] || return 0
	timeout 20 "$SU" -c "p=${RP:-0}; case \"\$(cat /proc/\$p/comm 2>/dev/null)\" in ccminer*) kill \$p; sleep 1;; esac; rm -rf $SHD" </dev/null; }
# one line per status, the same work for both ways of starting: groups, screen, and the CPUs each thread may use.
# "own cores" = how many of the CPUs have a thread pinned to them; below the CPU count, a miner thread lost its core.
start_sample() {
	local o; o=$(timeout 15 "$SU" -c "p=$RP; echo \"@ \$(sed -n 's/^Cpus_allowed_list:[^0-9]*//p' /proc/\$p/status) \$(cat /proc/\$p/cpuset) \$(timeout 5 /system/bin/dumpsys power | sed -n 's/^ *mWakefulness=//p' | head -n 1)\"; for t in /proc/\$p/task/*; do echo \"\$(sed -n 's/^Cpus_allowed_list:[^0-9]*//p' \$t/status) \$(sed 's/.*) //' \$t/stat | cut -d' ' -f37)\"; done" </dev/null 2>/dev/null)
	L_AL=$(echo "$o" | awk '$1 == "@" {print $2}')
	L_ST=$(echo "$o" | awk -v n="$NCPU" '$1 == "@" { g = $3; w = $4; next } $1 ~ /^[0-9]+$/ { own[$1]++; if ($1 != $2) off++; next } { r = r " " $1 "@" $2 }
		END { c = 0; for (i in own) c++; printf "group %s, screen %s, own cores %d/%d%s, other threads (allowed@last):%s", g, w, c, n, (off ? ", OFF THEIR CORE " off : ""), r }')
}
# keep the screen off: a root loop looks at the panel every 2 s (one small file) and presses "sleep" only when it is lit
SCRLOOP='
PATH=$PATH:/system/bin   # the job runner has only Termux programs on its PATH
p=$1; stop=$2; mx=$3; s0=$SECONDS; n=0; t=0; trap "" HUP; f=""
for x in /sys/class/backlight/panel/brightness /sys/class/backlight/*/brightness; do [ -r $x ] && { f=$x; break; }; done
input keyevent 223; sleep 3; read -r off < $f
while [ ! -e "$stop" ] && [ -d "/proc/$p" ] && [ $((SECONDS - s0)) -lt $mx ]; do
	read -r b < $f; t=$((t + 1)); [ "$b" != "$off" ] && { n=$((n + 1)); input keyevent 223; }; sleep 2
done
echo "$n $t $f $off" > "$stop.n"; input keyevent 224
'
screen_start() { [ -n "$SCREEN" ] || return 0
	if [ "$SCREEN" = on ]; then timeout 15 "$SU" -c "PATH=/system/bin input keyevent 224" </dev/null; else
		rm -f "$SCRSTOP" "$SCRSTOP.n"; "$SU" -c "set -- $$ $SCRSTOP $((MIN * 60 + 600)); $SCRLOOP" </dev/null >/dev/null 2>&1 &
		sleep 5; fi; }
screen_stop() { [ "$SCREEN" = off ] && [ ! -e "$SCRSTOP" ] || return 0; touch "$SCRSTOP"; sleep 4
	echo "$(ts) screen kept off; turned off again (times, looks, file, off value): $("$SU" -c "cat $SCRSTOP.n" </dev/null 2>/dev/null)"; }
if [ -n "$FGSET" ]; then
	[ -n "$ORIG" ] || { echo "fg=: cannot read $F"; exit 1; }
	trap 'timeout 15 "$SU" -c "echo $ORIG > $F" </dev/null' EXIT   # until cleanup takes over
	timeout 15 "$SU" -c "echo $FGSET > $F" </dev/null; echo "$(ts) foreground cpuset set to $(cat $F) for this run (was $ORIG)"
fi
CAPPED=""
if [ -n "$CAPMHZ" ]; then
	[ -n "$SU" ] || { echo "cap needs root (Android su)"; exit 1; }
	lo=$(cat $C/cpu[0-9]*/cpufreq/cpuinfo_max_freq 2>/dev/null | sort -n | head -1)
	hi=$(cat $C/cpu[0-9]*/cpufreq/cpuinfo_max_freq 2>/dev/null | sort -n | tail -1)
	for c in $C/cpu[0-9]*; do
		mx=$(cat $c/cpufreq/cpuinfo_max_freq 2>/dev/null); [ -n "$mx" ] && [ "$mx" -gt "$lo" ] || continue
		[ "$CAPTOP" = 1 ] && [ "$mx" -lt "$hi" ] && continue
		[ "$CAPTOP" = 2 ] && [ "$mx" -ge "$hi" ] && continue   # capmid: neither the slowest nor the fastest cluster
		# largest available frequency <= the cap
		f=$(tr ' ' '\n' < $c/cpufreq/scaling_available_frequencies 2>/dev/null | awk -v t=$((CAPMHZ*1000)) '$1 <= t && $1 > b {b = $1} END {print b+0}')
		[ "$f" -gt 0 ] || f=$((CAPMHZ*1000))
		timeout 15 "$SU" -c "echo $f > $c/cpufreq/scaling_max_freq" </dev/null && CAPPED="$CAPPED ${c##*/}"
		CAPF=$f
	done
	echo "$(ts) fast cores capped at $((CAPF/1000)) MHz:$CAPPED (read back: $(for c in $CAPPED; do printf '%s ' $(( $(cat $C/$c/cpufreq/scaling_max_freq) / 1000 )); done))"
fi
# $1 = pid of this script, $2 = scaling_max_freq, $3 = cap, $4 = maximum, $5 / $6 = seconds capped / full (0 = always
# capped), $7 = longest run (s), $8 = stop file. The EXIT trap puts the maximum back on every way out.
LOWLOOP='
p=$1; f=$2; lo=$3; hi=$4; on=$5; off=$6; mx=$7; stop=$8; s0=$SECONDS
trap "" HUP; trap "exit" INT TERM; trap "echo $hi > $f" EXIT
go() { [ ! -e "$stop" ] && [ -d "/proc/$p" ] && [ $((SECONDS - s0)) -lt $mx ]; }
[ "$on" -gt 0 ] && [ "$off" -gt 0 ] || { on=5; off=0; }
while go; do
	echo $lo > $f; sleep $on
	[ $off -gt 0 ] && { echo $hi > $f; sleep $off; }
done
'
lowcap_read() { timeout 15 "$SU" -c "cat $LOWF" </dev/null 2>/dev/null; }   # as root: the S8 hides scaling_max_freq from apps
LOWPID=""; LOWSTOP="$HOME/verus-runs/.lowcap.stop"
lowcap_start() {
	local c f r; [ -n "$SU" ] || { echo "caplow needs root (Android su)"; exit 1; }
	LOWMAX=$(cat $C/cpu[0-9]*/cpufreq/cpuinfo_max_freq 2>/dev/null | sort -n | head -1); LOWF=""
	for c in $C/cpu[0-9]*; do [ "$(cat $c/cpufreq/cpuinfo_max_freq 2>/dev/null)" = "$LOWMAX" ] && { LOWF=$c/cpufreq/scaling_max_freq; break; }; done
	[ -n "$LOWF" ] || { echo "caplow: no slow cluster found"; exit 1; }
	# the limit must be untouched before the run, so that the maximum is the right value to put back
	r=$(lowcap_read); [ "$r" = "$LOWMAX" ] || { echo "caplow: the slow cluster is already limited, or its limit cannot be read (${r:-?} of $LOWMAX), nothing changed"; exit 1; }
	f=$((LOWCAP * 1000))
	case " $(timeout 15 "$SU" -c "cat ${LOWF%/*}/scaling_available_frequencies" </dev/null 2>/dev/null) " in *" $f "*) ;; *) echo "caplow: $LOWCAP MHz is not a clock step of this cluster"; exit 1;; esac
	rm -f "$LOWSTOP"
	"$SU" -c "set -- $$ $LOWF $f $LOWMAX $LOWON $LOWOFF $((MIN * 60 + 600)) $LOWSTOP; $LOWLOOP" </dev/null >/dev/null 2>&1 &
	LOWPID=$!; sleep 1; r=$(lowcap_read)
	echo "$(ts) slow cluster capped at $LOWCAP of $((LOWMAX / 1000)) MHz$([ "$LOWON" -gt 0 ] && [ "$LOWOFF" -gt 0 ] && echo ", $LOWON s capped / $LOWOFF s full") (read back: ${r:-?})"
	[ "$r" = "$f" ] || { echo "caplow: the cap did not take effect"; lowcap_stop; exit 1; }
}
lowcap_stop() { # stop the loop, write the maximum once more, and show what the kernel says
	[ -n "$LOWPID" ] || return 0
	touch "$LOWSTOP"; wait "$LOWPID" 2>/dev/null; LOWPID=""
	timeout 15 "$SU" -c "echo $LOWMAX > $LOWF" </dev/null
	local r; r=$(lowcap_read); echo "$(ts) slow cluster limit restored: ${r:-?} of $LOWMAX $([ "$r" = "$LOWMAX" ] && echo OK || echo "NOT RESTORED")"
}
LOG="$HOME/verus-runs/cpuwatch-miner.log"
[ "$THERM" != 0 ] && { therm_info "before the start"; therm_start; sleep $((THERM + 1)); }
echo "$(date '+%F %T') variant environment: $(env | grep -E '^VERUS_(SEL|SEL1|LANES|PRE1|X3|SELMAP|SORT|V23)=' | tr '\n' ' ')(empty = built-in defaults)"
screen_start; [ "$START" = shell ] && shell_prep "--time-limit=$((MIN * 60 + 300))" "$@"
if [ -n "$POOL" ]; then
	echo "$(date '+%F %T') POOL session on $POOL as $WORKER (password x)"
	"$BIN" -a verus -o "$POOL" -u "$WORKER" -p x -t "$NCPU" --no-color --summary-interval=60 "$@" > "$LOG" 2>&1 < /dev/null &
elif [ "$START" = shell ]; then
	# MP is the su client, which lives as long as the miner; the miner itself is RP. The time limit ends it if this script dies.
	"$SU" 2000 -c "/system/bin/sh $SHD/run.sh" > "$LOG" 2>&1 < /dev/null &
else
"$BIN" -a verus --benchmark -t "$NCPU" --no-color ${START:+--time-limit=$((MIN * 60 + 300))} "$@" > "$LOG" 2>&1 < /dev/null &
fi
MP=$!
cleanup() { shell_stop; [ -n "$FGSET" ] && timeout 15 "$SU" -c "echo $ORIG > $F" </dev/null && echo "$(ts) foreground cpuset put back to $(cat $F)"; screen_stop
	kill "$MP" 2>/dev/null; wait "$MP" 2>/dev/null; lowcap_stop; [ "$THERM" != 0 ] && touch "$THLOG.stop"
	if [ "$MODE" = widen ] && [ -n "$ORIG" ]; then timeout 15 "$SU" -c "echo $ORIG > $F" </dev/null && echo "$(ts) foreground cpuset restored to $ORIG"; fi
	if [ "$STUNE" = 1 ] && [ -s "$ST_SAVE" ]; then
		timeout 30 "$SU" -c "while IFS== read f old new; do echo \$old > \$f; done < $ST_SAVE" </dev/null 2>/dev/null; echo "$(ts) stune values restored"; rm -f "$ST_SAVE"; fi
	for c in $CAPPED; do timeout 15 "$SU" -c "cat $C/$c/cpufreq/cpuinfo_max_freq > $C/$c/cpufreq/scaling_max_freq" </dev/null; done
	[ -n "$CAPPED" ] && echo "$(ts) clock cap removed:$CAPPED (now $(for c in $CAPPED; do printf '%s ' $(( $(cat $C/$c/cpufreq/scaling_max_freq) / 1000 )); done)MHz)"; }
trap cleanup EXIT
if [ "$START" = shell ]; then shell_place; else RP=$MP; fi
# 15 s after the miner start: the VERUS_KEYPICK startup probe times memory blocks and needs a steady clock
[ -n "$LOWCAP" ] && { sleep 15; lowcap_start; }
# "stune": the echo lines of github.com/iSonik/S9-Tweak-/Script (schedtune boosts, cpusets, load balance), written
# as root; the old values are saved and written back at the end. Paths a kernel does not have are skipped.
ST_SAVE="$HOME/verus-runs/.stune-old"
ST_LIST="/dev/stune/background/schedtune.boost=5 /dev/stune/background/schedtune.prefer_idle=1 /dev/stune/foreground/schedtune.boost=15 /dev/stune/foreground/schedtune.prefer_idle=1 /dev/stune/foreground/schedtune.prefer_perf=0 /dev/stune/rt/schedtune.boost=100 /dev/stune/rt/schedtune.prefer_idle=0 /dev/stune/top-app/schedtune.boost=100 /dev/stune/top-app/schedtune.prefer_idle=1 /dev/stune/top-app/schedtune.prefer_perf=0 /dev/stune/top-app/cpus=0-7 /dev/stune/schedtune.boost=0 /dev/stune/schedtune.prefer_idle=1 /dev/stune/schedtune.prefer_perf=0 /dev/cpuset/system-background/cpus=0-3 /dev/cpuset/background/cpus=0-3 /dev/cpuset/top-app/cpus=0-7 /dev/cpuset/cpus=0-7 /dev/cpuset/restricted/cpus=0-7 /dev/cpuset/sched_load_balance=1 /dev/cpuset/system-background/sched_load_balance=1 /dev/cpuset/background/sched_load_balance=1 /dev/cpuset/foreground/sched_load_balance=1 /dev/cpuset/top-app/sched_load_balance=1 /dev/cpuset/restricted/sched_load_balance=1"
if [ "$STUNE" = 1 ]; then
	[ -n "$SU" ] || { echo "stune needs root (Android su)"; exit 1; }
	timeout 30 "$SU" -c "for kv in $ST_LIST; do f=\${kv%%=*}; [ -e \$f ] && echo \$f=\$(cat \$f)=\${kv#*=}; done" </dev/null > "$ST_SAVE" 2>/dev/null
	timeout 30 "$SU" -c "for kv in $ST_LIST; do f=\${kv%%=*}; [ -e \$f ] && echo \${kv#*=} > \$f; done" </dev/null 2>&1 | head -5
	echo "$(ts) stune applied (path=old=new): $(tr '\n' ' ' < "$ST_SAVE" | sed 's#/dev/##g')"
	echo "$(ts) stune read back: $(timeout 30 "$SU" -c "for kv in $ST_LIST; do f=\${kv%%=*}; [ -e \$f ] && printf '%s ' \$(cat \$f); done" </dev/null 2>/dev/null)"
fi
sleep 5
builtfrom() { # binary -> commit of its build stamp (termux-install writes BINARY.commit after a successful build), else "unknown"
	local s="$1.commit"   # side builds (verus-sidebuild.sh): ccminer-NAME.commit holds COMMIT[+PATCH...]
	if [ -s "$s" ] && ! [ "$1" -nt "$s" ]; then sed -E 's/^([0-9a-f]{7})[0-9a-f]*/\1/' "$s"; else echo "unknown (no build stamp: $(git -C "$(dirname "$1")" rev-parse --short=7 HEAD 2>/dev/null || echo '?') checked out)"; fi; }
BF=$(builtfrom "$BIN")
echo "$(ts) binary $BIN, built from $BF"
if [ -n "$EXPECTBUILD" ]; then case "$BF" in "$EXPECTBUILD"*|"${EXPECTBUILD:0:7}") ;; *) echo "BUILD CHECK FAILED: expected $EXPECTBUILD, binary built from $BF"; exit 1;; esac; fi
WANTSEL=${EXPECTSEL:-${VERUS_SEL:-}}
if [ -n "$WANTSEL" ]; then
	for i in $(seq 15); do grep -qE 'nonces? per step.*\(SEL [0-9]+\)' "$LOG" && break; sleep 2; done; sleep 2
	SELL=$(grep -oE 'Verus thread [0-9]+ on cpu [0-9]+: VerusHash 2.3, [2-9] nonces per step \(SEL [0-9]+\)' "$LOG")
	[ -n "$SELL" ] || SELL=$(grep -oE 'Verus thread [0-9]+ on cpu [0-9]+: [2-9] nonce\(s\) per step.*\(SEL [0-9]+\)' "$LOG")
	if [ -z "$SELL" ]; then echo "SEL CHECK FAILED: asked for SEL $WANTSEL, no multi-nonce thread logged its SEL"; exit 1; fi
	BADL=$(echo "$SELL" | grep -v "(SEL $WANTSEL)\$")
	if [ -n "$BADL" ]; then echo "SEL CHECK FAILED: asked for SEL $WANTSEL:"; echo "$BADL" | head -4; exit 1; fi
	echo "$(ts) SEL check: $(echo "$SELL" | wc -l) multi-nonce thread(s) run SEL $WANTSEL as asked"
fi
# the same for the single-nonce threads (the S8's A53s; Astra round 4): with VERUS_SEL1=N or expectsel1=N every one of
# them must log "single-nonce lane code, SEL N", and every miner thread must have logged its kind (so none is missed)
WANTSEL1=${EXPECTSEL1:-${VERUS_SEL1:-}}
if [ -n "$WANTSEL1" ]; then
	KINDS='Verus thread [0-9]+( on cpu [0-9]+)?: (single-nonce lane code, SEL|VerusHash 2.3, [2-9] nonces per step|[2-9] nonce\(s\) per step)'
	nthr() { grep -oE "$KINDS" "$LOG" | awk '{print $3}' | tr -d ':' | sort -u | wc -l; }   # threads that logged their kind
	for i in $(seq 20); do [ "$(nthr)" -ge "$NCPU" ] && break; sleep 2; done
	ONE=$(grep -oE 'Verus thread [0-9]+( on cpu [0-9]+)?: single-nonce lane code, SEL [0-9]+' "$LOG")
	if [ -z "$ONE" ]; then echo "SEL CHECK FAILED: asked for single-nonce SEL $WANTSEL1, no single-nonce thread logged its SEL"; exit 1; fi
	BAD1=$(echo "$ONE" | grep -v "SEL $WANTSEL1\$")
	if [ -n "$BAD1" ]; then echo "SEL CHECK FAILED: asked for single-nonce SEL $WANTSEL1:"; echo "$BAD1" | head -4; exit 1; fi
	NK=$(nthr)
	if [ "$NK" -lt "$NCPU" ]; then echo "SEL CHECK FAILED: only $NK of $NCPU miner threads logged which code they run"; exit 1; fi
	echo "$(ts) SEL check: $(echo "$ONE" | wc -l) single-nonce thread(s) run SEL $WANTSEL1 as asked ($NK of $NCPU threads logged)"
fi
echo "$(ts) miner pid $MP, $NCPU threads; $([ $LITE = 1 ] && echo "WATCH_LITE: one light sample every $STS s" || echo "sampling every 10 s, status every $STS s") for $MIN min"
t_start=$(date +%s); psum=0; pcnt=0; sum=0; cnt=0; tsum=0; tcnt=0; tpeak=0; thr=0; stn=0
end=$(( $(date +%s) + MIN * 60 )); last=""; changes=0; narrow=0; samples=0; nextst=$(( $(date +%s) + STS ))
snapped=0
if [ $LITE = 1 ]; then
	lite_init; now=$t_start; tick=$t_start
	while [ "$now" -lt "$end" ] && kill -0 "$MP" 2>/dev/null; do
		tick=$((tick + STS)); [ "$tick" -gt "$end" ] && tick=$end
		[ "$tick" -gt "$now" ] && sleep $((tick - now))
		printf -v now '%(%s)T' -1; printf -v stamp '%(%F %T)T' -1
		[ $snapped = 0 ] && [ $((now - t_start)) -ge 300 ] && [ "$now" -lt "$end" ] && { snap 1; snapped=1; }
		lite_sample; L_ST=""; [ -n "$START" ] && start_sample; samples=$((samples + 1))
		[ "$L_AL" != "$ALL" ] && narrow=$((narrow + 1))
		cur="foreground=$L_FG miner_allowed=$L_AL"
		[ "$cur" != "$last" ] && { [ -n "$last" ] && changes=$((changes + 1)); echo "$stamp CHANGE $cur"; last=$cur; }
		if [ $((now - t_start)) -ge 300 ]; then
			stn=$((stn + 1)); { [ -n "$L_COOL" ] || [ -n "$L_CAPS" ]; } && thr=$((thr + 1))
			[ -n "$L_TMAX" ] && { tsum=$((tsum + L_TMAX)); tcnt=$((tcnt + 1)); [ "$L_TMAX" -gt "$tpeak" ] && tpeak=$L_TMAX; }
		fi
		echo "$stamp status: MHz $L_MHZ | caps ${L_CAPS:-none} | $L_TEMPS | max ${L_TMAX:-?}C | cooling ${L_COOL:-none} | $cur | miner rss ${L_RSS:-?} kB, ${L_THR:-?} threads${L_ST:+ | $L_ST}"
	done
	# hashrate for the summary lines below: the miner's own Summary totals after the first five
	read -r sum cnt <<< "$(grep -oE 'Summary: [0-9.]+ [kMG]?H/s' "$LOG" | awk 'NR > 5 { v = $2; if ($3 == "MH/s") v *= 1000; if ($3 == "H/s") v /= 1000; s += v; n++ } END { print s + 0, n + 0 }')"
fi
while [ $LITE = 0 ] && [ "$(date +%s)" -lt "$end" ] && kill -0 "$MP" 2>/dev/null; do
	printf -v now '%(%s)T' -1; [ $snapped = 0 ] && [ $((now - t_start)) -ge 300 ] && { snap 1; snapped=1; }
	fg=$(cat "$F" 2>/dev/null); al=$(grep -m1 Cpus_allowed_list /proc/$MP/status 2>/dev/null | awk '{print $2}')
	# CPU each thread last ran on (field 39 of /proc/<pid>/task/<tid>/stat), as a sorted list
	on=$(for t in /proc/$MP/task/*/stat; do awk '{print $39}' "$t" 2>/dev/null; done | sort -n | tr '\n' ',' | sed 's/,$//')
	nb=$(for t in /proc/$MP/task/*/status; do grep -m1 Cpus_allowed_list "$t" 2>/dev/null | awk '{print $2}'; done | sort | uniq -c | tr -s ' ' | tr '\n' ';')
	samples=$((samples + 1))
	[ "$al" != "$ALL" ] && narrow=$((narrow + 1))
	cur="foreground=$fg miner_allowed=$al"
	if [ "$cur" != "$last" ]; then
		[ -n "$last" ] && changes=$((changes + 1))
		echo "$(ts) CHANGE $cur | threads on cpus $on | per-thread allowed: $nb | screen=$(screen)"
		last=$cur
	fi
	if [ "$(date +%s)" -ge "$nextst" ]; then
		hr=$(grep -oE '(Total|Summary): [0-9.]+ [kMG]?H/s' "$LOG" 2>/dev/null | tail -1 | awk '{v = $2; if ($3 == "MH/s") v *= 1000; if ($3 == "H/s") v /= 1000; printf "Total: %.1f kH/s", v}')
		[ -n "$POOL" ] && hr="$hr, $(grep -oE 'accepted [0-9]+/[0-9]+, not sent [0-9]+' "$LOG" | tail -1)"
		if [ $(( $(date +%s) - t_start )) -ge 300 ] && [ -n "$hr" ]; then
			sum=$(awk -v a="$sum" -v b="$(echo "$hr" | awk '{print $2}')" 'BEGIN {print a + b}'); cnt=$((cnt + 1)); fi
		tm=$(tmax); cl=$(cooling); cp=$(caps)
		if [ $(( $(date +%s) - t_start )) -ge 300 ]; then
			stn=$((stn + 1)); { [ -n "$cl" ] || [ -n "$cp" ]; } && thr=$((thr + 1))
			[ -n "$tm" ] && { tsum=$((tsum + tm)); tcnt=$((tcnt + 1)); [ "$tm" -gt "$tpeak" ] && tpeak=$tm; }
			pw=$(pwr); [ -n "$pw" ] && { psum=$((psum + pw)); pcnt=$((pcnt + 1)); }
		fi
		echo "$(ts) status: ${hr:-no total yet} | MHz $(freqs) | caps ${cp:-none} | $(temps) | max ${tm:-?}C | battery $(pwr) mW | cooling ${cl:-none} | $cur | threads on $on | cpu time per thread since the last status (cpu:percent) $(tload)"
		nextst=$(( $(date +%s) + STS ))
	fi
	sleep 10
done
[ $snapped = 1 ] && snap 2
kill -0 "$MP" 2>/dev/null && ALIVE="still running (same process)" || ALIVE="ENDED BEFORE THE TIME WAS UP"
echo "$(ts) done: $samples samples, $changes changes, miner had fewer than all CPUs in $narrow samples ($(( narrow * 100 / (samples ? samples : 1) ))%)"
echo "$(ts) average hashrate after the first 5 min: $(awk -v s="$sum" -v k="$cnt" 'BEGIN {if (k > 0) printf "%.1f kH/s over %d status lines", s / k, k; else print "n/a"}')"
# one machine-readable line for comparisons: average kH/s, idle / average / peak hottest-CPU temperature, kH/s per
# degree (absolute and above idle), status lines with a clock cap or an active cooling device (= throttled)
echo "$(ts) thermal: $(awk -v s="$sum" -v k="$cnt" -v ti="${T_IDLE:-0}" -v ts="$tsum" -v tk="$tcnt" -v tp="$tpeak" -v th="$thr" -v n="$stn" 'BEGIN {
	h = k > 0 ? s / k : 0; ta = tk > 0 ? ts / tk : 0
	printf "khs=%.1f tidle=%d tavg=%.1f tpeak=%d khs_per_c=%.1f khs_per_c_rise=%s throttled=%d/%d", h, ti, ta, tp, (ta > 0 ? h / ta : 0), (ta > ti ? sprintf("%.1f", h / (ta - ti)) : "n/a"), th, n }')"
echo "$(ts) power: $(awk -v s="$sum" -v k="$cnt" -v p="$psum" -v n="$pcnt" 'BEGIN { h = k > 0 ? s / k : 0; w = n > 0 ? p / n / 1000 : 0
	printf "battery_w=%.2f khs_per_w=%s (battery current only: ~0 while a charger feeds the phone directly)", w, (w > 0.3 ? sprintf("%.0f", h / w) : "n/a") }')"
[ -n "$POOL" ] && { echo "$(ts) pool: $(grep -cE 'accepted: ' "$LOG") accepted-lines, last: $(grep -E 'accepted: ' "$LOG" | tail -1)"; grep -iE 'reject|stratum|diff|HASH CHECK' "$LOG" | tail -8
	echo "$(ts) pool targets: $(grep -c 'pool target ' "$LOG") seen, $(grep -c 'pool target .* equals' "$LOG") equal to the rebuilt one, $(grep -c 'share above the pool target, not sent' "$LOG") shares not sent (full hash above the pool target; the "not sent N" in Summary lines is the same running count), exact mode ${VERUS_EXACT_TARGET:-0}"
	grep -E 'pool target ' "$LOG" | sort -k3 | uniq -f2 -c | sort -rn | head -10
	# shares by the pool's answer: the miner counts a share on every answer, "(yes!)" / "(yay!!!)" or "(booooo)" + a reason
	echo "$(ts) shares: $(grep -cE 'accepted: .*\((yes|yay)' "$LOG") accepted, $(grep -cE 'accepted: .*\(boo' "$LOG") rejected; reject reasons: $(grep -oE 'reject reason: .*' "$LOG" | sort | uniq -c | sort -rn | head -8 | tr -s ' ' | tr '\n' ';')"
	echo "$(ts) connection events: $(grep -ciE 'stratum connection|timed out|retry after|reconnect' "$LOG"); hash check mismatches: $(grep -c 'full-hash check disagrees' "$LOG")"
	grep -iE 'stratum connection|timed out|retry after|reconnect|full-hash check disagrees' "$LOG" | head -10; }
echo "$(ts) miner process: $ALIVE, exit messages: $(grep -ciE 'segfault|abort|out of memory|thread.*(died|failed)' "$LOG")"
[ $MIN -ge 60 ] && grep -q 'Summary:.*| kH/s T0' "$LOG" && { echo "$(ts) per-thread mean kH/s in blocks of 10 summaries:"; grep -oE 'Summary: .*' "$LOG" | awk '
	{ v = $2; if ($3 == "MH/s") v *= 1000; if ($3 == "H/s") v /= 1000; tot += v; n++; for (i = 4; i < NF; i++) if ($i ~ /^T[0-9]+$/) { h[$i] += $(i + 1); if (!($i in o)) { o[$i] = ++m; nm[m] = $i } } }
	function out() { printf "  %3d-%3d total %.1f", NR - n + 1, NR, tot / n; for (j = 1; j <= m; j++) printf " %s %.1f", nm[j], h[nm[j]] / n; print ""; tot = n = 0; for (j = 1; j <= m; j++) h[nm[j]] = 0 }
	n == 10 { out() } END { if (n) out() }'; }
echo "$(ts) miner hashrate lines (first/last):"; grep -E 'Total:|Summary:' "$LOG" | sed -n '1p;$p'
grep -q 'Summary:.*| kH/s T0' "$LOG" && { echo "$(ts) per-thread kH/s (--summary-interval, last 5):"; grep -oE 'Summary: .*' "$LOG" | tail -5; }
grep -q 'Summary:.*| kH/s T0' "$LOG" && echo "$(ts) per-thread mean kH/s, summaries after the first 5: $(grep -oE 'Summary: .*' "$LOG" | awk 'NR > 5 { n++; for (i = 1; i <= NF; i++) if ($i ~ /^T[0-9]+$/) { s[$i] += $(i + 1); if (!($i in o)) { o[$i] = ++m; nm[m] = $i } } }
	END { if (!n) { print "n/a"; exit } for (j = 1; j <= m; j++) printf "%s %.1f ", nm[j], s[nm[j]] / n; printf "(%d summaries)", n }')"
# the same window and the same source in both monitoring modes: use this line to compare runs
grep -q 'Accounting: ' "$LOG" && echo "$(ts) workers after the first 5 summaries (kH/s, CPU time, kH/s per CPU second): $(grep -oE '(Summary|Accounting): .*' "$LOG" | awk '
	$1 == "Summary:" { if (++ns > 5) { n++; v = $2; if ($3 == "MH/s") v *= 1000; if ($3 == "H/s") v /= 1000; tot += v; for (i = 4; i < NF; i++) if ($i ~ /^T[0-9]+$/) { h[$i] += $(i + 1); if (!($i in o)) { o[$i] = ++m; nm[m] = $i } } } }
	$1 == "Accounting:" { if (ns > 5) for (i = 2; i < NF - 1; i++) if ($i ~ /^T[0-9]+$/ && $(i + 1) == "cpu") c[$i] += $(i + 2) }
	END { if (!n) { print "n/a"; exit } printf "total %.1f |", tot / n; for (j = 1; j <= m; j++) { t = nm[j]; printf " %s %.1f %.2f%% %s |", t, h[t] / n, c[t] / n, (c[t] > 0 ? sprintf("%.1f", h[t] / c[t] * 100) : "n/a") } printf " %d summaries", n }')"
snap_report
[ "$SCREEN" = off ] && screen_stop
grep -q 'Accounting: ' "$LOG" && { echo "$(ts) worker accounting (per summary interval: thread CPU time, time inside scan calls, scan calls, job restarts; last 3):"; grep -oE 'Accounting: .*' "$LOG" | tail -3; }
echo "$(ts) variant per thread:"; grep -oE 'Verus thread [0-9]+.*' "$LOG" | sort -t' ' -k3,3n | uniq | head -40; grep -E 'VERUS_KEYPICK: ' "$LOG" | sort -k5 | head -20
if [ "$THERM" != 0 ]; then therm_report; fi

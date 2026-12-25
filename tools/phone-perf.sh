#!/usr/bin/env bash
# phone-perf.sh [seconds] [cpus] [mode] [sels] [miner options...]
# Hardware-counter profile of the Verus benchmark (never a pool), one miner thread pinned to one CPU at a time.
# Needs Android root (su) and simpleperf (part of Android: /system/bin or /system/xbin). Changes no settings.
#   seconds  length of each measurement (default 30); a run = 10 s warm-up + 2 stat passes + 1 record pass
#   cpus     "auto" (default: the first allowed CPU of every cluster) or a list such as 0,4
#   mode     stat | record | both (default both) | full (record, then every instruction of each function
#            holding >= 2% of the samples, with its share: long output)
#            | tid: ONE miner with a thread on each listed cpu (VERUS_PIN: thread i on the i-th), then "sels" passes of the given seconds on the cpu0 worker TID: cycles, instructions and
#            task-clock (simpleperf stat -t), its run / runqueue-wait time (schedstat) and its kH/s; plus the online
#            CPUs and where every miner thread ran. Tells clock loss (cycles per task-clock), lost CPU time
#            (task-clock per wall second, runqueue wait) and real slowdown (cycles per hash) apart.
#            | place: KEYPLACE (A53, one process per listed sel; needs bin=NAME built with tools/patches/keyplace.patch).
#            sels = a list of key / pristine: that key moves between the stack (A) and four page-aligned blocks (B-E)
#            inside one process, order ABCDEEDCBA, "seconds" per segment, passes=N times (default 2). Counters are the
#            miner's own; this script adds the physical page numbers. Analysis: tools/keyplace-report.py CONSOLE_LOG
#            sel align (KALIGN): the machine code moves instead: 19 placements of the four hot functions (linked, copied,
#            then one function at a time at another offset), there and back per pass. Analysis: tools/kalign-report.py
#            sel lanes: the two-lane code (S8 M2, cpus 4-7): both working keys and the pristine copy together in 12 places
#            (stack, 6 x same page offsets on other pages, 5 x packed), there and back per pass. Analysis: tools/m2place-report.py
#            Where the phone denies the miner its own counters (S10), the benchmark process runs as root instead.
#            | geom: L1 data cache of each listed cpu (ways, KB per way, physical or virtual page bits), measured by
#            tests/l1geom.c as root. "sels" is the fork commit to build it from. It takes seconds and counts only its
#            own thread's refills, so it is the one mode that also runs next to a working miner.
#            | jump: tests/m2jump.c as root on each listed cpu: cycles and branch misses per case jump with 8, 14, 16,
#            17, 18, 22 and 32 targets per jump (Astra round 4). "sels" is the fork commit to build it from, "seconds"
#            the number of passes. No miner may run (refused like the other modes).
#            sels COMMIT:NAME runs tests/NAME.c of that commit the same way (Astra round 5): m2jump4 (index from the
#            current or the other lane, target from a table or computed), a53restore (key restore bandwidth),
#            a53branch (A53 mispredict penalty of the 0x14 / 0x18 inner arms, branch-free forms)
#            | picks: KEYPICK's own startup probe, many times (needs bin=NAME built with tools/patches/keypick-log.patch):
#            starts=N (default 20) miner starts with a thread on every listed cpu, each start only until all its A53
#            workers have picked, "seconds" pause in between; sels = kN, taken in turn. The patched miner lists every
#            step's time for every candidate, so one k16 start answers for 4, 8, 12 and 16 candidates and for 1-6
#            rounds. No root counters. Analysis: tools/keypick-report.py CONSOLE_LOG
#   sels     "default" (the miner's own per-core choice) or a list such as default,384,419: one run per value,
#            the numbers are passed as VERUS_SEL. "l1" forces VERUS_LANES=1 (single-nonce loop).
#            "sN" (s128, s1152) sets VERUS_SEL1=N: single-nonce cores through the lane code with one lane.
#            "x3N" (x33456) sets VERUS_X3=1 and VERUS_SEL=N: three nonces per step.
#            "bN" (b0, b16) sets VERUS_BUFOFF=N: the hashed 64-byte buffer at byte N of a 4 KB-aligned heap block
#            (BUFALIGN testing aid; the miner's own SEL). Miner option VERUS_ADDRLOG=1 prints the buffer addresses.
#            "kN" (k1, k0) sets VERUS_KEYPICK=N: one-lane keys in the fastest of N blocks (k1 = 12), k0 = off,
#            "kpack" = one block in the same packed layout, taken as it comes (no probe).
#            Since 2026-12-23 "default" on a Cortex-A53 is k1; use k0 for the normal stack placement.
#            "bin:NAME" (bin:verus-pgo23) runs ~/ccminer-test/ccminer-NAME (or ~/ccminer/ccminer-NAME) with its own per-core
#            default: compares builds, e.g. bin:verus-control23,bin:verus-pgo23,bin:verus-pgo23,bin:verus-control23;
#            "bin:NAME:N" runs that build with VERUS_SEL=N
#   miner option bin=NAME: use ccminer-NAME as the binary for every run (all modes)
#   SEL check (reviewer 2026-12-24, after 0119/0120 ran an old binary that took an unknown SEL as its default): every run
#   compares the SEL the miner logs ("VerusHash 2.3, N nonces per step (SEL X)", else the first "Verus thread" line)
#   with the SEL asked for: a number in sels, sN (VERUS_SEL1=N: the "single-nonce lane code, SEL N" line), bin:NAME:N,
#   or expectsel=N (for "default" / bin:NAME runs; on an A53 / A55 core the single-nonce line counts). A mismatch,
#   or no SEL in the log, prints "SEL CHECK FAILED" and ends the job with exit 1. expectbuild=SHA (7+ hex) also checks
#   the build stamp termux-install writes after a successful build (ccminer-verus.commit; side builds: none, "unknown"). Each run prints "binary: PATH, built from SHA".
# "per hash" uses the hashes of the measurement window itself: the miner reports its hash count every second
# (--summary-interval=1), each window starts right after a report, and the next SECONDS reports count. Builds
# without that report fall back to the mean rate since the start, as before 2026-12-22. Each window also shows
# the worker's CPU time and runqueue wait. Check: the same build must show the same instructions per hash.
# Output per run: hashrate, counters per second and PER HASH (cycles, instructions, branch misses, cache
# misses), IPC, branch-miss rate; then where the cycles go: by symbol, and the hottest instructions of the
# ccminer binary with their disassembly (sample addresses can be one instruction late: counter skid).
set -u
SEC="${1:-30}"; CPUS="${2:-auto}"; MODE="${3:-both}"; SELS="${4:-default}"; shift $(( $# < 4 ? $# : 4 ))
case "$SEC" in ''|*[!0-9]*|0) echo "seconds must be a number"; exit 2;; esac
REV=cpu-cycles; case "$MODE" in fullmiss) MODE=full; REV=branch-misses;; fulll1) MODE=full; REV=L1-dcache-load-misses;; esac   # fulll1: where the L1 data-cache load misses are   # fullmiss: the full listing with branch-miss samples (where mispredicts are detected)
case "$MODE" in stat|record|both|full|ablate|tid|place|geom|jump|picks) ;; *) echo "mode must be stat, record, both, full, fullmiss, fulll1, ablate, tid, place, geom, jump or picks"; exit 2;; esac
case "$CPUS" in auto) ;; *[!0-9,]*|'') echo "cpus must be auto or a list like 0,4"; exit 2;; esac
case "$SELS" in *[!a-z0-9,:-]*|'') echo "sels must be a list like default,384,l1,bin:verus-pgo23"; exit 2;; esac
binpath() { local b; case "$1" in ''|*[!a-z0-9-]*) return 1;; esac   # NAME -> path of ccminer-NAME
	for b in "$HOME/ccminer-test/ccminer-$1" "$HOME/ccminer/ccminer-$1"; do [ -x "$b" ] && { echo "$b"; return 0; }; done; return 1; }
ts() { date '+%F %T'; }
EXPECTSEL=""; EXPECTBUILD=""
builtfrom() { # binary -> commit of its build stamp (termux-install writes BINARY.commit after a successful build), else "unknown"
	local s="$1.commit"   # side builds (verus-sidebuild.sh): ccminer-NAME.commit holds COMMIT[+PATCH...]
	if [ -s "$s" ] && ! [ "$1" -nt "$s" ]; then sed -E 's/^([0-9a-f]{7})[0-9a-f]*/\1/' "$s"; else echo "unknown (no build stamp: $(git -C "$(dirname "$1")" rev-parse --short=7 HEAD 2>/dev/null || echo '?') checked out)"; fi; }
selcheck() { # want log label [one]: 0 if the miner runs SEL want (or nothing is asked); one: a VERUS_SEL1 run, only the single-nonce line counts
	local want=$1 got=""
	[ -n "$want" ] || return 0
	if [ "${4:-}" != one ]; then
		got=$(grep -m1 -oE 'VerusHash 2.3, [0-9]+ nonces? per step \(SEL [0-9]+\)' "$2" | grep -oE '[0-9]+\)$' | tr -d ')')
		[ -n "$got" ] || got=$(grep -m1 -oE 'Verus thread .*[2-9] nonce\(s\) per step.*\(SEL [0-9]+\)' "$2" | grep -oE '[0-9]+\)$' | tr -d ')')
	fi
	# single-nonce cores (A53, A55): "Verus thread N[ on cpu C]: single-nonce lane code, SEL X" (Astra round 4: check them too)
	[ -n "$got" ] || got=$(grep -m1 -oE 'single-nonce lane code, SEL [0-9]+' "$2" | grep -oE '[0-9]+$')
	if [ "$got" = "$want" ]; then echo "  SEL check: $3 runs SEL $got as asked"; return 0; fi
	echo "SEL CHECK FAILED: $3 asked for SEL $want, the miner runs ${got:-no logged SEL}"; return 1; }
SU=""
for s in /system/bin/su /system/xbin/su /sbin/su /debug_ramdisk/su /data/adb/magisk/su; do [ -x "$s" ] && { SU=$s; break; }; done
[ -n "$SU" ] || { echo "needs Android root (su): hardware counters are closed to apps (perf_event_paranoid=$(cat /proc/sys/kernel/perf_event_paranoid 2>/dev/null))"; exit 1; }
asroot() { timeout "$1" "$SU" -c "$2" </dev/null; }
other_miner() { local p; for p in /proc/[0-9]*; do case "$(cat "$p/comm" 2>/dev/null)" in ccminer*) echo "${p#/proc/}"; return 0;; esac; done; return 1; }
# verusProxy's watchdog (~/.termux/boot/verusproxy-setup, lock ~/.verusproxy/boot.lock) keeps the phone's miner running.
# It checks every 60 s for a job under ~/verus-runs/, then stops the miner, writes ~/.verusproxy/miner.paused and
# starts the miner again after the job. So with a live watchdog, wait for it (up to 180 s) instead of failing.
VPW=/data/data/com.termux/files/home/.verusproxy
if [ "$MODE" != geom ] && op=$(other_miner); then
	wd=$(cat "$VPW/boot.lock/pid" 2>/dev/null)
	if [ -n "$wd" ] && kill -0 "$wd" 2>/dev/null; then
		echo "$(date '+%F %T') ccminer pid $op runs under the verusProxy watchdog (pid $wd): waiting for it to pause the miner"
		for i in $(seq 36); do sleep 5; op=$(other_miner) || break; done
		[ -f "$VPW/miner.paused" ] && echo "$(date '+%F %T') watchdog paused the miner ($VPW/miner.paused); it restarts it after this job"
	fi
fi
if [ "$MODE" != geom ] && op=$(other_miner); then
	echo "another ccminer is running (pid $op: $(tr '\0' ' ' < /proc/$op/cmdline | cut -c1-80)); stop it first"; exit 1
fi
WANTBIN=""; for a in "$@"; do case "$a" in bin=*) WANTBIN=${a#bin=};; esac; done
for s in $(echo "$SELS" | tr ',' ' '); do case "$s" in bin:*) b=${s#bin:}; b=${b%%:*}; binpath "$b" >/dev/null || { echo "no binary ccminer-$b in ~/ccminer-test or ~/ccminer"; exit 1; };; esac; done
BIN=""; [ -n "$WANTBIN" ] && { BIN=$(binpath "$WANTBIN") || { echo "no binary ccminer-$WANTBIN in ~/ccminer-test or ~/ccminer"; exit 1; }; }
[ -n "$BIN" ] || for b in "$HOME/ccminer-test/ccminer-verus" "$HOME/ccminer/ccminer-verus"; do [ -x "$b" ] && { BIN=$b; break; }; done   # ccminer-test: the test build on phones whose ~/ccminer is the owner's miner
[ -n "$BIN" ] || BIN=$(ls -t "$HOME"/verus-runs/work-bench-*/bin/ccminer-x2percorep-jt4 2>/dev/null | head -1)
[ -n "$BIN" ] || BIN=$(ls -t "$HOME"/verus-runs/work-bench-*/bin/ccminer-x2percorep 2>/dev/null | head -1)
[ -x "${BIN:-}" ] || { echo "no benchmark binary found (run termux-install or a bench job first)"; exit 1; }
SP=""
for s in /system/bin/simpleperf /system/xbin/simpleperf /apex/com.android.runtime/bin/simpleperf "$(command -v simpleperf 2>/dev/null)"; do
	[ -n "$s" ] && asroot 10 "[ -x $s ]" 2>/dev/null && { SP=$s; break; }; done
C=/sys/devices/system/cpu
echo "$(ts) binary $BIN ($(cd "$(dirname "$BIN")" && git log -1 --format=%h 2>/dev/null)); extra miner options: ${*:-none}"
echo "$(ts) kernel $(uname -r); perf_event_paranoid=$(cat /proc/sys/kernel/perf_event_paranoid 2>/dev/null); su=$SU; simpleperf=${SP:-NOT FOUND}"
if [ -z "$SP" ]; then
	echo "simpleperf is not on this phone. Looked in /system/bin, /system/xbin, /apex/com.android.runtime/bin, PATH."
	echo "perf-like tools present: $(ls /system/bin /system/xbin 2>/dev/null | grep -iE 'perf|oprofile|strace' | tr '\n' ' ')"
	echo "PMU devices: $(ls /sys/bus/event_source/devices 2>/dev/null | tr '\n' ' ')"
	exit 3
fi
echo "$(ts) PMU devices: $(ls /sys/bus/event_source/devices 2>/dev/null | tr '\n' ' ')"
AVAIL=$(asroot 60 "$SP list hw cache" 2>&1)
echo "$(ts) supported hardware/cache events: $(echo "$AVAIL" | grep -E '^ +[A-Za-z]' | tr -s ' \n' ' ')"
pick() { local o="" e; for e in "$@"; do echo "$AVAIL" | grep -qE "^ +$e( |\$)" && o="$o,$e"; done; echo "${o#,}"; }
EV1=$(pick cpu-cycles instructions branch-instructions branch-misses cache-misses cache-references)
EV2=$(pick cpu-cycles L1-dcache-loads L1-dcache-load-misses L1-icache-load-misses dTLB-load-misses branch-loads branch-load-misses)
[ -n "$EV1" ] || { echo "no hardware events are supported by this kernel:"; echo "$AVAIL" | head -30; exit 4; }

# CPUs: the first allowed CPU of every cluster (clusters = distinct maximum clocks)
ALLOWED=$(grep -m1 Cpus_allowed_list /proc/self/status | awk '{print $2}' | tr ',' '\n' | awk -F- '{for (i = $1; i <= (NF > 1 ? $2 : $1); i++) print i}')
if [ "$CPUS" = auto ]; then
	CPUS=$(for c in $ALLOWED; do echo "$(cat $C/cpu$c/cpufreq/cpuinfo_max_freq 2>/dev/null || echo 0) $c"; done | sort -n | awk '!seen[$1]++ {print $2}' | tr '\n' ',' | sed 's/,$//')
fi
echo "$(ts) allowed cpus: $(echo $ALLOWED | tr ' ' ','); measuring cpus $CPUS, VERUS_SEL $SELS, $SEC s per pass, mode $MODE"
awk '/^processor/{p=$3} /^CPU implementer/{i=$4} /^CPU part/{print "  cpu" p ": " i ":" $4}' /proc/cpuinfo | tr '\n' ' '; echo

if [ "$MODE" = geom ]; then
	G="$HOME/verus-runs/geom"; rm -rf "$G"; mkdir -p "$G"
	git -C "$HOME/verus-runs/fork.git" show "$SELS:tests/l1geom.c" > "$G/l1geom.c" || { echo "cannot read tests/l1geom.c of $SELS"; exit 1; }
	clang -O2 "$G/l1geom.c" -o "$G/l1geom" || { echo "l1geom build failed"; exit 1; }
	for d in /sys/devices/system/cpu/cpu*/cache/index0; do [ -r "$d/size" ] && echo "sysfs $d: $(cat "$d/size")"; done
	echo "device tree: $(asroot 10 'for d in /proc/device-tree/cpus/cpu@*; do for f in $d/d-cache-*; do [ -e $f ] && echo $f $(od -An -tx1 $f); done; done' 2>/dev/null | tr '\n' ';')"
	asroot 300 "$G/l1geom $(echo "$CPUS" | tr ',' ' ')"; rc=$?
	rm -rf "$G"; echo "$(ts) done"; exit $rc
fi

if [ "$MODE" = jump ]; then
	# no miner here (unlike geom): it shares the cluster's clock and caches
	G="$HOME/verus-runs/jump"; rm -rf "$G"; mkdir -p "$G"
	JC=${SELS%%:*}; JP=m2jump; case "$SELS" in *:*) JP=${SELS#*:};; esac
	case "$JP" in ''|*[!a-z0-9]*) echo "program name must be lower-case letters and digits"; exit 2;; esac
	git -C "$HOME/verus-runs/fork.git" show "$JC:tests/$JP.c" > "$G/$JP.c" || { echo "cannot read tests/$JP.c of $JC"; exit 1; }
	clang -O2 "$G/$JP.c" -o "$G/$JP" || { echo "$JP build failed"; exit 1; }
	echo "$(ts) built tests/$JP.c of $JC"
	for i in $(seq "$SEC"); do
		echo "$(ts) pass $i of $SEC, clocks: $(for c in $(echo "$CPUS" | tr ',' ' '); do printf 'cpu%s %s MHz ' $c $(( $(cat $C/cpu$c/cpufreq/scaling_cur_freq 2>/dev/null || echo 0) / 1000 )); done)"
		asroot 600 "$G/$JP $(echo "$CPUS" | tr ',' ' ')" || { rc=$?; rm -rf "$G"; exit $rc; }
	done
	rm -rf "$G"; echo "$(ts) done"; exit 0
fi

if [ "$MODE" = ablate ]; then
	# Timing experiment, NOT a miner (the "fix" builds hash wrong on purpose and cannot find shares). "sels" is the
	# fork commit to build from. N nonces in lockstep through the SEL 419 lane code: "full" = the real case jump,
	# "fix" = every lane runs the same, predictable case in a round. fix / full is the most that sorting hashes
	# by case (no case-jump mispredicts) could win at that lane count, before its bookkeeping.
	command -v taskset >/dev/null || { echo "ablate needs taskset"; exit 1; }
	AS="$HOME/verus-runs/ablate"; rm -rf "$AS"; mkdir -p "$AS/src"
	git -C "$HOME/verus-runs/fork.git" archive "$SELS" | tar -x -C "$AS/src" || { echo "cannot unpack commit $SELS"; exit 1; }
	cd "$AS/src" || exit 1
	CF="-O2 -march=armv8-a+crypto -fno-strict-aliasing -I. -Iverus"; JT=""
	echo 'int main(){return 0;}' > "$AS/t.c"
	clang -mllvm -aarch64-min-jump-table-entries=4 "$AS/t.c" -o "$AS/t" 2>/dev/null && JT="-mllvm -aarch64-min-jump-table-entries=4"
	echo "$(ts) building the ablation harness from $SELS: $(clang --version | head -1) $JT"
	clang $CF -c verus/haraka.c -o "$AS/hk.o" && clang $CF -c verus/haraka_portable.c -o "$AS/hkp.o" || { echo "haraka build failed"; exit 1; }
	for m in full fix; do
		f="-DVERUS_X2 -DVERUS_ALL_VARIANTS -DVERUS_PRISTINE -DVERUS_ABL_LANES_EXTRA"; [ $m = fix ] && f="$f -DVERUS_ABL_SWITCH_FIXED"
		clang++ $CF $JT -std=gnu++11 $f -c verus/verus_clhash_portable.cpp -o "$AS/cl-$m.o" 2>"$AS/err.txt" || { echo "clhash build failed ($m)"; tail -5 "$AS/err.txt"; exit 1; }
		for n in 2 3 4 6; do
			clang++ $CF $JT -std=gnu++11 $f -DABL_LANES=$n -DABL_SEL=419 tests/verus_ablate.cpp "$AS/cl-$m.o" "$AS/hk.o" "$AS/hkp.o" -o "$AS/abl-$m-$n" 2>"$AS/err.txt" || { echo "harness build failed ($m $n)"; tail -5 "$AS/err.txt"; exit 1; }
		done
	done
	echo "$(ts) built; $SEC s per run, two rounds, kH/s (clock MHz after the run)"
	for cpu in $(echo "$CPUS" | tr ',' ' '); do
		echo "$ALLOWED" | grep -qx "$cpu" || { echo "cpu$cpu is not in the allowed set, skipped"; continue; }
		for r in 1 2; do for n in 2 3 4 6; do
			a=$(taskset -c "$cpu" "$AS/abl-full-$n" "$SEC" 2>/dev/null | head -1); fa=$(( $(cat $C/cpu$cpu/cpufreq/scaling_cur_freq 2>/dev/null || echo 0) / 1000 ))
			b=$(taskset -c "$cpu" "$AS/abl-fix-$n" "$SEC" 2>/dev/null | head -1); fb=$(( $(cat $C/cpu$cpu/cpufreq/scaling_cur_freq 2>/dev/null || echo 0) / 1000 ))
			awk -v c="$cpu" -v r="$r" -v n="$n" -v a="${a:-0}" -v b="${b:-0}" -v fa="$fa" -v fb="$fb" 'BEGIN { printf "cpu%s round %s, %s lanes: full %.1f (%s), fix %.1f (%s), fix/full %+.1f%%\n", c, r, n, a / 1e3, fa, b / 1e3, fb, (a > 0 ? 100 * (b / a - 1) : 0) }'
		done; done
	done
	rm -rf "$AS"; exit 0
fi

# VERUS_* settings go to the environment in every mode (before 2026-11-30 only tid mode did, so stat / record
# runs given VERUS_V23=1 measured 2.2)
MA=(); for a in "$@"; do case "$a" in passes=[1-9]) PLACEN=${a#passes=};; starts=[1-9]|starts=[1-9][0-9]|starts=[1-9][0-9][0-9]) STARTS=${a#starts=};; VERUS_V23=[01]|VERUS_X4=*|VERUS_X5=*|VERUS_SEL=[0-9]*|VERUS_LANES=[0-9]*|VERUS_KOFF=[0-9]*|VERUS_ADDRLOG=1) export "$a";; bin=*) ;;
	expectsel=[0-9]*) EXPECTSEL=${a#expectsel=}; case "$EXPECTSEL" in *[!0-9]*) echo "bad $a"; exit 2;; esac;;
	expectbuild=[0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f]*) EXPECTBUILD=${a#expectbuild=}; case "$EXPECTBUILD" in *[!0-9a-f]*) echo "bad $a"; exit 2;; esac;; *) MA+=("$a");; esac; done; set -- ${MA[@]+"${MA[@]}"}
if [ "$MODE" = place ]; then
	grep -q VERUS_KPLACE "$BIN" || { echo "$BIN has no VERUS_KPLACE: build it with --side=NAME:COMMIT+keyplace.patch and pass bin=NAME"; exit 1; }
	# MP = the miner, WP = the process of this shell to wait for (the miner itself, or the su that started it: another
	# user's processes are invisible here, so a root miner is watched through its su and stopped through root)
	MP=""; WP=""; ROOTRUN=0
	place_stop() { [ -n "$MP" ] && if [ $ROOTRUN = 1 ]; then asroot 15 "kill $MP"; else kill "$MP"; fi 2>/dev/null; [ -n "$WP" ] && wait "$WP" 2>/dev/null; MP=""; WP=""; }
	trap place_stop EXIT
	place_start() { # sel, cpu, miner options: starts it and waits until it is ready or gone
		local kp="$1:$SEC:${PLACEN:-2}" aff i v; aff=$(printf '0x%x' $((1 << $2))); shift 2
		if [ $ROOTRUN = 0 ]; then
			VERUS_KPLACE="$kp" "$BIN" -a verus --benchmark -t 1 --cpu-affinity "$aff" --no-color "$@" > "$LOG" 2>&1 < /dev/null &
			WP=$!; MP=$WP
		else   # --time-limit: it ends by itself even if this script is killed hard
			v=$(env | grep -E '^VERUS_[A-Z0-9]+=[A-Za-z0-9:,=]*$' | grep -v '^VERUS_KPLACE=' | tr '\n' ' ')
			rm -f "$LOG.pid"
			"$SU" -c "echo \$\$ > $LOG.pid; exec env $v VERUS_KPLACE=$kp $BIN -a verus --benchmark -t 1 --cpu-affinity $aff --no-color --time-limit $((${PLACEN:-2} * NSEG * (SEC + 1) + 180)) $*" > "$LOG" 2>&1 < /dev/null &
			WP=$!; for i in $(seq 50); do [ -s "$LOG.pid" ] && break; sleep 0.1; done; MP=$(cat "$LOG.pid" 2>/dev/null)
		fi
		for i in $(seq 60); do sleep 1; kill -0 "$WP" 2>/dev/null || break; grep -qE 'KPLACE (ready|.*stopped)' "$LOG" && break; done
	}
	pfns() { # address bytes -> physical page number (hex) of every page, "-" = not present
		local first=$(($1 / 4096)) n v o=""; n=$((($1 + $2 - 1) / 4096 - first + 1))
		for v in $(asroot 20 "dd if=/proc/$MP/pagemap bs=8 skip=$first count=$n 2>/dev/null" | od -An -v -tx8 -w8); do
			v=$((16#$v)); [ $((v >> 63 & 1)) = 1 ] && o="$o,$(printf '%x' $((v & 0x7fffffffffffff)))" || o="$o,-"; done; echo "${o#,}"; }
	pages() { # label: every buffer the miner listed
		grep -oE 'KPLACE map .*' "$LOG" | while read -r _ _ name va len; do
			va=$((16#${va#va=})); echo "PAGES $1 $name offset=$((va % 4096)) len=${len#len=} pfn=$(pfns $va "${len#len=}")"; done; }
	for d in /sys/devices/system/cpu/cpu${CPUS%%,*}/cache/index*; do [ -r "$d/size" ] && echo "cache L$(cat "$d/level") $(cat "$d/type"): $(cat "$d/size"), $(cat "$d/ways_of_associativity" 2>/dev/null) ways, line $(cat "$d/coherency_line_size" 2>/dev/null)"; done
	n=0
	for cpu in $(echo "$CPUS" | tr ',' ' '); do for sel in $(echo "$SELS" | tr ',' ' '); do
		case "$sel" in key|pristine) NSEG=10;; align) NSEG=38;; lanes) NSEG=24;; *) echo "place mode: sels must be key, pristine, align or lanes"; exit 2;; esac
		n=$((n + 1)); LOG="$HOME/verus-runs/perf-place-miner.log"
		place_start "$sel" "$cpu" "$@"
		if [ $ROOTRUN = 0 ] && grep -q 'KPLACE counters unavailable.*denied' "$LOG"; then
			grep -oE 'KPLACE counters unavailable.*' "$LOG"; echo "running the benchmark process as root instead"
			place_stop; ROOTRUN=1; place_start "$sel" "$cpu" "$@"
		fi
		echo; echo "===== $(ts) process $n: cpu$cpu, $sel, pid $MP"
		grep -oE 'KPLACE .*' "$LOG"
		if ! grep -q 'KPLACE ready' "$LOG" || grep -q 'counters unavailable' "$LOG"; then echo "PLACE FAILED: the miner did not get ready, or has no counters"; tail -5 "$LOG"; place_stop; exit 1; fi
		p0=$(pages start); echo "$p0"
		for i in $(seq $((${PLACEN:-2} * NSEG * (SEC + 1) / 5 + 24))); do sleep 5; kill -0 "$WP" 2>/dev/null || break; grep -q 'KPLACE done' "$LOG" && break; done
		grep -oE 'KPLACE (seg|done).*' "$LOG"; grep -q 'KPLACE done' "$LOG" || echo "PLACE INCOMPLETE"
		p1=$(pages end); [ "${p1//PAGES end/PAGES start}" = "$p0" ] && echo "PAGES unchanged at the end" || echo "$p1"
		grep -E 'disagrees' "$LOG" | head -3
		echo "clock $(( $(cat $C/cpu$cpu/cpufreq/scaling_cur_freq 2>/dev/null || echo 0) / 1000 )) MHz"
		place_stop; sleep 3
	done; done
	echo; echo "$(ts) done"; exit 0
fi

if [ "$MODE" = picks ]; then
	grep -q 'KEYPROBE' "$BIN" || { echo "$BIN does not log its probe: build it with --side=NAME:COMMIT+keypick-log.patch and pass bin=NAME"; exit 1; }
	case ",$SELS," in *,k[!0-9]*|*,[!k]*) echo "picks mode: sels must be kN (k4, k8, k16)"; exit 2;; esac
	W=0; for cpu in $(echo "$CPUS" | tr ',' ' '); do awk -v c="$cpu" '/^processor/{p=$3} /^CPU part/ && p == c && $4 == "0xd03" {f=1} END {exit !f}' /proc/cpuinfo && W=$((W + 1)); done
	[ $W -gt 0 ] || { echo "picks mode: no Cortex-A53 among cpus $CPUS"; exit 2; }
	N=$(echo "$CPUS" | tr ',' '\n' | wc -l); export VERUS_PIN="$CPUS"; LIST=($(echo "$SELS" | tr ',' ' ')); LOG="$HOME/verus-runs/perf-picks-miner.log"
	MP=""; trap '[ -n "$MP" ] && kill "$MP" 2>/dev/null' EXIT
	for n in $(seq "${STARTS:-20}"); do
		sel=${LIST[$(((n - 1) % ${#LIST[@]}))]}
		VERUS_KEYPICK="${sel#k}" "$BIN" -a verus --benchmark -t "$N" --no-color "$@" > "$LOG" 2>&1 < /dev/null &
		MP=$!
		for i in $(seq 120); do sleep 0.5; kill -0 "$MP" 2>/dev/null || break; [ "$(grep -cE "KEYPROBE [0-9]+ [0-9]+ ${sel#k}:|keys stay on the stack" "$LOG")" -ge $W ] && break; done
		kill "$MP" 2>/dev/null; wait "$MP" 2>/dev/null; MP=""
		echo "START $n $sel $(ts) clocks $(cat $C/cpu0/cpufreq/scaling_cur_freq 2>/dev/null) $(cat $C/cpu4/cpufreq/scaling_cur_freq 2>/dev/null)"
		grep -oE 'VERUS_KEYPICK: .*|KEYPROBE .*' "$LOG"
		[ "$(grep -c 'VERUS_KEYPICK: thread .* on cpu' "$LOG")" = $W ] || echo "START $n INCOMPLETE: $(tail -1 "$LOG")"
		sleep "$SEC"
	done
	echo "$(ts) done"; exit 0
fi

if [ "$MODE" = tid ]; then
	N=$(echo "$CPUS" | tr ',' '\n' | wc -l); M0=${CPUS%%,*}; export VERUS_PIN="$CPUS"   # thread i on the i-th listed CPU; the first is measured
	case "$SELS" in default) PASSES=6;; *[!0-9]*) echo "tid mode: sels is the number of passes"; exit 2;; *) PASSES=$SELS;; esac
	LOG="$HOME/verus-runs/perf-tid-miner.log"
	"$BIN" -a verus --benchmark -t "$N" --no-color --summary-interval="$SEC" "$@" > "$LOG" 2>&1 < /dev/null &
	MP=$!; trap '[ -n "$MP" ] && kill "$MP" 2>/dev/null' EXIT
	sleep 20; kill -0 "$MP" 2>/dev/null || { echo "miner did not start:"; tail -5 "$LOG"; exit 1; }
	echo "$(ts) tid mode: $N threads on cpus $CPUS, $PASSES passes of $SEC s, worker on cpu$M0 measured"
	for pass in $(seq 1 "$PASSES"); do
		T0=""; best=-1
		for t in /proc/$MP/task/*; do   # the worker on cpu0: the busiest task whose last CPU is 0
			set -- $(sed 's/^.*) //' "$t/stat" 2>/dev/null); [ $# -ge 37 ] || continue
			[ "${37}" = "$M0" ] && [ "${12}" -gt "$best" ] && { best=${12}; T0=${t##*/}; }
		done
		[ -n "$T0" ] || { echo "no miner task on cpu$M0"; continue; }
		declare -A R0=(); for t in /proc/$MP/task/*; do R0[${t##*/}]=$(cat "$t/schedstat" 2>/dev/null); done
		w0=$(date +%s%N)
		out=$(asroot $((SEC + 60)) "$SP stat -e cpu-cycles,instructions,task-clock -t $T0 --duration $SEC" 2>&1)
		w1=$(date +%s%N); sleep 2
		k=$(grep -E '^.{0,30}Summary:' "$LOG" | tail -1 | grep -oE 'T0 [0-9.]+' | awk '{print $2}')
		cyc=$(echo "$out" | awk '$2 == "cpu-cycles" || $3 == "cpu-cycles" {gsub(/,/, "", $1); print $1; exit}')
		ins=$(echo "$out" | awk '$2 == "instructions" || $3 == "instructions" {gsub(/,/, "", $1); print $1; exit}')
		tc=$(echo "$out" | awk '/task-clock/ {gsub(/,/, "", $1); print $1; exit}')
		echo "--- $(ts) pass $pass: cpu0 worker tid $T0, online cpus $(cat $C/online), cpu$M0 clock $(( $(cat $C/cpu$M0/cpufreq/scaling_cur_freq 2>/dev/null || echo 0) / 1000 )) MHz, T0 ${k:-?} kH/s"
		awk -v c="${cyc:-0}" -v i="${ins:-0}" -v tc="${tc:-0}" -v w="$(( (w1 - w0) / 1000000 ))" -v k="${k:-0}" 'BEGIN {
			# simpleperf prints task-clock in ms
			if (tc <= 0 || k <= 0) { print "  counters incomplete"; exit }
			hs = k * 1000; printf "  task-clock %.0f ms of %d ms wall (%.0f%%) | %.0f MHz effective (cycles per task-clock) | IPC %.2f | %.0f cycles/hash, %.0f instr/hash\n",
				tc, w, 100 * tc / w, c / tc / 1000, i / c, c / (hs * w / 1000), i / (hs * w / 1000) }'
		[ -n "$cyc" ] || echo "$out" | tail -8
		echo -n "  per thread (cpu, run ms, runqueue wait ms):"
		for t in /proc/$MP/task/*; do id=${t##*/}; set -- ${R0[$id]:-0 0 0}; a=$1; b=$2
			set -- $(cat "$t/schedstat" 2>/dev/null); r=$(( ($1 - a) / 1000000 )); q=$(( ($2 - b) / 1000000 ))
			[ $r -gt 100 ] || continue
			echo -n " [$(sed 's/^.*) //' "$t/stat" | awk '{print $37}') $r $q]"; done; echo
		unset R0
	done
	kill "$MP" 2>/dev/null; wait "$MP" 2>/dev/null; MP=""
	echo "$(ts) last summaries:"; grep -E 'Summary:' "$LOG" | tail -"$PASSES"
	exit 0
fi

TMPD="$HOME/verus-runs/perf"; mkdir -p "$TMPD"
DATA=/data/local/tmp/verus-perf-$$.data
DIS="$TMPD/disasm.txt"; DISOK=0; DISBIN=""
MP=""
cleanup() { [ -n "$MP" ] && kill "$MP" 2>/dev/null; asroot 15 "rm -f $DATA" 2>/dev/null; rm -f "$DIS"; }
trap cleanup EXIT

rate_hs() { # miner log -> mean H/s of the "Total:" lines after the first two
	grep -oE 'Total: [0-9.]+ [kMG]?H/s' "$1" | awk 'NR > 2 {v = $2; u = $3; if (u ~ /^k/) v *= 1e3; else if (u ~ /^M/) v *= 1e6; else if (u ~ /^G/) v *= 1e9; s += v; n++} END {if (n) printf "%.0f", s / n; else print 0}'
}
nsum() { grep -c 'Accounting: ' "$1"; }   # one-second reports so far
next_report() { # wait until the next one-second report, so that a window starts on a report boundary (at most ~2 s)
	local n i; n=$(nsum "$LOG"); [ "$n" -gt 0 ] || return
	for i in $(seq 40); do sleep 0.05; [ "$(nsum "$LOG")" -gt "$n" ] && return; done; }
win_hs() { # miner log, reports before the window, number of reports to use -> their mean H/s
	grep -oE '(Summary: [0-9.]+ [kMG]?H/s|Accounting: [0-9.]+ s)' "$1" | awk -v a="$2" -v c="$3" '
		$1 == "Summary:" { v = $2; u = $3; if (u ~ /^k/) v *= 1e3; else if (u ~ /^M/) v *= 1e6; else if (u ~ /^G/) v *= 1e9; next }
		{ n++; if (n > a && n <= a + c) { h += v * $2; t += $2 } } END { printf "%.0f", (t > 0 ? h / t : 0) }'
}
worker_tid() { local t r x b=-1 w=""; for t in /proc/$MP/task/*; do r=0; read -r r x < "$t/schedstat"; [ "${r:-0}" -gt "$b" ] && { b=$r; w=${t##*/}; }; done 2>/dev/null; echo "$w"; }
stat_pass() { # title events
	local out n0 w0 w1 r0=0 q0=0 r1=0 q1=0 x tid; tid=$(worker_tid); next_report; n0=$(nsum "$LOG")
	w0=$(date +%s%N); read -r r0 q0 x 2>/dev/null < "/proc/$MP/task/$tid/schedstat"
	out=$(asroot $((SEC + 60)) "$SP stat -e $2 -p $MP --duration $SEC" 2>&1)
	w1=$(date +%s%N); read -r r1 q1 x 2>/dev/null < "/proc/$MP/task/$tid/schedstat"
	local all hs src=window; all=$(rate_hs "$LOG"); hs=$(win_hs "$LOG" "$n0" "$SEC")
	[ "${hs:-0}" -gt 0 ] || { hs=$all; src="since the start: this build has no per-second report"; }
	echo "--- $1 (hashrate so far $(awk -v h="$all" 'BEGIN {printf "%.1f kH/s", h / 1e3}'))"
	awk -v h="$hs" -v s="$src" -v r=$((r1 - r0)) -v q=$((q1 - q0)) -v w=$((w1 - w0)) 'BEGIN {
		printf "  %s: %.2f kH/s; worker CPU time %.2f%%, waiting for the CPU %.2f%%", s, h / 1e3, 100 * r / w, 100 * q / w
		if (r > 0) printf ", %.2f kH/s per CPU second", h / 1e3 * w / r; printf "\n" }'
	echo "$out" | awk -v hs="$hs" -v all="$all" -v p1="${P1MHZ:-0}" '
		/Total test time/ { for (i = 1; i <= NF; i++) if ($i + 0 > 0) { dur = $i + 0; break } }
		{ c = $1; gsub(/,/, "", c) }
		c ~ /^[0-9]+$/ && $2 ~ /^[A-Za-z]/ { n++; name[n] = $2; cnt[$2] = c + 0 }
		END {
			if (!n) { print "  (could not read the counters)"; exit }
			if (dur <= 0) dur = 1
			printf "  %-26s %16s %14s %12s\n", "event", "count", "per second", "per hash"
			for (i = 1; i <= n; i++) { e = name[i]; printf "  %-26s %16.0f %14.0f %12s\n", e, cnt[e], cnt[e] / dur, (hs > 0 ? sprintf("%.2f", cnt[e] / dur / hs) : "n/a") }
			if (cnt["cpu-cycles"] > 0 && cnt["instructions"] > 0) printf "  IPC %.2f, effective clock %.0f MHz\n", cnt["instructions"] / cnt["cpu-cycles"], cnt["cpu-cycles"] / dur / 1e6
			# more events than the core has counters: the kernel time-shares them and simpleperf scales the counts. On the
			# S10 (0007, 0013) pass 2 counted 14-16% too few cycles. Pass 1 is the one to use for cycles/hash then.
			if (p1 > 0 && cnt["cpu-cycles"] > 0 && cnt["cpu-cycles"] / dur / 1e6 < 0.98 * p1) printf "  WARNING: cycles here are %.0f%% of pass 1 (%.0f vs %.0f MHz): this pass has more events than the core has counters, so its counts are scaled estimates. Use pass 1 for cycles/hash.\n", 100 * cnt["cpu-cycles"] / dur / 1e6 / p1, cnt["cpu-cycles"] / dur / 1e6, p1
			if (cnt["cpu-cycles"] > 0 && all > 0 && all != hs) printf "  cycles/hash with the rate since the start (the method before 2026-12-22): %.2f\n", cnt["cpu-cycles"] / dur / all
			if (cnt["branch-instructions"] > 0) printf "  branch-miss rate %.2f%% of branches\n", 100 * cnt["branch-misses"] / cnt["branch-instructions"]
			else if (cnt["branch-loads"] > 0) printf "  branch-miss rate %.2f%% of branches\n", 100 * cnt["branch-load-misses"] / cnt["branch-loads"]
			if (cnt["L1-dcache-loads"] > 0) printf "  L1d miss rate %.3f%% of loads\n", 100 * cnt["L1-dcache-load-misses"] / cnt["L1-dcache-loads"]
		}'
	echo "$out" | grep -iE 'error|fail|not supported|denied' | head -5
}
record_pass() {
	echo "--- where the $REV samples are ($SEC s, 2000 samples/s)"
	asroot $((SEC + 60)) "$SP record -e $REV -f 2000 -p $MP --duration $SEC -o $DATA" 2>&1 | grep -vE '^$' | tail -4
	echo "by symbol:"
	asroot 120 "$SP report -i $DATA --sort dso,symbol" 2>&1 | grep -E '%' | sed -n 1,12p | cut -c1-170
	local hot; hot=$(asroot 120 "$SP report -i $DATA --sort dso,vaddr_in_file" 2>&1 | grep -E '%' | grep ccminer | sed -n "1,$([ "$MODE" = full ] && echo 20000 || echo 80)p")
	if [ -z "$hot" ]; then echo "(this simpleperf has no per-address report)"; return; fi
	if [ $DISOK = 0 ] || [ "$DISBIN" != "${RB:-$BIN}" ]; then   # disassemble the binary this run used (bin:NAME runs have their own)
		local od; od=$(command -v llvm-objdump || command -v objdump); DISOK=0; DISBIN=${RB:-$BIN}
		[ -n "$od" ] && "$od" -d --no-show-raw-insn "$DISBIN" > "$DIS" 2>/dev/null && [ -s "$DIS" ] && DISOK=1
	fi
	if [ $DISOK = 1 ] && [ "$MODE" = full ]; then
		echo "every instruction of the functions with >= 2% of the samples (% of all samples):"
		echo "$hot" | awk '{p = $1; a = $NF; sub(/^0x/, "", a); print "H", tolower(a), p}' | cat - "$DIS" | awk '
			$1 == "H" { pc[$2] = $3 + 0; next }
			/^[0-9a-f]+ <.*>:$/ { nf++; fname[nf] = $2; first[nf] = n + 1; next }
			nf && /^ *[0-9a-f]+:/ { a = $1; sub(/:$/, "", a); sub(/^0+/, "", a); n++; line[n] = $0; fl[n] = nf; if (a in pc) { h[n] = pc[a]; tot[nf] += pc[a] } }
			END { for (i = 1; i <= n; i++) if (tot[fl[i]] >= 2) {
					if (i == first[fl[i]]) printf "== %s: %.2f%%\n", fname[fl[i]], tot[fl[i]]
					s = line[i]; gsub(/[ \t]+/, " ", s); sub(/ <[^>]*>$/, "", s)
					printf "%s%s\n", (i in h ? sprintf("%5.2f", h[i]) : "     "), s } }' | cut -c1-110
		asroot 15 "rm -f $DATA" 2>/dev/null
		return
	fi
	echo "hottest instructions (% of all samples; 2 lines of context; '....' = gap):"
	if [ $DISOK = 1 ]; then
		echo "$hot" | awk '{p = $1; a = $NF; sub(/^0x/, "", a); print "H", tolower(a), p}' | cat - "$DIS" | awk '
			$1 == "H" { pc[$2] = $3; next }
			/^[0-9a-f]+ <.*>:$/ { fn = $2; next }
			{ a = $1; sub(/:$/, "", a); sub(/^0+/, "", a); n++; line[n] = $0; f[n] = fn; if (a in pc) { hotl[n] = pc[a]; for (k = n - 2; k <= n + 2; k++) want[k] = 1 } }
			END { last = 0; lf = ""
				for (i = 1; i <= n; i++) if (want[i]) {
					if (f[i] != lf) { print "  in " f[i]; lf = f[i] } else if (last && i != last + 1) print "  ...."
					printf "  %7s %s\n", (i in hotl ? hotl[i] : ""), line[i]; last = i } }' | cut -c1-150 | head -400
	else
		echo "(no objdump: addresses only)"; echo "$hot" | head -60
	fi
	asroot 15 "rm -f $DATA" 2>/dev/null
}

for cpu in $(echo "$CPUS" | tr ',' ' '); do
	echo "$ALLOWED" | grep -qx "$cpu" || { echo "$(ts) cpu$cpu is not in the allowed set, skipped"; continue; }
	for sel in $(echo "$SELS" | tr ',' ' '); do
		LOG="$TMPD/miner-cpu$cpu-$sel.log"; RB="$BIN"; BSEL=""; case "$sel" in bin:*) b=${sel#bin:}; case "$b" in *:*) BSEL=${b#*:};; esac; RB=$(binpath "${b%%:*}");; esac
		( unset VERUS_SEL VERUS_LANES VERUS_SEL1 VERUS_PRE1 VERUS_X3 VERUS_SELMAP VERUS_SORT VERUS_BUFOFF VERUS_KEYPICK
		  [ -n "$BSEL" ] && export VERUS_SEL="$BSEL"
		  case "$sel" in default|bin:*) ;; sort) export VERUS_SORT=1;; sort2) export VERUS_SORT=2;; l1) export VERUS_LANES=1;; s[0-9]*) export VERUS_SEL1="${sel#s}";; b[0-9]*) export VERUS_BUFOFF="${sel#b}";; k[0-9]*|kpack) export VERUS_KEYPICK="${sel#k}";; x3*) export VERUS_X3=1 VERUS_SEL="${sel#x3}";; *) export VERUS_SEL="$sel";; esac
		  exec "$RB" -a verus --benchmark -t 1 --cpu-affinity "$(printf '0x%x' $((1 << cpu)))" --no-color --summary-interval=1 "$@" ) > "$LOG" 2>&1 < /dev/null &
		MP=$!
		sleep 10
		kill -0 "$MP" 2>/dev/null || { echo "$(ts) miner did not start on cpu$cpu:"; tail -5 "$LOG"; MP=""; continue; }
		echo
		BF=$(builtfrom "$RB"); WANT=""
		ONE=""; case "$sel" in [0-9]*) WANT=$sel;; bin:*:*) WANT=$BSEL;; x3[0-9]*) WANT=${sel#x3};; s[0-9]*) WANT=${sel#s}; ONE=one;; default|bin:*) WANT=$EXPECTSEL;; esac
		echo "===== $(ts) cpu$cpu, VERUS_SEL=$sel$([ "$RB" != "$BIN" ] && echo " (${RB##*/})"): $(grep -m1 -oE 'Verus thread.*' "$LOG"); binary $RB, built from $BF; clock $(( $(cat $C/cpu$cpu/cpufreq/scaling_cur_freq 2>/dev/null || echo 0) / 1000 )) of $(( $(cat $C/cpu$cpu/cpufreq/cpuinfo_max_freq 2>/dev/null || echo 0) / 1000 )) MHz; threads on cpus $(for t in /proc/$MP/task/*/stat; do awk '{print $39}' "$t" 2>/dev/null; done | sort -n | tr '\n' ' ')"
		grep -E 'VERUS_BUFOFF=|VERUS_KEYPICK:|Verus addr' "$LOG" | sed -E 's/^.*(VERUS_BUFOFF=|VERUS_KEYPICK:|Verus addr)/  \1/'
		if ! selcheck "$WANT" "$LOG" "cpu$cpu $sel" $ONE || { [ -n "$EXPECTBUILD" ] && case "$BF" in "$EXPECTBUILD"*|"${EXPECTBUILD:0:7}") false;; *) echo "BUILD CHECK FAILED: expected $EXPECTBUILD, binary built from $BF";; esac; }; then
			kill "$MP" 2>/dev/null; wait "$MP" 2>/dev/null; echo "$(ts) stopped: wrong binary or SEL"; exit 1; fi
		case "$MODE" in stat|both)
			P1MHZ=0; stat_pass "counters, pass 1" "$EV1" | tee "$TMPD/pass1.txt"
			P1MHZ=$(grep -oE 'effective clock [0-9]+' "$TMPD/pass1.txt" | grep -oE '[0-9]+$' || echo 0)
			[ -n "$EV2" ] && [ "$EV2" != cpu-cycles ] && stat_pass "counters, pass 2 (cache / TLB)" "$EV2";; esac
		case "$MODE" in record|both|full) record_pass;; esac
		echo "--- $(ts) final hashrate $(awk -v h="$(rate_hs "$LOG")" 'BEGIN {printf "%.1f kH/s", h / 1e3}'), clock now $(( $(cat $C/cpu$cpu/cpufreq/scaling_cur_freq 2>/dev/null || echo 0) / 1000 )) MHz"
		kill "$MP" 2>/dev/null; wait "$MP" 2>/dev/null; MP=""
		sleep 3
	done
done
echo
echo "$(ts) done"

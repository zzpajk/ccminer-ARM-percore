#!/usr/bin/env bash
# phone-load.sh [seconds] [diag] - what is the phone's CPU actually doing while "idle"? Read-only.
# "diag" adds the clock settings and real speed: cpufreq policies (governor, min / max limits, cpuinfo_cur_freq),
# time_in_state over the interval, devfreq buses (memory / interconnect), thermal zones, cpuidle, and with su +
# simpleperf the real cycles per CPU over 5 s (system-wide, so a running miner keeps the CPUs busy).
# Prints the load average, the real busy % of every CPU measured over [seconds] (default 10) from /proc/stat,
# the number of running and blocked (D-state) tasks, the D-state tasks by name (they count in the load
# average without using CPU), and the processes using the most CPU. Uses Android root (su) when available,
# because without it Android hides other apps' processes from Termux.
#
# phone-load.sh prod [WINDOWS] [MINUTES] [DELAY]   and later   phone-load.sh prod-report
# Who takes CPU time away from the miner the phone runs in normal use? A benchmark cannot show that: the job runner
# does not poll, the watchdog and the pool connection are idle. "prod" starts a small root process that outlives this
# job, waits DELAY minutes (default 10, so that a miner paused for this job is back), takes WINDOWS + 1 (default 3 + 1)
# snapshots of /proc MINUTES (default 20) apart and ends. It starts, stops and changes nothing, and sleeps in between.
# "prod-report" prints the CPU time every miner thread missed and who used it. Neither the miner's command line nor
# any other argument is recorded (pool, wallet), only the script names of bash / sh / node processes.
#
# phone-load.sh startprobe
# How does a process started from an ADB shell differ from one started in Termux? Prints the core groups (cpuset), the
# scheduler boost group, the oom score and the allowed CPUs of Termux, of adbd and of an ADB shell seen while it runs,
# plus what a screen-off test needs. Turns the screen off once for 10 s and back on; changes nothing else.
set -u
PW="$HOME/.prodwatch"
if [ "${1:-}" = startprobe-stop ]; then   # end a probe that outlived its job (only processes running that one script)
	SU=""; for s in /system/bin/su /system/xbin/su /sbin/su /debug_ramdisk/su /data/adb/magisk/su; do [ -x "$s" ] && { SU=$s; break; }; done
	[ -n "$SU" ] || { echo "needs root (Android su)"; exit 1; }
	Q="$PW.probe.sh"; left() { "$SU" -c "for p in /proc/[0-9]*; do a=\$(tr '\\0' ' ' < \$p/cmdline 2>/dev/null); case \"\$a\" in 'sh $Q'*|'/system/bin/sh $Q'*) echo \"\${p#/proc/} \$a\";; esac; done" </dev/null 2>/dev/null; }
	L=$(left); echo "found: ${L:-none}"
	echo "$L" | while read -r p a; do [ -n "$p" ] && "$SU" -c "kill $p" </dev/null; done
	sleep 2; L=$(left); echo "left: ${L:-none}"; [ -z "$L" ]; exit
fi
if [ "${1:-}" = startprobe ]; then
	SU=""; for s in /system/bin/su /system/xbin/su /sbin/su /debug_ramdisk/su /data/adb/magisk/su; do [ -x "$s" ] && { SU=$s; break; }; done
	[ -n "$SU" ] || { echo "needs root (Android su)"; exit 1; }
	cat > "$PW.probe.sh" <<'EOS'
PATH=$PATH:/system/bin   # the job runner's PATH has only Termux's programs
show() { # pid label
	echo "$2 (pid $1, $(cat /proc/$1/comm)): uid $(awk '/^Uid/ {print $2}' /proc/$1/status), allowed cpus $(awk '/^Cpus_allowed_list/ {print $2}' /proc/$1/status), oom_score_adj $(cat /proc/$1/oom_score_adj), selinux $(tr -d '\0' < /proc/$1/attr/current), nice $(awk '{n = split($0, a, ") "); split(a[n], b, " "); print b[17]}' /proc/$1/stat)"
	echo "    groups: $(tr '\n' ' ' < /proc/$1/cgroup)"
}
scr() { echo "screen $1: $(timeout 6 dumpsys power 2>&1 | grep -E 'mWakefulness=|Display Power' | tr -s ' ' | tr '\n' ';') nfc $(timeout 6 dumpsys nfc 2>/dev/null | grep -m 1 mScreenState=); focus $(timeout 6 dumpsys window 2>/dev/null | grep -m 1 mCurrentFocus)"
	for f in /sys/class/backlight/*/brightness /sys/class/backlight/*/actual_brightness /sys/class/backlight/*/bl_power /sys/class/lcd/*/lcd_power; do [ -r $f ] && echo "    $f = $(cat $f)"; done; }
echo "android $(getprop ro.build.version.release), sdk $(getprop ro.build.version.sdk); root: $(id)"
echo "dumpsys: $(command -v dumpsys), sh ${KSH_VERSION:-not mksh}, date $(date +%T)"
echo "  mounts: $(grep -E 'cpuset|stune|cpuctl|memcg|schedtune' /proc/mounts | cut -d' ' -f2,4 | tr '\n' ';')"
show $1 "this Termux job"; show $$ "root shell started by su"
for n in magiskd com.termux; do p=$(pidof $n | cut -d' ' -f1); [ -n "$p" ] && show $p $n; done
A=$(pidof adbd | cut -d' ' -f1); [ -n "$A" ] && show $A adbd || echo "adbd is not running"
echo "stock foreground cpus at boot (init files): $(grep -hE 'cpuset/foreground/cpus' /init*.rc /vendor/etc/init/*.rc /vendor/etc/init/hw/*.rc /system/etc/init/*.rc 2>/dev/null | tr -s ' ' | sort -u | tr '\n' ';')"
# the dashboard reads the phone over ADB about once a minute: catch one of its shells as the reference
if [ -n "$A" ]; then s0=$SECONDS; hit=""
	while [ $((SECONDS - s0)) -lt 66 ] && [ -z "$hit" ]; do
		hit=$(ps -A -o PID,PPID 2>/dev/null | awk -v a=$A '$2 == a {print $1; exit}'); [ -n "$hit" ] && { show $hit "real ADB shell" 2>/dev/null; break; }; sleep 0.05; done
	[ -n "$hit" ] || echo "no ADB shell seen in 66 s"; fi
scr before; input keyevent 223; sleep 10; scr "after sleep key"; input keyevent 224; sleep 2; scr "after wake key"
EOS
	timeout 110 "$SU" -c "timeout 105 /system/bin/sh $PW.probe.sh $$" </dev/null 2>&1; rm -f "$PW.probe.sh"
	echo "adb in Termux: $(command -v adb || echo none); setpriv: $(command -v setpriv || echo none); readelf: $(command -v readelf llvm-readelf | tr '\n' ' ')"
	echo "watchdog, keep in front: $(grep -c 'keep in front' "$HOME/.verusproxy/boot.log" 2>/dev/null) lines, last: $(grep 'keep in front' "$HOME/.verusproxy/boot.log" 2>/dev/null | tail -3 | tr '\n' ';')"
	exit 0
fi
if [ "${1:-}" = prod ] || [ "${1:-}" = prod-report ]; then
	SU=""; for s in /system/bin/su /system/xbin/su /sbin/su /debug_ramdisk/su /data/adb/magisk/su; do [ -x "$s" ] && { SU=$s; break; }; done
	[ -n "$SU" ] || { echo "needs root (Android su)"; exit 1; }
fi
if [ "${1:-}" = prod ]; then
	W="${2:-3}"; M="${3:-20}"; D="${4:-10}"
	for v in "$W" "$M" "$D"; do case "$v" in ''|*[!0-9]*) echo "numbers only"; exit 2;; esac; done
	[ "$W" -ge 1 ] && [ "$M" -ge 1 ] && [ $((D + W * M)) -le 720 ] || { echo "at least 1 window of 1 minute, 12 h at most"; exit 2; }
	if [ -f "$PW.pid" ] && [ "$(cat "/proc/$(cat "$PW.pid")/comm" 2>/dev/null)" = prodwatch ]; then echo "a sampler is already running"; exit 1; fi
	rm -f "$PW".snap.* "$PW.done"
	cat > "$PW.sh" <<'EOS'
o=$1; w=$2; m=$3; d=$4
umask 022; echo prodwatch > /proc/$$/comm; echo $$ > $o.pid
snap() {
	echo @uptime; cat /proc/uptime
	echo @stat; grep -E "^(cpu[0-9]|processes|ctxt)" /proc/stat
	for c in /sys/devices/system/cpu/cpu[0-9]*; do echo "@freq ${c##*/}"; cat $c/cpufreq/stats/time_in_state; done
	echo @irq; cat /proc/interrupts
	echo @proc; cat /proc/[0-9]*/stat
	for p in /proc/[0-9]*; do
		n=""; read -r n < $p/comm
		case "$n" in
		ccminer*) echo "@miner ${p#/proc/} $(grep Cpus_allowed_list $p/status | tr -s "\t" " ") cpuset $(cat $p/cpuset)"
			for t in $p/task/*; do echo "@thread ${t##*/} $(cat $t/schedstat || echo 0 0 0) $(cat $t/stat)"; done;;
		bash|sh|node|python*) echo "@label ${p#/proc/} $(tr "\0" "\n" < $p/cmdline | grep -oE "[A-Za-z0-9_-]+\.(sh|js|py)$|verusproxy-setup" | head -2 | tr "\n" " ")";;
		esac
	done
	echo "@cpusets foreground $(cat /dev/cpuset/foreground/cpus) background $(cat /dev/cpuset/background/cpus) system-background $(cat /dev/cpuset/system-background/cpus)"
}
sleep $((d * 60)); i=0
while :; do snap > $o.snap.$i 2>/dev/null; [ $i -ge $w ] && break; i=$((i + 1)); sleep $((m * 60)); done
echo done > $o.done; rm -f $o.pid
EOS
	timeout 20 "$SU" -c "setsid sh $PW.sh $PW $W $M $D </dev/null >/dev/null 2>&1 &" </dev/null
	sleep 2; p=$("$SU" -c "cat $PW.pid" </dev/null 2>/dev/null)
	echo "$(date '+%F %T') sampler pid ${p:-NOT STARTED}: $((W + 1)) snapshots $M min apart, the first in $D min"
	[ -n "$p" ]; exit
fi
if [ "${1:-}" = prod-report ]; then
	n=$("$SU" -c "ls $PW.snap.* | wc -l" </dev/null 2>/dev/null)
	echo "$(date '+%F %T') $n snapshots, sampler $("$SU" -c "[ -f $PW.done ] && echo finished || echo NOT finished" </dev/null)"
	[ "${n:-0}" -ge 2 ] || exit 1
	T="$HOME/.prodwatch.tmp"; i=0; while [ $i -lt "$n" ]; do timeout 20 "$SU" -c "cat $PW.snap.$i" </dev/null > "$T.$i"; i=$((i + 1)); done
	rep() { # first last detail
		awk -v detail="$3" -v hz="$(getconf CLK_TCK 2>/dev/null || echo 100)" '
		FNR == 1 { fi++ }
		$1 == "@miner" { mi[fi] = $2; if (fi == 2) minfo = $0; next }
		$1 == "@label" { lb[$2] = $3 " " $4; next }
		$1 == "@cpusets" { cs = $0; next }
		$1 == "@thread" { a = index($0, "("); b = match($0, /\)[^)]*$/); split(substr($0, b + 2), r, " "); k = $2 SUBSEP r[20]
			run = $3 / 1e9; if (run <= 0) run = (r[12] + r[13]) / hz
			if (fi == 1) { tr[k] = run; tw[k] = $4 / 1e9; ts[k] = $5 } else if (k in tr) { tn[++nt] = $2; tc[nt] = r[37]; t1[nt] = run - tr[k]; t2[nt] = $4 / 1e9 - tw[k]; t3[nt] = $5 - ts[k] } next }
		/^@/ { sec = $1; cpu = $2; next }
		sec == "@uptime" { up[fi] = $1; next }
		sec == "@stat" { if ($1 ~ /^cpu/) { for (i = 2; i <= 8; i++) st[fi, $1, i] = $i; if (fi == 2) cn[++nc] = $1 } else ct[fi, $1] = $2; next }
		sec == "@freq" { if (fi == 1) f0[cpu, $1] = $2; else { d = $2 - f0[cpu, $1]; ft[cpu] += d; fs[cpu] += d * $1 } next }
		sec == "@irq" { if ($1 !~ /:$/) { ncol = NF; next }
			for (i = 2; i <= ncol + 1 && i <= NF; i++) { if ($i !~ /^[0-9]+$/) break
				if (fi == 1) q[$1, i] = $i; else { qt[i] += $i - q[$1, i]; if (i == 2) { q0[$1] = $i - q[$1, i]; qn[$1] = $(ncol + 2) " " $NF } } } next }
		sec == "@proc" { a = index($0, "("); b = match($0, /\)[^)]*$/); if (!a || !b) next
			nm = substr($0, a + 1, b - a - 1); if (split(substr($0, b + 2), r, " ") < 20) next
			k = $1 + 0 SUBSEP r[20]; o = r[12] + r[13]; c = r[14] + r[15]
			if (fi == 1) { po[k] = o; pc[k] = c } else { dn[++np] = nm; dp[np] = $1 + 0; d1[np] = o - po[k]; d2[np] = c - pc[k] } }
		END {
			w = up[2] - up[1]; for (c in ft) if (fs[c] / ft[c] > hi) hi = fs[c] / ft[c]
			for (i = 1; i <= nt; i++) if (t1[i] / w > 0.5) { c = "cpu" tc[i]; l = 100 * (1 - t1[i] / w); slow = (fs[c] / ft[c] < 0.85 * hi); if (slow) { A += l; na++ } else { B += l; nb++ }
				line[tc[i]] = sprintf("  worker on %s (mean clock %.0f MHz): ran %.2f%%, waited %.2f%%, %.0f switches/s", c, fs[c] / ft[c] / 1000, 100 * t1[i] / w, 100 * t2[i] / w, t3[i] / w) }
				else { o1 += t1[i]; no++ }
			printf "window %.0f s, uptime %.0f to %.0f s, miner %s: %d slow-core workers missed %.2f%% of one CPU in total, %d fast-core workers %.2f%%; the miner'"'"'s other %d threads used %.2f%%\n", w, up[1], up[2], (mi[1] == "" || mi[2] == "" ? "NOT RUNNING" : mi[1] == mi[2] ? "same process" : "RESTARTED"), na, A, nb, B, no, 100 * o1 / w
			for (i = 1; i <= np; i++) if (dn[i] !~ /^ccminer/) all += d1[i] + d2[i]
			printf "  all other processes that lived through the window (with their finished children): %.2f%% of one CPU; %.1f new processes/s, %.0f context switches/s\n", all / hz / w * 100, (ct[2, "processes"] - ct[1, "processes"]) / w, (ct[2, "ctxt"] - ct[1, "ctxt"]) / w
			if (!detail) exit
			print "  " minfo; print "  " cs
			for (c = 0; c < 16; c++) if (c in line) print line[c]
			for (j = 1; j <= nc; j++) { c = cn[j]; printf "  %s:", c; split("- user nice system idle iowait irq softirq", nmz, " "); for (i = 2; i <= 8; i++) printf " %s %.1f", nmz[i], (st[2, c, i] - st[1, c, i]) / hz / w * 100; printf " | interrupts %.0f/s\n", qt[substr(c, 4) + 2] / w }
			print "  processes, % of one CPU, own + finished children:"
			for (t = 1; t <= 45; t++) { m = 0; for (i = 1; i <= np; i++) if (!(i in u) && (!m || d1[i] + d2[i] > d1[m] + d2[m])) m = i
				if (!m || d1[m] + d2[m] <= 0) break; u[m] = 1; printf "    %6.3f + %6.3f  %s %s\n", d1[m] / hz / w * 100, d2[m] / hz / w * 100, dn[m], lb[dp[m]] }
			printf "  top interrupts on cpu0 (per second):"
			for (t = 1; t <= 8; t++) { m = ""; for (i in q0) if (!(i in uq) && (m == "" || q0[i] > q0[m])) m = i
				if (m == "" || q0[m] <= 0) break; uq[m] = 1; printf "%s %s %s %.0f", (t > 1 ? "," : ""), m, qn[m], q0[m] / w }
			printf "\n" }' "$T.$1" "$T.$2"; }
	i=1; while [ $i -lt "$n" ]; do rep $((i - 1)) $i 0; i=$((i + 1)); done
	echo "== all windows together"; rep 0 $((n - 1)) 1
	rm -f "$T".*
	echo "== Android services that are not simply running or stopped"
	"$SU" -c 'getprop | grep "init.svc\." | grep -vE "\[(running|stopped)\]"' </dev/null 2>/dev/null
	echo "== init messages in the kernel log (which covers $("$SU" -c 'dmesg' </dev/null 2>/dev/null | sed -n '1p;$p' | grep -oE '[0-9]+\.[0-9]+' | tr '\n' ' '))"
	"$SU" -c 'dmesg' </dev/null 2>/dev/null | grep -E 'init: ' | sed -E 's/^\[[^]]*\] *//; s/[0-9]+/N/g' | sort | uniq -c | sort -rn | head -15 | cut -c1-200
	exit 0
fi
SEC="${1:-10}"; DIAG=0; [ "${2:-}" = diag ] && DIAG=1
case "$SEC" in ''|*[!0-9]*|0) SEC=10;; esac
SU=""
for s in /system/bin/su /system/xbin/su /sbin/su /debug_ramdisk/su /data/adb/magisk/su; do [ -x "$s" ] && { SU=$s; break; }; done
asroot() { if [ -n "$SU" ]; then timeout 30 "$SU" -c "$1" </dev/null 2>/dev/null; else sh -c "$1" 2>/dev/null; fi; }

echo "$(date '+%F %T') load: $(cut -d' ' -f1-3 /proc/loadavg)  su: ${SU:-none, so processes of other apps are hidden}"
grep -E '^procs_(running|blocked)' /proc/stat | tr '\n' ' '; echo

snap() { grep -E '^cpu[0-9]+ ' /proc/stat; }
a=$(snap); sleep "$SEC"; b=$(snap)
echo "CPU busy % over ${SEC} s (100 = fully used):"
paste <(echo "$a") <(echo "$b") | awk '{
	n = (NF) / 2; ia = $5 + $6; ib = $(n+5) + $(n+6); ta = 0; tb = 0
	for (i = 2; i <= n; i++) ta += $i; for (i = n + 2; i <= NF; i++) tb += $i
	dt = tb - ta; di = ib - ia; printf "  %s %5.1f%%\n", $1, (dt > 0 ? 100 * (dt - di) / dt : 0) }'
for c in /sys/devices/system/cpu/cpu[0-9]*; do printf '%s ' "$(( $(cat $c/cpufreq/scaling_cur_freq 2>/dev/null || echo 0) / 1000 ))"; done | sed 's/^/clocks MHz: /'; echo

echo "tasks in D state (count in the load average, use no CPU):"
asroot 'for p in /proc/[0-9]*/task/[0-9]*; do s=$(cut -d" " -f3 $p/stat 2>/dev/null); [ "$s" = D ] && cat $p/comm 2>/dev/null; done' | sort | uniq -c | sort -rn | head -15 | sed 's/^/  /'

echo "top CPU users:"
asroot 'top -b -n 1 -m 15 2>/dev/null || top -n 1 -m 15' | sed -n '1,25p' | cut -c1-150

[ "$DIAG" = 1 ] || exit 0
C=/sys/devices/system/cpu
echo "=== cpufreq policies"
for pd in $C/cpufreq/policy*; do
	[ -d "$pd" ] || continue
	echo "  ${pd##*/}: cpus $(cat $pd/related_cpus 2>/dev/null) gov $(cat $pd/scaling_governor 2>/dev/null) cur $(cat $pd/scaling_cur_freq 2>/dev/null) hw $(asroot "cat $pd/cpuinfo_cur_freq") min $(cat $pd/scaling_min_freq 2>/dev/null) max $(cat $pd/scaling_max_freq 2>/dev/null) of $(cat $pd/cpuinfo_min_freq 2>/dev/null)-$(cat $pd/cpuinfo_max_freq 2>/dev/null)"
	echo "    available: $(cat $pd/scaling_available_frequencies 2>/dev/null | cut -c1-200)"
done
tis() { for pd in $C/cpufreq/policy*; do [ -r "$pd/stats/time_in_state" ] && sed "s|^|${pd##*/} |" "$pd/stats/time_in_state"; done; }
a=$(tis); sleep 5; b=$(tis)
echo "=== time_in_state over 5 s (policy MHz share%)"
paste <(echo "$a") <(echo "$b") | awk '{ d = $6 - $3; if (d > 0) { t[$1] += d; f[$1, $2] = d; k[$1] = k[$1] " " $2 } }
	END { for (p in t) { n = split(k[p], q, " "); o = ""; for (i = 1; i <= n; i++) o = o sprintf(" %d:%.0f%%", q[i] / 1000, 100 * f[p, q[i]] / t[p]); print "  " p o } }'
echo "=== devfreq"
for d in /sys/class/devfreq/*; do [ -d "$d" ] || continue
	echo "  ${d##*/}: cur $(cat $d/cur_freq 2>/dev/null) min $(cat $d/min_freq 2>/dev/null) max $(cat $d/max_freq 2>/dev/null) gov $(cat $d/governor 2>/dev/null) avail $(cat $d/available_frequencies 2>/dev/null | cut -c1-120)"; done
echo "=== thermal zones"
for z in /sys/class/thermal/thermal_zone*; do printf '  %s=%s' "$(cat $z/type 2>/dev/null)" "$(cat $z/temp 2>/dev/null)"; done; echo
for z in /sys/class/thermal/cooling_device*; do printf '  %s:%s/%s' "$(cat $z/type 2>/dev/null)" "$(cat $z/cur_state 2>/dev/null)" "$(cat $z/max_state 2>/dev/null)"; done; echo
echo "=== cpuidle (cpu0, cpu4): state name disable"
for c in 0 4; do for st in $C/cpu$c/cpuidle/state*; do [ -d "$st" ] && printf '  cpu%s %s %s %s\n' "$c" "${st##*/}" "$(cat $st/name)" "$(cat $st/disable 2>/dev/null)"; done; done
echo "=== kernel $(uname -r); $(getprop ro.build.fingerprint 2>/dev/null); bootloader $(getprop ro.bootloader 2>/dev/null); hw $(getprop ro.hardware 2>/dev/null)"
grep -m3 -E "Hardware|CPU part|CPU revision" /proc/cpuinfo | sed 's/^/  /'
SP=""
for s in /system/bin/simpleperf /system/xbin/simpleperf /apex/com.android.runtime/bin/simpleperf; do asroot "[ -x $s ] && echo y" | grep -q y && { SP=$s; break; }; done
if [ -n "$SU" ] && [ -n "$SP" ]; then
	echo "=== real cycles per CPU over 5 s (simpleperf stat -a --per-core; MHz = cycles / 5e6)"
	asroot "$SP stat -a --per-core -e cpu-cycles,instructions --duration 5 2>&1" | grep -E "cpu-cycles|instructions" | head -20 | sed 's/^/  /'
else echo "=== no su or simpleperf: real cycles not measured"; fi

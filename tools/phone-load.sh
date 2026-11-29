#!/usr/bin/env bash
# phone-load.sh [seconds] [diag] - what is the phone's CPU actually doing while "idle"? Read-only.
# "diag" adds the clock settings and real speed: cpufreq policies (governor, min / max limits, cpuinfo_cur_freq),
# time_in_state over the interval, devfreq buses (memory / interconnect), thermal zones, cpuidle, and with su +
# simpleperf the real cycles per CPU over 5 s (system-wide, so a running miner keeps the CPUs busy).
# Prints the load average, the real busy % of every CPU measured over [seconds] (default 10) from /proc/stat,
# the number of running and blocked (D-state) tasks, the D-state tasks by name (they count in the load
# average without using CPU), and the processes using the most CPU. Uses Android root (su) when available,
# because without it Android hides other apps' processes from Termux.
set -u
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

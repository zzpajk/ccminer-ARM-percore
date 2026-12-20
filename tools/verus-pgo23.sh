#!/usr/bin/env bash
# verus-pgo23.sh - LLVM IR profile-guided build of the production miner for VerusHash 2.3, trained on this
# phone's own per-core paths. Run from a source checkout (termux-install --pgo23 does it in ~/ccminer-test).
#
# Builds three binaries from the same commit, compiler and production configuration (build-verus.sh, no
# --all-variants), next to build-verus.sh:
#   ccminer-verus-control23  fresh standard build
#   ccminer-verus-train23    -fprofile-generate (IR instrumentation; the old experiment used the frontend
#                            -fprofile-instr-generate)
#   ccminer-verus-pgo23      -fprofile-use of the merged profile
# Training: one benchmark thread per core type, VERUS_V23=1, every VERUS_SEL-style override unset so each core
# takes its own default (S8: M2 two nonces SEL 33561984, A53 single-nonce lane code SEL 263296).
# Profiles kept in pgo23/: m2.profdata, a53.profdata, s8.profdata (equal merge, used), s8-a53w2.profdata
# (A53 weighted 2x, not built). Then x2test of the two production paths with the profile applied.
#
# Usage: bash tools/verus-pgo23.sh [big-cpu] [little-cpu] [train-seconds]     (defaults 4 0 90)
set -u
cd "$(dirname "$0")/.." || exit 1
SRC=$(pwd); P="$SRC/pgo23"; BIG="${1:-4}"; LIT="${2:-0}"; TSEC="${3:-90}"
for v in "$BIG" "$LIT" "$TSEC"; do case "$v" in ''|*[!0-9]*) echo "cpus and seconds must be numbers"; exit 2;; esac; done
WORK="${VERUS_WORK:-$HOME/ccminer-verus-build}"
ts() { date '+%F %T'; }
die() { echo "$(ts) PGO23 FAILED: $*"; exit 1; }
rm -rf "$P"; mkdir -p "$P/m2" "$P/a53"
have() { command -v "$1" >/dev/null 2>&1; }

echo "$(ts) [pgo 1/7] toolchain"
smoke() {
	cat > "$P/smoke.c" <<'EOF'
#include <stdio.h>
static int f(int x) { return (x & 1) ? 3 * x + 1 : x / 2; }
int main(int c, char **v) { int x = 26 + c, n = 0; (void)v; while (x != 1) { x = f(x); n++; } printf("%d\n", n); return n == 111 ? 0 : 1; }
EOF
	rm -f "$P"/smoke*.prof* "$P"/smoke-gen "$P"/smoke-use
	clang -O2 -flto -fuse-ld=lld -fprofile-generate "$P/smoke.c" -o "$P/smoke-gen" 2>"$P/smoke.err" || return 1
	LLVM_PROFILE_FILE="$P/smoke-%p.profraw" "$P/smoke-gen" >/dev/null || return 1
	ls "$P"/smoke-*.profraw >/dev/null 2>&1 || return 1
	llvm-profdata merge -o "$P/smoke.profdata" "$P"/smoke-*.profraw 2>>"$P/smoke.err" || return 1
	clang -O2 -flto -fuse-ld=lld -fprofile-use="$P/smoke.profdata" -Werror=profile-instr-out-of-date "$P/smoke.c" -o "$P/smoke-use" 2>>"$P/smoke.err" || return 1
	"$P/smoke-use" >/dev/null
}
if ! have llvm-profdata || ! smoke; then
	echo "  instrumented smoke test failed or llvm-profdata missing; installing llvm and the profile runtime"
	tail -5 "$P/smoke.err" 2>/dev/null
	if have pkg && [ -d /data/data/com.termux ]; then
		DEBIAN_FRONTEND=noninteractive pkg install -y -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold llvm libcompiler-rt 2>&1 | tail -3
	elif have apt-get; then
		SUDO=""; [ "$(id -u)" -ne 0 ] && have sudo && SUDO="sudo"; $SUDO apt-get install -y llvm 2>&1 | tail -2
	fi
	have llvm-profdata || die "llvm-profdata not found"
	smoke || { tail -15 "$P/smoke.err"; die "instrument / run / merge / use smoke test"; }
fi
echo "  $(clang --version | head -1)"
echo "  $(llvm-profdata --version 2>&1 | grep -i version | head -1)"
echo "  smoke test (IR instrument, LTO, run, merge, use): ok"

# the same build-verus.sh output for all three (Termux: system clang)
bv() { # out-name build-verus-args...
	local out=$1; shift
	echo "$(ts)   build-verus.sh $*"
	bash "$SRC/build-verus.sh" "$@" > "$P/build-$out.txt" 2>&1 || { tail -30 "$P/build-$out.txt"; die "build $out"; }
	cp "$WORK/build.log" "$P/buildlog-$out.txt" 2>/dev/null
}
echo "$(ts) [pgo 2/7] control build"
bv control
cp -f "$SRC/ccminer-verus" "$SRC/ccminer-verus-control23"
echo "$(ts) [pgo 3/7] instrumented build"
bv train --pgo-gen
[ -x "$SRC/ccminer-verus-train23" ] || die "no ccminer-verus-train23"

# a running miner would share the cores: wait for verusProxy's watchdog to pause it (as phone-perf.sh does)
other_miner() { local p; for p in /proc/[0-9]*; do case "$(cat "$p/comm" 2>/dev/null)" in ccminer*) echo "${p#/proc/}"; return 0;; esac; done; return 1; }
for i in $(seq 36); do other_miner >/dev/null || break; sleep 5; done
if op=$(other_miner); then die "another ccminer is running (pid $op); training needs the cores to itself"; fi

echo "$(ts) [pgo 4/7] training, VERUS_V23=1, $TSEC s per core"
train() { # dir cpu
	( unset VERUS_SEL VERUS_SEL1 VERUS_LANES VERUS_SELMAP VERUS_X3 VERUS_X4 VERUS_X5 VERUS_OVL VERUS_SORT VERUS_PRE1 VERUS_KOFF VERUS_PIN
	  export VERUS_V23=1 LLVM_PROFILE_FILE="$P/$1/%m-%p.profraw"
	  exec "$SRC/ccminer-verus-train23" -a verus --benchmark -t 1 --cpu-affinity "$(printf '0x%x' $((1 << $2)))" \
		--time-limit "$TSEC" --no-color ) > "$P/$1.log" 2>&1 < /dev/null
	echo "  cpu$2: $(grep -m1 -oE 'Verus thread.*' "$P/$1.log")"
	echo "  cpu$2: $(grep -E 'Benchmark:|Total:' "$P/$1.log" | tail -1 | sed 's/^.*\] //') (instrumented, slower)"
	ls "$P/$1"/*.profraw >/dev/null 2>&1 || { tail -10 "$P/$1.log"; die "no profile written on cpu$2"; }
}
train m2 "$BIG"
train a53 "$LIT"

echo "$(ts) [pgo 5/7] merge"
llvm-profdata merge -o "$P/m2.profdata" "$P"/m2/*.profraw || die "merge m2"
llvm-profdata merge -o "$P/a53.profdata" "$P"/a53/*.profraw || die "merge a53"
llvm-profdata merge -o "$P/s8.profdata" "$P/m2.profdata" "$P/a53.profdata" || die "merge s8"
llvm-profdata merge --weighted-input=1,"$P/m2.profdata" --weighted-input=2,"$P/a53.profdata" -o "$P/s8-a53w2.profdata" || echo "  (weighted merge failed; not needed now)"
rm -rf "$P/m2" "$P/a53"
llvm-profdata show --all-functions --counts "$P/s8.profdata" > "$P/profile.txt" 2>&1
llvm-profdata show --topn=12 "$P/s8.profdata" 2>&1 | sed -n '/Top/,$p' | head -16
# the inner clhash of the two production paths (the name says port2_2 also in 2.3): M2 <2, 34610304>, A53 <1, 1049728>
for pr in m2 a53; do
	for fn in 'verusclhash_port2_2_xNILi2ELi34610304E' 'verusclhash_port2_2_xNILi1ELi1049728E'; do
		c=$(llvm-profdata show --function="$fn" --counts "$P/$pr.profdata" 2>/dev/null | grep -m1 'Block counts:' | tr -c '0-9\n' ' ' | awk '{m = 0; for (i = 1; i <= NF; i++) if ($i + 0 > m) m = $i + 0; print m}')
		echo "  $pr profile, $fn: max block count ${c:-absent} (0 or absent: inlined before instrumentation, or not run)"
	done
done

echo "$(ts) [pgo 6/7] profile-optimised build"
bv pgo --pgo-use="$P/s8.profdata"
[ -x "$SRC/ccminer-verus-pgo23" ] || die "no ccminer-verus-pgo23"
echo "  profile warnings in the build (warnings kept on):"
grep -E 'warning:.*profile' "$P/buildlog-pgo.txt" | sed -E 's/^.*warning: //' | sed -E 's/[^ ]+\.(c|cpp|h)[^ ]*//g' | sort | uniq -c | sort -rn | head -10
grep -cE 'warning:.*profile' "$P/buildlog-pgo.txt" | sed 's/^/  total: /'
# the normal ccminer-verus stays the standard build
cp -f "$SRC/ccminer-verus-control23" "$SRC/ccminer-verus"

# production instantiations only: -DVERUS_ALL_VARIANTS at -O3 runs the S8 out of memory (job 0111)
echo "$(ts) [pgo 7/7] x2test 2.3 of the production paths compiled with the profile, 200000 iterations"
JT=""; echo 'int main(void){return 0;}' > "$P/t.c"; clang -mllvm -aarch64-min-jump-table-entries=4 "$P/t.c" -o "$P/t" 2>/dev/null && JT="-mllvm -aarch64-min-jump-table-entries=4"
CF="-O3 -ffast-math -march=armv8-a+crypto -mtune=cortex-a53 -fno-strict-aliasing $JT -I. -Iverus"
( cd "$SRC" &&
  clang $CF -c verus/haraka.c -o "$P/hk.o" && clang $CF -c verus/haraka_portable.c -o "$P/hkp.o" &&
  clang++ $CF -std=gnu++11 -DVERUS_X2 -fprofile-use="$P/s8.profdata" -c verus/verus_clhash_portable.cpp -o "$P/clx2.o" 2>"$P/clx2.err" ) || { tail -10 "$P/clx2.err"; die "test build"; }
echo "  profile warnings for the test object: $(grep -cE 'warning:.*profile' "$P/clx2.err")"
grep -E 'warning:.*profile' "$P/clx2.err" | grep -E '34610304|1049728' | head -3
ok=0
for v in 2:33561984 1:263296; do
	n=${v%%:*}; f=${v#*:}
	( cd "$SRC" && clang++ $CF -std=gnu++11 -DVERUS_X2 -DVERUS_TEST_V23 -DVERUS_LANES=$n -DVERUS_SEL_FORCE=$f \
		tests/verus_x2test.cpp "$P/clx2.o" "$P/hk.o" "$P/hkp.o" -o "$P/x2test_${n}_${f}" ) || die "x2test build $v"
	r=$("$P/x2test_${n}_${f}" 200000 2>&1 | tail -1); echo "  $n-lane SEL $f: $r"
	case "$r" in *PASS*) ok=$((ok + 1));; esac
done
rm -f "$P"/*.o "$P"/x2test_* "$P"/t "$P"/t.c "$P"/smoke-gen "$P"/smoke-use
[ $ok = 2 ] || die "x2test with the profile"
for b in control23 pgo23; do echo "  ccminer-verus-$b: $(ls -l "$SRC/ccminer-verus-$b" | awk '{print $5}') bytes, $("$SRC/ccminer-verus-$b" --version 2>&1 | grep -o 'Verus variant: .*' | head -1)"; done
rm -f "$SRC/ccminer-verus-train23"
echo "$(ts) PGO23 done: $SRC/ccminer-verus-control23 and $SRC/ccminer-verus-pgo23 (bin=verus-control23 / bin=verus-pgo23); profiles in $P"

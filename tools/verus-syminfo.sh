#!/usr/bin/env bash
# verus-syminfo.sh BINARY... - how the linked (LTO) miner laid out the hot VerusHash functions, without running it.
# For each binary: every verus_scan_lanes<SEL, LANES> and verusclhash_port2_2_xN<LANES, CS> that survived as its own
# function (address, size), then for the S8 per-core defaults (A53 one lane 263296 | V23 = 1311872, M2 two lanes
# 1644174720 | V23 = 1645223296) and their inner clhash: which functions they call, the frame they set up, and how
# many loads/stores touch the stack (spills). An inner clhash that is missing from the list was inlined into its
# caller(s). Needs nm and objdump (Termux: binutils; elsewhere llvm-nm / llvm-objdump work too).
# Testing aid for the A53_NOINLINE experiment (2026-12-21).
set -u
NM=${NM:-nm}; OD=${OBJDUMP:-objdump}
command -v "$NM" >/dev/null 2>&1 || NM=llvm-nm
command -v "$OD" >/dev/null 2>&1 || OD=llvm-objdump
[ $# -ge 1 ] || { echo "usage: verus-syminfo.sh BINARY..."; exit 2; }
for B in "$@"; do
	[ -f "$B" ] || { echo "== $B: not found"; continue; }
	echo "== $B ($(stat -c %s "$B" 2>/dev/null) bytes)"
	T=$(mktemp); $NM -C -S --defined-only "$B" 2>/dev/null | grep -E ' (verus_scan_lanes<|verusclhash_port2_2_xN<|haraka512_keyed|verus_fixkey_pristine_b4|scanhash_verus$)' > "$T"
	[ -s "$T" ] || { echo "  no symbols (stripped binary?)"; rm -f "$T"; continue; }
	echo "  hot functions as linked (address size name):"
	sort "$T" | while read -r a s _ n; do printf '    %s %6d  %s\n' "$a" "$((16#$s))" "$n"; done
	echo "  A53 inner clhash <1, 1049728>: $(grep -q 'verusclhash_port2_2_xN<1, 1049728>' "$T" && echo 'own function' || echo 'NOT present (inlined into its callers)')"
	for want in 'verus_scan_lanes<1311872, 1>' 'verusclhash_port2_2_xN<1, 1049728>' 'verus_scan_lanes<1645223296, 2>' 'verusclhash_port2_2_xN<2, 34610304>'; do
		line=$(grep -F " $want" "$T" | head -1); [ -n "$line" ] || continue
		set -- $line; start=$((16#$1)); size=$((16#$2))
		D=$($OD -d --no-show-raw-insn --start-address=$start --stop-address=$((start + size)) "$B" 2>/dev/null | grep -E '^ +[0-9a-f]+:')
		calls=$(echo "$D" | grep -E '\sbl\s' | sed -E 's/.*<([^>+]*).*/\1/' | grep -vE '@plt|applog|gpulog|__aarch64_' | sort | uniq -c | sort -rn | head -8 | awk '{c = $1; $1 = ""; printf "%s x%s;", $0, c}')
		echo "  $want: $size bytes, $(echo "$D" | wc -l) instructions"
		echo "    frame: $(echo "$D" | head -8 | grep -E 'sp' | sed -E 's/^ +[0-9a-f]+:\s+//' | tr '\t' ' ' | head -4 | paste -sd ';')"
		echo "    stack loads/stores (spills+locals): $(echo "$D" | grep -cE '\s(ldr|ldp|ldur|ldrb|ldrh)\s.*\[sp') / $(echo "$D" | grep -cE '\s(str|stp|stur|strb|strh)\s.*\[sp')"
		echo "    calls:${calls:- none}"
	done
	rm -f "$T"
done

#!/usr/bin/env bash
# verus-syminfo.sh BINARY... - how the linked (LTO) miner laid out the hot VerusHash functions, without running it.
# For each binary: every verus_scan_lanes<SEL, LANES> and verusclhash_port2_2_xN<LANES, CS> that survived as its own
# function (address, size), then for the S8 per-core defaults (A53 one lane in 2.3 252622536 | V23 = 253671112, the
# A53 default of other phones 263296 | V23 = 1311872, M2 two lanes 1778392455 | V23 = 1779441031) and the inner
# clhash each of them actually calls (read from its call list, so a changed default specialization is followed):
# which functions they call, the frame they set up, and how many loads/stores touch the stack (spills). An inner
# clhash that is missing from the list was inlined into its caller(s); the S8 A53's inner clhash hands off to
# verus_rr_clhash<236500680> (rows in registers), reported too when it is its own function. verus_full_check (the
# rare share-candidate check) is reported the same way when it is its own function.
# Needs nm and objdump (Termux: binutils; elsewhere llvm-nm / llvm-objdump work too).
# Testing aid for the A53_NOINLINE / FULLCHECK_NOINLINE experiments (2026-12-21).
set -u
NM=${NM:-nm}; OD=${OBJDUMP:-objdump}
command -v "$NM" >/dev/null 2>&1 || NM=llvm-nm
command -v "$OD" >/dev/null 2>&1 || OD=llvm-objdump
[ $# -ge 1 ] || { echo "usage: verus-syminfo.sh BINARY..."; exit 2; }
detail() {   # detail NAME: size, instructions, frame, stack traffic and calls of one function in $T / $B; sets D
	local want="$1" line start size calls; D=""
	line=$(grep -F " $want" "$T" | awk '$3 ~ /^[tTwW]$/' | head -1); [ -n "$line" ] || return 0   # code, not a static
	set -- $line; start=$((16#$1)); size=$((16#$2))
	D=$($OD -d --no-show-raw-insn --start-address=$start --stop-address=$((start + size)) "$B" 2>/dev/null | grep -E '^ +[0-9a-f]+:')
	calls=$(echo "$D" | grep -E '\sbl\s' | sed -E 's/.*<([^>+]*).*/\1/' | grep -vE '@plt|applog|gpulog|__aarch64_' | sort | uniq -c | sort -rn | head -8 | awk '{c = $1; $1 = ""; printf "%s x%s;", $0, c}')
	echo "  $want: $size bytes, $(echo "$D" | wc -l) instructions"
	echo "    frame: $(echo "$D" | head -8 | grep -E 'sp' | sed -E 's/^ +[0-9a-f]+:\s+//' | tr '\t' ' ' | head -4 | paste -sd ';')"
	echo "    stack loads/stores (spills+locals): $(echo "$D" | grep -cE '\s(ldr|ldp|ldur|ldrb|ldrh)\s.*\[sp') / $(echo "$D" | grep -cE '\s(str|stp|stur|strb|strh)\s.*\[sp')"
	echo "    calls:${calls:- none}"
}
for B in "$@"; do
	[ -f "$B" ] || { echo "== $B: not found"; continue; }
	echo "== $B ($(stat -c %s "$B" 2>/dev/null) bytes)"
	T=$(mktemp); $NM -C -S --defined-only "$B" 2>/dev/null | grep -E ' (verus_scan_lanes<|verusclhash_port2_2_xN<|verus_rr_clhash<|haraka512_keyed|verus_fixkey_pristine_b4|scanhash_verus$|verus_full_check)' > "$T"
	[ -s "$T" ] || { echo "  no symbols (stripped binary?)"; rm -f "$T"; continue; }
	echo "  hot functions as linked (address size name):"
	sort "$T" | while read -r a s _ n; do printf '    %s %6d  %s\n' "$a" "$((16#$s))" "$n"; done
	echo "  A53 inner clhash <1, 1049728>: $(grep -q 'verusclhash_port2_2_xN<1, 1049728>' "$T" && echo 'own function' || echo 'NOT present (inlined into its callers)')"
	echo "  S8 A53 2.3 inner clhash <1, 253277896>: $(grep -q 'verusclhash_port2_2_xN<1, 253277896>' "$T" && echo 'own function' || echo 'NOT present (inlined into its callers)')"
	echo "  verus_full_check: $(awk '$3 ~ /^[tT]$/ && $4 ~ /^verus_full_check\(/' "$T" | grep -q . && echo 'own function' || echo 'NOT present (inlined into its callers)')"
	# the two default scans, the inner clhash each of them calls (found in its disassembly), then verus_full_check
	INNER=""
	for want in 'verus_scan_lanes<253671112, 1>' 'verus_scan_lanes<1311872, 1>' 'verus_scan_lanes<1779441031, 2>'; do
		detail "$want"
		for m in $(echo "$D" | grep -E '\sbl\s' | sed -nE 's/.*<_Z22verusclhash_port2_2_xNILi([0-9]+)ELi([0-9]+)E.*/\1,\2/p' | sort -u); do
			case " $INNER " in *" $m "*) ;; *) INNER="$INNER $m";; esac
		done
	done
	for m in $INNER; do detail "verusclhash_port2_2_xN<${m%,*}, ${m#*,}>"; done
	detail 'verus_rr_clhash<236500680>'
	[ -n "$D" ] || echo "  verus_rr_clhash<236500680>: NOT present (inlined into its caller)"
	detail 'verus_full_check'
	# threaded dispatch tables of the S8 M2 forms 1778392450 / 1778392451 / 1778392455 (TABALIGN / TABSWAP tests, 2026-12-24)
	echo "  M2 dispatch tables (address, offset in the 64-byte line, 4 KB page offset):"
	grep -E 'xN<2, (705698946|705698947|705698951)>.*::tab_[ab]$' "$T" | sort | while read -r a _ _ rest; do
		printf '    %s %s line+%d page+0x%03x\n' "$a" "$(echo "$rest" | grep -oE 'xN<2, [0-9]+>|tab_[ab]$' | tr '\n' ' ')" $((16#$a % 64)) $((16#$a % 4096)); done
	rm -f "$T"
done

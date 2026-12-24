#!/usr/bin/env bash
# verus-memcheck.sh [build-verus.sh options] - does the build still fit on a 4 GB phone?
# Runs build-verus.sh with every compiler and linker run under GNU time and fails when one of them needs more than the
# PIECE_MB written in build-verus.sh. An S8 has 1.2 - 2.2 GB available, and Android kills the compiler (or all of Termux)
# when it runs short. On 2026-12-24 the hash code had grown to 2.1 - 2.2 GB in one file and 3 of 7 S8 builds died.
# Too big? Move an instantiation of verus_clhash_portable.cpp to another VERUS_GROUP or behind VERUS_ALL_VARIANTS.
# Needs GNU time (/usr/bin/time). CI runs it as its build-verus.sh build. CC_REAL / CXX_REAL: other compilers.
set -u
HERE="$(cd "$(dirname "$0")/.." && pwd)"
LIMIT=$(sed -n 's/^PIECE_MB=\([0-9]*\).*/\1/p' "$HERE/build-verus.sh")
[ -n "$LIMIT" ] || { echo "no PIECE_MB in build-verus.sh"; exit 2; }
[ -x /usr/bin/time ] || { echo "needs GNU time (apt-get install time)"; exit 2; }
T=$(mktemp -d) || exit 2
CC_REAL=${CC_REAL:-$(command -v clang)}; CXX_REAL=${CXX_REAL:-$(command -v clang++)}
[ -x "$CC_REAL" ] && [ -x "$CXX_REAL" ] || { echo "clang not found"; exit 2; }
for c in "clang:$CC_REAL" "clang++:$CXX_REAL"; do
	printf '#!/bin/sh\nl=link; for a in "$@"; do case "$a" in *.c|*.cpp) l=${a##*/};; esac; done\nexec /usr/bin/time -q -a -o "%s/log" -f "%%M %%e $l" "%s" "$@"\n' "$T" "${c#*:}" > "$T/${c%%:*}"
	chmod +x "$T/${c%%:*}"
done
PATH="$T:$PATH" bash "$HERE/build-verus.sh" --system-clang "$@"; rc=$?
[ $rc = 0 ] || { echo "MEMCHECK FAIL: the build itself failed (rc=$rc)"; exit $rc; }
echo "Compiler runs that need the most memory (limit $LIMIT MB):"
sort -rn "$T/log" | awk '{printf "  %5d MB %6.1f s  %s\n", $1 / 1024, $2, $3}' | head -10
awk -v lim="$LIMIT" '$3 ~ /^verus_clhash/ {n++} $1 > max {max = $1; w = $3} END {
	if (n < 2) {print "MEMCHECK FAIL: the hash code was not compiled in pieces"; exit 1}
	if (max > lim * 1024) {printf "MEMCHECK FAIL: %s needs %d MB, more than %d MB: this build would die on the 4 GB phones\n", w, max / 1024, lim; exit 1}
	printf "MEMCHECK PASS: at most %d MB (%s), limit %d MB\n", max / 1024, w, lim}' "$T/log"

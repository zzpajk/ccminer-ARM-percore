#!/usr/bin/env bash
# verus-sidebuild.sh OUTDIR NAME:COMMIT[+PATCH[+PATCH...]]... - build other commits of this fork next to the test
# binary, for build-vs-build phone comparisons (phone-perf.sh bin:NAME). termux-install.sh --side=... runs it.
#   (":" separates NAME and COMMIT because the phone runner accepts only A-Za-z0-9 space . _ , : = + / - in job arguments)
#   NAME    output OUTDIR/ccminer-NAME (letters, digits, -)
#   COMMIT  full 40-character commit id (fetched by id, so it may be on any branch or pull request)
#   PATCH   file name in this checkout's tools/patches/, applied to that commit's source before the build
#           (e.g. a53-noinline.patch, main-addrlog-fix.patch)
#           The special PATCH name "prebuilt" builds nothing: COMMIT carries the finished binary as prebuilt/ccminer-NAME
#           (cross-built by tools/verus-xbuild.sh with a compiler the phone cannot install), which is only copied here.
# Every side build uses THIS checkout's build-verus.sh (the same driver and flags; it never upgrades packages), the
# same compiler, and its own build directory. After each build tools/verus-syminfo.sh prints how LTO laid out the
# hot functions. Testing aid (A53_NOINLINE experiment, 2026-12-21).
set -u
HERE="$(cd "$(dirname "$0")/.." && pwd)"; OUT="${1:?usage: verus-sidebuild.sh OUTDIR NAME:COMMIT[+PATCH]...}"; shift
REPO=https://github.com/zzpajk/ccminer-ARM-percore.git
S="$HOME/ccminer-side"; rc=0
for spec in "$@"; do
	name=${spec%%:*}; rest=${spec#*:}; commit=${rest%%+*}; patches=""; [ "$rest" != "$commit" ] && patches=${rest#*+}
	case "$name" in ''|*[!a-z0-9-]*) echo "side $spec: bad name"; rc=1; continue;; esac
	case "$commit" in *[!0-9a-f]*) echo "side $spec: commit must be a full hex id"; rc=1; continue;; esac
	[ ${#commit} -eq 40 ] || { echo "side $spec: commit must be the full 40-character id"; rc=1; continue; }
	echo "== side build ccminer-$name: $commit${patches:+ + $patches}"; rm -f "$OUT/ccminer-$name.commit"
	rm -rf "$S"; git init -q "$S" && git -C "$S" fetch -q --depth 1 "$REPO" "$commit" && git -C "$S" checkout -q FETCH_HEAD \
		|| { echo "  could not fetch $commit"; rc=1; continue; }
	echo "  $(git -C "$S" log -1 --format='%h %cd %s' --date=short | cut -c1-100)"
	ver=""
	if [ "$patches" = prebuilt ]; then
		if [ -f "$S/prebuilt/ccminer-$name" ] && cp -f "$S/prebuilt/ccminer-$name" "$OUT/ccminer-$name" && chmod +x "$OUT/ccminer-$name" \
			&& ver=$("$OUT/ccminer-$name" --version 2>&1) && echo "$ver" | grep -q 'Verus variant: x2percore+pristine'; then
			echo "  prebuilt $OUT/ccminer-$name runs here; sha256 $(sha256sum "$OUT/ccminer-$name" | cut -d' ' -f1)"
			readelf -p .comment "$OUT/ccminer-$name" 2>/dev/null | grep -iE 'clang|LLD' | sed 's/^ *\[[^]]*\] */  /' | cut -c1-90
			bash "$HERE/tools/verus-syminfo.sh" "$OUT/ccminer-$name" | sed 's/^/  /'
		else
			echo "  PREBUILT FAILED (missing from the commit, or it does not start on this phone):"; echo "${ver:-}" | tail -5 | sed 's/^/    /'; rc=1
		fi
		continue
	fi
	ok=1
	for p in $(echo "$patches" | tr '+' ' '); do
		case "$p" in *[!A-Za-z0-9._-]*|'') echo "  bad patch name $p"; ok=0; break;; esac
		git -C "$S" apply "$HERE/tools/patches/$p" && echo "  applied $p" || { echo "  patch $p does not apply"; ok=0; break; }
	done
	[ "$ok" = 1 ] || { rc=1; continue; }
	git -C "$S" diff --stat | tail -1 | sed 's/^/  /'
	cp -f "$HERE/build-verus.sh" "$S/build-verus.sh"   # the same driver for every build
	if VERUS_WORK="$HOME/ccminer-verus-build-side" bash "$S/build-verus.sh" > "$S.log" 2>&1 && [ -x "$S/ccminer-verus" ]; then
		rm -f "$OUT/ccminer-$name.commit"; cp -f "$S/ccminer-verus" "$OUT/ccminer-$name"; echo "  built $OUT/ccminer-$name"
		echo "$commit${patches:++$patches}" > "$OUT/ccminer-$name.commit"   # build stamp (phone-perf / phone-cpuwatch expectbuild=)
		bash "$HERE/tools/verus-syminfo.sh" "$OUT/ccminer-$name" | sed 's/^/  /'
	else
		echo "  BUILD FAILED:"; tail -15 "$S.log" | sed 's/^/    /'; rc=1
	fi
done
rm -rf "$S"
exit $rc

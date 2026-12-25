#!/usr/bin/env bash
# verus-xbuild.sh - cross-build the Android (Termux) miner on an x86-64 Linux machine with several clang versions, so
# phones that can only install one clang can compare compiler generations on identical source, headers and libraries.
#   bash tools/verus-xbuild.sh setup NDK_TOOLCHAIN     once; NDK_TOOLCHAIN = .../toolchains/llvm/prebuilt/linux-x86_64 of an
#                                                      Android NDK (r30 was used). Needs micromamba, apt-get, dpkg, nm.
#   bash tools/verus-xbuild.sh test  [18 19 20 21]     correctness tests per compiler, production flags, under qemu-aarch64-static
#   bash tools/verus-xbuild.sh build [18 19 20 21]     -> $X/out/ccminer-verus-clN, each with a verus-syminfo.sh layout report
# The compilers are conda-forge's final 18.1.8, 19.1.7, 20.1.8 and 21.1.8 (clang and lld of the same release). All of them
# use the NDK's bionic sysroot and compiler-rt; clang 19-21 use its libc++ headers, clang 18 (too old for those) the libc++
# 18 headers with the NDK's namespace. libcurl, jansson and OpenSSL are linked against empty stand-ins with Termux's
# library names; on the phone the real ones are loaded. Flags come from build-verus.sh (VERUS_CROSS), nothing is changed.
# Check of the method: the clang 21 build has the same hot functions as the phone's own clang 21.1.8 build (2026-12-21).
set -eu
X=${VERUS_XDIR:-$HOME/verus-xbuild}; HERE="$(cd "$(dirname "$0")/.." && pwd)"; T=/data/data/com.termux/files/usr/lib
cmd=${1:-}; [ $# -gt 0 ] && shift
setup() {
	local N=$1 v c r L D U; mkdir -p "$X"
	for v in 18.1.8 19.1.7 20.1.8 21.1.8; do
		micromamba create -y -q -p "$X/llvm${v%%.*}" -c conda-forge --override-channels "clangxx=$v" "clang=$v" "lld=$v" "llvm-tools=$v"
	done
	micromamba create -y -q -p "$X/cxx18" -c conda-forge --override-channels libcxx-devel=18.1.8
	sed -i 's/_LIBCPP_ABI_NAMESPACE __1/_LIBCPP_ABI_NAMESPACE __ndk1/' "$X/cxx18/include/c++/v1/__config_site"
	rm -rf "$X/sys" "$X/deb"; cp -a "$N/sysroot" "$X/sys"; mkdir -p "$X/deb"
	( cd "$X/deb" && apt-get download libcurl4-openssl-dev libjansson-dev libssl-dev libcurl4t64 libjansson4 libssl3t64 && for d in *.deb; do dpkg -x "$d" x; done )
	D="$X/deb/x/usr"; U="$D/lib/x86_64-linux-gnu"; L="$X/sys/usr/lib/aarch64-linux-android/24"
	cp -r "$D"/include/jansson*.h "$D/include/openssl" "$D/include/x86_64-linux-gnu/curl" "$X/sys/usr/include/"
	cp -r "$D"/include/x86_64-linux-gnu/openssl/* "$X/sys/usr/include/openssl/"
	for v in 18 19 20 21; do
		r="$X/res$v"; rm -rf "$r"; mkdir -p "$r/lib" "$X/bin$v"
		cp -r "$("$X/llvm$v/bin/clang" -print-resource-dir)/include" "$r/"; cp -r "$N/lib/clang/"*/lib/linux "$r/lib/"
		for c in clang clang++; do
			local cxx=""; [ $v = 18 ] && [ $c = clang++ ] && cxx="-nostdinc++ -isystem $X/cxx18/include/c++/v1"
			printf '#!/bin/sh\nexec %s --target=aarch64-linux-android24 --sysroot=%s -resource-dir=%s --rtlib=compiler-rt --unwindlib=libunwind -Wno-unused-command-line-argument -Wl,-rpath=%s %s "$@"\n' \
				"$X/llvm$v/bin/$c" "$X/sys" "$r" "$T" "$cxx" > "$X/bin$v/$c"; chmod +x "$X/bin$v/$c"
		done
	done
	stub() { nm -D --defined-only "$1" | awk '$2 == "T" {print $3}' | sed 's/@.*//' | sort -u | awk '{print "void " $1 "(void){}"}' > "$X/stub.c"
		"$X/bin21/clang" -fno-builtin -w -nostdlib -shared -fPIC "$X/stub.c" -fuse-ld=lld -Wl,-soname,"$3" -o "$L/$2"; }
	stub "$U/libcurl.so.4" libcurl.so libcurl.so; stub "$U/libjansson.so.4" libjansson.so libjansson.so
	stub "$U/libssl.so.3" libssl.so libssl.so.3; stub "$U/libcrypto.so.3" libcrypto.so libcrypto.so.3
}
build1() { # version
	local s="$X/src$1"; rm -rf "$s"; mkdir -p "$s" "$X/out"
	git -C "$HERE" archive HEAD | tar -x -C "$s"; cp "$HERE/build-verus.sh" "$s/"
	PATH="$X/bin$1:$PATH" VERUS_CROSS=aarch64-linux-android VERUS_WORK="$X/work$1" bash "$s/build-verus.sh" -j 2 > "$X/build$1.log" 2>&1 \
		|| { echo "clang $1: BUILD FAILED"; tail -15 "$X/build$1.log"; return 1; }
	cp "$s/ccminer-verus" "$X/out/ccminer-verus-cl$1"
	NM="$X/llvm$1/bin/llvm-nm" OBJDUMP="$X/llvm21/bin/llvm-objdump" bash "$HERE/tools/verus-syminfo.sh" "$X/out/ccminer-verus-cl$1" > "$X/out/syminfo-cl$1.txt" 2>/dev/null
	echo "clang $1: $(grep 'compiler:' "$X/build$1.log" | cut -c1-40) $(sha256sum "$X/out/ccminer-verus-cl$1" | cut -c1-16)"
}
test1() { # version: the 2.3 per-core defaults and the full check, whole-program LTO with the production flags
	local o="$X/test$1" b="$X/bin$1" J="-aarch64-min-jump-table-entries=4" P F n f t; mkdir -p "$o"; cd "$HERE"
	P="-DVERUS_X2 -DVERUS_AUTO -DVERUS_PERCORE -DVERUS_PRISTINE"
	F="-static -mllvm $J -Wl,-mllvm,$J -O3 -ffinite-loops -ffast-math -mfix-cortex-a53-835769 -falign-functions=16 -fomit-frame-pointer -funroll-loops -finline-functions -flto -fuse-ld=lld -fno-stack-protector -march=armv8-a+crypto -mtune=cortex-a53 -flax-vector-conversions -fno-strict-aliasing -I. -Iverus -w"
	for f in haraka haraka_portable; do "$b/clang" $F -c verus/$f.c -o "$o/$f.o"; done
	"$b/clang++" $F -std=gnu++11 $P -c verus/verus_clhash_portable.cpp -o "$o/clprod.o"
	run() { local out="$1" cnt="$2"; shift 2
		"$b/clang++" $F -std=gnu++11 "$@" "$o/clprod.o" "$o/haraka.o" "$o/haraka_portable.o" -o "$o/$out" || { echo "clang $V $out: FAIL (build)"; return 1; }
		qemu-aarch64-static "$o/$out" $cnt 2>&1 | grep -E 'PASS|FAIL' | sed "s|^|clang $V $out: |"; }
	V=$1
	run kattest "" tests/verus_kattest.cpp
	run reftest 20000 tests/verus_reftest.cpp
	run fullcheck23 20000 -DVERUS_TEST_V23 tests/verus_fullchecktest.cpp
	run boundary23 5000 $P -DVERUS_TEST_V23 tests/verus_fullcheckboundary.cpp
	for t in 2:1778392455 2:1778392451 2:1778392450 2:1644174720 1:263296 2:7552 2:2467 2:419 4:2467; do n=${t%%:*}; f=${t#*:}
		run "x2test23-$n-$f" 20000 $P -DVERUS_TEST_V23 -DVERUS_LANES=$n -DVERUS_SEL_FORCE=$f tests/verus_x2test.cpp
	done
}
case "$cmd" in
setup) [ -d "${1:-}/sysroot" ] || { echo "usage: verus-xbuild.sh setup NDK_TOOLCHAIN"; exit 2; }; setup "$1";;
build|test) [ $# -gt 0 ] || set -- 18 19 20 21; rc=0; pids=""
	for v in "$@"; do "${cmd}1" "$v" & pids="$pids $!"; done; for p in $pids; do wait "$p" || rc=1; done; exit $rc;;
*) sed -n '2,8p' "$0"; exit 2;;
esac

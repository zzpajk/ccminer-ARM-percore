#!/usr/bin/env bash
# verus-ref-bench.sh v4.5 (Termux, or Ubuntu/Debian arm64 such as UserLAnd) - build named Verushash variants of Oink70/CCminer-ARM-optimized,
# prove they match the baseline on THIS CPU, then benchmark them side by side.
#
# Variants (each prints its name in the miner banner):
#   baseline   original code (pinned upstream commit 9ea69fd)
#   zipmix     Haraka512 lane-mixing as the reference zip network instead of lane-insert chains
#   x2 x3 x4   2, 3 or 4 nonces hashed in lockstep, each with its own key copy (out-of-order cores overlap them)
#   x2auto     x2 on out-of-order cores, plain single-nonce loop on in-order cores (A53, A55, ...)
#   x2fuse     two nonces with ONE 64-way jump per round on the pair of cases (measured slower on S8/S20)
#   x2fuseauto x2fuse on out-of-order cores, plain loop on in-order cores
#   x2selauto  x2auto with a branch-free inner choice in case 0x14 (two-nonce path only)
#   x2sel2auto x2selauto plus the same for case 0x18 (one divide per loop step)
#   x2percore  per core at run time: plain on in-order cores, x2 on Mongoose M1/M2, x2sel2 on every other
#              out-of-order core. VERUS_SEL=0|1|3 in the environment forces one choice (testing).
#   pristine   plain loop without the per-round key journal; the key is restored from a pristine copy (aimed at A53/A55)
#   x2percorep x2percore + pristine (the plain loop that in-order cores run under x2percore uses pristine)
#   <variant>-pgo  the same code built with clang profile-guided optimisation: an instrumented build is
#              trained on THIS phone for ~50 s (plain loop and the two-nonce paths), then rebuilt with the
#              profile. Needs llvm-profdata (package llvm), installed with the other dependencies.
#   <variant>-cNN  the same code built with clang NN (e.g. x2percorep-c15) from /usr/lib/llvm-NN, installed
#              from the distribution if missing (clang-NN lld-NN llvm-NN), else from LLVM's apt repository
#              (apt.llvm.org, added once). Combines: x2percorep-c17-pgo.
#   <variant>-gcc  the same code built with GCC 12 or newer (same flags translated; LTO via gcc-ar). Older GCC
#              cannot build it (no __builtin_shufflevector); the variant is skipped if no GCC >= 12 is available.
#   A compiler variant (-cNN, -gcc) that fails to build is dropped with a note; the run continues.
#
# In-order cores (plain loop under x2auto/x2percore): Cortex-A34/A35/A53/A55/A510/A520 and Qualcomm Kryo Silver.
# Embedded patch = git diff 9ea69fd..variants (VerusHash 2.3, 2026-11-26) of github.com/zzpajk/ccminer-ARM-percore (branch variants).
#
# Default plan: for every distinct CPU type in /proc/cpuinfo run 1 thread pinned to one core of that
# type and N threads pinned to that cluster, then all cores unpinned. (Pinning uses the miner's own
# --cpu-affinity.) Note upstream's default pins thread i to core i, so plain "-t 4" runs on cores 0-3.
#
# Usage: bash verus-ref-bench.sh [-d SECONDS] [-c COOLDOWN] [-r ROUNDS] [-t "1 4 8"]
#                                [-v "baseline x2percorep x2percorep-pgo"] [--skip-build] [--report-only]
#   -d  seconds per benchmark run (30)   -c  cooldown between runs (10)
#   -r  rounds; variants alternate each round to cancel thermal drift (2)
#   -t  thread counts, UNPINNED (default: automatic plan, one pinned run per core type, see below)
#   -v  variants to build/run (default: all)
#   --sweep      instead of the per-core-type plan, run: all big cores + 0, 1, 2 ... all little cores
#                (use with long runs to see heat/power limits, e.g. -d 300 -v "x2auto" --no-ablate --sweep)
#   Compiler-tuning variants: add -t55, -t76 or -tgen to a variant name, e.g. -v "x2auto x2auto-t76 x2auto-tgen":
#                same code, built with -mtune=cortex-a55 / -mtune=cortex-a76 / no -mtune instead of cortex-a53.
#   Code generation variants (clang only), after the name and before -cNN: -al4/-al5/-al6 align jump targets
#                to 16/32/64 bytes; -jtN sets the minimum case count for a jump table (e.g. x2percorep-jt4-c18);
#                -np builds without -fpic (order: name-tXX-alN-jtN-np-cNN-gcc-pgo).
#   --no-ablate  skip the "where does the time go" timing section (about 6-8 extra minutes)
#   -j  parallel compile jobs (default: min(cores,4); phones can run out of memory with more)
# No root needed. The report holds device model, SoC, CPU features and hashrates only.

set -u
DUR=20; COOL=8; ROUNDS=1; THREADS=""; VARIANTS="baseline x2percorep x2percorep-pgo"; SKIP_BUILD=0; REPORT_ONLY=0; JOBS=""; ABLATE=1; SWEEP=0
while [ $# -gt 0 ]; do
  case "$1" in
    -d) DUR="$2"; shift 2;; -c) COOL="$2"; shift 2;; -r) ROUNDS="$2"; shift 2;;
    -t) THREADS="$2"; shift 2;; -v) VARIANTS="$2"; shift 2;;
    -j) JOBS="$2"; shift 2;;
    --skip-build) SKIP_BUILD=1; shift;; --no-ablate) ABLATE=0; shift;; --sweep) SWEEP=1; shift;; --report-only) REPORT_ONLY=1; shift;;
    *) echo "unknown option: $1"; exit 2;;
  esac
done

PIN=9ea69fdfc74564315a07f9f910ea701a2da9bb50
WORK="${VERUS_WORK:-$HOME/verus-ref}"
REPORT="$WORK/report.txt"; BUILDLOG="$WORK/build.log"; BIN="$WORK/bin"
mkdir -p "$WORK" "$BIN"

have() { command -v "$1" >/dev/null 2>&1; }
prop() { have getprop && getprop "$1" 2>/dev/null; }
vbase() { local b="${1%-pgo}"; b="${b%-gcc}"; b="${b%-c[0-9]*}"; b="${b%-np}"; b="${b%-jt[0-9]*}"; b="${b%-al[0-9]}"; echo "${b%%-t*}"; }
# -np: build without -fpic (the miner is an executable; position-independent code only adds GOT indirections)
vnp() { local b="${1%-pgo}"; b="${b%-gcc}"; b="${b%-c[0-9]*}"; case "$b" in *-np) return 0;; esac; return 1; }
vgcc() { case "${1%-pgo}" in *-gcc) return 0;; esac; return 1; }
vcc() { local b="${1%-pgo}"; case "$b" in *-c[0-9]*) echo "${b##*-c}";; *) echo "";; esac; }
vpgo() { case "$1" in *-pgo) return 0;; esac; return 1; }
# Code generation options, as "-mllvm" option values (the build passes them to the compiler AND, as
# -Wl,-mllvm,..., to the linker: with -flto the machine code is generated at link time and clang does not
# forward -mllvm there by itself).
# -alN: align every basic block that is only reached by a jump (the case targets of the hashing switch,
#       loop heads) to 2^N bytes, so the refetch after a mispredicted jump starts at a fetch-block boundary.
# -jtN: minimum number of switch cases for a jump table. LLVM 18 raised it on AArch64 from 4 to 13, so the
#       8-way case switch of the hash became a tree of ~3 unpredictable conditional branches per round
#       instead of one indirect jump. -jt4 with clang >= 18 restores the old lowering; -jt13 with clang <= 17
#       reproduces the new one. (The option is named differently before and after LLVM 18.)
valign() { local b="${1%-pgo}"; b="${b%-gcc}"; b="${b%-c[0-9]*}"; b="${b%-np}"; b="${b%-jt[0-9]*}"; case "$b" in *-al[0-9]) echo "-align-all-nofallthru-blocks=${b##*-al}";; *) echo "";; esac; }
vjt() { local b="${1%-pgo}"; b="${b%-gcc}"; b="${b%-c[0-9]*}"; b="${b%-np}"; case "$b" in *-jt[0-9]*) echo "${b##*-jt}";; *) echo "";; esac; }
vtune() { local b="${1%-pgo}"; b="${b%-gcc}"; b="${b%-c[0-9]*}"; b="${b%-np}"; b="${b%-jt[0-9]*}"; case "${b%-al[0-9]}" in *-t55) echo "-mtune=cortex-a55";; *-t76) echo "-mtune=cortex-a76";; *-tgen) echo "GENERIC";; *) echo "";; esac; }
vflags() { case "$1" in baseline) echo "";; zipmix) echo "-DVERUS_ZIPMIX";; x2) echo "-DVERUS_X2";; x3) echo "-DVERUS_X2 -DVERUS_LANES=3";; x4) echo "-DVERUS_X2 -DVERUS_LANES=4";; x2auto) echo "-DVERUS_X2 -DVERUS_AUTO";; x2fuse) echo "-DVERUS_X2 -DVERUS_FUSE";; x2fuseauto) echo "-DVERUS_X2 -DVERUS_FUSE -DVERUS_AUTO";; x2sel) echo "-DVERUS_X2 -DVERUS_SEL14";; x2selauto) echo "-DVERUS_X2 -DVERUS_SEL14 -DVERUS_AUTO";; x2sel2) echo "-DVERUS_X2 -DVERUS_SEL14 -DVERUS_SEL18";; x2sel2auto) echo "-DVERUS_X2 -DVERUS_SEL14 -DVERUS_SEL18 -DVERUS_AUTO";; x2percore) echo "-DVERUS_X2 -DVERUS_AUTO -DVERUS_PERCORE";; pristine) echo "-DVERUS_PRISTINE";; x2percorep) echo "-DVERUS_X2 -DVERUS_AUTO -DVERUS_PERCORE -DVERUS_PRISTINE";; *) echo "UNKNOWN";; esac; }
# name the variant prints in the banner (and that must be inside its binary)
vmarker() { case "$1" in x2percorep) echo "x2percore+pristine";; *) echo "$1";; esac; }

device_info() {
  echo "== Device =="
  echo "date:        $(date -u +%Y-%m-%dT%H:%M:%SZ)"
  echo "model:       $(prop ro.product.model)$(cat /proc/device-tree/model 2>/dev/null | tr -d '\0')"
  echo "os:          $(. /etc/os-release 2>/dev/null; echo "${PRETTY_NAME:-unknown}")"
  echo "proot/chroot: $([ -n "${PROOT_TMP_DIR:-}" ] && echo proot || echo no)"
  echo "board:       $(prop ro.board.platform) / $(prop ro.soc.model) / $(prop ro.hardware)"
  echo "android:     $(prop ro.build.version.release)"
  echo "kernel:      $(uname -sr)  arch: $(uname -m)"
  echo "online cpus: $(nproc 2>/dev/null)"
  echo; echo "== CPU =="
  grep -m1 -i '^Features' /proc/cpuinfo
  echo "CPU part per core (0xd03=A53 0xd05=A55 0xd0a=A75 0xd0b=A76 0xd0d=A77 0xd41=A78 0xd44=X1):"
  awk '/^processor/{p=$3} /^CPU part/{print "  cpu" p ": " $4}' /proc/cpuinfo
  echo "per-core max/current MHz (blank = not readable):"
  for c in /sys/devices/system/cpu/cpu[0-9]*; do
    n=${c##*cpu}; mx=$(cat "$c/cpufreq/cpuinfo_max_freq" 2>/dev/null); cu=$(cat "$c/cpufreq/scaling_cur_freq" 2>/dev/null)
    echo "  cpu$n max=${mx:+$((mx/1000))} cur=${cu:+$((cu/1000))} gov=$(cat "$c/cpufreq/scaling_governor" 2>/dev/null)"
  done; echo
}
if [ "$REPORT_ONLY" -eq 1 ]; then device_info; exit 0; fi

# ---------- dependencies ----------
SUDO=""; [ "$(id -u)" -ne 0 ] && have sudo && SUDO="sudo"
if have pkg && [ -d /data/data/com.termux ]; then
  echo "[1/6] Installing build dependencies (Termux)..."
  # one package at a time: a name missing in this Termux version (libomp is not a package) must not block the rest
  for pk in git clang lld make autoconf automake libtool pkg-config libcurl libjansson openssl zlib binutils; do
    DEBIAN_FRONTEND=noninteractive pkg install -y -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold "$pk" >/dev/null 2>&1 || echo "  pkg: could not install $pk"
  done
elif have apt-get; then
  echo "[1/6] Installing build dependencies (apt; may ask for your sudo password)..."
  # wait up to 10 minutes if another apt/dpkg holds the lock (e.g. an install someone started by hand)
  $SUDO apt-get -o DPkg::Lock::Timeout=600 update -qq 2>&1 | tail -2
  $SUDO apt-get -o DPkg::Lock::Timeout=600 install -y git clang lld llvm make autoconf automake libtool pkg-config binutils \
      libcurl4-openssl-dev libjansson-dev libssl-dev zlib1g-dev 2>&1 | tail -3
else
  echo "[1/6] Neither pkg nor apt-get found: install git, clang, lld, autotools and libcurl/jansson/openssl/zlib dev packages yourself."
fi
# compilers asked for with -cNN
for v in $VARIANTS; do
  nn=$(vcc "$v"); [ -z "$nn" ] && continue
  if [ ! -x "/usr/lib/llvm-$nn/bin/clang" ] || [ ! -x "/usr/lib/llvm-$nn/bin/ld.lld" ]; then
    echo "      installing clang-$nn lld-$nn llvm-$nn for variant $v ..."
    if have apt-get; then $SUDO apt-get -o DPkg::Lock::Timeout=600 install -y "clang-$nn" "lld-$nn" "llvm-$nn" 2>&1 | tail -2; fi
    if [ ! -x "/usr/lib/llvm-$nn/bin/clang" ] && have apt-get; then
      # not in the distribution: use LLVM's own repository for this Ubuntu release
      cn=$(. /etc/os-release 2>/dev/null; echo "${VERSION_CODENAME:-}")
      if [ -n "$cn" ]; then
        echo "      adding apt.llvm.org (llvm-toolchain-$cn-$nn) ..."
        key="/etc/apt/trusted.gpg.d/apt.llvm.org.asc"
        if [ ! -s "$key" ]; then
          if have curl; then curl -fsSL https://apt.llvm.org/llvm-snapshot.gpg.key | $SUDO tee "$key" >/dev/null
          elif have wget; then wget -qO- https://apt.llvm.org/llvm-snapshot.gpg.key | $SUDO tee "$key" >/dev/null; fi
        fi
        echo "deb http://apt.llvm.org/$cn/ llvm-toolchain-$cn-$nn main" | $SUDO tee "/etc/apt/sources.list.d/llvm-$nn.list" >/dev/null
        $SUDO apt-get -o DPkg::Lock::Timeout=600 update -qq 2>&1 | tail -2
        $SUDO apt-get -o DPkg::Lock::Timeout=600 install -y "clang-$nn" "lld-$nn" "llvm-$nn" 2>&1 | tail -2
      fi
    fi
  fi
  [ -x "/usr/lib/llvm-$nn/bin/clang" ] || echo "      !! clang-$nn not available here; variant $v will be skipped"
done
# Fail early and clearly if something is still missing.
MISSING=""
for c in git clang clang++ ld.lld make autoconf automake pkg-config; do have "$c" || MISSING="$MISSING $c"; done
for h in curl/curl.h jansson.h openssl/ssl.h zlib.h; do
  printf '#include <%s>\n' "$h" | clang -E -x c - >/dev/null 2>&1 || MISSING="$MISSING header:$h"
done
if [ -n "$MISSING" ] && [ "$SKIP_BUILD" -eq 0 ] && [ "$REPORT_ONLY" -eq 0 ]; then
  echo "Missing:$MISSING"
  echo "Install them (Ubuntu/Debian: sudo apt-get install clang lld autoconf automake libtool pkg-config libcurl4-openssl-dev libjansson-dev libssl-dev zlib1g-dev git make) and run again."
  exit 1
fi
[ -z "$JOBS" ] && { JOBS=$(nproc 2>/dev/null || echo 2); [ "$JOBS" -gt 4 ] && JOBS=4; }

# ---------- source: pinned upstream + embedded variants patch ----------
if [ "$SKIP_BUILD" -eq 0 ]; then
  echo "[2/6] Fetching pinned source $PIN (log: $BUILDLOG)..."
  rm -rf "$WORK/src-orig" "$WORK"/build-*; : > "$BUILDLOG"
  mkdir "$WORK/src-orig" && ( cd "$WORK/src-orig" && git init -q . && \
    git remote add origin https://github.com/Oink70/CCminer-ARM-optimized.git && \
    { git fetch -q --depth 1 origin "$PIN" || git fetch -q origin; } && git checkout -q "$PIN" ) >>"$BUILDLOG" 2>&1 \
    || { echo "fetch failed"; tail -20 "$BUILDLOG"; exit 1; }
  # Patch is embedded below (gzip+base64). It only ADDS verus/verus_variant.h, tests/verus_difftest.c,
  # a macro block in verus/haraka.h that is inert unless -DVERUS_ZIPMIX, one banner line, a benchmark-mode
  # fix in verus/verusscan.cpp (upstream's --benchmark never finished a scan call for Verus), and it blanks the
  # sample wallet/pool in ccminer.conf (upstream ships a default wallet there that is auto-loaded).
  sed -n '/^__PATCH__$/,$p' "$0" | tail -n +2 | base64 -d | gunzip > "$WORK/variants.patch" \
    && ( cd "$WORK/src-orig" && git apply --whitespace=nowarn "$WORK/variants.patch" ) >>"$BUILDLOG" 2>&1 \
    || { echo "patch failed"; tail -20 "$BUILDLOG"; exit 1; }
  # benchmarks never touch a pool: blank the sample pool/wallet in ccminer.conf here (the fork's own copy has real values)
  sed -i 's#"url" *: *"[^"]*"#"url" : "stratum+tcp://YOUR_POOL_HOST:PORT"#; s#"user" *: *"[^"]*"#"user" : "YOUR_WALLET.YOUR_WORKER"#' "$WORK/src-orig/ccminer.conf"

  echo 'int main(void){return 0;}' > "$WORK/probe.c"
  # Upstream's configure.sh was written for a recent clang. Older clangs (Ubuntu 20.04 ships clang 10) reject some
  # of its flags ("unknown argument") and then configure fails with "C compiler cannot create executables".
  # Probe each flag with the installed compiler/linker and drop the ones it rejects. Every variant gets the same
  # flags on a given device, so comparisons stay fair; the removed flags are listed in the report.
  rmf_for() { # compiler -> the configure.sh flags it rejects, '|'-separated
    local r=""
    probe() { "$1" -x c "$WORK/probe.c" "${@:2}" -o "$WORK/probe.out" >/dev/null 2>&1; }
    probe "$1" -ffinite-loops || r="$r|-ffinite-loops"
    probe "$1" -mfix-cortex-a53-835769 || r="$r|-mfix-cortex-a53-835769"
    probe "$1" -mllvm -enable-loop-distribute || r="$r|-mllvm -enable-loop-distribute"
    if ! probe "$1" -O3 -flto -fuse-ld=lld; then r="$r|-flto|-fuse-ld=lld|-Wl,-hugetlbfs-align"
    elif ! probe "$1" -fuse-ld=lld -Wl,-hugetlbfs-align; then r="$r|-Wl,-hugetlbfs-align"; fi
    echo "${r#|}"
  }
  RMF=$(rmf_for clang)
  [ -n "$RMF" ] && echo "  note: this clang/linker rejects: $(echo "$RMF" | tr '|' ' ') -> building without them"
  echo "[3/6] Building variants: $VARIANTS ($JOBS compile jobs)"
  for v in $VARIANTS; do
    vb=$(vbase "$v"); tn=$(vtune "$v")
    fl=$(vflags "$vb"); [ "$fl" = "UNKNOWN" ] && { echo "unknown variant $v"; exit 1; }
    d="$WORK/build-$v"
    echo "  - $v ${fl:+($fl)} ${tn:+[tune: $tn]}"
    # The upstream tree ships generated build files (configure, Makefile.in) AND stale build products
    # (a prebuilt ccminer and *.o files). Regenerating with autogen fails on current autoconf, and is
    # not needed, so use the shipped configure as-is but delete every old build product first so nothing
    # stale is linked. configure.sh is upstream's own flag set (clang, lld, -mtune=cortex-a53).
    nn=$(vcc "$v"); CCD=""; GCCB=""; GSUF=""
    if vgcc "$v"; then
      GV=""
      for g in 14 13 12; do have "g++-$g" && have "gcc-$g" && { GV=$g; break; }; done
      if [ -z "$GV" ] && have apt-get; then $SUDO apt-get -o DPkg::Lock::Timeout=600 install -y gcc-12 g++-12 2>&1 | tail -1; have g++-12 && GV=12; fi
      if [ -z "$GV" ]; then gm=$(gcc -dumpversion 2>/dev/null | cut -d. -f1); [ "${gm:-0}" -ge 12 ] 2>/dev/null && GV=""; fi
      if [ -z "$GV" ] && ! { have gcc && [ "$(gcc -dumpversion 2>/dev/null | cut -d. -f1)" -ge 12 ] 2>/dev/null; }; then
        echo "    skipped: needs GCC 12 or newer (this system has $(gcc -dumpversion 2>/dev/null || echo none))"
        VARIANTS=$(echo " $VARIANTS " | sed "s# $v # #; s#^ ##; s# \$##"); continue
      fi
      GCCB=1; GSUF="${GV:+-$GV}"
      echo "    compiler: $(gcc${GV:+-$GV} --version | head -1)"
      vpgo "$v" && { echo "    skipped: -pgo is clang-only"; VARIANTS=$(echo " $VARIANTS " | sed "s# $v # #; s#^ ##; s# \$##"); continue; }
    fi
    if [ -n "$nn" ]; then
      CCD="/usr/lib/llvm-$nn/bin"
      [ -x "$CCD/clang" ] || { echo "    skipped: clang-$nn not installed"; VARIANTS=$(echo " $VARIANTS " | sed "s# $v # #; s#^ ##; s# \$##"); continue; }
      echo "    compiler: $("$CCD/clang" --version | head -1)"
    fi
    # codegen -mllvm options for this variant (needs to know the clang version for the jump table option)
    MO=""; a=$(valign "$v"); [ -n "$a" ] && MO="$a"; jt=$(vjt "$v")
    if [ -n "$jt" ]; then
      cmaj=$("${CCD:+$CCD/}clang" --version 2>/dev/null | grep -o 'version [0-9]*' | head -1 | awk '{print $2}')
      if [ "${cmaj:-0}" -ge 18 ] 2>/dev/null; then MO="$MO -aarch64-min-jump-table-entries=$jt"; else MO="$MO -min-jump-table-entries=$jt"; fi
    fi
    XC=""; XL=""
    if [ -n "$MO" ]; then
      [ -n "$GCCB" ] && { echo "    skipped: -al/-jt are clang options"; VARIANTS=$(echo " $VARIANTS " | sed "s# $v # #; s#^ ##; s# \$##"); continue; }
      for o in $MO; do XC="$XC -mllvm $o"; XL="$XL -Wl,-mllvm,$o"; done; XC=${XC# }; XL=${XL# }
      echo "    codegen options: $MO"
    fi
    bld() { # dir extra-compiler-and-linker-flags
      local R="$RMF"; [ -n "$CCD" ] && R=$(rmf_for "$CCD/clang"); [ -n "$GCCB" ] && R=""
      rm -rf "$1"; cp -r "$WORK/src-orig" "$1"
      ( cd "$1" && find . -name '*.o' -delete && rm -f ccminer *.opt.yaml config.status && \
          { if [ -n "$CCD" ]; then sed -i "s#CXX=clang++ CC=clang#CXX=$CCD/clang++ CC=$CCD/clang#" configure.sh; fi; true; } && \
          { if [ -n "$GCCB" ]; then printf '%s\n' 'X="-O3 -ffast-math -mfix-cortex-a53-835769 -D_REENTRANT -falign-functions=16 -fomit-frame-pointer -fpic -pthread -flto=auto -fno-stack-protector -flax-vector-conversions"' \
              "./configure CC=gcc$GSUF CXX=g++$GSUF AR=gcc-ar$GSUF RANLIB=gcc-ranlib$GSUF "'CFLAGS="-finline-functions -march=armv8-a+crypto -mtune=cortex-a53 $X" CXXFLAGS="-funroll-loops -finline-functions -march=armv8-a+crypto -mtune=cortex-a53 $X" LDFLAGS="-flto=auto"' > configure.sh; fi; true; } && \
          { if [ -n "$R" ]; then echo "$R" | tr '|' '\n' | while IFS= read -r f; do sed -i "s# $f##g" configure.sh; done; fi; true; } && \
          { if [ "$tn" = GENERIC ]; then sed -i 's# -mtune=cortex-a53##g' configure.sh; elif [ -n "$tn" ]; then sed -i "s#-mtune=cortex-a53#$tn#g" configure.sh; fi; true; } && \
          { if [ -n "$2" ]; then sed -i "s#^extracflags=\"#extracflags=\"$2 #" configure.sh && sed -i "s#LDFLAGS=\"-v -flto#LDFLAGS=\"-v -flto $2#" configure.sh; fi; true; } && \
          { if vnp "$v"; then sed -i "s# -fpic##g" configure.sh; fi; true; } && \
          { if [ -n "$XC" ]; then sed -i "s#^extracflags=\"#extracflags=\"$XC #" configure.sh && sed -i "s#LDFLAGS=\"-v -flto#LDFLAGS=\"-v -flto $XL#" configure.sh; fi; true; } && \
          ./configure.sh && make -j"$JOBS" CPPFLAGS="$fl" ) >>"$BUILDLOG" 2>&1
    }
    if vpgo "$v"; then
      PROFDATA=""
      cm=$("${CCD:+$CCD/}clang" --version 2>/dev/null | grep -o 'version [0-9]*' | head -1 | awk '{print $2}')
      for c in ${CCD:+"$CCD/llvm-profdata"} llvm-profdata "llvm-profdata-$cm" "/usr/lib/llvm-$cm/bin/llvm-profdata"; do have "$c" && { PROFDATA="$c"; break; }; [ -x "$c" ] && { PROFDATA="$c"; break; }; done
      [ -z "$PROFDATA" ] && { echo "  !! $v: llvm-profdata not found (install the llvm package); skipping this variant"; VARIANTS=$(echo " $VARIANTS " | sed "s# $v # #; s#^ ##; s# \$##"); continue; }
      echo "    instrumented build, then training on this phone (~50 s)..."
      bld "$d-inst" "-fprofile-instr-generate"
      [ -x "$d-inst/ccminer" ] || { echo "BUILD FAILED for $v (instrumented). Last lines of $BUILDLOG:"; tail -25 "$BUILDLOG"; exit 1; }
      PD="$d-prof"; rm -rf "$PD"; mkdir -p "$PD"
      # cover every hashing path: plain loop, two-nonce x2 / sel / sel2 (env overrides of the auto variants)
      for e in "VERUS_LANES=1:15" "VERUS_LANES=2 VERUS_SEL=0:12" "VERUS_LANES=2 VERUS_SEL=1:8" "VERUS_LANES=2 VERUS_SEL=3:12"; do
        env ${e%:*} LLVM_PROFILE_FILE="$PD/%p.profraw" "$d-inst/ccminer" -a verus --benchmark -t 1 --time-limit "${e##*:}" --no-color >/dev/null 2>&1 </dev/null
      done
      "$PROFDATA" merge -o "$PD/verus.profdata" "$PD"/*.profraw >>"$BUILDLOG" 2>&1 || { echo "  !! $v: profile merge failed, see $BUILDLOG"; exit 1; }
      echo "    profile: $(ls "$PD"/*.profraw | wc -l) runs merged with $PROFDATA; optimised build..."
      bld "$d" "-fprofile-use=$PD/verus.profdata -Wno-profile-instr-unprofiled -Wno-profile-instr-out-of-date -Wno-backend-plugin"
    else
      bld "$d" ""
    fi
    if [ -x "$d/ccminer" ] && [ "$d/ccminer" -nt "$d/verus/verus_variant.h" ]; then
      # Prove the right code was linked: the variant name literal must be in the binary.
      case "$vb" in
        baseline) grep -q 'baseline+' "$d/ccminer" && { echo "  !! $v binary contains variant code"; exit 1; } ;;
        *)        grep -q "baseline+$(vmarker "$vb")" "$d/ccminer" || { echo "  !! $v binary lacks the variant marker (stale objects?)"; exit 1; } ;;
      esac
      cp "$d/ccminer" "$BIN/ccminer-$v"
    elif [ -n "$CCD" ] || [ -n "$GCCB" ]; then
      echo "    !! build with this compiler failed; dropping $v. First errors:"; grep -E 'error|Error' "$BUILDLOG" | grep -v conftest | tail -6
      VARIANTS=$(echo " $VARIANTS " | sed "s# $v # #; s#^ ##; s# \$##")
    else echo "BUILD FAILED for $v. First errors, then last 25 lines of $BUILDLOG:"; grep -m8 -E 'error|Error|cannot find|No such file' "$BUILDLOG"; echo ...; tail -25 "$BUILDLOG"
      [ -f "$d/config.log" ] && { echo "--- config.log (compiler test) ---"; grep -E '^(clang|ld\.lld|ld|/usr/bin/ld)[^ ]*: (error|warning)|unknown argument|cannot find|conftest' "$d/config.log" | grep -v '^ac_cv\|^[0-9]*:ac_' | tail -12; }
      echo "Send me the text above (and $BUILDLOG if you can)."; exit 1; fi
  done
fi

# ---------- bit-exactness: every variant vs baseline on this CPU ----------
echo "[4/6] Differential test on this CPU (variant must equal baseline)"
DT_RESULTS=""
SRC="$WORK/src-orig"
for v in $VARIANTS; do
  vb=$(vbase "$v"); [ "$vb" = "baseline" ] && continue
  vpgo "$v" && continue   # same source as the variant without -pgo, tested there
  fl=$(vflags "$vb"); T="$WORK/dt-$v"; rm -rf "$T"; mkdir -p "$T"
  case "$fl" in *VERUS_PRISTINE*)
    # pristine restore vs the original journal + FixKey, key kept across 1000 nonces at a time
    CFL="-O2 -march=armv8-a+crypto -fno-strict-aliasing -I$SRC -I$SRC/verus"
    if ( cd "$SRC" && clang++ $CFL -std=gnu++11 -c verus/verus_clhash_portable.cpp -o "$T/clp.o" && \
         clang $CFL -c verus/haraka.c -o "$T/hk.o" && clang $CFL -c verus/haraka_portable.c -o "$T/hkp.o" && \
         clang++ $CFL -std=gnu++11 tests/verus_pristinetest.cpp "$T/clp.o" "$T/hk.o" "$T/hkp.o" -o "$T/pristinetest" ) >>"$BUILDLOG" 2>&1; then
      R=$("$T/pristinetest" 200000 | tail -1); DT_RESULTS="${DT_RESULTS}  $v: $R
"
    else DT_RESULTS="${DT_RESULTS}  $v: pristinetest did not build (see $BUILDLOG)
"; fi
    [ "$vb" = pristine ] && continue;;
  esac
  case "$vb" in x2*|x3|x4)
    CFL="-O2 -march=armv8-a+crypto -fno-strict-aliasing -I$SRC -I$SRC/verus"
    if ( cd "$SRC" && clang++ $CFL -std=gnu++11 $fl -c verus/verus_clhash_portable.cpp -o "$T/cl.o" && \
         clang $CFL -c verus/haraka.c -o "$T/hk.o" && clang $CFL -c verus/haraka_portable.c -o "$T/hkp.o" && \
         clang++ $CFL -std=gnu++11 $fl tests/verus_x2test.cpp "$T/cl.o" "$T/hk.o" "$T/hkp.o" -o "$T/x2test" ) >>"$BUILDLOG" 2>&1; then
      R=$("$T/x2test" 200000 | tail -1); DT_RESULTS="${DT_RESULTS}  $v: $R
"
    else DT_RESULTS="${DT_RESULTS}  $v: x2test did not build (see $BUILDLOG)
"; fi
    continue;;
  esac
  CFL="-O2 -march=armv8-a+crypto -fno-strict-aliasing -I$SRC -I$SRC/verus"
  if ( cd "$SRC" && clang $CFL -Dharaka512_keyed=haraka512_keyed_base -Dharaka512_keyed_x2=haraka512_keyed_x2_base -c verus/haraka.c -o "$T/hb.o" && \
       clang $CFL $fl -Dharaka512_keyed=haraka512_keyed_var -Dharaka512_keyed_x2=haraka512_keyed_x2_var -c verus/haraka.c -o "$T/hv.o" && \
       clang $CFL tests/verus_difftest.c "$T/hb.o" "$T/hv.o" -o "$T/difftest" ) >>"$BUILDLOG" 2>&1; then
    R=$("$T/difftest" 2000000 | tail -1); DT_RESULTS="${DT_RESULTS}  $v: $R
"
  else DT_RESULTS="${DT_RESULTS}  $v: difftest did not build (see $BUILDLOG)
"; fi
done
printf '%s' "$DT_RESULTS"
case "$DT_RESULTS" in *FAIL*|*"did not build"*) echo "A variant is not verified; benchmarking continues but DO NOT trust it for mining.";; esac

# ---------- instruction check ----------
OBJDUMP=""; for o in objdump llvm-objdump; do have "$o" && { OBJDUMP="$o"; break; }; done
INSN=""
for v in $VARIANTS; do
  if [ -n "$OBJDUMP" ]; then
    a=$("$OBJDUMP" -d "$BIN/ccminer-$v" 2>/dev/null | grep -c -E '\baese\b'); p=$("$OBJDUMP" -d "$BIN/ccminer-$v" 2>/dev/null | grep -c -E '\bpmull2?\b')
  else a="n/a"; p="n/a"; fi
  INSN="${INSN}  $v: aese=$a pmull=$p (0 would mean no hardware crypto)
"
done

# ---------- benchmark (variants alternate within each round) ----------
NCPU=$(nproc 2>/dev/null || echo 1)
# cpu number + "implementer:part" for every core
CORES=$(awk '/^processor/{p=$3} /^CPU implementer/{i=$4} /^CPU part/{print p, i ":" $4}' /proc/cpuinfo)
PLAN=""   # lines: label|threads|affinity-mask-or-empty
if [ -n "$THREADS" ]; then
  for t in $THREADS; do PLAN="${PLAN}${t}T-unpinned|${t}|
"; done
elif [ "$SWEEP" -eq 1 ]; then
  # in-order little cores: ARM A34/A35/A53/A55/A510/A520 and Qualcomm Kryo Silver (0x51:801/803/805)
  ISLIT='{split($2,a,":"); lit=(a[1]=="0x41" && (a[2]=="0xd02"||a[2]=="0xd03"||a[2]=="0xd04"||a[2]=="0xd05"||a[2]=="0xd46"||a[2]=="0xd80")) || (a[1]=="0x51" && (a[2]=="0x801"||a[2]=="0x803"||a[2]=="0x805"))}'
  BIGS=$(echo "$CORES" | awk "$ISLIT"' !lit{print $1}'); LITS=$(echo "$CORES" | awk "$ISLIT"' lit{print $1}')
  nb=$(echo "$BIGS" | grep -c .); nl=$(echo "$LITS" | grep -c .); bmask=0
  for c in $BIGS; do bmask=$((bmask | (1<<c))); done
  k=0; m=$bmask
  while [ "$k" -le "$nl" ]; do
    [ $((nb+k)) -gt 0 ] && PLAN="${PLAN}${nb}big+${k}little|$((nb+k))|$(printf '0x%x' $m)
"
    k=$((k+1)); c=$(echo "$LITS" | sed -n "${k}p"); [ -n "$c" ] && m=$((m | (1<<c)))
  done
else
  for k in $(echo "$CORES" | awk '{print $2}' | sort -u); do
    list=$(echo "$CORES" | awk -v k="$k" '$2==k{print $1}')
    first=$(echo "$list" | head -1); cnt=$(echo "$list" | wc -l); mask=0
    for c in $list; do mask=$((mask | (1<<c))); done
    PLAN="${PLAN}1T@cpu${first}[${k}]|1|$(printf '0x%x' $((1<<first)))
"
    [ "$cnt" -gt 1 ] && PLAN="${PLAN}${cnt}T@cores[${k}]|${cnt}|$(printf '0x%x' $mask)
"
  done
  PLAN="${PLAN}${NCPU}T@all|${NCPU}|
"
fi
PLAN=$(printf '%s' "$PLAN" | sed '/^$/d')
echo "[5/6] Benchmark plan (label|threads|mask):"; echo "$PLAN" | sed 's/^/  /'
NVAR=$(set -- $VARIANTS; echo $#); NCFG=$(echo "$PLAN" | wc -l); TOTAL=$((NCFG*ROUNDS*NVAR))
echo "      variants [$VARIANTS], $ROUNDS round(s), ${DUR}s runs, ${COOL}s cooldown"
echo "      $TOTAL runs, about $(( (TOTAL*(DUR+COOL)+59)/60 )) minutes. Nothing is frozen: one line is printed per finished run."
RAW="$WORK/raw.tsv"; : > "$RAW"; idx=0; RUN=0
rm -f "$WORK"/bench_*.log "$WORK"/samp_*.txt
# big vs little cores (little = in-order: ARM A34/A35/A53/A55/A510/A520, Kryo Silver), used for the clock-speed columns
ISLIT='{split($2,a,":"); lit=(a[1]=="0x41" && (a[2]=="0xd02"||a[2]=="0xd03"||a[2]=="0xd04"||a[2]=="0xd05"||a[2]=="0xd46"||a[2]=="0xd80")) || (a[1]=="0x51" && (a[2]=="0x801"||a[2]=="0x803"||a[2]=="0x805"))}'
BIGS=$(echo "$CORES" | awk "$ISLIT"' !lit{print $1}' | tr '\n' ' '); LITS=$(echo "$CORES" | awk "$ISLIT"' lit{print $1}' | tr '\n' ' ')
# every 5 s while a run is going: average current MHz of big cores, of little cores, and the hottest thermal zone (C)
sampler() {
  while :; do
    b=0; nb=0; for c in $BIGS; do f=$(cat /sys/devices/system/cpu/cpu$c/cpufreq/scaling_cur_freq 2>/dev/null) && { b=$((b+f)); nb=$((nb+1)); }; done
    l=0; nl=0; for c in $LITS; do f=$(cat /sys/devices/system/cpu/cpu$c/cpufreq/scaling_cur_freq 2>/dev/null) && { l=$((l+f)); nl=$((nl+1)); }; done
    tm=0; for z in /sys/class/thermal/thermal_zone*/temp; do v=$(cat "$z" 2>/dev/null) || continue; case "$v" in ''|*[!0-9]*) continue;; esac
      [ "$v" -lt 1000 ] && v=$((v*1000)); [ "$v" -lt 150000 ] && [ "$v" -gt "$tm" ] && tm=$v; done
    # battery temperature (tenths of a degree C); readable on phones where the thermal zones are not
    bt=$(cat /sys/class/power_supply/battery/temp 2>/dev/null); case "$bt" in ''|*[!0-9]*) bt=0;; esac
    echo "$([ $nb -gt 0 ] && echo $((b/nb/1000)) || echo 0) $([ $nl -gt 0 ] && echo $((l/nl/1000)) || echo 0) $((tm/1000)) $((bt/10))"
    sleep 5
  done
}
echo "$PLAN" | while IFS='|' read -r label t mask; do
  idx=$((idx+1))
  r=1; while [ "$r" -le "$ROUNDS" ]; do
    # reverse the variant order every other round so no variant always runs on a phone the others heated up
    VORD="$VARIANTS"; [ $((r % 2)) -eq 0 ] && VORD=$(echo $VARIANTS | tr ' ' '\n' | tac | tr '\n' ' ')
    for v in $VORD; do
      LOG="$WORK/bench_${v}_${idx}_r${r}.log"; SAMP="$WORK/samp_${v}_${idx}_r${r}.txt"
      RUN=$((RUN+1)); printf '  [%d/%d] %-22s %-11s round %d ... ' "$RUN" "$TOTAL" "$label" "$v" "$r"
      sampler > "$SAMP" 2>/dev/null & SP=$!
      "$BIN/ccminer-$v" -a verus --benchmark -t "$t" ${mask:+--cpu-affinity "$mask"} --time-limit "$DUR" --no-color >"$LOG" 2>&1 </dev/null
      kill "$SP" 2>/dev/null; wait "$SP" 2>/dev/null
      HSEND=$(grep -E '^[0-9]+$' "$LOG" | tail -1)
      # time-averaged rate from the periodic "Total:" lines (first 20% dropped as warm-up); the final number alone
      # is only the rate at the very end of the run
      HSAVG=$(grep -o 'Total: [0-9.]* [kMG]*H/s' "$LOG" | awk '{u=$3; m=1; if(u~/^k/)m=1e3; else if(u~/^M/)m=1e6; else if(u~/^G/)m=1e9; v[n++]=$2*m}
        END{ if(n<5){exit} s=0; c=0; for(i=int(n*0.2);i<n;i++){s+=v[i];c++} printf "%.0f", s/c }')
      HS=${HSAVG:-$HSEND}
      MS=$(awk 'NR>1{b+=$1;l+=$2;n++; if($3>t)t=$3; if($4>bt)bt=$4} END{if(n) printf "%d\t%d\t%d\t%d", b/n, l/n, t, bt; else printf "0\t0\t0\t0"}' "$SAMP")
      printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$idx" "$label" "$v" "$r" "${HS:-0}" "$MS" >> "$RAW"
      echo "${HS:-no result} H/s  (MHz big/little, max C, battery C: $(echo "$MS" | tr '\t' ' '))"
      [ -z "$HS" ] && { echo "  (no result: $v $label r=$r; last lines of $LOG)"; tail -6 "$LOG"; }
      [ "$RUN" -lt "$TOTAL" ] && sleep "$COOL"   # no cooldown after the last run
    done
    r=$((r+1))
  done
done

# ---------- ablation: where does the time go on each core type? ----------
# Each build removes ONE thing on purpose (the hash is wrong, this is timing only) to show the most that
# optimising it could ever win. Single thread, pinned with taskset to the first core of each core type.
ABL_REPORT=""
if [ "$ABLATE" -eq 1 ] && [ -f "$WORK/src-orig/tests/verus_ablate.cpp" ]; then
  echo "[5b] Ablation timings (where does the time go?), about 7-9 minutes..."
  AD="$WORK/abl"; rm -rf "$AD"; mkdir -p "$AD"; SRC="$WORK/src-orig"
  CF="-O2 -march=armv8-a+crypto -fno-strict-aliasing -I$SRC -I$SRC/verus"
  ABLN="full pristine nodiv innerfix switchfix nofix noharaka nomulhrs x2full x2nodiv x2innerfix x2switchfix x2nofix x2noharaka x2nomulhrs"
  # x2* = the same experiments on the two-nonce path (what still limits x2 on this core type)
  ablf() { x=""; n="$1"; case "$n" in x2*) x="-DVERUS_X2"; n="${n#x2}";; esac
    case "$n" in full) echo "$x";; pristine) echo "$x -DVERUS_PRISTINE";; nodiv) echo "$x -DVERUS_ABL_NODIV";; innerfix) echo "$x -DVERUS_ABL_INNER_FIXED";;
    switchfix) echo "$x -DVERUS_ABL_SWITCH_FIXED";; nofix) echo "$x -DVERUS_ABL_NOFIX";; noharaka) echo "$x -DVERUS_ABL_NOHARAKA";;
    nomulhrs) echo "$x -DVERUS_ABL_NOMULHRS";; esac; }
  ABL_OK=1
  ( cd "$SRC" && clang $CF -c verus/haraka.c -o "$AD/hk.o" && clang $CF -c verus/haraka_portable.c -o "$AD/hkp.o" ) >>"$BUILDLOG" 2>&1 || ABL_OK=0
  for n in $ABLN; do
    [ "$ABL_OK" -eq 1 ] || break
    f=$(ablf "$n")
    ( cd "$SRC" && clang++ $CF -std=gnu++11 $f -c verus/verus_clhash_portable.cpp -o "$AD/cl-$n.o" && \
      clang++ $CF -std=gnu++11 $f tests/verus_ablate.cpp "$AD/cl-$n.o" "$AD/hk.o" "$AD/hkp.o" -o "$AD/abl-$n" ) >>"$BUILDLOG" 2>&1 || ABL_OK=0
  done
  if [ "$ABL_OK" -eq 1 ]; then
    PIN_CMD=""; have taskset && PIN_CMD="taskset -c"
    ABLRAW="$WORK/abl.tsv"; : > "$ABLRAW"
    for k in $(echo "$CORES" | awk '{print $2}' | sort -u); do
      first=$(echo "$CORES" | awk -v k="$k" '$2==k{print $1}' | head -1)
      for r in 1 2; do for n in $ABLN; do
        if [ -n "$PIN_CMD" ]; then hs=$($PIN_CMD "$first" "$AD/abl-$n" 3 2>/dev/null | head -1)
        else hs=$("$AD/abl-$n" 3 2>/dev/null | head -1); fi
        printf '%s\t%s\t%s\t%s\n' "$k" "cpu$first" "$n" "${hs:-0}" >> "$ABLRAW"
      done; done
      echo "  core type $k (cpu$first) done"
    done
    ABL_REPORT=$(awk -F'\t' '{ key=$1 SUBSEP $3; lab[$1]=$2; n[key]++; s[key]+=$4; T[$1]=1; N[$3]=1 }
      END { for (t in T) { fk=t SUBSEP "full"; b=(fk in n)? s[fk]/n[fk] : 0
        printf "  core type %s (%s)%s\n", t, lab[t], "'"$([ -n "$PIN_CMD" ] || echo ' [UNPINNED: taskset missing]')"'"
        split("full pristine nodiv innerfix switchfix nofix noharaka nomulhrs x2full x2nodiv x2innerfix x2switchfix x2nofix x2noharaka x2nomulhrs", O, " ")
        x2k=t SUBSEP "x2full"; b2=(x2k in n)? s[x2k]/n[x2k] : 0
        for (i=1;i<=15;i++) { v=O[i]; k=t SUBSEP v; if (!(k in n)) continue; m=s[k]/n[k]; bb=(v ~ /^x2/)? b2 : b
          if (v=="x2full") printf "    %-12s %10.0f H/s  %s   <- two-nonce path, percentages below are vs this line\n", v, m, (b>0 ? sprintf("%+.1f%% vs full", (m/b-1)*100) : "")
          else printf "    %-12s %10.0f H/s  %s\n", v, m, (bb>0 ? sprintf("%+.1f%%", (m/bb-1)*100) : "") } } }' "$ABLRAW")
  else ABL_REPORT="  (ablation harness did not build, see $BUILDLOG)"; fi
fi

# ---------- report ----------
echo "[6/6] Writing report to $REPORT"
{
  device_info
  echo "== Build =="
  echo "upstream commit: $PIN (pinned)"
  echo "compiler:        $(clang --version 2>/dev/null | head -1)"
  [ -n "${RMF:-}" ] && echo "flags dropped:   $(echo "$RMF" | tr '|' ' ')  (rejected by this clang/linker)"
  echo "variants:        $VARIANTS"
  printf '%s' "$INSN"
  echo; echo "== Differential test (variant output == baseline output, 2,000,000 random inputs) =="
  printf '%s' "${DT_RESULTS:-  (baseline only)
}"
  echo; echo "== Verushash benchmark (${DUR}s runs, ${ROUNDS} round(s), ${COOL}s cooldown) =="
  echo "  (H/s = time-averaged over each run; MHz = average clock of big / little cores during the run;"
  echo "   max_C = hottest thermal sensor, 0 = not readable here; batt_C = hottest battery reading)"
  echo "config                   variant        mean_H/s   min_H/s   max_H/s   vs_baseline  MHz_big MHz_lit  max_C batt_C"
  awk -F'\t' '
    { k=$1 SUBSEP $3; lab[$1]=$2; n[k]++; s[k]+=$5; if(!(k in mn)||$5<mn[k])mn[k]=$5; if($5>mx[k])mx[k]=$5; C[$1]=1; V[$3]=1
      fb[k]+=$6; fl[k]+=$7; if($8>tc[k])tc[k]=$8; if($9>tb[k])tb[k]=$9 }
    END { for (c in C) { bk=c SUBSEP "baseline"; b=((bk in n) ? s[bk]/n[bk] : 0)
        for (v in V) { k=c SUBSEP v; if (!(k in n)) continue; m=s[k]/n[k]
          printf "%03d %-24s %-12s %10.0f %9.0f %9.0f   %-11s %7.0f %7.0f %6d %6d\n", c, lab[c], v, m, mn[k], mx[k], (b>0 ? sprintf("%+.2f%%", (m/b-1)*100) : "n/a"), fb[k]/n[k], fl[k]/n[k], tc[k], tb[k] } } }' "$RAW" | sort -k1,1n -k3,3 | cut -c5-
  echo; echo "(a difference smaller than the min-max spread within a variant is noise)"
  if ls "$WORK"/bench_*auto_*.log "$WORK"/bench_*percore*_*.log >/dev/null 2>&1; then
    echo; echo "== auto/percore variants: which path did each thread take? (nonces hashed per step, per cpu) =="
    cat "$WORK"/bench_*auto_*.log "$WORK"/bench_*percore*_*.log 2>/dev/null | grep -h "Verus thread" | sed 's/^\[[^]]*\] *//; s/thread [0-9]* on/thread on/' | sort | uniq -c | sed 's/^/  /'
  fi
  if [ -n "$ABL_REPORT" ]; then
    echo; echo "== Where does the time go? (single thread; each line removes ONE thing on purpose, hash is wrong, timing only) =="
    echo "  full=real pipeline  nodiv=no 64-bit divide  innerfix=predictable inner branches  switchfix=predictable case order"
    echo "  nofix=no key restore  noharaka=no final Haraka  nomulhrs=no mulhrs.   Percent = the most that optimising it could win."
    echo "  pristine is NOT an ablation: it is the real pristine variant (correct hashes) timed in the same harness."
    printf '%s\n' "$ABL_REPORT"
  fi
  echo; echo "== Post-run CPU frequencies (a big drop vs max above = throttling) =="
  for c in /sys/devices/system/cpu/cpu[0-9]*; do n=${c##*cpu}; cu=$(cat "$c/cpufreq/scaling_cur_freq" 2>/dev/null); echo "  cpu$n cur=${cu:+$((cu/1000))}"; done
} | tee "$REPORT"
echo; echo "Done. Paste the report above (or send $REPORT) back to Claude."
exit 0
__PATCH__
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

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

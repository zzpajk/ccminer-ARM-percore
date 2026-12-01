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

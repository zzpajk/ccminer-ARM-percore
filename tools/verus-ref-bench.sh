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

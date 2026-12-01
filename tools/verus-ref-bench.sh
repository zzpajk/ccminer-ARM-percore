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

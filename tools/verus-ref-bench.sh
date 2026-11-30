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

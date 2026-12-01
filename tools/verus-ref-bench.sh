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
mirsHxy5sU2IlxC4rZfPf3U7By9/Tu3RvIqV61ZsrFQxl7LL0gZHKSy6ho67nt1Bb/UCxuFHm11d
PFFNXHzo4H2qxHkjFRXRq6XUxNjsqhpWkq2zU3UuO6nG2Uk1xk7IvyReoJbiN/V7fnPPb+75zZej
8eVqbkUbr0hN/AIOFq+nPLo32XRFW8L3bld5LGR/vlegfGGBynIxI6sDaryypO1VdCvfu4lupWuv
rlvJ/6Xtl8713WT2r2NB+RJ52W2fTuwvPZ3Yv+423v9zTyf2lyPm/g3tQPu3dDqxv+R04tY43icy
n+xnG0/ufW7ufW7ufW7ugs+Nc32fm3vOes9Z7znrX4Cz3jvw3Dvw3Dvw3GkHHuf6Djz3bPqeTd+z
6f9WBfjeG+jeG+jeG+gzewM5+d5AjmTnlXt2fs/O79n5X4qd37sW3bsW3XnXIifftciRBXJdixTz
qt8zr3vmdc+8/kt10Xs/pXs/pXs/pUwzrfuZw/ncBnMsJGxfMGv5xD6y4ZfsI/sJrDv7y607d50/
aknj3l3p3l3p3l3pLroruZ85RNA9g71nsPcM9k4y2HuvpXuvpXuvpTvtteR+5rBD99z6nlvfc+u/
jjp877x077x077z0mZ2X3HznJVdy9co9V7/n6vdc/a/I1e99mO59mO68D5Ob78PkygK5PkyKh9Xv
edg9D7vnYf/dmum9K9O9K9O9K1Mmj/U65TgLLWsW6skCTryAkyrgxgu4qQK5mqYqUIkXqKQK5AoC
qkCuIKAK1OMF6rEClNOyuaJ0vH9T6Xh/Pel4/wuVjveXSMf7y5hVJB3vX1c63r+edLx/Del4Py0d
719HOt7PlY7v/ZPu/ZPu/ZPugn9SxfRPuucW99ziL8It7p1t7p1t7p1t7rSzTcV0trlnPfes579Z
Ubn3HLn3HLn3HPnMniOVfHteRbKoyj2LumdRXwCLuneDuHeDuPNuEJX804+KLJB7+qEIcv2eIN8T
5L+UznB/pn9/pn9/pp/JMKr5Z/pVWSD3TF8VyD3TVwVydQBVIPdMXxXI5WqqQC5XUwVyz/S5QC0f
DjVZIBcOqkAuHFSBXDioArlwUAVy4aAK5MJBFciFQ43Yf/164WpyvRmXU9gvNknk9Rwq/xwKew2H
ykJpRFLY/etQ2CJxx6Cw+9ejsPufi8Lu51LYe9+Le9+Le9+Lu+B7Ub9ebJh7bnbPze652b1vyL1v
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
0Kok4R3gqm1kVZoe//G/TQN+kmvKBQA=

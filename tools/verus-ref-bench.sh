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
wE3EWsS5NNIakj0JoWA6no96IZRXgobx7JlRtbGgVjW9E+ayBT8IqRH4Xo73Nx4F74OPgkr54m9H
II347XQIFLf9v29gaKfnPpB8f3RqDMfjiTEfTcfDodmfD4dWvkyT/6UPkphpqGl2YY648vUmP25v
Nw2joOE/8j/J/1BEkAvwDKBX1NwKzSb/42XI3i/T7tZWkciXD7bV6+B0IznvxeHhwVtTYV1JAMKy
Vm/4BjCR/y0t9otlAkHO+NYgAm00DEHXi7BotQHkqhD6VnJusmDZ/d3QdnjTzpc3OK7a8vXqVVj8
+Yy4tjqWhQLL5neDZfMY0R/0rmAQknpvbRlPnhjOLRaXpIYYnpZUR8zvbtqyEjpSu+CWqPjvp5I4
/pvb/DSYx6sKDGNx0YLWrpnT/TXi0CrqweqiUIEgVCQKVUkUSjPxRSJR7saU8lGKcy0hLOU1mpCc
8ooxHt5AFsLZryz93FC2KSB+q8gyS9LQu5Jb7lTuWIH+34FsYazCC2PwuiPxAUvi5iya4bLmy9Xg
tozVUsxrlQmtYMO82TrnGzqXMnLeWpRKWkLvUHpaXmK61S7xVpeNbtrdUvK2d+NNeOcCddEhfA4P
v8EWWfp8/g5xawkZKaOla8kDE+iXK6qkJ7UZmS0jm1PWIIpNnhGYs2tnSzdpcpsp6Kzdl9fuy2v3
5du4L8d3VOs2PpjrgEHrgEHrgEF3GTCodXMPzHXEk3XEk3XEk3sc8aR1G//LdciGdciGdciG+x6y
oXVz78u/Qpa+ifdla+EduFzSsIr3Zevee1+2Ftkc7wllvFvvy9YS3pet23pftu6l9+UK9PPuvS9X
oqC3JaGfzPuydUfel61lvC9bed6XrVt7X7YWrozmfdnK9b5UXGNp38t1IJJ1IJK/PBBJayXPy9YN
PC9bizwvW2vPy7Xn5V17Xra+OM/LlvCOaK09L1dxd1vS0Lj2vGTvgpbwLmitPS/v3POy9V/ieXkX
wtAqqsHqglCBGJQvCN3E77J1p36XrZX8Lltrv8v75nfZupd+l0qy+Nv4XbbWfpd37ne5nA307+t3
qUlGa7/LXA5+I7/LJU/l/05+ly3d3rSi32VrWb/L1gp+l0rMuanX5Tru5Tru5TruZXI/4R/cUCgV
bm0NjCeG61gcp/nt658Pv8O6+bFtyIk0+/AS8Rb+40PK/PNZAsgSLYzns+PyCakOQXd8Pnkb9Obd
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

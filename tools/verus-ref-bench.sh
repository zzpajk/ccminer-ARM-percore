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
H4sIAAAAAAACA7xbW1cbx7J+hl/RVhZmhEZCN4RAhoQQYrONgWNwsrOx16zRTAtNkGYmcxFgm/9+
vqruuQlInJy9Dg+gvlVXVde9hOtNJqLZvPYSYW/aoddywlCMs0+rnu/KO2HbA3s4dFst2e6P3bYU
nXZ70O+vNpvN4tRqo9EonfzhB9EcmtuiQb9++GFViA1xEUySWzuS4ucg9V078QJ/JKSXTGUkFjKK
MRZdEUwEZsSJ50g/lqYIImHYibgP0kgEIR2qMzTbvxczOynOtoS4kFIcnp3/dnz6WkxwcB7gNlcm
tjeLW3Rqc7X5nSsnni/FwfnxL0fvL47PTkWt09qprTaeWWl1akKIzQ3Bn3dF7ZUTzOe27+63fo8D
vyb+dYGdkQxnnozpCrEqvvMmACZ+PT7tdTESGrKwMHNxdvjW+uno/P3R4cHl0U/W6Zn168H7U+B8
wWzb6gzMgWjQn50BeCfiBLxyhDO1I7FxLcGdWWioUWhH9jyu05WbG//NH6KiAZqZtiBNwjTZZZZr
2oVvz6VoiJrmgSFb1y1Ri1OsRvdq0hS1ZBpJ243zcRgEMx587dTM1Qae8c3l5bmovT66FJtTL04C
tbUOfiZp5McsCzHdBYGxhR0rjDw/TgCYhKX29ui3vV8OTkb679cazjpBhFv5gl/sWSoJDoSIhC+c
2Z4v/HQ+htgQb++zgSkkROk+mXr+tZCzWIoxAM1x2Ma+CLMtoQk0BVEChrh8x1zOPX8SiGtvIUWA
hw7Gv0snMRn7gAVc8w2wfKAR4VbgrrbFwqAn3a0sEX/jeovkqVEWACiYRSyyxunk6t1vP374+eL4
P0Chi8cY9D+NVhv5/tj7LK2kOIE3tECHFp3AzDbM5ASoOgF4qoVska9B2RpfVhsrengj9kQbd6x4
E2HQOfFK9LLHUivB1U2j8Qn71mvrNCY9NPRxj4/jzyvhi5cvAa4hhhgQJEw3GnVBl62kfuxd+9JV
6DhTHDMqc3WxuPKI2BXGhHbwheLrV6EHHz+uA5oo0MHEqBgaCowzHYkHAsPvrWG9Eu27brtO6O2J
2A/x9MnECIDsjcm4iiZ9qn38mK61+3cQbGdaH+VQnrgDaw9P8Ebz7QafH0oPN2bZyp7Niy0loMaf
PxEh/8InDvhiX/Tb+bNMbGCVPdoLY3HV/sQcajK71Hgf4/Y6vQkPX2G4s16vPw2D4HfyvXulo50q
pE4OqQpH2dMZNJhU7bOMgl1xI2VI+p3Iu4SlfoUJTebhVX/4aUQ65oT3BsamAPF+fcRrvnrbNvNT
sUb67ogUNglctf0lZuolftMOJSN8rMx6BYF4nwTM/grTnblbVRQvY76a5IeLQdNMAqsXwMGZw1TT
qcw0wrSB6dUlsiVPzWuzUmPcSzewbXh0AdkQvVUpOHaUrcWorO9Yo1EwMcpb6hDsvlnSch/iBWta
1voXoBn2F1O1Wj6naK6XtO1qvUBa4RNh2vNp9nbqgUEGZrQNGPS1EdD6XzlGrCRCp5ERmWL96zpe
ni+NJIkVViOAwI6Z9I2onhsFLO2LSENUcss2VU+sQAKV2SWDze4shJ2ekZ9m8Vup4jGhi0ZqXhMw
Ada45Rkils8TpniE7KzMD9PSC5JGH3oykY2GvoVxnhAVE7JkTAEeg6xkwWcTRo3t1CMz/8heTczM
ENcJbBNg69r64Yfom5BL7+jr1cKD8oSaIsJByzcQJ2zqYgwXf6NVOvBn9+z0Jl4EypUjztn5LAVq
uZj6kk2xAE6U1/j/fYzR0luUT8s/2LiXZupsniCh4PH63vpTjC69Kc7jJvxWL6tXFHsmzzBnZeUf
vDKuqFxeYvFuAbjiVrCGUyQFmblYkK5X6VkUEAnpJ1wVLPQCdkK/BkA0ROlFMmOukVebtRwv/EIm
lT/9RsI1FH30L8S6xIkHzQleeMisx4sNMi9KtmmOrFeUw3nQhq/QhRdKGcoBx5dyvEHXiIfn7eWn
dR08lf2Z9lcVK171V6QgMdyZNU2SUDksyi+OLi9/Oz8STtVbjQP3PvNXNDGFA77q7HQ/ZbZ+OhOl
gIeWzcxN0KAOL0Px+man1RHddlucvf0YffQPAz+RftK8vA8lgtgQiZDD2d0m4UM7asTBWrbvRPrX
yXRXrKX6tI8gGNt3hTMLYkmTfMgsgr56Zt+ZBH5kotoAgQrL6cwU7bKPz5bpAACBoCoMvZ14KZZ5
Gck4nSXLjNTeiJaQcH1ZFco6jThp67S3tynd7XQG2+ZOKWtbBB4M4Nyx48RS2ZChptJYRpTTANYK
EEudBIYzsjiP2JgjC4lY7ZZX6tm5ESV9K6GCaVGS60yNbBjL2cRgPulM9Pzyzfujg5+sw4PTw6MT
6+Dit9PDN+/PTs8+XCjLfeC7EfBaj8UYTwHEjUsZzdO7upgiKPMDoUELx/YdOZvxA3O2u1JcmqjF
BIJg/MmNpjj9cHLC2IHd3oQpYRYZdSKLGdrd6VIa3OkN+2ans8xRqIRBnNMWSOXBZLgZslpY2dDz
ZFIzpRK581/O43dVnqknzSKtv88dGEdftJmMShYR40dbyvFMhSosZIimRoXbw9K+2CJDoWM2rMOY
YLoptswsja5TVNomK0LZnVrM7UF2MSRCsikpyA/CBBIwTq/pAhqEUZAEDpAlL42b2xlLSDuDa+Pk
7LX109GPH17j6oPz410h7xDlZbn9WmysxXXoH7BApqt4+332YReBX/FMvXaPnqfR6bfbZmfwJ+9E
PwrEleaRrl40O4XN0zsfsg9K39jdzt0YOV9rkvpOPTtacUPEn3o2UZysBPMaCIV7ptDKnN9KQG7j
G3lfZ/VWP7dyHAfOjUysKeXvU/tGkl1RZ02h9ucgVrTHyOloqg9lu+KUbl5Cn95rHl8XVCzZ9tJR
pbaqmsFFlNdHl7C+WLdnagI7Q1j/IpxV/rQK+wmcxBOU6Ad5WHXLFUPHQYIioxaczESMK0NdO9zq
2h3bbrdaO93ecKvTq9YOKwdUAbEyxRLWN7dIvPCb6ogrNSdMm/BQQeQl9zVIY89k+1FLoxkNaxAu
O0nnjcQJdzc3ueK0kFEat7xgd2dnZ1gz8Sg1MqO83Rt2/n0y/E+YHgY7v89/PVlsnWx5N+5d9Dp9
E0Xh/5x8bkHigI13LSPpMnbkz/4RhBQQaqviOTZy8bU00kzs9ce20+u1WvagM96ZDJ5hYl6ELc8Q
C/sdsqT4rUqxhdH9zvOdWepKpJp8YEpV0HyOubbJv62FHXm2n9CO0il7dh3EPFeelX+k3ib9gueY
0qpykIxEp901O32yEqrIMZsFtxYuRzzE/k2bt1W17Eylc2O5aRjnBldsbmrLW96i39z6PRgXW/UO
sodxOp57FDfanJlntnt5HcgUF5V+oGjNptrTxB6o2SwOOFYQMAhQHCQSiFzEJJ3NyF9OhRcLexws
JCdDiR1dS1XUoJBBXcjVADj1REYLmxxHr90eLd/Im5rZJngoJFRURBzL5FZKn+8C5VLXJT0ZI64B
rADSRdctAnLUoDmvns0C/1qoN/UD4IGATKVXfKemBnmxKyBzN2Ks0zkQ1mTCmN9/DXvuxXM74cpd
BnsZhuvF9nUkce7WS6bqGoQAin90AZWIqKCKtLypgw/4NRyJY67uc2lYsWiXByzEQm+9hX0AKZyR
3k7BK1vECE8Qv+CNIAgR1V0p9XcQOEku43LuH+YgEPsGFPkQU6hOVWY6jXVxmwpRuFxRFqT0VsJL
KALj6jKhQGMR3Po0obmnAzsi0OIX/CKeYejG1B0Va26QjvEnoYSYItIQITyS3WYWp6vgsl5MqAP1
TwgZRkVpePn2/FN89e7g39br8w8Xn4Rl2UkSeeM0kZZlGPaMsTIG/TqFlrrapTQngMAs6R3soxXf
xwg3nlpBcBJEca7vZCJ6WwMKoXuDLR3wnXG7J95FPrCq9aLZnNt3TUJ07/Tq7bvXn8QZPTC9PBVI
fJkUOgEdnJGsJHDcIg6l4008MHVBDYFHIMkg752qmUcgadFz4B3vvxXo459D7B/j4VI/k/hmk1zu
XGZ3J2RSEnbhNF3AbJYRBT+Zfpo5zqwHjsKzpI4S3+swLbiA/RB05AA28Ie3rHM69l+G+LGAuGy0
iKkkA/aysboXRhLAIJtVlWMLVFetGHGaWbzSFY9/SrggCM0M4DJamfVWM7+QmcoMOa99kynnto+y
53+OUr45kqrHg4n5SOSYximMo76R2lLKcriCe2sBJ6IJPxX1EnX/0DUsCzaKkjLYxoVnC38xn3ES
ViuLs5w3kUk7N3u9rfYWdUUTxp0eEWsB+IpnF7xFGL3+oLXdbQg3ggmImGkcM2xx+tWHMg5VUM8W
Q3Vg9Z/4igJ3CpW/IOyCcU28uUTa0FEJninW43XxYOr1aXDLko4N7WwDooIedsCpg8Qwkg7Ew9X7
1YOxy146skVAG6VNeNWlLYPSlqo8lvHDxu0cwannyqcQ7BckwHjG9uK6QuJpQSIYrBhfvWO7TTs4
CBp2tjgKGvbaZn9YSpbYLt7avm9TNCSpXqGSfpeyp6ymgb1kRB90c/ZcIgx2cfqxZj3Ww3pLyXzh
BbVz1MAD9pAkkNRyh2jJW4Fwip1goh1kyRMX1gDoxlQVIOsG3FPyujbys4T8IpSHnaSQ8LJaydcx
l/oU8i05TdXU5ZvYMyuXX7j0JZuwS855Lu04jWzyiU4QJ9WOqXKGWaz1TPmF62E8WxdFcSXvUryA
8keJNZnZ17pWyx1NLhap6CYWr56O6agsWJzGxkZDZXbxTMrQ6BS9itIdvKGoO2YFIGgWm+UFz8L8
0Ewwce1742WyKCoqWTlXxwk+R7TJopUsEOs5oqE/pzTYEB3ZHKhDHEvI6AoBev9T3tzJKht+1gFa
yeIPstw02RpVWFLq8BJLfM30mHhBk1lwUe72ZjCp4EUyn4lWnLV4V56PjHCkFLogs0ewxEcqXHAp
xiVWNJd2J4oofgMAA5LYur8nuq12XpivQOKAdE9kURWjANuVlEo9vGUfnKkzRTQsFZhXFOcaef9C
NVRfZeEa3oCCt15X1wD8Sg+alKEhfHNpNyZqa/HlmivWWm2yX574XtQEZ6c0QnIPLJE1AqlRXuZW
/dUgueqpCjC9IoL2nP+Ze8afelkWya1xNTIWGyEofEkT8ZWTRhZ98ou+PInAWPrOFHpxowgqFaBO
zy6PD4+A+kUWxK/F4qu4ebMZ41ONL+bgoOit/z0Q+GQ7jgzJr66lm2upmbtWsTZLK3eYit1hcz87
YrFdwuLyFF4Ac8qvF9uqOZUGt5QM0aN8FW8OLt6IwzdHh2/Fu+OLdweX+HxRy+pqqrmgjTJp9VKV
WheUKdV5tqD85R/XlJWXGqha9k63b8I/Pypm/+ndVCrCb7inQ8Qb2nLbiJ99L+FKalOJPLJ1J4Q7
2hcdpWpkPkLPp1lg2ezotPGXo/cfLqzz49O9ttkx+2ar1drNwHrktSi08eCWoGkxvfTh+QdBigFX
nMbkV6DrCSJKroJ9qTRESHphSqW/MGr5PXgEkdsz1QoXIbcGw5G4YauV9QFHyg45quybBDODv21A
Tr+w7ZKKuiF/1WJDtRhVh9Fcr+fNU9p3Q/u0z9ftXodsUZvOOPSVGc2yeolN3NhwRhmcB0Ek4YLv
BfeqIFRUK84bT9nBfVVmJhRL2nR8+vMZdCnnRM5nGBYwmg6uuaQzjKSZoaFI5SeWVGnFlDW34xsj
29f5cCJevaps123lpyRBFLYjF5s9EoiTrLpdeJXiSLUOrkvOT1S7f/R8t0jeiTJkOooyYRDWYu2u
XtDICtHtdbcpbOv2dtrm8G/qA2FCFlXGlktBDTtS8diFW1yTKDvykqtS2JC/Ym+u9pZ9ejGz7Nmf
gMJu82UJKdVLWkEUrkozBmUhyExkAlmL5MIL8DwyipCxk2pvrjipax/RGLEB5gGOZl7L5MSOE16g
Tg7zrt/dIWPS7e/0uf74t2yJ6pbSs/6RekhjIACzIAgdaKb+CpJBTDSYaXCEyZxJtfDqdeygg0h1
MKLZTFIeublKzKGZBBerS+He5Okd++06V/cR9VcVKBN7uGRTOTIXLHSkRV2HK3wu4Df+8Xlo+FOz
uyTLluvF4cy+5yWjXpBSYg/JUc45Xn3QLZ1eb7tH0t7r94Zmh6ru6q0Q0sfSQuqrDKO8z3qimKK3
cuxYcna2S9CeqLrqym4pus2ODHaJE48KsepA44kD23yAvqxgJ4FnEAa5vV3Q9/fI3C4gAcNBv93W
QTcSUGiHfQ0ifNeSd16SheDPVGQX5cs1gesX67slYodM7GMbegoCMHXNpiYQqg4G11XTatEbDAfE
3EZvewC/xopBbJ3bns/8BUlOicGLq0/EY/UG6tsDFrA21v9YN/Ve2lXXXWEVLdb+j18C/ugD3RUI
eQ5PCN1bIC+LgEWcHxy+PXh9ZOVfmGbXyYkm53aLbqsrxmCW8iD6sBAKNthbAr3W3NqJN7jxX/sH
13BT8r9MuijqeRngs8jDqyJ9vi/oOpxGiD085MA/ps6U8CYDWsy+aVHlmuJFRfYjoAeuzVEqREUl
6eN78S7wb5ASQ8jaf3GKeHHw/h1XZebeZ9WaJwjenXSbp2kS/wUAwtYJ5iFSLJcOnnn+TWsRxc4P
+pmWD55TeEVfrlflTBz5HNq/3zxzzesAdFETM97d3Lz1bry8Ibf53QtucbXmigrVCaIyaBqK69Rz
ZdwSz0H16AtmYQA947IRTEFZVD68P8Hoo78saIq/up9F+QJvMXWc+cvB++OD00vr9ODdkVamKHTI
qUYqyHPT0FD9b14I7TheWmD13tlhG9pvD3Z0v+sbtJu7rFzcyaOZR1ZpPw/csq9dJFT1sTDKLWC2
4uA3/NtLvZ5VpKr1EB1xqG8esKFc+k6JPv18Eqb/e6H4jmsWXKn7xcQmucpzG9D42F4i+ip3b9Zi
1aKR5AaJM7WUjJ5YX4vXBXUdIy+Zzls1M3M1eUhoPo4QKe2Ka7vIhKttV93zFOPsk263bvfbW73h
pNWyh53BpLtTbbdme1WrNRupNmvH7LSp0drRby7v8Gp+0Ybk2BSiszzPwc0T89nXOJ5YIm9G1ICp
j5ZyH1osflMj8Bu3Z+nsE1glke1IBDTFUtbwzF+kumQ7CcWnOLK0gJniRKPyJezlAIdLd49v5Og6
XWbrLbTeImLCYLbM16m9kKW1irDAAHj2zPssW1Pu0lfGWnBke2D3e/1WqzMcb3e2lwSnekKJT3WO
LceQY68hf4lsVWT/kzSWg34STI27uji7uLi1wx+968vgTRAnx/7/Enfl3VHkSP7v3k+R433dWwbb
6MgTA/NsYxZee0y/hu3pHZb1UyqVuIZyVU1VGcz28N33FyHlUZft7unZhQeu0hkKRYTikrxIY5R3
bUerbc+Gi8XIrTX3aQAPl+MLR+fPf3z96vnFBeejr8QdUNpLEHhCA5jxweUzb6lfwgB2Mn00clph
fjbUP4yGpY2g4Y7m3hs8HHPg4om/UPNs75bEs2ri5uywIcu9S1qwI5K5J2/sbDil3V3eJzb2Q9KC
KemCWEir2FzxL+TmronSryZVe7PNb6fwfw4OdGwTk2e8j4+gaT8aYz1hB7cMS1sp9iAMSCRQVhQ7
7N/ieGav92zcD2JzPz6zr4cj8mt7BW9/PBlbFxSC6XDqOD494Cy1ufvbtaNaM/cNFOlBg93oIbvP
XwxvvndfBru73q1fkyLgVXY/JvusCJTr6R6D0bTx6bt0ASk42Q+iH+jgnEfeXGR3vK/y16v+zJHM
5/70PDo+uzh//eLVz7wszEdG5IL0BOz8/ONwOsUUA465fZ6RQAF00+vZdEIX/RgbHkEUl9jdMP4P
P7568/bV+Wk09B7x9hyPdqasa43dTjQYT6K/Tq5nY/JdNvPXs8kVFtm0YtjsZPqF0spnMyhmYX0h
ftDR+HxRDScg8ZUykPVaId8QW2s5pKyZpUKCfLnIp9pc2FGTMdOkbfpl/6zW294o3y4wcRBjOyc7
pBx0jUFq5qPhpl/bsMj1kIQAFAcOwIsbqXScpFleFN7duNZsXIX4yC/U5b+f0v9PnkRSH3bfnz2L
ssPlavru/ZizOWcshoG72EQ7bC/MQUH1aHHo45MXwU0yODmja5N/en3++u3r81cne9F3lAMXhu+7
QujjuPWBFDzvVt2Lla8QAgpQoSthhVoF5QEmZj1gLU2+36WEswOOGnA6hJlTOkR0cXElVT4ksnqX
pALW/YcpudXp503jXyd8yhT4rGe+rp65pq4ZTKa70fLtN8oETWO0Jtpomm+5VBeiApyR6AMsg+V7
c9GDXap8N3y/fqWOdnm3HXwlmJPGYUAC57beS4Tb8OsWbDXcyCijmcO1gKZ8z4us3qp6OcMPV24J
smB7Jzlf9hfxtUE4EzCHr2igcXu1qc2j8ZEh8pIsJPkcxOHykdiwIF9maApJ0J0dnZ++IY2Zsqeb
7x4MPuaIfOcLNyWVdnL94bJLUcJZNzKUeURHDqeCvDk9w9w0Cn0aXF3TVS/HEVGKqptg5WEykDVf
ZQ0DQIxDZK0J4Td/fvX25OUFJPHp8xA25Q6z696V2j3y7VVDu/DRU/JoDOm0mNH17MfNXNABpyT0
SyplIT2fzBZN8Naxqcp9Se7Sh/2/Xl9NsdB5GB0qOSdTTADGyEybC94ETyNuv3E4dyAFzhsseFzy
JgaZ0eOw83fnZ++ZZm7NUNrz9HWfhh+mfsyGY9tvPQB63OurAY7n4e5rv/kqE/tW4ORtsID1CRbC
ajv/HW2Z2ML0yRoHbWafJjDkjxGmijMa4XAF5AeXU1/sde+VyrGv7EuLkZcWI0iL8zP8bOO7ASbe
udH7TVA194EYTdSEE8+xOWxznqHogA7sp1EY4zDiMqgsM3JdPOU9WS2GBvfUb09b84EDPtOlkhsu
uuGydjbKzn8aBXBC01Z3eOoJ6zAChkYkbvyWUcNxKAkb44f82iUTQMTsk8x5wsfMaj5BCDZ9RDWo
iYNN2GMKAJ+fNeHo29HdndnkG6VbV6MWuS1MFBiSOEA/7UVxewGwUyIvbs6fnJ/tNdLo2eASOiK+
j6fBYX0rCCxjH3Y4eRfYwoecWcSyuA2I+VcotRtkrZeqi8+ToANPDQTcoFH2bhT5tEkN7sSomfdS
QFmmbDmfj9sD+rjl9+MNR/Rxe0Yf3+uQPu5O6bZDR/nHd5D98TLNb+JRxScb/vJA9YxhI/B5Cdyf
Uqm4/pgqjz30vFS/TG50TPHAw83n5/HKAbomEQIQtMqwVoy1VUSE1jx0kFbHfu5/kB9Uww7dES8D
wYd7fn2ibwh+7Am+X3Xc1kmu3MALap0D+kROBI5B/L7fSezsPfu1i1dJ2iy+S5rZvsB+tb9mFGeB
vEC5faqji7K6qdrUUau9Zvdkcpt619uJ4RWFTgiF3p65mEJfUBfqYjwJZtmAKZhnTQjuQMteuWsc
jHeOt2WUliOWdMUNCPlueLUX5av4SJJtNYQprpEBEeMOE97wfXn049H3Rzybt7sSqS4AJSSbZxgG
lk6yh9jjq+g7Anx3edktSa1p2MOrkBERjGR3A7UMphG5u8bhklpvvas0ulGtbXaQlds/LNe1xrz3
CntZhLMV8F80Z+GgRTpvRlMcloTpbh9zydLQkkyNZ5z5Mdzf3/WS7B2MpeH793xIUz5YKHNt4Q2X
fu2vfRv3hfomEkC5Uuz6H0ePWm70OlK428spGa11LCQ7ypvuN01koff6ydftziiqoO8HdsVr1FXc
yxkVu6KwcX6nM6o3bM8Zlejgi2LnynJLrJ8+upkjk2PEeTPtpQc6XCnexT6olw11R0zdTW7o1fXC
+7FIKTP8pkLVeGj2mlSdcBnm5If/YAcP9z0mvxcl1ZGn84sHa3/m6n1OHjuYX+4+5nYROf9A+vuv
VbR/ZWb28qmZXX3K981DO/syXUyi/VcH+McDwCBa4cKnK98vaEHRvvUTPgq+EhvtT6LL8mDym6b0
dP6XVz/86dXP94AA2NkCwKffBMAWiqPl8JA0dFPeov9HsgrPI1KaJ1fEkNNr7Bebgft8tGP/9tlK
BPWb4WzemrTlBHoZ3cjkdHAerIkl+sx22H1ahQeksLULiued3lCyPUgF8JL5PayI4Cy564hnm/AC
k8dv9cVtcLttctDtzOdOjd1kzB6yXvhjSBnO68Sy6k2ZXLcvJ63UDMdNRaN7PpjZ3cPbpwA1/A4z
bHLgfbjg5HF29xWnOsuK4yJ7ER9lJzLZ5vT70Hrnlq/C3Uxm88thjWYPeIOouJuB3H/tl2fPID4P
t9U+IdXm8Ja+Kgux58aN2FY+oCeakjh5ERcyfpGePH8un3e5knc5/EiFomE5qDVe8/aN+t4+5QVv
AISTtX1j6KBLkHMGIGSx70y2gwiPDFDH5c0bju/0BIR+zd7O7H17LM80Kb0dM/kUjJJ23aWpgjOM
ivgo5vJhuBA4pMe9xvQzKJ0NCWz1D5K6kS9ZofxqBgip06WGpKMPoUnNvIr19R7jrpi2s8au4JH3
/A8yQ8IU3wFXQyx5FvTd3hRoMXeLAV1rwOZo5eHiok9tUdd8owigzsR7ntm2NSVWpjHXWxIJEaRX
Ux6KGmFWSgkVS2hu2j58SDv15Ck9tPbL+o2jRh1pUolBwNgyN/Mn8bej6r/GEZ/cjykTfNGH5DbE
axUQ32pLQtFLZ6Cn4ftNgzTtaDos/nG08w9P9enOqdbm6O11+Bh+NH2aw+8xoaZDFGXajar27MHR
tf+Mc0NIPdwjXuH/KJXgxdGrM87W/uHozZsWgCChfBvKu71DHSSXKCdb+hN6LUS5Vn8v5dDWypVZ
eadyuD56T0fMGh0xOqEm85UbwP6OkE8UpWguDUh3ingRg278C26y+7i72dupjRyUm7fPRbHisJhM
QQr7JVD1mV6NCn5ibzn563Qz76qGZkhKKuzeMA6pGTCSI/SFfvGiuRtMHiKytlhEs/WFfq2SEuza
pZEJBp6cPfDub9ekBjfgTygi4W9D9a8HLljd4WtPw3l3FbhZFnelpFXQPhSqg+iIwp/suZ9Hl5PP
OKfGX6KddmbKKHLzHbpRVQ0rSjhdmbC5UOjDtl6dDteXPzqKcU4mo3+b0+XKMKLkRcJAuUlyF9f4
c3BwgH0xJZSLaEB2jzjQcbYLM0iRIaa/JeR3APzzY6J3BEDfnr55e/GT0uFGALV9SahQB9qDFjUv
rP709uLkbIO3QK80ovyuaGeJDWi0ndYUv3tIdfeQ9w7QXjQUuPIEw3L4dmsAN0/0SVycplmcvzg9
Ko7/b8K4rMJCIo1C4va09yQlndfL6qpd82hED3an4arFhvdBw5lgb4k28iM4D/nZucB0QWY0Ubal
PIomZYJdCBFfTGTxQbdTsDefzawC1wQXFZQUn0Oxu3afkEmARhwQZrUC3F5Lp2ONtn+Lvn5pRvWW
qiCKWj2e3MM+KL3Jif17h5Z7nmp2UHlAgyf6N/oRb/cirjj3mMPu4877vZ14/oVFbNluT38jVgxe
uzV65X3e6sXzz9Wtuv5+7SC/q1PsPtaQp7Sg+7vZ/HZ7SLKqsdeYD3t8TvhPPmv/HskR+CTaoP92
+iRCbAi05TV/4L3LG7Il5d2XQYG/qes2xuILPU5Dp+w9i8ugLgGloTz15c3xeMjooATa4PyYM1H0
siPWDSXGXM9Y8pm4qPqWMdY+7MXyktbfjwWJXjCI2WBjA+7aMacP3G1JgvD3OanDMuN1eCS95B1H
sEH/AZ0NPqluL+ogoO/hFclO+rWNPEhhHv8a1nJDlolyW8OGB2l3/vDUw4WPf/97FKykbRjpP+0K
aoSS+yRKOiuivXVp6LZn9dhrYqQVfSvyG69QNd9Yzx9iOWH2gJXsfe+6LM6ZViXyl5jmOBPmjV+T
iJ/0z8eUVbGgp4HY27mk1lXRQNDtekkweXdbuJf4TYMBOurCFu0O+JiDbAixGZo+vEjKSa4UIpLr
968zFhmeNL3IaFGMs/RJQ/Swrei5Sj9Id4Gw3/bZhrai17Z7LXPycZcw4KH72jnZW73I21s+ZWTV
1sL3A1l/y1onELbPCOvpv2svKbW2Gc+/4Lfb2UQDqx0IUoWxGY+iAYumP3oJBcm1e4sN982vNeA+
msUW061Xcy+jLcmsThNzp9HWH7efX5rIxl7ra8aKtHnoxx/Hk8/jfTOefw5XYaMBFXfvIrFnnx3w
9NIjMUG4CgF9u7HvWs189yB66dN+tIqmc3ddTfaD31jGebZPLt6o5JdF2I0MjUrGwhfTS52OTvUq
ikUkEv8LAKSOY18/n4yu+fc7dA9CbVTkulTYdr0vWbL8uxufu88nZ9/z3bSRtxxXYhV+UuOfwWAZ
5R3nlGzsjUE/Sen8LVHKMQDOZOLX433Yu8tebgY3ZENxoil1a41UH7q4dLALzOJ//F5SY6wGJFEC
e5BRbenFJxgrF9fTDzMgix4ZvqKnaYQrZFlaEPBJu+af1CD2gCyVFbs+b5aevxrQnjQgk0Y75mRz
Ve51Ji8NcHT6Zv/8VUg/jvhVroPoLd2r5jV/cGNyk0DGlI44K5i5pHU3Vu4nmKT0nhOIDLtmQl6b
t8X56Q8e6THTJc0IEtxrsnS5oM2uGbRhYhBw+/li6l/7Zo3d7yEL8HYZ3TZ/8tB5iPY2eR9aobzS
1ASh3UtcDsbB/4cF/HtYjM2VAM/R35/+58WbV385jfJcq22VUNWgP6tbrM3Nfvd/mrXJks1OpvTb
VXBALPE8SKTH9J75es8Wtm6pVRuu12lVPZ87Vx0Tx5DV0rfI6D28oCuvdJn65LRNqbbUaQ8t5jN+
JKAbu1UlW4WsZ/wOVvYLaEp2W0e432KVpF4rnfrQ+5y8zFGYiMoO+X/yyZOD9Ws/AZxxsITIYML7
N0DVFjOVbmX3fmvIeMVG3WhgSg5bkLeeXkGiEtWq9CsOguvZcZN2B2XxQfuAK/XB98XV9LD7TSRo
/cNk3pgbt2vrocs0tOcP9Bb5+DAKOmRoMZtMyB7F0bYfJmg1VLRGIfWEZkXtVvJwAvRk7OI/33nP
/9Kah9Rtz3c6XMkOYUibt2T9GKENlsvX6qnoMGqR49seRi12Alq++YZge+hhO1xBz/Ir/veGuF1z
ACkMiknamsOAVUJmoyl/7Qz1dg6y1f0X7zzY0IRM87ZJv0VHlKHWuyaWfm1H/34Yf4ayRA6QJlTE
jsNflhWkvRVPIpHnl4VP3g7vpOGQaNIJf4l2ssTEUhd1YZxKbFbEqc2sKkwpdJJJU1gb1yavstJI
DRmZ6yKVyubGmTKpM1nQxWZVWlkrZ10ppE51WgqXa/RVaZwXtUwrY8syz8vUJXleJPiQqzJztXAy
j7NE7bQPmzlbFEmZiLosrEqUS01aQijIUhtdFWmVpEZkOs9tlspMp5mSqqqFiI2rVKzjkqARWW2k
zQGLsAJNE22VEU7lcVpIVxdFmZRVXaaxxPCudMKVhazrWKdFmZZlD5rcllpXWW3LKjYm1WUlhElQ
JJS2olKJK8qsclnisjqpZOliI2UMSJ0oUy0YmjzWgD7VOit0JrVUpooVNJi0tjFwAsQlSZ2XdZ2U
cVJUZW6Fc4kwubBJWudZB43MZSkSqbNMKVmLxLgsTeoaI2RG16kSRWqSzJnMZMooQ1DnpZR5lcdO
ZMIQNLJIgE2XJAL/XKayrMbuJrWxhY0r7bCwlPrZ0uYiy7Ch+JsrU9QiVWVtOmhE4VymM8yY6Epn
SptSihR4rOrcxsJmCkiI6xyUgt1Ma1PGtqhyUSRGVpkUBI3LnBbKZbbSAiSYmjLX1kqDPS0shgE1
iSrVRsa1KxKhq7hUrlQYkbYhcR00VVKpLM2x44XQpUJ9llpZqgzbrvM00bFMbWKsBkJKWae2KhQM
l0SUpgZG6TG+nVJqUycWlIb1CsxeaZNUpS40iL7C5ggDCkuyHDLOArVFBvyLXFapUQ470EGTSiNU
7oBC0KsCxgtdWtBBoVVSicKkdWwTMJlTVWmT2FTGYOE5GA7IxkIImtqVeVyDRAplQBplKSzYBiuX
aZI60EFla1dbVceZtaZWQK5RCvQonXJYXA+aFOhIkxLbkMUFAAOmRUWsU8RZAZrOkkyTiyhTaZpm
SQLuskaKIivqStT0OM6OiavUgnaErPMis84YUxijbFplzlb4AYYFWwp0rsAkrgbDmryIQUsG4Ooe
NBgWfJzDJnWldAUJlSQV1tm4yG0uY3BVnmnseF4VWanimIhQYeOFNJXVBA0h1FYirjXGTkD2cZyW
wB4AghArQLgppAwoDfSIrcskGEMXqgYHl6VLejulKgERgGqZi1qCkfMiLwyoyAprMxFneR0nwC5I
Q5gK+1Zmua1VonOoUACaoNFJZZXWsPkS5yDU6gKaKCaPK2eEVKAmbcAUNYi9qCF+aqwe8GZlZoGx
quygqUG4NVgiiStZVXldKtB1VaYyz1MVg7NKWwGlkKvgaUPcX4JCM1XlRSlSkbO8QXMtCkwD0Za5
SutaQPhmKYlTCBwXlzEkI/3yw0rjEySWgEQ0JnECyOjhhigKHJyBRWvIQMypnZN0RkB0q8yktAKI
P5sAVzGRMSgQ0l/GSamk56m0wnwGeJV5iolsCZuvqkE1AMTKFBKzUC5Oc1O7LHaQDlqmdSptnAqF
5fWoOI6rApIEws/EwIzV2qkacGfY0AqDOWkAXhbrvKRRBcQrmmtMlqgaMPIDHBpbiL0DdbDIk6CJ
ooZgNqUuIQ5jHARVbiTIh44m0K+u8zSvVZGpokpE75wi0Vlgm0pIGgPZoB3hUDqT5rpSEGRCFqlV
GQkfsHdJ/GNq7RIQkHPWyxscUlkMElU1jr0yly4TOTrVAmSBc0/FaV1ACkHiaacxSpUKJ3IcYVJa
0aMbzA/SFwnAVCA+IBDnZiXJ8Qs6Bo0Yg/Yk1sFECc5LCPlc0amtIQmc4p2CKMQe4UTTcQqMZSBG
rXFK2jgGqlObFvZ/2Xv39zSOZGH4Z+d5vv9hojy2ZySEmAsXQex9heMkztqyj+Vks6+i5R1gkIgQ
YAYkebM+f/tXl+6enisgyY6cJeesNcx0V9+q69bVVcBY+0ADgUBCO4AGHsytCzwUOqfNjQ1b3BsA
M3CdBrCdit+twyBgw1Sqjg/YBIJA1YHt2QdGCJsd2RdQMhsqASpUApIoQOBwe36/4jpevwIMBkhW
Hxt13Z4LqNQA2lkF/Lf7bhXYrktz7gGLgGnzqjBjUW+gFNBW2x3UG7U+0DdguX4dfgDBqvQ9z/Y8
nAF3v+EDR3OA0sDs20DAXAfeVzyift0qTC5U9wIgEF1ghT0H6CLwPtidPox2YCMrr7qwKQLP7QFN
A1rU69fr3QFuP41PAT0EeQrWELACyEG9AjOz74NgsO97QIfh2YOhdoEc1YEgNWB667YXAL/xnH3b
CTAM4has/j5sedjmjQEOuxZ4TqUBRKVX6/rAQGCE/W4dEK0Gi1OxewN/v4a7sItzX6/otBhkvSqg
mF3vIUIAId3fh80BKN0bwHaCT0DqQTipIe13QALaB9INM1kJYMd5PvUGOHsVeOA+cFTYdiC+QIdh
O9e8um0PYHoHXcBxGGSjCrzGA17UhXmpAKsGqgwSkC5R2F3Az6DqAveBPeNWYYM6QF6AQMOurwPL
cCoYxg82UNcmobABlNXrwfbz9+2qh70BOdVxkB3s9wKgoR5wcxDA6t0qvkAq360DTQByDHuqBzIW
sLNKted3+0AbXZBfo964AHofasFMw06HTzXgs/16pQ7TDzjm10FUAj4xACI1ACkW8ACWst7twRQC
zjskbcEOAlkGeGXQc2yvXqvsA/+HMvUa9MWBea04INQBRkANmC5YfJD/SHSDmet7muzXtwGF6463
DwMFigxyF0wgyOu+D1gawC6BnQp6OEwW7BAgK/tVKNmrDGqAWYDqRP1Q2NqvASpVa0AeUCQFsQJw
ruF1QSpzoHewHfogewU2LEADsL0PLwHzYWww2qq2p+y654EUWwW0AorbgwWtgnDoV2Fuu3Y16A9g
e9s1F2RboK19ENOBDdf2a26vBtLvgHg4SHxusO/B4jVskBqAdENR4Kl+F9emUoNBQokaLHYPuJlT
G/RtoKqwlStA8QHptZWqgKDg2d3ufmDvByjaAwr1UQSFOek7DZDRQASvu1XfAdEPZFyQRWGLQTF4
HFRohwOIygAkHuCKMGQgTMCaQQaFmfVtpMQV2BXdSqUWDAIYFkwGCNq9oAoUCMg2CLTa3MAWB6mx
D/IydBhEW891q1B9gMJEHYUJQKRape4AaQUSCBTOsUHUAVEIpNX9RoV5eACdhXYbNaDJQI1hI3a9
AJQ0G+QH2M4gn9S6Nuyk/RqoJnUgKiAsuT1QYoD27WsrBXVBHRvsw6QGgDM1QByYEuBwwNrqHoxh
HwUkWHykt4M+SF6+7WCAH6DeMG01ojfQwqCGc9Xw4f/gI2gt3UofpgxEc4AAywVKWnffA4UE8NQH
4lav+7TbYNE1zgAEyAbOPgCZPABpxAFMBSJVR9IByN/3UHwHMQdIn1+3YfKB5Lp2HzQMoAqAxrRS
yNv3qzbgTR2EkQCUTCDGDafiI8oD5xuAPAmSxL4Dsj9IuX2QwGCnAcmAjkEDGt5UcfZBdqmipABD
GIAM5cJyAuENKj1gFbCL/TqQKSASgMgwvH7VRoUGtBMQrIje+I2uB4sHinLVARkdBO8+dBVWEoaG
6OrglHZBfYINHICMChvf9ns24MQA4NuarjlA5AauDewJmA8KiVABpNya24BdAcPzAG+AeoC4UgEW
DbMFaw1SigtcoLEf0J7aH3iDHmgXVRAqQCSDDRCACgNg3FoV1C4QTf19IFIDH0g4qGOwx4DygJqJ
SwD7TZubeh94GhJvoPjA2WApgKX3Kg6wD9Bd/BrItjAnQK5AMG8AG3dgqER4YYY84GrYGxQdvSCA
SYTNCYwXVHDcPYELGhcQFQAMcEAAA+Xdt0leBWJec1E0CzwQMzXOUIddDEQqsEE67FUB+R1Qd4Hu
wiw3gBP0QawHuQBoA9C2PoqaVSwbABcCxa9C+hQ8AL7DHqy4QN9AigfuhigDLHEfFLUKKoSg6KJ4
O9iv1m3QP7p9YFEAD4hoVeMMsC1cVPSDho9LBHMSoOAFUgHskP3qAFQQYH2gWAOPbwDf8htOgHIf
0CSQihokbcHmAaENuPG+CxwE2GZ/v9pHIby3j2Is0HMbpE8HBJsGSiMuLLpbqQ/6uCkroBtwbz6S
Y3zMq+wXJ+UV9ouR9Or6ybzEKArwz98Mszf6vTO3MrzLjGb+R7zNGm8lDnKcDTK6LsfAs4tpt+qS
zbxZsxk8YlmxKTqNyXaVgym0s6dw3fm5+ZDXGQF752HGOkQMdXphbnN3hV08xyBeUhVKUXyA7fiz
OkLQHtF8mdnk+A6a5Csge9t85FxpGkmXtpJhN6OTNTT2yrM3eb5mOM340VtGoTy/uOQdmclizi5p
kbfcgJIhTqbsMnfpuPyA/S3ynYuC2y93n0tdjVFXE+/Mr075XNDpIh0s0NO3hsNPyhNoJQ+8fBe8
G9/lXeKEp3vhqXMOQhp2VpK+ebB/HddayT8vSqMu4dgRnMMiOHp1Uf7N8vJ37Q/Izkjo7SQunBDC
nh031BFWa7l/X/5F3wj1MWrEcf1ETz6f6YG4xFcwuWR36jso+rXuxd8HKbdDOgbO33fYgfQZ9I7R
kJ6C2R/X8B2MfcETrmN0jDhpSbfHyJeRLzyIY7Osu/h4lnqudnbWdRYELc5qqanCWEsPRG8q7IE4
6Ldk/2x+41XUG0d4L1b1ii5BPycnMWD0+8DBPVWDTl7Fc1V7Zn9HVaxxog4K44fCTIb42BeHZelO
guyRl3JTxBL68TrDoI9xV7VL7gOGaya5AR5xztR3RmssQk8w9fyUCoGQ6zHJcQTiaMFkHKNAEh2P
NjlvykorfTE9eU1Jc22/bhnkZABN+vPj85PjS4wF4RjbeMVt6yFdY3oEpJEbzMKEaxmARbHPM4xt
hszxsiRYYrQMGOjBqzti10WTGrl1XkHV6CbcFQHCxrFbjSg8BCO6TG+uXUk74+J8J+0//6Fp+foJ
gV3DJTPmk9lI+2Q2hc+N8bCvn8JiwHNa7Id98sjErN7oroc3M9BbD6M8cwkrkbNbczncEn5y7HEo
drTpOtq1IemtdI1JQq4NV8k0CDq0Cu6CMbiSkHSB6DrcP+Ftp/Wy+MqY7m749ZNlvoaSvOY4HCY/
r+R16IBqWGvsL/U6TAHXowk0EjfF0uEYmypdIjqE4YUjunAVzHbpfjmxNd0PjFdC+t6dS6cen2MM
SBkUQzcap8NLWJvg2u/N+RoZ3/gSjnjSmYveKW8uBChCBU1EIO9IPtZCZ6rbIuwHJ26MHL5+x2kR
VFgEEe7NJHdKDrRG7t7RxUKL7oz5CsUwehs1BPiFHsF4YSsc0mXNq8kCMXYymy2mcxW2DVOY0OUW
HFEXA7UtTs/m988jbektpc/sN3a/bil9yjsYBRcuKtGNi5+ixzcrBan8Sak86umNevVm+fUiKYJB
P38Sf9+IIFkC4NmbmDL1aW9V/JRzrSIq8eZTXryQasdPunanlJE3GTofCllnP6Vuqp+90W6qi4sJ
kpY1E8GAVSBgcctAdUIqkj8l9MifpBr5E6lEsffFGuRP+VGafmJ4Qn37iVEqoTgmewZK2U9xfe2n
SJHL+CIUuZ+UJpeKwCR6gf1hReqnmCa1gur00zFuiqTyhG+Dn9Lqk1gaybP0pYnUKCt9hTq+Um/k
Sr1JrNQbuVJv4iv1piBslwz31Hnz9nli+d4sC9qFZiCxSbBJsZhvmBjIdPRoJgrQGVNEoxJRrdZp
p6ANPcZTcn5g7d/EseJNhC8ZXwS+vMnHF9EJ7A7jy5sYvuSpxaK3XDGS0SmTDIXJR2WStssTmg4M
vCVlb6QNb1j01l7n0q5EoTf5WpC6o8N3gSigRN5dqUTwCBE1wiBpnmnfxzyEkuB0mVFixBoBF/Qb
PetI0KkIX3o/PkP7BRI86B45wrv2ZSW5veLYtYrjLpXbdbiayO5VHCmzv1X6EM9P7oUb3qoitkN8
34La03GVrC3ne1eFXZ/MLvC2zKmPoYw5zIN+N4aDTFF4hFKU0kfdYBI3RVgGjyqBJK53JbxEAoIw
hOM33xboyxBnXVjwC1Yjcm7hlNa7hgOiG0Xe2tOCqGnTQrcycKE5Ne5+3dsFcQwD2cxDGhYmxzUk
2tGIn02G48dhDBToDXSvCCt1gosF9h3UJg6ydeFTKP3JGHNLyRBWxjO+kNTnpax5FEtDOIofHH5H
b6/OJohfGKlNqEPdYMB6iWb/n8uLYaQv4Q0Ybe2oTNk4usCwG1gA0+aBDgSPrzCBXoUuewJNdm0L
vp0jXtAd4Sf8ANiM8zkZk2bEag4GjoYJAN0H47fCAp8N/xQV56sdxaswHTVM6FvMgo4UA14Seknp
+kAyPe3CSSYa4Cii2zadi4sOXVcIhwAGV9acWom3ppk4vbCgjBWHQaugAykZl1byi2nGQJRgDyfh
XE9mGhQftoIVf2+aPlbsJiv2RheLUTAdwrzE6wMBtTJLKEjwzzAJDoqezcIOFAf1I94V/VNuby7n
3IsQm6P6eBQoFtNKFYHPWRBcRx+Mlf5g+sl1COYdGuN1otfRh6gb3Hn1KzWKxXjq985HE6wILcYB
xj/mTQSXOhsWgJAfs0AcPD9yOs9f/WyGKEjYGLwKVpMy3YcYrA+h+EEIdFjMB5ab9Y6h2AlsiNDO
LGPLMmjAxHIrAUSb5YpAXbqp/c2CYrK+evErjSEalXwjRmUZfLsmZ8pFIa3hjEmNClXULRxiq7vI
mdvPf3hxqLEsU/Ihi78jTdjbY9JhUHKvi6CPcf7Z1BNcz2e+MmEMx3TdVW7lIt4XhQKkS7khyNS9
IHkYiqeO3kl0kmwIyq0doW5PX00ug6PeDLlUidMjIUtkQwUGvIqDnALMDlrljvm2V5yCYIOVkxL+
gQUtGemvNn918SsX47/uyceW3p52oAufacopKuGe0R9eDvuB4kcYR9SuMdfnWz3AKkVlriPZ1dOn
TwxPh0Rcju80c8gojgaF2aFQPh4FeMrrOgie7i338S5pyGxSMk3qArQIn87ldeZhqJqIUpgZV3ir
/Zz576U/WgTRFWK6eRyMAorxCwIUjk/Ap57D9iixNRO6dTUEbjxGbqpa6QaY0J6yCsJsI5px8Cq/
11sATRU3eon7g6AwFDl++tzfCZSccY9CEEpnJL5pAQkBiNgcCW6mYx4qTlpvLUvNs1S3WS1Mn7Jw
KS3e3d4ecPBms4cm5G+/NbZevn79xtjCxyH9xg41+cXL5+8mPwbXJryx8DdVBN1gpFqPEErtgRAm
mo4knuTxk17PigGAGcZgBPOriUQXykSIygVq9WKlQIw7G4JoSevTjUQvlIjCK5LjIpCauwJHVUlO
pqm6SXdCQSMV06sHwotDoTwIhXBI39QBRaBidAB0DCHCtZaWCK6Tc8Utyqmi9H40CXzHbjIgGoJ5
MntBiOqHlnWS0zEoGoMDUP1/ZLjxLoeAvjDfeonKtd2zohKJKIqUvaTSjL/MiLQYp3jz4GJqZ+8A
MQFZoQvTMJwcGDjmXVgofRw2obONmY5tazl4v9+XPYxLedT3Eje/HExvBIuiIGWLfdBSyeB/YbIr
WUAjghHvjABfMlIbLH/SfNmbtNTY6/HA7NWm33dyZ8i3NUgroYNTgA9Z3cmU47FwSfRt1ZadAixa
DU/yp8F2BKasjirOMlxxGFmcG2OLsxa6dFdAF2c1fOnmT1TXLgKVu9bBdUlAzqomU1/nBDlV9Mu7
a/p1a+r1V6VPq3SmcAPQsMTobtod569OLrPZ59JNdDck8y4Y700Jat66S7L5F6F6d0HzGvdQZvuE
VK8IMzbS0yeSnv5MUvCny1YrsbrlvE4N8sbcbiPuJdXV6969E/g+m7qaBrS3h0EeMVd4NzD+Hcwm
xlkwC/IalL6yaDIMyeITxdyU3c9s5lYUWBqa2FBJ1p1CQ1PxZF1M+ovRRIcRO7pQjTyUo1xn1zHw
L46noGuDGjiiX7pIxi65M+H0VgLq3ej1d8t/PiUPuhUf+rS86Jb86I550h3zpRsL5R/Tr9i968Zb
rOt+yi12k4G7ayyAt/7OzEMqhpeL7R9vIybYKxi28UDKGARXePhrTKbSQ2oZsd7mUJOJ84DkIYQ8
Gc39XiCW3EioWENRS1dWx9+6zKGl8dL/U4fKy+WTHLDepwHbuCXYIjzNt4MV1bqhuermYqoSIvLJ
rb+qPOIulUdWVzV97xPYvNybaMfe7dQP21uJrlwFj0cj43c8P++huxiegsvA0SDDjs+H41C4/8HT
dIh3dLofjGdns+Fy+gO7mP04lhOKJQQKu0pH5dA2bpSsxYxuqKDPYkjhfKMz1JpNQCjREx9xjj6o
W0I2HXQ2MHNvEOb3pJigqvb9IGS3ySh7XxY0mGWMApw1lP5kZbZN/hBDSm0VDi+mo+FgiI6Hl8LV
QV2i0t3fsiFRTt1oeWCx5IgsZFP8H60ZT7BlZcPJ6Sj+x0POcUvo7ezkMea1VF2x/I/oZg5hXtNg
TFwdfK6qyyMoMAJ+0iOQ2x6F5Egr+bLiJ1zPdVdSEJOmUSTBZfiNEJBhH50s5MbEW68YBSIfhmLc
sfUuKWD5mkWMlaewZf0llSAKVnR15r4iPnxEl5hRYIgF2N3dCAZ/IcFg7VOZ/zI+frf8+b+bq8a6
dkNOmm07LhkXPi68MQ5OQR2+DJaNcUWj8lIgq9mIeXSrz/ydmIvXNBv/F0sHdyfnxQZ5a8GuyFcl
myEuR7RVHVU+uXDg3sHJvmLDGTzdzR1KISfOn8FPzYnv9IhwJd+GIpvbqsvwX+216tzZGZlzJ/vm
Dv0uilSIgr2V7rB3l9biol55pZX7tMLxTrY0fqOjnTUF+1u5HHzU1xKlTXENKIeogDQV3egUycyN
+RkQ89MzIVhhOByYdX905X8IMXzG+BRzjKN5cDBZzOSlm5GPt2dNvqspAgKl2uILylz02CmX3RPL
GASBSL55NTFo44elKKUgvqRrr5ikMGTT5NVsOJ+DfO/PxVVVzkjHlydEuCAVrihBa+PWgOlQ1yce
GW4rq7i6NZWPyfKiw3RoFYJ4vxyECZ36Vwb6J/pyvSokZwmk9ytDcpdAmvUosmbGNctd2Al0mTBN
a1LcZJq5n9JvpiXoevJ2miqbSR1LRZzOWtY34CFL2NOU2NM0mz0l1s9ZfZjQsFWi2V1h+t6vCPd9
CXAIwKZ5WHLU75eM+j2N+n006ji4XC8cpLSr9BSGj3PwXs6B3l9B+cQfEeMBIHPCMXm98/nhd9rl
TnWjMzf01Xd2u+oduM539r7z/LuK+18V+ioZdFu7Na+u3jcTaWjjmdkoDsAmUPcmUPdfMFD3pwwM
VzLGMj5cMF5cwJ7/+z/gRa2CgYyLgsb9/R8cKO6tenqmnl7hU2v1GNpqMkO+I6qi8hbE1o6ldVQT
T3FGjqsci5mCQ7kcaAT1Nx7RynHkkqChMIOn4HJ6HLe8mEqrRfUmEN2FFtktCoDruCIELjxEQXAd
NyvC7duCELfarX0yZ/M8x78x0ywKHcCNpCKPUN/NC2Q0sM7/MewqJpstUacx7pEMKBufTwo5+yQ/
hkosAIBi3PFIG8J+bclhrhEZWJu4ZwUTFwUmO53MW1HkWi2iNnxIRkF/JiJyX+QFQc8Og64gHRZA
igFQNd6sUCMa8SvesPqIn6kRrx8w/FlWxPBneSHDVw4a/iwWv/jBWMYiph7iyDHqMGJRLOowj+2t
Pra3lhUv86w4NPGy2MSoBT4c9ZsqzMLD0SInSLEhctNSGGM9phL+jsWcfdi3MLSY6MGDITCFSGJC
emVd8JbKjHZcMrQJKRlff71sQuJlciZEzPfH/EjKIoaYiKRM0aWGIYY3UEEdgArvufZefc/eA/g4
NWsEUx5nxVEWMb8+USTlEKhPTiA2/dNKkdga+72uV1seQTkGWAvFVk9GT6Y4Hlg66KuoyWYEA6Vk
15HxjYdjYwAc6GxekgeZp/B3ymefaHyxEgGSr2Tg4VhstxlgIRVscqRk19mloCbcCqcdUJjMIU7Y
vkNyu9EmiZ2MK7vfsYT/q/PZAnfxrGwVKF77z916fb+9X//eO6g/s6v/VYqX3htedDOVVyU8KyX7
Qwxm5UQrMr4ny7RI4fVfemnkkdqPayHb3jC7yZLkJlrI0fzAtEvzmdx1fpFUkFGa//z8Hneaz4Nw
QugBhy9RsqD9evT67bvOy4PD50cl4xW8pcDKH6NdApsShDcj2nHGUd5HtMOSMfb48OUJrLU/hw3d
XcyDTsc0SV6GMYMcTIMTEFLBqgvr0TwdrVjuJXZjeVmNIMTFeK4PknxedUBSbIowryKiP2eCOnt5
/OpEKDca8SGHgXFwPScG3zLEJ9Jf+sPZnL1D9G08Xcw71FxyJ4+1BEuXiBoCDceye7wz1Gu0nQLW
P7okL3SNdiG29bqCcIktSmiowGvZUI7KvfH8uHGi50RRngzGEJXQo3L3HEocn5+0srBlG+k0Pe1A
+VY6svYZ5+mQwa+12NcyBi/iJIia42F4ZgLHOtMFSy2zRbj7ND9tBc22EEHJpWb3KfPHb41X2mzC
OsovJ9QSBeaGtZOhcZNhwQkpDAXtCa02Fo4WEsNgiu+pUVGUJPMR7MwhyEBjmV7ngZx3qd0LLoRS
4tMnxqtWMgPPXdgWnIRpoY9u3KL9aM2ngwiKw1CGDMVhC4Wm3kdGgyNlNTji5dY2ibARHCkjwZG0
EghHAeqI0PGXZtzSgtIfxZX0lUK/R5HdK6nQ7kiZ8pVNgcC4ltH3I2zjqEz4z9ugRRjCO4z1P8zT
g9ipstMopjDiryMY/OFL+JtlN3h5PDopDnzf5SLx8PMPiIqPTsrsfCIAtQz5miNyUdWsNDsC72Xp
QuSPFRKtZ26BkdwBrKxoZUCIpRK9bsk4BBGvBGjIJTm9E2Y+oincUarlK80YExHOKCXRK5GO6I+8
0cGMHcVJ01EUqj82wEsxKDnfR6nJFsIZQsCvY+ZyiOxHjPG4NY54f1jplD0I8OXx5Qk1bhldQcc+
JghgLn5GVUg1xrDiuRHCWfOgw1OlKMs44bgRMdQogUIIO4AiLSYUO0yWYuqlVIwME1RpTZ+Z4tEK
auKgNbPuKbWRXFXykNZcdWFljfFvQOqaS5VGIEZhlsYo36+kLvq9mt0IvOXqooKq6Yr7NakrHiFl
DIE4huK4xIwUL6WDHb07eHcEc4c6H8xJwEfYZMOQ0bzJwxU0w4U/AuWwP/kb6YZvFhi1ezEmax0G
5cN6nAAs5OCRID92kVf4ImY0aY1QlrXCZ29+LhtvOcQfxY4e48rCdkCKPuZVnkTBpH8keXj3NBjj
pUNhKzE5YOIwNKZhsOhP2A3XKhtvEG94KORdcDG8LvE4RsH4dH4Wqjje3aEflqiVs8kV4lN/2KOA
zDwEpLAEAdpQ0Tah1OVwsqDrSSXqONadDNAxALsl0/RglOrRaNgPPr2a+y0g+lmm5nvt6Bl5lLLD
H/vd004YjIDjCk6pFWM6p4qNW5uEPbdN2HO4yplMwXGLzMvTo4eCkxVeTz5cUWsbO0eRJVD/i0oU
nFRgKe08hha0F4p8l5WPJWMOGwp/i1fw7iPvubB6vK9K0YuaehED5wdhVWRXHF2Ip/7wsqbeiSck
JKCch/yLbVqd+WTuj8Qb/6rTD6YCwGIqy8Ya65OluQdiw+KCS1IQ/ujn1XDcOeOzoZI0pckudabB
rEM2ggv/OnpLfehEZUkxFxKjzkn1ZEI9kaIv9jX/fOqQ/gKPdLQ0R5jnCGOX1gdWKtHRWu0aH+nE
HZkUEjKm1DXPmPpD2Iucb4bPqTBKsybodjEusxJTNJPKMSPWA42QKPGUd+0sRHylkzrWunqYOzXT
qtRVJbl9bJVP82KGJVUK8LxCOE7lSmRm0j4G4msQgdGsTqog7CeRAktAgV2lfbwWX68jKFnn1NeH
3zpPTRgsdHuqLElTap/sSGxMwuutF1au9O7EhPfIvIaa9ghICkweHUeIhANRKrlAT2hHuTuY2+uG
Wha+eZWXG5TO0Z40OolMSvTc4g+B/uVaflJHByuMDRe0QdGWgzFbZphgGPIDbleZD1VQEtgN42hn
a7tabNHLKG+nnrwBX+/vr5LPM3EWCKxTmgwVK+WhigMqtJAg88CCIrgwMjhHfAf62TtBNUenYbHj
Lerd19g9SxBYfHPC1biYGEBPq9VDKlDFsy56qmknWtAjunECDxZ1i24yUYIK3V9yW8t/g0Gh0Qgk
MePBA9nA3wR9B5xjum4dU8moc/HMuDO0BT1lmxBhkTrlggJdonNiqszoShLIEigFnIPy8bVavthA
VbKi4dwi1oFTSoeLyFGUwUUdOWql/yAGg0X6l1SQ6yGv0et91A/AqLfAUjQqQ4vOpIQeBR0QawhF
EUufUCVk9ZKBqWlSs/Sese49b4f3GtKxsQk3A0J5f3JCnWfmhl3Fz++J+uO6iza/jtoUTFEflZgM
HShadVtqB0m4X9Ne4yKEv9R46iVXpg3Hc/kxdW74IMZ2d56oploa+4XX9KMl2K6cphSLxfqX3MXo
Mhvs8qcpHm1lcW2oG6cFV5RwC5aQLestslMJGSBBHjgFMPwB3beGD7hU0RKdoGo8RVynnXbFP7+V
v3YMD5j0GXqZMFwpbMCI4E9LP2LtTxaojvzINOzHHjes+jyfp5JQiyI9PLWGP5yJWIDBfpv8bBH5
MfZi1IdnE3qOUsSPxi4gEOhGo8mpY05FQkPVjs/t+NyOLzIeK2lffC7qFpSBETNh85GqtXA8OxiF
Ps4CM+piP7WaOWPUSuBI/RbOIIzKlAVmvoX5YmODpGFCuT3o2zzlZSTM6BdC0N2qXFcqWyX84/Gf
Bv/p0R+bv9meyXp0EO6RN6vFrxv8ml7tfffiF/G6t0UURNo/NH0/aeZYiOUj4wYJjJb8mPAb0JfZ
WoYwsmVSfh9iq2Vn8PAhn8ZfwGyWUF0pV2DestDI0ntPMILxfIYe3Q/L7gBpfWiYuAtdq0SHyuNI
q+YmVbHdp1Ith+5SerDoI3XnR9wVJURW+BtrGKed1f6ImzWNLSuVst2mQ4onOPpzffQP+02cYU4w
nZhOodqcY94ZWR76k+xA49N2oLa0Ax5QMRT32ODRZFSDKbRhOQ3ER/FMc6nWFBWwPfQchb87xEet
6Cspaomv6XHHmwXcfvHdc9Wu3otYy6Tw7VF4vhrARk5sxfqV+hprWeQy42uqIaaPpr3SNPzLU8Jh
A7EO5pT3iyACKc6yZ+RsohRj0RuPG3+itnGYkVg6GaBKNZ8semdBv5X4iP1Hr4qe38O8LiS8QgXb
bbT4nsmTJ/K6yXAsNiUWiIgA0s1oXBq31cYkPkcsN/omZ1op2QUbexbsimFkDBtdnvz+LikYu3hv
hox/qGcyMYkvgNDSZT9izUh/qagNLcUNGwZJuwEm2kcjnjbvsN4wOV4l1phktrHGhIVpiYH30nHD
eTDNcQxKfF3J2NutBF7QXW7sTcLWTL5uVZp8szu5SxOF7vH4WiqBdJTUw46RZw8M1VTVO1iwM5tc
sbcBpy0CfJsFp4BReHpGJlORrTGRqZEaScDCxFDzMw0Y4obR9XvnbFa9CC4msw9W+vYV+yGhEhui
JNGTuQxfHz43wtEEjxLpjERaoDW1xUwmE7Q4iwwlNwLoWF3l30FNuUyNsaMSqcLTEYwPpAxhvN6l
BoXhGBNWSoBQNObY9Ivjvjo4+jvXpARPVLpJ8JH2+eNTWODd146xe+HPemdP/NnFZWPX3+F0kcbu
YDzZReNvb77rj4Y+HvsY8KL/5HS82NmxbUM35b8ow/84QVgRrp6dlyfwzxT+jZmjt5akJdzKNl1n
moIbDbvu1LyqV3Ndpwr/l28JvisrsLoCdskguUzGTTCVTY9a17Lr0W8Wbj+Bj33MyZ7OQIoTsR9X
bTTMvqHEa9PesV1bL++5kit+52K/QykP/mCBN8e/o8yKU6VZ5XCTwl4PzSkM9w1/See8wno8cUP5
iNcWba143IUcWykZl9OZ9nyttx75ApzbyiYhAaNnE5t66dOcrugCOcLLa/T2b1irKWqZ8Iwmih1D
AHjIrlECEDXHk7/D1ekNzva5jTMCvWR/qHOHf14LC5q60Pk4ZKJBpKip7nxi5jVKrSbpCF3+JLLK
5pLEPcVgoCxGkjayVzvMMMwszL908Dq31ZNjZUwyn/mnSTaDGyLuoJ4JFEfYVFxeDVqGEk35EwVa
O/x9BH0sGY8APPnWrZQJGlUSk6aXSKTwYTbQeRnfppJCR4pNRKMeCtUGfwPxfii9RYlxCA6AJ41j
bqTAXTh9kQypMQ5zCz2nkSBTIZl0fIt/yYThIqkzocvd+hRfOzmCQ/RhJZnBdvdrfn25P7EGVvcm
trO8iQXPFc6+lGhyFPiXKHb5c0zp7M+G6GR/7SAKTPqLXsJjmLdH0mOYWJ4on+M4TC91H/gcZ2Gy
rVA/n72gdImD0eTKYqYtS717fvQOF7wZnTgnk0W7QEaV6ENNHD1/SdZHp6IkmoxrddZnc1YWR7Yx
JJYDS1yPe/Yyq6uJQjg+Uxz3P3/Z+e759wc/v3xn/CfaH6n7egevnhtbjD7kY599MzCzdSej9VTj
Be1tRXtx46yddd4suFJsq4XB+wUJ33JHypuxDq4M8MMd4/vh9d+DD/AInIpWLez5Y5V2euMBLj3A
Ca//S32+ZRbkX19JgkHu3gDWA/6nv2kanrWiuByJeYfKlZyAtG7sU1p4JVU4SUjvb+Hg/eurkyVe
E1xG+k3EfiW9TpOuEpFjBVcDiHwcpEHJdExdWapHEYwunIJEkDrjT3tsflzPt7WEDprY05ifa9z3
MOHZiDuIxyo8HNVAz9SgdXfWs5g769mR8EWgTy9jn15aazjLZrq4yoNkzQmXPFd1v/abebwyBV7S
7Ko+nASb3DhVD5d5c9K6xpzjSZahGc9Ype2zKX3JIdFTVW35eHAm6Hw22bj1h6HmEvF/JDF/RDtG
/r3mh2406ejmQToW/UArDV/+NCjyiymlMthLljx6PptyL87Yx3gsfsr5i6Yo4n3oeKHRnJIQSZ6a
Z0DJAfHGU75d/+ABpS6foDX+62V+sMvmjDpLoOCfR48UQLHmZzwJlE35kd5aPkZKGvD15HwljUzZ
wZTP7XCeq4YpCYz8aylGknCnjcxpRS61JUPoTLdWlmAJwr3TYNwZLMKgDGjQTb9bUUWqB4GXY1ZN
QdS0I9veJ/XoG+MH4WvK5tIBJ0gHDYm1B/aNNUFoxS9bVuQeGlwTHp+iIXpX2APwSKs76Q+DEPSV
4QVKygZFuPoAGlJIUWAn02Bswu+y5HpltJGagEt4kAplyjRE8/H3r98+e955cfjyxeFzFth4M1JT
6tLaY6gYXsVryoTXvB8O2i87R/948e7ZjyoOGiykZT0uGT4pBKi3TPE2L6aVVxYOAQRNwZPxVzuo
olDBjixozi0RThBZ2iwoh4uuOXu899t2eftvv23vAfzH8L85kImRfxo+gRJHVlaFveN//TY+2Zbl
rViknTn2EISVvuwQTO8HvNHanfk9tLrCO1wE2AGiY2RQxSzqxjy4hupYgS8NxGfpD2gsvILW5nS9
IjE4KHgc1WxGjzseYt6JhVMyBa0SEPyrHaQR5ygU4ezhjTrCKBMgyzmCnQxfgaNDu02Dq+48wYgr
HO40+v7xsRalkQvuqoIClGga2m4aHBX2vMVx2xAbOjRHTwxo/tjGPPcnX+2M/C5odvDy2Hws8ps/
xjQmJUP89vC3Hf1u4G8n+o0J5uCNq7+xCYhnlfR4TNFXAlmNVSCoNXoFGOUvRnN8Ubegh+y9eSy6
L1ZpxBEJRqAm4NTyKKAwwsPif3zkyR/joTgsgBVfAC4v1yAMTnGhuQFyaRmfgLg9gg05AkJIHjzj
HfsEZ5juwwHdpY8MhX2G8IUAYWG3CTDFeDuNMAtIcJ8xAz8TdtC5Cka2wytpBCQ4taxmbFnh1fH5
SYQlGoYoLNHKxDCFsCWBKRJbBKZ0R+fc0eOweQ7jVCjD+41CqxH4Hbt5UqYNYYrdiGH7iJaRiA+r
h7uVAwU+tnju8dtxs0Fbgxqmc+En2Cpg4a4t5mqMl29w/EAAcF/7ILrNHv/WJWC/hdutxyWuKgNT
f6OpwdxhQ9ixEPPFeRDfPwGSLK4DMLFo4TMGHsCYfhi6eWJM8I3akuOuNoNijNjBJyKyN3WkPBNT
UYYGEfCZmRj6uKvFP5Tjjtc9bu7ioFVFMRuEx+hXIcozoUXWY/YozsNLiSKE5Wjoguk/fuz3ergC
ZJ5WD8E1PYImyX9D+iuJ/uMTbaw9jpiiiPBvXWDy3cegeIzJHEot7aDghCXjJBnffLVz9OLVm5fP
ccdWKN4OZi+CnQzjmiwQkY75qewDKR73AWEeJ0xd3/989JxPM5XJEVlskwyMHMCRzHZ4BFjzdq/8
D8bvi4spnfsyu50wp0KvZcMkCjPhuTMOSkbsd1vYD394fvj87cG7598hB9HlD8XVNRaOtTNYruF3
J5cB3mIyMEZ40AeRpovhD8Z9YaQUftRXhHtk12ZyhTdkAB18vNS0i4fyhlmhWWtwZLuScB2dLcZc
TfRjyOZwwnF57UaeMU4upiAizTBiuWbNVUerImYmKkgh3rgZjYzeh96IbezD8e5k1sfKaHWnoHfY
e9oiYgynExWr04f6i25TTPDjkDhxCVsaG9R4fzgDRONFmk/ExItyMBkTmFhgoKcBUJBQdF+/iENL
IE5dz4ZoJv7AJ6v64vsjlJY+AK9EcEM8HoD56A5PeQzQwHlg/K8NKpAGWjSWwB5CG7QC4xE1LLXD
q/eSZgzQAkjh1EcugoI60GwRfywkwsAhSfFyMZnjsJudDlJAPMs13i98yoszC9mYHElvCW9xRD/H
VBYwHcYsPNBsY/Ev7ZJ2dpey1B3kmOrgUzsKQiaj2SSsdXpDg+E1kpUD3X6X8T24zuvpaWcqABR9
xvpLO9Fe2ol2cSvtZZ1ol2J3GoB24Q1l3bal6qOknhUX66CVLtvNKdtOl532Do49cjZMhMPCqwc+
9iYRzhK+2PjFxS9YAP91Tz5mgW5ngqYLFt0s0HTVo8uguwS6K0Fr578HOaHywwO0Y8qgQDsiRKxe
s51Xs51ZUzdcb/PY+sNwKuPH4ciAxVgYz2IeCvaDLLPnR4JXQ+elvW7GB5KyAIDiWo8efd952If/
R9YIPAavFLNPKgMWXBBJAgPkF0JWhOpv0tWtOGP8bf7b/DEM9HHptzE9l3+fDEFSANbNT9ih49l2
o2nOdmxru3HCMvFM7z9a/h9/bD22kkxXs3pLi6pCQ7k5t9U2FI/t6F1br8Hzvj1lIrONEgb/JcpC
v9sxS7uUPQ5K6pEK8DLitUv8+fb1z4ffwQo8IBOUqlOUD/mATSUKaFHZdqarw2DRPw0OtODMByKz
A3ob7Nq5VdpalXa6iqSZeLwjU34g0cLollFLT5+iQeeRpMGWXhXWQZ4N5dUli1Jm5XZRu+0l7bYL
2m3ntMs4hKIkbXlt+C3pPJH6yiOMqrepQDsq0Narp75yR6m6ZDDccYHQLY2x6B/gp16prX9ra5Xa
8Upt7ijiPFove0TZdKRx0TEXt4JIWHQAMhRjl6rZppptvWZbq9kWNduyZlvejD+dgCS1rSidGWuY
pUUOZ/+f2Frpl5AsnCqmjTcjiGiaKCJ2CSVUpz+CeDaRsv2BZsTf5h+TzzTEw+e/vmtpRLIkdCBW
j3zgPo8PUNvS33bxbfuxpWcwQrJb0B9BjZt04xtn/dGjNvymyBoT4wAfY52g//mWnLqMCdKhH2QN
lVeQSR3Djo9CDG3VNtq5bWhTmG5BTFOcN2ANJLvIznZ2+AqcxVNBJJnOvyIenwqufVDKyR6kAnUK
CO08CO2VIKAoRvf/8qKHKoaAJe0lJYkdfJTeB3gwEemjJK3zXkETbTjv44yRVzMw6rFgyPAOJjNm
0V7MhyPh8CMfham626jUapVquRxUXa/Sq0hDNlqso3rCZK1+oqXartZLNWMH/3iuAW+Ia8LyjSan
fDlpNpyUYrdVBhfzklEul62vjK8McckfS55OFx3Q40DTCVtfYZqEn0E6wQGgLy9djgTaihv9YjGa
D6egjfWmC0PUIJ0JICj9vdM5OPzu7esX33U6MVeXD+Ee/G8eXAAlxazRc7SDk+eLcPSAuT6k6BBs
tHn25ue9o8kzoj74G1UjUrhggMIn3iQHeYz6cTDuzyjg1RnqwngkMAJyitWvSAO99IcjVPY4ygOJ
X1s/+rP+FWjdW8aescVV0LCxxbrmHvSytwcDHY4HMI9c5eDtK+zXFitu+txCwQ4S4pH/oYNQ2OeE
9QN5cYiOTOHbsVMhhN3aaon9RW8reEGPjShj4ZxIVcJJ73i/xhU4wOdI/W5lTztXvDx+8/b1m84v
By9/ft55dfDriWyu04mvxIcO6N3m1mxShrbK1MIWBqLhC2DhWJwQwUd1IgXPQHC3HoZbMmKNCmKb
D/1MzHi5dzac0lx/ila6E2imDCsxR4fr9Zsohs5ubPP8WaIPCjz9ijegnAzpKA9XF1eepNvvXwAH
3Ubv0AGdBG3FsBAAbM22hLyKC0yXL50q+wbL+FYDPE4cQHdDE7+rnuAP6MhAhbaNPJRA2e2dzUTx
x83HWtCgHkKDXs5nYzye5CLR1kF/FrxqmiygbSe8TaLF0+3h0aPo6jZd3X1sPLbwvpm8D32M3Qmn
Y+RUW7/N8DbTSXT58sHSVezJULUyVY0er5YGNQAdqTeahIE5UDHSZKTjETITGLNcF9Ucmz5Fe/iD
GzTMh6El9yXam3pxPFUwYZZWham2OVT7m6BmzTjoYhCSTukHroKmoO8C0viDUYi59xbAzs/wGs3L
1z90vnve/vkH7PXubj/oLk4xWJCFUW/QlIlHn18xlwFyH+cy+AT8oINh53I4zh/MtWqNkl0xdpxK
tbSvuNZN4Imb8cMJolDUeTxKn0znHeo/FhPDB8b21S4Hi464HboZWfD6wSjAgBRqTqfUDkgbMJUw
jcY7FAo5HNKPHGi3bNAqyT5CeZjqXVqaJfB+AHjfIDwC0A8uNQA7D2BhsEGKzdCUOY/ohEmwPO7P
t+OnW2z+ZHhbdLfEmIzR6Q8kOB+daMk+7suzER4yOiXczWB3Hgi3Sh4CzO8DhHQsMBGfrV375Mnj
3yqPcfKNB5e+iM7mTyWQmJTEN1DY/63cA3kn/kJITLVBrzHo1splr9brDpxBXGJKVGG5KfES8bDu
lVxjB/71IixMet4lDKQg1+WYTofjUjxpDQ4X8029e/vz4bOjd6/fPjepNl7HL4UUJSUko1mIFjSY
HenS+e5qgqbyAGVwFL0SXZK2fhVxy4yctdFBuxR5MVdrlub+jDxMXIjy2bpOxxQkWwU+HUxPsYMy
s5UI3rXs/EB2tIcmd7qUaxI0cR1PGPI9+REEu4PnR+ImYYsgsKx3QT5agKtXSInQVv84pKLT4RRw
vhvM55RA3ufhc7gSyiePhxHSJ1u4Lf749w5U9czrkjErGRPL+A31pOvypT9iPQF1Cj8IodvCmCm/
QYXjyYkIg8Ev7YIKNlegWBdQSWvGKajlqFoO1uKXbkEFV1VwE82sMBr0SY2aWW001RuNprbuaOqI
+Yj0eBZ+Mbw2rwXGAq7SZU8RUu7Vi1+9AxDR8W87udL40gSadC2WuR9NzCV6kL0n77T3ndB1zBu8
6Ku5rJSMaGLRzcEuGdEU4AunZEQziS/ckhGN2ZVz2o9W4u56aOs9xA5V9B5WxAtH71BF7yHVj/fQ
udseOske2ske2ske2ske2vEeunfbQze5yk5ylZ3kKjvJVXYESr+ThFfHZR+Ir/Hv4dQYB3O8uWKY
6J9P1oX/++INYDIHY5L6bsy1X1J82CIu/ABiCTuGDqGJxDYQbqifV9o1PmKFV6C+hByhkG/8Ap+C
ytgdl6uZSFcXc7pNjfEXgisgv+Hi9DQIsU0YVsWp7dr2rlNP0dr/a3dMH6N4GpezgFjEFAQumFfM
0oaTDS3YYt7jBdCiU/NMHy+kZX7pklFKa8pZ3pRzq6aAL4EmLchKHp35g3EwfoL273mlA9jI8xGh
kEQVaPjfc1uUcDJLtLLBOkmwzkmEcATWTYKNlWil6CIXxe5wbfRGimgSN4XtlmhQ6quj1019dfW6
GuSP4ng7Ich0rp0M8eogV746SAhYxvZMnAqngLRzgbTTQNoWJyQV/sx0lHPtXNPhFLSJ7YZQbdym
lH+y3ghej/hViObPy1HfZjS89tQFY2Pbgn5zrsCwXViqzaXGdN500ILm8KEtHKM5LBtvZtjw8EtK
ad0P7JQ6nPGWRocmLEJaAE4737BHB0jC7CHOBqzWIuAwfoaSlXCweAxXsbR3MPBZG9+JkrQHaEoO
LBKR1Ls2TpOlAxwLgA0N4FgAbMQA8jzHAfKcW1k9xGsMyR7Cu1t00fGsVBcdj4rC7GPtzsuDo3fG
eYBXUmly0aAXGE5TOtCMHWIH4wr/cfmPzduaXGAcTfIl55q5WIHRgdpWvH3GB2oTi0fa57GPlegj
NMHYM2onAbUjQO0UoHYEqJ0AdJAlvY1oto5dkiZH7cwiNHlcZDmgxnJADQHIVCG3t61HSCfQiHJc
p9NI/dPowEIy9a/4W9iFx1WQtY/p2k8aWjsPWjsbWluD9rFAgz1Lap5nQoPdr3u2Z3fLZb/m7Hu9
foEGe5alwZ6RBuvsO2j/xz8u2f+FQT9KhnvsYR/R1mM8CCP6H1aQJ+iviXiHbgu01oQXHsslJNL8
IvzwtoDLAq3Z0rTLhJAj44rs0hUOofuRvsnWd5U+OUzEDFmMpxgLRIhHMlDGvPIEZQjzoATUem7j
D0f8cPjLs9J38MPlL/hD1ITFrfDLuV2auxa+sLnK3CnNK/TCESXUC1eUoCoEycQXe1gMty7eXIbV
5q3/hNGXez6a7J0NMdiE64Cc9EswQy8vvkoBtJpA0bO8X0yazR7pNXsRnUEPe+36NiIYX+COi16/
fDbJ65fPJXjRfMR+tWO/aH6iflFxM8RbMiCmhyCZh64Szx5kymc0aVwjEslofNpLJyrJMJWUxSX5
pRCsHoyjnfVLSrAaR4LVLym5Sq/vaPW1IuNof/6SJVvpU9H+06ciLJqKcPlUhEVTES6ZCiBRr4k3
SyDDkMS9xYXKRBZTf0xk+LzjkNoIrgz79p1wn+36YUBuuP4onBjCR1apfirofB8krBbHvRc7VaS+
4ytDBArWyB9xPCwMfFQiezoFXMDaRBTim1the+6aJucqvkj64gpMkbfpgfDPL6bEB8pUgP6tlG16
tvF7iIFYQoc+uPSvQ59d8dnhz7aq56rayJlcm06mXc8rNRLGVada6zSu17GsonU0rkHcrnbn38Fs
cksQNzYPL2ADgtZBxzh3qhYJwLfQiQSEdsZwvVsu2A1WPEusimcAV0JR/LUQsRqVWlDp9stlpxL0
XbebJWIlKuqCVuITHVyxt0W9ZHsOXg00jG38H2xalpnGkdD07OWPB0c/dn7s/PDzwdvvND6a9dWI
4n6EYeCMg8kY434kcjTEHMNtEXnC4EwX2RMpkgpneHTrntIZrtJLPalxfQp65/y5vdMjRrDLXvoN
jWGnaAxRQvE/fa5X7CcmPv/z+4p6QjzKTjgZLUgxgN6H+HefLJGkDgh7P6ZxFZrxdMQJVVCZmfnI
p9F4wQELY7e6yChCvJWva+BBmNHzZ7MPu6MgDKWnEt3TgaIGXm0ZwEyJqxki/qC0iYowg+JtFMHr
d7wZdjWbzANxQ+it1FWaxlkwGvX8+b+ZWOCi7I7x2pS4o6Ledi6djttZTE9nPnw1C1JqY0bfDub4
ns8WssEj1K/82emCb98KlQlnTFqEhWrF8kMBrrh/gX3pfiH70r2H+1KLb2XaFa9RreMJcXy3il0o
7nhHAbLM7FwWICwfTjAC+Hwxxn0K4JsgQxPiwqDGp+LWPOf+fadyTvj9PoUahS2Nl9nmQ8BxctPD
wr9Punj6kCQbIGnvG5OZOLc2MZyXjFv1xBab5cUYs0bNhxQnVh6j4P17PFE2xI1iYcJD54nhTN7g
F0bRCrpBGHbNNRynDv+zbaPu7Neiu3Il8dG2RU6qWRCoL1jVrjqG7XpO3SEyRqExeJbIG4O8Z6W/
tmE27H3HMtRY0Mc0oeTLMRpiyWJXIrdksIytJhp4J9QkjgcmEMmZNMqElON5Mv2Ai0T0LhWvNwrC
6o9paIvxxaTP9gsy4winTArM9pquBdJhFSoyFz4dz5tsqE7CNtATzcCbt5PZ8JQUIZptcZKk0oiS
qqUFMkgmg49uW+TiutpZS0hRLMeLXoTiPSXOCPTvsjN6ntPCNCEUaInbFcGWJAj9dStRNLjOKcwf
hMea9BlRIVIahunUHNvz0AOsiximG+lEbD1xbZZ4oWS6sHgcnhe5JAvQeO8q5JMFeYkTI2eg7yze
TyX0ojLRV/GFWwEkGUsu6hOJwE0+xBNQMghqzWAMEQkOnwmAsBSSku0n7qIa5jNMen69e1AFhfjK
51vdfA3VdailKAB12XhOaMkpcMhXOxT520SgGcJGag5wnPD0aqywV+Wxm2TjPNkGiHZFe2kWTAN/
viZ+d7refUTx+YdpgJqN4kqJ1MYX/ocOxSa2LGNR8/zobiH+MrYH2mVIfmOpkWwPunkfg+tWzv5q
6NsrcQML2xr4lIQFIQ+68iJQotwUAw35dA1mAP+VjClFnvXxQgyeL2kfHPWBbzepDy6BgPdeI6uJ
99hEV6vwnproppt476gP8SbeuwQi2YRctUs9WtLxFE9yLm391Xt65cRKoeXq0o2Vsk+ygHuxaniG
dFmNVaNXtVgpdIC4rMdKuRFtm7JTToWjz73nXzb/mrI7jCO+8S83qsq+KJ74zL+qoip7gdTEN/5V
10nkyjswDEbLdmH4u13LuSn8mTdW+Htq72DnWkVsCQOGeNlbJ0RsCn+nvcPmP3gmzza0/kW/yWnR
jX67mRvMr1CQsIq6UUjhE7vaW0Z1eu3TzoBG44W1t6pwZlu0f6CP8eraW70tl167icLa26y2srec
n95y3fSW89NbrrvClvPTW66b3nJ+est1tS3nx7ZcN7bl/NiW6ya3nB/bct3YlvNjW66bseV0qcQG
qQRkV6HrC60IJQE9qLZI2CGvKBom8HHpGurjtuNzdKWoR8xWOED5UtaYBcTDKWlMFSOAkZLvOuWy
V4kujmP0zDX5M/TtyycNwsVYCH5KMCtF9hEW/LrBQGYMpLcy4DnJjlikJMQ0/YcuqEFbqATmSGvQ
cKBJZVJVIwkQU/7OJuM5S2OGedTAyNEU6U26odl2kz1d0HTCLc0nk3NQvB5KPYW0OjphufI5DAmw
XcIxqVDalYd82CNEO8rtGwTNWM8ieZGbiQuNWQIjY1UxDXbWpcF/Eo39RHTv5qRJRajVfRR+dfjq
YMxxnrwmyZKBYXE4GQkGnnVKhosKN0bxJFd1MnKMg6AfqqVM6Lu0oBpFw1BZZOPbRXwRAZ16Z5Mh
RUw3VHizEtM/Ee9c+9JQcdRD49qhkP/0x7FY6yErTTMChDEnhrNg9EFvl7dsQwTKxxPHBVo9kNhh
aHt41IK1A3C3RBd40IKIA6lrbblNEddQGiZKZEjQA+vosZQmAxGwKAqWQ2E6GyVjv2RgwgYF2Wsa
lKPduAhmp0FJ1KvseXuNPbyCjr2h2EXafFI8ILMqAgVRRKCYY2tDg19Vs1TpEW3C4FJE+St71Yo0
xVLvkDhj0GcPumlDP90qBnVmfqGZjTTgNbXOHIEomp0xqIT0igiWRiupM9RxoJaT0SX6hmHjNUCG
Wr2E+UWNg4NZ76zmkRVKa61umBjjtInAEekUo9QyStCF1xHex1DKPJts4lFTLcY8NAdUayUKPTWi
uyPUWCwoquDKyFZ/lMd1etj/csym1jTcfTZzubaykpk70IrYQdB3DMs5GUvzNfZjH1bTdizMlhEw
t1Bsha6l4LiY5tL00RUhYaXA1cEqQfYss3POMNZDHEDVrhpVrw7TXoH/uTD1Va0/NhlAHQ96NJiM
RHdkxo4FMx6BqLj59njLYnp5DBIp6ILqg/QECMYUvlqe+C/Gs8kIZz1itdQM7YbpCINTJjrOpkO7
WoV/GvWWgYHZpV3S9iow6R7IUrbnufpYIukKFmwcxVFR+GMKjZqj3J3BgPFukIG5F0IMCxOeIXee
sZ1X571LZ9qx6zXYUpVKvK+OB7Kb61VBPGSkkOF7udfYTbVVcf6J+7+ajE8nGLPrlbv3CqgGmV73
ALpbBQSjYsCS5jCnVrK1Wh0Levu2Niu4mVy7UkesI7GM5RZomvEd4QlxIDVPe5rlXKc7ZEhLzK7W
ZGR8A7LBZAK3scy9nGVvk+mx0pYg6ITQRtEHiEzswlANbXGj7yLTswzl+qv7xNZt6iVtWu29Vw7P
Ai4NckCnVq1VKtDbnDzVbokW96k2Rscwvco+XyxDx+IYy9C2MJFwjIbILUq+KkO/4UxixAsubCre
hcZxQRA5sl04DXpDkHSRN+GkER6Q4TCGW7CXW0aCCjheg0z3cWypViueUa9WHX0LucIO3+QOEEOS
fdolg31E1rEXJDGoDGVXsKUk+QiD+e5impJgqavUHtLOHeowqtK4b8tGG6fH9naBZplAUxseznu9
1rBAWjkALj+7CBlp4UmIGaHER3JmOlBuxYJuUVM67UIyqhMvGgobYE3nXwfINIYK6FAydXbc5B7i
dRKzVq26GJy1v5iKOH+Vx9wYk0s8mpXzgnKCJkpRaRsUPWw6yVRs2913DKdeB3rieXatYtRr+zBT
+64LKGcDxu3X6IBXeVCGeDMnVctUJy7xVff7RPPkvlEnQbjKkoVSlFDKN0PhiFsgNMFak/4yHWJ6
HJiDqbQ/a3tMpoMZiDwmfS3FCoVojidVSaVfSZQW6abQ/bMJstyHGFqT4MaKBzVKAV/jzeIJUs1b
0iYeXmVVhjLukqr13Jq2R2HM0+8bS0C6RSCXDCS/6rJWnaxcNqlSlchvbh5cYESJ4FtKYcE31HE9
nqSrPS0I6Xh9KA6Dt4sOg7c5pcqSYIzbGSfA21kH7hkn7tGRu9YMumVZrbxArNohqKYeqMPM7MCr
SpYy43FcrU3kyy878qUWxyT+NwqZFPd0wwVf4tUXSziZ6YwXKyF8/ep13x/03XI5qAQ9228s8/WL
w8hz+4uXIg/AUt3ex+QAnr3voQvg7t72//fVLvGUIcWEDRGXh740TLIIzXKbPzqdzIA3XkSZyIxn
E/QMHQFDH4OEw6CUXHEwxdBGu065QjkBjBAEyF4gS5e5NP/7DJgsKxZmzwKxAjj+K1BJ/GBkvIPV
AhnwbMglvxuGwo7YpxthM60pA5sKJ4P5FWld3E4pipwkNVF1ik8RJygoGQ2RW8Cgxk3jbD6fhs29
PVjos0W3DHx2bxRcDGfBHpfdw0D6w/nevuv1/Xql4jt+1es3nIqz7+z7DacWgATkNly72/fc3qD+
DSLO7n6jvt+v9bv7tUHf2bddb9BrVEBTAObvdvervj4nr2UvAQlx/km9IcezMVqPZ7xG2FtcA/MZ
zVu9xLP3nT8ewuS9pC5TrddXsAR/B0I2Y/Df+5gAV5qtF+MhWhWFi/dwfMqFFpSwNcMprSeTafwk
lA/AlWeU8/V05k9BnTSej6H3QYAZ40DymYiYHhbBZeBtdDQnq80EM/L20Oh1XfPQVgoCYjgBXdSE
kV8FoxFK+xxCwYrhDaHtENhaIJzLRIyHi6CP8gbrKMoXCJqTMqQvEJjDqkfePVhbKo/DkOpzS2jt
nxgXKDsFgwGoUDBfI1ARKBLyvwPj+zc/HAhHvR/e/Mx+ec/goRwNeHsP/vD/Rx6z7GIcbdWzrUSJ
bzlqe/nsaeytysUni0ciRKfzw+HPzzodimoUvaRsvfAWS2NYytML35guKPt3bzYxt/R0HFu5pQ5e
vvjhsHP07u3Pz96JUkL2iKXz4P/iJxOJMwCODNPhj1YMlN6IeU3XIFOVif3BR66JghBBCGYzwJWt
V9hbDvLem4xA/6LNcuFjGHMMDyj0usX4fMxCPkcJ2VpnQEt73A96I1QAubfYV+oqshgNE2Toszdv
Xj7vdOKL/CHcw6OUUKw+VcXAR1g2Xv8fLw5dB3+LNQMSSA5tJkg3RPuahmd7NSsGH7AdsEgC5ync
24u+XzdqehHt0xaoch3h6S06QpkB0n7giXpInv0gHPfkJ3lURPcTr/msiHh5S8AVLHlPjhDfyVl/
fuSo6yWz3tAyfsOdxscQqTuZWHDWO4ZydKecS9qZJW1ZUkVGWQmujIiyMmy83c5DiiGblGYodOQI
aC5lf9aiRybSFCeP5h51WbofXlzggv8B/3sQZe4NgYa3qIdERQGfFuLWOJ7JoAfKthm92bYe+a10
uW43Xa7LUPEfbgXPZkS71iUMY9SZ1jzz8hSvz6Ec3lngzToOk5F42y1R/jKeHBn/K+o7/P/HJRMH
7Z3NQrzLCJIlTpr66EfyYqcrJ2hv74EUQrmZ48ZJK/6ew6KLXzBeBMThz7V3XVGpwPOHC4hGH4jW
ODKxDExsmnS/Hm/sWib6A1lsvRRv0C2IQmJXrjFbD8XBxaRwDPJjfNYu38/6OBnvO6FdM6HTMOgW
LOd2pJ1Y0cyKyrGpTCQgV4L02VBTOkaTAlx7YEa1YJb4g8UX7UaTghJ0dHZGxCCNBVl9pVCrsc3y
OXpYKe6gOgbPDOGd2Ly+6qWAt62FWuDNqMFFhEjChXc6wudApJpJiPl0KBXCVl4p1+YVkC89s/Ay
un+eM7e5ZaLZVUXyF0AifOyeLnWHb/aGisTgz9EEqE5/MX3fGdNvDCeERAfnifSixBky2rQUXUtN
CYDjqhQSU+Ygj+qUjEfyAbORY0laEZn0LnOOm8YbIRiqQ/8pyoP9rzGkJDWHC/dA8O6bQRyAepSC
KIVVmPVMrNY9PBqwHosOWiIEaU7QjhkSD4EzVMzoAcuUj3b06ESPbvToRY/V6LEWPdajx0b0uK81
oTentWdrDdpai7bWJJDVpUSjkYHXvUp+AcLYnp1fgJyVek5+AfJY6rn5BShjRM/LL1ClAtX8AhSe
t1fLL0DxJnr1/AINKtDIL7BPBfYLJoqn0i6aSzGZBbNp83TaBfNp84TaBTNq85TaBXNq86TaVbEP
ViMjaoeYsC1gO8A2APQHtAd0BzQH9Aa0BnRGNEb0RbRFdEU07QmufxuqE9uht6Y4y6AVUptcDiol
fmphNhrqUdZLJOeS0G3+QX+0nTpnaZzmx6Ry34qkw/QaG0Q3aFHqI/9RkW+5BslWiRpiqHgVW9B/
KwNGvE4mX2qYl8E1hpNoJCNPNLgIh56QfKpBbIr6ZSVaVIP9aGXJcLFZ60xGfVPTH4S20FC0Lm5g
FjKqXSOR+IFE/fBsOMCBYU3h9q2Qkb/x1Mlydk1uDGqPyrKcHMnIpl0zdrmGpcRlRrO4qJzKSQ9i
zjG3tGMMTyLkohYYOHSgAGRF1cnduxdTO5XWx4SGWzrWpXe4mnsTIZR4qov37fJtG1vQ2+/bZeDE
xsXjO8ypew3/j+OA52uDavA7wiWAK39jZl3a4nHhzUfNGjB5O/6WiuLsZNQRU5pRT8xVRjPaUmS1
F30uIEar60nx9A/a9pKP3aQg7v/L6KIulieywuxPZnlxaTTykPOtC0qiFdeXYx1O5KZiZOfTvans
6gpyNYeFgydNrZhaUh3NmMapPoPUHqEg+plo3REdiaYPUE9NIJkaLsN5ouVty5jmzwcCsKQ1I9Yh
JM/+SOtWjHaeLQaDURCJsYVLmyEmZhkD0rSIOI4uV3QtJExIWBsVKicKZksfGg1jRFabfXm12Beg
ozndGJxo4G9OKFNlnYyy3WVEVVsUQVYR0u3FocRi356yLgd4M6EIcFieG2gIO/L//eFlMD6dn/0o
DwFN/WR4RN90ww29AAEnvTT86ZI9xp5k2YI0gAJOxgr3RphyQiJEpkVTb6lkxH9hrhxLN7AIePGp
uJj0F6MJzJLIiIPnNeJ0izxO+IDnbHh6Bq/5dgU65OFNzlN/1vXRuzcMgozMOtrkZqTd4THQNMtS
BzyZtDn24lPxLDWNpv1zCf737beetUN/XfHXFn/JEIpR9eWVk+GMBjlEDJpORh/KhlnzSl7JLdkl
phPZbaZNYwAf02t5aEoUz672bGvP0jIigf6PU7ScByXjGS5cxU7UcrN2b1wLAmXdAZW+Ckq4V8XU
G+jvjA7P+/ClBm9MFPgsB70i+dHej966DfXoqbd2o6Ie69FbN3pbdS2SHx4k5LX/cTDaZ2IQXma6
Jyx6kIX+HDsrs4pbAmgx3KbCrT1Y738cvD18cfhD0/jxxQ8/Is62X7w7Mo5+fP3zy++M9nPj4Ojo
51fPvzPevTaevT58d/Di0Pjh4G374Ifn0b6ILozm5ItKoOwDjShnZ5nS0P0g1vFs2ybAsVrx/jSu
yZqePBnhtHzio8/0Sfx6i045fw8+SBar5Wq+BBAXvfedBahPCI2eoLYGzPrjI4hB/1JQtO4w5SCn
ifjBMXk8UAQXXRToCEcfQHjh/zuLZkYcSfLVaRVJKArUS85S7AORPK/ByBlLA2dk3aRmti7+u5vw
JUkpRkuJKTJgirOjRP5V+N5BX8nsLKwwQMzDCn+yMrHCa5u/cjZWKsZ/MSOrEUkZ4bzfbPbQ8RpI
0tZbmlPyUiaf+6ax1UqVevn83eTH4NqMrQBlFcRkRAXlTb0CqQ9WujT9CMZ9Eh0jlg1Y1R9eYjRy
imKBF/a6H9AFlZNAf6ArWRM5e1xD3ux7+vSJ4bUiQOR1zyMVoX/YER7TWPjIvtGxwXUQOgI2+iIy
kAoYCICpB9AgBW0XHjrDUDSgPHvKxlXAGaaxGvtpKt9S8p8I2NMCnTpxcAK6zGRb4ug+eGUNk2GM
0aFatNEN2NUD+gALj5uNvaj9Xm8B28mfk4cHXZAYYv5s2oEyAwwn7Ba+sBTRQcdQAJGTaje+fomc
u2KCSTRP5JCNhcGI5PO9vTj6vXz9+o2xhY9D+o09afILiUTwxkqhCQFL3pyTfvkFeV4Z/fJqdiix
ppa8NZa71VANw2JginL0hRRYNZoIdx7pKkO3PflSCC0kLB4FYhG3s8Ir9KHoE7QoBkhuVtZ0Ula9
JgUEKaiaSMnKPDqW4BfTp8ZXOupUVvngOrcGdYbrCIqop0qNfZD9ljBbiqPIWeZByEkmAkXTx5c1
JwOimdLbiV2uOJmqSJZK5FTPqMoJVUWxUBZDa1kMBaJTeMPAjmhL9IRzznaG/euW6GZiGcRoZAk5
nBD2Id5D07pCCVg17ZKvsTV1fTNp+M5SCgm5VeysvHpOTj2YhuxKfl/pG3GRi3pRYqDZVVfQVhB6
yeB/I+3kwYOIFMUbFSBLhtzFXJx52oMEV6MeJugIvUtTksy6TkZdZ4W6OJwk+YJXK9QUw0tUFm9X
aXk1ugn1FIPNQhJfrlnK9QPA8ZLb+SjmO7n44tt67VzcdgqQW7abZecSwhh3orAJJ3cfLAr2Qf7A
8ACU4RZuBWfZXnB4Mzhr7QYnuR3S4+2usKKq60lVmwDkj71rJwEo9rBGnb293BVFkZv7IAtzNkfN
QEc007sFzbwBxVx8mRQzp9FC1KQui56v0+wKmHmfaU3ESJfi5o3pTXhH9CZvISRVuUsCcUvysIR0
L9vmjc8tGt3JRi9any97l3xqjhx+0Rw5j9wup7dqAGtR3C9lr6/K1CvXvc/L1m+vCEmBBlOl4o19
0PrRvYWuGOmQ5RkvGrhCslgoz01L6ocRvPUJiDRssAGN9Ptik4iR858fXphb5dPRpOuPYD4WYdCB
tRrhpecOdX44Gasjt+S8ieOkJznOr6pzD+U8LEN0BnjPaCaek6qhPDJsVugl0t5c8FhT8rihqnNL
ynqnpHU92nrHxHVt6npb8npb+rq6MMU0NXJlULipjH+6BW4d1MsZhrcC3uVNNwOIrfTHYi5hxy1m
aI03BsEV5dqLUl5n7fbtWU/a6yTTis7uopVeheVozGMdyZJr0CUsnZlQHl7+9urFr07n+auf85hN
Rl3vFnUbq9YtWr+4zllUch01cT0ur6h4/l70dTKetxc0g3cxT/CXijO2l0TUq+DxaMQJJjCml8zc
yadCF5PxOSbNw/iG6BIYToczjIH1wXh2NhtmIzTglTh2FqeMCZymK2ghQ8EVjriYkBhEFBntCOTp
U6NmU0XsiLDFYxi6YH4VBGPDJot8gyNux1tM768ocGEQcpwI5W+lasH46fSEMMkXf7sCA8Vvp9tS
lysePOhP5JO8EZY+aco3kG6VVKyboHeeKKSb602kNfwfFuGpsqy0lXVvT+sGhm4KRJ6vBUbdV1dl
1Q3nEh4aBtdTPOsgFMD8AJOmDoT8gbWuZPdFBY7G/yysJNbz6yeGa5A/dez4QRZtCFBW1GaqQbl0
VvYsqIrREjzglcw5Wezt7Ej3xgfryOliRHwyR6c3TYPRPh9crgSv45qTX/+m1jkBbGULHZf/qJ7U
heJbTOy6UypISNNQTCo2JYsYpRj2kTDKzbyzgxjhaHWIw8QmuaQqWomtwmc54jm+eQVNSB6P8Nus
/ZcFg9u3VzvayQRBPYcWEyDwLrIY00khMXjAzjoZfvdyitJf4tBTcxbvIINxbjNNy8fIF7pvNk6B
AsXD5AaWDFUI8Z90Nfky+qdcUW7hjlf1DtfB/STrsL2XAKmEzSx6vAqB4Hrueoif6kYenZa9ipPp
VQXbBFH/iG4ho8AQVHd3NxqmjDxBcUZY3OIQouZgMSK//Tw7zd4eOeEoww/HMH1igODGj98+wavz
9AxUuggUA1okIcnau7sto7D+HwXf5H8oXEjR5ClIgIUA1wGc/G8lRrku0L096ZuuBKSHW8abty8W
Nc/Ywts6SsqSCsa6TSSlr0jmepkQutaFfJNZlP/dSkZjFRlnTyYYA1Wn37+z7qwh491NgzcVCm/a
+spS5LqAP96gjpBMPyf2rY934UCJsXePdysKwjdtZKnkfAvYBez2lvj5ryeS5P6LgX4qfJTMcxX4
RfA+ah56f4bx6Q4tT0uMT3R4jlvQkJ6NeYQtbUXK3Yq5JqUUQ7sz+1JeXxLGprxijJ7KepQsJkxJ
WXQr/TaLU2caSqyUpSSPOGZ/WVmUya9+d/aVlTq43MySL11lnZ6WKPJcF2OGn/oYOXCFwa56yroC
nNVOU4W+sc5C3OyMNB/6qken2RA+5n5RlqjPjrh3Yb+6cwlyxdGuYylcR+gsZi8roeHK7nvrYEq2
bkv8Zn3d9qaKaJGMuZbiuaqwemdK5t1qfevI2rfW7Iy1NI+1WMXqavmqjAMvddwN61hvfldhJDoT
WVnyXsNL52YYkc+m8ljUbbXaJMO6S0V2DeX1dpvIW1dNvXFrK/Eu7+ab9O7NG7fia3djM3E+DXqt
optmwYp00eQXpSKmR7Kt/HLyhlLozFMwp0qTTPbxwQORO6Vp3Mw/M9evushlpsiJ+4u4qnYjP0Xn
Vn6KxY7XvnvHvt1FByK+W+AZXUArdc+qDPgE21sCegW/PN+9ldtzVH11t+e9vbSx5qPa/yqGjQxz
1evJqAsg6NDV7pCisNBFeMwjiAaY/gQjlvucbyAj3QDZUqL4LiI9BQdcCPoSnhEG7xfBuIfpUtnu
QnESoF3uDLfBIWA4zgNdLNeDZWTkcxHBqIyinDcYr6C2NI5DZiCHZbEbtEAPq4VxULw/0VEMQmVc
4OGa02iRE5e8gUyT2ffnPiX6PFuMzykDCExij5JrYMh7acKK0q3MwpqnhfnGEGk0Q61Y81F5zlsQ
ZfeN6uH0aUZc+UFywRvE3sC+lUSLpWgt1KRroTHUVEYzKEewt5frwo77LyvcEqZHKwGKWQpIIYhs
64nQnyIYYi/lRXKRRAQ22c7etsgUdgdZXQjSqkldqDD9s0pKFyr4KTO6UAN/ZkKXaD4+WToXgr4k
mwsn9LzzZC4IlkDfMJVLNDufI5ELNXTjPC5yrJj0ixM456dwofxj4ygB2S8OpoiL5WiDV4Zd8RrV
eo0z5snczE6lxEMiLHHKrmH6FJhDT+1UPrNEAj3OW6V1J8oXo79U6WJE7ulVk8VA4eW5YnIKxVPF
YKG7yRSjQVovUUyUMO+2aWLWGMyy3qaTxOjLqjLZqQQxsVXV8sPIWjI9jF6XUqfAzyW5YXTQKu+L
mrS8xDCxL3peGOpBTlaYeCU9KQx+yc8JQzBjGWF4lmADHXRHLCVyrBKMFARLDAIgDhX9k2dDpi2v
D1/+E6gYZqgU+dJ8rEpp0iyiHhixSQRBIiZ5NQN2BaSNKMh0MZtiQlokI4EfLoCSnE2ugJj2zkjc
FC7wRGsn0EbJGJaDsnCKD+fsTD2ZYseIIA/JOjzqU/pZwLcxk8UD8qjHDLmc4Bv2NODhSApqF5ix
EKszOTlov+xsG7TxkMSJjZyX2hNLH/3jxbtnP3a+f/Hr8+8yMk1GRUxK7z7EsDymOUQv7TqdCDqW
xZZLTp6KqW1Hk6tQuKOPFxfdYNbEnIpIZYHEgtzSB6GWEE4k/8xKXpnZMDxZMuSMlq0vc2AvDg+f
vy0cF5Vg6NL13DQjJ3TbMuTA/BHwoDGg1fi0GRvAcAwLIrOzLxlNZnNiREkruan88pcN8/D1dy9+
yRngq9ffYQy8LjbkY+g7CgSctjlvY7pzYF99Eq9EwLIlo0nAfkiwY5woPzkTIPZquZmo4KqpmVaB
qjIzrQjZpfSQX+18srRMX+388dVOMlQwdg7loVVSMqWKZWdkQpDwv7vKx4RzkohHi68+Fs7VqpmY
aE4y8zDFXq+YhonqFGRhou/c4J3mYCKIHzX2q+/ZVz+//PHtUTSHIrw3TLDMy8Tpk5Nci20k2ta8
QXKnaJNS726U4SkHbZckT8otILM7ZSBVuo/FmZ0+Rc8q+R1bM6MT9y47n5MGcrVkTmlgUSonCeyG
eZzkFkzN49IkTgVF1FwuS+H01c7dZHCC2UELyPr5m6DOapHDoSCuwW2SN0F1WKoHYjvfBJoeNVxA
Y+00lbSJsCInZRNW+IslbCqmBTnZmvK+y2RNed9lrqa87zJVU953makp77tM1JT3XeZpyvsu0zTl
fZdZmvK+yyRNufOjcjTlllApmnJLqAxNuSVUgqbcEio/U24JlZ6JxJhVSMStczPdhqKsk5ipmJqs
k5QpRkmyud8q2Zi+2sFkTLFtOCf5OysVE6ZnjzIxYQ/o37w8TFHx7DRMcQCxCp8iB5NqTg7xo5UW
sFZLv8SUKzf5En4ryL0kJjcn9RKtJydegofleZcEHq2XdUlgT0bOpSxwFVE+ZzfmJhHR0GrVZEtF
G3HZPlwn09KSjfgJsyzhpl0tyRLOBeZYStVYmmIp3cYaGZYyKUumopIW/ldIrRQTiz9LYiWl+q6e
VIk6uVzOzcuopMt28YRKsifrZVPiOUMjwc1SKbEVIiuTkujP+mmU8oS3ohxKkrYUZ1DCElSsMH8S
FkA0lVt4aZXVcydJ0DejeKtmTSokjnlJk24lp6yXMWkJhVwvW9IK0oqWJinCx5tnSUqtxI2SJKWg
3EmOpGgKZIqkaA4+XX6kaFZXT4/EO+CzJ0dKTfud5UbSdt3qqZH0Svc5MxISrpzESPoQCvMipaZ+
eVqkCJ3vIiuS2AprpUTSaelqGZGiPhckRNK6cotsSMQpb5kLSfSEKERhHiQ6Y/3p9c9vDw9ewjzM
Z4ugGfe9QY8WmTYk9C8D3o+g6YhMMpOB0Z3MzygjznQSDtnjBU89P4hDw3DCzizDa+iaaeGNCHQJ
4kwxlIGEqlBmmyt/1g/LWo8GPip7MPLZ0AcpYQuYSjgHLXXLauIxF/Woxa5P/mgk/GbQ1Q7EJO7q
fLLoYc6ZqHOU/MY3JCiDMnIIByocxhDwOfD7SGIwah8mqWE2IKBO4Q1OocUnsTCDCdeOcDJaEDGW
vG1/B7qrz0mAzvYqYw85spS03D509Nqd9D8gLDxLhlmYIJ0OaXxYRLhfq9weMIoZnl4G1z4dzPqh
8KMcBDPym+xPgrAZrZVIJzTDIjDWrt8754kBWWEy+yDceN7K6k3jLBiNev7833y6juPfHaO3k/rZ
uXQ6bmcxPZ35iDK6u2UIn5wO3rCiHcUjx+IS56gxAyXT9yVjCorQe7xjLBIjcVfjCVMA24GYgaAD
ZMhtwWZBTzzzbGjswjtkiDTNqLsI0MA60UyEtNucQm1o4F/Sif1f6p4zHtX0Ru9VyffwbYolsQqC
+Be0hIXEzXJ+hTXwAzVlcs1riyzoV4ApowFi1zW7rTIvVi9JkWU+z9iUaeJnh4ZLx+0gpphajqSS
kZM4KPVhmDy43FbpaIgTJD+y52TWW5gmFucTLUyH8TxFbpo7TPPd72VinOkwg6u8X17PhOb/Rem8
0q1er1rdyar+fuXqblb1WS+cZ0uQ0b1sxFo6+86o7/f700yGmn6D++c6mYlNlc30qS8V3WywskXa
JTcTpnQzYaqJr4nlcFYfDrRmlWgKs2fm/YqgiKwAJKEVJYf0fsmQ3tOQ3qcl8gLn32VdgqHh+N7L
8SkBYm+bhPYQHdjIRVIwLNaXuovhCE+OgaRLRgT8UREIKmQ19dR9tKlQp9WoGawv+z2pYg0o9jsl
i2LqaNLhNCYU6xOf7AmNApjI76hSkyMWYH3F2DNAsrPlbxt+O+xxNV6b9s6NJ4rMJkixRouR+s81
KjxnGsw+zSSpDJPcj+aR2I5jILKzD6hn/Pr6bSiYPM4msY0MQkxmlsQkR+aRaU8QRGXNmApzxhTt
GR7+ZXvGg2lPW4+V9kDvmAnbCSCveKZsi/SDHFoQaCMbHnypcEVXFd3PLSracE4EKq7AizrzL5kb
rULZcV+YTN7xX/QHsdihLItVTK9XYHFeHpv7ZKwCRnrfucI87+La+uQfV6FkzP8kSj9nqi72EBDz
5I6J7l0gdY2EcaJYJLdS+GXSNvrCyIa+4rPgdIgXAkAWvpzOgMxekmAjveeJ/Il0mqLufCL0hD2p
JgBh/gcQ5rT6QIoBqgIh2YPmkgFh10qgw+Gb4QzpJRLXysrCamf2OQgEzEey/CWqEfyqO5mMaDQb
SiHrnwfBNHVwGkI1dAuUZ6L4TEjwN+DyTeN/Kz+/fGmtTXYuAcHYGw4bzdoxtHqwXhvKsiZleemT
+QLVbafsNkEEW/B1IbwxOZtchXSbmiQbHb8N0x8bk8Wcsv3OgsthcPUYtv3i9DQI0W6B95Oc2q5t
7zp1S+rmAO6YxZY/jDf4VKI/QjShN/AsXrnpV7b27JwYH8UNIUHyoH0K3bHHwQfILgENVk7gDT5A
bSRYRJZQlGNKhV8cWcQ9MUzKcBwX0zSyCGIxTgcUxpWYode9Evro4iBedRoMYEOFZcOp1sRNViyD
3mnKMEQXKCvLxURcAV1KTJG0NyvJjWSwZMlxW0iONLctQ70jt2nxnua6FatCjtKZCB1fSSEkxiq6
q0qqSaSwStFyyyOdFYVKmLhCrpFmDlDjjtjCUpKP6IPJpteh6VzHvQtCnrqE9urg6O908Ei7Axl0
fzij2xklvopomDPYT6jM+efB2JIXHK5QDiC2L+yaZ8M57Y9wNJmXjVd8DYYu/yHgowY0gvatsLEb
OE61YhuVilfZhX9c2Fg7drnxkK/Y8U2W8JzvbXaDEawNyi8sYtBViLKx+11sAMSQQlWV99aDm8q1
EUORR6CdDunNw3GHkxoQXyO/UiBnAjwAa+FNs/Ci04GtjBePQMvb2gLWt7VztUWsBg+mPkb+2l8M
U5VO4hvmujJzxcuc8kgkYeCPkyvDnxPiYsQhYA2anV/YdDHGAt5F+5YojjjcKDH9efP2uTzmEG+4
XXrztIhc0lR04rfjNXV8W0+GnqSCGNRgaUyDrJAG5DUh/lsW3mC1mAZxzxDuJsn6JfwTDvj+TII2
R8YtEkji8TdwcJWTEv4hS0n6q81fXfzKxfive/IRb8OwE0c8nPtbTviO2holfQea0EoWkkHeY1Mv
E7oUFDcTeeuFwhArHEWLjxwj9vbk9a5zut0IJLf7AWM7kMGQhRdQAcWsUQWxzqCcPDG8loRCmicP
UJy5XKAGeuZfBojcowAvZ7sOgibRsi9Oj9SBFYCl5qE1+HQeHW0xfBWPoIyhKebyGiafIFJn1RXw
gC+Lo6yFAxPAqc87eNhD51o+6tCjkTHGvcZNdAO+qg49gLXG804+YITdvoB94s/phvoAr4gDmwMV
luKV9LmnwJjwlI9158Fwhsr0A00AyWHq8VUztX5a7EbGgl0ktkQ+Tq4T93FK5gZ6+fr1G84cMOSc
BqtkU6cmH+Ro2MUJFwsqdgaL/mkQV5ExSpgN3GvXNkSrsASnwZwsGgKTRhMRgkBe8aegX2yfpdXr
iuPfoE9ySniFt7P7CEzQEHSyknHu6Jzb0JIfgXpdRe1azDoPQREf4cSVU9N1UjXjRkWom1jdqEsZ
xSkicnYF6kpLurEJ2i9E+geCCnJnGVRL/yDHocIwC18z/j+adB6VnHMiTTSbsEEBpYEdkVolQjZQ
0AgQ7/HVEyN2fhU7XWUlABUxLoU+xDFsoALAI4F7NcmeTgtM6iflt8PjbeaDdJRN3RIH3mITqmPu
3xcXU2w+UMESqrbDgRCiaQZR6tcS/vtP+rdN/x6paYVuoByHpQrjRxGEJcG8CH5RlDBquigylKEc
DaM+iYYFbA1Cys/9oxZUAsbV+ZWGh1H5EFIzf3RWouI/tYr/LKgYXKeqtrWq7ZyqOBfJekdavaO8
eiHVowusGPVyb0/b7cIe2Rn2GdfVR7kTRI9FAd4FHBrAMLOumgvj4tCK/EQ5+ngzcgLNjhLHc9jK
KeHIEkdZJVYM/pZR80ax3wjOaqHfeMZYwElmrKHOZWTNsVNsJrPqKgl3MqriQJKcDV4trygGlqgr
3q7Q7koMlXLyiEm7aVbfvMorJfXNbdtWKPgrt7BCWLxcYI4C1s7D59Vy8Oaj9NoZeFfBaieO1jfO
f8ubYu/G+W8ZUaQssHqVvb2VgvNRWY7MpxzZiYx5q5GxX5eSsfaXRsbysi0vTbYc5bNdtdGlSHY/
yMA/l5ABPVHyCoTg6A4IQVGa+DvdurfbuCukrc7dgY27EiRuvQOLJvvLwOA7ZWRHXygju8M08qvQ
ti9hG67ECivXvbtihreT6QVjz4r8r4FdKZy/ALbuzl45O4yoeusg/hnTtSSLTDz0lOxoScXrX4K8
sVD894CqoRFCzfYj8jp/IFFxFaa9FtdeRX6/Hd27S8K3FuW7W9K3Ju27JfG7JfVbWQohkqfuseYj
WdeNkIwDUCWdvpopJ1m+3yLUGDKES98vUZmKYDzD0DDpUAzDCseimErT3co4vcrY3YI59pKoXxTz
vevp6PaxgJvYuokIzzDQTRjj37GFkyzbGaRDz/nGXE1LTCcQLZMtHbVS32Kbmr5S+D2d4eARNldU
GRQz+VFGRe+mFRsrVSxahZgat0rO4mISX8zWV8x8mN+E9+fuo7WSLmo18PCaul8kM9leHMuvgsej
Efuf4oU6vp7GsU8x0un4HHuMF7nQoyOcDmecZfHZ2WyYuRvieRtTGyKZqVGy07tJzRhrLrUx1UGX
TJGqAgU8iGdmFITaF3+7AtPFb6fbEtG5HjzoT8SDiECYPtfLtzpuiUCiRu8s6J0nCuXk4NJTcKVM
l3t7UScMkEQDPjjtLyjKrYx6rGJhl/Bolp1jeNWhUH/S1GCk8kpmdkSEreH/LKwkVvHrJ4ZLeY70
g8SoaEMmplRNptrLSGOpz4Cspyb/wfI0aKronSSjzIG2aha/nOo3NKYtSQmfNKiJnPDyQYaHvvGE
3jJJYmIuVkltrKoUJyrWdwYdhIjH+EYVez95vCCSE6X3WhYIbtte6VwkEwJ1GtpLQMCAtmI4JwXb
/gFfPc+I7iTnJv0lDjsxWfHOMRDnFhO0fHgcDvgmQxTLXjxCBl84SqFXfMo15DDGn24dGf5druXd
Tb9799NPd/IjeHmZxVcjA1zJXQvJEx3II8CyPzH6u6I0HCfWGTlOuQdLMpzmW3729jjVaTLTqS0y
nWKQP5n1FMhvAaSVUqbmV/8j/1N+AtXldVYAu35K1fVh7u3JIElKznm4Zbx5+2JR84wtDP+mZCVW
UNZtAOcmI2a98IqIBKd14d5g/u4sryte/N3bE19RO+n376o3qwtqd9PeDSW7mza+qii4LtyP61dh
8fIzot36CKflQL1zhFtNnL1pG8vk35tDzmemt8PKfz2R9PVfDPLTYKFKg7q8aAG0j9Lx7BPbo/6y
1qgiexSep+NON4SDYB7pTFmWcjd8jpkpxSrvyuaU15G4ASqvFG8DYVJKFmL7UgZVTL/MSt6eaUGx
kiaUHMKb/WFVySi/9p0ZXm6f2b0Iyoqp3JePdMWD3xXArHbGK9Mpr74GS45us7KrFwFf8Qw3G8DH
vA/SPvWZsfUOrFp3LYquONQ17IZ3nx/9JviRdL5bA0EyFWJkKGsrxDdUXwsE1XXU1RXl3btSTe9S
W1xDVL+1Rmiso7Ssww5W1+NXZA544eFO2MN6c7sKs9AYxcqS++r+QTfDhXxOtJID0W314gSHukNV
eHX191b7yFtX0b1pYytxK+/G2/TOLSO34WR3Y21xPgVaraDfZkAS+uxydPKzQ0GzNirG89l10pSE
VuR1lL+KaS01WUIqrImpe4CJgP3FaN40VnI/bS91P/3nF3ml7Ebul85t3C+L/MB998ZO5UUnML6b
76ctCa7uzZUBi+B4xWBWcDv03dv4XKvaK/tc7+0lLTac74K8NH5xXEvQu0SoYuqvdg+zFN06Lhli
/tXVW5H2QSZ76fU4Fsc3Cw54Q6sZ//nP+M92/OdRLFdJJ4qagReRJ4v5LIr3LjKKx6NpfKGxNFQW
0twgId9iVJOnZnxUFHJD9V31UuuDajpqUSUP07OiHr07eHdEMVQoaXo4H/ZCilvbp4ynzci0Fg+X
IoOwUyCIa4c80EoqZJcKw4VUX00241u/e9oBoMfOybHr4HV7lbEy+j5uxbIvR91FeyD09fU4iHfD
dXaFRxaxG+n2BnImDAgkXhFhgrRICtY+GVCwsRtgmuF3J5egr54GY/QtDfocFWMITBG1illwNRvO
58HYYiZ5xSH1h7AEUxgRxssYY0TgkILrg8bh9y99+E1hI0eT3jmHqREB1KA/u5PBLkcI6CGXxVoY
umnkT0WcRwm494Fa6p35wIjLxnO/d8aLADNiYDaRydWYoo/gjm4aPvdDxHUIVUh9VsdxFofjUxU2
X1749zBPGQxtC6bmbG5cBLPTYKtJ4QFCDPMO1LJBvcdU4RQbjjwSRVSdkghQh9fstw9KBt6z326X
jDcl439EeEyMSqEHk49CB39vm79CUZRbtvFmPhNcJlu/YpxhZB8EXlZwTBB1/ocqHCQq/BMr/JPD
EGOog+/NyxJGK5YhjC85eLH57KVVir/6l4yOTF8dy4C9QZ8M8+WLQxWDT1xdpzOe6DI89F+YwUsw
Hnh89rIEJb536FGv6sWrYqk3IsSDqgqCKVeFhvW6jbxmVV2oUFLNOrEuw7o1C+tqXZbtsjQIpGEx
xqgvrw+fi8hlu4NZINMjTCcUagsQdDIEvOsCIlJO9u+1NxiZJpRhZtCxkUJky+3A+K0iUSBeV6EI
oOA81CP+NZgSMW244FhqHMefMAx03rLxYsyh12RW+cksNPoTPCjAPk7GInuDPzdM9rSEHXoxDEVp
LRqh8b+Vcm1fbx5eNBpkjvKJPu5yF4HCfhgFUXst4/n1h/GE80S8moxPJ5MweBwCP3wWFaKhv6rC
66hxA1OgECkWG4WitfUmQIkvkERMKbfEfOaLuZEJIiZXYZNDD8G6Uf++t0v8Aq/2C7x+Y22pbxT8
DHckvXCYGhCj6CVPR5l4E1XoIEjgsxjputPx58Agu4t50OmYpqCoZs1DL9gnFFvlD6Qb8P8Zf4yP
pVVMOgIpKnzwpeBRvLaS/JP8mQ9fwvMkvIya0R/9YzG8RqJ/2d1cPm41XiSxCPJjqzBWIy/KIJEU
+zIpHE1TsRu3LzLDLfZGRQoKwL3MDUHXK4xhBz1IR6/j3lxTfmxgkSC2Um4+jM13YZVk7D3tpYr4
mJnjT8X4o/SD9NQNR/wE8JP59hbYQSxk5X3pjSzOz8Rx/hAOR+HLKT61rFj+gO9f/PqMrMvNKNAO
UL7zMbJrfy69v4lsGeaAzkb7QAv8ee+spPiyaymdXMRYGUxGGPfryv+gmDi+IknkGsmUr2Q75t/G
f6StGzNtGSbue6RqMxaH8G6BcXAw653B5k3HU00QAmyqQ02ZqShVjFQg1xkckAYzsfo+Ae50LJFi
lWpcc3YrCvNobo3CmfEQtsdDoEzfVBu/jX+bdwfXw1H0EhjiNy4FgXzyaLaFiV3gER5UyzpeXLei
4JDiVSJmVQM95P83OomtWzBH8TIUnaquh21MJPrmJPVxKnjhf+gAJfRDoIE8XYgd9KalhSDEKLOw
vpydltDkibFrP80PZEvLl9KIHuWEZc3WmLIi+kdq4LqKE0K7E31Jaxr2E6wA3gApxcJ7XUuz0Hgx
Gk3nMw3MdeQJoT4mBnktIm0VfA+176vEQrzjYHEUNRaDKWsEwDC9yn7NampptQx/hIVAlgIZQYRh
lggLapBvsOIyUjHqibmjfkBCFfuOQFunk/lEa6dh7zvJdoDgXM34tgqIZIA/mIUM1wBp1gIlprjZ
oCTESJpKbig/Ap6JpO0RDxC2HbVvcbwqXP5mFKzPKrwxnaXuArGO6aKmpnpiFOdHhn3CQay0cxwV
l/UeRd/TNDPbNkyn4jVIOQv8MWhlnCwlRsOhBZCugZ4IxVmL66bnEYCNDTB3KUOZRdfOYPfuxtYZ
AYh8bfGEckNWAERqS7YNi9bUxETSs4nCq2jA0KCg6oj1B8MA+RgAGM4tXcrGCbRrURugKQrWM7yG
DnVkzjhcYNMiJSBU7ZDtOp5lbjgvS6LEITXnGHT5DFmm60ClBkfpbEWUC0eKKj+y5LKao1gsvr0d
WP1hKJhuKi+arSYG551i8pHSq4CRboq8tMRzjws1lG2nGLSJHBI4I0hAxBilJxja/Xg30S7iiIYf
jSi7O38k7DEePTK+Fi9s167UcdexpXzbTDArY9sy5ZRhAoRtY2jF94xq5o8/KVbkx8yAkbHZ+Jsh
OEczGRcyPjF/K+pmjB5F47TyIlBm9gC+rNmH+IizOkFzZskgkJR6QMVzDVnJFrkfaROVQE8e9zk4
q4rgH0toom3BWYCnlQFuYkksJK24ysxcIiGCOpvKKUW5SjjDbTLEfDLEJH6ZzrKjMpb463VOzEYE
Q5m4LQbSMrRfJBHKIIlH7zpv3oLcj1aBP5KR6cN5Bxfx0moZBacVWAxKqO7i71bk8VKxEs39epvm
kL3qDV5nN8jUQO1wp0Fh1UmpJC7iNChbp6DyJZ3hq1ydyayc0qgoHU//3Fipqa3F3ifitQplbwnH
lCh/y3aSQDdXjLuabjEsahGvskWf5caONZXmFLI36fiuvHi0s+P5LCJZTsoI+4aJEVtLmJyV9u5W
MyP2a/cD5eyAWVXZvLYVipGMS0tBYi5sfQoSK7a9P/4Q5/gcW72kLITI1gXRYL+b9nPQZp5T2cVY
GLgoeZ6STMrGAQWv9kUbmiFMSTDEq/XQtWTvluFtWR7WCNeVD5wfhoeSL58L+JjoYK1Atrx6FAD3
rxvOVh/ljcLapgCsH942BWLNMLep+p8v3G2kIlxJsYV4c2H42wSG2TUpf8FG1k5dEocuJTYHmiwd
qoS7dWP3KW19MvNWrht1y/ApbARIkhhbQDOcYnhe7KaJxRYoXgAdutKsHJwhS2TDCK8iAUtXQyqG
aVccD4kMCq5bTS1ZGvtkwgYUXb+2PXlY1DDMuBc/jKBcbqhQBUMpFE+RFQjqEsnDJXVkRu+CMckq
TFXQaRTojQzZ4A/HMg3EjKZTKCLfLQaDx7KVfnA5xFTK/G2GwgmMZjS54psJM9DnymWjwskzuU39
dKAuMghDU3gc9uHK/9ASGhD0n0/CqJ3g/QKW40OC9tE5ZXDN0e9PJ+OAhycC7fuiVzGNCudeToF2
fibpMp4cokzhjzFh0lsxKpjGtyI/kzr+g0qMy8dvgdfMTkoyP7XKM45+qpSjWhkWOVo4Hg+ism6m
zRTDcSzJtDzdvj60IvsnjtXXbJSZVklsUG1w2kXfv375ndrkhHmowpgE9luA+p//ZJsSYqSCID07
OHpu9izpWEuA/6btWhM/8m7QBW14mwnqV7NXMmZF4CJ4aFackdXHtRLQ+foHCgVQepsz183w9ITY
fh852sjvAs1nmRsVUpxD4t57Wf16WTjGyrWjmkuPc5WzmKhL3KPi3jSwN7TQsUVoJt/RbNo5752c
95jt6Dd1ZSnx0cupVM15X8t5X7cECSxai5bKJHlB9LfmCT1eKGKcv0NMmzkm29BpwAFmrJyp+84s
wq56MVK5YpVnliX7fxTMyekDCRwnyZnPUJxbdMMEzd6TFHuCY0RHAdq8/T67McQsTEQbhaAlqBHn
8CB4MKdEqxGEP1fk9iLwxyHQJtAdZ+pgg3xNZAo6RauGwjcRBjMrx6yKSu0edNiRmjWRFMIqULpP
i2AK/KciNVDF0AcdPwg5R0j+TsAIZP7sIgRSHvTIHgojGfhoklMneF5C6hx0Jud4w7TXK4L8mL0j
H2d0WYPdiDSAobA7pEkq0feE4Sjj8Ce5rJJR+f303PAl2VsdpuQfDj2Irj4Q0iOxT9ivJO2XgtPN
T5BwKNmHSNwPGipIK6CjRWnLQOIIfJAzMPG0skJF1mOZAyFifPq+pbdNI7arqRWUuKLMCDoBrbCF
NktkTFiq0esvPeNuK4ZbFUHmUIYUjyBgOuIRBE23mTh/1kN3TX1so4c712Z5m01ruqqvle5mlCYz
mGY1SB5HTVWdihX3is8u/z5ZXt1GaWVN0vbFuXKO1PwZeictKYUnZKyQkxsZbBNVBnzY60jpOYX5
6YQ9p1vGP5FioXwk06tst/GN8BrD3UjNkM+YUM6V5EXTbpLRjk5fokx8KVNbbzIbo/FfusCpW8Hx
2cnTWv1Ml9U8DbabWfpNTulpZun/ySn9flnMbDzdjDs6pAuR4xj5mV2cy/2bsrJ1O7npM7Ode3+1
8H85NrluCSHGzH9dMsbRJqPTFkxQRwZW4rrjIBByOCaGBDKLJyNq2W41fHKDg//h8NHUlTsF/rpT
8E8L/5czBT4mP4wbJP2OMFIkXZT/a/O73PMI78IOvklLskpcYWHFXxpGODs2us7TPWuTLmSTLiRO
+gR2bRKDZMXk1uhUXu4BfX81rE0ykD+fVWwSf3xpiT80GrTKNqtc96xNqo9Nqo8/L9UHW0Rc6fUU
O6uqGqYrnRqrlb1qxXisZwZ5LC+miJthhi9utZSNNt64INMen6ywu6NIagCqe1d959Pw2O1pOqdh
hR3tduqAJbpzjYcr0uypYOap+OHc/xBGin5TVTAw/F3T0N2OeApb8oYU3/j4p/EvUA/VxSa8MKU8
pbLuTCnwwWUwbmaBV9X/2SqKI/c/Kv9EwgQD/Y6dl+qrkpld4p/JJC1p20JGyhXtasEFKqf9xfR9
Z0wu/BVjF3uRncviMhMH+a5ZVvkBjydbr152iaKUz1H+h1R6KrUsjQqbCbJvQqj7Dxd5lxZwALkX
IP5HXGhIjxuxu2johSYFtVvz9pJENxmSYB65nJnx7UROQ1Gyk5Qc/SASXm48RWKsubP0z2iWPhoq
I8ytkxFl6wSbtEN/ybRDWTrOKimGLj906IBoaTRKzRWT9lpf21sZsT585bGu9tqKu4w79BkzBcWF
UrtibTIG/RdmDErZuz/3xuCjHaPQTqhFZVUdN4zkzjHyE2Lprh54wmxt8gbdQd6gSJnwNIe8S382
9McYAgP6rx2MepHSMP6g1IZ3MgbFbIFoEh+yRX7BeB4UtvjgTx4ECpd5mHe+RAjUSUR9CPnoaKLd
G9IOJ/2Ek1hJHFROKGKLPKGUrTTwRkw4xGN96kRMtWHHQhHBohS78A+Yjj5to1EwIsjjdNQKusEv
2+E7/nh0adCVgdEHdS8gpC6TrBfzOKM5u5osRn3pSlE2jvDKzCwIF6N5OX62qVCrAsvN+BVf83Bx
kXs9YGnYSYBDkSbxUubv7AHyu/Ethpn8fWcnQ35TvcHCM9Qrfm/lO3bEhv2YO/+Y3RWJ9gTTPJ0J
ZnJ4ibfPTGjpqTjrRj/zSiuzO7jnoOQjo17QHUTeS380BPJ2NhzM+argWDTFK5bTHdSvnxgFISrD
7P7JNcIrXL8XOEzDZvk9R37o5YTSy0xQkCMLZ3Mt6hRssUJhtLdECO6RDNyLy6Fq2Og+Qc0kPsz9
paOKBQd8EOFhvhCDk4hUp1WAhFDaJ/97dKnf2VHrvUK2JxkcP8r0dI4U1Y+HuH+gZLZI6OByOasT
hNkKeFYlXcXvZuj4gKY5a8nEFqssUwm7+aEBCB9ydUIcSaQ7R1QpPix4n6u6q5ADOR3gQWAHEuPm
Laxp7mrNdp5IUvLIMO3YFH1c7okAnRWFFWPftXW1F1nnJtfNXyzXjeZ6Zt1kEElBqqkZfWJSiJRo
mO+TOE4dCW6S5mM7w7B7GAzJORWa1kQsMlgCWgxH1PqACOOvr9+iIHSjhrOEJBYK2UP4LPD7LXE7
M8CL/OgazyZq7umNWp0SFRf6bUyCkibo4WCPNmk3GE2uyplBOz95vqHVRQhxNSQSI+4o0VFv3SxH
d5jUqDgB2bx31xmN1pZWbpvVhyQclTrj1jmC/E8XN3n9fEB3kg0oS0a6dRKgSDa6I0xdLoTdxTTn
ns0IoeSu02uteExy84blf7cSGG81ck3OE9LdzRI4ReLcJtPdJtPdJtPdJtPdJtNdNqH8jMnuHqg4
Gp8j5d2ffpyy9mFK7lHKqocp5De6SXq3SXq3SXq3SXq3SXq3SXq3SXp3NzbqyITsrGxCTpqNHd1u
LG3GJWnilJbitNV3RbFum87vmbywgXgScARIthTr5+rDOZtzyZLLx+Irt5KyDLeEXIS+yBQkRfRh
Ii8Ia0bdVU22aycr+wxm2QSr7X/C1ILxpibn/WJa1rduksjvz8oOeN7/b0wNmOBPvV7/rjIFZh0R
jD5jvr5lZwKj22D+JzsASK1Hb01HcOibdcN1ulvrsUiXdVPXcERFq+Bjbz2LruKmN+4QEoj8b2t0
Z20z8CZt7SZt7SZt7SZt7Sc6Bdmkrb1N2to/I3Ntvgn5hslr785TP2t4wtYcLVVBsYSFOVkmN0dt
PL6Z9DXHtxX9EqsWnY/1Q8D/+QekmCIsFMYgo++o6GJmQU6iQHkAhY7KOQTCYI7RkNnVCliMuuHJ
GUTyU0akwxIe2R6GHEyFSUSPeAyG2dQD58XC8nEswpYhYrUZl5MRcLRRYG4BdedkJCK9g+11vvlm
Ji8UqWbrltaHmv6jqv/w9B+u/sPRf9j6DwrULpKVypfpkTfyRt6QI7/ZcBsZw23ow23ow23ow23o
w23ow23ow23ow21kDbchj5YSsVd5uWML04Q9/VvGFYtsRsGTsktxKFuiXpa7slaOHZZjxye/Ja57
oxeieLm2X3pkuIhDWOYdhj3Lcgv4bS0Pc93RK7vqjdy2JKhlblP6IPSj5uy51M6JeVvTEbEsHD/w
jTk0ySLpk1s/d8byHI7yq66iBMoan+be9Mr+PLIbPI2aa474oCVrKULdFNqvoPKsi7crWf2LUHdN
z5JlKxT3E4nP1x8pvF9tHtZHfekfkY38SW+HfPyPT18hVi5bBG0y+C9nOpn1ZM4TIp3sNBCRc8VX
vtfZ6Pc6G/1eZ6Pf62z0e52Nfq+z0e+z2Oj3yEaL7run/BVu6bBwLzwW1ndZyL/+Gb8EmmTODZ05
N+6GOcfPaT4Zk+3fAbFaxaofr7mSaSRVZUWLfHYnb2WAyCHSK5m+86Sb0S3I43o267xVu6Fsc5f2
5tsKEp/WVhxJCxQr/FPagf90+WN1Y+pn2spC9f+Eu3klY2ECB4RbVo74s7Ldbt1dvpJJLnMp15T+
bm5OW01+dFab1ri01NClpYYuLTV0aamhS0sNXVpq6NJSQ5eWGlnSUmOJ1+WfbDLTRRucv0KHy6Xu
lt9hXHsj9dLOeulkvXQ57kXqvZdVuJr1spb1ss5gWazCrx27t1qIw/bSEIf//O+JYO3cJsRfUXRR
310pLGlRYBrfzY/0KYmnHtYnAxbB8YrBrBA6yndvE7VT1V4haifQGX8x4vydlGks8MfGDqWv4QCJ
QxFz8EImgByOR6hs+OEFxwMJRnw7ViSsx4Qv/lw4KFGWG+MMSIcvw4BkprrJSTOC1mZFY9bJ/1GU
lOOBZmUV+zhKRBmLE+lUZIuYxbFp/IJ1fvTDM4zgz1FdsrJlswdYOm3OZDGnPF54vVdkxBksxpRn
hUND+iFWEalnpDsZTh5MFuYMGExmFzLmSTj358NeB6vM5ubXZjrpZDRBnPiqZGzFBiDTGA8vpqPg
ArPx9FVixNiwtlQaWRPjBmFVzgwa8mphjjQ1jlmQn/QLk1tPgKxOezQqtc7pfMXaMIRgnUgNO7ni
zTKUucU524LMAltKsTuK8SLYKhGG+M9foX1CgDjrBURLvEJmkPHq14x3LzPeNTLeaU0Q+Yr//Gf8
Zzv+84jysB0aWpQeWFRgzcSs8fSHYseYhzCHTrmM6fnofGjkjwMtY+bVGIOPyARxvUmfHA5Vhmpe
rK92MCbRcHw6CnapDXJUbXEoIo4dIpK0crAeClc0xIhEImNcPLvPD4c/P6PUPnoWQVfsIUBWxMGt
ZuLoCYGr/ouM4ypKAGHt/Aw20OmZ4QsaAjWY5ACzmwW4w2gc5qg/w7RHM0p76/dne/CdpEeOtjOC
ouomRSzjXizhINC6cYz6PQZhihP9MGqXqTUkFYD7I5kQMQzmuwtYFplUneQsgbQlQyVdZdQmxUiG
e83IsoXRCzCFCNJsHptIxEi0nJPDq16r5L0iqy8Udhqil2IVQsP2du0qfKm5DeBlrlOvNTDB9wGs
CvrYilVBV1iOlBvK7rw8OHpnHEg34uzkYfyRGqxgMsWDXRuYCCdexyTrmC5Ly24YGk4DizmNHShp
EYXJzgVpzCcTpsoRvmjJGalFmZORUP+APYbPx4j/IjUk1kIJGOkUB17AYbLDcMBHpZiYkdvRU0tK
xnXFyTW5ueAaZhtG8K8DkRgSdSTOmTwV0SYAcbrDMXnxtjT/6wOOlAUghzPRvFWKSGbIGeoR8LVR
83hsEsEJNu4QXtbXYzEZ4XAeqG/NxOExbR4dvR4znzztdpARPNaSDilOT/IAjgbTuEkKQU3xwbNI
Jk4+0gMhEmDbuxWao3K072uGWatW3Rpu/P5iukXIe0mZyv151MQk1r7YyEgKKo8lx6VwsNiiTLwH
84frq/LRUXmQlGDb87waXZ/76hvhmU9h77D3YlM8S2EwemAJ7QmpZzDCxMKjc8D3y2AWS6gZxtIh
hzKtHNFIfyyO8mF8IhkntbdiDk6rFSWAI4I1CwQdTNTgftJK6WQsiyLr+dbiNuUf3nVevj74zpyf
zvE846oEG9Uyovxqfc6vdoy51B6CTj0KR8Y37gknVJttYT2ZTg1q4yJTkjVKoMkeS6u0B78ozhlA
OB4MT6LkanvbUTpW5fLgCzS37XhGOxOYDOEGbn6YxqVEvmkMLiaXOKhZiZaIcsfB7z7IG90Zk4Jo
I6FkRvIU7EMUhTjRI6DXLDgFaoBik4zrNp0Mx3NBTHu9BegDPjZuUpi9IeMDDgKZCnMMIbMB1Q3n
5KMhtgSnVhRlGX01PR5oIzUFRUwqeTUE8pbKAE7t8dSIuG8CfYm8ipy3UQJALX0ZyrYwkT1/wUm5
IxIRTkdIw4dz7ivQKOC6MHPlDC8SWPXvXhy9Md8dtGF2S8bBK2lYVJhGGLVztQXS3/HoRBrPYNku
Y4HD8wLsYx2usm2ySIl2T07gto2JXmH/w8NgNoKS0NEh8T0Ez7VkfPNZKApQIsNLSnSIFjTY+K/8
8JxSdsto1RllXSdeOGOIsD9UbmzRdnco+sK5+6bhkG6ZDjFNPBdhbREP+Yxtft6GzYIzg1P5NwNn
1qKeqK44lJ8Rv9OFyxolDMViOkQtxaOSxVHa6BBiECyrZeitw1ZlAAX7mQsQl+HyHzMQ4ujFqzcv
n5tvCCHOASe+f/f8rWW8+eab3jffnHOaV+4Q0VapbXwLnAXKP+U1L6E6xesA4lSvS3/F9AMjWIxG
0/ms8AGHmCGfESiYUFgF/VeIg6OeZoyo/eKdCZKUz0mCKVMrzD8tD/znU2pgPHljf5avKaJjM9P+
fkkgqEQWxX5re2LeVHMwbeyu43/zjX4uuMqpoMxoH6FF3FVnZ0fkWU256ESae2L46tzgJqcG2tyj
wTo++RlQ1/NhuDMPBkLAZUa1iC7FTfg3nJEwPiPdxIys6M2wii9DsSdD/tjFtlzRl+GjkefDkIH0
jUykb9wO6envzs6fi8/rnomtdCJ2mSy87lnYnZ+E5WNNdBKWt2FucuK16ra52fnXzU+/1jz7og0V
X5pltMdJTmXi+Ctrgz17/eafsR0mOHKM2SdZjzovy/hWK/hWLfjmLWnTLajrFHyzC75VuM0/tCzD
lZXEQayVdY9CnZgk6U6lqNIyLJDOT5kQ4ueGWfQOraXaoaHMX1TSkheBhJJOsyKa0xIDLfV0aqk6
OI+ia/Kl5jP+kdEsueKNAixrFGBZowDLGkuwrFGAZY0CLGsUYFnj02FZ0TFxAQJElCGNCEWLn5kQ
WMrLfDqcveQfcwVmoDgvnh91KtEcCZKTQ5MqskA+LHttWHkF7OWNOXffWBwn44WcZVDcgi6/PDh8
nupurLGYQpbR49h3e8l3Z4U23CUwvCXf67mThovzzTcHyfGSPYnNHKg9g7wobcxk6p5tkz0a/uzU
MRkVGn8wA7ewP5L9JJXi4Qls32yLx9vX/8AOsKj66BEqtjCr/GDLB0c+uPLBEw8xdU69a6Te9eoZ
bYOeT22j3JrRIUxClvHazn7tZL924XWcgqpPXnaNavbrWvZrIPofs4dGJMNKjbZi5RW3s4uXUu/s
XBDO6iDS75yMd266qdfvXne+//nwmXl48Oo5IC0hNvLTkT8PvsX8FIeYwmWO1vWn+I3PitFcO+dE
IkGnY5rjCZ/kg9ZCNhuEZiqOw67m8pc0JoWlBHcxt6c969gDmQN1CpBC5qrwYFaKNE3Jo7A7LKqL
TqVNVrDzOv6xjZqoeWCdHNc8FGH/SEw07tvLU78Dq99aDq+7IrxuBE91fdhAEYRNQPyk5JKSwUY5
fCBrXEWwy2GjKQ6HxouLbjAzro1GdNo3GQzCYK6YZsTlhXVRWZ00SUq8a8VqAIt2eDCwXMeVE/I7
OT40dg37RI5DJSNk0d7HcvEv2yhYCDizkMDAnziUaHXRNioKD2ZUGP7ECyesQ6hRiRpT7uU03cmU
8RMqVcjAm/3NVsbfDKMnXXN6xIhUOaEBZ5XqylJdWYrTYBDpj07ThmPNdK/WLNmpuZ/d2XnX0i2d
iLN4nsav5K9mwgKO16YAqUyJtRbOliWqdLOrdEsGTWp2tTiHx3aZe5dgVdCecYgsilz78dfXwg+D
z+TUSQ8dEvLY+P9kZ9TdRfEbxTmEY8Lm2XliNIgBOlUQwkWxTh90TFVJTsnH7L52O2poqr83gyw+
N8V+ifaDPgXaHqLv/EwLBpwmSYTZ+IzNdfwKc5eiIjZzj6IiDnICEkKUZ4UJFB1WxDKmPgjgfCgK
5JTz8szpfMsfz4dA/w2fh648cswDysXRpHMjOnUSsbPY6yaHb/DDwVODD84MrX9AB+k68vev3z57
3nlx+PLF4XPeWLPFOGIgae6R5h05nCPiG4CPH4FGFLC3zP59y9MFq/F0la5+Kl73hxFDDtGrp+y5
hPCnPaSeJU2Du9Vo7Xs0WvuTj9a5R6N1Vh+tPLPG/8sb+Vc7NJBsLzqTmdg2x3uVA1mMw+HpOCBv
FNA0tslzKNntEhoFowFuD4bXCKUzHOvjlq+Da/qgJm/7tDNVxVNvRWnV5PZkMQcqhksElOwZurzQ
eXQw2yUPDHEgHfK58GjS80chmxearEPtDsaTXUCBYW++Sye0wskkOlvmzHDqQButCtvAqulsmvKp
kNfDRXAxQTcLSmbFZ97s+SQ9xbBo2Tig7xhuUYReFM1RVhR0f42EAOGDqclPx4cnrZiUBPODDlbY
eZKPALES7wJRR0E5nXKx0+m1+ASjPh37oVnzLDXfKDqdHKfdJP+GPjRNw5NCjFN2m5rXJCiyYbzX
xOVOVsp8p/LejVjEHRnfGofwZ2dHBKZICHwofZmJdxYg5PGIhvUA5ovM0tEutRiZZQGYMSoQ4Sd+
oUnT3xPK0ReYO/oQYah4fR17ryrkeptmOfO/ORYaQ9zT22eBG0Rbq5T6ZNMnFz9hCf5B+/+BvEMg
lwXEWTLavmE32yiwFpSkTyyo5DbeMriUnVVK9UOWIkEc68kXLr9wTyKfcEQNdW6QyjsnbJCCpMCj
uK/6MdfBk6aaxSvb+M9/DCloJT2UedA55H4lAHiGji+ePjVsD22jLp6d79pPm03kCoo4m1mSiIUk
20zRfytOxWl3mZxQEzaZ8F1Wub2XDtWr7NfkUHXPV8cw6VPJ2ALCFPj9oL8FQpvy7BRenWXjeeS2
0530PxiUqyrmykv+hey6I/zMx8H1XHoHRc6R5rqes01Des2WdK9Z2chE+s/FXQDjXnYwgvakPxS+
lOE06A2BzmEQdPRMpJGSV0kr6esqWhFut8GM/H+VhMweoGbkqcVeWsILCuluzBdP+lNxsFaR5zDL
J+ndj53D57++A40M9KsR8v2VnY2E/Vw4uPjd42zHmZOMczZotf36O2mznetuL3NJ1jP8XeZPRbPk
GE9bNcPfhahrSVDTEtPOkqCVbObI816BbukG4siq+iCr20njcPyrXfjVKfzqLm/cKwRQXw6gWtx7
t7j7S0a3v7x9t14IwivuX7W4fzV7eQdqxRNQPMHOkgWsrDABjeIJKO5ftbh/NSey9j9YZosUFkPi
yI8e8e6b+x0y06tfduyXE/vlxn55sV+wjvrPWvxnvfRpWrXjH+3410/VqpOo6HyeVvfjRSufpVXc
v/rPxmdpFcmC/rP2WVqtxj9WPw821eIVawlsEtL2knOBzL3djfWwG+thN9bDbqyH3VgPu/G93Y3v
7W5qXu6qVTv+0Y5//VStOomKzudpdT9etPJZWo3t7W58b3+6VmN7uxvf25+u1Wr8Y/XzYFMtXrGW
wCaxt6MzuuiITt5Vpdtkk8UMU50MyFgk7uNE9wdHmO16Im5+zEE9aemXroTWg2qIr2w/hhlORURm
oY90+cJDF7UqunUS9vxR0N9lhQS151KW1Yp0NDLdC5sUifPyJmzGCdqKtppiY430bnzCyn/e4Rrf
rPgYk8ykFtTx+ZCDJpk1J19e6kJ9VFjv8B4cvg3T11P4ih2VwttwtBRYiJRU1s4y9TCS1zoHiQOr
dAflQZhF5XZ2hlgSr1xoF7/nZ+KcKGd8mSoZd6AtOnBzwNqs8gmX5FmkMyXHa+VW0M7Fkn201LUI
0aGm0UpcPRZdS79FMTn9FhtOvxV9zPvQ1kwj0vCdf+dsufEELaHRLzKIpEwpIZTCWKHwERaJowM0
2bAgrwQKk8RuFGWgHN2SlBckyXSBu3rH8PCqPt2upS0/ZG+2KzJCEDkRpgVoOBxN5qHM1jILenNp
/hAXtchko1s9+Mq9P5cWjMjSQVevu8JWIq7LC8uQuptfIuMRGY7KxuEkdjsrcVUY/ZeoQzxejdAE
19MZnz2gXYPn9n9xqv9DkNMR5trkfwP43LWMrd/mXePhyP5tzA+OfHDlgycfqvJhy/jGx4Ty6lc3
+lX7bbyV0aBuDim0g+RaQW5gBKF9DW31s6aAduII7bYiTNC6hiGuJe/emlt+f2Zc28DV7QFOBl6V
o5/0D16vpFuVPL9U8rex3YTZiq8KiCZ2FISI34F8YtcS70BwsuuJdzY0YjeSL/HIej/5Eg+pK8mX
Llo+ki89tAbIOXrQFNdAs21hdEkURobcCOYdugP/2vSvQ/+69K9H/9bp3yqX4Q+OKLvPhbmEx0Wq
XKTGRWpcjSE5Aji3h+IcVuMiVS5SiyKNZeFkxSr4aBd9dIo+ukUfvaKP9aKP1cLeFjbqFA9mv3A0
hZ3yCntVLexVrbBXtcLhFk6jU7w8hcvuNgqHW9iramGvaqpXSJyItecLw2KndTsoLjYjYUKSMCiq
iviWPBmL/IHipYW8oWp0rSh6PUpE3yYFItFwUvpg6pB+mSF8iKbXOmWpZQgGBgYZwChgMe4vOWnZ
OBBnC/SaD158ZqWxoER8a78bDPgMOYiEgoi9ooqAhw6T0WVQEpfJgcUTsJCOaVjrgJbPotAIUbAK
w/zfOr5vyNw4ZdHKjwE3yq2cTvhmuSam4OlOTDRBgSRXHvHZaxnvjINcItowVcgVqiYUl10MYMFm
FEy8N+c8NOGEWyGxBgPJaZJNFDBuQElucbBWvuCh5A6pwY0nICeCpsMp7uLRWFTEChGEgU+qwqbQ
jL4FxKjDAvwOA2aFQ0aSmE1ApfPHIIOBBhZkKBrtd2nOfmsefQMZqSYf6vKhgbw+wUb13LmF4gZd
K6Zr5/W1mGxV45Z1xQKxWq78VbmuVG4rgsWEr6hRu6hR7xM16hQ12vhEjbpFjfY+UaNeQaP2p1rT
alGjn2pNa0WNfqo1rRc1ehdrukQmiKSB7jwpDUiyp6QBKJIvDcjSMWkAaiyVBkTDSWlAwMuwFmjN
6+4eGdwddgzzmYijo05f83av/A+Ras8GJsV/hzPD7AnbHUcSKhmx3yKGPAZzIiZNVYgxhvOZjxd/
dikeIrs7kIWBktFKBw3U3jF26nQ2vJjs+rOL3QsojnHCrp2BzhPzbXswIIolpsx7iWU1eKLhr/LI
0m760+Xvwb9j976BbeRzi8oJsglESQoJYqMdoKg8+0dHdYjRWGmVGapguDvzRcn4SWTMMc0X1IZL
bfxkNQUK53o4YPltQ1CFitor4lJBJbFXKmKvVHivVMReqUR7Jb+hn7SGeISyMflrGn3QG5XvyMVP
PKNvn3q8ljMmO5ETxx/mCxXoF1bGBFayXtpZL52sl0llSvvkZZWvZr2sZb2sW2wL4Rh45uDfEiHj
g4r1n8wEyRdO8oVrZcDxkqWqyRe15AvRw49JLYM/Z7zlkI/sG6c0kKX7EC/w3tZgX4Sit2cXwmfv
9u6fMX/BVMYSFegjFg2CvqJUAf+JfBeTxVycTXAss7dBn2N2wRTjwJXljDv+MfKfNgrcpb918BqA
dJrOc5eOHJdjntCJH5HTc/w5cnomsjccRAh08PJl55eDty8ODt8drd5h+7N2eNVeOfeyV+697JV3
L3tVvZe9qt/LXjXuZa/272Wv7PtJsOza/aRY95OQevcT4+37ifLu/aSl1fu5E2v3kx/W7ifr2b+n
KP95uyVNQCsTCqfxxcn5rn2/p7R2P6Vrx6l/cUttV517KrtVq/e0Y436PZXfKpV7vW0d5zML5Hew
P1znnkpUjl2v3evVrjv7tS9ttavOfdU2bHf/ftJpp16v30991vPsWuV+WpZq+849teO4rn1P5YHK
fm3/fiKa7XpO/R7OmvsnyASr89X7qHvb97hjgGWue49ZvntP9TL3yxQ8q/eUDlfte2ph9Or31MRY
uaf9cu+p7bP6p9A4imsorv2ZsXSSvcmM7guqsFx8BWqmklLKe25Hz1/a8fCFS2n6F2YbpC7v31P2
WLmn/bLvZ79q93S+7qMMQXfNnHvZL8fx7q9MaP8JBua7oHH30vZs31d1zv4TrJGrduyzWyFX7dj9
NDXa99bUaN9bU6P9Z5ga1ybDn99GdQeE+F4qT9ive2ruu4ez5X12P+dIofsFu/QjdAhDovIlHbyS
41Qszm7MvZW5kMV1WgwFjSofRgPxF6N5aJj1atUxdp8SMwEy5NXq+AutSrD17X38AWIrZ2H2Gi5/
rONVa4++OY1WpFw6NRfA0HsQjdB9pQbUg37THrVUlmeYXIyW4Y9GGKQU+hFFr6mUIoA2JstdWetE
v3PjP1Fw4ftpUXca97+PNffe9xGw8Avoo23f+07izv/TOslx0415EM4x+rsPDZvK4vSkXm1g9ACi
UclIQoNZIO7M4/XciALi9cd1KEbdve8b0v0CNqT7JyM7hZ9DjGAegsgyWcw5hsQVXQIVCXY1VolZ
oZrI8qrGHvC6eklHwzWQiMZe2f8CkOhPXR8KDcjLI7b4r94TOzbpIjQXhfX6e3v3pf0drNQpW6nX
WBDvS6C81S+hk94XQHrsL0CmEsbC+99JEtP/tG7G1er2SwpRcNR5/uu7twciUxwQi3CPL+j6XRxS
uTedclICcz68QEISXIOeM7wIxvMQhIcL1HeY7AgtCBkAqjYc6IcjAdxSn/fuqXG/9vn7pYJORrpq
+/kPLw6NH54fPn978O75dxiGYYGhCOaTySjcOw3GHfxdnn5osW7ISRmfqBTInDyI8h7jGnLWV5L6
9ihMCv/x+E+DVNUrH1MbXcMQux+MM4RHgVOv/Fk/xDh6Tm3XtnedWjM/4XZJhoBUqZetYlxhDA1h
9qFZXAlARsC/wA8XmKIjHE2ucAAy/CxyNeZ+RncxHPVFag1uYtwbLUBY2WJMR5jls62vdtRUR+87
M7y0HSSz//i9nsgFNQvmi9k494p3+ga5yOBVfH8cl/qjkLtEINlwHkybIvrUaITjGg0xdTXH4l2M
50r7J7F9Cop/QEEzUd0nQ4VVYikBJw/Ppf3zYIxSGmYKoWV9S2MJFZASYIXRwOCw4wm3djYZUfqW
BUUZwajBAG06BTikQACjuPKHKG+0EK2mYoUXYxESJJbbTG0Tbbanw965GUuThq+N7SPeBw3cBqdi
5lUsEBH/vDfGpOBHu0/hoaV/v4DX8A7TDmFojtVTRCkImGjUbsGfb40G/OHQw4mIJBQqE5s5P1ER
QM5b1Pil8RT+/g3+AsJyHOIkpYBSFxjLqhUBHNO7p0+pxxQ2ptNBVIbp7SAR7s3NMXQIzWSWZQg8
bLQ4PxkubhQy+vXL754fvaNIbxS+hQO3zueTC0m1cXXZfnQxuRS1KMixyGfGIaSBJPYw2SShEKcn
GwUDwLy5EQfpM7pwHNjQ4OxCQFLnQxgsB4xGREGJlD6pnGccTU2tNU9Tl9e1e37co6xOF8FFb/rB
PC0ZXYzvEVvsecsQnx8BjeliZqex8fQJoPHfYEZ3DQ+TillUTRYEIFiWAeEK9jBoAxVuRTu8p7Yk
bigRdYfJpfGMRGttc7U4ityQNsDYeL8IFiI0LsZ2o/3M8WJomhoi7jQDde2MTJbPOJnem++fJnZR
xJ94B50CkGnOFkpg7KkndlK8NJkGxczTM00+PmnImb3n1oi9cc6xN3BLeXJLRZHCVTtDzB9snnq4
D8wG4Nu5xYF5BgORDSGv65jQmH7vABAqq2WKg2/h7lN4aGmToiKfwKdhK0rdFQ9VgvZaWHAZS4fC
lUCF8+AD/cWcW1U078IzJtqiP0BJVQ5k8cAhQrgTlJYVuoLtwvMQoz234pNBfcNMpSvF47Wyao9x
G5kc49vG1GIN2AomxqnVQum1MtZgLOjnuHvSEvsQHo/HJ7IzsFUtmGNZiDaPHALSrTffI72MqNcU
ef68d2byvOEeld2oYjdg/iyM/tNarY7rxCt9TMVT+VbtndVSh+v8fzHuzHP2E0I1t3tdS0iA0L5I
yDG/TjIpIFbIFSVlmx97nGFR5wBJRoixnwHmuBfRtFPKnsWk6upsOAIS0kOuFIUP4+D/wVTQFMqQ
ixQL/vTOJiFQo/ZzoCDP+QuVxKRhTaJMUS61PobiRP4u6bTIHamJ9Q8ejHN7HfV4rHdZxVHqye1O
JsZmioJ9i1Ecv3+KwE4BmIwoJSrYGRXsogpORgWnqIKbUcEtquBlVPCKKlQzKlSLKtQyKtRyKogT
qIwa9ZwaKswdE/PjxgmGp+t1TcRlKV5wZ3B/A0qe4t/TKHgR4J7cpMbXT3BRhX0Q4zdF6SpYeHgc
6ukRMHOerIsCAvJMREf+GkiEy9ibN9iZ/FU2J/Ypjly9Su3/b22asR5ICjgdLU5pmSpViZeiWdGy
BGhRuH7GCFwwYSJ1tdDZmlqWCZKnXwODXzfe30Ei3l/bYuE+UhBBZ9O0Qk4qq/QGEeEPamcwP8Pv
gnTYAuJApCHoA2kQGiA3sisSenO8XhU3UORGjMUXxMiMsEEaHIuzJGLtwURyNdEPob9QMEKKzksB
iqElI0pAgrGJKffuKPAvA4V1whg6GI5GSOf80cjofeiNAgpWPBzvssbL1s+W6D3n9eAxnOoZJMP5
otsUEyyiC5dYtqPG9VDJ84mYeFEOJgPILkjks9MApWHRfREZmUIw0xKIOMZAleeY39dkS220+P4I
cyV8YCoO28Oi+VAWXBb5/9cGiUsDLRpLYA/HfMSAxRwM2uHVe0kzhsaDMJhimOIAty5o9L+DZDvG
fMaoIHD+GXh7hlo7TbeWCPj9wh8NB0OVVTjXfoLo50QZc3UYs/BAs4HEv7RLmoQSN7RAxw5ybDDw
qb00fXQsnzFn5D3QjTQZ34PrvJ6KDL1LPmP9pZ1oL+1Eu7iV9rJOtEux4KoYuM45EZRxxVzIB610
2W5O2Xa67LR3ILISZ+QFzs9JnEpJ/DELdDsTdBdBd7NAdxF0l0F3CXRXgtZ0iIO8hMIHmemEtZrt
vJrtzJpCZtVzvcmQsHq6t0ePvu9UOF0VPtjygVJNvYEHV77x5JuqfKjJT5z/Cp9tCcqWoGwJypag
bAnKlqBsCcrWQDkSlCNBORKUI0E5EpQjQTkSlKNAvem4DAofbPngyAdXPnjyoSofavIh6pUne+XJ
XnkSlCd75UlQngTlyV55Wq+qsldV2auqBFWVvapKUFUJqip7VdVA1SSomgRVk6BqElRNgqpJUDUJ
qqYNsC4HWJcDrEtQdTnAugRVl6DqcoD1Tv2jNK3EYy5HebwEidtWxEw8tqN3bb2GSEE9ZVINf0Px
l+gz/W7H2gQVDxjrZHZQUo9UgDcDipD48+3rnw+/a3KEUspbw3XENstUkQ+EPiKBFpVtZ+rTg0X/
NMA2ovYeGTYmrqcU3blV2lqVdrqK5DzHwxNDKthI+i1WeEVLUlVWeby1qrAOWLmoLqvMWZXbRe22
l7TbLmi3ndMu4xDUYsKpDb8lTw9SX3mEUfU2FWhHBdp69dRX7ihVl2yaOy4QuqWxZ/0D/NQrtfVv
ba1SO16pzR1FnKdEdcQfdKRxMZs9bgX8TMV2BXapmm2q2dZrtrWabVGzLWu2hV72gLN1K35hxhpO
xsTWQWuxr3Gqvtoh7qI2WYLJoqXFzmZrcup4uTPqOTn1cEYyK/n9vp0ZnZd6UWKgmTV7o+lsoir3
RheLUTDFna5F+AXgJYP/Rc1EwNEYfrxNAbJkSKJCxcWf9GB92Tg0fTYLO9A87BRJlLjvdu5U+U7u
uH1bq5y3Qk7BEsm5xu90JpgqUBJ9KGjByV3MRcFi5o8K83Ix3KL1dJYtqMMr6qy1pE5iTdOj7a6y
mLLn9I8iJEbukLt2VkWxnW+299o32Xvt+7T32kv3XvuWe6/9Z+699rK9177l3mvfv73XXr732jfd
e+2ivde+4d4jVoopRlvMDO0NM9wwww0z/LKY4Q1Y4eKLZIU5jRZiB/VYdHydZpdT6/vLeiPpKHev
k4H1Frs9vBv2m7sIclPfIcPMqO6svkmXiTFdbTdncVZnw1k3nHXDWf8L1My74K2FdPEL5kyfWCkM
v2SlME+6WS7eqP6vJeB8GexVCSpFDJaOApvkfoNDfvSo3XFFfs+DTkVwYG/DgTcceMOB/2wOnNGd
7VnPEJd32mIdZUcvpnIEq+xWjQGsw6qpwsHzIye2CfESAsN69eJXp/P81c+pPZpX0btpxcZKFXMp
uyitcZTComvouOvZHdRWL2AcfrTZ5cUTCeLyQwfvUyXOG6moEb1aSk20zS6rYSUBnZ2qc9lJNc5O
qjF2Qv4l8QK1FL+pb/jNht9s+M2Xo/Hlam5FG69ITfwCDhZvpjw6t9l0RVvCd+9WeSxkf75boHxh
AW+5mJHVAAH3lsBeRbfy3dvoVqr26rqV+F/afmnf3E3m4CYWlC+Rl9316cTB0tOJg5tu44M/93Ti
YDliHtzSDnRwR6cTB0tOJ+6M430i88lBtvFk43Oz8bnZ+NzcB58b++Y+NxvOuuGsG876F+CsGwee
jQPPxoHnXjvw2Dd34Nmw6Q2b3rDp/1YFeOMNtPEG2ngDfWZvIDvfG8gW7NzbsPMNO9+w878UO9+4
Fm1ci+69a5Gd71pkiwK5rkWSedU3zGvDvDbM679UF934KW38lDZ+SplmWuczh/O5C+ZYSNi+YNby
iX1kwy/ZR/YTWHcOllt37jt/VJLGxl1p4660cVe6j+5KzmcOEbRhsBsGu2Gw95LBbryWNl5LG6+l
e+215HzmsEMbbr3h1htu/ddRhzfOSxvnpY3z0md2XnLynZccwdW9DVffcPUNV/8rcvWND9PGh+ne
+zA5+T5MjiiQ68MkeVh9w8M2PGzDw/67NdONK9PGlWnjypTJY91OJc5CK4qFuqKAHS9gpwo48QJO
qkCupikLePECXqpAriAgC+QKArJAPV6gHitAOS2bK0rHB7eVjg/Wk44PvlDp+GCJdHywjFlF0vHB
TaXjg5tJxwc3kI4P0tLxwU2k44Nc6Xjjn7TxT9r4J90H/yRP90/acIsNt/iLcIuNs83G2WbjbHOv
nW083dlmw3o2rOe/WVHZeI5sPEc2niOf2XPEy7fneYJFeRsWtWFRXwCL2rhBbNwg7r0bhJd/+uGJ
ArmnH5Ig1zcEeUOQ/1I6w+ZMf3OmvznTz2QY1fwz/aookHumLwvknunLArk6gCyQe6YvC+RyNVkg
l6vJArln+lyglj8PNVEgdx5kgdx5kAVy50EWyJ0HWSB3HmSB3HmQBXLnoUbsv36zcDW53ozLKewX
myTyZg6Vfw6FvYFDZaE0IijswU0obJG4o1HYg5tR2IPPRWEPcinsxvdi43ux8b24D74X9ZvFhtlw
sw0323CzjW/Ixjdk4xvyV/UNqd8sEMuGNW5Y44Y1bnxXNr4rG9+Vv7jvSj3fXlsXLNTbsNANC92w
0Fuz0I1vzca35t771tTzT9/qokDu6ZtkGPUNw9gwjA3D+Iw618b3Z+P7s/H9yWBoB585MVE4+GKZ
0SaC1jrBy+59BK27CGMVO6w+uM1h9TZJjLQh7U0SzU0SzU0Szb9IEs3k7t4kPtiEl9yEl/yLhZdM
bnL3M7LwW0vUSdvrcDx3nc7c6A8vh+FkBjDMhXhnhcEo6MHUHCw1YeQSBwAFWMPg+8G4LzHqcs6V
Q0Qqua5Y18j5zw8vzK3y6WjS9Ucw6kUYdGaBP5oPL4IO9X04Gf823sqcnItJfzGa6E3D8KLO//L8
7c9HnYP2y86r19+ZsqclOSXWMqxm8PeJNg4HhhqH8ciwLTav0r83FyvWkytuqFvcjn7eJQFdk4Le
LQldm4belojekoquLimxtT0YhYGOlKtdMXxAJvxV0fBB8cXCrBF7KyBooR23G7e1fiziG5soCJtL
t/f70m0SY6vFGAuoA7iJWIs4l0ZaQ7InIRTMJotxP4TyStAwnj41ajYW1Kqmd8JCQvCDkIDA90q8
vck4OA8+CCrli79dgTTit9Olqbjt/30DXTu98IHk++NTYzSZTI3FeDYZjczBYjSy8mWa/C8DkMRM
Qw2zB2PElW+0+HF3t2UYBYD/yP8k/0MRQS7AU5i9InBrgE3+x8uQvV9mvZ2dIpEvf9rWr4PDjeS8
F4eHz9+aCutKYiIsa33AN5gT+d/KYr9YJhDkjL8ZRKCNpiHoehEWrdeBXBVC30rOTRYsu70b2g5v
2vjqBsd1IX9cvwqLP58R19bHslBg2eJusGwRI/rD/jV0QlLvnR3j228N5xaLS1JDDE9LqiHmdzeF
rISO1C64JSr+64kkjv9imJ8G83hVgWEsL1oA7SNzuj9HHFpHPVhfFCoQhIpEoRqJQmkmvkwkyt2Y
Uj5Kca4VhKU8oAnJKa8Y4+ENZCEc/drSzw1lmwLit44ssyINvSu55U7ljjXo/x3IFsY6vDA2X3ck
PmBJ3JxFI1zVfLnevK1itRTjWmdAa9gwb7bO+YbOlYyctxalkpbQO5SeVpeYbrVLvPVlo5s2t5K8
7d14E965QF10CJ/Dw2+wRVY+n79D3FpBRsqA9FHywAT65Yoq6UFtR2bLyOaU1Ylik2c0zdm1s6Wb
NLnNFHQ27ssb9+WN+/Jt3JfjO6p9Gx/MTcCgTcCgTcCguwwY1L65B+Ym4skm4skm4sk9jnjSvo3/
5SZkwyZkwyZkw30P2dC+ufflnyFL38T7sr30DlwuaVjH+7J9770v28tsjveEMt6t92V7Be/L9m29
L9v30vtyDfp5996Xa1HQ25LQT+Z92b4j78v2Kt6X7Tzvy/atvS/bS1dG875s53pfKq6xsu/lJhDJ
JhDJnx6IpL2W52X7Bp6X7WWel+2N5+XG8/KuPS/bX5znZVt4R7Q3npfruLutaGjceF6yd0FbeBe0
N56Xd+552f4v8by8C2FoHdVgfUGoQAzKF4Ru4nfZvlO/y/Zafpftjd/lffO7bN9Lv0slWfxl/C7b
G7/LO/e7XM0G+tf1u9Qko43fZS4Hv5Hf5Yqn8n8lv8u2bm9a0++yvarfZXsNv0sl5tzU63IT93IT
93IT9zK5n/APbiiUCnd2hsa3hutYHKf57eufD7/DuvmxbciJNPvwEvEW/uNDyvzzWZqQFSBMFvPj
ygmpDkFvcjF9G/QXvTlIJ7BxppPZXEXJoZL2kpK0djAV34DAASPf2zZYGPn+56PnxvbeVzvw5vnh
d8YPz0E6Pnj3/Dvj2hmAcETfkpV+deg1VNozzvzwLAiNmmd0P8zhYTIefYBHoz8ZgioCKok/m30Y
BWFoAG7Mh9PRsOdj3wxYMmMme2pMBsb8LIAX08CfB30JDxSt94tg3AsMu2agjBaWDGp2FswXszE3
gWWHc+qJcemPFiCjKM3mMpgtwt4Iv9FcOB3HvJwM+8a2gUgzuShJy8g4HJ6OoeXemT8zgHoe17yT
UqQiAXF/5Yfn/AaQew4QAIlnQTifDXtzYzC8RoCx7+nPwXWJj67oREypiKedKVdOvgmuLSlLJboJ
rRjGBSw6lG/BhFwFsPyTHk40TmTfn/tQBkazGJ+HOL0wgT2/B59Gw3EQMkzVnDELa0ggTPXG4ulp
6Y1HxXFUMPdQIfHFwqlTZhn5GqkH7oaOWA5Ahavh/AwQdxbhqj+ikTEKqMXCjpVEe6VoFdR0RxNr
qFmMJk90f29PdCBrO5aMkf/vDy+D8en87EeJJ6ZdcaDdmqeE8kIIy/czyTiEtEXbVOxS2o6X/mzo
wypvTWfDcA6LttWEtTsPsnAaZn1uhP4lbMDxZH4Gc9UiNOj5o1EwMxANgWQyaqB4Op2EQ2wa8WAb
oIZzQik5m3tqVo3BbHIBe0z2ATBh+kHuVoRkUm86UAF+dVQxgMUfuJ/lM6tMNKNoY3bGk98nMEH+
6NNuUdyBS3ap2nUJDI7wtxPH087824EP6tFTM7WFSulNAn1fgssVccD7uTEPaTyOETeC4ZRdtgcF
s6k/m4dy3ednswBIM2DZKNgdT5A8DxZjghhKhLh0XODTwdTwB1DdCODtBxbyrWWI4H6hFHoNXJnP
FgGsN2IMCC3w467wJp8Gfk4sKlrcv8Iu/yRL92dt+dUWC9Ap+JIXjHfcX2G9gEQjEQ79i8BAKYp+
DWCVYD0uLlCWngbYx9BAVQ/WpRsMgPkLeQBE+t8XF1PDBLEiwAJbJSHVv3n73H5iW2uw6b8CTnzh
2AB62cDY3T0F/cffoyHzv50QipXPjG7Gy6/GwRV0fRSgrRo0q0ql5nlfDUncq/B/5bK3X624teCr
3d1dY68fXO6NF6PRVzs7O9kg/8//MXYrpYqxY5dqDeP//B9C060j+Bj0t1j1E5ICiRekrKEGIWzi
R6/fvnsCqn5wDbgLat547o9AYow+dl4eHD4/ktqmPyMJcwAaw9kcaoFeQ4IsbYchCipXY5JOUVot
G89J+CBpZAaYabw+fM6iCAo037/++a2EOz/zYR5HI2McAO6qXUa7xoQVBo2gXEYDVc8qUYN+iKqJ
j93YHbF43AfECidUubF75X/Q9pxUcqnpITTnnwewXXFWYNi8h4WVewj4F/jUQfmdGqTPJVKecZxz
f3YazBHW+RjH7BtXZxNYWJa8zgBC2Tig0T3mSRHgQUiHUcJk4DROZv1gpjoNOwxWC0BSe6BY7+Ip
xRzU9pFhgoY/11cef5d70ymsldOQs3jlD/H4xmiQYgG/zxDX/GgBqK3JOKDvMN8wS9wa9B06h/NQ
Nt7SLOF8No2j5y9Bf3UNswvbrXe2O0D5059dACSh2rCegv1XKohcf6F5fDMcAIYPdJz6Ed7CKyyc
eDscREV/dfDFuDdawGb5ljXR8tnT+Ms+EKn4y624/rOloHY6veloEeL/vtoJrkE6Hhtbz7aQjLGh
RQcC5NM/93Orf4zqZI6Fd43r4GfoORARoZaFIx9KolFZ2Xd7vZb2c9o79k5aaTu24D6Eq0AVB4C3
V4BAYQy5Q5rxyHUQT7aNTFiwWpf+PFosw3z6xKhWHeMaDRZkUmKOFHkbDluZpwMADK9Vyx0CJMx1
RM0YM0J3gFZeN2reLpmdlA70oz8aUMdK0B/+JuwUUa/o8JOIW0u8IXY1mB27DjA9QFZ8aGkTOFn0
zgBCTBMneB9byXWCTUbLlLF62/hvS+9Ebzw/3j9pFZ2z7G2LXQkTVG/qWxbJMfoFEBFEotUyGk3g
E+NheKYPtwENdc+hneMUou0YgDM8CmIAb5Ha4rYPQSIAkmP0uoKzoZ1ivPvvYDYp40sgYGSq6AOx
CMaoLDJtaOCX8WRuBBfT+Ycm0DzgJfAeKafQKcnsNxkMiIDAdzOauA533mJ6GQBzELYQUGaTReml
BbQQ+juZMiovxkw6SMTRysIHM71K20clssqZ272uJcQiaJofevNr/gocfRDMe2fIvuNSloCNrD5I
CiCC39Okcvdp2P9v2P9/QEiJFZi9UeCPLUIqKRYC47GrjJrCPIsT8X4RLAIcP44NoAFth64R+0qO
lNoqGOuwny3xbVObdtX6aicPedGN5mj3Kf3YAUCtjJ2Knja7T9mi+OAiuOhNP5hdxLJ6yejijrRa
hva65vJrK1HcdUqG6BB8rdLn5ARn2TLRMfkBdABoIVniL4PJ7H0nrHmmDy8Aq46dE+gBl7CTJWwq
4UYlHCyBdeQLl1+4J6IdlhvhAdbwuGrb0HVHfhtK5+qEIx/WME3507oEceB9ByeVesFAUTRFRyXH
Mh4ZmIryAUw8bOHeyTE8INHonezsnEjHDdjgFq2HtET6ERVAtCOiANIA2dpLxo/Eoqp4CQdxTzBk
EDwIRUGADYaXwvToOkxCWcYor4CA3LCZiUClJNJhg6WkrVrKAwIVE9M3vJCqQmz7PeKJs9ZFykfD
C7onoWNltZr9HrGV3jO+nslp7MAsBn2TBwPozPgAFUzo7CMD8IIPiDINr7jigxlVAr4jK5eUVBQ7
BlJ/c7UIYYNOKRLq/Wq6hL/f92r7S3WJCKqmTtiVfaFPEIU/BIEcVNrFcNSXFvKQ2BaxbEK5bgAy
4oU/O0dBDStRxeegJCibOnAV9kwCWMjtQMfCMeAJExNPlE53vwMNwz8VJ1Wod4VIaQnaGPUCkHER
qy9gXkEY8sdjIUb7URdERSHkgjrxgeRh6ApKtgCOoF0EfrigPfMPbHw84YYRuFSUuDhvo8lseEo7
0NzqAp/GjbNlaSMlviiGCigkihhCqESS7c9mQ7EnScNR/d2lZQSkgtIETFufsOePUdg3QP2cw57m
sz6art1dBcFqGosp7NfAvwCdA+uwQyJxddZhSALgA4dooi6k5qTBoqnf3cVlAfXqYojsE3YuVBWn
HNGgjWicRjRBrI6J+RTl/j2cXsD48D9FugwkKbvwmnTSVy9+9Q728N82/QvSzdE7y+gjUvg0awKU
7r8CbH1GJ5WL8dTvne9BMzDmOQjH54bZkNby3gdg08b/ffEGqFc/mMLUOVYamKb9AdGBX/gExWG3
gipGncUywYyxUQC4dhQAdU5L/0EnmP+x3s0zP5r0zlE0Y/U5W3VmbB6nO5jweVrMdyeDXdIjod4M
NWZQK2G9Rz6LUtgD2f/eBzGoWNfpsDnWde2AmurjqMNod4Kojto1K9a8Eaf+cEZzBpgQkkpNykBr
Wf/jKjxCCYVuDMoZSFWXPGPYahenDfTgyWQU7p0G4w72uwxKZmwwgIhG1mBAj7U9WigQc4VJbohk
A53w98hYBXMzGQIWiWGgscHDfX/h9wVp8pcOhyibjkRAkEhxho5fTYQdZurTRI7SXWes4VGgmhmR
CaSzslcNebGZ+41C9lwq4Nx/X/hu0koMYSrp4D/WGnwhfElO1MHP715Ls+Tzt89evwUcmErkgnZw
dZAqNKGD/lBQGBSExxoWhqVlMwULAZVeTcankwmM6pW998ohmvMMDVfXuwd14NFiTgSOHdSr6tWO
odkjlrUl5q3SM0w0Z7hVC0GyDjMhzSS1jUpRozXgILAXEQGWNST6NPe7QGn6wxAWGlceG93fBxEE
7VtxNAgZeITuas8qArmsUeaRbIqRR8Npkwxr+DtOtQac3UF5SO0LIhczwBbm5mhYAoqZRE03Z1e5
Ee4SxkZb50owVLEBhH0PCPKFH57Dvibt1MpCSlfDT7UN0J/+g77sWlPRciYXUgOv5sJQZvcXR+9e
HCKCEyrHjlUJr03i+UTydew2gPJYhvCj4HkOZrtE8ZatlrDfk3VxxHYIEubDllo8IDlSks/2ARDk
pbysrWeTi+5QUW4aCmJ72NSmdyc5F0+MLfV1R/k/qGn8RQp+aAjucQN98jpCCxjy8AtGRJ+pNnJ/
HhrJbfAwZisIQYOfFzAlBIM6+XjnMQ0rZTX85eDti4PDDMOh9iFhPQRWDyIEvDSMZA3xzdjaYZEE
bXzsYl1UeCtm8ksZKvG6g9ZjssvQ6wRINthwDakM0FUJ/fOTJ6JERn+4xNbOtbPFQEbpyu7Syq6s
LIZdVNbbSveWS/fNGK8ANfdR9hfXymuF5IwtufW1IWW3sBKYXChYagkIlCty6yPFW1IfiWVRfdvL
mCV831gO2FkCeCmA5YvORZcuOMoJNI6v11smxTsiBEu27S/mk+X9XAooNoL83Q1wCna2pIvZdRXV
3NJJZUFjUYX8Jn9x3FcHR3/PBgAf22+huUvHRTa6xXZldBdCdtpkKj9CToWfkaFfMBcDSD6fLimh
cjccTeaCo1rC3TS356JhrdvZdPjw4NXzztuDfxiRgpwmpUmwOasaTT4eaUp4kmYDl/Tx9KPfH7G6
hAdErPRobaPVF3RONG6DqPSBNWthiyBVnwwSc3VSlUBz7rBl/Oc/iQ9ilTK+/OpkvJRDsTJnV82c
PJVNzeaOsW8VrU8EIRtADNsSTsWKheIc5Bqkrp2ULQpfrWSGqte9XuDbS81QBDBmgXLlifYr7SBb
1w7J+OSQ9clUVqlrBzQFVCDQfR6oiVU2XqPFRFibhLCx+51cMBalfuQTmUOpsWuqumEegmSk8diS
2lAOACcLF9kGoCNKl9cdNhulhjTBgozHB7xBz0fV2xfHBBeLuT/XPEX58HZIW1YYD0xN2Md22MXv
yp/1Q4u2AGvqdFCDZzfhGZ3Xz3l874SgSh3lsyFfKA182I4L6Av6oMvCqKm02ObERjCkLzCw4Dro
LciJHLEGJMsSW9jYtTVAKXGcYaLQzRMp00TZeEsmajGKbpA4CJ9PUAUdCw1FX/5DdlOPH5VfO/Kg
HOAHsJh0yJZ5MP2rk5YuxbukrPelHEtnCqQ5wqiqFbP4pw6rVzhR1vH+NBij9UEcuRYeMbOnkfLw
2VYuPi2C7jrAzOdkPEWzWUu6AKEbvvpiooIrAKMyi+ot3lBwKl4jcTJ+Oi3hP9et1DgSLd3hUTaD
yjkmaWmgFmN5Up3y+pZDYi3+8OeXL1E4w90OxKSvzrILjnfEwQUurTh4Sy/59kic2tB9dTpwBALo
2i34i5fM4e/uLjmAPXgw4mMz+COW5Hh4gkda8OJ0Cs+tzELBtV7sWpT7GJ19HSFNUrdQgC5Fe93k
1Q0k2S0zCT0enRhT0CbRPYddahJnsDCPNLoRGyYRFNbRTsp8tvE+DjNPzLBXEqOqtWbaWMPGN2qD
TKLCdqkzLOmvbZiJcyegVXyUYGhL3EQLirIuEAZIE4I4A4kMSuwAwtq2RJ/IyQFJfcyuQE29hPGX
tbsDbLg0YbbTlyCM/kTaiJIcAq0lQFQPxUk/7JHxqWBlRO1o9vCK2Ag2yLeITod8jI1DfRJZkzrf
Pf/+4OeX755mom+EAJ3rQzOxIxmTxUlkBkK/zDkvF/VoHPpJZXA9nVEXnx3heTn085Hxv0Rf/mM4
Ncf2PAwLg5u1S/5giDoX/hxd7gXyMaWP+eWwS8IsPD48aWV3pzugbxpBnMELJIezgL5oBIw/4OaR
VcTJKv7W9+6IjrDhz7fGIfzZ2RE7N+OAlRBCHLHmHfznnvxnHv0DQHX2/wCGPjqRzRArgQHTm24L
/Xaij4JMtMiLJ/UauQJMQPT+dIovrmNvrgVFifFvVg3pEuIhmVlIiTV5gZVsb1mRx1XEw+ioRJ4H
OmWHZSJa2QdZ/rpY3om5uYbkvhB/g+4KMAsV/oO/qrYt7kLAlFSEJxP+hSHzn2vx+vjQ2DVsUUI+
I2aox2v1PLygNRA6hOD3mf2+PvwW9uezo6cmynTdAffIwONtOttG3gmQFci7RrRHgMKINdnn+Vmf
xJE+45oVrbsm/2D0h8PXPx68Pfj7QQoBxPrD9rYoUGyaNpNbAM36S/i3TH7J9KRcBNBVhb0ESsxa
5MS/FE+ykvgVVeQXuosBLpKhuugmu8izeied5A5GnYt1LN6pTE+J24zyoxEfp5ceJ29Dcnok5aZJ
DJdPCnnj/dmzoBp0CIajYDg6DOfucCM5a9XcWUNXgdSsoczsC/b9RU+hS4VdVdjVC7ufA3MRchHt
y2x1RC2OVGsjvaWR3oow9yxpgkAeOw32ItMJrUUAhZQCyjEez0R+/sy8Ytqy30X5jNzKtevn2YT0
ezxb0USl7mQyMo5+wk4wKqKComMmqGCWzmtt167UHSlEyXBFSrwlzEQcB5gaFJa8rGUzn+mi1YFG
Ol3P1AWJaAVKcWE4ToaPfrp5kzdpL2cObzX67JFrN2lWmwnVsRv14pZdWKtN0nAfISDeTYzMH7Ns
oCKwwhKvPOWH1c16K6yetUa9a/uNctl2vH5g+9ImisbPTGhpQ6j6grZQp16qGTvwL97uMSL70FdG
0ipE8hs6H6B5yMiyGRkf0wYpNLpupV/z9SKo8pURjBcXX4HIgb2xa16pbuzYtRr8ifVH09Gk0UP4
YrMK7aS8RjFUAuhqw38HoLWMgrFFjWUBZK0/0+k0qc4tZm2kq1le0aWv0jEC9Ztt2J8OIZ/0tgfl
atEZjofzJXeXl19tzm5RXhr+arewY+pKMSvNsEAYLE2Lm7dOLaa34hcac/abiZvnsBNgtY0He3tK
p6TTJKmo//35PztHL/7vcwyAYeztVasOFUbq8LWcMBAPLIky9X1CmYZdgDI3X2FoO1J90dByEfSH
wMZa8EFoCFxFV0pZI8X4FGRgY1sRG4noO2Di7gMdWnSvMRbRJEIZ2S3WlFa+IJ5sxNQXxvhb1tVg
o5nVFevWfTFoFTsddPEFotuRFybMRxLysTTwVU5OSnYJr12uWiW41ioRVuzXS+hob+/vl7z9T4QY
xX3rAFZDi8dOHeTOSsml4Xw/vP578MHMmrVogrPn72Pu4XFmUBHDzPM7IufAhOlP8xwSh7xJ7yF2
qck0/AGSD9FPx++dL40rQv6O6mokuRHjDaHcOwOaVU4x+dtT6p0VKXUyPo5WSPbm1rQ76owiNOZ2
bzQYy8tGOabF6Nq13ob+bAmLY5JOoRFEzg+a3DKKoMVDFckskSB2sZt8caKDY1mdfGQ2xmYbDazM
WpEsyEacFQqySSdWsOi+huy0HAYpVPowl17gKN7yOfc4UM7iY7h/vDh0HSSi8oQNt+B1B4ZF9xbN
aclAaccC4d7cNqegpj8xOuJKI1Ci0WjSM008xzV9y4I/WMb4W8VoBrPZeAKykWjSyIgVMwuAlOCZ
NRolaYOHkxEfzUp+sm+YZ8Fo1PPn/2YhE6cNiA666QsXTfW6c4kRKBbT0xnQgqa8jRASOfHKZb5v
zIfo0GAJYJNRoTu5DORb1yrTgfPvky5eRkj2ZjrEs1iUq8IJdRoIywc6cl+ETMj42iLZ0fFg2KCb
D3RADsDLkaX2iY1HEjx2vKcsbzCEMvqCqAitlghcdMcB+oYjoeZSPaxYJa2RStSIE6OEpPaqwDuk
lszPZp1hPxIiI3GNb+QJCjoHufoScGDXaQlNl37jC0vF0WRCgnv0NJjDd3NL9WkL5BeGYAakIwZ0
V+6J8bjyGB1Q1E/7MevdwbENMtnf+MMuFWsCH+aMJ9wcjQYG/4QgUzTpvxmiWzbLHUo4aUWD6XQw
MJHPsdFGk9PTAIMGA2gxMPHq6ye0JS0UQv+Iyol3LcOfTuGl+fL1D50Xh9+/LhlbHLJAAH/Y1wXV
h6FhphbtYf9haG2V1BLAq78ZW4AYW9B5+OvAN1G2pA8RXtP6kitrNMNYCacZJ0jEhYB+RkeU3y9G
o13aC+RcQGdj7HMBXLM/7CO6Rr4XAwyEGh0VJs//LEP4dShHC7wO6zp8viQYNN8CpMOmYcgO5XgW
F/gzPAoF2YFaQz8Xf6Z7/nK4Ar6OKy8JGeGiezGc48EGe0+zBHJ1hh752DZeLzeu/ND49okG5HGo
Pmp+JYg4ysMiEMEQnGptVwYIpJ2Owax4KNgGTRV0MqCjyd/5Upi5NZpckUPJsAda44ctcYlYCjg8
v9F3eQ4KmEN9xbEv5pHvNJMqao+d/R3H4ymldit4mQK0/Uq5UqmUDHm46V8EYiZhW6DYxjOEHiZA
2L6HYn60xkCxu+gJHglN2Eca8BCvuOGlb3FtSlw4QyXdgpbI11v0WLlEk6u7RmLJwVxo9tptJzqH
Up7+6miXnARoDOhOJK+G8NVl9NnBcajT75bqF150mcBMgJhooQ8OXxW30eQT79JFEMzDGE5VsBAM
lI6H0RHB7E/Y/YjwSwTs2FWw1FgUjgn3oWg0tFXw5NwMzyYLEHX5ZvoZUIhg3NQD7JFHOTcE+0GE
ziDCD8PAXh+fxG/CSuZFoRPMEeA/9AQ5qw8kgXpTh5lApwjgzDAfsMrSX0gj3UKCAPgdwnoVd93Y
xpclLesH2RHo9hKx1jN/NEh9lnek0byVkGg1KTdqQ069eoMT1oH5LAmG5LhxdqModAQX7y+j+4gk
0l/DG2ATCalFSLjb1qPzHkZlLEkXRc0IAKJWw8KtOfx3MBnIw02LDiKiZmRkHclxCL4fmjXPUr06
nXLkBjy2dPkGdm5UBw0EiMjZgY80uRK7T3OZ7n665/oFYxQqk8tX8xJF5Am5FNiN2Cc6JE8J6t24
lK5dkY9fkjZhNdezBOBYu4u8Y9vsrqcuSmvSetaX3EvU2AshmSf1QIv3Bsd06qUvViMa0p6tn6Cw
IJE6eYg8mgDBGlNY0/DDuNfx+/0O0OKOUO95b14Mwwu8f6V8EzTp4h8Hbw9fHP5QErbOJhEKnZH3
h6F/Ogt0Dkokif1MH44WSNsH/gy9LpmJIg1djKl2gJG9xsLfQeG8CIgc86eqZ7lTqUkYnhjfCiIL
z5bcPwQqVuppRqmKbFCrJWK2p9wZQZL5EXjuhT/+IH1f5xMeq+4DK67E9fiCz1DJZcNQumRCERYJ
ojsCzeju1MHbV+L+lHngensHbnXvoOrC//CvXYF/HODAf599mBhHwxGsDF78JUaie4yyiytKBKMJ
ec8yCadmTXmd29h1HxoU6tiAJiwZYukDahfMg7ItL63YtUAa6QJvtGrOkjzAf4jLX9qlSa6ZXcf4
LugNMSJc2q4SMT3QYGd4LtebLpR/qnbqBm0kXUwnSbdTNP3QO0H2JYM57QzHtAjHGF33pBUrQNQV
SlxMR/yZzFogLyQL6yEioPsd6OhwPJiYgtV8/+Llc2B/gNeDCbBpc2sP4yLviVKwJ7ZmW2qbfz2Q
qEqhNZA8oEnpGETGkxaxWKjHSoQWehm6iGc+JRYkaeMQvzvzL4MO7igRX45+T+VvbIG9qc0BbJPQ
HJFVSBB9/AEYMpBeFcTetUYXar/RucxA1N4SQZ9hPzdB74DhPbq0SE8i7Y06D2BUzxJd4jST6lQt
DvrZm59prAGe0wbYQOX64TU2sYiaEJOx0NrAsHrLIdPcZYIUsypBTuMgERqOi3QmkBTw+VsDcQR/
iU7IJ0m0HwBxid+ebKo7vvlEALf3/yz8EcZVZIqwxSRhS9wvFqEc/Bln0IUdKaAY0A6p+5eSeCs4
NLrx4qKLoqZ5NPan/Zl/ClSi4VZxOhoVYJYNTzwDe2tUxXNVuCk/eBBtJBg9nbjzMsCUXHs2qeE8
ifiiX3FQEddfuMkXXvJFNfHCqyVeNCp8APzgAbzXmq8mm4fxxKs2ks3jyER0f7H/5agkXbDwbUvS
g9RXfMv18/AcP36UvK+HJNscJExogCHqymlTLGzk1UpqDrAjpNxM0dM3CpRTdAUdCfUrwnylX0TU
UBeGS+xei/FkRDQRdbe+pIKEoNYWXM9n8jJ9CFrAK8lfoCdHjb0jp9IUt3Cjq+yg2cNiuM3KdQUR
KmR1FiHMLHlr/hq0elDYSgZdnN51y+Vd7yEMo2GEVwHe48IIADuVcvUh9HE8GYaBlWrH09oBZD2y
K1aT4e0APACHXBNflIyderm8L15A02YX+Bu3JHNwpaBXNegwXzBSBb2hA2sZ0ZX9Gtbx7CaicVcV
91TZVCOu1giIwUf7qUqi+6v0XXWjqnXDlxODV4IIGMEP3gNRIPIAi3EWgJLcnw0H8xZa2UQYf3G9
B4snG3C1BvZLxg/+yL/+YBx43A6trDBE4s8d28F1vAzF0OrlhhgO4UJLH4xhRxFFnhIS0L8ym6Ph
gLwzHwbibhDIXxOQfUCI4Tk4mhRHVKA9JBGwVRwBgWUYbpvu4Ks9VrWULSbjNn6lB5umF0znWtiG
phiiU3Fqu3ZlF1QuMRtNxIEdp1x5WEKU27HLTrlsA/KWEL9hA+w/ZOsBIhf8xA8H9YZ8/NXGJ5te
VkFUKNcflg2zDZ302NZLYUp3qWsXAYjIJRQa54aLzhkPo7ABOOAyz2E7O4YDDhyUzEt29G5yf5yy
swf/gKjJWAmbBO333Ks692qPurvLvZSrQy29gqHCmHedMuzO3SpghYjOKax/2AQtAsbLEzEkysbB
SB4BXmDWHrZkUVgH9MlhzhkJ2rS4wq6EsnAdeKSMaCGiEBsmKG2079A0DsSqHLnjP8FYjtLAFowv
h7PJGEUSghiFjWAjPVFaVG9QqE3hEyCQFl1Cjz/xpI4DyQnyEKfbhsmxKGAecJHtGhpwYIV5caMA
NJU9b6+xR9FiaUJw9VwnHsRU4avFUoQhfdBo5bW+NrWu2rUSKexewzARvycUWvbaofCFNtACt4pK
t/4R0dxS10dwkFHkDT68ZXojUS0EqtQ7i9I4kKRNSs9jafPCiLOhhPhOI1YcnGvCVx3Hc4pfhMDV
xUgOs4uHIqoO9DScXAi1zvTZ0seAMBZvaPyvU/aMH9owHmVbBuIj+SSoBqNRaFCJ6dkEuglrK29W
Hrx8KW+XHhnmsxewKSl8D57KLa538boJniyHGMYKHnZlPy3uAFvzeIsqzU5d3sXIY2om96LnVwdv
9J929OP123fCND4MJ3jVMH2irR3noLPg5NwkY8M1qzgJP0htdJGifU0O2w2S6+jZs/ej54arnut4
E07+cLxaXf9R1arXtSoNT/hLUpk9+rpH75t0/iVw1vCH4sqJ8vOPdQ+E7Bs0rX643r6tfkSQonfR
wKLxRtWjFiL4DfUUzZYdAbRrEURHm86oQFTNjeBXIwi1qH1tvPtaNa1hRwPs6r2IhuM42qxVa9pz
BMfRpsmtRt3S0cNt1JeiCh4XRc/a8Ly6Nr6K9uxqg9WmuxaNq16P+iYUA37er2nPUX/29XnwKtoE
efo6eVrTjqetletpk1StVrzsjWDbNW1VHeiZttyep+EBDECbxn23qg3Oruzv67urVq1VNDyFvmgr
7O7XanVH2sfiHjwczYJJd7S1mjFq82QLlaQm6kJPDkvlcnkLj9qvYxo8ciHSu3w65I5ZRkrGIdBj
BVGEKADOYGFkAqbgFKdpQEcibH/7MAUSHJRPy/GugFQKQu8TXIYSCtYV9wlNvBDGnl9/GE9CY7/h
VNhgpgnN2EVNu0BZY0wXYT+oO3/YNB7/QeMgPGNwPBRjVQfKxs9jjoYuGBvdPj8dc1BSJrZ6NNFg
dOFPO3O0ZQBBH5cMNkHVTti+w08ACh9axkfNEBWvH/sJNUHHFCapRMGLlnFRHsfjueadsPOEssFK
GI/omH2b/kUw36Kln60cAgheVyN+gUFtYazzyciEZXpEuWaFHw+ZUbAoWrgfNx8Dr5sF/jlfksW6
Xa0ulAK5rhDCkzSEy3wIlQhCjMtd0mHNRZlWAAZ3Is/lfZwyWg39bRff4sroLy9pdnd2NHOR6mUp
1suAHAyoZwkz9QVvw9RJGy+hKeyC8bMtXsfkUkfRZWN4Idjns50d20bb9HA+9EfDUJhmS8KmvRv6
A3E5Rhnsz9neeA7rDsOEh50dS44zZj15Iufx/ARRJWY7eSJn8zwy1fNMntNhlX5e8DF+Kz89Ix3o
GxphE9OCv1B1zLhX28qjbwXGPe1YIjFM1N0t0ZSZGCZZP9DbpGI0gfe1YjbJFBw2naVAgHot4Vfk
wkXaLJvkbgDUl0DdJNAq2R96rEqC1mVXWHW1bt5YVza2v9+KN1ZrRnEME/qm1proabVlrP8f36tJ
hEvUNHVuZm9bU4ObBqmykZuKfncdrz9bAE34ojI4LfS0YeK9kLJxlFb3sSHh3iACH6K3mFCkvbKD
2rGLlqua0OtdtgJUUc2u78FPRxgFHKFaN9BcsI8v0caC6rNoA5kZvKiiLQAluWFo9GeT6ZQS8qA1
joIBkSsYqTkYswVdbZPpK8py1XEJ/iOkPMr6KGYN9Oxd0H/5mCBD4xWGEFbm3aZ0s+O13iEp0AQx
Dx1cQqnyg2aL/spsuu6B3ndq2HUxMPMK1Tfq9C4RAdSc0ERgkbTYDXyQFpRaDwIbBbqk6XBppnhe
bX36DJNtM7vPoB1mDjKdi2jdUyDPfDx0m5zTRNJNd1MAdyKQDdGOjXYRkg9AqkXTqRAtmvi7LGZ2
xa30dYIYwGjlGuhbl2k34imKlIiHsH9NTeaxKFu0KIcHQCihTYPZQOCqvWvDMuFc2iDiGuc/7oUl
/GSLaaEYwviqtl+hYAmzhci9NyXvFFRkn7I8a7sVBmCYO7ZXrjyEtu06UC0Jw94HTUuH0SIRWS41
pxSwHa8Bw1iEqMtjxGxQkkn+U8fSeOTB4RYYuZtGreyBrgP9qJUboK+8gj6UdZvrHmyic1xyWAfZ
2gDdyfcMbBT+qHncrZbLMCsPsSVyqHlNxsKD+vXerwLH8XhW6eYfZCCt+NLUUO1vonksWo19XAw1
66C9RgvDC1DznGgy6xVbTiZSCAzsL+dEDEHNTL1cqVeoZtkG9euVWAIgGtYKWGdmsQvUFDIpu8RH
7KREyLgFtmnQ1FJSU6ukJSGi7I6axQqtW3sc3VfY21T2IkCAhmG+chh7FSHNx2EQbJC2wByQogbq
1n65ij8BmTzjApgMLNawN+djdMdp2PjRAfSMIaRoSaI2LJdbIzCOs+8pPN4HnMaWKqDRqSVCEoM3
jinpE4ZpoQhcuknMMFHxpS6KYAfQFKotFto7T8l0JX3ThPLyymlpB/P5qJcjqWTyZxJSBH3HNZKr
CFoc+xjgjjDp7moT9rQe2tmOzxalxZpNxnPpqqnWr5S63FoW44V1fYXnEhQIHsm6Tp+avHr7jaqY
V8d16xEJctxGNgmycFY1UmKDCg1s2K1JMLDgERjbdWNgRG80JLFKIu0oLiY6dQviIIUVSUOI5iKz
5cMVE9vlKLkcE5bDi8GcVvm3joey7y11agDrRXPvj/sxjEfegwIKOX9UdxsP8WzQtoFImKAs7y5k
2lMEQhHK95RwQkFqVLYtbAHJYEi1b4s7iCFJ3InYkVfZrwH+ULwiQovupP8BNaAwHv1dv4oT3/6I
JhFqyClXOx4N+KTnAw7vS77lAAuL1tlbyrEqQHFlVTvJ8oBdOXEAJsz9ILgKZjo1juiwpGJI/maT
yQWwI9jqzJfsuuBLohF1rIrThtta5mcT+74pMJB9f2ScRfeJjf7rQGpe2t8hOhEhZUrn2BHd0vBH
CXcY3Es4Fw3QRdXoIioHUShtOvGxMf5SsJjPfIyybrMzs7yIxSXqTTy+rS5hLitgEOJImoe4gL+v
QLShvSAjTjNLQbst9AoDsgtpQJsicbUXT0qcyu4F+jqllkjMi0IiDK/ukg0SJhCesAHg2vvAe4Aq
18puzeXlQ4Of4Kt4zmWVmLW/qlrAdJ3KPnNfB9DJpIM6S64znlXguTUeyeI5Jkpq5UoFDdnwF60p
PgW5wl25TErkKc1SO51Mfg38ycrcrnE/kx9wbpm/iAQiuhmPvCww4zdatli+0R1OmpF/GcX4H/BJ
KY1dlBbec4CFCILuJqLXnHH4+l2MmRkmqCThAggGnaqQ9THoW+yPUuG+Oo0K99fEcPmSp3zXcKuw
JFjO4XIusBBZDhYZSng05dfXopzH5TytXI3KVWW54qWwpbMPf07MPPRXKdwN5rC6Ip0q7STF/MLS
XrL0x4ygTzIINRqNxHYTqn8UdL7Jx6I3jzUfP2+5m3s+R89fRvd8diPXTzJCBnzJ2khaH6+zrI8V
AEOOd2STg9ox+9817A1xmQhNedct4yNZ8WR30SwkJxp+t5ZZjMSwcPRJSxxWEn25iMG9aBmpoE3R
FVpauEdPjP+lW+cqOFfMFKHFwhNknI8wM7NTxiOciOAS5O5uQQ9b6aMz6IB29yfjOAA5Eou8TIuF
Ly25eyYcaENxJQXt+iAysY1+Jg8qhPanTnizgJnozzxkV12EgnR7jw/z9hjengCn0rn+ql2WGyLZ
KUUfKpjJryVu3oEkhQoZ2f0TvMgjhmSYdLjg7CJVLYmxgNb59zbxYs4mmmS4aVbEvh26FhhxG8cV
woJbqxC3KbE6/8pDLlNxPaHj2ZUY+6nUbfHBqfANxKPG4xBkCD7vcB3RR4skSCV/ZXjoCmXU5L98
mDHFnDF9a8nJ8bVr3ullv1/v+K5ffFML7Ja3/PKu9c1jN/rmsNUrgurPxYFKjmX5QUQK2CuWvJQ7
MEQ0XUfnEfmupSuIU08l60+8/1ayfuq/re9q7dRhLkcuN3f8di06VDQ5BtkKWxpriG2NcnWJ9+SE
7GBoaQEo0Z7gHfC/bhXREuQFxMwyy+NCCFlwCwQEw7mjyo8oimUeh5GSIcJMUkRnIIMU9BI7rja/
pza/TNipEQBPEIDE5tdd++hosWslzgklKZDWDdiK0Kvu8JT7XxY7PCGCwhyVjIbofBgZgkAzNZVp
S2nNs8lVaLH9qFYGlZjJgiNkULIvMSBqzHZqZP+xXa9CBmTbqYsXFYz5QVSE7JZ4ymlUyw0yNFXL
dZuUQ9I/0N6VSxOWbX9vyfaXvvex+yz0jwizIg87osW5LpebWhQ89vFh5INVePbmZ5gIjBXRGy1C
Un8xqpcVBdFah9p4d0ZtUtKKBMJAbf59LYCKn78y0ABTfMaFGzE7JNqAhGaiEd3RD0cjAUdKM452
GCkpnJV10VjtkeKNLjc37VDFbnFnE7pvReRMtOYUtla5fjgaXRc1OZHLy9HactvHW884P1acxEv/
nGjsd0buVybs0UzMKddris7XOO6jSev79CkdZWKMMQtxCq+dF3EXGRWsmIWY653YoWf9Ghqnl6Nx
OhZegmTOwzuaFKtXVTrsiqkLhdyI0aUK6II5J5oc2DElECJeKDZhSYwl5JH5MmGCW4avPMVKSPNF
9iZyBiyma9UiumasQNVuQIyqETGq/In0hHw+cHuJvthxulKwyavRJs9atfgmz9rfGTv7a2pSoIu6
Z7H6NjaW7NxbbFSjCJHl/T1x+oGSBA5WElZ1/A3dRwUcValSSiAvTF186bgdXAc9DsdQJO4M+RHE
ipy70bHoFQpbv+ZXsZAV9grBKnBpcdriYStI8nnYz969D/t68Ir4opTkGLD/NM0fM/1CqNT/3921
/7aRHOmfeX/FrIF1SHFEzZOUqJUWl1w2OcTQBmcDCSAYhB60pSxFyqJkKzCUv/3q0Y/qmeohtWs7
h/MPttnv6a6uru6u/j7yDME3mjNcllq9seP6QHli2JPIJtT5R85ZKHj1l9LjMGgLb5oxqQE0i64H
bih0+RIGv3hlZYVLPKjEsvQ9OEX7bW7HW8/Q/T8N8p8QhAJU4h2eL4XkDmTxN4KZRivXvX5D52hH
BcymWahIF80N4mJbNUmtNppyodhtubfb2Dw7Cthstt8z4oMU0CB2DDEE27tjnIA4HExtLLDJZzew
j9gD3yXSIbzEf8MJaWdgH4xkOwe/X2uzEHKkjQ/r8+d6n1b72/uZ2hDj0esSoD73h294UIC9gg/5
eXaTDx93LvpT/5i8QBAarhDmyriuyzHj1Qzfr+5Xw8uHW0xg4/ESIZPxZ3c360KmKKp6Mm6myGWK
/fygEAmaxZsovIMY2s2nTFNmk0KmwaOsoAFIxcLxzSia/j6rjEJPJI4xzihBvgJL7HMvMQa2/E0g
upyZUQoKz9aGCD8+/MXA/HbxA1sNO4hTKfgCZYhuYi9E5IGPLChyeH4v48Es8/GNKPPRYWidiwz0
yqVVZ1k36pSR+UEzv4y1YxApuHB5wzLHIlcQYRqLhAdD4imUXRPGyah9HyWDfV+VQZe44Lwa4hl9
XgXfZAtrRpS+J4JGu2AZ6j893zcAUCkvmIFtQ5P0sHlwzEpDakRNCbbcMq3+M2WHC53ALfbuoAqK
Q+hbTSv1/WPCdg7FECH6Dv7ND+xNYz2IzM3Z44y04mHDiicAR7AqkIddpKe0M8PhEGLZvL49uzBJ
9y0ozgzB9ETYeiWDqMQ/I5CF+L3zkbwCJG+TReQLOFIsV0grCHlCBGNK8OMxaHYI8XJoKWQQ8ekj
8o59nBGG0mESpW+yyDuHloHJo34iJd3eY7n3WO0hH11grEhT0HF1p57cSCeIR3eHeeIRnAcKxw5I
GNt7JyBiwYLvESJms7P7+7vr84f7+WzW7y9XbFPDstREeyCJ7+tStnPhTOqGqCG65O4xCZ3p7VB0
OD6QpAbYEckEJ2Px0IVNFMTC51sjxnC5+uSr4K5BfCLyjG7w/pz8nWNo1f+R/rdLdqjdy/PjcHPh
jsRRc4SIya2DydndHUIa4oEsVA7KgU0+DfYIBvXV6cnf356q0EoB1FGIlsS5LGSS+9XCRjLdhZLN
iQw2kgdX4unCkTmSCTQEwwBVYnEITumml6uzM4PpMSK0aiH99yVL28Aaxk0CJ6jo1Rtq9CuyapN+
K83gM4qAwDF1ZGPy/wjreYGcY+Yf/tkC6No9djeGTy2Om9ygzr+SJDcWaAoHc2GoJYL2bIs8ZUvi
4RJFRWCoeq+Y9kjtkaA5bpgbATiOC0cZJP8vIlrNCTvoScxLmoY8Yqd5/TaY+h+vOJzluokUfMvD
rAPqLm+dEKgkAG44kivDDdVCoPp4RZQYSxNvGopB2H58Uf/w/ur24Z7mvgHKWs/v+x+vUsSdMcP1
8crJNBYw9QhR765BpCHR3Tr5dAfqnM9tGVeOrhcYeC4bjcaEeZpA0hXL/OWK5WgHulYsuLaVM8bd
8k08jJIhBGJppcl9qsEbIy3pmbl6fYFhN+i/dMlPc9gWDnjOyYYsrLeFOwp2qvN15inTHJomJQ8o
3H6AwYS9VR9V6w/m0Sj98JRHmdxm8S+/yeLfZotlIs1j1n6L0EuUZx+52vwTOqYVlUseIrWEVp1h
/jqaP8jxI/UR2H6D4/4VqCNYrZe3Vq7Kvcpy91hIgPU8eFjHyJTXxEyGAhSKwxlJDkoE/s8IBfzX
ywU9AoPpAIFvEXENhoAWWBuvSgRJTVQkoCgWJj/dCaSM53qPwZVWvziPEAGgaGAT20pOCmugTtGo
2D22UIjiS1Kl7/EJwcA2Aj4cG2HOnr5b3d7PGMZttlh9cvRJDp7y9my9nl+mAgSToY49CObUAFuC
AfiJ8CoZzhQvWQ1wUK/3/vYhPJ+Aj7GHDC8Y1dQXS0XZTyMsTUQGk8hzLwxDXK/XhYIHWWeYFVHw
7OfjZAW1/WCH6on/sfjbu8cf2d0busjA49KHT10X49WtW7nsQLvieVjI5OHdxHo4PAyq4BTM/oHr
st0bpOjxPBCSsjTHj+0icRHSCiWbjEq1u4sUL4Ing2hifIRYOhDGplLsnS9n5Ek0I4nkEZmRjS56
KpRE/GWKC/uEm36qfw2tVq43dwayYwanJz+f/OGPs59/emMnksdOMwPoriMST3mAZE8ghX1GbEJE
yYFY4YYi2M/i4yMRDI1wm8IUD/4Yecq/5BSz/6i5NNE0g6nlAbdRK/ocL5PssfzpJ4Ifs5eLPehB
NNdX7y7P/tl/yRZ7SgCipi+JHcm2r88JRrg7m19AN+KcMjs1EzggF3j6g1/sMzyoOR4oCx1G0R8D
teW/mNwLDQBP/zscS6IMoKs/O6HfjkzQQH1VHgJHuAs+xKc4ypO+p+g6W6Bfd8H03/zCgI5eUuvt
8R7+vWXUavJQ7Es2dWbwgY2hITYHWw1Z19H3wxbkn8IRHuHcepDY93K4rSEwXGiE2KYiDslAe9GN
0J9U0uemDS+2iodJK1PyWh4rwLzkE4p3+JUiBjasv5jddfs9LNZ9cW7wam/D/WizeTsfWuayiBzc
HnY0H3J+2D32XxHb69JdE64h5uialmb3KeI1MZT2enSxvMdVkl4Vmzflbo96fcl1vh6d/wKJ8Klw
owuZ4nZtk9HPYcInUYHljVXELVrHY8q9Abbs9fqqv041MzrYAYhX5VfGlLDbdVphoVU0lnaWNyyL
YOMujYu1ieCpr9sUv8KkCOrbZFVMeLODkMpeA3WaD6wyvtZ6/8zl3rBFft5+kf//ubw3xvz//gpv
5wwfNxhNkjdXfLfjzmvaaVuQ5iU+54h8s51VrC5Q3SJoQ9PaxwIjM1FqTFzm+i9R7aQJivbS1IKt
E5rNasH25tY0wd7ueePDRMAI+vXRHJlGjRTchW1ak4O+1I2U4RAqx9WGjJSGjaKfKiabLJdvbbgE
nyluLjA4hrKBI+o9eoQPIvb9lBAz8Wy6oH/deyQ8k7bsWtI9Y/uzZax4frnpcBl5CGFzdiIo451I
pMlf/qYR1OEBKp9PNS+XG0sazJsmID4GdSHiQxBD4kOLdpI+NKB1nodA6RX+TUlMZHvtZqx80QSL
jUynUpILgDwnPH04ZDlsUcg/vMNUWJqpV2vZYdw6+uBshJcfpI3wgReBDyO0gcAA+jAypkbLlmJ7
ZNCnpphG4GElZKEp3T70V07eNh9tRY2gkbOBFlbjoZAeJdSDEEqdcohaje8gTEMX1E55Bss5f+NB
LlfTeYT7W/X46Muo8RFMpEWoxEWqu4elSRPY3GmCctJUIUcMvP+kUSVRqtVSOCZZ7BoPTCQK2uql
FKgC9IBpabIOXxj8WXT5MBt/tu38Uho1Hxvz8Fd6q0zlrvD7S3Ia23YfKNxXwkalLb0Z3mq3P8Hi
ENEtdxwr0Y8nfmjgmZg8yWdWljVNcD3SRgn0DjOPYXmBw1prm5UqN9Zpx431QLKZUjbYgf/3n07o
aoyZX3Bqn5Z4UUGMu3mGhKXjg/0WYekXaSsxbdoJHyoEvJgDAfkMsvN0KFK9R6e7a+N6vduLXE6n
+D/yXkVGHf0GtJHQ2imcIeldrh4QnQaMCXQ1XC1u154YtHEDD40JliKmsAt1oyH7LAqkCx5O8upr
9ajWQMvNCQ0VrICaiVAWh25QWvfT1OPNm9L2lWfi7zxBqQ8G2v2qcrXayiauSundvAXf2+LeNGlV
OH/cpqH06SF/DkrlrMoPJtlpaSTy8d0lPhfGVzXZY1Y/maEt95GfelKMv9rQ2lXUbflE69KEaVsb
aXBM7a7NssTRVrEayGlleeOOGklhDTgMSfGQg+dIEP0J/UrkfrJUeZZRU+dlT8Q1TLt8XrL7ZQFD
h5YhqXD/Ewq+xBOfPrIRY8At7PSvl+/7BdETYwj5oKLfK7swclYcRPxjViJL0zfBNajxcfVb9uJk
euaiHtMAVnWaZ19N3YW84E0rKDxfYp4gd2awP6He/dN8eTL/9IdXyM7bTN8sz053pnh2k/8seb9Y
ncPUMQtZ8V/speHSI9Lk6f4+u1BEuHydOW4PvyhjS6tsoR2MzMpyJOOosShl9EAQ2cfpmj1Lc5ob
VuPuhCClJiUJxJgFoj5Ii68oEYHFn2MjI44/t4bdaNI1KLo3+F//54+5f5M9V5zAnXMVPcFCHAiY
N6vbOfbLOkFPU0I7e2dgG4xLuMVmSfovrD/qoOXRDTF58PyCAoIXGDFjFtuNxqwpovHgJf9dYLGK
hxdfnJ8YdR6yj+F2gduvEpHBuJpVCaVLpSUTaQbJtLu8YovyRBoxKdpukQIOs2Gpay8lrBy/RIdP
9PzC+5/PBinkjebtvyCmGTDJrYeePeZI3j0sCSqHHcKIiPF67UP7htXSvE9g8k6C8CAgNwuwfs2S
ew4it2C67ss5wSy5dwnzx7OL+8U/DbRwkJhApSx2h366ckGLO09V+/XCrBZ2dOqtovC2VGhrt0bT
MSXNYDxEpzNUr9m6mJYts3rTiGuT8DljNq4Ver1AuXp33V4Pj1lS8QAPtsMg6E/+IgO9BhyFUfCA
x9z243NbVAvm8dyaqG/M6zp8gicNNJjLyK7G8GUNAgBWT44YxjgMGB6APgkit4PUDr4Mm7IGYoAe
Mhebr8GpfhQd+RR8mpSIFlEbn0WLVePeDDpfBT9H8M0fqqvwdZWVk5oft/tdt/MT/YEdcbwHBiQ+
7r+8MNtNieniH03HK6qeU1EVqcg6lxNOWaymIuUESk2MU+5r6v6esut7yud8j1ZRR/O3LTgs1V9w
t5ZS+m73Kl9HknWiXiJMIUL/sYwZiTKSiywFHd2+X+ndjjDvrXaLBlPp1X7ZUTjCrCplE8j+5qLz
g+lzRBWfY2uVodPYNoK6pQRtW80z5We7Ym2Zrc4qOwe51Me43DTETZkUD+/tLYRTtkx/zJRbYN/f
GBdM5+lg99EIModAOIi/u/iEvtqlIrXoLDjtnMZ1ZLbV+jC0pWsy7RrkiT4ak42lm3VpysP+Odlw
ipmIt3VoX6K6/I5vvWInl55HtXV4yQ/pLLZyiKfCMCYPaIxTukw+euWHNlZYWx+edcsJZ8N3a4jP
dRg4Rl2MnMOyh78yB5fmENpCUe1O+IC9sQZ3ePGYwdx1YynvtRqt5HlCrBNTZS5QxLGaiX1fpy0t
0RY/SujFgiZ9JJVeFZNkKO3jiEgm4t3QMlGEnomoO5Q8FK5nIe4PJQuF61mIPETJQuGR3kb2ESUL
hUc6AOlLtO/H8EYWb3oKw061OpoZN4oh8qsoZWGw3m5kBNJkEYK7W8026GZ5hGQbpRHSPPtLkYpI
azgER760qsdbNBiTbWowpolITqULThWVm6oqNbGB4FiGPFcz5HksQ6YKJgTHpmWuTspI+fsHB0py
CI0lH6vJIx0KM05LnpVR/aBrh0hyVf9MYtpnPKmV5BAaSa4O7Tg2suMqU5NH9HRdTbSZXk0iyXOt
7RAaS16oyYturSCM8dDajujmhoGtT8mKCPY6ZyQkeb4G2dc6EEK7P7FUF6Cytfxs0YC6VlVvZEgK
VeEVMX1X1Nq8hNBY8rGaPKboCq3zIDSihMaqlhvHlJyqgvKYCsp1eyVmrJQHqvUV0YZa4phyG09U
/RCb7+p0j81HdTrGFnVVriKdp31gHvlA1capYv2sWrmxhXCsCkjM2lJNrcgIThNlBCPLjZY2Zotq
aWPaV0sbGZBKSxsRi1xLG1MIWtrIaJRa2jKqGO2Os52nvXjRtkxu1J7ix7j2AF6n4MuPTvgINbjd
YfhMc8nET7U8OrCh4Lg0j+vRERXbablEDC7VCfMHHQUgw2lyPZqP+CQBmRLOFu9Xd1DIjSXxcczR
zbsmRyfkr4gQZcKB/vTMIWX+DHBouiWypeS8h/9V2NDOs93BnfXbVJiFoMgsswhFZqbSZSKojKfO
rHTayonkgQxIIQV5ZpFPJBmo4HWsC0EdOSkEkWWel7L+yUQUgfu/TBQoiEJhK17tC6bUcRkUWlaF
aDEmFvSUsLcuK1FUNi4tAn3uYbZDeHPX94/G39iObElHIoFDLsp9NrUnV104Vwa5HcTtYU3XiVhq
B6KioO6py6mbHMFcMlhYdgIZkpucGEA8RUp4u4VEFs+gsKnrUWVIa3JJFoI8NDB8RPJQ1g3ykrIs
CM21zCbjgMFC0NjU2ZhJIsBIHjleoX0iIQ9Ia2BmofhL2gVoVobMUm8M9RKeb13fW6ocR33JV3iW
rsYhgBki7P+s8wxZQoh5OqSxsfwHra7z8PtOQyDqfgeG3zMxlaNwmOXAyg3LvzuQdUJSCyEhcSC2
imGTMGPYJtngOYNMXQhe/hqxvEOWk5DmpBxMRackdTkeYb76oBwZkhwcep6H9aQaZRA5LjGyPxwj
2dleAv9OkD+K9MuwRpI5W4+Z3pCi/F4l3TKImq8PkGQrGxsg4iJ3SMQgEHjW7NgSel9qDGo3Bvx1
5jB/zzXaKEzfxQErn+UyIR8H4zJqUc9ScnJYWx8HyrEeEOkMTH9tvgZzpEFCQ62oq4zHpcpH+5ZS
httZVwWNSl2Vo4NR8goFxVP+WA6L9e3i+n7Kyr0uxmlbluqy3q3Lg1QRqrqEVhNHELQjOWJoBtRP
i/nH+SIlCXXUSBlT2OjUOIeOgYqp9WQXo6vtDTuFnNGd/3o+ChFdafBp1I7F+9auY/i8dQ6f+8P3
fGu/4XAFsIo6NUfy36/FaTs2j/+W+GvMBzcw6Ff+NP7bOxB8Kw+CJPTB8p4ATVeAiC8Akknt0YIQ
cwY4bN795xbLARHecWjoGYG5gLcXDzgyrmp7baCfY1vzQ14KtXcA7h4BZ6O2czcmzqZSnKWPf7Qt
9+YizA1PcFdjAluf33mIYjqGDCytYyhCbYO9UwFDTe0LjGhnFC4j2wyJUsDmr2HbUr99gYjNjdow
wr+qUWgbq1v5cUf3sg0d6Z39LJ6R7HL1wgbCO4YTjXvtuzE8no12COppAoTHs030Tp6oXWwz4T5F
O8aB4I5+LDK1F4usqzNyvS/y7q7Qr/DyuujMVOuZ6o5MhXroVBx0ZCkzdVZkXVkip4gdWVTJ65S7
6NFmRxZd4rrkDbbO6nlrxwSM3id0ZFFVz3iD3vFrgrYgqLVFruvbL4YSRsdCv+HeznbgWOTKPCnT
PE+G+FAAbJuv5cr8TKQkfHARd1kUEFnWKukr+AtkELXCu8CTnPXEC29o8mgGFbkQO4zTRDbtS7do
F1v00rxy0lqTbGPf+ccYwy9THro+JwdgB1cNx3tG2mG7VGJnJQOM/Pwb4Cq26q8WSgU3g1q8LUrF
1wC5amFe/BsAL1id4HPYmcAOeZKdwhsy8/zCCC73vnlzgT/oYVQU8CLR8S5aYBfJllgXpK0O8jRH
Mvssy7+ausKuIAne24M+8d00dVL9BfGjGuBRVoNbb1NuTAeKVGJOOX7v0Blu8MyRea3eIEmTOUJj
efrH6nxtOZxo3444/CBZsB2ToBBpYl3v75A43R5vQKQRUHStP+PrA3K0fyDyzz475FMR6+TsHj/J
ucXegCa1FBW/g9hzem01l13P1RivfqYBgITYhsvVDReLfCzQXDw7fbhFX+1/Vcn59WJxjRShPy8N
TBPCL2GrFpdMVEUHN7iNhP+YWqA5UDuRA16tHu6Y6Xt316Nc7MEvfBW6u7gGlWAm9JL6i3lPR8nv
6ZbEkBZDjVAWdM/DvT3sXNIz0dXy0h75Om5lFNG7M/h66L3gaJOUCdSacK0QfbVarjBannB+a9Cw
ZwJvPBcuDCQ8AhjWRguD6fEf/wvhcrA5fJUFAA==

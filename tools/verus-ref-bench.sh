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
OM1ukTwQm6o6FSvul59d/n2yvLoP08oC0vbFuXLP1DwqeictqQckpLyQ0ysZbJVVRwhAbZDXcBL1
0wn7breMfyLNRAlNJnjZbuMb4beG9IC6Ia81YR5Qsh+B3aRtQuc/US7AlLGvN5mN8fhBOuGpzRCH
Tp7e7Gc6zebp0N3M0m9ySk8zS/9PTun3y6J24/lq3NUiXYhc18jT7eJc7t+Una/byU3gme1e/KuF
/8uxCnZL2GLMANklcyBtMjrvwRR5ZOIlvj8OAqEJYGpKIPR4NqOW7VbTJ0c8+B9OH41tuSDw1wXB
Py38Xw4IfEy/GDeJ+h1hJkk6Sf/XZpi55zHmhSV+kxhllcjG4hxhaSDj7OjsOk/3rE3Ckk3Ckjjp
E9i1SU2SFRVco1N52Q/0/dWwNulI/nxWsUk98qWlHtFo0CrbrHLds+442YhmPHDI6Wq/blcJrFBR
U/5Fuk3l4KCl0+RL8JFlC8uJWz2hNJShAnb07MUvBjqDjnsfysaRPwhUdnY0LDUj89s47cuhdcgn
umoo5WxV7EOlF51mi2mhvioO85oMry8x48oD3TihZlaUQB6dMOEZHgEqlrwsHa0dnSGTTzTCPb6S
6PAVhgu8GoYat5FIS7jJ+fJn5HzhtXel+1tsG1cN05XerdXKXrViPNJTxDySN5SkDdAX15vKRltu
RXHExn6vIrsFbGC1VYVbROwaPR3Ysd0EDbjqpC26fI+nbBK3VJt5lpZw7n8II3tLU1UwMA5i09D9
zxiELXlVjq/+/NP4F2jp6oYb3pxTLnNZl+dU88FlMG5mNa+q/7NVFFDwf1QikoQlDMYdOzjXVyUz
zcg/yfCcomBI2ZqCjmXnJ/mf7Kw82u2TC7Qe9BfT950x3fKoGLs4vuzmLjOxk68jZpUf8EyzDR/L
7tmU8ln+/5DNhUoty7TDdpzsyzLqisxF3r0WnEDuHZn/EXde0vNGvC+aeqHNR+3jvF0mEVFGrZhH
XolmfKORX1mUDyel6DyIpMsbg0jMNRdK/4yg9NFQSYNukq9qxR2Qrc5tclb9JXNWZamnq+SnuvzQ
odPFFbAqL6CM5uFL+7Ov7ceMEDK+ugih9ueKO5OH+hkTUMU1DbtibRJR/RcmokodYqgtsyT6711t
DFYXjULjrxbsVw3cMJI7x8jPs6Z7EKHjgrVJR3UH6agi1cTT/Dwv/dnQH2NkFRi/dtrtRSrI+INS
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
ExRIcuURn72W8c44yCWiD1OFXKFqQnHZxQAWbEbBxHtzzkMTTrgXEmswkJwm2UQB4waU5BYna+UL
HkrukBrceAJyImg6nOIuHo1FRawQQRj4pCpsCs3oO0CMOizA7zBhVjhkJInZBFQ6fwwyGGhgQYai
0X6X5uy35tE3kJFq8qEuHxrI6xNsVM+dWyhu0LViunZeX4vJVjVuWVcsEKvlyl+V60rltiJYTPiK
OrWLOvU+UadOUaeNT9SpW9Rp7xN16hV0an+qNa0Wdfqp1rRW1OmnWtN6Uad3saZLZIJIGujOk9KA
JHtKGoAi+dKALB2TBqDGUmlAdJyUBkR7GdYCrXvd3SODu8OOYT4TcXTU6Wve7pX/IVLt2cCk+O9w
Zpg9YbvjSEIlI/ZbxJDHYE7EpKkKMcZwPvPx4s8uxUNkdweyMFAyWumggdo7xk6dzoYXk11/drF7
AcUxTti1M9B5Yr5tDyZEscSUeS+xrAYDGv4qjyztpj9d/h78O3bvG9hGPreonCCbQJSkkCA22gGK
yrN/dFSHGI2VVpmhCoa7M1+UjJ9ExhzTfEF9uNTHT1ZToHCuhwOW3zYEVaiovSIuFVQSe6Ui9kqF
90pF7JVKtFfyO/pJ64hnKDuTv6bRB71T+Y5c/MQz+vapx2sJMTmInDj+AC9UoF9YGQCsZL20s146
WS+TypT2ycsqX816Wct6WbfYFsIx8MzBvyVCxicVGz+ZCZIvnOQL18pox0uWqiZf1JIvxAg/JrUM
/pzxlkM+sm+c0kCW7kO8wHtbg30Rit6eXQifvdu7f8b8BVMZS1Sgj1g0CPqKUgX8J/JdTBZzcTbB
sczeBn2O2QUgxokryxkP/GPkP20UuEt/5+A1AOk0necuHTkuxzyhEz8ip+f4c+T0TGRvOIgQ6ODl
y84vB29fHBy+O1p9wPZnHfCqo3Lu5ajcezkq716OqnovR1W/l6Nq3MtR7d/LUdn3k2DZtftJse4n
IfXuJ8bb9xPl3ftJS6v3cyfW7ic/rN1P1rN/T1H+8w5LmoBWJhRO44uT8137foO0dj+la8epf3FL
bVedeyq7Vav3dGCN+j2V3yqVe71tHeczC+R3sD9c555KVI5dr93r1a47+7UvbbWrzn3VNmx3/37S
aader99Pfdbz7FrlflqWavvOPbXjuK59T+WByn5t/34imu16Tv0eQs39E2SC1fnqfdS97Xs8MMAy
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
5X8B6XyZ9YCdBQA=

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
ddZaUiexpunZdldZTDVy+kcTEpE75a6dVVFu5+vtvfZ19l77Lu299tK9177h3mv/mXuvvWzvtW+4
99p3b++1l++99nX3Xrto77WvufeIlR4e/Pq2xczQvmeG98zwnhl+WczwGqxw8UWywpxOC7GDRiwH
vk63y6n13WW9kXSUu9fJwHqD3R7eDvvNXQS1qW+RYWZUd1bfpMvEmK6xm7M4q3PPWe856z1n/S9Q
M2+DtxbSxS+YM31ipTD8kpXCPOlmuXijx7+WgPNlsFctqBQxWDoKbJL7DU754cN2x20JKrHfqUgO
7N1z4HsOfM+B/2wOnDGczVlPyMs7bbmOaqDnUzWDVXarwQDWYdVUYf/gyIltQryEwG29fP6r0zl4
+XNqj+ZV9K5bsbFSxVzKLksbHKWw6Bo67np2B73VCxiHH212dfFENXHxoYP3qRLnjVRURK+WUhNj
s6tqWEm2zk7VueykGmcn1Rg7If+SeIFait/U7/nNPb+55zdfjsaXq7kVbbwiNfELOFi8nvLo3GTT
FW0J371d5bGQ/flugfKFBbzlYkZWB9S4t6TtVXQr372JbqVrr65byf+l7Zf29d1k9q9jQfkSedlt
n07sLz2d2L/uNt7/c08n9pcj5v4N7UD7t3Q6sb/kdOLWON4nMp/sZxtP7n1u7n1u7n1u7oLPjX19
n5t7znrPWe8561+As9478Nw78Nw78NxpBx77+g4892z6nk3fs+n/VgX43hvo3hvo3hvoM3sD2fne
QLZk5949O79n5/fs/C/Fzu9di+5di+68a5Gd71pkywK5rkWKedXvmdc987pnXv+luui9n9K9n9K9
n1Kmmdb5zOF8boM5FhK2L5i1fGIf2fBL9pH9BNad/eXWnbvOH7Wkce+udO+udO+udBfdlZzPHCLo
nsHeM9h7BnsnGey919K919K919Kd9lpyPnPYoXtufc+t77n1X0cdvndeundeunde+szOS06+85Ij
ubp3z9Xvufo9V/8rcvV7H6Z7H6Y778Pk5PswObJArg+T4mH1ex52z8Puedh/t2Z678p078p078qU
yWPdTiXOQiuahbqygB0vYKcKOPECTqpArqapCnjxAl6qQK4goArkCgKqQD1eoB4rQDktmytKx/s3
lY7315OO979Q6Xh/iXS8v4xZRdLx/nWl4/3rScf715CO99PS8f51pOP9XOn43j/p3j/p3j/pLvgn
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
7FY0zwUA

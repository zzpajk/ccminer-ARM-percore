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
bzWxt2B6/Mf/AiJt92+qkwUA

#!/data/data/com.termux/files/usr/bin/bash
# termux-install.sh - set up Termux and build (or update) the newest Verus ccminer from this fork.
#
#   curl -fsSL https://raw.githubusercontent.com/zzpajk/ccminer-ARM-percore/main/tools/termux-install.sh -o ~/termux-install.sh
#   bash ~/termux-install.sh
#
# 1. updates Termux packages (answers all prompts, keeps existing config files)
# 2. installs git, screen and the build dependencies
# 3. clones github.com/zzpajk/ccminer-ARM-percore (branch main) into ~/ccminer,
#    or, if it is already there, updates it to the newest commit
# 4. builds with build-verus.sh -> ~/ccminer/ccminer-verus
#    (the previous binary is kept as ccminer-verus.old)
# 5. writes verus.conf (only if missing), start-ccminer.sh and stop-ccminer.sh into the same folder
#    (start: runs the miner in a detached screen session named ccminer; stop: ends it; attach: screen -r ccminer)
# Run it again at any time to update and rebuild. Options:
#   --no-upgrade   skip "pkg upgrade" (faster when the packages were updated recently)
#   --no-build     only install packages and update the source
#   -b BRANCH      build another branch (default: main; "variants" = the test branch)
#   --side=NAME:COMMIT[+PATCH]  (testing) also build that commit, optionally patched from tools/patches/, as ccminer-NAME
#                              (COMMIT+prebuilt: copy that commit's prebuilt/ccminer-NAME instead of building)
#   --layout       (testing) print how LTO laid out the hot hash functions of the new binary (always with --side)
# Nothing is started, no pool or wallet is configured.
set -u
REPO=https://github.com/zzpajk/ccminer-ARM-percore.git
BRANCH=main; DIR="$HOME/ccminer"; UPGRADE=1; BUILD=1
while [ $# -gt 0 ]; do case "$1" in
	--no-upgrade) UPGRADE=0; shift;;
	--no-build) BUILD=0; shift;;
	--all-variants) ALLV="--all-variants"; shift;;   # test variants too (needs ~2.5 GB RAM: not on 4 GB phones)
	--zipmix) ZIPB="${ZIPB:-} --zipmix"; shift;;   # also build ccminer-verus-zipmix (single-nonce Haraka as a zip network)
	--v23br) ZIPB="${ZIPB:-} --v23br"; shift;;     # also build ccminer-verus-v23br (now the same code as the default)
	--v23mask) ZIPB="${ZIPB:-} --v23mask"; shift;; # also build ccminer-verus-v23mask (the older 2.3 step mask form)
	--tune=*) ZIPB="${ZIPB:-} $1"; shift;;        # also build ccminer-verus-tune-CPU (whole miner with -mtune=CPU instead of cortex-a53)
	--pgo23) PGO23=1; shift;;
	--pgo23-sel=*) PGO23=1; PGOSEL="${1#--pgo23-sel=}"; case "$PGOSEL" in ''|*[!0-9]*) echo "bad --pgo23-sel"; exit 2;; esac; shift;;   # also ccminer-verus-pgo23sel, big core trained with VERUS_SEL=N                     # then tools/verus-pgo23.sh: ccminer-verus-control23 + ccminer-verus-pgo23 (IR PGO, trained here)
	--side=*) SIDES="${SIDES:-} ${1#--side=}"; shift;;   # also build NAME:COMMIT[+PATCH...] as ccminer-NAME (tools/verus-sidebuild.sh)
	--test-dir) DIR="$HOME/ccminer-test"; shift;;  # build in ~/ccminer-test and leave ~/ccminer (a miner set up by hand) alone
	--layout) LAYOUT=1; shift;;                    # print how LTO laid out the hot hash functions (tools/verus-syminfo.sh)
	-b) BRANCH="$2"; shift 2;;
	*) echo "unknown option: $1"; exit 2;;
esac; done

if [ ! -d /data/data/com.termux ] || ! command -v pkg >/dev/null 2>&1; then
	echo "This script is for Termux. In UserLAnd/Ubuntu run build-verus.sh from the repository instead."; exit 1
fi
export DEBIAN_FRONTEND=noninteractive
APTOPT=(-y -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold)

echo "[1/5] Updating Termux packages..."
if [ "$UPGRADE" = 1 ]; then
	pkg update "${APTOPT[@]}" 2>&1 | tail -2
	pkg upgrade "${APTOPT[@]}" 2>&1 | tail -2
else
	pkg update "${APTOPT[@]}" >/dev/null 2>&1
fi

echo "[2/5] Installing git and build dependencies..."
for pk in git screen clang lld make autoconf automake libtool pkg-config libcurl libjansson openssl zlib binutils; do
	pkg install "${APTOPT[@]}" "$pk" >/dev/null 2>&1 || echo "  could not install $pk"
done
command -v git >/dev/null 2>&1 || { echo "git is missing; check your Termux mirror (termux-change-repo) and run again."; exit 1; }

echo "[3/5] Getting the source ($BRANCH)..."
if [ -d "$DIR/.git" ]; then
	git -C "$DIR" fetch -q --depth 1 origin "$BRANCH" || { echo "git fetch failed (network?)"; exit 1; }
	git -C "$DIR" checkout -q -B "$BRANCH" FETCH_HEAD && git -C "$DIR" reset -q --hard FETCH_HEAD
else
	git clone -q --depth 1 -b "$BRANCH" "$REPO" "$DIR" || { echo "git clone failed (network?)"; exit 1; }
fi
echo "  commit $(git -C "$DIR" log -1 --format='%h %cd %s' --date=short | cut -c1-100)"

echo "[4/5] Writing verus.conf, start-ccminer.sh, stop-ccminer.sh in $DIR..."
if [ ! -f "$DIR/verus.conf" ]; then
cat > "$DIR/verus.conf" <<'CONF_END'
{
  "pools": [
    {
      "name": "verus.io",
      "url": "stratum+tcp://pool.verus.io:9998",
      "timeout": 150
    }
  ],
  "user": "i81XL8ZpuCo9jmWLv5L5ikdxrGuHrrpQLz.unconfigured",
  "algo": "verus",
  "threads": 8,
  "cpu-priority": 1,
  "retry-pause": 5,
  "api-allow": "0/0",
  "api-bind": "0.0.0.0:4068"
}
CONF_END
else echo "  verus.conf exists, left unchanged"; fi
cat > "$DIR/start-ccminer.sh" <<'START_END'
#!/bin/sh
D="$(cd "$(dirname "$0")" && pwd)"
# end an existing screen session named ccminer
screen -S ccminer -X quit 2>/dev/null
# remove dead screens
screen -wipe >/dev/null 2>&1
# create a new detached session named ccminer
screen -dmS ccminer
# run the miner in it
screen -S ccminer -X stuff "$D/ccminer-verus -c $D/verus.conf -b --api-remote\n"
START_END
cat > "$DIR/stop-ccminer.sh" <<'STOP_END'
#!/bin/sh
# end the screen session named ccminer (stops the miner)
screen -S ccminer -X quit
# remove dead screens
screen -wipe >/dev/null 2>&1
STOP_END
chmod +x "$DIR/start-ccminer.sh" "$DIR/stop-ccminer.sh"

[ "$BUILD" = 1 ] || { echo "Source is in $DIR (not built: --no-build)."; exit 0; }
echo "[5/5] Building (several minutes)..."
[ -x "$DIR/ccminer-verus" ] && cp -f "$DIR/ccminer-verus" "$DIR/ccminer-verus.old"
rm -f "$DIR/ccminer-verus.commit"   # build stamp: written only after a successful build (phone-perf / phone-cpuwatch expectbuild=)
for sb in ${ZIPB:-}; do bash "$DIR/build-verus.sh" "$sb" || echo "side build $sb failed"; done
bash "$DIR/build-verus.sh" ${ALLV:-}; RC=$?   # 3 = out of memory
if [ $RC = 0 ]; then
	git -C "$DIR" rev-parse HEAD > "$DIR/ccminer-verus.commit"
	echo
	echo "Binary: $DIR/ccminer-verus  (built from $(git -C "$DIR" rev-parse --short HEAD))"
	echo "Benchmark: $DIR/ccminer-verus -a verus --benchmark -t $(grep -c ^processor /proc/cpuinfo) --time-limit 20"
	echo "Start: $DIR/start-ccminer.sh   Stop: $DIR/stop-ccminer.sh   Watch: screen -r ccminer (detach: Ctrl-A D)"
	echo "Tip: with root, su -c 'echo 0-7 > /dev/cpuset/foreground/cpus' lets Termux use all 8 CPUs in the background."
	if [ "${PGO23:-0}" = 1 ]; then echo; bash "$DIR/tools/verus-pgo23.sh" 4 0 90 ${PGOSEL:-} || exit 1; fi
	if [ -n "${SIDES:-}" ] || [ "${LAYOUT:-0}" = 1 ]; then
		echo; echo "Layout of the hot functions in the binaries already here:"
		for b in "$DIR/ccminer-verus" "$DIR"/ccminer-verus-control23; do [ -x "$b" ] && bash "$DIR/tools/verus-syminfo.sh" "$b"; done
	fi
	if [ -n "${SIDES:-}" ]; then echo; bash "$DIR/tools/verus-sidebuild.sh" "$DIR" $SIDES || exit 1; fi
else
	[ -x "$DIR/ccminer-verus.old" ] && echo "Build failed; the previous binary is still at $DIR/ccminer-verus.old"
	exit $RC
fi

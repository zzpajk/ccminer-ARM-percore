# ccminer-ARM-percore

A Verus (VerusHash 2.3) CPU miner for ARM64 phones and boards, tuned per CPU core type.

Based on [Oink70/CCminer-ARM-optimized](https://github.com/Oink70/CCminer-ARM-optimized), which is based on
[monkins1010/ccminer (ARM)](https://github.com/monkins1010/ccminer/tree/ARM). No dev fee, no donation code.

**Newest version: 3.8.3-4-percore3 (25 December 2026).** The Galaxy S8 is about 4% faster on VerusHash 2.3, and the miner no longer
pauses while it waits for the next pool job. See [what is new](#what-is-new-december-2026) and
[what we learned tuning the S8](#what-we-learned-tuning-the-galaxy-s8).

## What is different in this fork

- One program holds several versions of the hash code and **picks the best one for each CPU core when it starts**
  (big and small cores in the same phone get different code). You do not have to choose anything.
- Shares are fully checked on the phone before they are sent, so the pool does not get "low difficulty" shares.
- One-step install scripts for Termux and UserLAnd.

Current version: **3.8.3-4-percore3** (shown when the miner starts).

## Speed

VerusHash 2.3 on our own phones, all 8 cores, mean after the first 5 minutes:

| Phone | Chip | VerusHash 2.3 | Measured |
|---|---|---|---|
| Galaxy S8 | Exynos 8895 | 5.56 MH/s | 25 December 2026, 30-minute runs |
| Galaxy S9 | Exynos 9810 | 5.63 MH/s | November / December 2026, 20-minute runs |
| Galaxy S10 | Exynos 9820 | 5.85 MH/s | November / December 2026, 20-minute runs |
| Galaxy S20 | Exynos 990 | 6.50 MH/s | November / December 2026, 20-minute runs |

- 5.56 MH/s is our main test S8. Four S8s with the current code ran at 5.44 to 5.60 MH/s, and the slowest is the
  warmest. Per MHz of clock speed, the big cores of all four are within 0.3% of each other.
- One S8 also held 5.60 MH/s for 90 minutes. The S10 and S20 held 5.84 and 6.33 MH/s for 3 hours.
- 2.3 does more work per hash than 2.2, so every phone is about 10 to 16% slower than it was on 2.2. The unmodified
  miner has no 2.3, so there is no "before" column.

<details>
<summary>VerusHash 2.2, no longer used by the network (November 2026, against the unmodified miner built with the same compiler)</summary>

| Phone | Chip | Unmodified | This miner | Gain |
|---|---|---|---|---|
| Galaxy S8 | Exynos 8895 | 4.97 MH/s | 6.20 MH/s | +25% |
| Galaxy S9 | Exynos 9810 | 4.64 MH/s | 6.36 MH/s | +37% |
| Galaxy S10 | Exynos 9820 | 5.30 MH/s | 6.98 MH/s | +32% |
| Galaxy S20 | Exynos 990 | 5.04 MH/s | 7.22 MH/s | +43% |

</details>

These numbers come from phones set up to avoid thermal throttling: no case, heatsinks and active cooling.
A phone in an ordinary case, or in a warm room, will throttle and reach less. Your numbers depend on the
phone, its cooling and the room temperature. Other chips (Snapdragon, MediaTek) work too, but only the
Exynos phones above were measured.

## What is new: December 2026

Changes in 3.8.3-4-percore3 since 3.8.3-4-percore2, the release of 3 December:

| Change | Phones | Effect |
|---|---|---|
| New VerusHash 2.3 code for the big cores | S8 | big cores 4% faster |
| Small cores choose the best place in memory at the start, and the compiler can no longer merge their hash loop into other code | S8 | small cores 3% faster |
| No pause while waiting for the next pool job | all | up to about 5% more mining time on a pool |
| The displayed hashrate counts every hash once | all | working threads no longer show 0 kH/s now and then |
| The build needs less memory: at most about 600 MB per compiler instead of 1.75 GB | all | Android is much less likely to kill the build on phones with 4 GB |
| The installer updates all Termux packages first | all (Termux) | avoids `CANNOT LINK EXECUTABLE` errors from half-updated packages |

**The S8 as a whole gained 3.7%** over the release of 3 December: 5.25 to 5.44 MH/s on our warmest S8, two 30-minute
runs of each version. The parts are explained [below](#what-we-learned-tuning-the-galaxy-s8).

**The pause** came from the original miner. When a pool job lasted longer than 10 seconds, all threads slept for up
to 0.6 seconds before they went on, and again every 10 seconds until the next job. Neither the displayed hashrate nor
the benchmark showed it, so the tables here do not include this gain. The 5% is calculated from the code. It fits what
another developer measured on an S9: a real hashrate 3 to 5% below the displayed one.

**Do you have the new version?** The miner prints its version when it starts. On an S8 you can also look at the start log:
the big cores (threads 4 to 7) must show `SEL 1778392455`; percore2 of 3 December shows `SEL 33561984`. If yours says
percore2 but shows `SEL 1778392455`, it already has the same miner code.

## What you need

- An ARM64 (64-bit) Android phone or board. Most phones from 2017 or later are fine.
- About 1 GB of free storage and a working internet connection.
- **Termux** (recommended) or **UserLAnd** installed on the phone.
- A Verus wallet address and a pool to mine on.
- Good cooling. Mining keeps every core at 100%: take the phone out of its case, and do not leave it
  charging on a bed or sofa. A hot phone slows itself down and wears its battery.

## Safety and responsibility

Mining runs every core at full load for hours and makes a lot of heat. In a phone or any device with a
built-in battery, sustained heat can make the battery swell, and a swollen or damaged battery can catch
fire. Watch the device's temperature, never mine unattended on or near anything that burns, and stop at
once if the battery bulges or the device gets unusually hot.

This software is provided as is, without any warranty (see `LICENSE.txt`). You use it entirely at your
own risk. The authors accept no responsibility for damage to devices, batteries or property, for injury,
or for any other loss that comes from using it. All responsibility lies with the person who runs it.

## Install in Termux (recommended)

Install Termux from [F-Droid](https://f-droid.org/packages/com.termux/) or its
[GitHub releases](https://github.com/termux/termux-app/releases). The Play Store version is outdated and does not work.

Open Termux and paste these two lines:

```bash
curl -fsSL https://raw.githubusercontent.com/zzpajk/ccminer-ARM-percore/main/tools/termux-install.sh -o ~/termux-install.sh
bash ~/termux-install.sh
```

This updates Termux, installs what the build needs, downloads this repository to `~/ccminer` and builds the
miner. It takes roughly 5 to 15 minutes. Nothing is started and no pool or wallet is set.

If `curl` is missing, run `pkg install -y curl` first.

## Install in UserLAnd (Ubuntu or Debian)

Install UserLAnd, create an **Ubuntu** session and connect to it with SSH (the terminal option).
Then paste:

```bash
sudo apt-get update && sudo apt-get install -y curl
curl -fsSL https://raw.githubusercontent.com/zzpajk/ccminer-ARM-percore/main/tools/userland-install.sh -o ~/userland-install.sh
bash ~/userland-install.sh
```

**Note:** this installer is new and has not been tested on a phone yet. If something goes wrong, please
open an issue with the last lines it printed.

It asks for your UserLAnd password once. The result is the same as in Termux: the miner is in `~/ccminer`.
The same script also works on other Debian or Ubuntu ARM64 systems (for example a 64-bit Raspberry Pi OS).

## Set your pool and wallet

Open the settings file:

```bash
nano ~/ccminer/verus.conf
```

Change these two lines, then save with `Ctrl+O`, `Enter` and leave with `Ctrl+X`:

```json
"url": "stratum+tcp://YOUR_POOL:PORT",
"user": "YOUR_WALLET_ADDRESS.WORKER_NAME",
```

- `YOUR_WALLET_ADDRESS` is your own Verus address. **The address that is in the file from the start is only a
  placeholder: if you leave it, you mine for somebody else.**
- `WORKER_NAME` is any short name for this phone, for example `s10`. There is exactly one dot, between the
  address and the name.
- `"threads": 8` is the number of CPU cores to use. Lower it if the phone gets too hot.

If `nano` is missing: `pkg install -y nano` (Termux) or `sudo apt-get install -y nano` (UserLAnd).

## Start, watch, stop

```bash
~/ccminer/start-ccminer.sh
```

The miner now runs in the background. To watch it:

```bash
screen -r ccminer
```

Leave the view again with `Ctrl+A` and then `D` (the miner keeps running). To stop mining:

```bash
~/ccminer/stop-ccminer.sh
```

Lines with `accepted` and `yes!` mean the pool took your share. When it starts, every thread prints which
code it chose for its core, for example `Verus thread 4 on cpu 4: VerusHash 2.3, 2 nonces per step (SEL 1778392455)`.

## Check the speed without a pool

```bash
VERUS_V23=1 ~/ccminer/ccminer-verus -a verus --benchmark -t 8 --time-limit 60
```

The benchmark has no pool job to read the version from, so `VERUS_V23=1` makes it measure 2.3
(`VERUS_V23=0` measures 2.2).

## Update to the newest version

Paste the install lines for [Termux](#install-in-termux-recommended) or
[UserLAnd](#install-in-userland-ubuntu-or-debian) again, so that you also get the newest install script. It keeps your
`verus.conf`, and it keeps the previous program as `ccminer-verus.old` in case the new build fails. Then stop and start
the miner.

**Versions before 3.8.3-4-percore2 have no VerusHash 2.3.** The network now uses 2.3, so the pool rejects every share
they find. Update them.

## Tips and problems

- **Android stops Termux in the background.** Pull down the Termux notification and tap "Acquire wakelock",
  and switch off battery optimisation for Termux in the Android settings.
- **Only some cores are used in the background (Termux).** Android limits background apps to a few cores.
  Keeping Termux on screen avoids this. On a rooted phone this lifts the limit until the next reboot:

  ```bash
  su -c 'echo 0-7 > /dev/cpuset/foreground/cpus'
  ```

- **The hashrate drops after some minutes.** The phone is too hot and slows itself down. Improve the cooling
  (no case, a fan, a cool room) or use fewer threads.
- **The hashrate is about a third too low, but the phone is not hot.** Try another USB cable and charger, and restart
  the phone. See [heat and power](#heat-and-power-matter-as-much-as-code).
- **The build fails or the phone freezes while building.** Close other apps and run the install script again.
  Phones with 4 GB of memory are enough for the normal build. If the phone runs out of memory anyway, the script says
  `BUILD RAN OUT OF MEMORY`; restart the phone and try again.
- **"Stratum connection failed".** The pool address or port in `verus.conf` is wrong, or the phone has no
  connection to it.

## How the per-core tuning works

The hash runs 32 rounds, and each round jumps to one of eight kinds of work chosen by the data itself.
Different CPU cores struggle with different parts of that: big cores lose time when
they guess the next jump wrong, small cores lose time waiting for one step to finish before the next.
So the miner holds several versions of the hash code and gives each core the one that measured
fastest on it.

| Core type | Found in | Base version (from 2.2) | Hashes per step | On VerusHash 2.3 |
|---|---|---|---|---|
| Cortex-A53 | S8 small cores | fold + batched restore (263296) | 1 | same |
| Cortex-A55 | S9, S10, S20 small cores | lean + batched restore (396416) | 1 | same |
| Mongoose M1/M2 | S8 big cores | threaded (7552) | 2 | its own version (1778392455), see below |
| Mongoose M3 / M5 | S9, S20 big cores | lean (2467) | 3 | 4 hashes per step |
| Mongoose M4 | S10 big cores | standard (419) | 3 | same |
| Cortex-A75 | S10 middle cores | threaded (7552) | 2 | same |
| Cortex-A76 | S20 middle cores | threaded (7552) | 2 | lean (2467), 4 hashes per step |
| Cortex-A73 | many 2017-2018 phones | standard, older form (384) | 2 | same |
| Other big cores | | general version (483) | 2 | same |
| Other small cores (Cortex-A35, A510, small Snapdragon cores) | | plain loop | 1 | same |

What the names mean:

- **Several hashes per step:** the big cores work on two to four hashes at once, so while one waits,
  another can use the core. This is the largest single gain on the big cores. The S8's big cores stop
  at two because three no longer fit their fastest cache.
- **Standard:** the base for all versions: branch-free code for the parts that are a coin toss, and the
  key is restored after each hash from a clean copy instead of being rebuilt.
- **Fold:** merges the "which work" and "how many times" decisions into one jump, so the core guesses
  wrong less often. Pays on the S8's cores; the newer Mongoose cores predict well enough without it.
- **Lean:** fewer instructions around each jump. Pays on cores that are limited by instruction count.
- **Threaded:** lean, plus each round's work jumps straight to the next round's instead of returning
  to a central switch.
- **Batched restore:** puts the key back four rounds at a time, which suits the small in-order cores.
- **The S8 big cores' own 2.3 version** is threaded, plus:
  - *Shared divide:* one of the eight kinds of work divides by the same number up to eight times. The S8's big cores
    divide slowly, so they compute the reciprocal once and multiply by it.
  - *No coin-toss jumps:* two of the eight kinds of work choose between two paths at random. The S8's big cores
    compute both and keep the right one, so there is nothing to guess wrong.
  - *Less moving of data:* a constant stays in a vector register, one AES round is computed once instead of
    several times, and the end of the hash input is written in two stores.
- **4 hashes per step (2.3):** on 2.3 the S9's and S20's big cores measured faster with a fourth hash in
  flight; on 2.2 three stays best.

You can see each thread's choice when the miner starts. On an S8:

```
Verus thread 0: single-nonce lane code, SEL 263296 (fold)
Verus thread 4 on cpu 4: VerusHash 2.3, 2 nonces per step (SEL 1778392455)
```

(Threads 4 to 7 also print a line with `SEL 7552`. That is the base version, not the one they run on 2.3.)

### Start on the S8's small cores

On the Galaxy S8's small cores (Cortex-A53), speed depends on which physical memory pages the hash data lands
in, which is luck at every start: an unlucky thread lost about 2%. Each of these threads therefore tries 12 places for
about 3 seconds at the start and keeps the fastest (`VERUS_KEYPICK: thread 0 on cpu 0: keys in a block ...` in the log).
In our tests that made the four small cores together 0.5 to 0.65% faster. `VERUS_KEYPICK=0` turns it off.

It is off in every other phone. The S10's small cores (Cortex-A55) find their data in a different way and gained nothing
from it, and neither did the S8's big cores. `VERUS_KEYPICK=1` turns it on for Cortex-A53 and A55 cores in other phones.

### VerusHash 2.3

VerusHash 2.3 replaced 2.2 on the Verus network in December 2026, with solution version 9. The miner reads the solution
version of each pool job and chooses by itself: 2.2 up to version 8, 2.3 from version 9 on. The start log says which one
each thread runs, for example `Verus thread 0: VerusHash 2.3 (solution version 9)`. `VERUS_V23=1` or `VERUS_V23=0`
forces either one.

The difference is one more step at the end of every round. It mixes the values the round has just written, and the
whole input, into the running result. That step is why 2.3 is slower than 2.2.

## What we learned tuning the Galaxy S8

We spent most of December on the S8. This is what we found, for anyone who wants to tune this hash on
another ARM chip.

### Where the time goes

One 2.3 hash takes an S8 big core (Mongoose M2, 2314 MHz) about 2,440 clock cycles, and a small core (Cortex-A53,
1690 MHz) about 3,670. The four big cores make two thirds of the hashrate.

- **Wrong guesses cost the big cores a lot.** A core guesses where the next jump goes and starts working there. The
  jumps here depend on random data, so the guess is often wrong and that work is thrown away. A big core guessed wrong
  51 times per hash on 20 December and 34 times now. By our estimate, about 27 of the 34 are the choice between the
  eight kinds of work, which nothing can predict.
- **The step that 2.3 added is the largest single piece of work:** 16% of a small core's time and about a quarter of a big core's.
- **Memory is not the limit.** Waiting for memory costs under 1%, as long as the data lands in a good place.
- **The final Haraka512 is only 4 to 5%,** so a faster version of it would hardly show.

### What made it faster

Each change was measured on one big core, then on whole phones against the version before it:

| Change on the big cores | Clock cycles per hash | Whole phone |
|---|---|---|
| A constant of the 2.3 step stays in a vector register | 2,565 to 2,532 (-1.3%) | +0.7% and +1.0% |
| The end of the Haraka512 input is written in two stores | 2,516 to 2,502 (-0.6%) | +0.8% and +0.5% |
| The kind of work that divides (case 0x18) has no coin-toss jump | 2,506 to 2,476 (-1.2%) | +0.8% and +1.0% |
| The kind of work that runs AES in a loop (case 0x14) has no coin-toss jump | 2,481 to 2,461 (-0.8%) | +0.6% and +0.7% |
| The first AES round of case 0x14 is computed once per visit | 2,458 to 2,440 (-0.7%) | +0.4 to +1.1%, four S8s |

A line does not start where the line before it ended, because the builds and the phones differ a little.

On the small cores, choosing the place in memory gave 0.5 to 0.65%. Keeping their hash loop a function of its own gave
2.6%: the compiler sometimes merged it into the code around it, and that version was slower.

- **More instructions can be faster.** A big core now runs 15% more instructions per hash than on 20 December, but
  makes a third fewer wrong guesses. Each hash still takes less time, and the phones ran no hotter.
- **The same trick loses on other cores.** Without the coin-toss jumps, the S10's Cortex-A75 was 0.2 to 1.2% slower. On
  the S8's own small cores a wrong guess costs about 7 cycles, and avoiding it costs 19.
- **A faster core is not yet a faster phone.** After a few minutes, heat decides the speed. So every change to the big
  cores had to win on at least two phones, over 20 to 30 minutes on all 8 cores, with old and new runs taking turns.
- **Differences under 0.3% between two builds mean nothing.** Two builds of the same code differed by 0.24%.

### What did not help

<details>
<summary>Ideas we measured on the S8 and dropped</summary>

| Idea | Result |
|---|---|
| Work on 32 hashes and group them by kind of work, so that the jumps become predictable | almost half the wrong guesses are gone, but a big core drops from 0.90 to 0.47 MH/s: the data of 32 hashes does not fit its fastest cache |
| Three hashes per step on the big cores | slower, for the same reason (measured on 2.2) |
| One jump for the next work of two hashes together | 14.5% more cycles |
| Jump into a table of branches instead of loading the address first | 6.7% more cycles |
| Fewer possible targets per jump (16 instead of 22) | under 0.1 cycle per jump saved in a test program |
| Start the slow divide before the jump | 0.2% fewer cycles for one of the two hashes, 0.35% more when done for both |
| Precomputed AES rows | 1.5% (big cores) and 2.2% (small cores) slower |
| Shorter code for restoring the key on the small cores | 91 fewer instructions per hash, same time |
| Other instruction orders on the small cores | at most 0.25% |
| Letting the compiler optimise from a recorded run (PGO) | up to 1% fewer cycles on one big core, but the whole phone was 0.7 to 1.9% slower |
| clang 18, 19 or 20 instead of 21 | 18 is 1.7% slower on the big cores, 19 and 20 make no measurable difference |
| Slowing the small cores down to leave more heat for the big ones | whole phone 1.2 to 4.8% slower |

</details>

### Heat and power matter as much as code

- **Heat:** when an S8 gets warm, the system switches its big cores between 2314 and 2158 MHz, back and forth. On one
  phone that cost 2.6 to 4.3%, about as much as all the code changes together gained. The two S8s that stay at
  2314 MHz all the time are the two that reach 5.60 MH/s.
- **Power:** one S8 fell to 68% of its speed while it still reported full clock speed and was not hot. Its power chip was
  warning of low voltage thousands of times per second. After a new USB cable and a restart it was back to normal.

### Where it stands

The S8's hash code is finished for now. The last ideas failed already in small test programs, and most of the wrong
guesses that are left cannot be avoided. The S9, S10 and S20 still run the hash code of the 3 December release.

## For developers

- `build-verus.sh` builds the miner in any checkout (`bash build-verus.sh`); the install scripts call it.
  Option `--all-variants` also builds every experimental variant we measured (needs about 2.5 GB of memory).
- `VERUS_SEL` forces one version on all big cores, `VERUS_SELMAP` one per core type, and `VERUS_X3` / `VERUS_X4` turn
  three / four hashes per step on or off. A version that is not in the build is ignored. The number is a sum of switches.
  The S8's 1778392455 is:

  | Part | Meaning |
  |---|---|
  | 7552 | the threaded base version from 2.2 |
  | 1 | case 0x14 without a coin-toss jump |
  | 2 | case 0x18 without a coin-toss jump |
  | 4 | first AES round of case 0x14 once per visit |
  | 33554432 | case 0x18 divides through a shared reciprocal |
  | 134217728 | that reciprocal with a signed multiply (`SMULH`) |
  | 536870912 | 2.3 round constant kept in a vector register |
  | 1073741824 | end of the Haraka512 input written in two stores |

- `VERUS_EXACT_TARGET=1` mines against the pool's exact share target instead of a rounded one. It is off by default: on
  the pool we tried, the two differ by 0.2%.
- With clang 18 or newer the build passes `-mllvm -aarch64-min-jump-table-entries=4`; without it the hash's
  8-way case switch becomes a branch tree and the miner is 4 to 10% slower.
- The per-core choices are in `verus/verusscan.cpp` (`verus_sel_for_cpu`), the hash rounds in
  `verus/verus_clhash_portable.cpp`. `tests/` holds the bit-exactness tests that CI runs on ARM64.
- The tests compare the 2.3 code with the reference loop, which is the same as in the VerusCoin daemon. One difference is
  known and left in: when a 16-bit multiply gets -32768 twice, the ARM instruction gives another result than the x86 one.
  We estimate that this changes at most one hash in 10 million, and the fix would slow down all the others.
- `tools/` holds the two install scripts. The benchmark and phone-test scripts used for the measurements
  above are on the work branch `variants`.

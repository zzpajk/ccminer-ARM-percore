/* "Overlay" sorted hashing (VERUS_OVL=1/2, experimental, 2026-12-20). The idea comes from VerusCoin wallet
 * v1.3.0-3 (mine_verus_v2_lanes): many hashes in flight per thread, each round run for a group of hashes that need
 * the same case, so the 8-way case jump stops mispredicting. VerusCoin (64 lanes) and our VERUS_SORT (32 lanes)
 * give every hash a private 8.8 KB key copy, which overflows L1 on phones (VERUS_SORT 2026-11-15: L1d misses
 * 0 -> 70-300 per hash, net -8..-49%). Here all hashes share ONE clean key; a hash's writes go to its own 64-slot
 * area and a 552-entry table says where each key word of that hash lives now:
 *     word e of hash h  =  base[h.off[e]]   (base = the clean key; off[e] = e while clean, else a slot offset)
 * so a hash costs ~2.3 KB instead of 8.8 KB. Restoring the key = resetting the <= 64 table entries it wrote.
 * Bit-identical to single-nonce hashing (tests/verus_ovltest.cpp), VerusHash 2.2 and 2.3.
 * VERUS_OVL=1: the reference branches inside cases 0x0c / 0x14 / 0x18. VERUS_OVL=2: those cases branch-free. */
#ifndef VERUS_OVL_H
#define VERUS_OVL_H
#include <string.h>
#include <stdint.h>
#include "verus_clhash.h"

#define VERUS_OVL_LANES 32
#define VERUS_OVL_KW 552            /* key words (VERUS_KEY_SIZE128) */
#define VERUS_OVL_SLOTS 64          /* at most 2 writes per round, 32 rounds */

struct verus_olane {
	__m128i acc;
	__m128i pc[4];                  /* the four buffer words of the rounds (pbuf_copy) */
	__m128i mix[8];                 /* 2.3 step: mix[2pi] = p ^ qx, mix[2pi+1] = q ^ px ^ p */
	uint64_t i;                     /* next round, 0..32 */
	unsigned char *buf;             /* private 64-byte VerusHashHalf copy, 16-byte aligned */
	uint16_t *off;                  /* VERUS_OVL_KW entries, offsets from the clean key in 16-byte words */
	uint32_t nonce;
	uint32_t n;                     /* slots used */
	uint32_t slot0;                 /* offset of this hash's first slot from the clean key, in 16-byte words */
	uint16_t tch[VERUS_OVL_SLOTS];  /* key words written (one per slot) */
};
struct verus_ovl {
	struct verus_olane *lane;
	__m128i *base;                  /* the clean key; slots follow at base + slot0 */
	uint32_t cnt[9];                /* lists 0..7: hashes waiting for that case; 8: finished */
	uint8_t bk[9][VERUS_OVL_LANES + 4];
	int v23, bf;
};

/* memory for one verus_ovl: clean key + slots + tables + lanes + buffers (64-byte aligned) */
size_t verus_ovl_bytes(void);
/* lays out mem (verus_ovl_bytes() bytes, 64-byte aligned) and copies the clean key in */
void verus_ovl_init(struct verus_ovl *S, void *mem, const __m128i *key, int v23, int bf);
/* new clean key (job change); every lane must be finished or not started */
void verus_ovl_setkey(struct verus_ovl *S, const __m128i *key);
/* start hash `id` with this 64-byte VerusHashHalf (only bytes 0..31 and 47.. used as in the miner) and nonce bytes */
void verus_ovl_start(struct verus_ovl *S, int id, const unsigned char *half64, const unsigned char *nonce15);
/* runs steps until cb returns non-zero; cb is called whenever list 8 is not empty and must take every hash off
 * it (verus_ovl_finish) and either restart it (verus_ovl_start) or stop */
void verus_ovl_run(struct verus_ovl *S, int (*cb)(void *), void *ctx);
/* a finished hash: Haraka512 result into hash (32 bytes), its key writes undone */
void verus_ovl_finish(struct verus_ovl *S, int id, unsigned char *hash);
#endif

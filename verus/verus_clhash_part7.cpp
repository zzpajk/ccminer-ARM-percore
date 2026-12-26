/* piece 7 of verus_clhash_portable.cpp, see VERUS_SPLIT there (empty in builds without it): more S8 A53 test forms
 * with the Cortex-A55 schedule (VERUS_RRT55), in their own piece for compiler memory. As in piece 6, the pragma covers
 * the whole piece, so the small helpers stay inlinable (clang only inlines across equal tunings). gcc ignores it. */
#ifdef VERUS_SPLIT
#define VERUS_PART 7
#if defined(__clang__)
#pragma clang attribute push (__attribute__((target("tune=cortex-a55"))), apply_to = function)
#endif
#include "verus_clhash_portable.cpp"
#if defined(__clang__)
#pragma clang attribute pop
#endif
#endif

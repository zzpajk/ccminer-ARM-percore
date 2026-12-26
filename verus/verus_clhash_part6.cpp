/* piece 6 of verus_clhash_portable.cpp, see VERUS_SPLIT there (empty in builds without it): the S8 A53 test forms of
 * SEL bit 24 with rows in registers (VERUS_RRT55). clang schedules every function of this piece with its Cortex-A55
 * model (tune-cpu only: the same instructions and target features as the -mtune=cortex-a53 build). The pragma covers
 * the whole piece, so the small helpers stay inlinable (clang only inlines across equal tunings). gcc ignores it. */
#ifdef VERUS_SPLIT
#define VERUS_PART 6
#if defined(__clang__)
#pragma clang attribute push (__attribute__((target("tune=cortex-a55"))), apply_to = function)
#endif
#include "verus_clhash_portable.cpp"
#if defined(__clang__)
#pragma clang attribute pop
#endif
#endif

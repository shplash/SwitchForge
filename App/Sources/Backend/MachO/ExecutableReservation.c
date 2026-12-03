// A region inside __TEXT that `MachOWriter` fills after linking.
//
// **Why this exists.** `loader.c` states Apple's rule in its own words: "Apple allows an
// executable only one segment with execute permission (ITMS-90999)". SwitchForge's writer
// used to append a *second* executable segment, `__DMPOCT`, for the game's code — which is
// exactly what that rule forbids. Rather than argue with it, this file reserves a section
// inside `__TEXT` at link time, so the game's bytes have somewhere to go that is already
// part of the one executable segment the executable is allowed.
//
// **What it costs.** Capacity is derived from the preserved five-module King geometry: its
// page-rounded pieces and initial index region total 0x70b4000 bytes. Another 25% is added,
// then rounded to a 16 KB page. The compiled section is a maximum; each build still measures
// its actual payload and refuses to exceed the reserved section.
//
// **Why a geometry-based section and not one.** One megabyte was chosen for the gate experiment,
// where the marker is seven bytes. The actual King's packed image is larger: main, rtld, sdk,
// subsdk0 and subsdk1 together require 0x70b4000 bytes before headroom. BSS is not carried as
// section bytes, and overflow is a build failure rather than a payload-free IPA.
//
// **Why a C file and not Swift.** The section has to exist in the *linked* image with a
// fixed address and alignment, and `__TEXT` is written before any Swift code runs. An
// array whose storage is in the binary is a C-level object; a Swift `[UInt8]` is built on
// the heap at run time and has no file offset to name.
#include <stddef.h>

#if defined(__APPLE__)
// `used` keeps the compiler from discarding it as unreferenced, `no_dead_strip` does the
// same for the linker, and the alignment is what `loader.c` requires of every game section:
// 16 KB, in both size and address.
#define SWITCHFORGE_RESERVE __attribute__((used, no_dead_strip, section("__TEXT,__dmcode"), aligned(16384)))
#define SWITCHFORGE_GATE_RESERVE __attribute__((used, no_dead_strip, section("__TEXT,__dmmeta"), aligned(16384)))
#else
#define SWITCHFORGE_RESERVE
#define SWITCHFORGE_GATE_RESERVE
#endif

#define SWITCHFORGE_PAGE_SIZE 0x4000ULL
#define SWITCHFORGE_KING_PACKED_SIZE ( \
    SWITCHFORGE_PAGE_SIZE + 3ULL * SWITCHFORGE_PAGE_SIZE + \
    0x2374000ULL + 0x1088000ULL + SWITCHFORGE_PAGE_SIZE + \
    0x2058000ULL + 0xB6C000ULL + \
    0x358000ULL + 0x1FC000ULL + \
    0x664000ULL + 0x524000ULL + SWITCHFORGE_PAGE_SIZE)
#define SWITCHFORGE_CODE_HEADROOM_PERCENT 25ULL
#define SWITCHFORGE_CODE_RESERVE_SIZE ( \
    (((SWITCHFORGE_KING_PACKED_SIZE * (100ULL + SWITCHFORGE_CODE_HEADROOM_PERCENT) + 99ULL) / 100ULL \
      + SWITCHFORGE_PAGE_SIZE - 1ULL) & ~(SWITCHFORGE_PAGE_SIZE - 1ULL)))

SWITCHFORGE_RESERVE const unsigned char SwitchForgeCodeReserve[SWITCHFORGE_CODE_RESERVE_SIZE] = { 0 };

// The gate table of the DMMODIDX v3 index: a 64-byte header and up to 8,192 records of 32
// bytes, `gateRegion` in EmbedPlanner. A valid header is written even when a game has no
// gates, so the loader can tell an empty table from an absent section.
SWITCHFORGE_GATE_RESERVE const unsigned char SwitchForgeGateReserve[0x44000] = { 0 };

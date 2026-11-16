// A region inside __TEXT that `MachOWriter` fills after linking.
//
// **Why this exists.** `loader.c` states Apple's rule in its own words: "Apple allows an
// executable only one segment with execute permission (ITMS-90999)". SwitchForge's writer
// used to append a *second* executable segment, `__DMPOCT`, for the game's code — which is
// exactly what that rule forbids. Rather than argue with it, this file reserves a section
// inside `__TEXT` at link time, so the game's bytes have somewhere to go that is already
// part of the one executable segment the executable is allowed.
//
// **What it costs.** One megabyte of zeros in `__TEXT` of every build. The size is a
// build-time parameter: a finished host would reserve what the module it carries needs,
// and `MachOWriter.writeInto` refuses to place more than a section holds rather than
// running past it. For the gate experiment one megabyte is far more than the marker needs.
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
#else
#define SWITCHFORGE_RESERVE
#endif

SWITCHFORGE_RESERVE const unsigned char SwitchForgeCodeReserve[1024 * 1024] = { 0 };

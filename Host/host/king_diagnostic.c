#include <stdatomic.h>

// King diagnostic boot gate. When set, front_ios_boot() must not start dm_main().
// Set by the Swift diagnostic path before waiting for preload; released only after
// a passing probe, full game-data validation and explicit Continue to game.
static _Atomic int g_king_diagnostic_block_boot = 0;
static _Atomic int g_king_diagnostic_complete = 0;

// Returns 1 when the diagnostic boot gate is blocking normal guest execution.
int king_diagnostic_should_block(void) {
    return atomic_load(&g_king_diagnostic_block_boot) && !atomic_load(&g_king_diagnostic_complete);
}

// Call from the Swift diagnostic path before running the probe: block front_ios_boot()
// from starting dm_main() until the diagnostic completes or is cleared.
void king_diagnostic_set_block(int block) {
    if (block) atomic_store(&g_king_diagnostic_complete, 0);
    atomic_store(&g_king_diagnostic_block_boot, block ? 1 : 0);
}

// Call from the Swift diagnostic path when the probe completes: release the boot gate.
void king_diagnostic_set_complete(int complete) {
    atomic_store(&g_king_diagnostic_complete, complete ? 1 : 0);
}

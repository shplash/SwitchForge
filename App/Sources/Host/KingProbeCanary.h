#ifndef SWITCHFORGE_KING_PROBE_CANARY_H
#define SWITCHFORGE_KING_PROBE_CANARY_H

#include <stdint.h>

#define KING_PROBE_CANARY_COUNT 22
#define KING_PROBE_CANARY_SP 19
#define KING_PROBE_CANARY_LR 20
#define KING_PROBE_CANARY_X18 21

typedef struct {
    uint64_t before[KING_PROBE_CANARY_COUNT];
    uint64_t after[KING_PROBE_CANARY_COUNT];
} KingProbeCanaries;

static inline int dm_king_probe_canaries_preserved(const KingProbeCanaries *state) {
    if (!state || !state->before[KING_PROBE_CANARY_SP] ||
        (state->before[KING_PROBE_CANARY_SP] & 15) ||
        !state->before[KING_PROBE_CANARY_LR]) return 0;
    for (unsigned i = 0; i < KING_PROBE_CANARY_COUNT; ++i)
        if (state->before[i] != state->after[i]) return 0;
    return 1;
}

uint32_t dm_king_probe_invoke(uint32_t (*function)(void), KingProbeCanaries *canaries);

#endif

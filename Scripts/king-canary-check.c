#include "KingProbeCanary.h"
#include <stdio.h>
#include <stdlib.h>

__attribute__((naked)) static uint32_t preserving(void) {
    __asm__("mov w0, #64\nret");
}
__attribute__((naked)) static uint32_t corrupting(void) {
    __asm__("mov x19, #1\nfmov d8, xzr\nsub sp, sp, #16\nmov w0, #64\nmov x16, x30\nmov x30, #1\nbr x16");
}
static void require(int ok, const char *message) {
    if (!ok) { fprintf(stderr, "FAIL: %s\n", message); exit(1); }
}
int main(void) {
    KingProbeCanaries state = {0};
    require(dm_king_probe_invoke(preserving, &state) == 64, "preserving return");
    for (unsigned i = 0; i < KING_PROBE_CANARY_COUNT; i++)
        require(state.before[i] == state.after[i], "preserving canary");
    require((state.before[19] & 15) == 0, "aligned SP");
    require(dm_king_probe_invoke(corrupting, &state) == 64, "corrupting return");
    for (unsigned i = 0; i < KING_PROBE_CANARY_COUNT; i++) {
        int changed = i == 0 || i == 11 || i == 19 || i == 20;
        require((state.before[i] != state.after[i]) == changed, "callee-saved/SP/LR corruption detected");
    }
    puts("PASS: native ARM64 canaries detect x19, d8, SP and LR damage and restore caller ABI");
    return 0;
}

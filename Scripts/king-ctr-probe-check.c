#include "KingCTRProbe.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static uint8_t text[0x13bb80], patch[128];
static void require(int ok, const char *message) {
    if (!ok) { fprintf(stderr, "FAIL: %s\n", message); exit(1); }
}
static void put(uint8_t *p, uint32_t value) {
    for (unsigned i = 0; i < 4; i++) p[i] = value >> (i * 8);
}
static uint32_t branch(int64_t from, int64_t to) {
    return 0x14000000 | ((uint32_t)((to - from) / 4) & 0x03ffffff);
}
int main(void) {
    const int64_t offset = 0x200000;
    const uint64_t key = 0x1fc000, begin = offset + 12;
    SFGateRecord gate = {(int64_t)begin + 64, SF_KING_CTR_SOURCE, SF_GATE_CTR, 9, 0};
    put(text + SF_KING_CTR_SOURCE, branch(SF_KING_CTR_SOURCE, offset));
    uint32_t arithmetic[] = {0x53104d29, 0x5280008a, 0x1ac92149};
    for (unsigned i = 0; i < 3; i++) put(text + SF_KING_CTR_SOURCE + 4 + i * 4, arithmetic[i]);
    put(patch, 0x52800009 | (0xc004u << 5));
    put(patch + 4, 0x72a00009 | (0x8444u << 5));
    put(patch + 8, branch(offset + 8, SF_KING_CTR_SOURCE + 4));
    int64_t pages = (int64_t)(key >> 12) - (int64_t)((begin + 40) >> 12);
    uint32_t imm = (uint32_t)pages & 0x1fffff;
    uint32_t thunk[] = {0xa9bf7bfd, 0x14000007, 0x53104d29, 0x5280008a, 0x1ac92149,
        0x2a0903e0, 0xa8c17bfd, 0xd65f03c0, 0xa9bf7bfd, 0xd53bd07e,
        0x9000001d | ((imm & 3) << 29) | ((imm >> 2) << 5),
        0xf9400fbd, 0x8b1d03de, 0xf94003de, 0xf94003fd, 0xd63f03c0, 0xa8c17bfd, 0x17fffff1};
    for (unsigned i = 0; i < sizeof thunk / sizeof *thunk; i++) put(patch + 12 + i * 4, thunk[i]);
    uint64_t entry = 0;
    require(!sf_king_ctr_probe_validate(text, sizeof text, patch, sizeof patch, offset, key, &gate, &entry), "valid thunk");
    require(entry == begin && SF_KING_CTR_EXPECTED == 64, "entry and DminLine arithmetic");
    for (unsigned i = 0; i < 84; i += 4) {
        patch[i] ^= 1;
        require(sf_king_ctr_probe_validate(text, sizeof text, patch, sizeof patch, offset, key, &gate, &entry) != NULL, "corrupted rewrite/thunk rejected");
        patch[i] ^= 1;
    }
    gate.argument = 8;
    require(sf_king_ctr_probe_validate(text, sizeof text, patch, sizeof patch, offset, key, &gate, &entry) != NULL, "wrong gate register rejected");
    gate.argument = 9;
    require(sf_king_ctr_probe_validate(text, sizeof text, patch, 83, offset, key, &gate, &entry) != NULL, "truncated patch rejected");
    require(sf_king_ctr_probe_validate(text, sizeof text, patch, sizeof patch, -offset, key, &gate, &entry) != NULL, "unsupported front patch rejected");
    text[SF_KING_CTR_SOURCE + 4] ^= 1;
    require(sf_king_ctr_probe_validate(text, sizeof text, patch, sizeof patch, offset, key, &gate, &entry) != NULL, "changed SDK prefix rejected");
    puts("PASS: 28 CTR profile, signed thunk, source prefix, descriptor and corruption checks");
    return 0;
}

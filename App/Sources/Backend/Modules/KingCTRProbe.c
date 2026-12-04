#include "KingCTRProbe.h"

static uint32_t word(const uint8_t *p) {
    return (uint32_t)p[0] | (uint32_t)p[1] << 8 | (uint32_t)p[2] << 16 | (uint32_t)p[3] << 24;
}

static int64_t target(uint32_t instruction, int64_t pc) {
    int64_t displacement = instruction & 0x03ffffff;
    if (displacement & 0x02000000) displacement -= 0x04000000;
    return pc + displacement * 4;
}

const char *sf_king_ctr_probe_validate(const uint8_t *text, uint64_t text_length,
    const uint8_t *patch, uint64_t patch_length, int64_t patch_offset,
    uint64_t key_page, const SFGateRecord *gate, uint64_t *entry) {
    if (!text || !patch || !gate || !entry || patch_offset < 0 ||
        patch_length > INT64_MAX - (uint64_t)patch_offset || key_page > INT64_MAX ||
        text_length < SF_KING_CTR_SOURCE + 16 || gate->kind != SF_GATE_CTR ||
        gate->argument != 9 || gate->orig_offset != SF_KING_CTR_SOURCE ||
        gate->ret_offset < 64 || gate->reserved)
        return "The signed SDK CTR probe descriptor is missing or invalid; rebuild this game IPA.";
    uint64_t begin = (uint64_t)gate->ret_offset - 64;
    if (begin < (uint64_t)patch_offset || begin - (uint64_t)patch_offset > patch_length ||
        72 > patch_length - (begin - (uint64_t)patch_offset))
        return "The CTR probe thunk is outside the signed patch.";
    const uint8_t *p = patch + begin - (uint64_t)patch_offset;
    const uint32_t thunk[] = {0xa9bf7bfd, 0x14000007, 0x53104d29, 0x5280008a,
        0x1ac92149, 0x2a0903e0, 0xa8c17bfd, 0xd65f03c0};
    for (unsigned i = 0; i < 8; i++)
        if (word(p + i * 4) != thunk[i]) return "The CTR arithmetic thunk bytes do not match.";
    int64_t pages = (int64_t)(key_page >> 12) - (int64_t)((begin + 40) >> 12);
    if (pages < -(1 << 20) || pages >= (1 << 20)) return "The CTR gate key page is out of reach.";
    uint32_t imm = (uint32_t)pages & 0x1fffff;
    const uint32_t stub[] = {0xa9bf7bfd, 0xd53bd07e,
        0x9000001d | ((imm & 3) << 29) | ((imm >> 2) << 5),
        0xf9400fbd, 0x8b1d03de, 0xf94003de, 0xf94003fd, 0xd63f03c0,
        0xa8c17bfd, 0x17fffff1};
    for (unsigned i = 0; i < 10; i++)
        if (word(p + 32 + i * 4) != stub[i]) return "The CTR generated gate stub bytes do not match.";
    const uint8_t *source = text + SF_KING_CTR_SOURCE;
    if ((word(source) & 0xfc000000) != 0x14000000 ||
        word(source + 4) != thunk[2] || word(source + 8) != thunk[3] || word(source + 12) != thunk[4])
        return "The SDK CTR consumer prefix does not match the inspected build.";
    int64_t original = target(word(source), SF_KING_CTR_SOURCE);
    if (original < patch_offset || (uint64_t)(original - patch_offset) > patch_length ||
        12 > patch_length - (uint64_t)(original - patch_offset))
        return "The SDK CTR rewrite stub is outside the signed patch.";
    const uint8_t *s = patch + original - patch_offset;
    if (word(s) != (0x52800009 | (0xc004u << 5)) ||
        word(s + 4) != (0x72a00009 | (0x8444u << 5)) ||
        (word(s + 8) & 0xfc000000) != 0x14000000 ||
        target(word(s + 8), original + 8) != SF_KING_CTR_SOURCE + 4)
        return "The SDK CTR constant rewrite does not match the selected profile.";
    *entry = begin;
    return NULL;
}

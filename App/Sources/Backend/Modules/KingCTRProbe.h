#ifndef SWITCHFORGE_KING_CTR_PROBE_H
#define SWITCHFORGE_KING_CTR_PROBE_H

#include "ModuleGateTable.h"

#define SF_KING_CTR_PROFILE UINT32_C(0x8444c004)
#define SF_KING_CTR_SOURCE UINT64_C(0x13bb64)
#define SF_KING_CTR_EXPECTED (4u << ((SF_KING_CTR_PROFILE >> 16) & 15))

const char *sf_king_ctr_probe_validate(const uint8_t *text, uint64_t text_length,
    const uint8_t *patch, uint64_t patch_length, int64_t patch_offset,
    uint64_t key_page, const SFGateRecord *gate, uint64_t *entry);

#endif

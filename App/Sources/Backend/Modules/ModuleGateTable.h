#ifndef SWITCHFORGE_MODULE_GATE_TABLE_H
#define SWITCHFORGE_MODULE_GATE_TABLE_H

#include <stddef.h>
#include <stdint.h>

#define SF_GATE_TABLE_CAPACITY 8192
#define SF_GATE_HEADER_BYTES 64
#define SF_GATE_RECORD_BYTES 32
#define SF_GATE_REGION_BYTES 0x44000

enum { SF_GATE_SVC = 1, SF_GATE_CNTPCT = 2, SF_GATE_CNTVCT = 3, SF_GATE_CTR = 4, SF_GATE_OBS = 5, SF_GATE_SPIN = 6 };

typedef struct {
    int64_t ret_offset;
    uint64_t orig_offset;
    uint32_t kind;
    uint32_t argument;
    uint64_t reserved;
} SFGateRecord;

const char *sf_gate_table_read(const uint8_t *section, size_t length, uint32_t *count);
void sf_gate_record_decode(const uint8_t *section, uint32_t index, SFGateRecord *record);
const char *sf_gate_table_write(uint8_t *section, size_t capacity,
                                const SFGateRecord *records, uint32_t count);
const char *sf_gate_copied_validate(const SFGateRecord *gate,
                                    const uint8_t *text, size_t text_length,
                                    const uint8_t *patch, size_t patch_length,
                                    int64_t patch_offset, uint64_t key_page_offset,
                                    uint32_t gate_key_index);

#endif

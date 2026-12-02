#ifndef SWITCHFORGE_MODULE_INDEX_V3_H
#define SWITCHFORGE_MODULE_INDEX_V3_H

#include <stddef.h>
#include <stdint.h>

#define SF_MODULE_V3_CAPACITY 14
#define SF_MODULE_V3_PIECE_CAPACITY 48
#define SF_MODULE_V3_HEADER_BYTES 64
#define SF_MODULE_V3_MODULE_BYTES 144
#define SF_MODULE_V3_PIECE_BYTES 40
#define SF_MODULE_V3_REGION_BYTES 0x1000

typedef struct {
    uint32_t kind;
    uint8_t name[12];
    uint64_t offset;
    uint64_t length;
    uint64_t reserved;
} SFModuleV3Piece;

typedef struct {
    char name[16];
    uint8_t build_id[16];
    uint32_t first_piece;
    uint32_t piece_count;
    uint32_t first_gate;
    uint32_t gate_count;
    uint32_t flags;
    uint32_t reserved_u32;
    int64_t patch_delta;
    uint64_t image_size;
    uint64_t file_image_len;
    uint64_t back_off;
    uint64_t back_len;
    uint64_t key_page_off;
    uint64_t text_end;
    uint64_t ro_offset;
    uint64_t data_offset;
    uint32_t key_indices[4];
} SFModuleV3;

_Static_assert(sizeof(SFModuleV3Piece) == SF_MODULE_V3_PIECE_BYTES, "piece record size");
_Static_assert(sizeof(SFModuleV3) == SF_MODULE_V3_MODULE_BYTES, "module record size");

typedef struct {
    uint32_t count;
    uint32_t piece_count;
    uint32_t gate_count;
    SFModuleV3 modules[SF_MODULE_V3_CAPACITY];
} SFModuleIndexV3;

const char *sf_module_index_v3_read(const uint8_t *section, size_t length, SFModuleIndexV3 *result);

#endif

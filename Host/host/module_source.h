#ifndef DM_MODULE_SOURCE_H
#define DM_MODULE_SOURCE_H

#include <stddef.h>
#include <stdint.h>

#include "../../App/Sources/Backend/Modules/ModuleGateTable.h"
#include "../../App/Sources/Backend/Modules/ModuleIndexV3.h"

typedef struct {
    const uint8_t *bytes;
    uint64_t length;
} dm_source_piece;

typedef struct {
    char name[16];
    uint8_t build_id[16];
    int64_t patch_off;
    uint64_t image_size, file_image_len, back_off, back_len, key_page_off;
    uint64_t text_end, ro_off, data_off;
    uint32_t key_idx[4];
    uint32_t piece_count;
    dm_source_piece pieces[4];
    uint32_t first_gate;
    uint32_t gate_count;
} dm_source_module;

const char *dm_module_source_open(const uint8_t *index, size_t index_length,
                                  const uint8_t *code, size_t code_length,
                                  const uint8_t *gates, size_t gate_length);
void dm_module_source_close(void);
int dm_module_source_active(void);
uint32_t dm_module_source_count(void);
const char *dm_module_source_name(uint32_t index);
const dm_source_module *dm_module_source_module(uint32_t index);
const char *dm_module_source_gate(const dm_source_module *module, uint32_t index,
                                  SFGateRecord *record);

#endif

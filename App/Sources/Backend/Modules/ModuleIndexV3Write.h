#ifndef SWITCHFORGE_MODULE_INDEX_V3_WRITE_H
#define SWITCHFORGE_MODULE_INDEX_V3_WRITE_H

#include <stddef.h>
#include <stdint.h>

#include "ModuleIndexV3.h"

const char *sf_module_index_v3_write(uint8_t *section, size_t capacity,
                                     const SFModuleV3 *modules, uint32_t module_count,
                                     const SFModuleV3Piece *pieces, uint32_t piece_count);

#endif

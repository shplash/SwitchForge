#ifndef SWITCHFORGE_MODULE_LAYOUT_H
#define SWITCHFORGE_MODULE_LAYOUT_H

#include "ModuleIndex.h"

#define SF_MODULE_PAGE 0x4000u
#define SF_MODULE_KEY_COUNT 4u

typedef struct {
    uint8_t build_id[16];
    uint64_t ro_offset;
    uint64_t data_offset;
    uint64_t initialized_end;
    uint64_t bss_end;
    uint64_t key_page_offset;
    uint64_t patch_size;
    uint32_t key_indices[SF_MODULE_KEY_COUNT];
    uint32_t gate_count;
} SFModuleLayoutMetadata;

typedef struct {
    SFIndexedModule stored;
    SFModuleLayoutMetadata metadata;
    uint64_t vm_size;
} SFModuleLayout;

const char * _Nullable sf_module_layout_validate(
    const uint8_t * _Nonnull section, size_t length, uint32_t ordinal,
    const SFModuleLayoutMetadata * _Nonnull metadata, SFModuleLayout * _Nonnull result);

#endif

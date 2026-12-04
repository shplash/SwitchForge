#ifndef SWITCHFORGE_MODULE_INDEX_H
#define SWITCHFORGE_MODULE_INDEX_H

#include <stddef.h>
#include <stdint.h>
#include "ModuleGateTable.h"

#define SF_MODULE_INDEX_CAPACITY 21

typedef struct {
    uint64_t offset;
    uint64_t length;
} SFModulePiece;

typedef struct {
    char name[16];
    uint8_t build_id[16];
    uint64_t image_base;
    uint64_t image_size;
    uint64_t text_end;
    uint64_t patch_offset;
    SFModulePiece text;
    SFModulePiece data;
    SFModulePiece patch;
    uint64_t vm_size;
    uint64_t initialized_size;
    uint64_t bss_size;
} SFIndexedModule;

typedef struct {
    uint32_t count;
    uint32_t version;
    SFIndexedModule modules[SF_MODULE_INDEX_CAPACITY];
} SFModuleIndex;

const char * _Nullable sf_module_index_read(const uint8_t * _Nullable section, size_t length,
                                           SFModuleIndex * _Nonnull result);

#endif

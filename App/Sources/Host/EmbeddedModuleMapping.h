#ifndef SWITCHFORGE_EMBEDDED_MODULE_MAPPING_H
#define SWITCHFORGE_EMBEDDED_MODULE_MAPPING_H

#include "../Backend/Modules/ModuleLayout.h"

typedef struct {
    uint8_t * _Nullable base;
    SFModuleLayout layout;
} SFEmbeddedModuleMapping;

const char * _Nullable sf_embedded_module_map(
    uint32_t ordinal, const SFModuleLayoutMetadata * _Nonnull metadata,
    SFEmbeddedModuleMapping * _Nonnull result);
int sf_embedded_module_unmap(SFEmbeddedModuleMapping * _Nonnull mapping);

#endif

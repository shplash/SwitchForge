#include "../Backend/Modules/ModuleGateTable.h"
#include "../Backend/Modules/ModuleIndex.h"
#include "../Backend/Modules/ModuleIndexV3.h"

#include <dlfcn.h>
#include <mach-o/getsect.h>
#include <mach-o/loader.h>
#include <string.h>

static uint32_t read_version(const uint8_t *section) {
    return (uint32_t)section[8] | (uint32_t)section[9] << 8 |
           (uint32_t)section[10] << 16 | (uint32_t)section[11] << 24;
}

const char *sf_loaded_module_index(uint32_t *count) {
    *count = 0;
    Dl_info info;
    if (!dladdr((const void *)&sf_loaded_module_index, &info) || !info.dli_fbase)
        return "SwitchForge could not locate its loaded executable.";
    const struct mach_header_64 *header = info.dli_fbase;
    if (header->magic != MH_MAGIC_64) return "SwitchForge could not read its executable header.";
    unsigned long length = 0;
    const uint8_t *section = getsectiondata(header, "__TEXT", "__dmcode", &length);
    static const uint8_t empty[0x1000];
    if (!section || (length >= sizeof empty && !memcmp(section, empty, sizeof empty))) return NULL;
    if ((uintptr_t)section % 0x4000) return "The embedded module reservation is misaligned.";
    SFModuleIndex index;
    const char *error = sf_module_index_read(section, length, &index);
    if (!error) *count = index.count;
    return error;
}

const char *sf_loaded_module_index_summary(uint32_t *version, uint32_t *modules, uint32_t *gates) {
    if (!version || !modules || !gates) return "SwitchForge was given no place to report the index.";
    *version = 0;
    *modules = 0;
    *gates = 0;
    Dl_info info;
    if (!dladdr((const void *)&sf_loaded_module_index_summary, &info) || !info.dli_fbase)
        return "SwitchForge could not locate its loaded executable.";
    const struct mach_header_64 *header = info.dli_fbase;
    if (header->magic != MH_MAGIC_64) return "SwitchForge could not read its executable header.";
    unsigned long length = 0, gateLength = 0;
    const uint8_t *section = getsectiondata(header, "__TEXT", "__dmcode", &length);
    static const uint8_t empty[0x1000];
    if (!section || (length >= sizeof empty && !memcmp(section, empty, sizeof empty))) return NULL;
    if ((uintptr_t)section % 0x4000) return "The embedded module reservation is misaligned.";
    if (length < 32 || memcmp(section, "DMMODIDX", 8))
        return "The embedded module index has an invalid signature.";
    uint32_t found = read_version(section);
    if (found == 1 || found == 2) {
        SFModuleIndex legacy;
        const char *error = sf_module_index_read(section, length, &legacy);
        if (error) return error;
        *version = found;
        *modules = legacy.count;
        return NULL;
    }
    if (found != 3) return "The embedded module index version is unsupported.";
    SFModuleIndexV3 index;
    const char *error = sf_module_index_v3_read(section, length, &index);
    if (error) return error;
    const uint8_t *gatesSection = getsectiondata(header, "__TEXT", "__dmmeta", &gateLength);
    uint32_t gateCount = 0;
    if (index.gate_count) {
        if (!gatesSection) return "The embedded module index expects gates, but none are stored.";
        error = sf_gate_table_read(gatesSection, gateLength, &gateCount);
        if (error) return error;
        if (gateCount != index.gate_count) return "The gate table does not match the module index.";
    } else if (gatesSection) {
        error = sf_gate_table_read(gatesSection, gateLength, &gateCount);
        if (error) return error;
        if (gateCount) return "The gate table holds records the module index does not describe.";
    }
    *version = 3;
    *modules = index.count;
    *gates = index.gate_count;
    return NULL;
}

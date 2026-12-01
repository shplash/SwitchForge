#include "../Backend/Modules/ModuleIndex.h"

#include <dlfcn.h>
#include <mach-o/getsect.h>
#include <mach-o/loader.h>
#include <string.h>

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

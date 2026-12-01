#include "EmbeddedModuleMapping.h"

#include <mach/mach.h>
#include <mach-o/getsect.h>
#include <mach-o/ldsyms.h>
#include <string.h>
#include <unistd.h>

static int remap_code(vm_address_t target, const uint8_t *source, vm_size_t size) {
    const vm_prot_t rx = VM_PROT_READ | VM_PROT_EXECUTE;
    vm_address_t address = target;
    vm_prot_t current = 0, maximum = 0;
    return vm_remap(mach_task_self(), &address, size, 0, VM_FLAGS_FIXED | VM_FLAGS_OVERWRITE,
                    mach_task_self(), (vm_address_t)source, FALSE, &current, &maximum,
                    VM_INHERIT_NONE) == KERN_SUCCESS && address == target && current == rx &&
           vm_protect(mach_task_self(), address, size, TRUE, rx) == KERN_SUCCESS;
}

const char *sf_embedded_module_map(uint32_t ordinal, const SFModuleLayoutMetadata *metadata,
                                   SFEmbeddedModuleMapping *result) {
    *result = (SFEmbeddedModuleMapping){0};
    unsigned long length = 0;
    const uint8_t *section = getsectiondata(&_mh_execute_header, "__TEXT", "__dmcode", &length);
    if (!section || (uintptr_t)section % SF_MODULE_PAGE || sysconf(_SC_PAGESIZE) != SF_MODULE_PAGE)
        return "The loaded executable does not provide a 16 KB module reservation.";
    SFModuleLayout layout;
    const char *error = sf_module_layout_validate(section, length, ordinal, metadata, &layout);
    if (error) return error;

    vm_address_t base = 0;
    if (vm_allocate(mach_task_self(), &base, layout.vm_size, VM_FLAGS_ANYWHERE) != KERN_SUCCESS)
        return "Could not allocate a guest module range.";
    SFIndexedModule m = layout.stored;
    vm_address_t ro = base + layout.metadata.ro_offset;
    error = "Could not establish guest module memory protections.";
    if (vm_protect(mach_task_self(), base, layout.vm_size, TRUE, VM_PROT_READ | VM_PROT_WRITE) != KERN_SUCCESS)
        goto failed;
    memcpy((void *)ro, section + m.data.offset, layout.metadata.initialized_end - layout.metadata.ro_offset);
    if (vm_protect(mach_task_self(), ro, layout.metadata.data_offset - layout.metadata.ro_offset,
                   TRUE, VM_PROT_READ) != KERN_SUCCESS) goto failed;
    error = "Could not remap the signed guest code pages.";
    if (!remap_code(base, section + m.text.offset, m.text.length) ||
        (m.patch.length && !remap_code(base + m.patch_offset, section + m.patch.offset, m.patch.length)))
        goto failed;
    *result = (SFEmbeddedModuleMapping){(uint8_t *)base, layout};
    return NULL;

failed:
    if (vm_deallocate(mach_task_self(), base, layout.vm_size) != KERN_SUCCESS)
        return "Could not release the failed guest module mapping.";
    return error;
}

int sf_embedded_module_unmap(SFEmbeddedModuleMapping *mapping) {
    if (mapping->base && vm_deallocate(mach_task_self(), (vm_address_t)mapping->base,
                                       mapping->layout.vm_size) != KERN_SUCCESS) return 0;
    *mapping = (SFEmbeddedModuleMapping){0};
    return 1;
}

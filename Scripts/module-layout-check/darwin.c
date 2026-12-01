#include "../../Host/host/loader.c"
#include "EmbeddedModuleMapping.h"
#include "fixture.h"

#include <mach/mach.h>

struct dm_flags g_flag;

uint64_t resolve_import(module_t *m, const char *name) { (void)m; (void)name; abort(); }
int hle_implements(const char *name) { (void)name; abort(); }
void *hlecount_wrap(const char *kind, const char *name, void *fn) { (void)kind; (void)name; (void)fn; abort(); }
int svc_nro_deactivate(module_t *m) { (void)m; abort(); }
void gate_register(uint64_t ret, const char *kind, int arg, uint64_t orig) {
    (void)ret; (void)kind; (void)arg; (void)orig; abort();
}
void hlecount_seal(void) { abort(); }
void mtl_present_screen(uint32_t w, uint32_t h) { (void)w; (void)h; abort(); }
uint64_t now_ns(void) { abort(); }

static int region(vm_address_t address, vm_region_basic_info_data_64_t *info) {
    vm_address_t start = address;
    vm_size_t size = 0;
    mach_msg_type_number_t count = VM_REGION_BASIC_INFO_COUNT_64;
    mach_port_t object = MACH_PORT_NULL;
    kern_return_t status = vm_region_64(mach_task_self(), &start, &size, VM_REGION_BASIC_INFO_64,
                                        (vm_region_info_t)info, &count, &object);
    if (MACH_PORT_VALID(object)) mach_port_deallocate(mach_task_self(), object);
    if (status == KERN_INVALID_ADDRESS) return 0;
    require(status == KERN_SUCCESS, "vm_region_64");
    return start <= address && address - start < size;
}

static void protection(const uint8_t *ptr, vm_prot_t current, vm_prot_t maximum, const char *label) {
    vm_region_basic_info_data_64_t info;
    require(region((vm_address_t)ptr, &info), label);
    require(info.protection == current && info.max_protection == maximum, label);
    printf("%s: current %#x, max %#x\n", label, info.protection, info.max_protection);
}

int main(int argc, char **argv) {
    if (argc != 2) return 2;
    SFEmbeddedModuleMapping mapping;
    SFModuleLayoutMetadata bad = fixture;
    bad.gate_count = 1;
    require(sf_embedded_module_map(0, &bad, &mapping) != NULL && !mapping.base, "rejected gate metadata");
    const char *error = sf_embedded_module_map(0, &fixture, &mapping);
    require(!error, error);
    module_t m = {0};
    memcpy(m.name, mapping.layout.stored.name, sizeof m.name);
    m.base = mapping.base;
    m.size = mapping.layout.vm_size;
    read_layout(&m, argv[1]);
    char build_id[33];
    for (unsigned i = 0; i < 16; i++) snprintf(build_id + 2 * i, 3, "%02x", mapping.layout.stored.build_id[i]);
    require(!strcmp(m.build_id, build_id), "NxNative fixups build ID matches the manifest");
    require(m.text_end == mapping.layout.stored.text_end &&
            m.patch_off == (int64_t)mapping.layout.stored.patch_offset &&
            m.ro_off == mapping.layout.metadata.ro_offset && m.data_off == mapping.layout.metadata.data_offset &&
            m.key_page_off == mapping.layout.metadata.key_page_offset && m.key_page_size == SF_MODULE_PAGE,
            "NxNative fixups match the validated guest layout");
    for (unsigned i = 0; i < KEY_N; i++)
        require(m.key_idx[i] == mapping.layout.metadata.key_indices[i], "NxNative fixups thread-slot index");

    const vm_prot_t r = VM_PROT_READ, rw = r | VM_PROT_WRITE, rx = r | VM_PROT_EXECUTE;
    protection(m.base, rx, rx, "text RX");
    protection(m.base + 0x4000, r, r, "rodata R");
    protection(m.base + 0x8000, rw, rw, "initialized data RW");
    protection(m.base + 0xc000, rw, rw, "first full BSS page RW");
    protection(m.base + 0x1ffc000, rw, rw, "last BSS page RW");
    protection(m.base + 0x2004000, rx, rx, "patch RX");
    require(*(const uint32_t *)m.base == UINT32_C(0xd65f03c0), "text matches fixture");
    require(*(const uint32_t *)(m.base + 0x2004000) == UINT32_C(0xd65f03c0), "patch starts at guest offset");
    require(m.size == 0x2008000 && mapping.layout.stored.image_size == 0x10000, "compact stored image and large VM span");
    require(m.base[0x8020] == 0x5a && m.base[0xb002] == 0xa5, "initialized data matches fixture");
    static const uint8_t zero_page[0x4000];
    require(!memcmp(m.base + 0xb003, zero_page, 0xffd), "BSS starts at the unaligned end of initialized data");
    require(!memcmp(m.base + 0xc000, zero_page, sizeof zero_page) &&
            !memcmp(m.base + 0x1000000, zero_page, sizeof zero_page) &&
            !memcmp(m.base + 0x1ffc000, zero_page, sizeof zero_page), "first, middle and last BSS pages are initially zero");
    require(*(const uint64_t *)(m.base + 0x8000) == 0, "relocation slot initially zero");

    create_keys();
    install_key_page(&m);
    protection(m.base + 0x2000000, r, rw, "installed thread-slot page R");
    require(((const uint64_t *)(m.base + 0x2000000))[4] == (uint64_t)g_key18 * 8, "NxNative installed its thread slot");
    parse_dynamic(&m);
    require((const uint8_t *)m.dyn == m.base + 0x4100 && m.nsym == 1, "NxNative read MOD0 and dynamic tables");
    register_gates(&m, argv[1]);
    relocate(&m);
    require(*(const uint64_t *)(m.base + 0x8000) == (uintptr_t)(m.base + 0x8020), "NxNative relocated data-to-data");
    require(*(const uint64_t *)(m.base + 0x1fffff8) == (uintptr_t)(m.base + 0x2004000), "NxNative relocated the last BSS slot to the patch");
    require(!memcmp(m.base + 0x1ffc000, zero_page, 0x3ff8), "unrelocated BSS remains zero");
    free(m.symh);
    for (unsigned i = 0; i < KEY_N; i++) require(!pthread_key_delete(key_value(i)), "release test thread slot");
    vm_address_t base = (vm_address_t)mapping.base;
    require(sf_embedded_module_unmap(&mapping) && !mapping.base, "release guest module range");
    vm_region_basic_info_data_64_t info;
    require(!region(base, &info) && !region(base + 0x2004000, &info), "guest range is unmapped");
    printf("Signed Darwin mapping and NxNative relocation: %u assertions passed\n", checks);
    return 0;
}

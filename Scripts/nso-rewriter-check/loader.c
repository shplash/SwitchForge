/* On arm64 Darwin, exercise the vendored iOS signed mapping branch, not
 * the macOS loader's anonymous executable copy. The platform selection is
 * local to this harness; the iOS application and vendored sources are unchanged.
 * All module bytes are synthetic. Only host code is called. */
#include <TargetConditionals.h>
#if (!TARGET_OS_OSX || !defined(__arm64__)) && !defined(SWITCHFORGE_MAPPING_COMPILE_CHECK)
#error This fixture requires arm64 macOS
#endif
#include "../../Host/host/dm.h"
#include "../../Host/host/hle.h"
#include <CommonCrypto/CommonDigest.h>
#include <mach/mach.h>
#include <mach-o/getsect.h>
#include <mach-o/ldsyms.h>
#undef TARGET_OS_IPHONE
#define TARGET_OS_IPHONE 1
#include "../../Host/host/loader.c"
#include <assert.h>

struct dm_flags g_flag;
uint64_t resolve_import(module_t *m, const char *name) { (void)m; (void)name; abort(); }
int hle_implements(const char *name) { (void)name; abort(); }
void *hlecount_wrap(const char *kind, const char *name, void *fn) { (void)kind; (void)name; (void)fn; abort(); }
int svc_nro_deactivate(module_t *m) { (void)m; abort(); }
void hlecount_seal(void) { abort(); }
void mtl_present_screen(uint32_t w, uint32_t h) { (void)w; (void)h; abort(); }
uint64_t now_ns(void) { abort(); }

static const module_t *active;
static unsigned gate_count;

static uint64_t branch_target(const uint32_t *pc) {
    assert(*pc >> 26 == 5); // non-linking B
    int64_t words = *pc & 0x03ffffff;
    if (words & (1 << 25)) words -= 1 << 26;
    return (uintptr_t)pc + (uint64_t)(words * 4);
}

static uint64_t adrp_target(const uint32_t *pc) {
    assert((*pc & 0x9f00001f) == 0x9000001d); // adrp x29, key page
    int64_t pages = ((*pc >> 5) & 0x7ffff) * 4 + ((*pc >> 29) & 3);
    if (pages & (1 << 20)) pages -= 1 << 21;
    return ((uintptr_t)pc & ~UINT64_C(0xfff)) + (uint64_t)(pages * 4096);
}

void gate_register(uint64_t ret, const char *kind, int arg, uint64_t orig) {
    const char *kinds[] = {"svc", "cntpct", "cntvct"};
    const int args[] = {64, 20, 18};
    unsigned i = gate_count++;
    assert(i < 3);
    assert(!strcmp(kind, kinds[i]) && arg == args[i]);
    assert(orig == 8 + i * 4);
    uint64_t start = (uintptr_t)active->base + (uint64_t)(active->patch_off + 40 * (int64_t)i);
    assert(ret == start + 32);
    assert(branch_target((const uint32_t *)(active->base + orig)) == start);
    const uint32_t *stub = (const uint32_t *)(uintptr_t)start;
    assert(adrp_target(stub + 2) == (uintptr_t)active->base + active->key_page_off);
    assert(stub[3] == 0xf9400fbd); // ldr x29, [x29, #24] (KGATE)
    assert(stub[7] == 0xd63f03c0 && stub[8] == 0xa8c17bfd); // blr / registered return point
    assert(branch_target(stub + 9) == (uintptr_t)active->base + orig + 4);
}

static void protection(uint64_t at, vm_prot_t expect) {
    vm_address_t base = (vm_address_t)at;
    vm_size_t size = 0;
    vm_region_basic_info_data_64_t info;
    mach_msg_type_number_t count = VM_REGION_BASIC_INFO_COUNT_64;
    mach_port_t object = MACH_PORT_NULL;
    assert(vm_region_64(mach_task_self(), &base, &size, VM_REGION_BASIC_INFO_64,
                        (vm_region_info_t)&info, &count, &object) == KERN_SUCCESS);
    if (MACH_PORT_VALID(object)) mach_port_deallocate(mach_task_self(), object);
    assert(base <= at && at - base < size);
    assert(info.protection == expect && info.max_protection == expect);
    const vm_prot_t extra[] = {VM_PROT_WRITE, VM_PROT_EXECUTE};
    for (unsigned i = 0; i < sizeof extra / sizeof *extra; i++)
        if (!(expect & extra[i]))
            assert(vm_protect(mach_task_self(), (vm_address_t)at, 0x4000, FALSE, expect | extra[i]) == KERN_PROTECTION_FAILURE);
}

/* The real loader takes file paths. Materialize its inputs from this test
 * executable's signed sections, not a writable fixture metadata source. */
static void signed_sidecar(const char *dir, const char *name, const char *kind) {
    char section[17], path[1024];
    snprintf(section, sizeof section, "__%s_%s", name, kind);
    unsigned long size = 0;
    const uint8_t *bytes = getsectiondata(&_mh_execute_header, "__TEXT", section, &size);
    assert(bytes && size && bytes[size - 1] == '\n');
    int n = snprintf(path, sizeof path, "%s/%s.%s.tsv", dir, name, kind);
    assert(n > 0 && (size_t)n < sizeof path);
    FILE *f = fopen(path, "wb");
    assert(f && fwrite(bytes, 1, size, f) == size && fclose(f) == 0);
}

static void check(const char *dir, const char *name, int64_t patch, uint64_t key_page) {
    signed_sidecar(dir, name, "fixups");
    signed_sidecar(dir, name, "gates");
    module_t m = {0};
    strlcpy(m.name, name, sizeof m.name);
    read_layout(&m, dir);
    assert(m.patch_off == patch && m.key_page_off == key_page && m.key_page_size == 0x4000);
    assert(m.ro_off == 0x4000 && m.data_off == 0x8000 && m.text_end == 0x18);
    assert(!strcmp(m.build_id, "11111111111111111111111111111111"));
    for (unsigned i = 0; i < KEY_N; i++) assert(m.key_idx[i] == i);
    assert(m.file_image_len == (patch < 0 ? 0xc000 : 0));
    assert(m.image_size == (patch < 0 ? key_page + 0x4000 : 0));

    map_image(&m, dir);
    uint64_t base = (uintptr_t)m.base, patch_address = base + (uint64_t)patch;
    const vm_prot_t r = VM_PROT_READ, rw = r | VM_PROT_WRITE, rx = r | VM_PROT_EXECUTE;
    assert(m.size == (patch < 0 ? key_page + 0x4000 : (uint64_t)patch + 0x4000));
    assert(m.base[0x8100] == 0xa5 && m.base[0x8122] == 0x5a);
    assert(m.base[0x8123] == 0 && m.base[0xc000] == 0 && m.base[key_page - 1] == 0);
    protection(base, rx);
    protection(patch_address, rx);
    protection(base + 0x8000, rw);
    protection(base + 0xc000, rw);
    protection(base + key_page - 0x4000, rw);
    protection(base + key_page, r);
    for (unsigned k = 0; k < KEY_N; ++k)
        assert(((const uint64_t *)(m.base + key_page))[k] == (uint64_t)key_value(k) * 8);

    active = &m;
    gate_count = 0;
    register_gates(&m, dir);
    assert(gate_count == 3);
    active = NULL;
    parse_dynamic(&m);
    assert((const uint8_t *)m.dyn == m.base + 0x4100 && m.nsym == 1);
    relocate(&m);
    assert(*(const uint64_t *)(m.base + 0x8000) == base + 0x8100);
    free(m.symh);
    uint64_t pre = patch < 0 ? (uint64_t)-patch : 0;
    assert(vm_deallocate(mach_task_self(), (vm_address_t)(base - pre), m.size + pre) == KERN_SUCCESS);
}

int main(int argc, char **argv) {
    if (argc != 2) return 2;
    assert(sysconf(_SC_PAGESIZE) == 0x4000);
    unsetenv("DM_EMBED_TAG");
    create_keys();
    check(argv[1], "main", 0x20000, 0x10000);
    check(argv[1], "sdk", -0x1000000, 0x1200c000);
    for (unsigned k = 0; k < KEY_N; ++k) assert(pthread_key_delete(key_value(k)) == 0);
    puts("Vendored NxNative mapped signed trailing and front patches; six gate returns, sparse BSS, and two relative relocations checked");
    return 0;
}

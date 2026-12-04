#include <TargetConditionals.h>
#if (!TARGET_OS_OSX || !defined(__arm64__)) && !defined(SWITCHFORGE_INDEXED_COMPILE_CHECK)
#error This fixture requires native arm64 macOS
#endif
#include "../../Host/host/dm.h"
#include "../../Host/host/hle.h"
#include <CommonCrypto/CommonDigest.h>
#include <mach/mach.h>
#include <mach-o/getsect.h>
#include <mach-o/ldsyms.h>
#include <assert.h>
#include <dirent.h>
#include <time.h>
#undef TARGET_OS_IPHONE
#define TARGET_OS_IPHONE 1
#include "../../Host/host/loader.c"
#include "../../Host/host/hle.c"
#include "../../Host/host/thread.c"

struct dm_flags g_flag;
static unsigned seal_calls;
void *hlecount_wrap(const char *kind, const char *name, void *fn) { (void)kind; (void)name; (void)fn; abort(); }
int svc_nro_deactivate(module_t *m) { (void)m; abort(); }
void hlecount_seal(void) { assert(!getenv("DM_HLECOUNT")); seal_calls++; }
void mtl_present_screen(uint32_t w, uint32_t h) { (void)w; (void)h; abort(); }
uint64_t now_ns(void) {
    struct timespec t;
    assert(clock_gettime(CLOCK_MONOTONIC, &t) == 0);
    return (uint64_t)t.tv_sec * 1000000000 + (uint64_t)t.tv_nsec;
}

static uint64_t read64(const uint8_t *p) {
    uint64_t v = 0;
    for (unsigned i = 0; i < 8; i++) v |= (uint64_t)p[i] << (i * 8);
    return v;
}

static void protection(const char *name, const void *at, vm_size_t length, vm_prot_t expected) {
    uintptr_t start = (uintptr_t)at;
    assert(length && start <= UINTPTR_MAX - length);
    uintptr_t end = start + length, cursor = start;
    while (cursor < end) {
        vm_address_t base = cursor;
        vm_size_t size = 0;
        vm_region_basic_info_data_64_t info;
        mach_msg_type_number_t count = VM_REGION_BASIC_INFO_COUNT_64;
        mach_port_t object = MACH_PORT_NULL;
        assert(vm_region_64(mach_task_self(), &base, &size, VM_REGION_BASIC_INFO_64,
                            (vm_region_info_t)&info, &count, &object) == KERN_SUCCESS);
        if (MACH_PORT_VALID(object)) assert(mach_port_deallocate(mach_task_self(), object) == KERN_SUCCESS);
        assert(base <= cursor && size > cursor - base && base <= UINTPTR_MAX - size);
        uintptr_t region_end = (uintptr_t)base + size;
        fprintf(stderr, "vm_region %s requested=[%p,%p) region=[%p,%p) current=%#x max=%#x\n",
                name, (void *)start, (void *)end, (void *)(uintptr_t)base,
                (void *)region_end, info.protection, info.max_protection);
        assert(info.protection == expected);
        assert(info.max_protection == expected);
        assert((info.protection & (VM_PROT_WRITE | VM_PROT_EXECUTE)) != (VM_PROT_WRITE | VM_PROT_EXECUTE));
        cursor = region_end < end ? region_end : end;
    }
}

static void private_mapping(const char *name, const void *at, vm_size_t length) {
    uintptr_t start = (uintptr_t)at;
    assert(length && start <= UINTPTR_MAX - length);
    uintptr_t end = start + length, cursor = start;
    while (cursor < end) {
        vm_address_t base = cursor;
        vm_size_t size = 0;
        vm_region_extended_info_data_t info;
        mach_msg_type_number_t count = VM_REGION_EXTENDED_INFO_COUNT;
        mach_port_t object = MACH_PORT_NULL;
        assert(vm_region_64(mach_task_self(), &base, &size, VM_REGION_EXTENDED_INFO,
                            (vm_region_info_t)&info, &count, &object) == KERN_SUCCESS);
        if (MACH_PORT_VALID(object)) assert(mach_port_deallocate(mach_task_self(), object) == KERN_SUCCESS);
        assert(base <= cursor && size > cursor - base && base <= UINTPTR_MAX - size);
        uintptr_t region_end = (uintptr_t)base + size;
        fprintf(stderr, "vm_region %s requested=[%p,%p) region=[%p,%p) share_mode=%u external_pager=%u\n",
                name, (void *)start, (void *)end, (void *)(uintptr_t)base,
                (void *)region_end, info.share_mode, info.external_pager);
        assert((info.share_mode == SM_PRIVATE || info.share_mode == SM_PRIVATE_ALIASED) && !info.external_pager);
        cursor = region_end < end ? region_end : end;
    }
}

static void rx_remap(const char *name, const void *source, const void *target, vm_size_t size) {
    uintptr_t src = (uintptr_t)source, dst = (uintptr_t)target;
    assert(size && src <= UINTPTR_MAX - size && dst <= UINTPTR_MAX - size);
    assert(src + size <= dst || dst + size <= src);
    protection("signed RX source", source, size, VM_PROT_READ | VM_PROT_EXECUTE);
    protection("mapped RX target", target, size, VM_PROT_READ | VM_PROT_EXECUTE);
    fprintf(stderr, "observed RX remap %s source=[%p,%p) target=[%p,%p) size=%#lx copy=FALSE\n",
            name, source, (void *)(src + size), target, (void *)(dst + size), (unsigned long)size);
}

static void remap_probe(const void *from, vm_size_t size) {
    vm_address_t to = 0;
    vm_prot_t current = 0, maximum = 0;
    kern_return_t kr = vm_remap(mach_task_self(), &to, size, 0, VM_FLAGS_ANYWHERE,
                                mach_task_self(), (vm_address_t)from, TRUE,
                                &current, &maximum, VM_INHERIT_NONE);
    fprintf(stderr, "real W COW probe result=%d current=%#x max=%#x required=%#x\n",
            kr, current, maximum, VM_PROT_READ | VM_PROT_WRITE);
    if (kr == KERN_SUCCESS) assert(vm_deallocate(mach_task_self(), to, size) == KERN_SUCCESS);
}

static uint64_t branch_target(const uint32_t *pc) {
    assert(*pc >> 26 == 5);
    int64_t words = *pc & 0x03ffffff;
    if (words & 0x02000000) words -= 0x04000000;
    return (uintptr_t)pc + (uint64_t)(words * 4);
}

static uint64_t key_page_target(const uint32_t *pc) {
    assert((*pc & 0x9f00001f) == 0x9000001d);
    int64_t pages = ((*pc >> 5) & 0x7ffff) * 4 + ((*pc >> 29) & 3);
    if (pages & (1 << 20)) pages -= 1 << 21;
    return ((uintptr_t)pc & ~UINT64_C(0xfff)) + (uint64_t)(pages * 4096);
}

static void empty_directory(const char *path) {
    DIR *dir = opendir(path);
    assert(dir);
    struct dirent *entry;
    while ((entry = readdir(dir))) assert(!strcmp(entry->d_name, ".") || !strcmp(entry->d_name, ".."));
    assert(closedir(dir) == 0);
}

#include "execution.c"

int main(int argc, char **argv) {
    assert(argc == 3);
    assert(sysconf(_SC_PAGESIZE) == 0x4000);
    empty_directory(argv[1]);
    const char *overrides[] = {"DM_JIT_SERVE", "DM_ROMFS", "DM_NRO", "DM_FORCE_STRICT", "DM_EMBED_TAG", "DM_HLECOUNT", "DM_SYMCHECK", "DM_LOADHASH"};
    for (unsigned i = 0; i < sizeof overrides / sizeof *overrides; i++) assert(unsetenv(overrides[i]) == 0);
    FILE *oracle = fopen(argv[2], "rb");
    uint8_t expected[0x24000];
    assert(oracle && fread(expected, 1, sizeof expected, oracle) == sizeof expected);
    assert(fgetc(oracle) == EOF && !ferror(oracle) && fclose(oracle) == 0);
    assert(*(const uint32_t *)(expected + 0x4008) == 0x4124);
    assert(*(const uint32_t *)(expected + 0x400c) == 0xb124);
    assert(expected[0x8123] == 0x5a && expected[0x8124] == 0);
    char empty_path[PATH_MAX];
    strlcpy(empty_path, argv[2], sizeof empty_path);
    char *slash = strrchr(empty_path, '/');
    assert(slash);
    slash[1] = 0;
    assert(strlcat(empty_path, "rtld.patched.bin", sizeof empty_path) < sizeof empty_path);
    uint8_t empty_expected[0x20000];
    oracle = fopen(empty_path, "rb");
    assert(oracle && fread(empty_expected, 1, sizeof empty_expected, oracle) == sizeof empty_expected);
    assert(fgetc(oracle) == EOF && !ferror(oracle) && fclose(oracle) == 0);
    unsigned long code_size = 0, meta_size = 0;
    const uint8_t *code = getsectiondata(&_mh_execute_header, "__TEXT", "__dmcode", &code_size);
    const uint8_t *meta = getsectiondata(&_mh_execute_header, "__TEXT", "__dmmeta", &meta_size);
    assert(code && meta && code_size >= 0x1c000 && meta_size >= 192);
    assert(!((uintptr_t)code & 0x3fff) && !((uintptr_t)meta & 0x3fff));
    assert(!memcmp(code, "DMMODIDX", 8) && code[8] == 3);
    SFModuleIndexV3 decoded;
    assert(!sf_module_index_v3_read(code, code_size, &decoded));
    assert(decoded.count == 2 && decoded.piece_count == 6 && decoded.gate_count == 4);
    const SFModuleV3 *empty_layout = &decoded.modules[0], *main_layout = &decoded.modules[1];
    assert(!strcmp(empty_layout->name, "rtld") && empty_layout->patch_delta == 0x20000 &&
           empty_layout->image_size == 0x20000 && empty_layout->file_image_len == 0x8000 &&
           empty_layout->key_page_off == 0x10000 && empty_layout->text_end == 0x2540 &&
           empty_layout->ro_offset == 0x3000 && empty_layout->data_offset == 0x5000);
    assert(!strcmp(main_layout->name, "main") && main_layout->patch_delta == 0x20000 &&
           main_layout->image_size == 0x24000 && main_layout->file_image_len == 0xc000);
    const uint64_t offsets[] = {0x4000, 0x8000, 0xc000, 0xc000, 0x10000, 0x18000};
    const uint64_t lengths[] = {0x4000, 0x4000, 0, 0x4000, 0x8000, 0x4000};
    const uint64_t guest[] = {0, 0x4000, 0, 0, 0x4000, 0x20000};
    const uint8_t *oracle_bytes[] = {empty_expected, empty_expected, empty_expected,
                                     expected, expected, expected};
    for (unsigned i = 0; i < 6; i++) {
        const uint8_t *record = code + 64 + 2 * 144 + i * 40;
        assert(read64(record + 16) == offsets[i] && read64(record + 24) == lengths[i]);
        if (lengths[i]) {
            assert(!memcmp(code + offsets[i], oracle_bytes[i] + guest[i], lengths[i]));
            protection("signed source", code + offsets[i], lengths[i], VM_PROT_READ | VM_PROT_EXECUTE);
        }
    }
    assert(offsets[2] == offsets[3] && lengths[2] == 0);
    assert(decoded.modules[0].first_piece == 0 && decoded.modules[0].piece_count == 3 &&
           !decoded.modules[0].gate_count && decoded.modules[1].first_piece == 3 &&
           decoded.modules[1].first_gate == 0 && decoded.modules[1].gate_count == 4);
    unsigned char code_hash[CC_SHA256_DIGEST_LENGTH], meta_hash[CC_SHA256_DIGEST_LENGTH], after[CC_SHA256_DIGEST_LENGTH];
    assert(CC_SHA256(code, (CC_LONG)code_size, code_hash));
    assert(CC_SHA256(meta, (CC_LONG)meta_size, meta_hash));
    remap_probe(code + offsets[1], lengths[1]);
    fprintf(stderr, "entering real load_modules with empty fallback list\n");
    load_modules(argv[1], NULL, 0);
    assert(g_index_loaded == 1 && dm_module_source_active() && dm_module_source_count() == 2);
    assert(g_nmod == 2 && g_nloaded == 2 && g_mod_capacity == 2 && seal_calls == 1);
    assert(g_ngate == 4 && g_nstub == 0 && g_nforce == 0 && !g_hle_mask);
    module_t *empty_m = &g_mod[0], *m = &g_mod[1];
    const dm_source_module *empty_source = dm_module_source_module(0);
    const dm_source_module *source = dm_module_source_module(1);
    assert(empty_source && source && !strcmp(empty_source->name, "rtld") && !strcmp(source->name, "main"));
    assert(!strcmp(empty_m->name, "rtld") && !strcmp(m->name, "main"));
    assert(!strcmp(empty_m->build_id, "22222222222222222222222222222222"));
    assert(!strcmp(m->build_id, "11111111111111111111111111111111"));
    assert(empty_m->loaded && m->loaded && !empty_m->nro && !m->nro &&
           g_loaded[0] == empty_m && g_loaded[1] == m);
    assert(empty_m->size == sizeof empty_expected && empty_m->image_size == sizeof empty_expected &&
           empty_m->file_image_len == 0x8000 && empty_m->patch_off == 0x20000 &&
           empty_m->key_page_off == 0x10000 && empty_m->key_page_size == 0x4000);
    assert(empty_m->text_end == 0x2540 && empty_m->ro_off == 0x3000 && empty_m->data_off == 0x5000);
    assert(empty_source->piece_count == 3 && !empty_source->gate_count && !empty_source->pieces[2].length &&
           empty_source->pieces[2].bytes == source->pieces[0].bytes &&
           empty_source->patch_off == 0x20000 && empty_source->image_size == 0x20000);
    SFGateRecord empty_gate;
    assert(dm_module_source_gate(empty_source, 0, &empty_gate) != NULL);
    assert(m->size == sizeof expected && m->image_size == sizeof expected && m->file_image_len == 0xc000);
    assert(m->patch_off == 0x20000 && m->key_page_off == 0x10000 && m->key_page_size == 0x4000);
    assert(m->text_end == 0x1000 && m->ro_off == 0x4000 && m->data_off == 0x8000);
    assert((const uint8_t *)empty_m->dyn == empty_m->base + 0x3100 && empty_m->nsym == 1);
    assert((const uint8_t *)m->dyn == m->base + 0x4100 && m->nsym == 1);
    for (unsigned k = 0; k < KEY_N; k++) {
        assert(m->key_idx[k] == k && source->key_idx[k] == k);
        uint64_t value = (uint64_t)key_value(k) * 8;
        assert(value && ((const uint64_t *)(m->base + m->key_page_off))[k] == value);
        memcpy(expected + m->key_page_off + k * 8, &value, 8);
        unsigned slot = empty_m->key_idx[k];
        assert(slot < 0x800 && ((const uint64_t *)(empty_m->base + empty_m->key_page_off))[slot] == value);
        memcpy(empty_expected + empty_m->key_page_off + slot * 8, &value, 8);
    }
    uint64_t relative = (uintptr_t)m->base + 0x8100;
    memcpy(expected + 0x8000, &relative, 8);
    assert(!memcmp(empty_m->base, empty_expected, sizeof empty_expected));
    assert(!memcmp(m->base, expected, sizeof expected));
    assert(empty_source->pieces[1].length == 0x4000 && source->pieces[1].length == 0x8000);
    assert(!memcmp(empty_m->base + 0x4000, empty_source->pieces[1].bytes, 0x4000));
    fprintf(stderr, "anonymous RW memcpy rtld source=[%p,%p) target=[%p,%p) bytes=0x4000 equality=PASS\n",
            empty_source->pieces[1].bytes, empty_source->pieces[1].bytes + 0x4000,
            empty_m->base + 0x4000, empty_m->base + 0x8000);
    assert(!memcmp(m->base + 0x4000, source->pieces[1].bytes, 0x4000));
    assert(read64(m->base + 0x8000) == relative);
    assert(!memcmp(m->base + 0x8008, source->pieces[1].bytes + 0x4008, 0x8000 - 0x4008));
    fprintf(stderr, "anonymous RW memcpy main source=[%p,%p) target=[%p,%p) bytes=0x8000 equality=PASS relocated_slot=[%p,%p) relocated_value=%#llx\n",
            source->pieces[1].bytes, source->pieces[1].bytes + 0x8000,
            m->base + 0x4000, m->base + 0xc000, m->base + 0x8000, m->base + 0x8008,
            (unsigned long long)relative);
    const vm_prot_t rx = VM_PROT_READ | VM_PROT_EXECUTE, rw = VM_PROT_READ | VM_PROT_WRITE;
    assert(vm_protect(mach_task_self(), (vm_address_t)m->base, 0x4000, FALSE, rx | VM_PROT_WRITE) == KERN_PROTECTION_FAILURE);
    assert(vm_protect(mach_task_self(), (vm_address_t)(m->base + m->patch_off), 0x4000, FALSE, rx | VM_PROT_WRITE) == KERN_PROTECTION_FAILURE);
    assert(vm_protect(mach_task_self(), (vm_address_t)(m->base + 0x8000), 0x4000, FALSE, rw | VM_PROT_EXECUTE) == KERN_PROTECTION_FAILURE);
    assert(vm_protect(mach_task_self(), (vm_address_t)(m->base + m->key_page_off), 0x4000, FALSE, rw) == KERN_PROTECTION_FAILURE);
    assert(vm_protect(mach_task_self(), (vm_address_t)(m->base + m->key_page_off), 0x4000, FALSE, rx) == KERN_PROTECTION_FAILURE);
    private_mapping("anonymous RW memcpy rtld/W", empty_m->base + 0x4000, 0x4000);
    private_mapping("anonymous RW memcpy main/W", m->base + 0x4000, 0x8000);
    rx_remap("rtld/text", empty_source->pieces[0].bytes, empty_m->base, empty_source->pieces[0].length);
    rx_remap("main/text", source->pieces[0].bytes, m->base, source->pieces[0].length);
    rx_remap("main/patch", source->pieces[2].bytes, m->base + m->patch_off, source->pieces[2].length);
    uint32_t (*controlled)(void) = (uint32_t (*)(void))(empty_m->base + 0x100);
    uint32_t actual_return = controlled();
    fprintf(stderr, "executed ARM64 fixture leaf address=%p return=%#x expected=0x51a7\n",
            (void *)controlled, actual_return);
    assert(actual_return == 0x51a7);
    protection("empty mapped text", empty_m->base, 0x4000, VM_PROT_READ | VM_PROT_EXECUTE);
    protection("empty read-only text tail", empty_m->base + 0x3000, 0x1000, VM_PROT_READ | VM_PROT_EXECUTE);
    protection("empty mapped data", empty_m->base + 0x4000, 0x4000, VM_PROT_READ | VM_PROT_WRITE);
    protection("empty BSS", empty_m->base + 0x8000, 0x8000, VM_PROT_READ | VM_PROT_WRITE);
    protection("empty key page", empty_m->base + empty_m->key_page_off, 0x4000, VM_PROT_READ);
    protection("empty BSS after keys", empty_m->base + 0x14000, 0xc000, VM_PROT_READ | VM_PROT_WRITE);
    protection("mapped text", m->base, 0x4000, VM_PROT_READ | VM_PROT_EXECUTE);
    protection("mapped patch", m->base + m->patch_off, 0x4000, VM_PROT_READ | VM_PROT_EXECUTE);
    protection("mapped W", m->base + 0x4000, 0x8000, VM_PROT_READ | VM_PROT_WRITE);
    protection("sparse BSS", m->base + 0xc000, 0x4000, VM_PROT_READ | VM_PROT_WRITE);
    protection("key page", m->base + m->key_page_off, 0x4000, VM_PROT_READ);
    protection("sparse BSS after keys", m->base + 0x14000, 0xc000, VM_PROT_READ | VM_PROT_WRITE);
    const int kinds[] = {G_SVC, G_CNTPCT, G_CNTVCT};
    const int arguments[] = {64, 20, 18};
    for (unsigned i = 0; i < 3; i++) {
        SFGateRecord row;
        assert(!dm_module_source_gate(source, i, &row));
        uint64_t start = (uintptr_t)m->base + 0x20000 + i * 40;
        uint64_t ret = start + 32;
        assert(row.ret_offset == (int64_t)(0x20020 + i * 40) && row.orig_offset == 8 + i * 4);
        assert(row.kind == i + 1 && row.argument == (unsigned)arguments[i]);
        assert(branch_target((const uint32_t *)(m->base + row.orig_offset)) == start);
        const uint32_t *stub = (const uint32_t *)(uintptr_t)start;
        assert(key_page_target(stub + 2) == (uintptr_t)m->base + m->key_page_off);
        assert(stub[3] == 0xf9400fbd && stub[7] == 0xd63f03c0 && stub[8] == 0xa8c17bfd);
        assert(branch_target(stub + 9) == (uintptr_t)m->base + row.orig_offset + 4);
        unsigned slot = gate_h(ret);
        while (g_gate[slot].ret && g_gate[slot].ret != ret) slot = (slot + 1) & ((1u << GATE_BITS) - 1);
        assert(g_gate[slot].ret == ret && g_gate[slot].kind == kinds[i]);
        assert(g_gate[slot].arg == arguments[i] && g_gate[slot].orig == row.orig_offset);
    }
    SFGateRecord spin;
    assert(!dm_module_source_gate(source, 3, &spin));
    assert(spin.kind == SF_GATE_SPIN && !spin.argument && spin.orig_offset == 0x580);
    assert(!sf_gate_copied_validate(&spin, m->base, (size_t)m->text_end,
                                    m->base + m->patch_off, (size_t)source->pieces[2].length,
                                    m->patch_off, m->key_page_off, m->key_idx[KEY_KGATE]));
    uint64_t spin_ret = (uintptr_t)m->base + spin.ret_offset;
    unsigned spin_slot = gate_h(spin_ret);
    while (g_gate[spin_slot].ret && g_gate[spin_slot].ret != spin_ret)
        spin_slot = (spin_slot + 1) & ((1u << GATE_BITS) - 1);
    assert(g_gate[spin_slot].ret == spin_ret && g_gate[spin_slot].kind == G_SPIN &&
           !g_gate[spin_slot].arg && g_gate[spin_slot].orig == 0x580);
    fprintf(stderr, "signed producer SPIN descriptor validated and registered; fixture backoff callback uses deterministic per-thread poll release\n");
    execute_x18(m);
    assert(CC_SHA256(code, (CC_LONG)code_size, after) && !memcmp(after, code_hash, sizeof after));
    assert(CC_SHA256(meta, (CC_LONG)meta_size, after) && !memcmp(after, meta_hash, sizeof after));
    assert(vm_deallocate(mach_task_self(), (vm_address_t)empty_m->base, empty_m->size) == KERN_SUCCESS);
    assert(vm_deallocate(mach_task_self(), (vm_address_t)m->base, m->size) == KERN_SUCCESS);
    for (unsigned k = 0; k < KEY_N; k++) assert(pthread_key_delete(key_value(k)) == 0);
    free(empty_m->symh);
    free(m->symh);
    free(g_mod);
    free(g_loaded);
    free(g_force_hits);
    free(g_fidx);
    dm_module_source_close();
    printf("PASS: signed v3 load_modules executed ARM64 leaf return=%#x and actual producer-generated x18/w18, memory/writeback, branch/call, TLS/TLR/CTR, x18 counter and SPIN paths on two pthreads with GP/SIMD/flags/SP/LR/stack/host-x18 canaries; mapped gates, keys, sparse BSS and indexed RELATIVE relocation; no King guest code executed\n", actual_return);
    return 0;
}

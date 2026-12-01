/* Exercise the vendored sidecar readers, without mapping or executing a guest. */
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

static const uint64_t fake_base = UINT64_C(0x100000000);
static int64_t expected_patch;
static unsigned gate_count;

void gate_register(uint64_t ret, const char *kind, int arg, uint64_t orig) {
    const char *kinds[] = {"svc", "cntpct", "cntvct"};
    const int args[] = {64, 20, 18};
    unsigned i = gate_count++;
    assert(i < 3);
    assert(!strcmp(kind, kinds[i]) && arg == args[i]);
    assert(orig == 8 + i * 4);
    assert(ret == fake_base + (uint64_t)(expected_patch + 32 + 40 * (int64_t)i));
}

static void check(const char *dir, const char *name, int64_t patch, uint64_t key_page) {
    module_t m = {0};
    strlcpy(m.name, name, sizeof m.name);
    m.base = (uint8_t *)(uintptr_t)fake_base; // register_gates adds to it; no dereference
    read_layout(&m, dir);
    assert(m.patch_off == patch && m.key_page_off == key_page && m.key_page_size == 0x4000);
    assert(m.ro_off == 0x4000 && m.data_off == 0x8000 && m.text_end == 0x18);
    assert(!strcmp(m.build_id, "11111111111111111111111111111111"));
    for (unsigned i = 0; i < KEY_N; i++) assert(m.key_idx[i] == i);
    assert(m.file_image_len == (patch < 0 ? 0xc000 : 0));
    assert(m.image_size == (patch < 0 ? key_page + 0x4000 : 0));
    expected_patch = patch;
    gate_count = 0;
    register_gates(&m, dir);
    assert(gate_count == 3);
}

int main(int argc, char **argv) {
    if (argc != 2) return 2;
    check(argv[1], "main", 0x20000, 0x10000);
    check(argv[1], "sdk", -0x1000000, 0x1200c000);
    puts("Vendored NxNative read both generated layouts and all six gates");
    return 0;
}

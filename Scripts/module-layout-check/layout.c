#include "fixture.h"

#include <string.h>

static uint8_t section[0x20000];

static void put64(size_t offset, uint64_t value) {
    for (unsigned i = 0; i < 8; i++) section[offset + i] = (uint8_t)(value >> (i * 8));
}

static void rejected(const SFModuleLayoutMetadata *meta, uint32_t ordinal, const char *message) {
    SFModuleLayout layout = {.vm_size = 1};
    const char *error = sf_module_layout_validate(section, sizeof section, ordinal, meta, &layout);
    require(error != NULL && layout.vm_size == 0, message);
}

int main(int argc, char **argv) {
    if (argc != 2) return 2;
    FILE *f = fopen(argv[1], "rb");
    if (!f) { perror(argv[1]); return 2; }
    size_t size = fread(section, 1, sizeof section, f);
    if (size != sizeof section || fgetc(f) != EOF || ferror(f) || fclose(f)) return 2;
    SFModuleLayout layout;
    const char *error = sf_module_layout_validate(section, sizeof section, 0, &fixture, &layout);
    require(!error, error);
    require(layout.stored.text.offset == 0x4000 && layout.stored.text.length == 0x4000, "stored text");
    require(layout.stored.data.offset == 0x8000 && layout.stored.data.length == 0x8000, "stored data");
    require(layout.stored.patch.offset == 0x10000 && layout.stored.patch_offset == 0x14000, "stored and guest patch offsets differ");
    require(layout.stored.image_size == 0x14000 && layout.vm_size == 0x1c000, "stored size is not the VM span");
    require(section[0xf003] == 0xa5, "last initialized byte survived compaction");
    static const uint8_t zero_padding[0xffc];
    require(!memcmp(section + 0xf004, zero_padding, sizeof zero_padding), "zero padding stops at the stored patch");
    section[0xf004] = 1;
    error = sf_module_layout_validate(section, sizeof section, 0, &fixture, &layout);
    require(error && !strcmp(error, "The signed patch alignment padding is not zero.") && !layout.vm_size,
            "nonzero alignment padding is rejected before mapping");
    section[0xf004] = 0;

    rejected(&fixture, 1, "invalid ordinal");
    SFModuleLayoutMetadata bad = fixture;
    bad.build_id[0] ^= 1;
    rejected(&bad, 0, "build ID mismatch");
    bad = fixture; bad.gate_count = 1;
    rejected(&bad, 0, "unsupported gates");
    bad = fixture; bad.key_indices[0] = bad.key_indices[1];
    rejected(&bad, 0, "duplicate key indices");
    bad = fixture; bad.key_indices[0] = 0x800;
    rejected(&bad, 0, "thread slot outside key page");
    bad = fixture; bad.patch_size = UINT64_MAX;
    rejected(&bad, 0, "oversized patch");
    bad = fixture; bad.initialized_end = UINT64_MAX;
    rejected(&bad, 0, "oversized data");
    bad = fixture; bad.data_offset = 0x4004;
    rejected(&bad, 0, "writable range sharing read-only page");
    bad = fixture; bad.key_page_offset = 0xc000;
    rejected(&bad, 0, "BSS overlaps key page");
    bad = fixture; bad.key_page_offset = 0x14000;
    rejected(&bad, 0, "key page overlaps patch");

    static const struct { size_t offset; uint64_t value; const char *name; } mutations[] = {
        {0x4000, 0x100d4000001, "SVC in text"},
        {0x10000, 0xd53bd040, "system register read in patch"},
        {0x4000, UINT64_MAX, "MOD0 pointer out of bounds"},
        {0x4100, UINT64_MAX, "bad MOD0 magic"},
        {0x4108, 0xffffffff0000af04, "bad MOD0 BSS end"},
        {0x8108, UINT64_MAX, "string table out of bounds"},
        {0x8118, 0x4100, "symbol table overlaps dynamic table"},
        {0x8138, UINT64_MAX, "RELA table size overflow"},
        {0x8170, 36, "unimplemented RELR table"},
        {0x8178, 1, "missing dynamic terminator"},
        {0x8200, 1, "nonempty null symbol"},
        {0x8300, 0x200, "relocation would write text"},
        {0x8300, 0x4300, "relocation would overwrite its table"},
        {0x8300, 0x10000, "relocation would write key page"},
        {0x8300, 0x14000, "relocation would write patch"},
        {0x8308, UINT64_C(0x100000403), "unexpected symbol index"},
        {0x8310, UINT64_MAX, "negative addend"},
        {0x8318, 0x8000, "duplicate relocation target"},
    };
    for (size_t i = 0; i < sizeof mutations / sizeof mutations[0]; i++) {
        uint8_t saved[8];
        memcpy(saved, section + mutations[i].offset, sizeof saved);
        put64(mutations[i].offset, mutations[i].value);
        rejected(&fixture, 0, mutations[i].name);
        memcpy(section + mutations[i].offset, saved, sizeof saved);
    }
    require(sf_module_layout_validate(section, sizeof section, 0, &fixture, &layout) == NULL, "restored valid fixture");
    printf("Module layout: %u assertions passed\n", checks);
    return 0;
}

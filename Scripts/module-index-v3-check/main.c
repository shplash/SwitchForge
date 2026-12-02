#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "ModuleIndexV3.h"
#include "ModuleIndexV3Write.h"

static int checks;

static void require(int ok, const char *why) {
    if (!ok) { fprintf(stderr, "FAIL: %s\n", why); exit(1); }
    checks++;
}

static void put32(uint8_t *bytes, uint32_t value) {
    for (unsigned i = 0; i < 4; i++) bytes[i] = (uint8_t)(value >> (i * 8));
}

static void put64(uint8_t *bytes, uint64_t value) {
    for (unsigned i = 0; i < 8; i++) bytes[i] = (uint8_t)(value >> (i * 8));
}

static void set_piece(SFModuleV3Piece *piece, uint32_t kind, uint64_t offset, uint64_t length) {
    memset(piece, 0, sizeof *piece);
    piece->kind = kind;
    piece->offset = offset;
    piece->length = length;
    memcpy(piece->name, "x0", 2);
}

static void make_module(SFModuleV3 *module, const char *name, uint8_t seed,
                        uint32_t first_piece, int64_t delta, int back) {
    memset(module, 0, sizeof *module);
    memcpy(module->name, name, strlen(name));
    for (unsigned i = 0; i < 16; i++) module->build_id[i] = (uint8_t)(seed + i);
    module->first_piece = first_piece;
    module->piece_count = back ? 4 : 3;
    module->patch_delta = delta;
    module->image_size = delta < 0 ? (back ? 0x12014000 : 0x12010000) : 0xc000;
    module->file_image_len = 0x8000;
    module->back_off = back ? 0x12010000 : 0;
    module->back_len = back ? 0x4000 : 0;
    module->key_page_off = delta < 0 ? 0x1200c000 : 0x8000;
    module->text_end = 0x1000;
    module->ro_offset = 0x4000;
    module->data_offset = 0x8000;
    module->key_indices[0] = 4;
    module->key_indices[1] = 7;
    module->key_indices[2] = 11;
    module->key_indices[3] = 15;
}

static uint32_t make_basic(SFModuleV3 modules[2], SFModuleV3Piece pieces[8],
                           int64_t delta, int back) {
    memset(modules, 0, 2 * sizeof *modules);
    memset(pieces, 0, 8 * sizeof *pieces);
    make_module(&modules[0], "main", 0x10, 0, delta, back);
    make_module(&modules[1], "sdk", 0x40, back ? 4 : 3, 0x8000, 0);

    if (delta < 0) {
        set_piece(&pieces[0], 1, 0x8000, 0x4000);
        set_piece(&pieces[1], 2, 0xc000, 0x4000);
        set_piece(&pieces[2], 3, 0x4000, 0x4000);
        if (back) set_piece(&pieces[3], 4, 0x10000, 0x4000);
    } else {
        set_piece(&pieces[0], 1, 0x4000, 0x4000);
        set_piece(&pieces[1], 2, 0x8000, 0x4000);
        set_piece(&pieces[2], 3, 0xc000, 0x4000);
    }

    uint32_t first = back ? 4 : 3;
    set_piece(&pieces[first], 1, 0x14000, 0x4000);
    set_piece(&pieces[first + 1], 2, 0x18000, 0x4000);
    set_piece(&pieces[first + 2], 3, 0x1c000, 0x4000);
    return first + 3;
}

static const char *write_basic(uint8_t *section, size_t capacity, int64_t delta, int back) {
    SFModuleV3 modules[2];
    SFModuleV3Piece pieces[8];
    uint32_t piece_count = make_basic(modules, pieces, delta, back);
    return sf_module_index_v3_write(section, capacity, modules, 2, pieces, piece_count);
}

static int read_section(const uint8_t *section, size_t length, SFModuleIndexV3 *index) {
    return sf_module_index_v3_read(section, length, index) == NULL;
}

static uint32_t make_many(SFModuleV3 modules[15], SFModuleV3Piece pieces[45], uint32_t count) {
    memset(modules, 0, 15 * sizeof *modules);
    memset(pieces, 0, 45 * sizeof *pieces);
    for (uint32_t i = 0; i < count; i++) {
        char name[16];
        snprintf(name, sizeof name, "m%u", i);
        make_module(&modules[i], name, (uint8_t)(i + 1), i * 3, 0x8000, 0);
        uint64_t base = 0x4000 + (uint64_t)i * 0xc000;
        set_piece(&pieces[i * 3], 1, base, 0x4000);
        set_piece(&pieces[i * 3 + 1], 2, base + 0x4000, 0x4000);
        set_piece(&pieces[i * 3 + 2], 3, base + 0x8000, 0x4000);
    }
    return count * 3;
}

static uint32_t make_max(SFModuleV3 modules[14], SFModuleV3Piece pieces[48]) {
    memset(modules, 0, 14 * sizeof *modules);
    memset(pieces, 0, 48 * sizeof *pieces);
    uint32_t piece = 0;
    for (uint32_t i = 0; i < 6; i++) {
        char name[16];
        snprintf(name, sizeof name, "e%u", i);
        make_module(&modules[i], name, (uint8_t)(0x20 + i), piece, -0x10000, 1);
        modules[i].image_size = 0x88000;
        modules[i].back_off = 0x84000;
        modules[i].back_len = 0x4000;
        modules[i].key_page_off = 0x80000;
        uint64_t base = 0x4000 + (uint64_t)i * 0x10000;
        set_piece(&pieces[piece], 1, base + 0x4000, 0x4000);
        set_piece(&pieces[piece + 1], 2, base + 0x8000, 0x4000);
        set_piece(&pieces[piece + 2], 3, base, 0x4000);
        set_piece(&pieces[piece + 3], 4, base + 0xc000, 0x4000);
        piece += 4;
    }
    for (uint32_t j = 0; j < 8; j++) {
        uint32_t i = 6 + j;
        char name[16];
        snprintf(name, sizeof name, "e%u", i);
        make_module(&modules[i], name, (uint8_t)(0x20 + i), piece, 0x8000, 0);
        uint64_t base = 0x64000 + (uint64_t)j * 0xc000;
        set_piece(&pieces[piece], 1, base, 0x4000);
        set_piece(&pieces[piece + 1], 2, base + 0x4000, 0x4000);
        set_piece(&pieces[piece + 2], 3, base + 0x8000, 0x4000);
        piece += 3;
    }
    return piece;
}

static void make_manual(uint8_t *section) {
    memset(section, 0, SF_MODULE_V3_REGION_BYTES);
    memcpy(section, "DMMODIDX", 8);
    put32(section + 8, 3);
    put32(section + 12, SF_MODULE_V3_HEADER_BYTES);
    put32(section + 16, 2);
    put32(section + 20, 6);
    put32(section + 24, 64 + 2 * 144 + 6 * 40);
    uint8_t *m = section + 64;
    memcpy(m, "main", 4);
    for (unsigned i = 0; i < 16; i++) m[16 + i] = (uint8_t)(i + 1);
    put32(m + 32, 0);
    put32(m + 36, 3);
    put64(m + 56, 0x8000);
    put64(m + 64, 0xc000);
    put64(m + 72, 0x8000);
    put64(m + 96, 0x8000);
    put64(m + 104, 0x1000);
    put64(m + 112, 0x4000);
    put64(m + 120, 0x8000);
    put32(m + 128, 4);
    put32(m + 132, 7);
    put32(m + 136, 11);
    put32(m + 140, 15);
    m += 144;
    memcpy(m, "sdk", 3);
    for (unsigned i = 0; i < 16; i++) m[16 + i] = (uint8_t)(0x40 + i);
    put32(m + 32, 3);
    put32(m + 36, 3);
    put64(m + 56, (uint64_t)-0x1000000);
    put64(m + 64, 0x12010000);
    put64(m + 72, 0x8000);
    put64(m + 96, 0x1200c000);
    put64(m + 104, 0x1000);
    put64(m + 112, 0x4000);
    put64(m + 120, 0x8000);
    put32(m + 128, 4);
    put32(m + 132, 7);
    put32(m + 136, 11);
    put32(m + 140, 15);
    uint8_t *p = section + 64 + 2 * 144;
    put32(p, 1);
    put64(p + 16, 0x4000);
    put64(p + 24, 0x4000);
    put32(p + 40, 2);
    put64(p + 56, 0x8000);
    put64(p + 64, 0x4000);
    put32(p + 80, 3);
    put64(p + 96, 0xc000);
    put64(p + 104, 0x4000);
    put32(p + 120, 1);
    put64(p + 136, 0x14000);
    put64(p + 144, 0x4000);
    put32(p + 160, 2);
    put64(p + 176, 0x18000);
    put64(p + 184, 0x4000);
    put32(p + 200, 3);
    put64(p + 216, 0x10000);
    put64(p + 224, 0x4000);
}

static uint32_t make_empty_trailing(SFModuleV3 modules[2], SFModuleV3Piece pieces[8]) {
    uint32_t count = make_basic(modules, pieces, 0x10000, 0);
    modules[0].image_size = 0x10000;
    modules[0].key_page_off = 0xc000;
    modules[0].text_end = 0x2800;
    modules[0].ro_offset = 0x3000;
    modules[0].data_offset = 0x5000;
    pieces[2].length = 0;
    for (uint32_t i = 3; i < count; i++) pieces[i].offset -= 0x8000;
    return count;
}

static void check_empty_trailing(uint8_t *section, size_t capacity) {
    SFModuleV3 modules[2];
    SFModuleV3Piece pieces[8];
    SFModuleIndexV3 index;
    for (uint64_t data = 0x5000; data <= 0x7000; data += 0x1000) {
        uint32_t count = make_empty_trailing(modules, pieces);
        modules[0].data_offset = data;
        const char *error = sf_module_index_v3_write(section, capacity, modules, 2, pieces, count);
        require(!error, error ? error : "empty trailing patch rejected");
        require(read_section(section, capacity, &index), "empty trailing patch did not round-trip");
        require(index.count == 2 && index.piece_count == 6 && !index.gate_count,
                "empty patch changed record counts");
        require(index.modules[0].patch_delta == 0x10000 && index.modules[0].image_size == 0x10000,
                "empty patch changed the guest extent");
        require(index.modules[0].ro_offset == 0x3000 && index.modules[0].data_offset == data,
                "4 KiB guest boundaries were rounded");
        require(index.modules[0].key_page_off + 0x4000 == index.modules[0].image_size,
                "empty patch lost the final slot page");
        size_t table = 64 + 2 * 144;
        require(!memcmp(section + table + 2 * 40 + 24, (uint8_t[8]){0}, 8) &&
                pieces[2].offset == pieces[3].offset && index.modules[1].first_piece == 3,
                "following module does not share the empty descriptor boundary");
    }

    const char *failures[] = {
        "empty text accepted", "empty initialized piece accepted", "gate on empty patch accepted",
        "empty front patch accepted", "inflated empty guest extent accepted",
        "misaligned empty descriptor accepted", "out-of-bounds empty descriptor accepted",
        "empty descriptor inside initialized bytes accepted", "noncanonical empty descriptor accepted",
        "RO overlapping actual text accepted", "writable data on RX page accepted",
        "non-4-KiB DATA accepted", "slot page overlapping initialized bytes accepted",
        "slot page beyond empty guest extent accepted", "overflowing slot page accepted",
        "out-of-range empty-module thread slot accepted", "duplicate empty-module thread slot accepted",
        "oversized initialized image accepted", "overflowing empty descriptor accepted",
        "INT64_MIN empty patch offset accepted", "empty back patch accepted"
    };
    for (unsigned bad = 0; bad < sizeof failures / sizeof *failures; bad++) {
        uint32_t count = make_empty_trailing(modules, pieces);
        switch (bad) {
        case 0: pieces[0].length = 0; break;
        case 1: pieces[1].length = 0; break;
        case 2: modules[0].gate_count = 1; modules[1].first_gate = 1; break;
        case 3:
            count = make_basic(modules, pieces, -0x1000000, 0);
            pieces[2].length = 0; pieces[2].offset = pieces[0].offset;
            break;
        case 4: modules[0].image_size += 0x4000; break;
        case 5: pieces[2].offset += 4; break;
        case 6: pieces[2].offset = capacity + 0x4000; break;
        case 7: pieces[2].offset = pieces[1].offset; break;
        case 8: pieces[2].offset += 0x4000; break;
        case 9: modules[0].text_end = 0x3800; break;
        case 10: modules[0].data_offset = 0x3000; break;
        case 11: modules[0].data_offset = 0x5800; break;
        case 12: modules[0].data_offset = 0x4000; modules[0].key_page_off = 0x4000; break;
        case 13: modules[0].key_page_off = 0x10000; break;
        case 14: modules[0].key_page_off = UINT64_MAX - 0x3fff; break;
        case 15: modules[0].key_indices[3] = 0x800; break;
        case 16: modules[0].key_indices[3] = modules[0].key_indices[0]; break;
        case 17: modules[0].file_image_len = 0x14000; break;
        case 18: pieces[2].offset = UINT64_MAX - 0x3fff; break;
        case 19: modules[0].patch_delta = INT64_MIN; break;
        case 20:
            count = make_basic(modules, pieces, -0x1000000, 1);
            pieces[3].length = 0;
            break;
        }
        require(sf_module_index_v3_write(section, capacity, modules, 2, pieces, count) != NULL,
                failures[bad]);
    }
    make_empty_trailing(modules, pieces);
    require(!sf_module_index_v3_write(section, 0xc000, modules, 1, pieces, 3),
            "bounded empty descriptor at the end of the section rejected");
    require(read_section(section, 0xc000, &index) && index.count == 1,
            "one-past-section empty descriptor did not read");
}

int main(void) {
    static uint8_t section[0x200000];
    SFModuleIndexV3 index;
    const char *error;

    error = write_basic(section, sizeof section, 0x8000, 0);
    require(!error, error ? error : "valid trailing index was rejected");
    require(read_section(section, sizeof section, &index), "trailing index did not read");
    require(index.count == 2 && index.piece_count == 6 && index.gate_count == 0, "wrong trailing counts");
    require(index.modules[0].patch_delta == 0x8000, "positive delta not preserved");
    require(index.modules[0].first_piece == 0 && index.modules[0].piece_count == 3,
            "trailing first module references the wrong pieces");
    require(index.modules[1].first_piece == 3 && index.modules[1].piece_count == 3,
            "trailing second module references the wrong pieces");
    require(!memcmp(index.modules[0].name, "main", 4) &&
            !memcmp(index.modules[1].name, "sdk", 3), "module names not preserved");
    require(index.modules[0].build_id[0] == 0x10 && index.modules[0].build_id[15] == 0x1f,
            "build ID not preserved");
    require(index.modules[0].key_indices[0] == 4 && index.modules[0].key_indices[3] == 15,
            "thread-slot indices not preserved");

    error = write_basic(section, sizeof section, -0x1000000, 0);
    require(!error, error ? error : "valid front index was rejected");
    require(read_section(section, sizeof section, &index), "front index did not read");
    require(index.modules[0].patch_delta == -0x1000000, "negative delta not preserved");
    require(index.piece_count == 6, "front index piece count");

    error = write_basic(section, sizeof section, -0x1000000, 1);
    require(!error, error ? error : "valid back-patch index was rejected");
    require(read_section(section, sizeof section, &index), "back-patch index did not read");
    require(index.piece_count == 7 && index.modules[0].piece_count == 4,
            "back-patch piece count");
    require(index.modules[0].back_off == 0x12010000 && index.modules[0].back_len == 0x4000,
            "back-patch fields not preserved");

    make_manual(section);
    require(read_section(section, sizeof section, &index), "manual serialized index did not read");
    require(index.count == 2 && index.piece_count == 6, "manual serialized index counts");
    require(index.modules[0].patch_delta == 0x8000 &&
            index.modules[1].patch_delta == -0x1000000, "manual serialized deltas");

    write_basic(section, sizeof section, 0x8000, 0);
    put32(section + 8, 2);
    require(!read_section(section, sizeof section, &index) && index.count == 0,
            "version 2 accepted by the v3 reader");

    write_basic(section, sizeof section, 0x8000, 0);
    put32(section + 24, 0);
    require(!read_section(section, sizeof section, &index), "bad index bytes accepted");

    write_basic(section, sizeof section, 0x8000, 0);
    put64(section + 32, 1);
    require(!read_section(section, sizeof section, &index), "nonzero header reserved bytes accepted");

    write_basic(section, sizeof section, 0x8000, 0);
    put64(section + 64 + 56, (uint64_t)INT64_MIN);
    require(!read_section(section, sizeof section, &index), "INT64_MIN delta accepted");

    write_basic(section, sizeof section, 0x8000, 0);
    put32(section + 64 + 128, 0x7ff);
    require(read_section(section, sizeof section, &index), "the largest thread slot rejected");

    write_basic(section, sizeof section, 0x8000, 0);
    put32(section + 64 + 128, 0x800);
    require(!read_section(section, sizeof section, &index), "a thread slot past the key page accepted");

    write_basic(section, sizeof section, 0x8000, 0);
    put64(section + 64 + 72, 0x10000);
    require(!read_section(section, sizeof section, &index), "a stored image beyond the guest image accepted");

    write_basic(section, sizeof section, 0x8000, 0);
    put64(section + 64 + 96, 0xc000);
    require(!read_section(section, sizeof section, &index), "a key page beyond the guest image accepted");

    write_basic(section, sizeof section, -0x1000000, 0);
    put64(section + 64 + 72, 0x12014000);
    require(!read_section(section, sizeof section, &index), "a front file image beyond the guest image accepted");

    write_basic(section, sizeof section, 0x8000, 0);
    put64(section + 64 + 2 * 144 + 2 * 40 + 16, 0x4000);
    require(!read_section(section, sizeof section, &index), "an overlapping trailing patch accepted");

    write_basic(section, sizeof section, 0x8000, 0);
    memcpy(section + 64 + 144, "main", 4);
    require(!read_section(section, sizeof section, &index), "duplicate module name accepted");

    write_basic(section, sizeof section, 0x8000, 0);
    put64(section + 64 + 2 * 144 + 32, 1);
    require(!read_section(section, sizeof section, &index), "nonzero piece reserved bytes accepted");

    write_basic(section, sizeof section, 0x8000, 0);
    put32(section + 64 + 2 * 144, 2);
    require(!read_section(section, sizeof section, &index), "pieces out of order accepted");

    write_basic(section, sizeof section, 0x8000, 0);
    put64(section + 64 + 2 * 144 + 3 * 40 + 16, 0x14001);
    require(!read_section(section, sizeof section, &index), "misaligned stored piece accepted");

    write_basic(section, sizeof section, -0x1000000, 1);
    put64(section + 64 + 80, 0x12014000);
    require(!read_section(section, sizeof section, &index), "back-patch end mismatch accepted");

    write_basic(section, sizeof section, -0x1000000, 1);
    put64(section + 64 + 88, 0);
    require(!read_section(section, sizeof section, &index), "missing back-patch length accepted");

    write_basic(section, sizeof section, -0x1000000, 1);
    put64(section + 64 + 96, UINT64_C(0xFFFFFFFFFFFFC000));
    require(!read_section(section, sizeof section, &index), "overflowing key page accepted");

    write_basic(section, sizeof section, -0x1000000, 1);
    put64(section + 64 + 80, UINT64_C(0xFFFFFFFFFFFFC000));
    require(!read_section(section, sizeof section, &index), "overflowing back patch accepted");

    write_basic(section, sizeof section, 0x8000, 0);
    memset(section + 64 + 16, 0, 16);
    require(!read_section(section, sizeof section, &index), "zero build ID accepted");

    write_basic(section, sizeof section, 0x8000, 0);
    section[64] = '/';
    require(!read_section(section, sizeof section, &index), "invalid module name accepted");

    write_basic(section, sizeof section, 0x8000, 0);
    put32(section + 64 + 32, 1);
    require(!read_section(section, sizeof section, &index), "wrong first piece accepted");

    write_basic(section, sizeof section, 0x8000, 0);
    put32(section + 64 + 36, 2);
    require(!read_section(section, sizeof section, &index), "two-piece module accepted");

    write_basic(section, sizeof section, 0x8000, 0);
    put32(section + 64 + 40, 1);
    require(!read_section(section, sizeof section, &index), "wrong first gate accepted");

    write_basic(section, sizeof section, 0x8000, 0);
    put32(section + 64 + 44, 8193);
    require(!read_section(section, sizeof section, &index), "oversized gate count accepted");

    write_basic(section, sizeof section, 0x8000, 0);
    put32(section + 64 + 48, 1);
    require(!read_section(section, sizeof section, &index), "nonzero module flags accepted");

    write_basic(section, sizeof section, 0x8000, 0);
    put32(section + 64 + 52, 1);
    require(!read_section(section, sizeof section, &index), "nonzero module reserved word accepted");

    write_basic(section, sizeof section, 0x8000, 0);
    put64(section + 64 + 72, 0x4000);
    require(!read_section(section, sizeof section, &index), "wrong stored byte count accepted");

    write_basic(section, sizeof section, 0x8000, 0);
    put64(section + 64 + 104, 0x5000);
    require(!read_section(section, sizeof section, &index), "text end past stored text accepted");

    write_basic(section, sizeof section, 0x8000, 0);
    put64(section + 64 + 2 * 144 + 2 * 40 + 16, 0xd000);
    require(!read_section(section, sizeof section, &index), "trailing patch away from data accepted");

    write_basic(section, sizeof section, 0x8000, 0);
    put64(section + 64 + 88, 0x4000);
    require(!read_section(section, sizeof section, &index), "back fields on a trailing patch accepted");

    write_basic(section, sizeof section, 0x8000, 0);
    put32(section + 24, 0x1001);
    require(!read_section(section, sizeof section, &index), "index table above reservation accepted");

    write_basic(section, sizeof section, 0x8000, 0);
    put64(section + 64 + 2 * 144 + 16, 0);
    require(!read_section(section, sizeof section, &index), "piece inside the header accepted");

    write_basic(section, sizeof section, 0x8000, 0);
    put64(section + 64 + 2 * 144 + 24, 0);
    require(!read_section(section, sizeof section, &index), "empty piece accepted");

    SFModuleV3 max_modules[14];
    SFModuleV3Piece max_pieces[48];
    uint32_t max_count = make_max(max_modules, max_pieces);
    error = sf_module_index_v3_write(section, sizeof section, max_modules, 14, max_pieces, max_count);
    require(!error, error ? error : "14-module/48-piece maximum rejected");
    require(read_section(section, sizeof section, &index) &&
            index.count == 14 && index.piece_count == 48, "14-module/48-piece maximum did not read");
    require(section[24] == 0xA0 && section[25] == 0x0F &&
            section[26] == 0 && section[27] == 0, "maximum index is not 4000 bytes");
    put32(section + 20, 49);
    put32(section + 24, 64 + 14 * 144 + 49 * 40);
    require(!read_section(section, sizeof section, &index), "14 modules with 49 pieces accepted");

    write_basic(section, sizeof section, 0x8000, 0);
    require(sf_module_index_v3_read(section, sizeof section, NULL) != NULL, "null result accepted");
    require(sf_module_index_v3_read(NULL, sizeof section, &index) != NULL && index.count == 0,
            "null section accepted");

    write_basic(section, sizeof section, 0x8000, 0);
    require(!read_section(section, 0x800, &index), "truncated section accepted");

    SFModuleV3 modules[15];
    SFModuleV3Piece pieces[45];
    uint32_t piece_count = make_many(modules, pieces, 14);
    error = sf_module_index_v3_write(section, sizeof section, modules, 14, pieces, piece_count);
    require(!error, error ? error : "14-module capacity boundary rejected");
    require(read_section(section, sizeof section, &index) && index.count == 14,
            "14-module capacity boundary did not read");
    require(index.piece_count == 42, "14-module piece count");

    piece_count = make_many(modules, pieces, 15);
    error = sf_module_index_v3_write(section, sizeof section, modules, 15, pieces, piece_count);
    require(error != NULL, "15 modules accepted");

    uint32_t small_count = make_basic(modules, pieces, 0x8000, 0);
    error = sf_module_index_v3_write(section, sizeof section, modules, 2, pieces, small_count);
    require(!error, "writer rejected its own valid index");
    modules[0].patch_delta = 0;
    error = sf_module_index_v3_write(section, sizeof section, modules, 2, pieces, small_count);
    require(error != NULL, "writer accepted a zero patch delta");

    small_count = make_basic(modules, pieces, 0x8000, 0);
    modules[0].key_indices[0] = 0x1000;
    error = sf_module_index_v3_write(section, sizeof section, modules, 2, pieces, small_count);
    require(error != NULL, "writer accepted an out-of-range key index");

    small_count = make_basic(modules, pieces, 0x8000, 0);
    error = sf_module_index_v3_write(section, 0x200, modules, 2, pieces, small_count);
    require(error != NULL, "writer accepted a section below the index size");

    small_count = make_basic(modules, pieces, 0x8000, 0);
    error = sf_module_index_v3_write(section, SF_MODULE_V3_REGION_BYTES, modules, 2, pieces, small_count);
    require(error != NULL, "writer accepted an index-only 4 KiB buffer");

    check_empty_trailing(section, sizeof section);
    printf("DMMODIDX v3 codec: %d checks passed\n", checks);
    return 0;
}

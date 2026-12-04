#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "../../App/Sources/Backend/Modules/ModuleIndexV3Write.h"
#include "../../Host/host/module_source.h"

static int checks;

static void require(int ok, const char *why) {
    if (!ok) {
        fprintf(stderr, "FAIL (check %d): %s\n", checks + 1, why);
        exit(1);
    }
    checks++;
}

static void build_index(SFModuleV3 modules[2], SFModuleV3Piece pieces[6]) {
    memset(modules, 0, 2 * sizeof *modules);
    memset(pieces, 0, 6 * sizeof *pieces);

    strcpy(modules[0].name, "main");
    for (unsigned i = 0; i < 16; i++) modules[0].build_id[i] = (uint8_t)(i + 1);
    modules[0].first_piece = 0;
    modules[0].piece_count = 3;
    modules[0].first_gate = 0;
    modules[0].gate_count = 2;
    modules[0].patch_delta = 0x8000;
    modules[0].image_size = 0x14000;
    modules[0].file_image_len = 0x8000;
    modules[0].key_page_off = 0x10000;
    modules[0].text_end = 0x1000;
    modules[0].ro_offset = 0x4000;
    modules[0].data_offset = 0x8000;
    modules[0].key_indices[0] = 4;
    modules[0].key_indices[1] = 7;
    modules[0].key_indices[2] = 11;
    modules[0].key_indices[3] = 15;

    strcpy(modules[1].name, "sdk");
    for (unsigned i = 0; i < 16; i++) modules[1].build_id[i] = (uint8_t)(0x40 + i);
    modules[1].first_piece = 3;
    modules[1].piece_count = 3;
    modules[1].first_gate = 2;
    modules[1].gate_count = 1;
    modules[1].patch_delta = -0x1000000;
    modules[1].image_size = 0x12010000;
    modules[1].file_image_len = 0xc000;
    modules[1].key_page_off = 0x1200c000;
    modules[1].text_end = 0x1000;
    modules[1].ro_offset = 0x4000;
    modules[1].data_offset = 0x8000;
    modules[1].key_indices[0] = 4;
    modules[1].key_indices[1] = 7;
    modules[1].key_indices[2] = 11;
    modules[1].key_indices[3] = 15;

    pieces[0].kind = 1; pieces[0].offset = 0x4000; pieces[0].length = 0x4000;
    pieces[1].kind = 2; pieces[1].offset = 0x8000; pieces[1].length = 0x4000;
    pieces[2].kind = 3; pieces[2].offset = 0xc000; pieces[2].length = 0x4000;
    pieces[3].kind = 1; pieces[3].offset = 0x14000; pieces[3].length = 0x4000;
    pieces[4].kind = 2; pieces[4].offset = 0x18000; pieces[4].length = 0x8000;
    pieces[5].kind = 3; pieces[5].offset = 0x10000; pieces[5].length = 0x4000;
}

static void build_gates(SFGateRecord gates[3]) {
    memset(gates, 0, 3 * sizeof *gates);
    gates[0].ret_offset = 0x8020;
    gates[0].orig_offset = 0x100;
    gates[0].kind = SF_GATE_SVC;
    gates[0].argument = 64;
    gates[1].ret_offset = 0x8040;
    gates[1].orig_offset = 0x104;
    gates[1].kind = SF_GATE_CNTPCT;
    gates[1].argument = 20;
    gates[2].ret_offset = -0xffffe0;
    gates[2].orig_offset = 0x108;
    gates[2].kind = SF_GATE_CNTVCT;
    gates[2].argument = 18;
}

static void copied_word(uint8_t *bytes, uint32_t word) {
    for (unsigned i = 0; i < 4; i++) bytes[i] = (uint8_t)(word >> (i * 8));
}

static uint32_t copied_branch(int64_t from, int64_t to) {
    return 0x14000000 | ((uint32_t)((to - from) / 4) & 0x03ffffff);
}

static void copied_stub(uint8_t *patch, int64_t delta, uint64_t key) {
    uint32_t words[] = {0xa9bf7bfd, 0xd53bd07e, 0, 0xf9403fbd, 0x8b1d03de,
                        0xf94003de, 0xf94003fd, 0xd63f03c0, 0xa8c17bfd};
    int64_t pages = (int64_t)(key / 0x1000) - (delta / 0x1000);
    uint32_t immediate = (uint32_t)pages & 0x1fffff;
    words[2] = 0x9000001d | ((immediate & 3) << 29) | ((immediate >> 2) << 5);
    for (unsigned i = 0; i < 9; i++) copied_word(patch + 0x40 + i * 4, words[i]);
}

static void copied_spin(uint8_t *text, uint8_t *patch, int64_t delta,
                         uint64_t key, uint64_t orig) {
    copied_stub(patch, delta, key);
    copied_word(text + orig, 0xb9400008);
    copied_word(text + orig + 4, copied_branch((int64_t)orig + 4, delta + 0x68));
    copied_word(patch, 0xb9400008);
    copied_word(patch + 4, 0x34000008 | ((0x3c / 4) << 5));
    copied_word(patch + 8, copied_branch(delta + 8, delta + 0x70));
    copied_word(patch + 0x64, copied_branch(delta + 0x64, delta));
    copied_word(patch + 0x68, 0x34000008 | (((uint32_t)(-0x68 / 4) & 0x7ffff) << 5));
    copied_word(patch + 0x6c, copied_branch(delta + 0x6c, (int64_t)orig + 8));
    copied_word(patch + 0x70, copied_branch(delta + 0x70, (int64_t)orig + 8));
}

static const char *copied_open(uint8_t *code, uint8_t *gate_bytes,
                                SFModuleV3 *modules, SFModuleV3Piece *pieces,
                                SFGateRecord *gates) {
    dm_module_source_close();
    const char *error = sf_module_index_v3_write(code, 0x20000, modules, 2, pieces, 6);
    if (error) return error;
    error = sf_gate_table_write(gate_bytes, SF_GATE_REGION_BYTES, gates, 3);
    if (error) return error;
    return dm_module_source_open(code, 0x20000, code, 0x20000, gate_bytes, SF_GATE_REGION_BYTES);
}

static void check_copied_source(void) {
    static uint8_t code[0x20000], gate_bytes[SF_GATE_REGION_BYTES];
    SFModuleV3 modules[2];
    SFModuleV3Piece pieces[6];
    SFGateRecord gates[3], decoded;
    build_index(modules, pieces);
    build_gates(gates);
    uint8_t *text = code + pieces[0].offset, *patch = code + pieces[2].offset;
    gates[0] = (SFGateRecord){0x8060, 0x100, SF_GATE_SPIN, 0, 0};
    copied_spin(text, patch, 0x8000, 0x10000, 0x100);
    const char *error = copied_open(code, gate_bytes, modules, pieces, gates);
    require(!error, error ? error : "a producer-shaped SPIN source did not open");
    require(!dm_module_source_gate(dm_module_source_module(0), 0, &decoded) &&
            decoded.kind == SF_GATE_SPIN && decoded.orig_offset == 0x100,
            "a validated SPIN descriptor did not reach the production consumer");
    modules[0].key_indices[3] = 16;
    require(copied_open(code, gate_bytes, modules, pieces, gates) != NULL,
            "a SPIN stub bound to the wrong KGATE index was accepted");
    modules[0].key_indices[3] = 15;
    copied_word(patch + 0x4c, 0xf9400fbd);
    require(copied_open(code, gate_bytes, modules, pieces, gates) != NULL,
            "a hardcoded default KGATE slot bypassed the declared key index");
    copied_word(patch + 0x4c, 0xf9403fbd);
    copied_word(text + 0x108, 0xb9400009);
    copied_word(text + 0x10c, copied_branch(0x10c, 0x8078));
    copied_word(patch + 8, 0xb9400009);
    copied_word(patch + 12, 0x34000009 | ((0x34 / 4) << 5));
    copied_word(patch + 16, copied_branch(0x8010, 0x8070));
    copied_word(patch + 0x70, copied_branch(0x8070, 0x110));
    copied_word(patch + 0x78, 0x34000009 | (((uint32_t)(-0x78 / 4) & 0x7ffff) << 5));
    copied_word(patch + 0x7c, copied_branch(0x807c, 0x110));
    error = copied_open(code, gate_bytes, modules, pieces, gates);
    require(!error, error ? error : "a two-backedge SPIN loop was refused");
    copied_word(text + 0x10c, copied_branch(0x10c, 0x100));
    require(copied_open(code, gate_bytes, modules, pieces, gates) != NULL,
            "one valid original backedge concealed an uninstrumented second edge");
    copied_word(text + 0x10c, copied_branch(0x10c, 0x8078));
    copied_word(patch + 0x78, 0x3400000a | (((uint32_t)(-0x78 / 4) & 0x7ffff) << 5));
    require(copied_open(code, gate_bytes, modules, pieces, gates) != NULL,
            "a mismatched original/copied backedge condition was accepted");
    copied_word(patch + 0x78, 0x34000009 | (((uint32_t)(-0x78 / 4) & 0x7ffff) << 5));
    copied_word(patch + 8, 0x35000008 | (((uint32_t)(-8 / 4) & 0x7ffff) << 5));
    error = copied_open(code, gate_bytes, modules, pieces, gates);
    require(error && strstr(error, "copied-loop validation"),
            "an internal bypass cycle survived while both gate backedges remained valid");
    memset(text, 0, 0x4000);
    memset(patch, 0, 0x4000);
    copied_spin(text, patch, 0x8000, 0x10000, 0x100);
    gates[0].orig_offset += 4;
    require(copied_open(code, gate_bytes, modules, pieces, gates) != NULL,
            "a SPIN descriptor associated with the wrong head was accepted");
    gates[0].orig_offset -= 4;
    for (unsigned i = 0; i < 9; i++) {
        uint8_t saved = patch[0x40 + i * 4];
        patch[0x40 + i * 4] ^= 1;
        require(copied_open(code, gate_bytes, modules, pieces, gates) != NULL,
                "a corrupted gate ABI or key reference was authorized");
        require(!dm_module_source_active(), "a failed copied source remained active");
        patch[0x40 + i * 4] = saved;
    }
    copied_word(patch + 0x64, copied_branch(0x8064, 0x100));
    require(copied_open(code, gate_bytes, modules, pieces, gates) != NULL,
            "a SPIN continuation into original text was accepted");
    copied_spin(text, patch, 0x8000, 0x10000, 0x100);
    copied_word(patch + 4, copied_branch(0x8004, 0x108));
    require(copied_open(code, gate_bytes, modules, pieces, gates) != NULL,
            "a copied loop that never reaches its gate was accepted");
    copied_spin(text, patch, 0x8000, 0x10000, 0x100);
    copied_word(patch + 0x6c, copied_branch(0x806c, 0x10c));
    require(copied_open(code, gate_bytes, modules, pieces, gates) != NULL,
            "a spin entry trampoline with the wrong fallthrough was accepted");
    copied_spin(text, patch, 0x8000, 0x10000, 0x100);
    copied_word(patch + 8, 0xd61f0000);
    require(copied_open(code, gate_bytes, modules, pieces, gates) != NULL,
            "an indirect branch in a copied loop was accepted");
    copied_spin(text, patch, 0x8000, 0x10000, 0x100);
    gates[2] = (SFGateRecord){-0xffffa0, 0x108, SF_GATE_SPIN, 0, 0};
    copied_spin(code + pieces[3].offset, code + pieces[5].offset,
                -0x1000000, 0x1200c000, 0x108);
    error = copied_open(code, gate_bytes, modules, pieces, gates);
    require(!error, error ? error : "a front-patch SPIN source was refused");
    gates[0].kind = SF_GATE_OBS;
    gates[0].argument = 22;
    copied_word(text + 0x100, copied_branch(0x100, 0x8040));
    copied_word(patch + 0x64, 0xa9bc7bfd);
    copied_word(patch + 0x68, copied_branch(0x8068, 0x104));
    for (unsigned kind = 22; kind <= 25; kind++) {
        gates[0].argument = kind == 23 ? 23 | (21 << 8) : kind;
        copied_word(patch + 0x64, kind == 23 ? 0xf9000295 :
                    kind == 25 ? 0x2a1f03e3 : 0xa9bc7bfd);
        error = copied_open(code, gate_bytes, modules, pieces, gates);
        require(!error, error ? error : "a supported SDK observation was refused");
    }
    copied_word(patch + 0x64, 0x14000000);
    require(copied_open(code, gate_bytes, modules, pieces, gates) != NULL,
            "a PC-relative displaced observation instruction was accepted");
    gates[0].argument = 21;
    require(copied_open(code, gate_bytes, modules, pieces, gates) != NULL,
            "an unsupported operational observation was accepted");
    gates[0].argument = 23 | (18 << 8);
    require(copied_open(code, gate_bytes, modules, pieces, gates) != NULL,
            "an observation of physical x18 was accepted");
    gates[0].argument = 22 | (1 << 8);
    require(copied_open(code, gate_bytes, modules, pieces, gates) != NULL,
            "an unused observation parameter was accepted");
    dm_module_source_close();
}

static uint8_t *slurp(const char *path, size_t *length) {
    FILE *file = fopen(path, "rb");
    if (!file) {
        fprintf(stderr, "cannot open %s\n", path);
        exit(1);
    }
    if (fseek(file, 0, SEEK_END) != 0) {
        fprintf(stderr, "cannot seek %s\n", path);
        exit(1);
    }
    long size = ftell(file);
    if (size < 0 || fseek(file, 0, SEEK_SET) != 0) {
        fprintf(stderr, "cannot size %s\n", path);
        exit(1);
    }
    uint8_t *bytes = malloc((size_t)size);
    if (!bytes || fread(bytes, 1, (size_t)size, file) != (size_t)size) {
        fprintf(stderr, "cannot read %s\n", path);
        exit(1);
    }
    fclose(file);
    *length = (size_t)size;
    return bytes;
}

static void check_generated(const char *code_path, const char *gate_path) {
    size_t code_length = 0, gate_length = 0;
    uint8_t *code = slurp(code_path, &code_length);
    uint8_t *gates = slurp(gate_path, &gate_length);
    const char *error = dm_module_source_open(code, code_length, code, code_length, gates, gate_length);
    require(!error, error ? error : "the produced index did not open");
    require(dm_module_source_count() == 1, "the produced index's module count");
    const dm_source_module *module = dm_module_source_module(0);
    require(module && !strcmp(module->name, "main"), "the produced module's name");
    require(module->patch_off == 0x10000, "the produced patch offset");
    require(module->image_size == 0x14000, "the produced image size");
    require(module->file_image_len == 0x8000, "the produced stored length");
    require(module->key_page_off == 0x8000 && module->key_idx[3] == 15, "the produced key page");
    require(module->pieces[0].bytes == code + 0x4000, "the produced text piece");
    require(module->pieces[1].bytes == code + 0x8000 && module->pieces[1].length == 0x4000,
            "the produced data piece");
    require(module->pieces[2].bytes == code + 0xc000, "the produced patch piece");
    require(module->gate_count == 2, "the produced gate count");
    SFGateRecord gate;
    require(!dm_module_source_gate(module, 0, &gate) && gate.kind == SF_GATE_SVC &&
            gate.argument == 64 && gate.ret_offset == 0x10020, "the produced first gate");
    require(!dm_module_source_gate(module, 1, &gate) && gate.kind == SF_GATE_CNTPCT &&
            gate.argument == 20 && gate.orig_offset == 0x104, "the produced second gate");
    free(code);
    free(gates);
}

static void check_empty_source(void) {
    static uint8_t code[0x1c000];
    uint8_t gate_bytes[96];
    SFModuleV3 modules[2];
    SFModuleV3Piece pieces[6];
    SFGateRecord gates[3], gate;
    build_index(modules, pieces);
    build_gates(gates);
    modules[0].gate_count = 0;
    modules[0].patch_delta = 0x10000;
    modules[0].image_size = 0x10000;
    modules[0].key_page_off = 0xc000;
    modules[0].text_end = 0x2800;
    modules[0].ro_offset = 0x3000;
    modules[0].data_offset = 0x5000;
    modules[1].first_gate = 0;
    modules[1].patch_delta = 0x10000;
    modules[1].image_size = 0x14000;
    modules[1].key_page_off = 0xc000;
    pieces[2].length = 0;
    pieces[3].offset = 0xc000;
    pieces[4].offset = 0x10000;
    pieces[5].offset = 0x18000;
    gates[0].ret_offset = 0x10020;
    code[0x4000] = 0x11;
    code[0x8000] = 0x22;
    code[0xc000] = 0x33;
    code[0x18000] = 0x44;
    require(!sf_module_index_v3_write(code, sizeof code, modules, 2, pieces, 6),
            "empty and following module index did not write");
    require(!sf_gate_table_write(gate_bytes, sizeof gate_bytes, gates, 1),
            "following module gate table did not write");
    const char *error = dm_module_source_open(code, sizeof code, code, sizeof code,
                                             gate_bytes, sizeof gate_bytes);
    require(!error, error ? error : "empty patch source did not open");
    const dm_source_module *empty = dm_module_source_module(0);
    const dm_source_module *following = dm_module_source_module(1);
    require(empty && following && dm_module_source_count() == 2, "empty source lost a module");
    require(empty->piece_count == 3 && !empty->gate_count && empty->pieces[2].length == 0,
            "empty source fabricated a patch or gates");
    require(empty->pieces[2].bytes == following->pieces[0].bytes &&
            following->pieces[0].bytes == code + 0xc000 && following->pieces[0].bytes[0] == 0x33,
            "following text did not start at the empty descriptor boundary");
    require(empty->ro_off == 0x3000 && empty->data_off == 0x5000 &&
            empty->pieces[0].length == 0x4000 && empty->pieces[1].length == 0x4000,
            "adapter rounded guest boundaries or changed mapping alignment");
    require(empty->image_size == 0x10000 && empty->key_page_off + 0x4000 == empty->image_size,
            "adapter truncated BSS or the final slot page");
    require(dm_module_source_gate(empty, 0, &gate) != NULL, "gate lookup on an empty patch succeeded");
    require(!dm_module_source_gate(following, 0, &gate) && gate.ret_offset == 0x10020 &&
            gate.orig_offset == 0x100 && following->pieces[2].bytes[0] == 0x44,
            "following module lost its gate or patch bytes");
    dm_module_source_close();

    require(!sf_module_index_v3_write(code, 0xc000, modules, 1, pieces, 3),
            "terminal empty descriptor index did not write");
    error = dm_module_source_open(code, 0xc000, code, 0xc000, NULL, 0);
    require(!error, error ? error : "terminal empty descriptor did not open");
    empty = dm_module_source_module(0);
    require(empty && empty->pieces[2].bytes == code + 0xc000 && !empty->pieces[2].length,
            "adapter did not preserve the one-past-section empty descriptor");
    dm_module_source_close();
    require(dm_module_source_open(code, 0xc000, code, 0xbfff, NULL, 0) != NULL,
            "truncated packed section accepted for an empty patch module");
    dm_module_source_close();
}

int main(int argc, char **argv) {
    if (argc == 3) {
        check_generated(argv[1], argv[2]);
        printf("producer bytes: %d checks passed\n", checks);
        return 0;
    }
    static uint8_t code[0x20000];
    static uint8_t gate_bytes[SF_GATE_REGION_BYTES];
    SFModuleV3 modules[2];
    SFModuleV3Piece pieces[6];
    SFGateRecord gates[3];
    build_index(modules, pieces);
    build_gates(gates);

    require(!sf_module_index_v3_write(code, sizeof code, modules, 2, pieces, 6),
            "the two-module index was not written");
    require(!sf_gate_table_write(gate_bytes, sizeof gate_bytes, gates, 3),
            "the three-gate table was not written");

    const char *error = dm_module_source_open(code, sizeof code, code, sizeof code, gate_bytes, sizeof gate_bytes);
    require(!error, error ? error : "the module source did not open");
    require(dm_module_source_active(), "the module source is not active");
    require(dm_module_source_count() == 2, "the module source count");

    const dm_source_module *main_module = dm_module_source_module(0);
    const dm_source_module *sdk = dm_module_source_module(1);
    require(main_module && sdk, "the module source did not keep both modules");
    require(!strcmp(main_module->name, "main") && !strcmp(sdk->name, "sdk"), "the module names");
    require(!strcmp(dm_module_source_name(1), "sdk") && !dm_module_source_name(2), "name lookup bounds");
    require(main_module->patch_off == 0x8000 && sdk->patch_off == -0x1000000, "the signed patch offsets");
    require(main_module->image_size == 0x14000 && sdk->image_size == 0x12010000, "the image sizes");
    require(main_module->file_image_len == 0x8000 && sdk->file_image_len == 0xc000, "the stored image lengths");
    require(sdk->key_page_off == 0x1200c000 && sdk->key_idx[3] == 15, "the key page fields");
    require(main_module->build_id[0] == 1 && main_module->build_id[15] == 16, "the build ID bytes");
    require(main_module->piece_count == 3 && sdk->piece_count == 3, "the piece counts");
    require(main_module->pieces[0].bytes == code + 0x4000 && main_module->pieces[0].length == 0x4000,
            "the first piece pointer");
    require(main_module->pieces[2].bytes == code + 0xc000, "the trailing patch piece");
    require(sdk->pieces[2].bytes == code + 0x10000 && sdk->pieces[0].bytes == code + 0x14000,
            "the front patch and its text");
    require(sdk->pieces[1].length == 0x8000, "the front module data length");
    require(!sdk->pieces[3].bytes && !sdk->pieces[3].length, "an absent back patch");

    SFGateRecord gate;
    require(!dm_module_source_gate(main_module, 0, &gate) && gate.ret_offset == 0x8020 &&
            gate.orig_offset == 0x100 && gate.kind == SF_GATE_SVC && gate.argument == 64,
            "the first gate record");
    require(!dm_module_source_gate(sdk, 0, &gate) && gate.ret_offset == -0xffffe0 &&
            gate.kind == SF_GATE_CNTVCT && gate.argument == 18, "the front module gate record");
    require(dm_module_source_gate(main_module, 2, &gate) != NULL, "a gate index beyond the module accepted");
    require(dm_module_source_gate(NULL, 0, &gate) != NULL, "a missing module accepted");

    dm_module_source_close();
    require(!dm_module_source_active() && !dm_module_source_module(0), "close did not clear the source");

    error = dm_module_source_open(code, sizeof code, code, 0x10000, gate_bytes, sizeof gate_bytes);
    require(error != NULL, "pieces outside the packed section accepted");
    error = dm_module_source_open(code, sizeof code, code, sizeof code, NULL, 0);
    require(error != NULL, "an index with gates and no gate table accepted");

    require(!sf_gate_table_write(gate_bytes, sizeof gate_bytes, gates, 2), "the short gate table was not written");
    error = dm_module_source_open(code, sizeof code, code, sizeof code, gate_bytes, sizeof gate_bytes);
    require(error != NULL, "a gate table shorter than the index accepted");

    SFGateRecord wrong[3];
    memcpy(wrong, gates, sizeof wrong);
    wrong[0].ret_offset = 0xc000;
    require(!sf_gate_table_write(gate_bytes, sizeof gate_bytes, wrong, 3), "the misranged gate table was not written");
    error = dm_module_source_open(code, sizeof code, code, sizeof code, gate_bytes, sizeof gate_bytes);
    require(error != NULL, "a gate return outside the patch area accepted");

    memcpy(wrong, gates, sizeof wrong);
    wrong[1].orig_offset = 0x1000;
    require(!sf_gate_table_write(gate_bytes, sizeof gate_bytes, wrong, 3), "the gate table with a text-end offset was not written");
    error = dm_module_source_open(code, sizeof code, code, sizeof code, gate_bytes, sizeof gate_bytes);
    require(error != NULL, "a gate original offset at the text end accepted");

    memcpy(wrong, gates, sizeof wrong);
    wrong[0].kind = 4;
    require(sf_gate_table_write(gate_bytes, sizeof gate_bytes, wrong, 3) != NULL, "an unknown gate kind accepted");
    memcpy(wrong, gates, sizeof wrong);
    wrong[0].argument = 0x10000;
    require(sf_gate_table_write(gate_bytes, sizeof gate_bytes, wrong, 3) != NULL, "an SVC number above 16 bits accepted");
    memcpy(wrong, gates, sizeof wrong);
    wrong[1].argument = 29;
    require(sf_gate_table_write(gate_bytes, sizeof gate_bytes, wrong, 3) != NULL, "a counter destination at x29 accepted");
    memcpy(wrong, gates, sizeof wrong);
    wrong[1].argument = 30;
    require(sf_gate_table_write(gate_bytes, sizeof gate_bytes, wrong, 3) != NULL, "a counter destination at x30 accepted");
    memcpy(wrong, gates, sizeof wrong);
    wrong[1].argument = 31;
    require(sf_gate_table_write(gate_bytes, sizeof gate_bytes, wrong, 3) != NULL, "a counter register above 30 accepted");
    memcpy(wrong, gates, sizeof wrong);
    wrong[0].ret_offset = 2;
    require(sf_gate_table_write(gate_bytes, sizeof gate_bytes, wrong, 3) != NULL, "a misaligned gate return accepted");
    memcpy(wrong, gates, sizeof wrong);
    wrong[0].orig_offset = 0;
    require(sf_gate_table_write(gate_bytes, sizeof gate_bytes, wrong, 3) != NULL, "a zero gate original offset accepted");
    memcpy(wrong, gates, sizeof wrong);
    wrong[0].reserved = 1;
    require(sf_gate_table_write(gate_bytes, sizeof gate_bytes, wrong, 3) != NULL, "a reserved gate word accepted");
    require(sf_gate_table_write(gate_bytes, 32, gates, 1) != NULL, "a gate reservation below the records accepted");
    require(sf_gate_table_write(gate_bytes, sizeof gate_bytes, gates, SF_GATE_TABLE_CAPACITY + 1) != NULL,
            "more gates than the table holds accepted");

    require(!sf_gate_table_write(gate_bytes, sizeof gate_bytes, gates, 3), "the valid gate table was not rewritten");
    uint32_t count = 0;
    require(!sf_gate_table_read(gate_bytes, sizeof gate_bytes, &count) && count == 3, "the gate table did not read");
    require(sf_gate_table_read(gate_bytes, 32, &count) != NULL && count == 0, "a truncated gate table accepted");
    gate_bytes[0] = 'X';
    require(sf_gate_table_read(gate_bytes, sizeof gate_bytes, &count) != NULL, "a wrong gate signature accepted");
    gate_bytes[0] = 'D';
    gate_bytes[24] = 1;
    require(sf_gate_table_read(gate_bytes, sizeof gate_bytes, &count) != NULL, "a reserved gate header accepted");
    gate_bytes[24] = 0;
    gate_bytes[20] = 1;
    require(sf_gate_table_read(gate_bytes, sizeof gate_bytes, &count) != NULL, "gate header flags accepted");
    gate_bytes[20] = 0;
    gate_bytes[16] = 4;
    require(sf_gate_table_read(gate_bytes, sizeof gate_bytes, &count) != NULL, "a gate count beyond the records accepted");
    require(sf_gate_table_read(gate_bytes, sizeof gate_bytes, NULL) != NULL, "a missing gate count pointer accepted");

    check_empty_source();
    memcpy(wrong, gates, sizeof wrong);
    wrong[0].kind = SF_GATE_SPIN;
    wrong[0].argument = 0;
    require(!sf_gate_table_write(gate_bytes, sizeof gate_bytes, wrong, 3), "a zero-argument SPIN descriptor was refused");
    require(!sf_gate_table_read(gate_bytes, sizeof gate_bytes, &count) && count == 3,
            "a SPIN descriptor did not round-trip");
    dm_module_source_close();
    error = dm_module_source_open(code, sizeof code, code, sizeof code, gate_bytes, sizeof gate_bytes);
    require(error != NULL, "an unvalidated SPIN gate was authorized");
    wrong[0].argument = 1;
    require(sf_gate_table_write(gate_bytes, sizeof gate_bytes, wrong, 3) != NULL,
            "a nonzero-argument SPIN descriptor was accepted");
    wrong[0].kind = SF_GATE_OBS;
    wrong[0].argument = 0;
    require(sf_gate_table_write(gate_bytes, sizeof gate_bytes, wrong, 3) != NULL,
            "the reserved OBS kind was accepted");
    wrong[0].kind = 7;
    require(sf_gate_table_write(gate_bytes, sizeof gate_bytes, wrong, 3) != NULL,
            "an unknown gate kind was accepted");
    check_copied_source();
    printf("embedded module source: %d checks passed\n", checks);
    return 0;
}

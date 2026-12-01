#include "ModuleIndexV3Write.h"

#include <string.h>

static void put32(uint8_t *bytes, size_t at, uint32_t value) {
    for (unsigned i = 0; i < 4; i++) bytes[at + i] = (uint8_t)(value >> (i * 8));
}

static void put64(uint8_t *bytes, size_t at, uint64_t value) {
    for (unsigned i = 0; i < 8; i++) bytes[at + i] = (uint8_t)(value >> (i * 8));
}

const char *sf_module_index_v3_write(uint8_t *section, size_t capacity,
                                     const SFModuleV3 *modules, uint32_t module_count,
                                     const SFModuleV3Piece *pieces, uint32_t piece_count) {
    if (!section || !modules || !pieces)
        return "The module index writer was given no section, modules or pieces.";
    if (!module_count || module_count > SF_MODULE_V3_CAPACITY)
        return "The module index has an invalid record count.";

    uint64_t index_bytes = SF_MODULE_V3_HEADER_BYTES +
                           (uint64_t)module_count * SF_MODULE_V3_MODULE_BYTES +
                           (uint64_t)piece_count * SF_MODULE_V3_PIECE_BYTES;
    if (index_bytes > SF_MODULE_V3_REGION_BYTES || index_bytes > capacity)
        return "The module index does not fit the reservation.";

    for (uint32_t i = 0; i < module_count; i++) {
        for (unsigned k = 0; k < 4; k++) {
            if (modules[i].key_indices[k] > UINT32_MAX)
                return "An embedded module has an invalid thread-slot index.";
        }
    }

    memset(section, 0, (size_t)index_bytes);
    memcpy(section, "DMMODIDX", 8);
    put32(section + 8, 3);
    put32(section + 12, SF_MODULE_V3_HEADER_BYTES);
    put32(section + 16, module_count);
    put32(section + 20, piece_count);
    put32(section + 24, (uint32_t)index_bytes);
    put32(section + 28, 0);

    for (uint32_t i = 0; i < module_count; i++) {
        const SFModuleV3 *m = &modules[i];
        uint8_t *record = section + SF_MODULE_V3_HEADER_BYTES + i * SF_MODULE_V3_MODULE_BYTES;
        memcpy(record, m->name, sizeof m->name);
        memcpy(record + 16, m->build_id, sizeof m->build_id);
        put32(record + 32, m->first_piece);
        put32(record + 36, m->piece_count);
        put32(record + 40, m->first_gate);
        put32(record + 44, m->gate_count);
        put32(record + 48, m->flags);
        put32(record + 52, m->reserved_u32);
        put64(record + 56, (uint64_t)m->patch_delta);
        put64(record + 64, m->image_size);
        put64(record + 72, m->file_image_len);
        put64(record + 80, m->back_off);
        put64(record + 88, m->back_len);
        put64(record + 96, m->key_page_off);
        put64(record + 104, m->text_end);
        put64(record + 112, m->ro_offset);
        put64(record + 120, m->data_offset);
        for (unsigned k = 0; k < 4; k++)
            put32(record + 128 + k * 4, (uint32_t)m->key_indices[k]);
    }

    uint8_t *piece_table = section + SF_MODULE_V3_HEADER_BYTES +
                           (uint64_t)module_count * SF_MODULE_V3_MODULE_BYTES;
    for (uint32_t i = 0; i < piece_count; i++) {
        const SFModuleV3Piece *piece = &pieces[i];
        uint8_t *record = piece_table + (size_t)i * SF_MODULE_V3_PIECE_BYTES;
        put32(record, piece->kind);
        memcpy(record + 4, piece->name, sizeof piece->name);
        put64(record + 16, piece->offset);
        put64(record + 24, piece->length);
        put64(record + 32, 0);
    }

    SFModuleIndexV3 parsed;
    const char *error = sf_module_index_v3_read(section, capacity, &parsed);
    if (error) return error;
    if (parsed.count != module_count || parsed.piece_count != piece_count)
        return "The written module index does not describe its own records.";
    return NULL;
}

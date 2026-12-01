#include "ModuleIndex.h"

#include <string.h>

enum {
    HEADER_SIZE = 32,
    MODULE_V1_SIZE = 72,
    MODULE_V2_SIZE = 96,
    PIECE_SIZE = 40,
    MANIFEST_REGION = 0x1000,
    PAGE_SIZE_16K = 0x4000,
    PIECES_PER_MODULE = 3,
};

_Static_assert(SF_MODULE_INDEX_CAPACITY ==
               (MANIFEST_REGION - HEADER_SIZE) / (MODULE_V1_SIZE + PIECES_PER_MODULE * PIECE_SIZE),
               "module index capacity");

static uint64_t read_le(const uint8_t *bytes, unsigned length) {
    uint64_t value = 0;
    for (unsigned i = 0; i < length; i++) value |= (uint64_t)bytes[i] << (i * 8);
    return value;
}

static int nonzero(const uint8_t *bytes, size_t count) {
    for (size_t i = 0; i < count; i++) if (bytes[i]) return 1;
    return 0;
}

static size_t module_name_length(const uint8_t *field) {
    size_t i = 0;
    while (i < 10 && field[i]) {
        uint8_t c = field[i++];
        if (!((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') ||
              (c >= '0' && c <= '9') || c == '_' || c == '-')) return 0;
    }
    return nonzero(field + i, 16 - i) ? 0 : i;
}

static int read_piece(const uint8_t *record, const char name[16], uint32_t flags,
                      uint64_t offset, uint64_t end, SFModulePiece *piece) {
    if (memcmp(record, name, 16) || read_le(record + 32, 4) != flags ||
        read_le(record + 36, 4) != 0) return 0;
    uint64_t length = read_le(record + 24, 8);
    if (read_le(record + 16, 8) != offset || offset % 4 || length % 4 ||
        offset > end || length > end - offset) return 0;
    *piece = (SFModulePiece){offset, length};
    return 1;
}

static int read_guest_extent(const uint8_t *record, const uint8_t *section, SFIndexedModule *m) {
    m->vm_size = read_le(record + 72, 8);
    m->initialized_size = read_le(record + 80, 8);
    m->bss_size = read_le(record + 88, 8);
    uint64_t middle = m->patch_offset - m->text.length;
    if (m->initialized_size > middle || m->bss_size > middle - m->initialized_size ||
        m->patch_offset > m->vm_size || m->patch.length != m->vm_size - m->patch_offset ||
        m->patch.length % PAGE_SIZE_16K || (m->patch.length && m->patch.offset % PAGE_SIZE_16K) ||
        m->initialized_size > m->data.length) return 0;
    uint64_t alignment = m->patch.length ? PAGE_SIZE_16K : 4;
    uint64_t padding = (alignment - m->initialized_size % alignment) % alignment;
    if (m->data.length - m->initialized_size != padding) return 0;
    return !nonzero(section + m->data.offset + m->initialized_size, (size_t)padding);
}

const char *sf_module_index_read(const uint8_t *section, size_t length, SFModuleIndex *result) {
    *result = (SFModuleIndex){0};
    if (!section || length < MANIFEST_REGION) return "The embedded module index is truncated.";
    if (memcmp(section, "DMMODIDX", 8)) return "The embedded module index has an invalid signature.";
    uint32_t version = (uint32_t)read_le(section + 8, 4);
    if (version != 1 && version != 2) return "The embedded module index version is unsupported.";
    size_t module_size = version == 1 ? MODULE_V1_SIZE : MODULE_V2_SIZE;
    if (read_le(section + 12, 4) || read_le(section + 28, 4))
        return "The embedded module index has unsupported header flags.";

    uint64_t count = read_le(section + 16, 4);
    uint64_t piece_count = read_le(section + 20, 4);
    size_t capacity = (MANIFEST_REGION - HEADER_SIZE) / (module_size + PIECES_PER_MODULE * PIECE_SIZE);
    if (!count || count > capacity || piece_count != count * PIECES_PER_MODULE)
        return "The embedded module index has an invalid record count.";
    size_t piece_table = HEADER_SIZE + (size_t)count * module_size;
    size_t encoded_size = piece_table + (size_t)piece_count * PIECE_SIZE;
    if (read_le(section + 24, 4) != encoded_size)
        return "The embedded module index has an invalid record table size.";

    SFModuleIndex parsed = {0};
    uint64_t previous_end = MANIFEST_REGION;
    for (uint32_t i = 0; i < count; i++) {
        const uint8_t *record = section + HEADER_SIZE + i * module_size;
        SFIndexedModule *m = &parsed.modules[i];
        size_t name_length = module_name_length(record);
        if (!name_length || !nonzero(record + 16, 16))
            return "An embedded module has an invalid name or build ID.";
        memcpy(m->name, record, sizeof m->name);
        memcpy(m->build_id, record + 16, sizeof m->build_id);
        for (uint32_t j = 0; j < i; j++) {
            if (!strcmp(m->name, parsed.modules[j].name))
                return "The embedded module index repeats a module name.";
        }
        uint32_t first = i * PIECES_PER_MODULE;
        if (read_le(record + 32, 4) != first || read_le(record + 36, 4) != PIECES_PER_MODULE)
            return "An embedded module references the wrong piece records.";
        m->image_base = read_le(record + 40, 8);
        m->image_size = read_le(record + 48, 8);
        m->text_end = read_le(record + 56, 8);
        m->patch_offset = read_le(record + 64, 8);
        if (m->image_base % PAGE_SIZE_16K || m->image_base < previous_end ||
            m->image_base > length || m->image_size > length - m->image_base)
            return "An embedded module is misaligned, overlapping or outside the reservation.";
        if (!m->text_end || m->text_end % 4 || m->text_end > m->patch_offset ||
            m->patch_offset % PAGE_SIZE_16K || (version == 1 && m->patch_offset > m->image_size))
            return "An embedded module has invalid text or patch boundaries.";
        uint64_t text_length = ((m->text_end - 1) / PAGE_SIZE_16K + 1) * PAGE_SIZE_16K;
        uint64_t end = m->image_base + m->image_size;
        const uint8_t *piece = section + piece_table + first * PIECE_SIZE;
        char x0[16] = "__dm", x1[16] = "__dm";
        memcpy(x0 + 4, m->name, name_length);
        memcpy(x1 + 4, m->name, name_length);
        memcpy(x0 + 4 + name_length, "x0", 2);
        memcpy(x1 + 4 + name_length, "x1", 2);
        if (!read_piece(piece, x0, 1, m->image_base, end, &m->text) ||
            m->text.length != text_length ||
            !read_piece(piece + PIECE_SIZE, (const char[16]){"__img"}, 0,
                        m->text.offset + m->text.length, end, &m->data) ||
            m->data.length > m->patch_offset - m->text.length ||
            !read_piece(piece + 2 * PIECE_SIZE, x1, 1,
                        m->data.offset + m->data.length, end, &m->patch) ||
            m->patch.length != end - m->patch.offset)
            return "An embedded module has invalid text, data or patch pieces.";
        if (version == 2 && !read_guest_extent(record, section, m))
            return "An embedded module has invalid guest extents or storage padding.";
        previous_end = end;
    }
    parsed.count = (uint32_t)count;
    parsed.version = version;
    *result = parsed;
    return NULL;
}

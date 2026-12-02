#include <stdint.h>
#include <string.h>

#include "ModuleIndexV3.h"

static uint64_t read_le(const uint8_t *bytes, unsigned length) {
    uint64_t value = 0;
    for (unsigned i = 0; i < length; i++) value |= (uint64_t)bytes[i] << (i * 8);
    return value;
}

static int64_t read_le_signed(const uint8_t *bytes, unsigned length) {
    uint64_t value = read_le(bytes, length);
    if (length < 8 && (value & (UINT64_C(1) << (length * 8 - 1))))
        value |= ~((UINT64_C(1) << (length * 8)) - 1);
    return (int64_t)value;
}

static int all_zero(const uint8_t *bytes, size_t count) {
    for (size_t i = 0; i < count; i++) if (bytes[i]) return 0;
    return 1;
}

static size_t module_name_length(const uint8_t *field) {
    size_t i = 0;
    while (i < 10 && field[i]) {
        uint8_t c = field[i++];
        if (!((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') ||
              (c >= '0' && c <= '9') || c == '_' || c == '-')) return 0;
    }
    return all_zero(field + i, 16 - i) ? i : 0;
}

const char *sf_module_index_v3_read(const uint8_t *section, size_t length, SFModuleIndexV3 *result) {
    if (!result) return "The embedded module index reader was given no result.";
    *result = (SFModuleIndexV3){0};
    if (!section || length < SF_MODULE_V3_REGION_BYTES)
        return "The embedded module index is truncated.";
    if (memcmp(section, "DMMODIDX", 8))
        return "The embedded module index has an invalid signature.";
    if (read_le(section + 8, 4) != 3)
        return "The embedded module index version is unsupported.";
    if (read_le(section + 12, 4) != SF_MODULE_V3_HEADER_BYTES || read_le(section + 28, 4))
        return "The embedded module index has unsupported header flags.";
    if (!all_zero(section + 32, 32))
        return "The embedded module index has nonzero reserved fields.";

    uint64_t count = read_le(section + 16, 4);
    uint64_t piece_count = read_le(section + 20, 4);
    uint64_t index_bytes = read_le(section + 24, 4);
    if (!count || count > SF_MODULE_V3_CAPACITY || piece_count < count * 3 ||
        piece_count > SF_MODULE_V3_PIECE_CAPACITY)
        return "The embedded module index has an invalid record count.";
    uint64_t expected_index = SF_MODULE_V3_HEADER_BYTES +
                              count * SF_MODULE_V3_MODULE_BYTES +
                              piece_count * SF_MODULE_V3_PIECE_BYTES;
    if (index_bytes != expected_index || index_bytes > SF_MODULE_V3_REGION_BYTES)
        return "The embedded module index has an invalid record table size.";

    SFModuleIndexV3 parsed = {0};
    uint64_t expected_piece = 0, expected_gate = 0, total_gates = 0;
    uint64_t ranges[SF_MODULE_V3_PIECE_CAPACITY][2];
    size_t range_count = 0;

    for (uint32_t i = 0; i < count; i++) {
        const uint8_t *record = section + SF_MODULE_V3_HEADER_BYTES + i * SF_MODULE_V3_MODULE_BYTES;
        SFModuleV3 *m = &parsed.modules[i];
        size_t name_length = module_name_length(record);
        if (!name_length || all_zero(record + 16, 16))
            return "An embedded module has an invalid name or build ID.";
        memcpy(m->name, record, sizeof m->name);
        memcpy(m->build_id, record + 16, sizeof m->build_id);
        for (uint32_t j = 0; j < i; j++)
            if (!strcmp(m->name, parsed.modules[j].name))
                return "The embedded module index repeats a module name.";

        m->first_piece = (uint32_t)read_le(record + 32, 4);
        m->piece_count = (uint32_t)read_le(record + 36, 4);
        m->first_gate = (uint32_t)read_le(record + 40, 4);
        m->gate_count = (uint32_t)read_le(record + 44, 4);
        m->flags = (uint32_t)read_le(record + 48, 4);
        m->reserved_u32 = (uint32_t)read_le(record + 52, 4);
        m->patch_delta = read_le_signed(record + 56, 8);
        m->image_size = read_le(record + 64, 8);
        m->file_image_len = read_le(record + 72, 8);
        m->back_off = read_le(record + 80, 8);
        m->back_len = read_le(record + 88, 8);
        m->key_page_off = read_le(record + 96, 8);
        m->text_end = read_le(record + 104, 8);
        m->ro_offset = read_le(record + 112, 8);
        m->data_offset = read_le(record + 120, 8);
        for (unsigned k = 0; k < 4; k++)
            m->key_indices[k] = (uint32_t)read_le(record + 128 + k * 4, 4);

        if (m->first_piece != expected_piece || m->first_gate != expected_gate ||
            m->piece_count < 3 || m->piece_count > 4 || m->flags || m->reserved_u32)
            return "An embedded module has invalid record references or flags.";
        if ((uint64_t)m->first_piece + m->piece_count > piece_count)
            return "An embedded module references pieces outside the table.";
        if (m->gate_count > 8192 || total_gates > 8192 - m->gate_count)
            return "The embedded module index has too many gate records.";
        total_gates += m->gate_count;
        expected_piece += m->piece_count;
        expected_gate += m->gate_count;

        if (m->patch_delta == INT64_MIN || !m->patch_delta || m->patch_delta % 0x4000)
            return "An embedded module has an invalid signed patch offset.";
        if (!m->image_size || !m->file_image_len || m->file_image_len % 0x4000 ||
            !m->text_end || m->text_end % 4 || m->key_page_off % 0x4000 ||
            m->ro_offset > m->data_offset || !m->data_offset || m->data_offset % 0x1000 ||
            m->key_page_off < m->data_offset || m->key_page_off > UINT64_MAX - 0x4000 ||
            m->file_image_len > m->image_size || m->key_page_off + 0x4000 > m->image_size)
            return "An embedded module has invalid guest geometry.";

        for (unsigned k = 0; k < 4; k++) {
            if (m->key_indices[k] >= 0x800) return "An embedded module has an invalid thread-slot index.";
            for (unsigned j = 0; j < k; j++)
                if (m->key_indices[k] == m->key_indices[j])
                    return "An embedded module repeats a thread-slot index.";
        }

        int empty_patch = m->patch_delta > 0 && m->piece_count == 3 && !m->gate_count &&
                          m->image_size == (uint64_t)m->patch_delta &&
                          m->key_page_off >= m->file_image_len;
        SFModuleV3Piece pieces[4] = {0};
        for (uint32_t j = 0; j < m->piece_count; j++) {
            const uint8_t *piece_record = section + SF_MODULE_V3_HEADER_BYTES +
                                          count * SF_MODULE_V3_MODULE_BYTES +
                                          (m->first_piece + j) * SF_MODULE_V3_PIECE_BYTES;
            pieces[j].kind = (uint32_t)read_le(piece_record, 4);
            memcpy(pieces[j].name, piece_record + 4, sizeof pieces[j].name);
            pieces[j].offset = read_le(piece_record + 16, 8);
            pieces[j].length = read_le(piece_record + 24, 8);
            if (read_le(piece_record + 32, 8)) return "An embedded piece has nonzero reserved bytes.";
            if (pieces[j].kind != j + 1) return "An embedded module has pieces out of order.";
            if (pieces[j].offset < SF_MODULE_V3_REGION_BYTES || pieces[j].offset % 0x4000 ||
                pieces[j].length % 4 || pieces[j].offset > length ||
                pieces[j].length > length - pieces[j].offset ||
                (!pieces[j].length && !(j == 2 && empty_patch)))
                return "An embedded piece is misaligned or outside the reservation.";
            if (pieces[j].length) {
                ranges[range_count][0] = pieces[j].offset;
                ranges[range_count][1] = pieces[j].length;
                range_count++;
            }
        }

        if (pieces[1].offset != pieces[0].offset + pieces[0].length ||
            m->file_image_len != pieces[0].length + pieces[1].length ||
            m->text_end > pieces[0].length || m->ro_offset < m->text_end ||
            m->data_offset < pieces[0].length)
            return "An embedded module has inconsistent stored bytes.";
        if (m->patch_delta > 0) {
            uint64_t delta = (uint64_t)m->patch_delta;
            if (m->back_len || m->back_off ||
                delta < m->file_image_len ||
                delta > UINT64_MAX - pieces[2].length ||
                pieces[2].offset < pieces[1].offset + pieces[1].length ||
                (!pieces[2].length && pieces[2].offset != pieces[1].offset + pieces[1].length) ||
                m->image_size < delta + pieces[2].length)
                return "An embedded module has an invalid trailing patch.";
        } else {
            uint64_t pre = (uint64_t)(-m->patch_delta);
            if (pieces[2].offset + pieces[2].length != pieces[0].offset ||
                pieces[2].length > pre)
                return "An embedded module has an invalid front patch.";
            if (m->piece_count == 4) {
                if (!m->back_len || pieces[3].length != m->back_len ||
                    !m->back_off || m->back_off % 0x4000 || m->back_len % 0x4000 ||
                    m->back_off < m->key_page_off + 0x4000 ||
                    m->back_len > UINT64_MAX - m->back_off ||
                    m->back_off + m->back_len != m->image_size ||
                    pieces[3].offset != pieces[1].offset + pieces[1].length)
                    return "An embedded module has an invalid back patch.";
            } else if (m->back_len || m->back_off) {
                return "An embedded module has back-patch fields without a back piece.";
            }
        }
    }

    if (expected_piece != piece_count || expected_gate != total_gates)
        return "An embedded module references pieces or gates outside the tables.";
    for (size_t a = 0; a < range_count; a++)
        for (size_t b = a + 1; b < range_count; b++)
            if (ranges[a][0] < ranges[b][0] + ranges[b][1] &&
                ranges[b][0] < ranges[a][0] + ranges[a][1])
                return "Embedded pieces overlap.";

    parsed.count = (uint32_t)count;
    parsed.piece_count = (uint32_t)piece_count;
    parsed.gate_count = (uint32_t)total_gates;
    *result = parsed;
    return NULL;
}

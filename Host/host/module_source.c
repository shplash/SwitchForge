#include "module_source.h"

#include "../../App/Sources/Backend/Modules/ModuleIndexV3.h"

#include <string.h>

static dm_source_module g_modules[SF_MODULE_V3_CAPACITY];
static uint32_t g_count;
static const uint8_t *g_gates;
static int g_active;

static uint64_t read_le(const uint8_t *bytes, unsigned length) {
    uint64_t value = 0;
    for (unsigned i = 0; i < length; i++) value |= (uint64_t)bytes[i] << (i * 8);
    return value;
}

int dm_module_source_active(void) { return g_active; }
uint32_t dm_module_source_count(void) { return g_count; }

const char *dm_module_source_name(uint32_t index) {
    return index < g_count ? g_modules[index].name : NULL;
}

const dm_source_module *dm_module_source_module(uint32_t index) {
    return index < g_count ? &g_modules[index] : NULL;
}

void dm_module_source_close(void) {
    memset(g_modules, 0, sizeof g_modules);
    g_count = 0;
    g_gates = NULL;
    g_active = 0;
}

const char *dm_module_source_gate(const dm_source_module *module, uint32_t index,
                                  SFGateRecord *record) {
    if (!module || !record) return "The module source was asked for a gate with no module or record.";
    if (!g_active || module < g_modules || module >= g_modules + g_count)
        return "The module source was asked for a gate of a module it does not hold.";
    if (index >= module->gate_count) return "The module source was asked for a gate outside the module.";
    sf_gate_record_decode(g_gates, module->first_gate + index, record);
    return NULL;
}

const char *dm_module_source_open(const uint8_t *index, size_t index_length,
                                  const uint8_t *code, size_t code_length,
                                  const uint8_t *gates, size_t gate_length) {
    if (g_active) return NULL;
    if (!index || !code) return "The embedded module source was given no index or packed code.";
    if (!index_length || !code_length) return "The embedded module source was given an empty section.";

    SFModuleIndexV3 parsed;
    const char *error = sf_module_index_v3_read(index, index_length, &parsed);
    if (error) return error;

    uint32_t gate_count = 0;
    if (parsed.gate_count) {
        if (!gates) return "The embedded module index expects gates, but none are stored.";
        error = sf_gate_table_read(gates, gate_length, &gate_count);
        if (error) return error;
        if (gate_count != parsed.gate_count)
            return "The gate table does not hold the records the index counts.";
    } else if (gates) {
        error = sf_gate_table_read(gates, gate_length, &gate_count);
        if (error) return error;
        if (gate_count) return "The gate table holds records the index does not describe.";
    }

    uint64_t piece_table = SF_MODULE_V3_HEADER_BYTES +
                           (uint64_t)parsed.count * SF_MODULE_V3_MODULE_BYTES;
    for (uint32_t i = 0; i < parsed.count; i++) {
        const SFModuleV3 *m = &parsed.modules[i];
        dm_source_module *s = &g_modules[i];
        memcpy(s->name, m->name, sizeof s->name);
        memcpy(s->build_id, m->build_id, sizeof s->build_id);
        s->patch_off = m->patch_delta;
        s->image_size = m->image_size;
        s->file_image_len = m->file_image_len;
        s->back_off = m->back_off;
        s->back_len = m->back_len;
        s->key_page_off = m->key_page_off;
        s->text_end = m->text_end;
        s->ro_off = m->ro_offset;
        s->data_off = m->data_offset;
        for (unsigned k = 0; k < 4; k++) s->key_idx[k] = m->key_indices[k];
        s->piece_count = m->piece_count;
        s->first_gate = m->first_gate;
        s->gate_count = m->gate_count;

        for (uint32_t j = 0; j < m->piece_count; j++) {
            const uint8_t *record = index + piece_table +
                                    (uint64_t)(m->first_piece + j) * SF_MODULE_V3_PIECE_BYTES;
            uint64_t offset = read_le(record + 16, 8);
            uint64_t length = read_le(record + 24, 8);
            if (offset > code_length || length > code_length - offset)
                return "An embedded piece lies outside the packed section.";
            s->pieces[j].bytes = code + offset;
            s->pieces[j].length = length;
        }

        if (m->patch_delta > INT64_MAX - 0x40)
            return "An embedded module has an invalid patch offset.";
        int64_t patch_low = m->patch_delta;
        int64_t patch_high = patch_low + (int64_t)s->pieces[2].length;
        for (uint32_t g = 0; g < m->gate_count; g++) {
            SFGateRecord gate;
            sf_gate_record_decode(gates, m->first_gate + g, &gate);
            if (gate.orig_offset >= m->text_end)
                return "A gate's original offset lies outside the module text.";
            if (gate.ret_offset < patch_low + 32 || gate.ret_offset > patch_high - 8)
                return "A gate's return point lies outside the module's patch area.";
            if (gate.kind == SF_GATE_SPIN || gate.kind == SF_GATE_OBS) {
                error = sf_gate_copied_validate(&gate, s->pieces[0].bytes, (size_t)m->text_end,
                                                s->pieces[2].bytes, (size_t)s->pieces[2].length,
                                                m->patch_delta, m->key_page_off, m->key_indices[3]);
                if (error) return error;
            }
        }
    }

    g_count = parsed.count;
    g_gates = gates;
    g_active = 1;
    return NULL;
}

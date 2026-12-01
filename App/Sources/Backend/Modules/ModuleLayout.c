#include "ModuleLayout.h"

#include <string.h>

enum {
    MAX_VM_SPAN = 512 * 1024 * 1024,
    MAX_RELOCATIONS = 4096,
    DYN_ENTRY_SIZE = 16,
    ELF64_SYM_SIZE = 24,
    ELF64_RELA_SIZE = 24,
    ARM64_RELATIVE = 1027,
};

static uint64_t load_le(const uint8_t *bytes, unsigned n) {
    uint64_t result = 0;
    for (unsigned i = 0; i < n; i++) result |= (uint64_t)bytes[i] << (8 * i);
    return result;
}

static uint64_t relative32(uint64_t base, const uint8_t *bytes) {
    int64_t delta = (int64_t)load_le(bytes, 4);
    if (delta >= INT64_C(0x80000000)) delta -= INT64_C(0x100000000);
    int64_t result = (int64_t)base + delta;
    return result < 0 ? UINT64_MAX : (uint64_t)result;
}

static int in_range(uint64_t at, uint64_t size, uint64_t low, uint64_t high) {
    return at >= low && at <= high && size <= high - at;
}

static int contains_unsupported_instruction(const uint8_t *bytes, uint64_t size) {
    for (uint64_t pos = 0; pos < size; pos += 4) {
        uint32_t ins = (uint32_t)load_le(bytes + pos, 4);
        if ((ins & 0xffe0001fu) == 0xd4000001u ||
            (ins & 0xfff00000u) == 0xd5300000u ||
            (ins & 0xfff00000u) == 0xd5100000u) return 1;
    }
    return 0;
}

static const char *validate_dynamic(const uint8_t *ro, uint64_t ro_start, uint64_t ro_end,
                                    uint64_t dyn, const SFModuleLayout *layout) {
    enum { STRTAB = 5, SYMTAB = 6, RELA = 7, RELASZ = 8, RELAENT = 9, STRSZ = 10, SYMENT = 11 };
    uint64_t values[SYMENT + 1] = {0};
    unsigned seen = 0;
    int terminated = 0;
    uint64_t end = dyn;
    for (; in_range(end, DYN_ENTRY_SIZE, ro_start, ro_end); end += DYN_ENTRY_SIZE) {
        const uint8_t *entry = ro + (end - ro_start);
        uint64_t tag = load_le(entry, 8), value = load_le(entry + 8, 8);
        if (!tag && !value) { end += DYN_ENTRY_SIZE; terminated = 1; break; }
        if (tag < STRTAB || tag > SYMENT || (seen & (1u << tag)))
            return "Unsupported or duplicate module dynamic tag.";
        seen |= 1u << tag;
        values[tag] = value;
    }
    unsigned required = ((1u << (SYMENT + 1)) - 1) ^ ((1u << STRTAB) - 1);
    if (!terminated || seen != required || values[RELAENT] != ELF64_RELA_SIZE ||
        values[SYMENT] != ELF64_SYM_SIZE || values[STRSZ] != 1 ||
        values[SYMTAB] % 8 || values[RELA] % 8 ||
        !in_range(values[SYMTAB], ELF64_SYM_SIZE + 1, ro_start, ro_end) ||
        values[STRTAB] != values[SYMTAB] + ELF64_SYM_SIZE ||
        !values[RELASZ] || values[RELASZ] % ELF64_RELA_SIZE ||
        values[RELASZ] / ELF64_RELA_SIZE > MAX_RELOCATIONS ||
        !in_range(values[RELA], values[RELASZ], ro_start, ro_end))
        return "Invalid relative-only module tables.";

    uint64_t sym = values[SYMTAB], str = values[STRTAB], rela = values[RELA];
    uint64_t rela_end = rela + values[RELASZ];
    if ((sym < end && dyn <= str) || (rela < end && dyn < rela_end) ||
        (sym < rela_end && rela <= str)) return "Module tables overlap.";
    static const uint8_t null_symbol_and_string[ELF64_SYM_SIZE + 1];
    if (memcmp(ro + (sym - ro_start), null_symbol_and_string, sizeof null_symbol_and_string))
        return "Symbol-bearing modules are not supported by this adapter.";

    uint64_t previous = 0;
    for (uint64_t at = rela; at < rela_end; at += ELF64_RELA_SIZE) {
        const uint8_t *entry = ro + (at - ro_start);
        uint64_t target = load_le(entry, 8), addend = load_le(entry + 16, 8);
        if (target % 8 || target <= previous ||
            !in_range(target, 8, layout->metadata.data_offset, layout->metadata.bss_end) ||
            load_le(entry + 8, 8) != ARM64_RELATIVE ||
            (addend >= layout->metadata.bss_end &&
             !in_range(addend, 1, layout->stored.patch_offset, layout->vm_size)))
            return "Unsupported or out-of-bounds module relocation.";
        previous = target;
    }
    return NULL;
}

const char *sf_module_layout_validate(const uint8_t *section, size_t length, uint32_t ordinal,
                                     const SFModuleLayoutMetadata *meta, SFModuleLayout *result) {
    *result = (SFModuleLayout){0};
    SFModuleIndex index;
    const char *error = sf_module_index_read(section, length, &index);
    if (error) return error;
    if (ordinal >= index.count) return "No embedded module at the requested index.";
    SFIndexedModule m = index.modules[ordinal];
    if (memcmp(meta->build_id, m.build_id, sizeof m.build_id)) return "Module build ID does not match its layout.";
    if (m.patch_offset > MAX_VM_SPAN || meta->patch_size > MAX_VM_SPAN - m.patch_offset ||
        m.patch.length != meta->patch_size || meta->patch_size % SF_MODULE_PAGE ||
        (meta->patch_size && m.patch.offset % SF_MODULE_PAGE)) return "Invalid signed patch layout.";
    if (meta->ro_offset != m.text.length || meta->data_offset <= meta->ro_offset ||
        meta->data_offset % SF_MODULE_PAGE || meta->initialized_end < meta->data_offset ||
        meta->bss_end < meta->initialized_end || meta->key_page_offset < meta->bss_end ||
        meta->key_page_offset - meta->bss_end >= SF_MODULE_PAGE ||
        meta->key_page_offset % SF_MODULE_PAGE ||
        !in_range(meta->key_page_offset, SF_MODULE_PAGE, m.text.length, m.patch_offset))
        return "Invalid guest data, BSS or thread-slot layout.";
    uint64_t initialized_size = meta->initialized_end - meta->ro_offset;
    uint64_t vm_size = m.patch_offset + meta->patch_size;
    const uint8_t *data = section + m.data.offset;
    if (index.version == 2) {
        if (m.vm_size != vm_size || m.initialized_size != initialized_size ||
            m.bss_size != meta->bss_end - meta->initialized_end)
            return "The indexed guest extents do not match the module layout.";
    } else {
        uint64_t stored_size = initialized_size;
        if (m.patch.length)
            stored_size = (initialized_size + SF_MODULE_PAGE - 1) & ~(uint64_t)(SF_MODULE_PAGE - 1);
        if (m.data.length != stored_size) return "Invalid stored module data size.";
        for (uint64_t i = initialized_size; i < stored_size; i++) {
            if (data[i]) return "The signed patch alignment padding is not zero.";
        }
    }
    if (meta->gate_count) return "Indexed gate records are not supported by this adapter.";
    for (unsigned i = 0; i < SF_MODULE_KEY_COUNT; i++) {
        if (meta->key_indices[i] >= SF_MODULE_PAGE / sizeof(uint64_t)) return "Invalid thread-slot index.";
        for (unsigned j = 0; j < i; j++)
            if (meta->key_indices[i] == meta->key_indices[j]) return "Repeated thread-slot index.";
    }

    const uint8_t *text = section + m.text.offset;
    if (m.text_end < 8) return "Module text has no MOD0 pointer.";
    uint64_t mod0 = load_le(text + 4, 4);
    if (mod0 % 4 || !in_range(mod0, 16, 8, m.text_end) || memcmp(text + mod0, "MOD0", 4) ||
        relative32(mod0, text + mod0 + 8) != meta->initialized_end ||
        relative32(mod0, text + mod0 + 12) != meta->bss_end) return "Invalid module MOD0 layout.";
    uint64_t dyn = relative32(mod0, text + mod0 + 4);
    if (dyn % 8 || !in_range(dyn, DYN_ENTRY_SIZE, meta->ro_offset, meta->data_offset))
        return "Invalid module dynamic table location.";
    if (contains_unsupported_instruction(text, m.text_end) ||
        contains_unsupported_instruction(section + m.patch.offset, m.patch.length))
        return "Module contains an instruction that requires an unsupported gate or rewrite.";

    SFModuleLayout layout = {m, *meta, vm_size};
    error = validate_dynamic(data, meta->ro_offset, meta->data_offset, dyn, &layout);
    if (error) return error;
    *result = layout;
    return NULL;
}

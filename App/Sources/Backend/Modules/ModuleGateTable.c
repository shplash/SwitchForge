#include "ModuleGateTable.h"

#include <string.h>

static uint64_t read_le(const uint8_t *bytes, unsigned length) {
    uint64_t value = 0;
    for (unsigned i = 0; i < length; i++) value |= (uint64_t)bytes[i] << (i * 8);
    return value;
}

static void put32(uint8_t *bytes, uint32_t value) {
    for (unsigned i = 0; i < 4; i++) bytes[i] = (uint8_t)(value >> (i * 8));
}

static void put64(uint8_t *bytes, uint64_t value) {
    for (unsigned i = 0; i < 8; i++) bytes[i] = (uint8_t)(value >> (i * 8));
}

static int all_zero(const uint8_t *bytes, size_t count) {
    for (size_t i = 0; i < count; i++) if (bytes[i]) return 0;
    return 1;
}

static int supported_observation(uint32_t argument) {
    uint32_t number = argument & 0xff, parameter = argument >> 8;
    if (number == 22 || number == 24 || number == 25) return !parameter;
    return number == 23 && parameter <= 28 && parameter != 18;
}

static const char *check_record(const uint8_t *record) {
    int64_t ret = (int64_t)read_le(record, 8);
    uint64_t orig = read_le(record + 8, 8);
    uint32_t kind = (uint32_t)read_le(record + 16, 4);
    uint32_t argument = (uint32_t)read_le(record + 20, 4);
    if (read_le(record + 24, 8)) return "A gate record has nonzero reserved bytes.";
    if (kind != SF_GATE_SVC && kind != SF_GATE_CNTPCT && kind != SF_GATE_CNTVCT &&
        kind != SF_GATE_CTR && kind != SF_GATE_OBS && kind != SF_GATE_SPIN)
        return "A gate record has an unknown kind.";
    if (kind == SF_GATE_OBS && !supported_observation(argument))
        return "An observation gate has an unsupported callback or parameter.";
    if (kind == SF_GATE_SPIN && argument)
        return "A SPIN gate has a nonzero argument.";
    if (kind != SF_GATE_SPIN && kind != SF_GATE_OBS &&
        (kind == SF_GATE_SVC ? argument > 0xFFFF : argument > 28))
        return "A gate record has an out-of-range argument.";
    if (!ret || ret == INT64_MIN || ret % 4) return "A gate record has an invalid return offset.";
    if (!orig || orig % 4) return "A gate record has an invalid original offset.";
    if (kind == SF_GATE_CTR && (argument != 9 || orig != 0x13bb64 || ret < 64))
        return "A King CTR probe gate has an invalid descriptor.";
    return NULL;
}

static int add_signed(int64_t base, int64_t delta, int64_t *value) {
    if ((delta > 0 && base > INT64_MAX - delta) ||
        (delta < 0 && base < INT64_MIN - delta)) return 0;
    *value = base + delta;
    return 1;
}

static int branch_target(uint32_t word, int64_t pc, int64_t *target, int *conditional) {
    uint32_t immediate;
    unsigned bits;
    if ((word & 0xfc000000) == 0x14000000) {
        immediate = word & 0x03ffffff; bits = 26; *conditional = 0;
    } else if ((word & 0xff000010) == 0x54000000 ||
               (word & 0x7e000000) == 0x34000000) {
        immediate = (word >> 5) & 0x7ffff; bits = 19; *conditional = 1;
    } else if ((word & 0x7e000000) == 0x36000000) {
        immediate = (word >> 5) & 0x3fff; bits = 14; *conditional = 1;
    } else return 0;
    int64_t delta = immediate;
    if (immediate & (1u << (bits - 1))) delta -= INT64_C(1) << bits;
    return add_signed(pc, delta * 4, target);
}

static int executable_offset(int64_t target, size_t text_length,
                             int64_t patch_offset, size_t patch_length) {
    return !(target % 4) && ((target >= 0 && (uint64_t)target < text_length) ||
           (target >= patch_offset && (uint64_t)target - (uint64_t)patch_offset < patch_length));
}

static uint32_t branch_shape(uint32_t word) {
    if ((word & 0xfc000000) == 0x14000000) return 0xfc000000;
    if ((word & 0xff000010) == 0x54000000 ||
        (word & 0x7e000000) == 0x34000000) return 0xff00001f;
    if ((word & 0x7e000000) == 0x36000000) return 0xfff8001f;
    return 0;
}

static int spin_original_entry(const uint8_t *text, size_t text_length,
                                const uint8_t *patch, size_t patch_length,
                                int64_t patch_offset, uint64_t original,
                                int64_t head, int64_t pause) {
    uint8_t matched[0x10000 / 32] = {0};
    unsigned expected = 0, found = 0;
    for (int64_t pc = head; pc < pause; pc += 4) {
        int64_t target;
        int conditional;
        uint32_t word = (uint32_t)read_le(patch + ((uint64_t)pc - (uint64_t)patch_offset), 4);
        if (branch_target(word, pc, &target, &conditional) && target == pause) expected++;
    }
    uint64_t limit = text_length - original;
    if (limit > 0x10000) limit = 0x10000;
    for (uint64_t delta = 0; delta + 4 <= limit; delta += 4) {
        int64_t pc = (int64_t)(original + delta), target, next;
        int conditional;
        uint32_t word = (uint32_t)read_le(text + (size_t)pc, 4);
        if (!branch_target(word, pc, &target, &conditional) || conditional) continue;
        uint32_t route = word;
        if (target != head) {
            if (target < patch_offset ||
                (uint64_t)target - (uint64_t)patch_offset > patch_length - 8) continue;
            const uint8_t *trampoline = patch + ((uint64_t)target - (uint64_t)patch_offset);
            route = (uint32_t)read_le(trampoline, 4);
            if (!branch_target(route, target, &next, &conditional) || !conditional || next != head)
                continue;
            if (!branch_target((uint32_t)read_le(trampoline + 4, 4), target + 4,
                               &next, &conditional) || conditional || next != pc + 4) return 0;
        }
        uint32_t shape = branch_shape(route);
        int paired = 0;
        for (int64_t at = head; at < pause; at += 4) {
            uint32_t slot = (uint32_t)((at - head) / 4);
            uint8_t mask = (uint8_t)(1u << (slot & 7));
            uint32_t copy = (uint32_t)read_le(patch + ((uint64_t)at - (uint64_t)patch_offset), 4);
            if ((matched[slot >> 3] & mask) || !shape || branch_shape(copy) != shape ||
                (copy & shape) != (route & shape) ||
                !branch_target(copy, at, &next, &conditional) || next != pause) continue;
            matched[slot >> 3] |= mask;
            paired = 1;
            found++;
            break;
        }
        if (!paired) return 0;
    }
    return expected && found == expected;
}

static int spin_reaches_gate(const uint8_t *patch, size_t patch_length,
                             int64_t patch_offset, size_t text_length,
                             int64_t head, int64_t pause) {
    uint8_t state[0x10000 / 4] = {0};
    uint32_t pending[0x10000 / 2 + 1];
    size_t count = 1;
    int reached = 0;
    pending[0] = 0;
    while (count) {
        uint32_t index = pending[--count];
        if (index & 0x80000000) { state[index & 0x7fffffff] = 2; continue; }
        if (state[index] == 1) return 0;
        if (state[index] == 2) continue;
        state[index] = 1;
        if (count + 3 > sizeof pending / sizeof *pending) return 0;
        pending[count++] = index | 0x80000000;
        int64_t pc = head + (int64_t)index * 4, target;
        uint32_t word = (uint32_t)read_le(patch + ((uint64_t)pc - (uint64_t)patch_offset), 4);
        if ((word & 0xfc000000) == 0x94000000 ||
            (word & 0xfe000000) == 0xd6000000 ||
            (word & 0xff000000) == 0xd4000000) return 0;
        int conditional = 0;
        int branch = branch_target(word, pc, &target, &conditional);
        int64_t successors[2] = {branch ? target : pc + 4, pc + 4};
        unsigned edges = branch && conditional ? 2 : 1;
        for (unsigned i = 0; i < edges; i++) {
            int64_t next = successors[i];
            if (!executable_offset(next, text_length, patch_offset, patch_length)) return 0;
            if (next == pause) {
                if (!branch || i) return 0;
                reached = 1;
                continue;
            }
            if (next < head || next >= pause) {
                if (next >= 0 && (uint64_t)next < text_length) continue;
                if (next < pause + 40 || next < patch_offset ||
                    (uint64_t)next - (uint64_t)patch_offset > patch_length - 4) return 0;
                uint32_t exit = (uint32_t)read_le(patch + ((uint64_t)next - (uint64_t)patch_offset), 4);
                int exit_conditional;
                if (!branch_target(exit, next, &target, &exit_conditional) || exit_conditional ||
                    target < 0 || (uint64_t)target >= text_length) return 0;
                continue;
            }
            uint32_t slot = (uint32_t)((next - head) / 4);
            if (state[slot] == 1) return 0;
            if (!state[slot]) pending[count++] = slot;
        }
    }
    return reached;
}

const char *sf_gate_copied_validate(const SFGateRecord *gate,
                                    const uint8_t *text, size_t text_length,
                                    const uint8_t *patch, size_t patch_length,
                                    int64_t patch_offset, uint64_t key_page_offset,
                                    uint32_t gate_key_index) {
    if (!gate || !text || !patch || patch_length < 44 || text_length < 4 || text_length % 4 ||
        patch_length > INT64_MAX - 64 || text_length > INT64_MAX - 64 ||
        patch_offset < INT64_MIN + 0x10000 ||
        patch_offset > INT64_MAX - 64 - (int64_t)patch_length ||
        patch_offset % 0x4000 || key_page_offset > INT64_MAX || key_page_offset % 0x4000 ||
        gate_key_index >= 0x800)
        return "A copied gate has invalid signed image bounds.";
    if ((gate->kind != SF_GATE_SPIN && gate->kind != SF_GATE_OBS) || gate->reserved ||
        (gate->kind == SF_GATE_SPIN ? gate->argument != 0 : !supported_observation(gate->argument)) ||
        !gate->orig_offset || gate->orig_offset % 4 || gate->orig_offset >= text_length ||
        !gate->ret_offset || gate->ret_offset % 4 || gate->ret_offset < patch_offset)
        return "A copied gate has an unsupported descriptor.";
    uint64_t offset = (uint64_t)gate->ret_offset - (uint64_t)patch_offset;
    size_t tail = gate->kind == SF_GATE_SPIN ? 8 : 12;
    if (offset < 32 || offset > patch_length - tail)
        return "A copied gate lies outside its signed patch.";
    const uint8_t *stub = patch + offset - 32;
    static const uint32_t words[9] = {
        0xa9bf7bfd, 0xd53bd07e, 0, 0xf9400fbd, 0x8b1d03de,
        0xf94003de, 0xf94003fd, 0xd63f03c0, 0xa8c17bfd
    };
    for (unsigned i = 0; i < 9; i++) {
        uint32_t expected = i == 3 ? 0xf94003bd | (gate_key_index << 10) : words[i];
        if (i != 2 && read_le(stub + i * 4, 4) != expected)
            return "A copied gate does not preserve the producer gate ABI.";
    }
    uint32_t adrp = (uint32_t)read_le(stub + 8, 4);
    if ((adrp & 0x9f00001f) != 0x9000001d)
        return "A copied gate does not address the KGATE key page.";
    uint32_t immediate = ((adrp >> 5) & 0x7ffff) << 2 | ((adrp >> 29) & 3);
    int64_t pages = immediate, target;
    if (immediate & 0x100000) pages -= 0x200000;
    int64_t pc = gate->ret_offset - 24;
    int64_t page_pc = pc - ((pc % 0x1000 + 0x1000) % 0x1000);
    if (!add_signed(page_pc, pages * 0x1000, &target) || target < 0 ||
        (uint64_t)target != key_page_offset)
        return "A copied gate references the wrong KGATE key page.";
    int conditional;
    if (gate->kind == SF_GATE_OBS) {
        uint32_t displaced = (uint32_t)read_le(stub + 36, 4);
        uint32_t number = gate->argument & 0xff;
        int supported = ((displaced & 0xffc07fff) == 0xa9807bfd && number != 23) ||
                        (number == 25 && displaced == 0x2a1f03e3) ||
                        (number == 23 && (displaced & 0xffc00000) == 0xf9000000 &&
                         (displaced & 31) == gate->argument >> 8 &&
                         ((displaced >> 5) & 31) != 18);
        if (!supported)
            return "An observation gate has an unsupported displaced instruction.";
        if (!branch_target((uint32_t)read_le(text + gate->orig_offset, 4),
                           (int64_t)gate->orig_offset, &target, &conditional) || conditional ||
            target != gate->ret_offset - 32 ||
            !branch_target((uint32_t)read_le(stub + 40, 4), gate->ret_offset + 8,
                           &target, &conditional) || conditional ||
            target != (int64_t)gate->orig_offset + 4 || (uint64_t)target >= text_length)
            return "An observation gate has an invalid entry or continuation.";
        return NULL;
    }
    if (!branch_target((uint32_t)read_le(stub + 36, 4), gate->ret_offset + 4,
                       &target, &conditional) || conditional ||
        target < patch_offset || target >= gate->ret_offset - 32 ||
        gate->ret_offset - 32 - target > 0x10000)
        return "A SPIN gate has an invalid copied-loop continuation.";
    int64_t head = target;
    uint32_t original_head = (uint32_t)read_le(text + gate->orig_offset, 4);
    uint32_t copied_head = (uint32_t)read_le(patch + ((uint64_t)head - (uint64_t)patch_offset), 4);
    if (original_head != copied_head) {
        uint32_t mask = (original_head & 0xfc000000) == 0x14000000 ? 0xfc000000 :
                        (original_head & 0xff000010) == 0x54000000 ||
                        (original_head & 0x7e000000) == 0x34000000 ? 0xff00001f :
                        (original_head & 0x7e000000) == 0x36000000 ? 0xfff8001f : 0;
        if (!mask || (original_head & mask) != (copied_head & mask))
            return "A SPIN gate's original head does not match its copied loop.";
    }
    if (!spin_original_entry(text, text_length, patch, patch_length, patch_offset,
                             gate->orig_offset, head, gate->ret_offset - 32))
        return "A SPIN gate has an unvalidated original backedge.";
    if (!spin_reaches_gate(patch, patch_length, patch_offset, text_length,
                           head, gate->ret_offset - 32))
        return "A SPIN gate failed bounded copied-loop validation.";
    return NULL;
}

const char *sf_gate_table_read(const uint8_t *section, size_t length, uint32_t *count) {
    if (!count) return "The gate table reader was given no count.";
    *count = 0;
    if (!section || length < SF_GATE_HEADER_BYTES) return "The gate table is truncated.";
    if (memcmp(section, "DMMGTAB0", 8)) return "The gate table has an invalid signature.";
    if (read_le(section + 8, 4) != 1) return "The gate table version is unsupported.";
    if (read_le(section + 12, 4) != SF_GATE_HEADER_BYTES || read_le(section + 20, 4))
        return "The gate table has unsupported header flags.";
    if (!all_zero(section + 24, 40)) return "The gate table has nonzero reserved fields.";

    uint64_t records = read_le(section + 16, 4);
    if (records > SF_GATE_TABLE_CAPACITY) return "The gate table has too many records.";
    if ((uint64_t)SF_GATE_HEADER_BYTES + records * SF_GATE_RECORD_BYTES > length)
        return "The gate table does not hold the records it counts.";
    for (uint32_t i = 0; i < records; i++) {
        const char *error = check_record(section + SF_GATE_HEADER_BYTES + (size_t)i * SF_GATE_RECORD_BYTES);
        if (error) return error;
    }
    *count = (uint32_t)records;
    return NULL;
}

void sf_gate_record_decode(const uint8_t *section, uint32_t index, SFGateRecord *record) {
    const uint8_t *raw = section + SF_GATE_HEADER_BYTES + (size_t)index * SF_GATE_RECORD_BYTES;
    record->ret_offset = (int64_t)read_le(raw, 8);
    record->orig_offset = read_le(raw + 8, 8);
    record->kind = (uint32_t)read_le(raw + 16, 4);
    record->argument = (uint32_t)read_le(raw + 20, 4);
    record->reserved = read_le(raw + 24, 8);
}

const char *sf_gate_table_write(uint8_t *section, size_t capacity,
                                const SFGateRecord *records, uint32_t count) {
    if (!section || !records) return "The gate table writer was given no section or records.";
    if (count > SF_GATE_TABLE_CAPACITY) return "The gate table has too many records.";
    uint64_t bytes = (uint64_t)SF_GATE_HEADER_BYTES + (uint64_t)count * SF_GATE_RECORD_BYTES;
    if (bytes > capacity) return "The gate table reservation is truncated.";

    memset(section, 0, (size_t)bytes);
    memcpy(section, "DMMGTAB0", 8);
    put32(section + 8, 1);
    put32(section + 12, SF_GATE_HEADER_BYTES);
    put32(section + 16, count);
    put32(section + 20, 0);
    for (uint32_t i = 0; i < count; i++) {
        uint8_t *record = section + SF_GATE_HEADER_BYTES + (size_t)i * SF_GATE_RECORD_BYTES;
        put64(record, (uint64_t)records[i].ret_offset);
        put64(record + 8, records[i].orig_offset);
        put32(record + 16, records[i].kind);
        put32(record + 20, records[i].argument);
        put64(record + 24, records[i].reserved);
    }

    uint32_t parsed = 0;
    const char *error = sf_gate_table_read(section, capacity, &parsed);
    if (error) return error;
    if (parsed != count) return "The written gate table does not describe its own records.";
    return NULL;
}

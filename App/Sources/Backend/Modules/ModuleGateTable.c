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

static const char *check_record(const uint8_t *record) {
    int64_t ret = (int64_t)read_le(record, 8);
    uint64_t orig = read_le(record + 8, 8);
    uint32_t kind = (uint32_t)read_le(record + 16, 4);
    uint32_t argument = (uint32_t)read_le(record + 20, 4);
    if (read_le(record + 24, 8)) return "A gate record has nonzero reserved bytes.";
    if (kind != SF_GATE_SVC && kind != SF_GATE_CNTPCT && kind != SF_GATE_CNTVCT &&
        kind != SF_GATE_CTR && kind != SF_GATE_SPIN)
        return "A gate record has an unknown kind.";
    if (kind == SF_GATE_SPIN && argument)
        return "A SPIN gate has a nonzero argument.";
    if (kind != SF_GATE_SPIN && (kind == SF_GATE_SVC ? argument > 0xFFFF : argument > 28))
        return "A gate record has an out-of-range argument.";
    if (!ret || ret == INT64_MIN || ret % 4) return "A gate record has an invalid return offset.";
    if (!orig || orig % 4) return "A gate record has an invalid original offset.";
    if (kind == SF_GATE_CTR && (argument != 9 || orig != 0x13bb64 || ret < 64))
        return "A King CTR probe gate has an invalid descriptor.";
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

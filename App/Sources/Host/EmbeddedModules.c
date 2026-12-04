#include "../Backend/Modules/ModuleGateTable.h"
#include "../Backend/Modules/ModuleIndex.h"
#include "../Backend/Modules/ModuleIndexV3.h"
#include "KingProbeReport.h"
#include "../Backend/Modules/KingCTRProbe.h"

// Probe diagnostic accessors are declared in Host/host/front.h via the bridging
// header. Do NOT include Host/host/dm.h here: it pulls in generated
// game_profile.h which is unavailable to the iOS app target.
extern int dm_probe_subsdk1_index(void);
extern int dm_probe_module_loaded(int index);
extern const char *dm_probe_module_name(int index);
extern const char *dm_probe_module_build_id(int index);
extern uint8_t *dm_probe_module_base(int index);
extern uint64_t dm_probe_module_size(int index);
extern uint64_t dm_probe_module_text_end(int index);
extern uint64_t dm_probe_module_key_page_off(int index);
extern uint64_t dm_probe_module_key_page_size(int index);
extern int dm_module_source_active(void);
extern uint64_t dm_king_probe_ctr_gate_hits(void);

#include <dlfcn.h>
#include <errno.h>
#include <stdatomic.h>
#include <pthread.h>
#include <TargetConditionals.h>
#include <mach-o/getsect.h>
#include <mach-o/loader.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

#if TARGET_OS_IPHONE
#include <mach/mach.h>
#endif

/// Run the full King execution probe with detailed per-check reporting.
///
/// Returns a KingProbeResult with every field populated. Callers can inspect
/// individual check fields to understand exactly what passed or failed.
/// The result is NOT written to disk here — the Swift caller decides where to store it.
///
/// If diagnostic_mode is false, all fields are zeroed except overall=0 and
/// diagnostic_enabled=0, and the probe is not executed.
void dm_king_probe_precall(int diagnostic_mode, KingProbeResult *result);
void dm_king_probe_call_checked(KingProbeResult *result);
void dm_king_probe_finalize(KingProbeResult *result);

typedef struct {
    char name[16];
    char buildID[33];
} SFLoadedModuleSnapshot;

const char *sf_loaded_module_index(uint32_t *count);

static const struct mach_header_64 *loaded_header(void) {
    Dl_info info;
    if (!dladdr((const void *)&sf_loaded_module_index, &info) || !info.dli_fbase) return NULL;
    const struct mach_header_64 *header = info.dli_fbase;
    return header->magic == MH_MAGIC_64 ? header : NULL;
}

static uint32_t read_version(const uint8_t *section) {
    return (uint32_t)section[8] | (uint32_t)section[9] << 8 |
           (uint32_t)section[10] << 16 | (uint32_t)section[11] << 24;
}

const char *sf_loaded_module_index(uint32_t *count) {
    *count = 0;
    const struct mach_header_64 *header = loaded_header();
    if (!header) return "SwitchForge could not locate its loaded executable.";
    unsigned long length = 0;
    const uint8_t *section = getsectiondata(header, "__TEXT", "__dmcode", &length);
    static const uint8_t empty[0x1000];
    if (!section || (length >= sizeof empty && !memcmp(section, empty, sizeof empty))) return NULL;
    if ((uintptr_t)section % 0x4000) return "The embedded module reservation is misaligned.";
    SFModuleIndex index;
    const char *error = sf_module_index_read(section, length, &index);
    if (!error) *count = index.count;
    return error;
}

const char *sf_loaded_module_index_summary(uint32_t *version, uint32_t *modules, uint32_t *gates) {
    if (!version || !modules || !gates) return "SwitchForge was given no place to report the index.";
    *version = 0;
    *modules = 0;
    *gates = 0;
    const struct mach_header_64 *header = loaded_header();
    if (!header) return "SwitchForge could not locate its loaded executable.";
    unsigned long length = 0, gateLength = 0;
    const uint8_t *section = getsectiondata(header, "__TEXT", "__dmcode", &length);
    static const uint8_t empty[0x1000];
    if (!section || (length >= sizeof empty && !memcmp(section, empty, sizeof empty))) return NULL;
    if ((uintptr_t)section % 0x4000) return "The embedded module reservation is misaligned.";
    if (length < 32 || memcmp(section, "DMMODIDX", 8))
        return "The embedded module index has an invalid signature.";
    uint32_t found = read_version(section);
    if (found == 1 || found == 2) {
        SFModuleIndex legacy;
        const char *error = sf_module_index_read(section, length, &legacy);
        if (error) return error;
        *version = found;
        *modules = legacy.count;
        return NULL;
    }
    if (found != 3) return "The embedded module index version is unsupported.";
    SFModuleIndexV3 index;
    const char *error = sf_module_index_v3_read(section, length, &index);
    if (error) return error;
    const uint8_t *gatesSection = getsectiondata(header, "__TEXT", "__dmmeta", &gateLength);
    uint32_t gateCount = 0;
    if (index.gate_count) {
        if (!gatesSection) return "The embedded module index expects gates, but none are stored.";
        error = sf_gate_table_read(gatesSection, gateLength, &gateCount);
        if (error) return error;
        if (gateCount != index.gate_count) return "The gate table does not match the module index.";
    } else if (gatesSection) {
        error = sf_gate_table_read(gatesSection, gateLength, &gateCount);
        if (error) return error;
        if (gateCount) return "The gate table holds records the module index does not describe.";
    }
    *version = 3;
    *modules = index.count;
    *gates = index.gate_count;
    return NULL;
}

const uint8_t *sf_loaded_module_code_bytes(uint64_t *length) {
    if (!length) return NULL;
    *length = 0;
    const struct mach_header_64 *header = loaded_header();
    if (!header) return NULL;
    unsigned long size = 0;
    const uint8_t *section = getsectiondata(header, "__TEXT", "__dmcode", &size);
    *length = size;
    return section;
}

const uint8_t *sf_loaded_module_gate_bytes(uint64_t *length) {
    if (!length) return NULL;
    *length = 0;
    const struct mach_header_64 *header = loaded_header();
    if (!header) return NULL;
    unsigned long size = 0;
    const uint8_t *section = getsectiondata(header, "__TEXT", "__dmmeta", &size);
    *length = size;
    return section;
}

const char *sf_loaded_module_snapshot(SFLoadedModuleSnapshot *rows, uint32_t capacity,
                                      uint32_t *count, uint32_t *gates) {
    if (!rows || !count || !gates) return "SwitchForge was given no place to report module state.";
    *count = 0;
    *gates = 0;
    uint64_t length = 0;
    const uint8_t *section = sf_loaded_module_code_bytes(&length);
    if (!section) return "SwitchForge could not locate its loaded module section.";
    if (length < 32 || memcmp(section, "DMMODIDX", 8) || read_version(section) != 3)
        return "The embedded module index is not a supported v3 index.";
    SFModuleIndexV3 index;
    const char *error = sf_module_index_v3_read(section, (size_t)length, &index);
    if (error) return error;
    if (capacity < index.count) return "The module snapshot buffer is too small.";
    static const char hex[] = "0123456789abcdef";
    for (uint32_t i = 0; i < index.count; i++) {
        memcpy(rows[i].name, index.modules[i].name, sizeof rows[i].name);
        rows[i].name[sizeof rows[i].name - 1] = 0;
        for (unsigned j = 0; j < 16; j++) {
            rows[i].buildID[j * 2] = hex[index.modules[i].build_id[j] >> 4];
            rows[i].buildID[j * 2 + 1] = hex[index.modules[i].build_id[j] & 0xf];
        }
        rows[i].buildID[32] = 0;
    }
    *count = index.count;
    *gates = index.gate_count;
    return NULL;
}

#define KING_PROBE_EXPECTED_SECTION_SIZE 147734528ull
#define KING_PROBE_EXPECTED_INSN0 0x52800020u
#define KING_PROBE_EXPECTED_INSN1 0xd65f03c0u
#define KING_PROBE_EXPECTED_RETURN 1u

#if TARGET_OS_IPHONE
extern int dm_host_preload_wait(void);
extern int dm_process_is_traced(void);

static int king_probe_protection(uintptr_t address, size_t length, uint32_t *current, uint32_t *maximum) {
    vm_address_t base = (vm_address_t)address;
    vm_size_t size = 0;
    vm_region_basic_info_data_64_t info;
    mach_msg_type_number_t count = VM_REGION_BASIC_INFO_COUNT_64;
    mach_port_t object = MACH_PORT_NULL;
    kern_return_t kr = vm_region_64(mach_task_self(), &base, &size, VM_REGION_BASIC_INFO_64,
                                    (vm_region_info_t)&info, &count, &object);
    if (MACH_PORT_VALID(object)) mach_port_deallocate(mach_task_self(), object);
    uintptr_t start = (uintptr_t)base;
    if (kr != KERN_SUCCESS || start > address || size <= address - start ||
        length > size - (address - start)) return 0;
    *current = info.protection;
    *maximum = info.max_protection;
    return 1;
}

static uint64_t probe_u64(const uint8_t *p) {
    uint64_t value = 0;
    for (unsigned i = 0; i < 8; ++i) value |= (uint64_t)p[i] << (i * 8);
    return value;
}

static int king_ctr_descriptor(KingProbeResult *result, int *loaded_index) {
    uint64_t section_length = 0, gates_length = 0;
    const uint8_t *section = sf_loaded_module_code_bytes(&section_length);
    const uint8_t *gates = sf_loaded_module_gate_bytes(&gates_length);
    SFModuleIndexV3 index;
    uint32_t gate_count = 0;
    if (!section || section_length > SIZE_MAX || !gates || gates_length > SIZE_MAX ||
        sf_module_index_v3_read(section, (size_t)section_length, &index) ||
        sf_gate_table_read(gates, (size_t)gates_length, &gate_count) ||
        gate_count != index.gate_count) return 0;
    const SFModuleV3 *sdk = NULL;
    for (uint32_t i = 0; i < index.count; ++i)
        if (!strcmp(index.modules[i].name, "sdk")) sdk = &index.modules[i];
    if (!sdk || sdk->patch_delta < 0 || sdk->key_indices[3] != 3) return 0;
    int module = -1;
    for (uint32_t i = 0; i < index.count; ++i)
        if (!strcmp(dm_probe_module_name((int)i), "sdk")) module = (int)i;
    result->check_module_loaded = module >= 0 && dm_probe_module_loaded(module) &&
        dm_probe_module_base(module);
    if (!result->check_module_loaded) return 0;
    snprintf(result->module_name, sizeof result->module_name, "%s", "sdk");
    snprintf(result->module_build_id, sizeof result->module_build_id, "%s",
             dm_probe_module_build_id(module));
    char signed_id[33];
    static const char hex[] = "0123456789abcdef";
    for (unsigned i = 0; i < 16; ++i) {
        signed_id[i * 2] = hex[sdk->build_id[i] >> 4];
        signed_id[i * 2 + 1] = hex[sdk->build_id[i] & 15];
    }
    signed_id[32] = 0;
    result->check_build_id = !strcmp(result->module_build_id, result->expected_build_id) &&
        !strcmp(signed_id, result->expected_build_id);
    if (!result->check_build_id) return 0;
    const uint8_t *pieces = section + SF_MODULE_V3_HEADER_BYTES +
        index.count * SF_MODULE_V3_MODULE_BYTES + sdk->first_piece * SF_MODULE_V3_PIECE_BYTES;
    uint64_t text_offset = probe_u64(pieces + 16);
    uint64_t text_length = probe_u64(pieces + 24);
    uint64_t patch_offset = probe_u64(pieces + 2 * SF_MODULE_V3_PIECE_BYTES + 16);
    uint64_t patch_length = probe_u64(pieces + 2 * SF_MODULE_V3_PIECE_BYTES + 24);
    SFGateRecord selected = {0};
    unsigned matches = 0;
    for (uint32_t i = 0; i < sdk->gate_count; ++i) {
        SFGateRecord gate;
        sf_gate_record_decode(gates, sdk->first_gate + i, &gate);
        if (gate.kind == SF_GATE_CTR) {
            selected = gate;
            ++matches;
        }
    }
    uint64_t entry = 0;
    if (matches != 1 || sf_king_ctr_probe_validate(section + text_offset, text_length,
        section + patch_offset, patch_length, sdk->patch_delta, sdk->key_page_off,
        &selected, &entry)) return 0;
    uint8_t *base = dm_probe_module_base(module);
    uint64_t size = dm_probe_module_size(module);
    uint64_t key_length = dm_probe_module_key_page_size(module);
    uint64_t delta = (uint64_t)sdk->patch_delta;
    if (!size || size > UINTPTR_MAX - (uintptr_t)base ||
        text_length > size || sdk->text_end != dm_probe_module_text_end(module) ||
        sdk->key_page_off != dm_probe_module_key_page_off(module) || key_length != 0x4000 ||
        sdk->key_page_off > size || key_length > size - sdk->key_page_off ||
        delta > size || patch_length > size - delta || entry > size || 72 > size - entry ||
        sdk->data_offset >= size) return 0;
    uint32_t patch_current = 0, patch_maximum = 0;
    int protections = king_probe_protection((uintptr_t)base, (size_t)text_length,
        &result->text_prot_current, &result->text_prot_maximum) &&
        king_probe_protection((uintptr_t)base + delta, (size_t)patch_length,
        &patch_current, &patch_maximum) &&
        king_probe_protection((uintptr_t)base + sdk->data_offset, 1,
        &result->data_prot_current, &result->data_prot_maximum) &&
        king_probe_protection((uintptr_t)base + sdk->key_page_off, (size_t)key_length,
        &result->key_prot_current, &result->key_prot_maximum);
    result->check_memory_protections = protections &&
        result->text_prot_current == (VM_PROT_READ | VM_PROT_EXECUTE) &&
        result->text_prot_maximum == (VM_PROT_READ | VM_PROT_EXECUTE) &&
        patch_current == (VM_PROT_READ | VM_PROT_EXECUTE) &&
        patch_maximum == (VM_PROT_READ | VM_PROT_EXECUTE) &&
        result->data_prot_current == (VM_PROT_READ | VM_PROT_WRITE) &&
        result->data_prot_maximum == (VM_PROT_READ | VM_PROT_WRITE) &&
        result->key_prot_current == VM_PROT_READ && result->key_prot_maximum == VM_PROT_READ;
    if (!result->check_memory_protections) return 0;
    uint64_t mapped_entry = 0;
    result->check_instruction_bytes = !sf_king_ctr_probe_validate(base, text_length,
        base + delta, patch_length, sdk->patch_delta, sdk->key_page_off, &selected, &mapped_entry) &&
        entry == mapped_entry;
    if (!result->check_instruction_bytes) return 0;
    result->function_offset = entry;
    result->expected_insn0 = 0xa9bf7bfdu;
    result->expected_insn1 = 0x14000007u;
    memcpy(&result->actual_insn0, base + entry, sizeof result->actual_insn0);
    memcpy(&result->actual_insn1, base + entry + 4, sizeof result->actual_insn1);
    *loaded_index = module;
    return 1;
}

static void king_probe_precall_ctr(KingProbeResult *result) {
    snprintf(result->expected_build_id, sizeof result->expected_build_id, "%s",
             "0023a1b06130cd795f7bc4613772af0a");
    result->expected_return_value = SF_KING_CTR_EXPECTED;
    result->expected_insn0 = 0xa9bf7bfdu;
    result->expected_insn1 = 0x14000007u;
    uint64_t length = 0;
    const uint8_t *section = sf_loaded_module_code_bytes(&length);
    result->actual_section_size = length;
    result->check_section_size = section && length == result->expected_section_size;
    if (!result->check_section_size) return;
    int module;
    king_ctr_descriptor(result, &module);
}

static void now_iso8601(char *buf, size_t len) {
    time_t t = time(NULL);
    struct tm *tm = gmtime(&t);
    strftime(buf, len, "%Y-%m-%dT%H:%M:%SZ", tm);
}
#endif

void dm_king_probe_precall(int diagnostic_mode, KingProbeResult *result) {
    dm_king_probe_precall_rung(diagnostic_mode, 1, result);
}

void dm_king_probe_precall_rung(int diagnostic_mode, int rung, KingProbeResult *result) {
    if (!result) return;
    memset(result, 0, sizeof(*result));
    result->rung = rung ? (uint32_t)rung : 1;
    if (result->rung > 2) {
        errno = EINVAL;
        return;
    }
    result->function_offset = result->rung == 1 ? KING_PROBE_FUNCTION_OFFSET : 0;

#if TARGET_OS_IPHONE
    now_iso8601(result->timestamp, sizeof result->timestamp);
    result->diagnostic_enabled = diagnostic_mode ? 1 : 0;

    if (!diagnostic_mode) {
        result->overall = 0;
        return;
    }
    snprintf(result->expected_build_id, sizeof result->expected_build_id,
             "%s", "ab62fe8edd07a6a293f885d54359e559");
    result->expected_section_size = KING_PROBE_EXPECTED_SECTION_SIZE;
    result->expected_insn0 = KING_PROBE_EXPECTED_INSN0;
    result->expected_insn1 = KING_PROBE_EXPECTED_INSN1;
    result->expected_return_value = KING_PROBE_EXPECTED_RETURN;
    result->check_not_traced = (dm_process_is_traced() == 0) ? 1 : 0;

    // 1. Wait for module preloading to complete.
    int preload_rc = dm_host_preload_wait();
    result->preload_completed = (preload_rc == 1) ? 1 : 0;

    // 2. Check the signed module index is active.
    result->index_active = dm_module_source_active() ? 1 : 0;
    result->check_index_active = result->index_active;
    if (!result->preload_completed || !result->index_active) return;
    if (result->rung == 2) {
        king_probe_precall_ctr(result);
        return;
    }

    // 3. Find the subsdk1 module via accessor (avoids including dm.h which needs
    // generated game_profile.h unavailable to the iOS app target).
    int subsdk1_idx = dm_probe_subsdk1_index();
    result->check_module_loaded = (subsdk1_idx >= 0 && dm_probe_module_loaded(subsdk1_idx) && dm_probe_module_base(subsdk1_idx) != NULL) ? 1 : 0;
    if (!result->check_module_loaded) return;
    const char *name = dm_probe_module_name(subsdk1_idx);
    snprintf(result->module_name, sizeof result->module_name, "%s", name);
    const char *build_id = dm_probe_module_build_id(subsdk1_idx);
    snprintf(result->module_build_id, sizeof result->module_build_id, "%s", build_id);

    // 4. Check build ID matches the expected King build.
    result->check_build_id = !strcmp(build_id, result->expected_build_id);

    // 5. Check code section size.
    unsigned long sectionSize = 0;
    const struct mach_header_64 *mh = loaded_header();
    const uint8_t *section = mh ? getsectiondata(mh, "__TEXT", "__dmcode", &sectionSize) : NULL;
    result->expected_section_size = KING_PROBE_EXPECTED_SECTION_SIZE;
    result->actual_section_size = (uint64_t)sectionSize;
    result->check_section_size = (section && sectionSize == KING_PROBE_EXPECTED_SECTION_SIZE) ? 1 : 0;

    // 6. Check memory protections.
    uint8_t *mod_base = dm_probe_module_base(subsdk1_idx);
    uint64_t module_size = dm_probe_module_size(subsdk1_idx);
    uint64_t text_end = dm_probe_module_text_end(subsdk1_idx);
    uint64_t key_page_off = dm_probe_module_key_page_off(subsdk1_idx);
    uint64_t key_page_size = dm_probe_module_key_page_size(subsdk1_idx);
    if (!result->check_build_id || !result->check_section_size ||
        text_end < KING_PROBE_FUNCTION_OFFSET + 8 || text_end > module_size ||
        text_end > UINT64_MAX - 0x3fff || !key_page_size || key_page_off > module_size ||
        key_page_size > module_size - key_page_off ||
        module_size > UINTPTR_MAX - (uintptr_t)mod_base) return;

    uint64_t textPage = (text_end + 0x3fff) & ~UINT64_C(0x3fff);
    if (textPage >= module_size) return;
    uintptr_t textAddress = (uintptr_t)mod_base + KING_PROBE_FUNCTION_OFFSET;
    uintptr_t dataAddress = (uintptr_t)mod_base + textPage;
    uintptr_t keyAddress = (uintptr_t)mod_base + key_page_off;

    int prot_ok = 1;
    if (!king_probe_protection(textAddress, 8, &result->text_prot_current, &result->text_prot_maximum)) prot_ok = 0;
    if (!king_probe_protection(dataAddress, 1, &result->data_prot_current, &result->data_prot_maximum)) prot_ok = 0;
    if (!king_probe_protection(keyAddress, (size_t)key_page_size, &result->key_prot_current, &result->key_prot_maximum)) prot_ok = 0;

    result->check_memory_protections =
        prot_ok &&
        result->text_prot_current == (VM_PROT_READ | VM_PROT_EXECUTE) &&
        result->text_prot_maximum == (VM_PROT_READ | VM_PROT_EXECUTE) &&
        result->data_prot_current == (VM_PROT_READ | VM_PROT_WRITE) &&
        result->data_prot_maximum == (VM_PROT_READ | VM_PROT_WRITE) &&
        result->key_prot_current == VM_PROT_READ && result->key_prot_maximum == VM_PROT_READ
            ? 1 : 0;
    if (!result->check_memory_protections) return;

    // 7. Check instruction bytes at the probed offset.
    const uint32_t *code = (const uint32_t *)((uintptr_t)mod_base + KING_PROBE_FUNCTION_OFFSET);
    result->expected_insn0 = KING_PROBE_EXPECTED_INSN0;
    result->actual_insn0 = code ? code[0] : 0;
    result->expected_insn1 = KING_PROBE_EXPECTED_INSN1;
    result->actual_insn1 = code ? code[1] : 0;
    result->check_instruction_bytes =
        (code && code[0] == KING_PROBE_EXPECTED_INSN0 && code[1] == KING_PROBE_EXPECTED_INSN1) ? 1 : 0;

#endif
}

void dm_king_probe_call_checked(KingProbeResult *result) {
    if (!result) return;

#if TARGET_OS_IPHONE
    // Only execute if all pre-call checks passed.
    if (!dm_king_probe_ready(result)) {
        result->function_return_value = 0;
        result->check_function_executed = 0;
        return;
    }

    if (dm_king_probe_rung(result) == 2) {
        static atomic_flag invoking = ATOMIC_FLAG_INIT;
        if (atomic_flag_test_and_set(&invoking)) return;
        int module = -1;
        int valid = king_ctr_descriptor(result, &module) && dm_king_probe_ready(result) &&
            dm_king_probe_prepare_worker_gate();
        if (valid) {
            uint8_t *base = dm_probe_module_base(module);
            memset(&result->canaries, 0, sizeof result->canaries);
            result->ctr_gate_hits_before = dm_king_probe_ctr_gate_hits();
            result->function_return_value = dm_king_probe_invoke(
                (uint32_t (*)(void))((uintptr_t)base + result->function_offset), &result->canaries);
            result->ctr_gate_hits_after = dm_king_probe_ctr_gate_hits();
            if (result->ctr_gate_hits_after >= result->ctr_gate_hits_before)
                result->ctr_gate_delta = result->ctr_gate_hits_after - result->ctr_gate_hits_before;
            result->check_ctr_gate = result->ctr_gate_hits_before != UINT64_MAX &&
                result->ctr_gate_hits_after == result->ctr_gate_hits_before + 1;
            result->check_abi_preserved = dm_king_probe_canaries_preserved(&result->canaries);
            result->check_function_executed = 1;
        }
        atomic_flag_clear(&invoking);
        return;
    }

    // Look up subsdk1 via accessor (avoids direct module_t access).
    int subsdk1_idx = dm_probe_subsdk1_index();
    if (subsdk1_idx < 0 || !dm_probe_module_loaded(subsdk1_idx) || dm_probe_module_base(subsdk1_idx) == NULL) {
        result->function_return_value = 0;
        result->check_function_executed = 0;
        return;
    }

    // Execute the actual mapped guest function at subsdk1 + 0x336c50.
    uint64_t objectStorage = 0;
    uint8_t *mod_base = dm_probe_module_base(subsdk1_idx);
    uint32_t (*getKind)(const void *) = (uint32_t (*)(const void *))((uintptr_t)mod_base + KING_PROBE_FUNCTION_OFFSET);
    result->function_return_value = getKind(&objectStorage);
    result->check_function_executed = 1;
#endif
}

void dm_king_probe_finalize(KingProbeResult *result) {
    if (!result) return;
    result->expected_return_value = dm_king_probe_rung(result) == 2 ?
        SF_KING_CTR_EXPECTED : KING_PROBE_EXPECTED_RETURN;

    // Overall result: every individual check must pass.
    int all_pass = dm_king_probe_rung(result) <= 2 &&
                   (dm_king_probe_rung(result) != 2 ||
                    (result->check_ctr_gate && result->check_abi_preserved)) &&
                   result->diagnostic_enabled &&
                   result->preload_completed &&
                   result->check_index_active &&
                   result->check_module_loaded &&
                   result->check_build_id &&
                   result->check_section_size &&
                   result->check_memory_protections &&
                   result->check_instruction_bytes &&
                   result->check_not_traced &&
                   result->check_function_executed &&
                   result->function_return_value == result->expected_return_value;
    result->overall = all_pass ? 1 : 0;
}

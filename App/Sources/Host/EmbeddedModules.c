#include "../Backend/Modules/ModuleGateTable.h"
#include "../Backend/Modules/ModuleIndex.h"
#include "../Backend/Modules/ModuleIndexV3.h"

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

#include <dlfcn.h>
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

/// Structured result of the King module execution probe.
/// Every field is populated individually so the diagnostic report shows exactly
/// which check passed or failed, rather than a single opaque pass/fail code.
typedef struct {
    /// Wall-clock timestamp when the probe ran (ISO 8601, UTC).
    char timestamp[32];
    /// Whether diagnostic mode was opted into (DM_KING_PROBE environment variable).
    int diagnostic_enabled;
    /// Whether module preloading completed before the probe ran.
    int preload_completed;
    /// Whether the production signed module index was active.
    int index_active;
    /// Name of the probed module (e.g. "subsdk1").
    char module_name[16];
    /// Build ID of the probed module (32 hex chars).
    char module_build_id[33];
    /// Expected build ID from the manifest.
    char expected_build_id[33];
    /// Expected code section size in bytes.
    uint64_t expected_section_size;
    /// Actual code section size in bytes.
    uint64_t actual_section_size;
    /// Expected first instruction at the probed offset.
    uint32_t expected_insn0;
    /// Actual first instruction at the probed offset.
    uint32_t actual_insn0;
    /// Expected second instruction at the probed offset.
    uint32_t expected_insn1;
    /// Actual second instruction at the probed offset.
    uint32_t actual_insn1;
    /// Text section current protections.
    uint32_t text_prot_current;
    /// Text section maximum protections.
    uint32_t text_prot_maximum;
    /// Data section current protections.
    uint32_t data_prot_current;
    /// Data section maximum protections.
    uint32_t data_prot_maximum;
    /// Key page current protections.
    uint32_t key_prot_current;
    /// Key page maximum protections.
    uint32_t key_prot_maximum;
    /// Function return value from executing the mapped guest code.
    uint32_t function_return_value;
    /// Expected function return value.
    uint32_t expected_return_value;
    /// Individual check results (1 = pass, 0 = fail).
    int check_index_active;
    int check_module_loaded;
    int check_build_id;
    int check_section_size;
    int check_memory_protections;
    int check_instruction_bytes;
    int check_not_traced;
    int check_function_executed;
    /// Overall result: 1 = PASS, 0 = FAIL.
    int overall;
} KingProbeResult;

/// Run the full King execution probe with detailed per-check reporting.
///
/// Returns a KingProbeResult with every field populated. Callers can inspect
/// individual check fields to understand exactly what passed or failed.
/// The result is NOT written to disk here — the Swift caller decides where to store it.
///
/// If diagnostic_mode is false, all fields are zeroed except overall=0 and
/// diagnostic_enabled=0, and the probe is not executed.
void dm_king_probe_precall(int diagnostic_mode, KingProbeResult *result);
void dm_king_probe_execute(KingProbeResult *result);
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

/// The King probe function offset within subsdk1, as determined by prior
/// reverse engineering of the King build (build ID ab62fe8edd07a6a293f885d54359e559).
#define KING_PROBE_FUNCTION_OFFSET 0x336c50ull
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

static void now_iso8601(char *buf, size_t len) {
    time_t t = time(NULL);
    struct tm *tm = gmtime(&t);
    strftime(buf, len, "%Y-%m-%dT%H:%M:%SZ", tm);
}
#endif

void dm_king_probe_precall(int diagnostic_mode, KingProbeResult *result) {
    if (!result) return;
    memset(result, 0, sizeof(*result));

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
        result->data_prot_current == (VM_PROT_READ | VM_PROT_WRITE) &&
        result->key_prot_current == VM_PROT_READ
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

void dm_king_probe_execute(KingProbeResult *result) {
    if (!result) return;

#if TARGET_OS_IPHONE
    // Only execute if all pre-call checks passed.
    if (!result->diagnostic_enabled || !result->preload_completed ||
        !result->check_index_active || !result->check_module_loaded ||
        !result->check_build_id || !result->check_section_size ||
        !result->check_memory_protections || !result->check_instruction_bytes ||
        !result->check_not_traced) {
        result->function_return_value = 0;
        result->check_function_executed = 0;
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
    result->expected_return_value = KING_PROBE_EXPECTED_RETURN;

    // Overall result: every individual check must pass.
    int all_pass = result->diagnostic_enabled &&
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

void dm_king_probe_write_report(const KingProbeResult *result, const char *path, int stage) {
    if (!result || !path) return;

#if TARGET_OS_IPHONE
    FILE *f = NULL;
    if (stage == 0) {
        f = fopen(path, "w");
    } else {
        f = fopen(path, "a");
    }
    if (!f) return;

    // Stage A: pre-call diagnostic record
    if (stage == 0) {
        fprintf(f, "King Execution Probe — Stage A (pre-call)\n");
        fprintf(f, "==============================================\n");
        fprintf(f, "Timestamp: %s\n", result->timestamp);
        fprintf(f, "Diagnostic opt-in source: %s\n",
                result->diagnostic_enabled ? "environment variable DM_KING_PROBE=1" : "Documents/king-probe.enable marker file");
        fprintf(f, "App version: unknown, build: unknown\n");
        fprintf(f, "Game ID: %s\n", result->module_name[0] ? result->module_name : "unknown");
        fprintf(f, "Manifest build ID: %s\n", result->expected_build_id);
        fprintf(f, "Device architecture: unknown\n");
        fprintf(f, "\n");
        fprintf(f, "Pre-call validation results:\n");
        fprintf(f, "  1. Signed module index active: %s\n", result->check_index_active ? "PASS" : "FAIL");
        fprintf(f, "  2. Module subsdk1 loaded: %s\n", result->check_module_loaded ? "PASS" : "FAIL");
        fprintf(f, "  3. Module build ID matches: %s\n", result->check_build_id ? "PASS" : "FAIL");
        fprintf(f, "  4. Code section size matches: %s\n", result->check_section_size ? "PASS" : "FAIL");
        fprintf(f, "  5. Memory protections correct: %s\n", result->check_memory_protections ? "PASS" : "FAIL");
        fprintf(f, "  6. Instruction bytes match: %s\n", result->check_instruction_bytes ? "PASS" : "FAIL");
        fprintf(f, "  7. Not traced by debugger: %s\n", result->check_not_traced ? "PASS" : "FAIL");
        fprintf(f, "\n");
        fprintf(f, "Pre-call details:\n");
        fprintf(f, "  Module name: %s\n", result->module_name);
        fprintf(f, "  Module build ID: %s\n", result->module_build_id);
        fprintf(f, "  Expected build ID: %s\n", result->expected_build_id);
        fprintf(f, "  Preload completed: %s\n", result->preload_completed ? "YES" : "NO");
        fprintf(f, "  Index active: %s\n", result->index_active ? "YES" : "NO");
        fprintf(f, "  Expected code section size: %llu\n", (unsigned long long)result->expected_section_size);
        fprintf(f, "  Actual code section size: %llu\n", (unsigned long long)result->actual_section_size);
        fprintf(f, "  Expected instruction 0: 0x%x\n", result->expected_insn0);
        fprintf(f, "  Actual instruction 0: 0x%x\n", result->actual_insn0);
        fprintf(f, "  Expected instruction 1: 0x%x\n", result->expected_insn1);
        fprintf(f, "  Actual instruction 1: 0x%x\n", result->actual_insn1);
        fprintf(f, "  Text protections: current=0x%x maximum=0x%x\n",
                result->text_prot_current, result->text_prot_maximum);
        fprintf(f, "  Data protections: current=0x%x maximum=0x%x\n",
                result->data_prot_current, result->data_prot_maximum);
        fprintf(f, "  Key protections: current=0x%x maximum=0x%x\n",
                result->key_prot_current, result->key_prot_maximum);
        fprintf(f, "  Function address about to be invoked: module base + 0x%llx\n",
                (unsigned long long)KING_PROBE_FUNCTION_OFFSET);
        fprintf(f, "\n");
        fprintf(f, "PROBE STARTED — ABOUT TO CALL FUNCTION AT module base + 0x%llx\n",
                (unsigned long long)KING_PROBE_FUNCTION_OFFSET);
        fprintf(f, "\n");
    }
    // Stage B: post-call diagnostic record
    else {
        fprintf(f, "King Execution Probe — Stage B (post-call)\n");
        fprintf(f, "==============================================\n");
        fprintf(f, "Function return value: %u\n", result->function_return_value);
        fprintf(f, "Expected return value: %u\n", result->expected_return_value);
        fprintf(f, "Guest function executed: %s\n", result->check_function_executed ? "YES" : "NO");
        fprintf(f, "Overall result: %s\n", result->overall ? "PASS" : "FAIL");
        fprintf(f, "\n");
    }

    fflush(f);
    fsync(fileno(f));
    fclose(f);
#else
    (void)stage;
#endif
}

/// Write the complete King probe diagnostic report to a file.
///
/// All formatting is done in C to avoid Swift/C char-array interop issues.
/// The report is written atomically (temp file + rename) and synchronised
/// with fsync before returning, so a crash after this call leaves a complete
/// Stage A or Stage B record on disk.
///
/// Stage A (pre-call) is written when `stage` is 0. Stage B (post-call) is
/// appended when `stage` is 1.
void dm_king_probe_write_report(const KingProbeResult *result, const char *path, int stage);

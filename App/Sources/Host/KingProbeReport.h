#ifndef SWITCHFORGE_KING_PROBE_REPORT_H
#define SWITCHFORGE_KING_PROBE_REPORT_H

#include <stdint.h>
#include "KingProbeCanary.h"

/// Structured result of the King module execution probe.
/// Every field is populated individually so the diagnostic report shows exactly
/// which check passed or failed, rather than a single opaque pass/fail code.
typedef struct {
    /// Wall-clock timestamp when the probe ran (ISO 8601, UTC).
    char timestamp[32];
    /// Whether diagnostic mode was opted into by environment variable or marker file.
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
    char app_version[64];
    char app_build[64];
    char device_model[128];
    char os_version[128];
    char architecture[32];
    uint64_t run_number;
    int stage_a_persisted;
    uint32_t rung;
    uint64_t function_offset;
    uint64_t ctr_gate_hits_before;
    uint64_t ctr_gate_hits_after;
    uint64_t ctr_gate_delta;
    int check_ctr_gate;
    int check_abi_preserved;
    KingProbeCanaries canaries;
} KingProbeResult;

/// The King probe function offset within subsdk1, as determined by prior
/// reverse engineering of the King build (build ID ab62fe8edd07a6a293f885d54359e559).
#define KING_PROBE_FUNCTION_OFFSET 0x336c50ull

/// Write one stage of the King probe diagnostic report to a file.
///
/// All formatting is done in C to avoid Swift/C char-array interop issues.
/// Returns 1 only after writing, checking ferror, flushing, fsync and closing
/// succeed; returns 0 with errno on failure. Writes are not atomic: a failure
/// or crash during writing may leave a partial record.
///
/// Stage A (pre-call) appends when `stage` is 0. Stage B (post-call) is
/// appended when `stage` is 1; all other stage values fail with EINVAL.
void dm_king_probe_set_metadata(KingProbeResult *result, const char *app_version,
    const char *app_build, const char *device_model, const char *os_version,
    const char *architecture);
int dm_king_probe_write_report(KingProbeResult *result, const char *path, int stage);
int dm_king_probe_validate_stage_a(const KingProbeResult *result, const char *path);
void dm_king_probe_precall(int diagnostic_mode, KingProbeResult *result);
void dm_king_probe_precall_rung(int diagnostic_mode, int rung, KingProbeResult *result);
int dm_king_probe_prepare_worker_gate(void);
void dm_king_probe_finalize(KingProbeResult *result);
int dm_king_probe_execute(KingProbeResult *result, const char *report_path);

static inline uint32_t dm_king_probe_rung(const KingProbeResult *result) {
    return result && result->rung ? result->rung : 1;
}

static inline int dm_king_probe_ready(const KingProbeResult *result) {
    return result && dm_king_probe_rung(result) <= 2 &&
        result->diagnostic_enabled && result->preload_completed &&
        result->check_index_active && result->check_module_loaded &&
        result->check_build_id && result->check_section_size &&
        result->check_memory_protections && result->check_instruction_bytes &&
        result->check_not_traced;
}

#endif

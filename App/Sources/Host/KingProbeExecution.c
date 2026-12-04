#include "KingProbeReport.h"

#include <errno.h>
#include <string.h>
#include <pthread.h>
#if defined(__APPLE__)
#include <TargetConditionals.h>
#endif

void dm_king_probe_precall(int diagnostic_mode, KingProbeResult *result);
void dm_king_probe_call_checked(KingProbeResult *result);

int dm_king_probe_prepare_worker_gate(void) {
#if TARGET_OS_IPHONE || defined(SF_PROBE_GATE_FIXTURE)
    extern pthread_key_t g_keygate;
    extern void guest_gate_stack(int own_stack);
    extern const uint8_t dm_gate_stubs[];
    extern uint64_t dm_gate_top[];
    uintptr_t gate = (uintptr_t)pthread_getspecific(g_keygate);
    if (!gate) {
        guest_gate_stack(0);
        gate = (uintptr_t)pthread_getspecific(g_keygate);
    }
    uintptr_t first = (uintptr_t)dm_gate_stubs;
    if (gate < first || gate - first >= 16 * 1024 || (gate - first) % 16) return 0;
    uint64_t top = dm_gate_top[(gate - first) / 16];
    return top && !(top & 15);
#else
    return 0;
#endif
}

int dm_king_probe_execute(KingProbeResult *result, const char *report_path) {
    if (!result || !report_path || !report_path[0] || !result->diagnostic_enabled) {
        errno = EINVAL;
        return 0;
    }
    if (!dm_king_probe_validate_stage_a(result, report_path)) return 0;
    int initially_ready = dm_king_probe_ready(result);
    KingProbeResult fresh;
    memset(&fresh, 0, sizeof fresh);
    uint32_t rung = dm_king_probe_rung(result);
    if (rung == 1) dm_king_probe_precall(1, &fresh);
    else dm_king_probe_precall_rung(1, (int)rung, &fresh);
    if (dm_king_probe_rung(&fresh) != rung) {
        errno = EINVAL;
        return 0;
    }
    result->diagnostic_enabled = fresh.diagnostic_enabled;
    result->preload_completed = fresh.preload_completed;
    result->index_active = fresh.index_active;
    memcpy(result->module_name, fresh.module_name, sizeof result->module_name);
    memcpy(result->module_build_id, fresh.module_build_id, sizeof result->module_build_id);
    memcpy(result->expected_build_id, fresh.expected_build_id, sizeof result->expected_build_id);
    result->expected_section_size = fresh.expected_section_size;
    result->actual_section_size = fresh.actual_section_size;
    result->expected_insn0 = fresh.expected_insn0;
    result->actual_insn0 = fresh.actual_insn0;
    result->expected_insn1 = fresh.expected_insn1;
    result->actual_insn1 = fresh.actual_insn1;
    result->text_prot_current = fresh.text_prot_current;
    result->text_prot_maximum = fresh.text_prot_maximum;
    result->data_prot_current = fresh.data_prot_current;
    result->data_prot_maximum = fresh.data_prot_maximum;
    result->key_prot_current = fresh.key_prot_current;
    result->key_prot_maximum = fresh.key_prot_maximum;
    result->expected_return_value = fresh.expected_return_value;
    result->function_return_value = 0;
    result->check_index_active = fresh.check_index_active;
    result->check_module_loaded = fresh.check_module_loaded;
    result->check_build_id = fresh.check_build_id;
    result->check_section_size = fresh.check_section_size;
    result->check_memory_protections = fresh.check_memory_protections;
    result->check_instruction_bytes = fresh.check_instruction_bytes;
    result->check_not_traced = fresh.check_not_traced;
    result->function_offset = fresh.function_offset;
    result->ctr_gate_hits_before = 0;
    result->ctr_gate_hits_after = 0;
    result->ctr_gate_delta = 0;
    result->check_ctr_gate = 0;
    result->check_abi_preserved = 0;
    memset(&result->canaries, 0, sizeof result->canaries);
    result->check_function_executed = 0;
    result->overall = 0;
    if (initially_ready && dm_king_probe_ready(result)) dm_king_probe_call_checked(result);
    return 1;
}

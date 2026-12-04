#include "KingProbeReport.h"

#include <errno.h>
#include <string.h>

void dm_king_probe_precall(int diagnostic_mode, KingProbeResult *result);
void dm_king_probe_call_checked(KingProbeResult *result);

int dm_king_probe_execute(KingProbeResult *result, const char *report_path) {
    if (!result || !report_path || !report_path[0] || !result->diagnostic_enabled) {
        errno = EINVAL;
        return 0;
    }
    if (!dm_king_probe_validate_stage_a(result, report_path)) return 0;
    int initially_ready = dm_king_probe_ready(result);
    KingProbeResult fresh;
    memset(&fresh, 0, sizeof fresh);
    dm_king_probe_precall(1, &fresh);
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
    result->check_function_executed = 0;
    result->overall = 0;
    if (initially_ready && dm_king_probe_ready(result)) dm_king_probe_call_checked(result);
    return 1;
}

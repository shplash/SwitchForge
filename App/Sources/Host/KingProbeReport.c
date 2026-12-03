#define _POSIX_C_SOURCE 200809L

#include "KingProbeReport.h"

#include <errno.h>
#include <stdio.h>
#include <unistd.h>

int dm_king_probe_write_report(const KingProbeResult *result, const char *path, int stage) {
    if (!result || !path || !path[0] || (stage != 0 && stage != 1)) {
        errno = EINVAL;
        return 0;
    }

    errno = 0;
    FILE *f = fopen(path, stage == 0 ? "w" : "a");
    if (!f) {
        if (!errno) errno = EIO;
        return 0;
    }

    errno = 0;
    int written;
    // Stage A: pre-call diagnostic record
    if (stage == 0) {
        written = fprintf(f,
            "King Execution Probe — Stage A (pre-call)\n"
            "==============================================\n"
            "Timestamp: %.32s\n"
            "Diagnostic opt-in: %s\n"
            "App version: unknown, build: unknown\n"
            "Game ID: %.16s\n"
            "Manifest build ID: %.32s\n"
            "Device architecture: unknown\n"
            "\n"
            "Pre-call validation results:\n"
            "  1. Signed module index active: %s\n"
            "  2. Module subsdk1 loaded: %s\n"
            "  3. Module build ID matches: %s\n"
            "  4. Code section size matches: %s\n"
            "  5. Memory protections correct: %s\n"
            "  6. Instruction bytes match: %s\n"
            "  7. Not traced by debugger: %s\n"
            "\n"
            "Pre-call details:\n"
            "  Module name: %.16s\n"
            "  Module build ID: %.32s\n"
            "  Expected build ID: %.32s\n"
            "  Preload completed: %s\n"
            "  Index active: %s\n"
            "  Expected code section size: %llu\n"
            "  Actual code section size: %llu\n"
            "  Expected instruction 0: 0x%x\n"
            "  Actual instruction 0: 0x%x\n"
            "  Expected instruction 1: 0x%x\n"
            "  Actual instruction 1: 0x%x\n"
            "  Text protections: current=0x%x maximum=0x%x\n"
            "  Data protections: current=0x%x maximum=0x%x\n"
            "  Key protections: current=0x%x maximum=0x%x\n"
            "  Function address about to be invoked: module base + 0x%llx\n"
            "\n"
            "PROBE STARTED — ABOUT TO CALL FUNCTION AT module base + 0x%llx\n"
            "\n",
            result->timestamp,
            result->diagnostic_enabled
                ? "enabled (DM_KING_PROBE=1 or Documents/king-probe.enable)" : "disabled",
            result->module_name[0] ? result->module_name : "unknown",
            result->expected_build_id,
            result->check_index_active ? "PASS" : "FAIL",
            result->check_module_loaded ? "PASS" : "FAIL",
            result->check_build_id ? "PASS" : "FAIL",
            result->check_section_size ? "PASS" : "FAIL",
            result->check_memory_protections ? "PASS" : "FAIL",
            result->check_instruction_bytes ? "PASS" : "FAIL",
            result->check_not_traced ? "PASS" : "FAIL",
            result->module_name, result->module_build_id, result->expected_build_id,
            result->preload_completed ? "YES" : "NO",
            result->index_active ? "YES" : "NO",
            (unsigned long long)result->expected_section_size,
            (unsigned long long)result->actual_section_size,
            result->expected_insn0, result->actual_insn0,
            result->expected_insn1, result->actual_insn1,
            result->text_prot_current, result->text_prot_maximum,
            result->data_prot_current, result->data_prot_maximum,
            result->key_prot_current, result->key_prot_maximum,
            (unsigned long long)KING_PROBE_FUNCTION_OFFSET,
            (unsigned long long)KING_PROBE_FUNCTION_OFFSET);
    }
    // Stage B: post-call diagnostic record
    else {
        written = fprintf(f,
            "King Execution Probe — Stage B (post-call)\n"
            "==============================================\n"
            "Timestamp: %.32s\n"
            "Function return value: %u\n"
            "Expected return value: %u\n"
            "Guest function executed: %s\n"
            "Overall result: %s\n"
            "\n",
            result->timestamp, result->function_return_value, result->expected_return_value,
            result->check_function_executed ? "YES" : "NO",
            result->overall ? "PASS" : "FAIL");
    }

    int error = written < 0 ? (errno ? errno : EIO) : 0;
    errno = 0;
    if (ferror(f) && !error) error = errno ? errno : EIO;
    errno = 0;
    if (fflush(f) != 0 && !error) error = errno ? errno : EIO;
    errno = 0;
    if (fsync(fileno(f)) != 0 && !error) error = errno ? errno : EIO;
    errno = 0;
    if (fclose(f) != 0 && !error) error = errno ? errno : EIO;
    if (error) {
        errno = error;
        return 0;
    }
    return 1;
}

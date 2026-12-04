#define _POSIX_C_SOURCE 200809L

#include "KingProbeReport.h"

#include <errno.h>
#include <stdio.h>
#include <fcntl.h>
#include <string.h>
#include <unistd.h>

static void metadata_copy(char *out, size_t size, const char *value) {
    if (!value || !value[0]) value = "unknown";
    size_t i = 0;
    for (; i + 1 < size && value[i]; ++i) {
        unsigned char c = (unsigned char)value[i];
        out[i] = c < 32 || c == 127 ? ' ' : (char)c;
    }
    out[i] = 0;
}

void dm_king_probe_set_metadata(KingProbeResult *result, const char *app_version,
    const char *app_build, const char *device_model, const char *os_version,
    const char *architecture) {
    if (!result) return;
    metadata_copy(result->app_version, sizeof result->app_version, app_version);
    metadata_copy(result->app_build, sizeof result->app_build, app_build);
    metadata_copy(result->device_model, sizeof result->device_model, device_model);
    metadata_copy(result->os_version, sizeof result->os_version, os_version);
    metadata_copy(result->architecture, sizeof result->architecture, architecture);
}

typedef struct {
    uint64_t maximum;
    int found_a;
    int found_b;
} ProbeLog;

static int read_line(FILE *file, char *line, size_t size) {
    size_t length = 0;
    int c;
    while ((c = fgetc(file)) != EOF) {
        if (!c || length + 1 >= size) {
            errno = EINVAL;
            return -1;
        }
        line[length++] = (char)c;
        if (c == '\n') {
            line[length] = 0;
            return 1;
        }
    }
    if (ferror(file)) {
        if (!errno) errno = EIO;
        return -1;
    }
    if (length) {
        errno = EINVAL;
        return -1;
    }
    return 0;
}

static int parse_run(const char *line, const char *prefix, uint64_t *run) {
    size_t length = strlen(prefix);
    if (strncmp(line, prefix, length)) return 0;
    const char *p = line + length;
    uint64_t n = 0;
    if (*p < '1' || *p > '9') return 0;
    do {
        unsigned digit = (unsigned)(*p++ - '0');
        if (n > (UINT64_MAX - digit) / 10) return 0;
        n = n * 10 + digit;
    } while (*p >= '0' && *p <= '9');
    if (strcmp(p, "\n")) return 0;
    *run = n;
    return 1;
}

static int scan_log(FILE *file, const KingProbeResult *result, ProbeLog *log) {
    char line[1024];
    int stage = -1, terminal = 0, timestamp = 0, numbered = 0;
    uint64_t run = 0;
    int status;
    memset(log, 0, sizeof *log);
    errno = 0;
    while ((status = read_line(file, line, sizeof line)) > 0) {
        if (stage < 0) {
            if (!strcmp(line, "\n")) continue;
            if (!strcmp(line, "King Execution Probe — Stage A (pre-call)\n")) stage = 0;
            else if (!strcmp(line, "King Execution Probe — Stage B (post-call)\n")) stage = 1;
            else goto invalid;
            terminal = timestamp = numbered = 0;
            run = 0;
            continue;
        }
        if (!strncmp(line, "King Execution Probe", 20)) goto invalid;
        if (!strncmp(line, "Run number:", 11)) {
            if (numbered || !parse_run(line, "Run number: ", &run)) goto invalid;
            numbered = 1;
        }
        if (!strncmp(line, "Timestamp: ", 11)) {
            char expected[64];
            snprintf(expected, sizeof expected, "Timestamp: %.32s\n", result->timestamp);
            timestamp = !strcmp(line, expected);
        }
        if ((!stage && !strncmp(line, "PROBE STARTED — ABOUT TO CALL FUNCTION AT ",
                                strlen("PROBE STARTED — ABOUT TO CALL FUNCTION AT "))) ||
            (stage && (!strcmp(line, "Overall result: PASS\n") ||
                       !strcmp(line, "Overall result: FAIL\n")))) terminal = 1;
        if (numbered && !strncmp(line, "End of Stage ", 13)) {
            uint64_t end_run = 0;
            if (!terminal || !parse_run(line, stage ? "End of Stage B run: " :
                                       "End of Stage A run: ", &end_run) || end_run != run) goto invalid;
            if (!stage) {
                if (run <= log->maximum) goto invalid;
                log->maximum = run;
                if (run == result->run_number) {
                    if (!timestamp || log->found_a) goto invalid;
                    log->found_a = 1;
                }
            } else {
                if (run > log->maximum) goto invalid;
                if (run == result->run_number) {
                    if (!timestamp || !log->found_a || log->found_b) goto invalid;
                    log->found_b = 1;
                }
            }
            stage = -1;
        } else if (!numbered && terminal && !strcmp(line, "\n")) {
            if (log->maximum) goto invalid;
            stage = -1;
        }
    }
    if (status < 0) return 0;
    if (stage >= 0) goto invalid;
    return 1;
invalid:
    errno = EINVAL;
    return 0;
}

static int lock_log(FILE *file, short type) {
    struct flock lock;
    memset(&lock, 0, sizeof lock);
    lock.l_type = type;
    lock.l_whence = SEEK_SET;
    return fcntl(fileno(file), F_SETLK, &lock) == 0;
}

int dm_king_probe_validate_stage_a(const KingProbeResult *result, const char *path) {
    if (!result || !path || !path[0] || !result->run_number || !result->stage_a_persisted) {
        errno = EINVAL;
        return 0;
    }
    FILE *file = fopen(path, "r");
    if (!file) {
        if (!errno) errno = EIO;
        return 0;
    }
    ProbeLog log;
    int valid = lock_log(file, F_RDLCK) && scan_log(file, result, &log);
    int error = valid ? 0 : (errno ? errno : EIO);
    if (valid && (!log.found_a || log.found_b)) error = EINVAL;
    errno = 0;
    if (fclose(file) && !error) error = errno ? errno : EIO;
    if (error) errno = error;
    return !error;
}

int dm_king_probe_write_report(KingProbeResult *result, const char *path, int stage) {
    if (!result || !path || !path[0] || (stage != 0 && stage != 1)) {
        errno = EINVAL;
        return 0;
    }

    if ((stage == 0 && (result->run_number || result->stage_a_persisted)) ||
        (stage == 1 && (!result->run_number || !result->stage_a_persisted))) {
        errno = EINVAL;
        return 0;
    }
    errno = 0;
    FILE *f = fopen(path, "a+");
    if (!f) {
        if (!errno) errno = EIO;
        return 0;
    }

    ProbeLog log;
    int scanned = lock_log(f, F_WRLCK) && fseek(f, 0, SEEK_SET) == 0 && scan_log(f, result, &log);
    int scan_error = scanned ? 0 : (errno ? errno : EIO);
    if (scanned && stage == 0 && log.maximum == UINT64_MAX) scan_error = EOVERFLOW;
    if (scanned && stage == 1 && (!log.found_a || log.found_b)) scan_error = EINVAL;
    if (!scan_error && fseek(f, 0, SEEK_END) != 0) scan_error = errno ? errno : EIO;
    if (scan_error) {
        fclose(f);
        errno = scan_error;
        return 0;
    }
    if (stage == 0) result->run_number = log.maximum + 1;
    errno = 0;
    int written;
    // Stage A: pre-call diagnostic record
    if (stage == 0) {
        written = fprintf(f,
            "King Execution Probe — Stage A (pre-call)\n"
            "==============================================\n"
            "Run number: %llu\n"
            "Timestamp: %.32s\n"
            "Diagnostic opt-in: %s\n"
            "App version: %.63s, build: %.63s\n"
            "Device model: %.127s\n"
            "iOS version: %.127s\n"
            "Game ID: %.16s\n"
            "Manifest build ID: %.32s\n"
            "Device architecture: %.31s\n"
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
            "End of Stage A run: %llu\n"
            "\n",
            (unsigned long long)result->run_number, result->timestamp,
            result->diagnostic_enabled
                ? "enabled (DM_KING_PROBE=1 or Documents/king-probe.enable)" : "disabled",
            result->app_version, result->app_build, result->device_model, result->os_version,
            result->module_name[0] ? result->module_name : "unknown",
            result->expected_build_id, result->architecture,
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
            (unsigned long long)KING_PROBE_FUNCTION_OFFSET,
            (unsigned long long)result->run_number);
    }
    // Stage B: post-call diagnostic record
    else {
        written = fprintf(f,
            "King Execution Probe — Stage B (post-call)\n"
            "==============================================\n"
            "Run number: %llu\n"
            "Timestamp: %.32s\n"
            "Function return value: %u\n"
            "Expected return value: %u\n"
            "Guest function executed: %s\n"
            "Overall result: %s\n"
            "End of Stage B run: %llu\n"
            "\n",
            (unsigned long long)result->run_number, result->timestamp, result->function_return_value, result->expected_return_value,
            result->check_function_executed ? "YES" : "NO",
            result->overall ? "PASS" : "FAIL",
            (unsigned long long)result->run_number);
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
    if (stage == 0) result->stage_a_persisted = 1;
    return 1;
}

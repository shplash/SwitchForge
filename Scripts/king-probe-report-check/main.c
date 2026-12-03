#define _POSIX_C_SOURCE 200809L

#include "KingProbeReport.h"

#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

enum { OPEN, WRITE, STREAM, FLUSH, SYNC, CLOSE, IO_COUNT };
static unsigned faults;
static int fault_errno[IO_COUNT];
static char events[32];
static size_t event_count;
static int opened_fd = -1;
static int wrapped;
static unsigned cases;
static KingProbeResult result;
static KingProbeResult fresh_result;
static unsigned refresh_calls;
static unsigned guest_calls;

void dm_king_probe_precall(int diagnostic_mode, KingProbeResult *probe) {
    if (diagnostic_mode != 1) abort();
    ++refresh_calls;
    *probe = fresh_result;
}

void dm_king_probe_call_checked(KingProbeResult *probe) {
    if (wrapped && strcmp(events, "OWEFSC")) abort();
    ++guest_calls;
    probe->check_function_executed = 1;
    probe->function_return_value = 1;
}

static void require(int condition, const char *message) {
    if (!condition) {
        fprintf(stderr, "FAIL: %s (case %u, events %s)\n", message, cases, events);
        exit(1);
    }
}

static void event(int operation) {
    require(event_count + 1 < sizeof events, "event capacity");
    events[event_count++] = "OWEFSC"[operation];
    events[event_count] = 0;
}

static int failed(int operation) {
    if (!(faults & (1u << operation))) return 0;
    errno = fault_errno[operation];
    return 1;
}

FILE *probe_test_fopen(const char *path, const char *mode) {
    event(OPEN);
    if (failed(OPEN)) return NULL;
    FILE *file = fopen(path, mode);
    if (file) opened_fd = fileno(file);
    return file;
}

int probe_test_fprintf(FILE *file, const char *format, ...) {
    event(WRITE);
    if (faults & (1u << WRITE)) {
        require(fwrite("partial record\n", 1, 15, file) == 15, "partial write fixture");
        failed(WRITE);
        return -1;
    }
    va_list args;
    va_start(args, format);
    int written = vfprintf(file, format, args);
    va_end(args);
    return written;
}

int probe_test_ferror(FILE *file) {
    event(STREAM);
    if (failed(STREAM)) return 1;
    return ferror(file);
}

int probe_test_fflush(FILE *file) {
    event(FLUSH);
    int status = fflush(file);
    return failed(FLUSH) ? EOF : status;
}

int probe_test_fsync(int fd) {
    event(SYNC);
    if (failed(SYNC)) return -1;
    return fsync(fd);
}

int probe_test_fclose(FILE *file) {
    event(CLOSE);
    int status = fclose(file);
    return failed(CLOSE) ? EOF : status;
}

static void reset(unsigned mask) {
    faults = mask;
    event_count = 0;
    events[0] = 0;
    opened_fd = -1;
    fault_errno[OPEN] = EACCES;
    fault_errno[WRITE] = ENOSPC;
    fault_errno[STREAM] = EIO;
    fault_errno[FLUSH] = EDQUOT;
    fault_errno[SYNC] = EBADF;
    fault_errno[CLOSE] = EINTR;
}

static void check_io(const char *expected) {
    if (!wrapped) return;
    require(strcmp(events, expected) == 0, "I/O checks and cleanup order");
    if (opened_fd >= 0) {
        errno = 0;
        require(fcntl(opened_fd, F_GETFD) == -1 && errno == EBADF, "report descriptor closed");
    }
}

static void seed(const char *path) {
    FILE *file = fopen(path, "w");
    require(file != NULL, "seed open");
    require(fputs("previous run\n", file) >= 0, "seed write");
    require(fclose(file) == 0, "seed close");
}

static char *read_report(const char *path) {
    FILE *file = fopen(path, "rb");
    require(file != NULL, "read open");
    char *text = malloc(16384);
    require(text != NULL, "read allocation");
    size_t length = fread(text, 1, 16383, file);
    text[length] = 0;
    require(!ferror(file) && feof(file) && length < 16383, "read complete report");
    require(fclose(file) == 0, "read close");
    return text;
}

static void check_healthy(const char *path) {
    ++cases;
    seed(path);
    reset(0);
    errno = EBUSY;
    require(dm_king_probe_write_report(&result, path, 0) == 1, "Stage A success");
    check_io("OWEFSC");
    char *before = read_report(path);
    require(strstr(before, "previous run") != NULL, "Stage A preserves previous run");
    require(strstr(before, "Stage A (pre-call)") != NULL, "Stage A title");
    require(strstr(before, "PROBE STARTED") != NULL, "Stage A pre-call marker");
    require(strstr(before, "Stage B") == NULL, "Stage A excludes post-call status");
    require(strstr(before, "Diagnostic opt-in: enabled (DM_KING_PROBE=1 or Documents/king-probe.enable)") != NULL,
            "opt-in label does not invent activation source");
    require(strstr(before, "Diagnostic opt-in source:") == NULL, "no false environment source");
    require(strstr(before, "Timestamp: 2000-01-02T03:04:05Z") != NULL, "timestamp rendered");
    require(strstr(before, "Module name: subsdk1") != NULL, "module rendered");
    require(strstr(before, "Actual instruction 0: 0x52800020") != NULL, "instruction rendered");
    reset(0);
    require(dm_king_probe_write_report(&result, path, 1) == 1, "Stage B success");
    check_io("OWEFSC");
    char *after = read_report(path);
    require(strncmp(after, before, strlen(before)) == 0, "Stage B preserves Stage A bytes");
    const char *post = strstr(after, "Stage B (post-call)");
    require(post != NULL, "Stage B title");
    require(strstr(post, "Timestamp: 2000-01-02T03:04:05Z") != NULL, "Stage B timestamp matches Stage A");
    require(strstr(after, "Function return value: 1\n") != NULL, "return value rendered");
    require(strstr(after, "Guest function executed: YES\nOverall result: PASS\n") != NULL,
            "post-call result rendered");
    ++cases;
    snprintf(result.timestamp, sizeof result.timestamp, "%s", "2000-01-02T03:05:06Z");
    reset(0);
    require(dm_king_probe_write_report(&result, path, 0) == 1, "second run Stage A");
    require(dm_king_probe_write_report(&result, path, 1) == 1, "second run Stage B");
    char *both = read_report(path);
    require(strncmp(both, after, strlen(after)) == 0, "second run preserves complete first run");
    const char *second = both + strlen(after);
    require(strstr(second, "Stage A (pre-call)") != NULL, "second run Stage A retained");
    require(strstr(second, "Stage B (post-call)") != NULL, "second run Stage B retained");
    require(strstr(second, "Timestamp: 2000-01-02T03:05:06Z") != NULL, "second run timestamp retained");
    snprintf(result.timestamp, sizeof result.timestamp, "%s", "2000-01-02T03:04:05Z");
    free(before);
    free(after);
    free(both);
}

static void check_invalid(const char *path) {
    const int stages[] = {INT_MIN, -1, 2, INT_MAX};
    for (size_t i = 0; i < sizeof stages / sizeof stages[0] + 3; ++i) {
        ++cases;
        seed(path);
        reset(0);
        const KingProbeResult *probe = i == 0 ? NULL : &result;
        const char *output = i == 1 ? NULL : (i == 2 ? "" : path);
        int stage = i < 3 ? 0 : stages[i - 3];
        errno = 0;
        require(dm_king_probe_write_report(probe, output, stage) == 0, "invalid input rejected");
        require(errno == EINVAL, "invalid input errno");
        check_io("");
        char *text = read_report(path);
        require(strcmp(text, "previous run\n") == 0, "invalid input leaves file untouched");
        free(text);
    }
}

static void check_fault(const char *path, int stage, unsigned mask, int expected_errno, int clear_errno) {
    ++cases;
    seed(path);
    reset(0);
    require(dm_king_probe_write_report(&result, path, 0) == 1, "fault fixture Stage A");
    char *before = read_report(path);
    reset(mask);
    if (clear_errno) {
        for (int i = 0; i < IO_COUNT; ++i) fault_errno[i] = 0;
    }
    errno = EBUSY;
    require(dm_king_probe_write_report(&result, path, stage) == 0, "I/O failure observable");
    require(errno == expected_errno, "first failure errno preserved");
    check_io((mask & (1u << OPEN)) ? "O" : "OWEFSC");
    char *after = read_report(path);
    if (stage == 1 || (mask & (1u << OPEN))) {
        require(strncmp(after, before, strlen(before)) == 0, "failure preserves existing Stage A");
    }
    free(before);
    free(after);
}

static void check_real_open_failure(const char *path) {
    ++cases;
    char missing[4096];
    require(snprintf(missing, sizeof missing, "%s/missing/report.txt", path) < (int)sizeof missing,
            "missing path capacity");
    reset(0);
    errno = 0;
    require(dm_king_probe_write_report(&result, missing, 0) == 0, "real fopen failure observable");
    require(errno == ENOTDIR, "real fopen failure errno");
    check_io("O");
}

static void check_disabled(const char *path) {
    ++cases;
    seed(path);
    result.diagnostic_enabled = 0;
    result.check_function_executed = 0;
    result.overall = 0;
    reset(0);
    require(dm_king_probe_write_report(&result, path, 0) == 1, "disabled diagnostic report persists");
    require(dm_king_probe_write_report(&result, path, 1) == 1, "failed probe report persists");
    char *text = read_report(path);
    require(strstr(text, "Diagnostic opt-in: disabled\n") != NULL, "disabled opt-in label");
    require(strstr(text, "Guest function executed: NO\nOverall result: FAIL\n") != NULL,
            "probe failure distinct from writer failure");
    free(text);
}

static void check_execution_boundary(const char *path) {
    KingProbeResult initial = result;
    fresh_result = initial;
    fresh_result.check_function_executed = 0;
    fresh_result.function_return_value = 0;
    fresh_result.overall = 0;
    snprintf(fresh_result.timestamp, sizeof fresh_result.timestamp, "%s", "2000-01-02T04:05:06Z");
    ++cases;
    seed(path);
    reset(0);
    refresh_calls = guest_calls = 0;
    require(dm_king_probe_execute(&result, path) == 1, "refreshed execution succeeds");
    require(refresh_calls == 1 && guest_calls == 1, "refresh precedes one guest call");
    check_io("OWEFSC");
    char *text = read_report(path);
    require(strstr(text, "Timestamp: 2000-01-02T03:04:05Z") != NULL,
            "execution Stage A retains session correlation");
    require(strstr(text, "Stage A (pre-call)") != NULL && strstr(text, "Stage B") == NULL,
            "execution persists only Stage A before calling");
    free(text);
    for (unsigned changed = 0; changed < 3; ++changed) {
        ++cases;
        result = initial;
        fresh_result.check_not_traced = changed != 0;
        fresh_result.check_memory_protections = changed != 1;
        fresh_result.check_instruction_bytes = changed != 2;
        reset(0);
        guest_calls = 0;
        require(dm_king_probe_execute(&result, path) == 1, "changed checks still persist report");
        require(guest_calls == 0 && !result.check_function_executed,
                "changed safety check refuses guest despite stale passing snapshot");
        check_io("OWEFSC");
    }
    fresh_result.check_not_traced = fresh_result.check_memory_protections = 1;
    fresh_result.check_instruction_bytes = 1;
    if (wrapped) {
        for (unsigned operation = 0; operation < IO_COUNT; ++operation) {
            ++cases;
            result = initial;
            reset(1u << operation);
            guest_calls = 0;
            require(dm_king_probe_execute(&result, path) == 0, "execution persistence failure returned");
            require(!guest_calls && !result.check_function_executed, "persistence failure prevents guest");
            check_io(operation == OPEN ? "O" : "OWEFSC");
        }
    }
    ++cases;
    result = initial;
    reset(0);
    refresh_calls = guest_calls = 0;
    require(dm_king_probe_execute(&result, NULL) == 0 && errno == EINVAL,
            "invalid execution report path rejected");
    require(!refresh_calls && !guest_calls, "invalid path never refreshes or calls");
    check_io("");
    result = initial;
}

int main(int argc, char **argv) {
    require(argc == 2 || argc == 3, "usage: check report-path [native]");
    wrapped = argc == 2;
    snprintf(result.timestamp, sizeof result.timestamp, "%s", "2000-01-02T03:04:05Z");
    snprintf(result.module_name, sizeof result.module_name, "%s", "subsdk1");
    snprintf(result.module_build_id, sizeof result.module_build_id, "%s", "0123456789abcdef0123456789abcdef");
    memcpy(result.expected_build_id, result.module_build_id, sizeof result.expected_build_id);
    result.diagnostic_enabled = result.preload_completed = result.index_active = 1;
    result.expected_section_size = result.actual_section_size = 0x8000;
    result.expected_insn0 = result.actual_insn0 = 0x52800020;
    result.expected_insn1 = result.actual_insn1 = 0xd65f03c0;
    result.text_prot_current = result.text_prot_maximum = 5;
    result.data_prot_current = result.data_prot_maximum = 3;
    result.key_prot_current = result.key_prot_maximum = 1;
    result.check_index_active = result.check_module_loaded = result.check_build_id = 1;
    result.check_section_size = result.check_memory_protections = result.check_instruction_bytes = 1;
    result.check_not_traced = result.check_function_executed = result.overall = 1;
    result.function_return_value = result.expected_return_value = 1;
    check_healthy(argv[1]);
    check_invalid(argv[1]);
    check_real_open_failure(argv[1]);
    if (wrapped) {
        const int errors[] = {EACCES, ENOSPC, EIO, EDQUOT, EBADF, EINTR};
        for (int stage = 0; stage <= 1; ++stage) {
            for (int operation = 0; operation < IO_COUNT; ++operation) {
                check_fault(argv[1], stage, 1u << operation, errors[operation], 0);
                check_fault(argv[1], stage, 1u << operation, EIO, 1);
            }
            check_fault(argv[1], stage, (1u << IO_COUNT) - 2, ENOSPC, 0);
        }
    }
    check_execution_boundary(argv[1]);
    check_disabled(argv[1]);
    printf("PASS: King report %s writer (%u cases)\n", wrapped ? "fault-wrapped production" : "native production", cases);
    return 0;
}

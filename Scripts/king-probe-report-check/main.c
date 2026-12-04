#define _POSIX_C_SOURCE 200809L

#include "KingProbeReport.h"

#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <pthread.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/wait.h>
#include <unistd.h>

enum { OPEN, READ, WRITE, STREAM, FLUSH, SYNC, CLOSE, SEEK, LOCK, IO_COUNT };
static unsigned faults;
static int fault_errno[IO_COUNT];
static unsigned calls[IO_COUNT];
static int opened_fd = -1;
static int read_error;
static int wrapped;
static unsigned cases;
static unsigned refresh_calls;
static unsigned guest_calls;
static unsigned refreshed_rung;
static KingProbeResult initial;
static KingProbeResult fresh_result;
pthread_key_t g_keygate;
const uint8_t dm_gate_stubs[16 * 1024] = {0};
uint64_t dm_gate_top[1024];
static unsigned gate_initializations;
static void require(int condition, const char *message);
void guest_gate_stack(int own_stack) {
    require(own_stack == 0, "worker gate uses separate stack");
    ++gate_initializations;
    dm_gate_top[0] = 0x10000;
    require(!pthread_setspecific(g_keygate, dm_gate_stubs), "install worker gate fixture");
}


static void require(int condition, const char *message) {
    if (!condition) {
        fprintf(stderr, "FAIL: %s (case %u, errno %d)\n", message, cases, errno);
        exit(1);
    }
}

void dm_king_probe_precall(int diagnostic_mode, KingProbeResult *probe) {
    require(diagnostic_mode == 1, "refresh diagnostic mode");
    ++refresh_calls;
    *probe = fresh_result;
}

void dm_king_probe_precall_rung(int diagnostic_mode, int rung, KingProbeResult *probe) {
    refreshed_rung = (unsigned)rung;
    dm_king_probe_precall(diagnostic_mode, probe);
    probe->rung = (uint32_t)rung;
}

void dm_king_probe_call_checked(KingProbeResult *probe) {
    require(probe->stage_a_persisted && probe->run_number, "guest requires durable run");
    require(!wrapped || (!calls[WRITE] && !calls[FLUSH] && !calls[SYNC]),
            "Continue performs no report append");
    ++guest_calls;
    probe->check_function_executed = 1;
    probe->function_return_value = dm_king_probe_rung(probe) == 2 ? 64 : 1;
    if (dm_king_probe_rung(probe) == 2) {
        probe->ctr_gate_hits_before = 4;
        probe->ctr_gate_hits_after = 5;
        probe->ctr_gate_delta = 1;
        probe->check_ctr_gate = 1;
        for (unsigned i = 0; i < KING_PROBE_CANARY_COUNT; ++i)
            probe->canaries.before[i] = probe->canaries.after[i] = (uint64_t)(i + 1) << 4;
        probe->check_abi_preserved = dm_king_probe_canaries_preserved(&probe->canaries);
    }
}

static int failed(int operation) {
    ++calls[operation];
    if (!(faults & (1u << operation))) return 0;
    errno = fault_errno[operation];
    return 1;
}

FILE *probe_test_fopen(const char *path, const char *mode) {
    if (failed(OPEN)) return NULL;
    FILE *file = fopen(path, mode);
    if (file) opened_fd = fileno(file);
    return file;
}

int probe_test_fgetc(FILE *file) {
    if (failed(READ)) {
        read_error = 1;
        return EOF;
    }
    return fgetc(file);
}

int probe_test_fprintf(FILE *file, const char *format, ...) {
    if (failed(WRITE)) {
        require(fwrite("partial record\n", 1, 15, file) == 15, "partial write fixture");
        errno = fault_errno[WRITE];
        return -1;
    }
    va_list args;
    va_start(args, format);
    int written = vfprintf(file, format, args);
    va_end(args);
    return written;
}

int probe_test_ferror(FILE *file) {
    if (read_error) return 1;
    if (calls[WRITE] && failed(STREAM)) return 1;
    return ferror(file);
}

int probe_test_fflush(FILE *file) {
    int status = fflush(file);
    return failed(FLUSH) ? EOF : status;
}

int probe_test_fsync(int fd) {
    if (failed(SYNC)) return -1;
    return fsync(fd);
}

int probe_test_fclose(FILE *file) {
    int status = fclose(file);
    return failed(CLOSE) ? EOF : status;
}

int probe_test_fseek(FILE *file, long offset, int whence) {
    if (failed(SEEK)) return -1;
    return fseek(file, offset, whence);
}

int probe_test_fcntl(int fd, int command, ...) {
    va_list args;
    va_start(args, command);
    struct flock *lock = va_arg(args, struct flock *);
    va_end(args);
    if (failed(LOCK)) return -1;
    return fcntl(fd, command, lock);
}

static void reset(unsigned mask) {
    faults = mask;
    memset(calls, 0, sizeof calls);
    opened_fd = -1;
    read_error = 0;
    const int errors[] = {EACCES, EIO, ENOSPC, EIO, EDQUOT, EBADF, EINTR, ESPIPE, EAGAIN};
    memcpy(fault_errno, errors, sizeof errors);
    refresh_calls = guest_calls = 0;
}

static void closed(void) {
    if (wrapped && opened_fd >= 0) {
        errno = 0;
        require(fcntl(opened_fd, F_GETFD) == -1 && errno == EBADF, "descriptor closed");
    }
}

static void seed(const char *path, const char *text) {
    FILE *file = fopen(path, "w");
    require(file != NULL, "seed open");
    require(fputs(text, file) >= 0, "seed write");
    require(fclose(file) == 0, "seed close");
}

static char *read_report(const char *path) {
    FILE *file = fopen(path, "rb");
    require(file != NULL, "read open");
    char *text = malloc(65536);
    require(text != NULL, "read allocation");
    size_t length = fread(text, 1, 65535, file);
    text[length] = 0;
    require(!ferror(file) && feof(file) && length < 65535, "read complete report");
    require(fclose(file) == 0, "read close");
    return text;
}

static size_t occurrences(const char *text, const char *needle) {
    size_t count = 0;
    while ((text = strstr(text, needle))) {
        ++count;
        text += strlen(needle);
    }
    return count;
}

static KingProbeResult stage_a(const char *path) {
    KingProbeResult result = initial;
    reset(0);
    require(dm_king_probe_write_report(&result, path, 0) == 1, "Stage A persisted");
    require(result.stage_a_persisted && result.run_number, "Stage A identity committed");
    closed();
    return result;
}

static void check_pairing(const char *path) {
    ++cases;
    seed(path, "");
    KingProbeResult first = stage_a(path);
    require(first.run_number == 1, "first durable run is one");
    char *before = read_report(path);
    require(strstr(before, "App version: 1.2.3, build: 456\n") != NULL, "app metadata");
    require(strstr(before, "Device model: iPhone16,1\niOS version: iOS 26.2\n") != NULL,
            "device and iOS metadata");
    require(strstr(before, "Device architecture: arm64\n") != NULL, "architecture metadata");
    require(strstr(before, "unknown") == NULL, "metadata populated");
    reset(0);
    require(!dm_king_probe_write_report(&first, path, 0), "duplicate Stage A rejected");
    require(!calls[WRITE], "duplicate Stage A never writes");
    KingProbeResult second = stage_a(path);
    require(second.run_number == 2, "fresh result reads durable counter");
    reset(0);
    require(dm_king_probe_write_report(&first, path, 1), "Stage B pairs with earlier Stage A");
    require(!dm_king_probe_write_report(&first, path, 1), "duplicate Stage B rejected");
    reset(0);
    require(dm_king_probe_write_report(&second, path, 1), "second Stage B pairs");
    char *after = read_report(path);
    require(!strncmp(after, before, strlen(before)), "appends preserve prior bytes");
    require(occurrences(after, "Stage A (pre-call)") == 2, "one Stage A per run");
    require(occurrences(after, "Stage B (post-call)") == 2, "one Stage B per run");
    require(occurrences(after, "Run number: 1\n") == 2 &&
            occurrences(after, "Run number: 2\n") == 2, "matching stage run identities");
    free(before);
    free(after);
    ++cases;
    pid_t child = fork();
    require(child >= 0, "cold process fork");
    if (!child) {
        KingProbeResult third = stage_a(path);
        require(third.run_number == 3, "cold process restores next run");
        reset(0);
        require(dm_king_probe_write_report(&third, path, 1), "cold process Stage B");
        _exit(0);
    }
    int status;
    require(waitpid(child, &status, 0) == child && WIFEXITED(status) && !WEXITSTATUS(status),
            "cold process pairing succeeds");
    KingProbeResult fourth = stage_a(path);
    require(fourth.run_number == 4, "parent reload sees cold-process run");
}

static void check_execution(const char *path) {
    for (unsigned changed = 0; changed < 10; ++changed) {
        ++cases;
        seed(path, "");
        KingProbeResult result = stage_a(path);
        fresh_result = initial;
        memset(fresh_result.timestamp, 'x', sizeof fresh_result.timestamp);
        memset(fresh_result.app_version, 'x', sizeof fresh_result.app_version);
        fresh_result.run_number = 999;
        fresh_result.stage_a_persisted = 0;
        int *checks[] = {&fresh_result.diagnostic_enabled, &fresh_result.preload_completed,
            &fresh_result.check_index_active, &fresh_result.check_module_loaded,
            &fresh_result.check_build_id, &fresh_result.check_section_size,
            &fresh_result.check_memory_protections, &fresh_result.check_instruction_bytes,
            &fresh_result.check_not_traced};
        if (changed) *checks[changed - 1] = 0;
        char *before = read_report(path);
        reset(0);
        require(dm_king_probe_execute(&result, path), "Continue revalidation completes");
        require(refresh_calls == 1 && guest_calls == (changed == 0), "changed checks prevent guest");
        require(result.check_function_executed == (changed == 0), "stale execution state cleared");
        require(result.run_number == 1 && result.stage_a_persisted, "refresh preserves durable identity");
        require(!strcmp(result.timestamp, initial.timestamp) &&
                !strcmp(result.app_version, initial.app_version) &&
                !strcmp(result.app_build, initial.app_build) &&
                !strcmp(result.device_model, initial.device_model) &&
                !strcmp(result.os_version, initial.os_version) &&
                !strcmp(result.architecture, initial.architecture), "refresh preserves all metadata");
        require(!calls[WRITE] && !calls[FLUSH] && !calls[SYNC], "Continue never appends Stage A");
        char *after = read_report(path);
        require(!strcmp(before, after), "Continue leaves report byte identical");
        free(before);
        free(after);
        reset(0);
        require(dm_king_probe_write_report(&result, path, 1), "refreshed result pairs Stage B");
        reset(0);
        require(!dm_king_probe_execute(&result, path) && !guest_calls, "completed run cannot execute again");
    }
    ++cases;
    seed(path, "");
    KingProbeResult result = initial;
    reset(0);
    require(!dm_king_probe_execute(&result, path) && !refresh_calls && !guest_calls,
            "unpersisted Stage A cannot execute");
    result = stage_a(path);
    ++result.run_number;
    reset(0);
    require(!dm_king_probe_execute(&result, path) && !guest_calls, "foreign run cannot execute");
    --result.run_number;
    result.timestamp[0] = '9';
    reset(0);
    require(!dm_king_probe_execute(&result, path) && !guest_calls, "foreign timestamp cannot execute");
    result = initial;
    const int invalid[] = {INT_MIN, -1, 2, INT_MAX};
    for (size_t i = 0; i < sizeof invalid / sizeof invalid[0]; ++i) {
        ++cases;
        require(!dm_king_probe_write_report(&result, path, invalid[i]) && errno == EINVAL,
                "invalid stage rejected");
    }
    require(!dm_king_probe_write_report(NULL, path, 0) && errno == EINVAL, "null result rejected");
    require(!dm_king_probe_write_report(&result, NULL, 0) && errno == EINVAL, "null path rejected");
    require(!dm_king_probe_write_report(&result, "", 0) && errno == EINVAL, "empty path rejected");
}

static void check_faults(const char *path) {
    if (!wrapped) return;
    for (int stage = 0; stage <= 1; ++stage) {
        for (int operation = 0; operation < IO_COUNT; ++operation) {
            for (int clear = 0; clear <= 1; ++clear) {
                ++cases;
                seed(path, "");
                KingProbeResult result = stage ? stage_a(path) : initial;
                char *before = read_report(path);
                reset(1u << operation);
                int error = clear ? EIO : fault_errno[operation];
                if (clear) fault_errno[operation] = 0;
                require(!dm_king_probe_write_report(&result, path, stage), "injected I/O failure returned");
                require(errno == error, "first error or EIO fallback retained");
                if (!stage) require(!result.stage_a_persisted, "failed Stage A is never durable");
                if (calls[WRITE]) {
                    require(calls[STREAM] && calls[FLUSH] && calls[SYNC] && calls[CLOSE],
                            "write failure still checks flush sync close");
                }
                closed();
                char *after = read_report(path);
                require(!strncmp(after, before, strlen(before)), "failure preserves existing log prefix");
                if (!stage) {
                    reset(0);
                    require(!dm_king_probe_execute(&result, path) && !guest_calls,
                            "failed Stage A forbids guest");
                }
                free(before);
                free(after);
            }
        }
    }
    const int validation_faults[] = {OPEN, READ, CLOSE, LOCK};
    for (size_t i = 0; i < sizeof validation_faults / sizeof validation_faults[0]; ++i) {
        ++cases;
        seed(path, "");
        KingProbeResult result = stage_a(path);
        reset(1u << validation_faults[i]);
        require(!dm_king_probe_execute(&result, path) && !guest_calls && !refresh_calls,
                "execution-time log failure forbids guest");
        require(!calls[WRITE], "execution log failure never appends");
    }
    ++cases;
    seed(path, "");
    KingProbeResult result = initial;
    reset((1u << WRITE) | (1u << STREAM) | (1u << FLUSH) | (1u << SYNC) | (1u << CLOSE));
    require(!dm_king_probe_write_report(&result, path, 0) && errno == ENOSPC,
            "first failure survives multiple cleanup faults");
    reset(0);
    result = initial;
    require(!dm_king_probe_write_report(&result, path, 0), "partial record blocks run reuse");
}

static void check_scan(const char *path) {
    const char *bad[] = {
        "partial record\n", "King Execution Probe — Stage A (pre-call)\n",
        "King Execution Probe — Stage A (pre-call)\nRun number: 1\nPROBE STARTED — ABOUT TO CALL FUNCTION AT x\n",
        "King Execution Probe — Stage A (pre-call)\nRun number: 0\n",
        "King Execution Probe — Stage A (pre-call)\nRun number: 18446744073709551616\n",
        "King Execution Probe — Stage A (pre-call)\nRun number: 1\nPROBE STARTED — ABOUT TO CALL FUNCTION AT x\nEnd of Stage A run: 2\n",
        "King Execution Probe — Stage B (post-call)\nRun number: 1\nOverall result: PASS\nEnd of Stage B run: 1\n"
    };
    for (size_t i = 0; i < sizeof bad / sizeof bad[0]; ++i) {
        ++cases;
        seed(path, bad[i]);
        KingProbeResult result = initial;
        reset(0);
        require(!dm_king_probe_write_report(&result, path, 0) && errno == EINVAL,
                "malformed or truncated log rejected");
        require(!result.run_number && !result.stage_a_persisted && !calls[WRITE],
                "rejected history never assigns or writes a run");
    }
    ++cases;
    seed(path, "King Execution Probe — Stage A (pre-call)\nRun number: 18446744073709551615\nPROBE STARTED — ABOUT TO CALL FUNCTION AT x\nEnd of Stage A run: 18446744073709551615\n");
    KingProbeResult result = initial;
    reset(0);
    require(!dm_king_probe_write_report(&result, path, 0) && errno == EOVERFLOW,
            "run number overflow fails closed");
    ++cases;
    seed(path, "King Execution Probe — Stage A (pre-call)\nTimestamp: old\nPROBE STARTED — ABOUT TO CALL FUNCTION AT x\n\nKing Execution Probe — Stage B (post-call)\nOverall result: PASS\n\n");
    result = stage_a(path);
    require(result.run_number == 1, "complete legacy logs migrate without losing history");
    ++cases;
    char long_line[1100];
    memset(long_line, 'x', sizeof long_line);
    long_line[sizeof long_line - 2] = '\n';
    long_line[sizeof long_line - 1] = 0;
    seed(path, long_line);
    result = initial;
    reset(0);
    require(!dm_king_probe_write_report(&result, path, 0) && errno == EINVAL,
            "oversized log line rejected");
    ++cases;
    char missing[4096];
    require(snprintf(missing, sizeof missing, "%s/missing/report.txt", path) < (int)sizeof missing,
            "missing path capacity");
    require(!dm_king_probe_write_report(&result, missing, 0) && errno == ENOTDIR,
            "real open failure returned");
}

int main(int argc, char **argv) {
    require(argc == 2 || argc == 3, "usage: check report-path [native]");
    wrapped = argc == 2;
    snprintf(initial.timestamp, sizeof initial.timestamp, "%s", "2000-01-02T03:04:05Z");
    snprintf(initial.module_name, sizeof initial.module_name, "%s", "subsdk1");
    snprintf(initial.module_build_id, sizeof initial.module_build_id, "%s", "0123456789abcdef0123456789abcdef");
    memcpy(initial.expected_build_id, initial.module_build_id, sizeof initial.expected_build_id);
    initial.diagnostic_enabled = initial.preload_completed = initial.index_active = 1;
    initial.expected_section_size = initial.actual_section_size = 0x8000;
    initial.expected_insn0 = initial.actual_insn0 = 0x52800020;
    initial.expected_insn1 = initial.actual_insn1 = 0xd65f03c0;
    initial.text_prot_current = initial.text_prot_maximum = 5;
    initial.data_prot_current = initial.data_prot_maximum = 3;
    initial.key_prot_current = initial.key_prot_maximum = 1;
    initial.check_index_active = initial.check_module_loaded = initial.check_build_id = 1;
    initial.check_section_size = initial.check_memory_protections = initial.check_instruction_bytes = 1;
    initial.check_not_traced = initial.check_function_executed = initial.overall = 1;
    initial.function_return_value = initial.expected_return_value = 1;
    dm_king_probe_set_metadata(&initial, "1.2.3", "456", "iPhone16,1", "iOS 26.2", "arm64");
    ++cases;
    KingProbeResult metadata = initial;
    char oversized[512];
    memset(oversized, 'v', sizeof oversized - 1);
    oversized[sizeof oversized - 1] = 0;
    dm_king_probe_set_metadata(&metadata, oversized, NULL, "phone\nmodel", "", "arm64");
    require(strlen(metadata.app_version) == sizeof metadata.app_version - 1, "metadata bounded and terminated");
    require(!strcmp(metadata.app_build, "unknown") && !strcmp(metadata.os_version, "unknown"),
            "missing metadata explicit");
    require(!strcmp(metadata.device_model, "phone model"), "metadata cannot inject log lines");
    dm_king_probe_set_metadata(NULL, NULL, NULL, NULL, NULL, NULL);
    ++cases;
    require(!pthread_key_create(&g_keygate, NULL), "worker gate fixture key");
    require(dm_king_probe_prepare_worker_gate() && gate_initializations == 1,
            "uninitialized Continue worker allocates gate once");
    require(dm_king_probe_prepare_worker_gate() && gate_initializations == 1,
            "initialized Continue worker reuses gate stack");
    require(!pthread_setspecific(g_keygate, dm_gate_stubs + 1), "invalid gate fixture");
    require(!dm_king_probe_prepare_worker_gate() && gate_initializations == 1,
            "invalid nonnull gate refused without reinitialization");
    require(!pthread_setspecific(g_keygate, dm_gate_stubs), "restore gate fixture");
    dm_gate_top[0] = 1;
    require(!dm_king_probe_prepare_worker_gate(), "misaligned worker gate stack refused");
    dm_gate_top[0] = 0x10000;
    check_pairing(argv[1]);
    require(gate_initializations == 1, "Stage A never initializes worker gate");
    ++cases;
    seed(argv[1], "");
    KingProbeResult ctr = initial;
    ctr.rung = 2;
    ctr.function_offset = 0xc60100;
    ctr.expected_return_value = 64;
    reset(0);
    require(dm_king_probe_write_report(&ctr, argv[1], 0), "CTR Stage A persists");
    KingProbeResult wrong_rung = ctr;
    wrong_rung.rung = 1;
    require(!dm_king_probe_validate_stage_a(&wrong_rung, argv[1]), "Stage A bound to rung");
    require(!dm_king_probe_write_report(&wrong_rung, argv[1], 1), "Stage B cannot switch rung");
    fresh_result = ctr;
    reset(0);
    require(dm_king_probe_execute(&ctr, argv[1]) && refreshed_rung == 2 && guest_calls == 1,
            "CTR Continue refreshes selected rung");
    require(ctr.function_return_value == 64 && ctr.check_ctr_gate && ctr.check_abi_preserved,
            "CTR result retains gate and ABI evidence");
    reset(0);
    require(dm_king_probe_write_report(&ctr, argv[1], 1), "CTR Stage B pairs");
    char *ctr_text = read_report(argv[1]);
    require(occurrences(ctr_text, "Rung: 2\n") == 2 &&
            occurrences(ctr_text, "Stage A (pre-call)") == 1 &&
            strstr(ctr_text, "ABI SP: before=") && strstr(ctr_text, "ABI LR: before=") &&
            strstr(ctr_text, "Exactly one CTR gate hit: PASS"), "CTR report records rung and canaries");
    free(ctr_text);
    for (unsigned i = 0; i < KING_PROBE_CANARY_COUNT; ++i) {
        ++cases;
        ctr.canaries.after[i] ^= 1;
        require(!dm_king_probe_canaries_preserved(&ctr.canaries), "every ABI canary corruption refused");
        ctr.canaries.after[i] ^= 1;
    }
    ++cases;
    ctr = initial;
    ctr.rung = 3;
    require(!dm_king_probe_ready(&ctr) && !dm_king_probe_write_report(&ctr, argv[1], 0),
            "unsupported rung fails closed");
    check_execution(argv[1]);
    check_faults(argv[1]);
    check_scan(argv[1]);
    printf("PASS: King report %s writer (%u cases)\n",
            wrapped ? "fault-wrapped production" : "native production", cases);
    return 0;
}

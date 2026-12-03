#import <UIKit/UIKit.h>
#import "DmIOS-Bridging-Header.h"

#include <stdint.h>

typedef struct {
    char name[16];
    char buildID[33];
} SFLoadedModuleSnapshot;

typedef struct {
    char timestamp[32];
    int diagnostic_enabled;
    int preload_completed;
    int index_active;
    char module_name[16];
    char module_build_id[33];
    char expected_build_id[33];
    uint64_t expected_section_size;
    uint64_t actual_section_size;
    uint32_t expected_insn0;
    uint32_t actual_insn0;
    uint32_t expected_insn1;
    uint32_t actual_insn1;
    uint32_t text_prot_current;
    uint32_t text_prot_maximum;
    uint32_t data_prot_current;
    uint32_t data_prot_maximum;
    uint32_t key_prot_current;
    uint32_t key_prot_maximum;
    uint32_t function_return_value;
    uint32_t expected_return_value;
    int check_index_active;
    int check_module_loaded;
    int check_build_id;
    int check_section_size;
    int check_memory_protections;
    int check_instruction_bytes;
    int check_not_traced;
    int check_function_executed;
    int overall;
} KingProbeResult;

int dm_ios_main(void);
int dm_host_preload_wait(void);
int dm_process_is_traced(void);
int dm_king_indexed_probe(void);
void dm_king_probe_precall(int diagnostic_mode, KingProbeResult *result);
void dm_king_probe_execute(KingProbeResult *result);
void dm_king_probe_finalize(KingProbeResult *result);
void dm_king_probe_write_report(const KingProbeResult *result, const char *path, int stage);
int king_diagnostic_should_block(void);
void king_diagnostic_set_block(int block);
void king_diagnostic_set_complete(int complete);
void dm_ios_launch_guest(void);
UIViewController *front_ios_root(void);
int front_ios_boot_ok(void);
const char *front_ios_boot_message(void);
const char *front_ios_device_check(void);
const char * _Nullable sf_loaded_module_index(uint32_t * _Nonnull count);
const char * _Nullable sf_loaded_module_index_summary(uint32_t * _Nonnull version,
                                                     uint32_t * _Nonnull modules,
                                                     uint32_t * _Nonnull gates);
const uint8_t * _Nullable sf_loaded_module_code_bytes(uint64_t * _Nonnull length);
const uint8_t * _Nullable sf_loaded_module_gate_bytes(uint64_t * _Nonnull length);
const char * _Nullable sf_loaded_module_snapshot(SFLoadedModuleSnapshot * _Nonnull rows,
                                                 uint32_t capacity,
                                                 uint32_t * _Nonnull count,
                                                 uint32_t * _Nonnull gates);
#import "ModuleIndexV3.h"
const char * _Nullable sf_module_index_v3_read(const uint8_t * _Nonnull section,
                                               size_t length,
                                               SFModuleIndexV3 * _Nonnull result);

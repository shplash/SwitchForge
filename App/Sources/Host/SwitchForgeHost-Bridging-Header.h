#import <UIKit/UIKit.h>
#import "DmIOS-Bridging-Header.h"

#include <stdint.h>
#include "KingProbeReport.h"
#include "../../../Producer/include/sf_x18.h"

typedef struct {
    char name[16];
    char buildID[33];
} SFLoadedModuleSnapshot;

int dm_ios_main(void);
int dm_ios_prepare_game(void);
int dm_ios_prepare_game_at_path(const char *validated_romfs_path);
int dm_host_preload_wait(void);
int dm_process_is_traced(void);
int dm_king_indexed_probe(void);
void dm_king_probe_precall(int diagnostic_mode, KingProbeResult *result);
void dm_king_probe_precall_rung(int diagnostic_mode, int rung, KingProbeResult *result);
int dm_king_probe_execute(KingProbeResult *result, const char *report_path);
void dm_king_probe_finalize(KingProbeResult *result);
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
#import "ModuleGateTable.h"
const char * _Nullable sf_module_index_v3_read(const uint8_t * _Nonnull section,
                                               size_t length,
                                               SFModuleIndexV3 * _Nonnull result);

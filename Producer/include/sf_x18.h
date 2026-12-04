#ifndef SF_X18_H
#define SF_X18_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct {
    uint8_t *patched;
    size_t patched_len;
    uint8_t *fixups;
    size_t fixups_len;
    uint8_t *gates;
    size_t gates_len;
    uint8_t *sites;
    size_t sites_len;
    uint8_t *cuts;
    size_t cuts_len;
    uint8_t *changed;
    size_t changed_len;
    uint8_t *obs;
    size_t obs_len;
    uint8_t *match_tsv;
    size_t match_tsv_len;
    uint8_t *build_src;
    size_t build_src_len;
    uint8_t *log;
    size_t log_len;
    uint8_t *error;
    size_t error_len;
} SFX18Result;

enum {
    SF_X18_OK = 0,
    SF_X18_INVALID_ARGUMENT = 1,
    SF_X18_REWRITE_FAILED = 2,
    SF_X18_PANIC = 3
};

int32_t sf_x18_rewrite(const uint8_t *nso, size_t nso_len,
                       const char *module_name, SFX18Result *result);
void sf_x18_free(SFX18Result *result);
uint32_t sf_x18_abi_version(void);

#ifdef __cplusplus
}
#endif

#endif

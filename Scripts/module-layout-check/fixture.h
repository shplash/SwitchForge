#ifndef SF_LAYOUT_FIXTURE_H
#define SF_LAYOUT_FIXTURE_H

#include "ModuleLayout.h"
#include <stdio.h>
#include <stdlib.h>

static const SFModuleLayoutMetadata fixture = {
    .build_id = {1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16},
    .ro_offset = 0x4000,
    .data_offset = 0x8000,
    .initialized_end = 0xb003,
    .bss_end = 0x2000000,
    .key_page_offset = 0x2000000,
    .patch_size = 0x4000,
    .key_indices = {4, 7, 11, 15},
};

static unsigned checks;

static void require(int ok, const char *message) {
    if (!ok) {
        fprintf(stderr, "FAIL: %s\n", message);
        exit(1);
    }
    checks++;
}

#endif

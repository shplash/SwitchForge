#include <capstone/capstone.h>
#include <ctype.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static int x18_operand(const char *s) {
    for (size_t i = 0; s[i]; i++) {
        if ((s[i] == 'x' || s[i] == 'w') && s[i + 1] == '1' && s[i + 2] == '8' &&
            (i == 0 || !isalnum((unsigned char)s[i - 1])) && !isalnum((unsigned char)s[i + 3])) return 1;
    }
    return 0;
}

int main(int argc, char **argv) {
    if (argc != 3) return 2;
    size_t size = strtoull(argv[1], NULL, 0);
    uint64_t mod0 = strtoull(argv[2], NULL, 0);
    if (size < 8 || size % 4) return 2;
    uint8_t *image = malloc(size);
    if (!image || fread(image, 1, size, stdin) != size) return 2;
    csh handle;
    if (cs_open(CS_ARCH_ARM64, CS_MODE_ARM, &handle) != CS_ERR_OK) return 2;
    cs_insn *instruction = cs_malloc(handle);
    if (!instruction) return 2;
    size_t nonfailed = 0, unknown = 0, metadata = 0;
    for (size_t offset = 0; offset < size; offset += 4) {
        if (offset == 4 || (offset >= mod0 && offset < mod0 + 28)) { metadata++; continue; }
        uint32_t word;
        memcpy(&word, image + offset, sizeof(word));
        if ((word & 31) != 18 && ((word >> 5) & 31) != 18 &&
            ((word >> 10) & 31) != 18 && ((word >> 16) & 31) != 18) { nonfailed++; continue; }
        const uint8_t *code = image + offset;
        size_t length = 4;
        uint64_t address = offset;
        if (!cs_disasm_iter(handle, &code, &length, &address, instruction) || instruction->size != 4) { unknown++; continue; }
        nonfailed++;
        if (!x18_operand(instruction->op_str)) continue;
        int system = !strcmp(instruction->mnemonic, "mrs") || !strcmp(instruction->mnemonic, "msr") ||
                     !strcmp(instruction->mnemonic, "sys") || !strcmp(instruction->mnemonic, "sysl");
        printf("%c\t%zu\t%s\n", system ? 'S' : 'X', offset, instruction->mnemonic);
    }
    printf("TOTAL\t%zu\t%zu\t%zu\n", nonfailed, unknown, metadata);
    cs_free(instruction, 1);
    cs_close(&handle);
    free(image);
    return 0;
}

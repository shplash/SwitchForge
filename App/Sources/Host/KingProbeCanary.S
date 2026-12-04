#if defined(__aarch64__)
#if defined(__APPLE__)
#define PROBE_INVOKE _dm_king_probe_invoke
#define PROBE_SAVED_PAGE _dm_king_probe_saved_sp@PAGE
#define PROBE_SAVED_OFFSET _dm_king_probe_saved_sp@PAGEOFF
.section __TEXT,__text,regular,pure_instructions
#else
#define PROBE_INVOKE dm_king_probe_invoke
#define PROBE_SAVED_PAGE dm_king_probe_saved_sp
#define PROBE_SAVED_OFFSET :lo12:dm_king_probe_saved_sp
.text
#endif
.p2align 2
.globl PROBE_INVOKE
PROBE_INVOKE:
    sub sp, sp, #192
    stp x19, x20, [sp, #0]
    stp x21, x22, [sp, #16]
    stp x23, x24, [sp, #32]
    stp x25, x26, [sp, #48]
    stp x27, x28, [sp, #64]
    stp x29, x30, [sp, #80]
    stp d8, d9, [sp, #96]
    stp d10, d11, [sp, #112]
    stp d12, d13, [sp, #128]
    stp d14, d15, [sp, #144]
    str x1, [sp, #160]
    str x0, [sp, #168]
    str x18, [sp, #176]
    adrp x16, PROBE_SAVED_PAGE
    mov x17, sp
    str x17, [x16, PROBE_SAVED_OFFSET]
    mov x19, #0x1313
    mov x20, #0x1414
    mov x21, #0x1515
    mov x22, #0x1616
    mov x23, #0x1717
    mov x24, #0x1818
    mov x25, #0x1919
    mov x26, #0x1a1a
    mov x27, #0x1b1b
    mov x28, #0x1c1c
    add x29, sp, #80
    mov x9, #0xd8d8
    fmov d8, x9
    mov x9, #0xd9d9
    fmov d9, x9
    mov x9, #0xdada
    fmov d10, x9
    mov x9, #0xdbdb
    fmov d11, x9
    mov x9, #0xdcdc
    fmov d12, x9
    mov x9, #0xdddd
    fmov d13, x9
    mov x9, #0xdede
    fmov d14, x9
    mov x9, #0xdfdf
    fmov d15, x9
    ldr x17, [sp, #160]
    str x19, [x17, #0]
    str x20, [x17, #8]
    str x21, [x17, #16]
    str x22, [x17, #24]
    str x23, [x17, #32]
    str x24, [x17, #40]
    str x25, [x17, #48]
    str x26, [x17, #56]
    str x27, [x17, #64]
    str x28, [x17, #72]
    str x29, [x17, #80]
    str d8, [x17, #88]
    str d9, [x17, #96]
    str d10, [x17, #104]
    str d11, [x17, #112]
    str d12, [x17, #120]
    str d13, [x17, #128]
    str d14, [x17, #136]
    str d15, [x17, #144]
    mov x9, sp
    str x9, [x17, #152]
    adr x9, Lking_probe_return
    str x9, [x17, #160]
    str x18, [x17, #168]
    ldr x16, [sp, #168]
    blr x16
Lking_probe_return:
    adrp x16, PROBE_SAVED_PAGE
    ldr x16, [x16, PROBE_SAVED_OFFSET]
    ldr x17, [x16, #160]
    add x17, x17, #176
    str x19, [x17, #0]
    str x20, [x17, #8]
    str x21, [x17, #16]
    str x22, [x17, #24]
    str x23, [x17, #32]
    str x24, [x17, #40]
    str x25, [x17, #48]
    str x26, [x17, #56]
    str x27, [x17, #64]
    str x28, [x17, #72]
    str x29, [x17, #80]
    str d8, [x17, #88]
    str d9, [x17, #96]
    str d10, [x17, #104]
    str d11, [x17, #112]
    str d12, [x17, #120]
    str d13, [x17, #128]
    str d14, [x17, #136]
    str d15, [x17, #144]
    mov x9, sp
    str x9, [x17, #152]
    str x30, [x17, #160]
    str x18, [x17, #168]
    mov sp, x16
    ldp d8, d9, [sp, #96]
    ldp d10, d11, [sp, #112]
    ldp d12, d13, [sp, #128]
    ldp d14, d15, [sp, #144]
    ldp x19, x20, [sp, #0]
    ldp x21, x22, [sp, #16]
    ldp x23, x24, [sp, #32]
    ldp x25, x26, [sp, #48]
    ldp x27, x28, [sp, #64]
    ldp x29, x30, [sp, #80]
    ldr x18, [sp, #176]
    add sp, sp, #192
    ret
#if defined(__APPLE__)
.zerofill __DATA,__bss,_dm_king_probe_saved_sp,8,3
#else
.local dm_king_probe_saved_sp
.comm dm_king_probe_saved_sp,8,8
.section .note.GNU-stack,"",%progbits
#endif
#endif

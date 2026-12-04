.text
.p2align 2
.globl _sf_x18_invoke
_sf_x18_invoke:
    sub sp, sp, #224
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
    str x0, [sp, #160]
    str x1, [sp, #168]
    str x2, [sp, #176]
    mrs x9, nzcv
    str x9, [sp, #184]
    mrs x9, fpcr
    str x9, [sp, #192]
    mrs x9, fpsr
    str x9, [sp, #200]
    mov x19, #4883
    mov x20, #5140
    mov x21, #5397
    mov x22, #5654
    mov x23, #5911
    mov x24, #6168
    mov x25, #6425
    mov x26, #6682
    mov x27, #6939
    mov x28, #7196
    add x29, sp, #80
    mov x9, #55512
    fmov d8, x9
    mov x9, #55769
    fmov d9, x9
    mov x9, #56026
    fmov d10, x9
    mov x9, #56283
    fmov d11, x9
    mov x9, #56540
    fmov d12, x9
    mov x9, #56797
    fmov d13, x9
    mov x9, #57054
    fmov d14, x9
    mov x9, #57311
    fmov d15, x9
    mov x9, #0x5a5a
    str x9, [sp, #208]
    mov x9, #0xa5a5
    str x9, [sp, #216]
    mov x9, #0xa0000000
    msr nzcv, x9
    ldr x17, [sp, #176]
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
    adr x9, Lsf_x18_return
    str x9, [x17, #160]
    str x18, [x17, #168]
    mrs x9, nzcv
    str x9, [x17, #176]
    mrs x9, fpcr
    str x9, [x17, #184]
    mrs x9, fpsr
    str x9, [x17, #192]
    ldr x9, [sp, #208]
    str x9, [x17, #200]
    ldr x9, [sp, #216]
    str x9, [x17, #208]
    ldr x16, [sp, #160]
    ldr x0, [sp, #168]
    blr x16
Lsf_x18_return:
    ldr x17, [sp, #176]
    add x17, x17, #216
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
    mov x9, x30
    str x9, [x17, #160]
    str x18, [x17, #168]
    mrs x9, nzcv
    str x9, [x17, #176]
    mrs x9, fpcr
    str x9, [x17, #184]
    mrs x9, fpsr
    str x9, [x17, #192]
    ldr x9, [sp, #208]
    str x9, [x17, #200]
    ldr x9, [sp, #216]
    str x9, [x17, #208]
    ldr x9, [sp, #184]
    msr nzcv, x9
    ldr x9, [sp, #192]
    msr fpcr, x9
    ldr x9, [sp, #200]
    msr fpsr, x9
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
    add sp, sp, #224
    ret

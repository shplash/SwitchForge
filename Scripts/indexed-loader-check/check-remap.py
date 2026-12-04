import os
from pathlib import Path
import shlex
import subprocess
import tempfile

source = (Path(__file__).resolve().parents[2] / "Host/host/loader.c").read_text()
start = source.index("static void remap_at(")
body = source.index("{", start)
depth = 1
end = body + 1
while depth:
    depth += (source[end] == "{") - (source[end] == "}")
    end += 1
remap = source[start:end]

prefix = r'''
#include <assert.h>
#include <setjmp.h>
#include <stdarg.h>
#include <stdint.h>
#include <stdio.h>
typedef uintptr_t vm_address_t;
typedef int vm_prot_t;
typedef int kern_return_t;
typedef int boolean_t;
typedef struct { const char *name; } module_t;
enum { KERN_SUCCESS, KERN_FAILURE };
enum { FALSE, TRUE };
enum { VM_PROT_READ = 1, VM_PROT_WRITE = 2, VM_PROT_EXECUTE = 4 };
enum { VM_FLAGS_FIXED = 1, VM_FLAGS_OVERWRITE = 2, VM_INHERIT_NONE = 0 };
static jmp_buf failure;
static vm_prot_t returned_current, returned_maximum, protected_maximum;
static kern_return_t remap_result, protect_result;
static unsigned wrong_address, remap_calls, protect_calls, returned, cases;
static int mach_task_self(void) { return 42; }
static void die(const char *format, ...) { (void)format; longjmp(failure, 1); }
static kern_return_t vm_remap(int task, vm_address_t *at, unsigned long size,
    unsigned long mask, int flags, int source_task, vm_address_t from,
    boolean_t copy, vm_prot_t *current, vm_prot_t *maximum, int inheritance) {
    assert(task == 42 && source_task == 42 && *at == 0x10000 && from == 0x20000);
    assert(size == 0x4000 && !mask && flags == (VM_FLAGS_FIXED | VM_FLAGS_OVERWRITE));
    assert(copy == (returned_current == (VM_PROT_READ | VM_PROT_WRITE)));
    assert(inheritance == VM_INHERIT_NONE);
    *at += wrong_address * 0x4000;
    *current = returned_current;
    *maximum = returned_maximum;
    remap_calls++;
    return remap_result;
}
static kern_return_t vm_protect(int task, vm_address_t at, unsigned long size,
    boolean_t maximum, vm_prot_t protection) {
    assert(task == 42 && at == 0x10000 && size == 0x4000 && maximum == TRUE);
    assert((protection & returned_maximum) == protection);
    protected_maximum = protection;
    protect_calls++;
    return protect_result;
}
'''
suffix = r'''
static void check(vm_prot_t need, int expected_return, int expected_protect) {
    module_t module = {"fixture"};
    returned = remap_calls = protect_calls = protected_maximum = 0;
    if (!setjmp(failure)) {
        remap_at(&module, 0x10000, (void *)(uintptr_t)0x20000, 0x4000,
                 returned_current == (VM_PROT_READ | VM_PROT_WRITE), need);
        returned = 1;
    }
    assert(returned == (unsigned)expected_return && remap_calls == 1);
    assert(protect_calls == (unsigned)expected_protect);
    if (protect_calls) assert(protected_maximum == need);
    cases++;
}
int main(void) {
    const vm_prot_t needs[] = {VM_PROT_READ | VM_PROT_EXECUTE, VM_PROT_READ | VM_PROT_WRITE};
    for (unsigned i = 0; i < sizeof needs / sizeof *needs; i++) {
        vm_prot_t need = needs[i];
        for (returned_current = 0; returned_current < 8; returned_current++)
            for (returned_maximum = 0; returned_maximum < 8; returned_maximum++)
                for (remap_result = KERN_SUCCESS; remap_result <= KERN_FAILURE; remap_result++)
                    for (wrong_address = 0; wrong_address < 2; wrong_address++) {
                        int valid = remap_result == KERN_SUCCESS && !wrong_address &&
                            returned_current == need && (returned_maximum & need) == need;
                        protect_result = KERN_SUCCESS;
                        check(need, valid, valid && returned_maximum != need);
                    }
        returned_current = need;
        returned_maximum = 7;
        remap_result = KERN_SUCCESS;
        wrong_address = 0;
        protect_result = KERN_FAILURE;
        check(need, 0, 1);
    }
    printf("PASS: %u production remap_at cases; exact current, bounded maximum, fatal remap/protect failures\n", cases);
    return 0;
}
'''

with tempfile.TemporaryDirectory(prefix="switchforge-remap-") as directory:
    path = Path(directory)
    (path / "remap.c").write_text(prefix + remap + suffix)
    compiler = shlex.split(os.environ.get("CC", "cc"))
    subprocess.run(compiler + ["-std=c11", "-Wall", "-Wextra", "-Werror", str(path / "remap.c"), "-o", str(path / "remap")], check=True)
    subprocess.run([str(path / "remap")], check=True)

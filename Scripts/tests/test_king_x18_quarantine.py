import os
from pathlib import Path
import re
import shlex
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]
EXPECTED = {
    '387e9a52a10ac682bd84858284d2eff7',
    'ee65f65be0d5598bbaaf526bb3b73d37',
    '2f5694318530ec9fd5cd249c555061d6',
    'ab62fe8edd07a6a293f885d54359e559',
    '0023a1b06130cd795f7bc4613772af0a',
}


def native_guard():
    source = (ROOT / 'Host/host/main.c').read_text()
    return source.split('static void guest_main(void) {', 1)[1].split('    guest_thread_init();', 1)[0]


class KingX18QuarantineTests(unittest.TestCase):
    def test_swift_and_native_use_the_exact_audited_builds(self):
        swift = (ROOT / 'App/Sources/Backend/Package/KingX18Safety.swift').read_text()
        self.assertEqual(set(re.findall(r'"([0-9a-f]{32})"', swift)), EXPECTED)
        self.assertEqual(set(re.findall(r'"([0-9a-f]{32})"', native_guard())), EXPECTED)

    def test_manifestless_source_checks_embedded_quarantine_before_boot(self):
        source = (ROOT / 'App/Sources/Host/HostRuntime.swift').read_text()
        prepare = source.split('static func prepare() async -> Bool {', 1)[1].split('\n    ///', 1)[0]
        snapshot = prepare.index('sf_loaded_module_snapshot(')
        quarantine = prepare.index('KingX18Safety.requiresQuarantine(buildID: buildID)')
        refusal = prepare.index('indexMessage = KingX18Safety.refusal', quarantine)
        rejected = prepare.index('return false', refusal)
        boot = prepare.index('return dm_ios_main() != 0')
        self.assertLess(snapshot, quarantine)
        self.assertLess(quarantine, refusal)
        self.assertLess(rejected, boot)
        self.assertIn('withUnsafeBytes(of: &row.buildID)', prepare[snapshot:quarantine])

    def test_production_guard_refuses_before_guest_initialization(self):
        prefix = r'''
#include <assert.h>
#include <ctype.h>
#include <setjmp.h>
#include <stdarg.h>
#include <stdio.h>
#include <string.h>
#include <strings.h>
struct module { const char *name; const char *build_id; };
static struct module g_mod[6];
static int g_nmod, initialized, refused, cases;
static jmp_buf refusal;
static void die(const char *format, ...) {
    assert(strstr(format, "ordinary x18/w18"));
    refused++;
    longjmp(refusal, 1);
}
static void checked_initialization(void) {
'''
        suffix = r'''
    initialized++;
}
static void check(int should_refuse) {
    initialized = refused = 0;
    if (!setjmp(refusal)) checked_initialization();
    assert(refused == should_refuse && initialized == !should_refuse);
    cases++;
}
int main(void) {
    const char *ids[] = {BUILD_IDS};
    const char *unknown = "11111111111111111111111111111111";
    g_nmod = 1;
    g_mod[0] = (struct module){"other", unknown};
    check(0);
    for (unsigned i = 0; i < sizeof ids / sizeof *ids; i++) {
        g_mod[0] = (struct module){"audited", ids[i]};
        check(1);
        g_nmod = 2;
        g_mod[0] = (struct module){"other", unknown};
        g_mod[1] = (struct module){"audited", ids[i]};
        check(1);
        char upper[33];
        for (unsigned j = 0; j < sizeof upper; j++)
            upper[j] = (char)toupper((unsigned char)ids[i][j]);
        g_mod[1] = (struct module){"audited-uppercase", upper};
        check(1);
        g_nmod = 1;
    }
    for (unsigned i = 0; i < sizeof ids / sizeof *ids; i++)
        g_mod[i] = (struct module){"audited", ids[i]};
    g_nmod = 5;
    check(1);
    printf("PASS: %d production King x18 quarantine cases\n", cases);
    return 0;
}
'''.replace('BUILD_IDS', ', '.join('"' + value + '"' for value in sorted(EXPECTED)))
        with tempfile.TemporaryDirectory(prefix='switchforge-king-x18-') as directory:
            source = Path(directory) / 'quarantine.c'
            binary = Path(directory) / 'quarantine'
            source.write_text(prefix + native_guard() + suffix)
            compiler = shlex.split(os.environ.get('CC', 'cc'))
            subprocess.run(compiler + ['-std=c11', '-Wall', '-Wextra', '-Werror', str(source), '-o', str(binary)], check=True)
            subprocess.run([str(binary)], check=True)


if __name__ == '__main__':
    unittest.main()

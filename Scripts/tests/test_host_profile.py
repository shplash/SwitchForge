import os
from pathlib import Path
import re
import shlex
import shutil
import subprocess
import tempfile
import textwrap
import unittest

ROOT = Path(__file__).resolve().parents[2]
DEFAULT_GAME = '0100CD801CE5E000'
ALTERNATE_GAME = '010000000000BEEF'
GENERATION_COMPLETE = 'host-profile-generation-complete'


def yaml_block(lines, heading):
    matches = [i for i, line in enumerate(lines) if line.rstrip() == heading]
    if len(matches) != 1:
        raise AssertionError(f'Expected one YAML heading {heading!r}, found {len(matches)}')
    start = matches[0]
    indent = len(heading) - len(heading.lstrip())
    end = start + 1
    while end < len(lines):
        line = lines[end]
        if line.strip() and not line.lstrip().startswith('#'):
            if len(line) - len(line.lstrip()) <= indent:
                break
        end += 1
    return lines[start + 1:end]


class HostProfileTests(unittest.TestCase):
    def setUp(self):
        targets = yaml_block((ROOT / 'project.yml').read_text().splitlines(), 'targets:')
        app = yaml_block(targets, '  SwitchForge:')
        scripts = yaml_block(app, '    preBuildScripts:')
        script = textwrap.dedent('\n'.join(yaml_block(scripts, '        script: |'))).splitlines()
        generators = [i for i, line in enumerate(script)
                      if line.startswith('python3 Host/games/game.py header ')]
        self.assertEqual(len(generators), 1)
        self.script = '\n'.join(script[:generators[0] + 1])
        self.script += f"\nprintf '%s\\n' '{GENERATION_COMPLETE}'\n"
        self.include_paths = []
        for line in yaml_block(app, '        HEADER_SEARCH_PATHS:'):
            value = line.strip()
            if not value or value.startswith('#'):
                continue
            self.assertTrue(value.startswith('- '), value)
            paths = shlex.split(value[2:])
            self.assertEqual(len(paths), 1)
            self.include_paths.append(paths[0])

        temporary = tempfile.TemporaryDirectory(prefix='switchforge host profile ')
        self.addCleanup(temporary.cleanup)
        self.directory = Path(temporary.name)
        self.source = self.directory / 'source root'
        games = self.source / 'Host/games'
        (games / DEFAULT_GAME).mkdir(parents=True)
        shutil.copy2(ROOT / 'Host/games/game.py', games / 'game.py')
        shutil.copy2(ROOT / 'Host/games' / DEFAULT_GAME / 'game.tsv', games / DEFAULT_GAME / 'game.tsv')
        self.environment = os.environ.copy()
        for name in ('DM_GAME', 'DM_HOST_GAME', 'DM_GAMES_DIR', 'DM_GAMES_FIRST'):
            self.environment.pop(name, None)
        self.environment.update(SRCROOT=str(self.source), PYTHONDONTWRITEBYTECODE='1')

    def generate(self):
        return subprocess.run(['/bin/sh', '-c', self.script], cwd=self.directory,
                              env=self.environment, capture_output=True, text=True, timeout=120)

    def headers(self):
        return {path: path.read_bytes() for path in self.source.rglob('game_profile.h')}

    def included_header(self):
        for value in self.include_paths:
            expanded = value.replace('$(SRCROOT)', str(self.source))
            self.assertNotIn('$', expanded, f'Unsupported include variable: {value}')
            header = Path(expanded) / 'game_profile.h'
            if header.is_file():
                return header
        self.fail('No generated game_profile.h is reachable through the app HEADER_SEARCH_PATHS')

    def generated_macros(self, before):
        result = self.generate()
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn(GENERATION_COMPLETE, result.stdout)
        generated = set(self.headers()) - set(before)
        self.assertEqual(len(generated), 1, f'Expected one new profile header: {generated}')
        header = generated.pop()
        self.assertEqual(self.included_header(), header,
                         'The app includes a stale or different profile from the one it generates')
        return dict(re.findall(r'^#define (DM_GAME_\w+) (.*)$', header.read_text(), re.M))

    def stale_default_header(self):
        header = self.source / 'Host/host/gen' / DEFAULT_GAME / 'game_profile.h'
        header.parent.mkdir(parents=True)
        header.write_text(f'#define DM_GAME_ID "{DEFAULT_GAME}"\n'
                          '#define DM_GAME_NAME "Stale Balatro profile"\n'
                          '#define DM_GAME_MODULES {"main", "sdk"}\n')
        return header

    def test_default_generation_matches_app_include_path(self):
        macros = self.generated_macros(self.headers())
        self.assertEqual(macros['DM_GAME_ID'], f'"{DEFAULT_GAME}"')
        self.assertEqual(macros['DM_GAME_NAME'], '"Balatro"')
        self.assertEqual(macros['DM_GAME_MODULES'], '{"main", "sdk"}')
        self.assertEqual(macros['DM_GAME_NMOD'], '2')

    def test_external_profile_does_not_include_stale_default(self):
        decoy = self.stale_default_header()
        original = decoy.read_bytes()
        external = self.directory / 'external profiles'
        profile = external / ALTERNATE_GAME
        profile.mkdir(parents=True)
        profile.joinpath('game.tsv').write_text(
            f'title_id\t{ALTERNATE_GAME}\nprogram_id\t{ALTERNATE_GAME}\n'
            'name\tHost Profile Fixture\nmodules\tmain subsdk2 sdk\n'
            'romfs_marker\tfixture.marker\nmem_reserve\t0x80000000\n'
            'mem_alias\t0x10000000\nmem_stack\t0x2000000\napp_pool\t0x12300000\n')
        self.environment.update(DM_HOST_GAME=ALTERNATE_GAME, DM_GAMES_DIR=str(external))
        macros = self.generated_macros(self.headers())
        self.assertEqual(macros['DM_GAME_ID'], f'"{ALTERNATE_GAME}"')
        self.assertEqual(macros['DM_GAME_NAME'], '"Host Profile Fixture"')
        self.assertEqual(macros['DM_GAME_MODULES'], '{"main", "subsdk2", "sdk"}')
        self.assertEqual(macros['DM_GAME_APP_POOL'], '0x12300000ull')
        self.assertEqual(decoy.read_bytes(), original)

    def test_compile_check_uses_same_game_independent_profile_directory(self):
        source = (ROOT / 'Scripts/host-compile-check.py').read_text()
        self.assertIn("os.path.join(HOST, 'host', 'gen', 'switchforge-app', 'game_profile.h')", source)
        self.assertIn("os.path.join(HOST, 'host', 'gen', 'switchforge-app')", source)

    def test_unknown_profile_refuses_despite_existing_headers(self):
        self.stale_default_header()
        result = self.generate()
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        before = self.headers()
        self.environment['DM_HOST_GAME'] = '010000000000DEAD'
        refused = self.generate()
        self.assertNotEqual(refused.returncode, 0)
        self.assertIn('no game profile', refused.stderr)
        self.assertNotIn(GENERATION_COMPLETE, refused.stdout)
        self.assertEqual(self.headers(), before)


if __name__ == '__main__':
    unittest.main()

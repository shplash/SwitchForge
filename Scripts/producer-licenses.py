import json
import sys
from pathlib import Path

metadata = json.loads(Path(sys.argv[1]).read_text())
root = Path(__file__).resolve().parents[1]
parts = ['SwitchForge native x18 producer dependency licences\n']
nodes = {node['id']: node for node in metadata['resolve']['nodes']}
pending = [metadata['resolve']['root']]
selected = set()
while pending:
    current = pending.pop()
    if current in selected:
        continue
    selected.add(current)
    pending.extend(dependency['pkg'] for dependency in nodes[current]['deps']
                   if any(kind['kind'] != 'dev' for kind in dependency['dep_kinds']))
packages = [package for package in metadata['packages'] if package['id'] in selected]
for package in sorted(packages, key=lambda item: (item['name'], item['version'])):
    directory = Path(package['manifest_path']).parent
    candidates = sorted(path for path in directory.iterdir()
                        if path.is_file() and path.name.upper().startswith(('LICENSE', 'LICENCE', 'COPYING', 'NOTICE')))
    if package['name'].startswith('ibuilder-'):
        candidates += [directory.parents[1] / 'LICENSE', directory.parents[1] / 'NOTICE.md']
    if package['name'] == 'capstone-sys':
        candidates += [directory / 'capstone/LICENSE.TXT', directory / 'capstone/LICENSE_LLVM.TXT']
    if package['name'] == 'switchforge-x18-producer':
        continue
    if not candidates:
        raise SystemExit(f"Missing licence text for {package['name']} {package['version']}")
    parts.append(f"\n{'=' * 72}\n{package['name']} {package['version']} — {package['license']}\n")
    for path in candidates:
        text = '\n'.join(line.rstrip() for line in path.read_text().splitlines()).rstrip()
        parts.append(f'\n{path.name}\n{text}\n')
(root / 'Producer/THIRD_PARTY_LICENSES.txt').write_text(''.join(parts).rstrip() + '\n')
print(f"Collected licences for {len(packages) - 1} packages")

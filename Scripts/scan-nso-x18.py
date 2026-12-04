#!/usr/bin/env python3
import argparse
import bisect
import collections
import hashlib
import json
from pathlib import Path
import subprocess
import sys

TOOLS = Path(__file__).resolve().parents[1] / 'Vendor/NxNative/dm/tools'
sys.path.insert(0, str(TOOLS))
import capstone
import nso
import nso_code

def scan(path, decoder):
    raw = Path(path).read_bytes()
    module = nso.load(raw, str(path))
    start, size = module.segments[0]
    end = start + size
    if start != 0 or size < 8 or size % 4:
        raise ValueError('TEXT must start at zero and contain complete instructions')
    image = module.image
    mod0 = int.from_bytes(image[4:8], 'little')
    if mod0 % 4 or mod0 < 8 or mod0 + 28 > len(image) or image[mod0:mod0 + 4] != b'MOD0':
        raise ValueError('invalid MOD0 header')
    if mod0 < end < mod0 + 28:
        raise ValueError('MOD0 straddles TEXT end')
    ranges = nso_code.fde_ranges(image)
    starts = [s for s, _ in ranges]
    result = subprocess.run([str(decoder), str(size), str(mod0)], input=bytes(image[start:end]),
                            stdout=subprocess.PIPE, stderr=subprocess.PIPE, check=True, timeout=300)
    counts = collections.Counter()
    mnemonics = collections.Counter()
    samples = []
    total_seen = False
    for line in result.stdout.decode('ascii').splitlines():
        fields = line.split('\t')
        if fields[0] == 'TOTAL':
            counts['nonmetadata_nonfailed_words'], counts['undecodable_words'], counts['metadata_words'] = map(int, fields[1:])
            total_seen = True
            continue
        kind, address, mnemonic = fields
        address = int(address)
        if kind == 'S':
            counts['system_x18_sites'] += 1
            continue
        if kind != 'X' or address % 4 or not 0 <= address < end:
            raise ValueError('invalid decoder output')
        counts['ordinary_x18_sites'] += 1
        mnemonics[mnemonic] += 1
        index = bisect.bisect_right(starts, address) - 1
        covered = index >= 0 and address < ranges[index][1]
        counts['fde_x18_sites' if covered else 'non_fde_x18_sites'] += 1
        if len(samples) < 8:
            samples.append({'offset': hex(address), 'mnemonic': mnemonic, 'fde': covered})
    if not total_seen or sum(counts[k] for k in ('nonmetadata_nonfailed_words', 'undecodable_words', 'metadata_words')) != size // 4:
        raise ValueError('incomplete TEXT decode')
    return {
        'module': Path(path).name,
        'build_id': module.build_id.hex(),
        'nso_sha256': hashlib.sha256(raw).hexdigest(),
        'text_sha256': hashlib.sha256(image[start:end]).hexdigest(),
        'text_bytes': size,
        **{key: counts[key] for key in ('nonmetadata_nonfailed_words', 'metadata_words', 'undecodable_words',
                                       'ordinary_x18_sites', 'system_x18_sites', 'fde_x18_sites', 'non_fde_x18_sites')},
        'ordinary_mnemonics': dict(sorted(mnemonics.items())),
        'samples': samples,
        'decision': 'REFUSE' if counts['ordinary_x18_sites'] or counts['undecodable_words'] else 'REFUSE_UNPROVEN',
    }


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('--decoder', required=True, type=Path)
    parser.add_argument('modules', nargs='+', type=Path)
    args = parser.parse_args()
    try:
        modules = []
        for path in args.modules:
            modules.append(scan(path, args.decoder))
            print(json.dumps(modules[-1]), file=sys.stderr, flush=True)
    except (OSError, ValueError, AssertionError, IndexError, subprocess.SubprocessError) as error:
        print(f'REFUSE: x18 instruction audit incomplete: {error}', file=sys.stderr)
        return 2
    print(json.dumps({'decoder': f'Capstone {capstone.__version__}', 'modules': modules}, indent=2))
    return int(any(m['decision'].startswith('REFUSE') for m in modules))


if __name__ == '__main__':
    sys.exit(main())

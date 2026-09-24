#!/usr/bin/env python3
"""Measure native-process RSS, CPU time, faults and context switches separately
from benchmark timing. Requires GNU time; writes all five raw repetitions.
"""
import argparse
import json
from pathlib import Path
import random
import subprocess
import tempfile

import investigate


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--zg', required=True)
    parser.add_argument('--rg', required=True)
    reference = parser.add_mutually_exclusive_group(required=True)
    reference.add_argument('--noreclaim')
    reference.add_argument('--baseline')
    parser.add_argument('--root', default='/tmp/zipgrep-corpus')
    parser.add_argument('--output', required=True)
    args = parser.parse_args()
    tools = {'zg': [args.zg], 'rg': [args.rg, '--no-config']}
    tools['baseline' if args.baseline else 'noreclaim'] = [args.baseline or args.noreclaim]
    cases = {
        'bulk-absent': ['-c', 'NOT_PRESENT_ZQ', args.root + '/bulk'],
        'tree-count': ['-c', '-j', '1', 'ERROR', args.root + '/tree'],
        'tree-count-j8': ['-c', '-j', '8', 'ERROR', args.root + '/tree'],
        'anchors': ['-c', '^000[0-9]+.*completed$', args.root + '/logs'],
        'unicode-fold': ['-c', '-i', 'école|k', args.root + '/unicode'],
        'mixed-alternatives': ['-c', '|'.join(f'{chr(65 + i % 26)}{i:04d}' for i in range(32)), args.root + '/logs'],
        'boundary': ['-n', 'NEEDLE', args.root + '/boundary'],
    }
    for case in investigate.cases(Path(args.root), None):
        if case['name'] in ('mode-fold-color', 'mode-fold-word', 'gap-ac-random-16', 'gap-ac-random-32', 'gap-ac-random-64'):
            cases[case['name']] = case['args']
    rows = []
    rng = random.Random(99)
    with tempfile.TemporaryDirectory() as temp:
        metric = Path(temp) / 'metrics'
        for name, flags in cases.items():
            for repeat in range(5):
                order = list(tools)
                rng.shuffle(order)
                for tool in order:
                    cmd = tools[tool] + flags
                    run = subprocess.run(['/usr/bin/time', '-o', str(metric), '-f',
                                          '%e %U %S %M %F %R %w %c', *cmd],
                                         stdout=subprocess.DEVNULL, stderr=subprocess.PIPE)
                    values = metric.read_text().splitlines()[-1].split()
                    row = dict(zip(['wall_s', 'user_s', 'sys_s', 'rss_kib', 'major_faults',
                                    'minor_faults', 'voluntary_switches', 'involuntary_switches'],
                                   map(float, values)))
                    rows.append(dict(case=name, tool=tool, repeat=repeat, command=cmd,
                                     code=run.returncode, metrics=row))
                    if run.returncode not in (0, 1):
                        raise RuntimeError(run.stderr.decode(errors='replace'))
    Path(args.output).write_text(json.dumps(rows, indent=2) + '\n')


if __name__ == '__main__':
    main()

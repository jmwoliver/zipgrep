#!/usr/bin/env python3
"""Seeded differential checks against ripgrep, including exact colored spans.

An optional old zipgrep binary distinguishes pre-existing incompatibilities from
regressions. All mismatches are recorded; only new mismatches fail that mode.
"""
import argparse
import itertools
import json
from pathlib import Path
import random
import subprocess


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--zg', default='./zig-out/bin/zg')
    parser.add_argument('--rg', default='/tmp/ripgrep/target/release-lto/rg')
    parser.add_argument('--baseline')
    parser.add_argument('--output', required=True)
    args = parser.parse_args()
    rng = random.Random(20260923)
    atoms = ['a', 'b', 'é', 'α', '.', '[ab]', '[α-γ]', '[^a]', r'\w', '^', '$']
    patterns = {'^a$', '$^', 'a^', '$a', 'é?x', '(ab|a)*z', '^α.$', '(a|ab)c',
                '(foo|bar)baz', 'a{0,2}b', '(ab)?c', '(é|α)*b', '(^a|b$)',
                'école|k', '(école|k)+', '^école.*K$', 'ß|Ω', '(ß|Ω)+',
                '([α-γ]é)?$', 'a{130}b', 'é|kxxé', 'école|é', 'é|éx',
                '^ks$', 'k+', 's+', 'abcdef|b|x0|x1|x2|x3|x4|x5|x6'}
    for _ in range(300):
        a, b, c = rng.choices(atoms, k=3)
        patterns.add(rng.choice([a + b + c, '(' + a + '|' + b + ')' + c,
                                 '(' + a + b + ')?' + c, a + '{0,2}' + b,
                                 '^' + a + '+' + b + '$']))
    text = '\n'.join(['', 'abcdef', 'aabaz', 'foo', 'barbaz', 'α😀', 'éx', 'Kſ', 'KS', 'É',
                      'ÉCOLE', 'école K', 'e\u0301cole', 'Μ', 'μ', 'ẞ', 'SS', 'Ω', 'a' * 130 + 'b',
                      'ÉX! ÉCOLE kxxÉ Kk ẞs',
                      *(''.join(t) for n in range(1, 4) for t in itertools.product('abéα ', repeat=n))]) + '\n'
    inputs = [text.encode(), b'alpha\xff\n\xce\xb1\xc0\xaf\n\xce\xb1\xed\xa0\x80\n\xce\xb1x\n']
    modes = [['-c'], ['-n'], ['--color', 'always'], ['-c', '-w'], ['-c', '-i'], ['--color', 'always', '-i'], ['-q', '-i'],
             ['-c', '-i', '-w'], ['--color', 'always', '-i', '-w']]
    failures = []
    checked = 0
    def run(exe, flags, pattern, data, rg=False):
        result = subprocess.run([exe, *(['--no-config'] if rg else []), *flags, pattern, '-'],
                                input=data, stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=10)
        return result.returncode, result.stdout
    for pattern in sorted(patterns):
        for input_index, data in enumerate(inputs):
            for mode in modes:
                actual = run(args.zg, mode, pattern, data)
                expected = run(args.rg, mode, pattern, data, True)
                checked += 1
                if actual == expected:
                    continue
                previous = run(args.baseline, mode, pattern, data) if args.baseline else None
                failures.append(dict(pattern=pattern, mode=mode, input=input_index,
                                     existing=previous == actual, zg_code=actual[0], rg_code=expected[0],
                                     zg_output=actual[1].decode(errors='backslashreplace'),
                                     rg_output=expected[1].decode(errors='backslashreplace')))
    regressions = sum(not f['existing'] for f in failures)
    report = dict(checked=checked, regressions=regressions, existing=len(failures)-regressions, failures=failures)
    Path(args.output).write_text(json.dumps(report, indent=2) + '\n')
    print(f"{checked} comparisons; {regressions} new mismatches; {report['existing']} pre-existing mismatches")
    raise SystemExit(bool(regressions))


if __name__ == '__main__':
    main()

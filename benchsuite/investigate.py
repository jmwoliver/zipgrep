#!/usr/bin/env python3
"""Deterministic, correctness-gated, randomized paired end-to-end benchmark.

Corpora and executables live outside the checkout. Output includes raw samples,
commands, hashes, status and output equivalence; failures never become speed wins.
"""
import argparse
import hashlib
import json
import os
from pathlib import Path
import random
import statistics
import subprocess
import time


def corpus(root):
    root.mkdir(parents=True, exist_ok=True)
    rng = random.Random(8128)
    block = b"".join(
        (f"{i:07d} service={rng.choice(['auth', 'cache', 'http', 'worker'])} "
         f"status={rng.choice(['OK', 'OK', 'OK', 'ERROR'])} latency={rng.randrange(10000)} "
         f"message=the quick brown fox request_{rng.randrange(1000000)} completed\n").encode()
        for i in range(12000)
    )
    for name, size, data in [('logs', 32 << 20, block), ('bulk', 256 << 20, block),
                             ('unicode', 2 << 20, 'École café Αθήνα 日本語 Kelvin K ١٢٣\n'.encode()),
                             ('adversarial', 8 << 20, b'a' * 1000 + b'b\n'),
                             ('unicode-tail', 8 << 20, b'a' * 8192),
                             ('long', 8 << 20, b'a')]:
        path = root / name
        if not path.exists():
            with path.open('wb') as f:
                for _ in range(size // len(data)):
                    f.write(data)
                f.write(data[:size % len(data)])
                if name == 'unicode-tail':
                    f.write('Ω'.encode())
                f.write(b'\nTAIL_NEEDLE\n')
    fixtures = {
        'edge': b'\nfoo\r\nfoobar\nfoo foo\nbar\t123\nlast foo',
        'empty': b'', 'binary': b'foo\n\x00foo\n',
        'invalid': b'foo\xffbar\n\xc0\xaf\n',
        'unicode-edge': 'é É K K k ١٢٣ 123\u00a0\nαβγ 日本語\n'.encode(),
        'unicode-digits': '١٢٣\n123\n'.encode(),
        'unicode-space': '\u00a0\n \n'.encode(),
        'overlap': b'abcdef\nabcd\n',
        'bom': b'\xff\xfef\x00o\x00o\x00\n\x00',
        'boundary': b'x' * (256 * 1024 - 3) + b'NEEDLE\n' + b'x' * (8 * 1024 * 1024 - 4) + b'NEEDLE\n',
    }
    for name, data in fixtures.items():
        (root / name).write_bytes(data)
    tree = root / 'tree'
    if not tree.exists():
        for i in range(4096):
            d = tree / f'd{i // 64:02d}'
            d.mkdir(parents=True, exist_ok=True)
            (d / f'f{i:04d}.txt').write_bytes(block[(i % 100) * 90:][:4096])
        (tree / '.git').mkdir()
        (tree / '.gitignore').write_text('d00/\n*.skip\n')
        (tree / '.hidden').write_text('ERROR\n')
        (tree / 'ignored.skip').write_text('ERROR\n')
        (tree / 'd01' / '.gitignore').write_text('f0064.txt\n')


def cases(root, source, source_no_ignore=False):
    result = []
    def add(name, pattern, file='logs', flags=('-c',), stdin=False, equivalent=True):
        result.append(dict(name=name, args=[*flags, pattern, str(root / file)],
                           stdin=stdin, equivalent=equivalent))
    for name, pattern in [('literal-absent', 'NOT_PRESENT_ZQ'), ('literal-dense', 'request'),
                          ('literal-sparse', 'request_869925'), ('single-byte', 'q'),
                          ('prefix-regex', 'ERROR.*completed'), ('suffix-regex', '[a-z]+_869925'),
                          ('filter-rare-prefix', 'ZQ.*completed'), ('filter-absent-suffix', 'service.*NOT_PRESENT_ZQ'),
                          ('no-literal', '[0-9]{3,5}'), ('anchors', '^000[0-9]+.*completed$'),
                          ('negated', '[^abc]+'), ('dot', '.'), ('empty-regex', ''),
                          ('alternation', 'ERROR|auth|worker'), ('optional', 'colou?r'),
                          ('nfa', '(ab|a)*z'), ('word-class', r'\w{5}\s+\w{5}')]:
        add(name, pattern)
    for n in [8, 32, 128]:
        add(f'alternation-{n}', '|'.join(f'PATTERN_{i:04d}' for i in range(n)))
    for name, stem in [('dense', 'request_'), ('false-candidate', 'service_'), ('mixed', '')]:
        patterns = [f'{stem}{i:04d}' if stem else f'{chr(65 + i % 26)}{i:04d}' for i in range(32)]
        add('ac-stress-' + name, '|'.join(patterns))
    add('ac-overlap', 'abcdef|b|x0|x1|x2|x3|x4|x5|x6', 'overlap', ['--color', 'always'])
    add('unicode-fold', 'école|k', 'unicode', ['-c', '-i'])
    for name, flags in [('number', ['-n']), ('color', ['--color', 'always']),
                        ('word', ['-c', '-w']), ('quiet', ['-q'])]:
        add('mode-fold-' + name, 'école|k', 'unicode', ['-i', *flags])
    for name, pattern in [('compound', 'École.*日本語'), ('anchored', '^École.*K ١٢٣$'), ('class', '[α-γ]+.')]:
        add('utf8-' + name, pattern, 'unicode')
    add('word-dot', '.', 'logs', ['-c', '-w'])
    # Stress candidate filters with independent prefixes, false positives,
    # unequal lengths, short branches, and more than one pattern-set size.
    rng = random.Random(19381)
    for n in [16, 32, 64]:
        patterns = [''.join(rng.choices('abcdefghijklmnopqrstuvwxyz', k=rng.randrange(3, 12))) for _ in range(n)]
        add(f'gap-ac-random-{n}', '|'.join(patterns))
        add(f'gap-ac-short-{n}', '|'.join(['q', *patterns]))
        add(f'gap-ac-dense-{n}', '|'.join(['request', *patterns]))
        add(f'gap-ac-false-{n}', '|'.join(f'{chr(65 + i % 26)}aab{i}' for i in range(n)), 'adversarial')
    for name, pattern in [('fold-absent', 'éxotique|ΩΩ'), ('fold-dense', 'école|k'),
                          ('fold-regex', '(école|k)+'), ('fold-anchored', '^école.*K ١٢٣$')]:
        for file in ['unicode', 'logs']:
            add(f'gap-{name}-{file}', pattern, file, ['-c', '-i'])
    # A late non-ASCII scalar defeats whole-buffer ASCII rejection. Exercise
    # both an actual late match and an absent pattern on a single long line.
    add('gap-fold-tail-match', 'éx|Ω', 'unicode-tail', ['-c', '-i'])
    add('gap-fold-tail-absent', 'éx|ΩΩ', 'unicode-tail', ['-c', '-i'])
    for name, pattern in [('anchor-dense', '^.*completed$'), ('anchor-absent', '^ZQ.*$'),
                          ('anchor-end', 'completed$'), ('anchor-empty', '^$')]:
        add('gap-' + name, pattern)
    for file in ['unicode', 'adversarial', 'long']:
        add('gap-word-dot-' + file, '.', file, ['-c', '-w'])
    add('binary-stdin', 'foo', 'binary', stdin=True, equivalent=False)
    add('encoding-bom', 'foo', 'bom', equivalent=False)
    add('unicode-digits', r'\d+', 'unicode-digits', equivalent=False)
    add('unicode-space', r'\s', 'unicode-space', equivalent=False)
    for flags, name in [(['-c', '-i'], 'casefold'), (['-c', '-w'], 'word'),
                         (['-q'], 'quiet'), (['-l'], 'list'), (['-n'], 'number'),
                         ([], 'output'), (['--color', 'always'], 'color')]:
        add(name + '-dense', 'ERROR', flags=flags)
        add(name + '-absent', 'NOT_PRESENT_ZQ', flags=flags)
    for pattern, name in [('NOT_PRESENT_ZQ', 'absent'), ('TAIL_NEEDLE', 'late'), ('service', 'dense')]:
        add('bulk-' + name, pattern, 'bulk')
        add('stdin-' + name, pattern, 'bulk', stdin=True)
        add('pipe-' + name, pattern, 'bulk', stdin='pipe')
    for file, patterns in [('unicode', ['école', '[α-ω]+', r'\w+', '.']),
                            ('adversarial', ['aaaaac', 'a+b', 'a+z']),
                            ('long', ['TAIL_NEEDLE', 'a+z']),
                            ('edge', ['foo', '^$', 'foo$', 'foo|foobar', 'a*']),
                            ('empty', ['.', '']), ('binary', ['foo']),
                            ('invalid', ['.', '[^a]+']), ('boundary', ['NEEDLE'])]:
        for i, pattern in enumerate(patterns):
            add(f'{file}-{i}', pattern, file, flags=['-n'])
    for i, pattern in enumerate([r'\d+', r'\s', r'\bK\b', r'\p{Greek}', '(?i:k)', 'a{300}']):
        add(f'capability-{i}', pattern, 'unicode-edge', equivalent=False)
    for j in [1, 2, 4, 8]:
        for name, pattern, mode in [('absent', 'NOT_PRESENT_ZQ', '-q'), ('count', 'ERROR', '-c'),
                                     ('early', 'ERROR', '-q'), ('list', 'ERROR', '-l')]:
            add(f'tree-{name}-j{j}', pattern, 'tree', [mode, '-j', str(j)])
    for name, flags in [('hidden', ['--hidden']), ('ignore', ['--no-ignore']),
                         ('glob', ['-g', '*.txt']), ('depth', ['--max-depth', '1'])]:
        add('tree-' + name, 'ERROR', 'tree', ['-c', *flags])
    if source:
        for j in [1, 8]:
            for p, name in [('fn ', 'literal'), ('[A-Z]+_[A-Z]+', 'regex'), ('NOT_PRESENT_ZQ', 'absent')]:
                result.append(dict(name=f'source-{name}-j{j}', args=['-c', '-j', str(j), *(['--no-ignore'] if source_no_ignore else []), p, source], stdin=False, equivalent=True))
    return result


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument('--root', default='/tmp/zipgrep-corpus')
    p.add_argument('--zg', default='./zig-out/bin/zg')
    p.add_argument('--rg', default='/tmp/ripgrep/target/release-lto/rg')
    p.add_argument('--reference-zg', action='store_true', help='Compare variant to a zg binary passed as --rg')
    p.add_argument('--source', default='/tmp/ripgrep/crates')
    p.add_argument('--source-no-ignore', action='store_true', help='Use identical traversal scope for a source archive without .git')
    p.add_argument('--runs', type=int, default=7)
    p.add_argument('--filter', default='')
    p.add_argument('--output', required=True)
    args = p.parse_args()
    root = Path(args.root).resolve()
    corpus(root)
    tools = {'zg': str(Path(args.zg).resolve()), 'rg': str(Path(args.rg).resolve())}
    env = dict(os.environ, LC_ALL='C.UTF-8')
    env.pop('RIPGREP_CONFIG_PATH', None)
    rng = random.Random(42)
    report = dict(tools={k: dict(path=v, sha256=hashlib.sha256(Path(v).read_bytes()).hexdigest()) for k, v in tools.items()},
                  runs=args.runs, cases=[], corpus={f.name: dict(bytes=f.stat().st_size, sha256=hashlib.sha256(f.read_bytes()).hexdigest()) for f in root.iterdir() if f.is_file()})
    def execute(tool, case, capture):
        cmd = [tools[tool], *(['--no-config'] if tool == 'rg' and not args.reference_zg else []), '--color', 'never', *case['args']]
        inp = None
        producer = None
        if case['stdin']:
            filename = cmd.pop()
            if case['stdin'] == 'pipe':
                producer = subprocess.Popen(['cat', filename], stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)
                inp = producer.stdout
            else:
                inp = open(filename, 'rb')
            cmd.append('-')
        start = time.perf_counter_ns()
        try:
            run = subprocess.run(cmd, stdin=inp or subprocess.DEVNULL,
                                 stdout=subprocess.PIPE if capture else subprocess.DEVNULL,
                                 stderr=subprocess.PIPE, env=env, timeout=15)
            return dict(ms=(time.perf_counter_ns()-start)/1e6, code=run.returncode,
                        output=run.stdout, stderr=run.stderr.decode(errors='replace'), command=cmd)
        finally:
            if inp:
                inp.close()
            if producer:
                producer.wait()
    for case in cases(root, args.source, args.source_no_ignore):
        if args.filter and not any(s in case['name'] for s in args.filter.split(',')):
            continue
        row = dict(case, samples={'zg': [], 'rg': []})
        try:
            checks = {t: execute(t, case, True) for t in tools}
            # Parallel file order is unspecified; retain exact byte order within
            # explicit files/color output. Tree/source cases are flat records.
            def normalized(data):
                return sorted(data.splitlines()) if case['name'].startswith(('tree-', 'source-')) else data
            row['parity'] = checks['zg']['code'] == checks['rg']['code'] and normalized(checks['zg']['output']) == normalized(checks['rg']['output'])
            row['checks'] = {t: {k: v for k, v in c.items() if k != 'output'} | dict(output_sha256=hashlib.sha256(c['output']).hexdigest(), output_bytes=len(c['output'])) for t, c in checks.items()}
            if row['parity'] and case['equivalent'] and checks['zg']['code'] in (0, 1):
                for _ in range(args.runs):
                    order = list(tools)
                    rng.shuffle(order)
                    for t in order:
                        sample = execute(t, case, False)
                        if sample['code'] != checks[t]['code']:
                            raise RuntimeError('exit status changed during timing')
                        row['samples'][t].append(sample['ms'])
                row['medians'] = {t: statistics.median(s) for t, s in row['samples'].items()}
                row['ratio'] = row['medians']['zg'] / row['medians']['rg']
        except subprocess.TimeoutExpired:
            row['timeout'] = True
        report['cases'].append(row)
        Path(args.output).write_text(json.dumps(report, indent=2) + '\n')
        print(case['name'], 'parity=' + str(row.get('parity')), row.get('medians', ''), 'ratio=' + str(round(row.get('ratio', 0), 2)), flush=True)


if __name__ == '__main__':
    main()

#!/usr/bin/env python3
"""Correctness-gated comparison of zipgrep builds against ripgrep.

For each case:
  1. run every tool once and compare stdout and exit status against the
     reference (ripgrep, run with --no-config). Recursive-tree outputs are
     compared as sorted lines; everything else byte for byte.
  2. time N interleaved, randomly ordered repetitions (stdout to /dev/null),
     reporting median wall time and user/sys CPU from wait4().
  3. record peak RSS with GNU time (posix_spawn inherits the parent's RSS
     high-water mark, so wait4's maxrss is not usable) and, with --strace,
     the syscall count from `strace -f -c`.

Corpora (see README "Benchmarks"):
  <corpus>/linux                  shallow clone of github.com/BurntSushi/linux
  <corpus>/subtitles/en.512.txt   first 512 MiB of OpenSubtitles 2018 en.txt
  <corpus>/subtitles/en.128.txt   first 128 MiB of the same

Usage:
  compare.py --corpus DIR --tool zg=./zig-out/bin/zg --ref /path/to/rg \
             --time-ref [--runs 9] [--filter substr,...] [--strace] [--json out.json]
"""
import argparse, json, os, random, shutil, statistics, subprocess, sys, time, tempfile

import pathlib
_corpus_arg = next((a.split('=', 1)[1] for a in sys.argv if a.startswith('--corpus=')), None)
if _corpus_arg is None and '--corpus' in sys.argv:
    _corpus_arg = sys.argv[sys.argv.index('--corpus') + 1]
C = str(pathlib.Path(_corpus_arg or os.environ.get('ZG_CORPUS', '/tmp/zipgrep-corpus')))
SUB = f'{C}/subtitles/en.512.txt'
SUB128 = f'{C}/subtitles/en.128.txt'
LNX = f'{C}/linux'

HOLMES_ALT = 'Sherlock Holmes|John Watson|Irene Adler|Inspector Lestrade|Professor Moriarty'
LNX_ALT = 'ERR_SYS|PME_TURN_OFF|LINK_REQ_RST|CFG_BME_EVT'
NOLIT5 = r'\w{5}\s+\w{5}\s+\w{5}\s+\w{5}\s+\w{5}'
NOLIT3 = r'\w{5}\s+\w{5}\s+\w{5}'

# name, args, kind ('file' -> exact compare, 'tree' -> sorted compare, 'stdin' -> stdin from file)
CASES = [
    # ---- single large file (512 MiB subtitles) ----
    ('sub_lit_count',      ['-c', 'Sherlock Holmes', SUB], 'file'),
    ('sub_lit_n',          ['-n', 'Sherlock Holmes', SUB], 'file'),
    ('sub_lit_casei_n',    ['-n', '-i', 'Sherlock Holmes', SUB], 'file'),
    ('sub_lit_word_n',     ['-n', '-w', 'Sherlock Holmes', SUB], 'file'),
    ('sub_absent_count',   ['-c', 'zqxwvjk', SUB], 'file'),
    ('sub_alt_n',          ['-n', HOLMES_ALT, SUB], 'file'),
    ('sub_alt_casei_n',    ['-n', '-i', HOLMES_ALT, SUB], 'file'),
    ('sub_surround_n',     ['-n', r'\w+\s+Holmes\s+\w+', SUB], 'file'),
    ('sub_nolit_n',        ['-n', NOLIT3, SUB128], 'file'),
    ('sub_dot_count',      ['-c', '.', SUB], 'file'),
    ('sub_the_n',          ['-n', 'the', SUB], 'file'),
    ('sub_the_color',      ['-n', '--color', 'always', 'the', SUB128], 'file'),
    ('sub_unicode_casei',  ['-c', '-i', 'Шерлок', SUB], 'file'),
    ('sub_quiet_absent',   ['-q', 'zqxwvjk', SUB], 'file'),
    ('sub_stdin_count',    ['-c', 'Sherlock Holmes'], 'stdin'),
    # ---- recursive (Linux source tree, 79K files) ----
    ('lnx_lit_n',          ['-n', 'PM_RESUME', LNX], 'tree'),
    ('lnx_lit_casei_n',    ['-n', '-i', 'PM_RESUME', LNX], 'tree'),
    ('lnx_word_n',         ['-n', '-w', 'PM_RESUME', LNX], 'tree'),
    ('lnx_re_suffix_n',    ['-n', '[A-Z]+_RESUME', LNX], 'tree'),
    ('lnx_alt_n',          ['-n', LNX_ALT, LNX], 'tree'),
    ('lnx_alt_casei_n',    ['-n', '-i', LNX_ALT, LNX], 'tree'),
    ('lnx_nolit_n',        ['-n', NOLIT5, LNX], 'tree'),
    ('lnx_unicode_n',      ['-n', 'αβγ|λ', LNX], 'tree'),
    ('lnx_count',          ['-c', 'PM_RESUME', LNX], 'tree'),
    ('lnx_list',           ['-l', 'PM_RESUME', LNX], 'tree'),
    ('lnx_quiet_absent',   ['-q', 'zqxwvjk_absent', LNX], 'tree'),
    ('lnx_dense_n',        ['-n', 'static', LNX], 'tree'),
    ('lnx_lit_j1',         ['-j1', '-n', 'PM_RESUME', LNX], 'tree'),
]


def run_once(cmd, stdin_path=None, capture=True):
    stdin = open(stdin_path, 'rb') if stdin_path else subprocess.DEVNULL
    try:
        p = subprocess.run(cmd, stdin=stdin, stdout=subprocess.PIPE if capture else subprocess.DEVNULL,
                           stderr=subprocess.PIPE)
    finally:
        if stdin_path: stdin.close()
    return p.returncode, p.stdout, p.stderr


def timed(cmd, stdin_path=None):
    """Spawn cmd with stdout->/dev/null, return (wall_s, user_s, sys_s, maxrss_kb, status)."""
    devnull = os.open('/dev/null', os.O_WRONLY)
    fin = os.open(stdin_path, os.O_RDONLY) if stdin_path else os.open('/dev/null', os.O_RDONLY)
    t0 = time.perf_counter()
    pid = os.posix_spawn(cmd[0], cmd, os.environ, file_actions=[
        (os.POSIX_SPAWN_DUP2, fin, 0), (os.POSIX_SPAWN_DUP2, devnull, 1)])
    _, status, ru = os.wait4(pid, 0)
    t1 = time.perf_counter()
    os.close(devnull); os.close(fin)
    return t1 - t0, ru.ru_utime, ru.ru_stime, ru.ru_maxrss, os.waitstatus_to_exitcode(status)


def gnu_time_rss(cmd, stdin_path=None):
    """Peak RSS (KiB) via GNU time: posix_spawn/vfork inherits the parent's hiwater mark."""
    with tempfile.NamedTemporaryFile('r', suffix='.time') as tf:
        run_once(['/usr/bin/time', '-o', tf.name, '-f', '%M'] + cmd, stdin_path, capture=False)
        return int(open(tf.name).read().strip().splitlines()[-1])


def strace_count(cmd, stdin_path=None):
    with tempfile.NamedTemporaryFile('r', suffix='.strace') as tf:
        full = ['strace', '-f', '-c', '-o', tf.name] + cmd
        run_once(full, stdin_path, capture=False)
        txt = open(tf.name).read()
    total = 0
    for line in txt.splitlines():
        parts = line.split()
        if parts and parts[-1] == 'total':
            # % time, seconds, usecs/call, calls, errors?, total
            nums = [p for p in parts[:-1]]
            try: total = int(nums[3]) if len(nums) >= 4 else int(nums[-1])
            except ValueError: pass
    return total, txt


def normalize(kind, out):
    if kind == 'tree':
        return b'\n'.join(sorted(out.splitlines()))
    return out


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument('--tool', action='append', default=[], help='name=path (zipgrep builds)')
    ap.add_argument('--corpus', help='corpus directory (default $ZG_CORPUS or /tmp/zipgrep-corpus)')
    ap.add_argument('--ref', default='rg', help='ripgrep executable: correctness reference')
    ap.add_argument('--time-ref', action='store_true', help='also time the reference')
    ap.add_argument('--runs', type=int, default=7)
    ap.add_argument('--filter', default='')
    ap.add_argument('--strace', action='store_true')
    ap.add_argument('--json', default='')
    ap.add_argument('--no-check', action='store_true')
    a = ap.parse_args()

    tools = [t.split('=', 1) for t in a.tool]
    a.ref = shutil.which(a.ref) or a.ref
    if a.time_ref:
        tools.append(['rg', a.ref])
    filt = [f for f in a.filter.split(',') if f]
    cases = [c for c in CASES if not filt or any(f in c[0] for f in filt)]
    results = {}
    failures = []
    hdr = f"{'case':22s}" + ''.join(f"{n:>30s}" for n, _ in tools)
    print(hdr + '   (median wall ms / user+sys CPU ms / peak RSS MiB' + (' / syscalls' if a.strace else '') + ')')
    for name, args, kind in cases:
        stdin_path = SUB if kind == 'stdin' else None
        def mk(path, tname):
            extra = ['--no-config'] if path == a.ref else []
            return [path] + extra + ['--color', 'never'] * (0 if '--color' in args else 1) + args
        res = {}
        ok = True
        if not a.no_check:
            rc_ref, out_ref, _ = run_once(mk(a.ref, 'rg'), stdin_path)
            ref_n = normalize(kind, out_ref)
            for tname, tpath in tools:
                rc, out, err = run_once(mk(tpath, tname), stdin_path)
                if rc != rc_ref or normalize(kind, out) != ref_n:
                    ok = False
                    failures.append((name, tname, rc, rc_ref, len(out), len(out_ref)))
                    print(f"  !! MISMATCH {name} {tname}: rc {rc} vs {rc_ref}, bytes {len(out)} vs {len(out_ref)}  err={err[:200]!r}")
        samples = {t: [] for t, _ in tools}
        for r in range(a.runs):
            order = list(tools); random.shuffle(order)
            for tname, tpath in order:
                samples[tname].append(timed(mk(tpath, tname), stdin_path))
        row = f"{name:22s}"
        for tname, tpath in tools:
            s = samples[tname]
            wall = statistics.median(x[0] for x in s) * 1e3
            cpu = statistics.median(x[1] + x[2] for x in s) * 1e3
            rss = gnu_time_rss(mk(tpath, tname), stdin_path) / 1024
            sc = None
            if a.strace:
                sc, _ = strace_count(mk(tpath, tname), stdin_path)
            res[tname] = dict(wall_ms=wall, wall_min_ms=min(x[0] for x in s) * 1e3, cpu_ms=cpu,
                              user_ms=statistics.median(x[1] for x in s) * 1e3,
                              sys_ms=statistics.median(x[2] for x in s) * 1e3,
                              rss_mib=rss, syscalls=sc, samples=[list(x) for x in s])
            u = res[tname]['user_ms']; sy = res[tname]['sys_ms']
            cell = f"{wall:7.1f}/{u:5.0f}+{sy:4.0f}/{rss:5.1f}" + (f"/{sc}" if sc is not None else '')
            row += f"{cell:>30s}"
        print(row + ('' if ok else '  MISMATCH'), flush=True)
        results[name] = dict(ok=ok, tools=res)
    if a.json:
        json.dump(dict(tools=tools, results=results, failures=failures), open(a.json, 'w'), indent=1)
    if failures:
        print(f"\n{len(failures)} correctness failures"); sys.exit(1)


if __name__ == '__main__':
    main()

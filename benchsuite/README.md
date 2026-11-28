# zipgrep Benchmark Suite

Comprehensive benchmark suite for comparing zipgrep (zg) against other grep tools.
Ported from [ripgrep's benchsuite](https://github.com/BurntSushi/ripgrep/tree/master/benchsuite).

## Quick Start

```bash
# Download test corpora (first time only, ~2GB)
./benchsuite/benchsuite --download

# Run all benchmarks
./benchsuite/benchsuite

# Run specific benchmarks
./benchsuite/benchsuite linux        # All Linux kernel benchmarks
./benchsuite/benchsuite subtitles    # All subtitles benchmarks
```

## Tools Compared

| Tool | Description |
|------|-------------|
| `zg` | zipgrep - the tool being benchmarked |
| `rg` | [ripgrep](https://github.com/BurntSushi/ripgrep) |

Additional tools (currently disabled in benchsuite, can be re-enabled):
- `grep` - GNU grep
- `ag` - [The Silver Searcher](https://github.com/ggreer/the_silver_searcher)
- `ugrep` - [ugrep](https://github.com/Genivia/ugrep)

## Available Benchmarks

### Linux Kernel Benchmarks

Search the Linux kernel source tree (~1.5GB, 70k+ files).

| Benchmark | Pattern | Description |
|-----------|---------|-------------|
| `linux_literal` | `PM_RESUME` | Basic literal string search |
| `linux_literal_casei` | `PM_RESUME` | Case-insensitive literal search |
| `linux_word` | `PM_RESUME` | Word boundary matching (`-w`) |
| `linux_re_suffix` | `[A-Z]+_RESUME` | Regex with literal suffix |
| `linux_alternates` | `ERR_SYS\|PME_TURN_OFF\|...` | Alternation pattern |
| `linux_alternates_casei` | (same) | Case-insensitive alternation |
| `linux_no_literal` | `\w{5}\s+\w{5}\s+...` | Complex regex (no literal optimization) |

### Subtitles Benchmarks

Search a large single text file (~450MB, English subtitles corpus).

| Benchmark | Pattern | Description |
|-----------|---------|-------------|
| `subtitles_literal` | `Sherlock Holmes` | Basic literal search |
| `subtitles_literal_casei` | `Sherlock Holmes` | Case-insensitive |
| `subtitles_word` | `Sherlock Holmes` | Word boundary matching |
| `subtitles_alternates` | `Sherlock Holmes\|John Watson\|...` | Alternation |
| `subtitles_no_literal` | `\w{5}\s+\w{5}\s+\w{5}` | Complex regex |

## Usage

```bash
# List all available benchmarks
./benchsuite/benchsuite --list

# Run all benchmarks (default: 10 runs, 3 warmup)
./benchsuite/benchsuite

# Run with custom iterations
./benchsuite/benchsuite --runs 5 --warmup 2

# Skip tools that aren't installed
./benchsuite/benchsuite --allow-missing

# Output raw CSV data
./benchsuite/benchsuite --raw > results.csv

# Use a custom corpus directory
./benchsuite/benchsuite --dir /path/to/corpora
```

## Viewing Results

Results are automatically saved to `benchsuite/runs/{date}/`:
- `{timestamp}_results.md` - Markdown tables (human-readable)
- `{timestamp}_results.csv` - CSV data (for analysis/graphing)

Example: `benchsuite/runs/2026-01-01/2026-01-01_14-30-45_results.md`

### Markdown Output Example

```markdown
## linux_literal

| Tool | Mean (ms) | Stddev | Min | Max |
|------|-----------|--------|-----|-----|
| zg   | 42.1      | 1.1    | 40  | 44  |
| rg   | 45.2      | 1.3    | 43  | 48  |
```

### CSV Output Example

```csv
benchmark,tool,mean_ms,stddev_ms,min_ms,max_ms,runs
linux_literal,zg,42.10,1.10,40.00,44.00,10
linux_literal,rg,45.20,1.30,43.00,48.00,10
```

## Test Corpora

Corpora are downloaded to `~/.cache/zipgrep-bench/` by default.

| Corpus | Size | Description |
|--------|------|-------------|
| `linux` | ~1.5GB | Linux kernel source (shallow clone) |
| `subtitles-en` | ~450MB | OpenSubtitles English corpus |

## Dependencies

- Python 3.6+
- `curl` - for downloading corpora
- `git` - for cloning Linux kernel
- `rg` - `brew install ripgrep`

## Comparison harness (README benchmarks)

`compare.py` produces the tables in the top-level README. For each case it
first requires identical output and exit status from every tool and ripgrep
(sorted lines for recursive searches, exact bytes otherwise), then times
randomized interleaved runs with output to `/dev/null`, reporting median wall
time, user/sys CPU, peak RSS (GNU `time`) and, with `--strace`, syscall counts.

Corpus layout (`--corpus DIR`, or `$ZG_CORPUS`):

| Path | Contents |
|------|----------|
| `linux/` | `git clone --depth 1 https://github.com/BurntSushi/linux.git` |
| `subtitles/en.512.txt` | first 512 MiB of OpenSubtitles 2018 `en.txt` (`head -c 536870912`) |
| `subtitles/en.128.txt` | first 128 MiB of the same |

```bash
python3 benchsuite/compare.py --corpus ~/corpus --tool zg=./zig-out/bin/zg \
  --ref /path/to/rg --time-ref --runs 9 --strace --json results.json
# Compare two zipgrep builds (ripgrep stays the correctness reference):
python3 benchsuite/compare.py --corpus ~/corpus --tool old=/path/zg-old \
  --tool new=./zig-out/bin/zg --ref /path/to/rg --filter lnx_,sub_lit
```

Requires GNU `time` (`/usr/bin/time`) and, for `--strace`, `strace`.

## Correctness-gated investigation harness

`investigate.py` is a separate, deterministic Python 3.9+ harness. It generates
32/256 MiB logs, Unicode and adversarial data, long lines, buffer-boundary cases,
binary/invalid-UTF-8 fixtures, and a 4,096-file ignored/nested tree. It exercises
literal and regex search, alternation sizes, case folding, words, count, quiet,
list, numbered/colored output, file-backed stdin, pipes, and 1/2/4/8 threads.
The `gap-` cases add unrelated 16/32/64-pattern sets, one-byte alternatives,
dense false candidates, Unicode folding on ASCII and multilingual inputs, and
anchor/whole-word controls. An optional real source tree supplements the synthetic inputs.

```bash
zig build -Doptimize=ReleaseFast -Dcpu=native
# Build a recent ripgrep checkout separately, using its locked dependencies:
# RUSTFLAGS='-C target-cpu=native' cargo build --locked --profile release-lto --features pcre2
mkdir -p /tmp/grep-results
python3 benchsuite/investigate.py \
  --rg /path/to/ripgrep/target/release-lto/rg \
  --source /path/to/source/tree --runs 9 \
  --output /tmp/grep-results/baseline.json
```

Before timing, the harness compares exit status and output (sorted records for
recursive output, exact bytes otherwise). That first execution also warms the
input. It randomizes tool order within each repetition, sends timed output to
`/dev/null`, and saves every sample, command, executable hash and fixture hash.
Mismatches, errors and known capability differences are not timed. It is a
warm-cache, compile-inclusive process benchmark, not a disk-throughput test or
an exhaustive compatibility suite. Pipe cases include a `cat` producer; the
reported interval measures consumer startup and completion after producer launch.
Synthetic log blocks repeat; use real corpora before generalizing their results.

Use `--source-no-ignore` to compare identical file scope in an unpacked archive
without `.git`: the tools' default ignore policies differ. Use `--filter` with
comma-separated case-name substrings to select workloads. The default corpus
directory is `/tmp/zipgrep-corpus`; `--root` selects a separate corpus directory.

For paired prototype comparisons, pass the unchanged zipgrep executable as
`--rg /path/to/baseline-zg --reference-zg`, and the prototype as `--zg`. In those
JSON files, the `rg` column means the baseline zipgrep, **not ripgrep**; consult
the saved executable paths. Require unit/integration tests as well as corpus
parity before considering an experimental optimization correct.

`resources.py` separately records five raw GNU `time` samples per workload,
including CPU time, peak RSS, faults and context switches. Its third executable
can be an experimental build with mmap page reclamation disabled, or use
`--baseline /path/to/old-zg` instead of `--noreclaim` for before/after measurements:

```bash
python3 benchsuite/resources.py --zg /path/to/zg --rg /path/to/rg \
  --noreclaim /path/to/experimental-zg \
  --output /tmp/grep-results/resources.json
```

RSS is not total system memory: file-backed pages can remain in the kernel page
cache after a process releases its mapping. For CPU profiles use software
`perf record -e cpu-clock`; for syscall counts use `strace -f -c`. Run profiling
separately from timing. Valgrind may require an `x86_64_v3`/`x86-64-v3` build when
the native compiler emits AVX-512. Zig's page/SMP allocators bypass malloc, so
use Massif's `--pages-as-heap=yes` rather than interpreting malloc-only results
as zero allocations. Page-allocation profiles and malloc-heap profiles are not
directly comparable byte totals.

For seeded semantic regression checks, including exact highlighted spans,
assertions, optional Unicode atoms, case folding, and malformed UTF-8:

```bash
python3 tests/regex_differential.py --zg ./zig-out/bin/zg \
  --rg /path/to/rg --output /tmp/grep-results/differential.json
```

By default every mismatch fails. Optional `--baseline /path/to/old-zg` classifies
identical old mismatches as pre-existing, still records them, and fails on new
mismatches. This is additional coverage, not a replacement for the Zig unit and
integration tests. The JSON records the comparison count and every mismatch;
use the default strict mode when validating an optimization.

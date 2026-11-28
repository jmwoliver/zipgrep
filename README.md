# zipgrep

A high-performance grep implementation written in Zig, inspired by [ripgrep](https://github.com/BurntSushi/ripgrep).

zipgrep recursively searches directories for a regex pattern while respecting `.gitignore` files, with colorized output and parallel file searching.

## Features

- **Fast literal search** using SIMD-accelerated byte matching
- **Multi-literal search** using packed SIMD fingerprints or Aho-Corasick
- **Lazy-DFA regex engine** over a UTF-8 byte NFA, with literal prefilters chosen from the pattern; an ordered Pike VM recovers colored match spans
- **Unicode-aware regexes** with scalar character classes, Unicode 16.0 Perl `\w`, and simple case folding
- **Word boundary matching** with exact Unicode semantics via `-w`
- **Parallel file searching** using a thread pool across multiple CPU cores
- **Inherited gitignore support** - applies repository and nested `.gitignore` rules
- **Glob file filtering** with `-g` flag for include/exclude patterns
- **NUL-based binary handling** with ripgrep-like recursive and explicit-file behavior
- **Colorized output** - file paths, line numbers, and matches are highlighted
- **Smart output formatting** - auto-detects TTY vs pipe for heading/color defaults
- **Bounded I/O memory** using rolling stream buffers or cache-sized, reclaimable mmap windows
- **Early termination** for `-q` and `-l`, including cross-worker cancellation
- **Small binary** - about 400 KB stripped, versus 3.8 MB for the ripgrep build used below

## Installation

### Homebrew (macOS)

```bash
brew install jmwoliver/tap/zipgrep
```

### Building from source

Requires [Zig](https://ziglang.org/) 0.16.0.

```bash
# Clone the repository
git clone https://github.com/jmwoliver/zipgrep.git
cd zipgrep

# Build release version
zig build -Doptimize=ReleaseFast

# Binary is at ./zig-out/bin/zg
```

### Running tests

```bash
zig build test
zig build test-integration -Doptimize=ReleaseFast
```

## Usage

```
zg [OPTIONS] PATTERN [PATH ...]
```

### Arguments

| Argument | Description |
|----------|-------------|
| `PATTERN` | The pattern to search for (literal string or regex) |
| `PATH` | Files or directories to search (default: current directory) |

### Options

| Option | Description |
|--------|-------------|
| `-h, --help` | Show help message |
| `-i, --ignore-case` | Case insensitive search |
| `-w, --word-regexp` | Match whole words only |
| `-n, --line-number` | Show line numbers (automatic for TTY output) |
| `-c, --count` | Only show count of matching lines per file |
| `-l, --files-with-matches` | Only show filenames containing matches |
| `-q, --quiet` | Suppress output and stop after the first match |
| `-g, --glob GLOB` | Include/exclude files or directories (supports `!` for negation) |
| `--no-ignore` | Don't respect `.gitignore` files |
| `--hidden` | Search hidden files and directories |
| `-j, --threads NUM` | Number of threads to use (default: CPU count, capped at 8) |
| `-d, --max-depth NUM` | Maximum directory depth to search |
| `--color MODE` | Color mode: `auto`, `always`, `never` (default: `auto`) |
| `--heading` | Group matches by file with headers (default for TTY) |
| `--no-heading` | Print `file:line:content` format (default for pipes) |

### Examples

```bash
# Search for "TODO" in current directory
zg TODO

# Search in specific directory
zg "function" src/

# Case-insensitive search
zg -i "error" logs/

# Word boundary matching (matches "test" but not "testing" or "contest")
zg -w "test" src/

# Count matches per file
zg -c "import" .

# List files containing matches
zg -l "TODO" .

# Force colored output (useful when piping)
zg --color always "pattern" | less -R

# Search with regex
zg "fn.*\(" src/       # Find function definitions
zg "[0-9]+" data/      # Find numbers
zg "foo|bar" .         # Find "foo" or "bar"

# File filtering with globs
zg "fn main" -g '*.zig'                  # Only search .zig files
zg "import" -g '*.zig' -g '!*_test.zig'  # Exclude test files
zg "TODO" -g '!vendor/'                  # Exclude vendor directory
zg "config" -g '*.json' -g '*.yaml'      # Search multiple file types

# Output format control
zg --heading "pattern" .      # Grouped output with file headers
zg --no-heading "pattern" .   # Flat file:line:content format

# Ignore gitignore and search everything
zg --no-ignore "secret" .

# Search hidden files
zg --hidden "config" .

# Limit search depth
zg -d 2 "config" .

# Control thread count
zg -j 1 "pattern" .    # Single-threaded (useful for debugging)
zg -j 8 "pattern" .    # Use 8 threads
```

## How It Works

### Sampled-Pair SIMD Fingerprinting

One key optimization is **two-byte fingerprinting**: sampling the input, choosing two selective bytes from a pattern, and searching for both at their required offsets simultaneously. This sharply reduces false positives compared with a single-byte filter (based on ripgrep's "packed pair" approach from the memchr crate).

```zig
// Instead of filtering on one byte, select two bytes from the pattern.
const first_vec: Vec = @splat(first_byte);
const second_vec: Vec = @splat(second_byte);

// Load both positions in one pass
const first_chunk: Vec = haystack[pos..][0..VECTOR_WIDTH].*;
const second_chunk: Vec = haystack[pos + offset..][0..VECTOR_WIDTH].*;

// Only positions where BOTH bytes match are candidates
const mask = @as(MaskType, @bitCast(first_chunk == first_vec)) &
             @as(MaskType, @bitCast(second_chunk == second_vec));
```

For case-insensitive search, this checks **4 byte combinations** per position (upper/lower × first/second).

### Architecture-Aware Vectorization

zipgrep selects its SIMD width at compile time from the target CPU:
- **AVX-512BW** (64 bytes) on x86_64 with AVX-512BW (e.g. Sapphire Rapids; ~20% faster literal scans than 32-byte vectors there)
- **AVX2** (32 bytes) on other x86_64 with AVX2 support
- **NEON** (16 bytes) on ARM64 (Apple Silicon, etc.)
- **Fallback** (16 bytes) on other architectures

### Packed and Aho-Corasick Multi-Pattern Search

Pure-literal alternations such as `ERR_SYS|PME_TURN_OFF|LINK_REQ_RST|CFG_BME_EVT` bypass the regex VM. Small sets use packed SIMD fingerprints (including Teddy-style filters); larger sets use Aho-Corasick:

- **O(n) search**: Single pass through input regardless of number of patterns
- **Dense transition tables**: Failure transitions are completed at construction, giving one table lookup per byte without runtime failure-link traversal
- **Automatic detection**: Pure-literal alternation patterns are routed to AC automaton
- **Leftmost-first matches**: Overlapping alternatives preserve source order at the same start
- **Selective skipping**: Shared first bytes, two-position byte ranges, or bucketed Teddy fingerprints skip impossible starts; dense candidates disable filtering and retain AC verification

### Literal Extraction & Scoring

Before applying regex matching, zipgrep extracts literal substrings for SIMD pre-filtering:

```zig
switch (info.position) {
    .prefix => // "hello.*" -> scan for "hello" first
    .suffix => // ".*_PLATFORM" -> scan for "_PLATFORM" first
    .inner =>  // "[a-z]+_FOO_[a-z]+" -> scan for "_FOO_" first
}
```

Structural analysis respects groups, alternatives, and optional repetitions, so a required suffix such as `z` in `(ab|a)*z` can be filtered without assuming that either branch is mandatory. Static scoring supplies an initial choice:
- Longer literals score higher (better filtering)
- Rare characters (`_`, `Q`, `X`, `Z`, digits) score higher than common letters (`e`, `t`, `a`, ` `)

For a single literal, the fingerprint byte pair is chosen from a sample of the input when searching one large source (an explicit file or stdin), and from a static frequency table for files found while walking a tree, where per-file sampling would cost more than it saves. Small literal sets use Teddy; each thread measures the two-byte fingerprint's candidate rate and adds a third fingerprint only when that pays off.

### Buffer-First Search

Instead of processing files line-by-line, zipgrep searches the entire buffer for the pattern first, then only processes lines that contain matches:

- **256 KiB rolling buffer**: One reusable buffer per worker; a short read ends a file on disk-backed filesystems (checked once per directory), saving a `read` per file
- **512 KiB mmap windows**: Explicit large files avoid copies; each window stays in L2 cache between the search and line-numbering passes, and processed pages are released via `MADV_DONTNEED` every 2 MiB
- **SIMD newline counting**: Uses vectorized `@popCount` for fast line number calculation
- **Complete-line retention**: Correctly handles matches and output across read boundaries, including arbitrarily long lines

### Regex Engine

Most modes only need to know which lines match (count, `-l`, `-q`, uncolored output). Those use a line engine in `src/linedfa.zig`, in the style of RE2 and Rust's `regex-automata`:
- **AST → UTF-8 byte NFA**: Classes are codepoint range sets (simple case folding applied before negation) compiled into sparse byte tries, so Unicode `\w` is one NFA state per byte position
- **Lazy DFA**: States are determinized on demand over byte equivalence classes, with premultiplied ids and one table load per byte; a bounded per-thread cache is cleared on overflow, falling back to the NFA engine if it thrashes
- **Line anchors and `-w`**: `^`/`$` are resolved at newlines; for existence, `-w P` is `(?:^|\W)P(?:$|\W)`
- **Prefilters**: The required literal set with the lowest estimated candidate rate drives memmem, case-folded memmem, Teddy or Aho-Corasick; only candidate lines are run through the DFA
- **Start-state acceleration**: When the bytes that leave the start state are rare, a two-shuffle SIMD byte-set scan (Hyperscan's "Truffle") skips ahead

Colored output needs exact spans. The Thompson/Pike engine in `src/regex.zig` recovers them with leftmost-first alternation and greedy quantifier semantics, and runs only on lines the line engine selected.

Supported syntax includes `.`, `*`, `+`, `?`, `{m}`, `{m,}`, `{m,n}`, grouping, alternation, `^`, `$`, Unicode literals and class ranges, negated classes, `\d`/`\D`, `\s`/`\S`, `\w`/`\W`, escaped metacharacters, and `\t`/`\r`. Search remains line-oriented, so patterns containing a literal newline or `\n` are rejected.

### Parallelism

zipgrep uses parallel directory traversal with work stealing:
- **Parallel traversal**: Each directory is listed once with `getdents64`; subdirectories are queued for stealing, then its files are searched through the open directory descriptor
- **Shared large directories**: A directory's file list can be claimed file-by-file by idle workers, so one large directory does not leave other cores idle
- **Safe work stealing**: Owner-LIFO/stealer-FIFO deques use synchronized claims so an owning work item can never be processed twice; idle workers sleep on a futex
- **Configurable**: Use `-j N` to control thread count (automatic mode uses up to 8 CPU cores)
- **Batched output**: Each file is emitted under one output lock; output to pipes and files is block buffered (terminals get each file immediately); explicit `-j 1` inputs retain command-line order

### File I/O Strategy

| Scenario | Strategy |
|----------|----------|
| Explicit regular file ≥1 MiB | mmap, processed in 512 KiB windows with page reclamation |
| Recursive/small file | `openat` relative to the directory, streamed through the worker's 256 KiB buffer |
| stdin | Streaming with a 256 KiB rolling buffer |
| Pathological long line | Rolling buffer grows only to the longest retained line |

## Benchmarks

Warm-cache medians of 9 runs (15 for `-c .`) comparing a `ReleaseFast` build (native CPU) with ripgrep 16.0.0 (`3e85c6c`, `--profile release-lto`, `-C target-cpu=native`) invoked with `--no-config`. Measured in November 2026 on a 4-vCPU Intel Xeon (Sapphire Rapids, AVX-512) KVM guest with 16 GB RAM, using both tools' default thread counts (4). Results are workload- and hardware-dependent; they are evidence for these corpora, not a claim that either tool wins universally.

Every case was first checked for identical output and exit status (sorted lines for recursive searches, exact bytes otherwise) before it was timed. Output goes to `/dev/null`. Reproduce with [`benchsuite/compare.py`](benchsuite/compare.py):

```bash
python3 benchsuite/compare.py --corpus /path/to/corpus --tool zg=./zig-out/bin/zg \
  --ref /path/to/rg --time-ref --runs 9 --strace
```

### 512 MiB English subtitle file

First 512 MiB of the OpenSubtitles 2018 English corpus (`*` = first 128 MiB).

| Mode and pattern | zg | rg | zg / rg |
|------------------|---:|---:|--------:|
| count `Sherlock Holmes` | 59.8 ms | 84.9 ms | **0.70** |
| count absent literal | 54.8 ms | 84.1 ms | **0.65** |
| quiet, absent literal | 54.5 ms | 83.9 ms | **0.65** |
| `-n Sherlock Holmes` | 71.8 ms | 130.4 ms | **0.55** |
| `-n -i Sherlock Holmes` | 94.2 ms | 172.2 ms | **0.55** |
| `-n -w Sherlock Holmes` | 70.8 ms | 133.1 ms | **0.53** |
| `-n` 5-name alternation | 112.7 ms | 163.4 ms | **0.69** |
| `-n -i` 5-name alternation | 144.9 ms | 248.0 ms | **0.58** |
| `-n '\w+\s+Holmes\s+\w+'` | 72.2 ms | 132.7 ms | **0.54** |
| `-n '\w{5}\s+\w{5}\s+\w{5}'`* | 310.3 ms | 317.5 ms | **0.98** |
| count `.` | 95.1 ms | 1052.0 ms | **0.09** |
| count `-i Шерлок` | 88.7 ms | 116.3 ms | **0.76** |
| `-n the` (3.5M matching lines) | 425.8 ms | 768.0 ms | **0.55** |
| `-n --color always the`* | 172.6 ms | 411.2 ms | **0.42** |
| stdin count `Sherlock Holmes` | 88.1 ms | 95.9 ms | **0.92** |

### Linux source tree (79K files, 1.3 GB searched)

Shallow clone of the Linux kernel; both tools respect its `.gitignore` files.

| Mode and pattern | zg | rg | zg / rg |
|------------------|---:|---:|--------:|
| `-n PM_RESUME` | 136.1 ms | 182.5 ms | **0.75** |
| `-n -i PM_RESUME` | 145.7 ms | 200.6 ms | **0.73** |
| `-n -w PM_RESUME` | 131.1 ms | 182.8 ms | **0.72** |
| `-n '[A-Z]+_RESUME'` | 133.2 ms | 184.6 ms | **0.72** |
| `-n` 4-literal alternation | 157.4 ms | 205.0 ms | **0.77** |
| `-n -i` 4-literal alternation | 156.3 ms | 254.0 ms | **0.62** |
| `-n` five `\w{5}` words (no literal) | 814.2 ms | 875.6 ms | **0.93** |
| `-n 'αβγ\|λ'` | 118.6 ms | 188.1 ms | **0.63** |
| `-c PM_RESUME` | 142.1 ms | 177.7 ms | **0.80** |
| `-l PM_RESUME` | 131.0 ms | 178.5 ms | **0.73** |
| `-q`, absent literal | 121.1 ms | 174.6 ms | **0.69** |
| `-n static` (dense output) | 161.8 ms | 226.7 ms | **0.71** |
| `-j1 -n PM_RESUME` | 459.3 ms | 646.3 ms | **0.71** |

On this tree the kernel work of opening and reading the files is most of the cost. A minimal C program that only opens, reads and closes the same files needs about 0.34 s of system CPU, and zg uses about 0.36 s.

### Peak resident memory and system calls

Peak RSS from GNU `time`; system calls from `strace -f -c`.

| Workload | zg RSS | rg RSS | zg syscalls | rg syscalls |
|----------|-------:|-------:|------------:|------------:|
| 512 MiB explicit-file count | 3.2 MiB | 517 MiB | 283 | 124 |
| 512 MiB stdin count | 0.9 MiB | 5.3 MiB | 2,074 | 8,311 |
| 512 MiB dense output (`-n the`) | 3.3 MiB | 517 MiB | 3,386 | 46,720 |
| 2 MiB single long line | 2.6 MiB | 7.2 MiB | – | – |
| Linux tree, `-n PM_RESUME` | 3.3 MiB | 8.1 MiB | 269,778 | 433,748 |
| Linux tree, `\w{5}` regex | 7.9 MiB | 14.0 MiB | 269,842 | 434,363 |

RSS includes resident file-backed pages of mapped inputs, which is why rg's explicit-file figure is close to the file size. zg releases mapped pages every 2 MiB, which costs a few hundred `madvise` calls per 512 MiB file.

## Project Structure

```
zipgrep/
├── build.zig             # Build configuration
├── build.zig.zon         # Package manifest
├── src/
│   ├── main.zig          # CLI entry point and argument parsing
│   ├── simd.zig          # SIMD byte/substring/byte-set search (packed pairs, Teddy, Truffle)
│   ├── linedfa.zig       # Lazy-DFA line engine: parser, UTF-8 byte NFA, prefilters
│   ├── regex.zig         # Thompson/Pike NFA regex engine (match spans)
│   ├── literal.zig       # Literal extraction and alternation detection
│   ├── aho_corasick.zig  # Aho-Corasick multi-pattern search
│   ├── matcher.zig       # Pattern matching coordinator
│   ├── walker.zig        # Search roots and ancestor ignore files
│   ├── parallel_walker.zig # Parallel directory traversal with work stealing
│   ├── reader.zig        # Streaming file I/O with buffer-first search
│   ├── gitignore.zig     # Gitignore and glob pattern parsing
│   ├── output.zig        # Colorized output formatting
│   ├── deque.zig         # Double-ended queue for work distribution
│   ├── sys.zig           # Raw-syscall OS layer (libc on non-Linux targets)
│   └── unicode_*.zig     # Unicode Perl-word and simple case-fold tables
├── tests/                # Integration tests
└── benchsuite/           # Benchmark suite and correctness-gated comparison harness
```

## Comparison with ripgrep

### Feature Matrix

This comparison targets ripgrep 15.2.0. Ripgrep uses its Rust finite-automata regex engine by default; look-around, backreferences, and other PCRE2-only constructs require a build with PCRE2 and the `-P`/`--pcre2` flag.

| Feature | zipgrep | ripgrep 15.2.0 |
|---------|---------|----------------|
| Performance | Faster in every reported warm-cache workload above (one tie) | Workload dependent |
| Regex engine | Custom lazy DFA for line selection; Thompson/Pike NFA for match spans | Rust regex automata by default; optional PCRE2 via `-P` |
| Counted repetition | ✓ `{m}`, `{m,}`, `{m,n}`; subject to a 256-state NFA limit | ✓ |
| Lazy quantifiers and captures | ✗ | ✓ in the default engine |
| Look-around and pattern backreferences | ✗ | ✓ with `-P`; not supported by the default engine |
| Unicode scalars | ✓ literals, `.`, bracket literals/ranges, and simple case folding | ✓ |
| Unicode classes | Unicode 16.0 `\w`; ASCII `\d` and `\s`; no `\p{...}` | Broad Unicode classes, properties, scripts, and case folding |
| Word matching | ✓ Unicode-aware `-w`; no `\b` syntax | ✓ `-w` and Unicode `\b` |
| File glob filtering | ✓ basic `-g` include/exclude patterns | ✓ `-g`, file types, and richer traversal controls |
| Ignore sources | Repository and nested `.gitignore` | `.gitignore`, `.ignore`, `.rgignore`, Git excludes, global excludes, and explicit ignore files |
| Binary handling | NUL-based; recursive and explicit-file modes; no binary controls and stdin differs | NUL-based with explicit/implicit policies, `--binary`, and `-a/--text` |
| Context lines (`-A`/`-B`/`-C`) | ✗ | ✓ |
| Multiline matching | ✗ | ✓ with `-U`; dot-all is configured separately |
| Compressed streams | ✗ | ✓ gzip, bzip2, xz, LZ4, LZMA, Brotli, and Zstd via external helpers |
| JSON output | ✗ | ✓ |
| Output replacement | ✗ | ✓; changes output, not files |
| Encoding/transcoding | ✗ raw bytes plus UTF-8-aware regex paths | ✓ BOM detection and `--encoding` |
| Binary size | About 400 KB stripped | About 3.8 MB (ripgrep 16.0.0, stripped release-lto build used in the benchmarks) |

### What zipgrep Supports

zipgrep is a good fit for fast line-oriented searching when its smaller CLI and regex surface are sufficient:

```bash
# Simple literal searches in your project
zg "TODO" src/
zg "console.log" .
zg "import React" components/

# Case-insensitive literal searches
zg -i "error" logs/

# Word boundary matching
zg -w "test" src/          # Matches "test" but not "testing"
zg -w "main" .             # Find exact "main" word

# Basic regex patterns
zg "fn.*\(" src/           # Function definitions
zg "[0-9]+" data.txt       # Numbers
zg "foo|bar" .             # Alternation
zg "test_.*.zig" src/      # Wildcards

# Shorthand classes and counted repetition
zg '\d{3}-\d{4}' data.txt   # ASCII digits
zg '\w{2,8}' names.txt      # Unicode Perl word characters

# Unicode literals, ranges, case folding, and word matching
zg '[α-ω]+' text.txt
zg -i 'école' text.txt
zg -w 'cache' text.txt

# File filtering
zg "TODO" -g '*.py'        # Only Python files
zg "import" -g '!vendor/'  # Exclude vendor directory

# Counting matches
zg -c "TODO" .

# Finding files with matches
zg -l "FIXME" .
```

### When to Use ripgrep Instead

Use ripgrep when a search needs features outside zipgrep's intentionally smaller surface:

```bash
# Unicode properties and Unicode semantics for \d and \s
rg '\p{Greek}+' .
rg '\d+' .                   # Includes non-ASCII decimal digits

# Word-boundary assertions, lazy quantifiers, captures, and inline flags
rg '\bword\b' .
rg '".*?"' .
rg '(?P<name>\w+)' .
rg '(?i:error)' .

# Look-around and pattern backreferences require PCRE2
rg -P '(?<=\$)\d+' .
rg -P '(\w+)\s+\1' .

# Cross-line matching; -U permits newlines and (?s:...) makes dot match them
rg -U '(?s:start.*?end)' .

# Context, structured output, and output replacement
rg -A 3 -B 2 'error' .
rg --json 'pattern' .
rg 'old' --replace 'new' .

# Search supported compressed streams
rg -z 'pattern' file.gz

# Control binary policy or emit binary bytes as text
rg --binary 'pattern' binary.exe
rg -a 'pattern' binary.exe

# Multiple patterns, pattern files, fixed strings, types, and encodings
rg -e 'TODO' -e 'FIXME' .
rg -f patterns.txt .
rg -F 'literal.*text' .
rg -tpy 'import' .
rg --encoding utf-16le 'name' data.txt
```

Despite the historical name of ripgrep's `-z/--search-zip` flag, it searches supported compressed streams; it does not traverse members of ZIP or tar archives.

### Quick Reference: Regex Support

| Pattern | zipgrep | ripgrep | Example |
|---------|--------|---------|---------|
| Literal text | ✓ | ✓ | `hello` |
| Any Unicode scalar except newline | ✓ `.` | ✓ | `h.llo` → hello, hallo |
| Zero or more | ✓ `*` | ✓ | `ab*c` → ac, abc, abbc |
| One or more | ✓ `+` | ✓ | `ab+c` → abc, abbc |
| Optional | ✓ `?` | ✓ | `colou?r` → color, colour |
| Counted repetition | ✓, bounded by NFA size | ✓ | `a{2,4}` |
| Alternation | ✓ <code>&#124;</code> | ✓ | <code>cat&#124;dog</code> |
| Plain grouping | ✓, no captures exposed | ✓, capturing | <code>(cat&#124;dog)+</code> |
| Character class | ✓ `[abc]` | ✓ | `[aeiou]` |
| Negated class | ✓ `[^abc]` | ✓ | `[^0-9]` |
| Unicode literal/range | ✓ | ✓ | `[α-ω]+` |
| Tab/carriage-return escapes | ✓ `\t`/`\r` | ✓ | `key\tvalue` |
| Newline escape/cross-line match | ✗ | ✓ with `-U` | `line1\nline2` |
| Whole-word mode | ✓ Unicode-aware `-w` | ✓ `-w` | `zg -w "word"` |
| Word-boundary assertion | ✗ | ✓ `\b` | `\bword\b` |
| Digit | ✓ ASCII `\d` | ✓ Unicode `\d` | `\d+` |
| Word char | ✓ Unicode 16.0 `\w` | ✓ Unicode `\w` | `\w+` |
| Whitespace | ✓ ASCII `\s` | ✓ Unicode `\s` | `\s+` |
| Non-greedy | ✗ | ✓ `*?` `+?` | `".*?"` |
| Captures/named groups | ✗ | ✓ | `(?P<word>\w+)` |
| Inline flags | ✗ | ✓ | `(?i:error)` |
| Lookahead | ✗ | ✓ with `-P` | `foo(?=bar)` |
| Lookbehind | ✗ | ✓ with `-P` | `(?<=\$)\d+` |
| Pattern backreference | ✗ | ✓ with `-P` | `(\w+)\s+\1` |
| Unicode classes | ✗ | ✓ `\p{L}` | `\p{Greek}` |

## Why Zig?

zipgrep demonstrates several Zig advantages for systems programming:

1. **Explicit SIMD** - `@Vector` provides portable SIMD without relying on autovectorization
2. **No hidden allocations** - All memory allocation is explicit and controllable
3. **No garbage collector** - Predictable performance with zero GC pauses
4. **Compile-time execution** - `comptime` enables zero-cost abstractions
5. **Small binaries** - No runtime overhead

## Areas of Improvement

- [ ] Unicode properties/scripts, Unicode `\d`/`\s`, `\b`, and Unicode/byte mode controls
- [ ] Lazy quantifiers, captures, named/non-capturing groups, inline flags, look-around, and backreferences
- [ ] Multiline matching
- [ ] Context lines (`-A`, `-B`, `-C` flags)
- [ ] JSON output format
- [ ] Replace mode (`--replace`)
- [ ] Compressed stream search (`.gz`, `.bz2`, `.xz`, `.zst`, etc.)
- [ ] Binary stdin parity and `--binary`/`-a` controls
- [ ] `.ignore`, `.rgignore`, Git exclude files, richer gitignore semantics, file types, and symlink controls
- [ ] Multiple/pattern-file/fixed-string input, encoding support, stable sorting, and machine-oriented output controls
- [x] A reproducible benchmark harness covering the published timing and RSS scenarios (`benchsuite/compare.py`)

## License

MIT License - see LICENSE file for details.

## Acknowledgments

- [ripgrep](https://github.com/BurntSushi/ripgrep) by Andrew Gallant - the gold standard for grep tools
- [BurntSushi's blog post](https://blog.burntsushi.net/ripgrep/) explaining ripgrep's design decisions

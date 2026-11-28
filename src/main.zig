const std = @import("std");
const reader = @import("reader.zig");
const regex = @import("regex.zig");
const walker = @import("walker.zig");
const gitignore = @import("gitignore.zig");
const output = @import("output.zig");
const matcher = @import("matcher.zig");
const sys = @import("sys.zig");

/// Formatted write to stderr without std.Io (keeps its vtable out of the binary).
pub fn eprint(comptime fmt: []const u8, args: anytype) void {
    var buf: [4096]u8 = undefined;
    const msg = std.fmt.bufPrint(&buf, fmt, args) catch buf[0..];
    sys.writeAll(sys.stderr, msg) catch {};
}

/// Print panic messages without stack-trace machinery (DWARF parsing,
/// unwinding and section decompression add ~150 KiB of code).
pub const panic = struct {
    pub fn call(msg: []const u8, ra: ?usize) noreturn {
        @branchHint(.cold);
        _ = ra;
        sys.writeAll(sys.stderr, "zg: panic: ") catch {};
        sys.writeAll(sys.stderr, msg) catch {};
        sys.writeAll(sys.stderr, "\n") catch {};
        @trap();
    }
    pub fn sentinelMismatch(expected: anytype, found: @TypeOf(expected)) noreturn {
        _ = found;
        call("sentinel mismatch", null);
    }
    pub fn unwrapError(err: anyerror) noreturn {
        _ = &err;
        call("attempt to unwrap error", null);
    }
    pub fn outOfBounds(index: usize, len: usize) noreturn {
        _ = index;
        _ = len;
        call("index out of bounds", null);
    }
    pub fn startGreaterThanEnd(start: usize, end: usize) noreturn {
        _ = start;
        _ = end;
        call("start index is larger than end index", null);
    }
    pub fn inactiveUnionField(active: anytype, accessed: @TypeOf(active)) noreturn {
        _ = accessed;
        call("access of inactive union field", null);
    }
    pub fn sliceCastLenRemainder(src_len: usize) noreturn {
        _ = src_len;
        call("slice length does not divide exactly into destination elements", null);
    }
    pub fn reachedUnreachable() noreturn {
        call("reached unreachable code", null);
    }
    pub fn unwrapNull() noreturn {
        call("attempt to use null value", null);
    }
    pub fn castToNull() noreturn {
        call("cast causes pointer to be null", null);
    }
    pub fn incorrectAlignment() noreturn {
        call("incorrect alignment", null);
    }
    pub fn invalidErrorCode() noreturn {
        call("invalid error code", null);
    }
    pub fn integerOutOfBounds() noreturn {
        call("integer does not fit in destination type", null);
    }
    pub fn integerOverflow() noreturn {
        call("integer overflow", null);
    }
    pub fn shlOverflow() noreturn {
        call("left shift overflowed bits", null);
    }
    pub fn shrOverflow() noreturn {
        call("right shift overflowed bits", null);
    }
    pub fn divideByZero() noreturn {
        call("division by zero", null);
    }
    pub fn exactDivisionRemainder() noreturn {
        call("exact division produced remainder", null);
    }
    pub fn integerPartOutOfBounds() noreturn {
        call("integer part of floating point value out of bounds", null);
    }
    pub fn corruptSwitch() noreturn {
        call("switch on corrupt value", null);
    }
    pub fn shiftRhsTooBig() noreturn {
        call("shift amount is greater than the type size", null);
    }
    pub fn invalidEnumValue() noreturn {
        call("invalid enum value", null);
    }
    pub fn forLenMismatch() noreturn {
        call("for loop over objects with non-equal lengths", null);
    }
    pub fn copyLenMismatch() noreturn {
        call("source and destination arguments have non-equal lengths", null);
    }
    pub fn memcpyAlias() noreturn {
        call("@memcpy arguments alias", null);
    }
    pub fn noreturnReturned() noreturn {
        call("'noreturn' function returned", null);
    }
};
pub const std_options: std.Options = .{
    .enable_segfault_handler = false,
    .allow_stack_tracing = false,
};

pub const ColorMode = enum { auto, always, never };
pub const HeadingMode = enum { auto, always, never };

pub const GlobPattern = struct {
    pattern: []const u8,
    negated: bool,
};

pub const Config = struct {
    pattern: []const u8,
    paths: []const []const u8,
    ignore_case: bool = false,
    line_number: ?bool = null, // null = auto (true for TTY, false for pipe)
    count_only: bool = false,
    files_with_matches: bool = false,
    quiet: bool = false,
    no_ignore: bool = false,
    hidden: bool = false,
    word_boundary: bool = false,
    max_depth: ?usize = null,
    num_threads: ?usize = null,
    color: ColorMode = .auto,
    heading: HeadingMode = .auto,
    glob_patterns: []const GlobPattern = &.{},
    /// True if searching a single file or stdin (computed once to avoid repeated stat calls)
    is_single_source: bool = false,
    /// True if searching only stdin (paths == ["-"])
    is_stdin_only: bool = false,

    pub fn getNumThreads(self: Config) usize {
        if (self.num_threads) |n| if (n != 0) return n;
        // Default to number of CPUs, but cap at 8 to avoid syscall overhead
        // from excessive thread wake/sleep cycles on high core count systems
        const cpus = std.Thread.getCpuCount() catch 4;
        return @min(cpus, 8);
    }

    /// Get effective line_number setting (auto = TTY dependent, matches ripgrep)
    /// Show line numbers in auto mode when stdout is TTY, unless searching stdin only
    pub fn showLineNumbers(self: Config, stdout_is_tty: bool) bool {
        if (self.line_number) |explicit| return explicit;
        // Auto mode: show line numbers for TTY output unless stdin-only search
        // This matches ripgrep behavior: is_terminal_stdout && !paths.is_only_stdin()
        return stdout_is_tty and !self.is_stdin_only;
    }
};

pub fn main(init: std.process.Init.Minimal) void {
    const exit_code = mainResult(init.args);
    if (exit_code != 0) std.process.exit(exit_code);
}

fn mainResult(process_args: std.process.Args) u8 {
    // Use page allocator backing an arena for fast bulk allocations
    // Arena is much faster than GeneralPurposeAllocator for our use case
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const config = parseArgs(allocator, process_args) catch |err| {
        if (err == error.HelpRequested) {
            return 0;
        }
        eprint("zg: {s}\n", .{@errorName(err)});
        return 2;
    };

    const matched = run(allocator, config) catch |err| {
        if (err == error.BrokenPipe) return 0;
        eprint("zg: {s}\n", .{@errorName(err)});
        return 2;
    };
    return if (matched) 0 else 1;
}

fn parseArgs(allocator: std.mem.Allocator, process_args: std.process.Args) !Config {
    var args = try process_args.iterateAllocator(allocator);
    defer args.deinit();

    // Skip program name
    _ = args.skip();

    // Collect all args into a slice
    var args_list: std.ArrayListUnmanaged([]const u8) = .empty;
    defer args_list.deinit(allocator);

    while (args.next()) |arg| {
        try args_list.append(allocator, arg);
    }

    return parseArgsFromSlice(allocator, args_list.items);
}

const short_flag_names: [256][2]u8 = blk: {
    var table: [256][2]u8 = undefined;
    for (&table, 0..) |*entry, c| entry.* = .{ '-', @intCast(c) };
    break :blk table;
};

fn shortTakesValue(c: u8) bool {
    return c == 'j' or c == 'd' or c == 'g';
}

fn longTakesValue(name: []const u8) bool {
    const names = [_][]const u8{ "--threads", "--max-depth", "--color", "--glob" };
    for (names) |n| if (std.mem.eql(u8, name, n)) return true;
    return false;
}

/// Rewrite ripgrep-style compact forms into one flag per argument:
/// `-in` -> `-i -n`, `-j4` -> `-j 4`, `--threads=4` -> `--threads 4`.
/// Values of value-taking flags and everything after `--` are left verbatim.
fn normalizeArgs(allocator: std.mem.Allocator, args: []const []const u8) ![]const []const u8 {
    var out: std.ArrayListUnmanaged([]const u8) = .empty;
    errdefer out.deinit(allocator);
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "--")) {
            try out.appendSlice(allocator, args[i..]);
            break;
        }
        if (std.mem.startsWith(u8, arg, "--")) {
            if (std.mem.indexOfScalar(u8, arg, '=')) |eq| {
                try out.append(allocator, arg[0..eq]);
                try out.append(allocator, arg[eq + 1 ..]);
            } else {
                try out.append(allocator, arg);
                if (longTakesValue(arg) and i + 1 < args.len) {
                    i += 1;
                    try out.append(allocator, args[i]);
                }
            }
            continue;
        }
        if (arg.len < 2 or arg[0] != '-') {
            try out.append(allocator, arg);
            continue;
        }
        // Short flag (cluster).
        var k: usize = 1;
        while (k < arg.len) : (k += 1) {
            const c = arg[k];
            try out.append(allocator, &short_flag_names[c]);
            if (shortTakesValue(c)) {
                if (k + 1 < arg.len) {
                    try out.append(allocator, arg[k + 1 ..]);
                } else if (i + 1 < args.len) {
                    i += 1;
                    try out.append(allocator, args[i]);
                }
                break;
            }
        }
    }
    return out.toOwnedSlice(allocator);
}

/// Parse arguments from a slice of strings (testable version)
pub fn parseArgsFromSlice(allocator: std.mem.Allocator, raw_args: []const []const u8) !Config {
    const args = try normalizeArgs(allocator, raw_args);
    defer allocator.free(args);
    var pattern: ?[]const u8 = null;
    var paths: std.ArrayListUnmanaged([]const u8) = .empty;
    defer paths.deinit(allocator);
    var glob_patterns: std.ArrayListUnmanaged(GlobPattern) = .empty;
    defer glob_patterns.deinit(allocator);

    var config = Config{
        .pattern = undefined,
        .paths = undefined,
    };

    var i: usize = 0;
    var options_done = false;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (!options_done and std.mem.eql(u8, arg, "--")) {
            options_done = true;
        } else if (!options_done and std.mem.startsWith(u8, arg, "-") and !std.mem.eql(u8, arg, "-")) {
            // Flag argument (but "-" alone means stdin, not a flag)
            if (std.mem.eql(u8, arg, "-h") or std.mem.eql(u8, arg, "--help")) {
                printHelp();
                return error.HelpRequested;
            } else if (std.mem.eql(u8, arg, "-i") or std.mem.eql(u8, arg, "--ignore-case")) {
                config.ignore_case = true;
            } else if (std.mem.eql(u8, arg, "-n") or std.mem.eql(u8, arg, "--line-number")) {
                config.line_number = true;
            } else if (std.mem.eql(u8, arg, "-c") or std.mem.eql(u8, arg, "--count")) {
                config.count_only = true;
            } else if (std.mem.eql(u8, arg, "-l") or std.mem.eql(u8, arg, "--files-with-matches")) {
                config.files_with_matches = true;
            } else if (std.mem.eql(u8, arg, "-q") or std.mem.eql(u8, arg, "--quiet")) {
                config.quiet = true;
            } else if (std.mem.eql(u8, arg, "--no-ignore")) {
                config.no_ignore = true;
            } else if (std.mem.eql(u8, arg, "--hidden")) {
                config.hidden = true;
            } else if (std.mem.eql(u8, arg, "-w") or std.mem.eql(u8, arg, "--word-regexp")) {
                config.word_boundary = true;
            } else if (std.mem.eql(u8, arg, "-j") or std.mem.eql(u8, arg, "--threads")) {
                i += 1;
                if (i < args.len) {
                    config.num_threads = std.fmt.parseInt(usize, args[i], 10) catch {
                        return error.InvalidArgument;
                    };
                }
            } else if (std.mem.eql(u8, arg, "-d") or std.mem.eql(u8, arg, "--max-depth")) {
                i += 1;
                if (i < args.len) {
                    config.max_depth = std.fmt.parseInt(usize, args[i], 10) catch {
                        return error.InvalidArgument;
                    };
                }
            } else if (std.mem.eql(u8, arg, "--color")) {
                i += 1;
                if (i < args.len) {
                    const color_str = args[i];
                    if (std.mem.eql(u8, color_str, "always")) {
                        config.color = .always;
                    } else if (std.mem.eql(u8, color_str, "never")) {
                        config.color = .never;
                    } else if (std.mem.eql(u8, color_str, "auto")) {
                        config.color = .auto;
                    } else {
                        return error.InvalidArgument;
                    }
                }
            } else if (std.mem.eql(u8, arg, "--heading")) {
                config.heading = .always;
            } else if (std.mem.eql(u8, arg, "--no-heading")) {
                config.heading = .never;
            } else if (std.mem.eql(u8, arg, "-g") or std.mem.eql(u8, arg, "--glob")) {
                i += 1;
                if (i < args.len) {
                    const glob_arg = args[i];
                    // Check for negation prefix (! or \! from shell escaping)
                    if (glob_arg.len > 0 and glob_arg[0] == '!') {
                        try glob_patterns.append(allocator, .{
                            .pattern = glob_arg[1..],
                            .negated = true,
                        });
                    } else if (glob_arg.len > 1 and glob_arg[0] == '\\' and glob_arg[1] == '!') {
                        // Handle shell-escaped \! as negation
                        try glob_patterns.append(allocator, .{
                            .pattern = glob_arg[2..],
                            .negated = true,
                        });
                    } else {
                        try glob_patterns.append(allocator, .{
                            .pattern = glob_arg,
                            .negated = false,
                        });
                    }
                }
            } else {
                return error.InvalidArgument;
            }
        } else {
            if (pattern == null) {
                pattern = arg;
            } else {
                try paths.append(allocator, arg);
            }
        }
    }

    if (pattern == null) {
        return error.InvalidArgument;
    }

    config.pattern = pattern.?;

    if (paths.items.len == 0) {
        // Auto-detect: if stdin is piped (not TTY), read from stdin; otherwise search current directory
        if (!sys.isatty(sys.stdin)) {
            try paths.append(allocator, "-"); // stdin mode
        } else {
            try paths.append(allocator, "."); // current directory
        }
    }

    config.paths = try paths.toOwnedSlice(allocator);
    config.glob_patterns = try glob_patterns.toOwnedSlice(allocator);

    // Compute is_stdin_only (for line number auto-detection, matches ripgrep)
    config.is_stdin_only = config.paths.len == 1 and std.mem.eql(u8, config.paths[0], "-");

    // Compute is_single_source once (avoid repeated stat calls in output formatting)
    config.is_single_source = config.paths.len == 1 and blk: {
        if (std.mem.eql(u8, config.paths[0], "-")) break :blk true;
        const path = config.paths[0];
        var zbuf: [std.fs.max_path_bytes + 1]u8 = undefined;
        if (path.len > std.fs.max_path_bytes) break :blk true;
        @memcpy(zbuf[0..path.len], path);
        zbuf[path.len] = 0;
        const stat = sys.statAt(sys.cwd, @ptrCast(&zbuf), false) catch break :blk true;
        break :blk stat.kind != .directory;
    };

    return config;
}

fn printHelp() void {
    const help =
        \\zipgrep - A fast grep implementation in Zig
        \\
        \\USAGE:
        \\    zg [OPTIONS] PATTERN [PATH ...]
        \\
        \\ARGS:
        \\    PATTERN    The pattern to search for (literal or regex)
        \\    PATH       Files or directories to search (default: current directory)
        \\               Use '-' to read from standard input
        \\
        \\OPTIONS:
        \\    -h, --help              Show this help message
        \\    -i, --ignore-case       Case insensitive search
        \\    -n, --line-number       Show line numbers (default: on for TTY, off for pipes)
        \\    -c, --count             Only show count of matching lines
        \\    -l, --files-with-matches Only show filenames with matches
        \\    -q, --quiet             Do not print matches; stop after the first match
        \\    -w, --word-regexp       Only match whole words
        \\    -g, --glob GLOB         Include/exclude files or directories (! prefix to exclude)
        \\    --no-ignore             Don't respect .gitignore files
        \\    --hidden                Search hidden files and directories
        \\    -j, --threads NUM       Number of threads to use
        \\    -d, --max-depth NUM     Maximum directory depth to search
        \\    --color MODE            Color mode: auto, always, never (default: auto)
        \\    --heading               Group matches by file with headers (default for TTY)
        \\    --no-heading            Print file:line:content format (default for pipes)
        \\
        \\STDIN:
        \\    When no paths are specified and input is piped, zg reads from stdin.
        \\    Use '-' explicitly to read stdin alongside files: zg PATTERN - file.txt
        \\
        \\EXAMPLES:
        \\    zg "TODO" src/
        \\    zg -i "error" *.log
        \\    zg "fn\s+\w+" --no-ignore .
        \\    zg "fn main" -g '*.zig'
        \\    zg "import" -g '*.zig' -g '!*_test.zig'
        \\    zg "TODO" -g '!vendor/'
        \\    cat file.txt | zg "pattern"
        \\    echo "hello world" | zg -n "hello"
        \\    zg "pattern" - src/
        \\
    ;
    sys.writeAll(sys.stderr, help) catch {};
}

fn run(allocator: std.mem.Allocator, config: Config) !bool {
    // With arena allocator, no need to free individual allocations
    // The arena handles bulk deallocation at the end

    const stdout = sys.stdout;

    // Create the pattern matcher
    // Quiet searches often stop at the first line: retain the cheap Unicode
    // alternation fallback rather than compiling an additional count/end DFA.
    var pattern_matcher = try matcher.Matcher.initWithOptions(allocator, config.pattern, config.ignore_case, config.word_boundary, .{ .unicode_alternation_dfa = !config.quiet });
    defer pattern_matcher.deinit();

    // Create gitignore matcher if needed
    var ignore_matcher: ?gitignore.GitignoreMatcher = null;
    if (!config.no_ignore) {
        ignore_matcher = gitignore.GitignoreMatcher.init(allocator);
    }
    defer if (ignore_matcher) |*im| im.deinit();

    // Create output handler
    var out = output.Output.init(stdout, config);

    // Create and run the parallel walker
    var w = try walker.Walker.init(
        allocator,
        config,
        &pattern_matcher,
        if (ignore_matcher) |*im| im else null,
        &out,
    );
    defer w.deinit();

    // Flush block-buffered output even if some files failed.
    const walked = w.walk();
    const flushed = out.finish();
    try walked;
    try flushed;
    return out.hasMatches();
}

test "parseArgs pattern only" {
    const allocator = std.testing.allocator;
    const args = [_][]const u8{"searchterm"};

    const config = try parseArgsFromSlice(allocator, &args);
    defer allocator.free(config.paths);

    try std.testing.expectEqualStrings("searchterm", config.pattern);
    try std.testing.expectEqual(@as(usize, 1), config.paths.len);
    // Default path is "." (TTY) or "-" (piped stdin) depending on how test is run
    const valid_default = std.mem.eql(u8, config.paths[0], ".") or std.mem.eql(u8, config.paths[0], "-");
    try std.testing.expect(valid_default);
}

test "parseArgs pattern and path" {
    const allocator = std.testing.allocator;
    const args = [_][]const u8{ "pattern", "src/" };

    const config = try parseArgsFromSlice(allocator, &args);
    defer allocator.free(config.paths);

    try std.testing.expectEqualStrings("pattern", config.pattern);
    try std.testing.expectEqual(@as(usize, 1), config.paths.len);
    try std.testing.expectEqualStrings("src/", config.paths[0]);
}

test "parseArgs multiple paths" {
    const allocator = std.testing.allocator;
    const args = [_][]const u8{ "pattern", "src/", "lib/", "tests/" };

    const config = try parseArgsFromSlice(allocator, &args);
    defer allocator.free(config.paths);

    try std.testing.expectEqual(@as(usize, 3), config.paths.len);
    try std.testing.expectEqualStrings("src/", config.paths[0]);
    try std.testing.expectEqualStrings("lib/", config.paths[1]);
    try std.testing.expectEqualStrings("tests/", config.paths[2]);
}

test "parseArgs -i flag" {
    const allocator = std.testing.allocator;
    const args = [_][]const u8{ "-i", "pattern" };

    const config = try parseArgsFromSlice(allocator, &args);
    defer allocator.free(config.paths);

    try std.testing.expect(config.ignore_case);
}

test "parseArgs --ignore-case flag" {
    const allocator = std.testing.allocator;
    const args = [_][]const u8{ "--ignore-case", "pattern" };

    const config = try parseArgsFromSlice(allocator, &args);
    defer allocator.free(config.paths);

    try std.testing.expect(config.ignore_case);
}

test "parseArgs -c flag" {
    const allocator = std.testing.allocator;
    const args = [_][]const u8{ "-c", "pattern" };

    const config = try parseArgsFromSlice(allocator, &args);
    defer allocator.free(config.paths);

    try std.testing.expect(config.count_only);
}

test "parseArgs -l flag" {
    const allocator = std.testing.allocator;
    const args = [_][]const u8{ "-l", "pattern" };

    const config = try parseArgsFromSlice(allocator, &args);
    defer allocator.free(config.paths);

    try std.testing.expect(config.files_with_matches);
}

test "parseArgs quiet flag" {
    const allocator = std.testing.allocator;
    const args = [_][]const u8{ "--quiet", "pattern" };

    const config = try parseArgsFromSlice(allocator, &args);
    defer allocator.free(config.paths);

    try std.testing.expect(config.quiet);
}

test "parseArgs --no-ignore flag" {
    const allocator = std.testing.allocator;
    const args = [_][]const u8{ "--no-ignore", "pattern" };

    const config = try parseArgsFromSlice(allocator, &args);
    defer allocator.free(config.paths);

    try std.testing.expect(config.no_ignore);
}

test "parseArgs --hidden flag" {
    const allocator = std.testing.allocator;
    const args = [_][]const u8{ "--hidden", "pattern" };

    const config = try parseArgsFromSlice(allocator, &args);
    defer allocator.free(config.paths);

    try std.testing.expect(config.hidden);
}

test "parseArgs -w flag" {
    const allocator = std.testing.allocator;
    const args = [_][]const u8{ "-w", "pattern" };

    const config = try parseArgsFromSlice(allocator, &args);
    defer allocator.free(config.paths);

    try std.testing.expect(config.word_boundary);
}

test "parseArgs --word-regexp flag" {
    const allocator = std.testing.allocator;
    const args = [_][]const u8{ "--word-regexp", "pattern" };

    const config = try parseArgsFromSlice(allocator, &args);
    defer allocator.free(config.paths);

    try std.testing.expect(config.word_boundary);
}

test "parseArgs -j threads" {
    const allocator = std.testing.allocator;
    const args = [_][]const u8{ "-j", "8", "pattern" };

    const config = try parseArgsFromSlice(allocator, &args);
    defer allocator.free(config.paths);

    try std.testing.expectEqual(@as(?usize, 8), config.num_threads);
}

test "parseArgs --threads" {
    const allocator = std.testing.allocator;
    const args = [_][]const u8{ "--threads", "4", "pattern" };

    const config = try parseArgsFromSlice(allocator, &args);
    defer allocator.free(config.paths);

    try std.testing.expectEqual(@as(?usize, 4), config.num_threads);
}

test "parseArgs -d depth" {
    const allocator = std.testing.allocator;
    const args = [_][]const u8{ "-d", "3", "pattern" };

    const config = try parseArgsFromSlice(allocator, &args);
    defer allocator.free(config.paths);

    try std.testing.expectEqual(@as(?usize, 3), config.max_depth);
}

test "parseArgs --color always" {
    const allocator = std.testing.allocator;
    const args = [_][]const u8{ "--color", "always", "pattern" };

    const config = try parseArgsFromSlice(allocator, &args);
    defer allocator.free(config.paths);

    try std.testing.expectEqual(ColorMode.always, config.color);
}

test "parseArgs --color never" {
    const allocator = std.testing.allocator;
    const args = [_][]const u8{ "--color", "never", "pattern" };

    const config = try parseArgsFromSlice(allocator, &args);
    defer allocator.free(config.paths);

    try std.testing.expectEqual(ColorMode.never, config.color);
}

test "parseArgs --heading flag" {
    const allocator = std.testing.allocator;
    const args = [_][]const u8{ "--heading", "pattern" };

    const config = try parseArgsFromSlice(allocator, &args);
    defer allocator.free(config.paths);

    try std.testing.expectEqual(HeadingMode.always, config.heading);
}

test "parseArgs --no-heading flag" {
    const allocator = std.testing.allocator;
    const args = [_][]const u8{ "--no-heading", "pattern" };

    const config = try parseArgsFromSlice(allocator, &args);
    defer allocator.free(config.paths);

    try std.testing.expectEqual(HeadingMode.never, config.heading);
}

test "parseArgs invalid option" {
    const allocator = std.testing.allocator;
    const args = [_][]const u8{ "--invalid", "pattern" };

    const result = parseArgsFromSlice(allocator, &args);
    try std.testing.expectError(error.InvalidArgument, result);
}

test "parseArgs no pattern" {
    const allocator = std.testing.allocator;
    const args = [_][]const u8{};

    const result = parseArgsFromSlice(allocator, &args);
    try std.testing.expectError(error.InvalidArgument, result);
}

test "parseArgs invalid thread count" {
    const allocator = std.testing.allocator;
    const args = [_][]const u8{ "-j", "not_a_number", "pattern" };

    const result = parseArgsFromSlice(allocator, &args);
    try std.testing.expectError(error.InvalidArgument, result);
}

test "parseArgs invalid color mode" {
    const allocator = std.testing.allocator;
    const args = [_][]const u8{ "--color", "invalid", "pattern" };

    const result = parseArgsFromSlice(allocator, &args);
    try std.testing.expectError(error.InvalidArgument, result);
}

test "Config getNumThreads with value" {
    const config = Config{
        .pattern = "test",
        .paths = &[_][]const u8{"."},
        .num_threads = 16,
    };

    try std.testing.expectEqual(@as(usize, 16), config.getNumThreads());
}

test "Config getNumThreads default" {
    const config = Config{
        .pattern = "test",
        .paths = &[_][]const u8{"."},
        .num_threads = null,
    };

    // Should return CPU count or 4
    const threads = config.getNumThreads();
    try std.testing.expect(threads >= 1);
}

test "Config zero threads selects automatic count" {
    const config = Config{
        .pattern = "test",
        .paths = &[_][]const u8{"."},
        .num_threads = 0,
    };

    try std.testing.expect(config.getNumThreads() >= 1);
}

test "parseArgs combined flags" {
    const allocator = std.testing.allocator;
    const args = [_][]const u8{ "-i", "-c", "--hidden", "pattern", "src/" };

    const config = try parseArgsFromSlice(allocator, &args);
    defer allocator.free(config.paths);

    try std.testing.expect(config.ignore_case);
    try std.testing.expect(config.count_only);
    try std.testing.expect(config.hidden);
    try std.testing.expectEqualStrings("pattern", config.pattern);
    try std.testing.expectEqualStrings("src/", config.paths[0]);
}

test "parseArgs flags after pattern" {
    const allocator = std.testing.allocator;
    // Note: Current implementation treats flags anywhere as flags
    const args = [_][]const u8{ "pattern", "-i" };

    const config = try parseArgsFromSlice(allocator, &args);
    defer allocator.free(config.paths);

    try std.testing.expect(config.ignore_case);
    try std.testing.expectEqualStrings("pattern", config.pattern);
}

test "parseArgs double dash permits a hyphenated pattern" {
    const allocator = std.testing.allocator;
    const args = [_][]const u8{ "--", "-Version", "src/" };

    const config = try parseArgsFromSlice(allocator, &args);
    defer allocator.free(config.paths);

    try std.testing.expectEqualStrings("-Version", config.pattern);
    try std.testing.expectEqualStrings("src/", config.paths[0]);
}

test "parseArgs -g glob inclusion" {
    const allocator = std.testing.allocator;
    const args = [_][]const u8{ "-g", "*.zig", "pattern" };

    const config = try parseArgsFromSlice(allocator, &args);
    defer allocator.free(config.paths);
    defer allocator.free(config.glob_patterns);

    try std.testing.expectEqual(@as(usize, 1), config.glob_patterns.len);
    try std.testing.expectEqualStrings("*.zig", config.glob_patterns[0].pattern);
    try std.testing.expect(!config.glob_patterns[0].negated);
}

test "parseArgs -g glob exclusion with !" {
    const allocator = std.testing.allocator;
    const args = [_][]const u8{ "-g", "!tests/", "pattern" };

    const config = try parseArgsFromSlice(allocator, &args);
    defer allocator.free(config.paths);
    defer allocator.free(config.glob_patterns);

    try std.testing.expectEqual(@as(usize, 1), config.glob_patterns.len);
    try std.testing.expectEqualStrings("tests/", config.glob_patterns[0].pattern);
    try std.testing.expect(config.glob_patterns[0].negated);
}

test "parseArgs -g glob exclusion with escaped \\!" {
    const allocator = std.testing.allocator;
    const args = [_][]const u8{ "-g", "\\!tests/", "pattern" };

    const config = try parseArgsFromSlice(allocator, &args);
    defer allocator.free(config.paths);
    defer allocator.free(config.glob_patterns);

    try std.testing.expectEqual(@as(usize, 1), config.glob_patterns.len);
    try std.testing.expectEqualStrings("tests/", config.glob_patterns[0].pattern);
    try std.testing.expect(config.glob_patterns[0].negated);
}

test "parseArgs multiple -g flags" {
    const allocator = std.testing.allocator;
    const args = [_][]const u8{ "-g", "*.zig", "-g", "!tests/", "pattern" };

    const config = try parseArgsFromSlice(allocator, &args);
    defer allocator.free(config.paths);
    defer allocator.free(config.glob_patterns);

    try std.testing.expectEqual(@as(usize, 2), config.glob_patterns.len);
    try std.testing.expectEqualStrings("*.zig", config.glob_patterns[0].pattern);
    try std.testing.expect(!config.glob_patterns[0].negated);
    try std.testing.expectEqualStrings("tests/", config.glob_patterns[1].pattern);
    try std.testing.expect(config.glob_patterns[1].negated);
}

test "parseArgs compact forms" {
    const allocator = std.testing.allocator;
    const args = [_][]const u8{ "-in", "-j2", "--max-depth=3", "-g!*.o", "pat" };
    const config = try parseArgsFromSlice(allocator, &args);
    defer allocator.free(config.paths);
    defer allocator.free(config.glob_patterns);
    try std.testing.expect(config.ignore_case);
    try std.testing.expectEqual(@as(?bool, true), config.line_number);
    try std.testing.expectEqual(@as(?usize, 2), config.num_threads);
    try std.testing.expectEqual(@as(?usize, 3), config.max_depth);
    try std.testing.expectEqualStrings("*.o", config.glob_patterns[0].pattern);
    try std.testing.expect(config.glob_patterns[0].negated);
    try std.testing.expectEqualStrings("pat", config.pattern);
}

test "parseArgs --glob long form" {
    const allocator = std.testing.allocator;
    const args = [_][]const u8{ "--glob", "*.rs", "pattern" };

    const config = try parseArgsFromSlice(allocator, &args);
    defer allocator.free(config.paths);
    defer allocator.free(config.glob_patterns);

    try std.testing.expectEqual(@as(usize, 1), config.glob_patterns.len);
    try std.testing.expectEqualStrings("*.rs", config.glob_patterns[0].pattern);
}

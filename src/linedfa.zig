//! Line-existence regex engine: parser -> AST -> UTF-8 byte NFA -> lazy DFA,
//! with a literal prefilter chosen from the AST.
//!
//! This engine answers one question quickly: where does the first line that
//! contains a match end? That is all count, files-with-matches, quiet and
//! uncolored output need. Exact match spans (color) remain the job of the
//! ordered Pike VM in regex.zig, which only runs on lines this engine selects.
//!
//! Semantics mirror zipgrep's regex dialect: `.` and classes match one valid
//! UTF-8 scalar other than '\n'; `\w` is Unicode Perl word, `\d`/`\s` are
//! ASCII; case-insensitive matching uses Unicode simple case folding applied
//! before negation; `^`/`$` are line anchors. Word mode (`-w`) is existence-
//! equivalent to `(?:^|\W)P(?:$|\W)` where `\W` matches valid non-word scalars,
//! so an invalid byte adjacent to a match is not a boundary.
const std = @import("std");
const unicode_word = @import("unicode_word.zig");
const unicode_case = @import("unicode_case.zig");
const simd = @import("simd.zig");
const aho_corasick = @import("aho_corasick.zig");

const Allocator = std.mem.Allocator;
const MAX_SCALAR: u21 = 0x10FFFF;
const MAX_INSTS: usize = 1 << 18;

// ============================================================================
// Codepoint classes
// ============================================================================

const Range = struct { lo: u21, hi: u21 };

const ClassSet = struct {
    ranges: std.ArrayListUnmanaged(Range) = .empty,

    fn add(self: *ClassSet, a: Allocator, lo: u21, hi: u21) !void {
        try self.ranges.append(a, .{ .lo = lo, .hi = hi });
    }

    fn addSet(self: *ClassSet, a: Allocator, other: *const ClassSet) !void {
        try self.ranges.appendSlice(a, other.ranges.items);
    }

    fn lessThan(_: void, x: Range, y: Range) bool {
        return x.lo < y.lo;
    }

    fn canonicalize(self: *ClassSet) void {
        const items = self.ranges.items;
        if (items.len == 0) return;
        std.sort.pdq(Range, items, {}, lessThan);
        var w: usize = 0;
        for (items[1..]) |r| {
            if (@as(u32, r.lo) <= @as(u32, items[w].hi) + 1) {
                if (r.hi > items[w].hi) items[w].hi = r.hi;
            } else {
                w += 1;
                items[w] = r;
            }
        }
        self.ranges.items.len = w + 1;
    }

    fn negate(self: *ClassSet, a: Allocator) !void {
        self.canonicalize();
        var out: std.ArrayListUnmanaged(Range) = .empty;
        var next: u32 = 0;
        for (self.ranges.items) |r| {
            if (r.lo > next) try out.append(a, .{ .lo = @intCast(next), .hi = r.lo - 1 });
            next = @as(u32, r.hi) + 1;
        }
        if (next <= MAX_SCALAR) try out.append(a, .{ .lo = @intCast(next), .hi = MAX_SCALAR });
        self.ranges = out;
    }

    /// Add every simple case-fold equivalent of every member.
    fn fold(self: *ClassSet, a: Allocator) !void {
        self.canonicalize();
        const members = foldMembers();
        const original = try a.dupe(Range, self.ranges.items);
        for (original) |r| {
            // First fold member >= r.lo.
            var lo: usize = 0;
            var hi: usize = members.len;
            while (lo < hi) {
                const mid = lo + (hi - lo) / 2;
                if (members[mid] < r.lo) lo = mid + 1 else hi = mid;
            }
            var i = lo;
            while (i < members.len and members[i] <= r.hi) : (i += 1) {
                var buf: [8]u21 = undefined;
                const eq = unicode_case.equivalents(members[i], &buf) orelse continue;
                for (eq) |cp| try self.add(a, cp, cp);
            }
        }
        self.canonicalize();
    }

    /// Restrict to encodable scalars other than '\n'.
    fn finalize(self: *ClassSet, a: Allocator) !void {
        self.canonicalize();
        var out: std.ArrayListUnmanaged(Range) = .empty;
        for (self.ranges.items) |r| {
            try appendExcluding(a, &out, r, 0xD800, 0xDFFF);
        }
        var out2: std.ArrayListUnmanaged(Range) = .empty;
        for (out.items) |r| try appendExcluding(a, &out2, r, '\n', '\n');
        self.ranges = out2;
    }

    fn appendExcluding(a: Allocator, out: *std.ArrayListUnmanaged(Range), r: Range, xlo: u21, xhi: u21) !void {
        if (r.hi < xlo or r.lo > xhi) return out.append(a, r);
        if (r.lo < xlo) try out.append(a, .{ .lo = r.lo, .hi = xlo - 1 });
        if (r.hi > xhi) try out.append(a, .{ .lo = xhi + 1, .hi = r.hi });
    }

    fn count(self: *const ClassSet) u64 {
        var n: u64 = 0;
        for (self.ranges.items) |r| n += @as(u64, r.hi) - r.lo + 1;
        return n;
    }
};

/// Sorted code points belonging to a nontrivial simple case-fold class.
var fold_members_storage: [4096]u21 = undefined;
var fold_members_len: usize = 0;

fn foldMembers() []const u21 {
    if (fold_members_len != 0) return fold_members_storage[0..fold_members_len];
    var n: usize = 0;
    for (unicode_case.firsts, unicode_case.lasts, unicode_case.deltas, 0..) |first, last, delta, i| {
        const stride: u21 = if (unicode_case.stride_twos[i / 8] & (@as(u8, 1) << @intCast(i % 8)) != 0) 2 else 1;
        var cp = first;
        while (cp <= last) : (cp += stride) {
            if (n + 2 > fold_members_storage.len) break;
            fold_members_storage[n] = cp;
            fold_members_storage[n + 1] = @intCast(@as(i32, cp) + delta);
            n += 2;
        }
    }
    std.sort.pdq(u21, fold_members_storage[0..n], {}, std.sort.asc(u21));
    var w: usize = 0;
    for (fold_members_storage[0..n]) |cp| {
        if (w == 0 or fold_members_storage[w - 1] != cp) {
            fold_members_storage[w] = cp;
            w += 1;
        }
    }
    fold_members_len = w;
    return fold_members_storage[0..w];
}

fn wordClass(a: Allocator) !ClassSet {
    var c: ClassSet = .{};
    for (unicode_word.ranges) |r| try c.add(a, r[0], r[1]);
    return c;
}

// ============================================================================
// AST + parser (same dialect as regex.zig's Compiler)
// ============================================================================

const Node = union(enum) {
    empty,
    class: u32,
    bol,
    eol,
    concat: []const u32,
    alt: []const u32,
    repeat: struct { sub: u32, min: u32, max: ?u32 },
};

const ParseError = error{ Unsupported, OutOfMemory };

const Parser = struct {
    a: Allocator,
    pattern: []const u8,
    pos: usize = 0,
    ignore_case: bool,
    nodes: std.ArrayListUnmanaged(Node) = .empty,
    classes: std.ArrayListUnmanaged(ClassSet) = .empty,

    fn addNode(self: *Parser, n: Node) ParseError!u32 {
        try self.nodes.append(self.a, n);
        return @intCast(self.nodes.items.len - 1);
    }

    fn addClass(self: *Parser, set_in: ClassSet, apply_fold: bool) ParseError!u32 {
        var set = set_in;
        if (apply_fold and self.ignore_case) try set.fold(self.a);
        try set.finalize(self.a);
        try self.classes.append(self.a, set);
        return self.addNode(.{ .class = @intCast(self.classes.items.len - 1) });
    }

    fn peek(self: *Parser) ?u8 {
        return if (self.pos < self.pattern.len) self.pattern[self.pos] else null;
    }

    fn parseExpr(self: *Parser) ParseError!u32 {
        var branches: std.ArrayListUnmanaged(u32) = .empty;
        try branches.append(self.a, try self.parseTerm());
        while (self.peek() == '|') {
            self.pos += 1;
            try branches.append(self.a, try self.parseTerm());
        }
        if (branches.items.len == 1) return branches.items[0];
        return self.addNode(.{ .alt = branches.items });
    }

    fn parseTerm(self: *Parser) ParseError!u32 {
        var items: std.ArrayListUnmanaged(u32) = .empty;
        while (self.peek()) |c| {
            if (c == '|' or c == ')') break;
            var atom = try self.parseAtom();
            if (self.peek()) |q| switch (q) {
                '*' => {
                    self.pos += 1;
                    atom = try self.addNode(.{ .repeat = .{ .sub = atom, .min = 0, .max = null } });
                },
                '+' => {
                    self.pos += 1;
                    atom = try self.addNode(.{ .repeat = .{ .sub = atom, .min = 1, .max = null } });
                },
                '?' => {
                    self.pos += 1;
                    atom = try self.addNode(.{ .repeat = .{ .sub = atom, .min = 0, .max = 1 } });
                },
                '{' => atom = try self.parseCounted(atom),
                else => {},
            };
            try items.append(self.a, atom);
        }
        if (items.items.len == 0) return self.addNode(.empty);
        if (items.items.len == 1) return items.items[0];
        return self.addNode(.{ .concat = items.items });
    }

    fn parseNumber(self: *Parser) ParseError!u32 {
        const start = self.pos;
        var v: u32 = 0;
        while (self.peek()) |c| {
            if (!std.ascii.isDigit(c)) break;
            v = std.math.mul(u32, v, 10) catch return error.Unsupported;
            v = std.math.add(u32, v, c - '0') catch return error.Unsupported;
            self.pos += 1;
        }
        if (self.pos == start) return error.Unsupported;
        return v;
    }

    fn parseCounted(self: *Parser, atom: u32) ParseError!u32 {
        self.pos += 1; // '{'
        const min = try self.parseNumber();
        var max: ?u32 = min;
        if (self.peek() == ',') {
            self.pos += 1;
            max = if (self.peek() == '}') null else try self.parseNumber();
        }
        if (self.peek() != '}') return error.Unsupported;
        self.pos += 1;
        if (max) |m| if (m < min) return error.Unsupported;
        if (min > 1000 or (max orelse 0) > 1000) return error.Unsupported;
        return self.addNode(.{ .repeat = .{ .sub = atom, .min = min, .max = max } });
    }

    fn decodeScalar(self: *Parser) ParseError!u21 {
        const len = std.unicode.utf8ByteSequenceLength(self.pattern[self.pos]) catch return error.Unsupported;
        if (self.pos + len > self.pattern.len) return error.Unsupported;
        const cp = std.unicode.utf8Decode(self.pattern[self.pos..][0..len]) catch return error.Unsupported;
        self.pos += len;
        return cp;
    }

    fn escapeChar(c: u8) ?u21 {
        return switch (c) {
            'n' => '\n',
            'r' => '\r',
            't' => '\t',
            '\\', '.', '[', ']', '(', ')', '{', '}', '*', '+', '?', '|', '^', '$', '-' => c,
            else => null,
        };
    }

    /// The positive set for \s \d \w (and their uppercase forms).
    fn escapeClass(self: *Parser, c: u8) ParseError!?ClassSet {
        var set: ClassSet = .{};
        switch (std.ascii.toLower(c)) {
            's' => {
                for ([_]u21{ ' ', '\t', '\r', '\n', 0x0b, 0x0c }) |cp| try set.add(self.a, cp, cp);
            },
            'd' => try set.add(self.a, '0', '9'),
            'w' => set = try wordClass(self.a),
            else => return null,
        }
        return set;
    }

    fn literal(self: *Parser, cp: u21) ParseError!u32 {
        var set: ClassSet = .{};
        try set.add(self.a, cp, cp);
        return self.addClass(set, true);
    }

    fn parseAtom(self: *Parser) ParseError!u32 {
        const c = self.peek() orelse return error.Unsupported;
        switch (c) {
            '.' => {
                self.pos += 1;
                var set: ClassSet = .{};
                try set.add(self.a, 0, MAX_SCALAR);
                return self.addClass(set, false);
            },
            '[' => return self.parseBracket(),
            '(' => {
                self.pos += 1;
                const inner = try self.parseExpr();
                if (self.peek() != ')') return error.Unsupported;
                self.pos += 1;
                return inner;
            },
            '^' => {
                self.pos += 1;
                return self.addNode(.bol);
            },
            '$' => {
                self.pos += 1;
                return self.addNode(.eol);
            },
            '\\' => {
                self.pos += 1;
                const e = self.peek() orelse return error.Unsupported;
                self.pos += 1;
                if (try self.escapeClass(e)) |positive| {
                    var set = positive;
                    if (self.ignore_case) try set.fold(self.a);
                    if (std.ascii.isUpper(e)) try set.negate(self.a);
                    return self.addClass(set, false);
                }
                const cp = escapeChar(e) orelse return error.Unsupported;
                return self.literal(cp);
            },
            '*', '+', '?', '{', '}', ')', '|' => return error.Unsupported,
            else => return self.literal(try self.decodeScalar()),
        }
    }

    fn parseBracket(self: *Parser) ParseError!u32 {
        self.pos += 1; // '['
        var set: ClassSet = .{};
        var negated = false;
        if (self.peek() == '^') {
            negated = true;
            self.pos += 1;
        }
        while (self.peek()) |c| {
            if (c == ']') break;
            var lo: u21 = undefined;
            if (c == '\\') {
                self.pos += 1;
                const e = self.peek() orelse return error.Unsupported;
                self.pos += 1;
                if (try self.escapeClass(e)) |positive| {
                    var ec = positive;
                    if (std.ascii.isUpper(e)) try ec.negate(self.a);
                    try set.addSet(self.a, &ec);
                    continue;
                }
                lo = escapeChar(e) orelse return error.Unsupported;
            } else {
                lo = try self.decodeScalar();
            }
            if (self.pos + 1 < self.pattern.len and self.pattern[self.pos] == '-' and self.pattern[self.pos + 1] != ']') {
                self.pos += 1;
                var hi: u21 = undefined;
                if (self.pattern[self.pos] == '\\') {
                    self.pos += 1;
                    const e = self.peek() orelse return error.Unsupported;
                    self.pos += 1;
                    hi = escapeChar(e) orelse return error.Unsupported;
                } else {
                    hi = try self.decodeScalar();
                }
                if (lo > hi) return error.Unsupported;
                try set.add(self.a, lo, hi);
            } else {
                try set.add(self.a, lo, lo);
            }
        }
        if (self.peek() != ']') return error.Unsupported;
        self.pos += 1;
        if (self.ignore_case) try set.fold(self.a);
        if (negated) try set.negate(self.a);
        return self.addClass(set, false);
    }
};

// ============================================================================
// Byte NFA
// ============================================================================

const ByteRange = struct { lo: u8, hi: u8, next: u32 };

const Inst = struct {
    op: Op,
    next: u32 = 0,
    alt: u32 = 0,
    // For .sparse: ranges[range_start..][0..range_len]
    range_start: u32 = 0,
    range_len: u32 = 0,

    const Op = enum(u8) { sparse, split, eps, bol, eol, match };
};

const Utf8Seq = struct { len: u8, lo: [4]u8, hi: [4]u8 };

/// Split a scalar range into UTF-8 byte-range sequences (Russ Cox / regex-syntax).
fn utf8Sequences(a: Allocator, lo0: u21, hi0: u21, out: *std.ArrayListUnmanaged(Utf8Seq)) !void {
    var stack: std.ArrayListUnmanaged([2]u32) = .empty;
    try stack.append(a, .{ lo0, hi0 });
    outer: while (stack.pop()) |r| {
        const s = r[0];
        const e = r[1];
        if (s > e) continue;
        // Split at encoding length boundaries.
        for ([_]u32{ 0x7F, 0x7FF, 0xFFFF }) |max| {
            if (s <= max and e > max) {
                try stack.append(a, .{ max + 1, e });
                try stack.append(a, .{ s, max });
                continue :outer;
            }
        }
        if (e <= 0x7F) {
            try out.append(a, .{ .len = 1, .lo = .{ @intCast(s), 0, 0, 0 }, .hi = .{ @intCast(e), 0, 0, 0 } });
            continue;
        }
        var i: u5 = 1;
        while (i < 4) : (i += 1) {
            const m: u32 = (@as(u32, 1) << (6 * @as(u5, i))) - 1;
            if ((s & ~m) != (e & ~m)) {
                if ((s & m) != 0) {
                    try stack.append(a, .{ (s | m) + 1, e });
                    try stack.append(a, .{ s, s | m });
                    continue :outer;
                }
                if ((e & m) != m) {
                    try stack.append(a, .{ e & ~m, e });
                    try stack.append(a, .{ s, (e & ~m) - 1 });
                    continue :outer;
                }
            }
        }
        var bs: [4]u8 = undefined;
        var be: [4]u8 = undefined;
        const n = std.unicode.utf8Encode(@intCast(s), &bs) catch unreachable;
        _ = std.unicode.utf8Encode(@intCast(e), &be) catch unreachable;
        var seq: Utf8Seq = .{ .len = @intCast(n), .lo = .{ 0, 0, 0, 0 }, .hi = .{ 0, 0, 0, 0 } };
        for (0..n) |k| {
            seq.lo[k] = bs[k];
            seq.hi[k] = be[k];
        }
        try out.append(a, seq);
    }
}

const Compiler = struct {
    a: Allocator,
    insts: std.ArrayListUnmanaged(Inst) = .empty,
    ranges: std.ArrayListUnmanaged(ByteRange) = .empty,
    nodes: []const Node,
    classes: []const ClassSet,
    sparse_cache: std.HashMapUnmanaged([]const ByteRange, u32, RangesContext, 80) = .empty,

    const RangesContext = struct {
        pub fn hash(_: RangesContext, key: []const ByteRange) u64 {
            return std.hash.Wyhash.hash(0, std.mem.sliceAsBytes(key));
        }
        pub fn eql(_: RangesContext, x: []const ByteRange, y: []const ByteRange) bool {
            return std.mem.eql(u8, std.mem.sliceAsBytes(x), std.mem.sliceAsBytes(y));
        }
    };

    fn push(self: *Compiler, inst: Inst) !u32 {
        if (self.insts.items.len >= MAX_INSTS) return error.Unsupported;
        try self.insts.append(self.a, inst);
        return @intCast(self.insts.items.len - 1);
    }

    /// `rs` must outlive the compiler (it keys the suffix-sharing cache).
    fn sparse(self: *Compiler, rs: []const ByteRange) !u32 {
        if (self.sparse_cache.get(rs)) |id| return id;
        const start: u32 = @intCast(self.ranges.items.len);
        try self.ranges.appendSlice(self.a, rs);
        const id = try self.push(.{ .op = .sparse, .range_start = start, .range_len = @intCast(rs.len) });
        try self.sparse_cache.put(self.a, rs, id);
        return id;
    }

    const TrieNode = struct { lo: u8, hi: u8, children: std.ArrayListUnmanaged(u32) = .empty };

    fn compileClass(self: *Compiler, set: *const ClassSet, next: u32) !u32 {
        var seqs: std.ArrayListUnmanaged(Utf8Seq) = .empty;
        for (set.ranges.items) |r| try utf8Sequences(self.a, r.lo, r.hi, &seqs);
        if (seqs.items.len == 0) return self.push(.{ .op = .sparse, .range_len = 0 }); // never matches
        // Build a prefix trie (sequences arrive sorted).
        var trie: std.ArrayListUnmanaged(TrieNode) = .empty;
        try trie.append(self.a, .{ .lo = 0, .hi = 0 }); // root
        for (seqs.items) |seq| {
            var node: u32 = 0;
            for (0..seq.len) |k| {
                const kids = trie.items[node].children.items;
                if (kids.len > 0) {
                    const last = kids[kids.len - 1];
                    if (trie.items[last].lo == seq.lo[k] and trie.items[last].hi == seq.hi[k] and k + 1 < seq.len) {
                        node = last;
                        continue;
                    }
                }
                try trie.append(self.a, .{ .lo = seq.lo[k], .hi = seq.hi[k] });
                const id: u32 = @intCast(trie.items.len - 1);
                try trie.items[node].children.append(self.a, id);
                node = id;
            }
        }
        return self.emitTrie(trie.items, 0, next);
    }

    fn emitTrie(self: *Compiler, trie: []TrieNode, node: u32, next: u32) !u32 {
        const kids = trie[node].children.items;
        var rs = try self.a.alloc(ByteRange, kids.len);
        for (kids, 0..) |kid, i| {
            const target = if (trie[kid].children.items.len == 0) next else try self.emitTrie(trie, kid, next);
            rs[i] = .{ .lo = trie[kid].lo, .hi = trie[kid].hi, .next = target };
        }
        return self.sparse(rs);
    }

    fn emit(self: *Compiler, id: u32, next: u32) ParseError!u32 {
        return switch (self.nodes[id]) {
            .empty => next,
            .bol => self.push(.{ .op = .bol, .next = next }),
            .eol => self.push(.{ .op = .eol, .next = next }),
            .class => |c| self.compileClass(&self.classes[c], next),
            .concat => |items| blk: {
                var n = next;
                var i = items.len;
                while (i > 0) {
                    i -= 1;
                    n = try self.emit(items[i], n);
                }
                break :blk n;
            },
            .alt => |items| blk: {
                var n = try self.emit(items[items.len - 1], next);
                var i = items.len - 1;
                while (i > 0) {
                    i -= 1;
                    const e = try self.emit(items[i], next);
                    n = try self.push(.{ .op = .split, .next = e, .alt = n });
                }
                break :blk n;
            },
            .repeat => |r| blk: {
                var n = next;
                if (r.max) |max| {
                    var k: u32 = 0;
                    while (k < max - r.min) : (k += 1) {
                        const body = try self.emit(r.sub, n);
                        n = try self.push(.{ .op = .split, .next = body, .alt = next });
                    }
                } else {
                    const loop = try self.push(.{ .op = .split });
                    const body = try self.emit(r.sub, loop);
                    self.insts.items[loop].next = body;
                    self.insts.items[loop].alt = next;
                    n = loop;
                }
                var k: u32 = 0;
                while (k < r.min) : (k += 1) n = try self.emit(r.sub, n);
                break :blk n;
            },
        };
    }
};

// ============================================================================
// Literal extraction for prefiltering
// ============================================================================

const freq_cost = [256]u8{
    178, 178, 178, 178, 178, 178, 178, 178, 178, 48,  40,  178, 178, 178, 178, 178,
    178, 178, 178, 178, 178, 178, 178, 178, 178, 178, 178, 178, 178, 178, 178, 178,
    21,  75,  70,  73,  106, 94,  81,  60,  62,  62,  63,  90,  51,  58,  48,  71,
    56,  60,  62,  66,  68,  68,  69,  71,  68,  70,  69,  56,  86,  67,  67,  70,
    100, 54,  66,  60,  67,  64,  63,  71,  65,  51,  89,  86,  62,  66,  60,  61,
    63,  103, 59,  56,  56,  70,  81,  71,  74,  80,  97,  73,  98,  73,  94,  43,
    125, 33,  49,  41,  40,  31,  45,  47,  42,  35,  77,  56,  39,  46,  37,  35,
    48,  80,  37,  37,  33,  44,  52,  52,  63,  50,  82,  81,  80,  81,  109, 178,
    100, 100, 100, 100, 100, 100, 100, 100, 100, 100, 100, 100, 100, 100, 100, 100,
    100, 100, 100, 100, 100, 100, 100, 100, 100, 100, 100, 100, 100, 100, 100, 100,
    100, 100, 100, 100, 100, 100, 100, 100, 100, 100, 100, 100, 100, 100, 100, 100,
    100, 100, 100, 100, 100, 100, 100, 100, 100, 100, 100, 100, 100, 100, 100, 100,
    100, 100, 100, 100, 100, 100, 100, 100, 100, 100, 100, 100, 100, 100, 100, 100,
    100, 100, 100, 100, 100, 100, 100, 100, 100, 100, 100, 100, 100, 100, 100, 100,
    100, 100, 100, 100, 100, 100, 100, 100, 100, 100, 100, 100, 100, 100, 100, 100,
    100, 100, 100, 100, 100, 100, 100, 100, 100, 100, 100, 100, 100, 100, 100, 100,
};

/// A finite set of byte strings.
const LitSet = struct {
    items: []const []const u8,

    fn hasEmpty(self: LitSet) bool {
        for (self.items) |s| if (s.len == 0) return true;
        return false;
    }

    /// Estimated candidate occurrences per haystack byte.
    fn density(self: LitSet) f64 {
        var d: f64 = 0;
        for (self.items) |s| {
            var bits: f64 = 0;
            for (s) |b| bits += @as(f64, @floatFromInt(freq_cost[b])) / 8.0;
            d += std.math.exp2(-bits);
        }
        return d;
    }
};

const MAX_SET = 64;
const MAX_LIT_LEN = 64;

const LitInfo = struct {
    exact: ?LitSet, // node matches exactly these strings
    req: ?LitSet, // every match contains one of these (null = no requirement)
};

const Extractor = struct {
    a: Allocator,
    nodes: []const Node,
    classes: []const ClassSet,

    fn single(self: *Extractor, s: []const u8) !LitSet {
        const items = try self.a.alloc([]const u8, 1);
        items[0] = s;
        return .{ .items = items };
    }

    fn cross(self: *Extractor, x: LitSet, y: LitSet) !?LitSet {
        if (x.items.len * y.items.len > MAX_SET) return null;
        var out = try self.a.alloc([]const u8, x.items.len * y.items.len);
        var n: usize = 0;
        for (x.items) |p| for (y.items) |q| {
            if (p.len + q.len > MAX_LIT_LEN) return null;
            const s = try self.a.alloc(u8, p.len + q.len);
            @memcpy(s[0..p.len], p);
            @memcpy(s[p.len..], q);
            out[n] = s;
            n += 1;
        };
        return .{ .items = out[0..n] };
    }

    fn unionSets(self: *Extractor, x: LitSet, y: LitSet) !?LitSet {
        if (x.items.len + y.items.len > MAX_SET) return null;
        const out = try self.a.alloc([]const u8, x.items.len + y.items.len);
        @memcpy(out[0..x.items.len], x.items);
        @memcpy(out[x.items.len..], y.items);
        return .{ .items = out };
    }

    fn better(cand: ?LitSet, best: ?LitSet) bool {
        const c = cand orelse return false;
        if (c.items.len == 0 or c.hasEmpty()) return false;
        const b = best orelse return true;
        return prefilterCost(c) < prefilterCost(b);
    }

    fn extract(self: *Extractor, id: u32) Allocator.Error!LitInfo {
        switch (self.nodes[id]) {
            .empty, .bol, .eol => return .{ .exact = try self.single(""), .req = null },
            .class => |c| {
                const set = &self.classes[c];
                if (set.count() > 16) return .{ .exact = null, .req = null };
                var items: std.ArrayListUnmanaged([]const u8) = .empty;
                for (set.ranges.items) |r| {
                    var cp = r.lo;
                    while (cp <= r.hi) : (cp += 1) {
                        var buf: [4]u8 = undefined;
                        const n = std.unicode.utf8Encode(cp, &buf) catch continue;
                        try items.append(self.a, try self.a.dupe(u8, buf[0..n]));
                    }
                }
                const ls: LitSet = .{ .items = items.items };
                return .{ .exact = ls, .req = if (ls.items.len > 0) ls else null };
            },
            .concat => |kids| {
                const infos = try self.a.alloc(LitInfo, kids.len);
                for (kids, 0..) |k, i| infos[i] = try self.extract(k);
                var best: ?LitSet = null;
                for (infos) |inf| if (better(inf.req, best)) {
                    best = inf.req;
                };
                // Windows of consecutive exact children.
                var all_exact: ?LitSet = try self.single("");
                for (0..kids.len) |i| {
                    var acc: ?LitSet = try self.single("");
                    var j = i;
                    while (j < kids.len) : (j += 1) {
                        const e = infos[j].exact orelse break;
                        acc = try self.cross(acc.?, e) orelse break;
                        if (better(acc, best)) best = acc;
                    }
                }
                for (infos) |inf| {
                    const e = inf.exact orelse {
                        all_exact = null;
                        break;
                    };
                    all_exact = try self.cross(all_exact.?, e) orelse {
                        all_exact = null;
                        break;
                    };
                }
                if (all_exact) |ae| if (better(ae, best)) {
                    best = ae;
                };
                return .{ .exact = all_exact, .req = best };
            },
            .alt => |kids| {
                var exact: ?LitSet = .{ .items = &.{} };
                var req: ?LitSet = .{ .items = &.{} };
                for (kids) |k| {
                    const inf = try self.extract(k);
                    if (exact) |ex| exact = if (inf.exact) |e| try self.unionSets(ex, e) else null;
                    if (req) |rq| {
                        const branch = if (inf.exact) |e| (if (better(e, inf.req)) e else inf.req) else inf.req;
                        req = if (branch) |b| (if (b.hasEmpty()) null else try self.unionSets(rq, b)) else null;
                    }
                }
                return .{ .exact = exact, .req = req };
            },
            .repeat => |r| {
                const inf = try self.extract(r.sub);
                if (r.max != null and r.max.? == 0) return .{ .exact = try self.single(""), .req = null };
                var exact: ?LitSet = null;
                if (r.max) |max| if (max == r.min and max <= 8) {
                    if (inf.exact) |e| {
                        var acc: ?LitSet = try self.single("");
                        var k: u32 = 0;
                        while (k < max and acc != null) : (k += 1) acc = try self.cross(acc.?, e);
                        exact = acc;
                    }
                };
                if (r.min == 0) return .{ .exact = exact, .req = null };
                var req = inf.req;
                if (inf.exact) |e| if (better(e, req)) {
                    req = e;
                };
                if (exact) |e| if (better(e, req)) {
                    req = e;
                };
                return .{ .exact = exact, .req = req };
            },
        }
    }
};

fn isAsciiCaseClosure(set: LitSet) ?[]const u8 {
    if (set.items.len == 0) return null;
    const first = set.items[0];
    var letters: u6 = 0;
    for (first) |b| {
        if (b >= 0x80) return null;
        if (std.ascii.isAlphabetic(b)) letters += 1;
    }
    if (letters > 6) return null; // set limited to 64 anyway
    if (set.items.len != (@as(usize, 1) << letters)) return null;
    for (set.items) |s| {
        if (s.len != first.len) return null;
        for (s, first) |x, y| if (std.ascii.toLower(x) != std.ascii.toLower(y)) return null;
    }
    // All members distinct and ASCII case variants of `first`, count == 2^letters.
    return first;
}

fn prefilterCost(set: LitSet) f64 {
    const algo: f64 = if (set.items.len == 1)
        0.05
    else if (isAsciiCaseClosure(set) != null)
        0.08
    else if (set.items.len <= 8)
        0.2
    else
        1.0;
    return algo + set.density() * 150.0;
}

const Prefilter = union(enum) {
    memmem: []const u8,
    memmem_ci: []const u8,
    teddy: struct { lits: []const []const u8, plan: simd.SmallLiteralPlan },
    ac: aho_corasick.AhoCorasick,

    fn find(self: *const Prefilter, hay: []const u8, pos: usize) ?usize {
        return switch (self.*) {
            .memmem => |n| simd.findSubstringFrom(hay, n, pos),
            .memmem_ci => |n| simd.findSubstringFromIgnoreCase(hay, n, pos),
            .teddy => |*t| if (simd.findAnySubstringFromPrepared(hay, t.lits, pos, &t.plan)) |m| m.start else null,
            .ac => |*ac| if (ac.findFirstFrom(hay, pos)) |m| m.start else null,
        };
    }
};

// ============================================================================
// Lazy DFA
// ============================================================================

const UNKNOWN: u32 = 0xFFFF_FFFF;
const MATCH_BEFORE: u32 = 0xFFFF_FFFE;
const MATCH_TAG: u32 = 0x8000_0000;
/// Transition into the accelerated start state: skip ahead with a SIMD scan.
const ACCEL_TAG: u32 = 0x4000_0000;
const SPECIAL: u32 = ACCEL_TAG;
const NO_STATE: u32 = 0xFFFF_FFFF;
/// Accelerate the start state when its exit bytes are rarer than this.
const ACCEL_MAX_DENSITY: f64 = 0.2;
const MAX_CACHE_STATES: usize = 4096;
const MAX_CLEARS: u32 = 32;

const StateInfo = struct {
    set_off: u32,
    set_len: u32,
    accepting: bool,
    is_bol: bool,
    eoi: enum(u2) { unknown, yes, no } = .unknown,
};

const CacheError = error{ OutOfMemory, GaveUp };

const Cache = struct {
    owner: *const LineDfa,
    gpa: Allocator,
    trans: std.ArrayListUnmanaged(u32) = .empty,
    sets: std.ArrayListUnmanaged(u32) = .empty,
    info: std.ArrayListUnmanaged(StateInfo) = .empty,
    map: std.HashMapUnmanaged(Key, u32, KeyContext, 80) = .empty,
    marks: []u32,
    generation: u32 = 0,
    stack: std.ArrayListUnmanaged(u32) = .empty,
    recorded: std.ArrayListUnmanaged(u32) = .empty,
    saved: std.ArrayListUnmanaged(u32) = .empty,
    start_bol: u32 = 0,
    start_mid: u32 = 0,
    accel_sid: u32 = NO_STATE,
    accel: simd.ByteSet = undefined,
    clears: u32 = 0,
    failed: bool = false,

    const Key = struct { off: u32, len: u32 };

    const KeyContext = struct {
        sets: *const std.ArrayListUnmanaged(u32),
        pub fn hash(ctx: KeyContext, k: Key) u64 {
            return std.hash.Wyhash.hash(0, std.mem.sliceAsBytes(ctx.sets.items[k.off..][0..k.len]));
        }
        pub fn eql(ctx: KeyContext, x: Key, y: Key) bool {
            return std.mem.eql(u32, ctx.sets.items[x.off..][0..x.len], ctx.sets.items[y.off..][0..y.len]);
        }
    };

    const Adapted = struct {
        sets: *const std.ArrayListUnmanaged(u32),
        pub fn hash(_: Adapted, k: []const u32) u64 {
            return std.hash.Wyhash.hash(0, std.mem.sliceAsBytes(k));
        }
        pub fn eql(ctx: Adapted, x: []const u32, y: Key) bool {
            return std.mem.eql(u32, x, ctx.sets.items[y.off..][0..y.len]);
        }
    };

    fn create(gpa: Allocator, owner: *const LineDfa) !*Cache {
        const c = try gpa.create(Cache);
        c.* = .{ .owner = owner, .gpa = gpa, .marks = try gpa.alloc(u32, owner.insts.len) };
        @memset(c.marks, 0);
        try c.reset();
        return c;
    }

    fn destroy(self: *Cache) void {
        self.trans.deinit(self.gpa);
        self.sets.deinit(self.gpa);
        self.info.deinit(self.gpa);
        self.map.deinit(self.gpa);
        self.stack.deinit(self.gpa);
        self.recorded.deinit(self.gpa);
        self.saved.deinit(self.gpa);
        self.gpa.free(self.marks);
        self.gpa.destroy(self);
    }

    fn reset(self: *Cache) CacheError!void {
        self.trans.clearRetainingCapacity();
        self.sets.clearRetainingCapacity();
        self.info.clearRetainingCapacity();
        self.map.clearRetainingCapacity();
        const d = self.owner;
        self.beginClosure();
        self.closure(d.start, true, false);
        self.start_bol = try self.intern(true);
        self.beginClosure();
        self.closure(d.start, false, false);
        self.start_mid = try self.intern(false);
        try self.computeAccel();
    }

    /// Decide whether the unanchored start state is worth skipping with a
    /// vectorized scan for the bytes that leave it.
    fn computeAccel(self: *Cache) CacheError!void {
        const d = self.owner;
        self.accel_sid = NO_STATE;
        const sid = self.start_mid;
        if (self.info.items[sid / d.stride].accepting) return;
        var escape: [256]bool = @splat(false);
        var density: f64 = 0;
        var seen: [256]bool = @splat(false);
        for (0..256) |b| {
            const cls = d.classes[b];
            if (!seen[cls]) {
                seen[cls] = true;
                var cur = sid;
                _ = try self.computeTransition(&cur, @intCast(b));
                if (cur != sid) return; // cache was cleared; keep it simple
            }
            const t = self.trans.items[sid + cls];
            if (t != sid) {
                escape[b] = true;
                density += std.math.exp2(-@as(f64, @floatFromInt(freq_cost[b])) / 8.0);
            }
        }
        if (density > ACCEL_MAX_DENSITY) return;
        self.accel = simd.ByteSet.init(&escape);
        self.accel_sid = sid;
        // Tag the already computed self-loops.
        for (self.trans.items[sid..][0..d.stride]) |*t| {
            if (t.* == sid) t.* = sid | ACCEL_TAG;
        }
    }

    fn beginClosure(self: *Cache) void {
        self.generation +%= 1;
        if (self.generation == 0) {
            @memset(self.marks, 0);
            self.generation = 1;
        }
        self.recorded.clearRetainingCapacity();
    }

    /// Epsilon closure from `root`, recording consuming/eol/match instructions.
    fn closure(self: *Cache, root: u32, bol: bool, eol: bool) void {
        const insts = self.owner.insts;
        self.stack.clearRetainingCapacity();
        self.stack.append(self.gpa, root) catch {
            self.failed = true;
            return;
        };
        while (self.stack.pop()) |id| {
            if (self.marks[id] == self.generation) continue;
            self.marks[id] = self.generation;
            const inst = insts[id];
            switch (inst.op) {
                .eps => self.pushStack(inst.next),
                .split => {
                    self.pushStack(inst.alt);
                    self.pushStack(inst.next);
                },
                .bol => if (bol) self.pushStack(inst.next),
                .eol => {
                    self.record(id);
                    if (eol) self.pushStack(inst.next);
                },
                .sparse, .match => self.record(id),
            }
        }
    }

    fn pushStack(self: *Cache, id: u32) void {
        if (self.marks[id] == self.generation) return;
        self.stack.append(self.gpa, id) catch {
            self.failed = true;
        };
    }

    fn record(self: *Cache, id: u32) void {
        self.recorded.append(self.gpa, id) catch {
            self.failed = true;
        };
    }

    /// Intern the recorded set as a state; returns its premultiplied id.
    fn intern(self: *Cache, is_bol_in: bool) CacheError!u32 {
        if (self.failed) return error.OutOfMemory;
        const is_bol = is_bol_in and self.owner.has_bol;
        std.sort.pdq(u32, self.recorded.items, {}, std.sort.asc(u32));
        // Key = sorted set followed by a context marker.
        try self.recorded.append(self.gpa, if (is_bol) 1 else 0);
        const key = self.recorded.items;
        const gop = try self.map.getOrPutContextAdapted(self.gpa, key, Adapted{ .sets = &self.sets }, KeyContext{ .sets = &self.sets });
        if (gop.found_existing) return gop.value_ptr.*;
        const off: u32 = @intCast(self.sets.items.len);
        try self.sets.appendSlice(self.gpa, key);
        gop.key_ptr.* = .{ .off = off, .len = @intCast(key.len) };
        const stride = self.owner.stride;
        const sid: u32 = @intCast(self.info.items.len * stride);
        var accepting = false;
        for (key[0 .. key.len - 1]) |id| if (self.owner.insts[id].op == .match) {
            accepting = true;
        };
        try self.info.append(self.gpa, .{ .set_off = off, .set_len = @intCast(key.len - 1), .accepting = accepting, .is_bol = is_bol });
        try self.trans.appendNTimes(self.gpa, UNKNOWN, stride);
        gop.value_ptr.* = sid;
        return sid;
    }

    fn stateSet(self: *Cache, sid: u32) []const u32 {
        const inf = self.info.items[sid / self.owner.stride];
        return self.sets.items[inf.set_off..][0..inf.set_len];
    }

    fn eolAccepts(self: *Cache, sid: u32) bool {
        const idx = sid / self.owner.stride;
        const inf = &self.info.items[idx];
        if (inf.eoi != .unknown) return inf.eoi == .yes;
        const insts = self.owner.insts;
        var yes = inf.accepting;
        if (!yes) {
            const set = self.sets.items[inf.set_off..][0..inf.set_len];
            self.saved.clearRetainingCapacity();
            self.saved.appendSlice(self.gpa, set) catch {
                self.failed = true;
                return false;
            };
            self.beginClosure();
            for (self.saved.items) |id| if (insts[id].op == .eol) self.closure(insts[id].next, inf.is_bol, true);
            for (self.recorded.items) |id| if (insts[id].op == .match) {
                yes = true;
                break;
            };
        }
        self.info.items[idx].eoi = if (yes) .yes else .no;
        return yes;
    }

    /// Compute and store the transition for (sid, byte). May clear the cache,
    /// in which case `sid.*` is updated to the equivalent state.
    fn computeTransition(self: *Cache, sid: *u32, byte: u8) CacheError!u32 {
        const d = self.owner;
        const cls = d.classes[byte];
        if (byte == '\n') {
            const r = if (self.eolAccepts(sid.*))
                MATCH_BEFORE
            else if (self.start_bol == self.accel_sid)
                self.start_bol | ACCEL_TAG
            else
                self.start_bol;
            self.trans.items[sid.* + cls] = r;
            return r;
        }
        if (self.info.items[sid.* / d.stride].accepting) {
            self.trans.items[sid.* + cls] = MATCH_BEFORE;
            return MATCH_BEFORE;
        }
        if (self.info.items.len >= MAX_CACHE_STATES) {
            // Preserve the current state's set across a full clear.
            self.clears += 1;
            if (self.clears > MAX_CLEARS) return error.GaveUp;
            const was_bol = self.info.items[sid.* / d.stride].is_bol;
            self.saved.clearRetainingCapacity();
            try self.saved.appendSlice(self.gpa, self.stateSet(sid.*));
            try self.reset();
            self.beginClosure();
            try self.recorded.appendSlice(self.gpa, self.saved.items);
            sid.* = try self.intern(was_bol);
        }
        const set_inf = self.info.items[sid.* / d.stride];
        self.saved.clearRetainingCapacity();
        try self.saved.appendSlice(self.gpa, self.sets.items[set_inf.set_off..][0..set_inf.set_len]);
        self.beginClosure();
        for (self.saved.items) |id| {
            const inst = d.insts[id];
            if (inst.op != .sparse) continue;
            for (d.ranges[inst.range_start..][0..inst.range_len]) |r| {
                if (byte >= r.lo and byte <= r.hi) self.closure(r.next, false, false);
            }
        }
        self.closure(d.start, false, false); // unanchored restart
        const target = try self.intern(false);
        const r = if (self.info.items[target / d.stride].accepting)
            target | MATCH_TAG
        else if (target == self.accel_sid)
            target | ACCEL_TAG
        else
            target;
        self.trans.items[sid.* + cls] = r;
        return r;
    }
};

threadlocal var tl_cache: ?*Cache = null;

pub const SearchError = error{ GaveUp, OutOfMemory };

pub const LineDfa = struct {
    insts: []const Inst,
    ranges: []const ByteRange,
    start: u32,
    classes: [256]u8,
    stride: u32,
    has_bol: bool,
    prefilter: ?Prefilter,
    arena: std.heap.ArenaAllocator,

    pub const Options = struct {
        ignore_case: bool = false,
        word: bool = false,
    };

    pub fn compile(gpa: Allocator, pattern: []const u8, options: Options) !?*LineDfa {
        var arena = std.heap.ArenaAllocator.init(gpa);
        errdefer arena.deinit();
        const a = arena.allocator();

        var p: Parser = .{ .a = a, .pattern = pattern, .ignore_case = options.ignore_case };
        var root = p.parseExpr() catch |err| switch (err) {
            error.OutOfMemory => return err,
            error.Unsupported => {
                arena.deinit();
                return null;
            },
        };
        if (p.pos != pattern.len) {
            arena.deinit();
            return null;
        }
        const body = root;
        if (options.word) {
            // (?:^|\W) body (?:$|\W)
            var nw = try wordClass(a);
            try nw.negate(a);
            const nw_id = try p.addClass(nw, false);
            const bol = try p.addNode(.bol);
            const eol = try p.addNode(.eol);
            const pre_items = try a.dupe(u32, &.{ bol, nw_id });
            const pre = try p.addNode(.{ .alt = pre_items });
            const post_items = try a.dupe(u32, &.{ eol, nw_id });
            const post = try p.addNode(.{ .alt = post_items });
            root = try p.addNode(.{ .concat = try a.dupe(u32, &.{ pre, body, post }) });
        }

        var c: Compiler = .{ .a = a, .nodes = p.nodes.items, .classes = p.classes.items };
        const match = c.push(.{ .op = .match }) catch {
            arena.deinit();
            return null;
        };
        const start = c.emit(root, match) catch |err| switch (err) {
            error.OutOfMemory => return err,
            error.Unsupported => {
                arena.deinit();
                return null;
            },
        };

        // Byte equivalence classes; '\n' always gets its own class.
        var boundary: [257]bool = @splat(false);
        boundary[0] = true;
        boundary['\n'] = true;
        boundary['\n' + 1] = true;
        for (c.ranges.items) |r| {
            boundary[r.lo] = true;
            boundary[@as(usize, r.hi) + 1] = true;
        }
        var classes: [256]u8 = undefined;
        var n: u32 = 0;
        for (0..256) |b| {
            if (b > 0 and boundary[b]) n += 1;
            classes[b] = @intCast(n);
        }
        const nclasses = n + 1;
        const stride = std.math.ceilPowerOfTwo(u32, nclasses) catch unreachable;

        // Prefilter from the pattern body (never the -w context).
        var ex: Extractor = .{ .a = a, .nodes = p.nodes.items, .classes = p.classes.items };
        const info = try ex.extract(body);
        var req = info.req;
        if (info.exact) |e| if (Extractor.better(e, req)) {
            req = e;
        };
        var prefilter: ?Prefilter = null;
        if (req) |set| {
            if (set.items.len > 0 and !set.hasEmpty() and prefilterCost(set) < 0.9) {
                if (set.items.len == 1) {
                    prefilter = .{ .memmem = set.items[0] };
                } else if (isAsciiCaseClosure(set)) |first| {
                    const lower = try a.alloc(u8, first.len);
                    for (first, 0..) |b, i| lower[i] = std.ascii.toLower(b);
                    prefilter = .{ .memmem_ci = lower };
                } else if (set.items.len <= 8) {
                    prefilter = .{ .teddy = .{ .lits = set.items, .plan = simd.prepareSmallLiteralPlan(set.items, false) } };
                } else {
                    prefilter = .{ .ac = try aho_corasick.AhoCorasick.compile(a, set.items) };
                }
            }
        }

        var has_bol = false;
        for (c.insts.items) |inst| if (inst.op == .bol) {
            has_bol = true;
        };
        const self = try gpa.create(LineDfa);
        self.* = .{
            .has_bol = has_bol,
            .insts = c.insts.items,
            .ranges = c.ranges.items,
            .start = start,
            .classes = classes,
            .stride = stride,
            .prefilter = prefilter,
            .arena = arena,
        };
        return self;
    }

    pub fn destroy(self: *LineDfa, gpa: Allocator) void {
        if (tl_cache) |c| if (c.owner == self) {
            c.destroy();
            tl_cache = null;
        };
        self.arena.deinit();
        gpa.destroy(self);
    }

    pub fn hasPrefilter(self: *const LineDfa) bool {
        return self.prefilter != null;
    }

    fn cache(self: *const LineDfa) SearchError!*Cache {
        if (tl_cache) |c| {
            if (c.owner == self) return c;
            c.destroy();
            tl_cache = null;
        }
        const c = try Cache.create(std.heap.smp_allocator, self);
        tl_cache = c;
        return c;
    }

    /// End offset of the first match in `hay[start..]`, or null. Matches
    /// never span '\n', so the returned end identifies the first matching line.
    pub fn findEnd(self: *const LineDfa, hay: []const u8, start: usize) SearchError!?usize {
        if (start > hay.len) return null;
        const c = try self.cache();
        if (c.failed) return error.GaveUp;
        const pf = if (self.prefilter) |*prepared| prepared else return self.run(c, hay, start, hay.len);
        var pos = start;
        while (pos <= hay.len) {
            const cand = pf.find(hay, pos) orelse return null;
            const ls = if (std.mem.lastIndexOfScalar(u8, hay[pos..cand], '\n')) |nl| pos + nl + 1 else pos;
            const le = if (simd.findNewline(hay[cand..])) |nl| cand + nl else hay.len;
            if (try self.run(c, hay, ls, le)) |end| return end;
            if (le >= hay.len) return null;
            pos = le + 1;
        }
        return null;
    }

    /// Number of lines in `hay[start..]` containing a match (`hay` holds
    /// complete lines; a trailing newline does not start another line).
    pub fn countLines(self: *const LineDfa, hay: []const u8, start: usize) SearchError!usize {
        const c = try self.cache();
        if (c.failed) return error.GaveUp;
        var count: usize = 0;
        var pos = start;
        while (pos < hay.len or (pos == hay.len and pos == start and hay.len == 0)) {
            const end: usize = blk: {
                if (self.prefilter) |*pf| {
                    const cand = pf.find(hay, pos) orelse return count;
                    const ls = if (std.mem.lastIndexOfScalar(u8, hay[pos..cand], '\n')) |nl| pos + nl + 1 else pos;
                    const le = if (simd.findNewline(hay[cand..])) |nl| cand + nl else hay.len;
                    if (try self.run(c, hay, ls, le)) |e| break :blk e;
                    if (le >= hay.len) return count;
                    pos = le + 1;
                    continue;
                }
                break :blk (try self.run(c, hay, pos, hay.len)) orelse return count;
            };
            if (end == hay.len and hay.len > 0 and hay[hay.len - 1] == '\n') return count;
            count += 1;
            const nl = simd.findNewline(hay[end..]) orelse return count;
            pos = end + nl + 1;
        }
        return count;
    }

    fn run(self: *const LineDfa, c: *Cache, hay: []const u8, start: usize, end: usize) SearchError!?usize {
        var sid: u32 = if (start == 0 or hay[start - 1] == '\n') c.start_bol else c.start_mid;
        if (c.info.items[sid / self.stride].accepting) return start;
        const cls = &self.classes;
        var pos = start;
        if (sid == c.accel_sid) pos = simd.findByteSet(hay[0..end], pos, &c.accel) orelse end;
        while (true) {
            var trans = c.trans.items.ptr;
            while (pos + 4 <= end) {
                const n0 = trans[sid + cls[hay[pos]]];
                if (n0 >= SPECIAL) break;
                const n1 = trans[n0 + cls[hay[pos + 1]]];
                if (n1 >= SPECIAL) {
                    sid = n0;
                    pos += 1;
                    break;
                }
                const n2 = trans[n1 + cls[hay[pos + 2]]];
                if (n2 >= SPECIAL) {
                    sid = n1;
                    pos += 2;
                    break;
                }
                const n3 = trans[n2 + cls[hay[pos + 3]]];
                if (n3 >= SPECIAL) {
                    sid = n2;
                    pos += 3;
                    break;
                }
                sid = n3;
                pos += 4;
            }
            if (pos >= end) break;
            var n = trans[sid + cls[hay[pos]]];
            if (n == UNKNOWN) {
                n = c.computeTransition(&sid, hay[pos]) catch |err| switch (err) {
                    error.GaveUp => {
                        c.failed = true;
                        return error.GaveUp;
                    },
                    else => return error.OutOfMemory,
                };
                trans = c.trans.items.ptr;
            }
            if (n >= MATCH_TAG) {
                if (n == MATCH_BEFORE) return pos;
                return pos + 1;
            }
            if (n >= ACCEL_TAG) {
                sid = n & ~ACCEL_TAG;
                pos = simd.findByteSet(hay[0..end], pos + 1, &c.accel) orelse end;
                continue;
            }
            sid = n;
            pos += 1;
        }
        // End of input or of the candidate line: '$' holds here.
        if (c.eolAccepts(sid)) return end;
        if (c.failed) return error.GaveUp;
        return null;
    }
};

// ============================================================================
// Tests
// ============================================================================

fn testFind(pattern: []const u8, opts: LineDfa.Options, hay: []const u8) !?usize {
    const d = (try LineDfa.compile(std.testing.allocator, pattern, opts)) orelse return error.TestUnexpectedResult;
    defer d.destroy(std.testing.allocator);
    return d.findEnd(hay, 0);
}

test "linedfa basics" {
    try std.testing.expectEqual(@as(?usize, 3), try testFind("abc", .{}, "abc"));
    try std.testing.expectEqual(@as(?usize, null), try testFind("abd", .{}, "abc\nab\nd"));
    try std.testing.expectEqual(@as(?usize, 6), try testFind("^ab$", .{}, "abc\nab\nd"));
    try std.testing.expectEqual(@as(?usize, 0), try testFind("^", .{}, "x"));
    try std.testing.expectEqual(@as(?usize, 4), try testFind("^$", .{}, "abc\n\nx"));
    try std.testing.expectEqual(@as(?usize, 17), try testFind(
        \\\w+\s+Holmes
    , .{}, "x\nSherlock Holmes\n"));
    try std.testing.expectEqual(@as(?usize, 2), try testFind("é", .{ .ignore_case = true }, "É"));
    try std.testing.expectEqual(@as(?usize, 3), try testFind("k", .{ .ignore_case = true }, "\xe2\x84\xaa"));
    try std.testing.expectEqual(@as(?usize, null), try testFind("foo", .{ .word = true }, "foobar\nxfoo"));
    try std.testing.expectEqual(@as(?usize, 12), try testFind("foo", .{ .word = true }, "foobar\nx foo"));
    try std.testing.expectEqual(@as(?usize, null), try testFind("[^a]", .{}, "a\naa\n\xff"));
    try std.testing.expectEqual(@as(?usize, 2), try testFind("a{2,3}", .{}, "aa"));
    try std.testing.expectEqual(@as(?usize, null), try testFind("a{3}", .{}, "aa\naa"));
}

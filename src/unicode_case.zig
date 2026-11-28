//! Canonicalization for Unicode simple case-fold equivalence classes.
//!
//! Generated from regex-syntax 0.8.11 `case_folding_simple.rs`, produced by
//! `ucd-generate case-folding-simple ucd-16.0.0 --chars --all-pairs`
//! (Unicode 16.0.0). Each class is represented by its smallest code point.

pub const firsts = [_]u21{
    0x61,    0xE0,    0xF8,   0x101,   0x133,   0x13A,   0x14B,   0x178,   0x17A,   0x17F,   0x183,   0x188,
    0x18C,   0x192,   0x199,  0x1A1,   0x1A8,   0x1AD,   0x1B0,   0x1B4,   0x1B9,   0x1BD,   0x1C5,   0x1C6,
    0x1C8,   0x1C9,   0x1CB,  0x1CC,   0x1CE,   0x1DD,   0x1DF,   0x1F2,   0x1F3,   0x1F5,   0x1F6,   0x1F7,
    0x1F9,   0x220,   0x223,  0x23C,   0x23D,   0x242,   0x243,   0x247,   0x253,   0x254,   0x256,   0x259,
    0x25B,   0x260,   0x263,  0x268,   0x269,   0x26F,   0x272,   0x275,   0x280,   0x283,   0x288,   0x289,
    0x28A,   0x28C,   0x292,  0x371,   0x377,   0x399,   0x39C,   0x3AC,   0x3AD,   0x3B1,   0x3B9,   0x3BA,
    0x3BC,   0x3BD,   0x3C2,  0x3C3,   0x3CC,   0x3CD,   0x3D0,   0x3D1,   0x3D5,   0x3D6,   0x3D7,   0x3D9,
    0x3F0,   0x3F1,   0x3F3,  0x3F4,   0x3F5,   0x3F8,   0x3F9,   0x3FB,   0x3FD,   0x430,   0x450,   0x461,
    0x48B,   0x4C2,   0x4CF,  0x4D1,   0x561,   0x13F8,  0x1C80,  0x1C81,  0x1C82,  0x1C83,  0x1C85,  0x1C86,
    0x1C87,  0x1C8A,  0x1C90, 0x1CBD,  0x1E01,  0x1E9B,  0x1E9E,  0x1EA1,  0x1F08,  0x1F18,  0x1F28,  0x1F38,
    0x1F48,  0x1F59,  0x1F68, 0x1F88,  0x1F98,  0x1FA8,  0x1FB8,  0x1FBA,  0x1FBC,  0x1FBE,  0x1FC8,  0x1FCC,
    0x1FD3,  0x1FD8,  0x1FDA, 0x1FE3,  0x1FE8,  0x1FEA,  0x1FEC,  0x1FF8,  0x1FFA,  0x1FFC,  0x2126,  0x212A,
    0x212B,  0x214E,  0x2170, 0x2184,  0x24D0,  0x2C30,  0x2C61,  0x2C62,  0x2C63,  0x2C64,  0x2C65,  0x2C66,
    0x2C68,  0x2C6D,  0x2C6E, 0x2C6F,  0x2C70,  0x2C73,  0x2C76,  0x2C7E,  0x2C81,  0x2CEC,  0x2CF3,  0x2D00,
    0x2D27,  0x2D2D,  0xA641, 0xA64A,  0xA64B,  0xA64D,  0xA681,  0xA723,  0xA733,  0xA77A,  0xA77D,  0xA77F,
    0xA78C,  0xA78D,  0xA791, 0xA797,  0xA7AA,  0xA7AB,  0xA7AC,  0xA7AD,  0xA7AE,  0xA7B0,  0xA7B1,  0xA7B2,
    0xA7B5,  0xA7C4,  0xA7C5, 0xA7C6,  0xA7C8,  0xA7CB,  0xA7CD,  0xA7D1,  0xA7D7,  0xA7DC,  0xA7F6,  0xAB53,
    0xAB70,  0xFB06,  0xFF41, 0x10428, 0x104D8, 0x10597, 0x105A3, 0x105B3, 0x105BB, 0x10CC0, 0x10D70, 0x118C0,
    0x16E60, 0x1E922,
};

pub const lasts = [_]u21{
    0x7A,    0xF6,    0xFE,   0x12F,   0x137,   0x148,   0x177,   0x178,   0x17E,   0x17F,   0x185,   0x188,
    0x18C,   0x192,   0x199,  0x1A5,   0x1A8,   0x1AD,   0x1B0,   0x1B6,   0x1B9,   0x1BD,   0x1C5,   0x1C6,
    0x1C8,   0x1C9,   0x1CB,  0x1CC,   0x1DC,   0x1DD,   0x1EF,   0x1F2,   0x1F3,   0x1F5,   0x1F6,   0x1F7,
    0x21F,   0x220,   0x233,  0x23C,   0x23D,   0x242,   0x243,   0x24F,   0x253,   0x254,   0x257,   0x259,
    0x25B,   0x260,   0x263,  0x268,   0x269,   0x26F,   0x272,   0x275,   0x280,   0x283,   0x288,   0x289,
    0x28B,   0x28C,   0x292,  0x373,   0x377,   0x399,   0x39C,   0x3AC,   0x3AF,   0x3B8,   0x3B9,   0x3BB,
    0x3BC,   0x3C1,   0x3C2,  0x3CB,   0x3CC,   0x3CE,   0x3D0,   0x3D1,   0x3D5,   0x3D6,   0x3D7,   0x3EF,
    0x3F0,   0x3F1,   0x3F3,  0x3F4,   0x3F5,   0x3F8,   0x3F9,   0x3FB,   0x3FF,   0x44F,   0x45F,   0x481,
    0x4BF,   0x4CE,   0x4CF,  0x52F,   0x586,   0x13FD,  0x1C80,  0x1C81,  0x1C82,  0x1C84,  0x1C85,  0x1C86,
    0x1C87,  0x1C8A,  0x1CBA, 0x1CBF,  0x1E95,  0x1E9B,  0x1E9E,  0x1EFF,  0x1F0F,  0x1F1D,  0x1F2F,  0x1F3F,
    0x1F4D,  0x1F5F,  0x1F6F, 0x1F8F,  0x1F9F,  0x1FAF,  0x1FB9,  0x1FBB,  0x1FBC,  0x1FBE,  0x1FCB,  0x1FCC,
    0x1FD3,  0x1FD9,  0x1FDB, 0x1FE3,  0x1FE9,  0x1FEB,  0x1FEC,  0x1FF9,  0x1FFB,  0x1FFC,  0x2126,  0x212A,
    0x212B,  0x214E,  0x217F, 0x2184,  0x24E9,  0x2C5F,  0x2C61,  0x2C62,  0x2C63,  0x2C64,  0x2C65,  0x2C66,
    0x2C6C,  0x2C6D,  0x2C6E, 0x2C6F,  0x2C70,  0x2C73,  0x2C76,  0x2C7F,  0x2CE3,  0x2CEE,  0x2CF3,  0x2D25,
    0x2D27,  0x2D2D,  0xA649, 0xA64A,  0xA64B,  0xA66D,  0xA69B,  0xA72F,  0xA76F,  0xA77C,  0xA77D,  0xA787,
    0xA78C,  0xA78D,  0xA793, 0xA7A9,  0xA7AA,  0xA7AB,  0xA7AC,  0xA7AD,  0xA7AE,  0xA7B0,  0xA7B1,  0xA7B2,
    0xA7C3,  0xA7C4,  0xA7C5, 0xA7C6,  0xA7CA,  0xA7CB,  0xA7CD,  0xA7D1,  0xA7DB,  0xA7DC,  0xA7F6,  0xAB53,
    0xABBF,  0xFB06,  0xFF5A, 0x1044F, 0x104FB, 0x105A1, 0x105B1, 0x105B9, 0x105BC, 0x10CF2, 0x10D85, 0x118DF,
    0x16E7F, 0x1E943,
};

pub const deltas = [_]i32{
    -32,    -32,    -32,    -1,     -1,     -1,     -1,     -121,   -1,     -300,   -1,     -1,
    -1,     -1,     -1,     -1,     -1,     -1,     -1,     -1,     -1,     -1,     -1,     -2,
    -1,     -2,     -1,     -2,     -1,     -79,    -1,     -1,     -2,     -1,     -97,    -56,
    -1,     -130,   -1,     -1,     -163,   -1,     -195,   -1,     -210,   -206,   -205,   -202,
    -203,   -205,   -207,   -209,   -211,   -211,   -213,   -214,   -218,   -218,   -218,   -69,
    -217,   -71,    -219,   -1,     -1,     -84,    -743,   -38,    -37,    -32,    -116,   -32,
    -775,   -32,    -31,    -32,    -64,    -63,    -62,    -57,    -47,    -54,    -8,     -1,
    -86,    -80,    -116,   -92,    -96,    -1,     -7,     -1,     -130,   -32,    -80,    -1,
    -1,     -1,     -15,    -1,     -48,    -8,     -6254,  -6253,  -6244,  -6242,  -6243,  -6236,
    -6181,  -1,     -3008,  -3008,  -1,     -59,    -7615,  -1,     -8,     -8,     -8,     -8,
    -8,     -8,     -8,     -8,     -8,     -8,     -8,     -74,    -9,     -7289,  -86,    -9,
    -7235,  -8,     -100,   -7219,  -8,     -112,   -7,     -128,   -126,   -9,     -7549,  -8415,
    -8294,  -28,    -16,    -1,     -26,    -48,    -1,     -10743, -3814,  -10727, -10795, -10792,
    -1,     -10780, -10749, -10783, -10782, -1,     -1,     -10815, -1,     -1,     -1,     -7264,
    -7264,  -7264,  -1,     -35266, -35267, -1,     -1,     -1,     -1,     -1,     -35332, -1,
    -1,     -42280, -1,     -1,     -42308, -42319, -42315, -42305, -42308, -42258, -42282, -42261,
    -1,     -48,    -42307, -35384, -1,     -42343, -1,     -1,     -1,     -42561, -1,     -928,
    -38864, -1,     -32,    -40,    -40,    -39,    -39,    -39,    -39,    -64,    -32,    -32,
    -32,    -34,
};

pub const stride_twos = [_]u8{
    0x78, 0x85, 0x08, 0x50, 0x50, 0x08, 0x00, 0x80, 0x00, 0x00, 0x08, 0x80,
    0x0B, 0x00, 0x09, 0x02, 0x00, 0x00, 0x00, 0x10, 0x30, 0xE4, 0xCB, 0x00,
    0x11, 0x01, 0x00, 0x00,
};

/// Returns the stable representative of `cp`'s simple-case-fold class.
/// Code points absent from the Unicode table are returned unchanged.
pub fn canonical(cp: u21) u21 {
    if (cp < 128) return if (cp >= 'a' and cp <= 'z') cp - 32 else cp;
    var low: usize = 0;
    var high: usize = firsts.len;
    while (low < high) {
        const mid = low + (high - low) / 2;
        if (cp < firsts[mid]) {
            high = mid;
        } else if (cp > lasts[mid]) {
            low = mid + 1;
        } else {
            const distance = cp - firsts[mid];
            const stride: u2 = if (stride_twos[mid / 8] & (@as(u8, 1) << @intCast(mid % 8)) != 0) 2 else 1;
            if (distance % stride == 0) {
                return @intCast(@as(i32, cp) + deltas[mid]);
            }
            return cp;
        }
    }
    return cp;
}

/// Enumerate the inverse of canonicalization without scanning Unicode. Each
/// table range is affine, so it contributes at most one equivalent scalar.
/// A small caller buffer bounds expansion; exhaustion must retain fallback.
pub fn equivalents(cp: u21, buffer: []u21) ?[]const u21 {
    if (buffer.len == 0) return null;
    const representative = canonical(cp);
    buffer[0] = representative;
    var len: usize = 1;
    for (firsts, lasts, deltas, 0..) |first, last, delta, i| {
        const candidate = @as(i32, representative) - delta;
        if (candidate < first or candidate > last) continue;
        const stride: u2 = if (stride_twos[i / 8] & (@as(u8, 1) << @intCast(i % 8)) != 0) 2 else 1;
        if (@mod(candidate - first, stride) != 0) continue;
        if (len == buffer.len) return null;
        buffer[len] = @intCast(candidate);
        len += 1;
    }
    return buffer[0..len];
}

const testing = @import("std").testing;

fn expectClass(comptime points: []const u21) !void {
    const expected = canonical(points[0]);
    for (points) |point| {
        try testing.expectEqual(expected, canonical(point));
        var buffer: [4]u21 = undefined;
        const expanded = equivalents(point, &buffer).?;
        try testing.expectEqual(points.len, expanded.len);
        for (points) |member| try testing.expect(@import("std").mem.indexOfScalar(u21, expanded, member) != null);
    }
}

test "representative case-fold classes" {
    try expectClass(&.{ 'A', 'a' });
    try expectClass(&.{ 'K', 'k', 'K' });
    try expectClass(&.{ 'S', 's', 'ſ' });
    try expectClass(&.{ 'µ', 'Μ', 'μ' });
    try expectClass(&.{ 'ß', 'ẞ' });
    try expectClass(&.{ 'Ա', 'ա' });
}

test "unrelated code points stay distinct" {
    try testing.expectEqual(@as(u21, '0'), canonical('0'));
    try testing.expectEqual(@as(u21, 0x1F600), canonical(0x1F600));
    try testing.expect(canonical('a') != canonical('b'));
    try testing.expect(canonical('µ') != canonical('m'));
}

test "inverse folding covers every table member and never truncates a class" {
    for (firsts, lasts) |first, last| {
        var cp = first;
        while (cp <= last) : (cp += 1) {
            var buffer: [4]u21 = undefined;
            const points = equivalents(cp, &buffer).?;
            try testing.expect(@import("std").mem.indexOfScalar(u21, points, cp) != null);
            for (points) |point| try testing.expectEqual(canonical(cp), canonical(point));
        }
    }
    var short: [2]u21 = undefined;
    try testing.expect(equivalents('K', &short) == null);
}

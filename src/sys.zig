//! Minimal OS layer. On Linux every operation is one raw syscall (no libc,
//! no std.Io vtable, which would pull ~110 KiB of unrelated code such as DNS
//! and process spawning into the binary). Other targets use libc.
const std = @import("std");
const builtin = @import("builtin");

pub const is_linux = builtin.os.tag == .linux;
const linux = std.os.linux;
const c = std.c;

pub const fd_t = std.posix.fd_t;
pub const cwd: fd_t = std.posix.AT.FDCWD;
pub const stdin: fd_t = 0;
pub const stdout: fd_t = 1;
pub const stderr: fd_t = 2;

pub const Error = error{
    FileNotFound,
    AccessDenied,
    NotDir,
    IsDir,
    BrokenPipe,
    NameTooLong,
    SymLinkLoop,
    ProcessFdQuotaExceeded,
    SystemResources,
    InputOutput,
    NoSpaceLeft,
    WouldBlock,
    Unexpected,
};

fn mapErrno(e: std.posix.E) Error {
    return switch (e) {
        .NOENT => error.FileNotFound,
        .ACCES, .PERM => error.AccessDenied,
        .NOTDIR => error.NotDir,
        .ISDIR => error.IsDir,
        .PIPE => error.BrokenPipe,
        .NAMETOOLONG => error.NameTooLong,
        .LOOP => error.SymLinkLoop,
        .MFILE, .NFILE => error.ProcessFdQuotaExceeded,
        .NOMEM => error.SystemResources,
        .IO => error.InputOutput,
        .NOSPC => error.NoSpaceLeft,
        .AGAIN => error.WouldBlock,
        else => error.Unexpected,
    };
}

inline fn linuxResult(rc: usize) Error!usize {
    const e = linux.errno(rc);
    if (e == .SUCCESS) return rc;
    return mapErrno(e);
}

inline fn libcResult(rc: anytype) Error!usize {
    if (rc < 0) return mapErrno(@enumFromInt(c._errno().*));
    return @intCast(rc);
}

pub const OpenKind = enum { file, directory, path_only };

pub fn openat(dirfd: fd_t, path: [*:0]const u8, kind: OpenKind) Error!fd_t {
    if (is_linux) {
        var flags: linux.O = .{ .CLOEXEC = true, .NOCTTY = true };
        switch (kind) {
            .file => {},
            .directory => flags.DIRECTORY = true,
            .path_only => flags.PATH = true,
        }
        while (true) {
            const rc = linux.openat(dirfd, path, flags, 0);
            if (linux.errno(rc) == .INTR) continue;
            return @intCast(try linuxResult(rc));
        }
    } else {
        var flags: c.O = .{ .CLOEXEC = true, .NOCTTY = true };
        if (kind == .directory) flags.DIRECTORY = true;
        while (true) {
            const rc = c.openat(dirfd, path, flags, @as(c.mode_t, 0));
            if (rc < 0 and @as(std.posix.E, @enumFromInt(c._errno().*)) == .INTR) continue;
            return @intCast(try libcResult(rc));
        }
    }
}

pub fn close(fd: fd_t) void {
    if (is_linux) _ = linux.close(fd) else _ = c.close(fd);
}

pub fn read(fd: fd_t, buf: []u8) Error!usize {
    while (true) {
        if (is_linux) {
            const rc = linux.read(fd, buf.ptr, buf.len);
            if (linux.errno(rc) == .INTR) continue;
            return linuxResult(rc);
        } else {
            const rc = c.read(fd, buf.ptr, buf.len);
            if (rc < 0 and @as(std.posix.E, @enumFromInt(c._errno().*)) == .INTR) continue;
            return libcResult(rc);
        }
    }
}

pub fn writeAll(fd: fd_t, bytes: []const u8) Error!void {
    var rest = bytes;
    while (rest.len > 0) {
        const n = blk: {
            if (is_linux) {
                const rc = linux.write(fd, rest.ptr, rest.len);
                if (linux.errno(rc) == .INTR) continue;
                break :blk try linuxResult(rc);
            } else {
                const rc = c.write(fd, rest.ptr, rest.len);
                if (rc < 0 and @as(std.posix.E, @enumFromInt(c._errno().*)) == .INTR) continue;
                break :blk try libcResult(rc);
            }
        };
        rest = rest[n..];
    }
}

pub const Kind = enum { file, directory, symlink, other };
pub const Stat = struct { kind: Kind, size: u64 };

fn kindFromMode(mode: u32) Kind {
    return switch (mode & 0o170000) {
        0o100000 => .file,
        0o040000 => .directory,
        0o120000 => .symlink,
        else => .other,
    };
}

/// stat(2) of `path` relative to `dirfd`, following symlinks unless `nofollow`.
pub fn statAt(dirfd: fd_t, path: [*:0]const u8, nofollow: bool) Error!Stat {
    if (is_linux) {
        var stx: linux.Statx = undefined;
        const flags: u32 = if (nofollow) linux.AT.SYMLINK_NOFOLLOW else 0;
        _ = try linuxResult(linux.statx(dirfd, path, flags, .{ .TYPE = true, .SIZE = true }, &stx));
        return .{ .kind = kindFromMode(stx.mode), .size = stx.size };
    } else {
        var st: c.Stat = undefined;
        const flags: u32 = if (nofollow) c.AT.SYMLINK_NOFOLLOW else 0;
        _ = try libcResult(c.fstatat(dirfd, path, &st, flags));
        return .{ .kind = kindFromMode(@intCast(st.mode)), .size = @intCast(st.size) };
    }
}

pub fn fstat(fd: fd_t) Error!Stat {
    if (is_linux) {
        var stx: linux.Statx = undefined;
        _ = try linuxResult(linux.statx(fd, "", linux.AT.EMPTY_PATH, .{ .TYPE = true, .SIZE = true }, &stx));
        return .{ .kind = kindFromMode(stx.mode), .size = stx.size };
    } else {
        var st: c.Stat = undefined;
        _ = try libcResult(c.fstat(fd, &st));
        return .{ .kind = kindFromMode(@intCast(st.mode)), .size = @intCast(st.size) };
    }
}

pub fn isatty(fd: fd_t) bool {
    if (is_linux) {
        var termios: linux.termios = undefined;
        return linux.errno(linux.ioctl(fd, linux.T.CGETS, @intFromPtr(&termios))) == .SUCCESS;
    } else {
        return c.isatty(fd) == 1;
    }
}

/// True when a short read(2) from a regular file on the filesystem holding
/// `fd` reliably means end-of-file. Pseudo filesystems such as procfs and
/// sysfs return partial reads mid-file, so only disk-backed and tmpfs-like
/// filesystems qualify.
pub fn shortReadMeansEof(fd: fd_t) bool {
    if (!is_linux) return false;
    // struct statfs begins with the f_type word on every Linux ABI.
    var st: [32]u64 align(8) = undefined;
    const rc = linux.syscall2(.fstatfs, @as(usize, @bitCast(@as(isize, fd))), @intFromPtr(&st));
    if (linux.errno(rc) != .SUCCESS) return false;
    const magic: u64 = st[0];
    return switch (magic & 0xFFFF_FFFF) {
        0xEF53, // ext2/3/4
        0x58465342, // xfs
        0x9123683E, // btrfs
        0x01021994, // tmpfs
        0x794C7630, // overlayfs
        0xF2F52010, // f2fs
        0x2FC12FC1, // zfs
        0x3153464A, // jfs
        0x52654973, // reiserfs
        0x4D44, // vfat
        0x5346544E, // ntfs
        0x2011BAB0, // exfat
        => true,
        else => false,
    };
}

// ----------------------------------------------------------------------------
// Directory listing
// ----------------------------------------------------------------------------

pub const DirEntry = struct {
    name: []const u8,
    kind: Kind,
    /// d_type was DT_UNKNOWN; caller must stat.
    unknown: bool,
};

/// Batched directory reader: one getdents64 per `buf.len` bytes of entries.
pub const DirReader = struct {
    fd: fd_t,
    buf: []align(8) u8,
    pos: usize = 0,
    end: usize = 0,
    dir: if (is_linux) void else ?*c.DIR = if (is_linux) {} else null,

    pub fn init(fd: fd_t, buf: []align(8) u8) DirReader {
        var r: DirReader = .{ .fd = fd, .buf = buf };
        if (!is_linux) r.dir = c.fdopendir(fd);
        return r;
    }

    pub fn deinit(self: *DirReader) void {
        if (!is_linux) {
            if (self.dir) |d| _ = c.closedir(d) else close(self.fd);
        } else close(self.fd);
    }

    pub fn next(self: *DirReader) Error!?DirEntry {
        if (is_linux) {
            while (true) {
                if (self.pos >= self.end) {
                    const n = try linuxResult(linux.getdents64(self.fd, self.buf.ptr, @intCast(@min(self.buf.len, std.math.maxInt(u31)))));
                    if (n == 0) return null;
                    self.pos = 0;
                    self.end = n;
                }
                const base = self.buf.ptr + self.pos;
                const reclen = std.mem.readInt(u16, base[16..18], .little);
                const dtype = base[18];
                const name_ptr: [*:0]const u8 = @ptrCast(base + 19);
                self.pos += reclen;
                const name = std.mem.span(name_ptr);
                if (name.len == 1 and name[0] == '.') continue;
                if (name.len == 2 and name[0] == '.' and name[1] == '.') continue;
                return .{ .name = name, .kind = kindFromDtype(dtype), .unknown = dtype == 0 };
            }
        } else {
            const d = self.dir orelse return error.Unexpected;
            while (c.readdir(d)) |ent| {
                const name = std.mem.sliceTo(@as([*:0]const u8, @ptrCast(&ent.name)), 0);
                if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) continue;
                return .{ .name = name, .kind = kindFromDtype(ent.type), .unknown = ent.type == 0 };
            }
            return null;
        }
    }

    fn kindFromDtype(t: u8) Kind {
        return switch (t) {
            8 => .file,
            4 => .directory,
            10 => .symlink,
            else => .other,
        };
    }
};

// ----------------------------------------------------------------------------
// Paths
// ----------------------------------------------------------------------------

/// Canonical absolute path (symlinks resolved), like realpath(3).
pub fn realpathAlloc(allocator: std.mem.Allocator, path: []const u8) ![]u8 {
    var zbuf: [std.fs.max_path_bytes + 1]u8 = undefined;
    if (path.len > std.fs.max_path_bytes) return error.NameTooLong;
    @memcpy(zbuf[0..path.len], path);
    zbuf[path.len] = 0;
    const pz: [*:0]const u8 = @ptrCast(&zbuf);
    if (is_linux) {
        const fd = try openat(cwd, pz, .path_only);
        defer close(fd);
        var link: [32]u8 = undefined;
        const proc = std.fmt.bufPrint(link[0 .. link.len - 1], "/proc/self/fd/{d}", .{fd}) catch unreachable;
        link[proc.len] = 0;
        var out: [std.fs.max_path_bytes]u8 = undefined;
        const rc = linux.readlinkat(cwd, @ptrCast(&link), &out, out.len);
        if (linux.errno(rc) == .SUCCESS) return allocator.dupe(u8, out[0..rc]);
        // No /proc: fall back to a lexical absolute path.
        return lexicalAbsolute(allocator, path);
    } else {
        var out: [std.fs.max_path_bytes]u8 = undefined;
        const r = c.realpath(pz, &out) orelse return error.FileNotFound;
        return allocator.dupe(u8, std.mem.span(r));
    }
}

fn lexicalAbsolute(allocator: std.mem.Allocator, path: []const u8) ![]u8 {
    var cwd_buf: [std.fs.max_path_bytes]u8 = undefined;
    const rc = linux.getcwd(&cwd_buf, cwd_buf.len);
    if (linux.errno(rc) != .SUCCESS) return error.Unexpected;
    const cwd_path = std.mem.sliceTo(&cwd_buf, 0);
    const joined = if (path.len > 0 and path[0] == '/')
        try allocator.dupe(u8, path)
    else
        try std.fs.path.join(allocator, &.{ cwd_path, path });
    defer allocator.free(joined);
    return std.fs.path.resolvePosix(allocator, &.{joined});
}

// ----------------------------------------------------------------------------
// Synchronization (futex on Linux, a spin/yield fallback elsewhere)
// ----------------------------------------------------------------------------

pub fn futexWait(word: *const std.atomic.Value(u32), expected: u32, timeout_ns: u64) void {
    if (is_linux) {
        const ts: linux.timespec = .{
            .sec = @intCast(timeout_ns / std.time.ns_per_s),
            .nsec = @intCast(timeout_ns % std.time.ns_per_s),
        };
        _ = linux.futex_4arg(&word.raw, .{ .cmd = .WAIT, .private = true }, expected, &ts);
    } else {
        if (word.load(.acquire) != expected) return;
        const ts: c.timespec = .{ .sec = 0, .nsec = @intCast(@min(timeout_ns, 200_000)) };
        _ = c.nanosleep(&ts, null);
    }
}

pub fn futexWake(word: *const std.atomic.Value(u32), count: u32) void {
    if (is_linux) {
        _ = linux.futex_3arg(&word.raw, .{ .cmd = .WAKE, .private = true }, count);
    }
}

/// Three-state futex mutex (Drepper, "Futexes Are Tricky").
pub const Mutex = struct {
    state: std.atomic.Value(u32) = .init(0),

    pub fn lock(self: *Mutex) void {
        if (self.state.cmpxchgStrong(0, 1, .acquire, .monotonic) == null) return;
        while (self.state.swap(2, .acquire) != 0) {
            futexWait(&self.state, 2, std.time.ns_per_s);
        }
    }

    pub fn unlock(self: *Mutex) void {
        if (self.state.swap(0, .release) == 2) futexWake(&self.state, 1);
    }
};

pub fn cpuCount() usize {
    return std.Thread.getCpuCount() catch 4;
}

test "sys basics" {
    try std.testing.expect(statAt(cwd, ".", false) catch null != null);
    var m: Mutex = .{};
    m.lock();
    m.unlock();
}

const std = @import("std");
const main = @import("main.zig");
const matcher_mod = @import("matcher.zig");
const reader = @import("reader.zig");
const output = @import("output.zig");
const gitignore = @import("gitignore.zig");
const deque = @import("deque.zig");
const simd = @import("simd.zig");
const sys = @import("sys.zig");

/// One immutable level in a directory's inherited ignore context. Nodes are
/// shared by child jobs and may cross worker threads through work stealing.
const IgnoreNode = struct {
    const allocator = std.heap.smp_allocator;

    ref_count: std.atomic.Value(usize),
    state: gitignore.GitignoreState,
    parent: ?*IgnoreNode,

    fn create(state: gitignore.GitignoreState, parent: ?*IgnoreNode) !*IgnoreNode {
        const node = try allocator.create(IgnoreNode);
        if (parent) |p| p.retain();
        node.* = .{
            .ref_count = std.atomic.Value(usize).init(1),
            .state = state,
            .parent = parent,
        };
        return node;
    }

    fn retain(self: *IgnoreNode) void {
        _ = self.ref_count.fetchAdd(1, .monotonic);
    }

    fn release(self: *IgnoreNode) void {
        if (self.ref_count.fetchSub(1, .acq_rel) != 1) return;

        const parent = self.parent;
        self.state.deinit();
        allocator.destroy(self);
        if (parent) |p| p.release();
    }
};

/// A unit of work: a directory to list, or an explicitly named file.
/// Files found while listing a directory are searched by the listing worker
/// through the open directory descriptor (no job allocation, no path walk).
pub const WorkItem = struct {
    const Kind = enum { directory, file };

    path: []const u8,
    depth: usize,
    kind: Kind,
    ignore_node: ?*IgnoreNode,

    const allocator = std.heap.smp_allocator;

    pub fn init(dir_path: []const u8, depth: usize) !*WorkItem {
        return initKind(dir_path, depth, .directory, null);
    }

    pub fn initFile(file_path: []const u8) !*WorkItem {
        return initKind(file_path, 0, .file, null);
    }

    fn initKind(path: []const u8, depth: usize, kind: Kind, ignore_node: ?*IgnoreNode) !*WorkItem {
        const owned_path = try allocator.dupe(u8, path);
        errdefer allocator.free(owned_path);
        const item = try allocator.create(WorkItem);
        item.* = .{ .path = owned_path, .depth = depth, .kind = kind, .ignore_node = ignore_node };
        if (ignore_node) |node| node.retain();
        return item;
    }

    pub fn deinit(self: *WorkItem) void {
        if (self.ignore_node) |node| node.release();
        allocator.free(self.path);
        allocator.destroy(self);
    }
};

/// A directory's searchable files, shared so idle workers can help with a
/// large directory instead of waiting for its lister. Files are claimed with
/// an atomic cursor; the directory descriptor lives until the last release.
const FileBatch = struct {
    ref_count: std.atomic.Value(u32),
    next: std.atomic.Value(u32),
    count: u32,
    dirfd: sys.fd_t,
    short_read_eof: bool,
    dir_path: []u8,
    /// NUL-terminated names, indexed by `offsets`.
    names: []u8,
    offsets: []u32,

    const allocator = std.heap.smp_allocator;

    fn retain(self: *FileBatch) void {
        _ = self.ref_count.fetchAdd(1, .monotonic);
    }

    fn release(self: *FileBatch) void {
        if (self.ref_count.fetchSub(1, .acq_rel) != 1) return;
        sys.close(self.dirfd);
        allocator.free(self.dir_path);
        allocator.free(self.names);
        allocator.free(self.offsets);
        allocator.destroy(self);
    }

    fn remaining(self: *const FileBatch) bool {
        return self.next.load(.monotonic) < self.count;
    }
};

/// Per-thread scratch state, reused across every directory and file.
const Worker = struct {
    walker: *ParallelWalker,
    id: usize,
    handle: deque.Worker(*WorkItem),
    slot: reader.BufferSlot,
    file_buf: output.FileBuffer,
    /// Names of the current directory's entries, NUL-terminated.
    names: std.ArrayListUnmanaged(u8) = .empty,
    entries: std.ArrayListUnmanaged(Entry) = .empty,
    path_buf: [std.fs.max_path_bytes + 1]u8 = undefined,
    dents: [32 * 1024]u8 align(8) = undefined,

    const Entry = struct { name_off: u32, name_len: u32, kind: sys.Kind, search: bool = false };

    fn deinit(self: *Worker) void {
        self.slot.deinit();
        self.file_buf.deinit();
        self.names.deinit(std.heap.smp_allocator);
        self.entries.deinit(std.heap.smp_allocator);
    }

    fn name(self: *const Worker, e: Entry) []const u8 {
        return self.names.items[e.name_off..][0..e.name_len];
    }

    fn nameZ(self: *const Worker, e: Entry) [*:0]const u8 {
        return @ptrCast(self.names.items.ptr + e.name_off);
    }
};

/// Parallel directory walker using work-stealing for load balancing
pub const ParallelWalker = struct {
    allocator: std.mem.Allocator,
    config: main.Config,
    pattern_matcher: *matcher_mod.Matcher,
    base_ignore_matcher: ?*const gitignore.GitignoreMatcher,
    out: *output.Output,

    num_threads: usize,
    deques: []*deque.Deque(*WorkItem),
    threads: []std.Thread,

    done: std.atomic.Value(bool),
    cancelled: std.atomic.Value(bool),
    /// Jobs queued or in progress; the walk ends when it drops to zero.
    pending: std.atomic.Value(usize),
    /// Futex word bumped whenever work is published or the walk ends.
    epoch: std.atomic.Value(u32),
    sleepers: std.atomic.Value(u32),

    had_error: std.atomic.Value(bool),
    broken_pipe: std.atomic.Value(bool),
    error_mutex: sys.Mutex,

    /// File batches other workers may help with (see FileBatch).
    batch_mutex: sys.Mutex = .{},
    batches: [MAX_BATCHES]?*FileBatch = @splat(null),
    batch_count: std.atomic.Value(u32) = .init(0),

    const MAX_BATCHES = 64;
    /// Directories with fewer searchable files are not worth sharing.
    const MIN_SHARED_FILES = 4;
    const READ_BUFFER_SIZE: usize = 256 * 1024;
    const LIST_BUFFER_SIZE: usize = 64 * 1024;

    pub fn init(
        allocator: std.mem.Allocator,
        config: main.Config,
        pattern_matcher: *matcher_mod.Matcher,
        ignore_matcher: ?*const gitignore.GitignoreMatcher,
        out: *output.Output,
    ) !*ParallelWalker {
        const num_threads = config.getNumThreads();

        const walker = try allocator.create(ParallelWalker);
        errdefer allocator.destroy(walker);

        const deques = try allocator.alloc(*deque.Deque(*WorkItem), num_threads);
        errdefer allocator.free(deques);
        var created: usize = 0;
        errdefer for (deques[0..created]) |dq| dq.deinit();
        for (0..num_threads) |i| {
            // Queue internals grow on worker threads; use a concurrent allocator.
            deques[i] = try deque.Deque(*WorkItem).init(std.heap.smp_allocator);
            created += 1;
        }

        const threads = try allocator.alloc(std.Thread, num_threads);
        errdefer allocator.free(threads);

        walker.* = .{
            .allocator = allocator,
            .config = config,
            .pattern_matcher = pattern_matcher,
            .base_ignore_matcher = ignore_matcher,
            .out = out,
            .num_threads = num_threads,
            .deques = deques,
            .threads = threads,
            .done = std.atomic.Value(bool).init(false),
            .cancelled = std.atomic.Value(bool).init(false),
            .pending = std.atomic.Value(usize).init(0),
            .epoch = std.atomic.Value(u32).init(0),
            .sleepers = std.atomic.Value(u32).init(0),
            .had_error = std.atomic.Value(bool).init(false),
            .broken_pipe = std.atomic.Value(bool).init(false),
            .error_mutex = .{},
        };
        return walker;
    }

    pub fn deinit(self: *ParallelWalker) void {
        for (self.deques) |dq| {
            var worker_handle = dq.worker();
            while (worker_handle.pop()) |item| item.deinit();
            dq.deinit();
        }
        self.allocator.free(self.deques);
        self.allocator.free(self.threads);
        self.allocator.destroy(self);
    }

    fn statPath(path: []const u8) sys.Error!sys.Stat {
        var zbuf: [std.fs.max_path_bytes + 1]u8 = undefined;
        if (path.len > std.fs.max_path_bytes) return error.NameTooLong;
        @memcpy(zbuf[0..path.len], path);
        zbuf[path.len] = 0;
        return sys.statAt(sys.cwd, @ptrCast(&zbuf), false);
    }

    /// Main entry point - walks all paths in parallel
    pub fn walk(self: *ParallelWalker) !void {
        var has_stdin = false;
        var work_count: usize = 0;
        for (self.config.paths, 0..) |_, input_index| {
            if (self.done.load(.acquire)) break;
            // The owner end of the deque is LIFO. Reverse initial insertion
            // for the one-worker path so explicit sources are searched in
            // command-line order.
            const path_index = if (self.num_threads == 1)
                self.config.paths.len - input_index - 1
            else
                input_index;
            const path = self.config.paths[path_index];
            if (std.mem.eql(u8, path, "-")) {
                has_stdin = true;
                continue;
            }

            const stat = statPath(path) catch |err| {
                self.recordError(path, err);
                continue;
            };
            const item = if (stat.kind == .directory)
                try WorkItem.init(path, 0)
            else blk: {
                if (!gitignore.matchesGlobPatterns(path, false, self.config.glob_patterns)) continue;
                // Keep the common one-file path on the caller thread to
                // preserve sub-millisecond startup.
                if (self.config.is_single_source) {
                    try self.searchFile(path);
                    continue;
                }
                break :blk try WorkItem.initFile(path);
            };
            _ = self.pending.fetchAdd(1, .seq_cst);
            var worker_handle = self.deques[work_count % self.num_threads].worker();
            worker_handle.push(item) catch |err| {
                item.deinit();
                return err;
            };
            work_count += 1;
        }

        if (work_count > 0) {
            if (self.num_threads == 1) {
                self.workerThreadFn(0);
            } else {
                var spawned: usize = 0;
                for (0..self.num_threads) |i| {
                    self.threads[i] = std.Thread.spawn(.{ .stack_size = 1024 * 1024 }, workerThreadFn, .{ self, i }) catch |err| {
                        self.finish();
                        for (self.threads[0..spawned]) |thread| thread.join();
                        return err;
                    };
                    spawned += 1;
                }
                for (self.threads) |thread| thread.join();
            }
        }

        // Process stdin AFTER files (so file output appears before blocking on stdin)
        if (has_stdin and !self.cancelled.load(.acquire) and !self.broken_pipe.load(.acquire)) {
            try self.searchStdin();
        }
        if (self.broken_pipe.load(.acquire)) return error.BrokenPipe;
        if (self.had_error.load(.acquire)) return error.SearchFailed;
    }

    /// End the walk and wake every sleeping worker.
    fn finish(self: *ParallelWalker) void {
        self.done.store(true, .seq_cst);
        _ = self.epoch.fetchAdd(1, .seq_cst);
        sys.futexWake(&self.epoch, std.math.maxInt(u32));
    }

    fn publish(self: *ParallelWalker, w: *Worker, item: *WorkItem) void {
        _ = self.pending.fetchAdd(1, .seq_cst);
        w.handle.push(item) catch |err| {
            self.recordError(item.path, err);
            item.deinit();
            self.completeJob();
            return;
        };
        if (self.sleepers.load(.seq_cst) != 0) {
            _ = self.epoch.fetchAdd(1, .seq_cst);
            sys.futexWake(&self.epoch, 1);
        }
    }

    fn completeJob(self: *ParallelWalker) void {
        if (self.pending.fetchSub(1, .seq_cst) == 1) self.finish();
    }

    fn anyQueued(self: *ParallelWalker) bool {
        for (self.deques) |dq| if (!dq.isEmpty()) return true;
        return false;
    }

    fn workerThreadFn(self: *ParallelWalker, worker_id: usize) void {
        const w = std.heap.smp_allocator.create(Worker) catch {
            self.recordError("worker", error.OutOfMemory);
            return;
        };
        defer std.heap.smp_allocator.destroy(w);
        w.* = .{
            .walker = self,
            .id = worker_id,
            .handle = self.deques[worker_id].worker(),
            .slot = .{
                .allocator = std.heap.smp_allocator,
                .initial_size = if (self.config.files_with_matches) LIST_BUFFER_SIZE else READ_BUFFER_SIZE,
            },
            .file_buf = output.FileBuffer.initResolved(
                std.heap.smp_allocator,
                self.config,
                self.out.colorEnabled(),
                self.out.headingEnabled(),
                self.out.lineNumbersEnabled(),
            ),
        };
        defer w.deinit();

        while (!self.done.load(.acquire)) {
            if (w.handle.pop() orelse self.trySteal(worker_id)) |item| {
                switch (item.kind) {
                    .directory => self.processDirectory(w, item),
                    .file => {
                        self.searchFile(item.path) catch |err| self.recordError(item.path, err);
                        item.deinit();
                    },
                }
                self.completeJob();
                continue;
            }

            if (self.batch_count.load(.acquire) != 0) {
                if (self.claimBatch()) |batch| {
                    self.consumeBatch(w, batch);
                    batch.release();
                    continue;
                }
            }

            // Brief spin: work often appears within microseconds.
            var found = false;
            for (0..64) |_| {
                std.atomic.spinLoopHint();
                if (self.anyQueued() or self.done.load(.acquire)) {
                    found = true;
                    break;
                }
            }
            if (found) continue;

            // Sleep until work is published or the walk ends. Registering as
            // a sleeper before re-checking closes the lost-wakeup window.
            const seen = self.epoch.load(.seq_cst);
            _ = self.sleepers.fetchAdd(1, .seq_cst);
            if (!self.anyQueued() and !self.done.load(.seq_cst) and !self.anyClaimable()) {
                sys.futexWait(&self.epoch, seen, 10 * std.time.ns_per_ms);
            }
            _ = self.sleepers.fetchSub(1, .seq_cst);
        }
    }

    fn trySteal(self: *ParallelWalker, worker_id: usize) ?*WorkItem {
        for (1..self.num_threads) |offset| {
            const target = (worker_id + offset) % self.num_threads;
            var stealer = self.deques[target].stealer();
            for (0..3) |_| {
                switch (stealer.steal()) {
                    .success => |item| return item,
                    .empty => break,
                    .retry => continue,
                }
            }
        }
        return null;
    }

    /// List one directory: queue subdirectories first so idle workers can
    /// steal them, then search this directory's files through its descriptor.
    fn processDirectory(self: *ParallelWalker, w: *Worker, work: *WorkItem) void {
        defer work.deinit();
        if (self.config.max_depth) |max| {
            if (work.depth >= max) return;
        }
        if (work.path.len + 2 > w.path_buf.len) {
            self.recordError(work.path, error.NameTooLong);
            return;
        }
        @memcpy(w.path_buf[0..work.path.len], work.path);
        w.path_buf[work.path.len] = 0;
        const dirfd = sys.openat(sys.cwd, @ptrCast(&w.path_buf), .directory) catch |err| {
            self.recordError(work.path, err);
            return;
        };
        var dir = sys.DirReader.init(dirfd, &w.dents);
        defer dir.deinit();

        // Snapshot the listing so the directory's own .gitignore (wherever it
        // appears) applies to every entry, and is only opened if present.
        const gpa = std.heap.smp_allocator;
        w.names.clearRetainingCapacity();
        w.entries.clearRetainingCapacity();
        var has_gitignore = false;
        while (true) {
            const entry = (dir.next() catch |err| {
                self.recordError(work.path, err);
                break;
            }) orelse break;
            var kind = entry.kind;
            if (entry.unknown) {
                const nz = w.names.items.len;
                w.names.appendSlice(gpa, entry.name) catch break;
                w.names.append(gpa, 0) catch break;
                const st = sys.statAt(dirfd, @ptrCast(w.names.items.ptr + nz), true) catch {
                    w.names.items.len = nz;
                    continue;
                };
                w.names.items.len = nz;
                kind = st.kind;
            }
            if (kind != .file and kind != .directory) continue;
            if (kind == .file and std.mem.eql(u8, entry.name, ".gitignore")) has_gitignore = true;
            const off: u32 = @intCast(w.names.items.len);
            w.names.appendSlice(gpa, entry.name) catch break;
            w.names.append(gpa, 0) catch break;
            w.entries.append(gpa, .{ .name_off = off, .name_len = @intCast(entry.name.len), .kind = kind }) catch break;
        }

        // The root's .gitignore and its ancestors are already in the immutable
        // base matcher. Every child loads only its own local file and shares its
        // parent's persistent state with any child jobs it creates.
        var effective_ignore = work.ignore_node;
        var local_node: ?*IgnoreNode = null;
        defer if (local_node) |node| node.release();
        if (self.base_ignore_matcher != null and work.depth > 0 and has_gitignore) {
            var local_state = gitignore.GitignoreState.init(
                std.heap.smp_allocator,
                if (work.ignore_node == null) self.base_ignore_matcher else null,
            );
            local_state.parent = if (work.ignore_node) |node| &node.state else null;
            var state_moved = false;
            defer if (!state_moved) local_state.deinit();
            local_state.loadFileAt(dirfd, ".gitignore", work.path) catch |err| {
                self.recordError(work.path, err);
            };
            if (local_state.localPatternCount() > 0) {
                local_node = IgnoreNode.create(local_state, work.ignore_node) catch |err| {
                    self.recordError(work.path, err);
                    return;
                };
                state_moved = true;
                effective_ignore = local_node;
            }
        }

        // Child paths are built in place after "<dir>/".
        var prefix_len = work.path.len;
        if (prefix_len == 0 or w.path_buf[prefix_len - 1] != '/') {
            w.path_buf[prefix_len] = '/';
            prefix_len += 1;
        }

        var any_files = false;
        for (w.entries.items) |*e| {
            if (self.done.load(.acquire)) return;
            const entry_name = w.name(e.*);
            const is_dir = e.kind == .directory;
            if (is_dir and gitignore.GitignoreMatcher.isCommonIgnoredDir(entry_name)) continue;
            if (prefix_len + entry_name.len >= w.path_buf.len) {
                self.recordError(entry_name, error.NameTooLong);
                continue;
            }
            @memcpy(w.path_buf[prefix_len..][0..entry_name.len], entry_name);
            const full_path = w.path_buf[0 .. prefix_len + entry_name.len];

            // As in ripgrep, the hidden-file filter applies only when no
            // ignore rule matched: `!.clang-format` whitelists a dotfile.
            const is_hidden = entry_name.len > 0 and entry_name[0] == '.';
            const ignore_match: ?bool = if (effective_ignore) |node|
                node.state.matched(full_path, is_dir)
            else if (self.base_ignore_matcher) |base|
                base.matched(full_path, is_dir)
            else
                null;
            const skip = if (ignore_match) |ignored| ignored else (is_hidden and !self.config.hidden);
            if (skip) continue;
            if (!gitignore.matchesGlobPatterns(full_path, is_dir, self.config.glob_patterns)) continue;

            if (is_dir) {
                const child = WorkItem.initKind(full_path, work.depth + 1, .directory, effective_ignore) catch |err| {
                    self.recordError(work.path, err);
                    continue;
                };
                self.publish(w, child);
            } else {
                e.search = true;
                any_files = true;
            }
        }
        if (!any_files) return;

        const short_read_eof = sys.shortReadMeansEof(dirfd);
        var file_count: u32 = 0;
        for (w.entries.items) |e| file_count += @intFromBool(e.search);
        if (self.num_threads > 1 and file_count >= MIN_SHARED_FILES) {
            if (self.makeBatch(w, work.path, dirfd, short_read_eof, file_count)) |batch| {
                dir.fd = -1; // the batch owns the descriptor now
                self.registerBatch(batch);
                self.consumeBatch(w, batch);
                self.unregisterBatch(batch);
                batch.release();
                return;
            }
        }
        for (w.entries.items) |e| {
            if (!e.search) continue;
            if (self.done.load(.acquire)) return;
            const entry_name = w.name(e);
            @memcpy(w.path_buf[prefix_len..][0..entry_name.len], entry_name);
            self.searchAt(w, dirfd, w.nameZ(e), w.path_buf[0 .. prefix_len + entry_name.len], short_read_eof);
        }
    }

    fn searchAt(self: *ParallelWalker, w: *Worker, dirfd: sys.fd_t, name_z: [*:0]const u8, full_path: []const u8, short_read_eof: bool) void {
        const fd = sys.openat(dirfd, name_z, .file) catch |err| {
            self.recordError(full_path, err);
            return;
        };
        var stream = reader.StreamingLineReader.initBorrowed(fd, &w.slot, short_read_eof) catch |err| {
            sys.close(fd);
            self.recordError(full_path, err);
            return;
        };
        defer stream.deinit();
        self.searchStream(&stream, full_path, &w.file_buf) catch |err| self.recordError(full_path, err);
    }

    fn makeBatch(self: *ParallelWalker, w: *Worker, dir_path: []const u8, dirfd: sys.fd_t, short_read_eof: bool, count: u32) ?*FileBatch {
        _ = self;
        const a = FileBatch.allocator;
        var names_len: usize = 0;
        for (w.entries.items) |e| if (e.search) {
            names_len += e.name_len + 1;
        };
        const batch = a.create(FileBatch) catch return null;
        const path = a.dupe(u8, dir_path) catch {
            a.destroy(batch);
            return null;
        };
        const names = a.alloc(u8, names_len) catch {
            a.free(path);
            a.destroy(batch);
            return null;
        };
        const offsets = a.alloc(u32, count) catch {
            a.free(names);
            a.free(path);
            a.destroy(batch);
            return null;
        };
        var pos: usize = 0;
        var i: usize = 0;
        for (w.entries.items) |e| {
            if (!e.search) continue;
            offsets[i] = @intCast(pos);
            @memcpy(names[pos..][0 .. e.name_len + 1], w.names.items[e.name_off..][0 .. e.name_len + 1]);
            pos += e.name_len + 1;
            i += 1;
        }
        batch.* = .{
            .ref_count = .init(1),
            .next = .init(0),
            .count = count,
            .dirfd = dirfd,
            .short_read_eof = short_read_eof,
            .dir_path = path,
            .names = names,
            .offsets = offsets,
        };
        return batch;
    }

    fn registerBatch(self: *ParallelWalker, batch: *FileBatch) void {
        self.batch_mutex.lock();
        defer self.batch_mutex.unlock();
        for (&self.batches) |*slot| if (slot.* == null) {
            batch.retain();
            slot.* = batch;
            _ = self.batch_count.fetchAdd(1, .release);
            break;
        };
        if (self.sleepers.load(.seq_cst) != 0) {
            _ = self.epoch.fetchAdd(1, .seq_cst);
            sys.futexWake(&self.epoch, std.math.maxInt(u32));
        }
    }

    fn unregisterBatch(self: *ParallelWalker, batch: *FileBatch) void {
        self.batch_mutex.lock();
        defer self.batch_mutex.unlock();
        for (&self.batches) |*slot| if (slot.* == batch) {
            slot.* = null;
            _ = self.batch_count.fetchSub(1, .release);
            batch.release();
            break;
        };
    }

    fn anyClaimable(self: *ParallelWalker) bool {
        if (self.batch_count.load(.seq_cst) == 0) return false;
        self.batch_mutex.lock();
        defer self.batch_mutex.unlock();
        for (self.batches) |maybe| if (maybe) |batch| {
            if (batch.remaining()) return true;
        };
        return false;
    }

    fn claimBatch(self: *ParallelWalker) ?*FileBatch {
        self.batch_mutex.lock();
        defer self.batch_mutex.unlock();
        for (self.batches) |maybe| if (maybe) |batch| {
            if (batch.remaining()) {
                batch.retain();
                return batch;
            }
        };
        return null;
    }

    /// Search files of `batch` until none remain unclaimed.
    fn consumeBatch(self: *ParallelWalker, w: *Worker, batch: *FileBatch) void {
        var prefix_len = batch.dir_path.len;
        @memcpy(w.path_buf[0..prefix_len], batch.dir_path);
        if (prefix_len == 0 or w.path_buf[prefix_len - 1] != '/') {
            w.path_buf[prefix_len] = '/';
            prefix_len += 1;
        }
        while (!self.done.load(.acquire)) {
            const i = batch.next.fetchAdd(1, .monotonic);
            if (i >= batch.count) break;
            const name_z: [*:0]const u8 = @ptrCast(batch.names.ptr + batch.offsets[i]);
            const name = std.mem.span(name_z);
            if (prefix_len + name.len >= w.path_buf.len) continue;
            @memcpy(w.path_buf[prefix_len..][0..name.len], name);
            self.searchAt(w, batch.dirfd, name_z, w.path_buf[0 .. prefix_len + name.len], batch.short_read_eof);
        }
    }

    fn recordError(self: *ParallelWalker, path: []const u8, err: anyerror) void {
        if (err == error.BrokenPipe) {
            self.broken_pipe.store(true, .release);
            self.finish();
            return;
        }
        self.had_error.store(true, .release);
        self.error_mutex.lock();
        defer self.error_mutex.unlock();
        main.eprint("zg: {s}: {s}\n", .{ path, @errorName(err) });
    }

    /// Search stdin for matches
    fn searchStdin(self: *ParallelWalker) !void {
        const buffer_size: usize = if (self.config.files_with_matches) LIST_BUFFER_SIZE else READ_BUFFER_SIZE;
        var stream = try reader.StreamingLineReader.initFileWithBuffer(std.heap.smp_allocator, sys.stdin, false, buffer_size);
        defer stream.deinit();
        simd.beginSource(true);
        defer simd.beginSource(false);
        try self.searchStream(&stream, "<stdin>", null);
    }

    /// Search an explicitly named file (mmap allowed for large regular files).
    fn searchFile(self: *ParallelWalker, path: []const u8) !void {
        const buffer_size: usize = if (self.config.files_with_matches) LIST_BUFFER_SIZE else READ_BUFFER_SIZE;
        var stream = try reader.StreamingLineReader.initWithOptions(std.heap.smp_allocator, path, false, buffer_size);
        defer stream.deinit();
        simd.beginSource(true);
        defer simd.beginSource(false);
        try self.searchStream(&stream, path, null);
    }

    /// Unified matching/output path for recursive files, explicit files and
    /// stdin. Keeping one implementation prevents mode-specific correctness
    /// and performance drift.
    fn searchStream(self: *ParallelWalker, stream: *reader.StreamingLineReader, path: []const u8, reusable: ?*output.FileBuffer) !void {
        if (self.config.quiet) {
            const QuietCallback = struct {
                walker: *ParallelWalker,

                pub fn call(ctx: *@This(), _: reader.StreamingLineReader.Line, _: usize, _: usize) !bool {
                    ctx.walker.out.markMatched();
                    ctx.walker.cancelled.store(true, .release);
                    ctx.walker.done.store(true, .release);
                    return false;
                }
            };
            var callback = QuietCallback{ .walker = self };
            _ = try stream.searchMatcher(
                self.pattern_matcher,
                &callback,
                false,
                false,
                false,
            );
            return;
        }

        if (self.config.count_only) {
            if (try stream.searchCountMatcher(self.pattern_matcher)) |count| {
                if (count > 0 and !(stream.isBinary() and stream.quitsOnBinary())) {
                    try self.out.printFileCount(path, count);
                }
                return;
            }
        }

        // For single-source searches, stream output directly for fast first-result time
        // For multi-file searches, buffer to prevent interleaved output
        if (self.config.is_single_source and !self.config.count_only and !self.config.files_with_matches) {
            const StreamCallback = struct {
                out: *output.Output,
                path: []const u8,
                pattern_matcher: *const matcher_mod.Matcher,

                pub fn call(ctx: *@This(), line: reader.StreamingLineReader.Line, match_start: usize, match_end: usize) !bool {
                    try ctx.out.writeMatchDirect(.{
                        .file_path = ctx.path,
                        .line_number = line.number,
                        .line_content = line.content,
                        .match_start = match_start,
                        .match_end = match_end,
                    }, ctx.pattern_matcher);
                    ctx.out.finishDirectMatch();
                    return true;
                }
            };

            var callback = StreamCallback{ .out = self.out, .path = path, .pattern_matcher = self.pattern_matcher };
            const found = try stream.searchMatcher(
                self.pattern_matcher,
                &callback,
                self.out.lineNumbersEnabled(),
                self.out.colorEnabled(),
                true,
            );
            try self.out.flushDirect();
            if (found) {
                if (stream.binaryByteOffset()) |offset| {
                    try self.out.printBinaryMessage(path, offset, stream.quitsOnBinary());
                }
            }
            return;
        }

        // Buffered path - for multi-file searches or count/files-with-matches modes
        // Output can grow larger than the input when every line matches and a
        // path prefix is added. Keep it out of the reset-only worker arena:
        // ArrayList growth there retains every superseded allocation until the
        // file finishes, causing large allocation and RSS spikes on dense data.
        var owned_buf = output.FileBuffer.initResolved(
            std.heap.smp_allocator,
            self.config,
            self.out.colorEnabled(),
            self.out.headingEnabled(),
            self.out.lineNumbersEnabled(),
        );
        defer owned_buf.deinit();
        const file_buf = reusable orelse &owned_buf;
        file_buf.reset();

        const Callback = struct {
            file_buf: *output.FileBuffer,
            path: []const u8,
            files_with_matches: bool,
            count_only: bool,
            pattern_matcher: *const matcher_mod.Matcher,

            pub fn call(ctx: *@This(), line: reader.StreamingLineReader.Line, match_start: usize, match_end: usize) !bool {
                if (ctx.count_only) {
                    ctx.file_buf.match_count += 1;
                    return true;
                }

                try ctx.file_buf.addMatchWithMatcher(.{
                    .file_path = ctx.path,
                    .line_number = line.number,
                    .line_content = line.content,
                    .match_start = match_start,
                    .match_end = match_end,
                }, ctx.pattern_matcher);
                return !ctx.files_with_matches;
            }
        };

        var callback = Callback{
            .file_buf = file_buf,
            .path = path,
            .files_with_matches = self.config.files_with_matches,
            .count_only = self.config.count_only,
            .pattern_matcher = self.pattern_matcher,
        };
        const found = try stream.searchMatcher(
            self.pattern_matcher,
            &callback,
            !self.config.count_only and self.out.lineNumbersEnabled(),
            self.out.colorEnabled() and !self.config.count_only and !self.config.files_with_matches,
            !self.config.count_only and !self.config.files_with_matches,
        );

        // Flush all buffered output in one mutex lock
        if (self.config.count_only) {
            if (file_buf.match_count > 0 and !(stream.isBinary() and stream.quitsOnBinary())) {
                try self.out.printFileCount(path, file_buf.match_count);
            }
        } else {
            try self.out.flushFileBuffer(file_buf);
            if (found and !self.config.files_with_matches) {
                if (stream.binaryByteOffset()) |offset| {
                    try self.out.printBinaryMessage(path, offset, stream.quitsOnBinary());
                }
            }
        }
    }
};

// ============================================================================
// Tests
// ============================================================================

test "WorkItem: init and deinit" {
    const allocator = std.testing.allocator;

    _ = allocator; // WorkItem uses its own thread-safe allocator
    const item = try WorkItem.init("/test/path", 5);
    defer item.deinit();

    try std.testing.expectEqualStrings("/test/path", item.path);
    try std.testing.expectEqual(@as(usize, 5), item.depth);
}

test "Thread-local arena allocator alignment" {
    // This test verifies that creating an arena allocator on a thread's stack
    // and using it for allocations works correctly - this was the root cause
    // of the alignment panic bug.
    const num_threads: usize = 4;
    const allocations_per_thread: usize = 100;

    var threads: [num_threads]std.Thread = undefined;
    var results: [num_threads]bool = [_]bool{false} ** num_threads;

    // Spawn threads that each create their own arena and do allocations
    for (0..num_threads) |i| {
        threads[i] = std.Thread.spawn(.{}, struct {
            fn threadFn(thread_results: *[num_threads]bool, thread_id: usize) void {
                // Create arena on this thread's stack - this must be properly aligned
                var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
                defer arena.deinit();

                const alloc = arena.allocator();

                // Do various allocations to test alignment
                var success = true;
                for (0..allocations_per_thread) |j| {
                    // Allocate slices of varying sizes
                    const size = (j + 1) * 8;
                    const slice = alloc.alloc(u8, size) catch {
                        success = false;
                        break;
                    };

                    // Verify the allocation is usable
                    @memset(slice, @truncate(j));
                    for (slice) |byte| {
                        if (byte != @as(u8, @truncate(j))) {
                            success = false;
                            break;
                        }
                    }
                    alloc.free(slice);

                    // Also test creating structs (like WorkItem)
                    const TestStruct = struct {
                        data: [64]u8,
                        ptr: ?*anyopaque,
                        value: usize,
                    };

                    const item = alloc.create(TestStruct) catch {
                        success = false;
                        break;
                    };
                    item.* = .{
                        .data = [_]u8{0} ** 64,
                        .ptr = null,
                        .value = j,
                    };
                    alloc.destroy(item);
                }

                thread_results[thread_id] = success;
            }
        }.threadFn, .{ &results, i }) catch {
            results[i] = false;
            continue;
        };
    }

    // Join all threads
    for (&threads) |*t| {
        t.join();
    }

    // Verify all threads succeeded
    for (results, 0..) |result, i| {
        if (!result) {
            std.debug.print("Thread {d} failed\n", .{i});
        }
        try std.testing.expect(result);
    }
}

test "ParallelWalker: init and deinit" {
    const allocator = std.testing.allocator;

    const config = main.Config{
        .pattern = "test",
        .paths = &[_][]const u8{"."},
        .num_threads = 4,
    };

    var pattern_matcher = try matcher_mod.Matcher.init(allocator, "test", false, false);
    defer pattern_matcher.deinit();

    const stdout = sys.stdout;
    var out = output.Output.init(stdout, config);

    var walker = try ParallelWalker.init(allocator, config, &pattern_matcher, null, &out);
    defer walker.deinit();

    try std.testing.expectEqual(@as(usize, 4), walker.num_threads);
    try std.testing.expect(!walker.done.load(.acquire));
}

test "ParallelWalker: with gitignore matcher" {
    const allocator = std.testing.allocator;

    const config = main.Config{
        .pattern = "test",
        .paths = &[_][]const u8{"."},
    };

    var pattern_matcher = try matcher_mod.Matcher.init(allocator, "test", false, false);
    defer pattern_matcher.deinit();

    var ignore_matcher = gitignore.GitignoreMatcher.init(allocator);
    defer ignore_matcher.deinit();
    try ignore_matcher.addPattern("*.log", ".");

    const stdout = sys.stdout;
    var out = output.Output.init(stdout, config);

    var walker = try ParallelWalker.init(allocator, config, &pattern_matcher, &ignore_matcher, &out);
    defer walker.deinit();

    try std.testing.expect(walker.base_ignore_matcher != null);
}

test "Parallel WorkItem allocation stress test" {
    // This test simulates the actual parallel walker pattern:
    // - Multiple threads creating WorkItems concurrently
    // - WorkItems use page_allocator (thread-safe) internally
    // - Heavy concurrent allocation/deallocation
    //
    // This specifically tests the fix for the alignment panic bug.

    const num_threads: usize = 8;
    const items_per_thread: usize = 500;

    var threads: [num_threads]std.Thread = undefined;
    var errors: [num_threads]bool = [_]bool{false} ** num_threads;

    // Spawn threads that simulate parallel walker behavior
    for (0..num_threads) |i| {
        threads[i] = std.Thread.spawn(.{}, struct {
            fn threadFn(error_flags: *[num_threads]bool, thread_id: usize) void {
                // Create thread-local arena (like the fixed parallel walker does)
                var thread_arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
                defer thread_arena.deinit();

                const arena_alloc = thread_arena.allocator();

                // Simulate work item creation and processing
                for (0..items_per_thread) |j| {
                    // Create path using thread-local arena
                    const path = std.fmt.allocPrint(arena_alloc, "/test/path/{d}/{d}", .{ thread_id, j }) catch {
                        error_flags[thread_id] = true;
                        return;
                    };

                    // WorkItem uses its own thread-safe page_allocator internally
                    const item = WorkItem.init(path, j) catch {
                        error_flags[thread_id] = true;
                        return;
                    };

                    // Simulate some work
                    if (!std.mem.eql(u8, item.path[0..5], "/test")) {
                        error_flags[thread_id] = true;
                        item.deinit();
                        return;
                    }

                    if (item.depth != j) {
                        error_flags[thread_id] = true;
                        item.deinit();
                        return;
                    }

                    item.deinit();
                }
            }
        }.threadFn, .{ &errors, i }) catch {
            errors[i] = true;
            continue;
        };
    }

    // Join all threads
    for (&threads) |*t| {
        t.join();
    }

    // Verify no threads had errors
    for (errors, 0..) |had_error, i| {
        if (had_error) {
            std.debug.print("Thread {d} had an error\n", .{i});
        }
        try std.testing.expect(!had_error);
    }
}

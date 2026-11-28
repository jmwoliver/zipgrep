const std = @import("std");
const main = @import("main.zig");
const matcher_mod = @import("matcher.zig");
const output = @import("output.zig");
const gitignore = @import("gitignore.zig");
const parallel_walker = @import("parallel_walker.zig");
const sys = @import("sys.zig");

pub const Walker = struct {
    allocator: std.mem.Allocator,
    config: main.Config,
    pattern_matcher: *matcher_mod.Matcher,
    ignore_matcher: ?*gitignore.GitignoreMatcher,
    out: *output.Output,

    pub fn init(
        allocator: std.mem.Allocator,
        config: main.Config,
        pattern_matcher: *matcher_mod.Matcher,
        ignore_matcher: ?*gitignore.GitignoreMatcher,
        out: *output.Output,
    ) !Walker {
        return .{
            .allocator = allocator,
            .config = config,
            .pattern_matcher = pattern_matcher,
            .ignore_matcher = ignore_matcher,
            .out = out,
        };
    }

    pub fn deinit(self: *Walker) void {
        _ = self;
    }

    /// Load ancestor ignore files for directory roots, then run the parallel
    /// walker (which avoids spawning threads for its one-worker path).
    pub fn walk(self: *Walker) !void {
        if (self.ignore_matcher) |im| {
            for (self.config.paths) |path| {
                var zbuf: [std.fs.max_path_bytes + 1]u8 = undefined;
                if (path.len > std.fs.max_path_bytes) continue;
                @memcpy(zbuf[0..path.len], path);
                zbuf[path.len] = 0;
                const stat = sys.statAt(sys.cwd, @ptrCast(&zbuf), false) catch continue;
                if (stat.kind != .directory) continue;
                if (gitignore.findGitRoot(self.allocator, path)) |git_root| {
                    defer self.allocator.free(git_root);
                    // Repository root down to the search path, parents first.
                    gitignore.loadAncestorGitignores(im, git_root, path, self.allocator);
                } else {
                    const gitignore_path = try std.fs.path.join(self.allocator, &.{ path, ".gitignore" });
                    defer self.allocator.free(gitignore_path);
                    im.loadFile(gitignore_path, path) catch {};
                }
            }
        }

        var pw = try parallel_walker.ParallelWalker.init(
            self.allocator,
            self.config,
            self.pattern_matcher,
            self.ignore_matcher,
            self.out,
        );
        defer pw.deinit();
        try pw.walk();
    }
};

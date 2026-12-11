//! execenv: build process environments and run commands with injected secrets.
//!
//! Port of internal/execenv from the Go codebase. Parity rules:
//!   - buildEnv merges parent env with provided KV; KV overrides parent.
//!   - Output is deterministic: sorted lexicographically as KEY=VALUE strings.
//!   - Parent entries that lack '=' are dropped (matches Go's strings.Cut).
//!   - run() invokes argv with the supplied env, propagating exit codes via ExitError.

const std = @import("std");

const redact = @import("redact.zig");

/// ExitError signals that a child process exited with a non-zero status.
pub const ExitError = error{ChildExitNonZero};

/// Result of run(): either Success or NonZero with the captured exit code.
pub const RunResult = union(enum) {
    success,
    non_zero: u8,
};

pub const RunError = error{
    EmptyArgv,
    Signaled,
    /// runMasked needs both output streams to pipe them through the masker.
    PipeUnavailable,
} || std.process.SpawnError || std.process.Child.WaitError || std.mem.Allocator.Error;

/// buildEnv merges the parent env (e.g. from std.process.getEnvMap) with kv,
/// where kv keys override parent keys, returns a sorted []const u8 slice of
/// owned "KEY=VALUE" strings. Caller owns: free each string and the outer slice.
///
/// `parent` is an iterable yielding "KEY=VALUE" strings (matches Go's []string).
pub fn buildEnv(
    allocator: std.mem.Allocator,
    parent: []const []const u8,
    kv: std.StringHashMap([]const u8),
) ![][]const u8 {
    // Merge into a temporary map. We use a string-keyed map and store unowned
    // slices that point into either the parent string or the caller's kv keys.
    var merged = std.StringHashMap([]const u8).init(allocator);
    defer merged.deinit();

    for (parent) |e| {
        const eq = std.mem.indexOfScalar(u8, e, '=') orelse continue;
        const k = e[0..eq];
        const v = e[eq + 1 ..];
        try merged.put(k, v);
    }

    var it = kv.iterator();
    while (it.next()) |entry| {
        try merged.put(entry.key_ptr.*, entry.value_ptr.*);
    }

    var out = try allocator.alloc([]const u8, merged.count());
    errdefer {
        for (out) |s| allocator.free(s);
        allocator.free(out);
    }

    var i: usize = 0;
    var mit = merged.iterator();
    while (mit.next()) |entry| : (i += 1) {
        const k = entry.key_ptr.*;
        const v = entry.value_ptr.*;
        const buf = try allocator.alloc(u8, k.len + 1 + v.len);
        @memcpy(buf[0..k.len], k);
        buf[k.len] = '=';
        @memcpy(buf[k.len + 1 ..], v);
        out[i] = buf;
    }

    std.mem.sort([]const u8, out, {}, struct {
        fn lt(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.lt);

    return out;
}

/// Free a slice returned by buildEnv.
pub fn freeEnv(allocator: std.mem.Allocator, env: [][]const u8) void {
    for (env) |s| allocator.free(s);
    allocator.free(env);
}

/// run executes argv with the given env. argv[0] is resolved via PATH (handled
/// by std.process.spawn). Returns .non_zero with the exit code, or .success.
/// May return RunError on launch/setup failure.
///
/// stdin/stdout/stderr handling: nulls mean Ignore (closes the fd). Pass the
/// caller's std.Io.File to inherit.
pub fn run(
    allocator: std.mem.Allocator,
    io: std.Io,
    argv: []const []const u8,
    env: []const []const u8,
    stdin: ?std.Io.File,
    stdout: ?std.Io.File,
    stderr: ?std.Io.File,
) RunError!RunResult {
    if (argv.len == 0) return RunError.EmptyArgv;

    // Build an Environ.Map from the env entries.
    var env_map = std.process.Environ.Map.init(allocator);
    defer env_map.deinit();
    for (env) |e| {
        const eq = std.mem.indexOfScalar(u8, e, '=') orelse continue;
        try env_map.put(e[0..eq], e[eq + 1 ..]);
    }

    var child = try std.process.spawn(io, .{
        .argv = argv,
        .environ_map = &env_map,
        .stdin = if (stdin != null) .inherit else .ignore,
        .stdout = if (stdout != null) .inherit else .ignore,
        .stderr = if (stderr != null) .inherit else .ignore,
    });

    const term = try child.wait(io);
    return switch (term) {
        .exited => |code| if (code == 0) .success else .{ .non_zero = code },
        .signal, .stopped, .unknown => RunError.Signaled,
    };
}

/// runMasked executes argv with the given env and streams the child's
/// stdout/stderr through `masker`, so secret values are replaced with
/// `[REDACTED:KEY]` before reaching the parent's terminals.
///
/// Unlike `run`, both `stdout` and `stderr` must be present: they are piped
/// through `Io.File.MultiReader` so neither pipe can fill and deadlock, and
/// every chunk is forwarded as soon as it can no longer grow into a secret.
pub fn runMasked(
    allocator: std.mem.Allocator,
    io: std.Io,
    argv: []const []const u8,
    env: []const []const u8,
    stdin: ?std.Io.File,
    stdout: ?std.Io.File,
    stderr: ?std.Io.File,
    masker: *const redact.Masker,
) !RunResult {
    if (argv.len == 0) return RunError.EmptyArgv;
    const out_file = stdout orelse return RunError.PipeUnavailable;
    const err_file = stderr orelse return RunError.PipeUnavailable;

    var env_map = std.process.Environ.Map.init(allocator);
    defer env_map.deinit();
    for (env) |e| {
        const eq = std.mem.indexOfScalar(u8, e, '=') orelse continue;
        try env_map.put(e[0..eq], e[eq + 1 ..]);
    }

    var child = try std.process.spawn(io, .{
        .argv = argv,
        .environ_map = &env_map,
        .stdin = if (stdin != null) .inherit else .ignore,
        .stdout = .pipe,
        .stderr = .pipe,
    });

    const so_file = child.stdout orelse return RunError.PipeUnavailable;
    const se_file = child.stderr orelse return RunError.PipeUnavailable;

    // Drain both pipes concurrently so a chatty stderr cannot block a child
    // that is filling its stdout pipe.
    var mr_buffer: std.Io.File.MultiReader.Buffer(2) = undefined;
    var mr: std.Io.File.MultiReader = undefined;
    mr.init(allocator, io, mr_buffer.toStreams(), &.{ so_file, se_file });
    defer mr.deinit();

    var out_mask = redact.StreamMasker.init(allocator, masker);
    defer out_mask.deinit();
    var err_mask = redact.StreamMasker.init(allocator, masker);
    defer err_mask.deinit();

    var out_buf: [8192]u8 = undefined;
    var out_w = out_file.writer(io, &out_buf);
    var err_buf: [8192]u8 = undefined;
    var err_w = err_file.writer(io, &err_buf);

    while (mr.fill(64, .none)) |_| {
        const so_reader = mr.reader(0);
        if (so_reader.bufferedLen() != 0) {
            try out_mask.feed(&out_w.interface, so_reader.buffered());
            so_reader.tossBuffered();
            try out_w.flush();
        }
        const se_reader = mr.reader(1);
        if (se_reader.bufferedLen() != 0) {
            try err_mask.feed(&err_w.interface, se_reader.buffered());
            se_reader.tossBuffered();
            try err_w.flush();
        }
    } else |err| switch (err) {
        error.EndOfStream => {},
        else => |e| return e,
    }

    try out_mask.finish(&out_w.interface);
    try err_mask.finish(&err_w.interface);
    try out_w.flush();
    try err_w.flush();

    const term = try child.wait(io);
    return switch (term) {
        .exited => |code| if (code == 0) .success else .{ .non_zero = code },
        .signal, .stopped, .unknown => RunError.Signaled,
    };
}
// ----------------------------- tests -----------------------------------------

const testing = std.testing;

fn expectEnv(parent: []const []const u8, kv_pairs: []const [2][]const u8, want: []const []const u8) !void {
    const a = testing.allocator;
    var kv = std.StringHashMap([]const u8).init(a);
    defer kv.deinit();
    for (kv_pairs) |p| try kv.put(p[0], p[1]);

    const got = try buildEnv(a, parent, kv);
    defer freeEnv(a, got);

    try testing.expectEqual(want.len, got.len);
    for (want, 0..) |w, i| try testing.expectEqualStrings(w, got[i]);
}

test "kv overrides parent" {
    try expectEnv(
        &.{ "PATH=/usr/bin", "FOO=old" },
        &.{.{ "FOO", "new" }},
        &.{ "FOO=new", "PATH=/usr/bin" },
    );
}

test "kv adds new keys" {
    try expectEnv(
        &.{"PATH=/usr/bin"},
        &.{ .{ "BAR", "1" }, .{ "BAZ", "2" } },
        &.{ "BAR=1", "BAZ=2", "PATH=/usr/bin" },
    );
}

test "empty kv passthrough" {
    try expectEnv(
        &.{ "A=1", "B=2" },
        &.{},
        &.{ "A=1", "B=2" },
    );
}

test "value with equals sign preserved" {
    try expectEnv(
        &.{},
        &.{.{ "URL", "https://x.com?a=b" }},
        &.{"URL=https://x.com?a=b"},
    );
}

test "value with empty string allowed" {
    try expectEnv(
        &.{},
        &.{.{ "A", "" }},
        &.{"A="},
    );
}

test "deterministic sort order" {
    try expectEnv(
        &.{},
        &.{ .{ "Z", "1" }, .{ "A", "2" }, .{ "M", "3" } },
        &.{ "A=2", "M=3", "Z=1" },
    );
}

test "parent entry without equals is dropped" {
    try expectEnv(
        &.{ "BROKEN", "OK=1" },
        &.{},
        &.{"OK=1"},
    );
}

test "run injects env into child" {
    const a = testing.allocator;
    var kv = std.StringHashMap([]const u8).init(a);
    defer kv.deinit();
    try kv.put("ENVLESS_TEST", "hello");
    const env = try buildEnv(a, &.{}, kv);
    defer freeEnv(a, env);

    // Write to a temp file so we can read what the child produced.
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var _path_buf: [4096]u8 = undefined;
    const _path_len = try tmp.dir.realPath(std.testing.io, &_path_buf);
    const out_path = try a.dupe(u8, _path_buf[0.._path_len]);
    defer a.free(out_path);
    const out_file_path = try std.fs.path.join(a, &.{ out_path, "out.txt" });
    defer a.free(out_file_path);

    // Use sh -c to redirect; ignore stdout via Ignore, file path is hardcoded.
    const script = try std.fmt.allocPrint(a, "echo $ENVLESS_TEST > {s}", .{out_file_path});
    defer a.free(script);
    const argv = [_][]const u8{ "sh", "-c", script };

    const res = try run(a, std.testing.io, &argv, env, null, null, null);
    try testing.expectEqual(RunResult.success, res);

    const data = try tmp.dir.readFileAlloc(std.testing.io, "out.txt", a, .limited(1024));
    defer a.free(data);
    try testing.expectEqualStrings("hello\n", data);
}

test "run does not leak parent env vars not in env arg" {
    const a = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var _path_buf: [4096]u8 = undefined;
    const _path_len = try tmp.dir.realPath(std.testing.io, &_path_buf);
    const tmp_real = try a.dupe(u8, _path_buf[0.._path_len]);
    defer a.free(tmp_real);
    const out_file_path = try std.fs.path.join(a, &.{ tmp_real, "env.txt" });
    defer a.free(out_file_path);

    const env_arr = [_][]const u8{"ENVLESS_TEST=only"};
    const script = try std.fmt.allocPrint(a, "env > {s}", .{out_file_path});
    defer a.free(script);
    const argv = [_][]const u8{ "/bin/sh", "-c", script };

    const res = try run(a, std.testing.io, &argv, &env_arr, null, null, null);
    try testing.expectEqual(RunResult.success, res);

    const data = try tmp.dir.readFileAlloc(std.testing.io, "env.txt", a, .limited(64 * 1024));
    defer a.free(data);

    if (std.mem.indexOf(u8, data, "ENVLESS_TEST=only") == null) {
        std.debug.print("env output:\n{s}\n", .{data});
        return error.TestExpectedSubstring;
    }
    if (std.mem.indexOf(u8, data, "HOME=") != null) {
        std.debug.print("HOME leaked into child env:\n{s}\n", .{data});
        return error.TestExpectedNoLeak;
    }
}

test "run propagates exit code" {
    const a = testing.allocator;
    const argv = [_][]const u8{ "sh", "-c", "exit 7" };
    const res = try run(a, std.testing.io, &argv, &.{}, null, null, null);
    switch (res) {
        .non_zero => |code| try testing.expectEqual(@as(u8, 7), code),
        .success => return error.TestExpectedNonZero,
    }
}

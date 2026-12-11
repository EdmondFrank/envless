//! prof: optional allocation profiler for the envless process allocator.
//!
//! Off by default. Enable with `zig build -Dzprof`; when enabled the process
//! allocator (`std.process.Init.gpa`) is wrapped with zprof, which counts
//! bytes, operations, live bytes and peak usage with comptime-gated overhead.
//! A single summary line is written to stderr just before the process exits.
//!
//! Why this exists: `main` terminates through `std.process.exit`, which skips
//! the `defer safe_allocator.deinit()` in `std/start.zig`, so the standard
//! library's own leak check never runs — in any build mode. zprof's counters
//! are the only leak signal we get at that point.
//!
//! Limitation: zprof counts bytes and operations, it does not record call
//! sites, so a leak report is a magnitude signal, not a stack trace.

const std = @import("std");
const build_options = @import("build_options");
const zprof = @import("zprof");

pub const enabled = build_options.zprof;

/// Minimum zprof config: metrics on, counters safe across threads because the
/// wrapped GPA is documented as thread-safe.
const config: zprof.Config = blk: {
    var c = zprof.Config.default;
    c.thread_safe = true;
    break :blk c;
};

pub const Stats = struct {
    allocs: usize = 0,
    frees: usize = 0,
    allocated: usize = 0,
    freed: usize = 0,
    live: usize = 0,
    peak: usize = 0,
};

pub const Instance = if (enabled) Enabled else Passthrough;
pub const init = Instance.init;

const Enabled = struct {
    inner: zprof.Zprof(config),

    pub fn init(backing: std.mem.Allocator) Enabled {
        return .{ .inner = .init(backing, undefined) };
    }

    pub fn allocator(self: *Enabled) std.mem.Allocator {
        return self.inner.allocator();
    }

    pub fn stats(self: *Enabled) Stats {
        const p = &self.inner.profiler;
        return .{
            .allocs = p.alloc_count.get(),
            .frees = p.free_count.get(),
            .allocated = p.allocated.get(),
            .freed = p.freed.get(),
            .live = p.live_requested.get(),
            .peak = p.peak_requested.get(),
        };
    }

    /// Write one summary line to stderr, plus a LEAK line when live bytes
    /// remain. Must be called before `std.process.exit` for the output to
    /// survive; the writer is flushed explicitly.
    pub fn report(self: *Enabled, io: std.Io) void {
        var buf: [1024]u8 = undefined;
        var fw = std.Io.File.stderr().writer(io, &buf);
        const w = &fw.interface;
        const s = self.stats();

        w.print("envless[zprof]: allocs={d} frees={d} allocated={d}B freed={d}B live={d}B peak={d}B\n", .{
            s.allocs, s.frees, s.allocated, s.freed, s.live, s.peak,
        }) catch {};

        if (self.inner.profiler.hasLeaks()) {
            // allocs - frees is the count of never-freed operations; live is
            // the byte magnitude. Neither points at a call site.
            w.print("envless[zprof]: LEAK {d} allocation(s), {d}B still live at exit\n", .{
                s.allocs -| s.frees, s.live,
            }) catch {};
        }
        w.flush() catch {};
    }

    test "counts allocations and reports them through stats" {
        var p = Enabled.init(std.testing.allocator);
        const a = p.allocator();

        const first = try a.alloc(u8, 128);
        a.free(first);

        const second = try a.alloc(u8, 4096);
        a.free(second);

        const s = p.stats();
        try std.testing.expectEqual(@as(usize, 2), s.allocs);
        try std.testing.expectEqual(@as(usize, 2), s.frees);
        try std.testing.expectEqual(@as(usize, 4224), s.allocated);
        try std.testing.expectEqual(@as(usize, 4224), s.freed);
        try std.testing.expectEqual(@as(usize, 0), s.live);
        try std.testing.expect(s.peak >= 4096);
        try std.testing.expect(!p.inner.profiler.hasLeaks());
    }

    test "detects a deliberately leaked allocation" {
        // page_allocator so the test runner does not fail the leak itself.
        var p = Enabled.init(std.heap.page_allocator);
        const a = p.allocator();

        const leaked = try a.alloc(u8, 64);
        defer a.free(leaked);

        try std.testing.expect(p.inner.profiler.hasLeaks());
        const s = p.stats();
        try std.testing.expectEqual(@as(usize, 64), s.live);
        try std.testing.expectEqual(@as(usize, 1), s.allocs -| s.frees);
    }
};

const Passthrough = struct {
    inner: std.mem.Allocator,

    pub fn init(backing: std.mem.Allocator) Passthrough {
        return .{ .inner = backing };
    }

    pub fn allocator(self: *Passthrough) std.mem.Allocator {
        return self.inner;
    }

    pub fn stats(self: *Passthrough) Stats {
        _ = self;
        return .{};
    }

    pub fn report(self: *Passthrough, io: std.Io) void {
        _ = self;
        _ = io;
    }

    test "forwards to the backing allocator" {
        var p = Passthrough.init(std.testing.allocator);
        const a = p.allocator();

        const buf = try a.alloc(u8, 256);
        defer a.free(buf);
        @memset(buf, 0xaa);
        try std.testing.expectEqual(@as(u8, 0xaa), buf[255]);

        try std.testing.expectEqual(@as(usize, 0), p.stats().allocs);
    }
};

test "init returns an allocator usable for allocate/free" {
    var p = init(std.testing.allocator);
    const a = p.allocator();

    // Free before reading stats: a live allocation would (correctly) show up
    // as a leak, which is what the Enabled tests assert separately.
    const buf = try a.alloc(u8, 32);
    @memset(buf, 7);
    try std.testing.expectEqual(@as(u8, 7), buf[0]);
    a.free(buf);

    // Stats are zero-filled when the profiler is disabled, and reflect the
    // single live-then-freed allocation when it is enabled.
    const s = p.stats();
    if (enabled) {
        try std.testing.expectEqual(@as(usize, 32), s.allocated);
        try std.testing.expectEqual(@as(usize, 0), s.live);
    } else {
        try std.testing.expectEqual(@as(usize, 0), s.allocated);
    }
}

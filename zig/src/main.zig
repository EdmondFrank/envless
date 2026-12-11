//! envless CLI entrypoint. Mirrors cmd/envless/main.go.

const std = @import("std");
const cli = @import("cli/root.zig");
const build_options = @import("build_options");
const prof = @import("prof.zig");

pub fn main(init: std.process.Init) !void {
    // `prof` wraps the process allocator when built with -Dzprof; otherwise it
    // is a passthrough and `report` compiles to nothing. The report has to be
    // emitted here because every exit path below uses std.process.exit, which
    // skips the std-lib leak check in std/start.zig.
    var profiler = prof.init(init.gpa);
    const allocator = profiler.allocator();
    const io = init.io;

    // toSlice returns [:0]const u8; convert to []const u8 for the CLI.
    // argv lives for the whole process, so it comes from the arena rather
    // than the GPA: std.process.exit skips every `defer`, and an unfreed
    // GPA allocation would show up as a false leak in the -Dzprof report.
    const argv_z = try init.minimal.args.toSlice(init.arena.allocator());
    const argv = try init.arena.allocator().alloc([]const u8, argv_z.len);
    for (argv_z, 0..) |a, i| argv[i] = a[0..a.len];

    const code = cli.run(allocator, io, argv, build_options.version) catch |err| {
        var err_buf: [4096]u8 = undefined;
        var stderr_w = std.Io.File.stderr().writer(io, &err_buf);
        stderr_w.interface.print("envless: {s}\n", .{@errorName(err)}) catch {};
        stderr_w.interface.flush() catch {};
        profiler.report(io);
        std.process.exit(1);
    };
    profiler.report(io);
    std.process.exit(code);
}

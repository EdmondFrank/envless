//! redact: replace decrypted secret values in process output with
//! `[REDACTED:KEY]` so `exec` responses never carry plaintext.
//!
//! One scanner, three fronts:
//!   - `StreamMasker` for output that arrives in chunks — the CLI `exec`
//!     proxy, and the MCP/daemon capture loops, which mask each chunk on the
//!     way into their buffers instead of copying the plaintext twice
//!   - `Masker.writeMasked` for a caller that already owns a writer
//!   - `Masker.redact` for a finished buffer when allocating is fine
//!
//! Matching rules:
//!   - values shorter than MIN_SECRET_LEN are ignored — masking a one-byte
//!     value would rewrite ordinary output for no security gain
//!   - entries are sorted longest-value-first, so a secret that contains
//!     another is masked as a whole instead of being split
//!   - one left-to-right pass: inserted mask text is never re-scanned and
//!     two matches can never overlap

const std = @import("std");

pub const PREFIX = "[REDACTED:";
pub const SUFFIX = "]";

/// Secret values shorter than this are not masked.
pub const MIN_SECRET_LEN: usize = 4;

const Entry = struct {
    key: []const u8,
    value: []const u8,
};

pub const Masker = struct {
    gpa: std.mem.Allocator,
    entries: []Entry,
    first_byte: [256]bool,
    max_len: usize,

    /// Build a masker from a decrypted KV map. Borrows the map's key/value
    /// slices, so the map must outlive the masker.
    pub fn init(gpa: std.mem.Allocator, secrets: *const std.StringHashMap([]const u8)) !Masker {
        var list: std.ArrayList(Entry) = .empty;
        errdefer list.deinit(gpa);

        var it = secrets.iterator();
        while (it.next()) |e| {
            const value = e.value_ptr.*;
            if (value.len < MIN_SECRET_LEN) continue;
            try list.append(gpa, .{ .key = e.key_ptr.*, .value = value });
        }

        std.mem.sort(Entry, list.items, {}, struct {
            fn lt(_: void, a: Entry, b: Entry) bool {
                if (a.value.len != b.value.len) return a.value.len > b.value.len;
                return std.mem.lessThan(u8, a.key, b.key);
            }
        }.lt);

        var first_byte: [256]bool = @splat(false);
        var max_len: usize = 0;
        for (list.items) |e| {
            first_byte[e.value[0]] = true;
            max_len = @max(max_len, e.value.len);
        }

        return .{
            .gpa = gpa,
            .entries = try list.toOwnedSlice(gpa),
            .first_byte = first_byte,
            .max_len = max_len,
        };
    }

    pub fn deinit(self: *Masker) void {
        self.gpa.free(self.entries);
        self.* = undefined;
    }

    /// Number of maskable secrets. Zero means output passes through unchanged.
    pub fn count(self: *const Masker) usize {
        return self.entries.len;
    }

    /// Mask every occurrence of a known secret in `input`, writing straight to
    /// `w`. This is the one-shot form of the streaming masker — both go through
    /// the same `scan`, so their output is byte-identical.
    pub fn writeMasked(self: *const Masker, w: *std.Io.Writer, input: []const u8) !void {
        _ = try self.scan(w, input, true);
    }

    /// Redact every occurrence of a known secret in `input`. Caller owns the
    /// returned slice (allocated with `gpa`).
    pub fn redact(self: *const Masker, gpa: std.mem.Allocator, input: []const u8) ![]u8 {
        var out: std.Io.Writer.Allocating = .init(gpa);
        errdefer out.deinit();
        try self.writeMasked(&out.writer, input);
        return try out.toOwnedSlice();
    }

    /// Streaming masker over this set: feed chunks as they arrive, `finish`
    /// once the stream ends. Holds back only bytes that could still grow into
    /// a stored value.
    pub fn stream(self: *const Masker, gpa: std.mem.Allocator) StreamMasker {
        return StreamMasker.init(gpa, self);
    }

    fn matchAt(self: *const Masker, buf: []const u8) ?Entry {
        if (buf.len == 0 or !self.first_byte[buf[0]]) return null;
        for (self.entries) |e| {
            if (e.value.len <= buf.len and std.mem.eql(u8, buf[0..e.value.len], e.value)) return e;
        }
        return null;
    }

    /// True when `buf` is a proper prefix of a stored value, i.e. the bytes
    /// seen so far could still become a longer secret once more data arrives.
    fn isPartialPrefix(self: *const Masker, buf: []const u8) bool {
        if (buf.len == 0 or !self.first_byte[buf[0]]) return false;
        for (self.entries) |e| {
            if (e.value.len > buf.len and std.mem.startsWith(u8, e.value, buf)) return true;
        }
        return false;
    }

    /// Write masked output to `w`. When `final` is false the scan stops only
    /// at the first position whose bytes could still grow into a longer
    /// secret (a proper prefix of an entry). Everything before it is final
    /// and is forwarded immediately, so ordinary output streams as it is
    /// read instead of waiting for `max_len` bytes of lookahead.
    /// Returns the number of bytes consumed.
    fn scan(self: *const Masker, w: *std.Io.Writer, buf: []const u8, final: bool) !usize {
        var i: usize = 0;
        var run_start: usize = 0;
        while (i < buf.len) {
            if (!final and buf.len - i < self.max_len and self.isPartialPrefix(buf[i..])) break;
            if (self.matchAt(buf[i..])) |m| {
                if (i > run_start) try w.writeAll(buf[run_start..i]);
                try w.writeAll(PREFIX);
                try w.writeAll(m.key);
                try w.writeAll(SUFFIX);
                i += m.value.len;
                run_start = i;
            } else {
                i += 1;
            }
        }
        if (i > run_start) try w.writeAll(buf[run_start..i]);
        return i;
    }
};

/// Incremental masker for streamed output. Holds back only a trailing run
/// that could still become a longer secret, so non-secret output is
/// forwarded as soon as it is read while split secrets stay masked whole.
pub const StreamMasker = struct {
    gpa: std.mem.Allocator,
    masker: *const Masker,
    pending: std.ArrayList(u8),

    pub fn init(gpa: std.mem.Allocator, masker: *const Masker) StreamMasker {
        return .{ .gpa = gpa, .masker = masker, .pending = .empty };
    }

    pub fn deinit(self: *StreamMasker) void {
        self.pending.deinit(self.gpa);
        self.* = undefined;
    }

    /// Mask one chunk of output and forward everything that is final.
    pub fn feed(self: *StreamMasker, w: *std.Io.Writer, chunk: []const u8) !void {
        if (chunk.len == 0) return;
        try self.pending.appendSlice(self.gpa, chunk);

        const used = try self.masker.scan(w, self.pending.items, false);
        if (used == 0) return;

        const rest = self.pending.items.len - used;
        if (rest != 0) std.mem.copyForwards(u8, self.pending.items[0..rest], self.pending.items[used..]);
        self.pending.shrinkRetainingCapacity(rest);
    }

    /// Flush the held-back tail. No more data may follow.
    pub fn finish(self: *StreamMasker, w: *std.Io.Writer) !void {
        _ = try self.masker.scan(w, self.pending.items, true);
        self.pending.clearRetainingCapacity();
    }
};

// ----------------------------- tests -----------------------------------------

const testing = std.testing;

const TestMap = struct {
    map: std.StringHashMap([]const u8),

    fn init(pairs: []const [2][]const u8) !TestMap {
        var map = std.StringHashMap([]const u8).init(testing.allocator);
        errdefer map.deinit();
        for (pairs) |p| try map.put(p[0], p[1]);
        return .{ .map = map };
    }

    fn deinit(self: *TestMap) void {
        self.map.deinit();
    }
};

fn redactWith(pairs: []const [2][]const u8, input: []const u8) ![]u8 {
    var t = try TestMap.init(pairs);
    defer t.deinit();
    var m = try Masker.init(testing.allocator, &t.map);
    defer m.deinit();
    return m.redact(testing.allocator, input);
}

test "redact replaces a secret value with its key" {
    const got = try redactWith(&.{.{ "OPENAI_API_KEY", "sk-test-xyz" }}, "key=sk-test-xyz!");
    defer testing.allocator.free(got);
    try testing.expectEqualStrings("key=[REDACTED:OPENAI_API_KEY]!", got);
}

test "redact masks the longest matching value first" {
    const got = try redactWith(
        &.{ .{ "SHORT", "sk-abc" }, .{ "LONG", "sk-abcdef" } },
        "a sk-abcdef b sk-abc c",
    );
    defer testing.allocator.free(got);
    try testing.expectEqualStrings("a [REDACTED:LONG] b [REDACTED:SHORT] c", got);
}

test "redact ignores values shorter than the minimum" {
    const got = try redactWith(&.{.{ "PIN", "123" }}, "pin=123");
    defer testing.allocator.free(got);
    try testing.expectEqualStrings("pin=123", got);
}

test "redact handles adjacent and repeated occurrences" {
    const got = try redactWith(&.{.{ "K", "abcd" }}, "abcdabcd");
    defer testing.allocator.free(got);
    try testing.expectEqualStrings("[REDACTED:K][REDACTED:K]", got);
}

test "redact handles a match at the start and the end" {
    const got = try redactWith(&.{.{ "K", "secret" }}, "secret middle secret");
    defer testing.allocator.free(got);
    try testing.expectEqualStrings("[REDACTED:K] middle [REDACTED:K]", got);
}

test "redact leaves input without secrets untouched" {
    const got = try redactWith(&.{.{ "K", "secret" }}, "nothing to see");
    defer testing.allocator.free(got);
    try testing.expectEqualStrings("nothing to see", got);
}

test "redact empty input" {
    const got = try redactWith(&.{.{ "K", "secret" }}, "");
    defer testing.allocator.free(got);
    try testing.expectEqualStrings("", got);
}

test "stream masker hides a secret split across chunks" {
    var t = try TestMap.init(&.{.{ "TOKEN", "secret-value" }});
    defer t.deinit();
    var m = try Masker.init(testing.allocator, &t.map);
    defer m.deinit();

    var sm = StreamMasker.init(testing.allocator, &m);
    defer sm.deinit();

    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();

    try sm.feed(&out.writer, "xxx sec");
    // "xxx " is final; only the possible secret prefix "sec" is held back.
    try testing.expectEqualStrings("xxx ", out.written());
    try sm.feed(&out.writer, "ret-va");
    try sm.feed(&out.writer, "lue yyy");
    try sm.finish(&out.writer);

    try testing.expectEqualStrings("xxx [REDACTED:TOKEN] yyy", out.written());
}

test "stream masker forwards a short non-secret line immediately" {
    var t = try TestMap.init(&.{.{ "TOKEN", "supersecrettoken42" }});
    defer t.deinit();
    var m = try Masker.init(testing.allocator, &t.map);
    defer m.deinit();

    var sm = StreamMasker.init(testing.allocator, &m);
    defer sm.deinit();

    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();

    // A line shorter than the longest secret must not be delayed.
    try sm.feed(&out.writer, "first\n");
    try testing.expectEqualStrings("first\n", out.written());
    try sm.finish(&out.writer);
    try testing.expectEqualStrings("first\n", out.written());
}

test "stream masker holds a short value that could grow into a longer secret" {
    var t = try TestMap.init(&.{ .{ "SHORT", "abcd" }, .{ "LONG", "abcdefgh" } });
    defer t.deinit();
    var m = try Masker.init(testing.allocator, &t.map);
    defer m.deinit();

    var sm = StreamMasker.init(testing.allocator, &m);
    defer sm.deinit();

    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();

    // "abcd" also matches SHORT, but masking it now would expose the tail of
    // LONG if "efgh" arrives next. Hold until we know.
    try sm.feed(&out.writer, "abcd");
    try testing.expectEqualStrings("", out.written());
    try sm.feed(&out.writer, "efgh");
    try sm.finish(&out.writer);
    try testing.expectEqualStrings("[REDACTED:LONG]", out.written());
}

test "stream masker forwards non-secret output immediately" {
    var t = try TestMap.init(&.{.{ "TOKEN", "secret-value" }});
    defer t.deinit();
    var m = try Masker.init(testing.allocator, &t.map);
    defer m.deinit();

    var sm = StreamMasker.init(testing.allocator, &m);
    defer sm.deinit();

    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();

    // More than max_len bytes with no match: the safe prefix is flushed now.
    try sm.feed(&out.writer, "hello world, this is a long line");
    try testing.expect(out.written().len > 0);
    try sm.finish(&out.writer);
    try testing.expectEqualStrings("hello world, this is a long line", out.written());
}

test "writeMasked matches redact byte for byte" {
    var t = try TestMap.init(&.{ .{ "TOKEN", "secret-value" }, .{ "SHORT", "abcd" } });
    defer t.deinit();
    var m = try Masker.init(testing.allocator, &t.map);
    defer m.deinit();

    const input = "a secret-value b abcd c";

    const want = try m.redact(testing.allocator, input);
    defer testing.allocator.free(want);

    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try m.writeMasked(&out.writer, input);
    try testing.expectEqualStrings(want, out.written());
}

test "streaming the same bytes in arbitrary chunks matches redact" {
    var t = try TestMap.init(&.{
        .{ "TOKEN", "secret-value" },
        .{ "SHORT", "abcd" },
        .{ "LONG", "abcdefgh" },
    });
    defer t.deinit();
    var m = try Masker.init(testing.allocator, &t.map);
    defer m.deinit();

    // The trailing "abc" is a prefix of both abcd-style entries: it has to be
    // held back mid-stream and only flushed (unmasked) by `finish`.
    const input = "x secret-value y abcdefgh z abcd w ab abc";
    const want = try m.redact(testing.allocator, input);
    defer testing.allocator.free(want);

    for ([_]usize{ 1, 2, 3, 7, 64 }) |step| {
        var out: std.Io.Writer.Allocating = .init(testing.allocator);
        defer out.deinit();
        var sm = m.stream(testing.allocator);
        defer sm.deinit();

        var i: usize = 0;
        while (i < input.len) : (i += step) {
            const end = @min(i + step, input.len);
            try sm.feed(&out.writer, input[i..end]);
        }
        try sm.finish(&out.writer);
        try testing.expectEqualStrings(want, out.written());
    }
}

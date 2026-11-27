//! store: manage the local envless directory layout: .envless/ (identity,
//! recipients) and secrets/ (per-env encrypted dotenv files).
//!
//! Port of internal/store. Parity rules:
//!   - File layout:
//!       <root>/.envless/identity.key
//!       <root>/.envless/recipients
//!       <root>/secrets/<env>.env.enc
//!   - init(): creates .envless/ (mode 0700), runs `age-keygen -o <identity>`,
//!     chmods identity to 0600, parses pubkey from "# public key: " marker,
//!     writes recipients file with that pubkey + newline.
//!   - init() is idempotent: if identity already exists, returns without
//!     re-running age-keygen.
//!   - recipients(): parses the recipients file, skipping blank lines and
//!     '#'-prefixed comment lines. Errors if no usable recipients remain.
//!   - read(): returns empty map if the secrets file does not exist.
//!   - write/set/get/keys: thin wrappers over sops.

const std = @import("std");
const sops = @import("sops.zig");

pub const Error = error{
    NoPubKeyMarker,
    AgeKeygenFailed,
    ChmodFailed,
    MkdirFailed,
    ReadFailed,
    WriteFailed,
    NoRecipients,
    OutOfMemory,
} || sops.Error;

/// Env var that overrides the vault anchor directory: the directory that
/// contains `.envless/` (identity, recipients) and `secrets/`. When set, it
/// takes precedence over the process cwd for every CLI/MCP/daemon store
/// operation. Relative values resolve against the process cwd; an empty
/// value is treated as unset.
pub const ROOT_ENV = "ENVLESS_ROOT";

/// resolveRoot returns the directory the vault is anchored at: `$ENVLESS_ROOT`
/// when set, otherwise the process working directory. Relative overrides are
/// joined onto the process cwd. Caller owns the returned slice. This is the
/// single resolution point shared by the CLI, the MCP server, and the daemon.
pub fn resolveRoot(allocator: std.mem.Allocator, io: std.Io) ![]u8 {
    if (std.c.getenv(ROOT_ENV)) |ptr| {
        const val = std.mem.span(ptr);
        if (val.len != 0) {
            if (std.fs.path.isAbsolute(val)) {
                return allocator.dupe(u8, val);
            }
            var cwd_buf: [4096]u8 = undefined;
            const cwd_len = try std.process.currentPath(io, &cwd_buf);
            return std.fs.path.join(allocator, &.{ cwd_buf[0..cwd_len], val });
        }
    }
    var cwd_buf: [4096]u8 = undefined;
    const cwd_len = try std.process.currentPath(io, &cwd_buf);
    return allocator.dupe(u8, cwd_buf[0..cwd_len]);
}

pub const Store = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    root: []const u8,

    pub fn init(allocator: std.mem.Allocator, io: std.Io, root: []const u8) Store {
        return .{ .allocator = allocator, .io = io, .root = root };
    }

    pub fn identityPath(self: Store, buf_allocator: std.mem.Allocator) ![]u8 {
        return std.fs.path.join(buf_allocator, &.{ self.root, ".envless", "identity.key" });
    }

    pub fn recipientsPath(self: Store, buf_allocator: std.mem.Allocator) ![]u8 {
        return std.fs.path.join(buf_allocator, &.{ self.root, ".envless", "recipients" });
    }

    pub fn secretsPath(self: Store, buf_allocator: std.mem.Allocator, env: []const u8) ![]u8 {
        const fname = try std.fmt.allocPrint(buf_allocator, "{s}.env.enc", .{env});
        defer buf_allocator.free(fname);
        return std.fs.path.join(buf_allocator, &.{ self.root, "secrets", fname });
    }

    /// init creates .envless/identity.key via age-keygen and seeds the
    /// recipients file with the new public key. Idempotent.
    pub fn initStore(self: Store) Error!void {
        const a = self.allocator;
        const dir = std.fs.path.join(a, &.{ self.root, ".envless" }) catch return Error.OutOfMemory;
        defer a.free(dir);
        // Create .envless/ (mode 0700). Handles symlinks — see ensureEnvlessDir.
        try ensureEnvlessDir(a, self.io, dir);

        const id = self.identityPath(a) catch return Error.OutOfMemory;
        defer a.free(id);

        // If identity already exists, return (idempotent).
        const exists = blk: {
            std.Io.Dir.cwd().access(self.io, id, .{}) catch break :blk false;
            break :blk true;
        };
        if (exists) return;

        // Run age-keygen -o <id>.
        const r = std.process.run(a, self.io, .{
            .argv = &.{ "age-keygen", "-o", id },
        }) catch return Error.AgeKeygenFailed;
        defer a.free(r.stdout);
        defer a.free(r.stderr);
        switch (r.term) {
            .exited => |c| if (c != 0) return Error.AgeKeygenFailed,
            else => return Error.AgeKeygenFailed,
        }

        chmod(id, 0o600) catch return Error.ChmodFailed;

        const pub_key = try self.pubKey();
        defer a.free(pub_key);

        const rec_path = self.recipientsPath(a) catch return Error.OutOfMemory;
        defer a.free(rec_path);
        var rec_file = std.Io.Dir.cwd().createFile(self.io, rec_path, .{ .truncate = true }) catch return Error.WriteFailed;
        defer rec_file.close(self.io);
        var rec_buf: [4096]u8 = undefined;
        var fw = rec_file.writer(self.io, &rec_buf);
        fw.interface.writeAll(pub_key) catch return Error.WriteFailed;
        fw.interface.writeAll("\n") catch return Error.WriteFailed;
        fw.flush() catch return Error.WriteFailed;
    }

    /// recipients returns the list of age public keys for env (currently
    /// env-agnostic; reads .envless/recipients). Caller owns: each slice and
    /// the outer slice are heap-allocated.
    pub fn recipients(self: Store, env: []const u8) Error![][]u8 {
        _ = env; // matches Go: env-agnostic for now
        const a = self.allocator;
        const path = self.recipientsPath(a) catch return Error.OutOfMemory;
        defer a.free(path);
        const data = std.Io.Dir.cwd().readFileAlloc(self.io, path, a, .limited(1024 * 1024)) catch return Error.ReadFailed;
        defer a.free(data);

        var list: std.ArrayList([]u8) = .empty;
        errdefer {
            for (list.items) |s| a.free(s);
            list.deinit(a);
        }
        var it = std.mem.splitScalar(u8, data, '\n');
        while (it.next()) |raw| {
            const line = std.mem.trim(u8, raw, " \t\r");
            if (line.len == 0) continue;
            if (line[0] == '#') continue;
            const owned = a.dupe(u8, line) catch return Error.OutOfMemory;
            list.append(a, owned) catch return Error.OutOfMemory;
        }
        if (list.items.len == 0) return Error.NoRecipients;
        return list.toOwnedSlice(a) catch return Error.OutOfMemory;
    }

    /// read returns the decrypted KV map for env. Returns an empty owned map
    /// if the secrets file does not yet exist.
    pub fn read(self: Store, env: []const u8) Error!sops.KvMap {
        const a = self.allocator;
        const p = self.secretsPath(a, env) catch return Error.OutOfMemory;
        defer a.free(p);
        const exists = blk: {
            std.Io.Dir.cwd().access(self.io, p, .{}) catch break :blk false;
            break :blk true;
        };
        if (!exists) {
            return sops.KvMap{
                .inner = std.StringHashMap([]const u8).init(a),
                .allocator = a,
            };
        }
        const id = self.identityPath(a) catch return Error.OutOfMemory;
        defer a.free(id);
        return sops.decrypt(self.io, a, p, id);
    }

    /// write encrypts kv for env using current recipients.
    pub fn write(self: Store, env: []const u8, kv: std.StringHashMap([]const u8)) Error!void {
        const a = self.allocator;
        const recips = try self.recipients(env);
        defer {
            for (recips) |r| a.free(r);
            a.free(recips);
        }
        // Convert to []const []const u8
        var view = a.alloc([]const u8, recips.len) catch return Error.OutOfMemory;
        defer a.free(view);
        for (recips, 0..) |r, i| view[i] = r;

        const path = self.secretsPath(a, env) catch return Error.OutOfMemory;
        defer a.free(path);

        return sops.encrypt(self.io, a, path, kv, view);
    }

    /// set performs read-modify-write of a single key.
    pub fn set(self: Store, env: []const u8, key: []const u8, value: []const u8) Error!void {
        const a = self.allocator;
        var current = try self.read(env);
        defer current.deinit();

        // If key exists, free its old owned strings before overwriting.
        if (current.inner.fetchRemove(key)) |old| {
            a.free(old.key);
            a.free(old.value);
        }
        const k_dup = a.dupe(u8, key) catch return Error.OutOfMemory;
        errdefer a.free(k_dup);
        const v_dup = a.dupe(u8, value) catch return Error.OutOfMemory;
        errdefer a.free(v_dup);
        current.inner.put(k_dup, v_dup) catch return Error.OutOfMemory;

        return self.write(env, current.inner);
    }

    pub const GetResult = struct {
        value: []const u8, // borrowed from `map`
        found: bool,
        map: sops.KvMap,

        pub fn deinit(self: *GetResult) void {
            self.map.deinit();
        }
    };

    /// get fetches a single key. The .found field reports whether it exists.
    /// Caller must call deinit() on the result.
    pub fn get(self: Store, env: []const u8, key: []const u8) Error!GetResult {
        var current = try self.read(env);
        const v = current.inner.get(key);
        return .{
            .value = if (v) |x| x else "",
            .found = v != null,
            .map = current,
        };
    }

    /// keys returns the sorted key list for env. Caller owns the outer slice
    /// (the strings are borrowed from the underlying map; deinit the map via
    /// the returned KvMap).
    pub const KeysResult = struct {
        keys: [][]const u8,
        map: sops.KvMap,
        allocator: std.mem.Allocator,

        pub fn deinit(self: *KeysResult) void {
            self.allocator.free(self.keys);
            self.map.deinit();
        }
    };

    pub fn keys(self: Store, env: []const u8) Error!KeysResult {
        const a = self.allocator;
        var current = try self.read(env);
        var ks = a.alloc([]const u8, current.inner.count()) catch return Error.OutOfMemory;
        var i: usize = 0;
        var it = current.inner.iterator();
        while (it.next()) |e| : (i += 1) ks[i] = e.key_ptr.*;
        std.mem.sort([]const u8, ks, {}, struct {
            fn lt(_: void, a2: []const u8, b: []const u8) bool {
                return std.mem.lessThan(u8, a2, b);
            }
        }.lt);
        return .{ .keys = ks, .map = current, .allocator = a };
    }

    /// pubKey reads the identity file and returns the value after
    /// "# public key: ". Owned slice.
    pub fn pubKey(self: Store) Error![]u8 {
        const a = self.allocator;
        const id = self.identityPath(a) catch return Error.OutOfMemory;
        defer a.free(id);
        const data = std.Io.Dir.cwd().readFileAlloc(self.io, id, a, .limited(64 * 1024)) catch return Error.ReadFailed;
        defer a.free(data);
        const marker = "# public key: ";
        var it = std.mem.splitScalar(u8, data, '\n');
        while (it.next()) |line| {
            if (std.mem.startsWith(u8, line, marker)) {
                const trimmed = std.mem.trim(u8, line[marker.len..], " \t\r");
                return a.dupe(u8, trimmed) catch return Error.OutOfMemory;
            }
        }
        return Error.NoPubKeyMarker;
    }
};

// chmod helper: portable across libc-linked targets.
fn chmod(path: []const u8, mode: u32) !void {
    var buf: [4096]u8 = undefined;
    if (path.len >= buf.len) return error.PathTooLong;
    @memcpy(buf[0..path.len], path);
    buf[path.len] = 0;
    const c_path = buf[0..path.len :0];
    const rc = std.c.chmod(c_path.ptr, @intCast(mode));
    if (rc != 0) return error.ChmodFailed;
}

/// ensureEnvlessDir creates the .envless directory with mode 0700, handling
/// the case where .envless is a symlink to a (possibly non-existent) target.
///
/// When .envless is a broken symlink, createDirPath fails because the symlink
/// itself is in the way — the target can't be created through it. We detect
/// this, resolve the symlink target, create it directly, then chmod through
/// the symlink path (which follows the link to the now-existing target).
fn ensureEnvlessDir(allocator: std.mem.Allocator, io: std.Io, envless_path: []const u8) Error!void {
    // Fast path: works when .envless doesn't exist or is a symlink to an
    // existing directory.
    if (std.Io.Dir.cwd().createDirPath(io, envless_path)) |_| {
        chmod(envless_path, 0o700) catch return Error.ChmodFailed;
        return;
    } else |_| {}

    // createDirPath failed — check if .envless is a broken symlink.
    var link_buf: [4096]u8 = undefined;
    const link_len = std.Io.Dir.cwd().readLink(io, envless_path, &link_buf) catch return Error.MkdirFailed;
    const target = link_buf[0..link_len];

    // Resolve the target: if relative, join with the parent of envless_path.
    const resolved = if (std.fs.path.isAbsolute(target))
        allocator.dupe(u8, target) catch return Error.OutOfMemory
    else blk: {
        const parent = std.fs.path.dirname(envless_path) orelse ".";
        break :blk std.fs.path.join(allocator, &.{ parent, target }) catch return Error.OutOfMemory;
    };
    defer allocator.free(resolved);

    // Create the target directory.
    std.Io.Dir.cwd().createDirPath(io, resolved) catch return Error.MkdirFailed;

    // chmod 0700 — follows symlinks, so it chmods the target.
    chmod(envless_path, 0o700) catch return Error.ChmodFailed;
}

// ----------------------------- tests -----------------------------------------

const testing = std.testing;

fn binAvailable(io: std.Io, name: []const u8) bool {
    var child = std.process.spawn(io, .{
        .argv = &.{ name, "--version" },
        .stdout = .ignore,
        .stderr = .ignore,
        .stdin = .ignore,
    }) catch return false;
    _ = child.wait(io) catch return false;
    return true;
}

test "init creates identity and returns age1 pubkey" {
    if (!binAvailable(std.testing.io, "age-keygen")) return error.SkipZigTest;
    const a = testing.allocator;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var _path_buf: [4096]u8 = undefined;
    const _path_len = try tmp.dir.realPath(std.testing.io, &_path_buf);
    const root = try a.dupe(u8, _path_buf[0.._path_len]);
    defer a.free(root);

    const s = Store.init(a, std.testing.io, root);
    try s.initStore();
    const pub_key = try s.pubKey();
    defer a.free(pub_key);
    try testing.expect(pub_key.len >= 10);
    try testing.expectEqualStrings("age1", pub_key[0..4]);
}

test "init is idempotent" {
    if (!binAvailable(std.testing.io, "age-keygen")) return error.SkipZigTest;
    const a = testing.allocator;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var _path_buf: [4096]u8 = undefined;
    const _path_len = try tmp.dir.realPath(std.testing.io, &_path_buf);
    const root = try a.dupe(u8, _path_buf[0.._path_len]);
    defer a.free(root);

    const s = Store.init(a, std.testing.io, root);
    try s.initStore();
    const p1 = try s.pubKey();
    defer a.free(p1);
    try s.initStore();
    const p2 = try s.pubKey();
    defer a.free(p2);
    try testing.expectEqualStrings(p1, p2);
}

test "set then get roundtrip" {
    if (!binAvailable(std.testing.io, "age-keygen") or !binAvailable(std.testing.io, "sops")) return error.SkipZigTest;
    const a = testing.allocator;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var _path_buf: [4096]u8 = undefined;
    const _path_len = try tmp.dir.realPath(std.testing.io, &_path_buf);
    const root = try a.dupe(u8, _path_buf[0.._path_len]);
    defer a.free(root);

    const s = Store.init(a, std.testing.io, root);
    try s.initStore();
    try s.set("dev", "OPENAI_API_KEY", "sk-test-xyz");

    var r = try s.get("dev", "OPENAI_API_KEY");
    defer r.deinit();
    try testing.expect(r.found);
    try testing.expectEqualStrings("sk-test-xyz", r.value);
}

test "read returns empty map when no secrets file" {
    if (!binAvailable(std.testing.io, "age-keygen")) return error.SkipZigTest;
    const a = testing.allocator;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var _path_buf: [4096]u8 = undefined;
    const _path_len = try tmp.dir.realPath(std.testing.io, &_path_buf);
    const root = try a.dupe(u8, _path_buf[0.._path_len]);
    defer a.free(root);

    const s = Store.init(a, std.testing.io, root);
    try s.initStore();
    var m = try s.read("dev");
    defer m.deinit();
    try testing.expectEqual(@as(usize, 0), m.inner.count());
}

test "set preserves existing keys" {
    if (!binAvailable(std.testing.io, "age-keygen") or !binAvailable(std.testing.io, "sops")) return error.SkipZigTest;
    const a = testing.allocator;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var _path_buf: [4096]u8 = undefined;
    const _path_len = try tmp.dir.realPath(std.testing.io, &_path_buf);
    const root = try a.dupe(u8, _path_buf[0.._path_len]);
    defer a.free(root);

    const s = Store.init(a, std.testing.io, root);
    try s.initStore();
    try s.set("dev", "A", "1");
    try s.set("dev", "B", "2");
    try s.set("dev", "C", "3");

    var m = try s.read("dev");
    defer m.deinit();
    try testing.expectEqualStrings("1", m.inner.get("A").?);
    try testing.expectEqualStrings("2", m.inner.get("B").?);
    try testing.expectEqualStrings("3", m.inner.get("C").?);
}

test "keys returns sorted key list with no values" {
    if (!binAvailable(std.testing.io, "age-keygen") or !binAvailable(std.testing.io, "sops")) return error.SkipZigTest;
    const a = testing.allocator;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var _path_buf: [4096]u8 = undefined;
    const _path_len = try tmp.dir.realPath(std.testing.io, &_path_buf);
    const root = try a.dupe(u8, _path_buf[0.._path_len]);
    defer a.free(root);

    const s = Store.init(a, std.testing.io, root);
    try s.initStore();
    try s.set("dev", "Z", "v");
    try s.set("dev", "A", "v");
    try s.set("dev", "M", "v");

    var r = try s.keys("dev");
    defer r.deinit();

    const want = [_][]const u8{ "A", "M", "Z" };
    try testing.expectEqual(want.len, r.keys.len);
    for (want, 0..) |w, i| try testing.expectEqualStrings(w, r.keys[i]);
}

test "initStore works when .envless is a symlink to an existing directory" {
    if (!binAvailable(std.testing.io, "age-keygen")) return error.SkipZigTest;
    const a = testing.allocator;
    const io = std.testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var _path_buf: [4096]u8 = undefined;
    const _path_len = try tmp.dir.realPath(io, &_path_buf);
    const root = try a.dupe(u8, _path_buf[0.._path_len]);
    defer a.free(root);

    // Create a target directory and symlink .envless → target.
    const target_dir = try std.fs.path.join(a, &.{ root, "real-envless" });
    defer a.free(target_dir);
    try std.Io.Dir.createDirAbsolute(io, target_dir, .default_dir);

    const link_path = try std.fs.path.join(a, &.{ root, ".envless" });
    defer a.free(link_path);
    try std.Io.Dir.symLinkAbsolute(io, target_dir, link_path, .{ .is_directory = true });

    // initStore should detect the existing symlink target and succeed.
    const s = Store.init(a, io, root);
    try s.initStore();
    const pub_key = try s.pubKey();
    defer a.free(pub_key);
    try testing.expectEqualStrings("age1", pub_key[0..4]);
}

test "initStore works when .envless is a broken symlink (target created)" {
    if (!binAvailable(std.testing.io, "age-keygen")) return error.SkipZigTest;
    const a = testing.allocator;
    const io = std.testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var _path_buf: [4096]u8 = undefined;
    const _path_len = try tmp.dir.realPath(io, &_path_buf);
    const root = try a.dupe(u8, _path_buf[0.._path_len]);
    defer a.free(root);

    // Create a broken symlink: .envless → real-envless (target doesn't exist).
    const target_dir = try std.fs.path.join(a, &.{ root, "real-envless" });
    defer a.free(target_dir);
    const link_path = try std.fs.path.join(a, &.{ root, ".envless" });
    defer a.free(link_path);
    try std.Io.Dir.symLinkAbsolute(io, target_dir, link_path, .{ .is_directory = true });

    // initStore should resolve the broken symlink, create the target, and succeed.
    const s = Store.init(a, io, root);
    try s.initStore();
    const pub_key = try s.pubKey();
    defer a.free(pub_key);
    try testing.expectEqualStrings("age1", pub_key[0..4]);

    // Verify identity.key was written through the symlink into the target.
    const id_in_target = try std.fs.path.join(a, &.{ target_dir, "identity.key" });
    defer a.free(id_in_target);
    std.Io.Dir.cwd().access(io, id_in_target, .{}) catch {
        try testing.expect(false); // identity.key should exist in the target dir
    };
}

test "set/get roundtrip through symlinked .envless" {
    if (!binAvailable(std.testing.io, "age-keygen") or !binAvailable(std.testing.io, "sops")) return error.SkipZigTest;
    const a = testing.allocator;
    const io = std.testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var _path_buf: [4096]u8 = undefined;
    const _path_len = try tmp.dir.realPath(io, &_path_buf);
    const root = try a.dupe(u8, _path_buf[0.._path_len]);
    defer a.free(root);

    // Create a broken symlink so initStore exercises the symlink path.
    const target_dir = try std.fs.path.join(a, &.{ root, "vault" });
    defer a.free(target_dir);
    const link_path = try std.fs.path.join(a, &.{ root, ".envless" });
    defer a.free(link_path);
    try std.Io.Dir.symLinkAbsolute(io, target_dir, link_path, .{ .is_directory = true });

    const s = Store.init(a, io, root);
    try s.initStore();
    try s.set("dev", "API_KEY", "sk-symlink-test");

    var r = try s.get("dev", "API_KEY");
    defer r.deinit();
    try testing.expect(r.found);
    try testing.expectEqualStrings("sk-symlink-test", r.value);
}

// --------------------- ENVLESS_ROOT resolution tests -------------------------

// libc env manipulation for the tests below (std.c does not export
// setenv/unsetenv; the binary links libc, so the symbols are available).
extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;
extern "c" fn unsetenv(name: [*:0]const u8) c_int;

/// Temporarily unset ENVLESS_ROOT, restoring the prior value (if any) when
/// the returned token is freed. Freed via the same allocator.
const SavedRootEnv = struct {
    saved: ?[:0]const u8,

    fn unset(a: std.mem.Allocator) !SavedRootEnv {
        if (std.c.getenv(ROOT_ENV)) |ptr| {
            const copy = try a.dupeSentinel(u8, std.mem.span(ptr), 0);
            _ = unsetenv(ROOT_ENV);
            return .{ .saved = copy };
        }
        return .{ .saved = null };
    }

    fn restore(self: SavedRootEnv, a: std.mem.Allocator) void {
        if (self.saved) |s| {
            _ = setenv(ROOT_ENV, s.ptr, 1);
            a.free(s);
        } else {
            _ = unsetenv(ROOT_ENV);
        }
    }
};

test "resolveRoot returns cwd when ENVLESS_ROOT is unset" {
    const a = testing.allocator;
    const io = std.testing.io;

    const env = try SavedRootEnv.unset(a);
    defer env.restore(a);

    const root = try resolveRoot(a, io);
    defer a.free(root);

    var cwd_buf: [4096]u8 = undefined;
    const cwd_len = try std.process.currentPath(io, &cwd_buf);
    try testing.expectEqualStrings(cwd_buf[0..cwd_len], root);
}

test "resolveRoot honors absolute ENVLESS_ROOT" {
    const a = testing.allocator;
    const io = std.testing.io;

    const env = try SavedRootEnv.unset(a);
    defer env.restore(a);

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var _path_buf: [4096]u8 = undefined;
    const _path_len = try tmp.dir.realPath(io, &_path_buf);
    const want = try a.dupeSentinel(u8, _path_buf[0.._path_len], 0);
    defer a.free(want);

    _ = setenv(ROOT_ENV, want.ptr, 1);

    const root = try resolveRoot(a, io);
    defer a.free(root);
    try testing.expectEqualStrings(_path_buf[0.._path_len], root);
}

test "resolveRoot joins relative ENVLESS_ROOT onto cwd" {
    const a = testing.allocator;
    const io = std.testing.io;

    const env = try SavedRootEnv.unset(a);
    defer env.restore(a);

    const rel = try a.dupeSentinel(u8, "some-vault-dir", 0);
    defer a.free(rel);
    _ = setenv(ROOT_ENV, rel.ptr, 1);

    const root = try resolveRoot(a, io);
    defer a.free(root);

    var cwd_buf: [4096]u8 = undefined;
    const cwd_len = try std.process.currentPath(io, &cwd_buf);
    try testing.expect(std.mem.startsWith(u8, root, cwd_buf[0..cwd_len]));
    try testing.expect(std.mem.endsWith(u8, root, "/some-vault-dir"));
}

test "resolveRoot treats empty ENVLESS_ROOT as unset" {
    const a = testing.allocator;
    const io = std.testing.io;

    const env = try SavedRootEnv.unset(a);
    defer env.restore(a);

    _ = setenv(ROOT_ENV, "", 1);

    const root = try resolveRoot(a, io);
    defer a.free(root);

    var cwd_buf: [4096]u8 = undefined;
    const cwd_len = try std.process.currentPath(io, &cwd_buf);
    try testing.expectEqualStrings(cwd_buf[0..cwd_len], root);
}

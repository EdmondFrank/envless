# AGENTS.md — gotchas for Claude Code in this repo

## Caveman + RTK install (project-scoped)

Both installed at project scope via:
- rtk: `rtk init` (no `--global`) → creates `CLAUDE.md` + `.rtk/filters.toml`. Instruction-based, no hook patching.
- caveman: standalone `hooks/install.sh` with `CLAUDE_CONFIG_DIR=$PWD/.claude` → writes `.claude/hooks/` + `.claude/settings.json`.

### Gotchas

1. **caveman standalone install ≠ skills.** `hooks/install.sh` wires hooks + statusline only. Slash commands (`/caveman`, `/caveman-commit`, `/caveman-review`) and skills (`caveman`, `caveman-commit`, `caveman-help`, `caveman-review`, `compress`) are NOT registered. Fix = symlink them in:
   ```bash
   for s in caveman caveman-commit caveman-help caveman-review compress; do
     ln -sfn /Users/billiboss/.claude-pessoal/plugins/marketplaces/caveman/skills/$s \
       /Users/billiboss/src/envless/.claude/skills/$s
   done
   for c in caveman caveman-commit caveman-review; do
     ln -sfn /Users/billiboss/.claude-pessoal/plugins/marketplaces/caveman/commands/$c.toml \
       /Users/billiboss/src/envless/.claude/commands/$c.toml
   done
   ```
   Then `/reload-plugins`.

2. **Caveman statusline collision.** Installer writes a project-level `statusLine` block into `.claude/settings.json` pointing at `caveman-statusline.sh`. The canonical statusline at `~/.claude/statusline.sh` ALREADY renders the `[CAVEMAN]` badge itself (reads the same `.caveman-active` flag). Project `statusLine` replaces the 3-line canonical with a single-line badge — lose git status, context %, etc. **Always delete the `statusLine` block from project `.claude/settings.json` after running caveman install.**

3. **Re-running `bash hooks/install.sh --force` will re-add the `statusLine` block.** Delete it again after every reinstall.

4. **`rtk init` writes `CLAUDE.md` at project root.** If a project `CLAUDE.md` exists, rtk merges/appends — verify before committing. New untracked items after a fresh install: `CLAUDE.md`, `.rtk/`, `.claude/`.

5. **rtk is not a skill.** Never appears in the skills list. Invoked only as a Bash prefix per the rules in `CLAUDE.md`.

## Zig toolchain — 0.17.0

The Zig codebase is pinned to **0.17.0** (`zig/.zigversion`). History: 0.13.0 → 0.16.0
(unified `std.Io`, which resolved the macOS 26 Tahoe linker errors — 0.13.0's bundled
`libSystem.tbd` lacked symbols that Tahoe's SDK exposes) → 0.17.0 (Configurer/Maker
split, SoA type reflection, `@backingInt`).

### What changed in the 0.17 bump

- `b.pathFromRoot(...)` → `b.root.access(io, sub_path, .{})` — the build root is a `Cache.Path`
- `if (b.args) |a| run_cmd.addArgs(a)` → `run_cmd.addPassthruArgs()`
- `b.getInstallPath(.bin, …)` removed — the install prefix is only known at make time, so
  `build.zig` injects an absolute binary path as a `build_options` string (`bin_path`) and
  `e2e.zig` reads it (`BIN` still wins when set)
- `allocator.dupeZ` → `allocator.dupeSentinel(u8, s, 0)`
- `zig fmt` rewrites `@intFromEnum` / `@enumFromInt` → `@backingInt` / `@fromBackingInt`
- release checksums: `sha256sum` / `shasum -a 256` already emit `<hex>  <name>`, so the
  `awk` re-format was dropped

### Rot fixed in the same pass (already broken on 0.16)

`src/systemd.zig` and the `.linux` arm of `src/cli/daemon.zig` are only analyzed when
cross-compiling for Linux, so they had drifted since 0.13: `std.fs.cwd()`,
`std.fs.selfExePath`, `std.process.Child.run`, plus a stale arity for
`systemd.install/uninstall/status`. Ported to `std.Io.Dir.*`, `std.process.run` and
`std.process.executablePath`; `systemd.*` now takes `(allocator, io, writer, home,
xdg_config, unit_override[, exe_path_override])` like `launchd.*`.

A real-run smoke test (macOS + a Linux container) also caught this: `streamWriteAll` in
`daemon.zig` / `mcp.zig` — and the e2e daemon client — wrote into a buffered `Io.Writer` and
returned without `flush()`, so `PING` / `LIST` / `GET` replies never reached clients. The
daemon/MCP socket path is only exercised by the Linux-gated e2e, so it went unnoticed since
0.16. They now call `try w.interface.flush();`.

### 0.16 migration notes (historical)

#### What changed in the 0.16 migration

- `std.fs.*` → `std.Io.Dir.*` / `std.Io.File.*` (unified I/O interface)
- `std.process.Child` → `std.process.spawn` / `std.process.run`
- `std.ArrayList.init(allocator)` → `.empty` + `deinit(allocator)` / `append(allocator, ...)`
- `std.process.getEnvVarOwned` → `std.c.getenv` + `std.mem.span` + `allocator.dupe`
- `std.process.getEnvMap` → iterate `std.c.environ` directly
- `std.net.Address.initUnix` → `std.Io.net.UnixAddress.init`
- `std.crypto.random.bytes` → `std.Io.randomSecure`
- `std.time.timestamp()` → `std.Io.Timestamp.now(io, .real).nanoseconds`
- `callconv(.C)` → `callconv(.c)`
- Writer/Reader pattern: `file.writer()` → `file.writer(io, &buf)` + `.interface` + `.flush()`
- `.Exited` → `.exited`, `.Signal` → `.signal` (lowercase enum variants)

#### Gotchas fixed during the 0.16 migration

1. **`ipc.socketPath` mkdir** — `createDirPath` was commented out ("io not available here yet"). Fixed by threading `io` through `socketPath`.
2. **`daemon.handleClient` buffer** — Was 4096-byte fixed stack buffer; large IPC requests (>4KB) returned `StreamTooLong`. Fixed with 1MB heap-allocated buffer.
3. **`daemon.serveExec` stdout/stderr drain** — Was sequential, causing deadlock when child writes > pipe buffer to one stream. Fixed with `std.Io.File.MultiReader` for concurrent drain.
4. **`sops.decrypt` shell injection** — Was using `sh -c "SOPS_AGE_KEY_FILE={s} exec sops ..."` (shell injection risk). Fixed with `std.process.run` + `.environ_map`.
5. **`backup.copyFile` buffer aliasing** — Reader's internal buffer was used as read destination. Fixed with separate `data_buf`.

### Local builds

`zig build`, `zig build test`, `zig build e2e` and `zig build release` work
natively on macOS 26 (Tahoe) with Zig 0.17.0. No Docker/OrbStack workaround
needed.

`zig build -Dzprof` (off by default) wraps the process allocator with
[zprof](https://github.com/andrvv/zprof) via `src/prof.zig` and prints an
allocation/leak summary to stderr at exit. This is the **only** leak signal
available: `main` ends with `std.process.exit`, which skips the
`defer safe_allocator.deinit()` leak check in `std/start.zig`. `main` also
allocates `argv` from `init.arena` rather than the GPA for the same reason —
a GPA allocation there would never be freed and would show up as a false leak.

Note: zprof fetches a tarball through Zig's HTTP client, which ignores
`https_proxy`/`HTTPS_PROXY`. On a machine that only reaches the network via a
proxy, seed the cache first: `curl -LO <url>` then
`zig fetch --save=zprof ./<file>.tar.gz`, and keep the hash in
`build.zig.zon` (the hash is content-based, so the `.url` can stay the GitHub
archive).

## Bash exception: bench/run.sh

The repo is otherwise full-Zig (e2e harness, build, release, CI all in
Zig). `bench/run.sh` is the single intentional bash exception — it
orchestrates `hyperfine`, parses `/usr/bin/time` output, and shells `jq`
for JSON munging. Porting it to Zig would be 500+ LOC of zero-value
infrastructure code; bench harnesses are bash-native by tradition.

If you ever do port it, the entrypoint contract is:
- Build the Zig binary via `(cd zig && zig build -Doptimize=ReleaseSmall)`
- Time each metric with hyperfine (or equivalent)
- Emit one verbose JSON to `bench/results/<sha>.json`
- Append one summary line to `bench/history.jsonl`

## Versioning policy (pre-1.0)

Until the project ships `v1.0.0`, every release **bumps MINOR**.

- Next release after `v0.0.2` is `v0.1.0`. Then `v0.2.0`, `v0.3.0`, ...
- `v0.X.0` is the only "normal" release shape pre-1.0.
- **PATCH (`v0.X.Y` with `Y > 0`)** is reserved for true hot-fixes — a
  critical regression in an already-published release that needs to
  ship within hours. Use sparingly. If you find yourself reaching for
  `v0.X.1` for anything that can wait until the next MINOR, bump
  MINOR instead.
- **MAJOR (`v1.0.0`)** is set deliberately by the maintainer; do not
  bump major automatically.
- Pre-release suffixes (`-rc1`, `-beta`, etc) are honored by
  `release.yml` and tagged as GitHub prereleases — fine for testing
  the pipeline without polluting the changelog.

Operationally: `git tag v0.X.0 && git push origin v0.X.0` is the
canonical release path. CI does the rest (build → publish → bump
brew formula → commit).

## MCP server cwd scope (v0.2.x)

`envless mcp` is rooted at the cwd of the process that launched it. That cwd is **whichever directory Claude Code (or the MCP client) was started in**. Consequence: one envless repo per MCP server instance.

- `init` is the **only** tool that accepts an explicit `path` argument — useful for bootstrapping a fresh repo from elsewhere.
- `set`, `get`, `list`, `migrate`, `whoami`, `envs` resolve `.envless/` from the MCP process cwd. They **do not** accept a cwd override.
- `exec` accepts a `cwd` for the spawned child but the env-decrypt path still uses the MCP server's cwd.

Practical implications:
- Multi-repo workflows need separate Claude Code sessions, each launched in the target repo. Don't try to drive two envless repos from a single MCP session — you'll silently read from the first.
- `init {"path":"/tmp/other-repo"}` creates `.envless/` there but subsequent `set` calls against the same MCP server will write to the original cwd's `.envless/` — confusing.
- When testing the MCP server from a Claude Code session rooted at the envless repo itself, `init` (no path) creates `.envless/` in the repo root. Clean up afterwards (`rm -rf .envless secrets`) — identity.key is gitignored but `recipients` + `secrets/` are not.

v0.3.x candidate: add optional `cwd` param to `set/get/list/migrate` so a single MCP server can target multiple envless repos. Until then, **one repo per MCP server**.

**Update — `ENVLESS_ROOT` (v0.3.x):** every store operation (CLI `init/set/get/list/exec/migrate/backup`, MCP tools, daemon requests) now resolves its vault anchor via `store.resolveRoot`: `$ENVLESS_ROOT` when set (relative values join onto cwd, empty = unset), else the process cwd. This is the supported vault-directory override — set it in the MCP server's or daemon's environment to relocate `.envless/` + `secrets/` without changing directories. `exec` children still run in the real cwd; only the vault moves. `backup` skips its walk-up when the var is set (exit 64 if `.envless/identity.key` is missing there).

## Benchmark history storage

Format: **JSONL** at `bench/history.jsonl` (one line = one bench run, keyed by `sha` + `timestamp`). Not SQLite, not per-SHA files-only.

Rationale:
- Line-based git diffs — every release shows a single appended line, trivial to review.
- Claude Code reads it with the `Read` tool directly, no driver.
- `jq -s '.[] | select(.sha=="…")' bench/history.jsonl` for queries; `tail -1` for latest; `wc -l` for run count.
- SQLite = binary blob → opaque diffs, lock contention, schema migrations, can't be read without the sqlite CLI.
- Dataset stays tiny (one row per release/PR run for years) — index/query speed irrelevant.

Schema per line (extend, never rename):
```json
{"schema_version":1,"sha":"<full-sha>","ref":"<tag-or-branch>","timestamp":"<iso8601>","os":"darwin","arch":"arm64","toolchain":{"go":"1.26.0","zig":"0.16.0"},"binaries":{"go":{"build_ms":...,"size_b":...,"cold_start_ms":...,"list_ms":...,"exec_ms":...,"rss_b":...,"e2e_s":...},"zig":{...}}}
```

Bench harness writes one line via `>>` append. Per-SHA detail JSONs (`bench/results/<sha>.json`) stay as the verbose source for raw hyperfine output; `history.jsonl` is the summarized index the changelog renderer reads. Both committed.

**Don't** introduce SQLite for "queries later" — when the dataset outgrows JSONL (10k+ rows), the right next step is DuckDB-over-JSONL, not SQLite.

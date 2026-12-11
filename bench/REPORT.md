# bench/REPORT.md — methodology

Result files: `bench/results/<sha>.json` per-SHA (verbose timer output),
with a one-line summary appended to `bench/history.jsonl`.

The harness measures **the Zig binary only**. Pre-cutover Go numbers
remain in `bench/history.jsonl` as historical data (lines with `go.*`
keys) — they are not re-measured, and `compare.sh` skips toolchain
labels that are missing from either side.

## Why the metric set changed

Two releases moved the hot path, so the old four-latency set no longer
described the binary:

1. **Masking became unconditional.** `envless exec` had a `--no-mask`
   escape hatch; it is gone. Every exec now pipes the child's
   stdout/stderr through `redact.StreamMasker` *unless* no value in the
   env reaches `MIN_SECRET_LEN` (4 bytes) — then the child inherits stdio
   and nothing is scanned. The old single `exec_latency_sec` measured
   the masked path only, on a seed whose values were all maskable, so it
   could not show the fast path or any scaling with secret shape.
2. **Two new surfaces**: the MCP `exec` tool (JSON-RPC over stdio, both
   pipes drained with `MultiReader`, masked while capturing) and the
   daemon `EXEC` request (unix socket). Neither was measured.

## What gets measured

- **Build time** — `cd zig && zig build -Doptimize=ReleaseSmall`, cache
  removed before every run, so each sample is a cold rebuild against a
  primed Zig stdlib cache.
- **Binary size** — `stat` on `zig/zig-out/bin/envless`.
- **Cold start** — `envless --version`. Near the timer's resolution:
  read it as "process spawn cost", not a latency budget.
- **`envless list --env=dev`** — 10-key seed; dominated by the `sops`
  decrypt subprocess, not by envless.
- **`envless exec` × 4 seed shapes** — the same command (`-- true`)
  across `short` (masker inert, stdio inherited), `small` (10 keys,
  masked), `dense` (64 keys), `wide` (one 4 KiB value). The difference
  between `exec_inherit_sec` and `exec_masked_sec` is the cost of the
  pipe + scan machinery itself, free of seeding differences.
- **Masker throughput** — `yes hello-world | head -c 1048576` as the
  child, output dropped to `/dev/null`; `exec_1mib_sec` is the wall time
  and `exec_mib_per_sec = 1 / (exec_1mib_sec - exec_masked_sec)` removes
  the `sops decrypt` baseline. This is the only metric that scales with
  output volume.
- **MCP exec round trip** — one `initialize` + one `tools/call exec`
  per sample, whole session wall time.
- **Daemon EXEC round trip** (`--with-daemon`) — private daemon on a
  throwaway `$HOME`, one `EXEC` per sample; killed with `SIGKILL`
  because the daemon ignores `SIGTERM`.
- **Peak RSS** — `/usr/bin/time` around `list`, around the 1 MiB exec,
  and around `--version`. `rusage` reports the largest process in the
  tree, so the first two are sops's footprint (~35 MB); only the
  `--version` sample (`peak_rss_self_bytes`) isolates envless (~3 MB).
- **E2E wall-clock** — `zig build e2e`. Captures the contributor-visible
  test loop, and gates the run (a red suite fails the bench).

## Timer backend

`hyperfine` when installed, otherwise an embedded perl runner using
`Time::HiRes::clock_gettime(CLOCK_MONOTONIC)` around
`system('/bin/sh','-c',$cmd)`. Both emit
`{"results":[{"mean","stddev","median","min","max","times"}]}`; the
backend used is recorded as `toolchain_versions.timer`. The fallback
exists so the harness runs on a bare macOS install, where hyperfine is
not part of the base system and is not worth a `brew install` just to
read a regression.

## Caveats

- Local-laptop and CI-runner numbers are not comparable. `compare.sh`
  always diffs two runs on the *same* runner.
- Cold start sits at the timer floor; use the reported stddev.
- Peak RSS covers the envless process only — not the sops/age children.
- `exec_*_sec` includes `sops` decrypt; it is a change detector, not a
  pure masking benchmark. The masking-only signal is
  `exec_masked_sec − `exec_inherit_sec`, and the throughput metric.
- `bench/run.sh` is the one intentional bash file in the otherwise
  full-Zig repo. See AGENTS.md.
- `bench/run.sh` exits non-zero on any subprocess failure (`set -euo
  pipefail`), so a broken e2e run fails loudly rather than silently
  embedding `e2e_wallclock_sec: null`.

## Reproduce

```bash
# from repo root, with jq + sops + age + zig (hyperfine + nc optional)
bench/run.sh
jq . bench/results/$(git rev-parse HEAD).json
jq -r 'select(.sha=="'$(git rev-parse HEAD)'") | .metrics' bench/history.jsonl
```

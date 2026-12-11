# `bench/` — envless DevOps metric harness

This harness measures the operational cost of the envless Zig binary
across releases. It emits a single JSON file per git SHA and a
comparison script renders a markdown delta table that CI posts on PRs.

> Note: `bench/run.sh` is the one intentional bash file in an otherwise
> full-Zig repo — hyperfine orchestration is bash-native by tradition.
> See AGENTS.md.

## Layout

```
bench/
  run.sh         # build + measure + emit results/<sha>.json
  seed.sh        # deterministic seed repos, one per exec shape
  compare.sh     # diff two result files → markdown table
  results/       # one JSON per measured SHA, committed
  history.jsonl  # one summary line per measured SHA, committed
  REPORT.md      # methodology + caveats (free-form)
```

## Prereqs

| tool | why | required |
|---|---|---|
| `jq` | result aggregation, delta math | yes |
| `zig` | builds the binary and runs the e2e suite | yes |
| `sops`, `age` | envless shells out to these to seed the repos | yes |
| `perl` | fallback timer + sub-second e2e timing (ships with macOS/Linux) | yes |
| `hyperfine` | statistical timing; better outlier reporting | no |
| `nc` | only for `--with-daemon` | no |

Install on macOS: `brew install jq sops age zig` (add `hyperfine` for the
preferred timer). On Debian/Ubuntu: `apt-get install jq age`, a sops
release tarball, and Zig from the upstream tarball pinned to
`zig/.zigversion`.

**Timer backend.** `run.sh` uses `hyperfine` when it is on `PATH`
(`--warmup`/`--runs`/`--export-json`). Otherwise it falls back to an
embedded perl `clock_gettime` runner that spawns each command `runs`
times through `/bin/sh -c` and emits the same
`{"results":[{"mean","stddev","median","min","max","times"}]}` shape, so
every consumer is backend-agnostic. The backend actually used is
recorded as `toolchain_versions.timer`.

## Run locally

```bash
bench/run.sh                # full run
bench/run.sh --quick        # 3-20 runs instead of 10-50, for iterating
bench/run.sh --with-daemon  # also time a daemon EXEC round trip
```

→ `bench/results/<git-sha>.json`, plus one appended line in
`bench/history.jsonl`.

## What gets measured

| metric | what it exercises |
|---|---|
| `build_time_sec` | `cd zig && zig build -Doptimize=ReleaseSmall`, cache wiped before every run |
| `binary_size_bytes` | `stat` on `zig/zig-out/bin/envless` |
| `cold_start_sec` | `envless --version` — the process-spawn floor |
| `list_latency_sec` | `envless list --env=dev`, 10-key repo (dominated by `sops decrypt`) |
| `exec_inherit_sec` | `exec -- true` where every value is < 4 bytes → `Masker.count() == 0`, stdio inherited |
| `exec_masked_sec` | `exec -- true`, 10 keys → pipe + `StreamMasker` (also emitted as `exec_latency_sec`, the pre-profile name, so old history entries stay comparable) |
| `exec_masked_dense_sec` | 64 keys × 32 B → scan cost grows with entry count |
| `exec_masked_wide_sec` | one 4 KiB value → longest-value-first + lookahead cost |
| `exec_1mib_sec` | 1 MiB of child output through the redactor |
| `exec_mib_per_sec` | derived: `1 / (exec_1mib_sec - exec_masked_sec)`, i.e. masker throughput with the decrypt baseline removed. Higher is better |
| `mcp_exec_roundtrip_sec` | `initialize` + `tools/call exec` over stdio (MultiReader capture + masking) |
| `daemon_exec_sec` | one `EXEC` over the unix socket — `--with-daemon` only |
| `peak_rss_bytes` | `/usr/bin/time` around one `list` — tree max, so the sops child dominates |
| `peak_rss_exec_bytes` | same for the 1 MiB exec |
| `peak_rss_self_bytes` | `/usr/bin/time` around `--version` — no children, so this is envless alone |
| `e2e_wallclock_sec` | `zig build e2e` wall time |

The four exec shapes come from `seed.sh <bin> <dir> <profile>`:

| profile | shape | why |
|---|---|---|
| `short` | 10 keys × 3 B | nothing reaches `MIN_SECRET_LEN`, so the masker is inert |
| `small` | 10 keys × 8 B | the historical shape; keeps old numbers comparable |
| `dense` | 64 keys × 32 B | expensive scan, many entries |
| `wide` | 9 small + one 4 KiB | longest-value-first and lookahead cost |

`small` deliberately keeps the original `BENCH_KEY_01..10` / `value-NN`
seed, so a new run stays comparable with pre-profile entries in
`history.jsonl`.

## Interpreting results

The JSON shape (`schema_version: 1`):

```jsonc
{
  "git_sha": "…",
  "timestamp": "2026-…Z",
  "platform":  { "os": "Darwin", "arch": "arm64" },
  "toolchain_versions": { "zig": "0.17.0", "timer": "perl-timeit (Time::HiRes 1.9764)" },
  "toolchains": [
    {
      "label": "zig",
      "binary": "/…/zig/zig-out/bin/envless",
      "binary_size_bytes": 152000,
      "build_time_sec":        { "mean": 21.0, "stddev": 0.4, "min": 20.5, "max": 22.1, "runs": 10 },
      "cold_start_sec":        { … },
      "list_latency_sec":      { … },
      "exec_inherit_sec":      { … },
      "exec_masked_sec":       { … },
      "exec_masked_dense_sec": { … },
      "exec_masked_wide_sec":  { … },
      "exec_1mib_sec":         { … },
      "exec_mib_per_sec":      250.0,
      "mcp_exec_roundtrip_sec": { … },
      "daemon_exec_sec":       30.0,          // only with --with-daemon
      "peak_rss_bytes":        5128192,
      "peak_rss_exec_bytes":   8388608,
      "e2e_wallclock_sec":     110.0
    }
  ]
}
```

Lower is better for every metric except `exec_mib_per_sec`.

```bash
bench/compare.sh <baseline-sha> <candidate-sha>
```

Fields missing from an older result file render as `n/a`, so comparing a
pre-masking baseline against a current run still works.

## Adding a new metric

1. Measure it in `bench_zig()` with
   `timed <out.json> <runs> <warmup> <prepare|-> <command>`, where
   `<command>` is a shell string (single-quote any path).
2. Add the field to the `jq -n` object that emits the per-toolchain JSON.
   `snake_case`, unit suffix (`_sec`, `_bytes`).
3. Add the key to the `history.jsonl` mapping at the bottom of `run.sh`.
4. Add one row to the `ROWS` table in `compare.sh`:
   `key|label|unit|lower_is_better|shape`, where `shape` is `mean` or
   `scalar`.
5. Bump `schema_version` only if an existing field's shape changes.
6. Document it here.

## Platform notes & caveats

- **Peak RSS units**: macOS `/usr/bin/time -l` reports bytes; GNU
  `/usr/bin/time -v` reports kilobytes. `run.sh` normalises to bytes; a
  platform without either flag yields `-1` and the comparison renders
  `n/a`.
- **The build metric wipes its own artefact.** `--prepare` deletes
  `zig/zig-out` and `zig/.zig-cache` before every run, so the script
  rebuilds once afterwards for the size/cold-start/RSS steps.
- **Cold start is near the timer floor.** With hyperfine (~5 ms
  calibration floor) treat it as "indistinguishable from process spawn";
  the fallback timer resolves to ~µs but adds one `fork`/`exec` per run.
- **Peak RSS is the largest process in the tree.** `/usr/bin/time` reports
  `rusage(RUSAGE_CHILDREN)`, so `list`/`exec` numbers are sops's footprint
  (~35 MB, Go runtime), not envless's. Only `peak_rss_self_bytes`
  (`--version`, no children) isolates envless (~3 MB).
- **Cold start carries one `sh -c` spawn** (~3-4 ms on macOS, where
  `/bin/sh` is bash). That is the same wrapper hyperfine uses, so the
  number is comparable across runs but not with June's Linux figures.
- **`--with-daemon` kills the daemon with `SIGKILL`.** `envless daemon`
  does not act on `SIGTERM` (separate bug).
- **Local and CI numbers are not comparable.** `compare.sh` diffs two
  runs on the same machine.
- `bench/run.sh` exits non-zero on any failure (`set -euo pipefail`), so
  a broken e2e run fails CI loudly instead of embedding a null metric.

## CI

`.github/workflows/bench.yml` runs `bench/run.sh` against both PR HEAD and
`main` HEAD on `ubuntu-latest` (hyperfine backend), then posts the
comparison as a PR comment. Both result JSONs are uploaded as workflow
artifacts.

#!/usr/bin/env bash
# bench/run.sh — DevOps metric driver for envless (Zig-only).
#
# Builds zig/zig-out/bin/envless (ReleaseSmall), measures the operational
# surface of the current binary, and emits one verbose JSON file under
# bench/results/<sha>.json plus one summary line appended to
# bench/history.jsonl.
#
# Usage: bench/run.sh [--quick] [--with-daemon]
#   --quick        fewer runs (warmup 1, 3-20 runs) for local iteration
#   --with-daemon  also time a daemon EXEC round trip (spawns a private daemon
#                  on a throwaway $HOME; needs `nc`)
#
# Metric set covers the paths that exist today: the zero-secret exec fast path,
# the masked exec path at three secret shapes, masker throughput over 1 MiB of
# child output, the MCP exec round trip, peak RSS, and e2e wall-clock.
#
# Timer backend: hyperfine when installed, otherwise an embedded perl
# clock_gettime runner emitting the same JSON shape. Both are equivalent for
# these durations; hyperfine adds outlier detection and shell-expansion
# checks.
#
# Exits non-zero on any benchmark failure so CI fails loudly.
#
# This is the ONE intentional bash file remaining in the repo — orchestration
# is bash-native by tradition and porting it to Zig is 500+ LOC of zero-value
# infrastructure code. See AGENTS.md.
#
# Prereqs: jq, zig, sops, age, perl (hyperfine optional).

set -euo pipefail

# --- locate repo root and bench dir ------------------------------------------------
SCRIPT_DIR="$( cd "$( dirname "${BASH_SOURCE[0]}" )" && pwd )"
REPO_ROOT="$( cd "$SCRIPT_DIR/.." && pwd )"
RESULTS_DIR="$SCRIPT_DIR/results"
mkdir -p "$RESULTS_DIR"

cd "$REPO_ROOT"

QUICK=0
WITH_DAEMON=0
for arg in "$@"; do
  case "$arg" in
    --quick) QUICK=1 ;;
    --with-daemon) WITH_DAEMON=1 ;;
    -h|--help)
      sed -n '2,30p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
      exit 0
      ;;
    *)
      echo "bench: unknown argument: $arg" >&2
      exit 64
      ;;
  esac
done

# --- preflight --------------------------------------------------------------------
need() {
  command -v "$1" >/dev/null 2>&1 || { echo "bench: missing required tool: $1" >&2; exit 1; }
}
need jq
need zig
need sops
need age
need perl

# --- run counts -------------------------------------------------------------------
if [[ $QUICK -eq 1 ]]; then
  RUNS_BUILD=3; RUNS_COLD=20; RUNS_LAT=10; RUNS_IO=5; RUNS_MCP=8
else
  RUNS_BUILD=10; RUNS_COLD=50; RUNS_LAT=30; RUNS_IO=10; RUNS_MCP=20
fi

GIT_SHA="$(git rev-parse HEAD 2>/dev/null || echo unknown)"
GIT_SHORT="$(git rev-parse --short HEAD 2>/dev/null || echo unknown)"
OS_NAME="$(uname -s)"
ARCH_NAME="$(uname -m)"
TIMESTAMP="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
ZIG_VERSION="$(zig version)"

# --- scratch ----------------------------------------------------------------------
TMP="$(mktemp -d -t envless-bench-XXXXXX)"
DAEMON_PID=""
cleanup() {
  if [[ -n "$DAEMON_PID" ]]; then
    # The daemon ignores SIGTERM; SIGKILL is the only thing that stops it.
    kill -9 "$DAEMON_PID" 2>/dev/null || true
  fi
  rm -rf "$TMP"
}
trap cleanup EXIT INT TERM

# --- timer backend ----------------------------------------------------------------
# Fallback timer: runs the command `runs` times under /bin/sh -c and emits a
# hyperfine-shaped JSON file, so every consumer below is backend-agnostic.
TIMEIT="$TMP/timeit.pl"
cat > "$TIMEIT" <<'PERL'
use strict;
use warnings;
use Time::HiRes qw(clock_gettime CLOCK_MONOTONIC);

my ($runs, $warmup, $prepare, $cmd) = @ARGV;
die "timeit: missing command\n" unless defined $cmd;
$runs = int($runs);
$warmup = int($warmup);

sub spawn { system('/bin/sh', '-c', $_[0]); }

for (1 .. $warmup) {
    spawn($prepare) if $prepare ne '-';
    spawn($cmd);
}

my @t;
for (1 .. $runs) {
    spawn($prepare) if $prepare ne '-';
    my $s = clock_gettime(CLOCK_MONOTONIC);
    spawn($cmd);
    push @t, clock_gettime(CLOCK_MONOTONIC) - $s;
}

my $n = scalar @t;
my $sum = 0;
$sum += $_ for @t;
my $mean = $sum / $n;
my $var = 0;
$var += ($_ - $mean) ** 2 for @t;
my $stddev = $n > 1 ? sqrt($var / ($n - 1)) : 0;
my @sorted = sort { $a <=> $b } @t;
my $median = $n % 2 ? $sorted[int($n / 2)] : ($sorted[$n / 2 - 1] + $sorted[$n / 2]) / 2;

my $shown = $cmd;
$shown =~ s/"/'/g;

print '{"results":[{"command":"', $shown, '"',
    ',"mean":', sprintf('%.9f', $mean),
    ',"stddev":', sprintf('%.9f', $stddev),
    ',"median":', sprintf('%.9f', $median),
    ',"user":0.0,"system":0.0',
    ',"min":', sprintf('%.9f', $sorted[0]),
    ',"max":', sprintf('%.9f', $sorted[-1]),
    ',"times":[', join(',', map { sprintf('%.9f', $_) } @t), ']}', "]}\n";
PERL

if command -v hyperfine >/dev/null 2>&1; then
  TIMER=hyperfine
  TIMER_VERSION="hyperfine $(hyperfine --version | awk '{print $2}')"
else
  TIMER=perl
  TIMER_VERSION="perl-timeit (Time::HiRes $(perl -MTime::HiRes -e 'print $Time::HiRes::VERSION'))"
fi

# timed <out.json> <runs> <warmup> <prepare|-> <shell-command>
timed() {
  local out="$1" runs="$2" warmup="$3" prepare="$4" cmd="$5"
  if [[ "$TIMER" == hyperfine ]]; then
    local args=(--warmup "$warmup" --runs "$runs" --export-json "$out")
    if [[ "$prepare" != "-" ]]; then
      args+=(--prepare "$prepare")
    fi
    hyperfine "${args[@]}" "$cmd"
  else
    perl "$TIMEIT" "$runs" "$warmup" "$prepare" "$cmd" > "$out"
  fi
}

# --- platform helpers -------------------------------------------------------------
binsize() {
  if [[ "$OS_NAME" == "Darwin" ]]; then
    stat -f '%z' "$1"
  else
    stat -c '%s' "$1"
  fi
}

# peak RSS in bytes, cross-platform. Echoes -1 if parsing fails.
peak_rss_bytes() {
  local cmd_out="" rss=""
  if [[ "$OS_NAME" == "Darwin" ]]; then
    # /usr/bin/time -l reports max RSS in bytes on macOS.
    cmd_out="$(/usr/bin/time -l "$@" 2>&1 1>/dev/null || true)"
    rss="$(printf '%s\n' "$cmd_out" | awk '/maximum resident set size/ {print $1; exit}')"
  else
    # /usr/bin/time -v reports max RSS in kilobytes on GNU/Linux.
    cmd_out="$(/usr/bin/time -v "$@" 2>&1 1>/dev/null || true)"
    local kb
    kb="$(printf '%s\n' "$cmd_out" | awk -F': ' '/Maximum resident set size/ {print $2; exit}')"
    if [[ -n "${kb:-}" ]]; then
      rss=$(( kb * 1024 ))
    fi
  fi
  if [[ -z "${rss:-}" ]]; then
    echo "-1"
  else
    echo "$rss"
  fi
}

now_sec() { perl -MTime::HiRes=time -e 'printf "%.3f", time'; }

# --- per-toolchain bench runner ---------------------------------------------------
bench_zig() {
  local label="zig"
  local bin_path="$REPO_ROOT/zig/zig-out/bin/envless"
  local build_sh="cd zig && zig build -Doptimize=ReleaseSmall"
  local build_cmd="bash -c '$build_sh'"
  local build_prepare="rm -rf '$REPO_ROOT/zig/zig-out' '$REPO_ROOT/zig/.zig-cache'"

  echo "==> [$label] bench start (bin=$bin_path, timer=$TIMER)" >&2

  # 1. Build time. `--prepare` wipes the cache so every run is a cold rebuild.
  local build_json="$TMP/${label}-build.json"
  echo "    [$label] build time ($RUNS_BUILD runs)" >&2
  if ! timed "$build_json" "$RUNS_BUILD" 1 "$build_prepare" "$build_cmd"; then
    echo "    [$label] build FAILED" >&2
    return 1
  fi

  # The prepare hook removes the artifact after the last run: rebuild once for
  # every metric that needs a binary.
  ( cd "$REPO_ROOT/zig" && zig build -Doptimize=ReleaseSmall ) >&2
  if [[ ! -x "$bin_path" ]]; then
    echo "    [$label] artifact missing after build" >&2
    return 1
  fi

  # 2. Binary size.
  local size_bytes
  size_bytes="$(binsize "$bin_path")"
  echo "    [$label] size=${size_bytes}B" >&2

  # 3. Cold start.
  local cold_json="$TMP/${label}-cold.json"
  echo "    [$label] cold start ($RUNS_COLD runs)" >&2
  timed "$cold_json" "$RUNS_COLD" 3 "-" "'$bin_path' --version"

  # 4. Seeds — one repo per exec shape.
  local seed_short="$TMP/seed-short"
  local seed_small="$TMP/seed-small"
  local seed_dense="$TMP/seed-dense"
  local seed_wide="$TMP/seed-wide"
  echo "    [$label] seeding (short/small/dense/wide)" >&2
  for profile in short small dense wide; do
    local dir="$TMP/seed-$profile"
    rm -rf "$dir"
    mkdir -p "$dir"
    "$SCRIPT_DIR/seed.sh" "$bin_path" "$dir" "$profile" >&2
  done

  # 5. `envless list` latency.
  local list_json="$TMP/${label}-list.json"
  echo "    [$label] list latency" >&2
  ( cd "$seed_small" && timed "$list_json" "$RUNS_LAT" 3 "-" "'$bin_path' list --env=dev" )

  # 6. `envless exec` across the four seed shapes.
  #    short -> zero maskable values -> inherited stdio
  #    small -> 10 keys            dense -> 64 keys            wide -> 4 KiB value
  local shape
  for shape in short small dense wide; do
    local out="$TMP/${label}-exec-$shape.json"
    echo "    [$label] exec latency ($shape)" >&2
    ( cd "$TMP/seed-$shape" && timed "$out" "$RUNS_LAT" 3 "-" "'$bin_path' exec --env=dev -- true" )
  done

  # 7. Masker throughput — 1 MiB of child output through the redactor.
  local io_script="$TMP/exec-1mib.sh"
  cat > "$io_script" <<SH
#!/bin/sh
exec "$bin_path" exec --env=dev -- /bin/sh -c 'yes hello-world | head -c 1048576' >/dev/null
SH
  chmod +x "$io_script"
  local io_json="$TMP/${label}-io.json"
  echo "    [$label] 1 MiB through masker ($RUNS_IO runs)" >&2
  ( cd "$seed_small" && timed "$io_json" "$RUNS_IO" 1 "-" "'$io_script'" )

  # 8. MCP exec round trip — initialize + tools/call over stdio, one session.
  local mcp_script="$TMP/mcp-once.sh"
  cat > "$mcp_script" <<SH
#!/bin/sh
cd "$seed_small" || exit 1
{
  echo '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2024-11-05","capabilities":{},"clientInfo":{"name":"bench","version":"1"}}}'
  echo '{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"exec","arguments":{"env":"dev","argv":["true"]}}}'
} | "$bin_path" mcp >/dev/null
SH
  chmod +x "$mcp_script"
  local mcp_json="$TMP/${label}-mcp.json"
  echo "    [$label] MCP exec round trip ($RUNS_MCP runs)" >&2
  timed "$mcp_json" "$RUNS_MCP" 1 "-" "'$mcp_script'"

  # 9. Peak RSS. /usr/bin/time reports the largest process in the tree, so
  # the list/exec numbers are dominated by the sops child (~35 MB, Go runtime).
  # `--version` spawns no children, which isolates envless's own footprint.
  local rss rss_exec rss_self
  echo "    [$label] peak RSS" >&2
  rss="$(cd "$seed_small" && peak_rss_bytes "$bin_path" list --env=dev)"
  rss_exec="$(cd "$seed_small" && peak_rss_bytes "$io_script")"
  rss_self="$(peak_rss_bytes "$bin_path" --version)"

  # 10. Optional: daemon EXEC round trip (private daemon, throwaway $HOME).
  local daemon_json="$TMP/${label}-daemon.json"
  if [[ $WITH_DAEMON -eq 1 ]]; then
    if ! command -v nc >/dev/null 2>&1; then
      echo "    [$label] --with-daemon needs nc; skipping" >&2
    else
      local dhome="$TMP/dhome"
      mkdir -p "$dhome"
      echo "    [$label] daemon EXEC round trip" >&2
      # Start it from a subshell so bash does not print a "Killed" job
      # notification for the SIGKILL below.
      ( HOME="$dhome" ENVLESS_ROOT="$seed_dense" "$bin_path" daemon >"$TMP/daemon.log" 2>&1 &
        echo $! > "$TMP/daemon.pid" )
      DAEMON_PID="$(cat "$TMP/daemon.pid")"
      local sock="$dhome/.cache/envless/sock"
      local waited=0
      while [[ ! -S "$sock" && $waited -lt 50 ]]; do
        sleep 0.1
        waited=$((waited + 1))
      done
      if [[ -S "$sock" ]]; then
        local dscript="$TMP/daemon-exec.sh"
        cat > "$dscript" <<SH
#!/bin/sh
argv=\$(printf '%s' '["true"]' | base64 | tr -d '\n')
printf 'EXEC\tdev\t%s\t%s\t\t5000\n' "\$1" "\$argv" | nc -U "\$2" >/dev/null
SH
        chmod +x "$dscript"
        timed "$daemon_json" "$RUNS_LAT" 1 "-" "'$dscript' '$seed_dense' '$sock'"
      else
        echo "    [$label] daemon socket never appeared; skipping" >&2
      fi
      if [[ -n "$DAEMON_PID" ]]; then
        kill -9 "$DAEMON_PID" 2>/dev/null || true
        DAEMON_PID=""
      fi
    fi
  fi

  # 11. E2E wall-clock.
  echo "    [$label] e2e wall-clock" >&2
  local e2e_start e2e_end e2e_dur
  e2e_start="$(now_sec)"
  if ! ( cd "$REPO_ROOT/zig" && zig build e2e ) >"$TMP/${label}-e2e.log" 2>&1; then
    echo "    [$label] e2e FAILED — see log below" >&2
    tail -40 "$TMP/${label}-e2e.log" >&2 || true
    return 1
  fi
  e2e_end="$(now_sec)"
  e2e_dur="$(awk -v a="$e2e_start" -v b="$e2e_end" 'BEGIN{printf "%.3f", b - a}')"

  # 12. Emit JSON for this toolchain.
  jq -n \
    --arg label "$label" \
    --arg bin "$bin_path" \
    --argjson size "$size_bytes" \
    --argjson rss "$rss" \
    --argjson rss_exec "$rss_exec" \
    --argjson rss_self "$rss_self" \
    --argjson e2e_sec "$e2e_dur" \
    --slurpfile build "$build_json" \
    --slurpfile cold "$cold_json" \
    --slurpfile list "$list_json" \
    --slurpfile e_inherit "$TMP/${label}-exec-short.json" \
    --slurpfile e_masked "$TMP/${label}-exec-small.json" \
    --slurpfile e_dense "$TMP/${label}-exec-dense.json" \
    --slurpfile e_wide "$TMP/${label}-exec-wide.json" \
    --slurpfile io "$io_json" \
    --slurpfile mcp "$mcp_json" \
    'def stat($p): {
        mean:   $p[0].results[0].mean,
        stddev: $p[0].results[0].stddev,
        min:    $p[0].results[0].min,
        max:    $p[0].results[0].max,
        runs:   ($p[0].results[0].times | length)
      };
      ($io[0].results[0].mean) as $io_mean |
      ($e_masked[0].results[0].mean) as $base_mean |
      {
        label: $label,
        binary: $bin,
        binary_size_bytes: $size,
        build_time_sec: stat($build),
        cold_start_sec: stat($cold),
        list_latency_sec: stat($list),
        exec_inherit_sec: stat($e_inherit),
        exec_masked_sec: stat($e_masked),
        exec_latency_sec: stat($e_masked), # deprecated alias for pre-profile history entries
        exec_masked_dense_sec: stat($e_dense),
        exec_masked_wide_sec: stat($e_wide),
        exec_1mib_sec: stat($io),
        exec_mib_per_sec: (if ($io_mean - $base_mean) > 0.0001 then (1 / ($io_mean - $base_mean)) else 0 end),
        mcp_exec_roundtrip_sec: stat($mcp),
        peak_rss_bytes: $rss,
        peak_rss_exec_bytes: $rss_exec,
        peak_rss_self_bytes: $rss_self,
        e2e_wallclock_sec: $e2e_sec
      }' > "$TMP/${label}.json"

  if [[ -s "$daemon_json" ]]; then
    jq --slurpfile d "$daemon_json" \
      '. * { daemon_exec_sec: $d[0].results[0].mean }' \
      "$TMP/${label}.json" > "$TMP/${label}.merged.json"
    mv "$TMP/${label}.merged.json" "$TMP/${label}.json"
  fi

  cat "$TMP/${label}.json"
}

# --- run benchmarks ---------------------------------------------------------------
bench_zig > "$TMP/zig.json"
jq -n --slurpfile z "$TMP/zig.json" '[$z[0]]' > "$TMP/toolchains.json"

# --- assemble final result file ---------------------------------------------------
OUT_FILE="$RESULTS_DIR/${GIT_SHA}.json"
jq -n \
  --arg sha "$GIT_SHA" \
  --arg short "$GIT_SHORT" \
  --arg ts "$TIMESTAMP" \
  --arg os "$OS_NAME" \
  --arg arch "$ARCH_NAME" \
  --arg zig_v "$ZIG_VERSION" \
  --arg timer "$TIMER_VERSION" \
  --slurpfile toolchains "$TMP/toolchains.json" \
  '{
     schema_version: 1,
     git_sha: $sha,
     git_short: $short,
     timestamp: $ts,
     platform: { os: $os, arch: $arch },
     toolchain_versions: { zig: $zig_v, timer: $timer },
     toolchains: $toolchains[0]
   }' > "$OUT_FILE"

echo "==> wrote $OUT_FILE"

# --- append summary line to history.jsonl ------------------------------------------
# One flat line per run, keyed `<toolchain>.<metric>`, so `jq '.["metrics"]
# ["zig.exec_masked_sec"]' is a one-liner in the docs changelog.
# Extend, never rename (AGENTS.md).
HISTORY_FILE="$SCRIPT_DIR/history.jsonl"
jq -c '
  {
    schema_version: 1,
    sha: .git_sha,
    short: .git_short,
    timestamp: .timestamp,
    platform: .platform,
    toolchain_versions: .toolchain_versions,
    metrics: (
      (.toolchains // [])
      | map(
          . as $t
          | [
              {key: ($t.label + ".build_time_sec"),        value: $t.build_time_sec.mean},
              {key: ($t.label + ".cold_start_sec"),        value: $t.cold_start_sec.mean},
              {key: ($t.label + ".list_latency_sec"),      value: $t.list_latency_sec.mean},
              {key: ($t.label + ".exec_inherit_sec"),      value: $t.exec_inherit_sec.mean},
              {key: ($t.label + ".exec_masked_sec"),       value: $t.exec_masked_sec.mean},
              {key: ($t.label + ".exec_latency_sec"),      value: $t.exec_masked_sec.mean},
              {key: ($t.label + ".exec_masked_dense_sec"), value: $t.exec_masked_dense_sec.mean},
              {key: ($t.label + ".exec_masked_wide_sec"),  value: $t.exec_masked_wide_sec.mean},
              {key: ($t.label + ".exec_1mib_sec"),         value: $t.exec_1mib_sec.mean},
              {key: ($t.label + ".exec_mib_per_sec"),      value: $t.exec_mib_per_sec},
              {key: ($t.label + ".mcp_exec_roundtrip_sec"),value: $t.mcp_exec_roundtrip_sec.mean},
              {key: ($t.label + ".daemon_exec_sec"),       value: ($t.daemon_exec_sec // null)},
              {key: ($t.label + ".binary_size_bytes"),     value: $t.binary_size_bytes},
              {key: ($t.label + ".peak_rss_bytes"),        value: $t.peak_rss_bytes},
              {key: ($t.label + ".peak_rss_exec_bytes"),   value: $t.peak_rss_exec_bytes},
              {key: ($t.label + ".peak_rss_self_bytes"),   value: $t.peak_rss_self_bytes},
              {key: ($t.label + ".e2e_wallclock_sec"),     value: $t.e2e_wallclock_sec}
            ]
        )
      | (if length == 0 then [] else add end)
      | from_entries
    )
  }
' "$OUT_FILE" >> "$HISTORY_FILE"

echo "==> appended summary to $HISTORY_FILE"

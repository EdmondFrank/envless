#!/usr/bin/env bash
# bench/compare.sh — print a markdown delta table for two result files.
#
# Usage: bench/compare.sh <sha-a> <sha-b>
#   <sha-a>  baseline (e.g. main HEAD) — looked up at bench/results/<sha-a>.json
#   <sha-b>  candidate (e.g. PR HEAD)  — looked up at bench/results/<sha-b>.json
#
# Output: markdown to stdout, suitable for `gh pr comment --body-file -`.
# Color codes are emitted only when stdout is a TTY; markdown output stays plain.

set -euo pipefail

if [[ $# -ne 2 ]]; then
  echo "usage: $0 <sha-a> <sha-b>" >&2
  exit 64
fi

SCRIPT_DIR="$( cd "$( dirname "${BASH_SOURCE[0]}" )" && pwd )"
RESULTS_DIR="$SCRIPT_DIR/results"

A_SHA="$1"
B_SHA="$2"
A_FILE="$RESULTS_DIR/${A_SHA}.json"
B_FILE="$RESULTS_DIR/${B_SHA}.json"

[[ -f "$A_FILE" ]] || { echo "compare: missing $A_FILE" >&2; exit 1; }
[[ -f "$B_FILE" ]] || { echo "compare: missing $B_FILE" >&2; exit 1; }
command -v jq >/dev/null 2>&1 || { echo "compare: jq required" >&2; exit 1; }

IS_TTY=0
if [[ -t 1 ]]; then IS_TTY=1; fi

red()   { if [[ $IS_TTY -eq 1 ]]; then printf '\033[31m%s\033[0m' "$1"; else printf '%s' "$1"; fi; }
green() { if [[ $IS_TTY -eq 1 ]]; then printf '\033[32m%s\033[0m' "$1"; else printf '%s' "$1"; fi; }
dim()   { if [[ $IS_TTY -eq 1 ]]; then printf '\033[2m%s\033[0m' "$1"; else printf '%s' "$1"; fi; }

# Format a delta. lower_is_better=1 means a negative delta is good (green).
# args: <a> <b> <unit> <lower_is_better>
fmt_delta() {
  local a="$1" b="$2" unit="$3" lower="$4"
  if [[ -z "$a" || "$a" == "null" || -z "$b" || "$b" == "null" ]]; then
    printf '%s' "n/a"; return
  fi
  # -1 is the "could not parse" sentinel for RSS; not a comparable value.
  if awk -v a="$a" -v b="$b" 'BEGIN{ exit !(a < 0 || b < 0) }'; then
    printf '%s' "n/a"; return
  fi
  local pct
  pct=$(awk -v a="$a" -v b="$b" 'BEGIN{ if (a+0==0) {print "inf"; exit}; printf "%.2f", ((b - a) / a) * 100 }')
  local sign="="
  if awk -v b="$b" -v a="$a" 'BEGIN{ exit !(b < a) }'; then sign="-";
  elif awk -v b="$b" -v a="$a" 'BEGIN{ exit !(b > a) }'; then sign="+"; fi

  local label
  if [[ "$sign" == "=" ]]; then
    label="0.00%"
  else
    # strip an awk-emitted leading minus to avoid double sign when sign=="-".
    label="${sign}${pct#-}%"
  fi

  # Determine good/bad colour (only matters for non-zero deltas).
  local improved=0
  if [[ "$sign" == "=" ]]; then
    improved=1
  elif [[ "$lower" -eq 1 ]] && [[ "$sign" == "-" ]]; then
    improved=1
  elif [[ "$lower" -eq 0 ]] && [[ "$sign" == "+" ]]; then
    improved=1
  fi

  if [[ $IS_TTY -eq 1 ]]; then
    if [[ "$improved" -eq 1 ]]; then green "$label"; else red "$label"; fi
  else
    printf '%s' "$label"
  fi
}

# Pretty-print a value with its unit.
fmt_val() {
  local v="$1" unit="$2"
  if [[ -z "$v" || "$v" == "null" ]]; then printf 'n/a'; return; fi
  case "$unit" in
    sec)   awk -v v="$v" 'BEGIN{ printf "%.4f s", v }' ;;
    ms)    awk -v v="$v" 'BEGIN{ printf "%.2f ms", v * 1000 }' ;;
    bytes) awk -v v="$v" 'BEGIN{ if (v >= 1048576) printf "%.2f MiB", v/1048576; else if (v >= 1024) printf "%.2f KiB", v/1024; else printf "%d B", v }' ;;
    mibps) awk -v v="$v" 'BEGIN{ printf "%.1f MiB/s", v }' ;;
    *)     printf '%s' "$v" ;;
  esac
}

# Toolchain labels present in both files (intersection, ordered by A).
LABELS_A=$(jq -r '.toolchains[].label' "$A_FILE")
LABELS_B=$(jq -r '.toolchains[].label' "$B_FILE")

# Header.
A_SHORT="$(jq -r '.git_short' "$A_FILE")"
B_SHORT="$(jq -r '.git_short' "$B_FILE")"
A_TS="$(jq -r '.timestamp' "$A_FILE")"
B_TS="$(jq -r '.timestamp' "$B_FILE")"
A_OS="$(jq -r '.platform.os + "/" + .platform.arch' "$A_FILE")"
B_OS="$(jq -r '.platform.os + "/" + .platform.arch' "$B_FILE")"

echo "## envless benchmark comparison"
echo
echo "| | baseline | candidate |"
echo "|--|--|--|"
echo "| sha | \`$A_SHORT\` | \`$B_SHORT\` |"
echo "| run at | $A_TS | $B_TS |"
echo "| platform | $A_OS | $B_OS |"
echo

for label in $LABELS_A; do
  if ! grep -qx "$label" <<< "$LABELS_B"; then
    echo "_(toolchain \`$label\` missing in candidate)_"
    continue
  fi

  A=$(jq --arg l "$label" '.toolchains[] | select(.label==$l)' "$A_FILE")
  B=$(jq --arg l "$label" '.toolchains[] | select(.label==$l)' "$B_FILE")

  echo "### toolchain: \`$label\`"
  echo
  echo "| metric | baseline | candidate | Δ |"
  echo "|---|---:|---:|---:|"

  # One row per metric: key|label|unit|lower_is_better|shape
  #   shape = mean   -> read .<key>.mean from the toolchain object
  #   shape = scalar -> read .<key> directly
  while IFS='|' read -r key mlabel unit lower shape; do
    [[ -z "$key" ]] && continue
    if [[ "$shape" == mean ]]; then
      a_v=$(jq -r --arg k "$key" '.[$k].mean // "null"' <<<"$A")
      b_v=$(jq -r --arg k "$key" '.[$k].mean // "null"' <<<"$B")
    else
      a_v=$(jq -r --arg k "$key" '.[$k] // "null"' <<<"$A")
      b_v=$(jq -r --arg k "$key" '.[$k] // "null"' <<<"$B")
    fi
    printf "| %s | %s | %s | %s |\n" \
      "$mlabel" \
      "$(fmt_val "$a_v" "$unit")" \
      "$(fmt_val "$b_v" "$unit")" \
      "$(fmt_delta "$a_v" "$b_v" "$unit" "$lower")"
  done <<'ROWS'
build_time_sec|build time (mean)|sec|1|mean
binary_size_bytes|binary size|bytes|1|scalar
cold_start_sec|cold start (mean)|ms|1|mean
list_latency_sec|envless list (mean)|ms|1|mean
exec_inherit_sec|exec, zero-secret fast path (mean)|ms|1|mean
exec_masked_sec|exec, 10 keys masked (mean)|ms|1|mean
exec_masked_dense_sec|exec, 64 keys masked (mean)|ms|1|mean
exec_masked_wide_sec|exec, 4 KiB secret (mean)|ms|1|mean
exec_1mib_sec|exec, 1 MiB through masker (mean)|ms|1|mean
exec_mib_per_sec|masker throughput (net of decrypt)|mibps|0|scalar
mcp_exec_roundtrip_sec|MCP exec round trip (mean)|ms|1|mean
daemon_exec_sec|daemon EXEC round trip (mean)|ms|1|scalar
peak_rss_bytes|peak RSS (list, tree max = sops)|bytes|1|scalar
peak_rss_exec_bytes|peak RSS (1 MiB exec, tree max)|bytes|1|scalar
peak_rss_self_bytes|peak RSS (envless only)|bytes|1|scalar
e2e_wallclock_sec|e2e wall-clock|sec|1|scalar
ROWS

  echo
done

echo "_Lower is better for every metric. \`-X%\` = improvement, \`+X%\` = regression._"

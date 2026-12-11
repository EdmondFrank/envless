#!/usr/bin/env bash
# bench/seed.sh — deterministic seed for latency benchmarks.
#
# Usage: bench/seed.sh <bin> <dir> [profile]
#   <bin>      absolute path to an envless binary
#   <dir>      empty directory that will be initialised as an envless repo
#   [profile]  small (default) | short | dense | wide
#
# Profiles select the shape that `exec` is measured against. Now that masking
# is unconditional, the masker's cost depends on how many values exist and how
# long they are, and the zero-secret fast path only triggers when nothing in
# the env reaches redact.MIN_SECRET_LEN (4 bytes):
#
#   small  10 keys, 8-byte values    — the historical shape; masked path
#   short  10 keys, 3-byte values    — all below MIN_SECRET_LEN, so the masker
#                                      has nothing to do and exec inherits stdio
#   dense  64 keys, 32-byte values   — scan cost with many entries
#   wide   9 small keys + one 4 KiB  — longest-value-first + lookahead cost
#          value
#
# Idempotent: if <dir>/.envless/identity.key already exists, only missing keys
# are re-seeded. Existing keys are overwritten, which is what we want.

set -euo pipefail

if [[ $# -lt 2 || $# -gt 3 ]]; then
  echo "usage: $0 <envless-binary> <seed-dir> [small|short|dense|wide]" >&2
  exit 64
fi

BIN="$1"
DIR="$2"
PROFILE="${3:-small}"

if [[ ! -x "$BIN" ]]; then
  echo "seed: binary not executable: $BIN" >&2
  exit 1
fi

mkdir -p "$DIR"

if [[ ! -f "$DIR/.envless/identity.key" ]]; then
  ( cd "$DIR" && "$BIN" init >/dev/null )
fi

set_key() {
  printf '%s' "$2" | ( cd "$DIR" && "$BIN" set --env=dev "$1" >/dev/null )
}

case "$PROFILE" in
  small)
    for i in 01 02 03 04 05 06 07 08 09 10; do
      set_key "BENCH_KEY_$i" "value-$i"
    done
    ;;
  short)
    # 3 bytes: below redact.MIN_SECRET_LEN, so Masker.count() == 0.
    for i in 01 02 03 04 05 06 07 08 09 10; do
      set_key "BENCH_KEY_$i" "v$i"
    done
    ;;
  dense)
    for i in $(seq 1 64); do
      printf -v key 'BENCH_KEY_%02d' "$i"
      printf -v val 'dense-%026d' "$i"
      set_key "$key" "$val"
    done
    ;;
  wide)
    blob="$( for i in $(seq 1 1024); do printf '%04d' "$i"; done )"
    for i in 01 02 03 04 05 06 07 08 09; do
      set_key "BENCH_KEY_$i" "value-$i"
    done
    set_key "BENCH_BLOB" "$blob"
    ;;
  *)
    echo "seed: unknown profile: $PROFILE" >&2
    exit 64
    ;;
esac

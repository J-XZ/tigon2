#!/usr/bin/env bash
set -euo pipefail

TMPDIR=$(mktemp -d /tmp/tigon-lc-tmp.XXXXXX)
export TMPDIR
trap 'rm -rf "$TMPDIR"' EXIT

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(dirname "$SCRIPT_DIR")"
HARNESS="$REPO_DIR/.cxlkv/latency_sim/tests/run_latencycheck_test.sh"
export VALGRIND_OPTS="${VALGRIND_OPTS:---fair-sched=yes}"

for mode in original prism; do
  echo "Tigon latencycheck mode=$mode"
  bash "$HARNESS" "$1" "--mode=$mode"
done

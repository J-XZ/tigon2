#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
src="$PWD/thirdparty_libs/latency_sim"
dir="$PWD/.cxlkv/latency_sim"
mkdir -p "$dir"
for item in scripts third_party tools include tests src cmake schema CMakeLists.txt LICENSE NOTICE; do
  ln -sfn "$src/$item" "$dir/$item"
done
GIT_OPTIONAL_LOCKS=0 bash "$dir/scripts/build_latencycheck.sh"

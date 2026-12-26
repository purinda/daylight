#!/bin/bash
# Run from this checkout, regardless of the caller's working directory.
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd -P)"
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
exec python3 -B "$root/Benchmarks/benchmark.py" "$@"

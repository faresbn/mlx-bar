#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
#
# test.sh: build and run mlx-bar's tests inside the repo.
#
# Why not plain `swift test`: the repo lives in iCloud-synced ~/Documents, and
# macOS can tag the test bundle with file attributes that code signing
# rejects (research §11). So this builds the tests, strips the attributes,
# signs the bundle, and runs with --skip-build. Any other build error stops
# it.
#
# Nothing is written outside the repo: TMPDIR and mlx-bar's data folder both
# point into .build.nosync for the run.
#
# Tests that start processes run one class at a time, each under a hard time
# limit, and the whole run has a limit too, so a hang fails instead of
# sitting (plan §11, R29).
#
# Usage:
#   Scripts/test.sh                 # everything
#   Scripts/test.sh --filter NAME   # passed through to swift test, one run
#
# Live tests (a real optiq and model) run only when MLXBAR_LIVE_MODEL points
# at a model folder; see Tests/MLXBarTests/LiveEnvironment.swift.

set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

# MLXBAR_SCRATCH lets parallel work use separate build folders.
SCRATCH="${MLXBAR_SCRATCH:-$ROOT/.build.nosync}"
UNIT_LIMIT=300      # seconds, all unit tests together
PROCESS_LIMIT=240   # seconds, per process-test class
TOTAL_LIMIT=1500    # seconds, the whole script

# Test classes that start real processes. Each runs on its own.
PROCESS_TESTS=(
  AuthIntegrationTests
  SupervisorTests
  EngineInstallTests
  EngineDataRemovalTests
  EngineRealUVTests
  ServingEngineTests
  GateServingTests
  FrontDoorRelayTests
  FrontDoorLoadTests
  OmlxEngineTests
  OmlxServingTests
  OmlxFrontDoorTests
  M5LoadTests
  ContractTests
  DownloadProcessTests
  ReviewFixProcessTests
)

# XCTest's output is fully buffered into a pipe, so a class killed by its
# time limit used to lose the lines that name the test that hung. Unbuffered,
# a hang's log ends at that test.
export NSUnbufferedIO=YES
export TMPDIR="$SCRATCH/test-tmp"
export MLXBAR_DATA_DIR="$SCRATCH/test-data"
# Kept between runs: the private Python the real-uv tests install into (so
# only the first run downloads it).
export MLXBAR_TEST_CACHE="$SCRATCH/test-cache"
rm -rf "$TMPDIR" "$MLXBAR_DATA_DIR"
mkdir -p "$TMPDIR" "$MLXBAR_DATA_DIR" "$MLXBAR_TEST_CACHE"

START=$(date +%s)
remaining() { echo $(( TOTAL_LIMIT - ($(date +%s) - START) )); }

echo "==> building tests"
swift build --build-tests --scratch-path "$SCRATCH"

BUNDLE="$(find "$SCRATCH/out/Products" "$SCRATCH" -maxdepth 4 -name 'MLXBarTests.xctest' -type d 2>/dev/null | head -1)"
if [[ -z "$BUNDLE" ]]; then
  echo "no test bundle found under $SCRATCH" >&2
  exit 1
fi

echo "==> stripping attributes and signing $BUNDLE"
xattr -cr "$BUNDLE"
codesign --force --sign - "$BUNDLE" >/dev/null

# Runs one swift test invocation under a limit. timeout(1) sends TERM, then
# KILL ten seconds later, so a wedged test can't outlive its limit.
run_limited() {
  local limit=$1; shift
  local left; left=$(remaining)
  (( left <= 0 )) && { echo "the whole run went past ${TOTAL_LIMIT}s" >&2; return 124; }
  (( limit > left )) && limit=$left
  local rc=0
  timeout -k 10 "$limit" swift test --skip-build --scratch-path "$SCRATCH" "$@" || rc=$?
  if (( rc == 124 || rc == 137 )); then
    echo "timed out after ${limit}s: swift test $*" >&2
    # macOS's timeout(1) stops only swift test itself; the xctest it started
    # would carry on, orphaned (two did, for hours). This run's bundle path
    # is unique to its scratch folder, so only its own xctest is stopped.
    pkill -9 -f "$BUNDLE" || true
  fi
  return $rc
}

if [[ "${1:-}" == "--filter" ]]; then
  run_limited "$PROCESS_LIMIT" "$@"
  exit $?
fi

FAILED=0

echo "==> unit tests"
SKIPS=()
for t in "${PROCESS_TESTS[@]}"; do SKIPS+=(--skip "$t"); done
run_limited "$UNIT_LIMIT" "${SKIPS[@]}" || FAILED=1

for t in "${PROCESS_TESTS[@]}"; do
  echo "==> process tests: $t"
  run_limited "$PROCESS_LIMIT" --filter "$t" || FAILED=1
done

if (( FAILED )); then
  echo "==> FAILED" >&2
  exit 1
fi
echo "==> all tests passed in $(( $(date +%s) - START ))s"

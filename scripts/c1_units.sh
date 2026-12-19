#!/bin/bash
# C1 units phase: full hosted app unit bundle, separate from UI selectors.
# Never mix a bare-bundle selector with class-level UI selectors: Xcode can
# silently omit the bare bundle. Keep simulator ad-hoc signing enabled for
# the Keychain-backed ModuleBoundaryTests.
set -u
cd "$(dirname "$0")/.."
REPO="$(pwd)"

# Destination precedence lives in scripts/sim_destination.sh: explicit UDID,
# then the lane simulator (HERMES_FLEET_LANE_SIM=1), then first available iPhone.
. scripts/sim_destination.sh
resolve_sim_destination iphone || exit 1
sim_announce
DEST="$SIM_DEST"
DD="$REPO/build/C1Ci"

# Isolate each invocation so another worker/retry cannot overwrite evidence.
# Expose this exact directory, not a broad temporary-directory glob, to CI.
RESULT_ROOT="${RUNNER_TEMP:-${TMPDIR:-/tmp}}"
UNIT_RESULTS=$(mktemp -d "${RESULT_ROOT%/}/hermes-c1-units.XXXXXX") || exit 1
UNIT_LOG="$UNIT_RESULTS/xcodebuild.log"
UNIT_RESULT="$UNIT_RESULTS/units.xcresult"
if [ -n "${GITHUB_OUTPUT:-}" ]; then
  printf 'diagnostics_dir=%s\n' "$UNIT_RESULTS" >> "$GITHUB_OUTPUT" || exit 1
fi
printf '  diagnostics: %s\n' "$UNIT_RESULTS"
{
  printf 'source_sha=%s\n' "$(git rev-parse HEAD 2>/dev/null || printf unknown)"
  printf 'destination=%s\n' "$DEST"
  sim_metadata_lines
  xcodebuild -version 2>&1 || true
} > "$UNIT_RESULTS/metadata.txt"

# SwiftStreamingMarkdown v0.7.0 brings the reviewed Equatable macro.
# The existing headless macro trust and simulator signing policy is unchanged.
XC=(-project HermesFleetApp.xcodeproj -scheme HermesFleetApp \
    -destination "$DEST" -derivedDataPath "$DD" -skipMacroValidation \
    -resultBundlePath "$UNIT_RESULT")

printf '\n=== xcodebuild UNIT tests (HermesFleetAppTests) ===\n'
# Stop short of the CI job limit (40 minutes) so a stalled run fails with
# its evidence in the job log. A job cancelled at its own limit keeps no
# log at all, which hides the test that stalled. Times are real elapsed
# time since this script started (bash SECONDS): on a starved host each poll
# takes far longer than its sleep, so counting polls overshoots the limit.
#
# A run is stalled when, once tests have started, its log stays silent for
# UNIT_IDLE_SECONDS (a hung test writes nothing), or when it is still
# testing at UNIT_WALL_SECONDS. A run whose tests have all finished is never
# called stalled: on a slow host xcodebuild can spend minutes writing its
# result bundle after the last test. If that outlasts the wall, the run is
# judged from the finished test log.
UNIT_WALL_SECONDS="${HERMES_FLEET_UNIT_WALL_SECONDS:-1800}"
UNIT_IDLE_SECONDS="${HERMES_FLEET_UNIT_IDLE_SECONDS:-600}"
xcodebuild "${XC[@]}" -only-testing:HermesFleetAppTests \
    build test >"$UNIT_LOG" 2>&1 &
UNIT_PID=$!
# Run a diagnostic command for at most $1 seconds.
# Real elapsed time again: on a starved host "sleep 1" can take far longer.
bounded() {
  local limit="$1"; shift
  "$@" & local pid=$! deadline=$((SECONDS + limit))
  while kill -0 "$pid" 2>/dev/null && [ "$SECONDS" -lt "$deadline" ]; do sleep 1; done
  kill -0 "$pid" 2>/dev/null && kill -KILL "$pid" 2>/dev/null
  wait "$pid" 2>/dev/null || true
}
stop_xcodebuild() {
  kill -TERM "$UNIT_PID" 2>/dev/null || true
  for _ in 1 2 3 4 5 6 7 8 9 10; do kill -0 "$UNIT_PID" 2>/dev/null || break; sleep 2; done
  kill -KILL "$UNIT_PID" 2>/dev/null || true
  wait "$UNIT_PID" 2>/dev/null || true
}
report_stall() {
  printf 'FAIL  xcodebuild UNIT tests (HermesFleetAppTests) STALLED: %s\n' "$1"
  printf '  last tests started:\n'
  grep -E "Test Case '.*' started" "$UNIT_LOG" | tail -5 || true
  printf '  last log lines:\n'
  tail -30 "$UNIT_LOG" || true
  # Where the test host is stuck, when it is still alive.
  # CPU and state tell a spinning test host (near 100%) from a frozen
  # machine (every process idle); the sample says where the host is.
  printf '  busiest processes:\n'
  bounded 30 sh -c "ps -Ao pid,pcpu,state,etime,comm -r | head -8"
  for host in $(pgrep -f 'HermesFleetApp.app/HermesFleetApp' 2>/dev/null); do
    printf '  test host %s:\n' "$host"
    bounded 15 ps -o pid,pcpu,state,etime -p "$host"
    bounded 120 sample "$host" 1 -file "$UNIT_RESULTS/host-$host-sample.txt" >/dev/null 2>&1
    if [ -s "$UNIT_RESULTS/host-$host-sample.txt" ]; then
      # Thread headers and app frames only, so the stuck await is visible.
      grep -E 'Thread_|DispatchQueue_|Fleet|HermesFleet|XCTest' \
        "$UNIT_RESULTS/host-$host-sample.txt" | cut -c1-200 | head -120
    else
      printf '    (no sample within 120s)\n'
    fi
  done
  stop_xcodebuild
  exit 1
}
tests_started=0
tests_finished=0
log_size=-1
last_output=$SECONDS
FINISHED_ONLY=0
while kill -0 "$UNIT_PID" 2>/dev/null; do
  size=$(wc -c <"$UNIT_LOG" 2>/dev/null | tr -d ' ')
  if [ "${size:-0}" != "$log_size" ]; then
    log_size="${size:-0}"
    last_output=$SECONDS
    if [ "$tests_started" -eq 0 ] && grep -qE "Test Case '.*' started" "$UNIT_LOG"; then
      tests_started=1
    fi
    if [ "$tests_finished" -eq 0 ] && grep -qE "^Test Suite 'All tests' (passed|failed)" "$UNIT_LOG"; then
      tests_finished=1
    fi
  fi
  if [ "$tests_finished" -eq 1 ]; then
    if [ "$SECONDS" -ge "$UNIT_WALL_SECONDS" ]; then
      printf '  every test finished; xcodebuild was still writing its result bundle after %ss, so it was stopped\n' "$SECONDS"
      stop_xcodebuild
      FINISHED_ONLY=1
      break
    fi
  elif [ "$tests_started" -eq 1 ] && [ $((SECONDS - last_output)) -ge "$UNIT_IDLE_SECONDS" ]; then
    report_stall "no test output for $((SECONDS - last_output))s"
  elif [ "$SECONDS" -ge "$UNIT_WALL_SECONDS" ]; then
    report_stall "no result after ${SECONDS}s"
  fi
  sleep 5
done
if [ "$FINISHED_ONLY" -eq 1 ]; then
  # Judged from the finished log alone: every suite ran and none failed.
  if grep -qE "^Test Suite 'All tests' passed" "$UNIT_LOG" \
     && ! grep -qE "Test Case '.*' failed|Executed .* with [1-9][0-9]* failure" "$UNIT_LOG"; then
    UNIT_STATUS=0
  else
    UNIT_STATUS=1
  fi
elif wait "$UNIT_PID"; then
  UNIT_STATUS=0
else
  UNIT_STATUS=1
fi
if [ "$UNIT_STATUS" -eq 0 ]; then
  ULINE=$(grep -E 'Executed .* tests' "$UNIT_LOG" | tail -1)
  printf 'PASS  xcodebuild UNIT tests (HermesFleetAppTests) SUCCEEDED: %s\n' "$ULINE"
  echo "  $ULINE"
  exit 0
else
  printf 'FAIL  xcodebuild UNIT tests (HermesFleetAppTests) FAILED\n'
  # Surface failed cases even when later passing suites displace the tail.
  grep -E 'Test Case .* (failed|Failure)|Executed .* with [1-9][0-9]* failure' \
    "$UNIT_LOG" | tail -20 || true
  # Compile errors and the runner's own reason for stopping (a test host
  # that never launched, a crash) can sit above the tail below, behind
  # warning snippets that merely contain the word "failed".
  grep -E ': (fatal )?error: ' "$UNIT_LOG" | awk '!seen[$0]++' | head -20 || true
  grep -A8 '^Testing failed:' "$UNIT_LOG" | head -24 || true
  grep -E 'error:|failed|Test Suite|Executed' "$UNIT_LOG" | tail -25 || true
  if [ -d "$UNIT_RESULT" ]; then
    printf '  xcresult: %s\n' "$UNIT_RESULT"
  fi
  exit 1
fi

#!/bin/bash
#
# profile-memory.sh - Soak the app in a simulator and report memory growth and leaks.
#
#   ./scripts/profile-memory.sh                      # iPhone, 10 rounds
#   ./scripts/profile-memory.sh --device ipad --rounds 20
#   ./scripts/profile-memory.sh --skip-build --out build/memory
#
# Runs LeavesOfBlocksUITests/MemorySoakUITests, which plays many games in one
# app process and prints a MEMORY_SOAK line at each checkpoint. This script
# reads those lines from xcodebuild's output, samples the app's physical
# footprint with `footprint` at every checkpoint, and runs `leaks` while the
# test holds the app idle at the end. A simulator app is an ordinary host
# process, so both tools attach to it without Instruments.
#
# Writes to --out (default build/memory-profile/<device>):
#   footprint.csv   round,footprint_kb -- the growth curve
#   leaks.txt       full `leaks` report, with allocation backtraces
#   footprint.txt   the last full `footprint` breakdown, by category
#   xcodebuild.log  the test run
#
# Exits 1 when footprint grows by more than --max-growth-kb per round after
# the first game, or when `leaks` finds a leak allocated from app code.
# Simulator numbers are good for growth and leaks; they are not the device's
# absolute footprint, and are no basis for CPU or frame-time conclusions.
#
# The pure steps are subcommands so scripts/test-profile-memory.sh can test them:
#   footprint-kb                    stdin: `footprint` output  -> KB
#   growth-verdict <csv> <max-kb>   slope over rounds >= 1     -> exit 0/1 (2: too few)
#   app-leaks                       stdin: `leaks` output      -> count of app-owned leaks
#   app-pid <bundle-id>             stdin: `launchctl list`    -> the app's pid (1: not running)
#   runtime-id <point-version>      stdin: `simctl list runtimes` -> runtime identifier (1: none)

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
BUNDLE_ID="timothy.veil.LeavesOfBlocks"

# MARK: - Pure steps

footprint_kb() {
  awk '
    /Footprint:/ {
      for (i = 1; i <= NF; i++) if ($i == "Footprint:") { v = $(i + 1); u = $(i + 2) }
      if (u == "B")  { printf "%d\n", v / 1024; found = 1; exit }
      if (u == "KB") { printf "%d\n", v; found = 1; exit }
      if (u == "MB") { printf "%d\n", v * 1024; found = 1; exit }
      if (u == "GB") { printf "%d\n", v * 1024 * 1024; found = 1; exit }
    }
    END { if (!found) exit 1 }
  '
}

# Least-squares slope over rounds >= 1. Round 0 is the home screen before any
# game and round 1 carries one-time costs (textures, fonts, the Core Data
# stack), so neither the 0 -> 1 jump nor round 0 itself says anything about a
# leak. What does is memory that keeps climbing once every cache is warm.
growth_verdict() {
  local csv="$1" max="$2"
  awk -F, -v max="$max" '
    NR == 1 || $1 < 1 { next }
    { n++; sx += $1; sy += $2; sxx += $1 * $1; sxy += $1 * $2; last = $2; if (n == 1) first = $2 }
    END {
      if (n < 3) { print "need at least 3 rounds after warm-up, got " n > "/dev/stderr"; exit 2 }
      slope = (n * sxy - sx * sy) / (n * sxx - sx * sx)
      printf "slope_kb_per_round=%d rounds=%d first_kb=%d last_kb=%d max_kb_per_round=%d\n", slope, n, first, last, max
      exit (slope > max) ? 1 : 0
    }
  ' "$csv"
}

# A leak counts against the app only when app code sits near the allocation:
# within the innermost NEAR frames, counted from frame 0 (the allocator). Any
# app frame anywhere is the wrong test, because every main-thread stack passes
# through main() -- the first iPad run failed on a system dyld allocation whose
# only app frames were main() and a SwiftUI layout closure 100 frames out. A
# retain cycle or an unreleased buffer allocated by app code has an app frame
# within a few frames of the allocator, a Foundation call or two at most.
# In a Debug build the app's code lives in LeavesOfBlocks.debug.dylib; in
# Release, in the main binary.
app_leaks() {
  awk -v near=10 '
    /^STACK OF / { inStack = 1; ours = 0; next }
    inStack && $1 ~ /^[0-9]+$/ && $1 <= near && $2 ~ /^LeavesOfBlocks/ { ours = 1 }
    inStack && /^====/ { if (ours) count++; inStack = 0 }
    END { print count + 0 }
  '
}

# Matched on the whole label, not a prefix: the UI test runner's bundle ID
# (timothy.veil.LeavesOfBlocksUITests.xctrunner) starts with the app's, and
# whichever launchctl lists first would otherwise be the one profiled.
app_pid_from_list() {
  awk -v want="UIKitApplication:$1[" '
    index($3, want) == 1 { print $1; found = 1; exit }
    END { if (!found) exit 1 }
  '
}

# Matched on the point version inside the parentheses -- "iOS 26.4 (26.4.1 -
# ...)" -- because that is what simulator-runtime.sh returns, and the label in
# front is not always the same string. A device-specific runtime
# (...SimRuntime.iOS-27-2-iPhone19-4) can create only that one device, so a
# general runtime of the same version wins over it regardless of list order.
runtime_id_from_list() {
  awk -v want="($1 - " '
    index($0, want) == 0 { next }
    $NF ~ /-(iPhone|iPad)[0-9-]*$/ { if (specific == "") specific = $NF; next }
    { print $NF; found = 1; exit }
    END {
      if (found) exit 0
      if (specific != "") { print specific; exit 0 }
      exit 1
    }
  '
}

case "${1:-}" in
  runtime-id) [[ $# -eq 2 ]] || { echo "usage: $0 runtime-id <point-version>" >&2; exit 2; }
    runtime_id_from_list "$2"; exit ;;
  app-pid) [[ $# -eq 2 ]] || { echo "usage: $0 app-pid <bundle-id>" >&2; exit 2; }
    app_pid_from_list "$2"; exit ;;
  footprint-kb) footprint_kb; exit ;;
  growth-verdict) [[ $# -eq 3 ]] || { echo "usage: $0 growth-verdict <csv> <max-kb>" >&2; exit 2; }
    growth_verdict "$2" "$3"; exit ;;
  app-leaks) app_leaks; exit ;;
esac

# MARK: - Arguments

device="iphone"
rounds=10
drops=12
idle=90
max_growth_kb=512
skip_build=0
out=""

usage() {
  echo "usage: $0 [--device iphone|ipad] [--rounds N] [--drops N] [--max-growth-kb N] [--skip-build] [--out DIR]" >&2
  exit 2
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --device) device="${2:-}"; shift 2 ;;
    --rounds) rounds="${2:-}"; shift 2 ;;
    --drops) drops="${2:-}"; shift 2 ;;
    --max-growth-kb) max_growth_kb="${2:-}"; shift 2 ;;
    --skip-build) skip_build=1; shift ;;
    --out) out="${2:-}"; shift 2 ;;
    *) usage ;;
  esac
done

case "$device" in
  iphone) device_type="com.apple.CoreSimulator.SimDeviceType.iPhone-18-Pro" ;;
  ipad) device_type="com.apple.CoreSimulator.SimDeviceType.iPad-Pro-13-inch-M5-12GB" ;;
  *) usage ;;
esac
# A short run is dominated by the settling that follows the first game: 4
# rounds fitted 716 KB/round to memory that 10 rounds showed was flat.
[[ "$rounds" =~ ^[0-9]+$ && "$rounds" -ge 8 ]] || { echo "--rounds must be at least 8" >&2; exit 2; }

out="${out:-$ROOT/build/memory-profile/$device}"
mkdir -p "$out"
derived="$ROOT/build/memory-profile/DerivedData"

# MARK: - Simulator

# A fresh simulator per run, deleted on exit. Reusing one by name would let two
# runs -- or a developer who opened that device -- drive and sample the same
# app; a new one cannot be anyone else's. It also starts every run from an
# empty Core Data store, so history rows left by an earlier run cannot add
# growth to this one.
runtime_version="$("$SCRIPT_DIR/simulator-runtime.sh")"
runtime_id="$(xcrun simctl list runtimes | runtime_id_from_list "$runtime_version")" \
  || { echo "no simulator runtime for iOS $runtime_version" >&2; exit 1; }

sim_name="LoB Memory Profile ($device) $$"
udid="$(xcrun simctl create "$sim_name" "$device_type" "$runtime_id")"
delete_simulator() {
  xcrun simctl shutdown "$udid" >/dev/null 2>&1 || true
  xcrun simctl delete "$udid"
}
trap delete_simulator EXIT
xcrun simctl bootstatus "$udid" -b >/dev/null
echo "simulator: $sim_name ($udid), iOS $runtime_version"

# MARK: - Build

xcode_args=(-project "$ROOT/LeavesOfBlocks.xcodeproj" -scheme LeavesOfBlocks
  -configuration Debug -destination "id=$udid" -derivedDataPath "$derived")

if [[ "$skip_build" -eq 0 ]]; then
  echo "building for testing..."
  xcodebuild "${xcode_args[@]}" build-for-testing > "$out/build.log" 2>&1 \
    || { tail -20 "$out/build.log" >&2; exit 1; }
fi

# MARK: - Soak

app_pid() {
  xcrun simctl spawn "$udid" launchctl list | app_pid_from_list "$BUNDLE_ID"
}

# `leaks` refuses a process that has not finished launching, and the first
# checkpoint can arrive close to that; retry rather than record a failure.
run_leaks() {
  local pid="$1" attempt
  for attempt in 1 2 3 4 5; do
    if leaks "$pid" > "$out/leaks.txt" 2>&1; then return 0; fi
    # Exit 1 is "leaks were found", which is a result, not a failure to run.
    grep -q "leaks for" "$out/leaks.txt" && return 0
    sleep 2
  done
  echo "leaks could not attach to $pid:" >&2
  tail -5 "$out/leaks.txt" >&2
  return 1
}

echo "round,footprint_kb" > "$out/footprint.csv"
rm -f "$out/leaks.txt" "$out/.leaks-ran"

echo "soaking: $rounds rounds of $drops drops, then ${idle}s idle"
# xcodebuild strips the TEST_RUNNER_ prefix and hands the rest to the test
# runner's environment, so these arrive as MEMORY_SOAK, MEMORY_SOAK_ROUNDS and
# so on -- the names MemorySoakUITests reads.
TEST_RUNNER_MEMORY_SOAK=1 \
TEST_RUNNER_MEMORY_SOAK_ROUNDS="$rounds" \
TEST_RUNNER_MEMORY_SOAK_DROPS="$drops" \
TEST_RUNNER_MEMORY_SOAK_IDLE_SECONDS="$idle" \
xcodebuild "${xcode_args[@]}" test-without-building \
  -only-testing:LeavesOfBlocksUITests/MemorySoakUITests \
  -parallel-testing-enabled NO 2>&1 \
| tee "$out/xcodebuild.log" \
| while IFS= read -r line; do
    case "$line" in
      *"MEMORY_SOAK CHECKPOINT round="*)
        round="${line##*round=}"
        pid="$(app_pid)"
        footprint "$pid" > "$out/footprint.txt" 2>&1
        kb="$(footprint_kb < "$out/footprint.txt")"
        echo "$round,$kb" >> "$out/footprint.csv"
        printf '  round %-3s %6d KB\n' "$round" "$kb"
        ;;
      *"MEMORY_SOAK IDLE"*)
        echo "  idle: running leaks (this takes a while with stack logging on)"
        run_leaks "$(app_pid)" && touch "$out/.leaks-ran"
        ;;
      *"error:"*|*"** TEST"*) echo "  $line" ;;
    esac
  done || true
# Judged from the log below rather than the pipeline's status, so a failed
# test still reports whatever it managed to measure.

# test-without-building reports "TEST EXECUTE SUCCEEDED", plain test "TEST SUCCEEDED".
grep -Eq '\*\* TEST (EXECUTE )?SUCCEEDED \*\*' "$out/xcodebuild.log" \
  || { echo "the soak test did not pass; see $out/xcodebuild.log" >&2; exit 1; }
[[ -f "$out/.leaks-ran" ]] || { echo "leaks never ran; see $out/xcodebuild.log" >&2; exit 1; }

# MARK: - Verdict

echo
status=0
if growth="$(growth_verdict "$out/footprint.csv" "$max_growth_kb")"; then
  echo "growth: ok      $growth"
else
  echo "growth: FAIL    $growth"
  status=1
fi

summary="$(grep -m1 "leaks for" "$out/leaks.txt" || echo "no leak summary")"
ours="$(app_leaks < "$out/leaks.txt")"
if [[ "$ours" -eq 0 ]]; then
  echo "leaks:  ok      none from app code (${summary#*: })"
else
  echo "leaks:  FAIL    $ours from app code (${summary#*: }) -- see $out/leaks.txt"
  status=1
fi

echo "results in $out"
exit "$status"

#!/bin/bash
#
# test-profile-memory.sh - Exercise the pure parts of scripts/profile-memory.sh.
#
#   ./scripts/test-profile-memory.sh
#
# The profiling run itself needs a simulator and minutes of UI driving, so it is
# not tested here. What is tested is everything that turns its raw output into a
# verdict: a parser that misreads "MB" as "KB", or a slope that counts the
# warm-up round, reports a clean run for an app that is leaking -- and a memory
# check that cannot fail is worse than not having one.

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROFILE="$SCRIPT_DIR/profile-memory.sh"

pass=0
fail=0
ok()  { pass=$((pass + 1)); printf '  ok    %s\n' "$1"; }
bad() { fail=$((fail + 1)); printf '  FAIL  %s\n        %s\n' "$1" "$2"; }

expect_eq() {
  if [[ "$2" == "$3" ]]; then ok "$1"; else bad "$1" "expected '$3', got '$2'"; fi
}

footprint_header() {
  printf '======================================================================\n'
  printf 'LeavesOfBlocks [33204]: 64-bit    Footprint: %s (16384 bytes per page)\n' "$1"
  printf '======================================================================\n'
  printf '\n  Dirty      Clean  Reclaimable    Regions    Category\n'
}

echo "footprint-kb"

expect_eq "reads a KB footprint as is" \
  "$(footprint_header '2530 KB' | "$PROFILE" footprint-kb)" "2530"
expect_eq "converts MB to KB" \
  "$(footprint_header '44 MB' | "$PROFILE" footprint-kb)" "45056"
expect_eq "keeps the fraction of a fractional MB" \
  "$(footprint_header '39.5 MB' | "$PROFILE" footprint-kb)" "40448"
expect_eq "converts GB to KB" \
  "$(footprint_header '1.5 GB' | "$PROFILE" footprint-kb)" "1572864"

if printf 'footprint: no process\n' | "$PROFILE" footprint-kb >/dev/null 2>&1; then
  bad "unparseable output fails" "exited 0"
else
  ok "unparseable output fails rather than reporting zero"
fi

echo
echo "growth-verdict"

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

# Round 0 is the home screen before any game; round 1 pays for first-use caches.
printf 'round,footprint_kb\n0,40000\n1,60000\n2,60100\n3,60050\n4,60150\n5,60100\n' > "$tmp/flat.csv"
if out=$("$PROFILE" growth-verdict "$tmp/flat.csv" 512); then
  ok "flat after warm-up passes ($out)"
else
  bad "flat after warm-up passes" "$out"
fi

printf 'round,footprint_kb\n0,40000\n1,60000\n2,61000\n3,62000\n4,63000\n5,64000\n' > "$tmp/growing.csv"
if out=$("$PROFILE" growth-verdict "$tmp/growing.csv" 512); then
  bad "steady growth fails" "exited 0: $out"
else
  ok "steady growth of 1000 KB/round fails ($out)"
fi
expect_eq "reports the per-round slope" \
  "$("$PROFILE" growth-verdict "$tmp/growing.csv" 512 | grep -oE 'slope_kb_per_round=-?[0-9]+')" \
  "slope_kb_per_round=1000"

# The warm-up jump must not count: 40 MB -> 60 MB between rounds 0 and 1 would
# read as a leak if round 0 were in the fit.
printf 'round,footprint_kb\n0,10000\n1,60000\n2,60000\n3,60000\n' > "$tmp/warmup.csv"
if out=$("$PROFILE" growth-verdict "$tmp/warmup.csv" 512); then
  ok "the warm-up jump from round 0 is excluded ($out)"
else
  bad "warm-up excluded" "$out"
fi

printf 'round,footprint_kb\n0,40000\n1,60000\n2,60100\n' > "$tmp/short.csv"
"$PROFILE" growth-verdict "$tmp/short.csv" 512 >/dev/null 2>&1
expect_eq "too few rounds to fit is a usage error, not a pass" "$?" "2"

echo
echo "app-leaks"

# Shapes copied from a real run: a system leak, then one through app code.
system_leak='STACK OF 22 INSTANCES OF '"'"'ROOT LEAK: <calloc in map_images_nolock>'"'"':
11  com.apple.accessibility.AXCoreUtilities        0x1c87d80a8 __50-[AXCodeItem loadWithStrategy:onQueue:completion:]_block_invoke_2 + 260
2   libobjc.A.dylib                       0x1c005f5e8 map_images_nolock + 1024
====
    22 (704 bytes) ROOT LEAK: <calloc in map_images_nolock 0x600000c1c000> [32]'
app_leak='STACK OF 1 INSTANCE OF '"'"'ROOT CYCLE: <GameScene 0x7f8>'"'"':
6   LeavesOfBlocks.debug.dylib            0x1056b0a10 GameSceneBridge.attach(to:) + 120
2   libswiftCore.dylib                    0x1c1593100 swift_allocObject + 64
====
    1 (480 bytes) ROOT CYCLE: <GameScene 0x7f8> [480]'
# The binary image list names the app too, and must not count as a leak.
images='Binary Images:
       0x1056ac000 -        0x105867c17 +LeavesOfBlocks.debug.dylib (0) <351BE8D9> /Users/x/LeavesOfBlocks.app/LeavesOfBlocks.debug.dylib'

# From the first iPad run: a dyld/objc allocation whose stack reaches app code
# only through main() and a SwiftUI layout pass, a hundred frames away.
deep_app_frames='STACK OF 1 INSTANCE OF '"'"'ROOT LEAK: <calloc in map_images_nolock>'"'"':
137 LeavesOfBlocks.debug.dylib            0x101fbd138 __debug_main_executable_dylib_entry_point + 12  LeavesOfBlocksApp.swift:0
104 LeavesOfBlocks.debug.dylib            0x1020ae774 closure #2 in BoardView.board.getter + 128  BoardView.swift:234
4   dyld_sim                              0x10112bbbc dyld4::RuntimeState::notifyLoad + 852
2   libobjc.A.dylib                       0x1c0079a40 map_images_nolock + 584
1   libsystem_malloc.dylib                0x1c00c4a28 _calloc + 104
====
    1 (48 bytes) ROOT LEAK: <calloc in map_images_nolock 0x10327f0f0> [48]'

expect_eq "app frames far from the allocation do not make a leak the app's" \
  "$(printf '%s\n' "$deep_app_frames" | "$PROFILE" app-leaks)" "0"
expect_eq "a system-only report has no app leaks" \
  "$(printf '%s\n%s\n' "$system_leak" "$images" | "$PROFILE" app-leaks)" "0"
expect_eq "a leak allocated through app code counts" \
  "$(printf '%s\n%s\n%s\n' "$system_leak" "$app_leak" "$images" | "$PROFILE" app-leaks)" "1"

echo
echo "app-pid"

# The UI test runner's bundle ID starts with the app's, so a prefix or regex
# match picks whichever is listed first -- and the first iPad run profiled the
# runner for all ten rounds without anything going red.
launchctl_list='PID	Status	Label
57368	0	UIKitApplication:timothy.veil.LeavesOfBlocksUITests.xctrunner[a1b2][rb-legacy]
73545	0	UIKitApplication:timothy.veil.LeavesOfBlocks[d14f][rb-legacy]'

expect_eq "picks the app, not the test runner listed before it" \
  "$(printf '%s\n' "$launchctl_list" | "$PROFILE" app-pid timothy.veil.LeavesOfBlocks)" "73545"

if printf '57368\t0\tUIKitApplication:timothy.veil.LeavesOfBlocksUITests.xctrunner[a1b2][rb-legacy]\n' \
  | "$PROFILE" app-pid timothy.veil.LeavesOfBlocks >/dev/null 2>&1; then
  bad "no running app fails" "exited 0"
else
  ok "no running app fails rather than returning the runner"
fi

echo
echo "runtime-id"

# Real `simctl list runtimes` lines. simulator-runtime.sh returns the point
# version, which is not always the label: 26.4's point version is 26.4.1.
runtimes='== Runtimes ==
iOS 26.4 (26.4.1 - 23E254a) - com.apple.CoreSimulator.SimRuntime.iOS-26-4
iOS 26.5 (26.5 - 23F77) - com.apple.CoreSimulator.SimRuntime.iOS-26-5
iOS 27.2 (27.2 - 24B91016s) - com.apple.CoreSimulator.SimRuntime.iOS-27-2-iPhone19-4
iOS 27.2 (27.2 - 24B8117) - com.apple.CoreSimulator.SimRuntime.iOS-27-2'

expect_eq "finds a runtime whose point version differs from its label" \
  "$(printf '%s\n' "$runtimes" | "$PROFILE" runtime-id 26.4.1)" "com.apple.CoreSimulator.SimRuntime.iOS-26-4"
expect_eq "does not match a point version by prefix" \
  "$(printf '%s\n' "$runtimes" | "$PROFILE" runtime-id 26.5)" "com.apple.CoreSimulator.SimRuntime.iOS-26-5"
# A device-specific runtime can create only that device, so an iPad would fail.
expect_eq "prefers the general runtime over a device-specific one listed first" \
  "$(printf '%s\n' "$runtimes" | "$PROFILE" runtime-id 27.2)" "com.apple.CoreSimulator.SimRuntime.iOS-27-2"

if printf '%s\n' "$runtimes" | "$PROFILE" runtime-id 99.0 >/dev/null 2>&1; then
  bad "an uninstalled runtime fails" "exited 0"
else
  ok "an uninstalled runtime fails"
fi

echo
echo "arguments"

# A 4-round run fitted 716 KB/round to memory that 10 rounds showed was flat:
# the settling after the first game dominates a short fit and fails it. So a run
# too short to judge is refused up front, before anything is built or booted.
# Stubbed Xcode tools, so an argument check that regresses fails here in a
# moment instead of building the app and booting a simulator from a test run.
mkdir -p "$tmp/bin"
printf '#!/bin/sh\nexit 99\n' > "$tmp/bin/xcrun"
printf '#!/bin/sh\nexit 99\n' > "$tmp/bin/xcodebuild"
chmod +x "$tmp/bin/xcrun" "$tmp/bin/xcodebuild"

# The exit code alone is not enough: simulator-runtime.sh also exits 2 when the
# stubbed xcrun fails, so a run that got past the check would look the same.
err="$(PATH="$tmp/bin:$PATH" "$PROFILE" --rounds 4 --out "$tmp/out" 2>&1 >/dev/null)"
status=$?
expect_eq "too few rounds to judge growth is a usage error" "$status" "2"
case "$err" in
  *"--rounds must be at least"*) ok "the refusal names --rounds" ;;
  *) bad "the refusal names --rounds" "got: $err" ;;
esac
PATH="$tmp/bin:$PATH" "$PROFILE" --rounds 8 --out "$tmp/out" 2>&1 | grep -q -- "--rounds must be" \
  && bad "the default-length floor is accepted" "--rounds 8 was refused" \
  || ok "--rounds 8 gets past the check"

echo
echo "$pass passed, $fail failed"
[[ "$fail" -eq 0 ]]

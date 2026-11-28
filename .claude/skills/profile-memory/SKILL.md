---
name: profile-memory
description: Soak the app in a simulator to check for memory growth and leaks, on iPhone and iPad, and read the results. Use before a release, after touching GameScene / GameSceneBridge / block nodes / Core Data observers, or when asked to profile memory or check for leaks.
---

Profile the app's memory and say plainly whether it has a problem.

## What exists to profile

One app target, iOS only: iPhone and iPad. There is **no macOS app** — `SUPPORTS_MACCATALYST` and `SUPPORTS_MAC_DESIGNED_FOR_IPHONE_IPAD` are both `NO`. Read the project file rather than trusting this line; if either has since become `YES`, the app also runs on the Mac and that is worth profiling separately.

## Run it

```bash
./scripts/profile-memory.sh --device iphone
./scripts/profile-memory.sh --device ipad --skip-build   # same build, other simulator
```

Each run takes roughly 10–15 minutes. Run it in the background. Don't run both devices at once: they share one DerivedData folder. Useful flags: `--rounds N` (default 10, minimum 8, because fewer rounds are dominated by the settling after the first game and fail on flat memory), `--drops N` (blocks dropped per game), `--max-growth-kb N` (default 512).

The script builds Debug, creates a fresh `LoB Memory Profile (<device>) <pid>` simulator for the run and deletes it on exit. It never touches a simulator another session is using, and every run starts from an empty Core Data store. It then runs `LeavesOfBlocksUITests/MemorySoakUITests`. That test plays every round **in one process** (start a game, drop blocks, open History and Statistics, go Home) and stops on the Home screen after each round. At each stop the script samples `footprint`. At the end the test holds the app idle while the script runs `leaks` with `MallocStackLogging` on. The test skips itself unless `MEMORY_SOAK` is set, so the normal suite and CI never run it.

Output lands in `build/memory-profile/<device>/`: `footprint.csv`, `leaks.txt`, `footprint.txt` and `xcodebuild.log`.

## Read the results

The script ends with two verdicts and exits 1 if either one fails.

- **growth** is the least-squares slope of footprint in KB per round, fitted over round 1 onward. Round 0 is Home before any game. The jump from round 0 to round 1 is first-use cost (textures, fonts, the Core Data stack) and means nothing. A slope of a few hundred KB either way is noise: allocator high-water marks, and history rows piling up in Core Data as games are saved. If the slope is unclear, rerun with `--rounds 25`. Real retention keeps climbing; noise flattens out.
- **leaks** counts only leaks with an app frame (`LeavesOfBlocks` / `LeavesOfBlocks.debug.dylib`) within the 10 frames nearest the allocation. A rule of "an app frame anywhere" would flag almost everything, because every main-thread stack passes through `main()`. On iPad, one system allocation reached app code only through `main()` and `BoardView.swift:234`, more than 100 frames out. System leaks still appear in the summary count but don't fail the run. If a failure looks wrong, find the frame nearest frame 0 in its `STACK OF` block and check whose code it is.

For comparison, the first runs (2026-11-27, Debug, iOS 27.2 simulator, 10 rounds) measured:

| Device | Round 0 | After game 1 | Rounds 1–10 | Slope | App leaks |
|---|---|---|---|---|---|
| iPhone 18 Pro | 61 MB | 113 MB | 117–119 MB, peak 127.6 MB | 372 KB/round | 0 |
| iPad Pro 13" (M5) | 52 MB | 106 MB | 106 MB, unchanged every round | 0 KB/round | 0 |

On iPhone, the 55 system leaks were 52 `calloc in map_images_nolock` (accessibility bundles that UI-test automation loads) and 3 32-byte allocations from before stack logging started. A run that lands well above those numbers needs a look, even if it passes.

`leaks` prints "Process is not debuggable… restricted processes" and then analyses a corpse of the process anyway. That's normal on the simulator, and the report is complete.

When something fails:

1. For leaks, open `leaks.txt` and find the `STACK OF` block that names an app frame. The frame just below the allocator tells you who allocated it. In this codebase, the usual cause is a closure that captures `self` strongly in `GameScene`, `GameSceneBridge`, an `SKAction` run block, or a `withObservationTracking` `onChange` that re-registers itself.
2. For growth without leaks, the memory is still reachable, just retained (abandoned memory). `leaks` can't see that. Run `heap <pid>` against the app during the idle hold and look at instance counts for app classes. More than one live `GameScene`, or block nodes that scale with the round count, is the bug. To get the pid: `xcrun simctl spawn <udid> launchctl list | grep timothy.veil.LeavesOfBlocks`.
3. Fix it test-first (`conventions/tdd.md`). A unit test that creates the object, drops the last strong reference and asserts a `weak` reference became `nil` is the regression test for a retain cycle.

## What this does not tell you

The simulator runs on the Mac's allocator and GPU. Use it for **growth and leaks**, not for absolute footprint, CPU time or frame pacing. For performance, use a physical device:

```bash
xcrun devicectl list devices                      # find the device UDID
xcrun xctrace record --template 'Animation Hitches' --device <udid> \
  --time-limit 60s --output build/memory-profile/hitches.trace \
  --launch -- timothy.veil.LeavesOfBlocks
xcrun xctrace record --template 'Time Profiler' ... # same shape
```

Play through line clears and combos while it records, then open the trace in Instruments. If no device is connected, say so. Don't report simulator timings as performance results.

## Report

Lead with the verdict for each device: growth slope, leak count from app code, and peak footprint. Give file and line for anything that failed. Name anything you couldn't check (no device for performance, no macOS target) rather than leaving it out.

//
//  MemorySoakUITests.swift
//  LeavesOfBlocksUITests
//

import XCTest

/// Plays many games inside one app process so that anything a game leaves
/// behind shows up as growth rather than vanishing with a relaunch.
///
/// Every other UI test relaunches the app, which is exactly what hides a
/// retained scene, a block node that outlives its game, or a Core Data observer
/// registered once per visit. This test keeps one process alive across rounds
/// and stops at the same screen after each, so the samples are comparable.
///
/// It measures nothing itself: a test runner cannot read another process's
/// footprint. It prints `MEMORY_SOAK` lines that `scripts/profile-memory.sh`
/// watches for, sampling the app at each checkpoint and running `leaks`
/// during the final idle hold. Skipped unless `MEMORY_SOAK` is set, so the
/// normal suite and CI pay nothing for it.
final class MemorySoakUITests: XCTestCase {

    private var app: XCUIApplication!
    private let timeout: TimeInterval = 20

    /// How long each checkpoint holds still, long enough for `footprint` to
    /// sample a quiescent process rather than one mid-animation.
    private let checkpointHold: TimeInterval = 3

    @MainActor
    override func setUpWithError() throws {
        let environment = ProcessInfo.processInfo.environment
        try XCTSkipUnless(environment["MEMORY_SOAK"] != nil,
                          "Memory soak runs only under scripts/profile-memory.sh")
        continueAfterFailure = false

        // The test plan's default allowance is 10 minutes, which ten rounds
        // already exceed; a timeout here kills the app mid-`leaks`. Budget
        // about two minutes a round, the idle hold, and launch.
        let rounds = Double(environment["MEMORY_SOAK_ROUNDS"] ?? "") ?? 10
        let idle = Double(environment["MEMORY_SOAK_IDLE_SECONDS"] ?? "") ?? 90
        executionTimeAllowance = rounds * 120 + idle + 300

        app = XCUIApplication()
        // English is pinned because the discard alert is confirmed by label.
        app.launchArguments = ["-ui-testing", "-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
        // Backtraces for anything `leaks` finds; without this it reports
        // addresses with no way back to the code that allocated them.
        app.launchEnvironment["MallocStackLogging"] = "1"
        app.launch()
    }

    @MainActor
    override func tearDownWithError() throws {
        if let app, app.state != .notRunning {
            app.terminate()
        }
        app = nil
    }

    @MainActor
    func testRepeatedGamesInOneProcess() throws {
        let environment = ProcessInfo.processInfo.environment
        let rounds = Int(environment["MEMORY_SOAK_ROUNDS"] ?? "") ?? 10
        let drops = Int(environment["MEMORY_SOAK_DROPS"] ?? "") ?? 12
        let idle = TimeInterval(environment["MEMORY_SOAK_IDLE_SECONDS"] ?? "") ?? 90

        XCTAssertTrue(app.buttons["start_game_button"].waitForExistence(timeout: timeout),
                      "Home screen should appear")
        announce("START pid-hint=LeavesOfBlocks")
        checkpoint("round=0")

        for round in 1...rounds {
            playRound(round, drops: drops)
            visit("history_button")
            visit("statistics_button")
            goHome()
            checkpoint("round=\(round)")
        }

        announce("IDLE seconds=\(Int(idle))")
        hold(idle)
        announce("DONE")
    }

    // MARK: - Round

    @MainActor
    private func playRound(_ round: Int, drops: Int) {
        let start = app.buttons["start_game_button"]
        XCTAssertTrue(start.waitForExistence(timeout: timeout), "Start button should exist")
        start.tap()
        confirmDiscardIfAsked()

        let grid = app.otherElements["spritekit_game_grid"]
        XCTAssertTrue(grid.waitForExistence(timeout: timeout), "Board should appear")

        // A fixed sequence per round, so two runs of the script drop blocks in
        // the same places and their numbers are comparable.
        var generator = SeededGenerator(seed: UInt64(round))
        let gameOver = app.buttons["game_over_new_game_button"]
        for drop in 0..<drops {
            if gameOver.exists { return }
            let block = app.otherElements.matching(identifier: "draggable_block").element(boundBy: 0)
            // A game that ended is the one legitimate short round. The overlay
            // animates in, so it may land just after the block wait gives up.
            // Any other missing block is a UI failure, and passing over it
            // would let a soak that dropped nothing report a clean verdict.
            guard block.waitForExistence(timeout: 2) else {
                if gameOver.waitForExistence(timeout: 2) { return }
                XCTFail("Round \(round): no draggable block at drop \(drop + 1) and the game is not over")
                return
            }
            let target = CGVector(dx: Double.random(in: 0.1...0.9, using: &generator),
                                  dy: Double.random(in: 0.1...0.9, using: &generator))
            block.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
                .press(forDuration: 0.1, thenDragTo: grid.coordinate(withNormalizedOffset: target))
        }
    }

    @MainActor
    private func confirmDiscardIfAsked() {
        let alert = app.alerts.firstMatch
        guard alert.waitForExistence(timeout: 2) else { return }
        let discard = alert.buttons.matching(NSPredicate(format: "label != %@", "Cancel")).firstMatch
        XCTAssertTrue(discard.exists, "Discard alert should offer a non-cancel button")
        discard.tap()
    }

    // MARK: - Navigation

    @MainActor
    private func visit(_ menuItem: String) {
        let button = app.buttons[menuItem]
        for _ in 0..<3 {
            // Coordinate tap for the same toolbar `Menu` hit-point bug that
            // LeavesOfBlocksUITests.openMenu works around.
            app.buttons["menu_button"].coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
            if button.waitForExistence(timeout: timeout / 2) { break }
        }
        XCTAssertTrue(button.exists, "\(menuItem) should be in the menu")
        button.tap()
        _ = button.waitForNonExistence(timeout: timeout)
    }

    @MainActor
    private func goHome() {
        visit("home_button")
        XCTAssertTrue(app.buttons["start_game_button"].waitForExistence(timeout: timeout),
                      "Home screen should return")
    }

    // MARK: - Protocol with scripts/profile-memory.sh

    /// Lines the script reads from xcodebuild's output. The format is the
    /// contract; change it there too.
    ///
    /// `print` rather than `BuildConfiguration.log` (conventions/logging.md):
    /// that logger lives in the app target, which the test runner cannot
    /// reach, and the script reads the runner's stdout, which xcodebuild
    /// forwards. Unified logging would not arrive there.
    private func announce(_ event: String) {
        print("MEMORY_SOAK \(event)")
    }

    @MainActor
    private func checkpoint(_ label: String) {
        // Let animations settle before the script samples.
        hold(1)
        announce("CHECKPOINT \(label)")
        hold(checkpointHold)
    }

    private func hold(_ seconds: TimeInterval) {
        _ = XCTWaiter().wait(for: [XCTestExpectation(description: "hold")], timeout: seconds)
    }
}

/// SplitMix64, so a round's drop positions repeat across runs.
private struct SeededGenerator: RandomNumberGenerator {
    private var state: UInt64

    init(seed: UInt64) {
        state = seed
    }

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

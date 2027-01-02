import ConsoleKit
import Foundation
import IOKit.pwr_mgt
import Synchronization
import Testing

@testable import Stim

/// Stim's sessions with a stand-in helper and stand-in power manager: what's held, what the cards say, and that sleep
/// always comes back.
@MainActor
struct StimTests {
    final class Helper: StimPlusConnection {
        var onDisconnect: (() -> Void)?
        let approved = Mutex(true)
        var permission: Permission {
            Permission.picking(name: "test", check: { [self] in approved.withLock { $0 } }, ask: {})
        }
        var isRunning = false
        var isReachable = true
        var delayStart = false
        var startReply: CheckedContinuation<Void, Never>?

        func prepare() async throws -> Bool { approved.withLock { $0 } }
        func start() async throws {
            if delayStart { await withCheckedContinuation { startReply = $0 } }
            isRunning = true
        }
        func stop() async throws {
            guard isReachable else { throw Problem("Stim+ didn’t answer") }
            isRunning = false
        }
    }

    final class Power {
        var held: Set<IOPMAssertionID> = []
        var next: IOPMAssertionID = 1
        var sleepDisabled = false
        var types: [IOPMAssertionID: String] = [:]
        var level: Int?
        var apps: [String] = []
        var failDisplay = false
        var failRelease: IOPMAssertionID?
        var released: [IOPMAssertionID] = []
    }

    private let helper = Helper()
    private let power = Power()

    private final class Preferences {
        let name = "test.stim.\(UUID().uuidString)"
        lazy var store = UserDefaults(suiteName: name)!
        deinit { store.removePersistentDomain(forName: name) }
    }

    private let preferences = Preferences()

    private func stim(elsewhere: Elsewhere = Elsewhere()) -> Stim {
        let power = power
        return Stim(
            helper: helper,
            createAssertion: { type in
                if power.failDisplay, type == kIOPMAssertionTypePreventUserIdleDisplaySleep {
                    throw Problem("Display unavailable")
                }
                power.next += 1
                power.held.insert(power.next)
                power.types[power.next] = type
                return power.next
            },
            releaseAssertion: { id in
                if id == power.failRelease { throw Problem("Release failed") }
                power.released.append(id)
                power.held.remove(id)
                power.types[id] = nil
            },
            isSleepDisabled: { power.sleepDisabled }, level: { power.level }, defaults: preferences.store,
            runningIDs: { power.apps }, readHolders: { elsewhere },
            transfer: TransferWatch(interval: .milliseconds(30), idle: .milliseconds(350)))
    }

    private func cards(_ stim: Stim) -> [Bool] { stim.cards.map(\.isOn) }

    @Test func stimPlusIncludesStim() async {
        let stim = stim()
        await stim.select(.plus)
        #expect(cards(stim) == [true, true])
        #expect(power.held.count == 2)
        #expect(helper.isRunning)
    }

    /// Switching Stim+ off lets the lid sleep again but keeps the Mac awake with it open, without a gap.
    @Test func stimPlusOffKeepsStim() async {
        let stim = stim()
        await stim.select(.plus)
        let held = power.held
        await stim.select(.stim)
        #expect(cards(stim) == [true, false])
        #expect(!helper.isRunning)
        #expect(power.held == held)
    }

    @Test func stimOffEndsBoth() async {
        let stim = stim()
        await stim.select(.plus)
        await stim.select(.off)
        #expect(cards(stim) == [false, false])
        #expect(power.held.isEmpty)
        #expect(!helper.isRunning)
    }

    /// The helper can't be reached, but the power manager says sleep is back on: that's all that matters.
    @Test func unreachableHelperWithSleepBackOnStillStops() async throws {
        let stim = stim()
        await stim.select(.plus)
        helper.isReachable = false
        await stim.select(.off)
        #expect(cards(stim) == [false, false])
        try await stim.shutdown()
    }

    /// Sleep is still off and the helper can't say otherwise: Stim+ stays on and quitting waits.
    @Test func sleepStillOffKeepsStimPlusOn() async throws {
        let stim = stim()
        await stim.select(.plus)
        helper.isReachable = false
        power.sleepDisabled = true
        await stim.select(.off)
        #expect(cards(stim) == [true, true])
        #expect(power.held.isEmpty)
        #expect(stim.resumption == nil)
        await #expect(throws: (any Error).self) { try await stim.shutdown() }
        helper.isReachable = true
        stim.cards[1].toggle()
        try await settle { stim.mode == .off }
        #expect(!helper.isRunning && power.released.count == 2)
    }

    @Test(arguments: [false, true])
    func cancellationWaitsForALateHelperStart(quitting: Bool) async throws {
        let stim = stim()
        helper.delayStart = true
        let start = Task { await stim.select(.plus, for: .seconds(60)) }
        try await settle { helper.startReply != nil }
        let held = power.held
        #expect(held.count == 2)
        // The reply is already in flight when the stop begins.
        Task { helper.startReply?.resume() }
        if quitting {
            try await stim.shutdown()
            await stim.select(.stim)
        } else {
            await stim.select(.off)
        }
        await start.value
        #expect(stim.isIdle && !helper.isRunning)
        #expect(power.held.isEmpty && power.released.sorted() == held.sorted())
    }

    @Test func failedReleaseBlocksQuitAndRetriesOnlyTheRemainingAssertion() async throws {
        let stim = stim()
        await stim.select(.stim, for: .seconds(60))
        let held = power.held
        let display = try #require(power.types.first { $0.value == kIOPMAssertionTypePreventUserIdleDisplaySleep }?.key)
        power.failRelease = display
        await #expect(throws: (any Error).self) { try await stim.shutdown() }
        #expect(power.held == [display])
        #expect(stim.endsAt == nil && stim.resumption == nil)
        #expect(stim.cards[0].isOn && stim.cards[0].options.isEmpty)
        power.failRelease = nil
        try await stim.shutdown()
        #expect(power.held.isEmpty && power.released.sorted() == held.sorted())
    }

    /// An update restarts Console; Stim is on again after it, with the same time left.
    @Test func stimResumesAfterAnUpdate() async throws {
        let before = stim()
        #expect(before.resumption == nil)
        await before.select(.stim, for: .seconds(600))
        let value = try #require(before.resumption)
        try await before.shutdown()
        #expect(power.held.isEmpty)

        let after = stim()
        after.resume(value)
        try await Task.sleep(for: .milliseconds(100))
        #expect(cards(after) == [true, false])
        let left = try #require(after.endsAt).timeIntervalSinceNow
        #expect(left > 590 && left <= 600)
    }

    /// Stim+ is a system setting, so an update never turns it on: Stim stays on, and says so.
    @Test func stimPlusResumesAsStim() async throws {
        let before = stim()
        await before.select(.plus)
        let value = try #require(before.resumption)
        try await before.shutdown()

        let after = stim()
        after.resume(value)
        try await Task.sleep(for: .milliseconds(100))
        #expect(cards(after) == [true, false])
        #expect(!helper.isRunning)
        #expect(after.notices.contains { $0.text == "Stim+ turned off to update. Switch it back on" })
    }

    @Test func sessionsThatEndedDontResume() async throws {
        let stim = stim()
        stim.resume("stim@1000")
        stim.resume("nonsense")
        try await Task.sleep(for: .milliseconds(100))
        #expect(cards(stim) == [false, false])
    }

    @Test func menuBarShowsWhatsOn() async {
        let stim = stim()
        #expect(stim.status == nil)
        await stim.select(.stim)
        #expect(stim.status?.icon == .zap)
        await stim.select(.plus)
        #expect(stim.status?.icon == .lightning)
        await stim.select(.off)
        #expect(stim.status == nil)
    }

    @Test func timedSessionsEndByThemselves() async throws {
        let stim = stim()
        await stim.select(.plus, for: .milliseconds(200))
        #expect(cards(stim) == [true, true])
        #expect(stim.endsAt != nil)
        try await Task.sleep(for: .milliseconds(500))
        #expect(cards(stim) == [false, false])
        #expect(power.held.isEmpty)
        #expect(stim.endsAt == nil)
    }

    @Test func untilTurnedOffCancelsTheTimer() async throws {
        let stim = stim()
        await stim.select(.stim, for: .milliseconds(200))
        stim.keepOn()
        try await Task.sleep(for: .milliseconds(500))
        #expect(cards(stim) == [true, false])
    }

    /// The helper ending on its own leaves Stim on and holding, not a card that's on with nothing behind it.
    @Test func helperEndingKeepsStim() async {
        let stim = stim()
        await stim.select(.plus)
        helper.onDisconnect?()
        #expect(cards(stim) == [true, false])
        #expect(power.held.count == 2)
        #expect(stim.notices.contains { $0.text == "Stim+ stopped unexpectedly. Stim is still on" })
    }

    private func settle(_ condition: () -> Bool) async throws {
        let limit = ContinuousClock.now + .seconds(3)
        while !condition(), ContinuousClock.now < limit {
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(condition())
    }

    @Test func switchingTheLidDoesNotRestartTheClock() async throws {
        let stim = stim()
        await stim.select(.plus, for: .milliseconds(400))
        let deadline = try #require(stim.endsAt)
        let initial = power.held
        await stim.select(.stim)
        #expect(stim.endsAt == deadline)
        #expect(power.held == initial)
        await stim.select(.plus)
        #expect(stim.endsAt == deadline)
        try await settle { stim.mode == .off }
        #expect(!helper.isRunning && power.held.isEmpty)
    }

    @Test func timerStartsAfterApproval() async throws {
        helper.approved.withLock { $0 = false }
        let stim = stim()
        await stim.select(.plus, for: .seconds(90))
        #expect(stim.access.isWaiting)
        #expect(stim.session == nil && power.held.isEmpty)
        let approvedAt = Date.now
        helper.approved.withLock { $0 = true }
        try await settle { stim.mode == .plus }
        let date = try #require(stim.endsAt)
        #expect(date.timeIntervalSince(approvedAt) >= 90)
        #expect(date.timeIntervalSinceNow <= 90)
        await stim.select(.off)
    }

    @Test func cancellingApprovalDiscardsTheRequest() async throws {
        helper.approved.withLock { $0 = false }
        let stim = stim()
        await stim.select(.plus, for: .seconds(90))
        stim.cards[1].toggle()
        helper.approved.withLock { $0 = true }
        await stim.turnOnPlus()
        #expect(!stim.access.isWaiting)
        #expect(stim.session == nil && power.held.isEmpty)
    }

    @Test func theBatteryCutoffCancelsPendingApproval() async throws {
        helper.approved.withLock { $0 = false }
        let stim = stim()
        await stim.select(.plus, for: .seconds(600))
        #expect(stim.access.isWaiting)
        power.level = 10
        stim.guardBattery()
        try await settle { !stim.access.isWaiting }
        power.level = nil
        helper.approved.withLock { $0 = true }
        await stim.turnOnPlus()
        #expect(stim.session == nil && power.held.isEmpty)
    }

    @Test func displayChangesKeepSystemAssertionAndDeadline() async throws {
        let stim = stim()
        await stim.select(.plus, for: .seconds(600))
        let deadline = stim.endsAt
        let system = try #require(power.types.first { $0.value == kIOPMAssertionTypePreventUserIdleSystemSleep }?.key)
        #expect(stim.display.isOn)
        try await letDisplaySleep(stim)
        #expect(power.held == [system])
        #expect(stim.session?.keepDisplayAwake == false)
        #expect(helper.isRunning && stim.endsAt == deadline)
        await stim.select(.off)
        let after = self.stim()
        await after.select(.stim)
        #expect(Array(power.types.values) == [kIOPMAssertionTypePreventUserIdleSystemSleep])
        #expect(after.cards[0].detail == "Display can sleep")
        guard case .toggle(let restore) = after.settings[0] else { Issue.record("Missing display setting"); return }
        restore.toggle()
        try await settle { power.held.count == 2 }
        #expect(after.session?.keepDisplayAwake == true)
        await after.select(.off)
    }

    @Test func failedDisplayAssertionReleasesTheSystem() async {
        power.failDisplay = true
        let stim = stim()
        await stim.select(.plus)
        #expect(stim.session == nil && power.held.isEmpty)
        #expect(!helper.isRunning)
        #expect(stim.error == "Display unavailable")
    }

    @Test func countdownIsOptionalAndRoundsUp() async throws {
        let stim = stim()
        await stim.select(.stim, for: .seconds(90 * 60))
        #expect(stim.cards[0].detail == "1h 30m left")
        #expect(stim.status?.countdown == nil)
        guard case .toggle(let countdown) = stim.settings[1] else { Issue.record("Missing countdown"); return }
        countdown.toggle()
        try await settle { stim.status?.countdown == "1h 30m" }
        #expect(stim.status?.label.contains("1h 30m left") == true)
        let now = Date.now
        #expect(AwakeSession.remaining(until: now.addingTimeInterval(1), at: now) == "1 min")
        stim.keepOn()
        #expect(stim.status?.countdown == nil)
        #expect(self.stim().countdown.isOn)
        await stim.select(.off)
    }

    @Test func appSessionWaitsForTheLastInstance() async throws {
        let stim = stim()
        power.apps = ["test.editor", "test.editor", "test.browser"]
        let end = AwakeSession.EndCondition.applicationExit(bundleID: "test.editor", name: "Editor")
        await stim.select(.plus, end: end)
        power.apps.removeFirst()
        stim.applicationsChanged()
        await Task.yield()
        #expect(stim.session?.end == end)
        #expect(stim.cards[0].detail == "While Editor runs")
        power.apps.removeFirst()
        stim.applicationsChanged()
        try await settle { stim.session == nil }
        #expect(!helper.isRunning && power.held.isEmpty)
        await stim.select(.stim, end: end)
        #expect(stim.session == nil)
    }

    @Test func replacingAnAppSessionDisarmsItsObserver() async {
        let stim = stim()
        power.apps = ["test.editor"]
        await stim.select(.stim, end: .applicationExit(bundleID: "test.editor", name: "Editor"))
        await stim.select(.stim, for: .seconds(120))
        power.apps = []
        stim.applicationsChanged()
        await Task.yield()
        #expect(stim.endsAt != nil && power.held.count == 2)
        await stim.select(.off)
    }

    @Test func bothModesStopAtTheBatteryCutoff() async throws {
        let stim = stim()
        #expect(stim.cutoff == 10)
        for mode in [Stim.Mode.stim, .plus] {
            power.level = nil
            await stim.select(mode, for: .seconds(600))
            power.level = 11
            stim.guardBattery()
            await Task.yield()
            #expect(stim.mode == mode)
            power.level = 10
            stim.guardBattery()
            try await settle { stim.mode == .off }
            #expect(power.held.isEmpty && !helper.isRunning)
            #expect(stim.endsAt == nil)
        }
    }

    @Test func raisingTheCutoffAppliesNowAndOnRestart() async throws {
        let stim = stim()
        power.level = 18
        await stim.select(.plus)
        stim.cutoff = 20
        try await settle { stim.mode == .off }
        let after = self.stim()
        #expect(after.cutoff == 20)
        await after.select(.plus)
        #expect(after.mode == .off && !helper.isRunning)
        #expect(power.held.isEmpty)
    }

    @Test func systemHoldsSkipPowerManagementAndInactiveAssertions() {
        let system = [kIOPMAssertionTypeKey: kIOPMAssertionTypePreventUserIdleSystemSleep]
        let display = [kIOPMAssertionTypeKey: kIOPMAssertionTypePreventUserIdleDisplaySleep]
        let expired: [String: Any] = [
            kIOPMAssertionTypeKey: kIOPMAssertionTypePreventUserIdleDisplaySleep,
            kIOPMAssertionLevelKey: kIOPMAssertionLevelOff,
        ]
        let holders = Elsewhere.holders(in: [1: [system], 2: [display], 3: [expired], 4: [system]], excluding: 2) {
            $0 == 1 ? "powerd" : "caffeinate"
        }
        #expect(holders.system?.pid == 4)
        #expect(holders.display == nil)
    }

    @Test func outsideHoldsAreInformational() async {
        let holder = Elsewhere.Holder(pid: .max, name: "caffeinate")
        let stim = stim(elsewhere: Elsewhere(display: holder))
        await stim.refresh()
        #expect(stim.cards[0].holder == "caffeinate")
        stim.cards[0].toggle()
        await Task.yield()
        #expect(stim.cards[0].holder == "caffeinate")
        #expect(stim.notices.first?.text == "caffeinate is keeping the display awake")
        #expect(stim.session == nil && power.held.isEmpty)
        let system = self.stim(elsewhere: Elsewhere(system: holder))
        await system.refresh()
        #expect(system.notices.first?.text == "caffeinate is keeping your Mac awake")
        #expect(!system.cards[0].isOn)
    }

    private func letDisplaySleep(_ stim: Stim) async throws {
        guard case .toggle(let display) = stim.settings[0] else { Issue.record("Missing display setting"); return }
        display.toggle()
        try await settle { !stim.display.isOn }
    }

    @Test func anotherDisplayHoldDoesNotBlockASystemOnlySession() async throws {
        let stim = stim(elsewhere: Elsewhere(display: .init(pid: .max, name: "Player")))
        await stim.refresh()
        try await letDisplaySleep(stim)
        #expect(!stim.cards[0].isOn)
        stim.cards[0].toggle()
        try await settle { stim.mode == .stim }
        #expect(Array(power.types.values) == [kIOPMAssertionTypePreventUserIdleSystemSleep])
        #expect(stim.notices.first?.text == "Player is keeping the display awake")
        stim.cards[0].toggle()
        try await settle { stim.isIdle }
        #expect(power.held.isEmpty)
    }

    @Test(arguments: ["crdownload", "part", "download"])
    func aSelectedPartialDownloadCanPauseUntilRenamed(suffix: String) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let partial = root.appending(path: "video.\(suffix)")
        if suffix == "download" {
            try FileManager.default.createDirectory(at: partial, withIntermediateDirectories: false)
            try Data([1]).write(to: partial.appending(path: "video"))
        } else {
            try Data([1]).write(to: partial)
        }
        let stim = stim()
        try await letDisplaySleep(stim)
        await stim.select(.stim, end: .transferComplete([partial]))
        try await Task.sleep(for: .milliseconds(550))
        #expect(stim.cards[0].detail == "Watching downloads")
        #expect(Array(power.types.values) == [kIOPMAssertionTypePreventUserIdleSystemSleep])
        try FileManager.default.moveItem(at: partial, to: root.appending(path: "video"))
        try await settle { stim.isIdle }
        #expect(stim.error == nil && power.held.isEmpty)
    }

    @Test func aForgottenPartialInsideAFolderDoesNotKeepItAwake() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try Data([1]).write(to: root.appending(path: "old.part"))
        let stim = stim()
        await stim.select(.stim, end: .transferComplete([root]))
        try await settle { stim.isIdle }
        #expect(stim.error == nil && power.held.isEmpty)
    }

    @Test func cancellingADownloadAndQuittingAnAppSessionReleaseEachHoldOnce() async throws {
        let partial = FileManager.default.temporaryDirectory.appending(path: "\(UUID().uuidString).part")
        try Data([1]).write(to: partial)
        defer { try? FileManager.default.removeItem(at: partial) }
        let stim = stim()
        await stim.select(.stim, end: .transferComplete([partial]))
        let download = power.held
        stim.cards[0].toggle()
        try await settle { stim.isIdle }
        #expect(power.held.isEmpty && power.released.sorted() == download.sorted())

        power.apps = ["test.editor"]
        await stim.select(.stim, end: .applicationExit(bundleID: "test.editor", name: "Editor"))
        let editor = power.held
        #expect(editor.count == 2)
        try await stim.shutdown()
        power.apps = []
        stim.applicationsChanged()
        #expect(stim.isIdle && power.held.isEmpty)
        #expect(power.released.sorted() == download.union(editor).sorted())
    }

    @Test func transferWaitsForAllSelectedDestinationsToGoQuiet() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let folder = root.appending(path: "Download")
        let nested = folder.appending(path: "Incoming")
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appending(path: "movie.part")
        let child = nested.appending(path: "image.part")
        try Data([0]).write(to: file)
        let stim = stim()
        await stim.select(.plus, end: .transferComplete([file, folder]))
        #expect(stim.resumption == nil)
        for destination in [file, file, child, child] {
            try await Task.sleep(for: .milliseconds(170))
            try Data([1, 2]).write(to: destination, options: .atomic)
            #expect(stim.mode == .plus)
        }
        try FileManager.default.moveItem(at: child, to: nested.appending(path: "image"))
        try FileManager.default.moveItem(at: file, to: root.appending(path: "movie"))
        try await Task.sleep(for: .milliseconds(160))
        #expect(stim.mode == .plus)
        try await settle { stim.mode == .off }
        #expect(power.held.isEmpty && !helper.isRunning)
        #expect(stim.error == nil)
    }

    @Test func anOpenFileKeepsTheSessionAliveAcrossARename() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appending(path: "download.part")
        try Data().write(to: file)
        let handle = try FileHandle(forWritingTo: file)
        defer { try? handle.close() }
        let stim = stim()
        await stim.select(.stim, end: .transferComplete([file]))
        try await Task.sleep(for: .milliseconds(150))
        try FileManager.default.moveItem(at: file, to: root.appending(path: "download"))
        for _ in 0..<5 {
            try handle.write(contentsOf: Data([1]))
            try await Task.sleep(for: .milliseconds(145))
            #expect(stim.mode == .stim)
        }
        try await settle { stim.mode == .off }
        #expect(stim.error == nil)
    }

    @Test func replacingATransferCancelsItsIdleTimeout() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let stim = stim()
        await stim.select(.stim, end: .transferComplete([root]))
        await stim.select(.stim, end: .manual)
        try await Task.sleep(for: .milliseconds(500))
        #expect(stim.session?.end == .manual)
        await stim.select(.off)
    }
}

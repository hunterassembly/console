import AppKit
import ConsoleKit
import IOKit.pwr_mgt
import Observation

/// One awake session per application. Off is reported only after helper restoration is acknowledged.
@MainActor @Observable
public final class Stim {
    enum Mode { case off, stim, plus }
    private(set) var session: AwakeSession?
    var mode: Mode {
        guard let session else { return .off }
        return session.allowClosedLid ? .plus : .stim
    }
    var endsAt: Date? { session?.deadline }
    private(set) var remaining: String?
    private var pending: (@MainActor () async -> Void)?
    private var transition: Task<Void, Never>?
    var busy: Bool { transition != nil }
    private(set) var stopPending = false
    private(set) var restorationPending = false
    var error: String?
    private var assertions: [String: IOPMAssertionID] = [:]
    private static let system = kIOPMAssertionTypePreventUserIdleSystemSleep
    private static let display = kIOPMAssertionTypePreventUserIdleDisplaySleep
    private let helper: any StimPlusConnection
    /// Permission for the Stim+ helper to run; Stim+ turns on by itself once it's granted.
    let access: PermissionRequest
    private let createAssertion: (String) throws -> IOPMAssertionID
    private let releaseAssertion: (IOPMAssertionID) throws -> Void
    /// What the power manager says, the final word on whether sleep is back on when the helper can't be asked.
    private let isSleepDisabled: () -> Bool
    private var quitting = false
    private let battery: Battery?
    private let level: () -> Int?
    private let runningIDs: @MainActor () -> [String]
    private let transfer: TransferWatch
    private let defaults: UserDefaults
    private static let cutoffKey = "stim.batteryCutoff"
    var cutoff: Int {
        didSet {
            defaults.set(cutoff, forKey: Self.cutoffKey)
            guardBattery()
        }
    }
    @ObservationIgnored lazy var display = Switch(
        id: "stim.display", startsOn: true, defaults: defaults,
        turnOn: { [weak self] in try self?.updateDisplay(true) },
        turnOff: { [weak self] in try self?.updateDisplay(false) })
    @ObservationIgnored lazy var countdown = Switch(id: "stim.countdown", defaults: defaults, turnOn: {}, turnOff: {})
    /// Other apps keeping the Mac awake, re-read while the panel is open.
    private(set) var elsewhere = Elsewhere()
    private let readHolders: @Sendable () -> Elsewhere
    private var watching: Task<Void, Never>?
    /// When Console last changed sleep itself. A reading started before that may still show Console's own Stim+ as
    /// another app's, so it's dropped.
    @ObservationIgnored private var changedAt = ContinuousClock.now
    private static let watchInterval = Duration.seconds(2)
    @ObservationIgnored private var application: NSKeyValueObservation?
    @ObservationIgnored private var ending: Task<Void, Never>?
    @ObservationIgnored private var observers: [NSObjectProtocol] = []

    public convenience init() { self.init(helper: StimPlus(), battery: Battery()) }

    init(
        helper: any StimPlusConnection,
        createAssertion: @escaping (String) throws -> IOPMAssertionID = Stim.createAssertion,
        releaseAssertion: @escaping (IOPMAssertionID) throws -> Void = Stim.releaseAssertion,
        isSleepDisabled: @escaping () -> Bool = Elsewhere.isSleepDisabled,
        battery: Battery? = nil, level: (() -> Int?)? = nil, defaults: UserDefaults = .standard,
        runningIDs: @escaping @MainActor () -> [String] = ApplicationWatch.runningIDs,
        readHolders: @escaping @Sendable () -> Elsewhere = Elsewhere.read,
        transfer: TransferWatch = TransferWatch()
    ) {
        self.battery = battery
        self.level = level ?? { battery?.dischargingLevel }
        self.runningIDs = runningIDs
        self.readHolders = readHolders
        self.transfer = transfer
        self.defaults = defaults
        let saved = defaults.integer(forKey: Self.cutoffKey)
        cutoff = (1...100).contains(saved) ? saved : Battery.defaultCutoff
        self.helper = helper
        self.isSleepDisabled = isSleepDisabled
        access = PermissionRequest(helper.permission)
        self.createAssertion = createAssertion
        self.releaseAssertion = releaseAssertion
        // The helper ended on its own. It turns sleep back on as it goes; Stim's own hold stays, so Stim stays on.
        helper.onDisconnect = { [weak self] in
            guard let self, self.mode == .plus, !self.stopPending else { return }
            if self.isSleepDisabled() {
                self.restorationPending = true
                self.error = "Stim+ quit. Switch it off to let your Mac sleep again"
            } else {
                self.session?.allowClosedLid = false
                self.error = "Stim+ stopped unexpectedly. Stim is still on"
            }
        }
        battery?.onChange = { [weak self] in self?.guardBattery() }
        if battery != nil { watchPower() }
    }

    /// Low Power Mode asks the Mac to save energy, so Stim steps aside. A closed Mac that's getting too hot is
    /// likely in a bag, so Stim+ ends and lets it sleep, keeping Stim for when the lid opens.
    private func watchPower() {
        let center = NotificationCenter.default
        observers = [
            center.addObserver(forName: .NSProcessInfoPowerStateDidChange, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated { [weak self] in
                    guard let self, ProcessInfo.processInfo.isLowPowerModeEnabled, self.mode != .off else { return }
                    Task {
                        await self.select(.off)
                        if self.mode == .off { self.error = "Stim turned off for Low Power Mode" }
                    }
                }
            },
            center.addObserver(forName: ProcessInfo.thermalStateDidChangeNotification, object: nil, queue: .main) {
                _ in
                MainActor.assumeIsolated { [weak self] in
                    guard let self, self.mode == .plus,
                        ProcessInfo.processInfo.thermalState.rawValue
                            >= ProcessInfo.ThermalState.serious.rawValue
                    else { return }
                    Task {
                        await self.select(.stim)
                        if self.mode == .stim { self.error = "Stim+ turned off because your Mac is too hot" }
                    }
                }
            },
        ]
    }

    /// Replacing the end condition is independent of changing the lid or display policy.
    func keepOn() {
        guard !busy, !stopPending, !quitting else { return }
        cancelApproval()
        session?.end = .manual
        cancelWatch()
    }

    private func cancelWatch() {
        application = nil
        ending?.cancel()
        ending = nil
        remaining = nil
    }

    private func watchEnd() {
        cancelWatch()
        guard let session else { return }
        switch session.end {
        case .manual: break
        case .deadline(let end):
            remaining = AwakeSession.remaining(until: end, at: .now)
            ending = Task { [weak self] in
                while !Task.isCancelled, self != nil {
                    let now = Date.now
                    let left = end.timeIntervalSince(now)
                    if left <= 0 {
                        await self?.select(.off)
                        return
                    }
                    self?.remaining = AwakeSession.remaining(until: end, at: now)
                    // Wake only when the next displayed minute changes, including the final fraction.
                    let fraction = left.truncatingRemainder(dividingBy: 60)
                    try? await Task.sleep(for: .seconds(fraction > 0 ? fraction : 60))
                }
            }
        case .applicationExit:
            application = ApplicationWatch.observe { [weak self] in self?.applicationsChanged() }
            applicationsChanged()
        case .transferComplete(let urls):
            ending = Task { [weak self, transfer] in
                do {
                    try await transfer.waitForIdle(urls)
                    guard !Task.isCancelled else { return }
                    await self?.select(.off)
                } catch {
                    guard !Task.isCancelled, let self else { return }
                    await self.select(.off)
                    if self.mode == .off { self.error = "Couldn’t watch the transfer. Choose the files again" }
                }
            }
        }
    }

    func applicationsChanged() {
        guard case .applicationExit(let id, _) = session?.end, !runningIDs().contains(id) else { return }
        Task { [weak self] in
            guard let self, case .applicationExit(let current, _) = session?.end, current == id,
                !runningIDs().contains(id)
            else { return }
            await select(.off)
        }
    }

    func watchElsewhere() {
        watching?.cancel()
        watching = Task { [weak self] in
            while !Task.isCancelled {
                await self?.readElsewhere()
                try? await Task.sleep(for: Self.watchInterval)
            }
        }
    }

    func readElsewhere() async {
        let started = ContinuousClock.now
        let reading = await Task.detached(priority: .utility, operation: readHolders).value
        guard !Task.isCancelled, started > changedAt, reading != elsewhere else { return }
        elsewhere = reading
    }

    func stopWatchingElsewhere() {
        watching?.cancel()
        watching = nil
    }

    func select(_ next: Mode, end: AwakeSession.EndCondition? = nil, for duration: Duration? = nil) async {
        guard !quitting, !busy || next == .off else { return }
        guard next != .plus || !restorationPending else { return }
        await change(to: stopPending ? .off : next, end: end, duration: duration)
    }

    /// A helper start already sent over XPC can succeed after cancellation. Let it finish before sending stop.
    private func change(to next: Mode, end: AwakeSession.EndCondition? = nil, duration: Duration? = nil) async {
        cancelApproval()
        let previous = transition
        previous?.cancel()
        if next == .off { cancelWatch() }
        let task = Task {
            await previous?.value
            guard !Task.isCancelled else { return }
            error = nil
            if next == .off {
                await stop()
            } else {
                await start(next, end: end, duration: duration)
            }
            if !Task.isCancelled { transition = nil }
        }
        transition = task
        await task.value
    }

    /// A relative timer starts only once macOS has granted access. A lid-only change keeps the running deadline.
    private func start(_ next: Mode, end: AwakeSession.EndCondition?, duration: Duration?) async {
        if let level = level(), level <= cutoff {
            if await stop() { error = "Stim turned off at \(level)% battery" }
            return
        }
        do {
            if next == .plus, mode != .plus {
                let ready = try await helper.prepare()
                guard !Task.isCancelled else { return }
                if !ready {
                    pending = { [weak self] in await self?.select(next, end: end, for: duration) }
                    return access.ask(then: turnOnPlus)
                }
            }
            let condition = end ?? session?.end ?? .manual
            if case .applicationExit(let id, _) = condition, duration == nil, !runningIDs().contains(id) {
                error = "App quit. Choose a running app"
                return
            }
            if mode == .plus, next == .stim {
                guard await stopPlus(), !Task.isCancelled else { return }
                session?.allowClosedLid = false
            }
            let wasOff = session == nil
            if wasOff {
                assertions[Self.system] = try createAssertion(Self.system)
                if display.isOn { assertions[Self.display] = try createAssertion(Self.display) }
                session = AwakeSession(end: .manual, keepDisplayAwake: display.isOn, allowClosedLid: false)
            }
            if next == .plus, mode != .plus {
                session?.allowClosedLid = true
                try await helper.start()
            }
            guard !Task.isCancelled else { return }
            restorationPending = false
            if let duration {
                session?.end = .deadline(Date.now.addingTimeInterval(duration / .seconds(1)))
            } else {
                session?.end = condition
            }
            if wasOff || end != nil || duration != nil { watchEnd() }
            guardBattery()
        } catch {
            guard !Task.isCancelled else { return }
            let startError = Problem.text(for: error, or: "Couldn’t keep your Mac awake. Try again")
            if await stop() { self.error = startError }
        }
    }

    func cancelApproval() {
        access.cancel()
        pending = nil
    }

    func turnOnPlus() async { await pending?() }

    private func updateDisplay(_ enabled: Bool) throws {
        guard !busy, !stopPending else { throw Problem("Stim is switching. Try again") }
        guard session != nil else { return }
        if enabled, assertions[Self.display] == nil {
            assertions[Self.display] = try createAssertion(Self.display)
        } else if !enabled, let id = assertions[Self.display] {
            try releaseAssertion(id)
            assertions[Self.display] = nil
        }
        session?.keepDisplayAwake = enabled
    }

    /// Ends everything: Stim+ first, so the Mac stays awake until sleep is back on, then Stim's own hold.
    @discardableResult private func stop() async -> Bool {
        cancelWatch()
        let restored = await stopPlus()
        // A failed helper request must never strand our independent IOKit assertions.
        for (type, id) in assertions {
            do {
                try releaseAssertion(id)
                assertions[type] = nil
            } catch {
                self.error = "Couldn’t let your Mac sleep. Switch Stim off to retry"
            }
        }
        stopPending = !restored || !assertions.isEmpty
        session =
            stopPending
            ? AwakeSession(end: .manual, keepDisplayAwake: assertions[Self.display] != nil, allowClosedLid: !restored)
            : nil
        return !stopPending
    }

    /// Turns sleep back on. When the helper can't be reached (it was turned off in Login Items, or Console moved),
    /// the power manager is asked instead: sleep back on is what matters.
    private func stopPlus() async -> Bool {
        do {
            try await helper.stop()
        } catch {
            guard !isSleepDisabled() else {
                restorationPending = true
                session?.allowClosedLid = true
                self.error = "Couldn’t turn sleep back on. Switch Stim+ off to retry"
                return false
            }
        }
        changedAt = .now
        elsewhere.sleepDisabled = false
        restorationPending = false
        return true
    }

    /// Ends any session before quit. Throws when sleep restoration can't be confirmed, which cancels the quit.
    public func shutdown() async throws {
        quitting = true
        await change(to: .off)
        guard stopPending else { return }
        quitting = false
        throw NSError(
            domain: "Stim", code: 1,
            userInfo: [NSLocalizedDescriptionKey: error ?? "Switch Stim+ off before quitting"])
    }

    /// Battery notifications can arrive during a helper request. Check again before ending the session.
    func guardBattery() {
        guard session != nil || access.isWaiting, let level = level(), level <= cutoff else { return }
        Task { [weak self] in
            guard let self, let level = self.level(), level <= cutoff else { return }
            await select(.off)
            if mode == .off { error = "Stim turned off at \(level)% battery" }
        }
    }

    nonisolated private static func releaseAssertion(_ assertion: IOPMAssertionID) throws {
        let result = IOPMAssertionRelease(assertion)
        guard result == kIOReturnSuccess else { throw NSError(domain: "Stim", code: Int(result)) }
    }

    nonisolated private static func createAssertion(_ type: String) throws -> IOPMAssertionID {
        var assertion: IOPMAssertionID = 0
        let result = IOPMAssertionCreateWithName(
            type as CFString, IOPMAssertionLevel(kIOPMAssertionLevelOn),
            "Console Stim" as CFString, &assertion)
        guard result == kIOReturnSuccess else {
            throw NSError(
                domain: "Stim", code: Int(result),
                userInfo: [NSLocalizedDescriptionKey: "Couldn’t keep your Mac awake"])
        }
        return assertion
    }
}

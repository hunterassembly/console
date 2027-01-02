import ConsoleKit
import Foundation

extension Stim: Utility {
    public var name: String { "Power" }
    public var icon: Icon { .batteryFull }

    public var cards: [Card] {
        [
            card(
                .zap, title: "Stim", detail: display.isOn ? "Display stays awake" : "Display can sleep", mode: .stim,
                elsewhere: displayElsewhere?.name),
            card(
                .lightning, title: "Stim+", detail: "Awake with lid closed", mode: .plus,
                elsewhere: sleepDisabledElsewhere ? "another app" : nil),
        ]
    }

    public var settings: [UtilitySetting] {
        [
            display.setting("Keep display awake", icon: .sun),
            countdown.setting("Menu bar countdown", icon: .menu),
            .value(
                "\(cutoff)%",
                edit: Action("Battery cutoff") { [self] in
                    if let value = SessionPrompt.number(
                        "Battery cutoff", unit: "percent", value: cutoff,
                        range: 1...100, action: "Save")
                    {
                        cutoff = value
                    }
                }),
        ]
    }

    public var isIdle: Bool { session == nil && !busy && !access.isWaiting }

    public var status: Status? {
        guard let session else { return nil }
        let time = countdown.isOn ? remaining : nil
        let label = (session.allowClosedLid ? "Stim+ is on" : "Stim is on") + (time.map { ", \($0) left" } ?? "")
        var result = Status(
            icon: session.allowClosedLid ? .lightning : .zap, label: label,
            tone: session.allowClosedLid ? .strong : .on)
        result.countdown = time
        return result
    }

    private static let minutes = 1...(7 * 24 * 60)
    private static let durations: [(String, Duration)] = [
        ("For 30 minutes", .seconds(30 * 60)), ("For 1 hour", .seconds(60 * 60)),
        ("For 2 hours", .seconds(2 * 60 * 60)), ("For 4 hours", .seconds(4 * 60 * 60)),
    ]

    private func options(_ mode: Mode) -> [Action] {
        var options = Self.durations.map { title, duration in
            Action(title) { [self] in Task { await select(mode, for: duration) } }
        }
        options.append(
            Action("Custom duration…") { [self] in
                guard
                    let minutes = SessionPrompt.number(
                        "Session length", unit: "minutes", value: 90,
                        range: Self.minutes, action: "Start")
                else { return }
                Task { await select(mode, for: .seconds(minutes * 60)) }
            })
        options.append(
            Action("Until downloads finish…") { [self] in
                guard let urls = SessionPrompt.destinations(), !urls.isEmpty else { return }
                Task { await select(mode, end: .transferComplete(urls)) }
            })
        options.append(
            Action("Until turned off") { [self] in
                if self.mode == mode || (self.mode == .plus && mode == .stim) {
                    keepOn()
                } else {
                    Task { await select(mode, end: .manual) }
                }
            })
        return options
    }

    public var notices: [Notice] {
        var notices = display.notices
        if access.isWaiting { notices.append(access.notice(then: turnOnPlus)) }
        if let holder = elsewhere.display, session?.keepDisplayAwake != true {
            notices.append(Notice("\(holder.name) is keeping the display awake"))
        } else if let holder = elsewhere.system, session == nil {
            notices.append(Notice("\(holder.name) is keeping your Mac awake"))
        }
        if sleepDisabledElsewhere {
            notices.append(Notice("Another app keeps your Mac awake with the lid closed"))
        }
        if let error { notices.append(Notice(error)) }
        return notices
    }

    /// Never put private destination paths into launch arguments or restart a bounded session as indefinite.
    public var resumption: String? {
        guard let session, !stopPending else { return nil }
        let name = session.allowClosedLid ? "plus" : "stim"
        switch session.end {
        case .manual: return name
        case .deadline(let end): return "\(name)@\(end.timeIntervalSince1970)"
        case .applicationExit(let id, _): return "\(name)@app:\(id)"
        case .transferComplete: return nil
        }
    }

    /// An update replaces the privileged helper, so only regular Stim can resume automatically.
    public func resume(_ value: String) {
        let parts = value.split(separator: "@", omittingEmptySubsequences: false)
        guard let name = parts.first, ["stim", "plus"].contains(name), parts.count <= 2 else { return }
        var end = AwakeSession.EndCondition.manual
        if parts.count == 2 {
            if parts[1].hasPrefix("app:") {
                let id = String(parts[1].dropFirst(4))
                guard let app = ApplicationWatch.choices.first(where: { $0.id == id }) else { return }
                end = .applicationExit(bundleID: id, name: app.name)
            } else {
                guard let time = TimeInterval(parts[1]), time.isFinite else { return }
                let date = Date(timeIntervalSince1970: time)
                guard date > .now, date.timeIntervalSinceNow <= Double(Self.minutes.upperBound * 60) else { return }
                end = .deadline(date)
            }
        }
        Task {
            await select(.stim, end: end)
            if name == "plus", mode == .stim { error = "Stim+ turned off to update. Switch it back on" }
        }
    }

    public func refresh() async { await readElsewhere() }
    public func panelDidOpen() { watchElsewhere() }
    public func panelDidClose() { stopWatchingElsewhere() }

    private var displayElsewhere: Elsewhere.Holder? { mode == .off && display.isOn ? elsewhere.display : nil }
    private var sleepDisabledElsewhere: Bool { mode != .plus && !restorationPending && elsewhere.sleepDisabled }

    private var sessionDetail: String? {
        if stopPending { return "Switch off to retry" }
        return switch session?.end {
        case .applicationExit(_, let name): "While \(name) runs"
        case .transferComplete: "Watching downloads"
        case .deadline: remaining.map { "\($0) left" }
        default: nil
        }
    }

    /// Only our own assertions can be released. A right-click can still start an independent session.
    private func card(_ icon: Icon, title: String, detail: String, mode: Mode, elsewhere: String?) -> Card {
        let own = self.mode == mode || (mode == .stim && self.mode == .plus)
        let waiting = mode == .plus && access.isWaiting
        var card = Card(
            icon: icon, title: title,
            detail: own ? (sessionDetail ?? detail) : elsewhere.map { "On by \($0)" } ?? detail,
            isOn: own || waiting || elsewhere != nil, isBusy: busy
        ) { [self] in
            if waiting { return cancelApproval() }
            guard own || elsewhere == nil else { return }
            Task { await select(own ? (mode == .plus ? .stim : .off) : mode) }
        }
        card.holder = own ? nil : elsewhere
        guard !stopPending else { return card }
        card.options = options(mode)
        card.optionGroup = (
            "While an app runs",
            { [self] in
                ApplicationWatch.choices.map { app in
                    Action(app.name) {
                        Task { await self.select(mode, end: .applicationExit(bundleID: app.id, name: app.name)) }
                    }
                }
            }
        )
        return card
    }
}

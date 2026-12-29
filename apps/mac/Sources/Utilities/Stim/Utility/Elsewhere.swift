import AppKit
import IOKit.pwr_mgt

/// What other apps are doing to keep this Mac awake, so Stim's cards show the Mac's real state rather than only
/// Console's own session. Read from the same power management records `pmset -g assertions` lists.
struct Elsewhere: Equatable, Sendable {
    /// Another process keeping the display awake, such as `caffeinate -d`, a video call or a playing video.
    var display: Holder?
    var system: Holder?
    /// Sleep turned off system-wide (`pmset disablesleep 1`) by something other than Stim+, so the Mac stays
    /// awake with the lid closed.
    var sleepDisabled = false

    struct Holder: Equatable, Sendable {
        let pid: pid_t
        let name: String
    }

    static func read() -> Elsewhere {
        let disabled = isSleepDisabled()
        var raw: Unmanaged<CFDictionary>?
        guard IOPMCopyAssertionsByProcess(&raw) == kIOReturnSuccess,
            let byProcess = raw?.takeRetainedValue() as? [NSNumber: [[String: Any]]]
        else { return Elsewhere(sleepDisabled: disabled) }
        var result = holders(in: byProcess, excluding: ProcessInfo.processInfo.processIdentifier, lookup: name)
        result.sleepDisabled = disabled
        return result
    }

    static func holders(
        in byProcess: [NSNumber: [[String: Any]]], excluding own: pid_t,
        lookup: (pid_t) -> String
    ) -> Elsewhere {
        var result = Elsewhere()
        for pid in byProcess.keys.sorted(by: { $0.int32Value < $1.int32Value }) where pid.int32Value != own {
            for assertion in byProcess[pid] ?? [] {
                guard let type = assertion[kIOPMAssertionTypeKey] as? String,
                    (assertion[kIOPMAssertionLevelKey] as? Int ?? kIOPMAssertionLevelOn) == kIOPMAssertionLevelOn
                else { continue }
                if displayTypes.contains(type), result.display == nil {
                    result.display = Holder(pid: pid.int32Value, name: lookup(pid.int32Value))
                } else if type == kIOPMAssertionTypePreventUserIdleSystemSleep, result.system == nil {
                    // powerd holds the system awake whenever the display is on, including while reading this card.
                    let name = lookup(pid.int32Value)
                    if name != "powerd" { result.system = Holder(pid: pid.int32Value, name: name) }
                }
            }
        }
        return result
    }

    private static let displayTypes: Set<String> = [
        kIOPMAssertionTypePreventUserIdleDisplaySleep, kIOPMAssertionTypeNoDisplaySleep,
    ]

    /// The power manager's own flag, the one `pmset -g` prints as SleepDisabled.
    static func isSleepDisabled() -> Bool {
        let root = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
        guard root != 0 else { return false }
        defer { IOObjectRelease(root) }
        let value = IORegistryEntryCreateCFProperty(root, "SleepDisabled" as CFString, kCFAllocatorDefault, 0)?
            .takeRetainedValue()
        return (value as? Bool) ?? false
    }

    private static func name(of pid: pid_t) -> String {
        if let app = NSRunningApplication(processIdentifier: pid)?.localizedName { return app }
        var buffer = [CChar](repeating: 0, count: 256)
        proc_name(pid, &buffer, UInt32(buffer.count))
        let name = String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
        return name.isEmpty ? "Another app" : name
    }
}

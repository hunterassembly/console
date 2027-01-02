import AppKit

/// Native dialogs keep editing available after the menu bar panel has closed.
@MainActor
enum SessionPrompt {
    static func number(_ title: String, unit: String, value: Int, range: ClosedRange<Int>, action: String) -> Int? {
        NSApp.activate()
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = "Enter \(range.lowerBound) to \(range.upperBound) \(unit)"
        alert.addButton(withTitle: action)
        alert.addButton(withTitle: "Cancel")
        let input = NSTextField(string: String(value))
        input.setAccessibilityLabel(title)
        input.placeholderString = String(range.upperBound)
        input.sizeToFit()
        input.frame.size.width = max(
            input.frame.width, NSTextField(labelWithString: alert.informativeText).fittingSize.width)
        alert.accessoryView = input
        alert.window.initialFirstResponder = input
        while alert.runModal() == .alertFirstButtonReturn {
            if let number = Int(input.stringValue.trimmingCharacters(in: .whitespaces)), range.contains(number) {
                return number
            }
            alert.informativeText = "Enter a whole number from \(range.lowerBound) to \(range.upperBound) \(unit)"
            input.selectText(nil)
        }
        return nil
    }

    static func destinations() -> [URL]? {
        NSApp.activate()
        let panel = NSOpenPanel()
        panel.message =
            "Choose downloads or folders. Stim ends after \(TransferWatch.idleSeconds) seconds without changes. "
            + "Selected .download, .crdownload & .part files must also be renamed or removed."
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.showsHiddenFiles = true
        panel.treatsFilePackagesAsDirectories = false
        panel.prompt = "Start"
        return panel.runModal() == .OK ? panel.urls : nil
    }
}

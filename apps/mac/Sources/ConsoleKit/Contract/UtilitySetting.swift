/// A utility's preferences, drawn alongside Console's in Settings.
public enum UtilitySetting {
    case toggle(Card)
    case value(String, edit: Action)
}

public extension Switch {
    @MainActor func setting(_ title: String, icon: Icon) -> UtilitySetting {
        .toggle(card(glyph: .icon(icon), title: title, detail: ""))
    }
}

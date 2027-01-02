import ConsoleKit
import SwiftUI

/// Settings a utility contributes to the panel, in the same rows as Console's own options.
struct UtilitySettings: View {
    let utility: any Utility

    var body: some View {
        let settings = utility.settings
        if !settings.isEmpty {
            PanelSection(title: utility.name, icon: utility.icon) {
                RowCard {
                    ForEach(settings.indices, id: \.self) { row in
                        if row > 0 { RowSeparator(icons: false) }
                        switch settings[row] {
                        case .toggle(let card): SwitchRow(card: card)
                        case .value(let value, let action):
                            RowButton(title: action.title, action: action.perform) { _ in
                                Text(value).font(Theme.Typeface.value).foregroundStyle(.secondary)
                                    .textTransition(value)
                            }
                        }
                    }
                }
            }
        }
    }
}

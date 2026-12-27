import SwiftUI
import StaveCore

/// A tab's sound as its row needs it: read inside the button, so a page that starts or stops playing redraws the button and not the list.
struct TabSoundControl {
    let sound: (UUID) -> TabSound
    let toggle: (UUID) -> Void
}

/// The speaker on a tab that plays sound or is muted; a click mutes the tab or lets it be heard. Nothing for a silent tab.
struct TabSoundButton: View {
    let control: TabSoundControl
    let tabID: UUID
    let title: String

    var body: some View {
        let sound = control.sound(tabID)
        if let symbol = sound.symbol {
            Button { control.toggle(tabID) } label: { Image(systemName: symbol).font(.caption).foregroundStyle(.secondary) }
                .buttonStyle(.borderless)
                .help(sound.actionTitle)
                .accessibilityLabel(sound.buttonLabel(title: title))
        }
    }
}

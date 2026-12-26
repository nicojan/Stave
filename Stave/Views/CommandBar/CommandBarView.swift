import SwiftUI
import StaveCore

/// The command bar: a 600 pt overlay, centred in the window, over a transparent layer that closes it when clicked. The view draws
/// `CommandBarModel` and forwards keys; it never reads the typed text itself.
struct CommandBarView: View {
    @Bindable var bar: CommandBarModel
    let activate: () -> Void
    let close: () -> Void

    @FocusState private var fieldFocused: Bool

    static let width: CGFloat = 600

    var body: some View {
        ZStack {
            Color.clear
                .contentShape(Rectangle())
                .onTapGesture(perform: close)
                .accessibilityHidden(true)
            VStack(spacing: 0) {
                field
                Divider()
                if bar.isChoosingEngine { enginePicker } else { results }
            }
            .frame(width: Self.width)
            // Opaque: over a white page in dark mode a material turns mid-grey, and the icons and second labels all but vanish.
            .background(Color(nsColor: .windowBackgroundColor), in: RoundedRectangle(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Color(nsColor: .separatorColor)))
            .shadow(color: .black.opacity(0.25), radius: 18, y: 8)
            .padding(.top, 80)
            .frame(maxHeight: .infinity, alignment: .top)
            .accessibilityElement(children: .contain)
            .accessibilityAddTraits(.isModal)
        }
        // For each bar, not only the first: ⌘L while a bar is open replaces it in place. Off first, because the flag can still read true
        // while something else holds the keyboard.
        .task(id: ObjectIdentifier(bar)) {
            fieldFocused = false
            await Task.yield()
            fieldFocused = true
        }
        .onExitCommand(perform: close)
    }

    private var field: some View {
        TextField(CommandBarText.placeholder, text: $bar.query)
            .textFieldStyle(.plain)
            .font(.title3)
            .padding(14)
            .focused($fieldFocused)
            .accessibilityLabel(CommandBarText.fieldLabel)
            .onSubmit(activate)
            .onKeyPress(.upArrow) { bar.moveSelection(by: -1); return .handled }
            .onKeyPress(.downArrow) { bar.moveSelection(by: 1); return .handled }
            .onKeyPress(.escape) { close(); return .handled }
    }

    @ViewBuilder
    private var results: some View {
        let rows = bar.rows
        if rows.isEmpty {
            Text(CommandBarText.noResults)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, minHeight: 60)
        } else {
            resultList(rows)
        }
    }

    private func resultList(_ rows: [CommandRow]) -> some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 2) {
                    ForEach(rows.indices, id: \.self) { index in
                        Button { bar.select(index: index); activate() } label: {
                            resultRow(rows[index])
                        }
                        .buttonStyle(.plain)
                        .background(index == bar.selectedIndex ? Color.accentColor.opacity(0.22) : .clear, in: RoundedRectangle(cornerRadius: 6))
                        .accessibilityLabel(rows[index].accessibilityLabel)
                        .accessibilityAddTraits(index == bar.selectedIndex ? .isSelected : [])
                        .id(index)
                    }
                }
                .padding(6)
            }
            .frame(maxHeight: 380)
            .fixedSize(horizontal: false, vertical: rows.count < 7)
            .onChange(of: bar.selectedIndex) { _, new in proxy.scrollTo(new) }
        }
        .accessibilityLabel(CommandBarText.resultsLabel)
    }

    private func resultRow(_ row: CommandRow) -> some View {
        HStack(spacing: 10) {
            Favicon(url: row.faviconURL, fetches: row.fetchesFavicon) { icon(row.icon) }.frame(width: 20).foregroundStyle(.secondary).accessibilityHidden(true)
            Text(row.title).lineLimit(1).truncationMode(.tail)
            Spacer(minLength: 8)
            if let secondary = row.secondary {
                Text(secondary).font(.callout).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
            }
        }
        .padding(.horizontal, 10).padding(.vertical, 6)
        .contentShape(Rectangle())
    }

    @ViewBuilder
    private func icon(_ icon: CommandRowIcon) -> some View {
        if let name = icon.symbolName {
            Image(systemName: NSImage(systemSymbolName: name, accessibilityDescription: nil) == nil ? WorkspaceIcon.fallbackSymbol : name)
        } else if case .workspace(.emoji(let emoji)) = icon {
            Text(emoji)
        }
    }

    private var enginePicker: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(CommandBarText.enginePickerTitle).font(.headline).padding(.horizontal, 10).padding(.top, 8)
            Text(CommandBarText.enginePickerHint).font(.callout).foregroundStyle(.secondary).padding(.horizontal, 10).padding(.bottom, 6)
            ForEach(Array(bar.engineChoices.enumerated()), id: \.offset) { index, engine in
                let isSelected = index == bar.engineIndex
                Button { bar.selectEngine(at: index); activate() } label: {
                    HStack {
                        Text(engine.displayName)
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, 10).padding(.vertical, 6)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .background(isSelected ? Color.accentColor.opacity(0.22) : .clear, in: RoundedRectangle(cornerRadius: 6))
                .accessibilityLabel(CommandBarText.engineRowLabel(engine))
                .accessibilityAddTraits(isSelected ? .isSelected : [])
            }
        }
        .padding(6)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(CommandBarText.enginePickerLabel)
    }
}

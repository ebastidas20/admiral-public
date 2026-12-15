import SwiftUI

/// A sheet's button bar, drawn by us: a hairline and Close at the trailing end, on the theme's
/// surface. The system's own bar (a `.cancellationAction` toolbar item) is painted by SwiftUI's
/// sheet host in its own gray, which no background modifier reaches — under Stealth it sat gray
/// beneath navy panes. Same height (65 pt) and place as that bar, and Esc still presses Close.
/// `-probeSheets` clicks it and checks its color against the pane above it.
struct SheetFooter: View {
    let identifier: String
    let action: () -> Void

    static let height: CGFloat = 65

    var body: some View {
        VStack(spacing: 0) {
            Divider()
            HStack {
                Spacer()
                Button("Close", action: action)
                    .keyboardShortcut(.cancelAction)
                    .controlSize(.large)
                    .accessibilityIdentifier(identifier)
            }
            .padding(.horizontal, 20)
            .frame(maxHeight: .infinity)
        }
        .frame(height: Self.height)
        .background(Theme.surface)
    }
}

extension View {
    /// Puts `SheetFooter` under this sheet's content.
    func sheetFooter(_ identifier: String, close: @escaping () -> Void) -> some View {
        VStack(spacing: 0) {
            self
            SheetFooter(identifier: identifier, action: close)
        }
        .background(Theme.surface)
    }
}

/// The list column's title row, shared by the Schedules and Settings sheets so the two can't drift.
struct SheetListHeader<Trailing: View>: View {
    let title: String
    @ViewBuilder let trailing: Trailing

    init(_ title: String, @ViewBuilder trailing: () -> Trailing) {
        self.title = title
        self.trailing = trailing()
    }

    var body: some View {
        HStack {
            Text(title).font(.system(size: 13, weight: .semibold)).foregroundStyle(Theme.primaryText)
            Spacer()
            trailing
        }
        .frame(height: 22)
        .padding(.horizontal, 14)
        .padding(.top, 14)
        .padding(.bottom, 10)
    }
}

extension SheetListHeader where Trailing == EmptyView {
    init(_ title: String) {
        self.init(title) { EmptyView() }
    }
}

/// A multi-line field drawn like the text fields around it, with a placeholder while empty.
struct FieldEditor: View {
    @Binding var text: String
    let placeholder: String
    var monospaced = false
    let height: CGFloat
    let identifier: String

    var body: some View {
        let font = Font.system(size: monospaced ? 11 : 12, design: monospaced ? .monospaced : .default)
        ZStack(alignment: .topLeading) {
            TextEditor(text: $text)
                .font(font)
                .scrollContentBackground(.hidden)
                .padding(.horizontal, 4)
                .padding(.vertical, 6)
                .accessibilityIdentifier(identifier)
            if text.isEmpty {
                Text(placeholder)
                    .font(font)
                    .foregroundStyle(Theme.secondaryText.opacity(0.75))
                    .padding(.horizontal, 9)
                    .padding(.vertical, 6)
                    .allowsHitTesting(false)
            }
        }
        .frame(height: height)
        .background(RoundedRectangle(cornerRadius: 6).fill(Theme.contentBackground))
        .overlay(RoundedRectangle(cornerRadius: 6).stroke(Theme.bubbleBorder))
    }
}

extension View {
    /// A sheet's card: the bubble fill plus a hairline, so it still reads in light mode, where
    /// that fill is nearly the sheet's own.
    func sheetCard() -> some View {
        background(Theme.bubbleBackground)
            .clipShape(RoundedRectangle(cornerRadius: 10))
            .overlay(RoundedRectangle(cornerRadius: 10).stroke(Theme.bubbleBorder))
    }
}

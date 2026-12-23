import AppKit
import DBDesign
import SwiftUI

/// The panel over the window with a field and what matches (WIN-5). Everything works from the keyboard.
struct PaletteView: View {
    @Bindable var palette: PaletteModel

    private static let rowHeight: CGFloat = 32, visibleRows = 10
    static let width: CGFloat = 560

    var body: some View {
        let items = palette.items
        VStack(spacing: 0) {
            HStack(spacing: Spacing.small) {
                Image(systemName: palette.mode == .everything ? "magnifyingglass" : "cylinder").font(.system(size: 16)).foregroundStyle(Palette.textSecondary).frame(width: 20).accessibilityHidden(true)
                PaletteField(text: $palette.query, prompt: palette.prompt, move: palette.move, submit: { palette.choose() }, cancel: palette.close)
            }
            .padding(.horizontal, Spacing.medium)
            .frame(height: 48)
            Hairline()
            if items.isEmpty {
                Text(palette.isLoading ? "Loading…" : "No matches").foregroundStyle(Palette.textSecondary).frame(maxWidth: .infinity).frame(height: 72)
            } else {
                list(items)
            }
        }
        .frame(width: Self.width)
        .background(Palette.surface, in: .rect(cornerRadius: 12))
        .overlay { RoundedRectangle(cornerRadius: 12).strokeBorder(Palette.separator) }
        .clipShape(.rect(cornerRadius: 12))
        .shadow(color: .black.opacity(0.28), radius: 24, y: 12)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(palette.mode == .everything ? "Open quickly" : "Switch database")
        .accessibilityAddTraits(.isModal)
        .onChange(of: palette.selection) { _, selection in
            // The focus stays in the field, so VoiceOver does not notice by itself.
            if items.indices.contains(selection) { AccessibilityNotification.Announcement("\(items[selection].title), \(items[selection].kind)").post() }
        }
    }

    private func list(_ items: [PaletteModel.Item]) -> some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                        PaletteRow(item: item, showsKind: palette.showsKinds, isSelected: index == palette.selection, height: Self.rowHeight) { palette.choose(item) }.id(index)
                    }
                }
                .padding(6)
            }
            .frame(height: CGFloat(min(items.count, Self.visibleRows)) * Self.rowHeight + 12)
            .onChange(of: palette.selection) { _, selection in proxy.scrollTo(selection) }
        }
    }
}

private struct PaletteRow: View {
    let item: PaletteModel.Item
    let showsKind: Bool
    let isSelected: Bool
    let height: CGFloat
    let choose: () -> Void

    var body: some View {
        Button(action: choose) {
            HStack(spacing: Spacing.small) {
                Image(systemName: item.symbol).font(.system(size: 13)).foregroundStyle(secondary).frame(width: 20).accessibilityHidden(true)
                Text(item.match?.highlighted(item.title) ?? AttributedString(item.title)).font(.system(size: 13)).truncationMode(.middle).layoutPriority(1)
                if let detail = item.detail { Text(detail).font(.system(size: 12)).foregroundStyle(secondary) }
                Spacer(minLength: Spacing.small)
                if item.isCurrent { Image(systemName: "checkmark").font(.system(size: 11, weight: .semibold)).foregroundStyle(secondary).accessibilityLabel("Current") }
                if showsKind { Text(item.kind).font(.system(size: 12)).foregroundStyle(secondary).fixedSize() }
            }
            .lineLimit(1)
            .foregroundStyle(isSelected ? AnyShapeStyle(.white) : AnyShapeStyle(Palette.text))
            .padding(.horizontal, 6)
            .frame(height: height)
            .background(isSelected ? AnyShapeStyle(Color(nsColor: .selectedContentBackgroundColor)) : AnyShapeStyle(.clear), in: .rect(cornerRadius: 6))
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private var secondary: AnyShapeStyle { isSelected ? AnyShapeStyle(.white.opacity(0.85)) : AnyShapeStyle(Palette.textSecondary) }
}

/// A large field without a border that takes the focus, and gives it back when it goes away.
private struct PaletteField: NSViewRepresentable {
    @Binding var text: String
    let prompt: String
    let move: (Int) -> Void
    let submit: () -> Void
    let cancel: () -> Void

    func makeNSView(context: Context) -> FocusBorrowingField {
        let field = FocusBorrowingField()
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.font = .systemFont(ofSize: 18)
        field.textColor = Palette.text.nsColor
        field.usesSingleLineMode = true
        field.cell?.isScrollable = true
        field.delegate = context.coordinator
        field.setContentHuggingPriority(.defaultLow, for: .horizontal)
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return field
    }

    func updateNSView(_ field: FocusBorrowingField, context: Context) {
        context.coordinator.parent = self
        if field.stringValue != text { field.stringValue = text }
        field.placeholderAttributedString = NSAttributedString(string: prompt, attributes: [.font: NSFont.systemFont(ofSize: 18), .foregroundColor: Palette.textSecondary.nsColor])
        // VoiceOver reads the cell and not the field.
        field.cell?.setAccessibilityLabel(prompt)
    }

    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }

    @MainActor
    final class Coordinator: NSObject, NSTextFieldDelegate {
        var parent: PaletteField
        init(parent: PaletteField) { self.parent = parent }

        func controlTextDidChange(_ notification: Notification) {
            if let field = notification.object as? NSTextField { parent.text = field.stringValue }
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
            switch selector {
            case #selector(NSResponder.moveUp): parent.move(-1)
            case #selector(NSResponder.moveDown): parent.move(1)
            case #selector(NSResponder.insertNewline): parent.submit()
            case #selector(NSResponder.cancelOperation): parent.cancel()
            // There is nothing else to go to.
            case #selector(NSResponder.insertTab), #selector(NSResponder.insertBacktab): break
            default: return false
            }
            return true
        }
    }
}

private final class FocusBorrowingField: NSTextField {
    private weak var lender: NSView?

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard let window else { return }
        let current = window.firstResponder
        // The text view of a field belongs to the window: the field is the one to go back to.
        lender = (current as? NSTextView)?.isFieldEditor == true ? (current as? NSTextView)?.delegate as? NSView : current as? NSView
        Task { [weak self] in if let self, let window = self.window { window.makeFirstResponder(self) } }
    }

    override func viewWillMove(toWindow new: NSWindow?) {
        super.viewWillMove(toWindow: new)
        guard new == nil, let lender else { return }
        // After the views have changed, and only if nobody else took the focus meanwhile, such as the editor of a new tab.
        Task { [weak lender] in
            guard let window = lender?.window, window.firstResponder === window || window.firstResponder == nil else { return }
            window.makeFirstResponder(lender)
        }
    }
}

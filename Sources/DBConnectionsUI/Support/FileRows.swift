import DBDesign
import SwiftUI
import UniformTypeIdentifiers

/// Opens the panel to choose files.
struct ChooseButton: View {
    var title = "Choose…"
    /// What it chooses, for VoiceOver.
    let label: String
    var allowsSeveral = false
    let action: ([URL]) -> Void
    @State private var isChoosing = false

    var body: some View {
        Button(title) { isChoosing = true }
            .accessibilityLabel("\(title.replacing("…", with: "")) \(label)")
            .fileImporter(isPresented: $isChoosing, allowedContentTypes: [.item], allowsMultipleSelection: allowsSeveral) { result in
                if case .success(let urls) = result, !urls.isEmpty { action(urls) }
            }
            .fileDialogBrowserOptions(.includeHiddenFiles)
    }
}

/// The path of a file, typed, chosen or dropped.
struct PathField: View {
    let label: String
    @Binding var path: String
    var prompt = ""
    let field: FormField
    var focus: FocusState<FormField?>.Binding
    /// What to do with a file, instead of writing its path.
    var choose: ((URL) -> Void)?

    var body: some View {
        HStack(spacing: Spacing.small) {
            RowTextField(label, text: $path, prompt: prompt).focused(focus, equals: field)
            ChooseButton(label: label) { take($0) }
        }
        .takingFiles(take)
    }

    private func take(_ urls: [URL]) {
        guard let url = urls.first else { return }
        if let choose { choose(url) } else { path = url.path(percentEncoded: false) }
    }
}

/// A file that was read. It shows what it is, and never what it has inside.
struct ChosenFile: View {
    let symbol: String
    let title: String
    let detail: String
    /// What it is, for VoiceOver.
    let label: String
    var allowsSeveral = false
    let replace: ([URL]) -> Void
    let remove: () -> Void

    var body: some View {
        HStack(spacing: Spacing.small) {
            Image(systemName: symbol).foregroundStyle(Palette.textSecondary).frame(width: 20).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 1) {
                Text(title).lineLimit(1).help(title)
                HintText(detail)
            }
            .accessibilityElement(children: .combine)
            Spacer(minLength: Spacing.small)
            ChooseButton(title: "Replace…", label: label, allowsSeveral: allowsSeveral, action: replace)
            Button("Remove", action: remove).accessibilityLabel("Remove \(label)")
        }
        .controlSize(.small)
        .padding(Spacing.small)
        .background(Palette.surfaceAlternate, in: .rect(cornerRadius: Metrics.cornerRadius))
        .takingFiles(replace)
    }
}

/// The place for a file that is still missing.
struct EmptyFile: View {
    let text: String
    /// What it is, for VoiceOver.
    let label: String
    let choose: ([URL]) -> Void

    var body: some View {
        HStack(spacing: Spacing.small) {
            Text(text).font(.system(size: 11)).foregroundStyle(Palette.textSecondary)
            Spacer(minLength: Spacing.small)
            ChooseButton(label: label, action: choose).controlSize(.small)
        }
        .padding(Spacing.small)
        .overlay { RoundedRectangle(cornerRadius: Metrics.cornerRadius).strokeBorder(Palette.outline, style: StrokeStyle(lineWidth: 1, dash: [4, 3])) }
        .takingFiles(choose)
    }
}

extension View {
    fileprivate func takingFiles(_ action: @escaping ([URL]) -> Void) -> some View {
        contentShape(.rect).dropDestination(for: URL.self) { urls, _ in
            let files = urls.filter(\.isFileURL)
            if !files.isEmpty { action(files) }
            return !files.isEmpty
        }
    }
}

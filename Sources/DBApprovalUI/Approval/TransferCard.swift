import DBDesign
import SwiftUI

/// The file of a dump or a restore, what it has, and how it is used (DMP-13).
struct TransferCard: View {
    private static let shortDigest = 16
    /// The last row is cut in half, so that it is clear that there are more.
    private static let listHeight: CGFloat = 126, shortListHeight: CGFloat = 54

    private let content: TransferContent
    @State private var showsWholePath: Bool
    @State private var showsWholeDigest: Bool

    init(content: TransferContent, showsEverything: Bool = false) {
        self.content = content
        (showsWholePath, showsWholeDigest) = (showsEverything, showsEverything)
    }

    var body: some View {
        ViewThatFits(in: .vertical) {
            card(listHeight: Self.listHeight)
            card(listHeight: Self.shortListHeight)
            ScrollView { card(listHeight: Self.shortListHeight) }.scrollIndicatorsFlash(onAppear: true).sayingWhenThereIsMore()
        }
        .background(Palette.surface)
        .clipShape(.rect(cornerRadius: Metrics.cornerRadius))
        .overlay { RoundedRectangle(cornerRadius: Metrics.cornerRadius).strokeBorder(Palette.separator) }
    }

    private func card(listHeight: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 6) {
                CardRow("File") {
                    LongValue(text: content.path.withFoldersInOrder, name: "path", isWhole: $showsWholePath)
                    if content.hasTemporaryName {
                        Text("“\(TransferContent.partialSuffix)” goes away when the dump is complete.").font(.system(size: 11)).foregroundStyle(Palette.textSecondary)
                    }
                }
                if let size = content.size { CardRow("Size") { Text(size.fileSizeText) } }
                if let sha256 = content.sha256 {
                    CardRow("SHA-256") { LongValue(text: sha256, short: "\(sha256.prefix(Self.shortDigest))…", name: "hash", isWhole: $showsWholeDigest) }
                }
                ForEach(content.facts, id: \.label) { fact in CardRow(fact.label) { Text(fact.value).lineLimit(2).truncationMode(.middle).help(fact.value) } }
                CardRow("Contents") { Text(content.contents) }
            }
            .padding(Spacing.medium)
            if !content.objects.isEmpty {
                Divider()
                NameList(names: content.objects, maximumHeight: listHeight)
            }
        }
        .font(.system(size: 12))
        .foregroundStyle(Palette.text)
    }
}

/// Of the longest one, “SHA-256”.
private let labelWidth: CGFloat = 60

private struct CardRow<Value: View>: View {
    private let label: String
    private let value: Value

    init(_ label: String, @ViewBuilder value: () -> Value) {
        self.label = label
        self.value = value()
    }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: Spacing.medium) {
            Text(label).foregroundStyle(Palette.textSecondary).frame(width: labelWidth, alignment: .leading)
            VStack(alignment: .leading, spacing: 2) { value }.frame(maxWidth: .infinity, alignment: .leading)
        }
        .accessibilityElement(children: .combine)
    }
}

/// Text in one line, cut in the middle if it does not fit, with a way to read all of it.
private struct LongValue: View {
    let text: String
    /// What to show at first, instead of cutting it by its width.
    var short: String?
    /// Completes “Show the whole …”.
    let name: String
    @Binding var isWhole: Bool

    var body: some View {
        if isWhole {
            let ascender = Typography.data.ascender
            HStack(alignment: .firstTextBaseline, spacing: Spacing.small) {
                ScrollView { Text(text).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading) }
                    .scrollBounceBehavior(.basedOnSize)
                    .scrollIndicatorsFlash(onAppear: true)
                    .frame(maxHeight: 76)
                    .fixedSize(horizontal: false, vertical: true)
                    // Of its first line, and not of its last one.
                    .alignmentGuide(.firstTextBaseline) { _ in ascender }
                button("Show less", hint: "Show less of the \(name)")
            }
            .font(Typography.dataFont)
        } else {
            ViewThatFits(in: .horizontal) {
                if short == nil { Text(text).fixedSize() }
                HStack(alignment: .firstTextBaseline, spacing: Spacing.small) {
                    Text(short ?? text).truncationMode(.middle).help(text).accessibilityLabel(text)
                    Spacer(minLength: 0)
                    button("Show all", hint: "Show the whole \(name)")
                }
            }
            .lineLimit(1)
            .font(Typography.dataFont)
        }
    }

    private func button(_ title: String, hint: String) -> some View {
        Button(title) { isWhole.toggle() }
            .controlSize(.small)
            .font(.system(size: 11))
            .fixedSize()
            .help(hint)
            .accessibilityLabel(hint)
    }
}

/// Names that a requester or a file gave.
private struct NameList: View {
    private static let rowHeight: CGFloat = 18

    let names: [String]
    let maximumHeight: CGFloat

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                ForEach(names.indices, id: \.self) { index in
                    let name = names[index].revealedName
                    Text(name).lineLimit(1).truncationMode(.middle).help(name).frame(height: Self.rowHeight)
                }
            }
            .font(Typography.dataFont)
            // Under the value of “Contents”, which says how many there are.
            .padding(.leading, labelWidth + 2 * Spacing.medium)
            .padding(.trailing, Spacing.medium)
            .padding(.vertical, Spacing.small)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .scrollBounceBehavior(.basedOnSize)
        .scrollIndicatorsFlash(onAppear: true)
        .frame(height: min(CGFloat(names.count) * Self.rowHeight + 2 * Spacing.small, maximumHeight))
        .background(Palette.surfaceAlternate)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Names of what it has")
    }
}

import DBCore
import DBDesign
import SwiftUI

/// The numbers that decide if a query is worth it, side by side and before the notes.
struct CostCard: View {
    let content: CostContent
    /// There is only room for one row, and then the name of the project may be cut.
    let isCrowded: Bool

    var body: some View {
        ViewThatFits(in: .horizontal) {
            row.fixedSize()
            if isCrowded { row } else { rows }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, Spacing.medium)
        .padding(.vertical, 10)
        .background(Palette.surface, in: .rect(cornerRadius: Metrics.cornerRadius))
        .overlay { RoundedRectangle(cornerRadius: Metrics.cornerRadius).strokeBorder(Palette.separator) }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(content.spoken)
    }

    private var row: some View {
        HStack(alignment: .top, spacing: Spacing.large) {
            amount.fixedSize()
            price.fixedSize()
            payer
            region.fixedSize()
        }
    }

    /// The user has to know who pays, and the name of a project can be longer than what the others leave.
    private var rows: some View {
        Grid(alignment: .topLeading, horizontalSpacing: Spacing.large, verticalSpacing: 10) {
            GridRow { amount; price }
            GridRow { payer; region.fixedSize() }
        }
    }

    private var amount: some View { fact("Reads", content.amount) }
    private var price: some View { fact("On-demand price", content.price, isWarning: content.isPriceUnknown) }
    private var payer: some View { fact("Billed to", content.payer ?? "Unknown") }
    private var region: some View { fact("Region", content.region ?? "Unknown") }

    private func fact(_ label: String, _ value: String, isWarning: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label).font(.system(size: 11)).foregroundStyle(Palette.textSecondary)
            HStack(alignment: .firstTextBaseline, spacing: Spacing.xSmall) {
                if isWarning { Image(systemName: Tone.warning.symbol).font(.system(size: 11, weight: .semibold)).foregroundStyle(Palette.warning) }
                Text(value).font(.system(size: 13, weight: .semibold)).foregroundStyle(isWarning ? Palette.warning : Palette.text)
            }
        }
        .lineLimit(1)
        .truncationMode(.middle)
        .help(value)
    }
}

/// Who makes sure that nothing changes (D14). The words say it, and the symbol only helps to find it.
struct GuaranteeNote: View {
    let title: String
    let guarantee: ReadOnlyGuarantee
    let showsReason: Bool

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Image(systemName: guarantee.isByServer ? "checkmark.shield" : "shield").foregroundStyle(guarantee.isByServer ? Palette.success : Palette.textSecondary).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 1) {
                Text(title).fontWeight(.semibold).foregroundStyle(Palette.text)
                if showsReason { Text(guarantee.reason).foregroundStyle(Palette.textSecondary).fixedSize(horizontal: false, vertical: true) }
            }
        }
        .font(.system(size: 11))
        .help(guarantee.reason)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(title). \(guarantee.reason)")
    }
}

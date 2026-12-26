import SwiftUI
import GiroCrabCore

// Tag filter of the booking list (#228, part 3): a header button that opens a
// popover (iPhone: a sheet, #3876) to tick tags, with bookings and sum per tag under the list's other
// filters (period, accounts, category, status, search).

/// Header button of the tag filter; the popover hangs on the filter row
/// (`BalanceHeaderView.filterRow`), outside its `ViewThatFits`.
struct TagFilterButton: View {
    @Environment(AppModel.self) private var model
    /// The button's frame in the filter row (`rowSpace`), where the popover anchors.
    var frameChanged: (CGRect) -> Void = { _ in }
    static let rowSpace = "filterRow"

    var body: some View {
        Button { model.showTagFilter.toggle() } label: {
            // as large as the period, status and account menus beside it: menus stay at the
            // system size (TextSize.swift), so the pill does not follow the text size setting
            Label(model.tagFilterTitle, systemImage: model.tagFilter.isActive ? "tag.fill" : "tag")
                .font(.app(.body))
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
        }
        .buttonStyle(.borderless)
        .foregroundStyle(model.tagFilter.isActive ? .white : Theme.text) // on the pill's accent fill
        .fixedSize()
        .help("Nach Tags filtern")
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .named(Self.rowSpace)) } action: { frameChanged($0) }
    }
}

/// Tick tags (several = bookings carrying all of them) or „Ohne Tag“. Each row shows what
/// ticking it alone would list: its bookings and their sum under the other filters.
struct TagFilterPopover: View {
    @Environment(AppModel.self) private var model
    @Environment(\.textScale) private var textScale
    #if os(iOS)
    @Environment(\.dynamicTypeSize) private var typeSize
    #endif
    /// nil while loading (or when the vault is locked).
    @State private var totals: [Int64?: TagTotal]?

    var body: some View {
        #if os(macOS)
        content
            .padding(12)
            .frame(width: 340 * textScale)
            .task(id: model.totalsVersion) { await loadTotals() }
        #else
        // everything scrolls together, so large text never squeezes the tag list
        ScrollView { content.padding(16) }
            .scrollBounceBehavior(.basedOnSize)
            // count and reset stay in view below a long list (large text: they scroll along)
            .safeAreaInset(edge: .bottom, spacing: 0) {
                if !typeSize.isAccessibilitySize {
                    VStack(spacing: 0) {
                        Divider()
                        footer.frame(minHeight: 44).padding(.horizontal, 16)
                    }
                    .background(.bar)
                }
            }
            // iPad: the popover's width; iPhone: as wide as the sheet
            .frame(minWidth: 300, idealWidth: 340, maxWidth: .infinity)
            // large text: the explanation alone fills half a screen
            .presentationDetents(typeSize.isAccessibilitySize ? [.large] : [.medium, .large])
            .presentationDragIndicator(.visible)
            .task(id: model.totalsVersion) { await loadTotals() }
        #endif
    }

    /// On opening, and again when a sync changes the bookings while the choice is open.
    private func loadTotals() async {
        let loaded = await model.loadTagTotals()
        if !Task.isCancelled { totals = loaded }
    }

    private var content: some View {
        VStack(alignment: .leading, spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Nach Tags filtern").appFont(.headline)
                Text("Mehrere Tags: nur Buchungen, die alle tragen. Anzahl und Summe gelten für den Zeitraum und die übrigen Filter der Liste.")
                    .appFont(.caption)
                    .foregroundStyle(Theme.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Divider()
            #if os(macOS)
            ScrollView { tagRows }
                .frame(maxHeight: 300 * textScale)
                .fixedSize(horizontal: false, vertical: true)
            #else
            tagRows
            #endif
            Divider()
            row(checked: model.tagFilter.untagged, total: totals?[nil]) {
                Image(systemName: "tag.slash").imageScale(.small).foregroundStyle(Theme.secondary)
                    .frame(minWidth: 16 * textScale)
                Text("Ohne Tag").appFont(.body)
            } toggle: {
                model.toggleUntaggedFilter()
            }
            #if os(macOS)
            Divider()
            footer
            #else
            if typeSize.isAccessibilitySize { Divider(); footer }
            #endif
        }
    }

    private var footer: some View {
        HStack {
            if model.tagFilter.isActive {
                Text("Angezeigt: \(model.bookingCountLabel) Buchungen")
                    .appFont(.caption)
                    .foregroundStyle(Theme.secondary)
            }
            Spacer()
            Button("Zurücksetzen") { model.clearTagFilter() }
                .disabled(!model.tagFilter.isActive)
        }
    }

    private var tagRows: some View {
        VStack(alignment: .leading, spacing: 2) {
            ForEach(model.tags, id: \.id) { tag in
                row(checked: model.tagFilter.tagIDs.contains(tag.id), total: totals?[tag.id]) {
                    Circle()
                        .fill(tag.colorHex.isEmpty ? Theme.secondary : Color(hex: tag.colorHex))
                        .frame(width: 8, height: 8)
                        .frame(width: 16 * textScale)
                    Text(tag.name).appFont(.body).lineLimit(stacksFigures ? nil : 1).truncationMode(.tail).sensitive(.tagNames)
                } toggle: {
                    model.toggleTagFilter(tag.id)
                }
            }
        }
    }

    /// Accessibility text sizes: bookings and sum under the tag's name instead of beside it.
    private var stacksFigures: Bool {
        #if os(iOS)
        typeSize.isAccessibilitySize
        #else
        false
        #endif
    }

    /// One tickable line: box, label, bookings and sum.
    private func row<Label: View>(checked: Bool, total: TagTotal?,
                                  @ViewBuilder label: () -> Label,
                                  toggle: @escaping () -> Void) -> some View {
        Button(action: toggle) {
            HStack(spacing: 8) {
                Image(systemName: checked ? "checkmark.square.fill" : "square")
                    .foregroundStyle(checked ? Theme.accent : Theme.secondary)
                if stacksFigures {
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 8) { label() }
                        figures(total)
                    }
                    Spacer(minLength: 0)
                } else {
                    label()
                    Spacer(minLength: 12)
                    figures(total)
                }
            }
            #if os(macOS)
            .padding(.vertical, 3)
            #else
            .padding(.vertical, stacksFigures ? 6 : 0)
            .frame(minHeight: 44) // touch target
            #endif
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(checked ? .isSelected : [])
    }

    private func figures(_ total: TagTotal?) -> some View {
        VStack(alignment: stacksFigures ? .leading : .trailing, spacing: 2) {
            mainFigures(total)
            if let total, !total.otherCurrencies.isEmpty {
                let extra = total.otherCurrencies.map { Money.format($0.cents, currency: $0.currency) }.joined(separator: " · ")
                Text("Zusätzlich: \(extra)")
                    .appFont(.caption, monospacedDigit: true)
                    .foregroundStyle(Theme.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .sensitive(.amounts)
            }
        }
    }

    @ViewBuilder
    private func mainFigures(_ total: TagTotal?) -> some View {
        if totals == nil {
            ProgressView().controlSize(.mini)
        } else {
            let count = total?.bookingCount ?? 0
            let number = Text(count, format: .number)
                .appFont(.callout, monospacedDigit: true)
                .foregroundStyle(count == 0 ? Theme.tertiary : Theme.secondary)
            let sum = Text(total.map { Money.format($0.sumCents) } ?? "–")
                .appFont(.callout, monospacedDigit: true)
                .foregroundStyle(count == 0 ? Theme.tertiary : Theme.text)
            if stacksFigures {
                // a long sum gets its own line; one wider than the sheet shrinks to fit, a number never wraps
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 10) {
                        number
                        sum.sensitive(.amounts)
                    }
                    .fixedSize()
                    VStack(alignment: .leading, spacing: 2) {
                        number
                        sum.lineLimit(1).minimumScaleFactor(0.6).sensitive(.amounts)
                    }
                }
            } else {
                HStack(spacing: 10) {
                    number
                    sum.frame(minWidth: 90 * textScale, alignment: .trailing).sensitive(.amounts)
                }
                .fixedSize()
            }
        }
    }
}

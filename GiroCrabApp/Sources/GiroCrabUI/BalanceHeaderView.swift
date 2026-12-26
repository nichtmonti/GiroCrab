import SwiftUI
import Charts
import GiroCrabCore

/// Right-click / long-press menu on the header's account info: copies bank details,
/// IBAN or balance as plain text.
struct AccountCopyMenu: View {
    let account: Account

    var body: some View {
        // From the Bundesbank BLZ list (German IBANs only); looked up once per menu.
        let bic = bicForIban(iban: account.iban)
        Section("In Zwischenablage kopieren") {
            if !account.iban.isEmpty {
                Button("Bankverbindung") { copyToPasteboard(bankDetails(bic: bic)) }
                Button("IBAN") { copyToPasteboard(account.iban) }
            }
            if let bic {
                Button("BIC") { copyToPasteboard(bic) }
            }
            Button("Kontostand") { copyToPasteboard(Money.clipboard(account.balanceCents)) }
        }
    }

    func bankDetails(bic: String?) -> String {
        let bank: String
        switch (bic, account.bankName.isEmpty) {
        case (let b?, false): bank = "BIC: \(b) (\(account.bankName))"
        case (let b?, true): bank = "BIC: \(b)"
        case (nil, false): bank = "Bank: \(account.bankName)"
        case (nil, true): bank = ""
        }
        return [
            account.owner.isEmpty ? "" : "Name: \(account.owner)",
            "IBAN: \(formatIBAN(account.iban))",
            bank,
        ].filter { !$0.isEmpty }.joined(separator: "\n")
    }
}

/// Header card of the stream: title, balance, calm balance chart and the
/// monthly KPIs (consumption is always shown without investments).
/// The chart follows „Diagramm anzeigen“, the KPIs follow „Auswertungen anzeigen“;
/// folding the chart keeps its controls (GitHub #1760).
/// The account holder shown under the bank/IBAN line; nil when empty (#606).
func accountHolderLine(_ a: Account) -> String? {
    let owner = a.owner.trimmingCharacters(in: .whitespacesAndNewlines)
    return owner.isEmpty ? nil : owner
}

/// One line for the folded account header: "bank · IBAN" and the account's own note, whose line
/// breaks become spaces (GitHub #1621). Shared by the cash header and the holdings header.
enum CompactAccountLine {
    static func text(subtitle: String, note: String) -> String {
        let flat = note.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }.joined(separator: " ")
        return [subtitle, flat].filter { !$0.isEmpty }.joined(separator: " · ")
    }
}

enum BookingHeaderCopyAccess {
    static func accountForMenu(_ account: Account?, unlocked: Bool, redaction: ReportRedaction) -> Account? {
        // The menu can copy bank details and balances.
        guard unlocked, redaction.allowsWholeBookingCopy else { return nil }
        return account
    }
}

struct CardAvailability: Equatable {
    let available: Int64
    let limit: Int64?
    let isEstimated: Bool

    /// Used credit including authorizations, only from an issuer's availability.
    var used: Int64? {
        guard !isEstimated, let limit else { return nil }
        let (value, overflow) = limit.subtractingReportingOverflow(available)
        return overflow ? nil : value
    }

    /// Optional display value, never the booked balance. Both issuer values must be known.
    static func usedForDisplay(enabled: Bool, connector: ConnectorKind?, available: Int64?, limit: Int64?) -> Int64? {
        guard enabled, connector == .amazonVisa || connector == .advanzia, let available else { return nil }
        return CardAvailability(available: available, limit: limit, balance: 0)?.used
    }

    init?(available: Int64?, limit: Int64?, balance: Int64) {
        self.limit = limit
        if let available {
            self.available = available
            self.isEstimated = false
        } else if let limit {
            self.available = max(0, limit + balance)
            self.isEstimated = true
        } else {
            return nil
        }
    }
}

struct StreamHeaderCard: View {
    /// The band, the notes and diagram below it, the filter row and the figures (`BookingBand.swift`).
    enum Part { case band, diagram, filters, figureRow }
    var part: Part
    @Environment(AppModel.self) var model
    @Environment(\.textScale) private var textScale
    @Environment(\.chartAreaHeight) private var chartAreaHeight
    @Environment(\.chartAreaFits) var chartAreaFits
    @Environment(\.reportRedaction) var redaction
    #if os(iOS)
    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    #endif
    #if os(macOS)
    @State private var hoveredHeaderButton: HeaderHoverHint?
    #endif
    @State private var showDocuments = false
    @AppStorage("showAccountAnalytics") private var showAnalytics: Bool = false
    /// Where the tag button sits in the filter row: the tag popover points at it (#228).
    @State private var tagButtonFrame: CGRect = .zero
    @State private var showAmountFilter = false
    /// Days behind the bars of a folder of only depots (`DepotChartDayCount`); nil elsewhere.
    @State var depotChartDays: Int?
    @AppStorage(ViewLayout.statisticsKey) var showStatistics: Bool = true
    @AppStorage(ViewLayout.compactHeaderKey) var diagramHidden = false
    @AppStorage(ViewLayout.lastFetchKey) private var showLastFetch: Bool = false
    @AppStorage(ViewLayout.headerBankNameKey) private var showBankName = true
    @AppStorage(ViewLayout.headerAccountIdentifierKey) private var showAccountIdentifier = true
    @AppStorage(ViewLayout.headerAccountHolderKey) private var showAccountHolder = true
    @AppStorage(ViewLayout.headerAccountNoteKey) private var showAccountNote = true
    @AppStorage(ViewLayout.usedCreditAccountsKey) private var usedCreditAccounts = ""
    var usedCreditIDs: Set<Int64> { UsedCreditDisplay.ids(usedCreditAccounts) }
    #if os(macOS)
    @AppStorage(ViewLayout.headerCardAvailabilityKey) private var showCardAvailability = true
    @AppStorage(ViewLayout.headerCardAvailabilityPlacementKey) private var cardPlacement = CardAvailabilityPlacement.trailing

    var creditPlacement: CardAvailabilityPlacement? {
        showCardAvailability ? cardPlacement : nil
    }
    #endif
    @AppStorage(BalanceChartStyle.defaultsKey) private var chartStyle: BalanceChartStyle = .line
    @AppStorage(BalanceBarUnit.defaultsKey) private var barUnit: BalanceBarUnit = .automatic

    var account: Account? {
        if case .account(let id) = model.shownSelection { return model.account(for: id) }
        return nil
    }

    private func accountIdentifier(_ account: Account) -> String {
        if !account.iban.isEmpty { return formatIBAN(account.iban) }
        #if os(macOS)
        return account.accountNumber
        #else
        return ""
        #endif
    }

    private enum AccountDetail: Hashable {
        case bank, identifier, holder, fetch, offline, note
    }

    func accountIdentityLine(_ account: Account) -> some View {
        let fetch = showLastFetch && !redaction.contains(.personal)
            ? model.lastFetchText(for: account, absolute: true) : nil
        let details: [(id: AccountDetail, text: String)] = [
            (.bank, showBankName ? account.bankName : ""),
            (.identifier, showAccountIdentifier ? accountIdentifier(account) : ""),
            (.holder, showAccountHolder ? accountHolderLine(account) ?? "" : ""),
            (.fetch, fetch?.text ?? ""),
            (.offline, model.isOffline(account.id) ? OfflineAccountOptions.subtitle(account) : ""),
            (.note, showAccountNote
                ? CompactAccountLine.text(subtitle: "", note: model.accountNote(for: account.id)) : ""),
        ].filter { !$0.text.isEmpty }

        return BookingHeaderDetailsLayout(spacing: 8) {
            ForEach(details, id: \.id) { detail in
                HStack(spacing: 8) {
                    if detail.id != details.first?.id { accountInfoDivider }
                    switch detail.id {
                    case .bank, .identifier:
                        accountCopyTarget(account) { accountInfoText(detail.text) }
                    case .fetch:
                        Label {
                            Text(detail.text)
                        } icon: {
                            Image(systemName: "clock")
                        }
                        .appFont(.caption, monospacedDigit: true)
                        .accessibilityLabel("Letzter Abruf")
                        .accessibilityValue(Text(detail.text))
                        .help(fetch?.help ?? String(localized: "Noch nie abgerufen"))
                    case .holder, .offline, .note:
                        accountInfoText(detail.text)
                    }
                }
            }
        }
        .appFont(.caption)
        .foregroundStyle(BandText.secondary)
        .lineLimit(1)
        .clipped()
        .contentShape(Rectangle())
    }

    @ViewBuilder
    private func accountCopyTarget<Content: View>(_ account: Account?, @ViewBuilder content: () -> Content) -> some View {
        if let account = BookingHeaderCopyAccess.accountForMenu(account, unlocked: model.isUnlocked, redaction: redaction) {
            content().contextMenu { AccountCopyMenu(account: account) }
        } else {
            content()
        }
    }

    private var accountInfoDivider: some View {
        Divider().frame(height: 12 * textScale).accessibilityHidden(true)
    }

    private var headerSeparator: some View {
        Divider().frame(height: 20 * textScale).accessibilityHidden(true)
    }
    private func accountInfoText(_ text: String) -> some View {
        Text(text)
            .sensitive()
            .appFont(.caption)
            .foregroundStyle(BandText.secondary)
            .lineLimit(1)
            .help(redaction.masking(text))
    }

    @ViewBuilder
    var accountTitle: some View {
        let title = Text(model.bookingBandTitle)
            .sensitive(account == nil ? .labels : .personal)
            .foregroundStyle(Theme.text)
            .contentShape(Rectangle())
        accountCopyTarget(account) { title }
    }

    /// „Alle Konten“ (#2560): what „Verfügbar“ counts (tooltip of its amount and label); empty elsewhere.
    /// Points to the total below only while that row is shown.
    var availableHelp: String {
        switch model.shownSelection {
        case .allAccounts, .none:
            let counted = String(localized: "„Verfügbar“ zählt Giro-, Tagesgeld-, Karten-, Zahlungsdienst- und Bargeldkonten sowie eingerechnete Bestellkonten – ohne Festgeld, Bausparen, Depots und Kredite.")
            guard model.displayHeaderOverallTotal(showUsedCredit: usedCreditIDs) != nil else { return counted }
            return counted + " " + String(localized: "Die Summe aller Konten steht darunter.")
        default: return ""
        }
    }

    var body: some View {
        switch part {
        case .band: band
        case .diagram:
            VStack(alignment: .leading, spacing: ViewLayout.sectionSpacing) {
                details
                diagram
                loanProgress
                savingsInterest
            }
        case .filters:
            filterRow.flatSection(vertical: 8)
                .background(Theme.accent.opacity(0.1))
                .accessibilityIdentifier("bookings.filters")
        case .figureRow: figureRow
        }
    }

    var isCategory: Bool {
        if case .category = model.shownSelection { return true }
        return false
    }

    private var usesLargerBalanceAxes: Bool {
        #if os(iOS)
        dynamicTypeSize.isAccessibilitySize && chartStyle != .pie && !isCategory
        #else
        false
        #endif
    }

    private var headerChartHeight: CGFloat { chartAreaHeight }

    /// The days the balance bars are built from: a folder of only depots draws its value days
    /// (`DepotGroupChart`), everything else the balance history. Nil while a depot folder draws no
    /// bars yet (loading, error): the menu then says only „Auto“, not a width nobody sees.
    static func barDayCount(depotFolder: Bool, historyCount: Int, depotDays: Int?) -> Int? {
        depotFolder ? depotDays : historyCount
    }

    private var barDayCount: Int? {
        Self.barDayCount(depotFolder: DepotGroupChart.depotIDs(model) != nil, historyCount: model.history.count,
                         depotDays: depotChartDays)
    }

    /// Bar width next to the chart type: category sums (line or bars), balance bars.
    @ViewBuilder
    var chartUnitMenu: some View {
        if chartStyle != .pie {
            if isCategory {
                BarUnitMenu(selection: Binding(get: { model.effectiveCategoryBarUnit },
                                               set: { model.categoryBarUnit = $0; model.reloadCategoryHistory() }),
                            units: BalanceBarUnit.categoryCases)
            } else if chartStyle == .bars {
                BarUnitMenu(selection: $barUnit, units: BalanceBarUnit.balanceCases,
                            resolved: barUnit == .automatic ? barDayCount.map { barUnit.resolved(dayCount: $0) } : nil)
            }
        }
    }

    /// Chart of the header in the chosen type (#634); a category's sums, else the balance history.
    @ViewBuilder
    var headerChart: some View {
        if let depots = DepotGroupChart.depotIDs(model) {
            // only securities depots: their value history, not the flat balance walked back from bookings
            DepotGroupChart(ids: depots)
                .frame(height: headerChartHeight)
        } else if chartStyle == .pie {
            Group {
                if case .category(let id) = model.shownSelection {
                    HeaderPieChart(
                        slices: HeaderPieSlices.fold(HeaderPieSlices.subcategories(of: id, in: model.categories), limit: HeaderPieSlices.limit),
                        emptyText: "Keine Buchungen im Zeitraum"
                    ) { slice in
                        if let sub = Int64(slice) { model.sidebarSelection = .category(sub) }
                    }
                } else {
                    AccountExpensePie()
                }
            }
            .contextMenu { ChartStyleInlinePicker() }
            .frame(height: headerChartHeight)
        } else if case .category = model.shownSelection {
            CategorySumChart(sums: model.categoryHistory, style: chartStyle)
                .frame(height: headerChartHeight)
        } else {
            BalanceChart(points: model.displayHistory(showUsedCredit: usedCreditIDs), currency: model.historyCurrency, usesLargerAxisLabels: usesLargerBalanceAxes,
                         preferredChartHeight: headerChartHeight) { model.jumpToDay($0) }
        }
    }

    /// The tiles belong to the selection: no stale sums while it loads or after its load failed.
    private func kpiValue(_ cents: Int64) -> String {
        model.selectionFiguresMissing ? "–" : Money.format(cents, currency: model.balanceCurrency)
    }

    #if os(iOS)
    var kpis: some View {
        let consumption = Text("Konsum \(kpiValue(-model.consumptionThisMonth))")
            .foregroundStyle(Theme.outflow).sensitive(.amounts)
        let income = Text("Einnahmen \(kpiValue(model.incomeThisMonth))")
            .foregroundStyle(BandText.inflow).sensitive(.amounts)
        return ViewThatFits(in: .horizontal) {
            HStack(spacing: 10) {
                consumption
                income
                Spacer(minLength: 0)
            }
            .lineLimit(1)
            VStack(alignment: .leading, spacing: 4) {
                consumption
                income
            }
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .appFont(.caption, weight: .medium, monospacedDigit: true)
    }
    #else
    var kpis: some View {
        ViewThatFits(in: .horizontal) {
            // Text ×1.3: straight to 2×2, four columns would cut titles and amounts.
            if textScale < 1.25 {
            HStack(spacing: 0) {
                consumptionKPI()
                kpiDivider
                investmentKPI()
                kpiDivider
                incomeKPI()
                kpiDivider
                fixedCostsKPI()
                kpiDivider
                freeKPI()
            }
            }
            Grid(alignment: .leading, horizontalSpacing: 0, verticalSpacing: 4) {
                GridRow {
                    consumptionKPI()
                    investmentKPI()
                }
                GridRow {
                    incomeKPI()
                    fixedCostsKPI()
                }
                GridRow {
                    freeKPI()
                }
            }
            VStack(spacing: 4) {
                consumptionKPI(keepsAmountsVisible: false)
                investmentKPI(keepsAmountsVisible: false)
                incomeKPI(keepsAmountsVisible: false)
                fixedCostsKPI(keepsAmountsVisible: false)
                freeKPI(keepsAmountsVisible: false)
            }
        }
        .frame(maxWidth: .infinity)
        .fixedSize(horizontal: false, vertical: true)
    }

    /// "Zusätzlich" line of a tile: its value in the currencies other than EUR (#1049); none while loading.
    private func kpiExtra(_ pick: (CurrencyFlow) -> Int64) -> String? {
        model.selectionFiguresMissing ? nil : model.otherCurrencyText(pick)
    }

    private func consumptionKPI(keepsAmountsVisible: Bool = true) -> some View {
        KPI(title: "Konsumausgaben", subtitle: LocalizedStringKey(model.periodSubtitle), value: kpiValue(-model.consumptionThisMonth), tint: Theme.outflow,
            extra: kpiExtra { -$0.consumptionCents }, keepsAmountsVisible: keepsAmountsVisible)
    }

    private func investmentKPI(keepsAmountsVisible: Bool = true) -> some View {
        KPI(title: "Investiert", subtitle: "Sparpläne & Investitionen", value: kpiValue(model.investedThisMonth), tint: Theme.invest,
            extra: kpiExtra { $0.investedCents }, keepsAmountsVisible: keepsAmountsVisible)
    }

    private func incomeKPI(keepsAmountsVisible: Bool = true) -> some View {
        KPI(title: "Einnahmen", subtitle: LocalizedStringKey(model.periodSubtitle), value: kpiValue(model.incomeThisMonth), tint: Theme.inflow,
            extra: kpiExtra { $0.incomeCents }, keepsAmountsVisible: keepsAmountsVisible)
    }

    /// Income less consumption and investments; other currencies only in their own „Zusätzlich“ line (#569).
    private func freeKPI(keepsAmountsVisible: Bool = true) -> some View {
        let cents = model.freeThisMonth
        return KPI(title: "Frei verfügbar", subtitle: LocalizedStringKey(model.periodSubtitle),
                   value: model.selectionFiguresMissing ? "–" : Money.signed(cents, currency: model.balanceCurrency),
                   tint: cents >= 0 ? Theme.inflow : Theme.outflow,
                   extra: kpiExtra { FreeCash.cents(income: $0.incomeCents, consumption: $0.consumptionCents, invested: $0.investedCents) },
                   keepsAmountsVisible: keepsAmountsVisible)
            .help("Einnahmen abzüglich Konsumausgaben und Investitionen im Zeitraum")
    }

    /// Hairline between the flat KPI columns (instead of a bordered tile each).
    private var kpiDivider: some View {
        Divider()
            .frame(height: 30)
            .padding(.vertical, 4)
    }

    /// Recurring expenses still due this month (GitHub #35); opens the overview.
    @ViewBuilder
    private func fixedCostsKPI(keepsAmountsVisible: Bool = true) -> some View {
        let open = model.recurringMonth?.items.filter { !$0.booked && $0.amountCents < 0 }.count ?? 0
        // like the other tiles: none of the previous selection's figures while loading or after a failed load
        let missing = model.selectionFiguresMissing
        Button { model.showRecurringSheet = true } label: {
            KPI(title: "Fixkosten offen", subtitle: missing ? "Diesen Monat" : "Diesen Monat · \(open) offen",
                value: missing ? "–" : Money.format(-(model.recurringMonth?.openExpenseCents ?? 0), currency: model.balanceCurrency), tint: Theme.outflow,
                disclosure: true, keepsAmountsVisible: keepsAmountsVisible)
        }
        .buttonStyle(.plain)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .help("Wiederkehrende Buchungen anzeigen")
        .accessibilityHint("Öffnet die Übersicht der wiederkehrenden Buchungen")
    }

    #endif

    @ViewBuilder
    private var filterRow: some View {
        @Bindable var model = model
        // Never let the fixed-size filter controls widen the header card: they scroll when the
        // row is too narrow, the count stays at its end. Always the scroll view, no `ViewThatFits`:
        // the split view measures the column at width 0 on every frame of a sidebar animation or
        // window resize, and `ViewThatFits` then built a scrolling copy of the controls (menus,
        // pop-up buttons) and dropped it again in the layout right after (#1131).
        HStack(spacing: 12) {
            ScrollView(.horizontal, showsIndicators: false) {
                filterControls.fixedSize(horizontal: true, vertical: false)
            }
            .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
            #if os(macOS)
            .coordinateSpace(.named(HeaderHoverHint.space))
            .overlay(alignment: .topLeading) {
                if let hoveredHeaderButton {
                    headerHoverHint(hoveredHeaderButton)
                }
            }
            #endif
            bookingCount
        }
        .appFont(.caption)
        .foregroundStyle(BandText.secondary)
        .coordinateSpace(.named(TagFilterButton.rowSpace))
        .capturablePopover(isPresented: $model.showCustomPeriod, arrowEdge: .bottom) {
            CustomPeriodForm()
        }
        // anchored on the tag button, so its arrow points there and not at the row's middle
        // (iPhone: a sheet)
        .capturablePopover(isPresented: $model.showTagFilter,
                           attachmentAnchor: tagButtonFrame.isEmpty ? .rect(.bounds) : .rect(.rect(tagButtonFrame)),
                           arrowEdge: .bottom) {
            TagFilterPopover()
        }
    }

    #if os(macOS)
    private func headerHoverHint(_ hint: HeaderHoverHint) -> some View {
        GeometryReader { proxy in
            let width = proxy.size.width
            let inset = min(66 * textScale, width / 2)
            if hint.x >= 0, hint.x <= width, width > 0 {
                Text(verbatim: hint.title)
                    .appFont(.caption)
                    .lineLimit(1)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .foregroundStyle(Theme.text)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 5))
                    .overlay { RoundedRectangle(cornerRadius: 5).strokeBorder(Theme.border) }
                    .position(x: min(max(hint.x, inset), width - inset), y: -14 * textScale)
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
    #endif

    /// The period menu (also above Sachwerte charts).
    private var periodMenu: some View { PeriodMenuButton().filterPill(active: model.period == .custom) }

    /// Category views: only the bookings of the chosen accounts (GitHub #406).
    private var categoryAccountMenu: some View {
        Menu {
            Toggle("Alle Konten", isOn: Binding(
                get: { model.categoryAccountIDs.isEmpty },
                set: { _ in model.categoryAccountFilter = [] }
            ))
            let groups = model.accountFilterGroups
            if groups.count > 1 {
                // Grouped like the sidebar (#357): a group's entry chooses all its accounts at once.
                ForEach(groups) { group in
                    Divider()
                    Toggle(isOn: Binding(
                        get: { model.isCategoryGroupChosen(group) },
                        set: { _ in model.toggleCategoryGroup(group) }
                    )) {
                        Label(group.name, systemImage: group.symbol)
                    }
                    ForEach(group.accounts, id: \.id) { categoryAccountToggle($0) }
                }
            } else {
                Divider()
                ForEach(model.accountFilterCandidates, id: \.id) { categoryAccountToggle($0) }
            }
        } label: {
            // with exactly one account chosen the title is its name
            Label(model.categoryAccountIDs.count == 1 ? redaction.masking(model.categoryAccountFilterTitle) : model.categoryAccountFilterTitle,
                  systemImage: model.categoryAccountIDs.isEmpty ? "building.columns" : "building.columns.fill")
                .lineLimit(1).fixedSize(horizontal: true, vertical: false)
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .filterPill(active: !model.categoryAccountIDs.isEmpty)
        .help("Nur Buchungen ausgewählter Konten anzeigen")
    }

    /// One account of the account menu.
    private func categoryAccountToggle(_ a: Account) -> some View {
        Toggle(isOn: Binding(
            get: { model.categoryAccountIDs.contains(a.id) },
            set: { _ in model.toggleCategoryAccount(a.id) }
        )) {
            Text(verbatim: redaction.masking(a.bankName.isEmpty || a.name.localizedCaseInsensitiveContains(a.bankName) ? a.name : "\(a.name) · \(a.bankName)"))
        }
    }

    /// Left of the period menu (#1469): in the category views the pin that binds the filters to this category (without
    /// it they are the global ones of all categories); in „Alle Konten“, groups, banks and accounts the switch that
    /// applies the account's filters to the sidebar's sums.
    @ViewBuilder
    private var categorySumsControl: some View {
        if model.showsCategorySumsPin {
            sumsToggle(isOn: model.shownCategoryPinned, symbol: "pin", filledSymbol: "pin.fill",
                       label: "Filter an diese Kategorie binden",
                       help: model.shownCategoryPinned
                           ? "Die Filter gehören nur zu dieser Kategorie und bleiben erhalten. Zum Lösen klicken: Dann gelten die Filter der Hauptkategorie, sonst die aller Kategorien."
                           : "Filter an diese Kategorie binden: Sie gelten hier, für ihre Summe in der Seitenleiste und für ihre Unterkategorien, bis eine selbst gebunden wird. Ohne Stecknadel gelten die Filter der Hauptkategorie, sonst die aller Kategorien.") {
                model.toggleCategoryPin()
            }
        } else if model.showsCategorySumsSwitch {
            sumsToggle(isOn: model.categorySumsFollowAccountFilter, symbol: "sidebar.left", filledSymbol: "sidebar.left",
                       label: "Filter auch in den Kategorien anwenden",
                       help: "Status, Buchungsart, Betrag, Tags, Konten und Zeitraum gelten auch für die Summen in der Seitenleiste") {
                model.categorySumsFollowAccountFilter.toggle()
            }
        }
    }

    /// The button at the size of the filter labels.
    private func sumsToggle(isOn: Bool, symbol: String, filledSymbol: String, label: LocalizedStringKey,
                            help: LocalizedStringKey, action: @escaping () -> Void) -> some View {
        HStack(spacing: 12) {
            Button(action: action) {
                Image(systemName: isOn ? filledSymbol : symbol)
                    .appFont(.body)
            }
            .buttonStyle(.borderless)
            .foregroundStyle(isOn ? Color.accentColor : Theme.secondary)
            .accessibilityLabel(label)
            .accessibilityAddTraits(isOn ? .isSelected : [])
            #if os(macOS)
            .accessibilityHint(Text(help))
            .modifier(HeaderHoverHelp(title: String(localized: "Kategoriesummen"), hint: $hoveredHeaderButton))
            #else
            .help(help)
            #endif
            #if os(iOS)
            Divider().frame(height: 20)
            #endif
        }
    }

    /// Amount range (#357): the pill opens the popover and shows the range while one is set;
    /// the cross next to it resets it with one click.
    @ViewBuilder
    private var amountFilterPill: some View {
        let filter = model.amountFilter
        HStack(spacing: 4) {
            // Looks like the account menu next to it: body size, primary colour, chevron.
            Button { showAmountFilter = true } label: {
                HStack(spacing: 4) {
                    if filter.isActive {
                        Label(filter.title, systemImage: "eurosign.circle.fill")
                            .sensitive(.amounts)
                    } else {
                        Label(filter.title, systemImage: "eurosign.circle")
                    }
                    Image(systemName: "chevron.down").font(.system(size: 9, weight: .semibold))
                }
                // system size like the menu pills beside it (menus do not follow the text size setting)
                .font(.app(.body))
                .foregroundStyle(Theme.text)
                .lineLimit(1).fixedSize(horizontal: true, vertical: false)
            }
            .buttonStyle(.plain)
            .help("Nach Betrag filtern")
            // On the pill itself, so the arrow points at it (not at the middle of the row).
            .capturablePopover(isPresented: $showAmountFilter, arrowEdge: .bottom) {
                AmountFilterForm(isPresented: $showAmountFilter)
            }
            if filter.isActive {
                Button { model.interactiveAmountFilter = AmountFilter() } label: {
                    Image(systemName: "xmark.circle.fill")
                }
                .buttonStyle(.borderless)
                .help("Betragsfilter zurücksetzen")
                .accessibilityLabel("Betragsfilter zurücksetzen")
            }
        }
        .fixedSize()
        .filterPill(active: filter.isActive)
    }

    #if os(iOS)
    /// The natural-language reading of the typed search phrase (`AppModel.naturalSearch`): what the
    /// list really searches, so the field itself keeps what the user typed. × searches literally.
    @ViewBuilder
    private var naturalSearchChip: some View {
        if let natural = model.naturalSearch {
            HStack(spacing: 4) {
                Image(systemName: "sparkle.magnifyingglass")
                if natural.keyword.isEmpty {
                    Text("Natürliche Suche")
                } else {
                    Text("Suche:")
                    Text(natural.keyword).sensitive()
                }
                Button { model.searchLiterally() } label: {
                    Image(systemName: "xmark.circle.fill")
                }
                .buttonStyle(.borderless)
                .help("Wörtlich nach dem eingegebenen Text suchen")
                .accessibilityLabel("Wörtlich suchen")
            }
            .appFont(.body)
            .foregroundStyle(Theme.text)
            .lineLimit(1)
            .fixedSize()
        }
    }
    #endif

    /// One-click filters (Golden Gate, #1866): the „Ohne Kategorie“ list and the status filter „Neu“.
    @ViewBuilder
    private var uncategorizedPill: some View {
        // like the sidebar: with a booking filter on there is no „Ohne Kategorie“ list
        if model.scope == .all {
            let active = model.sidebarSelection == .uncategorized
            Button { model.toggleUncategorizedPill() } label: {
                HStack(spacing: 3) {
                    Text(model.uncategorizedLabel).sensitive(.categoryNames)
                    if let count = model.uncategorizedPillCount { Text(verbatim: "(\(count))") }
                }
                // system size like the filter pills beside it (same height as the pills with an icon)
                .font(.app(.body).weight(active ? .semibold : .medium))
                .lineLimit(1).fixedSize()
            }
            .buttonStyle(.plain)
            .filterPill(active: active, amber: true)
            .help(active ? "Zurück zur vorherigen Ansicht" : "Nur Buchungen ohne Kategorie zeigen")
        }
    }

    private var uncheckedPill: some View {
        let unchecked = model.statusFilter == .new
        return Button { model.toggleUncheckedPill() } label: {
            #if os(macOS)
            let title: LocalizedStringKey = "Ungeprüft"
            #else
            let title: LocalizedStringKey = "Nur ungeprüfte"
            #endif
            Text(title)
                .font(.app(.body).weight(unchecked ? .semibold : .medium))
                .lineLimit(1).fixedSize()
        }
        .buttonStyle(.plain)
        .filterPill(active: unchecked)
        .help("Nur ungeprüfte Buchungen zeigen")
    }

    private var filterControls: some View {
        HStack(spacing: 12) {
            #if os(macOS)
            ForEach(BookingHeaderLayoutStore.shared.layout.visibleRows, id: \.self) { row in
                switch row {
                case .item(let item): filterControl(item)
                case .separator: headerSeparator
                }
            }
            #else
            ForEach(BookingHeaderLayout.Item.allCases, id: \.self) { filterControl($0) }
            #endif
        }
    }

    @ViewBuilder
    private func filterControl(_ item: BookingHeaderLayout.Item) -> some View {
        switch item {
        case .categorySums: categorySumsControl
        case .period: periodMenu
        case .filters: bookingFilterMenu
        case .tags:
            if model.showsTagFilter {
                TagFilterButton { tagButtonFrame = $0 }
                    .filterPill(active: model.tagFilter.isActive)
            }
        case .accounts:
            if model.showsAccountFilter && model.accountFilterCandidates.count > 1 { categoryAccountMenu }
        case .amount: amountFilterPill
        case .uncategorized: uncategorizedPill
        case .unchecked: uncheckedPill
        #if os(iOS)
        case .search: naturalSearchChip
        case .reset: resetFiltersButton
        #endif
        #if os(macOS)
        case .refreshAccount:
            headerIconButton("Aktualisieren", symbol: "arrow.clockwise") { model.requestSelectedAccountSync() }
                .disabled(model.selectedAccountForSync == nil)
        #endif
        case .documents: documentsButton
        case .analytics: analyticsButton
        }
    }

    @ViewBuilder
    private var bookingFilterMenu: some View {
        @Bindable var model = model
        // One filter menu keeps the row narrow.
        Menu {
            // Inline pickers show no title in a menu: name each group with a section header.
            Section("Status") {
                Picker("Status", selection: $model.interactiveStatusFilter) {
                    ForEach(StatusFilter.allCases) { Text($0.title).tag($0) }
                }
                .pickerStyle(.inline)
                .labelsHidden()
            }
            Section("Buchungsart") {
                Picker("Buchungsart", selection: $model.interactiveDirectionFilter) {
                    ForEach(BookingDirection.ordered) { Text($0.title).tag($0) }
                }
                .pickerStyle(.inline)
                .labelsHidden()
            }
            if model.showsSubcategoryFilter {
                Section {
                    Toggle("Unterkategorien einbeziehen", isOn: $model.interactiveIncludeSubcategories)
                }
            }
        } label: {
            #if os(iOS)
            if sizeClass == .compact {
                // icon only: the period menu label takes most of the width
                Image(systemName: model.filterSymbol)
                    .accessibilityLabel(model.filterTitle)
            } else {
                Label(model.filterTitle, systemImage: model.filterSymbol)
                    .lineLimit(1).fixedSize(horizontal: true, vertical: false)
            }
            #else
            Label {
                if model.statusFilter == .all && model.directionFilter == .all {
                    Text("Filter")
                } else {
                    Text(model.filterTitle)
                }
            } icon: {
                Image(systemName: model.filterSymbol)
            }
            .lineLimit(1).fixedSize(horizontal: true, vertical: false)
            #endif
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .filterPill(active: model.statusFilter != .all || model.directionFilter != .all || (model.showsSubcategoryFilter && !model.includeSubcategories))
        .help("Buchungen filtern")
    }

    #if os(iOS)
    @ViewBuilder
    private var resetFiltersButton: some View {
        if model.hasActiveListFilters {
            // all list filters at once (#840); the period is a view choice and stays
            Button { model.resetListFilters(inBackground: true) } label: {
                Label("Filter zurücksetzen", systemImage: "xmark.circle")
                    .labelStyle(.iconOnly)
            }
            .buttonStyle(.borderless)
            .help("Alle Buchungsfilter zurücksetzen")
        }
    }
    #endif

    #if os(macOS)
    private func headerIconButton(_ title: LocalizedStringResource, symbol: String, active: Bool = false,
                                  action: @escaping () -> Void) -> some View {
        Button {
            hoveredHeaderButton = nil
            action()
        } label: {
            Label { Text(title) } icon: { Image(systemName: symbol) }
                .labelStyle(.iconOnly)
                .appFont(.title3)
                .frame(minWidth: 18 * textScale, minHeight: 18 * textScale)
                .filterPill(active: active)
        }
        .buttonStyle(.plain)
        .modifier(HeaderHoverHelp(title: String(localized: title), hint: $hoveredHeaderButton))
    }
    #endif

    @ViewBuilder
    private var documentsButton: some View {
        if let a = account {
            #if os(macOS)
            headerIconButton("Dokumente", symbol: "doc.text") { showDocuments = true }
                .capturableSheet(isPresented: $showDocuments) { AccountDocumentsSheet(account: a) }
            #else
            Button { showDocuments = true } label: {
                Label("Dokumente", systemImage: "doc.text")
                    .lineLimit(1).fixedSize(horizontal: true, vertical: false)
                    .labelStyle(.iconOnly)
            }
            .buttonStyle(.borderless)
            .capturableSheet(isPresented: $showDocuments) { AccountDocumentsSheet(account: a) }
            #endif
        }
    }

    @ViewBuilder
    private var analyticsButton: some View {
        if showStatistics, !model.showsOverview, !model.isOrderSelection, model.scope != .investments, !model.allAccounts.isEmpty {
            #if os(macOS)
            headerIconButton("Analyse", symbol: "chart.bar.xaxis", active: showAnalytics, action: toggleAnalytics)
            #else
            Button(action: toggleAnalytics) {
                Label("Analysen", systemImage: "chart.bar.xaxis")
                    .lineLimit(1).fixedSize(horizontal: true, vertical: false)
                    .labelStyle(.iconOnly)
            }
            .buttonStyle(.borderless)
            .foregroundStyle(showAnalytics ? Color.accentColor : Theme.secondary)
            .help("Cashflow und Budgets für dieses Konto ein-/ausblenden")
            #endif
        }
    }

    private func toggleAnalytics() {
        withAnimation(Motion.animation(.easeInOut(duration: 0.25))) { showAnalytics.toggle() }
    }

    @ViewBuilder
    private var bookingCount: some View {
        #if os(iOS)
        if sizeClass != .compact {
            Text("\(model.bookingCountLabel) Buchungen")
                .appFont(.caption)
                .foregroundStyle(BandText.secondary)
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
        }
        #else
        Text("\(model.bookingCountLabel) Buchungen")
            .appFont(.caption)
            .foregroundStyle(BandText.secondary)
            .lineLimit(1)
            .fixedSize(horizontal: true, vertical: false)
        #endif
    }
}

/// Keep complete account details that fit, starting at the left. A divider belongs to the detail after it.
struct BookingHeaderDetailsLayout: Layout {
    let spacing: CGFloat

    func visibleCount(widths: [CGFloat], availableWidth: CGFloat) -> Int {
        var usedWidth: CGFloat = 0
        for (index, width) in widths.enumerated() {
            usedWidth += (index == 0 ? 0 : spacing) + width
            if usedWidth > availableWidth { return index }
        }
        return widths.count
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let sizes = subviews.map { $0.sizeThatFits(.unspecified) }
        let count = visibleCount(widths: sizes.map(\.width), availableWidth: proposal.width ?? .infinity)
        let visible = sizes.prefix(count)
        let width = visible.reduce(0) { $0 + $1.width } + CGFloat(max(0, count - 1)) * spacing
        return CGSize(width: width, height: visible.map(\.height).max() ?? 0)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let widths = subviews.map { $0.sizeThatFits(.unspecified).width }
        // The layout is clipped. Park the hidden details beyond the clipping edge.
        let count = visibleCount(widths: widths, availableWidth: bounds.width)
        var x = bounds.minX
        for (index, subview) in subviews.enumerated() {
            let origin = index < count ? x : bounds.maxX + 1
            subview.place(at: CGPoint(x: origin, y: bounds.midY), anchor: .leading, proposal: .unspecified)
            x += widths[index] + spacing
        }
    }
}

#if os(macOS)
private struct HeaderHoverHint {
    static let space = "booking-header-hover"
    let title: String
    let x: CGFloat
}

/// Draw the hint outside the horizontal scroll view so it can extend above the buttons.
private struct HeaderHoverHelp: ViewModifier {
    let title: String
    @Binding var hint: HeaderHoverHint?

    func body(content: Content) -> some View {
        content
            .onContinuousHover(coordinateSpace: .named(HeaderHoverHint.space)) { phase in
                switch phase {
                case .active(let position):
                    if hint?.title != title { hint = HeaderHoverHint(title: title, x: position.x) }
                case .ended:
                    clearHint()
                }
            }
            .onDisappear(perform: clearHint)
    }

    private func clearHint() {
        if hint?.title == title { hint = nil }
    }
}
#endif

/// A filter control of the header row as a pill (Golden Gate): a quiet grey rounded tile, filled
/// with the accent colour and drawn in white while the filter narrows the list.
/// The amber variant marks „Ohne Kategorie“: amber text on an amber tint, solid amber with dark text while active.
private struct FilterPill: ViewModifier {
    let active: Bool
    var amber = false

    private static let amberFill = Color(red: 245 / 255, green: 158 / 255, blue: 11 / 255)

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: 6, style: .continuous)
        let text: Color = amber ? (active ? Color(red: 2 / 255, green: 6 / 255, blue: 23 / 255) : Theme.warning)
            : (active ? .white : Theme.text)
        let fill: Color = amber ? Self.amberFill.opacity(active ? 1 : 0.18)
            : (active ? Theme.accent : Color(red: 128 / 255, green: 136 / 255, blue: 150 / 255).opacity(0.16))
        content
            .padding(.horizontal, 8)
            #if os(iOS)
            .mobileTouchTarget()
            #else
            .padding(.vertical, 2)
            #endif
            .tint(active || amber ? text : nil)
            .foregroundStyle(text)
            .background(shape.fill(fill))
            .contentShape(shape)
            .accessibilityAddTraits(active ? .isSelected : [])
    }
}

private extension View {
    func filterPill(active: Bool, amber: Bool = false) -> some View { modifier(FilterPill(active: active, amber: amber)) }
}

/// The period menu of the stream header and the depot view. A depot has no pay cycle, so it hides
/// "since last salary" there and names the period it really uses.
struct PeriodMenuButton: View {
    @Environment(AppModel.self) private var model
    var forDepot = false
    /// Next to the chart's period chips (`ChartPeriodChips`): only the calendar while a chip names the period.
    var iconOnly = false

    var body: some View {
        @Bindable var model = model
        Menu {
            // sections as in the usual period menus (#382), each an inline picker on the same selection
            ForEach(Array(Period.menu().enumerated()), id: \.offset) { _, section in
                Picker("Zeitraum", selection: $model.interactivePeriod) {
                    ForEach(section.filter { !(forDepot && $0 == .sinceSalary) }) { Text($0.title).tag($0) }
                }
                .pickerStyle(.inline)
                Divider()
            }
            // A Toggle gives the native menu checkmark while the custom range is active;
            // choosing it always opens the date dialog.
            Toggle(isOn: Binding(get: { model.period == .custom }, set: { _ in model.showCustomPeriod = true })) {
                if model.period == .custom {
                    Text("Benutzerdefiniert: \(model.periodTitle) …")
                } else {
                    Text("Benutzerdefiniert …")
                }
            }
        } label: {
            // Single period control (GitHub #102): the menu is the only selector,
            // so it always shows the active range.
            let title = forDepot ? model.depotPeriodTitle : model.shownPeriod.title
            Group {
                if iconOnly {
                    Image(systemName: "calendar").accessibilityLabel(Text("Weitere Zeiträume, aktuell: \(title)"))
                } else {
                    Label(title, systemImage: "calendar").lineLimit(1)
                }
            }
            #if os(iOS)
            .mobileTouchTarget()
            #endif
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
    }
}

/// „Frei verfügbar“ in the header KPIs: income less consumption and investments, all three
/// positive sums of one currency (`SelectionFlow` / `CurrencyFlow`).
enum FreeCash {
    static func cents(income: Int64, consumption: Int64, invested: Int64) -> Int64 {
        income - consumption - invested
    }
}

struct KPI: View {
    let title: LocalizedStringKey
    let subtitle: LocalizedStringKey
    let value: String
    let tint: Color
    /// Tile opens a detail view: shows a chevron next to the title.
    var disclosure = false
    var subtitleIsSensitive = false
    /// Amounts in currencies other than EUR, which `value` leaves out (#1049).
    var extra: String?
    /// In the booking header, let the row reflow to make space for the amount.
    var keepsAmountsVisible = false

    var body: some View {
        // Title and amount sit at a fixed distance and the title keeps to one line, so the
        // amounts of all tiles line up (HIG: align elements, consistent spacing).
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 3) {
                Text(title).appFont(.caption, weight: .medium).foregroundStyle(BandText.secondary)
                    .lineLimit(1)
                    // header: its full width counts, so `ViewThatFits` reflows instead of cutting it
                    .fixedSize(horizontal: keepsAmountsVisible, vertical: false)
                if disclosure {
                    Image(systemName: "chevron.right")
                        .appFont(.caption2, weight: .bold).imageScale(.small)
                        .foregroundStyle(BandText.tertiary)
                        .accessibilityHidden(true)
                }
            }
            Text(value).appFont(.title3, weight: .semibold, monospacedDigit: true).foregroundStyle(tint)
                .lineLimit(1).minimumScaleFactor(0.75)
                .fixedSize(horizontal: keepsAmountsVisible, vertical: false)
                .sensitive(.amounts)
            if let extra {
                Text("Zusätzlich: \(extra)")
                    .appFont(.caption2, monospacedDigit: true).foregroundStyle(BandText.secondary)
                    .lineLimit(keepsAmountsVisible ? nil : 1)
                    .fixedSize(horizontal: false, vertical: keepsAmountsVisible)
                    .sensitive(.amounts)
                    .help("Weitere Währungen werden nicht umgerechnet und nicht in die Summe einbezogen.")
            }
            Spacer(minLength: 2)
            Text(subtitle).appFont(.caption2).foregroundStyle(BandText.tertiary)
                .lineLimit(2)
                .sensitive(subtitleIsSensitive ? [.personal, .amounts] : [])
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }
}

struct BalanceChart: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    /// On the list's slate header band the balance is drawn in white, like chalk on a board.
    @Environment(\.onHeaderBand) private var onBand
    @Environment(\.headerBandFill) private var bandFill
    private var ink: Color { onBand ? .white : chartColors?.ink ?? Theme.accent }
    @Environment(\.chartColors) private var chartColors
    let points: [DailyBalance]
    /// Currency of the points (the header chart: `AppModel.historyCurrency`).
    var currency = "EUR"
    var usesLargerAxisLabels = false
    var preferredChartHeight: CGFloat? = nil
    /// Click on a day (jump to its bookings or pin a reference date).
    var onSelect: ((Date) -> Void)? = nil
    /// Click callback receiving the represented date range `(start, last)` (same day in line mode,
    /// full bucket span in bar mode). Takes precedence over `onSelect` when set.
    var onSelectRange: ((Date, Date) -> Void)? = nil
    /// Optional pinned reference date (ISO `YYYY-MM-DD`, e.g. Wealth Stichtag).
    var selectedDate: String? = nil
    /// Custom VoiceOver hint/action labels when selecting a date does something other than jumping to bookings.
    var selectAccessibilityHint: String? = nil
    var selectAccessibilityAction: LocalizedStringKey = "Buchungen dieses Tages zeigen"
    /// Optional callback invoked when Esc is pressed on the focused chart while no hover readout is active.
    var onEscape: (() -> Void)? = nil
    /// Day or bar under the mouse pointer. Only the overlay and the accessibility value read it,
    /// each in a view of its own: a hover step redraws the marker without re-running `body`,
    /// where Charts re-evaluates every mark (up to ~1800 on long histories, every frame).
    @State private var hover = Hover()
    @AppStorage(BalanceChartStyle.defaultsKey) private var style: BalanceChartStyle = .line
    @AppStorage(BalanceBarUnit.defaultsKey) private var barUnit: BalanceBarUnit = .automatic

    /// Width of the chart: the x-axis spaces its labels by it (no overlapping years). A reference,
    /// so a new width is no state change: a sidebar animation or window resize changes it every
    /// frame, and each body run makes Charts rebuild the chart.
    @State private var chartWidth = ChartWidth()
    /// Label spacing at the last width: the only state the width changes, so the body runs
    /// again only when the labels move.
    @State private var xStride = 0
    /// Height of the chart: the y-axis keeps its labels apart by it (large text in a small chart).
    @State private var chartHeight: CGFloat = 0

    private final class ChartWidth {
        var value: CGFloat = 600
    }

    @Observable fileprivate final class Hover {
        /// Day under the mouse pointer (hover readout: date + balance).
        var point: Point?
        /// Bar under the mouse pointer (bar style: month/day + average balance).
        var bar: BalanceBucket?
    }

    /// A point of `AreaPlot`/`LinePlot`. `floor` is the area's lower edge, the same in every
    /// point: the plots take only key paths.
    private struct PlotPoint {
        let date: Date
        let euros: Double
        let floor: Double
    }

    fileprivate struct Point: Identifiable, Equatable {
        let id: Int
        let date: Date
        let cents: Int64
        var euros: Double { Double(cents) / 100 } // display only; data stays in cents
    }

    /// The chart's first render compiles Metal shaders (gradient + mask, ~1 s on a cold start),
    /// so it is mounted one run-loop tick + a short delay after the list and cards are shown.
    /// Only the first time: a chart rebuilt later (e.g. depot -> giro) shows at once.
    @State private var mounted = BalanceChart.shadersWarm
    @MainActor private static var shadersWarm = false

    var body: some View {
        Group {
            if showsReadoutAbovePlot {
                VStack(alignment: .leading, spacing: 4) {
                    ObservationScope { readoutAbovePlot }
                        .accessibilityHidden(true)
                    plotContent
                }
            } else {
                plotContent
            }
        }
        .task {
            guard !mounted else { return }
            try? await Task.sleep(nanoseconds: 250_000_000)
            StartupClock.mark("BalanceChart mounting")
            mounted = true
            Self.shadersWarm = true
        }
    }

    private var plotContent: some View {
        Group {
            if mounted { chartBody } else { Color.clear }
        }
        .frame(height: preferredChartHeight)
    }

    private var showsReadoutAbovePlot: Bool {
        usesLargerAxisLabels && dynamicTypeSize >= .accessibility4
    }

    @ViewBuilder private var readoutAbovePlot: some View {
        if drawStyle == .bars {
            if let bar = hover.bar ?? followedBar(in: buckets, unit: resolvedBarUnit) {
                readout(barTitle(bar), prefix: "Ø ", cents: bar.averageCents)
            }
        } else if let point = hover.point ?? followedPoint(in: pts) {
            readout(point.date.formatted(Self.dayFormat), cents: point.cents)
        }
    }

    /// Prepared once per data change, not on every redraw: a scroll or hover step only moves the
    /// marker, and parsing thousands of days each time made it stutter. Filled while the body
    /// is evaluated (a reference type, so no state change), keyed on the data it was built
    /// from: a frame never pairs new `points` with arrays of the old ones.
    private final class Prepared {
        var key = 0
        var unit: BalanceBarUnit?
        var pts: [Point] = []
        /// `pts` thinned to what the chart width can show (extremes of each stretch kept).
        var drawn: [Point] = []
        /// `drawn` at `dayMiddle`.
        var plotted: [PlotPoint] = []
        /// Lowest and highest balance (axis labels) and the padded y-scale around them.
        var low = 0.0
        var high = 1.0
        var yDomain: ClosedRange<Double> {
            let pad = max((high - low) * 0.15, 1)
            return (low - pad)...(high + pad)
        }
        /// Whole days from the first point to the last: the x-scale `unit: .day` marks get.
        var xDomain: ClosedRange<Date> = Date.distantPast...Date.distantPast
        var buckets: [BalanceBucket] = []
    }
    @State private var prepared = Prepared()

    /// A year of days is drawn in full: 367 (both ends and a leap day), rounded up to whole
    /// stretches of `thinned`. Longer histories are thinned, where the hover marker may sit off
    /// the line. Charts lays out every point again at each new width (sidebar animation, window
    /// resize), so the count sets the cost of each such frame.
    private static let maxDrawnPoints = 368

    /// Where `unit: .day` marks put a day, and so where the plots and the marker do.
    private static func dayMiddle(_ date: Date) -> Date {
        Calendar.current.dateInterval(of: .day, for: date).map { $0.start + $0.duration / 2 } ?? date
    }

    /// The day under `x` (days are drawn across their whole span), else the nearest one.
    private static func day(atX x: CGFloat, proxy: ChartProxy, in all: [Point]) -> Point? {
        guard let date: Date = proxy.value(atX: x) else { return nil }
        let start = Calendar.current.startOfDay(for: date)
        return all.min { abs($0.date.timeIntervalSince(start)) < abs($1.date.timeIntervalSince(start)) }
    }

    /// "Mo. 9. Nov. 2026": the marker readout and the day bar's title.
    private static let dayFormat = Date.FormatStyle.dateTime.weekday(.abbreviated).day().month(.abbreviated).year()

    /// Cheap fingerprint of `points`: length, ends and the sum of all balances.
    private var dataKey: Int {
        var h = Hasher()
        h.combine(points.count)
        h.combine(points.first?.date)
        h.combine(points.last?.date)
        h.combine(points.reduce(Int64(0)) { $0 &+ $1.balanceCents })
        return h.finalize()
    }

    private var current: Prepared {
        let key = dataKey
        if prepared.key != key || prepared.unit == nil {
            let all: [Point] = points.enumerated().compactMap { i, p in
                DateText.date(p.date).map { Point(id: i, date: $0, cents: p.balanceCents) }
            }
            prepared.pts = all
            prepared.drawn = Self.thinned(all, to: Self.maxDrawnPoints)
            prepared.low = all.map(\.euros).min() ?? 0
            prepared.high = all.map(\.euros).max() ?? 1
            let floor = prepared.yDomain.lowerBound
            prepared.plotted = prepared.drawn.map { PlotPoint(date: Self.dayMiddle($0.date), euros: $0.euros, floor: floor) }
            let calendar = Calendar.current
            if let first = all.first.flatMap({ calendar.dateInterval(of: .day, for: $0.date) }),
               let last = all.last.flatMap({ calendar.dateInterval(of: .day, for: $0.date) }) {
                prepared.xDomain = first.start...last.end
            } else {
                let today = calendar.startOfDay(for: .now)
                prepared.xDomain = today...today
            }
            prepared.key = key
            prepared.unit = nil
        }
        if prepared.unit != barUnit {
            prepared.buckets = BalanceBuckets.make(points, unit: barUnit)
            prepared.unit = barUnit
        }
        return prepared
    }

    private var pts: [Point] { current.pts }
    private var buckets: [BalanceBucket] { current.buckets }

    /// Keeps first, lowest, highest and last point of each stretch, so peaks and dips survive.
    private static func thinned(_ all: [Point], to limit: Int) -> [Point] {
        guard all.count > limit else { return all }
        let stretches = limit / 4
        let size = Double(all.count) / Double(stretches)
        var out: [Point] = []
        out.reserveCapacity(limit + 8)
        for k in 0..<stretches {
            let s = Int(Double(k) * size), e = min(all.count, Int(Double(k + 1) * size))
            guard s < e else { continue }
            let slice = all[s..<e]
            guard let lo = slice.min(by: { $0.cents < $1.cents }), let hi = slice.max(by: { $0.cents < $1.cents }) else { continue }
            for p in [slice[s], lo, hi, slice[e - 1]].sorted(by: { $0.id < $1.id }) where out.last?.id != p.id { out.append(p) }
        }
        return out
    }

    /// Point of the day at the top of the scrolled booking list (#593): that day's closing
    /// balance, or the latest earlier one when the day has no point of its own.
    private func followedPoint(in all: [Point]) -> Point? {
        guard let day = model.scrollFocusDay, let date = DateText.date(day) else { return nil }
        return all.last { $0.date <= date } ?? all.first
    }

    private var resolvedBarUnit: BalanceBarUnit { barUnit.resolved(dayCount: points.count) }

    /// What this chart draws: the header shows the pie and hides the chart itself (#634),
    /// so everything but bars is the line here (also for depots, which have no pie).
    private var drawStyle: BalanceChartStyle { style == .bars ? .bars : .line }

    /// Keyboard: ←/→ walk the days (bars: the months), the hover readout follows; Return jumps
    /// to the bookings, Esc ends. VoiceOver: summary, adjustable by day / bar.
    @FocusState private var chartFocused: Bool

    private func step(_ delta: Int) {
        if drawStyle == .bars {
            let all = buckets
            guard !all.isEmpty else { return }
            let current = hover.bar.map(\.id) ?? (delta > 0 ? -1 : all.count)
            hover.bar = all[min(max(current + delta, 0), all.count - 1)]
            return
        }
        let all = pts
        guard !all.isEmpty else { return }
        let current = hover.point.flatMap { h in all.firstIndex { $0.id == h.id } } ?? (delta > 0 ? -1 : all.count)
        hover.point = all[min(max(current + delta, 0), all.count - 1)]
    }

    private var summary: String {
        let all = pts
        guard let first = all.first, let last = all.last,
              let low = all.min(by: { $0.cents < $1.cents }), let high = all.max(by: { $0.cents < $1.cents }) else {
            return String(localized: "Keine Daten")
        }
        let d = Date.FormatStyle.dateTime.day().month(.wide)
        let cur = currency
        return String(localized: "Von \(Money.format(first.cents, currency: cur)) am \(first.date.formatted(d)) auf \(Money.format(last.cents, currency: cur)) am \(last.date.formatted(d)). Tiefststand \(Money.format(low.cents, currency: cur)) am \(low.date.formatted(d)), Höchststand \(Money.format(high.cents, currency: cur)) am \(high.date.formatted(d)).")
    }

    private var currentValue: String {
        if drawStyle == .bars, let b = hover.bar {
            return String(localized: "\(barTitle(b)): Ø \(Money.format(b.averageCents, currency: currency)), Ende \(Money.format(b.closingCents, currency: currency))")
        }
        guard let h = hover.point else { return summary }
        return "\(h.date.formatted(.dateTime.weekday(.wide).day().month(.wide))): \(Money.format(h.cents, currency: currency))"
    }

    private func barTitle(_ b: BalanceBucket) -> String {
        switch resolvedBarUnit {
        case .year: b.start.formatted(.dateTime.year())
        case .quarter: b.start.formatted(.dateTime.quarter().year())
        case .month: b.start.formatted(.dateTime.month(.wide).year())
        case .day, .automatic: b.start.formatted(Self.dayFormat)
        }
    }

    /// Long histories label years, otherwise months; the year separators mark each January 1st.
    private func spanDays(_ first: Date?, _ last: Date?) -> Double {
        guard let first, let last else { return 0 }
        return last.timeIntervalSince(first) / 86_400
    }

    /// Days the x-axis covers in the drawn style.
    private var xSpan: Double {
        drawStyle == .bars ? spanDays(buckets.first?.start, buckets.last?.last) : spanDays(pts.first?.date, pts.last?.date)
    }

    /// Keeps `xStride` at the spacing the axis draws. A new span or text size changes the drawn
    /// spacing without a width change; a stale value could then swallow the next real change.
    private func syncXStride() {
        let count = labelStride(span: xSpan)
        if count != xStride { xStride = count }
    }

    private func clearHover() { hover.point = nil; hover.bar = nil }

    private var hasSelectionHandler: Bool { onSelect != nil || onSelectRange != nil }

    private func emitSelection(start: Date, last: Date) {
        if let onSelectRange { onSelectRange(start, last) } else { onSelect?(last) }
    }

    /// Jumps to the bookings (or selects the Stichtag) of the hovered day / bar; false if nothing is hovered.
    @discardableResult private func selectHovered() -> Bool {
        guard hasSelectionHandler else { return false }
        switch drawStyle {
        case .bars:
            guard let b = hover.bar else { return false }
            emitSelection(start: b.start, last: b.last)
        default:
            guard let h = hover.point else { return false }
            emitSelection(start: h.date, last: h.date)
        }
        return true
    }

    @ViewBuilder private var chartBody: some View {
        interactiveChart
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Saldoverlauf")
            .modifier(HoverObservers(hover: hover, value: { currentValue }))
            .accessibilityHint(!hasSelectionHandler ? "" : (selectAccessibilityHint ?? String(localized: "Pfeiltasten wählen einen Tag, Eingabe zeigt seine Buchungen.")))
            .accessibilityAdjustableAction { direction in
                switch direction {
                case .increment: step(1)
                case .decrement: step(-1)
                @unknown default: break
                }
            }
            .accessibilityAction(named: selectAccessibilityAction) { selectHovered() }
            .accessibilityChartDescriptor(BalanceChartDescriptor(points: pts.map { ($0.date, $0.euros) }, currency: currency))
    }

    @ViewBuilder private var interactiveChart: some View {
        // reads `xStride`, so a new spacing runs the body again
        let _ = xStride
        Group {
            if drawStyle == .bars { barChart } else { lineChart }
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width in
            chartWidth.value = width
            syncXStride()
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { chartHeight = $0 }
        .onChange(of: points.first?.date) { _, _ in clearHover() }
        .onChange(of: points.count) { _, _ in clearHover() }
        .onChange(of: xSpan) { _, _ in syncXStride() }
        .onChange(of: axisLabelScale) { _, _ in syncXStride() }
        .onChange(of: style) { _, _ in clearHover() }
        .onChange(of: barUnit) { _, _ in hover.bar = nil }
        .onDisappear {
            model.chartHoverDay = nil
            #if os(macOS)
            model.chartHasKeyboardFocus = false
            #endif
        }
        .contextMenu { styleMenu }
        #if os(macOS)
        .focusable(interactions: .edit)
        .focused($chartFocused)
        .onKeyPress(.leftArrow) { step(-1); return .handled }
        .onKeyPress(.rightArrow) { step(1); return .handled }
        .onKeyPress(.return) { selectHovered() ? .handled : .ignored }
        .onKeyPress(.escape) {
            let hadHover = hover.point != nil || hover.bar != nil
            if hadHover { clearHover() }
            if let onEscape {
                onEscape()
                return .handled
            }
            return hadHover ? .handled : .ignored
        }
        .onChange(of: chartFocused) { _, focused in
            if !focused { clearHover() }
            model.chartHasKeyboardFocus = focused
        }
        #endif
    }

    /// Right click (long press on iOS): switch between line and bars right at the chart.
    @ViewBuilder private var styleMenu: some View {
        ChartStyleInlinePicker(styles: DepotGroupChart.chartStyles(model))
        if drawStyle == .bars {
            Picker("Balken je", selection: $barUnit) {
                ForEach(BalanceBarUnit.balanceCases) { Text($0.title).tag($0) }
            }
            .pickerStyle(.inline)
        }
    }

    // MARK: line

    /// Pinned reference point when `selectedDate` lies inside the plotted span.
    private func selectedPoint(in all: [Point]) -> Point? {
        guard let selectedDate, let date = DateText.date(selectedDate),
              let first = all.first, let last = all.last,
              date >= first.date, date <= last.date else { return nil }
        return all.last { $0.date <= date } ?? all.first
    }

    /// Persistent indicator for the pinned `selectedDate` in the line chart overlay.
    @ViewBuilder private func selectedLineMarker(in all: [Point], proxy: ChartProxy, geo: GeometryProxy) -> some View {
        if let m = selectedPoint(in: all), let plot = proxy.plotFrame,
           let x = proxy.position(forX: Self.dayMiddle(m.date)), let y = proxy.position(forY: m.euros) {
            let frame = geo[plot]
            ZStack(alignment: .topLeading) {
                Rectangle().fill(ink.opacity(0.75))
                    .frame(width: 1.5, height: frame.height)
                    .offset(x: frame.minX + x - 0.75, y: frame.minY)
                Circle().fill(ink)
                    .overlay(Circle().stroke(Theme.card, lineWidth: 1.5))
                    .frame(width: 9, height: 9)
                    .offset(x: frame.minX + x - 4.5, y: frame.minY + y - 4.5)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .allowsHitTesting(false)
        }
    }

    /// Marker for the hovered day, else the day at the top of the scrolled list. Drawn in the
    /// overlay, outside the chart's marks, so moving it does not rebuild the line.
    @ViewBuilder private func marker(in all: [Point], proxy: ChartProxy, geo: GeometryProxy) -> some View {
        if let m = hover.point ?? followedPoint(in: all), let plot = proxy.plotFrame,
           let x = proxy.position(forX: Self.dayMiddle(m.date)), let y = proxy.position(forY: m.euros) {
            let frame = geo[plot]
            let left = m.id * 2 > all.count
            ZStack(alignment: .topLeading) {
                Rectangle().fill(Theme.secondary.opacity(0.45))
                    .frame(width: 1, height: frame.height)
                    .offset(x: frame.minX + x, y: frame.minY)
                Circle().fill(ink).frame(width: 6, height: 6)
                    .offset(x: frame.minX + x - 3, y: frame.minY + y - 3)
                    .zIndex(usesLargerAxisLabels ? 1 : 0)
                if !showsReadoutAbovePlot {
                    PlotReadoutLayout(plot: frame, before: x, after: x, left: left, constrainsWidth: usesLargerAxisLabels) {
                        readout(m.date.formatted(Self.dayFormat), cents: m.cents, plotWidth: frame.width)
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .allowsHitTesting(false)
        }
    }

    private static let bandAreaFill = LinearGradient(colors: [.white.opacity(0.28), .white.opacity(0.04)], startPoint: .top, endPoint: .bottom)
    private static let lineStroke = StrokeStyle(lineWidth: 1.5)

    /// Area and line of the balance: one plot each instead of two marks per point, because Charts
    /// builds every mark again at each new width.
    ///
    /// Deliberately not a `@ChartContentBuilder`: `buildPartialBlock` is obsoleted from macOS 15 /
    /// iOS 18 on, and the Xcode on the CI runner (macos-26 image) still picks it for such a block
    /// and rejects it ("'buildPartialBlock(first:)' is unavailable"). Newer compilers accept that
    /// code, so a local build passing proves nothing. Here the plots are joined with an explicit
    /// call to the `buildBlock` of macOS 15.
    private static func balanceSeries(_ cur: Prepared, areaFill: LinearGradient, lineInk: Color) -> AnyChartContent {
        let area = AreaPlot(cur.plotted, x: .value("Tag", \.date), yStart: .value("Min", \.floor), yEnd: .value("Saldo", \.euros))
            .foregroundStyle(areaFill)
            .interpolationMethod(.monotone)
        let line = LinePlot(cur.plotted, x: .value("Tag", \.date), y: .value("Saldo", \.euros))
            .foregroundStyle(lineInk)
            .lineStyle(lineStroke)
            .interpolationMethod(.monotone)
        return AnyChartContent(erasing: ChartContentBuilder.buildBlock(area, line))
    }

    @ViewBuilder private var lineChart: some View {
        let cur = current
        let pts = cur.pts
        let yDomain = cur.yDomain
        let years = pts.first.flatMap { f in pts.last.map { BalanceBuckets.yearStarts(from: f.date, to: $0.date) } } ?? []
        Chart {
            ForEach(years, id: \.self) { y in
                RuleMark(x: .value("Jahr", y))
                    .foregroundStyle(Theme.tertiary.opacity(0.5))
                    .lineStyle(StrokeStyle(lineWidth: 1, dash: [2, 3]))
            }
            Self.balanceSeries(cur, areaFill: onBand ? Self.bandAreaFill : chartColors?.area ?? Theme.chartAreaFill,
                               lineInk: ink.opacity(onBand ? 0.95 : (bandFill == nil && chartColors == nil ? 0.8 : 1)))
        }
        .chartXScale(domain: cur.xDomain)
        .chartYScale(domain: yDomain)
        .chartYAxis { yAxis(min: cur.low, max: cur.high, domain: yDomain) }
        .chartXAxis { xAxis(span: xSpan) }
        .chartOverlay { proxy in
            GeometryReader { geo in
                selectedLineMarker(in: pts, proxy: proxy, geo: geo)
                ObservationScope { marker(in: pts, proxy: proxy, geo: geo) }
                Rectangle().fill(.clear).contentShape(Rectangle())
                    .onContinuousHover { phase in
                        switch phase {
                        case .active(let location):
                            guard let plot = proxy.plotFrame else { return }
                            let nearest = Self.day(atX: location.x - geo[plot].origin.x, proxy: proxy, in: pts)
                            if nearest != hover.point { hover.point = nearest }
                        case .ended:
                            hover.point = nil
                        }
                    }
                    .onTapGesture { location in
                        guard hasSelectionHandler, let plot = proxy.plotFrame,
                              let nearest = Self.day(atX: location.x - geo[plot].origin.x, proxy: proxy, in: pts)
                        else { return }
                        emitSelection(start: nearest.date, last: nearest.date)
                    }
            }
        }
    }

    // MARK: bars

    @ViewBuilder private var barChart: some View {
        let bars = current.buckets
        let barUnit = resolvedBarUnit
        let unit = barUnit.calendarComponent
        let xLabel: LocalizedStringKey = switch barUnit {
        case .year: "Jahr"
        case .quarter: "Quartal"
        case .month: "Monat"
        case .day, .automatic: "Tag"
        }
        let lo = min(0, bars.map(\.euros).min() ?? 0)
        let hi = max(0, bars.map(\.euros).max() ?? 1)
        let pad = max((hi - lo) * 0.08, 1)
        // yearly bars: every gap is already a turn of the year
        let years = barUnit == .year ? []
            : bars.first.flatMap { f in bars.last.map { BalanceBuckets.yearStarts(from: f.start, to: $0.last) } } ?? []
        Chart {
            ForEach(bars) { b in
                BarMark(x: .value(xLabel, b.start, unit: unit), y: .value("Ø Saldo", b.euros),
                        width: onBand ? .ratio(Self.bandBarRatio) : .automatic)
                    .foregroundStyle(b.averageCents < 0 ? Theme.outflow : ink)
                    .opacity(onBand ? 1 : 0.85)
                    .cornerRadius(1.5)
            }
            // Plain date (no unit): the rule sits on the boundary between December and January.
            ForEach(years, id: \.self) { y in
                RuleMark(x: .value("Jahr", y))
                    .foregroundStyle(Theme.tertiary.opacity(0.6))
                    .lineStyle(StrokeStyle(lineWidth: 1, dash: [2, 3]))
            }
        }
        .chartYScale(domain: (lo - (lo < 0 ? pad : 0))...(hi + pad))
        .chartYAxis {
            yAxis(min: bars.map(\.euros).min() ?? 0, max: bars.map(\.euros).max() ?? 0,
                  domain: (lo - (lo < 0 ? pad : 0))...(hi + pad))
        }
        .chartXAxis { xAxis(span: xSpan, centered: barUnit != .day) }
        .chartOverlay { proxy in
            GeometryReader { geo in
                selectedBarMarker(in: bars, unit: barUnit, proxy: proxy, geo: geo)
                ObservationScope { barHighlight(in: bars, unit: barUnit, proxy: proxy, geo: geo) }
                Rectangle().fill(.clear).contentShape(Rectangle())
                    .onContinuousHover { phase in
                        switch phase {
                        case .active(let location):
                            guard let plot = proxy.plotFrame,
                                  let date: Date = proxy.value(atX: location.x - geo[plot].origin.x) else { return }
                            let hit = Self.bar(at: date, in: bars, unit: barUnit)
                            if hit != hover.bar { hover.bar = hit }
                        case .ended:
                            hover.bar = nil
                        }
                    }
                    .onTapGesture { location in
                        guard hasSelectionHandler, let plot = proxy.plotFrame,
                              let date: Date = proxy.value(atX: location.x - geo[plot].origin.x),
                              let hit = Self.bar(at: date, in: bars, unit: barUnit)
                        else { return }
                        emitSelection(start: hit.start, last: hit.last)
                    }
            }
        }
    }

    private func selectedBar(in bars: [BalanceBucket], unit: BalanceBarUnit) -> BalanceBucket? {
        guard let selectedDate, let date = DateText.date(selectedDate),
              let first = bars.first, let last = bars.last,
              date >= first.start, date <= last.last else { return nil }
        return Self.bar(at: date, in: bars, unit: unit)
    }

    /// Persistent outline marking the bar that contains `selectedDate`.
    @ViewBuilder private func selectedBarMarker(in bars: [BalanceBucket], unit: BalanceBarUnit,
                                                proxy: ChartProxy, geo: GeometryProxy) -> some View {
        if let b = selectedBar(in: bars, unit: unit), let plot = proxy.plotFrame,
           let x0 = proxy.position(forX: b.start),
           let x1 = unit.end(after: b.start).flatMap({ proxy.position(forX: $0) }) {
            let frame = geo[plot]
            let left = min(max(0, x0), frame.width)
            let right = min(max(left, x1), frame.width)
            RoundedRectangle(cornerRadius: 2.5)
                .strokeBorder(ink, lineWidth: 1.5)
                .background(RoundedRectangle(cornerRadius: 2.5).fill(ink.opacity(0.10)))
                .frame(width: max(4, right - left), height: frame.height)
                .offset(x: frame.minX + left, y: frame.minY)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .allowsHitTesting(false)
        }
    }

    /// The hovered bar, else the bar of the day at the top of the scrolled booking list (#593):
    /// a veil dims the plot beside it and the readout names it. Drawn in the overlay like the
    /// line chart's `marker`, so the marks never depend on it: Charts re-evaluates every mark
    /// whenever `body` runs, which is slow on long histories, and the scroll position changes
    /// many times a second.
    @ViewBuilder private func barHighlight(in bars: [BalanceBucket], unit: BalanceBarUnit,
                                           proxy: ChartProxy, geo: GeometryProxy) -> some View {
        if let b = hover.bar ?? followedBar(in: bars, unit: unit), let plot = proxy.plotFrame,
           let x0 = proxy.position(forX: b.start),
           let x1 = unit.end(after: b.start).flatMap({ proxy.position(forX: $0) }) {
            let frame = geo[plot]
            // In the colour the chart sits on, so only the bars fade and the plot stays invisible:
            // a bar at 0.85 under this shows at about 0.35 (white ones on a dark band at about 0.4).
            let veil = (chartColors?.surface ?? HeaderBand.chartSurface(fill: bandFill)).opacity(0.59)
            let gapStart = min(max(0, x0), frame.width)
            ZStack(alignment: .topLeading) {
                HStack(spacing: 0) {
                    veil.frame(width: gapStart)
                    Color.clear.frame(width: max(0, min(x1, frame.width) - gapStart))
                    veil
                }
                .frame(width: frame.width, height: frame.height)
                .offset(x: frame.minX, y: frame.minY)
                if !showsReadoutAbovePlot {
                    PlotReadoutLayout(plot: frame, before: x0, after: x1, left: b.id * 2 > bars.count,
                                      constrainsWidth: usesLargerAxisLabels) {
                        readout(barTitle(b), prefix: "Ø ", cents: b.averageCents, plotWidth: frame.width)
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .allowsHitTesting(false)
        }
    }

    /// Share of its day/month a bar takes on the header band.
    private static let bandBarRatio = 0.7

    private func followedBar(in bars: [BalanceBucket], unit: BalanceBarUnit) -> BalanceBucket? {
        guard let day = model.scrollFocusDay, let date = DateText.date(day) else { return nil }
        return Self.bar(at: date, in: bars, unit: unit)
    }

    /// The bar containing `date`, else the one with the nearest start. Binary search over the
    /// date-ordered bars: the scroll position asks many times a second.
    static func bar(at date: Date, in bars: [BalanceBucket], unit: BalanceBarUnit) -> BalanceBucket? {
        var lo = 0, hi = bars.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if bars[mid].start <= date { lo = mid + 1 } else { hi = mid }
        }
        // bars[lo - 1] is the last bar starting on or before `date`
        if lo > 0, let end = unit.end(after: bars[lo - 1].start), date < end { return bars[lo - 1] }
        return bars[max(0, lo - 1)..<min(bars.count, lo + 1)]
            .min { abs($0.start.timeIntervalSince(date)) < abs($1.start.timeIntervalSince(date)) }
    }

    // MARK: shared

    /// Minimum, maximum and zero on the trailing axis (zero only if it lies in the shown
    /// range). Drop labels that are too close for the plot height and current text size.
    @AxisContentBuilder private func yAxis(min lo: Double, max hi: Double, domain: ClosedRange<Double>) -> some AxisContent {
        // two labels need at least their own height (plus air) between them; the x axis takes its share of the height
        let plot = chartHeight - 20 * axisLabelScale
        let labelGap = plot > 0 ? 18 * axisLabelScale / plot : 0.2
        let values = Self.axisValues(min: lo, max: hi, domain: domain, minGap: Swift.max(0.2, labelGap))
        AxisMarks(position: .trailing, values: values) { v in
            let isZero = v.as(Double.self) == 0
            AxisGridLine(stroke: StrokeStyle(lineWidth: isZero ? 0.75 : 0.5, dash: isZero ? [] : [2, 3]))
                .foregroundStyle(Theme.tertiary.opacity(isZero ? 0.7 : 0.45))
            AxisValueLabel {
                if let d = v.as(Double.self) {
                    // fixed minimum width: changing values never shift the plot sideways
                    Text(verbatim: Self.compactEuros(d, currency: currency))
                        .sensitive(.amounts)
                        .appFont(.caption2, monospacedDigit: true)
                        .foregroundStyle(BandText.tertiary)
                        .fixedSize()
                        .frame(minWidth: axisLabelWidth * textScale, alignment: .leading)
                }
            }
        }
    }

    /// Fits "-88.800 €" in Caption 2; longer labels (millions) widen it only then.
    /// ScaledMetric follows Dynamic Type (iOS), textScale the app setting (macOS).
    @ScaledMetric(relativeTo: .caption2) private var axisLabelWidth: CGFloat = 50
    @ScaledMetric(relativeTo: .caption2) private var dynamicAxisScale: CGFloat = 1
    @Environment(\.textScale) private var textScale

    private var axisLabelScale: CGFloat { usesLargerAxisLabels ? dynamicAxisScale : textScale }

    private var axisCollisionResolution: AxisValueLabelCollisionResolution {
        usesLargerAxisLabels ? .greedy : .automatic
    }

    private func labelStride(span: Double) -> Int {
        // X labels share the available width with the trailing currency axis.
        let width = usesLargerAxisLabels ? max(0, chartWidth.value - axisLabelWidth) : chartWidth.value
        return Self.xAxisStride(span: span, width: width, textScale: axisLabelScale)
    }

    /// Zero first (the reference), then max and min, each only if it keeps its distance.
    static func axisValues(min lo: Double, max hi: Double, domain: ClosedRange<Double>, minGap: Double = 0.2) -> [Double] {
        let gap = (domain.upperBound - domain.lowerBound) * minGap
        var out: [Double] = []
        for v in [0, hi, lo] where domain.contains(v) && out.allSatisfy({ abs($0 - v) >= gap }) {
            out.append(v)
        }
        return out
    }

    /// "4.820 €", "-850 €", "0 €", "1,2 Mio. €": three significant digits, short enough for the
    /// slim axis. German compact notation only abbreviates from millions on (and then drops
    /// the thousands separator below), so smaller amounts use the grouped number style.
    static func compactEuros(_ euros: Double, currency: String = "EUR") -> String {
        let digits = FloatingPointFormatStyle<Double>.number.precision(.significantDigits(1...3))
        // compact currency notation needs macOS 15; the compact number style is older
        let text = abs(euros) < 1_000_000 ? euros.formatted(digits) : euros.formatted(digits.notation(.compactName))
        return text + " " + Money.symbol(currency)
    }

    /// Every how many units (years, months, days) the x-axis gets a label: the smallest
    /// of `steps` for which all labels fit into `width` (each needs `labelWidth`).
    static func axisStride(units: Double, width: CGFloat, labelWidth: CGFloat, steps: [Int]) -> Int {
        let fit = max(Double(width / labelWidth), 1)
        return steps.first { units / Double($0) <= fit } ?? steps.last ?? 1
    }

    /// Label spacing of the x-axis over `span` days: years for long periods (every 1/2/5/10 so
    /// the labels never crowd), weekly days for short ones (this/last month), else months.
    static func xAxisStride(span: Double, width: CGFloat, textScale: CGFloat) -> Int {
        if span > 400 {
            axisStride(units: span / 365.25, width: width, labelWidth: 64 * textScale, steps: [1, 2, 5, 10, 20])
        } else if span < 62 {
            axisStride(units: span, width: width, labelWidth: 64 * textScale, steps: [7, 14, 28])
        } else {
            axisStride(units: span / 30.44, width: width, labelWidth: 44 * textScale, steps: [1, 2, 3, 6])
        }
    }

    /// `centered`: bar mode puts a year/month label under the middle of its bar, not its start.
    @AxisContentBuilder private func xAxis(span: Double, centered: Bool = false) -> some AxisContent {
        let count = labelStride(span: span)
        if span > 400 {
            AxisMarks(values: .stride(by: .year, count: count)) { v in
                // centred = midway to the next label: only right if that is the next year
                AxisValueLabel(centered: centered && count == 1, collisionResolution: axisCollisionResolution) {
                    Self.axisDate(v, .dateTime.year())
                }
                    .foregroundStyle(BandText.tertiary)
            }
        } else if span < 62 {
            AxisMarks(values: .stride(by: .day, count: count)) { v in
                AxisValueLabel(collisionResolution: axisCollisionResolution) {
                    Self.axisDate(v, .dateTime.day().month(.abbreviated))
                }
                    .foregroundStyle(BandText.tertiary)
            }
        } else {
            AxisMarks(values: .stride(by: .month, count: count)) { v in
                AxisValueLabel(centered: centered && count == 1, collisionResolution: axisCollisionResolution) {
                    Self.axisDate(v, .dateTime.month(.abbreviated))
                }
                    .foregroundStyle(BandText.tertiary)
            }
        }
    }

    /// `AxisValueLabel(format:)` keeps the system size; this follows the text size setting.
    private static func axisDate(_ value: AxisValue, _ format: Date.FormatStyle) -> some View {
        Text(verbatim: value.as(Date.self)?.formatted(format) ?? "").appFont(.caption2).fixedSize()
    }

    private func readout(_ title: String, prefix: String = "", cents: Int64, plotWidth: CGFloat? = nil) -> some View {
        VStack(spacing: 1) {
            Text(title)
                .appFont(.caption2)
                .foregroundStyle(BandText.secondary)
                .fixedSize(horizontal: false, vertical: usesLargerAxisLabels)
            Text(verbatim: prefix + Money.format(cents, currency: currency))
                .sensitive(.amounts)
                .appFont(.caption, weight: .semibold, monospacedDigit: true)
                .foregroundStyle(cents < 0 ? Theme.outflow : Theme.text)
                .fixedSize(horizontal: false, vertical: usesLargerAxisLabels)
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 3)
        .frame(maxWidth: usesLargerAxisLabels ? plotWidth : nil)
        .fixedSize(horizontal: false, vertical: usesLargerAxisLabels)
        // A flat, unbordered plate keeps the readout legible over the chart
        // without turning it into another card.
        .background(onBand ? Theme.bandBarHover : Theme.systemSurface)
        .clipped()
    }
}

/// Places a chart readout at the top of `plot`, 4 pt before (`left`) or after the marked x range
/// (plot coordinates), and keeps it inside the plot like an annotation's `.fit(to: .chart)`.
private struct PlotReadoutLayout: Layout {
    let plot: CGRect
    let before: CGFloat
    let after: CGFloat
    let left: Bool
    let constrainsWidth: Bool

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        proposal.replacingUnspecifiedDimensions()
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard let readout = subviews.first else { return }
        let idealWidth = readout.sizeThatFits(.unspecified).width
        let width = constrainsWidth ? min(idealWidth, plot.width) : idealWidth
        let x = min(max(left ? before - 4 - width : after + 4, 0), max(0, plot.width - width))
        // Use the chosen width for both measurement and placement so wrapped
        // lines get their full height, even when the ideal width is too large.
        let position = CGPoint(x: bounds.minX + plot.minX + x, y: bounds.minY + plot.minY)
        if constrainsWidth {
            let height = readout.sizeThatFits(ProposedViewSize(width: width, height: nil)).height
            readout.place(at: position, proposal: ProposedViewSize(width: width, height: height))
        } else {
            readout.place(at: position, proposal: .unspecified)
        }
    }
}

/// The parts of `BalanceChart` that follow the hover: the accessibility value and the day the
/// booking list highlights (#593). A modifier of its own, so only it re-runs on a hover step.
private struct HoverObservers: ViewModifier {
    @Environment(AppModel.self) private var model
    let hover: BalanceChart.Hover
    let value: () -> String

    func body(content: Content) -> some View {
        content
            .accessibilityValue(value())
            .onChange(of: hover.point) { _, h in model.chartHoverDay = h.map { DateText.iso($0.date) } }
            .onChange(of: hover.bar) { _, b in model.chartHoverDay = b.map { DateText.iso($0.last) } }
    }
}

/// Builds `content` in a body of its own: observable state it reads invalidates this view,
/// not the one that made the closure.
private struct ObservationScope<Content: View>: View {
    @ViewBuilder let content: () -> Content
    var body: some View { content() }
}

/// Audio Graph / VoiceOver chart description of the balance history.
private struct BalanceChartDescriptor: AXChartDescriptorRepresentable {
    let points: [(Date, Double)]
    var currency = "EUR"

    func makeChartDescriptor() -> AXChartDescriptor {
        let dates = points.map(\.0)
        let values = points.map(\.1)
        let lo = dates.first?.timeIntervalSince1970 ?? 0
        let hi = dates.last?.timeIntervalSince1970 ?? 1
        let x = AXNumericDataAxisDescriptor(
            title: String(localized: "Datum"), range: lo...max(hi, lo + 1), gridlinePositions: []
        ) { Date(timeIntervalSince1970: $0).formatted(date: .abbreviated, time: .omitted) }
        let y = AXNumericDataAxisDescriptor(
            title: String(localized: "Saldo"), range: (values.min() ?? 0)...max(values.max() ?? 1, (values.min() ?? 0) + 1), gridlinePositions: []
        ) { Money.format(Int64(($0 * 100).rounded()), currency: currency) }
        let series = AXDataSeriesDescriptor(
            name: String(localized: "Saldo"), isContinuous: true,
            dataPoints: points.map { AXDataPoint(x: $0.0.timeIntervalSince1970, y: $0.1) }
        )
        return AXChartDescriptor(title: String(localized: "Saldoverlauf"), summary: nil, xAxis: x, yAxis: y, additionalAxes: [], series: [series])
    }
}

/// Value series of a securities depot (#465): the daily walk-back carries today's value
/// flat across the whole period, so the line is cut to the real value dates: nothing
/// before the first change and nothing after the last snapshot (`lastDate`).
///
/// Interim: the cut follows the first and last *change* of the value. That is a heuristic of the
/// booking walk back, not an interface: several real valuations may share one value. A real
/// valuation history (one point per valuation day) should hand over its first and last day instead,
/// and this cut goes away.
enum DepotChartSeries {
    static func points(_ all: [DailyBalance], lastDate: String) -> [DailyBalance] {
        var pts = lastDate.isEmpty ? all : all.filter { $0.date <= lastDate }
        guard let firstChange = pts.indices.dropFirst().first(where: { pts[$0].balanceCents != pts[$0 - 1].balanceCents }) else {
            return []   // never changed: a single value, not a line
        }
        pts = Array(pts[(firstChange - 1)...])
        // drop a flat tail after the last change (not carried forward to today)
        if let lastChange = pts.indices.dropFirst().last(where: { pts[$0].balanceCents != pts[$0 - 1].balanceCents }) {
            pts = Array(pts[...lastChange])
        }
        return pts
    }
}

/// Popover of the amount filter (#357): from / to as absolute amounts, empty = open.
struct AmountFilterForm: View {
    @Environment(AppModel.self) private var model
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.effectiveReduceTransparency) private var reduceTransparency
    @Binding var isPresented: Bool
    @State private var minText = ""
    @State private var maxText = ""

    /// Empty = no limit; nil = not a valid, non-negative amount.
    private static func cents(_ text: String) -> Int64?? {
        let t = text.trimmingCharacters(in: .whitespaces)
        if t.isEmpty { return .some(nil) }
        guard let c = Money.parseCents(t), c >= 0 else { return nil }
        return .some(c)
    }

    private var parsed: AmountFilter? {
        guard let lo = Self.cents(minText), let hi = Self.cents(maxText) else { return nil }
        return AmountFilter(minCents: lo, maxCents: hi).normalized
    }

    private func apply() {
        guard let filter = parsed else { return }
        model.interactiveAmountFilter = filter
        isPresented = false
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 8) {
                GridRow {
                    Text("Von")
                    field("Von", prompt: "Kein Minimum", text: $minText)
                }
                GridRow {
                    Text("Bis")
                    field("Bis", prompt: "Kein Maximum", text: $maxText)
                }
            }
            Text("Betrag ohne Vorzeichen.")
                .appFont(.caption)
                .foregroundStyle(BandText.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Button("Zurücksetzen") {
                    minText = ""; maxText = ""
                    model.interactiveAmountFilter = AmountFilter()
                    isPresented = false
                }
                .disabled(!model.amountFilter.isActive && minText.isEmpty && maxText.isEmpty)
                Spacer()
                Button("Abbrechen", role: .cancel) { isPresented = false }
                    .keyboardShortcut(.cancelAction)
                Button("Übernehmen") { apply() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(parsed == nil)
            }
        }
        // Like the rows of the account menu next to it: body size in the primary text colour.
        .appFont(.body)
        .foregroundStyle(Theme.text)
        .padding(16)
        .frame(minWidth: 300)
        // The popover's own fill is darker than the account menu's panel: lift it to that translucent
        // grey-blue in dark mode (a thin material under a light tint).
        .background {
            if colorScheme == .dark {
                ZStack {
                    if reduceTransparency { Theme.card } else { Rectangle().fill(.ultraThinMaterial) }
                    Color(red: 0.62, green: 0.70, blue: 0.92).opacity(0.16) // the menu's blue-grey
                }
            }
        }
        #if os(iOS)
        .presentationDetents([.medium])
        #endif
        .onAppear {
            let f = model.amountFilter
            minText = f.minCents.map(Money.plain) ?? ""
            maxText = f.maxCents.map(Money.plain) ?? ""
        }
    }

    private func field(_ title: LocalizedStringKey, prompt: LocalizedStringKey, text: Binding<String>) -> some View {
        HStack(spacing: 4) {
            TextField(title, text: text, prompt: Text(prompt))
                .labelsHidden()
                // a framed field: the plain one was hard to tell from the popover's fill
                .textFieldStyle(.roundedBorder)
                .appFont(.body, monospacedDigit: true)
                .multilineTextAlignment(.trailing)
                .frame(width: 125)
                .onSubmit { apply() }
            Text(verbatim: Money.symbol(model.balanceCurrency)).fixedSize()
        }
        .fixedSize()
    }
}

/// „Gesamt aller Konten …“ below „Verfügbar“ in the header of „Alle Konten“ (#2560): the sidebar's total.
struct OverallTotalLine: View {
    let cents: Int64
    let currency: String
    let stacked: Bool

    var body: some View {
        Text("Gesamt aller Konten \(Money.format(cents, currency: currency))")
            .sensitive(.amounts)
            .appFont(.caption, monospacedDigit: true)
            .foregroundStyle(BandText.secondary)
            .lineLimit(stacked ? nil : 1)
            .fixedSize(horizontal: false, vertical: stacked)
            .help("Summe aller Konten, die in die Gesamtsumme zählen – auch Festgeld, Bausparen, Depots und Kredite, wie „Alle Konten“ in der Seitenleiste. Nur die Hauptwährung: Konten in anderen Währungen sind nicht enthalten.")
    }
}

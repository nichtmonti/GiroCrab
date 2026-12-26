import SwiftUI
import Charts
import GiroCrabCore

// MARK: - Model glue

extension AppModel {
    /// `nil` = locked, cancelled or the vault changed meanwhile (keep what is shown).
    func budgetProgress(year: Int, month: Int) async -> [CategoryBudgetStatus]? {
        try? await vaultOffMain { try $0.listCategoryBudgetProgress(year: Int32(year), month: UInt32(month)) }
    }

    func setBudget(_ cents: Int64?, for categoryID: Int64) {
        guard let vault else { return }
        do { try vault.setCategoryBudget(categoryId: categoryID, budgetCents: cents) } catch { errorMessage = "\(error)" }
        reloadCategories()
    }

    /// Shows the bookings a monthly budget counts (GitHub #2500): the category with its
    /// subcategories in the month the budget is measured for. The budget sums the
    /// subcategories too (the core walks down the tree), so the list has to show them
    /// as well – otherwise the list and the budget figure cover different bookings.
    ///
    /// The month of the budget is the current one; the category view's own filters do
    /// not apply (a budget belongs to no filter set).
    func showBudgetBookings(categoryID: Int64, year: Int, month: Int) {
        let budgetPeriod = Period.month(year, month)
        // The category view's filters (its own period, the account filter) are not the
        // budget's; the drilldown shows the budget month and every subcategory.
        keepsPeriodOnCategorySelection = true
        includeSubcategories = true
        // The list loads in the background so the click answers at once (#2500).
        loadsSelectionInBackground = true
        interactiveSidebarSelection = .category(categoryID)
        loadsSelectionInBackground = false
        keepsPeriodOnCategorySelection = false
        // `switchFilterSet` has run with the category's own period; the budget month
        // is the one that counts, so it replaces it (the list reloads with it).
        if period != budgetPeriod {
            period = budgetPeriod
        }
    }

    /// `nil` = could not be read (error, locked, vault swapped) – not the same as "not split".
    func splits(for booking: Booking) async -> [TransactionSplit]? {
        let id = booking.id
        return try? await vaultOffMain { try $0.listTransactionSplits(transactionId: id) }
    }

    /// Why `booking` can't be split, or `nil` (#1662); the core refuses the same.
    func splitBlockReason(for booking: Booking) -> String? {
        if booking.isPending {
            return String(localized: "Vorgemerkte Buchungen lassen sich erst aufteilen, wenn die Bank sie gebucht hat.")
        }
        if let link = loanLink(for: booking), !link.byRule {
            return String(localized: "Die Buchung ist einem Darlehen zugeordnet. Heben Sie die Zuordnung auf, bevor Sie sie aufteilen.")
        }
        return nil
    }

    /// Opens „Umsatz aufteilen“; `percent` (#1663) puts that share of the booking into the second
    /// part of a booking that is not split yet.
    func openSplit(_ booking: Booking, percent: Int64? = nil) {
        splitPresetPercent = percent
        splitBooking = booking
    }

    func saveSplits(_ parts: [TransactionSplitInput], for booking: Booking, tagEdits: [Int: [Int64]] = [:]) -> String? {
        guard let vault else { return nil }
        let rows = parts.enumerated().map { index, part in
            TaggedSplitInput(part: part, tagIds: tagEdits[index])
        }
        do { try vault.saveTaggedSplits(transactionId: booking.id, rows: rows) } catch { return "\(error)" }
        reloadTags()
        invalidateTotals()
        reloadBookings(); reloadCategories(); reloadAccounts()
        // splitting drops a loan link a rule made (#1662)
        reloadLoans()
        return nil
    }

    /// `nil` = locked, cancelled or the vault changed meanwhile (keep what is shown).
    /// `accountIds` empty = all accounts. `respectInTotal`: the card as an
    /// overall money figure (#337) — only the effective total set contributes;
    /// the default `false` keeps the proof semantics of a directly requested
    /// selection (single account).
    func cashflow(_ g: PeriodGranularity, count: Int, accountIds: [Int64] = [], respectInTotal: Bool = false) async -> [PeriodCashflow]? {
        try? await vaultOffMain {
            try $0.cashflowByPeriod(granularity: g, count: UInt32(count), accountIds: accountIds, respectInTotal: respectInTotal)
        }
    }

    /// Drill down into exactly the bookings (and net shares) behind one cashflow bar.
    func cashflowBookings(_ granularity: PeriodGranularity, key: String, income: Bool,
                          accountIds: [Int64], respectInTotal: Bool) async -> [CashflowBooking]? {
        try? await vaultOffMain {
            try $0.cashflowBookings(granularity: granularity, periodKey: key, income: income,
                                    accountIds: accountIds, respectInTotal: respectInTotal)
        }
    }

    func transferTemplates() async -> [TransferTemplate] {
        (try? await vaultOffMain { try $0.listTransferTemplates() }) ?? []
    }

    /// Saves the recipient of the open form as a template: the transfer's, or with `standing` the
    /// standing order's (#1475).
    func saveTransferTemplate(named name: String, standing: Bool = false) {
        guard let vault else { return }
        let f = standing
            ? (standingDraft.name, standingDraft.iban, standingDraft.bic, standingDraft.amountText, standingDraft.purpose)
            : (transferDraft.name, transferDraft.iban, transferDraft.bic, transferDraft.amountText, transferDraft.purpose)
        let t = TransferTemplate(
            id: 0, name: name, recipientName: f.0, recipientIban: f.1, recipientBic: f.2,
            defaultAmountCents: Money.parseCents(f.3).flatMap { $0 > 0 ? $0 : nil },
            defaultPurpose: f.4)
        do { _ = try vault.saveTransferTemplate(template: t) } catch { transferError = "\(error)" }
    }

    func applyTransferTemplate(_ t: TransferTemplate, standing: Bool = false) {
        let p = ParsedPayment(name: t.recipientName, iban: t.recipientIban, bic: t.recipientBic,
                              amountText: t.defaultAmountCents.map { Money.plain($0) } ?? "",
                              purpose: t.defaultPurpose)
        if standing { fillStandingDraft(p) } else { fillTransferDraft(p) }
    }

    func deleteTransferTemplate(_ id: Int64) {
        try? vault?.deleteTransferTemplate(id: id)
    }
}

// MARK: - Collapse chevron (GitHub #603)

struct CardChevron: View {
    @Binding var collapsed: Bool
    var customTitle: LocalizedStringKey? = nil
    var body: some View {
        let title: LocalizedStringKey = customTitle ?? (collapsed ? "Einblenden" : "Ausblenden")
        Button {
            withAnimation(Motion.animation(.easeInOut(duration: 0.25))) { collapsed.toggle() }
        } label: {
            Image(systemName: collapsed ? "chevron.down" : "chevron.up")
                .appFont(.caption, weight: .semibold)
                .foregroundStyle(BandText.secondary)
                .padding(4)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(title)
        .accessibilityLabel(title)
    }
}

// MARK: - Budget bar

enum BudgetTone {
    /// green < 80 %, yellow 80–100 %, red > 100 %.
    static func color(_ percent: Double) -> Color {
        percent > 100 ? Theme.negative : (percent >= 80 ? Theme.warning : Theme.inflow)
    }

    /// The amount's colour. On the header band red and yellow cannot reach 4.5:1: the amount is
    /// then in the text colour and the bar below carries the state.
    static func text(_ percent: Double) -> BandText {
        percent > 100 ? BandText(spec: Theme.negativeSpec, bandSpec: Theme.textSpec)
            : percent >= 80 ? BandText(spec: Theme.warningSpec, bandSpec: Theme.textSpec)
            : BandText.inflow
    }
}

struct BudgetBar: View {
    let percent: Double
    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule().fill(Theme.border)
                Capsule().fill(BudgetTone.color(percent))
                    .frame(width: geo.size.width * min(max(percent, 0), 100) / 100)
            }
        }
        .frame(height: 6)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text("Budgetverbrauch"))
        .accessibilityValue(Self.spokenValue(percent))
    }

    /// "85 % des Budgets verbraucht"; over budget (red bar) is never spoken as 100 %.
    static func spokenValue(_ percent: Double) -> Text {
        let rounded = Int(percent.rounded())
        return percent > 100
            ? Text("\(max(rounded, 101)) % des Budgets verbraucht, überschritten")
            : Text("\(min(rounded, 100)) % des Budgets verbraucht")
    }
}

/// One budget row: the row itself selects the category (its bookings then fill the
/// booking list, GitHub #2500); the pencil button on the right opens the editor.
/// Splitting them keeps a nested SwiftUI button from swallowing the tap or the
/// hover state of either.
struct BudgetRow: View {
    @Environment(AppModel.self) private var model
    let s: CategoryBudgetStatus
    /// The month the budget is measured for; the drilldown shows it (the budget
    /// counts this month's bookings).
    let year: Int
    let month: Int
    @Binding var hoveredID: Int64?
    let showBookings: () -> Void
    let editBudget: () -> Void

    var body: some View {
        HStack(spacing: 6) {
            Button(action: showBookings) {
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text(s.name).appFont(.callout).foregroundStyle(Theme.text).sensitive(.labels)
                        Spacer()
                        Text("\(Money.format(s.spentCents)) / \(Money.format(s.budgetCents))")
                            .sensitive(.amounts)
                            .appFont(.caption, monospacedDigit: true).foregroundStyle(BudgetTone.text(s.percent))
                    }
                    BudgetBar(percent: s.percent)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            // the button merges its children; keep the bar's value
            .accessibilityValue(BudgetBar.spokenValue(s.percent))
            .accessibilityHint(Text("Buchungen dieser Kategorie anzeigen"))
            .accessibilityAction(named: Text("Budget bearbeiten …"), editBudget)
            .onHover { inside in
                if inside { hoveredID = s.categoryId } else if hoveredID == s.categoryId { hoveredID = nil }
            }
            .help("Buchungen der Kategorie anzeigen – Kontextmenü für Budget-Aktionen")
            Button(action: editBudget) {
                Image(systemName: "pencil")
                    .appFont(.caption)
                    .foregroundStyle(BandText.secondary)
                    .padding(4)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Budget bearbeiten …")
            .accessibilityLabel(Text("Budget bearbeiten …"))
        }
        .contextMenu {
            Button("Budget bearbeiten …", systemImage: "pencil", action: editBudget)
            Button("Budget entfernen", systemImage: "trash", role: .destructive) {
                model.setBudget(nil, for: s.categoryId)
            }
        }
    }
}

/// Monthly category budgets of the current month with progress bars.
struct BudgetProgressCard: View {
    @Environment(AppModel.self) private var model
    @State private var items: [CategoryBudgetStatus] = []
    @State private var editing: IDBox?
    /// The month the budgets are measured for; the drilldown shows it.
    @State private var measured: (year: Int, month: Int) = Self.currentMonth()
    /// Budget row under the pointer: shows its pencil.
    @State private var hovered: Int64?
    @AppStorage(ViewLayout.budgetsCollapsedKey) private var collapsed = true

    /// The current calendar month; the budgets are measured for it.
    static func currentMonth(now: Date = Date()) -> (year: Int, month: Int) {
        let c = Calendar(identifier: .gregorian).dateComponents([.year, .month], from: now)
        return (c.year ?? 2025, c.month ?? 1)
    }

    private var totalSpent: Int64 { items.reduce(0) { $0 + $1.spentCents } }
    private var totalBudget: Int64 { items.reduce(0) { $0 + $1.budgetCents } }
    private var totalPercent: Double { totalBudget > 0 ? Double(totalSpent) / Double(totalBudget) * 100 : 0 }

    private var token: String {
        model.categories.map { "\($0.id):\($0.budgetCents ?? 0):\($0.totalCents)" }.joined(separator: ",") + "#\(model.bookings.count)#\(model.totalsVersion)"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: ViewLayout.sectionSpacing) {
            HStack {
                CardChevron(collapsed: $collapsed)
                Text("Monatsbudgets").appFont(.subheadline, weight: .semibold)
                Spacer()
                if collapsed {
                    if !items.isEmpty {
                        Text("\(Money.format(totalSpent)) / \(Money.format(totalBudget))")
                            .sensitive(.amounts)
                            .appFont(.subheadline, weight: .semibold, monospacedDigit: true).foregroundStyle(BudgetTone.text(totalPercent))
                            .fixedSize()
                        BudgetBar(percent: totalPercent).frame(width: 60)
                    }
                } else {
                Menu {
                    ForEach(model.categories.filter { $0.budgetCents == nil }, id: \.id) { c in
                        Button(c.path) { editing = IDBox(id: c.id) }
                    }
                } label: { Label("Budget hinzufügen", systemImage: "plus.circle") }
                .menuStyle(.borderlessButton).fixedSize()
                }
            }
            if !collapsed && items.isEmpty {
                Text("Noch keine Budgets. Legen Sie über das Kontextmenü einer Kategorie ein Monatsbudget fest.")
                    .appFont(.caption).foregroundStyle(BandText.secondary)
            }
            if !collapsed { ForEach(items, id: \.categoryId) { s in
                // Tap on the row shows the bookings the budget counts (#2500); the
                // pencil next to it opens the editor so both actions stay reachable.
                BudgetRow(s: s, year: measured.year, month: measured.month, hoveredID: $hovered,
                          showBookings: {
                              model.showBudgetBookings(categoryID: s.categoryId,
                                                       year: measured.year, month: measured.month)
                          },
                          editBudget: { editing = IDBox(id: s.categoryId) })
            } }
        }
        .flatSection(vertical: collapsed ? 4 : ViewLayout.sectionPadding)
        .task(id: token) {
            let month = Self.currentMonth()
            measured = month
            if let loaded = await model.budgetProgress(year: month.year, month: month.month) { items = loaded }
        }
        .capturableSheet(item: $editing) { box in BudgetEditorSheet(categoryID: box.id).environment(model) }
    }
}

struct IDBox: Identifiable { let id: Int64 }

struct BudgetEditorSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let categoryID: Int64
    @State private var text = ""

    private var category: GiroCrabCore.Category? { model.categories.first { $0.id == categoryID } }
    private var cents: Int64? {
        guard let c = Money.parseCents(text), c > 0 else { return nil }
        return c
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Monatsbudget").appFont(.title3, weight: .bold)
            Text(category?.path ?? "").foregroundStyle(BandText.secondary).sensitive(.labels)
            HStack {
                TextField(Money.plain(0), text: $text)
                    .textFieldStyle(.roundedBorder).multilineTextAlignment(.trailing)
                    .appFont(.body, monospacedDigit: true).frame(maxWidth: 160)
                Text("€ pro Monat").foregroundStyle(BandText.secondary)
            }
            Text("Ausgaben der Unterkategorien zählen mit.").appFont(.caption).foregroundStyle(BandText.tertiary)
            HStack {
                if category?.budgetCents != nil {
                    Button("Budget entfernen", role: .destructive) { model.setBudget(nil, for: categoryID); dismiss() }
                }
                Spacer()
                Button("Abbrechen", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Speichern") { model.setBudget(cents, for: categoryID); dismiss() }
                    .keyboardShortcut(.defaultAction).buttonStyle(.borderedProminent).disabled(cents == nil)
            }
        }
        .padding(22)
        .macFrame(width: 380)
        .onAppear { text = category?.budgetCents.map { Money.plain($0) } ?? "" }
    }
}

// MARK: - Chart color palette

enum ChartColorPalette: String, CaseIterable, Identifiable {
    case girocrab, profi, emerald
    var id: String { rawValue }

    var title: LocalizedStringKey {
        switch self {
        case .girocrab: "GiroCrab — Cyan & Orange"
        case .profi: "Profi-Banking — Blau & Schiefer"
        case .emerald: "Klassisch — Smaragd & Rose"
        }
    }

    private var hexes: (income: (String, String), expense: (String, String)) {
        switch self {
        case .girocrab: (("#38BDF8", "#0284C7"), ("#F97316", "#EA580C"))
        case .profi: (("#3B82F6", "#2563EB"), ("#64748B", "#475569"))
        case .emerald: (("#10B981", "#059669"), ("#F43F5E", "#E11D48"))
        }
    }

    private func gradient(_ h: (String, String)) -> LinearGradient {
        LinearGradient(colors: [Color(hex: h.0).opacity(0.95), Color(hex: h.1).opacity(0.45)],
                       startPoint: .top, endPoint: .bottom)
    }

    var incomeGradient: LinearGradient { gradient(hexes.income) }
    var expenseGradient: LinearGradient { gradient(hexes.expense) }
    var incomeDot: Color { Color(hex: hexes.income.0) }
    var expenseDot: Color { Color(hex: hexes.expense.0) }
}

/// The clicked cashflow bar. Keep its calculation context even if the sidebar changes.
private struct CashflowBarSelection: Identifiable {
    let id = UUID()
    let granularity: PeriodGranularity
    let key: String
    let displayLabel: String
    let income: Bool
    let expectedCents: Int64
    let vaultRevision: Int
    let accountIds: [Int64]
    let respectInTotal: Bool
}

/// Read-only explanation of the exact booking shares in a bar. It never rewrites
/// the user's period, scope or booking list filters.
private struct CashflowBookingDetailSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let selection: CashflowBarSelection
    let accountIds: [Int64]
    let respectInTotal: Bool

    @State private var rows: [CashflowBooking] = []
    @State private var isLoading = true
    @State private var failed = false

    private enum CategoryFilter: Hashable {
        case all, uncategorized, named(Int64)
    }

    private enum BookingSort: String, CaseIterable {
        case newest, oldest, largest, smallest
    }

    private enum CategorySort: Hashable {
        case alphabetical, amount, count
    }

    @State private var categorySort: CategorySort = .alphabetical
    @State private var categoryFilter: CategoryFilter = .all
    @State private var bookingSort: BookingSort = .newest

    private var categoryGroups: [Int64?: [CashflowBooking]] {
        Dictionary(grouping: rows) { $0.booking.categoryId }
    }

    private func categoryNames(
        _ groups: [Int64?: [CashflowBooking]]
    ) -> [Int64?: String] {
        let bookings = groups.values.compactMap { $0.first?.booking }
        let counts = Dictionary(grouping: bookings) { $0.categoryName }
            .mapValues { $0.count }

        return groups.mapValues { group in
            guard let booking = group.first?.booking,
                  booking.categoryId != nil else {
                return String(localized: "Ohne Kategorie")
            }
            return counts[booking.categoryName, default: 0] > 1
                ? booking.categoryPath : booking.categoryName
        }
    }

    private func formattedTotal(_ bookings: [CashflowBooking]) -> String {
        let groups = Dictionary(grouping: bookings) { $0.booking.currency }
        if groups.isEmpty {
            let currencies = Set(rows.map { $0.booking.currency })
            guard currencies.count == 1, let currency = currencies.first else {
                return "—"
            }
            return Money.format(0, currency: currency)
        }
        return groups.keys.sorted().map { currency in
            let cents = (groups[currency] ?? []).reduce(Int64(0)) {
                $0 + $1.contributionCents
            }
            return Money.format(cents, currency: currency)
        }.joined(separator: " · ")
    }

    private func sortedCategories(
        groups: [Int64?: [CashflowBooking]],
        names: [Int64?: String]
    ) -> [Int64?] {
        let totals = groups.mapValues { bookings in
            bookings.reduce(Int64(0)) { $0 + $1.contributionCents }
        }
        return groups.keys.sorted { a, b in
            let lhs = groups[a] ?? []
            let rhs = groups[b] ?? []
            switch categorySort {
            case .alphabetical:
                if (a == nil) != (b == nil) { return a == nil }
            case .amount:
                let left = totals[a] ?? 0
                let right = totals[b] ?? 0
                if left != right { return left > right }
            case .count:
                if lhs.count != rhs.count { return lhs.count > rhs.count }
            }
            let leftName = names[a] ?? ""
            let rightName = names[b] ?? ""
            let order = leftName.localizedStandardCompare(rightName)
            if order == .orderedSame {
                if a == nil { return b != nil }
                if b == nil { return false }
                return (a ?? 0) < (b ?? 0)
            }
            return order == .orderedAscending
        }
    }

    private func categoryLabel(_ name: String, bookings: [CashflowBooking]) -> String {
        return "\(name) (\(bookings.count) · \(formattedTotal(bookings)))"
    }

    private var visibleRows: [CashflowBooking] {
        rows.filter { row in
            switch categoryFilter {
            case .all: return true
            case .uncategorized: return row.booking.categoryId == nil
            case .named(let id): return row.booking.categoryId == id
            }
        }.sorted { a, b in
            switch bookingSort {
            case .newest, .oldest:
                if a.booking.bookingDate != b.booking.bookingDate {
                    return bookingSort == .newest
                        ? a.booking.bookingDate > b.booking.bookingDate
                        : a.booking.bookingDate < b.booking.bookingDate
                }
            case .largest, .smallest:
                if a.contributionCents != b.contributionCents {
                    return bookingSort == .largest
                        ? a.contributionCents > b.contributionCents
                        : a.contributionCents < b.contributionCents
                }
            }
            return a.booking.id < b.booking.id
        }
    }

    private var totalCents: Int64 {
        rows.reduce(0) { $0 + $1.contributionCents }
    }

    private var headerTotal: String {
        let currencies = Set(rows.map { $0.booking.currency })
        if currencies.count == 1, let currency = currencies.first {
            return Money.format(selection.expectedCents, currency: currency)
        }
        return rows.isEmpty ? "—" : formattedTotal(rows)
    }

    var body: some View {
        Group {
            if selection.vaultRevision == model.vaultRevision {
                detailContent
            } else {
                Color.clear
            }
        }
        .onChange(of: model.vaultRevision) {
            rows = []
            dismiss()
        }
    }

    private var detailContent: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(selection.displayLabel).appFont(.headline)
                    Text(selection.income ? "Einnahmen" : "Ausgaben")
                        .foregroundStyle(Theme.secondary)
                }
                Spacer()
                Button("Schließen") { dismiss() }
            }
            HStack {
                Text("Cashflow-Summe")
                Spacer()
                Text(verbatim: headerTotal)
                    .sensitive(.amounts)
                    .appFont(.headline, monospacedDigit: true)
                    .foregroundStyle(selection.income ? Theme.inflow : Theme.outflow)
            }
            if isLoading {
                ProgressView("Buchungen werden geladen …")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if failed {
                ContentUnavailableView("Buchungen nicht verfügbar", systemImage: "exclamationmark.triangle")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                let groups = categoryGroups
                let names = categoryNames(groups)
                let categories = sortedCategories(groups: groups, names: names)
                let visibleRows = self.visibleRows

                HStack {
                    Picker("Kategorie", selection: $categoryFilter) {
                        Text(verbatim: categoryLabel(String(localized: "Alle Kategorien"), bookings: rows))
                            .sensitive(.amounts).tag(CategoryFilter.all)
                        ForEach(categories, id: \.self) { id in
                            Text(verbatim: categoryLabel(names[id] ?? "", bookings: groups[id] ?? []))
                                .sensitive([.labels, .amounts])
                                .tag(id.map { CategoryFilter.named($0) } ?? CategoryFilter.uncategorized)
                        }
                    }
                    .sensitive([.labels, .amounts])
                }
                HStack {
                    Picker("Kategorien sortieren", selection: $categorySort) {
                        Text("Alphabetisch").tag(CategorySort.alphabetical)
                        Text("Höchster Gesamtbetrag").tag(CategorySort.amount)
                        Text("Meiste Buchungen").tag(CategorySort.count)
                    }
                    Picker("Buchungen sortieren", selection: $bookingSort) {
                        Text("Neueste zuerst").tag(BookingSort.newest)
                        Text("Älteste zuerst").tag(BookingSort.oldest)
                        Text("Größter Betrag zuerst").tag(BookingSort.largest)
                        Text("Kleinster Betrag zuerst").tag(BookingSort.smallest)
                    }
                }
                HStack {
                    Text("\(visibleRows.count) / \(rows.count) Buchungen")
                        .sensitive(.amounts)
                        .foregroundStyle(Theme.secondary)
                    Spacer()
                    Text("Gefilterte Summe")
                        .foregroundStyle(Theme.secondary)
                    Text(verbatim: formattedTotal(visibleRows))
                        .sensitive(.amounts)
                        .monospacedDigit()
                }
                .appFont(.caption)
                if totalCents != selection.expectedCents {
                    Label("Die Cashflow-Summe hat sich seit dem Öffnen der Übersicht geändert.", systemImage: "exclamationmark.triangle")
                        .foregroundStyle(Theme.secondary)
                        .appFont(.caption)
                }
                if visibleRows.isEmpty {
                    ContentUnavailableView("Keine passenden Buchungen", systemImage: "tray")
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    List(visibleRows, id: \.booking.id) { row in
                        HStack(alignment: .top, spacing: 12) {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(row.booking.counterparty.isEmpty
                                     ? (row.booking.merchantName.isEmpty ? row.booking.bookingText : row.booking.merchantName)
                                     : row.booking.counterparty)
                                    .appFont(.body, weight: .medium)
                                    .sensitive(.personal)
                                Text("\(DateText.medium(row.booking.bookingDate)) · \(row.booking.accountName)")
                                    .appFont(.caption)
                                    .foregroundStyle(Theme.secondary)
                                    .sensitive(.personal)
                                if !row.booking.categoryName.isEmpty {
                                    Text(row.booking.categoryName)
                                        .appFont(.caption)
                                        .foregroundStyle(Theme.secondary)
                                        .sensitive(.labels)
                                }
                            }
                            Spacer(minLength: 8)
                            Text(verbatim: Money.format(
                                selection.income ? row.contributionCents : -row.contributionCents,
                                currency: row.booking.currency
                            ))
                            .sensitive(.amounts)
                            .appFont(.body, monospacedDigit: true)
                            .foregroundStyle(selection.income ? Theme.inflow : Theme.outflow)
                        }
                        .padding(.vertical, 3)
                    }
                    .listStyle(.plain)
                    .accessibilityIdentifier("cashflow.detail.bookings")
                }
            }
        }
        .padding(20)
        #if os(macOS)
        .frame(minWidth: 800, minHeight: 600)
        #endif
        .task {
            guard selection.vaultRevision == model.vaultRevision else { return }
            guard let loaded = await model.cashflowBookings(
                selection.granularity, key: selection.key, income: selection.income,
                accountIds: accountIds, respectInTotal: respectInTotal
            ) else {
                failed = true
                isLoading = false
                return
            }
            guard !Task.isCancelled,
                  selection.vaultRevision == model.vaultRevision else { return }
            rows = loaded
            isLoading = false
        }
    }
}

// MARK: - Cashflow comparison

struct CashflowCard: View {
    @Environment(AppModel.self) private var model
    /// On the list's header band the hover plate is dark grey like the balance chart's.
    @Environment(\.onHeaderBand) private var onBand
    @AppStorage("chartColorPalette") private var paletteRaw = ChartColorPalette.girocrab.rawValue
    @State private var granularity: PeriodGranularity = .month
    @State private var rows: [PeriodCashflow] = []
    @State private var loadedContext: String?
    @State private var loadedGranularity: PeriodGranularity?
    @AppStorage(ViewLayout.cashflowCollapsedKey) private var collapsed = true
    /// Period (x label) under the pointer and where the pointer is (#889).
    @State private var hovered: String?
    @State private var spot: HoverCardSpot?
    @State private var selectedBar: CashflowBarSelection?

    private struct Bar: Identifiable {
        let id = UUID()
        let period: String
        let kind: String
        let euros: Double
    }

    private func label(_ key: String) -> String {
        (loadedGranularity ?? granularity) == .month
            ? DateText.monthLabel(key) : key
    }

    private func legendDot(_ color: Color, _ title: String) -> some View {
        HStack(spacing: 5) { Circle().fill(color).frame(width: 8, height: 8); Text(title) }
    }

    /// The period whose group of bars lies under the pointer; nil above or beside the plot.
    private static func period(atX x: CGFloat, y: CGFloat, proxy: ChartProxy, geo: GeometryProxy) -> String? {
        guard let plot = proxy.plotFrame else { return nil }
        let frame = geo[plot]
        guard frame.contains(CGPoint(x: x, y: y)) else { return nil }
        return proxy.value(atX: x - frame.origin.x, as: String.self)
    }

    /// Resolve a click to one of the two clustered bars, not just its month.
    /// The x half selects income/expense; the y test ignores empty space above bars.
    private func bar(at point: CGPoint, proxy: ChartProxy, geo: GeometryProxy) -> CashflowBarSelection? {
        guard loadedContext == calculationContext else { return nil }
        guard let plot = proxy.plotFrame else { return nil }
        let frame = geo[plot]
        guard frame.contains(point) else { return nil }
        let x = point.x - frame.minX
        let y = point.y - frame.minY
        guard let period = proxy.value(atX: x, as: String.self),
              let row = rows.first(where: { label($0.key) == period }),
              let center = proxy.position(forX: period),
              let zeroY = proxy.position(forY: 0.0) else { return nil }
        let groupWidth: CGFloat
        if rows.count > 1,
           let a = proxy.position(forX: label(rows[0].key)),
           let b = proxy.position(forX: label(rows[1].key)) {
            groupWidth = abs(b - a)
        } else {
            groupWidth = frame.width / CGFloat(max(rows.count, 1))
        }
        let isIncome = x < center
        // Swift Charts places two clustered bars in the left and right halves.
        let barCenter = center + groupWidth * (isIncome ? -0.2 : 0.2)
        guard abs(x - barCenter) <= groupWidth * 0.2 else { return nil }
        let cents = isIncome ? row.incomeCents : row.expenseCents
        guard cents != 0,
              let valueY = proxy.position(forY: Double(cents) / 100.0),
              y >= min(zeroY, valueY),
              y <= max(zeroY, valueY) else { return nil }
        return CashflowBarSelection(granularity: granularity, key: row.key,
                                    displayLabel: label(row.key), income: isIncome,
                                    expectedCents: cents,
                                    vaultRevision: model.vaultRevision,
                                    accountIds: accountIds,
                                    respectInTotal: model.sidebarSelection?.usesTotalsContext ?? true)
    }

    /// Income, expenses and the balance of one period, at the pointer.
    private func hoverCard(_ r: PeriodCashflow, income: String, expense: String) -> some View {
        let net = r.incomeCents - r.expenseCents
        func line(_ title: String, _ cents: Int64, _ color: BandText) -> some View {
            HStack(spacing: 10) {
                Text(title).foregroundStyle(BandText.secondary)
                Spacer(minLength: 0)
                Text(verbatim: Money.format(cents)).sensitive(.amounts).foregroundStyle(color)
            }
            .appFont(.caption, monospacedDigit: true)
        }
        return VStack(alignment: .leading, spacing: 2) {
            Text(label(r.key)).appFont(.caption, weight: .semibold)
            line(income, r.incomeCents, .inflow)
            line(expense, r.expenseCents, BandText(spec: Theme.outflowSpec))
            line(String(localized: "Saldo"), net, net >= 0 ? .inflow : BandText(spec: Theme.outflowSpec))
        }
        .padding(.horizontal, 8).padding(.vertical, 6)
        .frame(minWidth: 150, alignment: .leading)
        .fixedSize()
        // Transient hover readout: a flat plate, no tile or drop shadow.
        .background(onBand ? Theme.bandBarHover : Theme.systemSurface)
    }

    var body: some View {
        let palette = ChartColorPalette(rawValue: paletteRaw) ?? .girocrab
        let income = String(localized: "Einnahmen")
        let expense = String(localized: "Ausgaben")
        let bars = rows.flatMap { r in
            [Bar(period: label(r.key), kind: income, euros: Double(r.incomeCents) / 100),
             Bar(period: label(r.key), kind: expense, euros: Double(r.expenseCents) / 100)]
        }
        VStack(alignment: .leading, spacing: ViewLayout.sectionSpacing) {
            HStack {
                CardChevron(collapsed: $collapsed)
                Text("Cashflow").appFont(.subheadline, weight: .semibold)
                Spacer()
                if collapsed {
                    if let last = rows.last {
                        let net = last.incomeCents - last.expenseCents
                        Text("\(label(last.key)): \(Money.format(net))")
                            .sensitive(.amounts)
                            .appFont(.subheadline, weight: .semibold, monospacedDigit: true)
                            .foregroundStyle(net >= 0 ? Theme.inflow : Theme.outflow)
                            .fixedSize()
                    }
                } else {
                Menu {
                    Picker("Farbschema", selection: $paletteRaw) {
                        ForEach(ChartColorPalette.allCases) { Text($0.title).tag($0.rawValue) }
                    }
                    .pickerStyle(.inline)
                } label: {
                    Image(systemName: "paintpalette")
                }
                .menuStyle(.borderlessButton).fixedSize()
                .help(Text("Farbschema"))
                .accessibilityLabel(Text("Farbschema"))
                Picker("Zeitraum", selection: $granularity) {
                    Text("Monat").tag(PeriodGranularity.month)
                    Text("Quartal").tag(PeriodGranularity.quarter)
                    Text("Jahr").tag(PeriodGranularity.year)
                }
                .pickerStyle(.segmented).labelsHidden().macFrame(width: 220)
                }
            }
            if !collapsed {
            Chart(bars) { b in
                BarMark(x: .value("Zeitraum", b.period), y: .value("€", b.euros))
                    .foregroundStyle(by: .value("Art", b.kind))
                    .position(by: .value("Art", b.kind))
                    .clipShape(RoundedRectangle(cornerRadius: 5))
                    .opacity(hovered == nil || hovered == b.period ? 1 : 0.4)
            }
            .chartForegroundStyleScale([income: palette.incomeGradient, expense: palette.expenseGradient])
            .chartOverlay { proxy in
                GeometryReader { geo in
                    Color.clear.contentShape(Rectangle())
                        .onTapGesture { point in
                            if let bar = bar(at: point, proxy: proxy, geo: geo) {
                                selectedBar = bar
                            }
                        }
                        .onContinuousHover { phase in
                            switch phase {
                            case .active(let point):
                                let period = Self.period(atX: point.x, y: point.y, proxy: proxy, geo: geo)
                                if hovered != period { hovered = period }
                                let origin = geo.frame(in: .named(HoverCardSpace.name)).origin
                                spot = period.map { HoverCardSpot(id: $0, point: CGPoint(x: origin.x + point.x, y: origin.y + point.y)) }
                            case .ended:
                                if hovered != nil { hovered = nil }
                                if spot != nil { spot = nil }
                            }
                        }
                }
            }
            .chartLegend(.hidden)
            .chartYAxis {
                AxisMarks(position: .leading) { v in
                    AxisGridLine(stroke: StrokeStyle(lineWidth: 0.5, dash: [3, 3]))
                        .foregroundStyle(Theme.border)
                    AxisValueLabel {
                        if let d = v.as(Double.self) { Text(d, format: .number.precision(.fractionLength(0))).appFont(.caption2).fixedSize().sensitive(.amounts) }
                    }
                }
            }
            .chartXAxis {
                AxisMarks { v in
                    AxisGridLine(stroke: StrokeStyle(lineWidth: 0.5, dash: [3, 3]))
                        .foregroundStyle(Theme.border)
                    AxisValueLabel { Text(verbatim: v.as(String.self) ?? "").appFont(.caption2).fixedSize() }
                }
            }
            .frame(height: 124)
            .accessibilityLabel("Cashflow")
            .accessibilityChartDescriptor(BarChartDescriptor(
                title: String(localized: "Cashflow"),
                summary: String(localized: "Einnahmen und Ausgaben je Zeitraum"),
                categoryTitle: String(localized: "Zeitraum"),
                categories: rows.map { label($0.key) },
                valueTitle: String(localized: "Betrag"),
                series: [
                    .init(name: income, values: rows.map { Double($0.incomeCents) / 100 }),
                    .init(name: expense, values: rows.map { Double($0.expenseCents) / 100 }),
                ]
            ))
            HStack(spacing: 14) {
                legendDot(palette.incomeDot, income)
                legendDot(palette.expenseDot, expense)
            }
            .appFont(.caption).foregroundStyle(BandText.secondary)
            .accessibilityHidden(true)   // the chart descriptor names both series
            }
        }
        .hoverCardHost(spot) { period in
            if let row = rows.first(where: { label($0.key) == period }) {
                hoverCard(row, income: income, expense: expense)
            }
        }
        .capturableSheet(item: $selectedBar) { selection in
            CashflowBookingDetailSheet(selection: selection, accountIds: selection.accountIds,
                                       respectInTotal: selection.respectInTotal)
        }
        .flatSection(vertical: collapsed ? 4 : ViewLayout.sectionPadding)
        // Follows the sidebar: overview = all accounts, account/group = its accounts (#731).
        // The calculation context is part of the key: switching between a single
        // account and a group of only that account keeps ids and booking count,
        // but changes proof (#337) vs. totals sums. `totalsVersion` catches the
        // account/group switches that change the effective set without moving
        // the (proof) booking count (invalidateTotals in afterGroupChange/reloadAll).
        .onChange(of: model.vaultRevision) {
            selectedBar = nil
            rows = []
            loadedContext = nil
            loadedGranularity = nil
            hovered = nil
            spot = nil
        }
        .task(id: calculationContext) {
            let context = calculationContext
            let requestedGranularity = granularity
            // calculation context like `currentFilter` (#337): overview, group,
            // kind / bank = overall money figure; a directly requested single
            // account is a proof view and keeps its sums
            if let loaded = await model.cashflow(granularity, count: granularity == .year ? 5 : 6, accountIds: accountIds,
                                                 respectInTotal: model.sidebarSelection?.usesTotalsContext ?? true) {
                guard !Task.isCancelled else { return }
                guard context == calculationContext else { return }
                rows = loaded
                loadedContext = context
                loadedGranularity = requestedGranularity
                hovered = nil
                spot = nil
            }
        }
    }

    private var calculationContext: String {
        "\(granularity)#\(model.vaultRevision)#\(model.bookings.count)#\(accountIds)#\(model.sidebarSelection?.usesTotalsContext ?? true)#\(model.totalsVersion)"
    }

    /// Accounts of the sidebar selection; a category view keeps its account filter.
    private var accountIds: [Int64] {
        model.currentFilter.accountIds
    }
}

// MARK: - Custom period (GitHub #53)

/// Start and end date of the user-defined period.
struct CustomPeriodForm: View {
    @Environment(AppModel.self) private var model
    @State private var from = Date()
    @State private var to = Date()

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Eigener Zeitraum").appFont(.headline)
            Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 8) {
                GridRow {
                    Text("Von")
                    // HIG: prevent invalid input instead of correcting it afterwards.
                    DatePicker("Von", selection: $from, in: ...to, displayedComponents: .date).labelsHidden()
                }
                GridRow {
                    Text("Bis")
                    DatePicker("Bis", selection: $to, in: from..., displayedComponents: .date).labelsHidden()
                }
            }
            HStack {
                Spacer()
                Button("Abbrechen", role: .cancel) { model.showCustomPeriod = false }
                    .keyboardShortcut(.cancelAction)
                Button("Übernehmen") {
                    model.applyCustomPeriod(from: from, to: to)
                    model.showCustomPeriod = false
                }
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(16)
        .frame(minWidth: 280)
        #if os(iOS)
        .presentationDetents([.medium])
        #endif
        .onAppear {
            let a = DateText.date(model.customPeriodFrom) ?? Date()
            let b = DateText.date(model.customPeriodTo) ?? Date()
            (from, to) = a <= b ? (a, b) : (b, a)
        }
    }
}

// MARK: - Split booking

/// Split arithmetic in the booking's direction (cents, positive = same sign as the booking).
enum SplitMath {
    /// The shares offered in one click (#1663), in percent of the booking's amount: the row menu
    /// under „Umsatz aufteilen“ and the buttons in the sheet. Plain shares: 19 % of 87,43 € is
    /// 16,61 €, not the VAT contained in it.
    static let shares: [Int64] = [7, 19, 50]
    /// A share as the UI writes it: „19 %“ (de), "19%" (en).
    static func label(_ percent: Int64) -> String { (Double(percent) / 100).formatted(.percent) }
    /// Show a ledger amount in the booking's direction without negating Int64.min.
    static func amountText(_ cents: Int64, bookingCents: Int64) -> String {
        Money.plainCents(bookingCents < 0 ? -Decimal(cents) : Decimal(cents))
    }

    /// A preset share, formatted in the booking's direction.
    static func presetText(_ percent: Int64, bookingCents: Int64) -> String? {
        splitShareCents(totalCents: bookingCents, numerator: percent, denominator: 100)
            .map { amountText($0, bookingCents: bookingCents) }
    }

    /// An unsplit booking opens with the menu share in the second part.
    /// An existing split opens with its stored amounts and a warning if the total changed.
    static func opening(bookingCents: Int64, stored: [Int64], presetPercent: Int64?)
        -> (amounts: [String], storedPartsDiffer: Bool, ignoredShare: String?) {
        guard !stored.isEmpty else {
            let preset = presetPercent.flatMap { presetText($0, bookingCents: bookingCents) }
            return (["", preset ?? ""], false, nil)
        }
        let amounts = stored.map { amountText($0, bookingCents: bookingCents) }
        return (amounts, !splitAmountsMatch(bookingCents: bookingCents, amounts: stored), presetPercent.map(label))
    }

    /// The part a share button fills (#1663): `target` (the part typed in last) unless it is the
    /// first part or gone, else the last part; nil while there is no part to fill.
    static func pickIndex<ID: Equatable>(ids: [ID], target: ID?) -> Int? {
        if let target, let i = ids.firstIndex(of: target), i > 0 { return i }
        return ids.count > 1 ? ids.count - 1 : nil
    }
}

struct SplitSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @Environment(\.textScale) private var textScale
    let booking: Booking
    /// Share (percent) for the second part of a fresh split, from the row menu (#1663).
    var presetPercent: Int64? = nil

    private struct Part: Identifiable {
        let id = UUID()
        var uuid: String?
        var categoryID: Int64?
        var amount = ""
        var note = ""
        var initialTags: Set<Int64> = []
        var editedTags: Set<Int64>?
        var selectedTags: Set<Int64> { editedTags ?? initialTags }
    }
    @State private var inheritedTags: Set<Int64> = []
    @Environment(\.reportRedaction) private var tagRedaction
    /// The first part keeps the rest (#1663): its amount follows from the others, so the parts
    /// always add up and only what is split off is typed.
    @State private var parts: [Part] = []
    @State private var error: String?
    /// The booking is split already (loaded with the parts).
    @State private var hasSplits = false
    /// The stored split was read (an empty result counts). Until then, and after a failed read,
    /// nothing can be added, picked or saved: a draft must never replace a split it has not seen.
    @State private var loaded = false
    /// The loaded parts no longer add up to the booking (its amount changed after saving): the
    /// first part shows the rest instead of what was stored (#1663), so the sheet says so.
    @State private var storedPartsDiffer = false
    /// The share picked in the row menu, when the booking is split already and it was not
    /// applied (#1663). Not seeing that a booking is split is #1662.
    @State private var ignoredShare: String?
    @FocusState private var focusedPart: UUID?
    /// The part the share buttons fill: the one typed in last, else the last part.
    @State private var pickTarget: UUID?
    /// Removing a split whose parts carry loan links asks first (#2345).
    @State private var confirmRemoveSplit = false

    private var hasPartLoanLinks: Bool {
        booking.parts.contains { $0.loanAccountId != nil }
    }

    /// The booking was deleted or merged while the sheet is open (#2710): nothing can be saved.
    private var gone: Bool { model.goneBookingIDs.contains(booking.id) }

    /// Amount fields hold up to "−1.234.567,89" at every text size (#343).
    private var amountWidth: CGFloat { 120 * textScale }

    @ViewBuilder private func categoryPicker(_ p: Binding<Part>) -> some View {
        Group {
            #if os(macOS)
            SplitCategoryPicker(selection: p.categoryID)
            #else
            Picker("Kategorie", selection: p.categoryID) {
                Text(model.uncategorizedLabel).tag(Int64?.none)
                ForEach(model.categories, id: \.id) { c in Text(c.path).tag(Int64?.some(c.id)) }
            }
            .labelsHidden()
            #endif
        }
        .frame(maxWidth: stacked ? .infinity : 190, alignment: .leading)
        .sensitive(.labels)
    }

    @ViewBuilder private func tagPicker(_ part: Binding<Part>) -> some View {
        if !model.tags.isEmpty && !tagRedaction.contains(.tagNames) {
            Menu {
                ForEach(model.tags, id: \.id) { tag in
                    Toggle(tag.name, isOn: Binding(
                        get: { part.wrappedValue.selectedTags.contains(tag.id) },
                        set: { on in
                            var ids = part.wrappedValue.selectedTags
                            if on { ids.insert(tag.id) } else { ids.remove(tag.id) }
                            part.wrappedValue.editedTags = ids == part.wrappedValue.initialTags ? nil : ids
                        }
                    ))
                }
            } label: {
                Label("Tags", systemImage: part.wrappedValue.selectedTags.isEmpty ? "tag" : "tag.fill")
                    .labelStyle(.iconOnly)
            }
            .fixedSize()
        }
    }

    @ViewBuilder private func amountField(_ p: Binding<Part>, isRest: Bool, draft: SplitDraft) -> some View {
        if isRest {
            // what the parts below leave, never typed (#1663)
            TextField(Money.plain(0), text: .constant(draft.restCents.map { SplitMath.amountText($0, bookingCents: booking.amountCents) } ?? "–"))
                .textFieldStyle(.roundedBorder).multilineTextAlignment(.trailing)
                .appFont(.body, monospacedDigit: true).frame(width: amountWidth)
                .foregroundStyle(draft.restIsNegative ? Theme.warning : Theme.secondary)
                .disabled(true)
                .help("Bekommt automatisch, was die anderen Teile übrig lassen")
                .accessibilityLabel("Rest")
                .sensitive(.amounts)
        } else {
            TextField(Money.plain(0), text: p.amount)
                .textFieldStyle(.roundedBorder).multilineTextAlignment(.trailing)
                .appFont(.body, monospacedDigit: true).frame(width: amountWidth)
                .focused($focusedPart, equals: p.wrappedValue.id)
                .onSubmit { settle(p.wrappedValue.id) }
                .help("Betrag oder Anteil, z. B. „50 %“")
                .sensitive(.amounts)
        }
    }

    private func noteField(_ p: Binding<Part>) -> some View {
        TextField("Notiz", text: p.note).textFieldStyle(.roundedBorder).sensitive()
    }

    @ViewBuilder private func removeButton(_ p: Part, isRest: Bool) -> some View {
        if !isRest, parts.count > 2 {
            Button { parts.removeAll { $0.id == p.id } } label: { Label("Aufteilung entfernen", systemImage: "minus.circle") }
                .labelStyle(.iconOnly)
                .buttonStyle(.borderless)
                .help("Aufteilung entfernen")
        }
    }

    #if os(iOS)
    @Environment(\.horizontalSizeClass) private var sizeClass
    /// iPhone only: a narrow iPad window (Slide Over, Split View) is compact too but keeps the one-line rows.
    private var stacked: Bool { sizeClass == .compact && UIDevice.current.userInterfaceIdiom == .phone }
    #else
    private var stacked: Bool { false }
    #endif

    var body: some View {
        let draft = calculateSplitDraft(bookingCents: booking.amountCents, splitOffTexts: parts.dropFirst().map(\.amount))
        VStack(alignment: .leading, spacing: 14) {
            Text("Umsatz aufteilen").appFont(.title3, weight: .bold)
            let headline = Text("\(booking.merchantName) · \(Money.format(booking.amountCents))")
                .foregroundStyle(BandText.secondary).sensitive([.personal, .amounts])
            // One line while it fits; at large text sizes the share buttons move under the text (#2581).
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) {
                    headline.lineLimit(1).fixedSize(horizontal: true, vertical: false)
                    Spacer(minLength: 8)
                    quickPicks
                }
                VStack(alignment: .leading, spacing: 8) {
                    headline
                    quickPicks
                }
            }
            Grid(alignment: .leading, horizontalSpacing: 8, verticalSpacing: 8) {
                ForEach($parts) { $p in
                    let isRest = p.id == parts.first?.id
                    GridRow {
                        categoryPicker($p)
                        amountField($p, isRest: isRest, draft: draft)
                        if !stacked {
                            HStack { tagPicker($p); noteField($p) }
                            removeButton(p, isRest: isRest)
                        }
                    }
                    if stacked {
                        // iPhone: category and amount share a line, the note and the remove button get their own
                        GridRow {
                            HStack(spacing: 8) { tagPicker($p); noteField($p); removeButton(p, isRest: isRest) }
                                .gridCellColumns(2)
                        }
                    }
                }
            }
            Button {
                let part = Part(initialTags: inheritedTags)
                parts.append(part)
                focusedPart = part.id
            } label: {
                Label("Teil hinzufügen", systemImage: "plus")
            }
            .buttonStyle(.borderless)
            .disabled(!loaded || gone)
            if let ignoredShare {
                Text("Die Buchung ist schon aufgeteilt, deshalb wurde „\(ignoredShare)“ nicht eingetragen.")
                    .appFont(.callout).foregroundStyle(BandText.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if storedPartsDiffer {
                Text("Die gespeicherten Teile ergeben nicht mehr den Betrag der Buchung. Die erste Zeile gleicht die Differenz aus; bitte vor dem Speichern prüfen.")
                    .appFont(.callout).foregroundStyle(Theme.warning)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let problem = draft.problem, error == nil {
                // `.outOfRange` (absurd input) shows the format hint: no new text for a 92-trillion sum
                Text(problem != .zeroPart
                    ? "Teilbeträge sind Beträge wie „43,71“ oder Anteile wie „50 %“."
                    : "Jeder Teil braucht einen Betrag ungleich 0.")
                    .appFont(.callout).foregroundStyle(BandText.secondary)
            }
            if draft.restIsNegative, error == nil {
                Text("Der Rest in der ersten Zeile ist negativ und bucht die anderen Teile gegen. Ist das nicht gewollt, bitte die Beträge prüfen.")
                    .appFont(.callout).foregroundStyle(Theme.warning)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if gone {
                Text("Die Buchung ist nicht mehr vorhanden.").appFont(.callout).foregroundStyle(Theme.negative)
            } else if let error {
                Text(error).appFont(.callout).foregroundStyle(Theme.negative)
            }
            HStack {
                if hasSplits {
                    Button("Aufteilung aufheben", role: .destructive) {
                        if hasPartLoanLinks {
                            confirmRemoveSplit = true
                        } else {
                            error = model.saveSplits([], for: booking)
                            if error == nil { dismiss() }
                        }
                    }
                    .disabled(gone)
                }
                Spacer()
                Button("Abbrechen", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                let toSave = draft.amountsToSave
                Button("Speichern") {
                    guard loaded, !gone, let toSave else { return }
                    let inputs = zip(parts, toSave).map { part, cents in
                        TransactionSplitInput(uuid: part.uuid, categoryId: part.categoryID, amountCents: cents, note: part.note)
                    }
                    var edits: [Int: [Int64]] = [:]
                    for (index, part) in parts.enumerated() {
                        if let ids = part.editedTags { edits[index] = ids.sorted() }
                    }
                    error = model.saveSplits(inputs, for: booking, tagEdits: edits)
                    if error == nil { dismiss() }
                }
                .keyboardShortcut(.defaultAction).buttonStyle(.borderedProminent).disabled(!loaded || toSave == nil || gone)
            }
        }
        .padding(22)
        .macFrame(width: 600)
        .alert("Aufteilung entfernen?", isPresented: $confirmRemoveSplit) {
            Button("Aufteilung aufheben", role: .destructive) {
                guard !gone else { return }
                error = model.saveSplits([], for: booking)
                if error == nil { dismiss() }
            }
            Button("Abbrechen", role: .cancel) {}
        } message: {
            Text("Mindestens ein Teil dieser Buchung ist einem Darlehen zugeordnet. Wenn Sie die Aufteilung aufheben, fällt die Darlehenszuordnung weg.")
        }
        // "50 %" becomes the amount once the field is left (#1663)
        .onChange(of: focusedPart) { old, new in
            if let old { settle(old) }
            if let new { pickTarget = new }
        }
        .task {
            let id = booking.id
            guard let state = try? await model.vaultOffMain({ try $0.splitEditorState(transactionId: id) }) else {
                // never offer a fresh split over one that could not be read
                error = String(localized: "Die bestehende Aufteilung konnte nicht geladen werden.")
                return
            }
            let existing = state.parts
            inheritedTags = Set(state.commonTagIds)
            hasSplits = !existing.isEmpty
            let opening = SplitMath.opening(bookingCents: booking.amountCents, stored: existing.map(\.amountCents), presetPercent: presetPercent)
            storedPartsDiffer = opening.storedPartsDiffer
            ignoredShare = opening.ignoredShare
            if existing.isEmpty {
                parts = [Part(categoryID: booking.categoryId, initialTags: inheritedTags), Part(amount: opening.amounts[1], initialTags: inheritedTags)]
                focusedPart = parts.last?.id
            } else {
                parts = zip(existing, opening.amounts).map { Part(uuid: $0.uuid, categoryID: $0.categoryId, amount: $1, note: $0.note, initialTags: Set(state.tagsByUuid[$0.uuid] ?? [])) }
            }
            loaded = true
        }
    }

    /// A share typed as "50 %" turns into the amount it stands for (#1663); anything else stays.
    private func settle(_ id: UUID) {
        guard let i = parts.firstIndex(where: { $0.id == id }), parts[i].amount.contains("%") else { return }
        let draft = calculateSplitDraft(bookingCents: booking.amountCents, splitOffTexts: [parts[i].amount])
        if let cents = draft.splitOffCents.first ?? nil {
            parts[i].amount = SplitMath.amountText(cents, bookingCents: booking.amountCents)
        }
    }

    /// Next to the booking's amount: one click to split off 7 %, 19 % or 50 % (#1663) into the
    /// part typed in last (else the last part); the odd cent stays with the rest.
    @ViewBuilder
    private var quickPicks: some View {
        let pick = { (percent: Int64) in
            guard let i = SplitMath.pickIndex(ids: parts.map(\.id), target: pickTarget) else { return }
            parts[i].amount = SplitMath.presetText(percent, bookingCents: booking.amountCents) ?? ""
        }
        HStack(spacing: 4) {
            ForEach(SplitMath.shares, id: \.self) { percent in
                let label = SplitMath.label(percent)
                Button { pick(percent) } label: { Text(verbatim: label).lineLimit(1).fixedSize() }
                    .help("\(label) abspalten").accessibilityLabel("\(label) abspalten")
            }
        }
        .buttonStyle(.bordered)
        .appFont(.body)
        .disabled(!loaded)
    }
}

/// Matching rule of the split dialog's category filter (#3807): a contiguous substring
/// of the full path, ignoring case and diacritics.
enum SplitCategoryFilter {
    static func matches(path: String, query: String) -> Bool {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !needle.isEmpty else { return true }
        return path.range(of: needle, options: [.caseInsensitive, .diacriticInsensitive]) != nil
    }
}

#if os(macOS)
/// Category picker of the split dialog (#3807): the popover opens with the search field
/// focused; typing filters all categories by their full path while the list stays visible.
private struct SplitCategoryPicker: View {
    @Environment(AppModel.self) private var model
    @Environment(\.textScale) private var textScale
    @Binding var selection: Int64?
    @State private var open = false
    @State private var query = ""
    @FocusState private var searchFocused: Bool

    /// `Category.id` is positive; this synthetic id lets the unfiltered scroll view
    /// scroll to "Ohne Kategorie" like any other row.
    private static let uncategorizedID: Int64 = -1

    private var selected: GiroCrabCore.Category? {
        guard let id = selection else { return nil }
        return model.categories.first { $0.id == id }
    }

    private var hits: [GiroCrabCore.Category] {
        model.categories.filter { SplitCategoryFilter.matches(path: $0.path, query: query) }
    }

    private var uncategorizedMatches: Bool {
        SplitCategoryFilter.matches(path: model.uncategorizedLabel, query: query)
    }

    var body: some View {
        let hits = self.hits
        let visibleCount = hits.count + (uncategorizedMatches ? 1 : 0)
        let selectedID = selection ?? Self.uncategorizedID
        Button {
            query = ""
            open = true
        } label: {
            HStack(spacing: 6) {
                Image(systemName: selected?.sfSymbol ?? "questionmark.folder")
                    .foregroundStyle(selected.map { Color.readable(hex: $0.colorHex) } ?? Theme.warning)
                    .frame(width: 16 * textScale)
                    .accessibilityHidden(true)
                Text(selected?.path ?? model.uncategorizedLabel)
                    .lineLimit(1)
                    .sensitive(.labels)
                Spacer(minLength: 4)
                Image(systemName: "chevron.down")
                    .appFont(.caption2)
                    .foregroundStyle(Theme.secondary)
                    .accessibilityHidden(true)
            }
            .appFont(.callout)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(Theme.systemSurface))
            .overlay {
                RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(Theme.border, lineWidth: 1)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text("Kategorie"))
        .accessibilityValue(Text(selected?.path ?? model.uncategorizedLabel))
        .capturablePopover(isPresented: $open, arrowEdge: .bottom) {
            popover(hits: hits, visibleCount: visibleCount, selectedID: selectedID)
        }
    }

    private func popover(hits: [GiroCrabCore.Category], visibleCount: Int, selectedID: Int64) -> some View {
        VStack(spacing: 0) {
            PillSearchField(placeholder: "Kategorie suchen …", text: $query, focused: $searchFocused)
                .sensitive(.labels)
                .onKeyPress(.escape) {
                    handleEscape()
                    return .handled
                }
                .padding(10)
            Divider()
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        if uncategorizedMatches {
                            row(title: model.uncategorizedLabel, symbol: "questionmark.folder",
                                color: Theme.warning, selected: selection == nil, id: nil)
                                .id(Self.uncategorizedID)
                        }
                        ForEach(hits, id: \.id) { c in
                            row(title: c.path, symbol: c.sfSymbol, color: Color.readable(hex: c.colorHex),
                                selected: selection == c.id, id: c.id)
                                .id(c.id)
                        }
                        if visibleCount == 0 {
                            Text("Keine Treffer")
                                .appFont(.callout)
                                .foregroundStyle(Theme.secondary)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 28)
                        }
                    }
                    .padding(6)
                }
                .frame(width: 340 * textScale,
                       height: min(360 * textScale, max(84, 12 + CGFloat(visibleCount) * 28 * textScale)))
                .onAppear {
                    DispatchQueue.main.async { searchFocused = true }
                    proxy.scrollTo(selectedID, anchor: .center)
                }
            }
        }
        .onExitCommand { handleEscape() }
        .onDisappear { query = "" }
    }

    private func handleEscape() {
        if query.isEmpty {
            open = false
        } else {
            query = ""
        }
    }

    private func row(title: String, symbol: String, color: Color, selected: Bool, id: Int64?) -> some View {
        Button {
            selection = id
            open = false
        } label: {
            HStack(spacing: 7) {
                Image(systemName: symbol)
                    .foregroundStyle(color)
                    .frame(width: 16 * textScale)
                    .accessibilityHidden(true)
                Text(title)
                    .foregroundStyle(color)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
                    .sensitive(.labels)
                Spacer(minLength: 4)
                if selected {
                    Image(systemName: "checkmark")
                        .foregroundStyle(Theme.accent)
                        .accessibilityHidden(true)
                }
            }
            .appFont(.callout)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background {
                if selected {
                    RoundedRectangle(cornerRadius: 5).fill(Theme.accent.opacity(0.14))
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}
#endif

// MARK: - Transfer templates

struct TransferTemplatesMenu: View {
    @Environment(AppModel.self) private var model
    /// In the standing order form (#1475): applies to and saves from its draft.
    var standing = false
    private var draftName: String { standing ? model.standingDraft.name : model.transferDraft.name }
    private var draftIban: String { standing ? model.standingDraft.iban : model.transferDraft.iban }
    @State private var templates: [TransferTemplate] = []
    @State private var naming = false
    @State private var deleting: TransferTemplate?
    @State private var name = ""

    var body: some View {
        Menu {
            ForEach(templates, id: \.id) { t in
                Button("\(t.name) · \(t.recipientName)") { model.applyTransferTemplate(t, standing: standing) }
            }
            if !templates.isEmpty {
                Divider()
                Menu("Vorlage löschen") {
                    ForEach(templates, id: \.id) { t in
                        Button("\(t.name) …", role: .destructive) { deleting = t }
                    }
                }
            }
            Button("Als Vorlage speichern …", systemImage: "square.and.arrow.down") {
                name = draftName
                naming = true
            }
            .disabled(draftName.trimmingCharacters(in: .whitespaces).isEmpty || draftIban.isEmpty)
        } label: { Label("Vorlagen", systemImage: "doc.on.doc") }
        .menuStyle(.borderlessButton).fixedSize()
        .task { templates = await model.transferTemplates() }
        .confirmationDialog(Text("Vorlage „\(deleting?.name ?? "")“ löschen?"),
                            isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }),
                            titleVisibility: .visible, presenting: deleting) { t in
            Button("Löschen", role: .destructive) { model.deleteTransferTemplate(t.id); Task { templates = await model.transferTemplates() } }
            Button("Abbrechen", role: .cancel) {}
        }
        .alert("Vorlage speichern", isPresented: $naming) {
            TextField("Name der Vorlage", text: $name)
            Button("Speichern") { model.saveTransferTemplate(named: name, standing: standing); Task { templates = await model.transferTemplates() } }
            Button("Abbrechen", role: .cancel) {}
        }
    }
}

import SwiftUI
import GiroCrabCore

/// Which security the price history sheet shows. A price belongs to the security, not to a depot.
struct PriceHistoryRequest: Identifiable {
    /// ISIN, or the key of a position without one (`ValuePosition.position`).
    let position: String
    let name: String
    /// The depots the position was opened from: there the core knows whether a name is a coin.
    let accounts: [Int64]
    /// What a row of several depots stands for, when their holdings are known: they are grouped by WKN, which a coin and
    /// a security may share. Only if all mean the same key, its prices can be changed from here.
    var members: [Member] = []
    var id: String { position }

    struct Member: Hashable {
        let account: Int64
        /// nil: a holding without ISIN and name, which may be anything.
        let position: String?
    }

    /// The key of the stored prices; nil when only a name is known or the row stands for different things.
    func priceKey(in vault: Vault) throws -> String? {
        guard !members.isEmpty else { return try vault.securityPriceKey(accountIds: accounts, position: position) }
        let keys = Set(try members.map { m in try m.position.flatMap { try vault.securityPriceKey(accountIds: [m.account], position: $0) } })
        return keys.count == 1 ? keys.first ?? nil : nil
    }

    /// nil for the cash of a depot: it has no price.
    init?(position: ValuePosition, account: Int64) {
        guard position.position != "cash" else { return nil }
        self.position = position.position
        name = position.name
        accounts = [account]
    }

    /// Every security of a depot, also one without a known price; nil for cash and for things the user named (Sachwerte).
    init?(position p: DepotPosition, accounts: [Int64]) {
        guard !p.isOwnItem, let key = holdingPositionKey(isin: p.holding.isin, name: p.holding.name), key != "cash" else { return nil }
        position = key
        name = p.displayName
        self.accounts = accounts
    }
}

extension ValuePosition {
    /// A security the depot no longer holds. Its cash is none: it has no price to open.
    var isSoldSecurity: Bool { !held && position != "cash" }
}

/// The known prices of one security over the app's period, with its purchases and sales. A position
/// shows no value history of its own: between two fetches it would rest on assumptions
/// (`docs/adr/0015-price-series-vs-value-history.md`). Design: `docs/DEPOT_UND_VERMOEGEN_UI.md`.
struct PriceHistorySheet: View {
    private enum Load {
        case loading
        case failed(String)
        /// `key`: what prices are stored and trades found under (ISIN, `crypto:BTC`). nil: only the name is known, and
        /// matching by name could show those of another security.
        case loaded(PriceSeries, key: String?, imported: PriceCoverage?)
    }

    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @Environment(\.textScale) private var textScale
    let request: PriceHistoryRequest
    @State private var load = Load.loading
    /// The currency the user picked (nil: `preselectedCurrency`).
    @State private var pickedCurrency: String?
    @State private var hover = PriceChartHover()
    /// Directions (`SecurityTradeMark.buy`) hidden by a click on the legend, as long as the sheet is open.
    @State private var hiddenTrades: Set<Bool> = []
    @State private var importing = false
    @State private var editingPrices = false
    /// What the last import or load did.
    @State private var outcome: String?
    /// Counts the clicks on „Nachladen“; the load belongs to the sheet and ends with it.
    @State private var loadRequest = 0
    /// Where the next click goes on, while days are left: only for these prices, and only until stored ones were edited.
    @State private var loadBefore: (key: String, day: String)?
    /// Counts what makes `loadBefore` of a load under way void.
    @State private var loadResets = 0
    /// The newest `reload` decides what is shown; an older one may finish later.
    @State private var reloads = 0

    private var priceKey: String? {
        if case .loaded(_, let key, _) = load { key } else { nil }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(request.name.isEmpty ? request.position : request.name).sensitive(.securityNames).appFont(.headline).lineLimit(2)
            FittingScrollView { content }
            HStack {
                Spacer()
                Button("Fertig") { dismiss() }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        #if os(macOS)
        .frame(width: 640 * textScale)
        #endif
        .atTopOfSheet()
        .task {
            await reload()
            // (developer) `--demo-sheet price-import|stored-prices|loaded-prices`: the sheets of this one, a coin's loaded prices
            if model.options.demoSheetName == "price-import" { importing = true }
            if model.options.demoSheetName == "loaded-prices", model.isDemo, let key = priceKey { await loadMissing(key) }
            if model.options.demoSheetName == "stored-prices", model.isDemo, let key = priceKey {
                if PriceSeries.isCoin(key) { await loadMissing(key) }
                _ = try? await model.vaultOffMain { vault in
                    for p in try vault.securityPriceSeries(key: key).suffix(12) {
                        try vault.setSecurityPrice(key: key, date: p.date, priceMicros: p.priceMicros, currency: p.currency)
                    }
                }
                editingPrices = true
            }
        }
        // closing the sheet cancels it: what was loaded so far stays
        .task(id: loadRequest) {
            guard loadRequest > 0 else { return }
            if let key = await reload() { await loadMissing(key) }
        }
        .capturableSheet(isPresented: $importing) {
            if let key = priceKey {
                PriceImportSheet(key: key, name: request.name) { outcome = $0; Task { await reload() } }.environment(model)
            }
        }
        .capturableSheet(isPresented: $editingPrices, onDismiss: { loadBefore = nil; loadResets += 1; Task { await reload() } }) {
            if let key = priceKey { StoredPricesSheet(key: key, name: request.name).environment(model) }
        }
        // the request names a position of this vault: another vault (demo / own) closes the sheet
        .onChange(of: model.vaultRevision) { dismiss() }
        // changed from the keyboard, the pointer still rests on a day of the old chart
        .onChange(of: pickedCurrency) { hover.day = nil }
        .onChange(of: [model.depotPeriodRange.0, model.depotPeriodRange.1]) { hover.day = nil }
    }

    @ViewBuilder
    private var content: some View {
        switch load {
        case .loading:
            ProgressView().controlSize(.small).frame(maxWidth: .infinity, minHeight: 260)
        case .failed(let message):
            VStack(alignment: .leading, spacing: 6) {
                Label("Kurse konnten nicht geladen werden", systemImage: "exclamationmark.triangle")
                    .appFont(.caption, weight: .semibold).foregroundStyle(Theme.warning)
                Text(message).appFont(.caption2).foregroundStyle(Theme.tertiary).lineLimit(3)
                Button("Erneut versuchen") { Task { await reload() } }.buttonStyle(.borderless).appFont(.caption)
            }
        case .loaded(let all, let key, let importedPrices):
            let currencies = all.currencies
            let (from, to) = model.depotPeriodRange
            let shown = all.cut(from: from, to: to)
            if let currency = pickedCurrency.flatMap({ currencies.contains($0) ? $0 : nil }) ?? all.preselectedCurrency(in: shown) {
                let (drawn, older) = from == nil ? shown.fromFirstPrice(in: currency) : (shown, [])
                chart(drawn, older: older, period: (from, to), currency: currency, currencies: currencies)
            }
            if all.prices.isEmpty {
                note(key == nil
                    ? "Für diese Position ist noch kein Kurs bekannt. Werte können vorhanden sein, ohne Stückzahl ergibt sich daraus aber kein Kurs. Ein Kurs entsteht, sobald ein Abruf Wert und Stückzahl liefert."
                    : "Für diese Position ist noch kein Kurs bekannt. Ein Kurs entsteht, sobald ein Abruf Wert und Stückzahl liefert, oder durch einen Import.")
            }
            priceData(all, key: key, importedPrices)
        }
    }

    @ViewBuilder
    private func chart(_ shown: PriceSeries, older: [SecurityTradeMark], period: (String?, String?), currency: String,
                       currencies: [String]) -> some View {
        // rows of their own: the readout grows under the pointer and must not move the chips or the chart
        HStack(alignment: .top) {
            PriceReadout(prices: shown.prices(in: currency), trades: shown.hiding(hiddenTrades).trades, currency: currency, hover: hover)
            Spacer(minLength: 8)
            currencyPicker(currencies, selected: currency)
        }
        ChartPeriodChips(forDepot: true)
        if shown.isEmpty(in: currency) {
            note(currencies.count > 1
                ? "In diesem Zeitraum gibt es keine Kurse in \(currency). Wählen Sie einen längeren Zeitraum oder eine andere Währung."
                : "In diesem Zeitraum gibt es keine Kurse in \(currency). Wählen Sie einen längeren Zeitraum.")
                .frame(maxWidth: .infinity, minHeight: 260)
        } else {
            PriceSeriesChart(series: shown, currency: currency, period: period, hiddenTrades: hiddenTrades, hover: hover)
                .frame(height: 260).sensitive(.amounts)
            legend(shown.trades, currency: currency)
        }
        olderTrades(older)
        note("Kurs je Stück, nicht der Wert der Position. Ist länger als eine Woche kein Kurs bekannt, ist die Linie unterbrochen.")
    }

    /// Where the prices come from and how the user adds or corrects them.
    @ViewBuilder
    private func priceData(_ all: PriceSeries, key: String?, _ importedPrices: PriceCoverage?) -> some View {
        if key == nil {
            note("Diese Position lässt sich keiner Kursreihe eindeutig zuordnen, etwa weil die ISIN fehlt. Käufe und Verkäufe werden deshalb nicht angezeigt, und Kurse lassen sich nicht importieren.")
        } else {
            Divider()
            let stored = PriceSeries.stored(all.prices)
            if let summary = importedPrices.flatMap(PriceSeries.importSummary) {
                Text(verbatim: summary).sensitive(.amounts).appFont(.caption).foregroundStyle(Theme.secondary)
            }
            // side by side where the width allows
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 10) { priceButtons(key: key, stored: stored.count) }
                VStack(alignment: .leading, spacing: 8) { priceButtons(key: key, stored: stored.count) }
            }
            if let outcome {
                Text(verbatim: outcome).appFont(.caption).foregroundStyle(Theme.secondary).fixedSize(horizontal: false, vertical: true)
            }
            if PriceSeries.isCoin(key) {
                note("„Nachladen“ holt die Tageskurse in Euro von einem Kursdienst im Internet. Gesendet werden nur das Kürzel und die Tage, keine Mengen oder Beträge.")
            }
        }
    }

    @ViewBuilder
    private func priceButtons(key: String?, stored: Int) -> some View {
        if let key, PriceSeries.isCoin(key) {
            HStack(spacing: 6) {
                Button("Fehlende Kurse nachladen", systemImage: "arrow.down.circle") { loadRequest += 1 }
                    .disabled(model.cryptoStore.loadingPrices)
                if model.cryptoStore.loadingPrices { ProgressView().controlSize(.small) }
            }
        }
        Button("Kurse importieren …", systemImage: "square.and.arrow.down") { Task { if await reload() != nil { importing = true } } }
        if stored > 0 {
            Button("Gespeicherte Kurse (\(stored.formatted())) …", systemImage: "list.bullet") {
                outcome = nil // may not hold any more after a correction
                Task { if await reload() != nil { editingPrices = true } }
            }
        }
    }

    /// Only with prices in several currencies: they never share an axis.
    @ViewBuilder
    private func currencyPicker(_ currencies: [String], selected: String) -> some View {
        if currencies.count > 1 {
            Picker("Währung", selection: Binding(get: { selected }, set: { pickedCurrency = $0 })) {
                ForEach(currencies, id: \.self) { Text(verbatim: $0).tag($0) }
            }
            .pickerStyle(.segmented).labelsHidden().fixedSize()
        }
    }

    @ViewBuilder
    private func legend(_ trades: [SecurityTradeMark], currency: String) -> some View {
        if !trades.isEmpty {
            HStack(spacing: 8) {
                if trades.contains(where: \.buy) { toggle("Kauf", "triangle.fill", buy: true) }
                if trades.contains(where: { !$0.buy }) { toggle("Verkauf", "diamond.fill", buy: false) }
            }
        }
        let others = Set(trades.filter { !hiddenTrades.contains($0.buy) }.map(\.currency)).subtracting([currency]).sorted()
        if !others.isEmpty {
            note("Käufe und Verkäufe in \(others.joined(separator: ", ")) stehen am unteren Rand: Sie werden nicht in \(currency) umgerechnet.")
        }
    }

    /// The trades before the first price, which "Max" leaves out.
    @ViewBuilder
    private func olderTrades(_ older: [SecurityTradeMark]) -> some View {
        if let first = older.first {
            let since = DateText.medium(first.date)
            Group {
                if older.count == 1 {
                    note("Nicht im Diagramm, weil vor dem ersten bekannten Kurs: \(PriceSeries.description(first)).")
                } else if older.allSatisfy(\.buy) {
                    note("Nicht im Diagramm, weil vor dem ersten bekannten Kurs: \(older.count) Käufe seit \(since).")
                } else {
                    note("Nicht im Diagramm, weil vor dem ersten bekannten Kurs: \(older.count) Käufe und Verkäufe seit \(since).")
                }
            }
            .sensitive(.amounts)
        }
    }

    /// A legend entry that hides and shows its marks, like the years of the distributions chart.
    private func toggle(_ title: LocalizedStringResource, _ symbol: String, buy: Bool) -> some View {
        let on = !hiddenTrades.contains(buy)
        let shown = Binding(get: { on }, set: { if $0 { hiddenTrades.remove(buy) } else { hiddenTrades.insert(buy) } })
        return Button { shown.wrappedValue.toggle() } label: {
            HStack(spacing: 5) {
                Image(systemName: symbol).font(.system(size: 10))
                    .foregroundStyle(on ? PriceSeriesChart.color(buy: buy) : Theme.tertiary.opacity(0.4))
                Text(title).appFont(.caption, weight: .medium).foregroundStyle(on ? Theme.text : Theme.tertiary.opacity(0.55))
            }
            .padding(.horizontal, 9).padding(.vertical, 4)
            .background(Capsule().fill(Theme.rowAlternate).opacity(on ? 1 : 0))
            .overlay(Capsule().strokeBorder(Theme.tertiary.opacity(on ? 0.5 : 0.3), lineWidth: 1))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .help(on ? "„\(String(localized: title))“ ausblenden" : "„\(String(localized: title))“ einblenden")
        .accessibilityRepresentation { Toggle(isOn: shown) { Text(title) } }
    }

    private func note(_ text: LocalizedStringKey) -> some View {
        Text(text).appFont(.caption).foregroundStyle(Theme.secondary).fixedSize(horizontal: false, vertical: true)
    }

    private func loadMissing(_ key: String) async {
        outcome = nil
        let resets = loadResets
        let before = loadBefore.flatMap { $0.key == key ? $0.day : nil }
        guard let done = await model.loadMissingPrices(key: key, before: before) else { return }
        outcome = done.text
        loadBefore = resets == loadResets ? done.next.map { (key, $0) } : nil
        await reload()
    }

    /// The key of the prices that may be changed now. Loading, importing and editing ask for it again: the holdings may
    /// have changed since the sheet opened. nil: none, or the vault was locked or swapped meanwhile.
    @discardableResult
    private func reload() async -> String? {
        let request = request
        reloads += 1
        let current = reloads
        do {
            let loaded = try await model.vaultOffMain {
                let stored = try request.priceKey(in: $0), key = stored ?? request.position
                return (series: PriceSeries(prices: try $0.securityPriceSeries(key: key), trades: try $0.securityTradeMarks(key: key)),
                        key: stored, imported: try stored.map($0.importedPriceCoverage))
            }
            // nil: locked or swapped meanwhile
            guard !Task.isCancelled, let loaded else { return nil }
            if current == reloads { load = .loaded(loaded.series, key: loaded.key, imported: loaded.imported) }
            return loaded.key
        } catch {
            guard !Task.isCancelled else { return nil }
            if current == reloads { load = .failed(describe(error)) }
            return nil
        }
    }
}

/// A position no longer held, with the depot it was in (`depot`: named where a list spans several).
struct SoldPosition: Identifiable {
    let accountId: Int64
    var depot: String?
    let value: ValuePosition
    var id: String { "\(accountId)-\(value.position)" }

    /// The search of the tables: every word in the name or the key (ISIN).
    func matches(_ query: String) -> Bool {
        DepotMetrics.matches(query: query, fields: [value.name, value.position])
    }
}

/// Positions of a depot that are no longer held but have a value history (#578), collapsed below
/// the positions table; each opens its price history.
struct SoldPositionsSection: View {
    let positions: [SoldPosition]
    let open: (SoldPosition) -> Void
    @AppStorage("depotSoldPositionsExpanded") private var expanded = false

    var body: some View {
        DisclosureGroup(isExpanded: $expanded) {
            VStack(spacing: 0) {
                ForEach(positions) { p in
                    Button { open(p) } label: { row(p) }
                        .buttonStyle(.plain)
                        .help("Kursverlauf anzeigen")
                    if p.id != positions.last?.id { Divider() }
                }
            }
            .padding(.top, 6)
        } label: {
            Text("Verkaufte Positionen (\(positions.count))").appFont(.callout, weight: .semibold)
        }
        .padding(.horizontal, 4)
    }

    private func row(_ sold: SoldPosition) -> some View {
        let p = sold.value
        return HStack(spacing: 10) {
            Text(p.name.isEmpty ? p.position : p.name).sensitive(.securityNames).lineLimit(1)
            if let depot = sold.depot { Text(depot).sensitive().foregroundStyle(Theme.tertiary).lineLimit(1) }
            Spacer(minLength: 8)
            Text(soldText(p)).foregroundStyle(Theme.secondary).lineLimit(1).fixedSize()
            Image(systemName: "chart.xyaxis.line").foregroundStyle(Theme.secondary)
        }
        .appFont(.callout, monospacedDigit: true)
        .padding(.vertical, 6)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityHint(Text("Kursverlauf anzeigen"))
    }

    /// "verkauft 12.03.2025" after a closing 0, else "zuletzt 12.03.2025" (no longer reported).
    private func soldText(_ p: ValuePosition) -> String {
        p.lastValueCents == 0
            ? String(localized: "verkauft \(DateText.medium(p.lastDate))")
            : String(localized: "zuletzt \(DateText.medium(p.lastDate))")
    }
}

/// The last known price of the period, or what is known on the day under the pointer.
private struct PriceReadout: View {
    let prices: [SecurityPricePoint]
    let trades: [SecurityTradeMark]
    let currency: String
    let hover: PriceChartHover

    var body: some View {
        let hoveredDay = hover.day
        let price = hoveredDay.map { day in prices.first { $0.date == day } } ?? prices.last
        return VStack(alignment: .leading, spacing: 2) {
            Group {
                if let price {
                    Text(PriceSeries.format(price.priceMicros, currency)).sensitive(.amounts)
                } else {
                    Text("kein Kurs bekannt").foregroundStyle(Theme.secondary)
                }
            }
            .appFont(.title3, weight: .semibold, monospacedDigit: true)
            if let day = hoveredDay ?? price?.date {
                HStack(spacing: 4) {
                    Text(DateText.medium(day))
                    if let source = price.flatMap({ PriceSeries.title(source: $0.source) }) { Text(verbatim: "· \(source)") }
                    if hoveredDay != nil {
                        ForEach(Array(trades.filter { $0.date == day }.enumerated()), id: \.offset) { _, trade in
                            let at = PriceSeries.format(trade.priceMicros, trade.currency)
                            Text(trade.buy ? "· Kauf zu \(at)" : "· Verkauf zu \(at)").sensitive(.amounts)
                                .foregroundStyle(PriceSeriesChart.color(buy: trade.buy))
                        }
                    }
                }
                .appFont(.caption, monospacedDigit: true).foregroundStyle(Theme.secondary).lineLimit(1)
            }
        }
    }
}

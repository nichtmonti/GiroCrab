import SwiftUI
import GiroCrabCore

/// „Gespeicherte Kurse“: the imported, loaded and typed-in prices of a security, newest first. A price can be overwritten by
/// hand or deleted; the prices of depot fetches are not stored and not listed. Opened from `PriceHistorySheet`.
/// Design: `docs/DEPOT_UND_VERMOEGEN_UI.md`.
struct StoredPricesSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @Environment(\.privacyModeRedaction) private var redaction
    /// ISIN, or `crypto:BTC` for a coin.
    let key: String
    let name: String

    @State private var prices: [SecurityPricePoint]?
    @State private var query = ""
    @State private var editing: String?
    @State private var text = ""
    @State private var deleting: SecurityPricePoint?
    /// The days with an imported price, whatever the search shows; also those a typed-in price covers.
    @State private var importedDays: [String] = []
    @State private var deletingImported = false
    /// The same for the loaded prices of a coin.
    @State private var loadedDays: [String] = []
    @State private var deletingLoaded = false
    @State private var busy = false
    @State private var error: String?
    /// The vault the sheet was opened for: a change never reaches another one.
    @State private var pin: VaultPin?

    private var coin: Bool { PriceSeries.isCoin(key) }

    /// Nobody changes a price they cannot see.
    private var locked: Bool { redaction.effective.contains(.amounts) }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Gespeicherte Kurse").appFont(.headline)
            Text(name).sensitive(.securityNames).appFont(.callout).foregroundStyle(Theme.secondary).lineLimit(2)
            Text(coin ? "Nachgeladene, importierte und von Hand eingetragene Kurse. Ein von Hand eingetragener Kurs gilt auch nach dem nächsten Import oder Nachladen weiter."
                : "Importierte und von Hand eingetragene Kurse. Ein von Hand eingetragener Kurs gilt auch nach dem nächsten Import weiter.")
                .appFont(.caption).foregroundStyle(Theme.secondary).fixedSize(horizontal: false, vertical: true)
            TextField("Datum suchen", text: $query, prompt: Text("Datum suchen, z. B. \(DateText.medium("2026-03-12").suffix(7))"))
                .textFieldStyle(.roundedBorder)
            list
            if let error { Text(error).appFont(.caption).foregroundStyle(Theme.negative) }
            HStack(alignment: .bottom) {
                VStack(alignment: .leading, spacing: 8) {
                    if !importedDays.isEmpty {
                        deleteAllButton("Alle importierten Kurse löschen …", title: Self.importedTitle(importedDays.count), asking: $deletingImported,
                                        message: coin ? "Das gilt für alle Bestände dieser Kryptowährung. Nachgeladene und von Hand eingetragene Kurse und Kurse aus dem Depotabruf bleiben. Ein neuer Import kann die gelöschten Kurse zurückbringen."
                                            : "Das gilt für alle Depots mit diesem Wertpapier. Von Hand eingetragene Kurse und Kurse aus dem Depotabruf bleiben. Ein neuer Import kann die gelöschten Kurse zurückbringen.") {
                            deleteImported(importedDays)
                        }
                    }
                    if !loadedDays.isEmpty {
                        deleteAllButton("Alle nachgeladenen Kurse löschen …", title: Self.loadedTitle(loadedDays.count), asking: $deletingLoaded,
                                        message: "Das gilt für alle Bestände dieser Kryptowährung. Importierte und von Hand eingetragene Kurse und Kurse aus dem Depotabruf bleiben. „Fehlende Kurse nachladen“ kann die gelöschten Kurse wieder holen.") {
                            deleteLoaded(loadedDays)
                        }
                    }
                }
                Spacer()
                Button("Fertig") { dismiss() }.keyboardShortcut(editing == nil ? .defaultAction : nil).disabled(busy)
            }
        }
        .padding(20).macFrame(width: 480, height: 520)
        .interactiveDismissDisabled(busy)
        .confirmationDialog("Kurs vom \(deleting.map { DateText.medium($0.date) } ?? "") löschen?",
                            isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }),
                            titleVisibility: .visible, presenting: deleting) { price in
            Button("Löschen", role: .destructive) { delete(price) }
            Button("Abbrechen", role: .cancel) {}
        } message: { _ in
            Text(coin ? "Der Tag hat danach keinen gespeicherten Kurs mehr. Ein neuer Import oder erneutes Nachladen kann ihn zurückbringen."
                : "Der Tag hat danach keinen gespeicherten Kurs mehr. Ein neuer Import kann ihn zurückbringen.")
        }
        // privacy mode switched on over an open correction or confirmation
        .onChange(of: locked) {
            guard locked else { return }
            editing = nil
            deleting = nil
            deletingImported = false
            deletingLoaded = false
        }
        .task {
            pin = model.pinVault()
            await reload()
        }
    }

    private func deleteAllButton(_ label: LocalizedStringKey, title: String, asking: Binding<Bool>, message: LocalizedStringKey,
                                 delete: @escaping () -> Void) -> some View {
        Button(label, role: .destructive) { asking.wrappedValue = true }
            .disabled(busy || locked)
            .confirmationDialog(title, isPresented: asking, titleVisibility: .visible) {
                Button("Löschen", role: .destructive, action: delete)
                Button("Abbrechen", role: .cancel) {}
            } message: {
                Text(message)
            }
    }

    @ViewBuilder
    private var list: some View {
        if let prices {
            let shown = Self.matching(prices, query)
            if shown.isEmpty {
                ContentUnavailableView(prices.isEmpty ? "Keine gespeicherten Kurse" : "Keine Treffer", systemImage: "chart.xyaxis.line")
                    .frame(maxHeight: .infinity)
            } else {
                List(shown, id: \.date) { price in
                    if editing == price.date { editor(price) } else { row(price) }
                }
                .listStyle(.plain)
            }
        } else {
            ProgressView().controlSize(.small).frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func row(_ price: SecurityPricePoint) -> some View {
        HStack(spacing: 10) {
            Text(DateText.medium(price.date))
            Text(verbatim: PriceSeries.title(source: price.source) ?? "").foregroundStyle(Theme.tertiary)
            Spacer(minLength: 8)
            Text(PriceSeries.format(price.priceMicros, price.currency)).sensitive(.amounts)
            Group {
                Button("Kurs vom \(DateText.medium(price.date)) ändern", systemImage: "pencil") {
                    text = PriceSeries.editable(price.priceMicros)
                    editing = price.date
                    error = nil
                }
                Button("Kurs vom \(DateText.medium(price.date)) löschen", systemImage: "trash") { deleting = price }
            }
            .labelStyle(.iconOnly).buttonStyle(.borderless)
            .disabled(busy || locked)
        }
        .appFont(.callout, monospacedDigit: true)
    }

    private func editor(_ price: SecurityPricePoint) -> some View {
        let micros = PriceSeries.parse(text)
        return HStack(spacing: 10) {
            Text(DateText.medium(price.date))
            TextField("Kurs vom \(DateText.medium(price.date))", text: $text).labelsHidden()
                .textFieldStyle(.roundedBorder).sensitive(.amounts)
                .onSubmit { if let micros { save(price, micros) } }
            Text(verbatim: price.currency).foregroundStyle(Theme.secondary)
            Button("Abbrechen", role: .cancel) { editing = nil }.keyboardShortcut(.cancelAction)
            Button("Speichern") { if let micros { save(price, micros) } }
                .keyboardShortcut(.defaultAction).disabled(busy || locked || micros == nil)
        }
        .buttonStyle(.borderless)
        .appFont(.callout, monospacedDigit: true)
    }

    /// Prices whose date, as shown, contains the text.
    static func matching(_ prices: [SecurityPricePoint], _ query: String) -> [SecurityPricePoint] {
        let query = query.trimmingCharacters(in: .whitespaces)
        return query.isEmpty ? prices : prices.filter { DateText.medium($0.date).contains(query) || $0.date.contains(query) }
    }

    private func reload() async {
        guard let pin else { return }
        let key = key
        do {
            let loaded = try await pin.run {
                (prices: PriceSeries.stored(try $0.securityPriceSeries(key: key)), imported: try $0.importedPriceDays(key: key),
                 loaded: try $0.loadedPriceDays(key: key))
            }
            prices = loaded.prices.reversed()
            importedDays = loaded.imported
            loadedDays = loaded.loaded
        } catch {
            prices = prices ?? []
            self.error = describe(error)
        }
    }

    private func save(_ price: SecurityPricePoint, _ micros: Int64) {
        guard micros != price.priceMicros else { editing = nil; return }
        let key = key
        change { try $0.setSecurityPrice(key: key, date: price.date, priceMicros: micros, currency: price.currency) }
    }

    private func delete(_ price: SecurityPricePoint) {
        let key = key
        change { try $0.deleteSecurityPrice(key: key, date: price.date) }
    }

    private static func importedTitle(_ days: Int) -> String {
        days == 1 ? String(localized: "Den importierten Kurs von 1 Tag löschen?")
            : String(localized: "Die importierten Kurse von \(days.formatted()) Tagen löschen?")
    }

    private static func loadedTitle(_ days: Int) -> String {
        days == 1 ? String(localized: "Den nachgeladenen Kurs von 1 Tag löschen?")
            : String(localized: "Die nachgeladenen Kurse von \(days.formatted()) Tagen löschen?")
    }

    /// `confirmed`: the days the question counted. The core deletes nothing if they are others by now.
    private func deleteImported(_ confirmed: [String]) {
        let key = key
        change { _ = try $0.deleteImportedPrices(key: key, confirmed: confirmed) }
    }

    private func deleteLoaded(_ confirmed: [String]) {
        let key = key
        change { _ = try $0.deleteLoadedPrices(key: key, confirmed: confirmed) }
    }

    private func change(_ work: @escaping @Sendable (Vault) throws -> Void) {
        guard let pin, !busy, !locked else { return }
        guard model.isCurrent(pin) else { dismiss(); return }
        busy = true
        error = nil
        Task {
            defer { busy = false }
            do {
                try await pin.run(work)
                editing = nil
                await reload()
            } catch {
                await reload() // what is stored may have changed meanwhile
                if case CoreError.InvalidInput(let reason) = error { self.error = reason } else { self.error = describe(error) }
            }
        }
    }
}

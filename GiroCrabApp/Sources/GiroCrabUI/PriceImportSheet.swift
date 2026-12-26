import SwiftUI
#if canImport(AppKit)
import AppKit
#endif
import UniformTypeIdentifiers
import GiroCrabCore

/// „Kurse importieren“: reads the prices of one security from a file or the clipboard, shows what would change and stores them only
/// after „Übernehmen“. Opened from the price history (`PriceHistorySheet`), which names the security.
/// Design: `docs/DEPOT_UND_VERMOEGEN_UI.md`.
struct PriceImportSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @Environment(\.privacyModeRedaction) private var privacyMode
    @Environment(\.reportRedaction) private var redaction
    /// ISIN, or `crypto:BTC` for a coin.
    let key: String
    let name: String
    /// Called after an import, with what it did.
    let onImported: (String) -> Void

    @State private var picking = false
    @State private var draft = PriceImportDraft()
    @State private var holdingCurrency: String?
    /// How far back the price page goes; the choice ends with the sheet. nil until the start of the position is read.
    @State private var range: PricePageRange?
    @State private var confirming = false
    /// The code typed after „Andere …“; nil: a currency of the list.
    @State private var typedCurrency: String?

    /// Nobody changes prices they cannot see (as in `StoredPricesSheet`).
    private var locked: Bool { privacyMode.effective.contains(.amounts) }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Kurse importieren").appFont(.headline)
            Text(name).sensitive(.securityNames).appFont(.callout).foregroundStyle(Theme.secondary).lineLimit(2)
            FittingScrollView {
                if let source = draft.source, draft.asksCurrency || draft.choice != nil || draft.loading || draft.error == nil { chosen(source) } else { steps }
                if draft.asksCurrency { currencyPicker }
                if let choice = draft.choice, !choice.preview.needsCurrency { result(choice) }
                if let error = draft.error { warning(Text(error)) }
            }
            HStack {
                Button("Abbrechen", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction).disabled(draft.busy)
                Spacer()
                if draft.busy { ProgressView().controlSize(.small) }
                Button("Übernehmen") { if draft.choice?.removed ?? 0 > 0 { confirming = true } else { save() } }
                    .buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
                    .disabled(locked || draft.busy || draft.choice?.canImport != true)
            }
        }
        .padding(20).macFrame(width: 520).atTopOfSheet()
        .interactiveDismissDisabled(draft.busy)
        .fileImporter(isPresented: $picking, allowedContentTypes: [.commaSeparatedText, .tabSeparatedText, .json, .plainText, .data]) { result in
            switch result {
            case .success(let url): read(url)
            case .failure: unreadable()
            }
        }
        .confirmationDialog(removedTitle, isPresented: $confirming, titleVisibility: .visible) {
            Button("Ersetzen und löschen", role: .destructive) { save() }
            Button("Abbrechen", role: .cancel) {}
        } message: {
            Text("Für diese Tage ist ein importierter Kurs gespeichert, in der Datei steht aber keiner. Von Hand eingetragene Kurse bleiben.")
        }
        .onChange(of: locked) { if locked { confirming = false } }
        .task {
            let pin = model.pinVault()
            draft.open(key, in: pin)
            let key = key
            holdingCurrency = (try? await pin?.run { try $0.securityHoldingCurrency(key: key) }) ?? nil
            range = PricePageRange(start: (try? await pin?.run { try $0.securityHistoryStart(key: key) }) ?? nil)
        }
    }

    // MARK: parts

    /// The way to the data: symbol, price page in the browser, reading it in. The last step works without the others.
    private var steps: some View {
        let ticker = model.ticker(for: key), coin = PriceSeries.isCoin(key)
        let page = ticker.flatMap { symbol in range.flatMap { PricePageLink.dailyPrices(symbol: symbol, years: $0.years) } }
        return VStack(alignment: .leading, spacing: 14) {
            // without a symbol for the page of a coin only its last step is left
            if !coin || ticker != nil { pageSteps(ticker: ticker, coin: coin, page: page) }
            step(coin && ticker == nil ? nil : 3) {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 10) { sourceButtons }
                    VStack(alignment: .leading, spacing: 8) { sourceButtons }
                }
                .disabled(draft.busy)
                note("Auch eine CSV-Datei mit Datum und Kurs.")
            }
        }
    }

    @ViewBuilder
    private func pageSteps(ticker: String?, coin: Bool, page: URL?) -> some View {
        step(1) {
            if let ticker {
                Text("Tickersymbol \(ticker)").sensitive().appFont(.callout, weight: .semibold)
                if !coin { note("Änderbar unter „Stammdaten bearbeiten“.") }
            } else {
                Text("Kein Tickersymbol").appFont(.callout, weight: .semibold).foregroundStyle(Theme.warning)
                note("Unter „Stammdaten bearbeiten“ eintragen oder ermitteln.")
            }
        }
        step(2) {
            Button("Kursseite bei Yahoo öffnen", systemImage: "safari") { if let page { openURL(page) } }
                .disabled(page == nil || !model.exportAllowed)
                .help("Öffnet die Seite im Browser. Der Anbieter sieht das Tickersymbol und den Zeitraum, keine Beträge.")
            if let range {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 8) { rangeLine(range) }
                    VStack(alignment: .leading, spacing: 4) { rangeLine(range) }
                }
            }
            #if os(macOS)
            note("Dort alles kopieren (⌘A, ⌘C) oder die Seite als Datei sichern.")
            #else
            note("Dort alles auswählen und kopieren oder die Seite als Datei sichern.")
            #endif
        }
    }

    @ViewBuilder
    private func rangeLine(_ range: PricePageRange) -> some View {
        note(range.years == 1 ? "Tageskurse des letzten Jahres" : "Tageskurse der letzten \(range.years.formatted()) Jahre")
        if range.offersChoice {
            Picker("Zeitraum der Kursseite", selection: Binding(get: { range.most }, set: { self.range?.most = $0 })) {
                Text(range.fittingTitle).tag(false)
                Text("Maximal (\(PricePageLink.mostYears.formatted()) Jahre)").tag(true)
            }
            .pickerStyle(.menu).labelsHidden().controlSize(.small).fixedSize().menuPickerFlushLeft()
        }
    }

    @ViewBuilder
    private var sourceButtons: some View {
        // the clipboard is read on this click or ⌘V only
        #if os(macOS)
        Button("Aus Zwischenablage einfügen", systemImage: "doc.on.clipboard") { paste(Self.clipboardText()) }
            .keyboardShortcut("v", modifiers: .command)
        #else
        PaymentPasteButton { paste($0) }
            // the system button has no baseline of its own: that of its text, for the number of the step
            .alignmentGuide(.firstTextBaseline) { $0.height / 2 + 5 }
        #endif
        Button("Datei wählen …", systemImage: "doc") { picking = true }
    }

    /// `number`: nil for a step on its own.
    private func step(_ number: Int?, @ViewBuilder _ content: () -> some View) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            if let number {
                Text(verbatim: "\(number)").appFont(.caption, weight: .semibold, monospacedDigit: true).foregroundStyle(Theme.secondary)
                    .padding(.horizontal, 7).padding(.vertical, 3).background(Circle().fill(Theme.secondary.opacity(0.15)))
            }
            VStack(alignment: .leading, spacing: 4) { content() }
        }
    }

    /// Once data is read the steps give way to the preview; the button brings them back.
    private func chosen(_ source: PriceImportDraft.Source) -> some View {
        HStack(spacing: 10) {
            Text(source.name).sensitive().appFont(.callout).lineLimit(1).truncationMode(.middle)
            Spacer(minLength: 8)
            Button("Andere Daten …") { draft.show(nil) }.fixedSize().disabled(draft.busy)
        }
    }

    private var currencyPicker: some View {
        VStack(alignment: .leading, spacing: 6) {
            Picker("Währung der Kurse", selection: Binding(get: { typedCurrency == nil ? draft.currency : OfflineAccountOptions.otherTag }, set: pick)) {
                Text("Bitte wählen").tag("")
                ForEach(currencyChoices, id: \.self) { Text(verbatim: $0).tag($0) }
                Text("Andere …").tag(OfflineAccountOptions.otherTag)
            }
            .fixedSize().menuPickerFlushLeft().disabled(draft.saving)
            if let typedCurrency {
                TextField("ISO-Code", text: Binding(get: { typedCurrency }, set: type), prompt: Text("JPY"))
                    .textFieldStyle(.roundedBorder).frame(maxWidth: 120).disabled(draft.saving)
                if typedCurrency.trimmingCharacters(in: .whitespaces).count > 2, PriceImportDraft.currencyCode(typed: typedCurrency) == nil {
                    warning(Text("Diesen Währungscode gibt es nicht."))
                }
            }
            note("Die Datei nennt keine Währung.")
        }
        .onDisappear { typedCurrency = nil } // other data: the choice starts over
    }

    private func pick(_ tag: String) {
        let other = tag == OfflineAccountOptions.otherTag
        typedCurrency = other ? "" : nil
        draft.pick(currency: other ? "" : tag)
    }

    /// No currency until the code is a known one.
    private func type(_ text: String) {
        typedCurrency = text
        let code = PriceImportDraft.currencyCode(typed: text) ?? ""
        if code != draft.currency { draft.pick(currency: code) }
    }

    private var currencyChoices: [String] {
        var seen = Set<String>()
        return ([holdingCurrency ?? ""] + OfflineAccountOptions.currencies).filter { !$0.isEmpty && seen.insert($0).inserted }
    }

    @ViewBuilder
    private func result(_ choice: PriceImportChoice) -> some View {
        let p = choice.preview
        Divider()
        VStack(alignment: .leading, spacing: 6) {
            Text("Vorschau: Es ist noch nichts gespeichert.").appFont(.callout, weight: .semibold)
            if let from = p.dateFrom, let to = p.dateTo {
                line("Zeitraum", "\(DateText.medium(from)) – \(DateText.medium(to))")
                line("Währung", p.currencies.joined(separator: ", "))
            }
            if let first = p.samples.first {
                line("Erster Kurs", PriceSeries.format(first.priceMicros, first.currency), .amounts)
            }
            line("Neue Kurse", p.newPrices.formatted())
            line("Geänderte Kurse", p.overwritten.formatted())
            line("Unveränderte Kurse", p.unchanged.formatted())
            if p.rejected > 0 { issues(p) }
        }
        if !p.note.isEmpty { note("Umgerechnet: \(p.note)") }
        if let own = p.differsFromHolding {
            warning(Text("Die Kurse sind nicht in \(own) wie die Position. Es wird nichts umgerechnet. Prüfen Sie, ob es die richtige Börse ist."))
        }
        if let symbol = p.fileSymbol, let ticker = model.ticker(for: key), ticker != symbol {
            warning(Text("Die Datei nennt das Symbol \(redaction.masking(symbol)), gespeichert ist \(redaction.masking(ticker)). Prüfen Sie, ob es die richtige Datei ist."))
        }
        if choice.isEmpty {
            warning(Text("Die Datei enthält keinen Kurs, der sich übernehmen lässt."))
        } else {
            mode(choice)
        }
    }

    /// Add or replace: only where imported prices exist.
    @ViewBuilder
    private func mode(_ choice: PriceImportChoice) -> some View {
        if choice.hasStored {
            Divider()
            VStack(alignment: .leading, spacing: 8) {
                Text("Bereits importierte Kurse").appFont(.callout, weight: .semibold)
                if choice.mustReplace {
                    note("Die Kurse der Datei haben eine andere Stückelung als die gespeicherten, z. B. nach einem Aktiensplit. Sie können die importierten Kurse nur vollständig ersetzen.")
                } else {
                    Picker("Bereits importierte Kurse", selection: Binding(get: { choice.wantsReplace }, set: { draft.choice?.wantsReplace = $0 })) {
                        Text("Ergänzen").tag(false)
                        Text("Ersetzen").tag(true)
                    }
                    .pickerStyle(.segmented).labelsHidden().fixedSize()
                }
                if !choice.replaces {
                    note("Neue Tage kommen dazu, geänderte Kurse werden überschrieben. Alle anderen Tage bleiben.")
                } else if choice.blockedByFaultyRows {
                    warning(Text("Ersetzen geht mit dieser Datei nicht, weil sie fehlerhafte Zeilen enthält: Deren Tage würden gelöscht. Korrigieren Sie die Datei und wählen Sie sie erneut."))
                } else if choice.removed > 0 {
                    warning(choice.removed == 1
                        ? Text("Die Datei ersetzt alle importierten Kurse. Dabei fällt 1 Tag weg. Von Hand eingetragene Kurse bleiben.")
                        : Text("Die Datei ersetzt alle importierten Kurse. Dabei fallen \(choice.removed.formatted()) Tage weg. Von Hand eingetragene Kurse bleiben."))
                } else {
                    note("Die Datei ersetzt alle importierten Kurse. Es fällt kein Tag weg. Von Hand eingetragene Kurse bleiben.")
                }
            }
        }
        if choice.changesNothing { note("Alle Kurse der Datei sind schon gespeichert.") }
    }

    private var removedTitle: String {
        let days = draft.choice?.removed ?? 0
        return days == 1 ? String(localized: "Die importierte Reihe ersetzen? Dabei fällt 1 Tag weg.")
            : String(localized: "Die importierte Reihe ersetzen? Dabei fallen \(days.formatted()) Tage weg.")
    }

    private func issues(_ p: PriceImportPreview) -> some View {
        DisclosureGroup {
            VStack(alignment: .leading, spacing: 2) {
                ForEach(Array(p.issues.enumerated()), id: \.offset) { _, issue in
                    Text(p.isJson ? "Eintrag \(issue.line): \(issue.reason)" : "Zeile \(issue.line): \(issue.reason)")
                }
                if p.rejected > p.issues.count { Text("… und \((Int(p.rejected) - p.issues.count).formatted()) weitere") }
            }
            .appFont(.caption).foregroundStyle(Theme.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
        } label: {
            line("Nicht übernommene Zeilen", p.rejected.formatted())
        }
    }

    private func line(_ title: LocalizedStringKey, _ value: String, _ kind: ReportRedaction = []) -> some View {
        HStack {
            Text(title).foregroundStyle(Theme.secondary)
            Spacer(minLength: 12)
            Text(verbatim: value).sensitive(kind)
        }
        .appFont(.callout, monospacedDigit: true)
        .accessibilityElement(children: .combine)
    }

    private func note(_ text: LocalizedStringKey) -> some View {
        Text(text).appFont(.caption).foregroundStyle(Theme.secondary).fixedSize(horizontal: false, vertical: true)
    }

    private func warning(_ text: Text) -> some View {
        Label { text.fixedSize(horizontal: false, vertical: true) } icon: { Image(systemName: "exclamationmark.triangle") }
            .appFont(.callout).foregroundStyle(Theme.warning)
    }

    // MARK: work

    private func read(_ url: URL) {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        do {
            let handle = try FileHandle(forReadingFrom: url)
            defer { try? handle.close() }
            // one byte more than the core accepts: it refuses the file, and a huge one is never read whole
            draft.show(.init(name: url.lastPathComponent, data: try handle.read(upToCount: 5 * 1024 * 1024 + 1) ?? Data()))
        } catch {
            unreadable()
        }
    }

    /// Without the system's reason: it names the file or its path.
    private func unreadable() { draft.show(nil, error: String(localized: "Die Datei konnte nicht gelesen werden.")) }

    private func paste(_ text: String?) {
        guard let data = Self.pasted(text) else {
            draft.show(nil, error: String(localized: "Die Zwischenablage enthält keinen Text."))
            return
        }
        draft.show(.init(name: String(localized: "Zwischenablage"), data: data))
    }

    /// nil: nothing to read.
    static func pasted(_ text: String?) -> Data? {
        guard let text, text.contains(where: { !$0.isWhitespace }) else { return nil }
        return Data(text.utf8)
    }

    #if os(macOS)
    static func clipboardText(_ pasteboard: NSPasteboard = .general) -> String? { pasteboard.string(forType: .string) }
    #endif

    private func save() {
        guard !locked, let pin = draft.pin else { return }
        guard model.isCurrent(pin) else { dismiss(); return }
        Task {
            guard let r = await draft.save() else { return }
            onImported(Self.summary(r))
            dismiss()
        }
    }

    static func summary(_ r: PriceImportResult) -> String {
        let done = String(localized: "Import: \(r.imported.formatted()) neu, \(r.overwritten.formatted()) geändert, \(r.unchanged.formatted()) unverändert")
        return r.removed == 0 ? done : done + String(localized: ", \(r.removed.formatted()) gelöscht")
    }
}

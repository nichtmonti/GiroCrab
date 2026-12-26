import SwiftUI
import GiroCrabCore
#if os(macOS)
import AppKit
#endif

/// Column 2: calm booking stream. Fills the space between sidebar and
/// inspector, bookings grouped into flat day sections separated by
/// full-width dividers instead of cards. Design page: `docs/BUCHUNGSLISTE_UI.md`.
struct BookingStreamView: View {
    /// Space above a day header: none on the Mac (one continuous table, the day band separates the days).
    #if os(macOS)
    static let dayGap: CGFloat = 0
    #else
    static let dayGap: CGFloat = 14
    #endif
    @Environment(\.bookingDensity) private var density
    @Environment(\.textScale) private var textScale
    /// The empty state repeats the search text, which is drawn as a parameter
    /// `Text` and cannot carry `.sensitive()`.
    @Environment(\.reportRedaction) private var redaction

    @Environment(AppModel.self) private var model
    @FocusState private var focused: Bool
    #if os(macOS)
    @State private var bookingViewportWidth: CGFloat = .infinity
    #endif
    #if os(iOS)
    /// The scope picker uses the short names only where the width is short (iPhone, a narrow iPad window).
    @Environment(\.horizontalSizeClass) private var scopeSizeClass
    #endif

    var body: some View {
        @Bindable var model = model
        let isOverview = model.showsOverview
        // „Neue Umsätze“: account cards instead of day cards, no charts
        let isNewBookings = model.showsNewBookings
        let emptyVault = !model.demoActive && model.allAccounts.isEmpty
        ScrollViewReader { proxy in
            VStack(spacing: 0) {
                // Security lock: first, above everything else (stays visible).
                // Outside the ScrollView like the header: they end where the cards below end, not
                // under the scroll bar (#1535).
                VStack(spacing: 0) {
                    BankingPolicyBanner()
                    AnnouncementBanner()
                }
                #if os(macOS)
                .padding(.trailing, scrollerInset)
                #endif
                if let focus = model.merchantFocus {
                    MerchantFocusBar(focus: focus)
                }
                #if !os(iOS)
                header(isOverview: isOverview, emptyVault: emptyVault, scope: $model.scope)
                #endif
                ScrollView {
                    // Spacing 0: the stream below is one flat run of day headers and
                    // rows; dividers provide the structure, everything above is one block.
                    LazyVStack(alignment: .leading, spacing: 0) {
                        #if !os(iOS)
                        // Without day headers the first lazy row can stay blank on direct
                        // launch (#3271, #3287). Keep dated day lists flush (#3256).
                        Color.clear.frame(height: 1).id(Self.topID)
                        #endif
                        VStack(alignment: .leading, spacing: ViewLayout.cardGap) {
                        #if os(iOS)
                        // The header scrolls with the bookings on iPhone and iPad.
                        header(isOverview: isOverview, emptyVault: emptyVault, scope: $model.scope)
                        Color.clear.frame(height: 0).id(Self.topID)
                        #endif
                        // the figures are content: they scroll away, so a small window keeps room for bookings
                        if !emptyVault {
                            StreamHeaderCard(part: .figureRow)
                                .overlay(alignment: .bottom) { Divider() }
                        }
                        if emptyVault {
                            EmptyVaultCard().macStreamInset()
                        }
                        if !emptyVault && model.scope != .investments {
                            MerchantLogoTipView().macStreamInset()
                        }
                        StreamAnalysisCards(isOverview: isOverview, isNewBookings: isNewBookings, hasAccounts: !model.allAccounts.isEmpty && !model.isOrderSelection)
                        let depotFolder = DepotFolderOverview.depots(model)
                        if let depotFolder {
                            // a folder of only depots: their cards and positions instead of an empty list
                            DepotFolderOverview(depots: depotFolder).macStreamInset()
                        }
                        if model.isLoadingSelection {
                            ProgressView().controlSize(.small)
                                .frame(maxWidth: .infinity)
                                .padding(.top, 40)
                        } else if isNewBookings || (depotFolder != nil && model.searchText.isEmpty) {
                            // the cards below bring their own empty state
                        } else if model.dayGroups.isEmpty && !(model.allAccounts.isEmpty && !model.demoActive) {
                            ContentUnavailableView(
                                model.searchText.isEmpty ? "Keine Buchungen" : "Keine Treffer",
                                systemImage: model.searchText.isEmpty ? "tray" : "magnifyingglass",
                                description: Text(model.searchText.isEmpty ? "Konto abrufen oder anderen Zeitraum wählen." : "Nichts passt zu „\(redaction.masking(model.effectiveSearchText.isEmpty ? model.searchText : model.effectiveSearchText))“.")
                            )
                            .padding(.top, 40)
                        }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        #if !os(iOS)
                        .padding(.top, isNewBookings || density == .compact ? 0 : -1)
                        #endif
                        // One lazy element per header and per booking (not per day):
                        // rows are nearly equally high, so the scroll bar stays steady.
                        if isNewBookings {
                            NewBookingsCards()
                        } else {
                            let hasRunningBalanceColumn = !model.listBalances.bookings.isEmpty
                            ForEach(model.streamItems.filter { item in
                                if !density.showsDatedDayHeaders, case .header = item { return false }
                                return true
                            }) { item in
                                // No `.id(day/booking)` here: identity is the position (`StreamItem`),
                                // an explicit id would rebuild every row of a new list.
                                switch item {
                                case .header(let day, let n):
                                    // Mac: one continuous table, the grey day band separates the days
                                    DayHeader(day: day, balance: model.listBalances.days[day.date])
                                        #if os(macOS)
                                        // The analyses meet the table at its separator, without a second gap (#932).
                                        .padding(.top, Self.dayGap)
                                        #else
                                        .padding(.top, n == 0 ? ViewLayout.cardGap : Self.dayGap)
                                        #endif
                                        .trackScrollDay(day.date)
                                case .row(let b, let isLast, let n):
                                    DayCardRow(booking: b, isLast: isLast, balance: model.listBalances.bookings[b.id],
                                               striped: n % 2 == 1, hasDatedDayHeader: density.showsDatedDayHeaders,
                                               hasRunningBalanceColumn: hasRunningBalanceColumn)
                                        .trackScrollDay(b.bookingDate)
                                        .onAppear { model.bookingRowAppeared(n) }
                                }
                            }
                        }
                        if model.hasMoreBookings {
                            LoadMoreBookingsFooter()
                                .padding(.top, 14)
                        }
                        // target of `streamEndRequest`: the very end, below the last row
                        Color.clear.frame(height: 0).id(Self.endID)
                    }
                    #if os(iOS)
                    .padding(.horizontal, 16)
                    .padding(.top, 4)
                    #endif
                    .padding(.bottom, 14)
                    .frame(maxWidth: .infinity)
                    #if os(macOS)
                    .background(BookingScrollerInsets().accessibilityHidden(true))
                    .environment(\.compactBookingWidth, bookingViewportWidth - scrollerInset
                                 - (isNewBookings ? 2 * ViewLayout.streamRowInset : 0))
                    // One value, so the view re-runs only when a scroller comes or goes, not at every
                    // step of a resize or sidebar animation.
                    .onGeometryChange(for: CGFloat.self) { proxy in
                        proxy.bounds(of: .named(StreamDayTracker.space)).map { max(0, $0.width - proxy.size.width) } ?? 0
                    } action: { scrollerInset = $0 }
                    #endif
                }
                .coordinateSpace(name: StreamDayTracker.space)
                #if os(macOS)
                .onScrollGeometryChange(for: CGFloat.self) { $0.containerSize.width } action: { _, width in
                    bookingViewportWidth = width
                }
                #endif
                .onScrollPhaseChange { _, phase in scrollPhase = phase }
                // the user moves the list while a clicked day still loads: stay there. Not by the phase,
                // a mouse wheel leaves it idle.
                .onScrollGeometryChange(for: CGFloat.self) { $0.contentOffset.y } action: { _, _ in model.pendingDayJump = nil }
                // Scrolled or dragged to the very end with bookings still missing: a jump past the
                // rows that fetch the next page early, load the rest and stay at the end (#2372).
                // Only while the user scrolls: a shorter new list also ends where the old one was.
                .onScrollGeometryChange(for: Bool.self) { g in
                    g.visibleRect.maxY >= g.contentSize.height - 1
                } action: { _, atEnd in
                    if atEnd, scrollPhase == .interacting || scrollPhase == .decelerating, model.hasMoreBookings {
                        model.loadRestOfStream()
                    }
                }
                // anchor for the navigation UI tests (GiroCrabApp/Xcode/UITests)
                .accessibilityIdentifier("bookings.list")
                .frame(minHeight: 0, maxHeight: .infinity)
                .scrollBounceBehavior(.basedOnSize)
                .safeAreaInset(edge: .bottom, spacing: 0) {
                    VStack(spacing: 0) {
                        SelectionSummaryBar()
                        #if os(iOS)
                        // keeps the last booking clear of the floating search bar
                        Color.clear.frame(height: 64)
                        #endif
                    }
                }
            }
            #if os(macOS)
            .background(Theme.row)
            #else
            .background(Theme.systemBackground)
            #endif
            // Drop a receipt anywhere on the stream: matched by amount/date/merchant.
            .dropDestination(for: URL.self) { urls, _ in
                model.dropAnywhere(urls)
            }
            #if os(macOS)
            .backgroundPreferenceValue(ExpandedBookingReport.self) { report in
                SelectionScroller(proxy: proxy, oversized: report.oversized, visible: report.visible)
            }
            #else
            .background(SelectionScroller(proxy: proxy))
            #endif
            // another account, group, period or view: back to the newest day; for a sidebar
            // selection or a period once its data is in (`AppModel.requestStreamTop`)
            .onChange(of: model.streamTopRequest) { _, _ in proxy.scrollTo(Self.topID, anchor: .top) }
            .onChange(of: model.streamEndRequest) { _, _ in proxy.scrollTo(Self.endID, anchor: .bottom) }
            .onChange(of: model.scope) { _, _ in scrollToTop(proxy) }
            .onChange(of: model.scrollToDay) { _, jump in
                guard let jump else { return }
                let first = model.dayGroups.first(where: { $0.date == jump.day })?.bookings.first
                let slots = model.streamSlots
                guard let slot = first.flatMap({ density == .compact ? slots.booking[$0.id] : nil }) ?? slots.day[jump.day] else { return }
                // select the day's first booking so the detail pane follows
                if let first {
                    // only when the selection really changes: otherwise nothing consumes the flag
                    if model.selectedBookingID != first.id { model.jumpSelectedBookingID = first.id }
                    model.selectedBookingID = first.id
                }
                // Without animation: on the way there the lazy stack would build row after row.
                proxy.scrollTo(slot, anchor: .top)
                // It aims with the estimated heights of rows not built yet and can stop a little short:
                // aim again once they are laid out, unless the user moved on.
                Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(100))
                    guard model.scrollToDay == jump, model.selectedBookingID == first?.id, scrollPhase == .idle else { return }
                    proxy.scrollTo(slot, anchor: .top)
                }
            }
        }
        // Pull-to-refresh (iOS): iCloud merge + bank sync of the current selection
        .refreshable { await model.refreshCurrentView() }
        .focusable()
        .focusEffectDisabled()
        .focused($focused)
        .onAppear {
            // also runs when a sidebar selection brings the list back, e.g. after a depot
            if model.listMayTakeFocusOnAppear { focused = true }
            #if os(macOS)
            ClickModifiers.install()
            #endif
        }
        .onKeyPress(.downArrow) { model.moveSelection(1); return .handled }
        .onKeyPress(.upArrow) { model.moveSelection(-1); return .handled }
        // Bild↓/Bild↑ page through the list, Pos1/Ende jump to its ends (GitHub #1561; Ende
        // loads the pages not yet loaded, #2372); `SelectionScroller` keeps the selected row in
        // view, also when the target row is already selected (`keyboardScrollToken`).
        .onKeyPress(.pageDown) { model.moveSelection(AppModel.keyboardPageStep); return .handled }
        .onKeyPress(.pageUp) { model.moveSelection(-AppModel.keyboardPageStep); return .handled }
        .onKeyPress(.home) { model.moveSelection(-Int.max); return .handled }
        .onKeyPress(.end) { model.moveSelectionToEnd(); return .handled }
        .onKeyPress(.return) {
            // The balance chart sits inside the list: with keyboard focus there,
            // Return belongs to the chart (jump to the chosen day).
            guard !model.chartHasKeyboardFocus else { return .ignored }
            guard model.options.screenshotPath == nil, let b = model.selectedBooking else { return .ignored }
            model.editNote(for: b)
            return .handled
        }
        .onChange(of: model.focusListToken) { _, _ in focused = true }
        .merchantLogoTipEligibility()
        .onKeyPress(.space) {
            guard model.options.screenshotPath == nil, let b = model.selectedBooking else { return .ignored }
            // Space is Quick Look only (as in the Finder); "Geprüft" is ⇧⌘U.
            guard let d = model.documents(for: b).first else { return .ignored }
            if model.quickLookURL != nil { model.quickLookURL = nil } else { model.quickLook(d) }
            return .handled
        }
        #if os(macOS)
        // Bearbeiten › Alles auswählen (⌘A) selects all listed bookings
        .onCommand(#selector(NSResponder.selectAll(_:))) { model.selectAllBookings() }
        // ⌘C copies the selected booking (Edit ▸ Copy)
        .onCopyCommand {
            guard redaction.allowsWholeBookingCopy, let b = model.selectedBooking else { return [] }
            return [NSItemProvider(object: b.clipboardLine as NSString)]
        }
        #endif
        .onKeyPress(characters: CharacterSet(charactersIn: "cCrR")) { press in
            // leave ⌘C to the copy command above
            guard !press.modifiers.contains(.command) else { return .ignored }
            guard model.options.screenshotPath == nil, let b = model.selectedBooking else { return .ignored }
            if press.characters.lowercased() == "c" {
                model.showCategorizer = true
            } else {
                model.openRuleEditor(from: b)
            }
            return .handled
        }
        #if os(macOS)
        // ⌘F also works when the toolbar search is hidden (#3225).
        .modifier(ToolbarSearchFallback(text: $model.searchText, showsLiteralSearch: model.naturalSearch != nil,
                                        searchLiterally: model.searchLiterally))
        #else
        .mobileToolbarSearch(text: $model.searchText, prompt: "Händler, Zweck, IBAN …")
        #endif
        #if os(iOS)
        .modifier(MainToolbar())
        #endif
        // A real window title (Window menu, Mission Control, VoiceOver); the
        // toolbar keeps its room for the scope picker.
        #if os(iOS)
        .modifier(WindowTitle())
        #endif
        .bookingOutputSheets()
    }


    private func header(isOverview: Bool, emptyVault: Bool, scope: Binding<BookingScope>) -> some View {
        VStack(spacing: ViewLayout.sectionSpacing) {
            #if os(iOS)
            BookingScopeSegments(selection: Binding(get: { scope.wrappedValue }, set: { model.selectScope($0) }),
                                 short: scopeSizeClass == .compact)
            #endif
            if !emptyVault { StreamHeaderCard(part: .band) }
            if model.demoActive && !LaunchOptions.current.hidesDemoBanner {
                DemoBanner().modifier(OffBandCard()).macStreamInset()
            }
            if !emptyVault {
                StreamHeaderCard(part: .diagram)
                StreamHeaderCard(part: .filters)
            }
        }
        .padding(.trailing, scrollerInset)
    }

    /// macOS: width a scroller takes from the scroll area; the pinned header
    /// (outside the ScrollView) gets the same trailing inset to stay aligned.
    @State private var scrollerInset: CGFloat = 0
    /// Whether the user is scrolling the stream now (`loadRestOfStream` only then).
    @State private var scrollPhase: ScrollPhase = .idle

    private static let topID = "stream-top"
    private static let endID = "stream-end"


    private func scrollToTop(_ proxy: ScrollViewProxy) {
        model.scrollFocusDay = nil
        proxy.scrollTo(Self.topID, anchor: .top)
    }
}


#if os(macOS)
/// Insets the native track in both scroller styles. SwiftUI's indicator margins
/// can leave the track flush against the header with “Scrollleisten anzeigen: Immer”.
private struct BookingScrollerInsets: NSViewRepresentable {
    func makeNSView(context: Context) -> Probe { Probe() }
    func updateNSView(_ view: Probe, context: Context) {}

    final class Probe: NSView {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            scheduleUpdate()
        }

        override func setFrameSize(_ newSize: NSSize) {
            super.setFrameSize(newSize)
            scheduleUpdate()
        }

        private func scheduleUpdate() {
            guard window != nil else { return }
            // Let SwiftUI finish tiling the scroll view before setting its native insets.
            DispatchQueue.main.async { [weak self] in
                guard let scrollView = self?.enclosingScrollView else { return }
                var insets = scrollView.scrollerInsets
                guard insets.top != 4 || insets.bottom != 4 else { return }
                insets.top = 4
                insets.bottom = 4
                scrollView.scrollerInsets = insets
            }
        }
    }
}
#endif

/// Investment dashboard or the cashflow and budget cards above the booking stream. A view of
/// its own: its `@AppStorage` settings never compare equal, so in `BookingStreamView` they made
/// the whole stream re-run whenever its parent was re-created (on every sidebar selection).
private struct StreamAnalysisCards: View {
    @Environment(AppModel.self) private var model
    let isOverview: Bool
    let isNewBookings: Bool
    let hasAccounts: Bool
    @AppStorage("showAccountAnalytics") private var showAnalytics: Bool = false
    /// View › "Auswertungen anzeigen" (GitHub #233): hides the charts and analysis cards.
    @AppStorage(ViewLayout.statisticsKey) private var showStatistics: Bool = true
    @AppStorage(ViewLayout.budgetsKey) private var showBudgets: Bool = true
    #if os(iOS)
    @State private var showCashflowIOS = false
    #endif

    var body: some View {
        let cards = ViewLayout.cards(statistics: showStatistics, budgets: showBudgets)
        if model.showsInvestmentDashboard {
            InvestmentDashboardView().macStreamInset()
        } else if cards.any, !isNewBookings, hasAccounts, isOverview || showAnalytics {
            // Overview: always; single account: only when toggled on.
            #if os(iOS)
            if cards.cashflow {
                DisclosureGroup("Cashflow-Analyse", isExpanded: $showCashflowIOS) {
                    VStack(spacing: 0) {
                        CashflowCard()
                        if cards.budgets {
                            Divider()
                            BudgetProgressCard()
                        }
                    }
                }
                .appFont(.subheadline, weight: .medium)
                .flatSection(horizontal: 14, vertical: 6)
            } else {
                BudgetProgressCard()
            }
            #else
            VStack(spacing: 0) {
                if cards.cashflow {
                    CashflowCard().transition(Motion.slide(.top))
                }
                if cards.cashflow && cards.budgets {
                    Divider()
                }
                if cards.budgets {
                    BudgetProgressCard().transition(Motion.slide(.top))
                }
            }
            // below the filter row, on the page like it: one flat block from edge to edge, then the list
            .overlay(alignment: .bottom) { Divider() }
            #endif
        }
    }
}

extension ViewLayout {
    /// Side inset inside the stream's rows: on the Mac the list runs edge to edge (sidebar
    /// line to inspector splitter), so the rows carry the header's 16 pt themselves.
    #if os(macOS)
    static let streamRowInset: CGFloat = 16
    #else
    static let streamRowInset: CGFloat = 12
    #endif
}

extension View {
    /// Mac: the cards in the edge-to-edge stream keep the 16 pt inset of the header above.
    func macStreamInset() -> some View {
        #if os(macOS)
        padding(.horizontal, ViewLayout.streamRowInset)
        #else
        self
        #endif
    }
}

/// Print and export sheets plus the file exporters behind the menu commands; shared by the
/// booking list and the depot view, so a command works in both.
private struct BookingOutputSheets: ViewModifier {
    @Environment(AppModel.self) private var model

    func body(content: Content) -> some View {
        @Bindable var model = model
        content
        .capturableSheet(isPresented: $model.showPrintSheet) { PrintSheet() }
        .capturableSheet(isPresented: $model.showExportSheet) { ExportSheet() }
        .fileExporter(
            isPresented: $model.showExportExporter,
            document: model.exportFile,
            contentType: model.exportContentType,
            defaultFilename: model.exportFilename
        ) { result in
            if case .failure(let e) = result { model.showError(String(localized: "Export fehlgeschlagen"), e.localizedDescription) }
        }
    }
}

extension View {
    func bookingOutputSheets() -> some View { modifier(BookingOutputSheets()) }
}

#if os(macOS)
/// Keep the toolbar control independent of list, chart and inspector updates.
/// Its only observable dependency is the selected scope. The system segmented
/// control brings arrow-key navigation, focus ring and VoiceOver with it (an
/// older selection-animation glitch no longer occurs on current macOS).
private struct BookingScopePicker: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        Picker("Ansicht", selection: Binding(get: { model.scope }, set: { model.selectScope($0) })) {
            ForEach(BookingScope.ordered, id: \.self) { Text($0.title).tag($0) }
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .fixedSize()
        .help("Ansicht wählen (⌘1, ⌘2, ⌘3)")
    }
}
#endif

/// One horizontal slice of a white day card. The stream draws a card from
/// stacked slices (header, rows) so each slice can be a lazy element of its own:
/// rounded corners only at the card's top and bottom, the border only on the
/// sides in between.
/// Shown above a merchant-centred list (#495): names the merchant and leads back
/// to the view the list was opened from.
struct MerchantFocusBar: View {
    @Environment(AppModel.self) private var model
    let focus: MerchantFocus

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "storefront").foregroundStyle(Theme.secondary)
            Text("Alle Buchungen von").foregroundStyle(Theme.secondary)
            Text(focus.name).fontWeight(.semibold).lineLimit(1).sensitive(.personal)
            Text(verbatim: "· \(model.shownPeriod.title)").foregroundStyle(Theme.secondary).lineLimit(1)
            Spacer(minLength: 8)
            Button("Zurück", systemImage: "xmark.circle.fill") { model.leaveMerchantFocus() }
                .buttonStyle(.borderless)
                .fixedSize()
                .help("Händler-Filter aufheben und zur vorherigen Ansicht zurückkehren")
        }
        .appFont(.callout)
        .padding(.horizontal, 16).padding(.vertical, 6)
        .frame(maxWidth: .infinity, alignment: .leading)
        .overlay(alignment: .bottom) { Divider() }
    }
}

/// The stream is one flat run of rows: no rounded day cards, no strokes.
struct DayCardSegment: ViewModifier {
    func body(content: Content) -> some View {
        content.frame(maxWidth: .infinity)
    }
}

/// Date groups bookings without repeating a daily total.
struct DayHeader: View {
    @Environment(\.bookingDensity) private var density
    @Environment(AppModel.self) private var model
    let day: DayGroup
    /// End-of-day balance (#577); nil = none shown.
    var balance: RunningBalance?

    var body: some View {
        // this day is the one the balance chart's marker points to (#593)
        let marked = model.streamHighlightDay == day.date
        VStack(spacing: 0) {
            #if os(macOS)
            Divider()
            #endif
            HStack(spacing: 8) {
                if marked {
                    Circle().fill(Theme.accent).frame(width: 7, height: 7)
                }
                Text(DateText.dayHeader(day.date))
                    .appFont(.subheadline, weight: .semibold)
                    .foregroundStyle(marked ? Theme.accent : Theme.secondary)
                Spacer()
                // end-of-day balance (#577): exact, whatever the order within the day
                if let balance {
                    Text("Tagessaldo \(balance.text)")
                        .sensitive(.amounts)
                        .appFont(.caption, monospacedDigit: true)
                        .foregroundStyle(Theme.secondary)
                        .lineLimit(1).fixedSize()
                        .help("Kontostand am Ende des Tages")
                }
            }
            .padding(.horizontal, ViewLayout.streamRowInset)
            .padding(.vertical, density == .compact ? 3 : 6)
            // the light blue of the filter row above the list (`BalanceHeaderView.filterRow`); the day the
            // balance chart points to stands out by its dot and accent text (a stronger fill loses contrast)
            .background(Theme.accent.opacity(0.1))
            Divider()
        }
        .modifier(DayCardSegment())
    }
}

/// Reports the day of the stream element that crosses a line just below the top edge of the
/// scroll view, so the balance chart can follow the scroll position (#593). The geometry
/// callback fires only when the Boolean flips, not on every scroll tick.
private struct StreamDayTracker: ViewModifier {
    static let space = "bookingStream"
    /// Distance from the top edge of the scroll view in points.
    private static let line: CGFloat = 24
    @Environment(AppModel.self) private var model
    /// The day this element counted in `scrollCrossing` while it crosses the line; nil = not on
    /// the line. Kept instead of a flag because elements are reused for other days (positional
    /// identity, `StreamItem`): a release must hit the day that was counted, whichever of the
    /// geometry callback and the day change runs first.
    @State private var counted: String?
    let day: String

    func body(content: Content) -> some View {
        content
            .onGeometryChange(for: Bool.self) { proxy in
                let f = proxy.frame(in: .named(Self.space))
                return f.minY <= Self.line && f.maxY > Self.line
            } action: { crosses in
                guard crosses != (counted != nil) else { return }
                if crosses {
                    count(day)
                    if model.scrollFocusDay != day { model.scrollFocusDay = day }
                } else {
                    releaseCounted()
                }
            }
            // the lazy stack drops rows that scrolled far away without a last callback
            .onDisappear { releaseCounted() }
            // Reused for another day while on the line: the count moves to the new day. The
            // chart marker is left alone; a new list brings its own (`requestStreamTop`), and
            // pointing it at whatever day sits at the old offset made it jump.
            .onChange(of: day) {
                guard counted != nil else { return }
                releaseCounted()
                count(day)
            }
    }

    private func count(_ day: String) {
        model.scrollCrossing[day, default: 0] += 1
        counted = day
    }

    /// A day has several elements (header, rows): the focus ends only when none of them is
    /// left on the line. A short delay covers the hand-over to the next day's element.
    private func releaseCounted() {
        guard let day = counted else { return }
        counted = nil
        let left = (model.scrollCrossing[day] ?? 1) - 1
        model.scrollCrossing[day] = left > 0 ? left : nil
        guard left <= 0, model.scrollFocusDay == day else { return }
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(120))
            if model.scrollCrossing[day] == nil, model.scrollFocusDay == day { model.scrollFocusDay = nil }
        }
    }
}

private extension View {
    /// Rows carry no `.id(...)` (see `StreamItem`); one placed after this modifier would take the
    /// scroll target away from `ScrollViewProxy.scrollTo`, so every jump would do nothing.
    func trackScrollDay(_ day: String) -> some View { modifier(StreamDayTracker(day: day)) }
}

#if os(macOS)
final class BookingVisibilityObserver {
    let update: (Booking.ID, Bool) -> Void

    init(update: @escaping (Booking.ID, Bool) -> Void) {
        self.update = update
    }
}

extension EnvironmentValues {
    /// Optional viewport observation for the native scroll regression tests.
    @Entry var bookingVisibilityObserver: BookingVisibilityObserver? = nil
}
#endif

/// One booking row of a flat day section; the last one ends the day's dividers.
struct DayCardRow: View {
    @Environment(\.textScale) private var textScale
    @Environment(\.bookingDensity) private var density
    @Environment(\.reportRedaction) private var redaction
    @Environment(AppModel.self) private var model
    let booking: Booking
    let isLast: Bool
    /// Balance after this booking (#577); nil = none shown.
    var balance: RunningBalance?
    /// Every second row of the list gets the darker of the two row tints.
    var striped = false
    var hasDatedDayHeader = false
    var hasRunningBalanceColumn = false
    @State private var compactDetailsCollapsed = false
    #if os(macOS)
    @Environment(\.bookingVisibilityObserver) private var visibilityObserver
    #endif

    var body: some View {
        #if os(macOS)
        if let visibilityObserver {
            row.onScrollVisibilityChange(threshold: 0.1) { visibilityObserver.update(booking.id, $0) }
                .onDisappear { visibilityObserver.update(booking.id, false) }
        } else {
            row
        }
        #else
        row
        #endif
    }

    private var row: some View {
        let b = booking
        return VStack(spacing: 0) {
                BookingRow(booking: b, compactDetailsCollapsed: compactDetailsCollapsed, balance: balance,
                           striped: striped, hasDatedDayHeader: hasDatedDayHeader,
                           hasRunningBalanceColumn: hasRunningBalanceColumn) {
                    selectRow(togglesDetails: false)
                }
                    .dropDestination(for: URL.self) { urls, _ in
                        guard model.attach(urls, to: b) else { return false }
                        model.selectedBookingID = b.id
                        return true
                    }
                    #if os(macOS)
                    .modifier(BookingRowClicks(selectRow: { flags in
                        // Finder-style: ⌘-click adds/removes, ⇧-click selects a range.
                        selectRow(toggle: flags.contains(.command), extend: flags.contains(.shift))
                    }, openNote: { model.editNote(for: b) }))
                    #else
                    .contentShape(Rectangle())
                    .onTapGesture { selectRow() }
                    .simultaneousGesture(TapGesture(count: 2).onEnded { model.editNote(for: b) })
                    #endif
                    .modifier(RowSelectionTraits(id: b.id))
                    .contextMenu { rowMenu(b) }
                    #if os(macOS)
                    // The payload is read when a row drag starts outside the selectable text; in privacy mode
                    // the JSON would carry every field and document, so only the ids for the sidebar go along.
                    // The start uses `allowsWholeBookingCopy` (privacy and report mode); when another app later
                    // asks for the JSON, `BookingDragItem` checks `exportAllowed` again (privacy mode, locked vault),
                    // since the view's redaction environment is not available there.
                    .onDrag { model.dragItem(for: b).itemProvider(json: redaction.allowsWholeBookingCopy) }
                    #endif
            if !isLast || density == .compact {
                Divider()
                    .padding(.leading, density == .compact ? ViewLayout.streamRowInset : 0)
            }
        }
        .modifier(DayCardSegment())
        .onChange(of: model.singleSelectedBookingID) { _, id in
            if id != booking.id { compactDetailsCollapsed = false }
        }
        // the row is reused for another booking (positional identity, `StreamItem`)
        .onChange(of: booking.id) { compactDetailsCollapsed = false }
    }

    private func selectRow(toggle: Bool = false, extend: Bool = false, togglesDetails: Bool = true) {
        if density != .spacious, model.singleSelectedBookingID == booking.id, !toggle, !extend {
            if togglesDetails { compactDetailsCollapsed.toggle() }
        } else {
            compactDetailsCollapsed = false
        }
        model.selectBooking(booking.id, toggle: toggle, extend: extend, fromListClick: true)
        model.showBookingSheet = true
        #if os(macOS)
        model.focusListToken &+= 1
        #endif
    }

    @ViewBuilder
    private func rowMenu(_ b: Booking) -> some View {
        CategoryAssignMenu(booking: b)
        Button("Regel für diesen Händler erstellen …", systemImage: "wand.and.stars") { model.openRuleEditor(from: b) }
        Button("Notiz bearbeiten …", systemImage: "note.text") { model.editNote(for: b) }
        TagsMenu(model: model, booking: b)
        // #1663: a common share opens the sheet with that share already in the second part
        Menu("Umsatz aufteilen (Splitbuchung)", systemImage: "arrow.triangle.branch") {
            ForEach(SplitMath.shares, id: \.self) { percent in
                Button { model.openSplit(b, percent: percent) } label: { Text(verbatim: SplitMath.label(percent)) }
            }
            Divider()
            Button("Andere Aufteilung …") { model.openSplit(b) }
        }
        // pending bookings and loan payments linked by hand can't be split (#1662)
        .disabled(model.splitBlockReason(for: b) != nil)
        RefundLinkMenu(model: model, booking: b)
        LoanAssignMenu(model: model, booking: b, hidesWhenUnavailable: true)
        OfflineBookingMenu(model: model, booking: b)
        Divider()
        Button("Nach „\(b.counterparty.isEmpty ? b.merchantName : b.counterparty)“ suchen", systemImage: "magnifyingglass") {
            model.searchText = b.counterparty.isEmpty ? b.merchantName : b.counterparty
        }
        .disabled(b.counterparty.isEmpty && b.merchantName.isEmpty)
        Button("Neue Überweisung aus Buchung …", systemImage: "paperplane") { model.openTransfer(from: b) }
            .disabled(!model.canTransfer)
        Button("Als Dauerauftrag anlegen …", systemImage: "repeat") { model.newStandingOrder(from: b) }
            .disabled(!model.canMakeStandingOrder(from: b))
        Button("Umsatz kopieren", systemImage: "doc.on.doc") {
            guard redaction.allowsWholeBookingCopy else { return }
            copyToPasteboard(b.clipboardLine)
        }
        .disabled(!redaction.allowsWholeBookingCopy)
        exportMenuButton(for: b)
        Divider()
        Button(b.checked ? "Als neu markieren" : "Als geprüft markieren", systemImage: "checkmark.circle") { model.setChecked(!b.checked, for: b) }
        Divider()
        deleteMenuButton(for: b)
    }

    /// #2502: the clicked booking, or the whole selection when the click is in it.
    @ViewBuilder
    private func deleteMenuButton(for b: Booking) -> some View {
        let count = model.bookingsToDelete(clicked: b).count
        Button(count > 1
               ? String(localized: "\(count) Buchungen löschen …")
               : String(localized: "Buchung löschen …"),
               systemImage: "trash", role: .destructive) { model.askDeleteBookings(clicked: b) }
    }

    @ViewBuilder
    private func exportMenuButton(for b: Booking) -> some View {
        let count = model.isMultiSelection && model.selectedBookingIDs.contains(b.id)
            ? model.selectedBookingIDs.count : 1
        Button(count > 1
               ? String(localized: "\(count) Umsätze exportieren …")
               : String(localized: "Umsatz exportieren …"),
               systemImage: "square.and.arrow.up") {
            if !model.selectedBookingIDs.contains(b.id) { model.selectedBookingID = b.id }
            model.openBookingExport(selection: true)
        }
    }
}

/// The purpose shown behind the name in a booking row (#497).
enum ListPurpose {
    static func text(for b: Booking) -> String? {
        text(purpose: b.purpose, cleanPurpose: b.cleanPurpose,
             shownName: b.merchant.name.isEmpty ? b.bookingText : b.merchant.name,
             counterparty: b.counterparty, paymentMethod: b.paymentMethod, bookingText: b.bookingText)
    }

    /// One line of purpose, or nil when there is none or it only repeats what the
    /// row already shows (merchant name, counterparty, payment method), as card
    /// payments often do.
    static func text(purpose: String, cleanPurpose: String, shownName: String, counterparty: String,
                     paymentMethod: String, bookingText: String) -> String? {
        let raw = cleanPurpose.isEmpty ? purpose : cleanPurpose
        let line = raw.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        let key = normalized(line)
        guard !key.isEmpty else { return nil }
        for shown in [shownName, counterparty, paymentMethod, bookingText] {
            let other = normalized(shown)
            if !other.isEmpty, other.contains(key) { return nil }
        }
        return line
    }

    /// Letters and digits only, case-insensitive: "REWE Markt GmbH" ≙ "rewe-markt gmbh".
    private static func normalized(_ s: String) -> String {
        String(s.lowercased().unicodeScalars.filter(CharacterSet.alphanumerics.contains))
    }
}

private struct BookingNoteIndicator: View {
    @Environment(AppModel.self) private var model
    @Environment(\.reportRedaction) private var redaction
    @Environment(\.textScale) private var textScale
    let booking: Booking
    #if os(macOS)
    @State private var isHovered = false
    @State private var didClickDuringHover = false
    @State private var showsPreview = false

    private var canShowPreview: Bool {
        isHovered && !didClickDuringHover && !redaction.contains(.personal)
    }
    #endif

    var body: some View {
        let note = booking.note.trimmingCharacters(in: .whitespacesAndNewlines)
        ZStack {
            if !note.isEmpty {
                Button {
                    #if os(macOS)
                    didClickDuringHover = isHovered
                    showsPreview = false
                    #endif
                    model.editNote(for: booking)
                } label: {
                    SpiralNotebook()
                        .stroke(style: StrokeStyle(lineWidth: 1.15, lineCap: .round))
                        .frame(width: 13 * textScale, height: 14 * textScale)
                        .foregroundStyle(RowText.symbol)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .bookingRowControl()
                .accessibilityLabel("Notiz bearbeiten")
                #if os(macOS)
                .onHover { inside in
                    isHovered = inside
                    if !inside { didClickDuringHover = false }
                }
                .task(id: canShowPreview) {
                    guard canShowPreview else {
                        showsPreview = false
                        return
                    }
                    try? await Task.sleep(for: .milliseconds(500))
                    if !Task.isCancelled { showsPreview = true }
                }
                .onDisappear {
                    isHovered = false
                    didClickDuringHover = false
                    showsPreview = false
                }
                .capturablePopover(isPresented: $showsPreview, arrowEdge: .bottom) {
                    Text(verbatim: preview(of: note))
                        .appFont(.callout)
                        .lineLimit(3)
                        .frame(maxWidth: 280 * textScale, alignment: .leading)
                        .fixedSize(horizontal: false, vertical: true)
                        .sensitive()
                        .padding(10)
                }
                #endif
            }
        }
        .frame(width: 18 * textScale, height: 16 * textScale)
    }

    private func preview(of note: String) -> String {
        let limited = note.prefix(240)
        let lines = limited.split(separator: "\n", maxSplits: 3, omittingEmptySubsequences: false)
        let preview = lines.prefix(3).joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        return limited.count < note.count || lines.count > 3 ? preview + " …" : preview
    }
}

private struct SpiralNotebook: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path(roundedRect: CGRect(x: 1.5, y: 2.75, width: 10, height: 10.5), cornerRadius: 1.5)
        for x in [4.0, 6.5, 9.0] {
            path.move(to: CGPoint(x: x, y: 1))
            path.addLine(to: CGPoint(x: x, y: 4.25))
        }
        path.move(to: CGPoint(x: 4, y: 7))
        path.addLine(to: CGPoint(x: 9, y: 7))
        path.move(to: CGPoint(x: 4, y: 9.5))
        path.addLine(to: CGPoint(x: 8, y: 9.5))
        return path.applying(CGAffineTransform(scaleX: rect.width / 13, y: rect.height / 14))
    }
}

/// Exactly three elements: signet · name + subtitle · amount.
struct BookingRow: View {
    @Environment(\.reportRedaction) private var redaction
    @Environment(\.surfaceStyle) private var surfaceStyle
    @Environment(\.bookingDensity) private var density
    @Environment(\.textScale) private var textScale
    @Environment(AppModel.self) private var model
    let booking: Booking
    var compactDetailsCollapsed = false
    var balance: RunningBalance?
    var striped = false
    var hasDatedDayHeader = false
    var hasRunningBalanceColumn = false
    var onTextSingleClick: (() -> Void)?
    /// Amazon orders: drill-down of all items (and the refunded order's items)
    /// below the row; collapsed rows keep the uniform list height.
    @State private var amazonExpanded = false
    #if os(macOS)
    /// Whether the expanded row is really in the viewport (the keyboard scroll re-aims until it is, #3490).
    @State private var expandedInView = false
    #endif
    @Environment(\.hiddenCategoryChipAccounts) private var hiddenCategoryChipAccounts
    @Environment(\.showsCategoryChips) private var showsCategoryChips

    private var showsCategoryChip: Bool {
        ViewLayout.showsCategoryChip(enabled: showsCategoryChips, hiddenAccounts: hiddenCategoryChipAccounts,
                                     accountID: booking.accountId)
    }
    #if os(macOS)
    @Environment(\.compactBookingWidth) private var compactBookingWidth
    @Environment(\.listSelectionPalette) private var palette

    private var ledgerColumns: BookingLedgerColumns {
        BookingLedgerColumns(width: compactBookingWidth, scale: textScale)
    }

    private var compactColumns: CompactBookingColumns {
        CompactBookingColumns(width: compactBookingWidth, scale: textScale, hasBalance: hasRunningBalanceColumn)
    }

    @ViewBuilder private func compactCategory(iconOnly: Bool) -> some View {
        if booking.splitCount > 0 {
            if iconOnly { splitMarker } else { ledgerCategory }
        } else {
            BookingCategoryLabel(booking: booking, asTag: true, onSelection: isSelected,
                                 iconOnly: iconOnly, compactScale: textScale)
        }
    }

    @ViewBuilder private var compactMetadata: some View {
        let columns = compactColumns
        let purposeWidth = columns.purposeWidth(includesCategory: showsCategoryChip)
        let purpose = purposeWidth != nil && isSingleLine ? visiblePurpose : ""
        if showsCategoryChip && columns.showsCategory {
            // Share one fixed slot so a long chip can borrow from the purpose without
            // moving the merchant, the category start or the amount on expansion.
            let slot = columns.categoryWidth + (purposeWidth.map { 8 + $0 } ?? 0)
            ViewThatFits(in: .horizontal) {
                if !purpose.isEmpty {
                    HStack(spacing: 8) {
                        compactCategory(iconOnly: false).fixedSize()
                            .bookingNoteOccupied()
                            .frame(minWidth: columns.categoryWidth, alignment: .leading)
                            .layoutPriority(1)
                        BookingRowText(purpose, onSingleClick: onTextSingleClick)
                            .bookingNoteOccupied()
                            .frame(minWidth: columns.minimumPurposeWidth, idealWidth: columns.minimumPurposeWidth,
                                   maxWidth: .infinity, alignment: .leading)
                    }
                }
                compactCategory(iconOnly: false).fixedSize().bookingNoteOccupied()
                compactCategory(iconOnly: true).fixedSize().bookingNoteOccupied()
            }
            .frame(width: slot, alignment: .leading)
        } else if let purposeWidth {
            Group {
                if !purpose.isEmpty {
                    BookingRowText(purpose, onSingleClick: onTextSingleClick)
                        .bookingNoteOccupied()
                } else {
                    Color.clear.frame(height: 0)
                }
            }
            .frame(width: purposeWidth, alignment: .leading)
        }
    }

    private var compactBalanceHelp: String? {
        density == .compact && !compactColumns.showsBalance ? balanceHelp : nil
    }
    #endif

    private var balanceHelp: String? {
        balance.map { String(localized: "Saldo nach dieser Buchung: \(redaction.masking($0.text, .amounts))") }
    }

    private var showsDetails: Bool {
        density.showsDetails(isActive: model.singleSelectedBookingID == booking.id && !compactDetailsCollapsed)
    }

    private var categoryInSummary: Bool {
        #if os(macOS)
        showsCategoryChip && (isLedger || compactColumns.showsCategory)
        #else
        false
        #endif
    }

    private var wrapsMerchantName: Bool {
        #if os(macOS)
        showsDetails && density != .compact
        #else
        showsDetails
        #endif
    }

    private var effectiveDensity: BookingDensity { showsDetails ? .spacious : density }
    /// The two-line Mac layout also supplies the summary above expanded details.
    private var isLedger: Bool {
        #if os(macOS)
        density != .compact
        #else
        false
        #endif
    }
    private var rowSignetSize: CGFloat {
        #if os(macOS)
        density == .compact ? CompactBookingColumns.signetSize : (density == .standard ? 32 : 36)
        #else
        isSingleLine ? 26 : 36
        #endif
    }

    private var detailInset: CGFloat {
        #if os(macOS)
        return isLedger ? ledgerColumns.detailInset : CompactBookingColumns.textInset(scale: textScale)
        #else
        return 36 * textScale + 12 + (density == .compact ? 80 * textScale + 4 : 0)
        #endif
    }
    private var isSingleLine: Bool { density == .compact && !showsDetails }

    private var visiblePurpose: String {
        showsDetails ? BookingInlineDetails.fullPurpose(for: booking) : density.purpose(for: booking)
    }

    private var amazonRef: AmazonOrderRef? {
        AmazonOrderRef.parse(purpose: booking.purpose, merchantDomain: booking.merchantDomain,
                             bookingText: booking.bookingText)
    }

    #if os(iOS)
    @Environment(\.horizontalSizeClass) private var sizeClass
    private var compactChip: Bool { sizeClass == .compact }
    #else
    private var compactChip: Bool { density == .compact }
    #endif

    var body: some View {
        #if os(macOS)
        // Text, symbols and badges share the selection state in every row density.
        Group {
            if isLedger && !showsDetails {
                ledgerBody
            } else {
                fullBody
            }
        }
        .environment(\.onSelectedBookingRow, isSelected)
        #else
        fullBody
        #endif
    }

    #if os(macOS)
    private var isSelected: Bool { model.selectedBookingIDs.contains(booking.id) }
    /// The pointer is over the row: it shows its "•••" actions. Read only in `BookingActions`: read here,
    /// the whole row would re-run each time the pointer enters or leaves it, also while scrolling.
    @State private var isHovered = false

    /// The standard row stays two lines tall even when selected.
    private var ledgerBody: some View {
        let sel = isSelected
        return HStack(alignment: .center, spacing: 12) {
            rowSignet
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 8) {
                    HStack(spacing: 6) {
                        BookingRowText(booking.merchant.name.isEmpty ? booking.bookingText : booking.merchant.name,
                                       prominent: true, onSingleClick: onTextSingleClick)
                            .layoutPriority(1)
                        statusIcons
                        accountChip
                    }
                    .bookingNoteOccupied()
                    Spacer(minLength: 0)
                    if booking.shownCents != nil {
                        wholeAmountLabel(tint: RowText.secondary)
                    }
                }
                HStack(spacing: ledgerColumns.gap) {
                    if showsCategoryChip {
                        ledgerCategory
                            .frame(width: ledgerColumns.standardCategoryWidth, alignment: .leading)
                            .layoutPriority(1)
                    }
                    if !showsCategoryChip || !ledgerColumns.stacksCategory {
                        HStack(spacing: 6) {
                            // one line of purpose (the inspector shows the rest), else what identifies
                            // the booking instead (order items, counter account, payment method)
                            if amazonRef == nil, !visiblePurpose.isEmpty {
                                BookingRowText(visiblePurpose, onSingleClick: onTextSingleClick)
                                    .layoutPriority(1)
                            } else {
                                secondaryMeta
                            }
                            ViewThatFits(in: .horizontal) {
                                BookingTagPills(tags: booking.tags)
                                Color.clear.frame(width: 0, height: 0)
                            }
                        }
                        .bookingNoteOccupied()
                        .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
                        .clipped()
                    }
                }
            }
            .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
            VStack(alignment: .trailing, spacing: 1) {
                if let ref = amazonRef {
                    let refund = sel ? palette.positive : Theme.inflow
                    let charge = sel ? palette.primary : Theme.charge
                    Text(ref.isRefund ? Money.signed(booking.amountCents, currency: booking.currency) : Money.format(-abs(booking.amountCents), currency: booking.currency))
                        .sensitive(.amounts)
                        .appFont(.body, weight: .semibold, monospacedDigit: true)
                        .foregroundStyle(ref.isRefund ? refund : charge)
                        .help(ref.isRefund ? "Gutschrift (Erstattung)" : "Bestellung")
                        .accessibilityLabel(Text(verbatim: "\(ref.isRefund ? String(localized: "Erstattung") : String(localized: "Belastung")): \(redaction.masking(Money.format(abs(booking.amountCents), currency: booking.currency), .amounts))"))
                } else {
                    AmountLabel(cents: booking.shownCents ?? booking.amountCents, currency: booking.currency, badge: false)
                        .help(balance.map { String(localized: "Saldo nach dieser Buchung: \(redaction.masking($0.text, .amounts))") } ?? "")
                }
                HStack(spacing: 4) {
                    // A fixed slot keeps the selection and hover from resizing the row.
                    Text(verbatim: "•••").appFont(.caption2, weight: .bold).hidden()
                        .overlay {
                            BookingActions(booking: booking, isSelected: sel, isHovered: $isHovered,
                                           tint: sel ? palette.primary : Theme.tertiary)
                        }
                    rowIndicators()
                }
            }
            .modifier(BookingAmountColumn())
            .bookingNoteOccupied()
        }
        .frame(minHeight: 32 * textScale)
        .onHover { isHovered = $0 }
        .padding(.horizontal, ViewLayout.streamRowInset)
        .padding(.vertical, 10)
        .background { rowBackground }
    }

    @ViewBuilder
    private var ledgerCategory: some View {
        if booking.splitCount > 0 {
            HStack(spacing: 3) {
                Image(systemName: "arrow.triangle.branch")
                    .appFont(.caption)
                    .frame(width: ledgerColumns.iconWidth)
                Text(verbatim: "\(String(localized: "Aufgeteilt")) (\(booking.splitCount))")
                    .appFont(.callout, weight: .medium)
                    .lineLimit(1)
            }
            .foregroundStyle(RowText.symbol)
            .bookingNoteOccupied()
        } else {
            BookingCategoryLabel(booking: booking, showsPath: density == .spacious,
                                 onSelection: isSelected, ledgerIconWidth: ledgerColumns.iconWidth)
                .bookingNoteOccupied()
        }
    }

    private var ledgerDetails: (type: String, purpose: String) {
        let type = booking.paymentMethod.isEmpty ? booking.bookingText : booking.paymentMethod
        return BookingInlineDetails.ledgerDetails(type: type, purpose: amazonRef == nil ? visiblePurpose : "")
    }

    private var spaciousMetadata: some View {
        let type = ledgerDetails.type
        return ledgerColumns.metadataLayout {
            if showsCategoryChip {
                ledgerCategory
                    .frame(width: ledgerColumns.stacksCategory ? nil : ledgerColumns.categoryWidth,
                           alignment: .leading)
            }
            if !type.isEmpty {
                Text(type)
                    .appFont(.callout)
                    .foregroundStyle(RowText.secondary)
                    .sensitive()
                    .fixedSize(horizontal: false, vertical: true)
                    .bookingNoteOccupied()
            }
        }
        .padding(.leading, detailInset)
        .padding(.trailing, 8)
    }

    private func rowIndicators(reserveEmptySlots: Bool = true) -> some View {
        HStack(spacing: 4) {
            if reserveEmptySlots || !booking.note.isEmpty {
                BookingNoteIndicator(booking: booking)
            }
            if reserveEmptySlots || booking.isPending { pendingSlot }
            if density.showsDatedDayHeaders && !hasDatedDayHeader {
                Text(DateText.medium(booking.bookingDate))
                    .appFont(.caption2, monospacedDigit: true)
                    .foregroundStyle(RowText.secondary)
                    .lineLimit(1).fixedSize()
            }
        }
        .fixedSize()
        .bookingNoteOccupied()
    }

    private var pendingSlot: some View {
        ZStack {
            if booking.isPending {
                Image(systemName: "clock")
                    .appFont(.caption, weight: .semibold)
                    .foregroundStyle(isSelected ? palette.readable(hex: Theme.warningSpec.light) : Theme.warning)
                    .help("Vorgemerkt – noch nicht gebucht")
                    .accessibilityLabel("Vorgemerkt")
            }
        }
        .frame(width: 14 * textScale)
    }

    /// Recurring, receipt, split and refund stay beside the merchant they describe.
    @ViewBuilder
    private var statusIcons: some View {
        if model.recurringSeries(for: booking) != nil {
            Image(systemName: "repeat")
                .appFont(.caption2, weight: .semibold)
                .foregroundStyle(RowText.symbol)
                .help("Wiederkehrende Buchung")
                .accessibilityLabel("Wiederkehrend")
        }
        if booking.documentCount > 0 {
            Image(systemName: "paperclip")
                .appFont(.caption2, weight: .semibold)
                .foregroundStyle(RowText.symbol)
                .help("\(booking.documentCount) Beleg(e) – Leertaste für Vorschau")
        }
        if booking.splitCount > 0 && !showsCategoryChip {
            Image(systemName: "arrow.triangle.branch")
                .appFont(.caption2, weight: .semibold)
                .foregroundStyle(RowText.symbol)
                .help("Aufgeteilt in \(Int(booking.splitCount)) Teile")
                .accessibilityLabel("Aufgeteilt in \(Int(booking.splitCount)) Teile")
        }
        RefundLinkMarker(booking: booking)
    }

    @State private var hoveringCheck = false

    /// All Mac densities share the same review control. A click toggles the
    /// stored state without selecting the row (a row just checked in a list of new bookings keeps
    /// its ring until it leaves, #470; a click there marks it as new again).
    private func checkedMark(sel: Bool) -> some View {
        let shown = booking.checked && model.lingeringBookingID != booking.id
        // A tap target, not a `Button`: see `BookingCategoryLabel` (scroll performance).
        return Group {
            if shown {
                Image(systemName: "checkmark.circle")
                    .appFont(.caption, weight: .semibold)
                    .foregroundStyle(sel ? palette.positive : Theme.inflow)
            } else if !booking.checked {
                if hoveringCheck {
                    Image(systemName: "checkmark.circle")
                        .appFont(.body)
                        .foregroundStyle(sel ? palette.primary : Theme.accent)
                } else {
                    Circle().fill(sel ? palette.primary : Theme.accent)
                        .frame(width: 8 * textScale, height: 8 * textScale)
                }
            } else {
                Circle()
                    .strokeBorder(RowText.symbol, lineWidth: 1)
                    .opacity(sel ? 1 : 0.4)
                    .frame(width: 11 * textScale, height: 11 * textScale)
            }
        }
        .frame(width: ledgerColumns.statusWidth, height: 24 * textScale)
        .contentShape(Rectangle())
        .onHover { hoveringCheck = $0 }
        .onTapGesture { model.toggleChecked(booking) }
        .help(booking.checked ? "Als ungeprüft markieren" : "Als geprüft markieren")
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(booking.checked ? "Geprüft" : "Nicht geprüft")
        .accessibilityAddTraits(.isButton)
        .accessibilityAction { model.toggleChecked(booking) }
        .bookingRowControl()
    }
    #endif

    /// Row stripes, pending hatching and the selection.
    private var rowBackground: some View {
        ZStack {
            #if os(macOS)
            // alternating row tints, like a ledger
            // a plain colour view, as before the colour styles: a custom `ShapeStyle` fill here
            // hid the selection from the scroll test's snapshot on CI (#2398)
            (striped ? Theme.surfaces(surfaceStyle).rowAlternate : Theme.surfaces(surfaceStyle).row).color
            #endif
            // not booked yet: diagonal hatching under the whole row
            if booking.isPending {
                PendingHatch()
                    #if os(macOS)
                    .opacity(0.35)
                    #endif
            }
            RowSelectionBackground(id: booking.id)
        }
    }

    private var rowSignet: some View {
        #if os(macOS)
        let gap = BookingLedgerColumns.statusGap
        let showNewDot = false
        let dimSignet = booking.isPending && !isSelected
        #else
        let gap: CGFloat = 0
        let showNewDot = !booking.checked
        let dimSignet = booking.isPending
        #endif
        return HStack(spacing: gap) {
            #if os(macOS)
            if isLedger { checkedMark(sel: isSelected) }
            #endif
            MerchantSignet(merchant: booking.merchant, categorySymbol: booking.categorySymbol,
                           size: rowSignetSize, showNewDot: showNewDot)
                .opacity(dimSignet ? 0.7 : 1)
                .overlay {
                    if booking.isPending {
                        RoundedRectangle(cornerRadius: rowSignetSize * (isLedger ? textScale * 0.22 : 0.28), style: .continuous)
                            .strokeBorder(RowText.symbol, style: StrokeStyle(lineWidth: 1.5, dash: [3, 3]))
                            #if os(macOS)
                            // Keep the dashes on the selection, outside even a white bitmap tile.
                            .padding(isSelected ? -2 : 0)
                            #endif
                    }
                }
                .bookingNoteOccupied()
        }
    }

    private var splitMarker: some View {
        Image(systemName: "arrow.triangle.branch")
            .appFont(.caption, weight: .semibold)
            .foregroundStyle(RowText.symbol)
            .help("Aufgeteilt in \(Int(booking.splitCount)) Teile")
            .accessibilityLabel("Aufgeteilt in \(Int(booking.splitCount)) Teile")
    }

    private var fullBody: some View {
        #if os(macOS)
        let centered = density == .compact
        #else
        let centered = isSingleLine
        #endif
        return VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: centered ? .center : .top, spacing: density == .compact ? 8 : 12) {
            if density == .compact {
                #if os(macOS)
                checkedMark(sel: isSelected)
                #endif
                Text(DateText.medium(booking.bookingDate))
                    .appFont(.callout, monospacedDigit: true)
                    .foregroundStyle(RowText.secondary)
                    .lineLimit(1)
                    .fixedSize()
                    .bookingNoteOccupied()
                    .frame(width: 80 * textScale, alignment: .leading)
            }
            rowSignet
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 5) {
                    BookingRowText(booking.merchant.name.isEmpty ? booking.bookingText : booking.merchant.name,
                                   prominent: true, wraps: wrapsMerchantName, onSingleClick: onTextSingleClick)
                        .fixedSize(horizontal: false, vertical: true)
                        .layoutPriority(1)
                    if booking.documentCount > 0 {
                        Image(systemName: "doc.text.fill")
                            .appFont(.caption)
                            #if os(macOS)
                            .foregroundStyle(isSelected ? palette.primary : Theme.accent.opacity(0.8))
                            #else
                            .foregroundStyle(Theme.accent.opacity(0.8))
                            #endif
                            .help("\(booking.documentCount) Beleg(e) – Leertaste für Vorschau")
                    }
                    if model.recurringSeries(for: booking) != nil {
                        Image(systemName: "repeat")
                            .appFont(.caption, weight: .semibold)
                            .foregroundStyle(RowText.symbol)
                            .help("Wiederkehrende Buchung")
                            .accessibilityLabel("Wiederkehrend")
                    }
                    if booking.splitCount > 0 && !categoryInSummary { splitMarker }
                    RefundLinkMarker(booking: booking)
                    #if !os(macOS)
                    if isSingleLine && showsCategoryChip {
                        ViewThatFits(in: .horizontal) {
                            BookingCategoryLabel(booking: booking, asTag: true).fixedSize()
                            Color.clear.frame(width: 0, height: 0)
                        }
                        .layoutPriority(-1)
                    }
                    #endif
                    if isSingleLine, !booking.tags.isEmpty {
                        // like the category: only when the markers fit, the purpose yields first
                        ViewThatFits(in: .horizontal) {
                            BookingTagPills(tags: booking.tags)
                            Color.clear.frame(width: 0, height: 0)
                        }
                        .layoutPriority(-1)
                    }
                    #if !os(macOS)
                    if isSingleLine, !visiblePurpose.isEmpty {
                        BookingRowText(visiblePurpose, onSingleClick: onTextSingleClick)
                            .layoutPriority(-2)
                    }
                    #else
                    if density == .compact, booking.shownCents != nil {
                        wholeAmountLabel(tint: RowText.tertiary)
                    }
                    #endif
                }
                .bookingNoteOccupied()
                if !showsDetails && !isSingleLine && !isLedger {
                    HStack(spacing: 6) {
                        metaItems
                    }
                    .bookingNoteOccupied()
                    .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
                    .clipped()
                }
            }
            #if os(macOS)
            // Keep a readable start of the merchant name before showing a full category badge.
            .frame(minWidth: density == .compact ? compactColumns.merchantMinimum : 0,
                   maxWidth: .infinity, alignment: .leading)
            #else
            .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
            #endif
            .layoutPriority(0)
            #if os(macOS)
            if density == .compact {
                compactMetadata
                rowIndicators(reserveEmptySlots: !compactColumns.packsTrailingColumns)
            }
            #else
            Spacer(minLength: isSingleLine ? 0 : 8)
            HStack(spacing: 4) {
                BookingNoteIndicator(booking: booking)
                    .bookingNoteOccupied()
                // Reserve both slots so the note stays beside the checkmark even on unchecked rows.
                ZStack {
                    if booking.checked, model.lingeringBookingID != booking.id {
                        Image(systemName: "checkmark")
                            .appFont(.caption, weight: .semibold)
                            .foregroundStyle(Theme.tertiary)
                            .help("Geprüft")
                    }
                }
                .frame(width: 14 * textScale, height: 16 * textScale)
            }
            if booking.isPending {
                Image(systemName: "clock")
                    .appFont(.caption, weight: .semibold)
                    .foregroundStyle(Theme.tertiary)
                    .help("Vorgemerkt – noch nicht gebucht")
                    .accessibilityLabel("Vorgemerkt")
            }
            #endif
            #if os(macOS)
            let amountLayout = AnyLayout(VStackLayout(alignment: .trailing, spacing: 1))
            #else
            let amountLayout = isSingleLine ? AnyLayout(HStackLayout(spacing: 8)) : AnyLayout(VStackLayout(alignment: .trailing, spacing: 1))
            #endif
            amountLayout {
                if let ref = amazonRef {
                    // Order account: the direction is never colour alone — charges get a
                    // minus, refunds a plus (and a spoken label); both are badged
                    // symmetrically (same padding, same alignment).
                    Text(ref.isRefund ? Money.signed(booking.amountCents, currency: booking.currency) : Money.format(-abs(booking.amountCents), currency: booking.currency))
                        .sensitive(.amounts)
                        .appFont(.body, weight: .semibold, monospacedDigit: true)
                        .foregroundStyle(ref.isRefund ? Theme.inflow : Theme.charge)
                        .padding(.horizontal, 8).padding(.vertical, 3)
                        .background(Capsule().fill(ref.isRefund ? Theme.inflowBadge : Theme.outflowBadge))
                        .lineLimit(1).fixedSize()
                        #if os(macOS)
                        .help(compactBalanceHelp ?? (ref.isRefund ? String(localized: "Gutschrift (Erstattung)") : String(localized: "Bestellung")))
                        #else
                        .help(ref.isRefund ? "Gutschrift (Erstattung)" : "Bestellung")
                        #endif
                        .accessibilityLabel(Text(verbatim: "\(ref.isRefund ? String(localized: "Erstattung") : String(localized: "Belastung")): \(redaction.masking(Money.format(abs(booking.amountCents), currency: booking.currency), .amounts))"))
                } else {
                    // under a category or a scope only the parts that belong there (#1662)
                    AmountLabel(cents: booking.shownCents ?? booking.amountCents, currency: booking.currency)
                        #if os(macOS)
                        .bookingRowInsets(pending: booking.isPending)
                        #endif
                        .lineLimit(1)
                        .fixedSize()
                        #if os(macOS)
                        .help((density == .compact ? compactBalanceHelp : balanceHelp) ?? "")
                        #else
                        .help(isSingleLine ? "" : balanceHelp ?? "")
                        #endif
                        #if !os(macOS)
                        .padding(.horizontal, booking.isPending ? 6 : 0)
                        .padding(.vertical, booking.isPending ? 2 : 0)
                        #endif
                        .overlay {
                            if booking.isPending {
                                Capsule().strokeBorder(RowText.symbol, style: StrokeStyle(lineWidth: 1, dash: [3, 3]))
                            }
                        }
                    #if !os(macOS)
                    if booking.shownCents != nil {
                        wholeAmountLabel(tint: RowText.tertiary)
                    }
                    #endif
                }
                #if !os(macOS)
                if let balance {
                    rowBalanceLabel(balance).lineLimit(1).fixedSize()
                }
                #endif
                #if os(macOS)
                if isLedger {
                    rowIndicators()
                        .padding(.trailing, 8)
                    if booking.shownCents != nil {
                        wholeAmountLabel(tint: RowText.tertiary)
                            .padding(.trailing, 8)
                    }
                }
                #endif
            }
            #if os(macOS)
            .modifier(BookingAmountColumn(reservesWidth: isLedger || !compactColumns.packsTrailingColumns))
            #endif
            .bookingNoteOccupied()
            #if os(macOS)
            if density == .compact, compactColumns.showsBalance {
                // Expansion keeps the balance visible. Pending rows reserve its slot.
                Group {
                    if let balance {
                        rowBalanceLabel(balance)
                            .lineLimit(1)
                            .help("Saldo nach dieser Buchung: \(redaction.masking(balance.text, .amounts))")
                    } else {
                        Color.clear.frame(height: 0)
                    }
                }
                .frame(width: CompactBookingColumns.balanceWidth * textScale, alignment: .trailing)
                .bookingNoteOccupied()
            }
            #endif
        }
        #if os(macOS)
        if isLedger {
            spaciousMetadata
            if !booking.parts.isEmpty { splitParts }
        }
        #endif
        #if os(macOS)
        let purpose = isLedger ? ledgerDetails.purpose : visiblePurpose
        #else
        let purpose = visiblePurpose
        #endif
        let hasPurpose = amazonRef == nil && !purpose.isEmpty
        if (showsDetails || density == .standard), hasPurpose {
            BookingRowText(purpose, wraps: showsDetails, onSingleClick: onTextSingleClick)
                .fixedSize(horizontal: false, vertical: true)
                .bookingNoteOccupied()
                .padding(.leading, detailInset)
        }
        if showsDetails {
            #if os(macOS)
            let typeShown = isLedger || BookingInlineDetails.compactShowsType(
                for: booking, purpose: amazonRef == nil ? purpose : "")
            let start = isLedger ? detailInset : CompactBookingColumns.dateInset(scale: textScale)
            #else
            let typeShown = false
            let start = detailInset
            #endif
            BookingInlineDetails(booking: booking, showsCategoryDropdown: showsCategoryChip,
                                 categoryInSummary: categoryInSummary || booking.splitCount > 0,
                                 typeInSummary: typeShown,
                                 merchantIndent: detailInset - start, hasPurpose: hasPurpose,
                                 onTextSingleClick: onTextSingleClick)
                .padding(.top, 4)
                .padding(.leading, start)
        }
        if !isLedger, showsDetails, !booking.parts.isEmpty { splitParts }
        if (amazonExpanded && density != .compact) || showsDetails, let ref = amazonRef {
            let source = model.amazonRefundSource(booking, requiresItems: true)
            let items = source?.list ?? ref.itemList
            if !items.isEmpty {
                VStack(alignment: .leading, spacing: 2) {
                    if source != nil {
                        Text("Erstattung zu:").appFont(.caption2).foregroundStyle(RowText.tertiary)
                    }
                    ForEach(items, id: \.self) { item in
                        orderItemText(item)
                    }
                }
                .bookingNoteOccupied()
                .padding(.leading, detailInset)
                .padding(.bottom, 4)
            }
        }
        }
        #if os(macOS)
        .frame(minHeight: (effectiveDensity == .compact ? 26 : 36) * textScale, alignment: .top)
        #else
        .frame(minHeight: 40, alignment: .top)
        #endif
        .padding(.horizontal, ViewLayout.streamRowInset)
        .padding(.vertical, effectiveDensity.verticalPadding * textScale)
        .background { rowBackground }
        #if os(macOS)
        .background {
            if density == .compact && showsDetails {
                GeometryReader { row in
                    let height = row.bounds(of: .scrollView)?.height ?? .infinity
                    Color.clear.preference(
                        key: ExpandedBookingReport.self,
                        value: ExpandedBookingReport(oversized: row.size.height > height ? booking.id : nil,
                                                     visible: expandedInView ? booking.id : nil))
                }
            }
        }
        // Remembered for every row: a row becomes visible before it is selected and expanded.
        .onScrollVisibilityChange(threshold: 0.1) { expandedInView = $0 }
        #endif
        // the row is reused for another booking (positional identity, `StreamItem`)
        .onChange(of: booking.id) {
            amazonExpanded = false
            #if os(macOS)
            expandedInView = false
            #endif
        }
    }

    private var splitParts: some View {
        #if os(macOS)
        let parts = SplitPartList(booking: booking, columns: isLedger ? ledgerColumns : nil)
        #else
        let parts = SplitPartList(booking: booking)
        #endif
        return parts
            .padding(.top, 2).padding(.bottom, 4)
            .padding(.leading, detailInset)
    }

    /// For a split booking shown in a filtered scope, name the whole bank booking.
    private func wholeAmountLabel(tint: some ShapeStyle) -> some View {
        let whole = Money.format(booking.amountCents, currency: booking.currency)
        return Text("von \(whole)")
            .sensitive(.amounts)
            .appFont(.caption, monospacedDigit: true)
            .foregroundStyle(tint)
            .lineLimit(1).fixedSize()
            .accessibilityLabel(Text("von \(redaction.masking(whole, .amounts))"))
    }

    private func rowBalanceLabel(_ balance: RunningBalance) -> some View {
        Text(balance.text)
            .sensitive(.amounts)
            .appFont(.caption, monospacedDigit: true)
            .foregroundStyle(RowText.tertiary)
            .help("Saldo nach dieser Buchung")
            .accessibilityLabel(Text(verbatim: "\(String(localized: "Saldo")): \(redaction.masking(balance.text, .amounts))"))
    }

    /// Account, category, tags and payment method or Amazon items (rows outside the Mac ledger layout).
    @ViewBuilder
    private var metaItems: some View {
        accountChip
        // category with the sidebar's icon and colour, then the payment method
        if showsCategoryChip {
            BookingCategoryLabel(booking: booking)
                .layoutPriority(1)
        }
        BookingTagMarkers(tags: booking.tags)
        secondaryMeta
    }

    @ViewBuilder
    private var accountChip: some View {
        #if !os(iOS)
        if model.showsAccountMarkers {
            AccountChip(label: model.accountShortLabel(booking.accountId), color: model.accountColor(booking.accountId),
                        symbol: model.accountSymbol(booking.accountId), compact: compactChip)
        }
        #endif
    }

    /// Order items, compact purpose, counter account or payment method.
    @ViewBuilder
    private var secondaryMeta: some View {
        if let ref = amazonRef {
            // Amazon order: what was ordered beats the "Bestellung" kind label.
            // Refunds show the refunded order's items (joined via the order code).
            let refundSource = ref.isRefund ? model.amazonRefundSource(booking, requiresItems: true) : nil
            // Refund rows start flush like every other row ("· item…");
            // the ↩ marker goes at the end of the item text.
            let lead = isLedger ? "" : "· "
            let itemsText = refundSource.map { "\(lead)\($0.items)  ↩" }
                ?? (ref.items.isEmpty ? nil : "\(lead)\(ref.items)")
            if let itemsText {
                BookingRowText(itemsText, onSingleClick: onTextSingleClick)
                    .layoutPriority(-1)
                    .help(ref.isRefund
                          ? "Erstattung für Bestellung #\(ref.code)"
                          : ref.itemList.joined(separator: "\n"))
            }
            if ref.moreCount > 0 {
                // items beyond the two shown; the drill-down lists everything
                Text("+\(ref.moreCount) weitere")
                    .appFont(.caption2, weight: .medium)
                    .foregroundStyle(RowText.tertiary)
                    .lineLimit(1)
                    .help(ref.itemList.dropFirst(2).joined(separator: "\n"))
            }
            if ref.isSubscription {
                // "D01-…" charges are the recurring Spar-Abo, plain orders are one-off
                Label("Abo", systemImage: "arrow.triangle.2.circlepath")
                    .labelStyle(.titleAndIcon)
                    .appFont(.caption2, weight: .medium)
                    .foregroundStyle(RowText.tertiary)
                    .help("Abonnement (Spar-Abo) – wiederkehrende Abbuchung")
            }
            Text("· #\(ref.code)")
                .sensitive()
                .appFont(.callout, monospacedDigit: true)
                .foregroundStyle(RowText.tertiary)
                .lineLimit(1)
                .fixedSize()
                .layoutPriority(-1)
            // drill-down when there is more than the head can show
            if ref.itemList.count > 1 || refundSource != nil {
                Button { amazonExpanded.toggle() } label: {
                    Image(systemName: amazonExpanded ? "chevron.down" : "chevron.right")
                        .appFont(.caption2, weight: .semibold)
                        .foregroundStyle(RowText.tertiary)
                }
                .buttonStyle(.borderless)
                .bookingRowControl()
                .help(amazonExpanded ? "Artikel einklappen" : "Alle Artikel anzeigen")
                .accessibilityLabel(amazonExpanded ? Text("Artikel einklappen") : Text("Alle Artikel anzeigen"))
            }
        } else if density == .compact, !density.purpose(for: booking).isEmpty {
            BookingRowText(density.purpose(for: booking), onSingleClick: onTextSingleClick)
                .layoutPriority(-1)
        } else if let counter = model.counterAccount(for: booking) {
            Text(verbatim: "\(isLedger ? "" : "· ")⇄ \(counter.name)")
                .sensitive()
                .appFont(.callout)
                .foregroundStyle(RowText.secondary)
                .lineLimit(1)
                .layoutPriority(-1)
        } else if !booking.paymentMethod.isEmpty {
            Text(verbatim: "\(isLedger ? "" : "· ")\(booking.paymentMethod)")
                .appFont(.callout)
                .foregroundStyle(RowText.secondary)
                .lineLimit(1)
                .layoutPriority(-1)
        }
    }

    @ViewBuilder
    private func orderItemText(_ item: String) -> some View {
        let text = Text(item).sensitive().appFont(.callout).foregroundStyle(RowText.secondary)
        if redaction.allowsBookingTextCopy {
            text.textSelection(.enabled)
        } else {
            text
        }
    }
}

/// Light diagonal hatching that marks a not yet booked ("vorgemerkt") row.
/// Drawn with the theme's secondary colour, so it reads in light and dark.
struct PendingHatch: View {
    var spacing: CGFloat = 14
    var body: some View {
        Canvas { ctx, size in
            var path = Path()
            var x = -size.height
            while x < size.width {
                path.move(to: CGPoint(x: x, y: size.height))
                path.addLine(to: CGPoint(x: x + size.height, y: 0))
                x += spacing
            }
            ctx.stroke(path, with: .color(Theme.pendingStripe), lineWidth: spacing / 2)
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

/// Bar below the list while several bookings are selected (#878): count and sum over all
/// accounts, one sum per currency. Observes the selection itself, so the list is not invalidated.
private struct SelectionSummaryBar: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        if model.isSelectingAllBookings || model.selectAllAfterReload {
            // ⌘A loads the rest of the list first (#1696): no partial count or sum meanwhile
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text("Alle \(model.bookingCountLabel) Buchungen werden ausgewählt …")
                    .appFont(.callout, weight: .medium, monospacedDigit: true)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 20).padding(.vertical, 10)
            .frame(maxWidth: .infinity)
            .background(.bar)
            .overlay(alignment: .top) { Divider() }
        } else if model.isMultiSelection {
            SelectionSummaryContent(count: model.selectedBookingIDs.count, totals: model.selectionTotals)
                .padding(.horizontal, 20).padding(.vertical, 10)
                .frame(maxWidth: .infinity)
                .background(.bar)
                .overlay(alignment: .top) { Divider() }
                .transition(.move(edge: .bottom).combined(with: .opacity))
        }
    }
}

/// The same per-currency summary at desktop and phone widths (#3150).
struct SelectionSummaryContent: View {
    let count: Int
    let totals: [SelectionTotal]
    @Environment(\.reportRedaction) private var redaction

    var body: some View {
        let title = Text("\(count) Buchungen ausgewählt")
            .appFont(.callout, weight: .medium, monospacedDigit: true)
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                title
                Spacer(minLength: 0)
                VStack(alignment: .trailing, spacing: 4) {
                    ForEach(totals, id: \.currency) { total in
                        HStack(spacing: 16) { amounts(total) }
                    }
                }
            }
            // Narrow list or large text: wrap whole label/value pairs.
            VStack(alignment: .leading, spacing: 6) {
                title
                ForEach(totals, id: \.currency) { total in
                    TagFlow(spacing: 8) { amounts(total) }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    @ViewBuilder private func amounts(_ total: SelectionTotal) -> some View {
        if let flow = total.flow {
            amount("Einnahmen", flow.income, total.currency)
            amount("Ausgaben", flow.expense, total.currency)
        }
        amount("Summe", total.cents, total.currency)
    }

    private func amount(_ label: LocalizedStringKey, _ cents: Int64, _ currency: String) -> some View {
        LabeledContent(label) {
            // AmountLabel masks at the measured text width. Keep both the mask and
            // line breaks independent of the hidden amount, including its sign.
            AmountLabel(cents: redaction.effective.contains(.amounts) ? 0 : cents, currency: currency, badge: false)
        }
        .labeledContentStyle(.inlineSum)
    }
}

/// "Summe  1.234,56 €" on one line (the default macOS style puts label and value apart).
private struct InlineSumStyle: LabeledContentStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 8) {
            configuration.label.appFont(.callout).foregroundStyle(Theme.secondary)
            configuration.content
        }
    }
}
private extension LabeledContentStyle where Self == InlineSumStyle {
    static var inlineSum: InlineSumStyle { InlineSumStyle() }
}

/// Selection highlight reads selection locally instead of invalidating day cards.
/// Compact booking rows also observe the active selection to expand their details.
private struct RowSelectionBackground: View {
    @Environment(AppModel.self) private var model
    @Environment(\.listSelectionPalette) private var palette
    let id: Booking.ID

    var body: some View {
        if model.selectedBookingIDs.contains(id) {
            #if os(macOS)
            ListSelectionFill(palette: palette)
            #else
            Theme.selection
            #endif
        } else {
            Color.clear
        }
    }
}

/// "Selected" for assistive technologies; like `RowSelectionBackground`, it keeps
/// the selection out of the day card's dependencies.
private struct RowSelectionTraits: ViewModifier {
    @Environment(AppModel.self) private var model
    let id: Booking.ID

    func body(content: Content) -> some View {
        content.accessibilityAddTraits(model.selectedBookingIDs.contains(id) ? [.isButton, .isSelected] : .isButton)
    }
}

#if os(macOS)
/// What the expanded row of the compact stream reports (only it does; scrolling alone never changes this):
/// whether it is taller than the viewport, and whether at least a tenth of it is in view. A row that is
/// not built reports nothing.
private struct ExpandedBookingReport: PreferenceKey, Equatable {
    var oversized: Booking.ID?
    var visible: Booking.ID?
    static let defaultValue = ExpandedBookingReport()
    static func reduce(value: inout ExpandedBookingReport, nextValue: () -> ExpandedBookingReport) {
        let next = nextValue()
        value = ExpandedBookingReport(oversized: value.oversized ?? next.oversized,
                                      visible: value.visible ?? next.visible)
    }
}
#endif

/// Scrolls the stream to the selected booking. A view of its own, so the
/// selection is not a dependency of the whole list.
private struct SelectionScroller: View {
    @Environment(\.bookingDensity) private var density
    @Environment(AppModel.self) private var model
    let proxy: ScrollViewProxy
    #if os(macOS)
    let oversized: Booking.ID?
    let visible: Booking.ID?
    @State private var keyboardTarget: Booking.ID?
    /// The latest `oversized`, readable from the delayed re-aims (the property is a copy at call time).
    @State private var liveOversized: Booking.ID?
    @State private var liveVisible: Booking.ID?
    #endif

    var body: some View {
        Color.clear
            #if os(macOS)
            // A distant lazy row may not have been measured at the time of the move.
            .onChange(of: visible, initial: true) { _, id in liveVisible = id }
            .onChange(of: oversized, initial: true) { _, id in
                liveOversized = id
                guard let id, id == keyboardTarget, id == model.selectedBookingID else { return }
                reveal(id, byKeyboard: true)
            }
            #endif
            .onChange(of: model.selectedBookingID) { _, id in
                guard let id else { return }
                // the day jump already scrolled to the day: do not override it
                if model.jumpSelectedBookingID == id { model.jumpSelectedBookingID = nil; return }
                scroll(to: id)
            }
            // A keyboard move onto the row that is already selected (Pos1 on the first row,
            // Ende/Bild↓ on the last) changes no selection: scroll to it anyway.
            .onChange(of: model.keyboardScrollToken) { _, _ in
                guard let id = model.selectedBookingID else { return }
                scroll(to: id)
            }
    }

    private func scroll(to id: Booking.ID) {
        let byKeyboard = model.keyboardSelectedBookingID == id
        model.keyboardSelectedBookingID = nil
        #if os(macOS)
        keyboardTarget = byKeyboard && density == .compact ? id : nil
        #endif
        reveal(id, byKeyboard: byKeyboard)
    }

    private func reveal(_ id: Booking.ID, byKeyboard: Bool) {
        #if os(macOS)
        let exceedsViewport = oversized == id
        #else
        let exceedsViewport = false
        #endif
        // Both streams expose each booking as a lazy row with a typed ID,
        // so the proxy can find the target before it is on screen.
        guard let slot = model.showsNewBookings ? .newBooking(id) : model.streamSlots.booking[id] else { return }
        // Without animation for the keyboard: while an arrow key is held down each step restarted
        // it, and the list fell behind the selection until the key was released.
        let anchor = SelectionScrollAnchor.anchor(
            density: density, byKeyboard: byKeyboard, exceedsViewport: exceedsViewport)
        withAnimation(byKeyboard ? nil : Motion.animation(.easeOut(duration: 0.15))) {
            proxy.scrollTo(slot, anchor: anchor)
        }
        guard byKeyboard else { return }
        // A far jump (End, Home) aims with estimated heights of rows not yet laid out and can stop
        // short of its target. After a window resize the stack also keeps the old heights of the rows
        // above and takes an unbuilt target for visible (#3490). So aim again, explicitly, until the
        // expanded row reports that it is in view, unless the selection moved on or the user scrolls.
        #if os(macOS)
        let userScroll = UserScrollWatch()
        #endif
        Task { @MainActor in
            for delay in [150, 100, 100, 100, 100] {
                try? await Task.sleep(for: .milliseconds(delay))
                guard model.selectedBookingID == id else { return }
                #if os(macOS)
                if userScroll.hasScrolled { return } // aiming on would pull the list back
                if density == .compact, liveVisible == id { return }
                let retryAnchor = density == .compact ? UnitPoint.top
                    : anchor
                #else
                let retryAnchor = anchor
                #endif
                proxy.scrollTo(slot, anchor: retryAnchor)
            }
        }
    }
}

#if os(macOS)
/// Notes whether the user scrolls (trackpad, wheel, scroll bar) while it exists; `scrollTo` does not count.
/// Not `onScrollPhaseChange`: it leaves out a short scroll right after a `scrollTo`.
@MainActor
private final class UserScrollWatch: NSObject {
    private(set) var hasScrolled = false

    override init() {
        super.init()
        NotificationCenter.default.addObserver(self, selector: #selector(didScroll),
                                               name: NSScrollView.didLiveScrollNotification, object: nil)
    }

    @objc private func didScroll() { hasScrolled = true }
}
#endif

/// Where the stream scrolls a newly selected booking to (#993).
enum SelectionScrollAnchor {
    /// Reveal only the clipped edge. A compact row taller than the viewport
    /// needs an explicit anchor so the keyboard user sees its title (#3287).
    static func anchor(density: BookingDensity, byKeyboard: Bool, exceedsViewport: Bool = false) -> UnitPoint? {
        #if os(macOS)
        density == .compact && byKeyboard && exceedsViewport ? .top : nil
        #else
        density != .standard && byKeyboard ? .top : nil
        #endif
    }
}

#if os(macOS)
/// The "•••" of the selected row and of the row under the pointer.
struct BookingActions: View {
    let booking: Booking
    let isSelected: Bool
    @Binding var isHovered: Bool
    let tint: Color

    var body: some View {
        if isSelected || isHovered {
            BookingActionsButton(booking: booking, isSelected: isSelected, tint: tint)
        }
    }
}

/// Building the menu takes time, too much for every row that passes under the pointer while the list
/// scrolls: a hovered row draws the dots and gets the menu once the pointer rests on the row or reaches them.
private struct BookingActionsButton: View {
    let booking: Booking
    let isSelected: Bool
    let tint: Color
    @State private var needsMenu = false

    var body: some View {
        if isSelected || needsMenu {
            BookingActionsMenu(booking: booking, tint: tint)
        } else {
            BookingActionsDots(tint: tint)
                .fixedSize()
                .accessibilityHidden(true) // the menu that follows has the label
                .onHover { if $0 { needsMenu = true } }
                .task {
                    // cancelled when the pointer leaves the row
                    guard (try? await Task.sleep(for: .milliseconds(150))) != nil else { return }
                    needsMenu = true
                }
        }
    }
}

private struct BookingActionsDots: View {
    let tint: Color

    var body: some View {
        Text(verbatim: "•••")
            .appFont(.caption2, weight: .bold)
            .foregroundStyle(tint)
    }
}

/// "•••" under the amount of a Mac booking row (Golden Gate workbench, #1866): the frequent actions of
/// the context menu, for that booking (or the multiple selection containing it, like the context menu).
private struct BookingActionsMenu: View {
    @Environment(AppModel.self) private var model
    @Environment(\.reportRedaction) private var redaction
    let booking: Booking
    let tint: Color

    var body: some View {
        Menu {
            Button(booking.checked ? "Als ungeprüft markieren" : "Als geprüft markieren", systemImage: "checkmark.circle") {
                model.setChecked(!booking.checked, for: booking)
            }
            CategoryAssignMenu(booking: booking)
            Divider()
            Button("Regel für diesen Händler erstellen …", systemImage: "wand.and.stars") { model.openRuleEditor(from: booking) }
            // pending bookings and loan payments linked by hand can't be split (#1662)
            Button("Umsatz aufteilen …", systemImage: "arrow.triangle.branch") { model.openSplit(booking) }
                .disabled(model.splitBlockReason(for: booking) != nil)
            if booking.documentCount > 0 || !booking.counterpartyIban.isEmpty { Divider() }
            if booking.documentCount > 0 {
                // as Space in the list and ⌘Y
                Button("Beleg in Quick Look anzeigen", systemImage: "eye") {
                    if let d = model.documents(for: booking).first { model.quickLook(d) }
                }
            }
            if !booking.counterpartyIban.isEmpty {
                Button("IBAN kopieren", systemImage: "doc.on.doc") {
                    guard redaction.allowsBookingTextCopy, let iban = model.counterpartyIBANToCopy(for: booking) else { return }
                    copyToPasteboard(iban)
                }
                .disabled(!redaction.allowsBookingTextCopy || model.counterpartyIBANToCopy(for: booking) == nil)
            }
        } label: {
            BookingActionsDots(tint: tint)
        }
        // not `.borderlessButton`: AppKit draws that label itself and ignores `tint` (#2594)
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("Aktionen")
        .accessibilityLabel("Aktionen")
        .bookingRowControl()
    }
}
#endif

/// Category of a booking as in the sidebar: its icon and colour
/// ("Ohne Kategorie" like the sidebar entry, in the warning colour).
struct BookingCategoryLabel: View {
    let booking: Booking
    var showsPath = false
    /// Booking rows on the Mac: a quiet rounded pill (`tag(none:)`) instead of the inline label.
    var asTag = false
    var onSelection = false
    var iconOnly = false
    /// Compact uses the same badge height for the full label and its symbol fallback.
    var compactScale: CGFloat? = nil
    var ledgerIconWidth: CGFloat? = nil
    @Environment(AppModel.self) private var model
    @Environment(\.reportRedaction) private var redaction
    @Environment(\.listSelectionPalette) private var palette
    #if os(macOS)
    @State private var showsPicker = false
    #endif

    private func categoryInk(none: Bool, hex: String) -> Color {
        if onSelection { return palette.readable(hex: none ? Theme.warningSpec.light : hex) }
        return none ? Theme.warning : Color.readable(hex: hex)
    }

    var body: some View {
        let none = booking.categoryName.isEmpty
        HStack(spacing: 3) {
            #if os(macOS)
            // A tap target, not a `Button`: SwiftUI registers every button for keyboard focus, and
            // each row a scroll brought in rebuilt that registry for the whole list (the largest
            // share of main-thread time while scrolling). To assistive technologies it stays a button.
            Group {
                if asTag {
                    tag(none: none)
                } else {
                    HStack(spacing: 3) {
                        label(none: none)
                        Image(systemName: "chevron.down").appFont(.caption2).accessibilityHidden(true)
                    }
                    .foregroundStyle(categoryInk(none: none, hex: booking.categoryColorHex))
                }
            }
            .contentShape(Rectangle())
            .onTapGesture { showsPicker = true }
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.isButton)
            .accessibilityAction { showsPicker = true }
            .bookingRowControl()
            .capturablePopover(isPresented: $showsPicker, arrowEdge: .bottom) {
                BookingCategoryPicker(booking: booking) { showsPicker = false }
                    .environment(model)
            }
            .onChange(of: booking.id) { showsPicker = false }
            #else
            label(none: none).foregroundStyle(categoryInk(none: none, hex: booking.categoryColorHex))
            #endif
            if none && !asTag { BookingSuggestionHint(booking: booking) }
        }
    }

    /// Category badge (Golden Gate): its symbol and name in the category colour on a light tint of
    /// it; without a category a dashed outline in the warning colour.
    private func tag(none: Bool) -> some View {
        let name = none ? model.uncategorizedLabel : booking.categoryName
        let hex = booking.categoryColorHex.isEmpty ? "#64748B" : booking.categoryColorHex
        let shape = RoundedRectangle(cornerRadius: 5, style: .continuous)
        let ink = categoryInk(none: none, hex: hex)
        return HStack(alignment: .center, spacing: 4) {
            if compactScale != nil || iconOnly || (!none && !booking.categorySymbol.isEmpty) {
                let icon = none ? "questionmark.folder" :
                    (booking.categorySymbol.isEmpty ? SymbolCatalog.defaultCategorySymbol : booking.categorySymbol)
                if let compactScale {
                    Image(systemName: icon)
                        .resizable().scaledToFit()
                        .frame(width: 12 * compactScale, height: 12 * compactScale)
                        .accessibilityHidden(true)
                } else {
                    Image(systemName: icon)
                        .appFont(.caption2, weight: .semibold)
                        .accessibilityHidden(true)
                }
            }
            if !iconOnly {
                Text(none ? "\(name) ▾" : name)
                    .sensitive(.categoryNames)
                    .appFont(.caption2, weight: .semibold)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
        }
        .foregroundStyle(ink)
        .padding(.horizontal, 6 * (compactScale ?? 1))
        .padding(.vertical, compactScale == nil ? 2 : 0)
        .frame(height: compactScale.map { 20 * $0 })
        .background {
            if none {
                shape.strokeBorder(ink, style: StrokeStyle(lineWidth: 1, dash: [3, 2]))
            } else {
                shape.fill(onSelection ? palette.tagFill : Color(hex: hex).opacity(0.13))
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: redaction.masking(name, .labels)))
        .help(redaction.masking(showsPath || booking.categoryPath.isEmpty ? name : booking.categoryPath, .labels))
    }

    private func label(none: Bool) -> some View {
        HStack(spacing: 3) {
            Image(systemName: none
                ? "questionmark.folder"
                : (booking.categorySymbol.isEmpty ? SymbolCatalog.defaultCategorySymbol : booking.categorySymbol))
                .appFont(.caption)
                .frame(width: ledgerIconWidth)
            let name = showsPath && !booking.categoryPath.isEmpty ? booking.categoryPath : booking.categoryName
            Text(none ? model.uncategorizedLabel : name)
                .sensitive(.categoryNames)
                .appFont(.callout, weight: .medium)
                .lineLimit(ledgerIconWidth != nil && showsPath ? nil : 1)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

/// Tags of a booking row as quiet "#name" pills (6 pt radius); up to two, then „+n“.
private struct BookingTagPills: View {
    let tags: [BookingTag]
    @Environment(\.onSelectedBookingRow) private var onSelection
    @Environment(\.listSelectionPalette) private var palette
    @Environment(\.textScale) private var textScale
    /// A tooltip can't carry `.sensitive()`: no names in it while a bug report is taken.
    @Environment(\.reportRedaction) private var redaction
    /// Neutral grey tint of the workbench (rgba 128, 136, 150 at 15 %), the same in both schemes.
    static let pillFill = Color(red: 128 / 255, green: 136 / 255, blue: 150 / 255).opacity(0.15)

    var body: some View {
        if !tags.isEmpty {
            HStack(spacing: 4) {
                ForEach(tags.prefix(2), id: \.id) { t in
                    Text(verbatim: "#\(t.name)")
                        .appFont(.caption2, weight: .medium)
                        .lineLimit(1).truncationMode(.tail)
                        .frame(maxWidth: 110 * textScale, alignment: .leading)
                        .padding(.horizontal, 6).padding(.vertical, 2)
                        .background(RoundedRectangle(cornerRadius: 5, style: .continuous)
                            .fill(onSelection ? palette.tagFill : Self.pillFill))
                        .help(redaction.contains(.tagNames) ? "" : t.name)
                }
                if tags.count > 2 {
                    TagOverflowBadge(tags: tags)
                }
            }
            .foregroundStyle(onSelection ? palette.primary : Theme.secondary)
            .fixedSize()
            .sensitive(.tagNames)
            .accessibilityElement(children: .combine)
            .accessibilityLabel(Text("Tags: \(tags.map(\.name).joined(separator: ", "))"))
        }
    }
}

/// The history's suggestion (#664) behind "Ohne Kategorie": the category the
/// booking would get, in the secondary colour so it never reads as assigned.
/// A view of its own, so only uncategorised rows depend on the suggestions.
private struct BookingSuggestionHint: View {
    let booking: Booking
    @Environment(AppModel.self) private var model

    var body: some View {
        if let s = model.listSuggestions[booking.id],
           let category = model.categories.first(where: { $0.id == s.categoryId }) {
            HStack(spacing: 3) {
                Image(systemName: "clock.arrow.circlepath").appFont(.caption)
                Text(category.name).sensitive(.categoryNames).appFont(.callout).lineLimit(1)
            }
            .foregroundStyle(RowText.secondary)
            .padding(.leading, 4)
            .accessibilityElement(children: .combine)
            .accessibilityLabel(Text("Vorschlag: \(category.name)"))
        }
    }
}

/// Account of a booking in mixed lists: the account's symbol in its colour
/// + short name (#170 – a symbol is easier to spot than a small dot).
struct AccountChip: View {
    let label: String
    let color: Color
    var symbol = "building.columns"
    @Environment(\.onSelectedBookingRow) private var onSelection
    @Environment(\.listSelectionPalette) private var palette
    /// Narrow rows: just the symbol (the category keeps the room). Otherwise the label shows
    /// whenever the whole chip fits the room the row offers.
    var compact = false

    var body: some View {
        let ink = onSelection ? palette.primary : color
        AccountChipLayout {
            Capsule().fill(onSelection ? palette.tagFill : color.opacity(0.12))
            Image(systemName: symbol)
                .appFont(.caption, weight: .semibold)
                .foregroundStyle(ink)
            if !compact {
                Text(label)
                    .sensitive()
                    .appFont(.subheadline, weight: .medium)
                    .foregroundStyle(ink)
                    .lineLimit(1)
            }
        }
        // a label that does not fit is placed outside the chip
        .clipped()
        .help(label)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text("Konto: \(label)"))
    }
}

/// Symbol and label in a tinted capsule, or only the symbol when the full chip does not fit
/// the offered width (or there is no label). One layout instead of `ViewThatFits` over a full
/// and a compact chip, which built and measured both for every booking row on screen.
/// Subviews: capsule, symbol, optional label.
private struct AccountChipLayout: Layout {
    private static let padding: CGFloat = 6
    private static let spacing: CGFloat = 4
    private static let vertical: CGFloat = 1.5

    /// Ideal sizes, measured once per subview change: the stack around the chip asks for its
    /// size several times per layout pass.
    struct Sizes {
        var icon: CGSize
        var label: CGSize?
        var full: CGSize?
        var compact: CGSize
    }

    func makeCache(subviews: Subviews) -> Sizes {
        let icon = subviews[1].sizeThatFits(.unspecified)
        let label = subviews.count > 2 ? subviews[2].sizeThatFits(.unspecified) : nil
        let full = label.map {
            CGSize(width: Self.padding * 2 + icon.width + Self.spacing + $0.width,
                   height: max(icon.height, $0.height) + Self.vertical * 2)
        }
        return Sizes(icon: icon, label: label, full: full,
                     compact: CGSize(width: icon.width, height: icon.height + Self.vertical * 2))
    }

    func updateCache(_ cache: inout Sizes, subviews: Subviews) {
        cache = makeCache(subviews: subviews)
    }

    /// The full chip when it fits `width` (nil: ideal size, no limit).
    private func full(_ cache: Sizes, within width: CGFloat?) -> CGSize? {
        cache.full.flatMap { (width ?? .infinity) >= $0.width ? $0 : nil }
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout Sizes) -> CGSize {
        full(cache, within: proposal.width) ?? cache.compact
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout Sizes) {
        let showsLabel = full(cache, within: bounds.width + 0.5) != nil
        let iconX = bounds.minX + (showsLabel ? Self.padding : 0)
        subviews[0].place(at: bounds.origin, proposal: showsLabel ? ProposedViewSize(bounds.size) : .zero)
        subviews[1].place(at: CGPoint(x: iconX, y: bounds.midY), anchor: .leading, proposal: ProposedViewSize(cache.icon))
        guard subviews.count > 2, let label = cache.label else { return }
        // outside the clipped bounds when it does not fit
        let labelX = showsLabel ? iconX + cache.icon.width + Self.spacing : bounds.maxX + 1000
        subviews[2].place(at: CGPoint(x: labelX, y: bounds.midY), anchor: .leading, proposal: ProposedViewSize(label))
    }
}

#if os(macOS)
extension EnvironmentValues {
    @Entry var compactBookingWidth: CGFloat = .infinity
}

/// One budget per viewport, independent of the merchant, review state and split notes.
struct BookingLedgerColumns {
    let width: CGFloat
    let scale: CGFloat

    static let statusSlotWidth: CGFloat = 20
    var statusWidth: CGFloat { Self.statusSlotWidth * scale }
    static let statusGap: CGFloat = 4
    var iconWidth: CGFloat { 14 * scale }
    var detailInset: CGFloat { statusWidth + Self.statusGap + 36 * scale + 12 }
    var categoryWidth: CGFloat { 136 * scale }
    var gap: CGFloat { 8 }

    // Budget for the two text fields after the signet, before the amount column.
    // Standard has a slightly smaller signet, so this also fits its two-line row.
    private var fieldsWidth: CGFloat {
        width - 2 * ViewLayout.streamRowInset - detailInset - 12 - BookingAmountColumn.width * scale - gap
    }

    var stacksCategory: Bool { fieldsWidth < categoryWidth + 76 * scale }

    // At narrow widths the category owns the second line. The inspector keeps the purpose.
    var standardCategoryWidth: CGFloat? { stacksCategory ? nil : categoryWidth }

    var metadataLayout: AnyLayout {
        stacksCategory
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 2))
            : AnyLayout(HStackLayout(alignment: .firstTextBaseline, spacing: gap))
    }
}

/// Shared width budget for the compact list, including its selected row.
struct CompactBookingColumns {
    static let signetSize: CGFloat = 26
    static func dateInset(scale: CGFloat) -> CGFloat {
        BookingLedgerColumns.statusSlotWidth * scale + 8
    }

    static func textInset(scale: CGFloat) -> CGFloat {
        dateInset(scale: scale) + (80 + signetSize) * scale + 2 * 8
    }

    static let balanceWidth: CGFloat = 84
    let width: CGFloat
    let scale: CGFloat
    let hasBalance: Bool

    private var fixedWidth: CGFloat {
        // Left edge through merchant start, then the two indicators and amount.
        Self.textInset(scale: scale) + (14 + 18 + BookingAmountColumn.width) * scale
            + 2 * ViewLayout.streamRowInset + 2 * 8 + 4
    }

    // Reserve room for a short merchant prefix and the 12 pt symbol with two 6 pt insets.
    // Adding the optional balance must not displace a category that already fits.
    private var symbolWidth: CGFloat { 24 * scale }
    private var minimumTextWidth: CGFloat { 48 * scale + 8 + symbolWidth }

    var merchantMinimum: CGFloat {
        showsCategory ? min(64 * scale, textWidth - 8 - symbolWidth) : 0
    }

    var showsBalance: Bool {
        hasBalance && width >= fixedWidth + minimumTextWidth + Self.balanceWidth * scale + 8
    }

    private var textWidth: CGFloat {
        width - fixedWidth - (showsBalance ? Self.balanceWidth * scale + 8 : 0)
    }

    var showsCategory: Bool { textWidth >= minimumTextWidth }

    // At minimum window width with the inspector and 130% text, the fixed slots
    // alone can fill the row. Keep both text axes, but pay only for actual amounts
    // and indicators. Don't spend the recovered space on optional metadata.
    var packsTrailingColumns: Bool { width < fixedWidth + minimumTextWidth }

    var categoryWidth: CGFloat {
        let available = textWidth - 120 * scale - 8
        // At narrow widths keep one symbol column across all rows, even for short names.
        return available < 80 * scale ? symbolWidth : min(136 * scale, available)
    }

    var minimumPurposeWidth: CGFloat { 80 * scale }

    func purposeWidth(includesCategory: Bool) -> CGFloat? {
        let available = textWidth - (includesCategory && showsCategory ? categoryWidth + 8 : 0) - 8
        guard available.isFinite, available >= 120 * scale + minimumPurposeWidth else { return nil }
        return min(available / 2, available - 120 * scale)
    }
}

extension AmountLabel {
    /// Credits already have 8 pt inside their capsule. Keep the currency edge
    /// fixed for debits and zero, including inside the pending outline.
    func bookingRowInsets(pending: Bool) -> some View {
        self.padding(.horizontal, cents > 0 ? 0 : 8)
            .padding(.vertical, pending ? 2 : 0)
    }
}

/// A shared minimum for six integer digits plus sign, currency and badge padding.
/// Keep the ideal width when a bigger amount needs more room in this row.
struct BookingAmountColumn: ViewModifier {
    static let width: CGFloat = 136
    var reservesWidth = true
    @Environment(\.textScale) private var textScale

    func body(content: Content) -> some View {
        content
            .lineLimit(1)
            .fixedSize(horizontal: true, vertical: false)
            .frame(minWidth: reservesWidth ? Self.width * textScale : 0, alignment: .trailing)
            .fixedSize(horizontal: true, vertical: false)
    }
}
#endif

/// Outflows dark slate (or red / orange, Einstellungen › Allgemein, #218), inflows an
/// emerald (or blue) badge; the sign always carries the direction too.
struct AmountLabel: View {
    let cents: Int64
    /// The booking's own currency; an empty one is EUR (as in the core).
    var currency: String = "EUR"
    /// Mac booking rows (Golden Gate): a plain green "+" amount without the capsule.
    var badge = true
    @Environment(\.negativeAmountStyle) private var negativeStyle
    @Environment(\.onSelectedBookingRow) private var onSelectedRow
    @Environment(\.listSelectionPalette) private var palette

    private var code: String { currency.isEmpty ? "EUR" : currency.uppercased() }

    private var amountInk: Color {
        if !onSelectedRow { return cents == 0 ? Theme.outflow : negativeStyle.ink(cents) }
        if cents <= 0 { return palette.primary }
        return negativeStyle == .contrast ? palette.readable(hex: negativeStyle.positiveSpec.light) : palette.positive
    }

    var body: some View {
        if !badge {
            Text(cents > 0 ? Money.signed(cents, currency: code) : Money.format(cents, currency: code))
                .sensitive(.amounts)
                .appFont(.body, weight: .semibold, monospacedDigit: true)
                .foregroundStyle(amountInk)
        } else if cents > 0 {
            Text(Money.signed(cents, currency: code))
                .sensitive(.amounts)
                .appFont(.body, weight: .semibold, monospacedDigit: true)
                .foregroundStyle(amountInk)
                .padding(.horizontal, 8).padding(.vertical, 3)
                .background(Capsule().fill(onSelectedRow ? palette.tagFill : negativeStyle.positiveBadge))
        } else {
            Text(Money.format(cents, currency: code))
                .sensitive(.amounts)
                .appFont(.body, weight: .medium, monospacedDigit: true)
                .foregroundStyle(amountInk)
        }
    }
}

/// End of the list: the default limit cut off older bookings – offer to load them.
struct LoadMoreBookingsFooter: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        VStack(spacing: 8) {
            Text("\(model.loadedMatchingCount) von \(model.loadedMatchingCount + model.remainingBookingCount) Buchungen geladen – ältere Buchungen sind noch nicht sichtbar.")
                .appFont(.caption).foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            // always laid out, only faded: the footer keeps its height while a page loads
            ProgressView().controlSize(.small)
                .opacity(model.isLoadingMoreBookings ? 1 : 0)
                .accessibilityHidden(!model.isLoadingMoreBookings)
            HStack(spacing: 10) {
                Button("Weitere Buchungen laden") { model.loadMoreBookings() }
                    .disabled(model.isLoadingMoreBookings)
                Button("Alle Buchungen laden") { model.loadAllBookings() }
            }
            .buttonStyle(.bordered)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 16)
        // The footer scrolled into view: fetch the next page. Runs again after
        // each page for as long as the footer stays visible.
        .task(id: model.bookings.count) { model.loadMoreBookings() }
    }
}

/// Window title from `model.title`, read in the modifier's own body so a title change re-runs
/// only this modifier, not the view that applies it. macOS: the window carries the view's
/// title, the toolbar does not show it (macOS 15+). iOS keeps the empty navigation title.
struct WindowTitle: ViewModifier {
    @Environment(AppModel.self) private var model
    /// The title bar is drawn by AppKit, so `.sensitive()` cannot cover it:
    /// any bug report capture shows the app name (the title may be an account).
    @Environment(\.reportRedaction) private var redaction

    func body(content: Content) -> some View {
        #if os(macOS)
        let title = redaction.isDisjoint(with: [.personal, .labels]) ? model.title : "GiroCrab"
        content.navigationTitle(title).toolbar(removing: .title)
        #else
        content.navigationTitle("")
        #endif
    }
}

/// The booking list's native iOS toolbar.
#if os(iOS)
struct MainToolbar: ViewModifier {
    @Environment(AppModel.self) private var model
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.horizontalSizeClass) private var sizeClass

    private var syncInMenu: Bool { sizeClass == .compact && dynamicTypeSize.isAccessibilitySize }

    private var syncButton: some View {
        Button("Abrufen", systemImage: "arrow.triangle.2.circlepath") { model.requestSyncAll() }
            .disabled(model.bankingBlocksAll)
    }

    func body(content: Content) -> some View {
        content.toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                if !syncInMenu { syncButton }
                Menu {
                    Button("Überweisen", systemImage: "paperplane") { model.openTransfer() }
                        .disabled(!model.canTransfer)
                    Button("Neue Buchung …", systemImage: "plus") { model.openManualBooking() }
                        .disabled(!model.canAddManualBooking)
                } label: { Label("Neu", systemImage: "plus") }
                Menu {
                    if syncInMenu { syncButton }
                    Button("Umsätze exportieren …", systemImage: "square.and.arrow.up") { model.openBookingExport() }
                    Button("Drucken …", systemImage: "printer") { model.showPrintSheet = true }
                    Button("Regeln", systemImage: "wand.and.stars") { model.openRuleEditor() }
                    Divider()
                    AppMenuItems()
                } label: { Label("Mehr", systemImage: "ellipsis") }
            }
        }
    }
}

#else
/// A double-click that no control handles bubbles up to the title bar, which zooms the window: not from the search field.
final class ToolbarAccessoryController: NSTitlebarAccessoryViewController {
    override func mouseUp(with event: NSEvent) {
        if !SearchFieldBackdrop.contains(event, in: view) { super.mouseUp(with: event) }
    }
}

/// A leading title-bar accessory sits next to the window buttons and stays outside AppKit's toolbar overflow.
struct MacTitlebarAccessory<Content: View>: NSViewRepresentable {
    let showsToolbar: Bool
    let height: CGFloat
    let geometry: MacToolbarGeometry
    @ViewBuilder let content: () -> Content

    final class Host: NSView {
        private let controller = ToolbarAccessoryController()
        private let hostingView = NSHostingView(rootView: AnyView(EmptyView()))
        private weak var installedWindow: NSWindow?
        private var showsToolbar = true
        private var height: CGFloat = 38
        private var geometry: MacToolbarGeometry?

        override init(frame: NSRect) {
            super.init(frame: frame)
            hostingView.sizingOptions = []
            controller.view = hostingView
            controller.layoutAttribute = .leading
        }

        required init?(coder: NSCoder) { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard installedWindow !== window else { return }
            detach()
            guard let window else { return }
            installedWindow = window
            resizeAccessory()
            window.addTitlebarAccessoryViewController(controller)
            NotificationCenter.default.addObserver(self, selector: #selector(windowResized(_:)),
                                                  name: NSWindow.didResizeNotification, object: window)
        }

        func update(content: AnyView, showsToolbar: Bool, height: CGFloat, geometry: MacToolbarGeometry) {
            hostingView.rootView = content
            self.showsToolbar = showsToolbar
            self.height = height
            self.geometry = geometry
            resizeAccessory()
        }

        func detach() {
            guard let installedWindow else { return }
            NotificationCenter.default.removeObserver(self, name: NSWindow.didResizeNotification, object: installedWindow)
            if let index = installedWindow.titlebarAccessoryViewControllers.firstIndex(where: { $0 === controller }) {
                installedWindow.removeTitlebarAccessoryViewController(at: index)
            }
            self.installedWindow = nil
        }

        @objc private func windowResized(_ notification: Notification) {
            resizeAccessory()
        }

        private func resizeAccessory() {
            guard let window = installedWindow else { return }
            // After the layout pass; not for an accessory that has left its window by then.
            DispatchQueue.main.async { [weak self, weak window] in
                guard let self, let window, installedWindow === window else { return }
                geometry?.accessoryStart = hostingView.convert(NSPoint.zero, to: nil).x
            }
            let zoom = window.standardWindowButton(.zoomButton)
            let trafficLightEdge = zoom.map { $0.convert($0.bounds, to: nil).maxX } ?? 80
            let width = showsToolbar ? max(40, window.frame.width - trafficLightEdge - 28) : 40
            if hostingView.frame.width != width || hostingView.frame.height != height {
                hostingView.setFrameSize(NSSize(width: width, height: height))
            }
        }
    }

    func makeNSView(context: Context) -> Host { Host(frame: .zero) }

    func updateNSView(_ host: Host, context: Context) {
        host.update(content: AnyView(content().environment(\.self, context.environment)), showsToolbar: showsToolbar,
                    height: height, geometry: geometry)
    }

    static func dismantleNSView(_ host: Host, coordinator: ()) {
        host.detach()
    }
}

/// Keep the sidebar switch in front of the scrollable controls.
struct MacWindowToolbar: View {
    @Binding var columns: NavigationSplitViewVisibility
    let geometry: MacToolbarGeometry
    @State private var buttonWidth: CGFloat = 30

    var body: some View {
        let layout = ToolbarLayoutStore.shared.layout
        HStack(spacing: 8) {
            // Over the sidebar only its switch; the rest starts at the main column (sidebar visible).
            sidebarButton
                .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { buttonWidth = $0 }
                .frame(width: max(buttonWidth, geometry.columnStart - geometry.accessoryStart - 8), alignment: .leading)
            if layout.toolbarShown { MacMainToolbar(layout: layout) }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var sidebarButton: some View {
        let hidden = columns == .detailOnly
        let title = hidden ? String(localized: "Seitenleiste einblenden") : String(localized: "Seitenleiste ausblenden")
        return Button {
            columns = hidden ? .all : .detailOnly
        } label: {
            Label(title, systemImage: "sidebar.left")
                .labelStyle(.iconOnly)
        }
        .buttonStyle(.bordered)
        .toolbarHelp(title)
    }
}

/// The fixed sidebar button stays outside the horizontal scroll area.
private struct MacMainToolbar: View {
    @Environment(AppModel.self) private var model
    @Environment(\.textScale) private var textScale
    let layout: ToolbarLayout

    private var entries: [ToolbarLayout.Entry] {
        let showsBookings = model.mainColumn == .bookings && model.presentation == .bookings
        return layout.entries.filter {
            $0.shown && (showsBookings || ($0.item != .direction && $0.item != .search))
        }
    }

    var body: some View {
        let entries = entries
        if !entries.isEmpty {
            GeometryReader { geometry in
                ScrollViewReader { scroll in
                    ScrollView(.horizontal) {
                        ToolbarRowLayout(entries: entries, available: max(0, geometry.size.width - 12)) {
                            ForEach(entries) { entry in
                                Group {
                                    if let item = entry.item {
                                        MainToolbarItem(item: item)
                                    } else {
                                        Color.clear.frame(width: entry.space == .fixed ? 12 : 0, height: 1)
                                            .accessibilityHidden(true)
                                    }
                                }
                                .id(entry.id)
                            }
                        }
                        .padding(.trailing, 12)
                        .frame(height: geometry.size.height)
                    }
                    .scrollIndicators(.hidden, axes: .horizontal)
                    .onReceive(NotificationCenter.default.publisher(for: ToolbarSearch.focusRequest)) { _ in
                        scroll.scrollTo(ToolbarLayout.Item.search.rawValue)
                    }
                }
            }
            .frame(height: max(38, 38 * textScale))
        }
    }
}

private struct ToolbarRowLayout: Layout {
    let entries: [ToolbarLayout.Entry]
    let available: CGFloat
    private let gap: CGFloat = 6

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let sizes = subviews.map { $0.sizeThatFits(.unspecified) }
        let minimum = sizes.map(\.width).reduce(0, +) + gap * CGFloat(max(0, sizes.count - 1))
        return CGSize(width: max(available, minimum), height: sizes.map(\.height).max() ?? 0)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let sizes = subviews.map { $0.sizeThatFits(.unspecified) }
        let widths = sizes.map { $0.width + gap }
        let flexible = entries.indices.filter { entries[$0].space == .flexible }
        let filters = flexible.count == 2 ? entries[(flexible[0] + 1)..<flexible[1]] : []
        let centered = !filters.isEmpty && filters.allSatisfy { $0.item == .scope || $0.item == .direction }
        let extra = max(0, bounds.width - widths.reduce(0, +) + gap)
        let spaces = Dictionary(uniqueKeysWithValues: zip(flexible,
            ToolbarSpacing.widths(extra: extra, flexible: flexible, widths: widths, centeredFilters: centered)))
        var x = bounds.minX
        for index in subviews.indices {
            subviews[index].place(at: CGPoint(x: x, y: bounds.midY), anchor: .leading,
                                  proposal: ProposedViewSize(sizes[index]))
            x += widths[index] + (spaces[index] ?? 0)
        }
    }
}

/// The scope toolbar item: the filter of the view in the booking column.
private struct ScopeToolbarControl: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        // One toolbar item, with the filter for the current view.
        if model.mainColumn == .wealth {
            WealthScopePicker()
        } else if model.mainColumn == .documents {
            DocumentsScopePicker()
        } else {
            switch model.presentation {
            case .securities: DepotTabPicker()
            // Sachwerte have neither booking scopes nor depot tabs
            case .tangible: Color.clear.frame(width: 1, height: 1).accessibilityHidden(true)
            case .bookings: BookingScopePicker().disabled(model.sidebarRowSelection(for: .newBookings).isSelected)
            }
        }
    }
}

/// „Alle Umsätze | Eingänge | Ausgänge“ (Golden Gate, #1866): the direction filter of the booking list as
/// native segments (Liquid Glass on macOS 26+). Shares `directionFilter` with the header's filter menu.
private struct DirectionToolbarControl: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        if model.mainColumn == .bookings && model.presentation == .bookings {
            @Bindable var model = model
            Picker("Buchungsart", selection: $model.interactiveDirectionFilter) {
                ForEach(BookingDirection.ordered) { Text($0.segmentTitle).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()
            .help("Eingänge oder Ausgänge zeigen")
        } else {
            Color.clear.frame(width: 1, height: 1).accessibilityHidden(true)
        }
    }
}

private struct MainToolbarItem: View {
    let item: ToolbarLayout.Item
    @Environment(AppModel.self) private var model

    var body: some View {
        switch item {
        case .scope: ScopeToolbarControl()
        case .direction: DirectionToolbarControl()
        case .search:
            @Bindable var model = model
            ToolbarSearchField(text: $model.searchText, showsLiteralSearch: model.naturalSearch != nil,
                               searchLiterally: model.searchLiterally)
        default:
            iconItem.labelStyle(.iconOnly).buttonStyle(.bordered)
        }
    }

    @ViewBuilder private var iconItem: some View {
        switch item {
        case .navigation:
            HStack(spacing: 2) {
                BackToolbarButton()
                ForwardToolbarButton()
            }
        case .header:
            DiagramToolbarToggle().toggleStyle(.button)
        case .search, .scope, .direction:
            EmptyView()
        case .transfer: TransferToolbarButton()
        case .newBooking: NewBookingToolbarButton()
        case .sync: SyncToolbarButton()
        case .inspector: InspectorToolbarButton()
        case .privacy: PrivacyToolbarToggle().toggleStyle(.button)
        case .palette:
            Button { model.showCommandPalette = true } label: { Label("Befehle", systemImage: "command") }
                .toolbarHelp(String(localized: "Befehlspalette (⌘K)"))
        case .export:
            Button { model.openBookingExport() } label: { Label("Umsätze exportieren", systemImage: "square.and.arrow.up") }
                .toolbarHelp(String(localized: "Umsätze als PDF, CSV oder CAMT.053 exportieren … (#53 / #372)"))
        case .print:
            Button { model.showPrintSheet = true } label: { Label("Drucken", systemImage: "printer") }
                .toolbarHelp(String(localized: "Gefilterte Buchungen drucken … (⌘P)"))
        case .rules:
            Button { model.openRuleEditor() } label: { Label("Regeln", systemImage: "wand.and.stars") }
                .toolbarHelp(String(localized: "Kategorisierungsregeln … (⌥⌘K)"))
        case .lock: LockToolbarButton()
        case .settings:
            Button { model.settingsRequested = true } label: { Label("Einstellungen", systemImage: "gearshape") }
                .toolbarHelp(String(localized: "Einstellungen … (⌘,)"))
        }
    }
}

private struct TransferToolbarButton: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        Button { model.openTransfer() } label: { Label("Überweisen", systemImage: "paperplane") }
            .disabled(!model.canTransfer)
            .toolbarHelp(String(localized: "Neue Überweisung (⌘N)"))
    }
}

private struct NewBookingToolbarButton: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        Button { model.openManualBooking() } label: { Label("Neue Buchung", systemImage: "plus") }
            .disabled(!model.canAddManualBooking)
            .toolbarHelp(String(localized: "Neue Buchung (⌥⌘N)"))
    }
}

private struct SyncToolbarButton: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        Button { model.requestSyncAll() } label: { Label("Abrufen", systemImage: "arrow.triangle.2.circlepath") }
            .disabled(model.bankingBlocksAll)
            .toolbarHelp((model.bankingBlocksAll ? BankingPolicy.shared.gate?.message : nil)
                         ?? String(localized: "Alle Konten abrufen (⌘R)"))
    }
}

private struct InspectorToolbarButton: View {
    @AppStorage(ViewLayout.inspectorKey) private var showInspector = true

    var body: some View {
        Button { showInspector.toggle() } label: { Label("Informationen", systemImage: "sidebar.trailing") }
            .toolbarHelp(showInspector ? String(localized: "Informationen ausblenden (⌥⌘I)") : String(localized: "Informationen einblenden (⌥⌘I)"))
    }
}

private struct PrivacyToolbarToggle: View {
    @AppStorage(PrivacyMode.enabledKey) private var privacyMode = false
    @AppStorage(PrivacyMode.scopeKey) private var privacyScope = PrivacyMode.defaultScope

    var body: some View {
        Toggle(isOn: $privacyMode) { Label("Privatmodus", systemImage: privacyMode ? "eye.slash" : "eye") }
            .toolbarHelp(privacyMode ? String(localized: "Privatmodus beenden (⇧⌘H)")
                : privacyScope == .personal ? String(localized: "Privatmodus: Beträge und persönliche Angaben ausblenden (⇧⌘H)")
                : String(localized: "Privatmodus: Beträge ausblenden (⇧⌘H)"))
    }
}

private struct LockToolbarButton: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        Button { model.lock() } label: { Label("Tresor sperren", systemImage: "lock") }
            .disabled(!model.hasOwnVault)
            .toolbarHelp(String(localized: "Tresor sperren (⌃⌘L)"))
    }
}

/// Modifier keys held at the last mouse-down in the app. SwiftUI runs a tap
/// gesture after the event has passed, so `NSApp.currentEvent` no longer
/// carries them; a local monitor records them as the click arrives.
@MainActor
enum ClickModifiers {
    private(set) static var atLastMouseDown: NSEvent.ModifierFlags = []
    private(set) static var bookingTextHandledMouseDown = false
    private(set) static var bookingTextInClickSequence = false
    private static var monitor: Any?

    static func handledBookingTextMouseDown() {
        bookingTextHandledMouseDown = true
        bookingTextInClickSequence = true
    }

    static func install() {
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown]) { event in
            bookingTextHandledMouseDown = false
            if event.clickCount <= 1 { bookingTextInClickSequence = false }
            atLastMouseDown = event.modifierFlags.intersection([.command, .shift, .option, .control])
            return event
        }
    }
}
#endif

/// The parts of a split booking, each with its category, optional loan link (#2345) and
/// amount (#1662), in an opened row and in the detail view. Linux: SplitPartList.qml.
struct SplitPartList: View {
    @Environment(AppModel.self) private var model
    @Environment(\.onSelectedBookingRow) private var onSelection
    @Environment(\.listSelectionPalette) private var palette
    let booking: Booking
    #if os(macOS)
    var columns: BookingLedgerColumns? = nil
    #endif

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            ForEach(Array(booking.parts.enumerated()), id: \.offset) { _, part in
                if model.partLoanAssignable(part, of: booking) {
                    partRow(part)
                        .contentShape(Rectangle())
                        .contextMenu {
                            SplitPartLoanMenu(model: model, booking: booking, part: part)
                        }
                } else {
                    partRow(part)
                }
            }
        }
    }

    private func partRow(_ part: BookingPart) -> some View {
        #if os(macOS)
        let alignment: VerticalAlignment = columns == nil ? .center : .firstTextBaseline
        #else
        let alignment: VerticalAlignment = .center
        #endif
        return HStack(alignment: alignment, spacing: 6) {
            #if os(macOS)
            if let columns {
                columns.metadataLayout {
                    HStack(spacing: 3) {
                        partCategory(part, iconWidth: columns.iconWidth)
                    }
                    .frame(width: columns.stacksCategory ? nil : columns.categoryWidth, alignment: .leading)
                    if !part.note.isEmpty || part.loanAccountId != nil {
                        VStack(alignment: .leading, spacing: 2) { partDetails(part) }
                            .padding(.leading, columns.stacksCategory ? columns.iconWidth + 3 : 0)
                    }
                }
            } else {
                partCategory(part)
                partDetails(part)
            }
            #else
            partCategory(part)
            partDetails(part)
            #endif
            Spacer(minLength: 8)
            Text(Money.format(part.amountCents, currency: booking.currency))
                .sensitive(.amounts)
                .appFont(.callout, monospacedDigit: true)
                .foregroundStyle(onSelection ? palette.primary : Theme.secondary)
                .fixedSize()
        }
        #if os(macOS)
        .padding(.trailing, columns == nil ? 0 : 8)
        #endif
    }

    @ViewBuilder
    private func partCategory(_ part: BookingPart, iconWidth: CGFloat? = nil) -> some View {
        let named = part.categoryId != nil
        let ink = onSelection
            ? (named ? palette.readable(hex: part.categoryColorHex) : palette.primary)
            : (named ? Color.readable(hex: part.categoryColorHex) : Theme.tertiary)
        Image(systemName: named
            ? (part.categorySymbol.isEmpty ? SymbolCatalog.defaultCategorySymbol : part.categorySymbol)
            : "questionmark.folder")
            .appFont(.caption)
            .frame(width: iconWidth)
            .foregroundStyle(ink)
        Group {
            if named {
                Text(part.categoryName).sensitive(.categoryNames)
            } else {
                Text(model.uncategorizedLabel)
            }
        }
        .appFont(.callout)
        .foregroundStyle(RowText.text)
        .lineLimit(iconWidth == nil ? 1 : nil)
        .fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder
    private func partDetails(_ part: BookingPart) -> some View {
        if !part.note.isEmpty {
            Text(part.note)
                .sensitive()
                .appFont(.callout)
                .foregroundStyle(RowText.secondary)
                .lineLimit(1)
        }
        if part.loanAccountId != nil, !part.loanAccountName.isEmpty {
            HStack(spacing: 3) {
                Image(systemName: "house")
                    .appFont(.caption2)
                Text(part.loanAccountName)
                    .sensitive()
                    .appFont(.caption)
                    .lineLimit(1)
            }
            .foregroundStyle(RowText.symbol)
            .padding(.horizontal, 6)
            .padding(.vertical, 1)
            .background(Capsule().fill(onSelection ? palette.tagFill : Theme.secondary.opacity(0.12)))
        }
    }
}

#if os(iOS)
/// iPhone and iPad: the system segmented control for Alle / Alltag / Sparpläne. With accessibility text sizes
/// the segments would cut the names, so the system menu picker takes over.
private struct BookingScopeSegments: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Binding var selection: BookingScope
    let short: Bool

    var body: some View {
        if dynamicTypeSize.isAccessibilitySize {
            Picker("Ansicht", selection: $selection) {
                ForEach(BookingScope.ordered, id: \.self) { Text(short ? $0.shortTitle : $0.title).tag($0) }
            }
            .pickerStyle(.menu)
            .accessibilityIdentifier("bookings.scope")
        } else {
            Picker("Ansicht", selection: $selection) {
                ForEach(BookingScope.ordered, id: \.self) { Text(short ? $0.shortTitle : $0.title).tag($0) }
            }
            .pickerStyle(.segmented)
            .accessibilityIdentifier("bookings.scope")
        }
    }
}
#endif

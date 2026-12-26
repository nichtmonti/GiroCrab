pragma Singleton
import QtQuick
import QtCore
import GiroCrab

// AppModel.swift: app state and core bridge. Names follow the Swift model so
// the views read the same (`model.title`, `model.headerBalance`, …).
// Sidebar selection is a string key: "all", "documents", "uncategorized",
// "group:<id>", "userGroup:<uuid>", "account:<id>", "category:<id>".
QtObject {
    id: model

    // MARK: core bridge
    function core(method, args) {
        const r = JSON.parse(Core.call(method, JSON.stringify(args || {})))
        if (r.err !== undefined) throw new Error(r.err)
        return r.ok
    }
    /// `core`, null when the call fails.
    function coreOrNull(method, args) {
        try { return core(method, args) } catch (e) { return null }
    }
    /// `offMain` / `vaultOffMain`: runs on a worker thread, `done(result)` on the GUI thread.
    property var pendingCalls: ({})
    property Connections coreReplies: Connections {
        target: Core
        function onFinished(ticket, result) {
            const cb = model.pendingCalls[ticket]
            delete model.pendingCalls[ticket]
            if (cb) cb(JSON.parse(result))
        }
    }
    function coreAsync(method, args, done, failed) {
        const t = Core.callAsync(method, JSON.stringify(args || {}))
        pendingCalls[t] = r => {
            if (r.err !== undefined) { if (failed) failed(r.err); else errorMessage = r.err }
            else if (done) done(r.ok)
        }
    }

    // MARK: background loads (`offMain` + generation check, CLAUDE.md › Architecture)
    /// Bumped whenever the vault on screen changes (open, demo ↔ own, lock): an answer
    /// for the previous vault is dropped.
    property int vaultGeneration: 0
    /// The core has a vault in front (`use_own` / `open_demo` done); `vaultState` turns
    /// "open" only once the accounts are there.
    property bool vaultLoaded: false
    /// channel → { gen, busy, again, request, apply, failed }
    property var loads: ({})
    /// Latest-wins load on a worker thread. `request()` returns `[[method, args], …]`
    /// (or `{ calls, ctx }`, or null to skip) and is evaluated when the load starts;
    /// `apply(results, ctx)` runs on the GUI thread, only for the newest request of the
    /// channel and the same vault. One load per channel runs at a time: asking again
    /// meanwhile stops the running batch at its next call (`supersede`) and starts once
    /// more with fresh arguments when it is back, so fast clicking queues nothing.
    /// The demo vault (small, launch options and screenshots expect its data at once)
    /// loads synchronously.
    function loadOffMain(channel, request, apply, failed, forceAsync) {
        if (!vaultLoaded) return
        const l = loads[channel] || (loads[channel] = { gen: 0, busy: false, again: false })
        l.gen++
        l.request = request; l.apply = apply; l.failed = failed || null
        if (demoActive && !forceAsync) {
            const req = loadRequest(request)
            if (!req) return
            let results
            try { results = req.calls.map(c => core(c[0], c[1] || {})) } catch (e) {
                if (failed) failed(e.message); else errorMessage = parseCoreError(e.message).message
                return
            }
            apply(results, req.ctx)
            return
        }
        Core.call("supersede", JSON.stringify({ channel: channel, token: l.gen }))
        if (l.busy) { l.again = true; return }
        startLoad(channel, l)
    }
    function loadRequest(request) {
        const r = request()
        if (!r) return null
        return Array.isArray(r) ? { calls: r, ctx: null } : r
    }
    function startLoad(channel, l) {
        l.again = false
        if (!vaultLoaded) return
        const req = loadRequest(l.request)
        if (!req) return
        const gen = l.gen, vgen = vaultGeneration, apply = l.apply, failed = l.failed
        l.busy = true
        l.runningGen = gen
        const back = () => {
            l.busy = false
            if (!l.again) return false
            startLoad(channel, l)   // a newer request came in meanwhile
            return true
        }
        coreAsync("batch", { channel: channel, token: gen, calls: req.calls.map(c => ({ method: c[0], args: c[1] || {} })) }, r => {
            if (back() || r.cancelled || gen !== l.gen || vgen !== vaultGeneration || !vaultLoaded) return
            apply(r.results, req.ctx)
        }, err => {
            if (back() || gen !== l.gen || vgen !== vaultGeneration || !vaultLoaded) return
            if (failed) failed(err); else errorMessage = parseCoreError(err).message
        })
    }
    /// Drops the answer of a running load of `channel` (and stops its batch early).
    function cancelLoad(channel) {
        const l = loads[channel]
        if (!l) return
        l.gen++
        l.again = false
        if (l.busy) Core.call("supersede", JSON.stringify({ channel: channel, token: l.gen }))
    }
    /// A load of `channel` will still publish: running (not cancelled) or asked for again.
    function isLoadPending(channel) { const l = loads[channel]; return !!l && (l.again || (l.busy && l.runningGen === l.gen)) }

    /// UserDefaults → QSettings (~/.config/GiroCrab/GiroCrab.conf).
    property Settings defaults: Settings {
        /// `girocrab.hasRealData`: "" = never answered, "true" / "false".
        property string hasRealData: ""
        /// AccountSidebarMode choice; "" = none yet (then "byGroup" once groups exist).
        property string accountView: ""
        property bool showInspector: true
        property bool showStatistics: true
        // Also read/written by key (`value` / `setValue`): `bookings/autoReviewDelay`,
        // `period/customFrom`, `period/customTo` (the keys of the former separate Settings).
    }

    /// `run { … }` in the Swift model: errors end up in the alert. When `fn` wrote to the vault
    /// (also when it failed half-way), the bookings the inspector holds are read again, before
    /// the reloads the caller starts next (#2710). `thread_write_count` counts only what this
    /// (the GUI) thread wrote and never waits for the vault lock; a call that switched vaults
    /// reads nothing (the held ids belong to the vault before).
    function run(fn) {
        const before = core("thread_write_count")
        try { return fn() } catch (e) { errorMessage = e.message; console.warn(e.message, e.stack); return undefined }
        finally {
            const after = core("thread_write_count")
            if (after.count !== before.count && after.vault === before.vault) refreshHeldBookings()
        }
    }

    // MARK: vault state ("starting", "locked", "unlocking", "open", "failed")
    property string vaultState: "starting"
    property string failure: ""
    property bool demoActive: false
    readonly property bool isUnlocked: vaultState === "open"
    readonly property bool isDemo: demoActive
    /// `ownVault != nil`: the personal vault is unlocked (maybe in the background of the demo).
    property bool hasOwnVault: false
    property bool unlockCelebrating: false
    /// Demo only: the lock screen shown once so the protection can be tried out.
    property bool lockPreview: false
    /// Set when the user left the demo to the lock screen: no automatic prompt then.
    property bool demoDismissedLock: false
    /// The personal vault is what is shown (not the demo).
    readonly property bool holdsRealData: hasOwnVault && !demoActive
    property var vaultInfo: ({ path: "", size: -1, keychain_bypassed: false, demo_seed: false })
    property string errorMessage: ""
    property string errorTitle: ""
    /// AppModel+Transfer.swift reportUnrecordedOrder (#808): the bank executed the order, the vault
    /// could not record it (no optimistic booking, planned transfer or standing order; for a
    /// collection the mandates are not marked as collected).
    function reportUnrecordedOrder(error, debit) {
        const message = debit
            ? qsTr("Die Bank hat die Lastschriften ausgeführt, GiroCrab konnte sie aber nicht speichern. Die Mandate sind nicht als eingezogen markiert: Prüfen Sie sie vor dem nächsten Einzug, sonst wird doppelt eingezogen.")
            : qsTr("Die Bank hat den Auftrag ausgeführt, GiroCrab konnte ihn aber nicht speichern. Er erscheint mit dem nächsten Abruf. Senden Sie ihn nicht erneut.")
        errorTitle = qsTr("Ausgeführt, aber nicht gespeichert")
        errorMessage = message + "\n\n" + error
    }
    property string toast: ""
    property bool showAddBank: false
    property bool showMoneyMoneyImport: false

    // MARK: data
    property var groups: []          // [AccountGroup] (by kind)
    property var userGroups: []      // [UserGroup]
    property var accountsByID: ({})
    property var accountMarkers: ({})
    property var categories: []
    property var categoryTree: []
    property var bookings: []
    property var dayGroups: []
    property var streamItems: []     // flattened: {type:"header", day} | {type:"row", booking, isLast}
    // Model of the booking list: one empty row per stream item; the delegate reads
    // streamItems[index]. Only the count is synced, so paging appends rows instead of
    // resetting the view (which would jump back to the top).
    readonly property ListModel streamModel: ListModel {}
    property var page: null
    property var selectionFlow: null
    property var history: []
    /// AppModel.swift › historyCurrency: the currency of `history`, set with it. The chart's
    /// accounts are not always the list's, and a selection still loading has not changed the points.
    property string historyCurrency: "EUR"
    /// The selection `history` was loaded for (publishHistory): until its load has published, a
    /// newly selected account still sees the points of the selection before it.
    property string historySelection: ""
    // Issuer metadata of the request that produced the published history.
    property var historyCreditSnapshot: null
    /// AppModel.swift › categoryHistory: monthly sums of the selected category incl.
    /// subcategories (chart above its bookings, #502).
    property var categoryHistory: []
    property var connections: []
    property var recurring: []
    property var recurringMonth: null
    property var merchantStats: null
    /// The same history restricted to the booking's own account (#299): { account_id, stats }.
    property var merchantAccountStats: null
    property var budgets: []
    property var cashflow: []

    // MARK: UI state
    property string sidebarSelection: "all"
    // any other sidebar choice ends the merchant list (#495) before the list reloads
    onSidebarSelectionChanged: {
        MerchantFocus.sidebarChanged(); listLimit = defaultListLimit
        dropMultiSelection()
        // AppModel.swift › sidebarSelection: a category with its own default period switches
        // to it; that load covers the selection too (#425).
        // the budget drilldown brings its own month instead (#2500)
        const budget = periodOnCategorySelection
        periodOnCategorySelection = ""
        const saved = budget !== "" ? budget : sidebarSelection.startsWith("category:") ? categoryPeriod(Number(sidebarSelection.slice(9))) : null
        if (saved !== null && saved !== period) { selectionNeeds.recurring = true; period = saved; return }
        reloadSelection(false)
    }
    /// Period the next category selection shows instead of the category's own (`keepsPeriodOnCategorySelection`).
    property string periodOnCategorySelection: ""
    /// PlanningUI.swift › showBudgetBookings (#2500): the bookings a monthly budget counts, the category with its
    /// subcategories in the month the budget is measured for (the core sums the subcategories too, so the list
    /// has to show them, or list and budget figure cover different bookings). Not saved as the category's period.
    function showBudgetBookings(categoryID) {
        const now = new Date()
        const month = "month:" + now.getFullYear() + ":" + (now.getMonth() + 1)
        const sel = "category:" + categoryID
        const wasExcluded = !ListFilters.includeSubcategories
        ListFilters.suspendsReloads = true
        ListFilters.includeSubcategories = true
        ListFilters.suspendsReloads = false
        if (sidebarSelection !== sel) { periodOnCategorySelection = month; sidebarSelection = sel }
        else if (period !== month) period = month
        else if (wasExcluded) reloadAfterFilterChange()
    }
    property string scope: "All"               // BookingScope
    // AppModel+Loading.swift › reloadListInBackground: the scope narrows the same view, a Strg+A
    // pressed before selects the new list once it is published (#1696)
    onScopeChanged: { listLimit = defaultListLimit; dropMultiSelection(true); if (scope === "Investments") reloadDashboard(); reloadBookings() }
    property string period: "all"
    onPeriodChanged: { listLimit = defaultListLimit; dropMultiSelection(); reloadSelection(true) }
    property string customPeriodFrom: ""
    property string customPeriodTo: ""
    property string statusFilter: "all"        // all | new | checked
    // the sidebar's category sums follow status and direction (#621); „Filter zurücksetzen“ reloads once (#840)
    onStatusFilterChanged: if (!ListFilters.suspendsReloads) { listLimit = defaultListLimit; reloadAfterFilterChange() }
    property string directionFilter: "All"     // BookingDirection
    onDirectionFilterChanged: if (!ListFilters.suspendsReloads) { listLimit = defaultListLimit; reloadAfterFilterChange() }
    /// AppModel.swift › reloadAfterFilterChange: the list and the sidebar sums (#621, #357). Rows chosen
    /// in the previous list end like on a sidebar change; a Strg+A pressed before waits for the new list (#1696).
    function reloadAfterFilterChange() { dropMultiSelection(true); reloadBookings(); reloadCategories() }
    property string searchText: ""
    /// AppModel+Selection.swift › coreSearchText: the typed text with German plurals cut back to
    /// the stem („kredite“ → „kredit“), so the substring search also finds the singular. Always a
    /// superset of the literal search; the field keeps showing what was typed.
    function coreSearchText() {
        try { return core("literal_search_term", { text: searchText }) } catch (e) { return searchText }
    }
    // AppModel+Loading.swift › reloadListInBackground: another search, same rule as a scope change (#1696)
    property Timer searchTimer: Timer { interval: 250; onTriggered: { model.dropMultiSelection(true); model.reloadBookings() } }
    onSearchTextChanged: searchTimer.restart()
    /// AccountSidebarMode (byGroup | byBank | byKind): the explicit choice, else "Nach Gruppe" once a group exists.
    /// Set it with `setAccountView` (AccountGroupsModel.swift › accountView).
    readonly property string accountView: defaults.accountView !== "" ? defaults.accountView : (hasUserGroups ? "byGroup" : "byKind")
    function setAccountView(v) { defaults.accountView = v }
    // sidebar state, kept like the Swift UserDefaults (see MARK: account groups)
    property var collapsedGroups: sidebarDefaults.loadSet("collapsedKindGroups")
    onCollapsedGroupsChanged: sidebarDefaults.setValue("collapsedKindGroups", JSON.stringify(Object.keys(collapsedGroups).map(Number)))
    property var collapsedUserGroups: sidebarDefaults.loadSet("collapsedUserGroups")
    onCollapsedUserGroupsChanged: sidebarDefaults.setValue("collapsedUserGroups", JSON.stringify(Object.keys(collapsedUserGroups)))
    property var collapsedBankGroups: sidebarDefaults.loadSet("collapsedBankGroups")
    onCollapsedBankGroupsChanged: sidebarDefaults.setValue("collapsedBankGroups", JSON.stringify(Object.keys(collapsedBankGroups)))
    /// AllAccountsRoot.swift › `sidebar.allAccountsCollapsed`
    property bool allAccountsCollapsed: String(sidebarDefaults.value("allAccountsCollapsed", false)) === "true"
    onAllAccountsCollapsedChanged: sidebarDefaults.setValue("allAccountsCollapsed", allAccountsCollapsed)
    /// SidebarView.swift › CategoriesHeader: `sidebar.categoriesCollapsed`
    property bool categoriesCollapsed: String(sidebarDefaults.value("categoriesCollapsed", false)) === "true"
    onCategoriesCollapsedChanged: sidebarDefaults.setValue("categoriesCollapsed", categoriesCollapsed)
    /// ViewLayout.swift › `@AppStorage("showBudgets")`: Darstellung › Budgets anzeigen
    property bool showBudgets: uiDefaults.showBudgets
    onShowBudgetsChanged: uiDefaults.showBudgets = showBudgets
    /// ViewLayout.swift › `@AppStorage("compactHeader")`: Darstellung › Kopfbereich minimieren (#358)
    property bool compactHeader: uiDefaults.compactHeader
    onCompactHeaderChanged: uiDefaults.compactHeader = compactHeader
    /// Sidebar account search (AppModel.swift › sidebarAccountSearch, not persisted).
    property string sidebarAccountSearch: ""
    property var expandedCategories: ({})
    property bool showArchivedAccounts: String(sidebarDefaults.value("showArchived", true)) !== "false"
    onShowArchivedAccountsChanged: {
        sidebarDefaults.setValue("showArchived", showArchivedAccounts)
        if (!isUnlocked || !hasArchivedAccounts) return
        // „Ohne Kategorie“ and „Alle Konten“ list only the shown accounts (#2317, #3378): there the list
        // and badge reload, elsewhere just the sidebar sums with the badge
        if (sidebarSelection === "all" || showsCategoryAccountFilter) reloadAfterFilterChange()
        else reloadCategories()
    }
    property bool showInspector: defaults.showInspector
    onShowInspectorChanged: defaults.showInspector = showInspector
    property bool showStatistics: defaults.showStatistics
    onShowStatisticsChanged: defaults.showStatistics = showStatistics

    property var selectedBookingID: null
    property var selectedBookingIDs: ({})
    // a newer selection (also a Strg-click) supersedes a pending Strg+A (#1696)
    // the selected bookings beyond the loaded rows are read by id (`requestSelectionBookings`)
    onSelectedBookingIDsChanged: {
        isSelectingAllBookings = false; selectAllAfterReload = false
        selectionReadAttempts = 0; Qt.callLater(requestSelectionBookings)
    }
    onSelectedBookingIDChanged: {
        isSelectingAllBookings = false; selectAllAfterReload = false
        if (stickyBookingID !== null && stickyBookingID !== selectedBookingID) stickyBookingID = null
        pruneHeldBookings()
        if (lingeringBookingID !== null && lingeringBookingID !== selectedBookingID) {
            const gone = lingeringBookingID
            lingeringBookingID = null
            bookings = bookings.filter(b => b.id !== gone)
            rebuildStream()
        }
        const ids = {}
        if (selectedBookingID !== null) ids[selectedBookingID] = true
        if (selectedBookingID === null || !selectedBookingIDs[selectedBookingID]) selectedBookingIDs = ids
        loadMerchantStats()
    }
    /// A booking that left the filtered list because the user just edited it
    /// (e.g. "Geprüft" under "Neu", "kein Gehalt" in the salary period). It stays
    /// selected and visible in the inspector until the user selects something else;
    /// `freshBookings` holds it at the current state.
    property var stickyBookingID: null
    /// #2710: the bookings the inspector and the open sheets hold (`heldBookingIDs`), read by id
    /// at the vault's current state: after every write through `run()` and with every list load.
    /// They come before the list rows in `bookingByID`, so an edit shows at once.
    property var freshBookings: ({})
    /// Held ids whose booking the last read did not find (deleted, merged on sync): a sheet
    /// shows that and saves nothing.
    property var goneBookingIDs: ({})
    function heldBookingIDs() {
        const ids = []
        for (const id of [selectedBookingID, splitBookingID, customRecurringBookingID])
            if (id !== null && ids.indexOf(id) < 0) ids.push(id)
        return ids
    }
    function isBookingGone(id) { return id !== null && goneBookingIDs[id] === true }
    /// Takes a read of `ids` (`list_bookings_by_ids`): only what is still held; a sticky booking
    /// that was asked for and is gone is no longer kept.
    function applyHeldBookings(ids, found) {
        const held = heldBookingIDs(), fresh = {}, gone = {}
        for (const b of found) if (held.indexOf(b.id) >= 0) fresh[b.id] = b
        for (const id of held) {
            if (ids.indexOf(id) >= 0) { if (!fresh[id]) gone[id] = true; continue }
            // held after the read started (a sheet opened during a list load): keep what it has
            if (freshBookings[id]) fresh[id] = freshBookings[id]
            if (goneBookingIDs[id]) gone[id] = true
        }
        freshBookings = fresh
        goneBookingIDs = gone
        if (stickyBookingID !== null && gone[stickyBookingID]) stickyBookingID = null
    }
    /// After the selection moved or a sheet closed: drops what is no longer held.
    function pruneHeldBookings() {
        const held = heldBookingIDs(), fresh = {}, gone = {}
        for (const id of held) {
            if (freshBookings[id]) fresh[id] = freshBookings[id]
            if (goneBookingIDs[id]) gone[id] = true
        }
        if (Object.keys(fresh).length !== Object.keys(freshBookings).length) freshBookings = fresh
        if (Object.keys(gone).length !== Object.keys(goneBookingIDs).length) goneBookingIDs = gone
    }
    /// Holds `b` from now on (a sheet opens for it, it stays in the inspector), with the row
    /// it was opened from until the next read.
    function holdBooking(b) {
        if (!freshBookings[b.id]) { const f = Object.assign({}, freshBookings); f[b.id] = b; freshBookings = f }
    }
    /// Counts the reads after a write: a list load started before one carries an older read
    /// and leaves `freshBookings` alone (`publish`).
    property int heldReadGeneration: 0
    function refreshHeldBookings() {
        const ids = heldBookingIDs()
        if (!ids.length || !isUnlocked) return
        const found = coreOrNull("list_bookings_by_ids", { ids: ids })
        if (found === null) return
        heldReadGeneration++
        applyHeldBookings(ids, found)
    }
    /// Keeps `b` (selected) in the inspector after it leaves the list.
    function keepSticky(b) {
        stickyBookingID = b.id
        holdBooking(b)
    }
    /// The sticky booking was checked while selected in „Neue Umsätze“ or under "Neu": its row
    /// stays in place (shown as checked) until the user selects something else,
    /// instead of vanishing under the cursor (#470).
    property var lingeringBookingID: null
    /// Booking whose inspector note field should take focus (double-click / Return in the list).
    property var pendingNoteFocus: null
    /// Hands keyboard focus back to the booking list (Esc in the note field).
    signal focusList()
    /// The data behind the UI was replaced (demo ↔ own vault, unlock, backup restore): singletons
    /// holding per-vault state (undo history, merchant list, sidebar settings, standing orders) reset.
    signal vaultReplaced()
    /// Day card the stream should scroll to (click in the balance chart).
    signal scrollToDay(string day)
    /// The start-up preselection must not scroll the list (SwiftUI sets it before the view appears).
    property bool scrollOnSelect: true
    readonly property int defaultListLimit: 300
    property int listLimit: defaultListLimit

    // MARK: enums (titles as in the Swift extensions)
    // Period ids (AppModelTypes.swift › Period): "all", "days:<n>", "months12", "sinceSalary",
    // "month:<y>:<m>", "quarter:<y>:<q>", "year:<y>", "custom".
    /// The menu sections like MoneyMoney (GitHub #382): rolling windows, then the latest months,
    /// quarters and years by name, counted back from today; "custom" comes from the date dialog.
    function periodMenu(now) {
        now = now || new Date()
        const y = now.getFullYear(), m = now.getMonth() + 1
        const months = [0, 1, 2].map(back => { const i = y * 12 + (m - 1) - back; return "month:" + Math.floor(i / 12) + ":" + (i % 12 + 1) })
        const quarters = [0, 1, 2].map(back => { const i = y * 4 + Math.floor((m - 1) / 3) - back; return "quarter:" + Math.floor(i / 4) + ":" + (i % 4 + 1) })
        return [["all"], ["days:30", "days:90", "months12", "sinceSalary"], months, quarters, [0, 1, 2].map(b => "year:" + (y - b))]
    }
    /// The month before the current one (default of the date dialog, demo print).
    function previousMonthPeriod() { return periodMenu()[2][1] }
    /// The year before the current one.
    function previousYearPeriod() { return periodMenu()[4][1] }
    function periodTitleOf(p) {
        const a = p.split(":")
        switch (a[0]) {
        case "all": return qsTr("Gesamter Zeitraum")
        // the chart chips' "3J" (ChartPeriodChips): whole years by name
        case "days": return Number(a[1]) >= 730 && Number(a[1]) % 365 === 0 ? qsTr("%1 Jahre").arg(Number(a[1]) / 365) : qsTr("%1 Tage").arg(a[1])
        case "months12": return qsTr("12 Monate")
        case "sinceSalary": return qsTr("Seit letztem Gehalt")
        case "month": return new Date(Number(a[1]), Number(a[2]) - 1, 1).toLocaleDateString(Fmt.locale, "MMMM yyyy")
        case "quarter": return qsTr("%1. Quartal %2").arg(a[2]).arg(a[1])
        case "year": return qsTr("Jahr %1").arg(a[1])
        case "custom": return qsTr("Benutzerdefiniert")
        }
        return p
    }
    readonly property var scopes: [
        { id: "All", title: qsTr("Alle Buchungen"), shortTitle: qsTr("Alle") },
        { id: "Everyday", title: qsTr("Alltag & Konsum"), shortTitle: qsTr("Alltag") },
        { id: "Investments", title: qsTr("Sparpläne & Investitionen"), shortTitle: qsTr("Sparpläne") }]
    readonly property var statusFilters: [
        { id: "all", title: qsTr("Alle") }, { id: "new", title: qsTr("Neu") }, { id: "checked", title: qsTr("Geprüft") }]
    readonly property var directions: [
        { id: "All", title: qsTr("Einnahmen und Ausgaben") }, { id: "Income", title: qsTr("Nur Einnahmen") },
        { id: "Expense", title: qsTr("Nur Ausgaben") }]
    function titleOf(list, id) { for (const x of list) if (x.id === id) return x.title; return id }

    // MARK: launch options (LaunchOptions.swift: the same switches as the Mac app)
    readonly property var launchArgs: Qt.application.arguments
    /// The value after `flag`, lowercased like LaunchOptions.swift ("" = not given).
    function launchValue(flag) { const i = launchArgs.indexOf(flag); return i >= 0 && i + 1 < launchArgs.length ? launchArgs[i + 1].toLowerCase() : "" }
    /// `--demo-sync`: "Alle abrufen" right away (simulated PIN / TAN dialogs).
    readonly property bool optionDemoSync: launchArgs.indexOf("--demo-sync") >= 0
    /// `--demo-sheet <name>`, `--demo-settings <tab>[:edit|add|remove]` (opened by presentLaunchOptions).
    /// `--demo-sheet report[:<sheet>]` (#384): `demoSheet` is the name without the `report:`
    /// prefix (LaunchOptions.demoSheetName); the bug report opens over the view or that sheet.
    readonly property string demoSheetOption: launchValue("--demo-sheet")
    readonly property bool demoSheetOpensReport: demoSheetOption === "report" || demoSheetOption.startsWith("report:")
    readonly property string demoSheet: demoSheetOption === "report" ? ""
        : demoSheetOption.startsWith("report:") ? demoSheetOption.slice(7) : demoSheetOption
    readonly property string demoSettings: launchValue("--demo-settings")
    /// `--demo-seed` or GIROCRAB_DEMO_SEED=1|true|yes; `--screenshot`, `--demo-sync`,
    /// `--demo-sheet` and `--demo-settings` imply it (reproducible pictures).
    readonly property bool optionDemoSeed: launchArgs.indexOf("--demo-seed") >= 0 || vaultInfo.demo_seed === true
        || screenshotMode || optionDemoSync || demoSheetOption !== "" || demoSettings !== ""

    // MARK: - Vault lifecycle

    /// Real data may exist in the (encrypted, hence unreadable while locked) vault.
    /// Without a stored answer, an existing vault file counts as real data.
    function vaultMayHoldRealData() {
        if (defaults.hasRealData !== "") return defaults.hasRealData === "true"
        return vaultInfo.size > 0
    }

    /// Called once by the root view: decides lock vs. demo.
    function bootstrap() {
        if (vaultState !== "starting") return
        if (appWasReset) toast = qsTr("GiroCrab wurde zurückgesetzt")
        withFreshBankingPolicy(null)
        vaultInfo = core("vault_info")
        if (optionDemoSeed) {
            openDemo()
            if (demoSheet === "account-selection" || demoSettings === "banks:select") {
                // a second login reaching accounts the first one delivers (#346)
                run(() => core("seed_demo_account_selection"))
                reloadAll()
            }
            applyLaunchSelection()
            // --demo-sheet / --demo-settings: presentLaunchOptions() once the vault is open
            return
        }
        if (vaultMayHoldRealData()) {
            vaultState = "locked"
            unlock()
        } else {
            openDemo(true)   // first start (makeDemoVault): always a fresh demo
        }
    }

    /// `openDemoVault()`: throw-away demo vault; the personal vault stays open in the background.
    /// `fresh` (makeDemoVault: first start, empty own vault): never GIROCRAB_DEMO_VAULT.
    function openDemo(fresh) {
        endWebLoginForSwitch()
        try {
            core("open_demo", { fresh: fresh === true })
            vaultSwitched()
            lockPreview = false
            demoActive = true
            vaultState = "open"
            selectedBookingID = null
            sidebarSelection = "all"
            reloadAll()
            // Sachwerte: the demo's gold items load real prices from the API
            refreshAssetPrices(false)
            // macOS: preselect a consumption booking with a document, else the first one.
            let pick = bookings.find(b => b.flow === "Consumption" && b.document_count > 0)
                    || bookings.find(b => b.flow === "Consumption")
            scrollOnSelect = false
            selectedBookingID = pick ? pick.id : null
            scrollOnSelect = true
            SavingsInterest.bookDue()
        } catch (e) {
            failure = e.message
            vaultState = "failed"
        }
    }

    /// Unlock: key from the Secret Service (the keyring may ask for its password),
    /// open the vault off the GUI thread. A new key only while no vault file exists.
    function unlock() {
        if (vaultState === "unlocking") return
        demoDismissedLock = false
        lockPreview = false
        vaultState = "unlocking"
        unlockPhase = "keyring"
        vaultInfo = core("vault_info")
        coreAsync("unlock_own", { allow_create: vaultInfo.size <= 0 }, r => {
            hasOwnVault = true
            vaultInfo = core("vault_info")
            // Let the crab's unlock hop play on the lock screen before the main view replaces it.
            unlockCelebrating = true
            celebrationTimer.next = () => {
                if (r.account_count === 0 && !r.has_connections) {
                    // Nothing synced yet: show demo bookings so the UI can be judged.
                    defaults.hasRealData = "false"
                    openDemo(true)
                    toast = qsTr("Ihr Tresor ist noch leer – Sie sehen Demo-Daten")
                } else {
                    // The key is there: "Buchungen werden geladen …" until the accounts are
                    // loaded (off the GUI thread); the rest fills in in the main view.
                    unlockPhase = "loading"
                    openVaultTimer.restart()
                }
            }
            celebrationTimer.restart()
        }, err => {
            if (!hasOwnVault && !vaultMayHoldRealData()) {
                // Cancelled before any real data exists: back to the demo, never a dead end.
                openDemo()
                toast = err
            } else {
                failure = err
                vaultState = "failed"
            }
        })
    }
    property Timer celebrationTimer: Timer {
        /// what unlock() does once the hop has played
        property var next: null
        interval: 320
        onTriggered: { model.unlockCelebrating = false; const f = next; next = null; if (f) f() }
    }
    /// "keyring" while the key comes from the Secret Service, "loading" while the vault loads.
    property string unlockPhase: "keyring"
    property Timer openVaultTimer: Timer { interval: 60; onTriggered: model.useVault(false) }

    /// `useVault(_:demo:)` for the personal vault.
    /// The main view shows once the accounts are loaded; list, chart and the rest follow.
    /// Coming from the demo, its data stays until then (the accounts load synchronously
    /// while `demoActive` still holds, so no demo id ever reaches the own vault).
    function useVault(demo) {
        endWebLoginForSwitch()
        if (!run(() => { core("use_own"); return true })) return
        vaultSwitched()
        vaultLoaded = false   // the selection reset below must not load yet
        selectedBookingID = null
        sidebarSelection = "all"
        vaultLoaded = true
        selectFirstBookingOnLoad = true
        reloadAll(() => {
            demoActive = demo
            if (!demo) defaults.hasRealData = "true"
            // nothing of the demo stays clickable under the own accounts: spinner until the list is there
            showSelectionPlaceholder()
            page = null; bookings = []; rebuildStream()
            categories = []; categoryTree = []; recurring = []; recurringHidden = []; recurringMonth = null
            selectionFlow = null; salaryCycle = null
            vaultState = "open"
            refreshAssetPrices(false)
            SavingsInterest.bookDue()
        }, err => {
            vaultLoaded = false
            failure = parseCoreError(err).message
            vaultState = "failed"
        })
    }
    /// The browser login belongs to the vault it was opened in. Closed before the switch: closing
    /// saves the portal's cookies in the vault in front. The rest of its batch goes too.
    function endWebLoginForSwitch() {
        if (webLoginConnection === null) return
        resetSyncBatch()
        cancelWebLogin()
    }
    /// A different vault is in front (or none): answers still on their way belong to the old one.
    function vaultSwitched() {
        vaultGeneration++
        // a report the core still builds belongs to the previous vault: it is dropped with its
        // notice (printReport drops its answer)
        if (printJob && printJob.html === undefined) printJob = null
        // connection ids belong to one vault: the demo must not show the own vault's progress
        historyIncomplete = ({})
        revealTimer.stop()
        revealTimer.request++
        cancelLoad("revealBooking")
        refundBookingID = null
        refundGroupIDs = null
        refundEditing = false
        // held ids belong to the previous vault (#2710): their sheets close, their reads go
        splitBookingID = null; customRecurringBookingID = null
        freshBookings = ({}); goneBookingIDs = ({})
        // their bookings are the previous vault's: a confirmation must not write them here
        newCategoryRequest = null
        splitCategoryRequest = null
        coverageAccountIds = null
        UndoManager.busy = false
        dropPendingPage()   // a "load more" page of the previous vault must not land in this list
        // a Strg+A waiting at lock or switch time must not run on the next vault's list (#1696)
        selectAllAfterReload = false
        selectAllOnPublished = false
        reloadAllPending = false
        vaultLoaded = true
        afterAccountsQueue = []
        afterBookingsQueue = []
        accountsLoaded = false   // a waiting payment link waits for this vault's accounts
        selectionNeeds = ({ recurring: false, categories: false })
        selectFirstBookingOnLoad = false
        endSelectionLoad()
        merchantStatsTimer.stop()
        merchantStatsCache = ({})
        merchantStatsKey = ""
        vaultReplaced()
    }
    /// Switch to the demo data (own vault stays unlocked in the background).
    function showDemo() { if (!demoActive) openDemo() }
    /// Switch back to the personal vault (unlocks it first if needed).
    function showOwnVault() {
        if (hasOwnVault) useVault(false)
        else { vaultState = "locked"; unlock() }
    }
    function previewLock() {
        if (!demoActive || hasOwnVault || vaultMayHoldRealData()) return
        lockPreview = true
        demoDismissedLock = true
        vaultState = "locked"
    }
    function endLockPreview() {
        if (!lockPreview || vaultMayHoldRealData()) return
        lockPreview = false
        openDemo()
    }
    function lock() {
        if (!holdsRealData) return
        // an open tag sheet keeps what it changed (AppModel.swift › lock)
        if (TagManager.shown) TagManager.applyDraft()
        demoDismissedLock = true
        releaseVaultState()
        vaultState = "locked"
    }
    /// Ends every bank dialog, drops the vault and clears what it loaded (shared by `lock()` and the app reset).
    function releaseVaultState() {
        endBankDialogsForLock()
        run(() => core("lock"))   // also cancels every bank dialog in the core (src/sessions.rs)
        vaultSwitched()
        vaultLoaded = false
        hasOwnVault = false
        demoActive = false
        netRefundsInStats = false
        groups = []; userGroups = []; accountsByID = ({}); accountMarkers = ({}); bookings = []; categories = []; categoryTree = []; uncategorizedFilteredCount = null
        connections = []; page = null; ListBalances.clear(); merchantStats = null; merchantAccountStats = null; streamItems = []; streamModel.clear(); dayGroups = []; history = []; historyCreditSnapshot = null
        rules = []; settings = []; dashboard = null; budgets = []; recurring = []; recurringMonth = null; recurringHidden = []
        selectedBookingID = null; stickyBookingID = null; freshBookings = ({}); goneBookingIDs = ({}); salaryCycle = null
        splitBookingID = null; customRecurringBookingID = null
        ++loanGeneration; loans = []; loanLinks = ({}); loanEditor = null; openingBalanceRequest = null
        tangibleAccountIDs = ({}); assetItemsByAccount = ({}); selectedAssetItemID = null; selectedAssetHistory = []
        assetEditor = null; assetAction = null
        newCategoryRequest = null   // may carry this vault's bookings
        splitCategoryRequest = null  // so may this
    }

    // MARK: - App zurücksetzen (AppModel+Reset.swift, #241)
    /// „App zurücksetzen“ is running (guards against a second start).
    property bool isResettingApp: false
    /// `--app-was-reset`: the new instance started after „App zurücksetzen“.
    readonly property bool appWasReset: launchArgs.indexOf("--app-was-reset") >= 0
    /// Deletes vault, key and settings (core `reset_app`), then starts anew. The Mac app
    /// bootstraps again in place; here the app restarts, so no `Settings` object keeps
    /// an old value in memory. The new instance opens the demo and says so.
    function resetApp() {
        if (isResettingApp) return
        isResettingApp = true
        releaseVaultState()
        allAccountsCollapsed = false
        vaultState = "starting"
        try {
            core("reset_app")
        } catch (e) {
            isResettingApp = false
            toast = qsTr("Zurücksetzen fehlgeschlagen: %1").arg(e.message)
            vaultInfo = run(() => core("vault_info")) || vaultInfo
            if (vaultMayHoldRealData()) vaultState = "locked"
            else { vaultState = "starting"; bootstrap() }
            return
        }
        run(() => core("request_relaunch"))
        Qt.quit()
    }

    // MARK: loading
    /// Everything of the vault on screen. The accounts come first: `then` runs as soon as
    /// they are there (the main view can show), the rest fills in off the GUI thread.
    function reloadAll(then, failed) {
        refundLinksRevision++
        merchantSettingsRevision++   // Einstellungen › Händler reads its list again (#1373)
        reloadSettings()
        // the list is replaced from now on, though no list load is queued before the accounts are in (#1696)
        reloadAllPending = vaultLoaded
        reloadAccounts(() => {
            // the selection load below takes over (selectionLoadRunning or its queue entry)
            reloadAllPending = false
            if (then) then()
            // the list first: the other loads would queue before it at the vault mutex
            afterBookingsQueue.push(() => { reloadRules(); reloadPlanning(); reloadDashboard() })
            requestSelectionLoad({ recurring: true, categories: true }, true)
        }, err => {
            // no new list: a Strg+A waiting for it ends with the error
            reloadAllPending = false
            selectAllAfterReload = false
            if (failed) failed(err); else errorMessage = parseCoreError(err).message
        })
    }
    /// `reloadAll` waits for the accounts before it loads the list (`isReloadingList`).
    property bool reloadAllPending: false
    /// While an accounts load runs, `fn` waits for it (group membership decides the account
    /// ids of a selection) and true comes back; one entry per `key`. False: nothing runs.
    property var afterAccountsQueue: []
    function whenAccountsLoaded(key, fn) {
        if (!isLoadPending("accounts")) return false
        if (!key || !afterAccountsQueue.some(e => e.key === key)) afterAccountsQueue.push({ key: key, fn: fn })
        return true
    }
    /// Groups, connections and Sachwerte in one background batch; `then` runs after they are published.
    function reloadAccounts(then, failed) {
        if (!vaultLoaded) return
        if (then) afterAccountsQueue.push({ key: null, fn: then })
        loadOffMain("accounts", () => [["list_account_groups"], ["list_user_groups"], ["list_bank_connections"],
                                       ["list_tangible_account_ids"], ["list_all_asset_items"]], r => {
            groups = r[0]
            userGroups = r[1]
            connections = r[2]
            if (sidebarSelection.startsWith("userGroup:") && !userGroups.some(g => "userGroup:" + g.uuid === sidebarSelection))
                sidebarSelection = "all"
            if (sidebarSelection.startsWith("bank:") && !bankGroup(sidebarSelection.slice(5)))
                sidebarSelection = "all"
            // a section whose last account left (another kind, #1630): no account ids would
            // filter as "all accounts" while the sidebar still names the section
            if (sidebarSelection.startsWith("group:") && !groups.some(g => "group:" + g.id === sidebarSelection && g.accounts.length > 0))
                sidebarSelection = "all"
            rebuildAccountIndex()
            applyAssets(r[3], r[4])
            accountsLoaded = true
            // After unlocking or a sync: a transfer link that came meanwhile.
            resumePaymentLink()
            const queue = afterAccountsQueue
            afterAccountsQueue = []
            for (const e of queue) e.fn()
        }, err => {
            // no new list: a Strg+A waiting for a reload queued here ends with the error (#1696)
            if (afterAccountsQueue.some(e => e.key === "bookings" || e.key === "selection")) selectAllAfterReload = false
            // a reloadAll whose accounts load a later one replaced (with its own failure handler):
            // its continuation goes with the queue, so the list it announced is not coming either
            if (reloadAllPending) { reloadAllPending = false; selectAllAfterReload = false }
            afterAccountsQueue = []
            if (failed) failed(err); else errorMessage = parseCoreError(err).message
            // a link that waited for this load uses the list loaded before
            resumePaymentLink()
        })
    }
    function rebuildAccountIndex() {
        reloadLoans()
        SavingsInterest.reload()
        const byID = {}, markers = {}, count = {}
        const accounts = allAccounts
        const base = a => a.name.replace(" (MoneyMoney)", "")
        for (const a of accounts) { byID[a.id] = a; const k = base(a).toLowerCase(); count[k] = (count[k] || 0) + 1 }
        for (const a of accounts) {
            let label = base(a)
            if (count[label.toLowerCase()] > 1) {
                const digits = (a.iban || a.account_number).replace(/\D/g, "").slice(-4)
                if (digits && label.indexOf(digits) < 0) label += " ··" + digits
            }
            markers[a.id] = { label: label, color: Theme.readable(a.color_hex), symbol: a.sf_symbol }
        }
        accountsByID = byID
        accountMarkers = markers
    }
    function reloadCategories() {
        if (!isUnlocked || selectionLoadTakes("categories")) return
        loadOffMain("categories", () => {
            const r = periodRange()
            const calls = [categoriesCall(r)]
            const count = uncategorizedCountCall()
            if (count) calls.push(count)
            return { calls: calls, ctx: count !== null }
        }, (r, counted) => applyCategories(r[0], counted ? r[1] : null))
    }
    /// AppModel+Loading.swift › listCategoriesFilteredAmount: the sidebar sums for the period `r`, narrowed
    /// like the booking list (categorySumFilter, #621, #357); built when the load starts (current filters).
    function categoriesCall(r) {
        const f = categorySumFilter()
        return ["list_categories_filtered_amount", { date_from: r[0], date_to: r[1], account_ids: f.accounts, checked: f.checked,
                                                     direction: f.direction, amount_min_cents: f.amountMin, amount_max_cents: f.amountMax,
                                                     // the sidebar sums ignore the tag filter, like the Mac (tagIds: [], #1469)
                                                     tag_ids: [], untagged_only: false }]
    }
    /// uncategorizedCountFilter (#357): the query behind the filtered „Ohne Kategorie“ badge; null while
    /// no filter narrows the sums (the accounts' own counts apply). Not tied to the period.
    /// While the sidebar hides archived accounts it counts like the list, without them (#2317, #3378).
    function uncategorizedCountCall() {
        const f = categorySumFilter()
        const shown = shownAccountScope(f.accounts, showArchivedAccounts, allAccounts)
        if (!f.accounts.length && !shown.exclude && f.checked === null && f.direction === "All" && f.amountMin === null && f.amountMax === null) return null
        const accounts = f.accounts.length ? f.accounts : (shown.exclude ? shown.ids : allAccounts.map(a => a.id))
            .filter(id => !accountsByID[id] || accountsByID[id].kind !== "Loan")
        return ["count_transactions", { filter: {
            account_ids: accounts, category_id: null, include_subcategories: true, uncategorized_only: true,
            search: null, date_from: null, date_to: null, limit: 1, offset: 0, scope: "All",
            merchant_key: null, direction: f.direction, checked: f.checked, whole_days: false,
            amount_min_cents: f.amountMin, amount_max_cents: f.amountMax, exclude_archived_accounts: shown.exclude } }]
    }
    /// AppModel+Loading.swift › shownAccountScope: the accounts „Alle Konten“ and „Ohne Kategorie“ list
    /// and count, `{ ids, exclude }`. The chosen ones; with none chosen, while the sidebar hides archived
    /// accounts (switched off, no longer fetched), only the active ones, and the core also leaves out
    /// archived bookings matched through an active loan (`exclude_archived_accounts`). Empty = all
    /// accounts, as before, also when every account is archived.
    function shownAccountScope(chosen, showArchived, accounts) {
        if (chosen.length || showArchived || !accounts.some(a => a.archived_unix !== null)) return { ids: chosen, exclude: false }
        const active = accounts.filter(a => a.archived_unix === null).map(a => a.id)
        return { ids: active, exclude: active.length > 0 }
    }
    /// `count`: the filtered „Ohne Kategorie“ badge, null = the accounts' own counts.
    function applyCategories(list, count) {
        categories = list
        uncategorizedFilteredCount = count === undefined ? null : count
        categoryTree = buildTree(list)
    }
    /// AppModel.swift › uncategorizedFilteredCount: „Ohne Kategorie“ badge while list filters narrow the sums (#357).
    property var uncategorizedFilteredCount: null
    /// Category tree from the flat list in one pass (grouped by parent first; the
    /// former per-node filter was quadratic and slow with large MoneyMoney imports).
    /// Order within a level stays the order of `flat`.
    function buildTree(flat) {
        const byParent = {}
        for (const c of flat) {
            const key = c.parent_id === null ? "root" : String(c.parent_id)
            ;(byParent[key] || (byParent[key] = [])).push(c)
        }
        function children(key) {
            return (byParent[key] || []).map(c => {
                const kids = children(String(c.id))
                return { category: c, children: kids.length ? kids : null }
            })
        }
        return children("root")
    }
    /// The booking list (and its sums) for the current filter, off the GUI thread; the
    /// previous list stays until the new one is there. `then` runs after it is published.
    function reloadBookings(then) {
        if (!isUnlocked) return
        if (then) afterBookingsQueue.push(then)
        if (selectionLoadTakes(null)) return
        if (whenAccountsLoaded("bookings", () => reloadBookings())) return
        reloadCategoryHistory()
        dropPendingPage()
        loadOffMain("bookings", () => {
            const f = ListBalances.listFilter()
            const calls = [["list_transactions", { filter: f }]]
            const flowInPage = listHasFlow(f) || kpiFollowsList
            if (!flowInPage) calls.push(selectionFlowCall(f))
            const held = heldBookingIDs()
            if (held.length) calls.push(["list_bookings_by_ids", { ids: held }])
            return { calls: calls, ctx: { flowInPage: flowInPage, filter: f, held: held, heldGen: heldReadGeneration } }
        }, (r, ctx) => {
            publish(r[0], ctx.filter, ctx.held.length ? { ids: ctx.held, found: r[r.length - 1], gen: ctx.heldGen } : null)
            applySelectionFlow(r[0], ctx.flowInPage ? null : r[1])
            // Every edit, sync and import ends up here: cached merchant histories may be stale.
            merchantStatsCache = ({})
            afterListPublished(true)
        }, err => {
            // no new list: a Strg+A waiting for it ends with the error (#1696)
            selectAllAfterReload = false
            errorMessage = parseCoreError(err).message
        })
    }
    /// Run after the next published booking list (e.g. scroll to a day it had to load).
    property var afterBookingsQueue: []
    function afterListPublished(keepMerchantStats) {
        loadMerchantStats(keepMerchantStats)
        // after the caller's own selection (selectFirstBookingOnLoad), which would cancel it (#1696)
        resumeSelectAll()
        const queue = afterBookingsQueue
        afterBookingsQueue = []
        for (const fn of queue) fn()
    }
    /// Every full reload calls this first: a page still on its way belongs to the old list.
    /// The one place a list replacement meets a running Strg+A: it no longer appends to the
    /// old rows but waits for the new list, whatever reload started (#1696).
    function dropPendingPage() {
        listGeneration++
        isLoadingMoreBookings = false
        if (isSelectingAllBookings) { isSelectingAllBookings = false; selectAllAfterReload = true }
    }
    /// The list page carries the selection's sums when no list-only filter narrows it.
    function listHasFlow(f) {
        return f.search === null && f.checked === null && f.direction === "All" && f.scope === "All"
            && f.category_id === null && !f.uncategorized_only && !(f.tag_ids || []).length && !f.untagged_only
            && f.amount_min_cents === null && f.amount_max_cents === null
    }
    /// AppModel+Loading.swift › kpiFollowsList (#357): the tiles of a category view count what the
    /// list shows (category and every list filter); elsewhere they sum the whole selection and period.
    readonly property bool kpiFollowsList: sidebarSelection.startsWith("category:") || sidebarSelection === "uncategorized"
    function selectionFlowCall(f) {
        const r = periodRange()
        return ["selection_flow", { account_ids: f.account_ids, date_from: r[0], date_to: r[1] }]
    }
    function applySelectionFlow(page, s) {
        selectionFlow = s ? { consumption: s.consumption_cents, invested: s.invested_cents, income: s.income_cents }
                          : { consumption: page.flow.consumption_cents, invested: page.flow.invested_cents, income: page.flow.income_cents }
    }
    /// Shows a freshly loaded list page. A selected booking the page no longer
    /// contains falls back to the first row, unless it is sticky. `filter`: the one it was
    /// loaded with, further pages continue with it (#1696). `held`: the held bookings read
    /// with it (`{ ids, found, gen }`, #2710), unless a write read them again since it started.
    function publish(p, filter, held) {
        if (held && held.gen === heldReadGeneration) applyHeldBookings(held.ids, held.found)
        shownListFilter = filter || null
        // taken first: the fallback selection below and the caller's own one would otherwise
        // cancel it; `afterListPublished` resumes it (#1696)
        selectAllOnPublished = selectAllAfterReload || isSelectingAllBookings
        selectAllAfterReload = false
        listGeneration++
        isLoadingMoreBookings = false
        isSelectingAllBookings = false
        page = p
        ListBalances.reset(p)   // running balances (#577)
        bookings = keepingLingeringRow(p.transactions)
        const sticky = stickyBookingID !== null && stickyBookingID === selectedBookingID
        if (selectedBookingID !== null && !sticky && !bookings.some(b => b.id === selectedBookingID)
                && !(listSource && listSource.keeps(selectedBookingID)))
            // „Neue Umsätze“: no booking selected unasked, auto review would check it
            selectedBookingID = bookings.length && sidebarSelection !== "newBookings" ? bookings[0].id : null
        pruneMultiSelection()
        rebuildStream()
    }
    /// The lingering booking (checked while selected) at its old place in a
    /// new page that no longer contains it: before the row that followed it.
    function keepingLingeringRow(rows) {
        lingeringRowOutsideFilter = false
        const id = lingeringBookingID, kept = id !== null && id === stickyBookingID ? (freshBookings[id] || null) : null
        if (id === null || kept === null || kept.id !== id || rows.some(b => b.id === id)) return rows
        const old = bookings.findIndex(b => b.id === id)
        if (old < 0) return rows
        lingeringRowOutsideFilter = true
        const ids = {}
        for (const b of rows) ids[b.id] = true
        const next = bookings.slice(old + 1).find(b => ids[b.id])
        const out = rows.slice()
        const at = next ? out.findIndex(b => b.id === next.id) : -1
        out.splice(at >= 0 ? at : out.length, 0, kept)
        return out
    }
    /// After a reload: the multiple selection keeps only bookings the list still
    /// shows (plus the inspector's own booking, which may be sticky).
    function pruneMultiSelection() {
        const keys = Object.keys(selectedBookingIDs)
        if (!keys.length) return
        const visible = {}
        for (const b of bookings) visible[b.id] = true
        const kept = {}
        let n = 0
        for (const k of keys) if (visible[k] || Number(k) === selectedBookingID || (listSource && listSource.keeps(Number(k)))) { kept[k] = true; n++ }
        if (n !== keys.length) selectedBookingIDs = kept
    }
    /// Re-reads one booking from the vault by its id (independent of the list filter and of
    /// the date and account the held copy shows); null when it is gone.
    function freshBooking(b) {
        if (!b || !isUnlocked) return null
        const found = coreOrNull("list_bookings_by_ids", { ids: [b.id] })
        return (found && found[0]) || null
    }
    /// dayGroups / streamItems from `bookings` (`StreamItem.flatten`).
    function rebuildStream() {
        const days = []
        let current = null
        for (const b of bookings) {
            if (!current || current.date !== b.booking_date) {
                current = { date: b.booking_date, bookings: [], sum: 0 }
                days.push(current)
            }
            current.bookings.push(b)
            current.sum += (b.shown_cents !== null && b.shown_cents !== undefined) ? b.shown_cents : b.amount_cents
        }
        dayGroups = days
        const items = []
        if (sidebarSelection === "newBookings") {
            // NewBookingsCards: one card per account instead of the day cards
            for (const sec of newBookingSections()) {
                items.push({ type: "account", section: sec, key: "a" + sec.accountID })
                sec.bookings.forEach((b, i) => items.push({ type: "row", booking: b, isLast: i === sec.bookings.length - 1, key: "b" + b.id }))
            }
        } else {
            // `row` counts the bookings over the whole list: odd ones get the alternate tint
            let row = 0
            for (const d of days) {
                items.push({ type: "header", day: d, key: "d" + d.date })
                d.bookings.forEach((b, i) => items.push({ type: "row", booking: b, isLast: i === d.bookings.length - 1, row: row++, key: "b" + b.id }))
            }
        }
        streamItems = items
        const n = items.length, have = streamModel.count
        if (n < have) streamModel.remove(n, have - n)
        else if (n > have) streamModel.append(Array.from({ length: n - have }, () => ({ s: 0 })))
    }

    /// NewBookings.sections: the loaded bookings by account, known accounts in sidebar order,
    /// then unknown ones in order of appearance. Checked bookings are left out, except the
    /// one the user just checked (lingeringBookingID: it stays until the selection moves).
    function newBookingSections() {
        const keep = lingeringBookingID
        const list = bookings.filter(b => !b.checked || b.id === keep)
        const by = {}
        for (const b of list) (by[b.account_id] = by[b.account_id] || []).push(b)
        const out = []
        for (const a of allAccounts) if (by[a.id]) out.push(newBookingSection(a.id, a, a.name, by[a.id]))
        const seen = {}
        for (const b of list) if (!accountsByID[b.account_id] && !seen[b.account_id]) {
            seen[b.account_id] = true
            out.push(newBookingSection(b.account_id, null, b.account_name, by[b.account_id]))
        }
        return out
    }
    function newBookingSection(id, account, title, list) {
        return { accountID: id, account: account, title: title, bookings: list,
                 pendingCents: list.filter(b => b.is_pending).reduce((s, b) => s + b.amount_cents, 0) }
    }

    // MARK: paging (loadMoreBookings / loadAllBookings)
    property int listGeneration: 0
    property bool isLoadingMoreBookings: false
    /// The filter the list on screen was loaded with: further pages continue it, never a newer one (#1696).
    property var shownListFilter: null
    /// The lingering row was put back into a list whose filter it no longer matches:
    /// it does not count towards the loaded pages (offset of the next page, Strg+A).
    property bool lingeringRowOutsideFilter: false
    /// The lingering row, when it is on screen without matching the filter.
    readonly property var lingeringRowOutsideFilterID: lingeringRowOutsideFilter && lingeringBookingID !== null
        && bookings.some(b => b.id === lingeringBookingID) ? lingeringBookingID : null
    /// Loaded bookings that match the filter: the core's offset counts only those.
    readonly property int loadedMatchingCount: bookings.length - (lingeringRowOutsideFilterID === null ? 0 : 1)
    // the previous selection's page may still show during a selection load
    readonly property bool hasMoreBookings: page !== null && !selectionLoadRunning && loadedMatchingCount < page.total_count
    readonly property int remainingBookingCount: page ? Math.max(0, page.total_count - loadedMatchingCount) : 0
    function loadMoreBookings(count) {
        if (isLoadingMoreBookings) return
        appendBookings(count > 0 ? count : defaultListLimit)
    }
    /// Appends up to `limit` further bookings in the background, then runs `done` with the
    /// error, if any (only when the page belongs to the list still on screen). False: nothing to fetch.
    function appendBookings(limit, done) {
        if (!isUnlocked || !hasMoreBookings || selectionLoadRunning || !shownListFilter) return false
        // a page still on its way would only fetch part of the rest again
        if (isLoadingMoreBookings) listGeneration++
        // the offset counts the list on screen: page on with its filter, never with a newer one
        const f = Object.assign({}, shownListFilter)
        f.offset = loadedMatchingCount
        f.limit = limit
        const generation = listGeneration
        isLoadingMoreBookings = true
        coreAsync("list_transactions", { filter: f }, next => {
            if (generation !== listGeneration) return
            isLoadingMoreBookings = false
            if (next.transactions.length) {
                // the lingering row was put in place without being on the loaded pages: when
                // it matches after all, its own place in the list takes over (#1696)
                const outside = lingeringRowOutsideFilterID
                if (outside !== null && next.transactions.some(b => b.id === outside)) {
                    bookings = bookings.filter(b => b.id !== outside)
                    lingeringRowOutsideFilter = false
                }
                ListBalances.merge(next)
                bookings = bookings.concat(next.transactions)
                // an edit reloads exactly what is on screen
                listLimit = bookings.length
                rebuildStream()
            }
            if (done) done(null)
        }, err => {
            if (generation !== listGeneration) return
            isLoadingMoreBookings = false
            if (done) done(err); else errorMessage = err
        })
        return true
    }
    function loadAllBookings() {
        listLimit = Math.max(listLimit, page ? page.total_count : listLimit)
        reloadBookings()
    }

    function reloadHistory() {
        if (!isUnlocked || selectionLoadTakes(null)) return
        if (whenAccountsLoaded("history", () => reloadHistory())) return
        reloadCategoryHistory()
        loadOffMain("history", () => {
            const req = historyRequest()
            return { calls: [["balance_history_with_visa", { account_ids: req.ids, days: req.days, aggregate: req.aggregate }]],
                     ctx: { range: periodRange(), request: req } }
        }, (r, ctx) => publishHistory(r[0], ctx.range, ctx.request), () => {})
    }
    /// AppModel+Loading.swift › publishHistory: the chart's points change together with their
    /// currency and the selection they belong to, both taken from the request that loaded them.
    function publishHistory(response, range, request) {
        history = trimHistory(response.points, range)
        historyCurrency = request.currency
        historySelection = request.selection
        historyCreditSnapshot = Fmt.sameUsedCreditHistorySnapshot(request.credit, historyRequest().credit) ? { context: request.credit, core: response } : null
    }
    /// AppModel+Loading.swift › categoryHistoryRequest: null unless a category is selected.
    function categoryHistoryCall() {
        const sel = sidebarSelection
        if (!sel.startsWith("category:")) return null
        const r = periodRange()
        return ["category_history_by_unit", { category_id: Number(sel.slice(9)), account_ids: categoryAccountIDs,
                                              date_from: r[0], date_to: r[1], key_length: BalanceChartPrefs.categoryKeyLength }]
    }
    /// AppModel+Loading.swift › reloadCategoryHistory (cheap SQL aggregate, still off the GUI
    /// thread). Callers check `selectionLoadTakes` first: a running selection load brings it.
    function reloadCategoryHistory() {
        if (categoryHistoryCall() === null) {
            cancelLoad("categoryHistory")
            if (categoryHistory.length) categoryHistory = []
            return
        }
        loadOffMain("categoryHistory", () => { const c = categoryHistoryCall(); return c ? [c] : null },
                    r => { categoryHistory = r[0] }, () => {})
    }
    function trimHistory(pts, r) {
        if (r[1]) pts = pts.filter(p => p.date <= r[1])
        if (!r[0]) {
            let first = -1
            for (let i = 1; i < pts.length; i++) if (pts[i].balance_cents !== pts[i - 1].balance_cents) { first = i; break }
            if (first > 0) pts = pts.slice(first - 1)
        }
        return pts
    }
    /// AppModel+Loading.swift › historySelectionIDs (#2781): the active EUR accounts as in the group
    /// sum plus the archived EUR accounts. The core plots another currency only for exactly one
    /// account, so only a group with one active account, in another currency, keeps that account;
    /// several of them would all be dropped and take the archived EUR history with them. The EUR
    /// overview (`allowForeignFallback` false) takes EUR accounts only: no other currency is drawn
    /// under its EUR label.
    function historySelectionIDs(active, historyEligible, allowForeignFallback) {
        if (allowForeignFallback === undefined) allowForeignFallback = true
        if (allowForeignFallback && active.length === 1 && active[0].currency !== "EUR") return [active[0].id]
        const activeIDs = active.filter(a => a.currency === "EUR").map(a => a.id)
        const archivedEUR = historyEligible.filter(a => a.archived_unix !== null && a.currency === "EUR").map(a => a.id)
        if (!activeIDs.length && !archivedEUR.length)
            return allowForeignFallback && historyEligible.length === 1 ? [historyEligible[0].id] : []
        return activeIDs.concat(archivedEUR)
    }
    function historyRequest() {
        let ids = []
        const sel = sidebarSelection
        const aggregate = !sel.startsWith("account:")
        if (sel.startsWith("account:")) ids = [Number(sel.slice(8))]
        else if (sel.startsWith("group:")) {
            const g = groups.find(g => "group:" + g.id === sel)
            ids = g ? historySelectionIDs(g.accounts.filter(a => a.in_total), g.accounts.filter(a => a.in_history), true) : []
        } else if (sel.startsWith("bank:")) {
            const g = bankGroup(sel.slice(5))
            ids = g ? historySelectionIDs(g.accounts.filter(a => a.in_total), g.accounts.filter(a => a.in_history), true) : []
        } else if (sel.startsWith("userGroup:")) {
            const u = userGroupHistoryAccounts(sel.slice(10))
            ids = historySelectionIDs(u.active, u.eligible, true)
        } else {
            ids = historySelectionIDs(
                liquidAccounts,
                allAccounts.filter(a => a.in_history && ["Checking", "Savings", "PaymentService", "CreditCard", "Cash"].indexOf(a.kind) >= 0),
                false
            )
        }
        if (!ids.length) ids = [-1]
        const today = new Date(); today.setHours(0, 0, 0, 0)
        const from = periodRange()[0]
        const start = from ? Fmt.date(from) : new Date(today.getFullYear() - 15, today.getMonth(), today.getDate())
        const days = Math.max(2, Math.round((today - start) / 86400000) + 1)
        // sumCurrency(forAccounts:): the core returns one account's series in its own currency, a sum in EUR
        const one = ids.length === 1 ? accountsByID[ids[0]] : null
        const currency = one ? (one.currency || "EUR") : "EUR"
        return { ids: ids, days: days, aggregate: aggregate, currency: currency, selection: sel,
                 credit: Fmt.usedCreditHistorySnapshot(ids, currency, Fmt.iso(today), allAccounts) }
    }
    /// Accounts counted in a bank or kind group's header total and expense pie: active accounts
    /// included in totals, plus active Order accounts (whose `in_total` defaults to false).
    function activeInHeader(a) { return a.in_total || (a.kind === "Order" && a.archived_unix === null) }
    /// AppModel+Loading.swift › chartAccountIDs: accounts behind the header's expense pie (#634),
    /// those of the sum in the header: no archived accounts, unlike the balance history.
    function chartAccountIDs() {
        let ids = []
        const sel = sidebarSelection
        if (sel.startsWith("account:")) ids = [Number(sel.slice(8))]
        else if (sel.startsWith("group:")) {
            const g = groups.find(g => "group:" + g.id === sel)
            ids = g ? g.accounts.filter(activeInHeader).map(a => a.id) : []
        } else if (sel.startsWith("bank:")) {
            const g = bankGroup(sel.slice(5))
            ids = g ? g.accounts.filter(activeInHeader).map(a => a.id) : []
        } else if (sel.startsWith("userGroup:")) ids = userGroupHistoryAccounts(sel.slice(10)).active.map(a => a.id)
        else ids = liquidAccounts.map(a => a.id)
        return ids.length ? ids : [-1]
    }
    /// Series, hidden series and this month's overview from one `recurring_snapshot` call.
    function refreshRecurring() {
        if (!isUnlocked) { recurring = []; recurringHidden = []; recurringMonth = null; return }
        if (selectionLoadTakes("recurring")) return
        if (whenAccountsLoaded("recurring", () => refreshRecurring())) return
        loadOffMain("recurring", () => [recurringCall()], r => applyRecurring(r[0]))
    }
    function recurringCall() {
        const now = new Date()
        return ["recurring_snapshot", { account_ids: selectionAccountIDs(), year: now.getFullYear(), month: now.getMonth() + 1 }]
    }
    function applyRecurring(s) {
        recurring = s.series
        recurringHidden = s.ignored
        recurringMonth = s.month
    }
    /// Pay cycle of the selection: `.sinceSalary` derives the period from it.
    property var salaryCycle: null
    function refreshSalaryCycle() {
        if (!isUnlocked) { salaryCycle = null; return }
        // a selection load reads the cycle first anyway
        if (selectionLoadTakes(null)) return
        if (whenAccountsLoaded("salary", () => refreshSalaryCycle())) return
        loadOffMain("salary", () => [["salary_cycle", { account_ids: selectionAccountIDs() }]], r => { salaryCycle = r[0] })
    }
    function reloadPlanning() {
        if (!isUnlocked) return
        loadOffMain("planning", () => {
            const now = new Date()
            return [["list_category_budget_progress", { year: now.getFullYear(), month: now.getMonth() + 1 }]]
        }, r => { budgets = r[0] })
    }
    /// Merchant history of the selected booking (Inspector › Händler-Historie). The core scans
    /// every booking for it, so it runs off the GUI thread and is cached per merchant; the
    /// short delay keeps arrow-key navigation from queueing one scan per row.
    /// `keepShown`: after a data change the shown history of the same merchant stays until
    /// the fresh one arrives (no flicker).
    property var merchantStatsCache: ({})
    property string merchantStatsKey: ""
    property Timer merchantStatsTimer: Timer { interval: 80; onTriggered: model.loadMerchantStatsNow() }
    function loadMerchantStats(keepShown) {
        // Not `selectedBooking`: inside onSelectedBookingIDChanged that binding may
        // not be re-evaluated yet and still answer the previous (or no) booking.
        const b = bookingByID(selectedBookingID)
        if (!b || !b.merchant.key || !isUnlocked) {
            merchantStatsTimer.stop(); cancelLoad("merchant")
            merchantStats = null; merchantAccountStats = null; merchantStatsKey = ""
            return
        }
        const key = b.merchant.key, own = b.account_id + "|" + key
        if (merchantStatsCache[key] && merchantStatsCache[own]) {
            merchantStatsTimer.stop(); cancelLoad("merchant")
            merchantStats = merchantStatsCache[key]; merchantStatsKey = key
            merchantAccountStats = { account_id: b.account_id, stats: merchantStatsCache[own] }
            return
        }
        if (!(keepShown && merchantStatsKey === key)) { merchantStats = null; merchantAccountStats = null; merchantStatsKey = "" }
        if (demoActive) loadMerchantStatsNow()
        else merchantStatsTimer.restart()
    }
    function loadMerchantStatsNow() {
        loadOffMain("merchant", () => {
            const b = bookingByID(selectedBookingID)
            if (!b || !b.merchant.key) return null
            return { calls: [["merchant_history", { merchant_key: b.merchant.key, account_id: b.account_id }]],
                     ctx: { key: b.merchant.key, accountId: b.account_id, revision: merchantSettingsRevision } }
        }, (r, ctx) => {
            // asked before a merchant change (merchantsChanged): its counts are outdated
            if (ctx.revision !== merchantSettingsRevision) return
            merchantStatsCache[ctx.key] = r[0].all
            merchantStatsCache[ctx.accountId + "|" + ctx.key] = r[0].account
            const now = bookingByID(selectedBookingID)
            if (!now || now.merchant.key !== ctx.key) return
            merchantStats = r[0].all
            merchantStatsKey = ctx.key
            merchantAccountStats = now.account_id === ctx.accountId ? { account_id: ctx.accountId, stats: r[0].account } : null
        }, () => {})
    }

    // MARK: selection change (AppModel+Selection.swift › startSelectionLoad)
    /// A sidebar or period change: pay cycle first (`.sinceSalary` derives the period from it),
    /// then list, sums, chart and – depending on what changed – fixed costs or category sums,
    /// all off the GUI thread and published in one go. The previous data stays until then, at
    /// most `selectionPlaceholderTimer.interval`; after that list and chart show a spinner.
    function reloadSelection(periodChanged, quiet) {
        requestSelectionLoad(periodChanged ? { categories: true } : { recurring: true }, quiet)
    }
    /// What the next selection load brings besides list, sums and chart; a part stays
    /// requested until a load has published it.
    property var selectionNeeds: ({ recurring: false, categories: false })
    /// A selection load is running (list paging waits for it).
    property bool selectionLoadRunning: false
    /// It has run longer than the placeholder delay: list, chart and sums show the spinner / "–".
    property bool isLoadingSelection: false
    property Timer selectionPlaceholderTimer: Timer {
        interval: 200
        onTriggered: if (model.selectionLoadRunning) model.showSelectionPlaceholder()
    }
    /// Select the first booking once the next selection load is published (vault just opened).
    property bool selectFirstBookingOnLoad: false
    function requestSelectionLoad(parts, quiet) {
        if (!isUnlocked || !vaultLoaded) return
        if (parts.recurring) selectionNeeds.recurring = true
        if (parts.categories) selectionNeeds.categories = true
        if (whenAccountsLoaded("selection", () => requestSelectionLoad({}, quiet))) return
        // loads of a single part still running belong to the old selection: this one takes them over
        for (const ch of ["recurring", "categories"]) if (isLoadPending(ch)) { cancelLoad(ch); selectionNeeds[ch] = true }
        for (const ch of ["bookings", "history", "categoryHistory", "salary"]) cancelLoad(ch)
        dropPendingPage()
        selectionLoadRunning = true
        if (!quiet) {
            if (isLoadingSelection) showSelectionPlaceholder()
            else selectionPlaceholderTimer.restart()
        }
        if (period === "sinceSalary") {
            cancelLoad("selectionData")
            loadOffMain("selectionCycle", () => [["salary_cycle", { account_ids: selectionAccountIDs() }]], r => {
                salaryCycle = r[0]
                loadSelectionData(false)
            }, failSelectionLoad)
        } else {
            cancelLoad("selectionCycle")
            loadSelectionData(true)
        }
    }
    /// A running selection load brings list, sums and chart anyway (and `part`, now
    /// requested too): instead of a load of its own, it starts once more with the current
    /// state, so an older answer can never overwrite fresher data.
    function selectionLoadTakes(part) {
        if (!selectionLoadRunning) return false
        if (part) selectionNeeds[part] = true
        if (isLoadPending("selectionCycle")) return true   // the data load follows with the current state
        if (isLoadPending("selectionData")) { loadSelectionData(period !== "sinceSalary"); return true }
        return false
    }
    function loadSelectionData(withCycle) {
        loadOffMain("selectionData", () => {
            const f = ListBalances.listFilter(), r = periodRange(), h = historyRequest()
            const parts = { recurring: selectionNeeds.recurring, categories: selectionNeeds.categories }
            const calls = []
            if (withCycle) calls.push(["salary_cycle", { account_ids: selectionAccountIDs() }])
            calls.push(["list_transactions", { filter: f }])
            const flowInPage = listHasFlow(f) || kpiFollowsList
            if (!flowInPage) calls.push(selectionFlowCall(f))
            if (parts.recurring) calls.push(recurringCall())
            if (parts.categories) calls.push(categoriesCall(r))
            const uncategorized = parts.categories ? uncategorizedCountCall() : null
            if (uncategorized) calls.push(uncategorized)
            calls.push(["balance_history_with_visa", { account_ids: h.ids, days: h.days, aggregate: h.aggregate }])
            const categoryChart = categoryHistoryCall()
            if (categoryChart) calls.push(categoryChart)
            const held = heldBookingIDs()
            if (held.length) calls.push(["list_bookings_by_ids", { ids: held }])
            return { calls: calls, ctx: { withCycle: withCycle, flowInPage: flowInPage, parts: parts, range: r, filter: f, historyRequest: h,
                                          uncategorized: uncategorized !== null, categoryChart: categoryChart !== null,
                                          held: held, heldGen: heldReadGeneration } }
        }, (res, ctx) => {
            let i = 0
            if (ctx.withCycle) salaryCycle = res[i++]
            const page = res[i++]
            const flow = ctx.flowInPage ? null : res[i++]
            const rec = ctx.parts.recurring ? res[i++] : null
            const cats = ctx.parts.categories ? res[i++] : null
            const uncategorized = ctx.uncategorized ? res[i++] : null
            const pts = res[i++]
            const categorySums = ctx.categoryChart ? res[i++] : []
            const held = ctx.held.length ? { ids: ctx.held, found: res[i++], gen: ctx.heldGen } : null
            endSelectionLoad()
            publish(page, ctx.filter, held)
            applySelectionFlow(page, flow)
            if (rec) { applyRecurring(rec); selectionNeeds.recurring = false }
            if (cats) { applyCategories(cats, uncategorized); selectionNeeds.categories = false }
            publishHistory(pts, ctx.range, ctx.historyRequest)
            categoryHistory = categorySums
            if (selectFirstBookingOnLoad) {
                selectFirstBookingOnLoad = false
                if (selectedBookingID === null && bookings.length) selectedBookingID = bookings[0].id
            }
            afterListPublished(false)
        }, failSelectionLoad)
    }
    function failSelectionLoad(err) {
        endSelectionLoad()
        // no new list: a Strg+A waiting for it ends with the error (#1696)
        selectAllAfterReload = false
        errorMessage = parseCoreError(err).message
        const queue = afterBookingsQueue
        afterBookingsQueue = []
        for (const fn of queue) fn()
    }
    /// The load is slow: no list, sums and chart of the previous selection under the new
    /// title. The list rows stay in the model, only hidden (BookingStreamView): building
    /// them anew after the load would block the GUI thread far longer than the load.
    function showSelectionPlaceholder() {
        isLoadingSelection = true
        ListBalances.clear()
        history = []
        historySelection = ""
        historyCreditSnapshot = null
        categoryHistory = []
    }
    function endSelectionLoad() {
        selectionPlaceholderTimer.stop()
        selectionLoadRunning = false
        isLoadingSelection = false
    }

    // MARK: filter
    function periodRange(p) {
        p = p || period
        const now = new Date()
        const I = Fmt.iso
        // first day of a month and the day before the first of `months` later
        const span = (y, m, months) => [I(new Date(y, m - 1, 1)), I(new Date(y, m - 1 + months, 0))]
        const a = p.split(":").map((x, i) => i ? Number(x) : x)
        switch (a[0]) {
        case "days": return [I(new Date(now.getFullYear(), now.getMonth(), now.getDate() - (a[1] - 1))), null]
        // rolling year: from the same day a year ago (exclusive) to today
        case "months12": return [I(new Date(now.getFullYear() - 1, now.getMonth(), now.getDate() + 1)), null]
        // calendar month as fallback without a detected salary
        case "sinceSalary": return salaryCycle ? [salaryCycle.last_date, null] : [I(new Date(now.getFullYear(), now.getMonth(), 1)), null]
        case "month": return span(a[1], a[2], 1)
        case "quarter": return span(a[1], (a[2] - 1) * 3 + 1, 3)
        case "year": return span(a[1], 1, 12)
        case "custom": return [customPeriodFrom || null, customPeriodTo || null]
        default: return [null, null]
        }
    }
    function selectionAccountIDs() {
        const sel = sidebarSelection
        if (sel.startsWith("account:")) return [Number(sel.slice(8))]
        if (sel.startsWith("group:")) { const g = groups.find(g => "group:" + g.id === sel); return g ? g.accounts.map(a => a.id) : [] }
        if (sel.startsWith("bank:")) { const g = bankGroup(sel.slice(5)); return g ? g.accounts.map(a => a.id) : [] }
        if (sel.startsWith("userGroup:")) return userGroupAccountIDs(sel.slice(10))
        return []
    }
    // MARK: list narrowed to accounts (AppModel+Loading.swift, #406, #357)
    /// AppModel.swift › categoryAccountFilter: accounts whose bookings the list shows in the category
    /// views („Ohne Kategorie“ and a category, #406), in „Alle Konten“, account groups and „Neue Umsätze“
    /// (#357) as `{ id: true }`; empty = all. Kept while the app runs.
    property var categoryAccountFilter: ({})
    /// The category views narrow the sidebar's sums to the chosen accounts too (#406).
    readonly property bool showsCategoryAccountFilter: sidebarSelection.startsWith("category:") || sidebarSelection === "uncategorized"
    /// showsAccountFilter (#357): the category views, „Alle Konten“, account groups and „Neue Umsätze“.
    /// A single account has nothing to choose from.
    readonly property bool showsAccountFilter: {
        const s = sidebarSelection
        return showsCategoryAccountFilter || s === "all" || s === "newBookings"
            || s.startsWith("group:") || s.startsWith("bank:") || s.startsWith("userGroup:")
    }
    /// accountFilterCandidates: the accounts the filter chooses from – those of the selected group, otherwise all.
    readonly property var accountFilterCandidates: {
        const s = sidebarSelection
        if (!(s.startsWith("group:") || s.startsWith("bank:") || s.startsWith("userGroup:"))) return allAccounts
        const ids = selectionAccountIDs()
        return allAccounts.filter(a => ids.indexOf(a.id) >= 0)
    }
    /// The chosen accounts that still exist and belong to the selection, in sidebar order; empty = all of them.
    readonly property var categoryAccountIDs: Object.keys(categoryAccountFilter).length
        ? accountFilterCandidates.map(a => a.id).filter(id => categoryAccountFilter[id]) : []
    function setCategoryAccountFilter(ids) {
        const next = {}
        for (const id of ids) next[id] = true
        const same = Object.keys(next).length === Object.keys(categoryAccountFilter).length
            && Object.keys(next).every(k => categoryAccountFilter[k])
        if (same) return
        categoryAccountFilter = next
        if (!showsAccountFilter) return
        listLimit = defaultListLimit
        requestSelectionLoad({ categories: true })   // also the sidebar sums (#621)
    }
    /// Adds or removes one account; choosing every account is the same as no filter.
    function toggleCategoryAccount(id) {
        const next = categoryAccountIDs.slice()
        const at = next.indexOf(id)
        if (at >= 0) next.splice(at, 1); else next.push(id)
        setCategoryAccountFilter(next.length === accountFilterCandidates.length ? [] : next)
    }
    /// AppModel+Loading.swift › accountFilterGroups: the filter's choices grouped like the sidebar's
    /// account section (#357): by user group (top-level groups with their subgroups, then „Ohne Gruppe“),
    /// by bank or by account type. Only groups that hold accounts the filter offers; none while the
    /// sidebar selection already is one group, bank or user group.
    /// [{ id, name, symbol, accounts }]
    readonly property var accountFilterGroups: {
        const s = sidebarSelection
        if (s.startsWith("group:") || s.startsWith("bank:") || s.startsWith("userGroup:")) return []
        const offered = accountFilterCandidates
        // the candidates' order (sidebar order) inside every group
        const pick = ids => offered.filter(a => ids.indexOf(a.id) >= 0)
        let out
        if (accountView === "byBank")
            out = bankGroups.map(g => ({ id: "bank:" + g.id, name: g.name, symbol: g.sf_symbol, accounts: pick(g.accounts.map(a => a.id)) }))
        else if (accountView === "byKind")
            out = groups.map(g => ({ id: "kind:" + g.id, name: g.name, symbol: g.sf_symbol, accounts: pick(g.accounts.map(a => a.id)) }))
        else
            out = userGroups.filter(g => g.depth === 0).map(g => ({
                id: "group:" + g.uuid, name: g.name ? g.name : qsTr("Ohne Gruppe"),
                symbol: g.sf_symbol ? g.sf_symbol : "folder", accounts: pick(userGroupAccountIDs(g.uuid)) }))
        return out.filter(g => g.accounts.length > 0)
    }
    /// isCategoryGroupChosen: every account of the group is chosen (an empty filter, „Alle Konten“,
    /// chooses none on its own, like the single accounts).
    function isCategoryGroupChosen(group) {
        const chosen = categoryAccountIDs
        return chosen.length > 0 && group.accounts.every(a => chosen.indexOf(a.id) >= 0)
    }
    /// toggleCategoryGroup: adds all accounts of the group, or removes them when all of them are
    /// chosen already; like `toggleCategoryAccount`, choosing every account means no filter.
    function toggleCategoryGroup(group) {
        const ids = group.accounts.map(a => a.id)
        let next = categoryAccountIDs.slice()
        if (isCategoryGroupChosen(group)) next = next.filter(id => ids.indexOf(id) < 0)
        else for (const id of ids) if (next.indexOf(id) < 0) next.push(id)
        setCategoryAccountFilter(next.length === accountFilterCandidates.length ? [] : next)
    }
    /// AppModel+Loading.swift › categorySumFilter: what the sidebar's category sums count besides the
    /// period (#621): the same status, type and amount range as the booking list (#357), and its accounts
    /// only in the category views (#406).
    function categorySumFilter() {
        return { accounts: showsCategoryAccountFilter ? categoryAccountIDs : [],
                 checked: statusFilter === "all" ? null : statusFilter === "checked", direction: directionFilter,
                 amountMin: ListFilters.amountMin, amountMax: ListFilters.amountMax }
    }
    /// AppModel+Loading.swift › categorySumNote: hint under the sidebar's „Kategorien“ heading while a
    /// filter narrows the sums; "" = none. Names no account (the sidebar is part of bug report screenshots).
    readonly property string categorySumNote: {
        const parts = []
        if (statusFilter !== "all") parts.push(qsTr("Status: %1").arg(titleOf(statusFilters, statusFilter)))
        if (directionFilter !== "All") parts.push(directionFilter === "Income" ? qsTr("Einnahmen") : qsTr("Ausgaben"))
        if (ListFilters.amountActive) parts.push(qsTr("Betrag"))
        const chosen = showsCategoryAccountFilter ? categoryAccountIDs.length : 0
        if (chosen > 0) parts.push(qsTr("Konten: %1 von %2").arg(chosen).arg(allAccounts.length))
        return parts.length ? qsTr("Summen gefiltert – %1").arg(parts.join(" · ")) : ""
    }
    /// Linux only: leaving or entering a category view adds or drops the account part of the sums –
    /// reload them so they match `categorySumNote` (the Mac keeps the older sums until the next change).
    onShowsCategoryAccountFilterChanged: if (categoryAccountIDs.length) reloadCategories()
    /// Label of the account menu; never names an account (the header is part of bug report screenshots).
    readonly property string categoryAccountFilterTitle: categoryAccountIDs.length === 0
        ? qsTr("Konten: Alle") : qsTr("Konten: %1 von %2").arg(categoryAccountIDs.length).arg(accountFilterCandidates.length)

    // MARK: period per category (AppModel+Selection.swift, AppModelTypes.swift › Period.storageKey, #425)
    /// Relative, launch-independent form: "this year" stays "this year" next January. null for custom.
    function periodStorageKey(p, now) {
        const kind = p.split(":")[0]
        if (kind === "all" || kind === "months12" || kind === "sinceSalary" || kind === "days") return p
        const section = ({ month: 2, quarter: 3, year: 4 })[kind]
        if (section === undefined) return null
        const i = periodMenu(now)[section].indexOf(p)
        return i >= 0 ? kind + ":" + i : null
    }
    function periodFromStorageKey(key, now) {
        const parts = String(key).split(":")
        const n = parts.length === 2 ? Number(parts[1]) : NaN
        switch (parts[0]) {
        case "all": case "months12": case "sinceSalary": return parts.length === 1 ? parts[0] : null
        case "days": return Number.isInteger(n) && n > 0 ? "days:" + n : null
        }
        const section = ({ month: 2, quarter: 3, year: 4 })[parts[0]]
        if (section === undefined || !Number.isInteger(n)) return null
        const menu = periodMenu(now)[section]
        return n >= 0 && n < menu.length ? menu[n] : null
    }
    /// QSettings `period/byCategory` (UserDefaults `period.byCategory`): category id → storage key.
    function categoryPeriods() {
        try { return JSON.parse(defaults.value("period/byCategory", "{}")) || {} } catch (e) { return {} }
    }
    /// The period the user last chose for this category; null = follows the current one.
    function categoryPeriod(id) {
        const key = categoryPeriods()[String(id)]
        return key ? periodFromStorageKey(key) : null
    }
    function setCategoryPeriod(p, id) {
        const key = periodStorageKey(p)
        if (key === null) return
        const map = categoryPeriods()
        map[String(id)] = key
        defaults.setValue("period/byCategory", JSON.stringify(map))
    }
    /// AppModel.swift › interactivePeriod: the user's choice becomes the default of the selected category.
    function choosePeriod(p) {
        period = p
        if (sidebarSelection.startsWith("category:")) setCategoryPeriod(p, Number(sidebarSelection.slice(9)))
        ListFilters.rememberPeriod()   // restored on the next launch (#840)
    }

    function currentFilter() {
        const r = periodRange()
        const sel = sidebarSelection
        // Chosen accounts (#357); within a group they narrow its accounts, empty = all of them.
        const chosen = categoryAccountIDs
        // „Neue Umsätze“: everything new, whatever the other list filters say; only the account and
        // amount filters narrow it.
        if (sel === "newBookings")
            return ListFilters.applyTo({ account_ids: chosen, category_id: null, include_subcategories: true, uncategorized_only: false,
                     search: null, date_from: null, date_to: null, limit: listLimit, offset: 0, scope: "All",
                     merchant_key: null, direction: "All", checked: false, whole_days: true })
        // „Alle Konten“ and „Ohne Kategorie“ follow the sidebar's archive switch (#2317, #3378)
        const shown = sel === "all" || sel === "uncategorized" ? shownAccountScope(chosen, showArchivedAccounts, allAccounts) : null
        return ListFilters.applyTo(TagFilter.applyTo({   // + the tag filter (#228) and the amount range (#357)
            // AppModel+Loading.swift › currentFilter: the account menu (#406, #357)
            account_ids: shown ? shown.ids : showsAccountFilter && chosen.length ? chosen : selectionAccountIDs(),
            exclude_archived_accounts: shown ? shown.exclude : false,
            category_id: sel.startsWith("category:") ? Number(sel.slice(9)) : null,
            include_subcategories: true,
            uncategorized_only: sel === "uncategorized",
            search: searchText === "" ? null : coreSearchText(),
            date_from: r[0], date_to: r[1],
            limit: listLimit, offset: 0,
            scope: scope,
            merchant_key: MerchantFocus.key,   // the merchant list (#495)
            direction: directionFilter,
            checked: statusFilter === "all" ? null : statusFilter === "checked",
            whole_days: true
        }))
    }

    // MARK: user groups (AccountGroupsModel.swift)
    function userGroupSubtree(uuid) {
        const i = userGroups.findIndex(g => g.uuid === uuid)
        if (uuid === "" || i < 0) return userGroups.filter(g => g.uuid === uuid)
        const out = [userGroups[i]]
        for (let j = i + 1; j < userGroups.length && userGroups[j].depth > userGroups[i].depth && !userGroups[j].is_ungrouped; j++)
            out.push(userGroups[j])
        return out
    }
    function userGroupAccountIDs(uuid) { return [].concat(...userGroupSubtree(uuid).map(g => g.accounts.map(a => a.id))) }
    function userGroupHistoryAccounts(uuid) {
        let skipBelow = null, active = [], eligible = []
        const tree = userGroupSubtree(uuid)
        const ownSum = tree.length > 0 && !tree[0].in_total
        tree.forEach((g, n) => {
            if (skipBelow !== null) { if (g.depth > skipBelow) return; skipBelow = null }
            if (n > 0 && !g.include_in_total) { skipBelow = g.depth; return }
            const members = g.accounts.filter(a => ownSum ? a.include_in_total : a.in_history)
            eligible = eligible.concat(members)
            active = active.concat(members.filter(a => a.archived_unix === null))
        })
        return { active: active, eligible: eligible }
    }
    // Match the Core's own-sum rule, skipping independently excluded subgroups.
    function userGroupBalanceAccounts(uuid) {
        let skipBelow = null, accounts = []
        const tree = userGroupSubtree(uuid)
        const ownSum = tree.length > 0 && !tree[0].in_total
        tree.forEach((g, n) => {
            if (skipBelow !== null) { if (g.depth > skipBelow) return; skipBelow = null }
            if (n > 0 && !g.include_in_total) { skipBelow = g.depth; return }
            accounts = accounts.concat(g.accounts.filter(a => ownSum ? a.include_in_total && a.archived_unix === null : a.in_total))
        })
        return accounts
    }
    function displayUserGroupBalances(g) {
        const totals = g.balances && g.balances.length ? g.balances : [{ currency: "EUR", cents: g.balance_cents }]
        if (!uiDefaults.amazonVisaUsedCredit) return totals
        const accounts = userGroupBalanceAccounts(g.uuid)
        return totals.map(b => ({ currency: b.currency, cents: Fmt.adjustUsedCredit(b.cents, b.currency, accounts, true) }))
    }
    function displaySectionBalance(g) {
        return Fmt.adjustUsedCredit(g.balance_cents, "EUR", g.accounts.filter(a => a.in_total), uiDefaults.amazonVisaUsedCredit)
    }
    function isUserGroupVisible(g) {
        let parent = g.parent_uuid
        while (parent) {
            if (collapsedUserGroups[parent]) return false
            const p = userGroups.find(x => x.uuid === parent)
            parent = p ? p.parent_uuid : null
        }
        return true
    }
    function toggleCollapsedUserGroup(uuid, recursive) {
        const c = Object.assign({}, collapsedUserGroups)
        const shouldCollapse = !c[uuid]
        if (recursive) {
            for (const g of userGroupSubtree(uuid)) {
                if (shouldCollapse) c[g.uuid] = true; else delete c[g.uuid]
            }
        } else if (shouldCollapse) {
            c[uuid] = true
        } else {
            delete c[uuid]
        }
        collapsedUserGroups = c
    }
    function setAllCurrentAccountGroupsCollapsed(collapse) {
        if (accountView === "byGroup") {
            const c = Object.assign({}, collapsedUserGroups)
            for (const g of userGroups) { if (collapse) c[g.uuid] = true; else delete c[g.uuid] }
            collapsedUserGroups = c
        } else if (accountView === "byBank") {
            const c = Object.assign({}, collapsedBankGroups)
            for (const g of bankGroups) { if (collapse) c[g.id] = true; else delete c[g.id] }
            collapsedBankGroups = c
        } else {
            const c = Object.assign({}, collapsedGroups)
            for (const g of groups) { if (collapse) c[g.id] = true; else delete c[g.id] }
            collapsedGroups = c
        }
    }
    function toggleAllAccountsCollapsed(recursive) {
        const shouldCollapse = !allAccountsCollapsed
        allAccountsCollapsed = shouldCollapse
        if (recursive) setAllCurrentAccountGroupsCollapsed(shouldCollapse)
    }
    // MARK: sidebar search and „Nach Bank“ (AccountGroupsModel.swift)
    readonly property bool isSidebarAccountSearching: sidebarAccountSearch.trim() !== ""
    /// AllAccountsRoot.swift › showsAccountTree: the root is open, or the search runs.
    readonly property bool showsAccountTree: !allAccountsCollapsed || isSidebarAccountSearching
    /// Account.compactAccountIds: IBAN and account number without spaces.
    function compactAccountIds(a) {
        return [a.iban || "", a.account_number || ""].map(x => x.replace(/\s/g, "").toLowerCase()).filter(x => x !== "")
    }
    /// Account.matchesSidebarSearch: name, Kontoinhaber, bank (or its label), IBAN or account number.
    function matchesSidebarSearch(a, raw) {
        const q = raw.trim()
        if (q === "") return true
        const ids = compactAccountIds(a)
        const compactQ = q.replace(/\s/g, "").toLowerCase()
        if (compactQ.length >= 3 && ids.some(x => x.includes(compactQ))) return true
        // the bank as stored and as the sidebar shows it (#1467)
        const text = [a.name || "", a.owner || "", a.bank_name || "", sidebarBankName(a)].map(x => x.toLowerCase())
        return q.split(/\s+/).map(t => t.toLowerCase()).every(term =>
            text.some(x => x.includes(term)) || ids.some(x => x.includes(term)))
    }
    /// Not archived (unless shown) and matches the sidebar search.
    function isSidebarAccountListed(a) {
        return (showArchivedAccounts || a.archived_unix === null) && matchesSidebarSearch(a, sidebarAccountSearch)
    }
    /// Group title matches every whitespace-separated term.
    function sidebarTextMatches(text, query) {
        const q = query.trim()
        if (q === "") return true
        const hay = text.toLowerCase()
        return q.split(/\s+/).every(t => hay.includes(t.toLowerCase()))
    }
    /// Shown while searching: its name matches, or a listed account lives in it or a subgroup.
    function isUserGroupListed(g) {
        if (!isSidebarAccountSearching) return isUserGroupVisible(g) && !isUserGroupHiddenAsArchived(g)
        return userGroupSubtree(g.uuid).some(n => sidebarTextMatches(n.name, sidebarAccountSearch)
                                                  || n.accounts.some(a => isSidebarAccountListed(a)))
    }
    /// isSidebarSectionListed (#814): a kind or bank section is shown while searching only with a hit;
    /// otherwise it stays unless archived accounts are hidden and it holds nothing but archived
    /// accounts. A section without accounts stays.
    function isSidebarSectionListed(accounts) {
        const listed = accounts.some(a => isSidebarAccountListed(a))
        if (isSidebarAccountSearching) return listed
        return listed || !accounts.length || showArchivedAccounts
    }
    /// isUserGroupOnlyArchived (#814): archived accounts are hidden and this group (with its subgroups)
    /// holds accounts, all of them archived. A group without accounts stays.
    function isUserGroupOnlyArchived(g) {
        if (showArchivedAccounts) return false
        const accounts = [].concat(...userGroupSubtree(g.uuid).map(n => n.accounts))
        return accounts.length > 0 && accounts.every(a => a.archived_unix !== null)
    }
    /// The group or any group above it holds only archived accounts: a subgroup never stays behind
    /// under a hidden parent.
    function isUserGroupHiddenAsArchived(g) {
        for (let n = g; n; n = n.parent_uuid ? userGroups.find(x => x.uuid === n.parent_uuid) : null)
            if (isUserGroupOnlyArchived(n)) return true
        return false
    }
    function isKindGroupOpen(id) { return isSidebarAccountSearching || !collapsedGroups[id] }
    function isBankGroupOpen(key) { return isSidebarAccountSearching || !collapsedBankGroups[key] }
    function isUserGroupOpen(g) { return isSidebarAccountSearching || !collapsedUserGroups[g.uuid] }
    /// Bank key: `bank_name`, else the connection's name.
    function bankGroupKey(a) {
        const name = (a.bank_name || "").trim()
        if (name !== "") return name
        if (a.connection_id !== null) {
            const c = connections.find(c => c.id === a.connection_id)
            if (c) return (c.display_name || "").trim()
        }
        return ""
    }
    /// Accounts by bank, sorted by name („Ohne Bank“ last).
    readonly property var bankGroups: {
        const buckets = {}
        for (const a of allAccounts) (buckets[bankGroupKey(a)] = buckets[bankGroupKey(a)] || []).push(a)
        return Object.keys(buckets).sort((a, b) => {
            if ((a === "") !== (b === "")) return a === "" ? 1 : -1
            return a.localeCompare(b, undefined, { sensitivity: "accent" })
        }).map(key => {
            const accounts = buckets[key]
            const conn = accounts[0].connection_id !== null ? connections.find(c => c.id === accounts[0].connection_id) : null
            return { id: key, name: key === "" ? qsTr("Ohne Bank") : key,
                     sf_symbol: conn ? conn.sf_symbol : (accounts[0].sf_symbol || "building.columns"),
                     balance_cents: accounts.filter(a => a.currency === "EUR" && activeInHeader(a)).reduce((s, a) => s + a.balance_cents, 0),
                     accounts: accounts }
        })
    }
    function bankGroup(key) { return bankGroups.find(g => g.id === key) || null }
    /// AccountGroupsModel.swift › accountMenuSections: all accounts grouped and ordered like the
    /// sidebar shows them in the current view; subgroups carry their path ("Familie › Kinder")
    /// because a menu cannot indent. Empty sections are dropped.
    readonly property var accountMenuSections: {
        let sections
        if (accountView === "byKind") sections = groups.map(g => ({ id: "k" + g.id, title: g.name, accounts: g.accounts }))
        else if (accountView === "byBank") sections = bankGroups.map(g => ({ id: "b" + g.id, title: g.name, accounts: g.accounts }))
        else {
            let path = []
            sections = userGroups.map(g => {
                path = path.slice(0, g.depth).concat([g.name])
                return { id: "g" + g.uuid, title: path.join(" › "), accounts: g.accounts }
            })
        }
        return sections.filter(s => s.accounts.length > 0)
    }
    /// AccountGroupsModel.swift (#954): the other accounts carrying the same name (two "Konto flex"
    /// of different holders).
    function namesakes(a) { return Object.values(accountsByID).filter(o => o.id !== a.id && o.name === a.name) }
    function hasNamesake(a) { return namesakes(a).length > 0 }
    /// What tells the account apart from its namesakes: its owner, or – when it has none or a
    /// namesake has the same – the end of its IBAN / account number. Empty without a namesake.
    function accountDistinction(a) {
        const others = namesakes(a)
        if (!others.length) return ""
        const owner = a.owner || ""
        if (owner !== "" && !others.some(o => (o.owner || "") === owner)) return owner
        const number = (a.iban ? a.iban : (a.account_number || "")).replace(/\s/g, "")
        return number === "" ? owner : "…" + number.slice(-4)
    }
    /// The account's name, with what tells it apart when another account has the same name.
    function accountLabel(a) {
        const d = accountDistinction(a)
        return d === "" ? a.name : a.name + " · " + d
    }
    /// Combo box entries: "Alle Konten", then each section title and its accounts (`label(a)`).
    /// `withoutAccount`: „Ohne Konto“ as the second entry.
    /// `sections` defaults to `accountMenuSections` („Belege & Postbox“ passes documentsAccountSections).
    function accountMenuOptions(label, withoutAccount, sections) {
        const out = [{ id: null, title: qsTr("Alle Konten") }]
        if (withoutAccount) out.push({ id: documentsWithoutAccount, title: qsTr("Ohne Konto") })
        for (const s of (sections || accountMenuSections)) {
            if (!s.accounts.length) continue
            out.push({ id: undefined, title: s.title, header: true })
            for (const a of s.accounts) out.push({ id: a.id, title: label(a) })
        }
        return out
    }
    function toggleCollapsedBank(key) {
        const c = Object.assign({}, collapsedBankGroups)
        if (c[key]) delete c[key]; else c[key] = true
        collapsedBankGroups = c
    }
    /// AllAccountsTotal.totals: accounts in the total, per currency; other currencies first, euro last.
    readonly property var allAccountsTotals: accountTotals(false)
    readonly property var displayAllAccountsTotals: accountTotals(uiDefaults.amazonVisaUsedCredit)
    function accountTotals(showUsedCredit) {
        const sums = {}
        for (const a of allAccounts) if (a.in_total) {
            const code = a.currency ? a.currency.toUpperCase() : "EUR"
            sums[code] = (sums[code] || 0) + a.balance_cents
        }
        const counted = allAccounts.filter(a => a.in_total)
        for (const c of Object.keys(sums))
            sums[c] = Fmt.adjustUsedCredit(sums[c], c, counted, showUsedCredit)
        // Linux: other currencies that sum to 0 are left out (several of them pushed the euro
        // total out of the narrow row); the euro total always stays.
        return Object.keys(sums).filter(c => c === "EUR" || sums[c] !== 0)
            .sort((a, b) => (a === "EUR") !== (b === "EUR") ? (a === "EUR" ? 1 : -1) : (a < b ? -1 : a > b ? 1 : 0))
            .map(c => ({ currency: c, cents: sums[c] }))
    }
    function toggleCollapsedGroup(id) {
        const c = Object.assign({}, collapsedGroups)
        if (c[id]) delete c[id]; else c[id] = true
        collapsedGroups = c
    }
    function _findCategoryNode(nodes, id) {
        for (const n of nodes) {
            if (n.category.id === id) return n
            if (n.children) { const hit = _findCategoryNode(n.children, id); if (hit) return hit }
        }
        return null
    }
    function _collectCategoryBranchIDs(nodes, out) {
        for (const n of nodes) {
            if (n.children && n.children.length > 0) {
                out.push(n.category.id)
                _collectCategoryBranchIDs(n.children, out)
            }
        }
    }
    function toggleExpandedCategory(id, recursive) {
        const c = Object.assign({}, expandedCategories)
        const shouldExpand = !c[id]
        if (recursive) {
            const node = _findCategoryNode(categoryTree, id)
            const ids = []
            if (node) _collectCategoryBranchIDs([node], ids)
            else ids.push(id)
            for (const cid of ids) { if (shouldExpand) c[cid] = true; else delete c[cid] }
        } else if (shouldExpand) {
            c[id] = true
        } else {
            delete c[id]
        }
        expandedCategories = c
    }
    function toggleCategoriesCollapsed(recursive) {
        const shouldCollapse = !categoriesCollapsed
        categoriesCollapsed = shouldCollapse
        if (recursive) {
            if (shouldCollapse) {
                expandedCategories = ({})
            } else {
                const c = Object.assign({}, expandedCategories)
                const ids = []
                _collectCategoryBranchIDs(categoryTree, ids)
                for (const cid of ids) c[cid] = true
                expandedCategories = c
            }
        }
    }

    // MARK: computed (AppModel.swift › MARK: derived values)
    readonly property var allAccounts: [].concat(...groups.map(g => g.accounts))
    readonly property var liquidAccounts: allAccounts.filter(a => a.in_total && ["Checking", "Savings", "PaymentService", "CreditCard", "Cash"].indexOf(a.kind) >= 0)
    readonly property int liquidBalance: liquidAccounts.reduce((s, a) => s + a.balance_cents, 0)
    readonly property int newCount: allAccounts.reduce((s, a) => s + a.new_count, 0)
    /// Bookings without a category (badge of „Ohne Kategorie“): all of them, or, while list filters
    /// narrow the sums, those matching the filters (#357). Not tied to the period.
    readonly property int uncategorizedCount: uncategorizedFilteredCount !== null ? uncategorizedFilteredCount
        : allAccounts.filter(a => a.kind !== "Loan").reduce((s, a) => s + a.uncategorized_count, 0)
    readonly property real consumptionThisMonth: selectionFlow ? selectionFlow.consumption : 0
    readonly property real investedThisMonth: selectionFlow ? selectionFlow.invested : 0
    readonly property real incomeThisMonth: selectionFlow ? selectionFlow.income : 0
    readonly property int bookingCountLabel: page ? page.total_count : bookings.length
    readonly property var selectedBooking: bookingByID(selectedBookingID)
    /// The booking list's own model (BookingListModel), set by BookingStreamView while it pages
    /// through every booking of the filter (all views but „Neue Umsätze“); null otherwise.
    /// `booking(id)`, `neighbor(id, delta)`, `idsBetween(a, b)` reach every booking of the list,
    /// not only the first page in `bookings` (`idsBetween` null: the range is selected later);
    /// `keeps(id)`: the list still holds it after a reload with the same filter (an edit), so
    /// the selection stays; `selectionStarted()`: a new selection action drops one still
    /// waiting for its row.
    property var listSource: null
    /// The booking with this id: as read for the inspector (`freshBookings`, also the sticky
    /// one), else the listed row.
    function bookingByID(id) {
        if (id === null || id === undefined) return null
        return freshBookings[id] || bookings.find(b => b.id === id)
            || (listSource ? listSource.booking(id) : null)
    }
    readonly property var selectedAccount: sidebarSelection.startsWith("account:") ? (accountsByID[Number(sidebarSelection.slice(8))] || null) : null

    readonly property string title: {
        const sel = sidebarSelection
        if (sel === "all") return qsTr("Alle Konten")
        if (sel === "newBookings") return qsTr("Neue Umsätze")
        if (sel.startsWith("bank:")) { const g = bankGroup(sel.slice(5)); return g ? g.name : qsTr("Bank") }
        if (sel === "uncategorized") return SidebarModel.uncategorizedLabel
        if (sel === "documents") return qsTr("Belege & Postbox")
        if (sel === "wealth") return qsTr("Vermögen")
        if (sel.startsWith("group:")) { const g = groups.find(g => "group:" + g.id === sel); return g ? g.name : qsTr("Gruppe") }
        if (sel.startsWith("userGroup:")) { const g = userGroups.find(g => "userGroup:" + g.uuid === sel); return g ? g.name : qsTr("Gruppe") }
        if (sel.startsWith("account:")) { const a = accountsByID[Number(sel.slice(8))]; return a ? a.name : qsTr("Konto") }
        if (sel.startsWith("category:")) { const c = categories.find(c => "category:" + c.id === sel); return c ? c.path : qsTr("Kategorie") }
        return ""
    }
    /// AppModel+Loading.swift › headerTotalAccounts: accounts behind the header total of the
    /// current selection (null: single account, a user group – its sums come from the core, see
    /// headerTotalSplit – or not a total).
    readonly property var headerTotalAccounts: {
        const sel = sidebarSelection
        if (sel === "all") return liquidAccounts
        if (sel.startsWith("group:")) { const g = groups.find(g => "group:" + g.id === sel); return g ? g.accounts.filter(activeInHeader) : null }
        if (sel.startsWith("bank:")) { const g = bankGroup(sel.slice(5)); return g ? g.accounts.filter(activeInHeader) : null }
        return null
    }
    /// headerTotalSplit (#569, AllAccountsRoot.swift › HeaderTotal.split): the header total in the
    /// base currency (EUR, or the single shared currency when no EUR account is there) plus every
    /// further currency (alphabetical) – never mixed into one number. null: one currency only.
    /// A user group takes the core's sums per currency (`UserGroup.balances`): they follow the rules
    /// of its EUR sum (order accounts, an excluded group's own sum), so the split shows no other total.
    readonly property var headerTotalSplit: {
        const sel = sidebarSelection
        const sums = {}
        if (sel.startsWith("userGroup:")) {
            const g = userGroups.find(g => "userGroup:" + g.uuid === sel)
            if (!g) return null
            for (const b of g.balances || []) sums[b.currency] = b.cents
        } else {
            const accounts = headerTotalAccounts
            if (!accounts) return null
            for (const a of accounts) { const c = a.currency ? a.currency.toUpperCase() : "EUR"; sums[c] = (sums[c] || 0) + a.balance_cents }
        }
        const codes = Object.keys(sums)
        const primary = sums["EUR"] !== undefined || codes.length !== 1 ? "EUR" : codes[0]
        const others = codes.filter(c => c !== primary).sort().map(c => ({ currency: c, cents: sums[c] }))
        return others.length ? { currency: primary, cents: sums[primary] || 0, others: others } : null
    }
    readonly property var headerBalance: {
        const hb = headerBalanceUnsplit, split = headerTotalSplit
        return hb && split ? { label: hb.label, cents: split.cents } : hb
    }
    // These display properties are separate from the booked headerBalance and Core history.
    readonly property var displayHeaderAccounts: sidebarSelection.startsWith("userGroup:")
        ? userGroupBalanceAccounts(sidebarSelection.slice(10)) : (headerTotalAccounts || [])
    readonly property var displayHeaderTotalSplit: {
        const split = headerTotalSplit
        if (!split || !uiDefaults.amazonVisaUsedCredit) return split
        const accounts = displayHeaderAccounts
        return { currency: split.currency, cents: Fmt.adjustUsedCredit(split.cents, split.currency, accounts, true),
                 others: split.others.map(b => ({ currency: b.currency, cents: Fmt.adjustUsedCredit(b.cents, b.currency, accounts, true) })) }
    }
    readonly property var displayHeaderBalance: {
        const hb = headerBalance
        if (!hb || !uiDefaults.amazonVisaUsedCredit) return hb
        const split = displayHeaderTotalSplit
        return { label: hb.label, cents: split ? split.cents : Fmt.adjustUsedCredit(hb.cents, "EUR", displayHeaderAccounts, true) }
    }
    readonly property var displayHistory: {
        if (!uiDefaults.amazonVisaUsedCredit || historySelection !== sidebarSelection || !historyCreditSnapshot) return history
        return Fmt.displayUsedCreditHistory(history, historyCreditSnapshot.context, historyRequest().credit, true, historyCreditSnapshot.core)
    }
    readonly property var headerBalanceUnsplit: {
        const sel = sidebarSelection
        // A group's or all accounts' total covers every account: no figure while accounts are filtered (#357).
        if ((sel === "all" || sel.startsWith("group:") || sel.startsWith("bank:") || sel.startsWith("userGroup:"))
                && categoryAccountIDs.length) return null
        if (sel === "all") return { label: qsTr("Verfügbar (Giro, Tagesgeld, Karten)"), cents: liquidBalance }
        if (sel.startsWith("account:")) { const a = accountsByID[Number(sel.slice(8))]; return a ? { label: isTangible(a.id) ? qsTr("Wert heute") : DepotState.depotKind(a.id) === "securities" ? qsTr("Depotwert") : qsTr("Kontostand"), cents: a.balance_cents } : null }
        if (sel.startsWith("group:")) { const g = groups.find(g => "group:" + g.id === sel); return g ? { label: qsTr("Summe"), cents: g.balance_cents } : null }
        if (sel.startsWith("bank:")) { const g = bankGroup(sel.slice(5)); return g ? { label: qsTr("Summe"), cents: g.balance_cents } : null }
        if (sel.startsWith("userGroup:")) { const g = userGroups.find(g => "userGroup:" + g.uuid === sel); return g ? { label: qsTr("Summe"), cents: g.balance_cents } : null }
        // The category total covers all accounts: no figure while accounts are filtered (#406).
        if (sel.startsWith("category:")) {
            if (categoryAccountIDs.length) return null
            const c = categories.find(c => "category:" + c.id === sel)
            return c ? { label: qsTr("Summe im Zeitraum"), cents: c.total_cents } : null
        }
        return null
    }
    readonly property string lastSyncText: {
        const latest = connections.reduce((m, c) => c.last_sync_unix !== null && c.last_sync_unix > m ? c.last_sync_unix : m, 0)
        return latest ? qsTr("Aktualisiert %1").arg(Fmt.relative(latest)) : qsTr("Noch nie aktualisiert")
    }
    readonly property string periodTitle: period === "custom"
        ? Fmt.medium(customPeriodFrom) + " – " + Fmt.medium(customPeriodTo) : periodTitleOf(period)
    /// Subtitle of the period-based KPI tiles.
    readonly property string periodSubtitle: period !== "sinceSalary" ? periodTitle
        : salaryCycle ? qsTr("Seit Gehalt am %1").arg(Fmt.medium(salaryCycle.last_date)) : qsTr("Monat (kein Gehalt)")
    readonly property string filterTitle: {
        if (directionFilter === "All") return qsTr("Status: %1").arg(titleOf(statusFilters, statusFilter))
        const kind = directionFilter === "Income" ? qsTr("Einnahmen") : qsTr("Ausgaben")
        return statusFilter === "all" ? kind : titleOf(statusFilters, statusFilter) + " · " + kind
    }
    readonly property bool showsAccountMarkers: {
        const sel = sidebarSelection
        if (sel.startsWith("account:")) return false
        if (sel.startsWith("group:")) { const g = groups.find(g => "group:" + g.id === sel); return g ? g.accounts.length > 1 : false }
        if (sel.startsWith("bank:")) { const g = bankGroup(sel.slice(5)); return g ? g.accounts.length > 1 : false }
        if (sel.startsWith("userGroup:")) return userGroupAccountIDs(sel.slice(10)).length > 1
        if (sel === "newBookings") return false // the card header names the account
        return Object.keys(accountMarkers).length > 1
    }
    function accountColor(id) { const m = accountMarkers[id]; return m ? m.color : Theme.tertiary }
    function accountSymbol(id) { const m = accountMarkers[id]; return m ? m.symbol : "building.columns" }
    function accountShortLabel(id) { const m = accountMarkers[id]; return m ? m.label : "" }
    function recurringSeries(b) {
        if (!b.recurrence_key) return null
        return recurring.find(s => s.base_key === b.recurrence_key
            && (!s.amount_specific || Math.abs(b.amount_cents - s.amount_cents) * 100 <= Math.abs(s.amount_cents) * 15)) || null
    }

    /// LaunchOptions --screenshot <path>: hides the demo banners (marketing shots).
    readonly property string screenshotPath: {
        const a = Qt.application.arguments, i = a.indexOf("--screenshot")
        return i >= 0 && i + 1 < a.length ? a[i + 1] : ""
    }
    readonly property bool screenshotMode: screenshotPath !== ""

    property TextEdit clipboardHelper: TextEdit { visible: false }
    function copyToClipboard(s) { clipboardHelper.text = s; clipboardHelper.selectAll(); clipboardHelper.copy() }
    /// AppModel+Loading.swift › copyHoldings: holdings (depot positions, Sachwerte) may reach the
    /// clipboard only while privacy mode is off and the vault is open (`exportAllowed`).
    function copyHoldings(s) {
        if (!exportAllowed) return false
        copyToClipboard(s)
        return true
    }
    /// Booking.clipboardLine (Formatting.swift): tab-separated for spreadsheets.
    function clipboardLine(b) {
        return [Fmt.medium(b.booking_date), b.counterparty || b.merchant_name, b.purpose, b.category_name, b.note, Fmt.clipboard(b.amount_cents)]
            .map(x => (x || "").replace(/[\t\n]/g, " ")).join("\t")
    }

    // MARK: selection / editing
    function selectBooking(id, toggle, extend, fromListClick) {
        if (listSource) listSource.selectionStarted()
        const list = bookings.map(b => b.id)
        if (extend && selectedBookingID !== null && listSource) {
            // null: rows in between are not loaded yet; the list selects the whole range
            // once their ids are there, never a part of it
            const ids = listSource.idsBetween(selectedBookingID, id)
            if (ids) { selectedBookingIDs = ids; selectedBookingID = id }
        } else if (extend && selectedBookingID !== null) {
            const a = list.indexOf(selectedBookingID), b = list.indexOf(id)
            const ids = {}
            for (let i = Math.min(a, b); i <= Math.max(a, b); i++) ids[list[i]] = true
            selectedBookingIDs = ids
            selectedBookingID = id
        } else if (toggle) {
            const ids = Object.assign({}, selectedBookingIDs)
            // the new focus: a remaining booking of the first page, else any remaining one (a range
            // over unloaded rows keeps its other bookings selected)
            if (ids[id]) { delete ids[id]; selectedBookingIDs = ids
                           if (selectedBookingID === id) { const k = Object.keys(ids); selectedBookingID = list.find(x => ids[x]) ?? (k.length ? Number(k[0]) : null) } }
            else { ids[id] = true; selectedBookingIDs = ids; selectedBookingID = id }
        } else {
            const ids = {}; ids[id] = true
            selectedBookingIDs = ids
            selectedBookingID = id
        }
        if (fromListClick && autoReviewDelay === "account" && !isMultiSelection && selectedBookingID === id) {
            const b = bookingByID(id)
            if (b && !b.checked) setChecked(true, b)
        }
    }
    /// State of a pending Strg+A (AppModel+Selection.swift › selectAllBookings, #1696):
    /// - `isSelectingAllBookings`: the rest of the shown list is loading (`appendBookings`); its
    ///   completion selects. Every list replacement (`dropPendingPage`) turns it into the next one.
    /// - `selectAllAfterReload`: Strg+A came while a new list loads (`isReloadingList`); `publish`
    ///   takes it and `afterListPublished` runs it on that list.
    /// Both end with a newer selection, `dropMultiSelection()` (another view), a failed reload and
    /// a vault switch; never both at once.
    property bool isSelectingAllBookings: false
    property bool selectAllAfterReload: false
    /// Taken by `publish` from the two above until `afterListPublished` resumes it: in between
    /// the caller may select a booking itself, which must not cancel it.
    property bool selectAllOnPublished: false
    /// A new list is on its way (selection, edit, scope or search): the rows on screen belong
    /// to the previous filter, so Strg+A must neither select them nor append to them.
    function isReloadingList() {
        return reloadAllPending || selectionLoadRunning || searchTimer.running || isLoadPending("bookings")
            // a list reload queued behind the accounts load (whenAccountsLoaded); the queue is
            // emptied when that load publishes or fails
            || afterAccountsQueue.some(e => e.key === "bookings" || e.key === "selection")
    }
    /// A published list took over a Strg+A: it runs on that list, or waits again for a newer one
    /// still on its way (AppModel+Selection.swift › runPendingSelectAll).
    function resumeSelectAll() {
        if (!selectAllOnPublished) return
        selectAllOnPublished = false
        if (isReloadingList()) selectAllAfterReload = true
        else selectAllShownBookings()
    }
    /// Bearbeiten › Alles auswählen (Strg+A) in the booking list: every booking matching the
    /// filter, not only the loaded pages (#1696). The rest loads in the background first,
    /// so count, sum and every action on the selection cover all of them.
    function selectAllBookings() {
        if (sidebarSelection === "documents") return
        // a range or row target still waiting must not replace the selection when it arrives
        if (listSource) listSource.selectionStarted()
        // the previous list may still show while the new one loads: never select its rows,
        // select the new one's as soon as it is published
        if (isReloadingList()) { selectAllAfterReload = true; return }
        selectAllShownBookings()
    }
    /// Strg+A on the list as published now (`resumeSelectAll` calls it for a Strg+A that waited for it).
    function selectAllShownBookings() {
        if (hasMoreBookings) {
            if (isSelectingAllBookings) return
            isSelectingAllBookings = true
            const started = appendBookings(remainingBookingCount, err => {
                // superseded by a newer selection or a reload
                if (!isSelectingAllBookings) return
                isSelectingAllBookings = false
                // a reload started meanwhile owns the list: never select the old rows, wait for
                // the new list like a Strg+A pressed during the reload
                if (isReloadingList()) { selectAllAfterReload = true; return }
                // never a partial selection: the user would act on only some bookings
                if (err) {
                    errorTitle = qsTr("Nicht alle Buchungen konnten ausgewählt werden")
                    errorRetry = () => selectAllBookings()
                    errorMessage = parseCoreError(err).message
                } else {
                    selectLoadedBookings()
                }
            })
            if (!started) isSelectingAllBookings = false
            return
        }
        selectLoadedBookings()
    }
    function selectLoadedBookings() {
        // a checked row kept in place no longer matches the filter (#1696)
        const outside = lingeringRowOutsideFilterID
        const list = bookings.filter(b => b.id !== outside)
        if (!list.length) {
            // only the lingering row is left: nothing matches, so nothing is selected
            if (outside !== null) selectedBookingID = null
            return
        }
        const ids = {}
        for (const b of list) ids[b.id] = true
        selectedBookingIDs = ids
        if (selectedBookingID === null || !ids[selectedBookingID]) selectedBookingID = list[0].id
    }
    /// Another account, group, category or period: a multiple selection made in the previous
    /// list ends (like a folder change in the file manager). Kept, it would cover only the rows
    /// of the new list's first page that happen to be in both (#1696).
    /// `keepPendingSelectAll`: a scope, status or search change narrows the same view, so a Strg+A
    /// pressed before selects the new list once it is published (AppModel+Selection.swift ›
    /// dropMultiSelection(keepingPendingSelectAll:)).
    function dropMultiSelection(keepPendingSelectAll) {
        const pending = !!keepPendingSelectAll && (isSelectingAllBookings || selectAllAfterReload)
        isSelectingAllBookings = false
        selectAllAfterReload = false
        if (isMultiSelection) {
            const ids = {}
            if (selectedBookingID !== null) ids[selectedBookingID] = true
            selectedBookingIDs = ids
        }
        // set after the selection change: its handler clears a pending Strg+A
        if (pending) selectAllAfterReload = true
    }
    /// Rows per Bild↑/Bild↓ step in the booking list (AppModel+Selection.swift, #1561).
    readonly property int keyboardPageStep: 10
    /// `delta` may be ±Infinity (Pos1/Ende); nothing selected counts as just above the first row.
    /// Moves in the order shown (AppModel+Selection.swift › moveSelection, visibleBookings):
    /// „Neue Umsätze“ groups by account and leaves checked bookings out.
    function moveSelection(delta) {
        if (listSource) {
            listSource.selectionStarted()
            const n = listSource.neighbor(selectedBookingID, delta)
            if (n !== null) { const ids = {}; ids[n] = true; selectedBookingIDs = ids; selectedBookingID = n }
            return
        }
        const list = sidebarSelection === "newBookings" ? [].concat(...newBookingSections().map(s => s.bookings)) : bookings
        if (!list.length) return
        const i = list.findIndex(b => b.id === selectedBookingID)
        const j = Math.max(0, Math.min(list.length - 1, i + delta))
        // a plain move replaces a multiple selection (also at the ends of the list)
        const ids = {}
        ids[list[j].id] = true
        selectedBookingIDs = ids
        selectedBookingID = list[j].id
    }
    /// Select the booking and put the cursor into its note field in the inspector.
    function editNote(b) {
        if (!b) return
        showInspector = true
        selectedBookingID = b.id
        pendingNoteFocus = b.id
    }
    /// Jump to `day` in the booking stream: that day, or the nearest earlier
    /// day with bookings (the balance of a quiet day comes from there).
    function jumpToDay(day) {
        if (listSource) { scrollToDay(day); return }
        const scroll = () => {
            const target = dayGroups.find(g => g.date <= day) || dayGroups[dayGroups.length - 1]
            if (target) scrollToDay(target.date)
        }
        // the list loads off the GUI thread: scroll once it reaches back to that day
        if (!loadBookingsThrough(day, scroll)) scroll()
    }
    /// Raises the list limit so the list reaches back to `day`; true when it reloads
    /// (`then` runs once the longer list is there).
    function loadBookingsThrough(day, then) {
        if (!isUnlocked || !page || bookings.length >= page.total_count) return false
        if (dayGroups.length && day >= dayGroups[dayGroups.length - 1].date) return false
        const f = currentFilter()
        if (f.date_from === null || f.date_from < day) f.date_from = day
        const newer = run(() => core("count_transactions", { filter: f }))
        if (newer === undefined) return false
        listLimit = Math.max(listLimit, newer + 200)
        reloadBookings(then)
        return true
    }
    function setChecked(on, b) {
        run(() => core("set_transaction_checked", { transaction_id: b.id, checked: on }))
        // With "Neu" / "Geprüft" or in „Neue Umsätze“ the booking leaves the list: keep it in the
        // inspector, and a just checked row in place until the selection moves (#470).
        if ((statusFilter !== "all" || sidebarSelection === "newBookings") && selectedBookingID === b.id) {
            keepSticky(b)
            lingeringBookingID = on ? b.id : null
        }
        // refreshAfterEdit: the sidebar sums and „Ohne Kategorie“ follow the status filter
        reloadBookings(); reloadAccounts(); reloadCategories()
    }
    /// The Buchung menu entry: nothing to do without new bookings, and not in
    /// Belege (there the list would silently mean every account).
    readonly property bool canMarkAllChecked: isUnlocked && newCount > 0 && sidebarSelection !== "documents"
    /// "Alle Buchungen als gelesen markieren": everything new in the list as filtered now, or –
    /// with `accountIDs`, from a sidebar entry – in those accounts regardless of
    /// period, search and scope. One SQL update off the GUI thread.
    function markAllChecked(accountIDs, quietWhenEmpty) {
        if (!isUnlocked) return
        if (!accountIDs && sidebarSelection === "documents") return
        if (accountIDs && !accountIDs.length) return
        const f = accountIDs
            ? { account_ids: accountIDs, include_subcategories: false, uncategorized_only: false,
                direction: "All", scope: "All" }
            : currentFilter()
        f.checked = false; f.limit = 0; f.offset = 0; f.whole_days = false
        const demo = demoActive
        coreAsync("set_checked_for_filter", { filter: f, checked: true }, ids => {
            if (!isUnlocked || demoActive !== demo) return
            if (!ids.length) {
                if (!quietWhenEmpty) toast = qsTr("Keine neuen Umsätze")
                return
            }
            UndoManager.register(qsTr("Alle Buchungen als gelesen markieren"), () => setCheckedIds(ids, false))
            toast = qsTr("%1 Umsätze als gelesen markiert").arg(ids.length)
            // the selected booking leaves a "Neu" list: keep it in the inspector (like setChecked)
            const b = selectedBooking
            // written off the GUI thread, outside `run()`: read it again here
            if (statusFilter !== "all" && b && ids.indexOf(b.id) >= 0) { keepSticky(b); refreshHeldBookings() }
            reloadBookings(); reloadAccounts(); reloadCategories()
        })
    }
    /// AppModel+Editing.swift setChecked(_:to:): undo / redo of markAllChecked for exactly the bookings it changed.
    function setCheckedIds(ids, checked) {
        if (!run(() => { core("set_checked_for_ids", { ids: ids, checked: checked }); return true })) return
        UndoManager.register(qsTr("Alle Buchungen als gelesen markieren"), () => setCheckedIds(ids, !checked))
        reloadBookings(); reloadAccounts(); reloadCategories()
    }
    function setCategory(b, categoryID) { setCategoryFor([b], categoryID) }
    function updateNote(b, note) {
        run(() => core("update_transaction_note", { transaction_id: b.id, note: note }))
        reloadBookings()
    }
    function updateText(b, counterparty, purpose) {
        run(() => core("update_transaction_text", { transaction_id: b.id, counterparty: counterparty, purpose: purpose }))
        reloadBookings()
    }
    function setSalaryFlag(b, flag) {
        run(() => core("set_booking_salary_flag", { booking_id: b.id, flag: flag }))
        // keep the edited booking selected even if it leaves the period
        if (selectedBookingID === b.id) keepSticky(b)
        // „Seit Gehalt“ derives the period from the new cycle: everything that depends on it loads after it
        if (period === "sinceSalary") { reloadSelection(true, true); return }
        refreshSalaryCycle()
        reloadBookings()
    }
    /// `dates` (MM-DD) only for the interval "Custom".
    function markRecurring(b, interval, dates) {
        run(() => core("mark_booking_recurring", { booking_id: b.id, interval: interval, custom_dates: dates || [] }))
        refreshRecurring(); reloadBookings()
    }
    /// Back to automatic detection (also shows a hidden series again).
    function resetRecurring(seriesKey) { run(() => core("reset_recurring", { series_key: seriesKey })); refreshRecurring(); reloadBookings() }
    function ignoreRecurring(s) { run(() => core("ignore_recurring", { series_key: s.series_key })); refreshRecurring(); reloadBookings() }
    /// [CategoryNode].node(_:) – depth-first lookup.
    function categoryNode(id, nodes) {
        for (const n of (nodes || categoryTree)) {
            if (n.category.id === id) return n
            if (n.children) { const hit = categoryNode(id, n.children); if (hit) return hit }
        }
        return null
    }
    /// Selected bookings beyond the loaded rows (a range over unloaded pages), read by id from the
    /// list model (`listSource.requestBookings`); dropped when the list reloads (an edit).
    property var selectionExtra: ({})
    /// Every selected booking known so far: the loaded rows, the sticky one and `selectionExtra`.
    readonly property var selectedBookings: {
        const byId = {}
        for (const b of bookings) if (selectedBookingIDs[b.id]) byId[b.id] = b
        for (const k in freshBookings) if (selectedBookingIDs[k]) byId[k] = freshBookings[k]
        for (const k in selectionExtra) if (selectedBookingIDs[k] && !byId[k]) byId[k] = selectionExtra[k]
        return Object.keys(byId).map(k => byId[k])
    }
    readonly property int selectedCount: Object.keys(selectedBookingIDs).length
    /// All selected bookings are read: sums, category and tags cover the whole selection.
    readonly property bool selectionComplete: selectedBookings.length >= selectedCount
    onBookingsChanged: { selectionExtra = ({}); Qt.callLater(requestSelectionBookings) }
    /// Reads the selected bookings that no loaded row holds (once per change of the selection).
    function requestSelectionBookings() {
        if (!listSource || !listSource.requestBookings || selectedCount < 2) {
            if (Object.keys(selectionExtra).length) selectionExtra = ({})
            return
        }
        const have = {}
        for (const b of selectedBookings) have[b.id] = true
        const missing = Object.keys(selectedBookingIDs).filter(k => !have[k]).map(Number)
        if (missing.length) listSource.requestBookings(missing)
    }
    /// { booking id: BookingKpiShare } of the selected bookings: what each adds to the income and
    /// expense tiles, by the core's classification (ADR 0003). Read off the GUI thread for the
    /// selection card; empty until the answer is in and for a selection that no longer exists.
    property var selectionKpi: ({})
    property int selectionKpiRequest: 0
    onSelectedBookingsChanged: Qt.callLater(requestSelectionKpi)
    function requestSelectionKpi() {
        const request = ++selectionKpiRequest, gen = vaultGeneration
        selectionKpi = ({})
        if (!isMultiSelection) return
        coreAsync("booking_kpi_shares", { ids: selectedBookings.map(b => b.id) }, shares => {
            if (request !== selectionKpiRequest || gen !== vaultGeneration) return
            const k = {}
            for (const s of shares) k[s.booking_id] = s
            selectionKpi = k
        }, () => {})
    }
    /// A read that failed is tried again a few times; the selection stays incomplete meanwhile
    /// (`selectionComplete`), so nothing acts on a part of it.
    property int selectionReadAttempts: 0
    property Timer selectionReadTimer: Timer { interval: 600; onTriggered: model.requestSelectionBookings() }
    function addSelectionBookings(r) {
        if (r.failed) {
            if (selectionReadAttempts < 3) { selectionReadAttempts++; selectionReadTimer.restart() }
            else toast = qsTr("Die Auswahl konnte nicht vollständig gelesen werden.")
        }
        const list = r.bookings
        const x = Object.assign({}, selectionExtra)
        for (const b of list) if (selectedBookingIDs[b.id]) x[b.id] = b
        selectionExtra = x
    }
    readonly property bool isMultiSelection: Object.keys(selectedBookingIDs).length > 1
    readonly property var flowLabels: ({ Consumption: qsTr("Konsum"), Income: qsTr("Einnahme"), Investment: qsTr("Investment"),
                                         Transfer: qsTr("Umbuchung"), Loan: qsTr("Darlehen") })
    readonly property var intervalLabels: ({ Monthly: qsTr("Monatlich"), Quarterly: qsTr("Vierteljährlich"), HalfYearly: qsTr("Halbjährlich"),
                                             Yearly: qsTr("Jährlich"), Custom: qsTr("Individuell") })

    // MARK: - Settings (vault/settings.rs)
    property var settings: []
    function reloadSettings() { run(() => { settings = core("list_settings"); fintsProductIDSource = core("fints_product_id_source")
                                            netRefundsInStats = core("net_refunds_in_stats")
                                            merchantRecognitionEnabled = core("merchant_recognition_enabled") }) }
    property string fintsProductIDSource: ""
    function settingEntry(key) { return settings.find(e => e.key === key) || null }
    function saveSetting(key, value) { run(() => core("set_setting", { key: key, value: value })); reloadSettings() }
    /// Erstattungen mit der Ursprungsbuchung verrechnen (#714, refunds/offsets.rs): off by default.
    property bool netRefundsInStats: false
    function setNetRefundsInStats(on) {
        if (!run(() => { core("set_net_refunds_in_stats", { on: on }); return true })) return
        netRefundsInStats = on
        reloadStatistics()
    }
    /// Every sum that leaves linked refunds out: sidebar category totals, budgets, the list's
    /// KPI tiles, cash flow and category history (reloadBookings), the investment dashboard.
    function reloadStatistics() { reloadCategories(); reloadBookings(); reloadPlanning(); reloadDashboard() }

    // MARK: - Bank catalog
    readonly property var bankCatalog: core("bank_catalog")
    function descriptor(kind) { return bankCatalog.find(d => d.kind === kind) || null }
    function isMagicDemoLogin(login) { return (login || "").trim().toLowerCase() === "demo" }
    /// Settings a connector still needs (`AppModel.missingSettings(for:)`).
    function missingSettings(c) {
        if (isMagicDemoLogin(c.login_name)) return []
        const d = descriptor(c.connector)
        if (!d) return []
        if (c.connector === "PayPal") {
            // this login's own credentials, else the default ones (#1846), as the core reads them
            const creds = payPalCredentials(c.id)
            const has = key => (creds[key] || "").trim() !== ""
            if (payPalSignatureKeys.some(has)) return payPalSignatureKeys.filter(k => !has(k))
            return userRequiredKeys(d.required_settings).filter(key => payPalCredentialKeys.indexOf(key) >= 0
                ? !has(key) : !(settingEntry(key) && settingEntry(key).has_value))
        }
        return userRequiredKeys(d.required_settings).filter(key => { const e = settingEntry(key); return !(e && e.has_value) })
    }
    /// REST app and API signature of PayPal: stored per login (`<key>.conn.<id>`, #1846), the
    /// global keys are the default for logins without their own. Signature first: the core prefers
    /// it, so a write cut short never leaves a REST app alone in a set meant for the signature.
    readonly property var payPalCredentialKeys: payPalSignatureKeys.concat(["paypal.client_id", "paypal.client_secret"])
    function payPalOwnKey(key, connectionId) { return key + ".conn." + connectionId }
    /// The PayPal credentials a login fetches with: its own set if it has one, else the default
    /// set (same rule as the core's `paypal_logins::overlay`).
    function payPalCredentials(connectionId) {
        const own = {}
        for (const k of payPalCredentialKeys) own[k] = revealSetting(payPalOwnKey(k, connectionId))
        if (payPalCredentialKeys.some(k => own[k].trim() !== "")) return own
        const shared = {}
        for (const k of payPalCredentialKeys) { const e = settingEntry(k); shared[k] = e && e.has_value ? revealSetting(k) : "" }
        return shared
    }
    /// Before the default credentials change for a new PayPal login: every PayPal login still
    /// fetching with the default keeps it as its own set, so the new one does not move it.
    /// False when a copy failed: that login is left on the default (no partial own set, which
    /// would replace it) and the default must not change.
    function keepPayPalCredentialsOfExistingLogins() {
        for (const c of connections) {
            if (c.connector !== "PayPal") continue
            const ownSet = payPalCredentialKeys.some(k => revealSetting(payPalOwnKey(k, c.id)).trim() !== "")
            if (!ownSet && !savePayPalCredentials(payPalCredentials(c.id), c.id)) return false
        }
        return true
    }
    /// Stores the login's own PayPal credentials (all of them, so the set is complete); the
    /// default and the other logins stay as they are. False when a write failed (the error is
    /// shown): the login's previous own set is written back, so no partial set hides the default.
    function savePayPalCredentials(values, connectionId) {
        const write = (k, v) => !!run(() => { core("set_setting", { key: payPalOwnKey(k, connectionId), value: v }); return true })
        const previous = {}
        for (const k of payPalCredentialKeys) previous[k] = revealSetting(payPalOwnKey(k, connectionId))
        const written = []
        const ok = payPalCredentialKeys.every(k => write(k, (values[k] || "").trim()) && written.push(k))
        // Each write commits on its own: only what was written goes back, backwards and up to a
        // failure, so what remains is always a prefix in signature-first order (missingSettings
        // asks for the rest), never a REST app without the signature written before it.
        if (!ok) written.reverse().every(k => write(k, previous[k]))
        reloadSettings()
        return ok
    }
    /// PayPal via API signature (classic NVP API, #752): all three are required.
    readonly property var payPalSignatureKeys: ["paypal.api_username", "paypal.api_password", "paypal.api_signature"]
    /// One of the API signature fields is filled in: PayPal is set up that way, not via a REST app.
    function payPalUsesSignature() { return payPalSignatureKeys.some(k => { const e = settingEntry(k); return !!e && e.has_value }) }
    /// The API signature fields still empty (none: complete).
    function missingPayPalSignatureKeys() { return payPalSignatureKeys.filter(k => { const e = settingEntry(k); return !(e && e.has_value) }) }
    /// A setting to enter masked: the core's flag, else guessed from the key (not loaded yet).
    function isSecretSetting(key, entry) {
        return entry ? entry.is_secret : (key.indexOf("secret") >= 0 || key.endsWith("password") || key.endsWith("signature"))
    }
    /// Settings the core lists as required that are only an optional override for the user.
    /// A custom FinTS product ID is one: GiroCrab ships its own, and a value entered once is a
    /// global setting that covers every bank (AppModel+Connections.swift, #842/#865).
    readonly property var optionalSettingKeys: ["fints.product_id"]
    /// The ONLY place that turns `required_settings` into what the user must provide.
    /// Add-bank sheet, setup and the sidebar use it.
    function userRequiredKeys(requiredSettings) { return (requiredSettings || []).filter(k => optionalSettingKeys.indexOf(k) < 0) }
    /// The core's `MissingSetting` (parsed error) for a key that is only an optional override.
    function isMissingProductID(e) {
        if (e.kind !== "MissingSetting") return false
        const m = /key: "([^"]+)"/.exec(e.debug || "")
        return !!m && optionalSettingKeys.indexOf(m[1]) >= 0
    }
    /// The core could not resolve a FinTS registration (no embedded ID and no own one).
    /// Never a setup form: with an embedded ID the mode returns to `builtin` and the caller
    /// retries once; otherwise the user is offered the own-ID alternative in an alert.
    /// Returns true when a retry should follow.
    function recoverFromMissingProductID() {
        if (!fintsBuiltinAvailable || fintsProductIDMode === "builtin") return false
        // only a stored switch is worth a retry; a failed write stays visible as the error (null)
        try { core("set_fints_product_id_mode", { mode: "builtin" }) }
        catch (e) { errorMessage = e.message; return null }
        reloadSettings()
        reloadProductIDState()
        return true
    }
    function connectionStatus(id) { return run(() => core("connection_status", { connection_id: id })) || null }
    function exportConnectionCapabilities(id) { return run(() => core("export_connection_capabilities", { connection_id: id })) || null }
    /// Amex / Amazon Visa / FNZ / Quirion / Schwäbisch Hall / EquatePlus / Amazon orders: embedded web-portal login.
    function usesPortal(c) { return usesPortalLogin(c) }   // MARK: Web logins

    // MARK: - Adding banks
    /// AppModel.swift › newLoginHistory: period of the first fetch chosen in "Bank hinzufügen"
    /// (#1043), as `sync.days_back` stores it; null = the setting, which the core marks a new
    /// login with anyway.
    property var newLoginHistory: null
    /// Adds a login at any FinTS 3.0 bank once the banking policy is fresh and allows it.
    function addFinTsConnection(name, blz, url, login, tanMedium) {
        // taken now: adding may wait for the policy, after the assistant closed
        const history = newLoginHistory
        withFreshBankingPolicy(() => {
            if (!isMagicDemoLogin(login) && !bankingAllowsAdding(bankingGateForKey("fints:" + (blz || "").trim()))) return
            addFinTsConnectionChecked(name, blz, url, login, tanMedium, history)
        })
    }
    function addConnection(kind, login) {
        const history = newLoginHistory
        withFreshBankingPolicy(() => {
            if (!isMagicDemoLogin(login) && !bankingAllowsAdding(bankingGateForNew(kind))) return
            addConnectionChecked(kind, login, history)
        })
    }
    function addEnableBankingConnection(aspsp, country, name, label) {
        const history = newLoginHistory
        withFreshBankingPolicy(() => {
            if (!isMagicDemoLogin(label) && !bankingAllowsAdding(bankingGateForNew("EnableBanking"))) return
            addEnableBankingConnectionChecked(aspsp, country, name, label, history)
        })
    }
    function addFinTsConnectionChecked(name, blz, url, login, tanMedium, history) {
        if (demoActive && hasOwnVault) useVault(false)
        const id = run(() => core("add_fints_connection", { blz: blz, url: url, display_name: name, login_name: login, tan_medium: tanMedium || "" }))
        afterAddWithHistory(id, history)
    }
    function addConnectionChecked(kind, login, history) {
        if (demoActive && hasOwnVault) useVault(false)
        const id = run(() => core("add_bank_connection", { connector: kind, display_name: "", login_name: login }))
        afterAddWithHistory(id, history)
    }
    function addEnableBankingConnectionChecked(aspsp, country, name, label, history) {
        if (demoActive && hasOwnVault) useVault(false)
        const id = run(() => core("add_enable_banking_connection", { aspsp: aspsp, country: country, display_name: name, login_name: label }))
        afterAddWithHistory(id, history)
    }
    /// The login `id` exists once added: a period that could not be stored shows its error
    /// (the core's default mark stays), the add still finishes so it is not added twice.
    function afterAddWithHistory(id, history) {
        if (id !== null && id !== undefined) run(() => { requestNewLoginHistory(history, id); return true })
        afterAdd(id)
    }
    /// AppModelTypes.swift › HistoryRange(setting:) / .setting: `max` or days, as the core's JSON.
    function historyRange(setting) { return setting === "max" ? "Maximum" : { Days: { days: parseInt(setting) || 90 } } }
    function historySetting(range) { return !range ? "" : range === "Maximum" ? "max" : String(range.Days.days) }
    /// HistoryRange.pickerOptions: the periods the pickers offer, shortest first.
    readonly property var historyOptions: [{ id: "90", title: qsTr("90 Tage") }, { id: "365", title: qsTr("1 Jahr") },
                                           { id: "730", title: qsTr("2 Jahre") }, { id: "max", title: qsTr("Maximum") }]
    /// historyOptions; a value set elsewhere (e.g. synced from another device) stays selectable.
    function historyOptionsWith(current) {
        return !current || historyOptions.some(o => o.id === current) ? historyOptions
            : historyOptions.concat([{ id: current, title: qsTr("%1 Tage").arg(parseInt(current) || 90) }])
    }
    /// AppModel+Connections.swift › requestNewLoginHistory: marks the just added login `id` for a
    /// full first fetch of the period chosen in "Bank hinzufügen" (#1043); null leaves the default
    /// the core marked it with. Throws like `core`.
    function requestNewLoginHistory(setting, id) {
        if (setting === null || setting === undefined) return
        core("request_full_history", { connection_id: id, range: historyRange(setting) })
    }
    /// Period of the full fetch pending for login `id` (`max` or days; "" = none, #1043).
    function pendingFullHistory(id) { return historySetting(coreOrNull("pending_full_history", { connection_id: id })) }
    /// Marks login `id` for a full fetch of `setting` at its next sync the user starts, or calls a
    /// pending one off (""). False when it was not stored (the error is shown).
    function setFullHistory(id, setting) {
        try {
            if (setting === "") core("cancel_full_history", { connection_id: id })
            else core("request_full_history", { connection_id: id, range: historyRange(setting) })
            return true
        } catch (e) {
            errorMessage = e.message
            return false
        }
    }
    /// Fixed catalog entry "Demo-Bank (Test & Vorschau)".
    function addDemoBank() { addFinTsConnection("Demo-Bank", "99999999", "https://demo.invalid/fints", "demo") }
    function afterAdd(id) {
        reloadSettings()
        reloadAccounts(() => {
            const conn = connections.find(c => c.id === id)
            if (conn) { toast = qsTr("%1 hinzugefügt").arg(conn.display_name); requestSync(conn) }
        })
    }
    function removeConnection(id) {
        // Its browser session goes too: cookies in the profile and in the vault (MARK: Web logins)
        if (webLoginConnection && webLoginConnection.id === id) webLoginConnection = null
        if ((connections.find(c => c.id === id) || {}).connector === "TradeRepublic") clearTradeRepublicWebData(false, id)
        forgetWebCookies(id)
        run(() => core("delete_bank_connection", { connection_id: id })); reloadAll()
    }
    /// comdirect: switch the login between FinTS and comdirect's own API (keeps accounts, categories, notes).
    function switchComdirectAccess(id) {
        // a fetch still running the old way could clear the full fetch the switch asks for (#3252)
        if (syncingConnectionID !== null) { errorMessage = qsTr("Während eines Abrufs lässt sich der Abrufweg nicht umstellen."); return false }
        run(() => core("switch_comdirect_access", { connection_id: id })); reloadAll()
        return true
    }
    function updateConnection(id, name, login) { run(() => core("update_bank_connection", { connection_id: id, display_name: name, login_name: login })); reloadAccounts() }
    /// False when the vault did not take it (`errorMessage` says why).
    function setConnectionPin(id, pin) { return run(() => { core("set_connection_pin", { connection_id: id, pin: pin }); return true }) === true }
    /// Enable Banking application of one login (#824): its own, else the default one.
    function connectionEnableBankingApp(id) { try { return core("connection_enable_banking_app", { connection_id: id }) || null } catch (e) { return null } }
    function connectionEnableBankingKey(id) { try { return core("connection_enable_banking_key", { connection_id: id }) || "" } catch (e) { return "" } }
    /// Stores the application of this login only; the default and all other logins keep theirs.
    function setConnectionEnableBankingApp(id, applicationID, pem) {
        const changed = run(() => core("set_connection_enable_banking_app", { connection_id: id, application_id: applicationID, private_key_pem: pem }))
        if (changed) toast = qsTr("Anwendung für diesen Bankzugang gespeichert. Beim nächsten Abruf ist eine neue Zustimmung nötig.")
        refreshSelectedAccountEligibility()   // a card's route may have changed (#3116)
    }

    // MARK: - Sync (AppModel.swift › requestSync … finishSync)
    property var syncingConnectionID: null
    /// The bank dialog in progress (session handle of src/sessions.rs).
    property var activeSession: null
    /// { connection, challenge, waiting, busy, error, canSkipOrder, polling, expiresAt, retryUntil, retrying }
    /// canSkipOrder: the TAN is for one order of the fetch, not the login: „TAN auslassen“
    /// leaves that order out and the rest is stored (#1827, step.fetching).
    /// polling: a poll of this question is in flight (fetch only): core may move on to the
    /// next order, so „TAN auslassen“ would hit that one and not the one on screen.
    property var activeChallenge: null
    property var pendingLogin: null          // BankConnection asking for the PIN
    property var setupRequest: null          // { connection, keys }
    property var advanziaStatementRequest: null
    /// „Aktualisieren“ of an Advanzia card (#3116): { connection, account } while its portal is open;
    /// AdvanziaWebLoginFlow imports only when Advanzia reports the card saved for this login.
    property var advanziaRefreshRequest: null
    onWebLoginConnectionChanged: {
        if (!webLoginConnection || (advanziaStatementRequest && advanziaStatementRequest.connection !== webLoginConnection.id))
            advanziaStatementRequest = null
        if (!webLoginConnection || (advanziaRefreshRequest && advanziaRefreshRequest.connection !== webLoginConnection.id))
            advanziaRefreshRequest = null
        if (!webLoginConnection || (postboxRequest && postboxRequest.connection !== webLoginConnection.id))
            postboxRequest = null
    }
    /// „Aus dem Postfach abrufen“ (PostboxDownloadSheet, #2379): { connection, url, identity }
    /// while the login's online banking is open in WebLoginSheet (PostboxWebLoginFlow).
    property var postboxRequest: null
    /// Imports started from the Postfach (each its own loadOffMain channel).
    property int postboxImports: 0
    property var webLoginConnection: null    // portal login (QtWebEngine)
    /// The running sync was started by the schedule (AutoSync.qml): no login prompts, no error dialogs.
    property var quietSyncConnectionID: null
    property var syncQueue: []
    property int syncBatchTotal: 0
    property var syncBatchSkipped: []
    property int syncGeneration: 0
    readonly property var syncBatchProgress: syncBatchTotal > 1 ? { current: syncBatchTotal - syncQueue.length, total: syncBatchTotal } : null
    readonly property bool canSkipInSyncBatch: syncQueue.length > 0
    property Timer pollTimer: Timer { property var connection; onTriggered: model.pollSession(connection) }
    /// session_poll calls not answered yet: a step that arrives meanwhile (the answer to a TAN)
    /// keeps `polling` set, so „TAN auslassen“ stays off until the poll has settled.
    property int sessionPollsInFlight: 0

    /// `selectedAccountID` (#3116): „Aktualisieren“ of the selected account, strictly that account.
    function requestSync(connection, selectedAccountID) {
        const strictFor = selectedAccountID === undefined ? null : selectedAccountID
        const generation = vaultGeneration
        withFreshBankingPolicy(() => {
            // the selection, the vault or a sync may have changed while the policy was checked
            if (strictFor !== null) {
                const sel = selectedAccountForSync
                if (vaultGeneration !== generation || !sel || sel.id !== strictFor || sel.connection_id !== connection.id) return
            }
            const gate = bankingGate(connection)
            if (gate) {
                statementsAccountID = null
                postboxConnectionID = null
                if (syncBatchTotal > 1 && !gate.all) {
                    syncBatchSkipped = syncBatchSkipped.concat([qsTr("%1 (Sicherheitssperre)").arg(connection.display_name)])
                    syncNextInQueue()
                } else {
                    resetSyncBatch()
                    showBankingGate(gate)
                }
                return
            }
            if (strictFor !== null) {
                statementsAccountID = null
                postboxConnectionID = null
                syncAccountID = null
                // a real Advanzia card: its portal login, checked against the saved card
                if (connection.connector === "Advanzia" && usesPortalLogin(connection)) {
                    advanziaStatementRequest = null
                    advanziaRefreshRequest = { connection: connection.id, account: strictFor }
                    webLoginConnection = connection
                    return
                }
                syncAccountID = strictFor
                strictAccountSyncConnectionID = connection.id
            }
            requestSyncChecked(connection)
        })
    }
    function requestSyncChecked(connection) {
        // Finpension: no sync, the export file is imported from the connection's sheet.
        if (usesFileImport(connection)) {
            resetSyncBatch()
            toast = qsTr("%1: Bitte den Export in den Einstellungen der Verbindung importieren.").arg(connection.display_name)
            return
        }
        // a strict account sync never opens a login-wide browser login
        const strict = strictAccountSyncConnectionID === connection.id
        if (usesPortal(connection)) { if (strict) refuseScopedSync(); else webLoginConnection = connection; return }
        const magicDemo = isMagicDemoLogin(connection.login_name)
        if (!isDemo && !magicDemo && connection.connector === "TradeRepublic") {
            const st = connectionStatus(connection.id)
            if (!(st && st.has_session)) { if (strict) refuseScopedSync(); else webLoginConnection = connection; return }
        }
        if (!isDemo) {
            const st = connectionStatus(connection.id)
            const missing = missingSettings(connection)
            if (st && (st.has_pin || (["TradeRepublic", "Kontist"].indexOf(connection.connector) >= 0 && st.has_session)) && missing.length === 0) {
                startSync(connection, ""); return
            }
            if (missing.length) { setupRequest = { connection: connection, keys: missing }; return }
        }
        const d = descriptor(connection.connector)
        const needsSecret = !(d && d.secret_label.startsWith("("))
        if (isDemo || !needsSecret) startSync(connection, isDemo ? "demo" : "")
        else pendingLogin = connection
    }
    /// AppModel+Sync.swift › requestSyncAccount (#1124): "<Konto> abrufen" fetches only this
    /// account of its login; login prompts and retries of this sync keep to it. Cleared once the
    /// sync of its login finished, was cancelled or skipped.
    property var syncAccountID: null
    /// The one account the running sync fetches (null: all accounts of the login).
    property var syncingAccountID: null
    function supportsAccountSync(connection) {
        return !usesPortal(connection) && !usesFileImport(connection) && connection.connector !== "Advanzia"
    }
    /// `accountID` when it is an account of exactly this login, never in a scheduled sync.
    function ownAccount(accountID, connection) {
        if (accountID === null || quietSyncConnectionID === connection.id) return null
        const a = accountsByID[accountID]
        return a && a.connection_id === connection.id ? accountID : null
    }
    function requestSyncAccount(account) {
        if (syncingConnectionID !== null || account.archived_unix !== null || account.connection_id === null) return
        const c = connections.find(x => x.id === account.connection_id)
        if (!c) return
        strictAccountSyncConnectionID = null
        syncAccountID = supportsAccountSync(c) ? account.id : null
        requestSync(c)
    }
    /// AppModel+Sync.swift › strictAccountSyncConnectionID (#3116): the login whose pending
    /// `syncAccountID` must be fetched on its own, without falling back to the whole login.
    /// Any other change of `syncAccountID` ends it.
    property var strictAccountSyncConnectionID: null
    onSyncAccountIDChanged: strictAccountSyncConnectionID = null
    /// The selected account when `account_has_scoped_sync` said yes (checked off the GUI
    /// thread, refreshSelectedAccountEligibility); menu, palette and header only read it.
    property var eligibleSelectedSyncAccountID: null
    property int eligibilityGeneration: 0
    /// selectedAccountForSync: the account „Aktualisieren“ fetches now, or null.
    readonly property var selectedAccountForSync: {
        const a = selectedAccount
        if (!a || !isUnlocked || eligibleSelectedSyncAccountID !== a.id || a.archived_unix !== null || a.access_revoked
            || syncingConnectionID !== null || syncBatchTotal > 0 || bankingPolicyChecking || pendingLogin !== null
            || setupRequest !== null || webLoginConnection !== null || activeChallenge !== null || transferBusy) return null
        const c = connections.find(x => x.id === a.connection_id)
        return c && !bankingGate(c) ? a : null
    }
    /// AppModel+Advanzia.swift › refreshableAdvanziaCard: the login's only account, an active
    /// credit card.
    function refreshableAdvanziaCard(accountID, connectionID, accounts) {
        const connected = (accounts || allAccounts).filter(a => a.connection_id === connectionID)
        if (connected.length !== 1) return false
        const card = connected[0]
        return card.id === accountID && card.kind === "CreditCard" && card.archived_unix === null && !card.access_revoked
    }
    /// refreshSelectedAccountEligibility: web-portal logins and the file import of Finpension
    /// fetch the whole login, Trade Republic needs a session, an Advanzia card needs the card
    /// saved for its login (`advanzia_has_saved_card`); the rest asks the core whether the
    /// account's bank reference allows a fetch of its own.
    function refreshSelectedAccountEligibility() {
        const gen = ++eligibilityGeneration
        eligibleSelectedSyncAccountID = null
        const a = selectedAccount
        if (!a || !isUnlocked || a.archived_unix !== null || a.access_revoked || a.connection_id === null) return
        const c = connections.find(x => x.id === a.connection_id)
        const live = !isDemo && c && !isMagicDemoLogin(c.login_name)
        if (!c || usesFileImport(c)) return
        const advanzia = live && c.connector === "Advanzia"
        if (advanzia ? !refreshableAdvanziaCard(a.id, c.id) : usesPortal(c)) return
        if (live && c.connector === "TradeRepublic") {
            const st = connectionStatus(c.id)
            if (!(st && st.has_session)) return
        }
        const vault = vaultGeneration
        const check = advanzia ? ["advanzia_has_saved_card", { connection_id: c.id }]
                               : ["account_has_scoped_sync", { account_id: a.id, connection_id: c.id }]
        coreAsync(check[0], check[1], allowed => {
            if (gen !== eligibilityGeneration || vault !== vaultGeneration || !selectedAccount || selectedAccount.id !== a.id) return
            if (allowed) eligibleSelectedSyncAccountID = a.id
        }, () => {})
    }
    onSelectedAccountChanged: Qt.callLater(refreshSelectedAccountEligibility)
    onVaultGenerationChanged: Qt.callLater(refreshSelectedAccountEligibility)
    function refuseScopedSync() {
        syncAccountID = null
        refreshSelectedAccountEligibility()
        if (syncBatchTotal <= 1) resetSyncBatch()
        errorMessage = qsTr("Für dieses Konto ist kein Einzelabruf möglich.")
    }
    /// „Aktualisieren“, Konten › „Ausgewähltes Konto abrufen“ (Strg+Umschalt+R) and the palette:
    /// the selected account only; `expectedAccountID` (palette) must still be the selection.
    function requestSelectedAccountSync(expectedAccountID) {
        const a = selectedAccountForSync
        if (!a || (expectedAccountID !== undefined && a.id !== expectedAccountID)) return
        const c = connections.find(x => x.id === a.connection_id)
        if (c) requestSync(c, a.id)
    }
    /// "Abrufen" of a login: all its accounts, also after an earlier "<Konto> abrufen" of it
    /// ended in an error.
    function requestFullSync(connection) {
        syncAccountID = null
        requestSync(connection)
    }
    /// SidebarView.swift › accountRow(syncing:) (#1572): its login syncs, and the sync is not
    /// limited to another of its accounts.
    function isSyncing(account) {
        return syncingConnectionID !== null && syncingConnectionID === account.connection_id
            && (syncingAccountID === null || syncingAccountID === account.id)
    }
    /// „Alle abrufen“: logins with the interval „Nie“ stay out (AppModel+Sync.swift, #1140).
    function requestSyncAll() {
        requestSyncBatch(connections.filter(c => !c.all_accounts_archived && AutoSync.supports(c) && AutoSync.schedule(c) !== AutoSync.never))
    }
    function requestSyncBatch(batch) {
        if (syncingConnectionID !== null || !batch.length) return
        refreshAssetPrices(false)
        withFreshBankingPolicy(() => {
            // a sync may have started while the policy was checked
            if (syncingConnectionID !== null) return
            // Logins the banking policy blocks are skipped and named at the end.
            const blocked = batch.filter(c => bankingGate(c) !== null)
            const allowed = batch.filter(c => bankingGate(c) === null)
            if (!allowed.length) {
                if (blocked.length) showBankingGate(bankingGate(blocked[0]))
                return
            }
            syncQueue = allowed.slice(1)
            syncAccountID = null
            syncBatchTotal = allowed.length
            syncBatchSkipped = blocked.map(c => qsTr("%1 (Sicherheitssperre)").arg(c.display_name))
            requestSyncChecked(allowed[0])
        })
    }
    function resetSyncBatch() { syncQueue = []; syncBatchTotal = 0; syncBatchSkipped = [] }
    function syncNextInQueue() {
        if (syncQueue.length) {
            const next = syncQueue[0]
            syncQueue = syncQueue.slice(1)
            requestSync(next)   // re-checks the banking policy for every login
            return
        }
        if (syncBatchSkipped.length) {
            const note = qsTr("Übersprungen: %1").arg(syncBatchSkipped.join(", "))
            toast = toast ? toast + " · " + note : note
        }
        resetSyncBatch()
    }
    function startSync(connection, secret) {
        const strict = quietSyncConnectionID !== connection.id && strictAccountSyncConnectionID === connection.id
        if (usesPortal(connection)) { if (strict) refuseScopedSync(); else webLoginConnection = connection; return }
        if (strict && ownAccount(syncAccountID, connection) === null) { refuseScopedSync(); return }
        // a manual sync never overwrites the running automatic session of another login
        if (quietSyncConnectionID !== null && quietSyncConnectionID !== connection.id) return
        // a manual sync of the same login while its automatic one runs: cancel that one, this one is not quiet
        if (quietSyncConnectionID === connection.id && syncingConnectionID === connection.id) {
            quietSyncConnectionID = null
            const oldSession = activeSession
            activeSession = null
            if (oldSession !== null) coreAsync("session_cancel", { session: oldSession }, null, () => {})
        }
        pendingLogin = null
        syncingConnectionID = connection.id
        const gen = ++syncGeneration
        // Statements only for an account of exactly this login: a stale value
        // would hand this login's PIN to another bank.
        if (statementsAccountID !== null && (!accountsByID[statementsAccountID] || accountsByID[statementsAccountID].connection_id !== connection.id)
            || quietSyncConnectionID === connection.id)
            statementsAccountID = null
        const statementsFor = statementsAccountID
        // "Postbox jetzt abrufen" (#838) only for exactly this login, never in an automatic sync
        if (postboxConnectionID !== connection.id || quietSyncConnectionID === connection.id) postboxConnectionID = null
        const postboxNow = postboxConnectionID !== null
        const quiet = quietSyncConnectionID === connection.id
        // kept when another login syncs first (e.g. a scheduled one)
        const accountOnly = ownAccount(syncAccountID, connection)
        syncingAccountID = statementsFor !== null ? statementsFor : accountOnly
        // Kept for the "GiroCrab-Registrierung" retry of a rejected product ID, so the
        // login is not asked again; finishSync takes it and clears it.
        const keepSecret = () => { failedSyncSecret = secret }
        const startSession = id => {
            activeSession = id
            coreAsync("session_start", { session: id }, step => {
                if (activeSession !== id || gen !== syncGeneration) return   // skipped / cancelled meanwhile
                // a TAN or skip answered meanwhile owns the sheet, unless the sync ended with Finished
                if (activeChallenge && activeChallenge.busy && !step.Finished) return
                handleStep(step, connection)
            }, err => { if (activeSession === id) { keepSecret(); finishSync(err, connection) } })
        }
        if (quiet) {
            // no new approval in the background (e.g. the comdirect Postbox, #838); prepared
            // off the GUI thread like the rest of the automatic fetch
            coreAsync("begin_quiet_sync", { connection_id: connection.id, secret: secret, demo: isDemo }, id => {
                if (gen !== syncGeneration) { coreAsync("session_cancel", { session: id }, null, () => {}); return }
                startSession(id)
            }, err => { if (gen === syncGeneration) finishSync(err, connection) })
            return
        }
        let id
        try {
            id = statementsFor !== null
                ? core("fetch_account_statements", { account_id: statementsFor, secret: secret, demo: isDemo })
                : postboxNow
                ? core("fetch_comdirect_postbox", { connection_id: connection.id, secret: secret, demo: isDemo })
                : strict && accountOnly !== null
                ? core("begin_strict_account_sync", { account_id: accountOnly, connection_id: connection.id, secret: secret, demo: isDemo })
                : accountOnly !== null
                ? core("begin_account_sync", { account_id: accountOnly, secret: secret, demo: isDemo })
                : core("begin_sync", { connection_id: connection.id, secret: secret, demo: isDemo })
        } catch (e) {
            keepSecret()
            finishSync(e.message, connection)
            return
        }
        startSession(id)
    }
    function handleStep(step, connection) {
        // A scheduled sync never asks for a login: the bank wants a new
        // consent, so stop quietly – the connection view shows it.
        if (quietSyncConnectionID === connection.id && (step.NeedsChallenge || step.StillWaiting)) {
            logSync(connection.id, "Cancelled", qsTr("Automatischer Abruf übersprungen: Die Bank verlangt eine neue Freigabe."), 0, "Automatic")
            quietSyncConnectionID = null
            const s = activeSession
            activeSession = null
            // The next login may be the same bank: go on only once this bank dialog has ended
            // (as skipCurrentSync); a newer sync meanwhile owns the state.
            const gen = ++syncGeneration
            const next = () => {
                if (gen !== syncGeneration) return
                syncingConnectionID = null
                syncNextInQueue()   // never leave a queued login waiting behind a skipped automatic fetch
            }
            if (s !== null) coreAsync("session_cancel", { session: s }, next, next)
            else next()
            return
        }
        if (step.NeedsChallenge || step.StillWaiting) {
            const c = (step.NeedsChallenge || step.StillWaiting).challenge
            const waiting = !!step.StillWaiting
            const previous = activeChallenge && activeChallenge.challenge
            // StillWaiting can update the message or move on to a new approval (#2660).
            const same = waiting && previous && previous.kind === c.kind && previous.title === c.title
                         && previous.method_name === c.method_name
            let expiresAt = null, retryUntil = null
            if (!step.fetching && c.kind === "DecoupledPush") {
                if (same && activeChallenge.expiresAt != null) expiresAt = activeChallenge.expiresAt
                else if (c.expires_in_seconds != null) expiresAt = Date.now() + c.expires_in_seconds * 1000
                // Without a bank deadline, limit only network retries to ten minutes from the first prompt.
                retryUntil = expiresAt != null ? expiresAt : same ? activeChallenge.retryUntil : Date.now() + 600000
            }
            activeChallenge = { connection: connection, challenge: c, waiting: waiting, busy: false, error: "",
                                canSkipOrder: step.fetching === true, polling: sessionPollsInFlight > 0,
                                expiresAt: expiresAt, retryUntil: retryUntil, retrying: false }
            if (waiting || c.kind === "DecoupledPush" || c.kind === "Progress") schedulePoll(connection, c.poll_interval_seconds)
        } else if (step.Finished) {
            const s = step.Finished.summary
            // what the bank would not give is no success (#1627)
            logSync(connection.id, s.warnings.length > 0 ? "Partial" : "Ok",
                    connection.connector === "TradeRepublic" ? syncLogMessage(s) : s.warnings.concat(s.hints).join(" / "),
                    s.transactions_imported, syncLogSource(connection.id))
            setHistoryIncomplete(connection.id, s.history_incomplete ? { remaining: s.history_remaining, total: s.history_total } : null)
            activeChallenge = null
            syncingConnectionID = null
            activeSession = null
            // a scheduled sync of another login leaves a pending "<Konto> abrufen" alone
            if (syncAccountID !== null && accountsByID[syncAccountID] && accountsByID[syncAccountID].connection_id === connection.id) syncAccountID = null
            if (statementsAccountID !== null) {
                const n = Math.max(0, accountDocuments(statementsAccountID).length - statementsCountBefore)
                statementsAccountID = null
                postboxConnectionID = null
                documentsVersion++
                toast = qsTr("%1: %2 neue Kontoauszüge").arg(connection.display_name).arg(n)
                // the core says when the bank offers none for the account (#2280)
                if (n === 0 && s.hints.length > 0) toast += " · " + s.hints.join(" / ")
                // a skipped order („TAN auslassen“) leaves the fetch incomplete: say so, as syncNotice does
                if (s.warnings.length > 0) toast += " · " + qsTr("Nicht alles abgerufen, Details im Abruf-Protokoll")
            } else if (postboxConnectionID === connection.id) {
                postboxConnectionID = null
                documentsVersion++
                toast = syncNotice(connection, s) + " · " + postboxNote(s, connection)
            } else {
                // scheduled syncs only speak up when something changed
                if (quietSyncConnectionID !== connection.id || s.transactions_imported > 0 || s.new_accounts.length || s.revoked_accounts.length) {
                    toast = syncNotice(connection, s) + historyNote(s)
                    if (s.postbox_documents > 0) toast += " · " + postboxNote(s, connection)
                }
                if (s.postbox_documents > 0) documentsVersion++
            }
            quietSyncConnectionID = null
            reloadAll()
            checkPendingAccountSelection()
            syncNextInQueue()
        }
    }
    /// Login with accounts that another login already delivers: asks which to fetch (#346).
    property var accountSelectionConnection: null
    /// Logins whose choice was put off with „Später“ in this session (not asked again).
    property var postponedAccountSelection: ({})
    /// Opens the account choice for the first login whose new accounts overlap with
    /// another login (#346). No-op while a choice is already shown.
    function checkPendingAccountSelection() {
        if (accountSelectionConnection !== null) return
        coreAsync("pending_account_selection_connections", {}, ids => {
            const id = ids.find(i => !postponedAccountSelection[i])
            if (id === undefined || accountSelectionConnection !== null) return
            accountSelectionConnection = connections.find(c => c.id === id) || null
        }, () => {})
    }
    // MARK: Trade Republic history in stages
    /// Connections whose last sync read only part of the history: id → { remaining, total }.
    property var historyIncomplete: ({})
    function setHistoryIncomplete(id, progress) {
        const x = Object.assign({}, historyIncomplete)
        if (progress) x[id] = progress
        else delete x[id]
        historyIncomplete = x
    }
    /// HistoryProgress.fraction: 0…1 of the timeline already read; 0 when the total is unknown.
    function historyFraction(p) { return p.total > 0 ? Math.min(1, Math.max(0, (p.total - p.remaining) / p.total)) : 0 }
    /// HistoryProgress.text: "noch ca. 600 von 2.900 Trades", empty when the total is unknown.
    function historyProgressText(p) {
        return p.total > 0 ? qsTr("noch ca. %1 von %2 Trades").arg(Fmt.count(p.remaining)).arg(Fmt.count(p.total)) : ""
    }
    /// Toast suffix after a sync that left history for the next one.
    function historyNote(s) {
        if (!s.history_incomplete) return ""
        const progress = historyProgressText({ remaining: s.history_remaining, total: s.history_total })
        return " · " + qsTr("Historie noch nicht vollständig – bitte noch einmal abrufen") + (progress ? " (" + progress + ")" : "")
    }
    /// SyncLog.syncLogMessage: the bookings, then what else the sync delivered; zero counts stay out.
    function syncLogMessage(s) {
        const parts = [s.transactions_imported === 0 ? qsTr("Keine neuen Buchungen") : qsTr("%1 neue Buchungen").arg(s.transactions_imported)]
        if (s.documents_imported > 0) parts.push(qsTr("%1 neue Dokumente").arg(s.documents_imported))
        if (s.security_transactions > 0) parts.push(qsTr("%1 Wertpapiergeschäfte").arg(s.security_transactions))
        if (s.holdings > 0) parts.push(qsTr("%1 Positionen").arg(s.holdings))
        // the log must show why no document came: the retrieval is switched off for this login
        if (s.documents_off) parts.push(qsTr("Dokumentenabruf aus"))
        if (s.history_incomplete) {
            const progress = historyProgressText({ remaining: s.history_remaining, total: s.history_total })
            parts.push(qsTr("Historie noch nicht vollständig") + (progress ? " (" + progress + ")" : ""))
        }
        return parts.concat(s.warnings, s.hints).join(" · ")
    }
    /// „Historie neu aufbauen“: the next syncs read bookings, activities and missing documents again.
    function resetTradeRepublicHistory(id) {
        if (syncingConnectionID !== null) return
        const generation = vaultGeneration
        // bound to the vault confirmed in: a switch before the worker runs refuses the reset
        const identity = run(() => core("refund_vault_identity"))
        if (identity === undefined) return
        coreAsync("reset_trade_republic_history", { connection_id: id, vault_identity: identity }, () => {
            if (generation !== vaultGeneration) return
            const message = qsTr("Historie wird neu aufgebaut")
            setHistoryIncomplete(id, { remaining: 0, total: 0 })
            toast = message
            logSync(id, "Ok", message, 0, "Manual")
        }, err => {
            if (generation !== vaultGeneration) return
            const message = parseCoreError(err).message
            toast = message
            logSync(id, "Error", message, 0, "Manual")
        })
    }
    function syncNotice(connection, s) {
        const parts = [qsTr("%1: %2 neue Buchungen, %3 kategorisiert").arg(connection.display_name).arg(s.transactions_imported).arg(s.transactions_categorized)]
        if (s.new_accounts.length) parts.push(qsTr("Neue Konten: %1").arg(s.new_accounts.join(", ")))
        if (s.revoked_accounts.length) parts.push(qsTr("Kein Zugriff mehr: %1").arg(s.revoked_accounts.join(", ")))
        // e.g. an order left out with „TAN auslassen“ (#1827): the sync log names it
        if (s.warnings.length) parts.push(qsTr("Nicht alles abgerufen, Details im Abruf-Protokoll"))
        let text = parts.join(" · ")
        if (s.transactions_skipped_archived) text += " · " + qsTr("%1 Buchungen archivierter Konten übersprungen").arg(s.transactions_skipped_archived)
        return text
    }
    function schedulePoll(connection, interval) {
        pollTimer.stop()
        pollTimer.connection = connection
        let delay = Math.max(interval || 1, 1) * 1000
        if (activeTransfer === null && activeChallenge && !activeChallenge.canSkipOrder) {
            // A device login can request a longer interval via slow_down (Scalable).
            const deadline = activeChallenge.retrying ? activeChallenge.retryUntil : activeChallenge.expiresAt
            if (deadline != null) delay = Math.min(delay, Math.max(0, deadline - Date.now()))
        }
        pollTimer.interval = delay
        pollTimer.start()
    }
    function pollSession(connection) {
        if (activeTransfer !== null) { pollTransfer(connection); return }
        const id = activeSession, ch = activeChallenge
        if (id === null) return
        const stop = () => {
            // Unlike a failed step, a timeout in the client still owns the open bank dialog.
            activeChallenge = Object.assign({}, ch, { busy: true, retrying: false })
            const closed = () => {
                if (activeSession === id) finishSync(ch.expiresAt != null
                    ? qsTr("Die Freigabe ist abgelaufen. Bitte den Abruf neu starten.")
                    : qsTr("Verbindung unterbrochen. Bitte den Abruf neu starten."), connection)
            }
            coreAsync("session_cancel", { session: id }, closed, closed)
        }
        const deadline = ch && (ch.retrying ? ch.retryUntil : ch.expiresAt)
        if (deadline != null && Date.now() >= deadline) return stop()
        if (activeChallenge && activeChallenge.canSkipOrder) activeChallenge = Object.assign({}, activeChallenge, { polling: true })
        sessionPollsInFlight++
        coreAsync("session_poll", { session: id }, step => {
            sessionPollsInFlight--
            if (activeSession !== id) { settleForeignPoll(); return }   // skipped / cancelled meanwhile
            // a TAN or skip answered meanwhile owns the sheet, unless the sync ended with Finished
            if (activeChallenge && activeChallenge.busy && !step.Finished) return
            if (step.RetryPoll) {
                if (!ch || activeChallenge !== ch) return
                if (ch.retryUntil == null || Date.now() >= ch.retryUntil) return stop()
                activeChallenge = Object.assign({}, ch, { retrying: true })
                schedulePoll(connection, ch.challenge.poll_interval_seconds)
                return
            }
            handleStep(step, connection)
        }, err => {
            sessionPollsInFlight--
            if (activeSession === id) finishSync(err, connection)
            else settleForeignPoll()
        })
    }
    /// A poll of a skipped or cancelled session has come back: the challenge shown now (maybe of
    /// the next session, built while that poll was out) must not keep „TAN auslassen“ locked.
    function settleForeignPoll() {
        if (activeChallenge && activeChallenge.polling && sessionPollsInFlight === 0)
            activeChallenge = Object.assign({}, activeChallenge, { polling: false })
    }
    /// Consorsbank Online-Archiv (#1024): the approval dialog's link switches between the
    /// app approval and a typed TAN ("TAN" / "APP", handled in `consorsbank_archive.rs`).
    function switchApproval(word) {
        pollTimer.stop()
        submitCode(word)
    }
    function submitCode(code) {
        if (activeTransfer !== null && activeChallenge) { submitTransferCode(code); return }
        const id = activeSession, ch = activeChallenge
        if (id === null || !ch) return
        pollTimer.stop()   // as skipOrder: no new poll while the TAN is on its way
        activeChallenge = Object.assign({}, ch, { busy: true, error: "", retrying: false })
        coreAsync("session_submit", { session: id, code: code }, step => { if (activeSession === id) handleStep(step, ch.connection) },
                  err => { if (activeSession === id) finishSync(err, ch.connection) })
    }
    /// „TAN auslassen“ (AppModel+Sync.swift › skipOrder, #1827): leaves out the order the bank
    /// wants a TAN for during the fetch; the sync goes on with the rest and reports the order
    /// as a warning (sync log „Teilweise“).
    function skipOrder() {
        const id = activeSession, ch = activeChallenge
        if (id === null || !ch || !ch.canSkipOrder || ch.busy || activeTransfer !== null) return
        pollTimer.stop()
        activeChallenge = Object.assign({}, ch, { busy: true, error: "" })
        coreAsync("session_skip", { session: id }, step => { if (activeSession === id) handleStep(step, ch.connection) },
                  err => { if (activeSession === id) finishSync(err, ch.connection) })
    }
    /// Cancel button of the TAN sheet: in a batch drop this login and go on.
    function skipCurrentSync() {
        if (syncBatchTotal <= 1 || activeTransfer !== null) { cancelSync(); return }
        const current = connections.find(c => c.id === syncingConnectionID)
        const name = activeChallenge ? activeChallenge.connection.display_name : (current ? current.display_name : "")
        if (name) syncBatchSkipped = syncBatchSkipped.concat([name])
        pollTimer.stop()
        const s = activeSession
        activeSession = null; activeChallenge = null
        statementsAccountID = null
        postboxConnectionID = null
        syncAccountID = null
        const gen = ++syncGeneration
        // End the bank dialog first (the next login may be the same bank); syncingConnectionID
        // stays set until then. "Alle abbrechen", a lock or a new sync meanwhile own the state.
        const next = () => {
            if (gen !== syncGeneration) return
            syncingConnectionID = null
            syncNextInQueue()
        }
        if (s === null) { next(); return }
        coreAsync("session_cancel", { session: s }, next, next)
    }
    function cancelAllSync() { setupRequest = null; webLoginConnection = null; cancelSync() }
    function cancelSync() {
        if (activeTransfer !== null) { cancelTransfer(); return }
        pollTimer.stop()
        const s = activeSession
        if (s !== null && syncingConnectionID !== null)
            logSync(syncingConnectionID, "Cancelled", qsTr("Vom Benutzer abgebrochen"), 0, syncLogSource())
        activeSession = null; activeChallenge = null; pendingLogin = null; syncingConnectionID = null
        quietSyncConnectionID = null   // a cancelled automatic fetch must not make the next sync quiet
        statementsAccountID = null
        postboxConnectionID = null
        syncAccountID = null
        syncGeneration++
        resetSyncBatch()
        if (s !== null) coreAsync("session_cancel", { session: s }, null, () => {})
    }
    function cancelPendingLogin() { const c = pendingLogin; pendingLogin = null; skipPrompt(c) }
    function cancelSetupRequest() { const r = setupRequest; setupRequest = null; skipPrompt(r ? r.connection : null) }
    function cancelWebLogin() { const c = webLoginConnection; webLoginConnection = null; skipPrompt(c) }
    function skipPrompt(connection) {
        // A cancelled "Kontoauszüge abrufen" must never carry over to the next sync:
        // it would send that login's PIN for another bank's account.
        statementsAccountID = null
        postboxConnectionID = null
        syncAccountID = null
        if (syncBatchTotal <= 1) { resetSyncBatch(); return }
        if (connection) syncBatchSkipped = syncBatchSkipped.concat([connection.display_name])
        syncNextInQueue()
    }
    /// "Speichern & abrufen" in the setup sheet.
    function completeSetup(request, values) {
        const payPal = {}
        for (const k in values) {
            if ((values[k] || "").trim() === "") continue
            if (request.connection.connector === "PayPal" && payPalCredentialKeys.indexOf(k) >= 0) payPal[k] = values[k]
            else run(() => core("set_setting", { key: k, value: values[k] }))
        }
        // into the login's own set, completed from the set it fetches with (#1846)
        // a failed write keeps the setup sheet open with the error instead of syncing
        if (Object.keys(payPal).length
            && !savePayPalCredentials(Object.assign(payPalCredentials(request.connection.id), payPal), request.connection.id)) return
        reloadSettings()
        setupRequest = null
        const c = connections.find(x => x.id === request.connection.id) || request.connection
        requestSync(c)
    }
    /// Errors of a step: `\u0001{json}` keeps the CoreError kind (see dispatch.rs).
    function parseCoreError(err) {
        if (typeof err === "string" && err.charCodeAt(0) === 1) { try { return JSON.parse(err.slice(1)) } catch (e) {} }
        return { kind: "", message: String(err) }
    }
    property var errorRetry: null
    /// Extra actions of the error alert ([{ title, action }]) after the bank rejected the
    /// FinTS registration in use: replace the own one, or switch to the other one.
    property var errorAlternatives: []
    /// AppModel.swift › errorCloseTitle: title of the closing button ("" = "OK").
    property string errorCloseTitle: ""
    /// AppModel.swift › errorOnClose: runs when the alert is closed with that button (not with
    /// retry or an alternative): "Alle abrufen" goes on with the next login only once the
    /// error was closed (#1041). Main.qml › errorDialog runs and clears it.
    property var errorOnClose: null
    /// AppModel+Sync.swift › errorOpensPrompt: errors answered with a prompt (setup form,
    /// browser login, FinTS registration) instead of a failure: in "Alle abrufen" the batch
    /// waits for the prompt, whose "Überspringen" goes on with the next login (#1041).
    function errorOpensPrompt(e) { return isMissingProductID(e) || e.kind === "BrowserLoginRequired" || e.kind === "MissingSetting" }
    /// PIN of the sync that just failed (memory only, cleared in finishSync).
    property string failedSyncSecret: ""
    function finishSync(err, connection) {
        const e = parseCoreError(err)
        logSync(connection.id, "Error", e.message, 0, syncLogSource(connection.id))   // source before statementsAccountID is cleared
        const retrySecret = failedSyncSecret
        failedSyncSecret = ""
        // a „Kontoauszüge abrufen“ that failed stays one in the registration retry below
        const retryStatements = statementsAccountID
        if (quietSyncConnectionID === connection.id) {
            // scheduled sync: a notice instead of dialogs / login prompts
            quietSyncConnectionID = null
            pollTimer.stop()
            activeSession = null; activeChallenge = null; syncingConnectionID = null
            const name = connection.display_name || ""
            toast = qsTr("%1: automatischer Abruf fehlgeschlagen – %2").arg(name).arg(e.message)
            statementsAccountID = null
            postboxConnectionID = null
            syncNextInQueue()   // the queue goes on (or is reset) like after a finished sync
            return
        }
        statementsAccountID = null
        postboxConnectionID = null
        pollTimer.stop()
        activeSession = null; activeChallenge = null; syncingConnectionID = null
        const missingID = isMissingProductID(e)
        // Fall back to GiroCrab's registration (once) and retry with the same login; the batch stays
        const recovered = missingID ? recoverFromMissingProductID() : false
        if (recovered === true) {
            const c = connections.find(x => x.id === connection.id)
            if (c) { statementsAccountID = retryStatements; startSync(c, retrySecret) }
            else syncNextInQueue()
            return
        }
        // the switch could not be stored: its error stays the message, no retry
        if (recovered === null) {
            resetSyncBatch()
            errorTitle = qsTr("Abruf von „%1“ fehlgeschlagen").arg(connection.display_name)
            return
        }
        // Kontist on its stored refresh token alone (no password given, none stored) whose
        // token expired: ask for the password instead of showing an error. Like the Mac
        // (AppModel+Sync.swift), before "Alle abrufen": the prompt keeps the batch.
        if (e.kind === "Authentication" && retrySecret === "" && connection.connector === "Kontist") {
            const st = connectionStatus(connection.id)
            if (!(st && st.has_pin)) { toast = e.message; pendingLogin = connection; return }
        }
        // AppModel+Sync.swift › finishSync: in "Alle abrufen" (#1041) an error ends only this
        // login. Its alert shows right away; the batch goes on once it is closed
        // ("Überspringen"), retries this login, or ends.
        if (syncBatchTotal > 1 && !errorOpensPrompt(e)) {
            errorTitle = qsTr("Abruf von „%1“ fehlgeschlagen").arg(connection.display_name)
            errorRetry = () => { const c = connections.find(x => x.id === connection.id); if (c) requestSync(c) }   // the batch goes on after it
            const alternatives = productIDAlternatives(connection, e, retrySecret)
            if (!syncQueue.length) {
                errorAlternatives = alternatives
            } else {
                // At most three buttons: Überspringen, one retry, Alle abbrechen. A rejected
                // FinTS registration is retried with the other one, not the same.
                const alts = []
                if (alternatives.length) { errorRetry = null; alts.push(alternatives[alternatives.length - 1]) }
                alts.push({ title: qsTr("Alle abbrechen"), action: cancelAllSync })
                errorAlternatives = alts
                errorCloseTitle = qsTr("Überspringen")
            }
            errorOnClose = syncNextInQueue
            errorMessage = e.message
            return
        }
        // A prompt (browser login, setup form, retry with GiroCrab's registration) keeps the
        // batch: done, it syncs this login and goes on; cancelled, it skips it.
        if (e.kind === "BrowserLoginRequired") { toast = e.message; webLoginConnection = connection; return }
        if (missingID) {
            // Never a setup form for the optional FinTS registration: it would be an empty,
            // seemingly mandatory field. Offer the own ID instead; in "Alle abrufen" (#1041) the
            // batch stays: "Überspringen" goes on, "Eigene Registrierung eintragen …" ends it.
            errorTitle = qsTr("Abruf von „%1“ fehlgeschlagen").arg(connection.display_name)
            errorRetry = null
            const own = { title: qsTr("Eigene Registrierung eintragen …"), action: enterOwnProductID }
            if (syncBatchTotal > 1 && syncQueue.length) {
                errorAlternatives = [own, { title: qsTr("Alle abbrechen"), action: cancelAllSync }]
                errorCloseTitle = qsTr("Überspringen")
                errorOnClose = syncNextInQueue
            } else {
                resetSyncBatch()
                errorAlternatives = [own]
            }
            errorMessage = qsTr("Diese Version enthält keine FinTS-Registrierung von GiroCrab. Tragen Sie Ihre eigene Registrierung ein.")
            return
        }
        if (e.kind === "MissingSetting") {
            const keys = missingSettings(connection)
            const m = /key: "([^"]+)"/.exec(e.debug || "")
            if (m && keys.indexOf(m[1]) < 0) keys.unshift(m[1])
            setupRequest = { connection: connection, keys: keys }
            return
        }
        resetSyncBatch()
        errorTitle = qsTr("Abruf von „%1“ fehlgeschlagen").arg(connection.display_name)
        errorRetry = () => { const c = connections.find(x => x.id === connection.id); if (c) requestSync(c) }
        errorAlternatives = productIDAlternatives(connection, e, retrySecret)
        errorMessage = e.message
    }
    /// The bank refused the FinTS product registration (9078, or 9010 as some banks answer).
    /// The core reports the FIRST code of the reply, so both are also looked for in the message.
    function isProductIDRejection(e) { return e.kind === "Bank" && /9010|9078/.test((e.debug || "") + " " + (e.message || "")) }
    /// "Mit … erneut versuchen" after a bank rejected the FinTS registration in use.
    function productIDAlternatives(conn, e, secret) {
        const d = descriptor(conn.connector)
        if (!isProductIDRejection(e) || !d || d.required_settings.indexOf("fints.product_id") < 0) return []
        const own = settingEntry("fints.product_id")
        const hasOwn = !!(own && own.has_value)
        const out = []
        if (fintsProductIDSource === "builtin") {
            // GiroCrab's registration was refused: the own one goes into Settings, then the account is fetched again by hand.
            out.push({ title: hasOwn ? qsTr("Eigene Registrierung ersetzen …") : qsTr("Eigene Registrierung eintragen …"), action: enterOwnProductID })
        } else if (fintsProductIDSource === "own") {
            out.push({ title: qsTr("Eigene Registrierung ersetzen …"), action: enterOwnProductID })
            if (fintsBuiltinAvailable) {
                out.push({ title: qsTr("Mit GiroCrab-Registrierung erneut versuchen"), action: () => {
                    setFintsProductIDMode("builtin")
                    const c = connections.find(x => x.id === conn.id)
                    if (!c) return
                    // Same login and PIN as the failed attempt: only the registration changes.
                    if (secret !== "" && bankingGate(c) === null) startSync(c, secret)
                    else requestSync(c)
                } })
            }
        }
        return out
    }
    /// After a rejected registration: switch to the own one, open Settings › Banken (FinTS
    /// registration) and put the cursor into its field (no extra field in the alert).
    function enterOwnProductID() {
        // Off to Settings: a waiting "Alle abrufen" ends here instead of stalling (#1041);
        // the login is fetched again by hand once the registration is in.
        resetSyncBatch()
        // Mode `own` only once an ID is stored (OwnProductIDField.commit), or an existing one is replaced:
        // an empty field must not leave the user in a mode without a registration.
        const own = settingEntry("fints.product_id")
        if (own && own.has_value) setFintsProductIDMode("own")
        showOwnProductID = true
        focusOwnProductID = true
        openSettings("banks")
    }
    /// OwnProductIDField takes the focus once (and clears this) when it appears.
    property bool focusOwnProductID: false
    /// The bank rejected the registration in use: the own-ID field shows up even in builds
    /// with a built-in one, so that one can be replaced.
    property bool showOwnProductID: false

    /// Enable Banking redirect (ConsentRedirect.defaultURL unless configured).
    function consentRedirectURL() {
        const e = settingEntry("enablebanking.redirect_url")
        const v = e ? (e.value || "").trim() : ""
        return v || "https://localhost/girocrab/callback"
    }

    // MARK: - Händlererkennung (AppModel+Merchants.swift, Einstellungen › Händler, #1373)
    /// Off, bookings show their counterparty without merchant name or logo: no logo domain to
    /// edit, no logo tip.
    property bool merchantRecognitionEnabled: true
    /// Bumped when the merchant settings may have changed (own change, reload, sync):
    /// Einstellungen › Händler reads its list again.
    property int merchantSettingsRevision: 0
    /// Merchant setting changes queued so far; only the newest reloads the views (`changeMerchants`).
    property int merchantWriteCount: 0
    /// Changes waiting behind the running one: quick toggles reach the vault in order.
    property var merchantWrites: []
    property bool merchantWriteRunning: false
    /// Master switch, the bundled merchants with their switches and the own merchants, off the
    /// GUI thread. `done(null)` when the vault was locked or switched meanwhile; `failed(message)`.
    function merchantRecognition(done, failed) {
        if (!isUnlocked) { done(null); return }
        const gen = vaultGeneration
        coreAsync("merchant_recognition", {}, r => done(gen === vaultGeneration && isUnlocked ? r : null),
                  err => { if (gen === vaultGeneration) failed(parseCoreError(err).message) })
    }
    /// Switches the whole recognition on or off; `failed(message)` for the pane to show (an
    /// alert of the main window could hide behind the Settings window).
    function setMerchantRecognitionEnabled(enabled, done, failed) {
        changeMerchants("set_merchant_recognition_enabled", { enabled: enabled }, done, failed)
    }
    /// Switches a bundled merchant on or off.
    function setBuiltinMerchantEnabled(key, enabled, done, failed) {
        changeMerchants("set_builtin_merchant_enabled", { key: key, enabled: enabled }, done, failed)
    }
    /// Creates (`uuid` null) or changes an own merchant. `basedOn` (creating only) copies a
    /// bundled merchant, which the copy then replaces while it lives.
    function saveCustomMerchant(uuid, name, needles, basedOn, done, failed) {
        changeMerchants("save_custom_merchant", { uuid: uuid, name: name, needles: needles, based_on: basedOn }, done, failed)
    }
    /// Deletes an own merchant; once no copy of a bundled merchant is left, that one is
    /// recognised again (unless switched off).
    function deleteCustomMerchant(uuid, done, failed) {
        changeMerchants("delete_custom_merchant", { uuid: uuid }, done, failed)
    }
    /// The search words of the editor's text field: separated by commas, semicolons or line
    /// breaks, blanks dropped.
    function merchantNeedles(text) { return text.split(/[,;\n\r]/).map(t => t.trim()).filter(t => t !== "") }
    /// The editor's text for stored search words.
    function merchantNeedlesText(needles) { return needles.join(", ") }
    /// One change of the recognition, off the GUI thread and queued behind the ones before it.
    /// Only the last of several queued changes reloads; a failed last one reloads too, for the
    /// ones before it. A lock or vault switch meanwhile drops the rest.
    function changeMerchants(method, args, done, failed) {
        if (!isUnlocked) { if (failed) failed(qsTr("Tresor ist gesperrt")); return }
        const number = ++merchantWriteCount, gen = vaultGeneration
        const finish = (err, result, on) => {
            merchantWriteRunning = false
            const next = merchantWrites.shift()
            if (next) { merchantWriteRunning = true; next() }
            if (gen !== vaultGeneration) return   // nothing of the old vault to show
            if (on === true || on === false) merchantRecognitionEnabled = on
            if (number === merchantWriteCount) merchantsChanged()
            if (err !== null) { if (failed) failed(parseCoreError(err).message) }
            else if (done) done(result)
        }
        const step = () => {
            if (gen !== vaultGeneration || !isUnlocked) { finish(qsTr("Tresor ist gesperrt"), null, null); return }
            coreAsync(method, args, result => {
                coreAsync("merchant_recognition_enabled", {}, on => finish(null, result, on), () => finish(null, result, null))
            }, err => finish(err, null, null))
        }
        if (merchantWriteRunning) merchantWrites.push(step)
        else { merchantWriteRunning = true; step() }
    }
    /// Everything that shows merchant names, logos or a merchant's history loads again in the
    /// background; the shown data stays until then. Flows, totals, recurring series and the
    /// sidebar read the bundled table and stay as they are.
    function merchantsChanged() {
        merchantSettingsRevision++
        // counts per merchant key from before the change must not come back (loadMerchantStats)
        merchantStatsCache = ({})
        reloadDashboard()
        // a merchant filter that names nobody any more would show an empty list; the list
        // (with the selected booking's history and a sticky booking) follows
        leaveStaleMerchantFocus(() => reloadBookings())
    }
    /// Leaves the merchant filter when its key names no booking any more (a copy has its own
    /// key, the recognition off gives `x:` keys); then the list reloads. Otherwise `then()`.
    function leaveStaleMerchantFocus(then) {
        const focus = MerchantFocus.focus
        if (focus === null) { then(); return }
        const gen = vaultGeneration
        coreAsync("merchant_history", { merchant_key: focus.key, account_id: 0 }, h => {
            if (gen !== vaultGeneration) return
            if (h && h.all.count === 0 && MerchantFocus.focus === focus) MerchantFocus.leave()   // reloads the list
            else then()
        }, () => { if (gen === vaultGeneration) then() })
    }

    // MARK: - Depot, loans, investment dashboard
    property var dashboard: null
    /// The investment dashboard reads every booking: off the GUI thread.
    function reloadDashboard() {
        if (!isUnlocked) return
        loadOffMain("dashboard", () => [["investment_dashboard", { months: 6 }]], r => { dashboard = r[0] })
    }
    function holdings(accountID) { return run(() => core("list_holdings", { account_id: accountID })) || [] }
    function setAccountInitialBalance(accountID, cents) {
        run(() => core("set_account_initial_balance", { account_id: accountID, cents: cents }))
        reloadAccounts()
    }
    function isDepot(a) { return a !== null && (a.kind === "Brokerage" || a.name.toLowerCase().indexOf("depot") >= 0) }

    // MARK: - Vermögen (WealthView.swift) and Sachwerte (AppModel+Assets.swift)
    /// WealthScope: segmented control of the wealth view, in the toolbar instead of the booking scope.
    property string wealthScope: "all"
    /// `wealthShowsDistributions` (#3070): Vermögen › Wertpapiere shows „Ausschüttungen“ instead of „Bestand“.
    property bool wealthShowsDistributions: false
    readonly property var wealthScopes: [
        { id: "all", title: qsTr("Alles") }, { id: "cash", title: qsTr("Cash") },
        { id: "securities", title: qsTr("Wertpapiere") }, { id: "tangibles", title: qsTr("Sachwerte") }
    ]
    /// AssetStore: ids of the Sachwerte accounts (as a set) and their items per account id.
    property var tangibleAccountIDs: ({})
    property var assetItemsByAccount: ({})
    /// AppModel.reloadAssets: one core pass for all accounts (prices and points are loaded once),
    /// Loaded with the accounts (`reloadAccounts`): `list_tangible_account_ids`, `list_all_asset_items`.
    function applyAssets(tangibleIDs, allItems) {
        const ids = {}, items = {}
        for (const id of tangibleIDs) { ids[id] = true; items[id] = [] }
        for (const it of allItems) (items[it.account_id] || (items[it.account_id] = [])).push(it)
        tangibleAccountIDs = ids
        assetItemsByAccount = items
        reloadSelectedAssetHistory()
    }
    function isTangible(accountID) { return !!tangibleAccountIDs[accountID] }
    function assetItems(accountID) { return assetItemsByAccount[accountID] || [] }
    function assetItem(itemID) {
        for (const id in assetItemsByAccount) { const it = assetItemsByAccount[id].find(x => x.id === itemID); if (it) return it }
        return null
    }
    /// AssetEditorRequest { accountId, itemId (null = new item) } on screen, or null.
    property var assetEditor: null
    /// AssetActionRequest { itemId, kind: "values" | "quantities" | "sell" } on screen, or null.
    property var assetAction: null
    property bool assetRefreshing: false
    /// The item whose own value chart the header shows, and that chart.
    property var selectedAssetItemID: null
    property var selectedAssetHistory: []
    /// Click on an item: its own value chart in the header; again = back to the account.
    function selectAssetItem(id) {
        selectedAssetItemID = selectedAssetItemID === id ? null : id
        reloadSelectedAssetHistory()
    }
    /// Back to the whole account (no-op without a selection).
    function deselectAssetItem() {
        if (selectedAssetItemID === null) return
        selectedAssetItemID = null
        reloadSelectedAssetHistory()
    }
    /// The selected item, if it belongs to `accountID`.
    function selectedAssetItem(accountID) {
        const it = selectedAssetItemID !== null ? assetItem(selectedAssetItemID) : null
        return it && it.account_id === accountID ? it : null
    }
    function reloadSelectedAssetHistory() {
        if (selectedAssetItemID === null || !isUnlocked || assetItem(selectedAssetItemID) === null) {
            selectedAssetItemID = null
            selectedAssetHistory = []
            return
        }
        const id = selectedAssetItemID
        run(() => { selectedAssetHistory = core("asset_item_history", { item_id: id }) })
    }
    /// DepotPositionsView: another account ends the item selection.
    property Connections assetSelectionReset: Connections {
        target: model
        function onSidebarSelectionChanged() { if (model.selectedAssetItemID !== null) model.selectAssetItem(null) }
    }
    function openAssetAction(kind, itemID) { assetAction = { itemId: itemID, kind: kind } }
    function openAssetEditor(accountID, itemID) { assetEditor = { accountId: accountID, itemId: itemID === undefined ? null : itemID } }
    /// „Neues Sachwerte-Konto …“: creates the account and selects it; its empty view
    /// offers „Sachwert hinzufügen …“.
    function createTangibleAccount() {
        const id = run(() => core("create_tangible_account", { name: "" }))
        if (id === undefined) return
        reloadAccounts()
        sidebarSelection = "account:" + id
    }
    /// AssetStore.changeRevision: counts changes of items, their dated values and quantities, and
    /// stored prices. An older valuation changed beneath a newer one leaves today's value as it is:
    /// views that show a past day reload on it.
    property int assetsRevision: 0
    /// Runs a Sachwerte change (throws on a core error) and refreshes everything that shows its value.
    function changeAssets(method, args) {
        core(method, args)
        assetsRevision++
        reloadAccounts(); reloadHistory()
    }
    /// Price (EUR per troy ounce) of `symbol` on `date` or the last day before.
    function assetPrice(symbol, date) {
        try { const p = core("asset_price_on", { symbol: symbol, date: date }); return p ? p.value_cents : null } catch (e) { return null }
    }
    /// Value of one piece of an item on `date` (metal: price × fine weight).
    function assetUnitValue(itemID, date) {
        try { const v = core("asset_unit_value_on", { item_id: itemID, date: date }); return v === undefined ? null : v } catch (e) { return null }
    }
    /// Fetches missing metal prices (no request without automatic items), off the GUI thread.
    /// `userInitiated` shows the outcome; the automatic runs stay quiet.
    function refreshAssetPrices(userInitiated) {
        if (!isUnlocked || assetRefreshing) return
        assetRefreshing = true
        coreAsync("refresh_asset_prices", { force: !!userInitiated }, r => {
            assetRefreshing = false
            if (r.requested) { assetsRevision++; reloadAccounts(); reloadHistory() }
            if (!userInitiated) return
            if (r.error !== null) toast = qsTr("Metallkurse konnten nicht geladen werden: %1").arg(r.error)
            else if (r.requested) toast = qsTr("Metallkurse aktualisiert")
        }, err => {
            assetRefreshing = false
            if (userInitiated) toast = parseCoreError(err).message
        })
    }

    // MARK: - Manual loans (ManualLoansUI.swift) and Startsaldo (OpeningBalanceUI.swift)
    // A manual loan has no account at the bank: the core keeps a Stand (balance at the
    // end of a date), an optional interest rate and a search rule; bookings are linked
    // by the rule or by hand. Assigning, saving and creating are undoable (UndoManager).

    /// ManualLoanStore: [ManualLoan] and transaction id -> LoanLink, refreshed with the accounts.
    property var loans: []
    property var loanLinks: ({})
    /// LoanEditorRequest { mode: "create" | "edit" | "anchor", accountId, draft } or null.
    property var loanEditor: null
    /// OpeningBalanceRequest { accountId } or null.
    property var openingBalanceRequest: null
    property int loanGeneration: 0
    function indexLoanLinks(links) {
        const m = {}
        for (const l of links) if (!l.part_uuid && m[l.transaction_id] === undefined) m[l.transaction_id] = l
        return m
    }
    /// Off the GUI thread (both calls walk every loan's bookings); the last call wins.
    function reloadLoans() {
        if (!isUnlocked) return
        const gen = ++loanGeneration
        coreAsync("list_manual_loans", {}, l => {
            if (gen !== loanGeneration) return
            coreAsync("list_loan_links", {}, links => {
                if (gen !== loanGeneration) return
                loans = l
                loanLinks = indexLoanLinks(links)
            })
        })
    }
    /// Synchronous reload after a loan edit; cancels a running background reload.
    function reloadLoansNow() {
        ++loanGeneration
        if (!isUnlocked) return
        run(() => {
            loans = core("list_manual_loans")
            loanLinks = indexLoanLinks(core("list_loan_links"))
        })
    }
    function manualLoan(accountId) { return loans.find(l => l.account_id === accountId) || null }
    /// Manual loans that bookings can be assigned to (not archived).
    readonly property var assignableLoans: loans.filter(l => { const a = accountsByID[l.account_id]; return a ? a.archived_unix === null : false })
    function loanLink(b) { return b ? (loanLinks[b.id] || null) : null }
    /// "Darlehen zuordnen" applies: no loan booking, and an outflow or already linked (#429).
    function loanAssignable(b) { return !!b && b.account_kind !== "Loan" && !(b.split_count > 0) && (b.amount_cents < 0 || loanLink(b) !== null) }
    /// "Darlehen zuordnen" on one part of a split booking (#2345): no loan booking, and an
    /// outflow or already linked.
    function partLoanAssignable(part, b) {
        return !!b && !!part && b.account_kind !== "Loan" && !!part.uuid
            && (part.amount_cents < 0 || (part.loan_account_id !== null && part.loan_account_id !== undefined))
    }
    /// Whether any part of `b` is currently linked to a manual loan (#2345).
    function hasPartLoanLinks(b) {
        return !!b && Array.isArray(b.parts) && b.parts.some(p => p.loan_account_id !== null && p.loan_account_id !== undefined)
    }
    /// Why `b` can't be split, or "" (#1662): the core refuses the same.
    function splitBlockReason(b) {
        if (!b) return ""
        if (b.is_pending) return qsTr("Vorgemerkte Buchungen lassen sich erst aufteilen, wenn die Bank sie gebucht hat.")
        const link = loanLink(b)
        if (link && !link.by_rule) return qsTr("Die Buchung ist einem Darlehen zugeordnet. Heben Sie die Zuordnung auf, bevor Sie sie aufteilen.")
        return ""
    }
    /// Links (or with `null` unlinks) a booking; undoable via Bearbeiten › Rückgängig.
    function assignLoan(loanId, b) {
        const link = loanLink(b)
        const previous = link ? link.loan_account_id : null
        if (previous === loanId) return
        if (run(() => { core("set_booking_loan", { transaction_id: b.id, loan_account_id: loanId }); return true }) === undefined) return
        UndoManager.register(qsTr("Darlehenszuordnung"), () => assignLoan(previous, b))
        const name = b.merchant.name === "" ? b.counterparty : b.merchant.name
        const loan = loanId !== null ? manualLoan(loanId) : null
        toast = loan ? qsTr("„%1“ dem Darlehen „%2“ zugeordnet").arg(name).arg(loan.setup.name)
                     : qsTr("Zuordnung von „%1“ aufgehoben").arg(name)
        reloadAccounts(); reloadLoansNow(); reloadBookings()
    }
    /// Links (or with `null` unlinks) one part of a split booking (#2345); undoable via Bearbeiten › Rückgängig.
    function assignPartLoan(loanId, part, b) {
        if (!b || !part || !part.uuid) return
        const previous = (part.loan_account_id !== null && part.loan_account_id !== undefined) ? part.loan_account_id : null
        if (previous === loanId) return
        if (run(() => { core("set_split_part_loan", { transaction_id: b.id, part_uuid: part.uuid, loan_account_id: loanId }); return true }) === undefined) return
        const updated = Object.assign({}, part, { loan_account_id: loanId })
        UndoManager.register(qsTr("Darlehenszuordnung"), () => assignPartLoan(previous, updated, b))
        const loan = loanId !== null ? manualLoan(loanId) : null
        // update the loaded row right away, as on macOS (the inspector's booking was read again in `run()`)
        const patched = x => x && x.id === b.id ? Object.assign({}, x, {
            parts: x.parts.map(p => p.uuid !== part.uuid ? p
                : Object.assign({}, p, { loan_account_id: loanId, loan_account_name: loan ? loan.setup.name : "" }))
        }) : x
        if (bookings.some(x => x.id === b.id)) { bookings = bookings.map(patched); rebuildStream() }
        const fallback = b.merchant.name === "" ? b.counterparty : b.merchant.name
        const name = part.category_name ? part.category_name : (part.note ? part.note : fallback)
        toast = loan ? qsTr("„%1“ dem Darlehen „%2“ zugeordnet").arg(name).arg(loan.setup.name)
                     : qsTr("Zuordnung von „%1“ aufgehoben").arg(name)
        reloadAccounts(); reloadLoansNow(); reloadBookings()
    }
    /// Creates or changes a manual loan ("Stand neu setzen" too); returns the account id.
    /// Throws on failure. Undoable via Bearbeiten › Rückgängig.
    function saveLoan(setup, accountId) {
        let id = accountId
        if (accountId !== null) {
            const known = manualLoan(accountId)
            const old = known ? known.setup : null
            core("update_manual_loan", { account_id: accountId, setup: setup })
            if (old) UndoManager.register(qsTr("Darlehen ändern"), () => run(() => saveLoan(old, accountId)))
        } else {
            id = core("create_manual_loan", { setup: setup })
            UndoManager.register(qsTr("Darlehen anlegen"), () => removeCreatedLoan(id, setup))
        }
        reloadAccounts(); reloadLoansNow(); reloadBookings(); reloadHistory()
        return id
    }
    /// Undo of "Neues Darlehen": removes the loan again (redo creates it anew).
    function removeCreatedLoan(id, setup) {
        if (run(() => {
            core("set_account_archived", { account_id: id, archived: true })
            core("delete_account", { account_id: id })
            return true
        }) === undefined) return
        if (sidebarSelection === "account:" + id) sidebarSelection = "all"
        UndoManager.register(qsTr("Darlehen anlegen"), () => {
            const created = run(() => saveLoan(setup, null))
            if (created !== undefined) sidebarSelection = "account:" + created
        })
        reloadAccounts(); reloadLoansNow(); reloadBookings(); reloadHistory()
    }
    function openLoanEditor(mode, accountId, draft) {
        loanEditor = { mode: mode, accountId: accountId === undefined ? null : accountId, draft: draft || null }
    }
    /// "Neues Darlehen aus Buchung …": name and rule taken from the counterparty.
    function openLoanEditorFromBooking(b) {
        const name = b.counterparty === "" ? b.merchant.name : b.counterparty
        const quoted = name.replace(/"/g, "")
        const d = Fmt.date(b.booking_date)
        if (d) d.setDate(d.getDate() - 1)
        openLoanEditor("create", null, {
            name: name, original_cents: null,
            anchor_date: Fmt.iso(d || new Date()),
            anchor_balance_cents: 0, interest_rate_ppm: null,
            match_expr: quoted === "" ? "" : "name:\"" + quoted + "\""
        })
    }
    /// ManualLoanAccountMenu: "Darlehen bearbeiten …" / "Stand neu setzen …" apply.
    function isEditableManualLoan(a) { return !!a && a.kind === "Loan" && manualLoan(a.id) !== null && a.archived_unix === null }

    /// AccountSettingsView › showsOpeningBalance: the Startsaldo applies to computed balances only.
    function canSetOpeningBalance(a) { return !!a && a.balance_derived && a.archived_unix === null }
    function openOpeningBalance(a) { openingBalanceRequest = { accountId: a.id } }
    /// Sets (or clears with `null`) the Startsaldo; `date` "" = all bookings. Throws on failure.
    /// Undoable via Bearbeiten › Rückgängig. `known` ({ cents, date }): the value stored now,
    /// passed by undo/redo because the account list reloads off the GUI thread.
    function setOpeningBalance(accountId, cents, date, known) {
        if (refundEditing) throw new Error(qsTr("Eine Änderung wird gerade gespeichert. Bitte warten Sie."))
        const a = accountsByID[accountId] || null
        const old = known || (a ? { cents: a.opening_balance_cents, date: a.opening_balance_date } : null)
        core("set_account_opening_balance", { account_id: accountId, cents: cents, date: date })
        if (old) UndoManager.register(cents === null ? qsTr("Startsaldo entfernen") : qsTr("Startsaldo ändern"),
                                      () => run(() => setOpeningBalance(accountId, old.cents, old.date, { cents: cents, date: date })))
        reloadAccounts(); reloadHistory()
    }
    /// What a Startsaldo at `date` would count, off the GUI thread; nothing is stored.
    function previewOpeningBalance(accountId, date, done, failed) {
        coreAsync("preview_account_opening_balance", { account_id: accountId, date: date }, done, failed)
    }

    // MARK: - Documents (DocumentsUI.swift / AccountDocumentsUI.swift)
    /// Bumped whenever documents change, so lists re-read them.
    property int documentsVersion: 0
    property var documentsAccountFilter: null
    /// `documentsAccountFilter` value for documents without an account (e.g. Postbox, #838).
    readonly property int documentsWithoutAccount: -1
    property var statementsAccountID: null
    /// comdirect FinTS login whose Postbox is fetched now ("Postbox jetzt abrufen", #838).
    property var postboxConnectionID: null
    property int statementsCountBefore: 0
    property var accountDocumentsFor: null      // AccountDocumentsSheet
    function openAccountDocuments(a) { accountDocumentsFor = a }
    /// AccountDocumentsSheet › postboxURL (#2379): online banking whose Postfach holds the
    /// login's documents (norisbank); "" when the bank has none.
    function postboxWebURL(connectionID) {
        if (connectionID === null || connectionID === undefined || !isUnlocked) return ""
        try { return core("postbox_web_url", { connection_id: connectionID }) || "" } catch (e) { return "" }
    }
    /// Opens the Postfach in the browser window; downloads go to the vault it was opened for.
    function openPostbox(connectionID, url) {
        const c = connections.find(x => x.id === connectionID)
        if (!c || !url || webLoginConnection !== null) return
        postboxRequest = { connection: connectionID, url: url, identity: core("refund_vault_identity") }
        webLoginConnection = c
    }
    function closePostbox() { webLoginConnection = null }
    /// A download that is not taken: its private folder goes.
    function discardPostboxDownload(path) { try { core("discard_postbox_dir", { path: path }) } catch (e) {} }
    /// The booking row counts its documents: no core call (which would wait for a running
    /// background load at the vault mutex) for the many bookings without one.
    function documents(b) {
        void documentsVersion
        if (!b || !isUnlocked || b.document_count === 0) return []
        return run(() => core("list_documents_for_booking", { booking_id: b.id })) || []
    }
    function allDocuments(search, unlinkedOnly, accountId, connectionId) {
        void documentsVersion
        if (!isUnlocked) return []
        const noConnection = connectionId === undefined || connectionId === null || connectionId === documentsWithoutAccount
        const withoutAccount = accountId === documentsWithoutAccount || connectionId === documentsWithoutAccount
        const docs = run(() => core("list_all_documents", { filter: { account_id: accountId === documentsWithoutAccount ? null : accountId, doc_type: null, search: search || null,
                                                                      unlinked_only: unlinkedOnly, connection_id: noConnection ? null : connectionId } })) || []
        return withoutAccount ? docs.filter(d => d.account_id === null || d.account_id === undefined) : docs
    }
    /// „Belege & Postbox“ filtered to one bank login (#1042); null = all, `documentsWithoutAccount` =
    /// documents without an account (they have no bank login). Set it with `selectDocumentsConnection`.
    property var documentsConnectionFilter: null
    /// Bank logins to offer in that filter: those with at least one account.
    readonly property var documentsFilterConnections: {
        const used = {}
        for (const a of allAccounts) if (a.connection_id !== null) used[a.connection_id] = true
        return connections.filter(c => used[c.id])
    }
    /// The account menu of „Belege & Postbox“, narrowed to the chosen bank login (#1042): its own
    /// accounts and imported ones of the same bank, as the list counts them (#2714, #2816).
    /// Archived accounts only with documents or when selected (#2015, #2714).
    readonly property var documentsAccountSections: {
        const cid = documentsConnectionFilter
        void documentsVersion
        if (!isUnlocked) return []
        const ofConnection = cid === null || cid === documentsWithoutAccount ? null : documentsConnectionAccountIDs(cid)
        const withDocuments = {}
        for (const id of coreOrNull("document_account_ids", {}) || []) withDocuments[id] = true
        const shown = a => (ofConnection === null || ofConnection[a.id]) && (a.archived_unix === null || a.id === documentsAccountFilter || withDocuments[a.id])
        return accountMenuSections.map(s => ({ id: s.id, title: s.title, accounts: s.accounts.filter(shown) }))
                                  .filter(s => s.accounts.length > 0)
    }
    /// Picks the bank login of the document list. An account filter that does not belong to it
    /// (or „Ohne Konto“) is reset, otherwise the list would be empty.
    function selectDocumentsConnection(id) {
        documentsConnectionFilter = id
        const account = documentsAccountFilter
        if (id === null || account === null) return
        if (id === documentsWithoutAccount || !documentsConnectionAccountIDs(id)[account])
            documentsAccountFilter = null
    }
    /// AppModel+Documents.swift › documentsConnectionAccountIDs: the accounts the list counts to
    /// bank login `id`, as a set ({ id: true }).
    function documentsConnectionAccountIDs(id) {
        const ids = {}
        if (!isUnlocked) return ids
        for (const a of coreOrNull("document_connection_account_ids", { connection_id: id }) || []) ids[a] = true
        return ids
    }
    function accountDocuments(accountID) { return allDocuments("", false, accountID) }
    function documentsChanged() { documentsVersion++; reloadBookings() }
    /// AppModel+Documents.swift › resortPortalDocuments: the login's filing and matching rules
    /// once more on its stored documents (links to bookings stay); result as toast and in the
    /// sync log. `done` runs either way (the sheet's button is busy until then).
    function resortPortalDocuments(id, done) {
        const gen = vaultGeneration
        coreAsync("resort_portal_documents", { connection_id: id }, r => {
            if (gen === vaultGeneration) {
                const message = qsTr("%1 Dokumente neu einsortiert · %2 Buchungen verknüpft").arg(r.resorted).arg(r.linked)
                toast = message
                logSync(id, "Ok", message, 0, "Manual")
                if (r.resorted > 0 || r.linked > 0) documentsChanged()
            }
            if (done) done()
        }, err => {
            if (gen === vaultGeneration) {
                const message = parseCoreError(err).message
                toast = message
                logSync(id, "Error", message, 0, "Manual")
            }
            if (done) done()
        })
    }
    /// QuickLook: a private copy opened in the default viewer.
    function quickLook(d) {
        const path = run(() => core("document_temp_file", { doc_id: d.id, mime_type: d.mime_type }))
        if (path) Qt.openUrlExternally("file://" + path)
    }
    /// Space in the list / Buchung › Beleg in Quick Look anzeigen: the booking's first document.
    /// `false` when it has none.
    function quickLookFirstDocument(b) {
        const d = documents(b)[0]
        if (!d) return false
        quickLook(d)
        return true
    }
    function documentFileURL(d) {
        const path = run(() => core("document_temp_file", { doc_id: d.id, mime_type: d.mime_type }))
        return path ? "file://" + path : ""
    }
    /// DocumentPreviewSheet "Sichern …": writes the document to `path`.
    function exportDocument(d, path) {
        try {
            core("export_document", { doc_id: d.id, dest_path: path })
        } catch (e) {
            errorTitle = qsTr("Dokument konnte nicht gesichert werden")
            errorMessage = e.message
        }
    }
    /// „Im Finder anzeigen“ (#622) → „Im Dateimanager anzeigen“: the private copy, selected in
    /// the desktop's file manager (org.freedesktop.FileManager1); without one, its folder.
    function showInFileManager(d) {
        const path = run(() => core("document_temp_file", { doc_id: d.id, mime_type: d.mime_type }))
        if (!path) return
        const folder = () => Qt.openUrlExternally("file://" + path.slice(0, path.lastIndexOf("/")))
        coreAsync("show_in_file_manager", { path: path }, shown => { if (!shown) folder() }, () => folder())
    }
    /// Moves a document to another account, or to none (#838).
    function setDocumentAccount(d, accountID) {
        run(() => core("set_document_account", { doc_id: d.id, account_id: accountID }))
        documentsChanged()
    }
    function linkDocument(d, bookingID) {
        const linked = run(() => { core("link_document", { doc_id: d.id, booking_id: bookingID }); return true })
        documentsChanged()
        if (linked && bookingID === null) toast = qsTr("Zuordnung aufgehoben")
    }
    function deleteDocument(d) { run(() => core("delete_document", { doc_id: d.id })); documentsChanged() }
    /// Several documents at once (#1968, AppModel+Documents.swift › changeDocuments): every document
    /// is tried, one that fails does not stop the others, the first error shows afterwards; then one
    /// reload. Returns true when every document changed.
    function changeDocuments(ids, change) {
        if (!ids.length) return false
        let failure = null
        for (const id of ids) {
            try { change(id) } catch (e) { if (failure === null) failure = e }
        }
        documentsChanged()
        if (failure !== null) errorMessage = parseCoreError(failure.message).message
        return failure === null
    }
    function deleteDocuments(ids) { changeDocuments(ids, id => core("delete_document", { doc_id: id })) }
    function unlinkDocuments(ids) {
        if (changeDocuments(ids, id => core("link_document", { doc_id: id, booking_id: null }))) toast = qsTr("Zuordnung aufgehoben")
    }
    function setDocumentsAccount(ids, accountID) {
        changeDocuments(ids, id => core("set_document_account", { doc_id: id, account_id: accountID }))
    }
    /// Exports the whole collection, or only the documents with `ids` (the list the user filtered).
    /// The year folders go straight into `folderPath`, or into `subfolder` inside it (the account).
    function exportAllDocuments(folderPath, ids, subfolder) {
        const n = run(() => core("export_documents", { dest_dir: folderPath, doc_ids: ids || [], subfolder: subfolder || "" }))
        const folder = folderPath.split("/").pop()
        if (n !== undefined) toast = qsTr("%1 Belege nach „%2“ exportiert").arg(n).arg(subfolder ? folder + "/" + subfolder : folder)
    }
    /// Marks documents read or unread (opened in the list, or by hand, #934).
    function markDocumentsSeen(ids, seen) {
        if (!isUnlocked || !ids.length) return
        run(() => core("mark_documents_seen", { doc_ids: ids, seen: seen }))
        documentsVersion++   // → SidebarModel.refreshCounts()
    }
    /// Marks every unread document read (sidebar: „Belege & Postbox“).
    function markAllDocumentsSeen() {
        if (!isUnlocked) return
        run(() => core("mark_all_documents_seen", { account_id: null }))
        documentsVersion++   // → SidebarModel.refreshCounts()
    }
    /// Writes the document to the temp directory and copies the file path to the clipboard
    /// (without opening the file manager or the document). The copy is deleted on lock and quit.
    function copyDocumentPath(d) {
        const path = run(() => core("document_temp_file", { doc_id: d.id, mime_type: d.mime_type }))
        if (!path) return
        copyToClipboard(path)
        toast = qsTr("Pfad kopiert")
    }
    function localPath(url) { return decodeURIComponent(String(url).replace(/^file:\/\//, "")) }
    function attach(urls, b) {
        let n = 0
        for (const u of urls) if (run(() => core("attach_file_to_booking", { booking_id: b.id, path: localPath(u) })) !== undefined) n++
        if (n > 0) toast = qsTr("%1 Belege an „%2“ angehängt").arg(n).arg(b.merchant_name)
        documentsChanged()
    }
    /// Dropped anywhere: the core matches amount / date / merchant (PDF text, and for
    /// photos the tesseract OCR text, as hint). Off the GUI thread, one file after another.
    function dropAnywhere(urls) {
        const paths = urls.map(u => localPath(u))
        const linked = []
        let unmatched = 0
        const finish = () => {
            if (linked.length) toast = qsTr("Beleg zugeordnet: %1").arg(linked.join(", "))
            else if (unmatched > 0) toast = qsTr("Kein passender Umsatz gefunden – in „Belege & Postbox“ abgelegt")
            documentsChanged()
        }
        const next = i => {
            if (i >= paths.length) { finish(); return }
            coreAsync("auto_match_file", { path: paths[i] }, hit => {
                if (hit) linked.push(hit); else unmatched++
                next(i + 1)
            }, err => {
                errorTitle = qsTr("Beleg konnte nicht zugeordnet werden")
                errorMessage = parseCoreError(err).message
                next(i + 1)
            })
        }
        next(0)
    }
    function canFetchStatements(a) {
        // BHW: the Bausparvertrag (a loan) has statements too
        if (!a || !a.connector || (a.kind === "Loan" && a.connector !== "Bhw")) return false
        // switched off per connection (bank connection dialog, #954): the core would refuse it
        if (a.connection_id !== null && documentsOffConnectionIDs.indexOf(a.connection_id) >= 0) return false
        if (a.connector === "Advanzia")
            return !isDemo && a.kind === "CreditCard" && a.connection_id !== null && a.archived_unix === null
        return ["VolksbankKasselGoettingen", "Direkt1822", "FinTsGeneric", "Easybank", "FordMoney", "OpelDirektbank", "Ffb", "Bhw", "VolkswagenBank"].indexOf(a.connector) >= 0
    }
    function fetchStatements(a, months) {
        if (syncingConnectionID !== null) return
        const c = connections.find(x => x.id === a.connection_id)
        if (!c) return
        if (c.connector === "Advanzia") {
            if (webLoginConnection || !usesPortalLogin(c)) return
            const vault = vaultGeneration
            withFreshBankingPolicy(() => {
                if (!isUnlocked || vault !== vaultGeneration || syncingConnectionID !== null || webLoginConnection) return
                const current = connections.find(x => x.id === c.id)
                if (!current || !usesPortalLogin(current) || accountsByID[a.id]?.connection_id !== current.id) return
                const gate = bankingGate(current)
                if (gate) { showBankingGate(gate); return }
                advanziaStatementRequest = { connection: current.id, account: a.id, months: months || 0 }
                webLoginConnection = current
            })
            return
        }
        statementsAccountID = a.id
        statementsCountBefore = accountDocuments(a.id).length
        requestSync(c)
    }
    function autoStatements(a) { return run(() => core("auto_statements_enabled", { account_id: a.id })) || false }
    function setAutoStatements(a, on) { run(() => core("set_auto_statements", { account_id: a.id, enabled: on })) }
    /// comdirect via FinTS: also fetch the Postbox through comdirect's API (#838).
    function comdirectPostbox(id) { return run(() => core("comdirect_postbox_enabled", { connection_id: id })) || false }
    function setComdirectPostbox(id, on) { run(() => core("set_comdirect_postbox", { connection_id: id, enabled: on })) }
    /// AppModel+Connections.swift (#954): the connection's bank delivers documents (the switch
    /// „Dokumente abrufen“ is offered only then) and whether its syncs fetch them (default on).
    function documentsFetchSupported(id) { return coreOrNull("documents_fetch_supported", { connection_id: id }) === true }
    function documentsFetchEnabled(id) { return coreOrNull("documents_fetch_enabled", { connection_id: id }) !== false }
    /// False when the switch was not stored (the error is shown), like `setFullHistory`.
    function setDocumentsFetch(id, on) {
        let ok = true
        try { core("set_documents_fetch", { connection_id: id, enabled: on }) }
        catch (e) { errorMessage = e.message; ok = false }
        refreshDocumentsOff()
        return ok
    }
    /// AppModel+Connections.swift › finTsTanFunctions (#2047): the TAN methods the bank allowed
    /// FinTS login `id` at its last sync, `[{ code, name }]`; empty before the first.
    function finTsTanFunctions(id) { return coreOrNull("fints_tan_functions", { connection_id: id }) || [] }
    function finTsTanChoiceKey(id) { return "fints.tan_function." + id }
    /// The TAN method chosen for login `id` among `offered`, "" = automatic: also when the bank
    /// no longer offers the stored one, as the core then picks automatically.
    function finTsTanChoice(id, offered) {
        const chosen = revealSetting(finTsTanChoiceKey(id))
        return offered.some(f => f.code === chosen) ? chosen : ""
    }
    /// Stores the TAN method for login `id` ("" = automatic). False when it was not stored (the
    /// error is shown), like `setFullHistory`.
    function setFinTsTanChoice(id, code) {
        try { core("set_setting", { key: finTsTanChoiceKey(id), value: code }) }
        catch (e) { errorMessage = e.message; return false }
        reloadSettings()
        return true
    }
    /// Connections whose bank delivers documents but whose retrieval is switched off. Read once on
    /// a change of the connections and of the switch, so views never ask the core while they render.
    property var documentsOffConnectionIDs: []
    onConnectionsChanged: { refreshDocumentsOff(); Qt.callLater(refreshSelectedAccountEligibility) }
    // an unlock publishes the connections before `vaultState` turns "open"
    onIsUnlockedChanged: refreshDocumentsOff()
    function refreshDocumentsOff() {
        documentsOffConnectionIDs = isUnlocked
            ? connections.filter(c => documentsFetchSupported(c.id) && !documentsFetchEnabled(c.id)).map(c => c.id) : []
    }
    /// AppModel+Documents.swift › connectionsWithDocumentsOff: for the whole list, the one account
    /// on screen (`accountFilter`) or the chosen bank login (`connectionFilter`, #1042).
    function connectionsWithDocumentsOff(accountFilter, connectionFilter) {
        let ids = null
        if (accountFilter !== null && accountFilter !== undefined) {
            if (accountFilter === documentsWithoutAccount) return []
            const a = accountsByID[accountFilter]
            if (!a || a.connection_id === null) return []
            ids = [a.connection_id]
        } else if (connectionFilter !== null && connectionFilter !== undefined) {
            if (connectionFilter === documentsWithoutAccount) return []
            ids = [connectionFilter]
        }
        return connections.filter(c => (ids === null || ids.indexOf(c.id) >= 0) && documentsOffConnectionIDs.indexOf(c.id) >= 0)
    }
    /// "Postbox jetzt abrufen": syncs the login with the Postbox, however recent the last fetch.
    function fetchComdirectPostbox(c) {
        if (syncingConnectionID !== null) return
        postboxConnectionID = c.id
        requestSync(c)
    }
    /// Toast suffix of a sync with the comdirect Postbox (#838) or the Consorsbank Online-Archiv (#1024).
    function postboxNote(s, c) {
        const n = s.postbox_documents
        if (c && c.connector === "FinTsGeneric" && c.bank_code === "76030080") {
            if (n === null || n === undefined)
                return qsTr("Online-Archiv nicht abgerufen. Bitte PIN und Freigabe in der Consorsbank App prüfen.")
            return n === 0 ? qsTr("keine neuen Dokumente aus dem Online-Archiv")
                : qsTr("%1 neue Dokumente aus dem Online-Archiv").arg(n)
        }
        if (s.postbox_documents === null || s.postbox_documents === undefined)
            return qsTr("Postbox nicht abgerufen. Bitte Client-ID und Client-Secret der comdirect-API prüfen.")
        return s.postbox_documents === 0 ? qsTr("keine neuen Postbox-Dokumente")
            : qsTr("%1 neue Postbox-Dokumente").arg(s.postbox_documents)
    }
    function docSymbol(d) {
        switch (d.doc_type) {
        case "abrechnung": return "chart.line.uptrend.xyaxis.circle"
        case "kontoauszug": return "list.bullet.rectangle"
        case "postbox": return "tray.full"
        case "steuer": return "percent"
        default: return d.mime_type.startsWith("image") ? "photo" : "doc.text.fill"
        }
    }
    function byteCount(n) { return Fmt.byteCount(n) }

    // MARK: - Sidebar drag & drop (AccountGroupsModel.swift)
    readonly property var namedUserGroups: userGroups.filter(g => !g.is_ungrouped)
    function afterGroupChange() { reloadAccounts(); reloadHistory(); reloadBookings() }
    function moveAccount(accountID, uuid, index) {
        const target = uuid ? uuid : null
        if (run(() => { core("move_account_to_group", { account_id: accountID, group_uuid: target, index: index === undefined || index === null ? null : Math.max(0, index) }); return true }))
            afterGroupChange()
    }
    /// Returns whether it moved.
    function setUserGroupParent(g, parent) {
        if (g.is_ungrouped) return false
        if (!run(() => { core("set_user_group_parent", { uuid: g.uuid, parent_uuid: parent }); return true })) return false
        if (parent && collapsedUserGroups[parent]) toggleCollapsedUserGroup(parent)
        afterGroupChange()
        return true
    }
    function reorderUserGroups(uuids) { run(() => core("reorder_user_groups", { uuids: uuids.filter(u => u) })); reloadAccounts() }
    function canDropGroup(uuid, target, into) {
        if (!uuid || userGroupSubtree(uuid).some(g => g.uuid === target.uuid)) return false
        return !(into && target.is_ungrouped)
    }
    /// A group dropped onto `target`: right above it as its sibling (`before`) or into it.
    function dropUserGroup(uuid, target, before) {
        const moving = userGroups.find(g => g.uuid === uuid)
        if (!uuid || uuid === target.uuid || !moving || userGroupSubtree(uuid).some(g => g.uuid === target.uuid)) return false
        const parent = target.is_ungrouped ? null : (before ? target.parent_uuid : target.uuid)
        // a refused move (a sibling there has the name, #2627) changes nothing, not even the order
        if ((moving.parent_uuid || null) !== parent && !setUserGroupParent(moving, parent)) return false
        if (target.is_ungrouped || before) {
            const order = namedUserGroups.map(g => g.uuid).filter(u => u !== uuid)
            const at = target.is_ungrouped ? order.length : (order.indexOf(target.uuid) < 0 ? order.length : order.indexOf(target.uuid))
            order.splice(at, 0, uuid)
            reorderUserGroups(order)
        }
        return true
    }
    /// GroupDrag.insertionIndex
    function insertionIndex(row, below, from) {
        const at = below ? row + 1 : row
        return from !== null && from !== undefined && from >= 0 && from < at ? at - 1 : at
    }
    property var dragPayload: null
    property string dragLabel: ""
    property point dragScenePos: Qt.point(0, 0)
    property var dropLine: null
    /// The pointer was released: the sidebar's drag image delivers the drop, then clears the state.
    signal dragEnded()

    // MARK: - account groups (AccountGroupsModel.swift, SidebarView.swift, CommandPalette.swift)
    /// Sidebar state of AppModel.swift (UserDefaults keys `sidebar.*`).
    /// Read and written with value()/setValue(): bound properties of a Settings with a
    /// category got their declared default written back on exit.
    property Settings sidebarDefaults: Settings {
        category: "sidebar"
        /// stored JSON array → `{ key: true }` set
        function loadSet(key) {
            const out = {}
            try { for (const k of JSON.parse(value(key, "[]"))) out[k] = true } catch (e) {}
            return out
        }
    }
    /// `@AppStorage("showAccountAnalytics")` (BookingListView) and `@AppStorage("chartColorPalette")` (PlanningUI).
    property Settings uiDefaults: Settings {
        property bool showAccountAnalytics: false
        property string chartColorPalette: "girocrab"
        property bool showBudgets: true
        property bool compactHeader: false
        property bool amazonVisaUsedCredit: false
    }
    readonly property bool hasUserGroups: userGroups.some(g => !g.is_ungrouped)
    readonly property bool hasArchivedAccounts: allAccounts.some(a => a.archived_unix !== null)
    /// GroupDialog: { kind: "create", movingAccount, parent } | { kind: "rename", group } | { kind: "renameAccount", account }
    /// | { kind: "delete", group } | { kind: "merge", from, into } – null = none.
    property var groupDialog: null
    /// SidebarDialog: { kind: "archiveAccount" | "deleteAccount", account } | { kind: "removeConnection", id } – null = none.
    property var sidebarDialog: null
    /// IconColorTarget of an account or group: { type: "account", id } | { type: "group", uuid } (categories: iconColorCategoryID).
    property var iconColorTarget: null
    property bool showGroupManager: false
    property bool showCommandPalette: false
    function openGroupManager() { showGroupManager = true }
    /// CategoryManager.swift (#2596): „Kategorien bearbeiten …“ (sidebar header, Darstellung, palette).
    property bool showCategoryManager: false
    function openCategoryManager() { showCategoryManager = true }

    function userGroupByUUID(uuid) { return userGroups.find(g => g.uuid === uuid) || null }
    function account(id) { return accountsByID[id] || null }
    /// Groups `g` can be moved into: all but itself and its own subgroups.
    function parentCandidates(g) {
        const own = userGroupSubtree(g.uuid).map(x => x.uuid)
        return namedUserGroups.filter(x => own.indexOf(x.uuid) < 0)
    }
    /// A name in a MenuItem / Action text: a literal "&" must be "&&" (Qt reads "&" as a mnemonic).
    function menuText(s) { return (s || "").split("&").join("&&") }
    /// UserGroup.indentedName
    function indentedName(g) { return " ".repeat(g.depth) + g.name }
    /// A sibling of `g` with this name (case-insensitive), if any. Groups in
    /// other parents may share it (#2627).
    function siblingGroupNamed(name, g) {
        const key = name.trim().toLowerCase()
        const parent = g.parent_uuid || null
        return namedUserGroups.find(x => x.uuid !== g.uuid && (x.parent_uuid || null) === parent
                                         && x.name.toLowerCase() === key) || null
    }
    function uncollapseUserGroup(uuid) { if (collapsedUserGroups[uuid]) toggleCollapsedUserGroup(uuid) }

    /// Creates a group (and moves `accountID` into it). Returns the uuid.
    function createUserGroup(name, accountID, parent) {
        const uuid = run(() => {
            // created right in its parent: only its siblings must not use the name (#2627)
            const u = core("create_user_group_in", { name: name, sf_symbol: "folder", parent_uuid: parent || null })
            if (parent) uncollapseUserGroup(parent)
            if (accountID !== null && accountID !== undefined) core("move_account_to_group", { account_id: accountID, group_uuid: u, index: null })
            return u
        })
        if (!uuid) return null
        setAccountView("byGroup")
        uncollapseUserGroup(uuid)
        afterGroupChange()
        return uuid
    }
    /// `changes`: { name, symbol, includeInTotal } (missing = unchanged).
    function updateUserGroup(g, changes) {
        if (g.is_ungrouped) return
        if (run(() => { core("update_user_group", { uuid: g.uuid, name: changes.name ?? g.name, sf_symbol: changes.symbol ?? g.sf_symbol,
                                                    include_in_total: changes.includeInTotal ?? g.include_in_total }); return true }))
            afterGroupChange()
    }
    function setUserGroupColor(g, hex) {
        if (g.is_ungrouped) return
        if (run(() => { core("set_user_group_color", { uuid: g.uuid, color_hex: hex }); return true })) afterGroupChange()
    }
    /// Renames a group; on a clash with a sibling nothing changes and the merge question is returned.
    function renameUserGroup(g, name) {
        // the dialog keeps the group as it was opened; a sync may have moved it since
        const current = userGroups.find(x => x.uuid === g.uuid) || g
        const other = siblingGroupNamed(name, current)
        if (other) return { kind: "merge", from: current, into: other }
        updateUserGroup(current, { name: name })
        return null
    }
    function mergeUserGroups(from, into) {
        if (from.is_ungrouped || into.is_ungrouped) return
        if (!run(() => { core("merge_user_groups", { from_uuid: from.uuid, into_uuid: into.uuid }); return true })) return
        if (sidebarSelection === "userGroup:" + from.uuid) sidebarSelection = "userGroup:" + into.uuid
        if (collapsedUserGroups[from.uuid]) toggleCollapsedUserGroup(from.uuid)
        afterGroupChange()
        toast = qsTr("„%1“ mit „%2“ zusammengeführt").arg(from.name).arg(into.name)
    }
    function deleteUserGroup(g) {
        if (g.is_ungrouped) return
        if (!run(() => { core("delete_user_group", { uuid: g.uuid }); return true })) return
        if (sidebarSelection === "userGroup:" + g.uuid) sidebarSelection = "all"
        if (collapsedUserGroups[g.uuid]) toggleCollapsedUserGroup(g.uuid)
        afterGroupChange()
        toast = qsTr("Gruppe „%1“ gelöscht").arg(g.name)
    }
    function renameAccount(id, name) {
        if (run(() => { core("rename_account", { account_id: id, name: name }); return true })) { reloadAccounts(); reloadBookings(); return true } else return false
    }
    /// AccountGroupsModel.swift › setAccountOwner: empty clears it.
    function setAccountOwner(id, owner) {
        if (run(() => { core("set_account_owner", { account_id: id, owner: owner }); return true })) { reloadAccounts(); return true } else return false
    }
    /// AccountGroupsModel.swift › saveAccountEdits › setAccountIban (#2607): the IBAN typed in for an
    /// account the bank delivers without one (`iban_editable`); empty clears it.
    function setAccountIban(id, iban) {
        if (run(() => { core("set_account_iban", { account_id: id, iban: iban }); return true })) { reloadAccounts(); return true } else return false
    }
    /// AppModel.swift › setAccountNote: empty clears it; synced like the name (#980).
    function setAccountNote(id, note) {
        if (run(() => { core("set_account_note", { account_id: id, note: note }); return true })) { reloadAccounts(); return true } else return false
    }
    /// AccountGroupsModel.swift › saveAccountEdits › setAccountBankLabel (#1467): `null` the bank
    /// name, `""` none, else the user's own text; synced like the note.
    function setAccountBankLabel(id, label) {
        if (run(() => { core("set_account_bank_label", { account_id: id, label: label }); return true })) { reloadAccounts(); return true } else return false
    }
    /// Account.sidebarBankName (#1467): the bank in the sidebar row, the user's label, else the bank name.
    function sidebarBankName(a) {
        return a.bank_label !== null && a.bank_label !== undefined ? a.bank_label : (a.bank_name || "")
    }
    /// AccountGroupsModel.swift › accountsWithOwnBankLabel (#1467): accounts of a bank login whose
    /// sidebar shows a label of their own or none, so the login's settings can say why a new
    /// display name doesn't show there.
    function accountsWithOwnBankLabel(connectionID) {
        return allAccounts.filter(a => a.connection_id === connectionID && a.bank_label !== null && a.bank_label !== undefined).length
    }
    /// AccountGroupsModel.swift › setAccountKind (Kontoeinstellungen).
    function setAccountKind(id, kind) {
        if (run(() => { core("set_account_kind", { account_id: id, kind: kind }); return true })) { reloadAccounts(() => { reloadHistory(); reloadSelection(false) }); reloadDashboard(); return true } else return false
    }
    /// AccountKind.importChoices with their labels.
    readonly property var accountKindChoices: [
        { id: "Checking", text: qsTr("Girokonto") }, { id: "Savings", text: qsTr("Tagesgeld / Sparen") }, { id: "TimeDeposit", text: qsTr("Festgeld") },
        { id: "BuildingSavings", text: qsTr("Bausparen") },
        { id: "CreditCard", text: qsTr("Kreditkarte") }, { id: "PaymentService", text: qsTr("Zahlungsdienst") },
        { id: "Brokerage", text: qsTr("Depot") }, { id: "Cash", text: qsTr("Bargeld") }, { id: "Loan", text: qsTr("Darlehen") },
        { id: "Order", text: qsTr("Bestellkonto") }
    ]
    function setAccountColor(id, hex) {
        if (run(() => { core("set_account_color", { account_id: id, color_hex: hex }); return true })) { reloadAccounts(); reloadBookings() }
    }
    function setAccountSymbol(id, symbol) {
        if (run(() => { core("set_account_symbol", { account_id: id, sf_symbol: symbol }); return true })) { reloadAccounts(); reloadBookings() }
    }
    function resetAccountSymbol(id) {
        if (run(() => { core("reset_account_symbol", { account_id: id }); return true })) { reloadAccounts(); reloadBookings() }
    }
    /// Archives ("Das Konto wurde aufgelöst") or reactivates an account.
    function setAccountArchived(a, archived) {
        run(() => {
            core("set_account_archived", { account_id: a.id, archived: archived })
            toast = archived ? qsTr("„%1“ archiviert").arg(a.name) : qsTr("„%1“ reaktiviert").arg(a.name)
        })
        reloadAll()
    }
    /// Deletes one archived account incl. bookings/documents/holdings.
    function deleteAccount(id) {
        run(() => core("delete_account", { account_id: id }))
        if (sidebarSelection === "account:" + id) sidebarSelection = "all"
        reloadAll()
    }
    /// The accounts of group `uuid` in a new order (group manager).
    function reorderAccounts(uuid, ids) {
        run(() => core("reorder_accounts_in_group", { group_uuid: uuid ? uuid : null, account_ids: ids }))
        reloadAccounts()
    }
    /// "Konten abrufen" of a group: the logins behind its accounts (subgroups included), each once.
    function groupSyncConnections(g) {
        const ids = {}
        for (const x of userGroupSubtree(g.uuid))
            for (const a of x.accounts) if (a.archived_unix === null && a.connection_id !== null) ids[a.connection_id] = true
        return connections.filter(c => ids[c.id] && !usesPortal(c) && !usesFileImport(c))
    }
    function requestSyncGroup(g) { requestSyncBatch(groupSyncConnections(g)) }
    /// "Ohne Gruppe" for the group manager: always there, also when every account is in a group.
    readonly property var ungroupedForSettings: userGroups.find(g => g.is_ungrouped) || {
        uuid: "", name: qsTr("Ohne Gruppe"), sf_symbol: "tray", color_hex: "", sort_order: 2147483647, include_in_total: true,
        in_total: true, is_ungrouped: true, parent_uuid: null, depth: 0, balance_cents: 0, accounts: [] }
    /// Accounts that can be added to group `uuid`: those without a group first, then
    /// the members of every other group; archived accounts are left out.
    function addableAccounts(uuid) {
        const others = userGroups.filter(g => g.uuid !== uuid)
        return others.filter(g => g.is_ungrouped).concat(others.filter(g => !g.is_ungrouped)).map(g => {
            const active = g.accounts.filter(a => a.archived_unix === null)
            return active.length ? { id: g.uuid, title: g.is_ungrouped ? qsTr("Ohne Gruppe") : g.name, accounts: active } : null
        }).filter(x => x)
    }
    /// IBAN, else account number, else bank.
    function accountIdentity(a) {
        if (a.iban) return Fmt.iban(a.iban)
        if (a.account_number) return qsTr("Konto %1").arg(a.account_number)
        return a.bank_name
    }
    function accountDetail(a) {
        const id = accountIdentity(a)
        return a.archived_unix !== null ? qsTr("Archiviert · %1").arg(id) : id
    }
    /// "Keine Konten" / "1 Konto" / "3 Konten".
    function accountCountText(n) { return n === 0 ? qsTr("Keine Konten") : n === 1 ? qsTr("1 Konto") : qsTr("%1 Konten").arg(n) }
    /// The confirmation text of "Gruppe löschen …" (AccountGroupsUI.swift › deleteMessage).
    function deleteMessage(g) {
        const parent = g.parent_uuid ? userGroupByUUID(g.parent_uuid) : null
        const subgroups = userGroupSubtree(g.uuid).length - 1
        const target = parent ? parent.name : qsTr("Ohne Gruppe")
        const parts = []
        const n = g.accounts.length
        if (n === 0) { if (subgroups === 0) return qsTr("Die Gruppe ist leer.") }
        else if (n === 1) parts.push(qsTr("Das Konto wird nach „%1“ verschoben.").arg(target))
        else parts.push(qsTr("%1 Konten werden nach „%2“ verschoben.").arg(n).arg(target))
        if (subgroups > 0)
            parts.push(parent ? qsTr("Die Untergruppen bleiben erhalten und rücken nach „%1“.").arg(target)
                              : qsTr("Die Untergruppen bleiben erhalten und rücken auf die oberste Ebene."))
        parts.push(qsTr("Es werden keine Konten oder Buchungen gelöscht."))
        return parts.join(" ")
    }
    /// AccountCopyMenu: BIC from the Bundesbank BLZ list (German IBANs only).
    function bicForIban(iban) { try { return iban ? core("bic_for_iban", { iban: iban }) : null } catch (e) { return null } }
    /// `bankNameForIban(iban:)` (#1563/#1584): the bank of a German IBAN from the Bundesbank BLZ
    /// list ("Commerzbank"), null otherwise. Personal like the IBAN (`Sensitive {}`). Cached per
    /// IBAN: the recipient chips and „Empfänger verwalten“ ask once per row.
    property var bankNameCache: ({})
    function bankNameForIban(iban) {
        const key = (iban || "").replace(/\s/g, "").toUpperCase()
        if (key.length < 15) return null
        if (!(key in bankNameCache)) bankNameCache[key] = coreOrNull("bank_name_for_iban", { iban: key })
        return bankNameCache[key]
    }
    function accountBankDetails(a, bic) {
        const bank = bic && a.bank_name ? "BIC: " + bic + " (" + a.bank_name + ")" : bic ? "BIC: " + bic : a.bank_name ? "Bank: " + a.bank_name : ""
        return [a.owner ? "Name: " + a.owner : "", "IBAN: " + Fmt.iban(a.iban), bank].filter(x => x).join("\n")
    }

    // MARK: - Banking policy ("Sicherheitssperre", BankingPolicy.swift → src/banking_policy.rs)
    property var bankingPolicy: ({ enabled: false, gate: null, message: null })
    readonly property var bankingGateAll: bankingPolicy.gate
    property bool bankingPolicyChecking: false
    /// `withFreshBankingPolicy`: every bank entry point refreshes first (fresh for 15 min).
    function withFreshBankingPolicy(then, force) {
        bankingPolicyChecking = true
        coreAsync("banking_policy_refresh", { force: !!force }, st => { bankingPolicyChecking = false; bankingPolicy = st; if (then) then() },
                  err => { bankingPolicyChecking = false; if (then) then() })
    }
    /// The block for a connector key (`fints:<BLZ>`, `enablebanking:<country>:<bank>`, …) as
    /// { reason, all, …, title, detail, message } (BankingGate), or null.
    function bankingGateForKey(key) {
        const g = bankingPolicy.gate
        if (!g) return null
        const full = Object.assign({}, g, { title: bankingPolicy.title, detail: bankingPolicy.detail, message: bankingPolicy.message })
        if (g.all) return full
        return g.connector_ids.some(id => { id = id.trim(); return id !== "" && (key === id || key.startsWith(id + ":")) }) ? full : null
    }
    /// Why this login may not contact its bank (null = allowed).
    function bankingGate(connection) {
        if (!connection || isMagicDemoLogin(connection.login_name) || !bankingPolicy.gate) return null
        let key
        try { key = core("connection_key", { connection_id: connection.id }) }
        catch (e) { key = core("connector_kind_key", { kind: connection.connector }) }
        return bankingGateForKey(key)
    }
    /// Block for the login of an account (transfers).
    function bankingGateForAccount(accountID) {
        const a = accountID === null || accountID === undefined ? null : accountsByID[accountID]
        const c = a ? connections.find(x => x.id === a.connection_id) : null
        return c ? bankingGate(c) : null
    }
    /// Block for a login that is about to be added.
    function bankingGateForNew(kind) { return bankingPolicy.gate ? bankingGateForKey(core("connector_kind_key", { kind: kind })) : null }
    /// Shows the reason and returns false if adding is blocked.
    function bankingAllowsAdding(gate) {
        if (!gate) return true
        showBankingGate(gate)
        return false
    }
    /// showError(gate.title, gate.detail)
    function showBankingGate(gate) {
        errorTitle = gate.title || bankingGateTitle(gate)
        errorMessage = gate.detail || gate.message || ""
    }
    readonly property bool bankingBlocksAll: bankingPolicy.gate !== null && bankingPolicy.gate !== undefined && bankingPolicy.gate.all
    function bankingGateTitle(g) { return g.reason === "checkUnavailable" ? qsTr("Sicherheitsprüfung nicht möglich") : qsTr("Bankverbindungen gesperrt") }
    // MARK: - Rules & categories
    // CategorizerSheet, RuleEditorView, NewCategoryDialog, category context menu,
    // BudgetEditorSheet, SplitSheet (AppModel.swift › Editing, PlanningUI.swift).

    property bool showCategorizer: false
    property bool showRuleEditor: false
    /// Rule the editor opens with (`openRuleEditor(from:)`), null = none selected.
    property var ruleDraft: null
    property var rules: []
    /// NewCategoryRequest: `{ parent: id | null }`, null = no sheet.
    property var newCategoryRequest: null
    /// "Datenlage …" (DepotHistoryCoverageSheet.qml, #2725): the depots shown ([] = all), null = closed.
    property var coverageAccountIds: null
    /// Category whose "Umbenennen …" / "Kategorie löschen …" dialog is open.
    property var renameCategoryTarget: null
    property var deleteCategoryTarget: null
    /// Category whose BudgetEditorSheet is open.
    property var budgetCategoryID: null
    /// Category whose "Symbol & Farbe" popover is open.
    property var iconColorCategoryID: null
    /// The booking whose SplitSheet is open (#2710: its id, the sheet reads it with `bookingByID`);
    /// closing it drops the preset share.
    property var splitBookingID: null
    onSplitBookingIDChanged: { if (splitBookingID === null) splitPresetPercent = null; pruneHeldBookings() }
    /// Share of the booking the sheet puts into the second part (#1663, row menu `splitShares`).
    property var splitPresetPercent: null
    /// SplitMath.shares: the shares offered in one click (row menu under „Umsatz aufteilen“ and the
    /// buttons in the sheet), in percent of the booking's amount: plain shares, not the VAT in it.
    readonly property var splitShares: [7, 19, 50]
    /// The booking whose RefundSheet is open; the sheet reads it from the core (`refund_sheet`).
    property var refundBookingID: null
    /// The bookings of a multiple selection whose RefundGroupSheet is open (#3399).
    property var refundGroupIDs: null
    property int refundLinksRevision: 0
    property bool refundEditing: false

    function changeRefundLink(pair, action, token) {
        if (refundEditing || !isUnlocked || !vaultLoaded) return
        const phase = UndoManager.phase, branch = UndoManager.branch, generation = vaultGeneration
        const identity = run(() => core("refund_vault_identity"))
        if (identity === undefined) return
        const args = Object.assign({}, pair, { action: action, token: token === undefined ? null : token,
            vault_identity: identity })
        refundEditing = true
        UndoManager.busy = true
        const failed = message => {
            if (generation !== vaultGeneration) return
            refundEditing = false; UndoManager.busy = false
            errorMessage = message
            refundLinksRevision++
        }
        try { coreAsync("edit_refund", args, result => {
            if (generation !== vaultGeneration) return
            refundEditing = false; UndoManager.busy = false
            if (!result.changed) return
            const inverse = action === "unlink" ? "restore" : "unlink"
            const undoToken = result.token
            // the inverse unlink names the revision this call produced (compare-and-set)
            const inversePair = inverse === "unlink" && result.changed_ms !== null && result.changed_ms !== undefined
                ? Object.assign({}, pair, { changed_ms: result.changed_ms }) : pair
            UndoManager.register(action === "unlink" ? qsTr("Verknüpfung aufheben") : qsTr("Erstattung zuordnen"), () => {
                if (vaultGeneration === generation) changeRefundLink(inversePair, inverse, undoToken)
            }, phase, branch)
            // without the setting documentation only (#714): sums stay, only the list markers change
            refundLinksRevision++
            if (netRefundsInStats) reloadStatistics()
            else reloadBookings()
        }, failed) } catch (e) { failed(e.message) }
    }
    /// RefundGroupSheet (#3399): `link` assigns the selection to one counterpart in one core
    /// step; the undo step it registers unlinks exactly the pairs it created, its redo restores
    /// them. `done(result)` gets the core's answer (`linked`, `skipped`).
    function changeRefundGroup(request, action, done) {
        if (refundEditing || !isUnlocked || !vaultLoaded) return
        const phase = UndoManager.phase, branch = UndoManager.branch, generation = vaultGeneration
        const identity = run(() => core("refund_vault_identity"))
        if (identity === undefined) return
        refundEditing = true
        UndoManager.busy = true
        const failed = message => {
            if (generation !== vaultGeneration) return
            refundEditing = false; UndoManager.busy = false
            errorMessage = message
            refundLinksRevision++
        }
        try { coreAsync("edit_refund_group", Object.assign({}, request, { action: action, vault_identity: identity }), result => {
            if (generation !== vaultGeneration) return
            refundEditing = false; UndoManager.busy = false
            // a pair that failed stops the run: the pairs done before it stay undoable
            if (result.error) errorMessage = result.error
            if (done) done(result)
            if (!result.pairs.length) return
            const inverse = action === "unlink" ? "restore" : "unlink"
            UndoManager.register(action === "unlink" ? qsTr("Verknüpfung aufheben") : qsTr("Erstattung zuordnen"), () => {
                if (vaultGeneration === generation) changeRefundGroup({ pairs: result.pairs }, inverse)
            }, phase, branch)
            refundLinksRevision++
            if (netRefundsInStats) reloadStatistics()
            else reloadBookings()
        }, failed) } catch (e) { failed(e.message) }
    }
    readonly property var colorPalette: core("account_color_palette")
    /// AccountColorNames.names
    readonly property var colorNames: ({
        "#2563EB": qsTr("Blau"), "#D97706": qsTr("Bernstein"), "#059669": qsTr("Grün"), "#DB2777": qsTr("Pink"),
        "#7C3AED": qsTr("Violett"), "#0891B2": qsTr("Cyan"), "#DC2626": qsTr("Rot"), "#65A30D": qsTr("Limette"),
        "#C026D3": qsTr("Fuchsia"), "#EA580C": qsTr("Orange"), "#4F46E5": qsTr("Indigo"), "#0D9488": qsTr("Petrol"),
        "#CA8A04": qsTr("Gelb"), "#92400E": qsTr("Braun"), "#475569": qsTr("Schiefer")
    })
    /// ColorChoices.extras: offered in the picker only, never handed out as default colours
    /// (the core assigns defaults by palette slot, so extending it would recolour accounts).
    readonly property var colorExtras: ["#CA8A04", "#92400E", "#475569"]
    /// ColorChoices.swatches: the core palette plus the extras.
    readonly property var colorSwatches: {
        const p = colorPalette.map(h => h.toUpperCase())
        return p.concat(colorExtras.filter(h => p.indexOf(h) < 0))
    }
    /// ColorChoices.customColors: colours in use on accounts, groups and categories that are
    /// not swatches, most used first (ties: first seen), at most 14 (two rows).
    readonly property var customColors: {
        const used = allAccounts.map(a => a.color_hex).concat(userGroups.map(g => g.color_hex), categories.map(c => c.color_hex))
        const count = {}, order = []
        for (const raw of used) {
            const hex = (raw || "").trim().toUpperCase()
            if (hex === "" || colorSwatches.indexOf(hex) >= 0) continue
            if (count[hex] === undefined) { order.push(hex); count[hex] = 0 }
            count[hex]++
        }
        return order.map((h, i) => ({ h: h, i: i })).sort((a, b) => count[b.h] - count[a.h] || a.i - b.i).slice(0, 14).map(x => x.h)
    }
    /// AppModel+Editing.swift › removeColor: accounts go back to their default colour, groups to
    /// none, and a category (it always has a colour) takes its parent's, a main category slate grey.
    function removeColor(old) {
        old = old.toUpperCase()
        const matches = hex => (hex || "").toUpperCase() === old
        for (const a of allAccounts.slice()) if (matches(a.color_hex)) setAccountColor(a.id, null)
        for (const g of userGroups.slice()) if (matches(g.color_hex)) setUserGroupColor(g, null)
        const byID = {}
        for (const c of categories) if (byID[c.id] === undefined) byID[c.id] = c
        for (const c of categories.slice()) if (matches(c.color_hex)) {
            const p = c.parent_id !== null && byID[c.parent_id] ? byID[c.parent_id].color_hex : ""
            setCategoryColor(c.id, p && !matches(p) ? p : colorExtras[2])
        }
    }

    function reloadRules() {
        if (!isUnlocked) return
        loadOffMain("rules", () => [["list_rules"]], r => { rules = r[0] })
    }
    /// The rule editor reads `rules` right away (priority of a new rule).
    function reloadRulesNow() {
        if (!isUnlocked) return
        cancelLoad("rules")
        run(() => { rules = core("list_rules") })
    }
    function categoryByID(id) { return id === null || id === undefined ? null : (categories.find(c => c.id === id) || null) }

    /// One category for several bookings (multiple selection).
    /// A split booking gets no category of its own (#1662): `setCategoryFor` asks first
    /// (CategoryDialogs.qml), then replaces the split. { list, categoryID } or null.
    property var splitCategoryRequest: null
    /// `categoryName`: for a category created this moment, before `categories` has it.
    function setCategoryFor(list, categoryID, replaceSplits, categoryName, skippedZero) {
        let skipped = skippedZero || 0
        if (categoryID !== null && !replaceSplits) {
            // a booking of 0 € exists only through its parts: it never gets a category of its own
            const zero = list.filter(b => b.split_count > 0 && b.amount_cents === 0)
            skipped = zero.length
            list = list.filter(b => !zero.includes(b))
            if (list.some(b => b.split_count > 0)) {
                // the note on skipped ones follows the answer, never as a second dialog
                const c = categoryByID(categoryID)
                splitCategoryRequest = { list: list, categoryID: categoryID, skippedZero: skipped,
                                         name: categoryName || (c ? c.name : "") }
                return
            }
        }
        if (skipped > 0) errorMessage = qsTr("Eine Buchung über 0 € besteht nur aus ihren Teilen und bekommt keine eigene Kategorie.")
        if (!list.length) return
        run(() => {
            for (const b of list)
                core(categoryID !== null && b.split_count > 0 ? "replace_split_with_category" : "set_transaction_category",
                     { transaction_id: b.id, category_id: categoryID })
        })
        reloadAccounts(); reloadCategories(); reloadBookings(); reloadPlanning()
        if (categoryID !== null && list.some(b => b.split_count > 0)) reloadLoans()
        // rule counts and the investment dashboard (Swift: rulesStale / dashboardStale)
        if (showRuleEditor) reloadRules()
        if (scope === "Investments") reloadDashboard()
    }

    /// `bookings`: the bookings of the row menu's „Neue Kategorie …“ get the new category.
    /// False when the category could not be created (`errorMessage` says why, #3053).
    function createCategory(name, parent, symbol, color, bookings) {
        const id = run(() => core("create_category", { name: name, parent_id: parent, sf_symbol: symbol, color_hex: color }))
        reloadCategories()
        // through the question for split bookings (#1662): the loaded row where there is one, else
        // the menu's copy (a row the list dropped meanwhile still knows its parts)
        if (id !== undefined && bookings && bookings.length)
            setCategoryFor(bookings.map(b => bookingByID(b.id) || b), id, false, name)
        return id !== undefined
    }
    /// Changes one property of a category and keeps the others (the core only
    /// updates a category as a whole).
    /// true when the core took the change
    function editCategory(id, change) {
        const c0 = categoryByID(id)
        if (!c0) return false
        const c = Object.assign({}, c0)
        change(c)
        if (!run(() => { core("update_category", { id: c.id, name: c.edit_name, parent_id: c.parent_id, sf_symbol: c.sf_symbol, color_hex: c.color_hex }); return true })) return false
        // categories reload off the GUI thread: patch the local copy at once, so a second quick
        // edit (symbol, then colour) starts from this one and does not write the old value back
        categories = categories.map(x => x.id === c.id ? Object.assign({}, x, { name: c.edit_name !== c0.edit_name ? c.edit_name : x.name, edit_name: c.edit_name, parent_id: c.parent_id, sf_symbol: c.sf_symbol, color_hex: c.color_hex }) : x)
        reloadCategories()
        reloadBookings() // the booking list shows a category's name, symbol and colour
        reloadPlanning() // budget cards show name, symbol, colour and the parent
        return true
    }
    /// true when the name was saved
    function renameCategory(id, name) {
        const t = (name || "").trim()
        if (t === "") return false
        return editCategory(id, c => { c.edit_name = t })
    }
    /// "Verschieben nach ▸": under another category, or to the top level (null).
    function moveCategory(id, parent) {
        editCategory(id, c => { c.parent_id = parent })
        if (parent !== null) SidebarModel.expandCategoryPath(parent) // keep it in view, also inside a folded main category (#633)
    }
    /// „Rolle in Auswertungen“ (#931): the role a category counts as; null = inherit from its parent.
    /// The role changes how its bookings count, so every figure reloads.
    /// The entry already checked changes nothing: a new stamp would turn a role nobody chose
    /// into a choice, which imports and updates then leave alone (ADR 0003).
    function setCategoryRole(id, role) {
        const cur = categoryByID(id)
        if (!cur || (cur.role ?? null) === (role ?? null)) return
        if (!run(() => { core("set_category_role", { category_id: id, role: role }); return true })) return
        // categories reload off the GUI thread: patch the local copy at once, so the menu opened
        // again and „Duplizieren“ see the new role before the reload arrives (as in editCategory)
        categories = categories.map(x => x.id === id ? Object.assign({}, x, { role: role }) : x)
        reloadAll()
    }
    function categoryRoleChoices(c) {
        const cur = categoryByID(c.id) || c
        return coreOrNull("category_role_choices", {
            role: cur.role ?? null, inherited_role: cur.inherited_role,
            has_parent: cur.parent_id !== null && cur.parent_id !== undefined
        }) || []
    }
    function setCategorySymbol(id, symbol) { editCategory(id, c => { c.sf_symbol = symbol }) }
    function setCategoryColor(id, hex) { editCategory(id, c => { c.color_hex = hex }) }
    /// Where a category can move: every category except itself and its own sub-categories.
    function categoryMoveTargets(id) {
        const byID = {}
        for (const c of categories) byID[c.id] = c
        return categories.filter(c => {
            let cur = c.id
            for (let steps = 0; cur !== null && cur !== undefined && steps < 64; steps++) {
                if (cur === id) return false
                cur = byID[cur] ? byID[cur].parent_id : null
            }
            return true
        })
    }
    function categoryPath(id) { const c = categoryByID(id); return c ? c.path : null }
    function deleteCategory(id) {
        run(() => core("delete_category", { id: id }))
        if (sidebarSelection === "category:" + id) sidebarSelection = "all"
        reloadAll()
    }

    // PlanningUI.swift › AppModel extension
    function setBudget(cents, categoryID) {
        run(() => core("set_category_budget", { category_id: categoryID, budget_cents: cents }))
        reloadCategories(); reloadPlanning()
    }
    /// parseAmountToCents(text:): null when not a valid amount.
    function parseCents(text) {
        try { return core("parse_amount_to_cents", { text: text }) } catch (e) { return null }
    }
    /// `done(null)` = could not be read – not the same as "not split".
    function splitEditorData(booking, done) {
        if (!booking) { done(null); return }   // not known (any more)
        coreAsync("split_editor_data", { transaction_id: booking.id }, done, () => done(null))
    }
    /// Error text, or "" on success. Through `run()`, so the held bookings show the new parts;
    /// the error goes to the sheet, not the alert.
    function saveSplits(parts, booking) {
        let failed = ""
        run(() => { try { core("set_transaction_splits", { transaction_id: booking.id, splits: parts }) } catch (e) { failed = e.message } })
        if (failed !== "") return failed
        refundLinksRevision++
        reloadBookings(); reloadCategories(); reloadAccounts(); reloadPlanning()
        // splitting drops a loan link a rule made (#1662)
        reloadLoans()
        return ""
    }
    /// openSplit(_:percent:) (#1663): opens „Umsatz aufteilen“; `percent` puts that share of the
    /// booking into the second part of a booking that is not split yet.
    function openSplit(b, percent) {
        if (!b) return
        splitPresetPercent = percent === undefined ? null : percent
        holdBooking(b)
        splitBookingID = b.id
    }
    /// Amounts cross the QML bridge as strings to preserve exact cents.
    function splitDraft(bookingCents, texts) {
        return coreOrNull("calculate_split_draft", { booking_cents: bookingCents, split_off_texts: texts })
    }
    function splitShareCents(total, numerator, denominator) {
        return coreOrNull("split_share_cents", { total_cents: total, numerator: numerator, denominator: denominator })
    }

    function newRuleDraft(booking) {
        const b = booking || null
        const firstSub = categories.find(c => c.depth > 0)
        const known = b && b.merchant && b.merchant.known
        return {
            id: 0,
            name: b ? b.merchant.name : qsTr("Neue Regel"),
            category_id: b && b.category_id !== null ? b.category_id : (firstSub ? firstSub.id : (categories.length ? categories[0].id : 0)),
            field: b ? "Counterparty" : "Any",
            match_kind: "Keyword",
            pattern: b ? (known ? b.merchant.name : b.counterparty.split(" ").filter(x => x !== "").slice(0, 2).join(" ")) : "",
            case_sensitive: false,
            // Direction follows the booking (#295): a rule made from an income
            // must not also categorise the outgoing transfers to the same payee.
            min_amount_cents: b && b.amount_cents > 0 ? 1 : null,
            max_amount_cents: b && b.amount_cents < 0 ? 0 : null,
            account_ids: [],   // all accounts (#562)
            priority: rules.reduce((m, r) => Math.max(m, r.priority), 0) + 10,
            enabled: true,
            match_count: 0
        }
    }
    function openRuleEditor(booking) {
        reloadRulesNow()
        ruleDraft = booking ? newRuleDraft(booking) : null
        showRuleEditor = true
    }
    /// The id of the saved rule, else null (error shown). Applies just this rule, to the
    /// uncategorised bookings or to all (the scope question of „Speichern & anwenden“),
    /// and reports the changed bookings; a failed apply keeps the saved rule.
    function saveRule(rule, onlyUncategorized) {
        let id
        try {
            id = core("save_rule", { rule: rule })
        } catch (e) {
            errorTitle = qsTr("Regel konnte nicht gespeichert werden")
            errorMessage = e.message
            return null
        }
        let changed = null
        let applyError = null
        try {
            changed = core("apply_rule", { rule_id: id, only_uncategorized: onlyUncategorized })
        } catch (e) {
            applyError = e
        }
        // the editor reads the saved rule (its new id) right away: rules now, the rest async
        reloadRulesNow()
        reloadAll()
        if (applyError !== null) {
            errorTitle = qsTr("Regel gespeichert, Anwenden fehlgeschlagen")
            errorMessage = applyError.message
        } else if (changed === 0) {
            const why = ruleSkipSummary(id, onlyUncategorized)
            toast = why ? qsTr("Regel gespeichert – keine Buchungen geändert. Übersprungen: %1.").arg(why)
                        : qsTr("Regel gespeichert – keine Buchungen geändert")
        } else {
            toast = qsTr("Regel gespeichert – geänderte Buchungen: %1").arg(changed)
        }
        return id
    }
    /// Why a rule that changed nothing left its hits alone (#2376), as "3 gesplittet, 1 schon
    /// kategorisiert"; "" when it skipped none (or the question failed: the plain message stands).
    function ruleSkipSummary(id, onlyUncategorized) {
        let s
        try {
            s = core("rule_skipped_matches", { rule_id: id, only_uncategorized: onlyUncategorized })
        } catch (e) {
            return ""
        }
        const parts = []
        if (s.archived_account > 0) parts.push(qsTr("%1 in archivierten Konten").arg(s.archived_account))
        if (s.split > 0) parts.push(qsTr("%1 gesplittet").arg(s.split))
        if (s.already_applied > 0) parts.push(qsTr("%1 schon durch diese Regel zugeordnet").arg(s.already_applied))
        if (s.already_categorized > 0) parts.push(qsTr("%1 schon kategorisiert").arg(s.already_categorized))
        if (s.higher_priority > 0) parts.push(qsTr("%1 durch eine Regel mit höherer Priorität").arg(s.higher_priority))
        return parts.join(", ")
    }
    function deleteRule(id) {
        run(() => core("delete_rule", { rule_id: id }))
        reloadAll()
    }
    /// `{ matches, error }` of the live preview.
    function preview(rule) {
        try { return { matches: core("preview_rule", { rule: rule, limit: 200 }), error: "" } }
        catch (e) { return { matches: [], error: e.message } }
    }
    function applyAllRules() {
        run(() => {
            const n = core("apply_rules", { only_uncategorized: false })
            toast = qsTr("Regeln angewendet – %1 Buchungen neu zugeordnet").arg(n)
        })
        reloadAll()
    }


    // MARK: - Import & export

    /// (demo, `--demo-sheet moneymoney`) canned preview so the sheet can be shown without a file.
    property var demoImportPreview: null
    /// (demo, `--demo-sheet moneymoney-db`) canned database preview with invented data.
    property var demoDbPreview: null
    /// Enable Banking connections the last MoneyMoney import set up, with the
    /// accounts to link to the user's application.
    property var psd2LinkHints: []
    property bool showPrintSheet: false
    // Umsatz-Export (PDF / CSV / CAMT.053): ExportSheet.qml, logic in BookingExport.qml.
    property bool showExportSheet: false
    /// When set, the export sheet defaults to these booking ids (context menu).
    property var exportBookingIDs: null
    property bool exportPreferSelection: false
    /// Account ids a sidebar context menu opened the export for (#2400): ExportSheet
    /// pre-ticks exactly these and clears the property when it closes.
    property var exportAccountScope: null
    /// A built export file waiting for the save dialog (Main.qml).
    property var exportSaveRequest: null
    /// Built export files (one per account) waiting for the folder dialog (Main.qml).
    property var exportFolderRequest: null
    /// AppModel+Loading.swift › exportAllowed (#2100, #2126): bookings may leave the app (export file,
    /// printout or its PDF) only while privacy mode is off and the vault is open – privacy mode hides
    /// amounts and personal data on screen, so no file or report may carry them (CWE-200). Checked when
    /// a dialog opens and again right before a file is handed over or a report is built.
    readonly property bool exportAllowed: !PrivacyMode.enabled && isUnlocked
    /// Strg+P, the command palette, the print demo sheet.
    function openPrintSheet() {
        if (!exportAllowed) return
        showPrintSheet = true
    }
    /// Opens the export dialog; `selection`: use the current multi-/single selection (context menu).
    function openBookingExport(selection) {
        if (!exportAllowed) return
        exportAccountScope = null
        if (selection) {
            exportBookingIDs = Object.keys(selectedBookingIDs).map(Number)
            if (!exportBookingIDs.length && selectedBookingID !== null) exportBookingIDs = [selectedBookingID]
            exportPreferSelection = exportBookingIDs.length > 0
        } else {
            exportBookingIDs = null
            exportPreferSelection = false
        }
        showExportSheet = true
    }
    /// Opens the export dialog for a fixed set of accounts (sidebar context menu, #2400):
    /// the sheet pre-ticks exactly these and leaves the remembered choice alone.
    function openBookingExportForAccounts(ids) {
        if (!exportAllowed || !ids || !ids.length) return
        exportBookingIDs = null
        exportPreferSelection = false
        exportAccountScope = ids.slice()
        showExportSheet = true
    }

    /// Opens the MoneyMoney import. An import belongs in the own vault, so the
    /// demo data an empty vault starts with is left first.
    function openMoneyMoneyImport() {
        if (isDemo && !optionDemoSeed) showOwnVault()
        showMoneyMoneyImport = true
    }

    function finishMoneyMoneyImport(r) {
        reloadAll()
        if (r.account_created) sidebarSelection = "account:" + r.account_id
        toast = qsTr("Import: %1 Buchungen importiert").arg(r.imported)
            + (r.enriched > 0 ? qsTr(", %1 ergänzt").arg(r.enriched) : "")
            + (r.duplicates > 0 ? qsTr(", %1 bereits vorhanden").arg(r.duplicates) : "")
    }

    function finishMoneyMoneyDbImport(r) {
        reloadAll()
        if (r.psd2_connections.length) psd2LinkHints = r.psd2_connections
        toast = qsTr("Import: %1 Buchungen in %2 Konten importiert").arg(r.bookings_new).arg(r.accounts_created + r.accounts_merged)
            + (r.bookings_duplicates > 0 ? qsTr(", %1 bereits vorhanden").arg(r.bookings_duplicates) : "")
    }

    // Printing (GitHub #53)

    /// Everything the list shows (account, period, search, scope, status) without the list limit,
    /// handed to `done` (null: nothing to print). Linux: loaded off the GUI thread, a list over
    /// years held the window for seconds.
    function printSource(done) {
        if (!isUnlocked) { done(null); return }
        const filter = currentFilter()
        filter.limit = 0
        const gen = vaultGeneration
        coreAsync("list_transactions", { filter: filter }, page => {
            if (gen !== vaultGeneration) { done(null); return }
            // with the KPI share of every row: the printout takes income and expenses from the core
            withKpi(page.transactions, filter, gen, bookings => done(printReportOf({ transactions: bookings }, filter)), e => {
                if (e) {
                    errorTitle = qsTr("Drucken nicht möglich")
                    errorMessage = parseCoreError(e).message
                }
                done(null)
            })
        }, err => {
            // a failure from a vault that is no longer shown must not raise (or replace) an error
            if (gen === vaultGeneration) {
                errorTitle = qsTr("Drucken nicht möglich")
                errorMessage = parseCoreError(err).message
            }
            done(null)
        })
    }
    /// `done(bookings)`: the bookings with their `kpi` (`BookingKpiShare`, ADR 0003), split
    /// bookings narrowed by `filter` as in the printout (#1662), read off the GUI thread;
    /// `failed("")` for a vault that is no longer shown.
    function withKpi(bookings, filter, gen, done, failed) {
        coreAsync("booking_kpi_shares_for_filter", { ids: bookings.map(b => b.id), filter: filter }, shares => {
            if (gen !== vaultGeneration) { failed(""); return }
            const byId = {}
            for (const s of shares) byId[s.booking_id] = s
            for (const b of bookings) b.kpi = byId[b.id] || null
            done(bookings)
        }, e => failed(gen !== vaultGeneration ? "" : e))
    }

    /// The dialog's rows (with their KPI share for its live totals) and what the printout's
    /// header names; `filter` is the query the core reads the report with (`printRequest`).
    function printReportOf(page, filter) {
        const rows = page.transactions.map(b => PrintReport.rowFromBooking(b))
        // The list's own income/expense filter is named in the printout header.
        const notes = directionFilter === "Income" ? [PrintReport.directionTitle("income")]
                    : directionFilter === "Expense" ? [PrintReport.directionTitle("expenses")] : []
        // and the tag filter (#228), as far as this list applies it
        const tagNote = TagFilter.noteFor(filter)
        if (tagNote !== "") notes.push(tagNote)
        return { title: title, period_label: periodTitle, rows: rows, filter: filter, filter_notes: notes }
    }

    /// The core's print/PDF request (`BookingPrintRequest`, #3066): the bookings of `filter`
    /// narrowed to `bookingIds`, laid out on A4 (the print dialog picks the paper only after
    /// the report is rendered) in the UI's number and date format.
    /// `options`: PrintSheet's choices (direction/logo as "all"/"header" …).
    function printRequest(filter, bookingIds, options, title, periodLabel, notes, logoUrl) {
        const now = new Date()
        const enums = { all: "All", income: "Income", expenses: "Expenses", off: "Off", header: "Header", watermark: "Watermark" }
        return {
            filter: filter, booking_ids: bookingIds,
            options: { show_category: !!options.show_category, show_note: !!options.show_note,
                       show_totals: !!options.show_totals, group_by_account: !!options.group_by_account,
                       show_current_balance: !!options.show_current_balance,
                       show_daily_balance: !!options.show_daily_balance, first_line_only: !!options.first_line_only,
                       direction: enums[options.direction] || "All", newest_first: !!options.newest_first,
                       logo: enums[options.logo] || "Off", statement_style: !!options.statement_style,
                       hide_period_balances: !!options.hide_period_balances },
            paper: { width_mm: 210, height_mm: 297 },
            format: Fmt.reportFormat(),
            title: title, period_label: periodLabel, filter_notes: notes,
            generated_date: Fmt.iso(now), generated_time: now.toLocaleTimeString(Qt.locale(), "HH:mm"),
            logo_url: logoUrl || null
        }
    }

    /// PrintSheet › print(): the report of the selected rows to the print dialog. The core
    /// writes the report (`print_booking_report`, off the GUI thread), QtWebEngine lays it out
    /// like WebKit on the Mac (Main.qml › WebPrinter.qml renders `printJob` into a PDF), then
    /// finishPrintJob() hands the PDF to the print dialog.
    /// One owner at a time: print and PDF export (BookingExport.renderPdf) share this slot and
    /// WebPrinter.qml; a second job is refused with `printBusyMessage()` while it is set.
    property var printJob: null   // { html, path, job_name } while the report is rendered
    property int printRequests: 0
    function printBusyMessage() { return qsTr("Ein Druck oder PDF-Export läuft gerade. Bitte warten Sie, bis er fertig ist.") }
    /// Linux: the notice of the report on its way is drawn first (`printJob` without html),
    /// then the core builds the report (seconds for some thousand bookings).
    function printReport(report, options) {
        // never a report of hidden data (AppModel.exportAllowed), also when switched on meanwhile
        if (!exportAllowed) return
        if (printJob) {
            errorTitle = qsTr("Drucken nicht möglich")
            errorMessage = printBusyMessage()
            return
        }
        if (!printPdfSupported()) return
        const token = ++printRequests
        printJob = { pages: PrintReport.pageEstimate(report.rows.length), token: token }
        const gen = vaultGeneration
        const request = printRequest(report.filter, report.rows.map(r => r.id), options, report.title,
                                     report.period_label, report.filter_notes, "qrc:/qt/qml/GiroCrab/assets/app-icon.png")
        coreAsync("print_booking_report", { request: request }, r => {
            // another job or none since then (cancelled, a vault switch): this report goes
            if (!printJob || printJob.token !== token) return
            // it arrives after the sheet closed: privacy mode, a lock or a switch since then builds no job
            if (!exportAllowed || gen !== vaultGeneration) { printJob = null; return }
            const tmp = decodeURIComponent(String(StandardPaths.writableLocation(StandardPaths.TempLocation)).replace(/^file:\/\//, ""))
            printJob = {
                pages: PrintReport.pageEstimate(r.booking_count),
                html: r.html,
                path: tmp + "/girocrab-druck-" + Date.now() + ".pdf",
                job_name: "GiroCrab – " + r.title + " – " + r.period_label,
                generation: gen
            }
        }, e => {
            if (!printJob || printJob.token !== token) return
            printJob = null
            // a failure from a vault that is no longer shown must not raise an error
            if (gen !== vaultGeneration) return
            errorTitle = qsTr("Drucken nicht möglich")
            errorMessage = parseCoreError(e).message
        })
    }
    /// Whether a rendered PDF can go to a printer (Qt's PDF image plugin); says why not otherwise.
    function printPdfSupported() {
        let supported = false
        try { supported = core("print_pdf_supported") } catch (e) {}
        if (!supported) {
            errorTitle = qsTr("Drucken nicht möglich")
            errorMessage = qsTr("Zum Drucken fehlt das PDF-Modul von Qt (Paket „qt6-image-formats-plugin-pdf“).")
        }
        return supported
    }
    /// WebPrinter.qml is done (or could not be loaded): print dialog, or the reason it failed.
    /// Removes a rendered report that is not printed; a removal that fails is said (the report would
    /// stay in the temp folder).
    function discardPrintPdf(path) {
        try { core("save_export_file", { from_path: path, discard: true }) }
        catch (e) { errorTitle = qsTr("Drucken nicht möglich"); errorMessage = parseCoreError(e).message }
    }
    function finishPrintJob(ok, failure) {
        const job = printJob
        printJob = null
        if (!job) return
        // rendered for a vault that is no longer shown (locked or switched meanwhile): nothing of it
        // leaves the app, neither to the printer nor as an export file
        if (job.generation !== vaultGeneration) {
            discardPrintPdf(job.path)
            // a PDF export still waits for its answer: it ends, without a file and without a message
            if (job.done) job.done(false, null, "")
            return
        }
        if (job.done) { job.done(ok, failure, job.path); return }   // PDF export (BookingExport.qml)
        if (!ok) {
            errorTitle = qsTr("Drucken nicht möglich")
            errorMessage = failure || qsTr("Der Bericht konnte nicht gesetzt werden.")
            return
        }
        // rendering took a moment: privacy mode or a lock since then sends nothing to the printer,
        // and the rendered PDF goes (AppModel.exportAllowed)
        if (!exportAllowed) { discardPrintPdf(job.path); return }
        try {
            core("print_pdf", { path: job.path, job_name: job.job_name })
        } catch (e) {
            errorTitle = qsTr("Drucken nicht möglich")
            errorMessage = e.message
        }
    }

    /// Invented MoneyMoney database (public example IBANs, fictional names) for
    /// `--demo-sheet moneymoney-db` screenshots.
    function demoMoneyMoneyDbPreview(existingGiro) {
        function acc(id, name, bank, code, o) {
            return {
                mm_id: id, name: name, iban: o.iban || "", account_number: o.number || "", currency: o.currency || "EUR",
                bank_code: code, bank_name: bank, owner: "Max Mustermann", group_name: o.group !== undefined ? o.group : "Privat",
                mm_bank_id: o.bankId, is_portfolio: !!o.portfolio, suggested_kind: o.kind,
                existing_account_id: o.existing ? o.existing.id : null, existing_account_name: o.existing ? o.existing.name : null,
                booking_count: o.count, pending_count: o.pending || 0, holding_count: o.portfolio ? 3 : 0, notes_count: 0,
                first_date: o.from || null, last_date: o.to || null, statement_count: o.kind === "Checking" ? 48 : 0,
                computed_balance_cents: o.balance, balance_source: "Anfangssaldo laut Saldenverlauf der Datenbank + Umsätze"
            }
        }
        const accounts = [
            acc(1, "Girokonto", "comdirect", "20041111", { iban: "DE89370400440532013000", kind: "Checking", existing: existingGiro,
                count: 4812, pending: 3, from: "2009-04-01", to: "2026-11-09", balance: 324518, bankId: 1 }),
            acc(2, "Visa-Karte", "comdirect", "20041111", { number: "4871 •••• 1234", kind: "CreditCard", count: 1204, pending: 2,
                from: "2011-02-14", to: "2026-11-08", balance: -41290, bankId: 1 }),
            acc(3, "Tagesgeld", "1822direkt", "50050201", { iban: "DE02120300000000202051", kind: "Savings", count: 96,
                from: "2014-06-30", to: "2026-10-31", balance: 1250000, group: "Sparen", bankId: 2 }),
            acc(4, "Depot", "comdirect", "20041111", { number: "123456789", kind: "Brokerage", portfolio: true, count: 0,
                balance: 0, group: "Sparen", bankId: 1 }),
            acc(5, "PayPal", "PayPal", "", { number: "max@example.com", kind: "PaymentService", count: 640,
                from: "2013-08-02", to: "2026-11-05", balance: 2345, bankId: 3 }),
            acc(6, "Reisekasse USD", "Musterbank", "12345678", { number: "1000200", currency: "USD", kind: "Checking", count: 38,
                from: "2019-07-10", to: "2025-09-22", balance: 31075, group: "", bankId: 4 }),
            acc(7, "C24 Smartkonto", "C24 Bank", "50024024", { iban: "DE02500105170137075030", kind: "Checking", count: 57,
                from: "2024-03-01", to: "2026-11-07", balance: 184012, bankId: 5 })
        ]
        function direct(via, kind, key) { return { via: via, connector: kind, key: key, psd2_bank: null } }
        function bank(id, code, name, login, customer, connector, pin, count, options) {
            return { mm_id: id, bank_code: code, name: name, login_name: login, customer_id: customer, connector: connector,
                     existing_connection_id: null, account_count: count, connection_options: options }
        }
        let psd2 = []
        try { psd2 = core("psd2_catalog") } catch (e) {}
        const banks = [
            bank(1, "20041111", "comdirect", "12345678", "12345678", "Comdirect", true, 3, [direct("OwnApi", "Comdirect", "comdirect")]),
            bank(2, "50050201", "1822direkt", "max.mustermann", "", "Direkt1822", true, 1, [direct("FinTs", "Direkt1822", "direkt1822")]),
            bank(3, "", "PayPal", "max@example.com", "", "PayPal", false, 1, [direct("OwnApi", "PayPal", "paypal")]),
            bank(4, "12345678", "Musterbank", "mustermann", "", null, false, 1, []),
            // no own connector, but reachable through Enable Banking (PSD2)
            bank(5, "50024024", "C24 Bank", "max.mustermann", "", null, false, 1, psd2.filter(b => b.aspsp === "C24").map(b => ({
                via: "EnableBanking", connector: "EnableBanking", key: "enablebanking:" + b.country + ":" + b.aspsp, psd2_bank: b })))
        ]
        const categories = ["Gehalt", "Haushalt › Lebensmittel", "Haushalt › Drogerie", "Wohnen › Miete", "Wohnen › Nebenkosten › Strom",
                            "Mobilität › Tanken", "Mobilität › ÖPNV", "Freizeit › Restaurants", "Freizeit › Sport", "Versicherungen",
                            "Steuern", "Reisen", "Abos", "Gesundheit", "Geschenke", "Sparen"]
        const statements = accounts.reduce((s, a) => s + a.statement_count, 0)
        return {
            accounts: accounts, banks: banks, category_paths: categories,
            total_bookings: accounts.reduce((s, a) => s + a.booking_count, 0),
            pending_bookings: 5, notes_count: 312, split_parts: 14,
            date_range_start: "2009-04-01", date_range_end: "2026-11-09", replaces_starter_categories: true, ambiguous_category_paths: [],
            database_path: "Finanzdaten.sqlite", statement_count: statements, statements_dir: "Statements",
            statements_found: statements, statements_bytes: 38400000, transfer_template_count: 4
        }
    }

    /// What the result looks like, for the demo (nothing is read or stored).
    function demoMoneyMoneyDbResult(p, statements, psd2) {
        return {
            accounts_created: p.accounts.length, accounts_merged: 0, groups_created: 2, bookings_new: p.total_bookings,
            bookings_duplicates: 0, bookings_enriched: 0, pending_skipped: p.pending_bookings, notes_imported: p.notes_count,
            categories_created: p.category_paths.length, connections_created: 4, connections_existing: 0,
            banks_skipped_unsupported: 1, banks_skipped_names: ["Musterbank"], documents_imported: statements ? p.statements_found : 0,
            documents_existing: 0, documents_missing: 0, documents_mismatched: 0, documents_too_large: 0, documents_unlisted: 0,
            holdings_imported: 3, rules_created: 0, rules_disabled: 0,
            transfer_templates_created: p.transfer_template_count, transfer_templates_existing: 0, transfer_templates_skipped: 0,
            account_checks: p.accounts.map(a => ({
                mm_id: a.mm_id, account_id: 0, name: a.name, currency: a.currency, mm_bookings: a.booking_count,
                found_bookings: a.booking_count, deleted_bookings: 0, other_bookings: 0,
                mm_balance_cents: a.computed_balance_cents, mm_balance_shown: true,
                girocrab_balance_cents: a.computed_balance_cents, balance_from_bank: false, ok: true })),
            psd2_connections: psd2,
            booking_issues: [{ mm_account_key: p.accounts.length > 0 ? String(p.accounts[0].mm_id) : "",
                               account: p.accounts.length > 0 ? p.accounts[0].name : "", booking_date: "2026-03-07", amount_cents: -15000,
                              currency: "EUR", name: "Kaufhaus Muster", kind: "SplitSumDiffers" }]
        }
    }

    // MARK: - SEPA-Überweisung

    /// TransferDraft (AppModel.swift). Replaced as a whole (`setDraft`) so bindings update.
    function newTransferDraft(accountID) {
        const t = new Date(); t.setDate(t.getDate() + 1)
        return { account_id: accountID === undefined ? null : accountID,
                 // Umbuchung: name and IBAN come from an own account (#881); kept in the draft so the
                 // batch sheet's switch can open the form in this mode.
                 ownTransfer: false, name: "", iban: "", bic: "", amountText: "",
                 purpose: "", pin: "",
                 // SEPA Instant: off by default; if the bank declines, nothing is sent automatically.
                 instant: false,
                 // Terminüberweisung: `executionDate` (YYYY-MM-DD) is sent when on (FinTS only).
                 scheduled: false, executionDate: Fmt.iso(t),
                 // Filled from a `girocrab://transfer` link: the form warns that another app or a
                 // web page chose the recipient. A new draft starts without it.
                 fromLink: false }
    }
    property var transferDraft: newTransferDraft(null)
    function setDraft(patch) { transferDraft = Object.assign({}, transferDraft, patch) }
    /// `YYYY-MM-DD` for the core, or null when not scheduled.
    function executionDateISO(d) { d = d || transferDraft; return d.scheduled && !d.instant ? d.executionDate : null }
    property bool showTransferSheet: false
    property string transferError: ""
    /// Instant was not possible and nothing was sent: the bank's reason (null = none).
    property var transferInstantDeclined: null
    /// The order reached the bank but its result is unclear: { reason, end_to_end_id }.
    property var transferUnknown: null
    property bool transferBusy: false
    /// Handle of the running TransferSession (src/sessions.rs).
    property var activeTransfer: null
    onActiveTransferChanged: activeTransferComparison = null
    /// TanComparisonHint.swift › TanComparison (#949): amount and recipient IBAN as sent to the
    /// bank, frozen when the order was sent: { iban, ibanPrefix, endCharacters, amount }.
    property var activeTransferComparison: null
    /// What the TAN sheet asks the user to compare (#949): only for the TAN of a single transfer or
    /// of a standing order that was sent (#1475), never for its login SCA, a batch, a direct debit
    /// or a sync's challenge.
    readonly property var tanComparison: activeChallenge !== null && activeChallenge.orderApproval === true
        && !activeTransferIsBatch && !activeTransferIsDebit ? activeTransferComparison : null
    /// `TanComparison(iban:amountCents:)`: null for an IBAN shorter than its compared end.
    function makeTanComparison(iban, cents) {
        const grouped = groupedIBAN(iban)
        const compact = grouped.replace(/ /g, "")
        if (compact.length < 4) return null
        // the grouped IBAN without its last four characters (spaces do not count)
        let remaining = 4, prefix = grouped
        while (remaining > 0 && prefix.length) {
            if (prefix[prefix.length - 1] !== " ") remaining--
            prefix = prefix.slice(0, -1)
        }
        return { iban: grouped, ibanPrefix: prefix.replace(/\s+$/, ""), endCharacters: compact.slice(-4), amount: Fmt.money(cents) }
    }
    /// Name check (Verification of Payee) awaiting the user's decision: { connection, check, busy }.
    property var payeeCheck: null
    /// The running session is a Sammelüberweisung / a Dauerauftrag (Payments.qml), not the
    /// single transfer: its own sheet comes back and its own ending runs.
    property bool activeTransferIsBatch: false
    property bool activeTransferIsStanding: false
    /// … or a collection run of „Lastschriften“ (DirectDebits.qml, AppModel+DirectDebitSubmit.swift).
    property bool activeTransferIsDebit: false

    /// ConnectorKind.offersInstantChoice: FinTS banks; bunq decides on its own.
    function offersInstantChoice(connector) { return ["VolksbankKasselGoettingen", "Direkt1822", "FinTsGeneric"].indexOf(connector) >= 0 }
    /// Checking accounts that are connected via FinTS (HKCCS-capable banks) or bunq.
    readonly property var transferAccounts: sendableAccounts("Checking")
    /// Savings accounts (Tagesgeld) the bank lets us book from, but only as an internal transfer
    /// (Umbuchung) to an own account (#582). Kept apart from `transferAccounts` so standing orders,
    /// batches and direct debits do not offer them.
    readonly property var savingsTransferSources: sendableAccounts("Savings")
    /// AppModel+Transfer.swift › sendableAccounts(of:): accounts of `kind` with an IBAN that a
    /// connected, write-capable bank can send from.
    function sendableAccounts(kind) {
        return allAccounts.filter(a => a.kind === kind && a.iban !== "" && a.archived_unix === null
            && ["VolksbankKasselGoettingen", "Direkt1822", "FinTsGeneric", "Bunq"].indexOf(a.connector) >= 0)
    }
    /// AppModel+Transfer.swift › internalTransferTargets(from:): own accounts a savings account may
    /// transfer to – checking accounts only, the bank's own reference account (same login) first.
    function internalTransferTargets(source) {
        const all = allAccounts.filter(a => a.kind === "Checking" && a.iban !== "" && a.archived_unix === null && a.id !== source.id)
        const same = a => a.connection_id !== null && a.connection_id === source.connection_id
        return all.filter(same).concat(all.filter(a => !same(a)))
    }
    /// AppModel+Transfer.swift › ownTransferTargets(from:): own accounts an Umbuchung may go to,
    /// shared by the transfer and the standing order form (#547, #1475): any account with an IBAN
    /// that is not archived and not the sender; a savings account books to its own checking
    /// accounts only (#582).
    function ownTransferTargets(source) {
        if (source && source.kind === "Savings") return internalTransferTargets(source)
        return allAccounts.filter(a => a.iban !== "" && a.archived_unix === null && (!source || a.id !== source.id))
    }
    /// Checking accounts GiroCrab cannot send from (e.g. C24 via Enable Banking):
    /// the form ends with a GiroCode to scan in the bank's app instead of a TAN.
    readonly property var giroCodeAccounts: allAccounts.filter(a => a.kind === "Checking" && a.iban !== "" && a.archived_unix === null
        && !transferAccounts.some(t => t.id === a.id))
    /// Accounts offered in the transfer form: sending ones first.
    readonly property var transferFormAccounts: transferAccounts.concat(savingsTransferSources, giroCodeAccounts)
    function canSendTransfer(accountID) { void bankingPolicy
        return transferAccounts.concat(savingsTransferSources).some(a => a.id === accountID) && bankingGateForAccount(accountID) === null }
    readonly property bool canTransfer: isUnlocked && transferFormAccounts.length > 0 && syncingConnectionID === null && activeTransfer === null

    /// TransferSheetView.groupedIBAN: upper-case, only A–Z/0–9, groups of four.
    function groupedIBAN(raw) { return (raw || "").toUpperCase().replace(/[^A-Z0-9]/g, "").replace(/(.{4})(?=.)/g, "$1 ") }
    function looksLikeBIC(s) { return /^[A-Z]{6}[A-Z0-9]{2}([A-Z0-9]{3})?$/.test((s || "").toUpperCase()) }
    function validateIban(iban) { try { return core("validate_iban", { iban: iban }) } catch (e) { return false } }
    /// ClipboardPaymentCheck (#663): opt-in (off), per device. Only a hash of the content last
    /// offered is kept, in memory; the text itself is never stored or logged.
    property bool clipboardCheck: String(defaults.value("transfer/clipboardCheck", false)) === "true"
    onClipboardCheckChanged: defaults.setValue("transfer/clipboardCheck", clipboardCheck)
    property var clipboardHandledHash: null
    /// parseAmountToCents: null when unparsable.
    /// True when a password manager marked the clipboard entry secret (mime types only, no content);
    /// also when the check fails, so the entry is then not read.
    function clipboardConcealed() { try { return core("clipboard_concealed") !== false } catch (e) { return true } }
    function clipboardText() { clipboardHelper.text = ""; clipboardHelper.paste(); const t = clipboardHelper.text; clipboardHelper.text = ""; return t }

    /// "Neue Überweisung": an empty form, only the account is kept (#881). The sheet's own
    /// reopenings (bank error, declined instant, name check) keep the draft; they set
    /// `showTransferSheet` directly.
    function openTransfer() {
        if (!canTransfer) return
        transferDraft = newTransferDraft(transferDraft.account_id)
        presentTransfer()
    }
    /// Pre-selects the sidebar account if it is offered in the form, else the first one.
    function presentTransfer() {
        if (!canTransfer) return
        const offered = transferFormAccounts
        const has = id => offered.some(a => a.id === id)
        const selected = sidebarSelection.startsWith("account:") && has(Number(sidebarSelection.slice(8))) ? Number(sidebarSelection.slice(8)) : null
        if (transferDraft.account_id === null || !has(transferDraft.account_id))
            setDraft({ account_id: selected !== null ? selected : (offered.length ? offered[0].id : null) })
        else if (selected !== null)
            setDraft({ account_id: selected })
        transferError = ""
        transferInstantDeclined = null
        showTransferSheet = true
    }
    /// After an instant transfer was declined (nothing sent): send the same draft
    /// as a regular SEPA transfer – a new order with its own approval.
    function sendAsRegularTransfer() {
        transferInstantDeclined = null
        setDraft({ instant: false })
        startTransfer()
    }
    /// Context menu: new transfer pre-filled from a booking.
    function openTransferFrom(b) {
        if (!canTransfer) return
        transferDraft = newTransferDraft(transferDraft.account_id)
        setDraft({ name: b.counterparty === "" ? b.merchant_name : b.counterparty, iban: groupedIBAN(b.counterparty_iban), bic: "",
                   amountText: Fmt.plain(Math.abs(b.amount_cents)), purpose: (b.purpose || "").slice(0, 140) })
        presentTransfer()
    }
    /// A template, a paste or an invoice names a recipient: that is a transfer to someone else, so
    /// it leaves Umbuchung first (#881); the form would otherwise show an own account while the
    /// order goes to this IBAN. A savings account may only book to own accounts: from there only
    /// amount and purpose are taken. `patch`: draft fields (PaymentParser.patch).
    function fillTransferDraft(patch, onlyEmpty) {
        const p = Object.assign({}, patch)
        if (onlyEmpty) for (const k of Object.keys(p)) if (String(transferDraft[k]).trim() !== "") delete p[k]
        const source = account(transferDraft.account_id)
        if (source && source.kind === "Savings") {
            const kept = {}
            if (p.amountText !== undefined) kept.amountText = p.amountText
            if (p.purpose !== undefined) kept.purpose = String(p.purpose).slice(0, 140)
            setDraft(kept)
            return
        }
        p.ownTransfer = false
        setDraft(p)
    }

    // MARK: Überweisungs-Link (girocrab://transfer, src/payment_link.rs, docs/payment-link.md)
    /// A `girocrab://transfer` link that came while the form could not open (vault locked,
    /// accounts still loading, a sync running, a form open): shown once that is over.
    property var pendingPaymentLink: null
    /// The open vault's accounts have been loaded once (`reloadAccounts`): an empty list then
    /// means no accounts, not "not loaded yet". Reset with the vault (`vaultSwitched`).
    property bool accountsLoaded: false
    /// A `girocrab://` link from the command line or a later start (Main.qml). A transfer link
    /// fills a new form (never sends); while the form cannot open it waits. The link's
    /// content is never logged.
    function openLink(url) {
        let payment
        try { payment = core("parse_payment_link", { url: url }) }
        catch (e) { errorTitle = qsTr("Link nicht übernommen"); errorMessage = e.message; return }
        if (payment === null) return
        // A newer link replaces one still waiting: the last one opened is what the user
        // asked for, and nothing of the earlier one was shown yet.
        pendingPaymentLink = payment
        presentPendingPaymentLink()
    }
    /// Opens the form for `pendingPaymentLink` once the vault is open, its accounts are loaded
    /// (also not while they load again, e.g. after a sync: the source account comes from the new list), no sync or bank order is running and no form is open (also not one on its result step:
    /// the link waits until it is closed, never replaces it). Nor while a cancellation is unsettled
    /// (`transferCancelsPending`): its result reopens the form with the cancelled draft; nor while
    /// the bank has not confirmed one (`transferCancelNotice`): "Status erneut prüfen" can still
    /// confirm it and reopen that form.
    /// Later changes retry (`resumePaymentLink`).
    function presentPendingPaymentLink() {
        const payment = pendingPaymentLink
        if (payment === null || !vaultLoaded || vaultState !== "open" || !accountsLoaded || isLoadPending("accounts")
            || syncingConnectionID !== null || activeTransfer !== null || transferCancelsPending > 0
            || transferCancelNotice !== null
            || Payments.transferKindSwitching
            || showTransferSheet || Payments.showBatchSheet || Payments.showStandingSheet) return
        pendingPaymentLink = null
        // The link names a recipient, and a savings account books only to own accounts:
        // without a checking account to send from, the link's recipient would be lost.
        const checking = transferAccounts.concat(giroCodeAccounts)
        if (!canTransfer || checking.length === 0) {
            errorTitle = qsTr("Link nicht übernommen")
            errorMessage = qsTr("Es gibt kein Girokonto mit IBAN, von dem aus überwiesen werden kann.")
            return
        }
        transferDraft = newTransferDraft(transferDraft.account_id)
        presentTransfer()
        const source = account(transferDraft.account_id)
        if (source && source.kind === "Savings") setDraft({ account_id: checking[0].id })
        const patch = { iban: groupedIBAN(payment.iban) }
        if (payment.name !== null) patch.name = payment.name
        if (payment.bic !== null) patch.bic = payment.bic
        if (payment.amount_cents !== null) patch.amountText = Fmt.plain(payment.amount_cents)
        if (payment.purpose !== null) patch.purpose = payment.purpose
        fillTransferDraft(patch)
        setDraft({ fromLink: true })
    }
    /// After unlocking, a sync, a bank order or a closed form: a link that came meanwhile
    /// (later, so the rest of that change is in place before the form picks its account).
    function resumePaymentLink() { if (pendingPaymentLink !== null) Qt.callLater(presentPendingPaymentLink) }
    property Connections paymentLinkResume: Connections {
        target: model
        function onVaultStateChanged() { if (model.vaultState === "open") model.resumePaymentLink() }
        function onSyncingConnectionIDChanged() { if (model.syncingConnectionID === null) model.resumePaymentLink() }
        function onActiveTransferChanged() { if (model.activeTransfer === null) model.resumePaymentLink() }
        function onShowTransferSheetChanged() { if (!model.showTransferSheet) model.resumePaymentLink() }
    }
    property Connections paymentLinkResumeOrders: Connections {
        target: Payments
        function onShowBatchSheetChanged() { if (!Payments.showBatchSheet) model.resumePaymentLink() }
        function onShowStandingSheetChanged() { if (!Payments.showStandingSheet) model.resumePaymentLink() }
    }

    /// AppModel+Batch.swift: any own account other than a sender can receive an Umbuchung.
    readonly property bool hasOwnTransferTargets: allAccounts.filter(a => a.iban !== "" && a.archived_unix === null).length > 1
    /// The kind switch of both transfer sheets: "single" | "own" | "batch".
    function switchTransferKind(kind, fromBatch) {
        if (kind === "batch") {
            if (!fromBatch) Payments.switchToBatchTransfer()
            return
        }
        // back from Umbuchung: the own account is not this recipient
        if (transferDraft.ownTransfer && kind === "single") setDraft({ name: "", iban: "", bic: "" })
        setDraft({ ownTransfer: kind === "own" })
        if (fromBatch) Payments.switchToSingleTransfer()
    }
    /// Sammelüberweisung / Dauerauftrag (Payments.qml): the TransferSession `session` of the
    /// core runs through the same steps as a single transfer. `kind` = "batch" | "standing".
    /// `comparison`: a standing order's amount and IBAN for the TAN sheet (#949, #1475).
    function runPaymentSession(session, connection, kind, comparison) {
        transferError = ""
        transferInstantDeclined = null
        transferBusy = true
        activeTransferIsBatch = kind === "batch"
        activeTransferIsStanding = kind === "standing"
        activeTransferIsDebit = kind === "debit"
        activeTransfer = session
        activeTransferComparison = comparison || null
        coreAsync("session_start", { session: session }, step => { if (activeTransfer === session) handleTransfer(step, connection) },
                  err => { if (activeTransfer === session) finishTransfer(err) })
    }
    function suggestRecipients(query) { try { return core("suggest_recipients", { query: query, limit: 5 }) } catch (e) { return [] } }
    // AppModel+Transfer.swift › knownRecipients / setRecipientHidden ("Empfänger verwalten", #978)
    // throws: a failed read must not read as "no recipients"
    function knownRecipients(query) { return core("list_known_recipients", { query: query }) }
    function setRecipientHidden(iban, hidden) { run(() => core("set_recipient_hidden", { iban: iban, hidden: hidden })) }

    function startTransfer() {
        withFreshBankingPolicy(() => {
            const gate = bankingGateForAccount(transferDraft.account_id)
            if (gate) { transferError = gate.message; return }
            startTransferChecked()
        })
    }
    function startTransferChecked() {
        const d = transferDraft
        const accID = d.account_id
        if (accID === null || !canSendTransfer(accID)) return
        const account = accountsByID[accID]
        const connection = account ? connections.find(c => c.id === account.connection_id) : null
        if (!connection) return
        let cents
        try { cents = core("parse_amount_to_cents", { text: d.amountText }) } catch (e) { transferError = e.message; return }
        const bic = d.bic.trim()
        // Instant and scheduled transfers are FinTS-only.
        const offersInstant = offersInstantChoice(account.connector)
        const request = { account_id: accID, recipient_name: d.name, recipient_iban: d.iban, recipient_bic: bic === "" ? null : bic,
                          amount_cents: cents, purpose: d.purpose, instant: d.instant && offersInstant,
                          execution_date: offersInstant ? executionDateISO(d) : null }
        const st = connectionStatus(connection.id)
        const stored = st ? st.has_pin : false
        if (!isDemo && !stored && d.pin === "") { transferError = qsTr("Bitte die Banking-PIN eingeben."); return }
        let session
        try { session = core("begin_transfer", { request: request, secret: isDemo ? "demo" : d.pin, demo: isDemo }) }
        catch (e) { transferError = e.message; return }
        transferError = ""
        transferInstantDeclined = null
        transferBusy = true
        showTransferSheet = false
        activeTransfer = session
        // the TAN sheet asks to compare what was sent: amount and the end of the recipient IBAN (#949)
        activeTransferComparison = makeTanComparison(request.recipient_iban, cents)
        coreAsync("session_start", { session: session }, step => { if (activeTransfer === session) handleTransfer(step, connection) },
                  err => { if (activeTransfer === session) finishTransfer(err) })
    }

    function handleTransfer(step, connection) {
        if (!step.NeedsPayeeConfirmation) payeeCheck = null
        if (step.NeedsPayeeConfirmation) {
            pollTimer.stop()
            activeChallenge = null
            payeeCheck = { connection: connection, check: step.NeedsPayeeConfirmation.check, busy: false }
        } else if (step.NeedsChallenge) {
            const c = step.NeedsChallenge.challenge
            // TransferSession.awaitsOrderApproval, read by dispatch.rs right after this step (#949):
            // it belongs to this reply, not to whatever the session does when the reply arrives
            activeChallenge = { connection: connection, challenge: c, waiting: false, busy: false, error: "",
                                orderApproval: step.order_approval === true }
            if (c.kind === "DecoupledPush" || c.kind === "Progress") schedulePoll(connection, c.poll_interval_seconds)
        } else if (step.StillWaiting) {
            const c = step.StillWaiting.challenge
            const orderApproval = step.order_approval === true
            if (activeChallenge === null) activeChallenge = { connection: connection, challenge: c, waiting: true, busy: false, error: "", orderApproval: orderApproval }
            else activeChallenge = Object.assign({}, activeChallenge, { challenge: c, waiting: true, busy: false, orderApproval: orderApproval })
            schedulePoll(connection, c.poll_interval_seconds)
        } else if (step.Finished) {
            pollTimer.stop()
            activeChallenge = null; activeTransfer = null; transferBusy = false
            // #808: executed but not stored – still finish as sent (no resend), then warn
            const recordError = step.Finished.outcome.record_error
            if (recordError) {
                const debit = activeTransferIsDebit
                Qt.callLater(() => reportUnrecordedOrder(recordError, debit))
            }
            if (activeTransferIsDebit) { activeTransferIsDebit = false; DirectDebits.finishGroup(); return }
            if (activeTransferIsStanding) {
                activeTransferIsStanding = false
                Payments.finishStandingOrder()
                reloadAll()
                return
            }
            Payments.plannedVersion++ // a scheduled transfer now shows under „Geplant“
            transferDraft = newTransferDraft(transferDraft.account_id)
            if (activeTransferIsBatch) { activeTransferIsBatch = false; Payments.resetBatchDraft() }
            toast = step.Finished.outcome.instant ? qsTr("Echtzeitüberweisung freigegeben und vorgemerkt")
                                                  : qsTr("Überweisung freigegeben und vorgemerkt")
            reloadAll()
        } else if (step.InstantDeclined) {
            // Nothing was sent. Keep the draft and let the user decide.
            pollTimer.stop()
            activeChallenge = null; activeTransfer = null; transferBusy = false
            transferError = ""
            transferInstantDeclined = step.InstantDeclined.reason
            showTransferSheet = true
        } else if (step.OutcomeUnknown) {
            // May have been executed: no retry button, clear the draft so it
            // cannot be resent with one click, and say so clearly.
            pollTimer.stop()
            activeChallenge = null; activeTransfer = null; transferBusy = false
            if (activeTransferIsDebit) { activeTransferIsDebit = false; DirectDebits.outcomeUnknown(step.OutcomeUnknown.reason); reloadAll(); return }
            if (activeTransferIsStanding) {
                activeTransferIsStanding = false
                Payments.standingOrderOutcomeUnknown(step.OutcomeUnknown.reason)
                reloadAll()
                return
            }
            transferDraft = newTransferDraft(transferDraft.account_id)
            if (activeTransferIsBatch) { activeTransferIsBatch = false; Payments.resetBatchDraft() }
            transferUnknown = { reason: step.OutcomeUnknown.reason, end_to_end_id: step.OutcomeUnknown.end_to_end_id }
            reloadAll()
        }
    }
    /// schedulePoll / submitCode / cancelSync: transfer branches.
    function pollTransfer(connection) {
        // No poll while a TAN is on its way: the core may run it before the submit, and its
        // reply (arriving after the submit's) would put the login's challenge back over the
        // order's one (#949). The submit's reply schedules the next poll itself.
        if (activeChallenge !== null && activeChallenge.busy) return
        const t = activeTransfer, gen = transferSubmitGeneration
        coreAsync("session_poll", { session: t }, step => {
            if (activeTransfer !== t) return
            // A TAN sent after this poll started (or still on its way) owns the sheet: an older
            // poll reply must not put the login's challenge back over the order's one (#949).
            // A last step (Finished, …) still ends the transfer, as in pollSession.
            const stale = gen !== transferSubmitGeneration || (activeChallenge !== null && activeChallenge.busy)
            if (stale && (step.NeedsChallenge || step.StillWaiting)) return
            handleTransfer(step, connection)
        }, err => { if (activeTransfer === t) finishTransfer(err) })
    }
    /// Counts the TANs sent in transfer sessions: a poll reply older than the latest one is stale.
    property int transferSubmitGeneration: 0
    function submitTransferCode(code) {
        const t = activeTransfer, ch = activeChallenge
        transferSubmitGeneration++
        activeChallenge = Object.assign({}, ch, { busy: true, error: "" })
        // cancelled while the TAN was on its way: the cancel notice owns the sheet
        coreAsync("session_submit", { session: t, code: code }, step => { if (activeTransfer === t) handleTransfer(step, ch.connection) },
                  err => { if (activeTransfer === t) finishTransfer(err) })
    }
    function cancelTransfer() {
        pollTimer.stop()
        const t = activeTransfer
        activeTransfer = null; activeChallenge = null; transferBusy = false
        transferError = ""
        // A collection run: its sheet comes back with a notice (AppModel+Sync.swift › cancelSync).
        if (activeTransferIsDebit) {
            activeTransferIsDebit = false
            DirectDebits.cancelRun()
            cancelTransferSession(t, null)
            return
        }
        // A batch or a standing order (#533): its own sheet comes back (the rows are still
        // there), and the flag must not make the next single transfer end as one of them.
        if (activeTransferIsBatch || activeTransferIsStanding) {
            const batch = activeTransferIsBatch
            activeTransferIsBatch = false; activeTransferIsStanding = false
            if (batch) Payments.cancelBatchRun(); else Payments.cancelStandingOrderRun()
            cancelTransferSession(t, null)
            return
        }
        // The bank has to confirm: a bunq draft stays approvable until it is rejected.
        cancelTransferSession(t, qsTr("Überweisung abgebrochen – es wurde nichts gesendet, solange die TAN nicht bestätigt wurde."))
    }

    // MARK: transfer cancellation (AppModel+Transfer.swift › cancelTransferSession,
    // AppModelTypes.swift › UnconfirmedTransferCancel, RootView "Stornierung nicht bestätigt")
    /// `{ session, outcome, busy }` while the bank has not confirmed a cancellation.
    property var transferCancelNotice: null
    // the notice closed (or locking ended it): a link that waited for it comes now
    onTransferCancelNoticeChanged: if (transferCancelNotice === null) resumePaymentLink()
    /// Cancellations whose result has not come back yet: a waiting transfer link holds until
    /// then, so it cannot take the draft the result's sheet shows (`presentPendingPaymentLink`).
    property int transferCancelsPending: 0
    /// Cancels the session and tells apart a confirmed cancellation from one the bank has
    /// not confirmed. `confirmedMessage` replaces the sheet's error line only when confirmed.
    function cancelTransferSession(session, confirmedMessage) {
        if (session === null || session === undefined) return
        transferCancelsPending++
        coreAsync("session_cancel", { session: session },
                  r => settleTransferCancel(session, r ? r.outcome : null, confirmedMessage),
                  () => settleTransferCancel(session, null, confirmedMessage))
    }
    function settleTransferCancel(session, outcome, confirmedMessage) {
        transferCancelsPending = Math.max(0, transferCancelsPending - 1)
        if (outcome === null || outcome === undefined || outcome === "Cancelled") {
            transferCancelNotice = null
            if (confirmedMessage) { transferError = confirmedMessage; showTransferSheet = true }
        } else {
            transferError = ""
            transferCancelNotice = { session: session, outcome: outcome, busy: false }
        }
        // Without a reopened sheet no close hook fires: a link that waited for this result
        // comes now (later; a reopened sheet keeps it waiting until it is closed).
        resumePaymentLink()
    }
    /// "Status erneut prüfen": cancel again; the core re-queries before it resends anything.
    function recheckTransferCancel() {
        const n = transferCancelNotice
        if (!n || n.busy) return
        transferCancelNotice = Object.assign({}, n, { busy: true })
        cancelTransferSession(n.session, qsTr("Überweisung bei bunq storniert (bestätigt)."))
    }
    function transferCancelMessage(outcome) {
        if (!outcome || outcome === "Cancelled") return ""
        const kind = Object.keys(outcome)[0], reason = outcome[kind].reason || ""
        const head = kind === "CancellationPending" ? qsTr("Die Stornierung wurde von der Bank angenommen, aber noch nicht bestätigt.")
                   : kind === "CancellationUnknown" ? qsTr("Es ist unklar, ob die Überweisung storniert wurde (keine eindeutige Antwort der Bank).")
                   : qsTr("Die Überweisung konnte nicht storniert werden.")
        const advice = qsTr("Sie kann möglicherweise noch in der bunq-App freigegeben werden. Prüfen Sie den Status erneut oder lehnen Sie sie dort ab.")
        return head + "\n\n" + reason + "\n\n" + advice
    }

    /// Name check: send anyway (the bank then asks for the approval).
    function confirmPayee() {
        const t = activeTransfer, pending = payeeCheck
        if (t === null || !pending) return
        payeeCheck = Object.assign({}, pending, { busy: true })
        coreAsync("session_confirm_payee", { session: t }, step => { if (activeTransfer === t) handleTransfer(step, pending.connection) },
                  err => { if (activeTransfer === t) finishTransfer(err) })
    }
    /// Name check: do not send. `useBankName` takes over the account holder's
    /// name reported by the bank and reopens the form.
    function cancelPayee(useBankName) {
        const pending = payeeCheck
        if (!pending) return
        const t = activeTransfer
        payeeCheck = null; activeTransfer = null; transferBusy = false
        if (activeTransferIsDebit) {
            activeTransferIsDebit = false
            DirectDebits.failRun(qsTr("Überweisung abgebrochen – es wurde nichts gesendet."))
            if (t !== null) cancelTransferSession(t, null)
            return
        }
        // Linux: a batch or standing order goes back to its own sheet (the Mac reopens the transfer form)
        if (activeTransferIsBatch || activeTransferIsStanding) {
            const batch = activeTransferIsBatch
            activeTransferIsBatch = false; activeTransferIsStanding = false
            transferError = qsTr("Überweisung abgebrochen – es wurde nichts gesendet.")
            if (batch) Payments.failBatch(); else Payments.failStandingOrder()
            if (t !== null) cancelTransferSession(t, null)
            return
        }
        if (useBankName && pending.check.bank_name) {
            setDraft({ name: pending.check.bank_name })
            transferError = qsTr("Name des Kontoinhabers übernommen – bitte prüfen und erneut freigeben. Es wurde nichts gesendet.")
        } else {
            transferError = qsTr("Überweisung abgebrochen – es wurde nichts gesendet.")
        }
        showTransferSheet = true
        if (t !== null) cancelTransferSession(t, null)
    }
    function finishTransfer(err) {
        pollTimer.stop()
        payeeCheck = null; activeChallenge = null; activeTransfer = null; transferBusy = false
        setDraft({ pin: "" })
        transferError = parseCoreError(err).message
        if (activeTransferIsDebit) { activeTransferIsDebit = false; transferError = ""; DirectDebits.failRun(parseCoreError(err).message) }
        else if (activeTransferIsStanding) { activeTransferIsStanding = false; Payments.failStandingOrder() }
        else if (activeTransferIsBatch) { activeTransferIsBatch = false; Payments.failBatch() }
        else showTransferSheet = true
    }
    /// endBankDialogsForLock (transfer part): no session keeps running, no PIN stays in memory.
    function endTransferForLock() {
        pollTimer.stop()
        const t = activeTransfer
        if (t !== null) activeChallenge = null
        activeTransfer = null; payeeCheck = null; transferBusy = false; showTransferSheet = false
        activeTransferIsBatch = false; activeTransferIsStanding = false; activeTransferIsDebit = false
        // the whole draft: name, IBAN and amount are personal too (#881)
        transferDraft = newTransferDraft(null)
        Payments.endForLock()
        DirectDebits.endForLock()
        if (t !== null) coreAsync("session_cancel", { session: t }, null, () => {})
    }

    /// AppModel.endBankDialogsForLock: locking ends every bank dialog – no session keeps
    /// writing into the vault, no PIN/TAN prompt comes back after unlocking, no PIN stays
    /// in memory. The core cancels the sessions themselves in `lock` (sessions::cancel_all).
    function endBankDialogsForLock() {
        pollTimer.stop()
        const s = activeSession
        endTransferForLock()
        transferCancelNotice = null
        activeSession = null; activeChallenge = null; payeeCheck = null
        pendingLogin = null; setupRequest = null; webLoginConnection = null
        syncingConnectionID = null; statementsAccountID = null; postboxConnectionID = null
        syncAccountID = null
        quietSyncConnectionID = null
        failedSyncSecret = ""
        syncGeneration++
        resetSyncBatch()
        if (s !== null) coreAsync("session_cancel", { session: s }, null, () => {})
    }

    // Transfer templates (PlanningUI.swift)
    function transferTemplates() { try { return core("list_transfer_templates") } catch (e) { return [] } }
    /// Saves the recipient of the open form as a template: the transfer's, or with `standing` the
    /// standing order's (#1475).
    function saveTransferTemplate(name, standing) {
        const d = standing ? Payments.standingDraft : transferDraft
        const c = parseCents(d.amountText)
        const t = { id: 0, name: name, recipient_name: d.name, recipient_iban: d.iban, recipient_bic: d.bic,
                    default_amount_cents: c !== null && c > 0 ? c : null, default_purpose: d.purpose }
        try { core("save_transfer_template", { template: t }) } catch (e) { transferError = e.message }
    }
    function applyTransferTemplate(t, standing) {
        const p = { name: t.recipient_name, iban: groupedIBAN(t.recipient_iban), bic: t.recipient_bic,
                    amountText: t.default_amount_cents !== null ? Fmt.plain(t.default_amount_cents) : "",
                    purpose: t.default_purpose.slice(0, 140) }
        if (standing) Payments.fillStandingDraft(p)
        else fillTransferDraft(p)
    }
    function deleteTransferTemplate(id) { try { core("delete_transfer_template", { id: id }) } catch (e) {} }

    // MARK: - Settings & recurring
    // SettingsView.swift, ConnectionsUI.swift (edit sheet), RecurringUI.swift,
    // PlanningUI.swift › CustomPeriodForm, SyncLog.swift, HelpView.swift, AutoReview.swift.

    /// The settings window (macOS `Settings` scene) and its tab: general | banks | security.
    property bool showSettings: false
    property string settingsTab: "general"
    /// `--demo-settings banks:edit|add|remove`: sheet the bank settings open on appear.
    property string demoSettingsSheet: ""
    /// AppVersionDisplay.text: the core version, the app version only when it differs (Sicherheit and
    /// the line under every settings pane).
    readonly property string versionText: {
        const core = coreOrNull("core_version") || ""
        const app = Qt.application.version
        return app === "" || app === core ? core : core + " (App " + app + ")"
    }
    function openSettings(tab) { if (tab) settingsTab = tab; showSettings = true }
    property bool showSyncLog: false
    property bool showHelp: false
    /// Hilfe › Problem melden … (BugReportWindow, #301)
    property bool showBugReport: false
    /// PrivacyRedaction.swift `ReportRedaction` as bits: set while the bug report takes its
    /// screenshot, so the main window draws `Sensitive {}` content as opaque boxes.
    readonly property int redactPersonal: 1
    readonly property int redactLabels: 2
    /// `.amounts` (#719): money, balances, sums, shares, chart axis values and readouts.
    readonly property int redactAmounts: 4
    /// Tag names: the core decides how private they are (privacy.rs, #3760).
    readonly property int redactTagNames: coreOrNull("privacy_level", { data: "TagName" }) === "Label" ? redactLabels : redactPersonal
    readonly property int redactCategoryNames: coreOrNull("privacy_level", { data: "CategoryName" }) === "Label" ? redactLabels : redactPersonal
    readonly property int redactGroupNames: coreOrNull("privacy_level", { data: "GroupName" }) === "Label" ? redactLabels : redactPersonal
    readonly property int redactSecurityNames: coreOrNull("privacy_level", { data: "SecurityName" }) === "Label" ? redactLabels : redactPersonal
    property int reportRedaction: 0
    /// (developer) `--redact` / `--redact=labels`: main window drawn as in the screenshot;
    /// `--privacy[=all]` (LaunchOptions.swift): as in privacy mode (amounts, with `=all` personal data too).
    readonly property int launchRedaction: (launchArgs.indexOf("--redact=labels") >= 0 ? redactPersonal | redactLabels
        : launchArgs.indexOf("--redact") >= 0 ? redactPersonal : 0)
        | (launchArgs.indexOf("--privacy=all") >= 0 ? PrivacyMode.scopeRedaction("personal") : 0)
        | (launchArgs.indexOf("--privacy") >= 0 ? PrivacyMode.scopeRedaction("amounts") : 0)
    /// The bug report's redaction united with privacy mode (`privacyModeEnvironment()`).
    readonly property int redaction: reportRedaction | launchRedaction | PrivacyMode.redaction
    /// `ReportRedaction.effective`: what is actually hidden, `.personal` implies `.amounts`.
    readonly property int effectiveRedaction: (redaction & redactPersonal) !== 0 ? redaction | redactAmounts : redaction
    /// `ReportRedaction.allowsBookingCopy`: the booking list's copy commands export the original
    /// values, so they are off while anything is hidden (privacy mode, bug report screenshot).
    readonly property bool allowsBookingCopy: redaction === 0
    /// `ReportRedaction.masking(_:_:)`: `text`, or the placeholder while `kind` (default
    /// personal) is hidden – for tooltips and other parameter texts with names or amounts.
    function masking(text, kind) {
        return (effectiveRedaction & (kind === undefined ? redactPersonal : kind)) === 0 || !text ? text : searchPlaceholder
    }
    /// BugReport.searchPlaceholder: stands in for typed search text in the picture.
    readonly property string searchPlaceholder: "•••"
    /// `text`, or the placeholder while the screenshot hides personal data (parameter texts
    /// such as an empty state that repeats the search).
    function redactedSearch(text) { return (redaction & redactPersonal) !== 0 && text !== "" ? searchPlaceholder : text }
    property bool showRecurringSheet: false
    /// Booking whose custom recurrence dates are being edited (CustomDatesSheet; #2710: its id).
    property var customRecurringBookingID: null
    onCustomRecurringBookingIDChanged: pruneHeldBookings()
    function openCustomRecurring(b) {
        if (!b) return
        holdBooking(b)
        customRecurringBookingID = b.id
    }
    /// The start/end date dialog of the period filter.
    property bool showCustomPeriod: false
    /// Title of the separate window `--screenshot` grabs ("" = main window).
    property string screenshotWindow: ""

    function selectFromSidebar(selection) {
        const previous = sidebarSelection
        sidebarSelection = selection
        if (autoReviewDelay === "account" && previous !== selection
                && previous.startsWith("account:") && selection.startsWith("account:"))
            markAllChecked([Number(previous.slice(8))], true)
    }

    // AutoReview.swift: "Als geprüft markieren" (per device, like UserDefaults).
    readonly property var autoReviewDelays: [
        { id: "manual", title: qsTr("Nur manuell"), seconds: -1 }, { id: "now", title: qsTr("Sofort"), seconds: 0 },
        { id: "1s", title: qsTr("Nach 1 Sekunde"), seconds: 1 }, { id: "5s", title: qsTr("Nach 5 Sekunden"), seconds: 5 },
        { id: "account", title: qsTr("Bei Kontoauswahl"), seconds: -1 }]
    property string autoReviewDelay: String(defaults.value("bookings/autoReviewDelay", "manual"))
    onAutoReviewDelayChanged: {
        defaults.setValue("bookings/autoReviewDelay", autoReviewDelay)
        if (autoReviewDelay === "account" && autoReviewTimer) autoReviewTimer.stop()
    }
    property Timer autoReviewTimer: Timer {
        property var bookingID: null
        onTriggered: {
            const b = model.selectedBooking
            // setChecked reloads the list, which would end a running Strg+A without a word (#1696):
            // try again afterwards, by then it is a multiple selection or failed
            if (model.isSelectingAllBookings) { interval = Math.max(interval, 250); restart(); return }
            if (model.selectedBookingID === bookingID && !model.isMultiSelection && b && !b.checked) model.setChecked(true, b)
        }
    }
    property Connections autoReviewHook: Connections {
        target: model
        function onSelectedBookingIDChanged() { model.scheduleAutoReview() }
    }
    /// Marks the selected booking as checked after `autoReviewDelay`, unless the
    /// selection moved on (or became a multiple one) in the meantime.
    function scheduleAutoReview() {
        autoReviewTimer.stop()
        const d = autoReviewDelays.find(x => x.id === autoReviewDelay)
        const b = bookingByID(selectedBookingID)   // the binding may still be stale here
        if (!d || d.seconds < 0 || selectedBookingID === null || isMultiSelection || !b || b.checked) return
        autoReviewTimer.bookingID = selectedBookingID
        autoReviewTimer.interval = Math.max(1, d.seconds * 1000)
        autoReviewTimer.start()
    }

    // Custom period (GitHub #53): remembered across launches.
    Component.onCompleted: {
        AutoSync.stop()   // creates the schedule singleton; it starts once the own vault is open
        const d = periodRange(previousMonthPeriod())
        customPeriodFrom = String(defaults.value("period/customFrom", "")) || d[0]
        customPeriodTo = String(defaults.value("period/customTo", "")) || d[1]
        // The last chosen period (#840); no vault yet, so its reload is a no-op. Demo starts keep
        // „Gesamter Zeitraum“ for reproducible screenshots.
        if (!optionDemoSeed) { const saved = ListFilters.storedPeriod(); if (saved !== null) period = saved }
    }
    /// Switches to the user-defined period; swaps the dates if needed (ISO strings).
    function applyCustomPeriod(from, to) {
        const a = from <= to ? from : to, b = from <= to ? to : from
        const datesChanged = customPeriodFrom !== a || customPeriodTo !== b
        customPeriodFrom = a
        customPeriodTo = b
        defaults.setValue("period/customFrom", a)
        defaults.setValue("period/customTo", b)
        if (period === "custom") {
            // new bounds are another period, like onPeriodChanged (AppModel+Selection.swift › applyCustomPeriod, #1696)
            if (datesChanged) dropMultiSelection()
            listLimit = defaultListLimit; reloadSelection(true)
        } else period = "custom"
        ListFilters.rememberPeriod()
    }

    // FinTS product registration (GiroCrab's own vs. the user's).
    readonly property bool fintsBuiltinAvailable: core("fints_builtin_product_id_available")
    /// Stored choice: "builtin", "own" or "" (not decided yet).
    property string fintsProductIDMode: ""
    property bool offerProductIDChoice: false
    onSettingsChanged: { reloadProductIDState(); Qt.callLater(refreshSelectedAccountEligibility) }
    /// AppModel+Connections.swift › reloadProductIDState (v0.8.6, #1092): with GiroCrab's
    /// registration on board it is always used (no choice any more); the own ID stays stored.
    function reloadProductIDState() {
        if (!isUnlocked) return
        try {
            let mode = core("fints_product_id_mode")
            if (fintsBuiltinAvailable && mode !== "builtin" && !isDemo) {
                core("set_fints_product_id_mode", { mode: "builtin" })
                mode = "builtin"
                fintsProductIDSource = core("fints_product_id_source")
            }
            fintsProductIDMode = mode
            offerProductIDChoice = false
        } catch (e) { console.warn(e.message) }
    }
    /// Stores the choice. The user's own ID always stays in the vault.
    function setFintsProductIDMode(mode) {
        run(() => core("set_fints_product_id_mode", { mode: mode }))
        offerProductIDChoice = false
        reloadSettings()
    }

    readonly property var settingLabels: ({
        "fints.product_id": qsTr("FinTS-Produktregistrierung"),
        "fints.url.52090000": qsTr("FinTS-Server Volksbank Kassel Göttingen"),
        "fints.url.50050201": qsTr("FinTS-Server 1822direkt"),
        "comdirect.client_id": qsTr("comdirect Client-ID"),
        "comdirect.client_secret": qsTr("comdirect Client-Secret"),
        "paypal.client_id": qsTr("PayPal Client-ID"),
        "paypal.client_secret": qsTr("PayPal Secret"),
        "kontist.client_id": qsTr("Kontist Client-ID"),
        "bitcoin_core.datadir": qsTr("Bitcoin-Core-Datenverzeichnis"),
        "bitcoin_core.rpc_url": qsTr("Bitcoin-Core-RPC-Adresse"),
        "kontist.client_secret": qsTr("Kontist Client-Secret"),
        "enablebanking.application_id": qsTr("Enable Banking Application-ID"),
        "enablebanking.private_key_pem": qsTr("Enable Banking Private Key"),
        "enablebanking.redirect_url": qsTr("Enable Banking Redirect-URL") })
    function settingLabel(key) {
        const e = settingEntry(key)
        return e ? e.label : (settingLabels[key] || (key.startsWith("fints.url.") ? qsTr("FinTS-URL") : key))
    }
    /// Value of a (secret) setting, "" when unset.
    function revealSetting(key) { try { return core("get_setting", { key: key }) || "" } catch (e) { return "" } }
    function clearSession(id) {
        run(() => core("clear_connection_session", { connection_id: id }))
        toast = qsTr("Sitzung gelöscht")
        refreshSelectedAccountEligibility()   // Trade Republic without a session: no „Aktualisieren“ (#3116)
    }
    /// PSD2Consent.swift › reconnect: new consent at the bank.
    function reconnect(connection) {
        if (!run(() => { core("clear_connection_session", { connection_id: connection.id }); return true })) return
        requestSync(connections.find(c => c.id === connection.id) || connection)
    }
    /// Enable Banking: checks application ID + key before the first bank login (network, off the GUI thread).
    function checkEnableBankingApplication(id, pem, redirect, done, failed) {
        coreAsync("check_enable_banking_application", { application_id: id, private_key_pem: pem, redirect_url: redirect }, done, failed)
    }

    /// EnableBankingKeyFile.read: PEM text and, if the file name carries it, the application ID.
    /// Throws a readable message for anything else.
    function readEnableBankingKeyFile(url) {
        const path = localPath(url)
        const text = core("read_text_file", { path: path })
        if (text.indexOf("-----BEGIN") < 0 || text.indexOf("PRIVATE KEY-----") < 0)
            throw new Error(qsTr("Das ist kein privater Schlüssel. Bitte die .pem-Datei wählen, die enablebanking.com beim Registrieren heruntergeladen hat."))
        const name = path.split("/").pop()
        const m = /[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}/.exec(name)
        return { pem: text.trim(), applicationID: m ? m[0].toLowerCase() : null }
    }

    // Vault key (VaultKeyManager): Secret Service instead of the Keychain.
    /// Base64 key for the backup; `done(key)`. The keyring may ask for its password.
    function exportVaultKey(done) { coreAsync("export_key", {}, done) }
    /// Clipboard that forgets the key after 60 s (VaultKeyManager.copyToPasteboard).
    function copySecret(text) { run(() => core("copy_secret", { text: text })) }
    /// Restores / adopts a key: rekeys the open vault, or checks it against the locked vault file.
    function importVaultKey(text, done, failed) {
        coreAsync("import_key", { text: text }, () => {
            toast = qsTr("Tresor-Schlüssel übernommen")
            vaultInfo = core("vault_info")
            if (done) done()
            // restored while locked: open the vault with it right away
            if (!hasOwnVault && (vaultState === "locked" || vaultState === "failed")) { vaultState = "locked"; unlock() }
        }, failed)
    }

    // Recurring (RecurringUI.swift): series hidden with "Nicht wiederkehrend".
    /// Set by refreshRecurring() (`recurring_snapshot`).
    property var recurringHidden: []
    /// "Monatlich" or "Individuell (15.03., 15.08.)".
    function intervalText(s) {
        if (s.interval !== "Custom" || !s.custom_dates || !s.custom_dates.length) return intervalLabels[s.interval]
        return intervalLabels[s.interval] + " (" + s.custom_dates.map(customDateShort).join(", ") + ")"
    }
    /// "15.03." for "03-15".
    function customDateShort(mmdd) { const p = mmdd.split("-"); return p.length === 2 ? p[1] + "." + p[0] + "." : mmdd }
    /// "15. März" for "03-15".
    function customDateDisplay(mmdd) {
        const p = mmdd.split("-").map(Number)
        if (p.length !== 2 || isNaN(p[0]) || isNaN(p[1])) return mmdd
        return new Date(2024, p[0] - 1, p[1]).toLocaleDateString(Fmt.locale, Fmt.pattern("d. MMMM"))
    }
    /// CustomDates.parse: "15.03.", "15.3", "03-15" → valid MM-DD (sorted) and unreadable tokens.
    function parseCustomDates(text) {
        const valid = [], invalid = []
        for (const token of text.split(/[,;\s]+/).filter(t => t !== "")) {
            const t = token.endsWith(".") ? token.slice(0, -1) : token
            let m = NaN, d = NaN
            if (t.indexOf("-") >= 0) { const p = t.split("-"); if (p.length === 2 && /^\d+$/.test(p[0]) && /^\d+$/.test(p[1])) { m = Number(p[0]); d = Number(p[1]) } }
            else { const p = t.split("."); if (p.length === 2 && /^\d+$/.test(p[0]) && /^\d+$/.test(p[1])) { d = Number(p[0]); m = Number(p[1]) } }
            // a leap year accepts 29.02.
            const date = new Date(2024, m - 1, d)
            if (m >= 1 && m <= 12 && d >= 1 && date.getMonth() === m - 1 && date.getDate() === d) {
                const key = (m < 10 ? "0" : "") + m + "-" + (d < 10 ? "0" : "") + d
                if (valid.indexOf(key) < 0) valid.push(key)
            } else invalid.push(token)
        }
        return { valid: valid.sort(), invalid: invalid }
    }
    /// Selects a booking in the list, widening the filters if it is not loaded.
    function revealBooking(id) {
        if (!isUnlocked) return
        cancelLoad("revealBooking")
        if (!bookings.some(b => b.id === id)) {
            sidebarSelection = "all"; period = "all"; directionFilter = "All"; statusFilter = "all"; TagFilter.clear(); searchText = ""
            scope = "All"
            categoryAccountFilter = ({})
            ListFilters.clearAmount()
            MerchantFocus.sidebarChanged()
            searchTimer.stop()
        } else if (["documents", "wealth", "planned", "directDebits", "subscriptions"].includes(sidebarSelection) || DepotState.presentation !== "bookings") {
            sidebarSelection = "all"
        }
        revealTimer.bookingID = id
        revealTimer.vault = vaultGeneration
        revealTimer.request++
        revealTimer.restart()
    }
    property Timer revealTimer: Timer {
        property var bookingID: null
        property int vault: 0
        property int request: 0
        interval: 350
        onTriggered: {
            const id = bookingID, token = request, vgen = vault
            const current = () => model.isUnlocked && model.vaultGeneration === vgen && request === token
            const select = () => {
                if (current() && model.bookings.some(b => b.id === id)) model.selectBooking(id, false, false)
            }
            if (!current()) return
            if (model.selectionLoadRunning || model.isLoadPending("bookings")) { restart(); return }
            if (model.bookings.some(b => b.id === id)) { select(); return }
            const generation = model.listGeneration
            model.loadOffMain("revealBooking", () => [["booking_date", { booking_id: id }]], r => {
                if (!current() || generation !== model.listGeneration || !r[0]) return
                const f = model.currentFilter()
                if (f.date_from === null || f.date_from < r[0]) f.date_from = r[0]
                model.loadOffMain("revealBooking", () => [["count_transactions", { filter: f }]], counts => {
                    if (!current() || generation !== model.listGeneration) return
                    model.listLimit = Math.max(model.listLimit, counts[0])
                    model.reloadBookings(select)
                }, undefined, true)
            }, undefined, true)
        }
    }

    // Abruf-Protokoll (SyncLog.swift, GitHub #238)
    /// Bumped whenever a sync wrote a row; the log window reloads on it.
    property int syncLogVersion: 0
    /// Appends a finished sync; the core scrubs logins, PINs, TANs and long numbers.
    /// SyncLog.swift › syncLogSource(for:): what started the running sync (`connectionID`
    /// defaults to the running one).
    function syncLogSource(connectionID) {
        if (statementsAccountID !== null) return "Statements"
        const id = connectionID === undefined ? syncingConnectionID : connectionID
        if (id !== null && quietSyncConnectionID === id) return "Automatic"
        return "Manual"
    }
    function logSync(connectionID, outcome, message, imported, source) {
        if (!isUnlocked) return
        try {
            core("log_sync", { connection_id: connectionID, source: source || syncLogSource(), outcome: outcome, message: message || "", imported: Math.max(0, imported || 0) })
            syncLogVersion++
        } catch (e) { /* the log must never get in the way of a sync */ }
    }
    readonly property var syncLogOutcomeTitles: ({ Ok: qsTr("Erfolgreich"), Partial: qsTr("Teilweise"), Error: qsTr("Fehler"), Cancelled: qsTr("Abgebrochen") })
    readonly property var syncLogSourceTitles: ({ Manual: qsTr("Manuell"), Automatic: qsTr("Automatisch"), Statements: qsTr("Kontoauszüge") })
    /// CSV of the rows the log window shows.
    function syncLogCSV(entries) {
        const field = s => "\"" + String(s).replace(/"/g, "\"\"") + "\""
        const pad = n => (n < 10 ? "0" : "") + n
        const lines = ["Zeit;Konto;Auslöser;Ergebnis;Neue Buchungen;Meldung"]
        for (const e of entries) {
            const d = new Date(e.timestamp_ms)
            const off = -d.getTimezoneOffset(), sign = off >= 0 ? "+" : "-"
            const date = Fmt.iso(d) + "T" + pad(d.getHours()) + ":" + pad(d.getMinutes()) + ":" + pad(d.getSeconds())
                + sign + pad(Math.floor(Math.abs(off) / 60)) + ":" + pad(Math.abs(off) % 60)
            lines.push([date, field(e.connection_name), syncLogSourceTitles[e.source], syncLogOutcomeTitles[e.outcome], String(e.imported), field(e.message)].join(";"))
        }
        return lines.join("\n") + "\n"
    }

    // MARK: - Demo launch options (LaunchOptions.swift, AppModel.swift › init)
    /// `--view`, `--select`, `--demo-filter`, `--pick`, `--demo-sync`: right after the demo opened.
    function applyLaunchSelection() {
        switch (launchValue("--view")) {
        case "alltag": scope = "Everyday"; break
        case "sparplaene": case "sparpläne": case "investments": scope = "Investments"; break
        case "belege": case "documents": sidebarSelection = "documents"; break
        case "vermoegen": case "vermögen": case "wealth": sidebarSelection = "wealth"; break
        case "vermoegen-cash": sidebarSelection = "wealth"; wealthScope = "cash"; break
        case "vermoegen-wertpapiere": sidebarSelection = "wealth"; wealthScope = "securities"; break
        case "vermoegen-ausschuettungen": sidebarSelection = "wealth"; wealthScope = "securities"; wealthShowsDistributions = true; break
        case "vermoegen-sachwerte": sidebarSelection = "wealth"; wealthScope = "tangibles"; break
        case "geplant": case "planned": sidebarSelection = "planned"; break
        case "lastschriften": case "debits": sidebarSelection = "directDebits"; break
        case "abos": case "subscriptions": sidebarSelection = "subscriptions"; break
        }
        const q = launchValue("--select")
        const account = q ? allAccounts.find(a => a.name.toLowerCase().includes(q)) : null
        if (account) {
            sidebarSelection = "account:" + account.id
            selectedBookingID = null
            // --depot-tab activities|distributions|plans: a securities depot on that tab (#564, #3070, #3019)
            const tab = launchValue("--depot-tab")
            if (DepotState.depotTabs.some(t => t.id === tab)) DepotState.depotTab = tab
        }
        switch (launchValue("--demo-filter")) {
        case "income": directionFilter = "Income"; break
        case "expense": case "expenses": directionFilter = "Expense"; break
        }
        reloadBookings()
        if (account && selectedBookingID === null && bookings.length) selectedBookingID = bookings[0].id
        const p = launchValue("--pick")
        const pick = p ? bookings.find(b => (b.merchant_name || "").toLowerCase().includes(p) || (b.counterparty || "").toLowerCase().includes(p)) : null
        if (pick) selectedBookingID = pick.id
        // --merchant-list: with --pick, open the list of that booking's merchant (#495)
        if (pick && launchArgs.indexOf("--merchant-list") >= 0) MerchantFocus.focusMerchant(pick)
        // Sachwerte (#87): --pick also selects an item by name
        const item = p && account && isTangible(account.id) ? assetItems(account.id).find(i => i.setup.name.toLowerCase().includes(p)) : null
        if (item) selectAssetItem(item.id)
        if (optionDemoSync) Qt.callLater(requestSyncAll)
        // the start view of the launch arguments is where ‹ › begin (#3102)
        Qt.callLater(Navigation.reset)
    }
    /// `--demo-sheet` / `--demo-settings`: presented once, shortly after the vault is open.
    property bool demoDialogsPresented: false
    property Timer demoDialogTimer: Timer {
        interval: 600
        running: model.vaultState === "open" && !model.demoDialogsPresented
        onTriggered: model.presentLaunchOptions()
    }
    function presentLaunchOptions() {
        demoDialogsPresented = true
        if (demoSettings !== "") {
            const parts = demoSettings.split(":")
            if (parts[0] === "groups") {
                // the group editor is a sheet of the main window (Swift: showGroupManager)
                showGroupManager = true
            } else {
                // "logos": the merchant logos are a section of „Händler“ (#1373)
                const tabs = { general: "general", banks: "banks", merchants: "merchants", logos: "merchants",
                               security: "security", external: "externalAccess" }
                settingsTab = tabs[parts[0]] || "general"
                demoSettingsSheet = parts.length > 1 ? parts[1] : ""
                showSettings = true
                screenshotWindow = qsTr("Einstellungen")
            }
        }
        if (demoSheet !== "" && !Payments.presentDemoSheet(demoSheet) && !DirectDebits.presentDemoSheet(demoSheet)) presentDemoSheet(demoSheet)
        // `report[:<sheet>]` (RootView.swift): the bug report over the view or the demo sheet,
        // once that is laid out; `--screenshot` then saves the report window
        if (demoSheetOpensReport) {
            screenshotWindow = qsTr("Problem melden")
            demoReportTimer.start()
        }
    }
    property Timer demoReportTimer: Timer { interval: 1200; onTriggered: model.showBugReport = true }
    /// The one switch for `--demo-sheet <name>` (AppModel.swift › presentDemoSheet):
    /// opens that sheet pre-filled with fictional data.
    function presentDemoSheet(name) {
        const top = categories.find(c => c.depth === 0)
        switch (name) {
        case "refund": case "refund-reverse": case "refund-before": case "refund-linked": case "refund-group": {
            // fictional bookings only ever go into the demo vault
            if (!demoActive) break
            const vaultIdentity = core("refund_vault_identity")
            loadOffMain("refundDemo", () => [["seed_refund_demo", { vault_identity: vaultIdentity, date: new Date().toISOString().slice(0, 10), linked: name === "refund-linked" }]], r => {
                reloadAll()
                sidebarSelection = "account:" + r[0].account
                reloadBookings()
                if (name === "refund" || name === "refund-reverse") refundBookingID = name === "refund" ? r[0].refund : r[0].original
                if (name === "refund-group") {
                    // two orders of the multiple selection, assigned together (#3399)
                    const ids = {}
                    for (const id of r[0].others.slice(1, 3)) ids[id] = true
                    selectedBookingIDs = ids; selectedBookingID = r[0].others[2]
                    refundGroupIDs = r[0].others.slice(1, 3)
                }
            }, undefined, true)
            break
        }
        // Darstellung › Kopfleiste anpassen … (#2876)
        case "header-layout": BookingHeaderLayout.showCustomizer = true; screenshotWindow = qsTr("Kopfleiste anpassen"); break
        case "account-selection":
            // choice of accounts another login already delivers (#346)
            accountSelectionConnection = connections.length ? connections[connections.length - 1] : null
            break
        case "icon-color": {
            // the "Symbol & Farbe" popover of the first account (#167)
            const a = allAccounts.length ? allAccounts[0] : null
            if (a) iconColorTarget = { type: "account", id: a.id }
            break
        }
        case "icon-color-category": if (top) iconColorCategoryID = top.id; break
        // Sachwerte: asset (new item) | asset-edit | asset-values | asset-quantities (the car)
        case "asset": case "asset-edit": case "asset-values": case "asset-quantities": {
            const account = Object.keys(tangibleAccountIDs).map(Number)[0]
            if (account === undefined) break
            const car = assetItems(account).find(i => i.setup.symbol === "car.side.fill")
            if ((name === "asset-values" || name === "asset-quantities") && car) openAssetAction(name === "asset-values" ? "values" : "quantities", car.id)
            else openAssetEditor(account, name === "asset-edit" && car ? car.id : null)
            break
        }
        case "category": if (top) newCategoryRequest = { parent: top.id }; break
        // „Aus dem Postfach abrufen“ (#2379): a norisbank login in the demo vault, its Postfach
        // in the browser window (the bank's own sign-in page)
        case "postbox": {
            if (!demoActive) break
            const id = core("add_fints_connection", { blz: "10077777", url: "https://fints.norisbank.de/", display_name: "norisbank",
                                                      login_name: "demo", tan_medium: "" })
            reloadAll(() => openPostbox(id, postboxWebURL(id)))
            break
        }
        // "Umsatz aufteilen" › „50 %“ of the first expense (#1663)
        case "split": {
            const b = bookings.find(x => x.amount_cents < 0)
            if (b) openSplit(b, 50)
            break
        }
        // Konten › Tags verwalten … (#228)
        // `tags-accounts`: the first tag's bookings per account (TagManagerSheet.qml)
        case "tags": case "tags-accounts": TagManager.open(); break
        // the header's tag filter (#228, part 3) with the first tag ticked
        case "tag-filter":
            if (TagsModel.tags.length) TagFilter.set([TagsModel.tags[0].id], false)
            TagFilter.shown = true
            break
        case "export":
            // Export dialog on the current view's demo bookings.
            period = previousMonthPeriod()
            openBookingExport(false)
            break
        case "print":
            // Print dialog (GitHub #53) on last month's demo bookings.
            period = previousMonthPeriod()
            openPrintSheet()
            break
        case "transfer": case "transfer-confirm": case "transfer-girocode": case "transfer-clipboard":
            if (transferAccounts.length) sidebarSelection = "account:" + transferAccounts[0].id
            openTransfer()
            // transfer-clipboard: empty form, the sheet offers the payment in its clipboard banner (#663)
            if (demoSheet !== "transfer-clipboard") setDraft({ name: "Stadtwerke München", iban: groupedIBAN("DE89370400440532013000"), amountText: Fmt.plain(8500),
                       purpose: "Abschlag Strom Kd-Nr 482910" })
            break
        case "moneymoney":
            demoImportPreview = {
                total_rows: 4820, new_bookings: 4820, duplicates_skipped_or_enriched: 0, notes_count: 312,
                date_range_start: "2012-01-03", date_range_end: "2026-10-30",
                detected_categories: ["Haushalt > Lebensmittel", "Gehalt", "Steuern", "Wohnen > Miete", "Mobilität > Tanken", "Freizeit > Restaurants", "Versicherungen", "Reisen"],
                sample_bookings: [], suggested_account_name: "Import-Archiv", suggested_account_id: null
            }
            showMoneyMoneyImport = true
            break
        case "moneymoney-db":
        case "moneymoney-db:done":
            demoDbPreview = demoMoneyMoneyDbPreview(allAccounts.find(a => a.kind === "Checking") || null)
            showMoneyMoneyImport = true
            break
        case "recurring": showRecurringSheet = true; break
        case "savings": {
            const a = allAccounts.find(a => SavingsInterest.canConfigure(a))
            if (a) SavingsInterest.openEditor(a.id)
            break
        }
        case "categories": openCategoryManager(); break
        case "duplicates": Duplicates.open(); break
        case "rules": openRuleEditor(null); break
        case "rule-edit": reloadRules(); ruleDraft = rules.length ? rules[0] : null; showRuleEditor = true; break
        // a rule that only adds tags (#580)
        case "rule-tags": reloadRules(); ruleDraft = rules.find(r => r.category_id === 0) || (rules.length ? rules[0] : null); showRuleEditor = true; break
        case "palette": showCommandPalette = true; break
        case "categorizer":
            if (selectedBookingID === null && bookings.length) selectedBookingID = bookings[0].id
            showCategorizer = true
            break
        case "delete-bookings": {
            // the question before deleting two bookings (#2502)
            const ids = {}
            for (const b of bookings.slice(0, 2)) ids[b.id] = true
            selectedBookingIDs = ids
            BookingDeletion.askSelected()
            break
        }
        case "error":
            // the sync error alert of a rejected FinTS registration (product-ID alternatives)
            if (!connections.length) break
            errorTitle = qsTr("Abruf von „%1“ fehlgeschlagen").arg(connections[0].display_name)
            errorRetry = () => {}
            errorAlternatives = [{ title: qsTr("Eigene Registrierung ersetzen …"), action: enterOwnProductID },
                                 { title: qsTr("Mit GiroCrab-Registrierung erneut versuchen"), action: () => {} }]
            errorMessage = "Bank meldet 9078: Das Produkt ist nicht registriert."
            break
        case "error-batch":
            // the error alert of "Alle abrufen" with logins still waiting (#1041)
            if (!connections.length) break
            errorTitle = qsTr("Abruf von „%1“ fehlgeschlagen").arg(connections[0].display_name)
            errorRetry = () => {}
            errorAlternatives = [{ title: qsTr("Alle abbrechen"), action: () => {} }]
            errorCloseTitle = qsTr("Überspringen")
            errorMessage = "Die Verbindung zur Bank ist fehlgeschlagen."
            break
        case "payee-match": case "payee-close": case "payee-nomatch": {
            const connection = connections.length ? connections[0] : null
            if (!connection) break
            const result = name === "payee-match" ? "Match" : name === "payee-close" ? "CloseMatch" : "NoMatch"
            payeeCheck = { connection: connection, busy: false, check: {
                result: result, entered_name: "Stadtwerke Muenchen", iban: "DE89370400440532013000",
                bank_name: result === "CloseMatch" ? "Stadtwerke München GmbH" : null, reason: null,
                notice: result === "NoMatch" ? "Wenn Sie die Überweisung trotzdem freigeben, kann das Geld an einen anderen Empfänger gehen." : null } }
            break
        }
        }
    }

    // MARK: - Web logins
    // AppModel.swift › webLoginConnection, applyBrowserSession, PortalUI.swift (model glue),
    // AmazonUI.swift › importAmazonOrders. The sheet is WebLoginSheet.qml (loaded on demand
    // by Main.qml, QtWebEngine stays optional). Cookies stay in the off-the-record browser
    // profile and, for Trade Republic, in the vault; QML never sees them.
    function cardUsesEnableBanking(optIn, hasApp, hasKey) { return (optIn || "").trim() === "1" && hasApp && hasKey }
    function enableBankingOptInKey(kind) { return kind === "AmazonVisa" ? "enablebanking.use.amazonvisa" : "enablebanking.use.amex" }
    /// ConnectorKind.portalURL (+ the Trade Republic login page of WebLoginSheet).
    function portalURL(kind) {
        switch (kind) {
        case "AmericanExpress": return "https://global.americanexpress.com/activity/recent"
        // Amazon Visa customer portal (Open Bank / Zinia); www.openbank.de has no card login.
        case "AmazonVisa": return "https://kunden.openbankpay.com/amazon/login"
        case "Quirion": return "https://banking.quirion.de/login/"
        // starts the B2C sign-in (302 to login.schwaebisch-hall.de), SchwaebischHallScripts.loginURL
        case "SchwaebischHall": return "https://www.schwaebisch-hall.de/bin/bshweb/authentication"
        case "EquatePlus": return "https://www.equateplus.com/EquatePlusParticipant2/?login"
        case "UnionInvestment": return "https://anlegen.meindepot.union-investment.de/dashboard/super"
        case "Fnz": return "https://portal.fnz.de/"
        case "AmazonOrders": return "https://www.amazon.de/gp/css/order-history"
        case "TradeRepublic": return "https://app.traderepublic.com/login"
        // AdvanziaBrowserSession: the portal; its sign-in runs on id.advanzia.com
        case "Advanzia": return "https://mein.advanzia.com/"
        default: return ""
        }
    }
    /// ConnectorKind.portalTransactionsURL: opened once after sign-in when the portal lands elsewhere.
    function portalTransactionsURL(kind) { return kind === "AmazonVisa" ? "https://kunden.openbankpay.com/amazon/transactions" : "" }
    /// ConnectorKind.portalHosts
    function portalHosts(kind) {
        switch (kind) {
        case "AmericanExpress": return ["americanexpress.com", "aexp.com"]
        case "AmazonVisa": return ["openbankpay.com", "openbank.de", "openbank.com", "zinia.de", "zinia.com"]
        case "AmazonOrders": return ["amazon.de", "amazon.com"]
        case "Fnz": return ["portal.fnz.de"]
        case "Quirion": return ["banking.quirion.de"]
        case "SchwaebischHall": return ["www.schwaebisch-hall.de", "login.schwaebisch-hall.de"]
        case "EquatePlus": return ["www.equateplus.com", "www.emea.equateplus.com", "www.na.equateplus.com"]
        // sign-in (Keycloak) and API run on service.*; the captcha on frcapi.com is a sub-resource
        case "UnionInvestment": return ["anlegen.meindepot.union-investment.de", "service.meindepot.union-investment.de"]
        case "TradeRepublic": return ["traderepublic.com"]
        // sign-in host included: its cookies are this login's session (kept in the vault)
        case "Advanzia": return ["mein.advanzia.com", "id.advanzia.com"]
        default: return []
        }
    }
    /// PortalDomains(kind:): the portal's hosts, its start page's host and the base domain of each.
    function portalDomains(kind) {
        const all = {}
        let hosts = portalHosts(kind)
        if (kind !== "AmazonOrders" && portalURL(kind)) hosts = hosts.concat([new URL(portalURL(kind)).hostname])
        for (const h0 of hosts) {
            const h = h0.toLowerCase()
            if (!h) continue
            all[h] = true
            all[h.split(".").slice(-2).join(".")] = true
        }
        return Object.keys(all).sort()
    }
    /// PortalDomains.allows: matched on label boundaries (`openbankpay.com.evil.io` is not allowed).
    function domainAllows(domains, host) {
        let h = (host || "").toLowerCase()
        if (!h) return false
        if (h.endsWith(".")) h = h.slice(0, -1)
        return domains.some(d => h === d || h.endsWith("." + d))
    }

    /// Embedded web-portal login unless the card was switched to Enable Banking (PSD2)
    /// under "Erweitert" *and* the credentials are set (PortalUI.swift › usesPortal).
    function usesPortalLogin(c) {
        if (isMagicDemoLogin(c.login_name)) return false
        if (!isDemo && ["Advanzia", "AmazonOrders", "Fnz", "Quirion", "SchwaebischHall", "EquatePlus", "UnionInvestment"].indexOf(c.connector) >= 0) return true
        if (isDemo || (c.connector !== "AmericanExpress" && c.connector !== "AmazonVisa")) return false
        const optIn = settingEntry(enableBankingOptInKey(c.connector))
        // the card's own application (#824) or the default one
        const app = connectionEnableBankingApp(c.id)
        return !cardUsesEnableBanking(optIn ? optIn.value : "", !!(app && app.application_id), !!(app && app.has_key))
    }

    /// Not opened while the banking policy blocks this login (security lock); a lock
    /// or vault switch ends the browser login like every other bank dialog.
    property Connections webLoginWatch: Connections {
        target: model
        function onWebLoginConnectionChanged() {
            const c = model.webLoginConnection
            if (!c) return
            const gate = model.bankingGate(c)
            if (gate) {
                model.webLoginConnection = null
                model.errorTitle = model.bankingGateTitle(gate)
                model.errorMessage = model.bankingPolicy.message
            }
        }
        function onVaultStateChanged() { if (model.vaultState !== "open") { model.webLoginConnection = null; model.accountSelectionConnection = null } }
    }

    /// Portal sheet closed after its work (Swift: `model.webLoginConnection = nil`): a batch
    /// ("Konten abrufen" of a group) goes on with the next login instead of stalling.
    function closeWebLogin() {
        webLoginConnection = null
        if (syncBatchTotal > 1) syncNextInQueue()
        else resetSyncBatch()
    }

    /// Trade Republic: cookies of the browser login -> vault -> sync without 2FA.
    function applyBrowserSession(connection) {
        webLoginConnection = null
        try {
            core("apply_web_session", { connection_id: connection.id, domains: portalHosts("TradeRepublic") })
            toast = qsTr("Trade-Republic-Sitzung übernommen")
            startSync(connections.find(c => c.id === connection.id) || connection, "")
        } catch (e) {
            resetSyncBatch()   // like any sync error: ends "Alle abrufen" instead of stalling it
            errorTitle = qsTr("Anmeldung konnte nicht übernommen werden")
            errorMessage = e.message
        }
    }
    /// WebLoginSheet.removeSessionCookies (`sessionOnly`) / clearAllTradeRepublicWebData
    /// (with `connectionId`: also the cookies kept in the vault for that login).
    function clearTradeRepublicWebData(sessionOnly, connectionId) {
        try {
            core("web_clear_cookies", { domains: portalHosts("TradeRepublic"), name: sessionOnly ? "tr_session" : null,
                                        connection_id: sessionOnly ? null : (connectionId === undefined ? null : connectionId) })
        } catch (e) {}
    }
    /// clearPortalSession(kind): the portal's cookies in the browser profile and in the vault.
    function clearPortalSession(kind, connectionId) {
        try { core("web_clear_cookies", { domains: portalDomains(kind), name: null, connection_id: connectionId === undefined ? null : connectionId }) } catch (e) {}
    }
    // Web sessions across restarts (WKWebsiteDataStore.default() on the Mac): the portal's
    // cookies are kept encrypted in the vault per login and put back into the
    // off-the-record profile before the login page loads. Trade Republic's `tr_session`
    // has its own place (the connection's session), so it is left out here.
    function webCookieArgs(c) {
        return { connection_id: c.id, domains: portalDomains(c.connector), skip_names: c.connector === "TradeRepublic" ? ["tr_session"] : [] }
    }
    function saveWebCookies(c) { if (c && isUnlocked) { try { core("web_save_cookies", webCookieArgs(c)) } catch (e) { console.warn("web cookies not saved:", e.message) } } }
    function restoreWebCookies(c) { if (c && isUnlocked) { try { return core("web_restore_cookies", webCookieArgs(c)) } catch (e) { console.warn("web cookies not restored:", e.message) } } return 0 }
    function forgetWebCookies(id) { try { core("web_forget_cookies", { connection_id: id }) } catch (e) {} }
    /// Returns true when bookings were recognised (even if all were already known).
    /// `cardKeys` parallel to `bodies`, `cards` = [PortalCard]: one account per card (#243).
    function importPortalCapture(c, bodies, rowsJSON, cardKeys, cards) {
        try {
            const s = core("import_portal_capture_cards", { connection_id: c.id, json_bodies: bodies, card_keys: cardKeys || [],
                                                            cards: cards || [], dom_rows_json: rowsJSON })
            let text = qsTr("%1: %2 neue Buchungen, %3 kategorisiert").arg(c.display_name).arg(s.transactions_imported).arg(s.transactions_categorized)
            if (s.transactions_skipped_archived) text += " · " + qsTr("%1 Buchungen archivierter Konten übersprungen").arg(s.transactions_skipped_archived)
            toast = text
            saveWebCookies(c)   // signed in: keep the session
            reloadAll()
            // several cards behind one login (#243): new ones wait for the choice
            checkPendingAccountSelection()
            return true
        } catch (e) {
            console.warn("portal import failed:", e.message)
            return false
        }
    }
    /// Number of bookings recognised in the capture right now (nothing stored), off the GUI thread.
    function previewPortalCapture(c, bodies, rowsJSON, done) {
        coreAsync("preview_portal_capture", { connection_id: c.id, json_bodies: bodies, dom_rows_json: rowsJSON },
                  n => done(n || 0), () => done(0))
    }
    /// PortalUI.swift › importStatement: CSV or PDF statement of a portal card.
    function importStatement(c, fileUrl) {
        const path = decodeURIComponent(String(fileUrl).replace(/^file:\/\//, ""))
        const name = path.split("/").pop()
        try {
            const s = core("import_statement_file", { connection_id: c.id, path: path })
            toast = qsTr("%1: %2 neue Buchungen aus %3").arg(c.display_name).arg(s.transactions_imported).arg(name)
            reloadAll()
        } catch (e) {
            if (e.message.startsWith("Ungültige Eingabe")) {
                errorTitle = qsTr("Keine Umsätze erkannt")
                errorMessage = qsTr("In %1 wurden keine Umsätze erkannt. Erwartet: CSV mit Datum, Beschreibung, Betrag oder ein Kontoauszug als PDF mit Textebene.").arg(name)
            } else {
                errorTitle = qsTr("Kontoauszug-Import fehlgeschlagen")
                errorMessage = e.message
            }
        }
    }
    /// PortalUI.swift › usesFileImport (#975): connections fed by an export file the user picks (no login, no sync).
    function usesFileImport(c) { return c.connector === "Finpension" && !isDemo && !isMagicDemoLogin(c.login_name) }
    /// PortalUI.swift › importFinpension (#975): the Finpension export (CSV or JSON) of this connection.
    function importFinpension(c, fileUrl) {
        const path = localPath(fileUrl)
        const name = path.split("/").pop()
        const gen = vaultGeneration
        // like `pinVault()`: the worker refuses the import once another vault is in front
        const identity = run(() => core("refund_vault_identity"))
        if (identity === undefined) return
        coreAsync("import_finpension_file", { connection_id: c.id, path: path, vault_identity: identity }, s => {
            if (gen !== vaultGeneration) return
            toast = qsTr("%1: %2 neue Buchungen aus %3").arg(c.display_name).arg(s.transactions_imported).arg(name)
            reloadAll()
        }, e => {
            // locked or switched vault meanwhile: no error over another vault
            if (gen !== vaultGeneration) return
            const err = parseCoreError(e)
            if (err.kind === "InvalidInput") {
                errorTitle = qsTr("Nichts erkannt")
                errorMessage = qsTr("In %1 wurden keine Finpension-Positionen oder -Buchungen erkannt. Erwartet: CSV oder JSON-Export mit ISIN, Anzahl, Kurs, Marktwert bzw. Datum, Beschreibung, Betrag.").arg(name)
            } else {
                errorTitle = qsTr("Finpension-Import fehlgeschlagen")
                errorMessage = err.message
            }
        })
    }
    /// AmazonUI.swift › importAmazonOrders. Returns true when orders were recognised.
    function importAmazonOrders(c, json) {
        try {
            const s = core("import_amazon_orders", { connection_id: c.id, orders_json: json })
            toast = qsTr("%1: %2 neue Buchungen, %3 kategorisiert").arg(c.display_name).arg(s.transactions_imported).arg(s.transactions_categorized)
            saveWebCookies(c)   // signed in: keep the session
            reloadAll()
            return true
        } catch (e) {
            errorTitle = qsTr("Amazon-Bestellungen konnten nicht übernommen werden")
            errorMessage = e.message
            return false
        }
    }
    /// `coreAsync` as a promise (FNZ / quirion import steps).
    function corePromise(method, args) {
        return new Promise((resolve, reject) => coreAsync(method, args, resolve, e => reject(new Error(parseCoreError(e).message))))
    }
}

import QtQuick
import QtQuick.Controls
import QtQuick.Layouts
import QtQuick.Shapes

// BookingListView.swift › BookingStreamView: header card on top (macOS),
// then a scrolling stream of statistics cards and day cards with booking rows.
Rectangle {
    id: stream
    // The list on the Rust model BookingListModel (booking_list.rs): every booking of the filter
    // is a row from the start, only the pages in view are loaded (skeleton rows until then), so
    // the scroll bar spans the whole history and a jump never builds the rows in between.
    // „Neue Umsätze“ (cards per account, a short list) keeps AppModel.streamModel.
    readonly property bool paged: AppModel.sidebarSelection !== "newBookings"
    onPagedChanged: AppModel.listSource = paged ? pagedSource : null
    Component.onCompleted: AppModel.listSource = paged ? pagedSource : null
    readonly property var pagedSource: ({
        // reads `selectedRevision`: the inspector follows a deep booking whose page was reloaded;
        // the selected one also when its page left the cache (`selectedJson`)
        booking: id => {
            const r = stream.selectedRevision >= 0 ? pagedRows.rowOf(id) : -1
            // a current page first; for the selected booking its snapshot (read by id after every
            // edit) rather than a page from before the refresh
            const j = r >= 0 && pagedRows.freshAt(r) ? pagedRows.bookingAt(r)
                    : id === AppModel.selectedBookingID && stream.selectedJson !== "" ? stream.selectedJson
                    : r >= 0 ? pagedRows.bookingAt(r) : ""
            const b = j ? JSON.parse(j) : null
            return b && b.id === id ? b : null
        },
        // `delta` may be ±Infinity (Pos1/Ende); nothing selected counts as just above the first row.
        // A row whose page is not loaded yet is scrolled to and selected once it is there.
        neighbor: (id, delta) => {
            const r = id === null ? -1 : stream.rowOfSelected(id)
            const t = Math.max(0, Math.min(pagedRows.count - 1, r + delta))
            const j = pagedRows.freshAt(t) ? pagedRows.bookingAt(t) : ""
            if (j) return JSON.parse(j).id
            // waiting for the page anyway: a saved or stale rank of the selected booking may be off
            // after a refresh, so the step is taken again from its current row once that is there
            // (`onPageLoaded`); Pos1/Ende are direct targets
            const exact = id === null || !isFinite(delta) || pagedRows.freshAt(r)
            stream.relativeMove = exact ? null : { id: id, delta: delta, target: t }
            stream.selectRowWhenLoaded = t
            list.positionViewAtIndex(t, ListView.Contain)
            list.wantVisible()
            return null
        },
        // the selected bookings beyond the loaded rows (`onBookingsReady`)
        requestBookings: ids => pagedRows.requestBookings(JSON.stringify(ids)),
        // a new selection action starts (also on the booking already selected, which changes
        // no id): a selection still waiting for its row is dropped
        selectionStarted: () => { stream.selectRowWhenLoaded = -1; stream.pendingRange = null; stream.oldestDayPending = false },
        // also a booking whose page left the cache; `checkMembers` drops what an edit moved out
        keeps: id => stream.pagedFilterNow() === stream.pagedFilter && (pagedRows.rowOf(id) >= 0 || pagedRows.knows(id)),
        // null: a row in between is not loaded or from before a refresh; the whole range is
        // then read from the current list by the two ids (`onRangeReady`)
        idsBetween: (a, b) => {
            const ids = {}
            const ra = pagedRows.rowOf(a), rb = pagedRows.rowOf(b)
            if (rb < 0 || (ra < 0 && !pagedRows.knows(a))) { ids[b] = true; return ids }
            // an anchor whose page left the cache: its saved rank may be off, the range is read by id
            if (ra < 0) {
                stream.pendingRange = { anchor: a, focus: b }
                pagedRows.requestRange(a, b)
                return null
            }
            for (let r = Math.min(ra, rb); r <= Math.max(ra, rb); r++) {
                const j = pagedRows.freshAt(r) ? pagedRows.bookingAt(r) : ""
                if (!j) {
                    stream.pendingRange = { anchor: a, focus: b }
                    pagedRows.requestRange(a, b)
                    return null
                }
                ids[JSON.parse(j).id] = true
            }
            return ids
        }
    })
    BookingListModel {
        id: pagedRows
        onBalances: json => ListBalances.merge(JSON.parse(json))
        onPageLoaded: {
            Qt.callLater(list.trackTopDay)
            // the bubble at the scroll bar gets its date once the page in view is there
            if (vbar.pressed || list.moving) scrollDate.show()
            // a deep selected booking reloaded (an edit): the inspector shows the new state
            const id = AppModel.selectedBookingID
            if (id !== null && !AppModel.bookings.some(b => b.id === id)) {
                const r = pagedRows.rowOf(id), j = r >= 0 && pagedRows.freshAt(r) ? pagedRows.bookingAt(r) : ""
                if (j && j !== stream.selectedJson) { stream.selectedJson = j; stream.selectedRevision++ }
            }
            if (id !== null) { const r = pagedRows.rowOf(id); if (r >= 0) stream.selectedRow = r }
            // a day jump before every booking: the oldest day is known once the last row is there
            if (stream.oldestDayPending) {
                // the last row of the current list (a page from before a refresh may be off)
                const d = pagedRows.freshAt(pagedRows.count - 1) ? pagedRows.dateAt(pagedRows.count - 1) : ""
                if (d === "") return
                stream.oldestDayPending = false
                stream.jumpToRow(pagedRows.rowForDate(d))
                return
            }
            // a relative step from a saved rank: taken again from the booking's current row
            const m = stream.relativeMove
            if (m && m.target === stream.selectRowWhenLoaded) {
                const from = pagedRows.rowOf(m.id)
                if (from >= 0 && pagedRows.freshAt(from)) {
                    stream.relativeMove = null
                    const t = Math.max(0, Math.min(pagedRows.count - 1, from + m.delta))
                    if (t !== stream.selectRowWhenLoaded) {
                        stream.selectRowWhenLoaded = t
                        list.positionViewAtIndex(t, ListView.Contain)
                        list.wantVisible()
                    }
                }
            }
            if (stream.selectRowWhenLoaded < 0 || !pagedRows.freshAt(stream.selectRowWhenLoaded)) return
            const k = pagedRows.bookingAt(stream.selectRowWhenLoaded)
            if (k) { stream.selectRowWhenLoaded = -1; AppModel.selectBooking(JSON.parse(k).id, false, false) }
        }
        onRangeReady: (anchor, focus, json) => {
            const p = stream.pendingRange
            if (!p || p.anchor !== anchor || p.focus !== focus) return
            stream.pendingRange = null
            const ids = {}
            for (const id of JSON.parse(json)) ids[id] = true
            // both ends must be in it: otherwise the list changed under the range
            if (!ids[p.focus] || !ids[p.anchor]) return
            AppModel.selectedBookingIDs = ids
            AppModel.selectedBookingID = p.focus
        }
        onBookingsReady: json => AppModel.addSelectionBookings(JSON.parse(json))
        onMembersChecked: json => {
            const r = JSON.parse(json), gone = {}
            for (const id of r.checked) gone[id] = true
            for (const id of r.present) delete gone[id]
            const kept = {}
            let dropped = false
            for (const k of Object.keys(AppModel.selectedBookingIDs)) {
                // the focused booking stays (like the sticky booking of the old list)
                if (gone[k] && Number(k) !== AppModel.selectedBookingID) dropped = true
                else kept[k] = true
            }
            if (dropped) AppModel.selectedBookingIDs = kept
        }
    }
    /// row to select once its page is loaded (Pos1/Ende, day jump from the balance chart);
    /// another selection or a new filter cancels it
    property int selectRowWhenLoaded: -1
    /// ↑/↓ from a booking whose row was not current: { id, delta, target } (`neighbor`)
    property var relativeMove: null
    /// Umschalt-Klick over rows not loaded: `{ anchor, focus }` (booking ids) until the range is there
    property var pendingRange: null
    /// the selected deep booking as last shown, and a counter the inspector's binding reads
    property string selectedJson: ""
    property int selectedRevision: 0
    /// the row of the selected booking when it was last seen: the anchor of arrow keys and
    /// Umschalt-Klick when its page has left the cache since
    property int selectedRow: -1
    function rowOfSelected(id) {
        const r = pagedRows.rowOf(id)
        return r >= 0 ? r : id === AppModel.selectedBookingID ? stream.selectedRow : -1
    }
    /// a day jump before every booking waits for the last row (`onPageLoaded`)
    property bool oldestDayPending: false
    /// `row` to the top, its booking selected (once its page is there)
    function jumpToRow(r) {
        if (r < 0) return
        // a newer jump replaces one still waiting, and an older ↑/↓ step or Umschalt-range
        stream.oldestDayPending = false
        stream.selectRowWhenLoaded = -1
        stream.relativeMove = null
        stream.pendingRange = null
        list.pinnedTop = false
        list.positionViewAtIndex(r, ListView.Beginning)
        const j = pagedRows.freshAt(r) ? pagedRows.bookingAt(r) : ""
        if (j) AppModel.selectBooking(JSON.parse(j).id, false, false)
        stream.selectRowWhenLoaded = j ? -1 : r
        list.wantVisible()
    }
    /// the filter the model holds; the old list's limit must not make an edit look like a new filter
    property string pagedFilter: ""
    function pagedFilterNow() { const f = ListBalances.listFilter(); f.limit = 0; f.offset = 0; return JSON.stringify(f) }
    function reloadPaged() {
        if (!stream.paged || !AppModel.isUnlocked) return
        const now = stream.pagedFilterNow()
        const same = now === stream.pagedFilter
        if (!same) {
            stream.selectRowWhenLoaded = -1
            stream.pendingRange = null
            stream.oldestDayPending = false
            stream.selectedRow = -1
        }
        stream.pagedFilter = now
        pagedRows.setFilter(now)   // a new list revision: answers asked for before are dropped
        if (same) {
            // an edit: the selected bookings it moved out of the list leave the selection
            const ids = Object.keys(AppModel.selectedBookingIDs).map(Number)
            if (ids.length > 1) pagedRows.checkMembers(JSON.stringify(ids))
            // a range still on its way is asked for again on the new revision, by its two ids
            const p = stream.pendingRange
            if (p) pagedRows.requestRange(p.anchor, p.focus)
            // a waiting row target (Pos1/Ende, day jump) may not exist any more or hold another
            // booking: it is dropped
            stream.selectRowWhenLoaded = -1
            stream.oldestDayPending = false
            // the selected deep booking is read again by id, also while a page from before the
            // edit still holds it (it may have left the list, e.g. given a category)
            const id = AppModel.selectedBookingID
            if (id !== null && stream.selectedJson !== "" && !AppModel.bookings.some(b => b.id === id)) {
                const fresh = AppModel.freshBooking(JSON.parse(stream.selectedJson))
                if (fresh && fresh.id === id) { stream.selectedJson = JSON.stringify(fresh); stream.selectedRevision++ }
            }
        }
        Qt.callLater(list.wantVisible)
    }
    Connections {
        target: AppModel
        enabled: stream.paged
        function onPageChanged() { Qt.callLater(stream.reloadPaged) }
        // a booking checked while selected under „Neu“ stays at its row until the selection
        // moves (AppModel.lingeringBookingID, #470), like in the first page
        function onLingeringBookingIDChanged() {
            const id = AppModel.lingeringBookingID, kept = id !== null ? AppModel.bookingByID(id) : null
            if (id === null) { pagedRows.clearLinger(); return }
            const r = stream.rowOfSelected(id)
            if (kept !== null && kept.id === id && r >= 0) pagedRows.setLinger(r, JSON.stringify(kept))
        }
        function onSelectedBookingIDChanged() {
            // the snapshot of a deep selected booking, for when its page leaves the cache
            const id = AppModel.selectedBookingID
            const r = id === null ? -1 : pagedRows.rowOf(id)
            stream.selectedRow = r
            stream.selectedJson = r >= 0 ? pagedRows.bookingAt(r) : ""
        }
    }
    /// height of a skeleton row: follows the rows drawn so far, so the list hardly moves
    /// when a page replaces its skeletons
    property real skeletonHeight: (BookingPrefs.density === "compact" ? 36 : 62) * Theme.textScale
    /// one shimmer phase for every skeleton row (0 → 1, repeating)
    property real shimmer: 0
    NumberAnimation on shimmer { from: 0; to: 1; duration: 1200; loops: Animation.Infinite
                                 running: stream.visible && (stream.paged || AppModel.isLoadingSelection) }
    color: Theme.canvas
    readonly property bool isOverview: AppModel.sidebarSelection === "all"
    readonly property bool isNewBookings: AppModel.sidebarSelection === "newBookings"
    /// Cashflow and budget cards: overview always, a single account only when toggled on; never in „Neue Umsätze“
    /// (BookingListView.swift, #611; depots have their own view since #564). Each card follows its own switch
    /// (ViewLayout.cards, #544): the budgets stay when „Auswertungen anzeigen“ is off.
    readonly property bool showsAnalytics: (AppModel.showStatistics || AppModel.showBudgets) && !isNewBookings && AppModel.allAccounts.length > 0
                                           && (isOverview || showAnalytics) && AppModel.scope !== "Investments"
    /// @AppStorage("showAccountAnalytics")
    readonly property bool showAnalytics: AppModel.uiDefaults.showAccountAnalytics
    /// No accounts in the personal vault: the welcome card replaces header and placeholder.
    readonly property bool emptyVault: !AppModel.demoActive && AppModel.allAccounts.length === 0

    focus: true
    Keys.onDownPressed: AppModel.moveSelection(1)
    Keys.onUpPressed: AppModel.moveSelection(-1)
    Keys.onPressed: e => {
        // Bild↓/Bild↑ page through the list, Pos1/Ende jump to its ends (#1561); the list scrolls
        // also when the target row is already selected (Mac: keyboardScrollToken)
        const page = { [Qt.Key_PageDown]: AppModel.keyboardPageStep, [Qt.Key_PageUp]: -AppModel.keyboardPageStep,
                       [Qt.Key_Home]: -Infinity, [Qt.Key_End]: Infinity }[e.key]
        if (page !== undefined && !(e.modifiers & (Qt.ControlModifier | Qt.AltModifier | Qt.MetaModifier | Qt.ShiftModifier))) {
            AppModel.moveSelection(page)
            Qt.callLater(list.revealSelection)
            e.accepted = true
            return
        }
        if (AppModel.screenshotMode || AppModel.selectedBooking === null) return
        const b = AppModel.selectedBooking
        // Strg+C copies the selected booking (Bearbeiten › Kopieren); not in privacy mode (039a8b97)
        if (e.matches(StandardKey.Copy)) { if (AppModel.allowsBookingCopy) AppModel.copyToClipboard(AppModel.clipboardLine(b)); e.accepted = true; return }
        if (e.modifiers & (Qt.ControlModifier | Qt.AltModifier | Qt.MetaModifier)) return
        // C: categorise, R: rule for this merchant
        if (e.key === Qt.Key_C) { AppModel.showCategorizer = true; e.accepted = true }
        else if (e.key === Qt.Key_R) { AppModel.openRuleEditor(b); e.accepted = true }
        // Return: edit the note in the inspector
        else if (e.key === Qt.Key_Return || e.key === Qt.Key_Enter) { AppModel.editNote(b); e.accepted = true }
        // Space: Quick Look of the first document (only; "Geprüft" is Strg+Umschalt+U)
        else if (e.key === Qt.Key_Space) e.accepted = AppModel.quickLookFirstDocument(b)
    }
    Connections {
        target: AppModel
        // Esc in the note field hands the keyboard back to the list
        function onFocusList() { stream.forceActiveFocus() }
    }

    // .dropDestination(for: URL.self) { model.dropAnywhere(urls) }
    DropArea {
        anchors.fill: parent
        keys: ["text/uri-list"]   // files only: a dragged booking is no receipt (#366)
        onDropped: d => { if (d.hasUrls) AppModel.dropAnywhere(d.urls) }
    }

    // HeaderBand.swift: the pinned header lies on a band from edge to edge, a line below it
    Rectangle {
        visible: headerColumn.visible && headerColumn.height > 0
        y: headerColumn.y - headerColumn.Layout.topMargin
        width: parent.width
        height: headerColumn.height + headerColumn.Layout.topMargin + headerColumn.Layout.bottomMargin
        color: HeaderBand.color
        Rectangle { anchors.bottom: parent.bottom; width: parent.width; height: 1; color: HeaderBand.rule }
    }

    ColumnLayout {
        anchors.fill: parent
        spacing: 0

        BankingPolicyBanner { Layout.fillWidth: true }
        AnnouncementBanner { Layout.fillWidth: true }
        MerchantFocusBar { visible: MerchantFocus.focus !== null; Layout.fillWidth: true }

        // header(isOverview:emptyVault:scope:)
        ColumnLayout {
            id: headerColumn
            Layout.fillWidth: true
            Layout.fillHeight: false // a nested layout fills by default (all children hidden: empty vault)
            // ViewLayout.cardGap (4): one gap between the stacked cards above the list (#603)
            Layout.leftMargin: 20; Layout.rightMargin: 20; Layout.topMargin: 18; Layout.bottomMargin: 10
            spacing: 4
            DemoBanner { visible: AppModel.demoActive && !AppModel.screenshotMode; Layout.fillWidth: true }
            StreamHeaderCard { visible: !stream.emptyVault; flat: true; Layout.fillWidth: true }
        }
        // StreamHeaderCard(part: .filters) (#3102): the filter row is an area of its own below the
        // band, a soft accent tint whatever colour the band has, the same with the header minimised
        Rectangle {
            visible: !stream.emptyVault && !filterCard.isDepot
            Layout.fillWidth: true
            implicitHeight: filterCard.implicitHeight + 1
            color: Theme.withAlpha(Theme.accent, 0.1)
            StreamHeaderCard { id: filterCard; filterPart: true; flat: true; width: parent.width - 40; x: 20 }
            Rectangle { anchors.bottom: parent.bottom; width: parent.width; height: 1; color: Theme.border }
        }

        ListView {
            id: list
            // while a slow selection load runs (AppModel.isLoadingSelection, also the first list
            // after the start): skeleton rows in the shape of the list instead of a spinner. They lie
            // over the rows (hidden meanwhile) right below the header and take no room of their own,
            // so nothing moves when the list fades in.
            Column {
                visible: AppModel.isLoadingSelection
                parent: list
                z: 10
                // in the list's view (not its scrolling content): below the header as it stands now
                y: (list.headerItem ? list.headerItem.y + list.headerItem.height : 0) - list.contentY + 6
                width: list.width
                spacing: 0
                Accessible.role: Accessible.Indicator
                Accessible.name: qsTr("Buchungen werden geladen …")
                Repeater {
                    model: 8
                    SkeletonRow {
                        required property int index
                        x: 20; width: parent.width - 40; height: stream.skeletonHeight
                        radius: index === 0 || index === 7 ? 10 : 0
                        shimmer: stream.shimmer
                    }
                }
            }
            Layout.fillWidth: true
            Layout.fillHeight: true
            clip: true
            model: stream.paged ? pagedRows : AppModel.streamModel
            reuseItems: true
            cacheBuffer: 800
            boundsBehavior: Flickable.StopAtBounds
            ScrollBar.vertical: AppScrollBar { id: vbar }
            bottomMargin: 18
            // The statistics cards above the stream grow after the first load:
            // stay at the top unless the user has scrolled away.
            property bool pinnedTop: true
            onMovingChanged: { if (!moving) pinnedTop = atYBeginning; else scrollDate.show() }

            // Linux addition (not in the Mac app): while the list is scrolled by hand, a bubble
            // next to the scroll bar handle shows the day of the topmost visible booking.
            // mouse wheel / touchpad (not always reported as `moving`), flicking, dragging the handle;
            // programmatic jumps (selection, paging) happen without the pointer over the list
            HoverHandler { id: listHover }
            readonly property bool userScrolling: moving || vbar.pressed || listHover.hovered

            // BookingListView.swift › StreamDayTracker (#593): the day of the element that crosses
            // a line 24 px below the top edge; the balance chart moves its marker there. Reported
            // only when it changes, so a selected booking's day stays until the list moves on.
            property string topDay: ""
            /// day of the element at `y` in the list ("" above the first one or not loaded yet)
            function dayAt(y) {
                const i = indexAt(40, y)
                if (i < 0) return ""
                if (stream.paged) return pagedRows.dateAt(i)
                const item = AppModel.streamItems[i]
                return !item ? "" : item.type === "header" ? item.day.date : item.type === "row" ? item.booking.booking_date : ""
            }
            function trackTopDay() {
                const day = dayAt(contentY + 24)
                if (day === topDay) return
                topDay = day
                StreamFollow.scrollFocusDay = day
            }
            readonly property int firstDayIndex: stream.paged ? 0 : AppModel.streamItems.findIndex(x => x.type === "header")

            header: ColumnLayout {
                width: list.width
                onImplicitHeightChanged: if (list.pinnedTop) Qt.callLater(list.positionViewAtBeginning)
                spacing: 4   // ViewLayout.cardGap (#603)
                Item { implicitHeight: 0 }   // topGap: the spacing above the first card
                EmptyVaultCard {
                    visible: stream.emptyVault
                    Layout.fillWidth: true; Layout.leftMargin: 20; Layout.rightMargin: 20
                }
                // BookingListView.swift: MerchantLogoTipView (#33), not in "Sparpläne & Investitionen"
                MerchantLogoTip {
                    id: logoTip
                    visible: MerchantLogos.tipEligible && !stream.emptyVault && AppModel.scope !== "Investments"
                    Layout.fillWidth: true; Layout.leftMargin: 20; Layout.rightMargin: 20
                }
                // Built only in "Sparpläne & Investitionen" (it is hidden everywhere else).
                Loader {
                    id: investments
                    active: AppModel.scope === "Investments" && AppModel.dashboard !== null
                    visible: active
                    Layout.fillWidth: true; Layout.leftMargin: 20; Layout.rightMargin: 20
                    sourceComponent: Component { InvestmentDashboardView {} }
                }
                // cash flow and budgets below the filter row, on the page like it (#3102): one flat
                // block from edge to edge, a line between them and below, then the list
                Rectangle {
                    id: band
                    // the conditions themselves: a child's `visible` is false while this band is hidden
                    readonly property bool showsCashflow: stream.showsAnalytics && AppModel.showStatistics
                    readonly property bool showsBudgets: stream.showsAnalytics && AppModel.showBudgets
                    visible: showsCashflow || showsBudgets
                    Layout.fillWidth: true
                    // right below the pinned header: no canvas gap between the two parts of the band
                    Layout.topMargin: logoTip.visible || investments.visible ? 0 : -4
                    implicitHeight: bandCards.implicitHeight + 1
                    color: "transparent"
                    ColumnLayout {
                        id: bandCards
                        width: parent.width
                        spacing: 0
                        CashflowCard {
                            id: cashflow
                            visible: band.showsCashflow
                            flat: true
                            Layout.fillWidth: true; Layout.leftMargin: 20; Layout.rightMargin: 20
                        }
                        Rectangle { visible: band.showsCashflow && band.showsBudgets; Layout.fillWidth: true; implicitHeight: 1; color: Theme.border }
                        BudgetProgressCard {
                            id: budgets
                            visible: band.showsBudgets
                            flat: true
                            Layout.fillWidth: true; Layout.leftMargin: 20; Layout.rightMargin: 20
                        }
                    }
                    Rectangle { anchors.bottom: parent.bottom; width: parent.width; height: 1; color: Theme.border }
                }
                ColumnLayout {
                    visible: AppModel.dayGroups.length === 0 && !stream.emptyVault && !stream.isNewBookings && !AppModel.isLoadingSelection
                    Layout.alignment: Qt.AlignHCenter; Layout.topMargin: 40
                    spacing: 6
                    SFIcon { Layout.alignment: Qt.AlignHCenter; symbol: AppModel.searchText ? "magnifyingglass" : "tray"; size: 32 }
                    Text { Layout.alignment: Qt.AlignHCenter; text: AppModel.searchText ? qsTr("Keine Treffer") : qsTr("Keine Buchungen"); font.pixelSize: Theme.title2; font.weight: Font.Bold; color: Theme.text }
                    Text { Layout.alignment: Qt.AlignHCenter; color: Theme.secondary; font.pixelSize: Theme.body
                           text: AppModel.searchText ? qsTr("Nichts passt zu „%1“.").arg(AppModel.redactedSearch(AppModel.searchText)) : qsTr("Konto abrufen oder anderen Zeitraum wählen.") }
                }
                // NewBookingsCards: ContentUnavailableView "Keine neuen Umsätze"
                ColumnLayout {
                    visible: stream.isNewBookings && AppModel.streamItems.length === 0 && AppModel.page !== null && !AppModel.isLoadingSelection
                    Layout.alignment: Qt.AlignHCenter; Layout.topMargin: 40
                    spacing: 6
                    SFIcon { Layout.alignment: Qt.AlignHCenter; symbol: "checkmark.circle"; size: 32 }
                    Text { Layout.alignment: Qt.AlignHCenter; text: qsTr("Keine neuen Umsätze"); font.pixelSize: Theme.title2; font.weight: Font.Bold; color: Theme.text }
                    Text { Layout.alignment: Qt.AlignHCenter; color: Theme.secondary; font.pixelSize: Theme.body
                           text: qsTr("Alle Buchungen sind geprüft.") }
                }
            }

            // LoadMoreBookingsFooter. Below the info it reserves the estimated height of the
            // bookings not loaded yet, so the total length (and the scroll bar handle) stays put
            // while pages arrive. Whenever that space comes into view, the bookings up to the
            // visible position are loaded (also when the handle is dragged to the bottom).
            property real estItemHeight: 48   // measured after each page, see measureItems()
            readonly property real placeholderHeight: {
                const n = AppModel.bookings.length
                if (!AppModel.hasMoreBookings || n === 0) return 0
                return AppModel.remainingBookingCount * (AppModel.streamModel.count / n) * estItemHeight
            }
            function measureItems() {
                const h = list.contentHeight - (list.headerItem ? list.headerItem.height : 0)
                          - (list.footerItem ? list.footerItem.height : 0)
                const n = AppModel.streamModel.count
                if (n > 50 && h > 0) list.estItemHeight = h / n
            }
            function loadVisible() {
                if (stream.paged) return
                const f = list.footerItem
                if (!AppModel.hasMoreBookings || AppModel.isLoadingMoreBookings || !f || !f.visible) return
                // A page just published off the GUI thread is not laid out yet: the footer
                // still sits where the empty list ended. A full page is always taller than the view.
                if (f.y - list.originY < list.height) return
                const missing = list.contentY + list.height - f.y   // px of the footer in view (+ below)
                if (missing < -400) return
                const perBooking = (AppModel.streamModel.count / Math.max(1, AppModel.bookings.length)) * list.estItemHeight
                AppModel.loadMoreBookings(Math.min(3000, Math.max(AppModel.defaultListLimit,
                                                                  Math.ceil(missing / perBooking) + 100)))
            }
            onContentYChanged: { if (stream.paged && !wantTimer.running) { list.wantVisible(); wantTimer.start() } Qt.callLater(loadVisible); if (userScrolling) scrollDate.show(); trackTopDay() }
            onHeightChanged: Qt.callLater(loadVisible)
            Connections {
                target: AppModel
                function onIsLoadingMoreBookingsChanged() {
                    if (!AppModel.isLoadingMoreBookings) { list.measureItems(); Qt.callLater(list.loadVisible) }
                }
            }
            footer: Item {
                width: list.width
                visible: !stream.paged && AppModel.hasMoreBookings
                height: visible ? info.implicitHeight + 28 + list.placeholderHeight : 0
                onVisibleChanged: if (visible) Qt.callLater(list.loadVisible)
                ColumnLayout {
                    id: info
                    width: parent.width
                    spacing: 8
                    Item { implicitHeight: 14 }
                    Text {
                        Layout.alignment: Qt.AlignHCenter; Layout.maximumWidth: list.width - 40
                        horizontalAlignment: Text.AlignHCenter; wrapMode: Text.WordWrap
                        text: qsTr("%1 von %2 Buchungen geladen – ältere Buchungen sind noch nicht sichtbar.")
                              .arg(AppModel.loadedMatchingCount).arg(AppModel.loadedMatchingCount + AppModel.remainingBookingCount)
                        font.pixelSize: Theme.caption; color: Theme.secondary
                    }
                    BusyIndicator { Layout.alignment: Qt.AlignHCenter; implicitWidth: 18; implicitHeight: 18; opacity: AppModel.isLoadingMoreBookings ? 1 : 0; running: AppModel.isLoadingMoreBookings }
                    RowLayout {
                        Layout.alignment: Qt.AlignHCenter; spacing: 10
                        Button { text: qsTr("Weitere Buchungen laden"); enabled: !AppModel.isLoadingMoreBookings; onClicked: AppModel.loadMoreBookings() }
                        Button { text: qsTr("Alle Buchungen laden"); onClicked: AppModel.loadAllBookings() }
                    }
                }
                // in the reserved space: a spinner in the middle of the visible part
                BusyIndicator {
                    readonly property real infoHeight: info.implicitHeight + 28
                    readonly property real viewMid: list.contentY + list.height / 2 - parent.y
                    visible: AppModel.isLoadingMoreBookings && viewMid > infoHeight + 40
                    running: visible
                    width: 28; height: 28
                    x: (parent.width - width) / 2
                    y: Math.min(parent.height - height, Math.max(infoHeight, viewMid - height / 2))
                }
            }

            delegate: stream.paged ? pagedDelegate : streamDelegate
            Component { id: streamDelegate
            Item {
                id: item
                required property int index
                readonly property var modelData: AppModel.streamItems[index] ?? ({ type: "none" })
                width: list.width
                // The previous selection's rows stay instantiated (rebuilding them is what costs
                // time) but out of sight and reach while a slow selection load runs.
                opacity: AppModel.isLoadingSelection ? 0 : 1
                enabled: !AppModel.isLoadingSelection
                // „Kompakt“ (#542): no day headers, the date stands in each row
                height: modelData.type === "header" ? (BookingPrefs.density === "compact" ? 0 : dayGap + dayHeader.height)
                      : modelData.type === "account" ? 14 + accountHeader.height : row.height
                /// The first day sits one card gap below the cards (ViewLayout.cardGap, #603);
                /// after that the days follow each other without a gap, like a table.
                readonly property int dayGap: index === list.firstDayIndex ? 4 : 0

                DayHeader {
                    id: dayHeader
                    visible: item.modelData.type === "header" && BookingPrefs.density !== "compact"
                    day: item.modelData.type === "header" ? item.modelData.day : null
                    y: item.dayGap; width: item.width
                }
                NewBookingsCardHeader {
                    id: accountHeader
                    visible: item.modelData.type === "account"
                    section: item.modelData.type === "account" ? item.modelData.section : null
                    x: 20; y: 14; width: item.width - 40
                }
                DayCardRow {
                    id: row
                    visible: item.modelData.type === "row"
                    booking: item.modelData.type === "row" ? item.modelData.booking : null
                    striped: item.modelData.row % 2 === 1
                    // „Neue Umsätze“: inset under its account header, unstriped (NewBookingsCards, .macStreamInset())
                    x: compact || stream.isNewBookings ? 20 : 0; width: item.width - 2 * x
                }
            }
            }
            // one row of BookingListModel – the day header on the day's first booking,
            // the unchanged DayCardRow, a skeleton while its page loads
            Component { id: pagedDelegate
            Item {
                id: pd
                // like the old list: out of sight and reach while a slow selection load runs
                opacity: AppModel.isLoadingSelection ? 0 : 1
                enabled: !AppModel.isLoadingSelection
                required property int index
                required property bool loaded
                required property string bookingJson
                required property bool dayStart
                required property bool dayEnd
                readonly property var b: loaded && bookingJson !== "" ? JSON.parse(bookingJson) : null
                readonly property bool compact: BookingPrefs.density === "compact"
                readonly property bool showsHeader: dayStart && !compact && b !== null
                readonly property int dayGap: index === 0 ? 4 : 0
                readonly property real headerHeight: showsHeader ? dayGap + pagedHeader.height : 0
                width: list.width
                height: headerHeight + (b !== null ? pagedRow.height : stream.skeletonHeight)
                DayHeader {
                    id: pagedHeader
                    visible: pd.showsHeader
                    day: pd.b ? { date: pd.b.booking_date } : null
                    y: pd.dayGap; width: pd.width
                }
                DayCardRow {
                    id: pagedRow
                    visible: pd.b !== null
                    onHeightChanged: if (pd.b !== null && height > 0) stream.skeletonHeight = Math.round(stream.skeletonHeight * 0.9 + height * 0.1)
                    booking: pd.b
                    // every entry of the model is a booking: its index counts the rows
                    striped: pd.index % 2 === 1
                    x: compact ? 20 : 0; y: pd.headerHeight; width: pd.width - 2 * x
                }
                // skeleton: grey bars in the card, the shared shimmer running across
                SkeletonRow {
                    visible: pd.b === null
                    x: 20; width: pd.width - 40; height: stream.skeletonHeight
                    shimmer: stream.shimmer
                }
            }
            }
            // the rows in view, at most every 100 ms while the list moves (also while the bar is dragged)
            function wantVisible() {
                if (!stream.paged || pagedRows.count === 0) return
                const top = list.indexAt(40, list.contentY + 1)
                const bottom = list.indexAt(40, list.contentY + list.height - 2)
                const first = top >= 0 ? top : Math.max(0, Math.floor((list.contentY - list.originY) / stream.skeletonHeight))
                pagedRows.want(first, bottom >= 0 ? bottom : first + Math.ceil(list.height / stream.skeletonHeight))
            }
            Timer { id: wantTimer; interval: 100; onTriggered: list.wantVisible() }
            onCountChanged: if (stream.paged) wantTimer.restart()

            Rectangle {
                id: scrollDate
                /// Day of the topmost visible booking ("" over the cards above the list).
                property string label: ""
                function show() {
                    const d = Fmt.date(list.dayAt(list.contentY + 1))
                    label = d ? d.toLocaleDateString(Fmt.locale, Fmt.pattern("d. MMMM yyyy")) : estimate()
                    hideTimer.restart()
                }
                /// In the reserved space of bookings not loaded yet: month and year estimated from
                /// the pace of the loaded ones ("ca. März 2021"), "" elsewhere.
                function estimate() {
                    const f = list.footerItem, b = AppModel.bookings
                    if (!f || !f.visible || b.length < 2 || list.placeholderHeight <= 0) return ""
                    const start = f.y + f.height - list.placeholderHeight
                    const y = list.contentY + 1
                    if (y < start) return ""
                    const perBooking = (AppModel.streamModel.count / b.length) * list.estItemHeight
                    const below = Math.min(AppModel.remainingBookingCount, (y - start) / perBooking)
                    const first = Fmt.date(b[0].booking_date), last = Fmt.date(b[b.length - 1].booking_date)
                    if (!first || !last) return ""
                    const est = new Date(last.getTime() + (last.getTime() - first.getTime()) * below / b.length)
                    return qsTr("ca. %1").arg(est.toLocaleDateString(Fmt.locale, "MMMM yyyy"))
                }
                visible: opacity > 0
                opacity: label !== "" && (list.moving || vbar.pressed || hideTimer.running) ? 1 : 0
                Behavior on opacity { NumberAnimation { duration: 150 } }
                z: 10
                parent: list
                radius: height / 2
                color: Theme.withAlpha(Theme.text, 0.82)
                implicitWidth: dateText.implicitWidth + 24
                implicitHeight: dateText.implicitHeight + 10
                x: list.width - width - 18
                // next to the middle of the scroll bar handle
                y: Math.max(4, Math.min(list.height - height - 4,
                                        (vbar.position + vbar.size / 2) * list.height - height / 2))
                Text {
                    id: dateText
                    anchors.centerIn: parent
                    text: scrollDate.label
                    font.pixelSize: Theme.callout; font.weight: Font.DemiBold; font.features: { "tnum": 1 }
                    color: Theme.canvas
                }
                Timer { id: hideTimer; interval: 700 }
            }

            /// SelectionScroller (#593): the chart marker follows the selected booking.
            function followSelection() {
                const b = AppModel.selectedBooking
                if (b && StreamFollow.scrollFocusDay !== b.booking_date) StreamFollow.scrollFocusDay = b.booking_date
            }
            function revealSelection() {
                if (stream.paged) {
                    // a selection on its way (Pos1/Ende, day jump) owns the view: no scrolling back
                    if (stream.selectRowWhenLoaded >= 0 || stream.oldestDayPending) return
                    const r = pagedRows.rowOf(AppModel.selectedBookingID)
                    if (r >= 0) list.positionViewAtIndex(r, ListView.Contain)
                    return
                }
                const i = AppModel.streamItems.findIndex(x => x.type === "row" && x.booking.id === AppModel.selectedBookingID)
                if (i >= 0) list.positionViewAtIndex(i, ListView.Contain)
            }
            Connections {
                target: AppModel
                function onSidebarSelectionChanged() { list.pinnedTop = true; list.positionViewAtBeginning() }
                function onPeriodChanged() { list.pinnedTop = true; list.positionViewAtBeginning() }
                function onScopeChanged() { list.pinnedTop = true; list.positionViewAtBeginning() }
                // SelectionScroller: keep the selected booking visible.
                function onSelectedBookingIDChanged() {
                    // the user chose another booking: a selection still waiting for its rows is dropped
                    stream.selectRowWhenLoaded = -1
                    stream.pendingRange = null
                    stream.oldestDayPending = false
                    if (AppModel.scrollOnSelect) Qt.callLater(list.revealSelection)
                    Qt.callLater(list.followSelection)
                }
                // a new list: the element at the top edge changes without a scroll
                function onStreamItemsChanged() { Qt.callLater(list.trackTopDay) }
                // click in the balance chart: that day's card to the top, its first booking selected
                function onScrollToDay(day) {
                    if (stream.paged) {
                        // its first booking selected, once its page is there if it is not yet;
                        // -1: the vault could not count (nothing moves)
                        const r = pagedRows.rowForDate(day)
                        if (r !== -2) { stream.jumpToRow(r); return }
                        // before every booking: the oldest day, known once the last row is loaded
                        list.pinnedTop = false
                        list.positionViewAtIndex(pagedRows.count - 1, ListView.End)
                        const d = pagedRows.freshAt(pagedRows.count - 1) ? pagedRows.dateAt(pagedRows.count - 1) : ""
                        if (d !== "") { stream.jumpToRow(pagedRows.rowForDate(d)); return }
                        // waiting for the oldest day: an older ↑/↓ step or range is dropped now
                        stream.relativeMove = null
                        stream.pendingRange = null
                        stream.oldestDayPending = true
                        list.wantVisible()
                        return
                    }
                    const i = AppModel.streamItems.findIndex(x => x.type === "header" && x.day.date === day)
                    if (i < 0) return
                    list.pinnedTop = false
                    list.positionViewAtIndex(i, ListView.Beginning)
                    const first = AppModel.streamItems[i + 1]
                    if (first && first.type === "row") AppModel.selectBooking(first.booking.id, false, false)
                }
            }
        }
        // .safeAreaInset(edge: .bottom) { SelectionSummaryBar() }: count and sum of the selection (#878)
        SelectionSummaryBar { Layout.fillWidth: true }
    }

    // The drag image of bookings dragged onto a sidebar category (#366): the merchant (or the
    // number of bookings) in a capsule, following the pointer above the whole window.
    Rectangle {
        id: bookingGhost
        parent: Overlay.overlay
        visible: BookingDrag.active
        x: BookingDrag.scenePos.x - 12; y: BookingDrag.scenePos.y - height / 2
        width: Math.min(260, ghostLabel.implicitWidth + 20); height: 24; radius: 12
        color: Theme.card; border.color: Theme.border; opacity: 0.92
        Text { id: ghostLabel; anchors.centerIn: parent; width: parent.width - 20; elide: Text.ElideRight
               text: BookingDrag.label; font.pixelSize: Theme.body; color: Theme.text; Sensitive {} }
        Drag.active: BookingDrag.active
        Drag.keys: [BookingDrag.key]
        Drag.hotSpot.x: 12; Drag.hotSpot.y: height / 2
        Drag.dragType: Drag.Internal
    }

    // MerchantFocusBar (#495): shown above a merchant-centred list, names the merchant and
    // leads back to the view the list was opened from.
    component MerchantFocusBar: Rectangle {
        implicitHeight: focusRow.implicitHeight + 16
        color: Theme.card
        Rectangle { anchors.bottom: parent.bottom; width: parent.width; height: 1; color: Theme.border }
        RowLayout {
            id: focusRow
            anchors.left: parent.left; anchors.right: parent.right; anchors.verticalCenter: parent.verticalCenter
            anchors.leftMargin: 20; anchors.rightMargin: 20
            spacing: 8
            SFIcon { symbol: "storefront"; size: 14; color: Theme.secondary }
            Text { text: qsTr("Alle Buchungen von"); font.pixelSize: Theme.callout + 1; color: Theme.secondary }
            Text { text: MerchantFocus.focus ? MerchantFocus.focus.name : ""; font.pixelSize: Theme.callout + 1; font.weight: Font.DemiBold
                   color: Theme.text; elide: Text.ElideRight; Layout.maximumWidth: Math.ceil(implicitWidth); Layout.fillWidth: true; Sensitive {} }
            Text { text: "· " + AppModel.periodTitle; font.pixelSize: Theme.callout + 1; color: Theme.secondary; elide: Text.ElideRight
                   Layout.fillWidth: true; Layout.maximumWidth: Math.ceil(implicitWidth) }
            Item { Layout.fillWidth: true; Layout.minimumWidth: 8 }
            IconButton {
                text: qsTr("Zurück"); symbol: "xmark.circle.fill"; symbolSize: 14; font.pixelSize: Theme.callout + 1
                ToolTip.text: qsTr("Händler-Filter aufheben und zur vorherigen Ansicht zurückkehren")
                onClicked: MerchantFocus.leave()
            }
        }
    }

    // DayCardSegment: one card per day, split into header + rows.
    // NewBookingsView.swift › NewBookingsCardHeader: signet, name, IBAN · bank, balance and pending sum.
    component NewBookingsCardHeader: Rectangle {
        id: nh
        property var section: null
        readonly property var account: section ? section.account : null
        readonly property string detail: !account ? ""
            : [account.iban ? Fmt.iban(account.iban) : account.account_number, account.bank_name].filter(x => x).join(" · ")
        height: headRow.implicitHeight + 24
        color: Theme.card
        radius: 12
        border.color: Theme.border
        Rectangle { anchors.bottom: parent.bottom; anchors.left: parent.left; anchors.right: parent.right; height: parent.height / 2; color: Theme.card
                    Rectangle { anchors.left: parent.left; width: 1; height: parent.height; color: Theme.border }
                    Rectangle { anchors.right: parent.right; width: 1; height: parent.height; color: Theme.border } }
        Rectangle { anchors.bottom: parent.bottom; width: parent.width; height: 1; color: Theme.border }
        RowLayout {
            id: headRow
            anchors.left: parent.left; anchors.right: parent.right; anchors.top: parent.top
            anchors.leftMargin: 16; anchors.rightMargin: 16; anchors.topMargin: 12
            spacing: 10
            AccountSignet { visible: nh.account !== null; account: nh.account; size: 28; Layout.alignment: Qt.AlignTop
                            tintColor: nh.account ? AppModel.accountColor(nh.account.id) : Theme.tertiary }
            ColumnLayout {
                spacing: 2; Layout.fillWidth: true; Layout.alignment: Qt.AlignTop
                Text { text: nh.section ? nh.section.title : ""; font.pixelSize: Theme.body; font.weight: Font.DemiBold; color: Theme.text
                       elide: Text.ElideRight; Layout.fillWidth: true; Sensitive {} }
                Text { visible: nh.detail !== ""; text: nh.detail; font.pixelSize: Theme.caption; color: Theme.secondary
                       elide: Text.ElideRight; Layout.fillWidth: true; Sensitive {} }
            }
            ColumnLayout {
                spacing: 2; Layout.alignment: Qt.AlignTop
                Text { visible: nh.account !== null; Layout.alignment: Qt.AlignRight
                       text: nh.account ? Fmt.money(nh.account.balance_cents, nh.account.currency) : ""
                       font.pixelSize: Theme.body; font.weight: Font.DemiBold; font.features: { "tnum": 1 }
                       color: nh.account && nh.account.balance_cents < 0 ? Theme.negative : Theme.text; Sensitive { amounts: true } }
                Text { visible: nh.section !== null && nh.section.pendingCents !== 0; Layout.alignment: Qt.AlignRight
                       text: nh.section ? qsTr("Vorgemerkt: %1").arg(Fmt.money(nh.section.pendingCents, nh.account ? nh.account.currency : "EUR")) : ""
                       font.pixelSize: Theme.caption; font.features: { "tnum": 1 }; color: Theme.secondary; Sensitive { amounts: true } }
            }
        }
    }

    // BookingListView.swift › DayHeader: a flat band with a line above and below
    component DayHeader: Rectangle {
        id: dh
        property var day
        /// The day the balance chart's marker points to (#593): accent dot, accent text, tinted.
        readonly property bool marked: day !== null && day !== undefined && StreamFollow.highlightDay === day.date
        height: 32
        color: marked ? Qt.tint(Theme.dayBand, Theme.withAlpha(Theme.accent, 0.12)) : Theme.dayBand
        Rectangle { anchors.top: parent.top; width: parent.width; height: 1; color: Theme.border }
        Rectangle { anchors.bottom: parent.bottom; width: parent.width; height: 1; color: Theme.border }
        RowLayout {
            anchors.fill: parent; anchors.leftMargin: 16; anchors.rightMargin: 16
            spacing: 8
            Rectangle { visible: dh.marked; width: 7; height: 7; radius: 3.5; color: Theme.accent }
            Text { text: day ? Fmt.dayHeader(day.date) : ""; font.pixelSize: Theme.subheadline; font.weight: Font.DemiBold; color: dh.marked ? Theme.accent : Theme.secondary; Layout.fillWidth: true }
            // end-of-day balance (#577): exact, whatever the order within the day
            Text {
                readonly property string balance: day ? ListBalances.days[day.date] || "" : ""
                visible: balance !== ""
                text: qsTr("Tagessaldo %1").arg(balance)
                font.pixelSize: Theme.caption; font.features: { "tnum": 1 }; color: Theme.secondary
                HoverHandler { id: dayBalanceHover }
                ToolTip.visible: dayBalanceHover.hovered; ToolTip.delay: 600; ToolTip.text: qsTr("Kontostand am Ende des Tages")
                Sensitive { amounts: true }
            }
        }
    }

    // BookingListView.swift › DayCardRow + DayCardSegment. „Kompakt“ (#542) draws no day
    // cards: the rows stand on the canvas, each with a hairline below it.
    component DayCardRow: Item {
        id: dc
        property var booking
        /// odd row of the list: the alternate tint
        property bool striped
        readonly property bool selected: booking !== null && !!AppModel.selectedBookingIDs[booking.id]
        readonly property bool compact: BookingPrefs.density === "compact"
        readonly property bool card: !compact
        height: row.implicitHeight
        /// a plain click on the row, also BookingRow's Accessible.onPressAction
        function primaryActivate(toggle = false, extend = false) {
            if (!dc.booking) return
            stream.forceActiveFocus()
            // „Kompakt“: a click on the open row folds it, a click on another row opens that one
            if (dc.compact && AppModel.selectedBookingID === dc.booking.id && !toggle && !extend)
                stream.compactCollapsedID = stream.compactCollapsedID === dc.booking.id ? null : dc.booking.id
            else
                stream.compactCollapsedID = null
            AppModel.selectBooking(dc.booking.id, toggle, extend, true)
        }

        // row stripes, like a ledger (BookingListView.swift › rowBackground)
        Rectangle {
            visible: dc.card
            anchors.fill: parent
            color: dc.striped ? Theme.rowAlternate : Theme.row
        }
        // not booked yet ("vorgemerkt"): light diagonal hatching under the row, as on the Mac
        Canvas {
            id: pendingHatch
            visible: dc.booking !== null && !!dc.booking.is_pending
            anchors.fill: parent
            readonly property color lineColor: Theme.withAlpha(Theme.secondary, 0.14)
            onLineColorChanged: requestPaint()
            onWidthChanged: requestPaint()
            onHeightChanged: requestPaint()
            onVisibleChanged: if (visible) requestPaint()
            onPaint: {
                const ctx = getContext("2d")
                ctx.reset()
                ctx.strokeStyle = lineColor
                ctx.lineWidth = 1
                ctx.beginPath()
                for (let x = -height; x < width; x += 7) {
                    ctx.moveTo(x, height)
                    ctx.lineTo(x + height, 0)
                }
                ctx.stroke()
            }
        }
        Rectangle {
            anchors.fill: parent
            color: dc.selected ? Theme.selection : "transparent"
        }
        BookingRow { id: row; width: parent.width; booking: dc.booking }
        DropArea {
            id: rowDrop
            anchors.fill: parent
            keys: ["text/uri-list"]
            onDropped: d => { if (d.hasUrls) { AppModel.selectedBookingID = dc.booking.id; AppModel.attach(d.urls, dc.booking) } }
        }
        Rectangle { anchors.fill: parent; visible: rowDrop.containsDrag; color: "transparent"; border.color: Theme.accent; border.width: 2; radius: 6 }
        Rectangle {
            // „Kompakt“: a hairline below each row; the table rows are told apart by their tint
            visible: dc.compact
            x: 14; width: parent.width - x; height: 1
            anchors.bottom: parent.bottom; color: Theme.withAlpha(Theme.border, 0.7)
        }
        MouseArea {
            anchors.fill: parent
            acceptedButtons: Qt.LeftButton | Qt.RightButton
            onClicked: m => {
                stream.forceActiveFocus()
                // the context menu acts on its own row and leaves the selection alone;
                // right-clicking an assignable split part opens its loan menu instead (#2345)
                if (m.button === Qt.RightButton) {
                    const part = row.splitPartAt(dc, m.x, m.y)
                    if (part && AppModel.partLoanAssignable(part, dc.booking)) {
                        stream.openPartMenu(dc.booking, part, dc, m.x, m.y)
                        return
                    }
                    stream.openRowMenu(dc.booking, dc, m.x, m.y)
                    return
                }
                // the Amazon drill-down chevron sits below this area
                const c = row.chevron
                if (c.visible && c.contains(c.mapFromItem(dc, m.x, m.y))) { stream.toggleAmazonExpanded(dc.booking.id); return }
                // .bookingRowControl(): the category label opens its picker and leaves the selection alone
                const t = row.categoryTriggerAt(dc, m.x, m.y)
                if (t) { t.openPicker(); return }
                // BookingNoteIndicator: the note icon opens the note in the inspector
                const n = row.noteIcon
                if (n.visible && n.contains(n.mapFromItem(dc, m.x, m.y))) { n.clicked = true; AppModel.editNote(dc.booking); return }
                dc.primaryActivate(m.modifiers & Qt.ControlModifier, m.modifiers & Qt.ShiftModifier)
            }
            onDoubleClicked: m => { if (m.button === Qt.LeftButton && !row.categoryTriggerAt(dc, m.x, m.y)) AppModel.editNote(dc.booking) }
            // .draggable(BookingDrag.payload(…)): onto a sidebar category (#366)
            DragHandler {
                target: null
                dragThreshold: 8
                acceptedButtons: Qt.LeftButton
                // neither the list (flick) nor the row's click may take it over
                grabPermissions: PointerHandler.CanTakeOverFromAnything
                onActiveChanged: {
                    if (active) BookingDrag.start(dc.booking)
                    else { bookingGhost.Drag.drop(); BookingDrag.end() }
                }
                onCentroidChanged: if (active) BookingDrag.scenePos = centroid.scenePosition
            }
        }
    }
    // One context menu for the whole list (BookingListView.swift .contextMenu): built once,
    // shown for the row that was right-clicked. A menu per row was rebuilt with every list
    // reload and made switching accounts slow with many bookings.
    property var menuBooking: null
    property var menuPart: null
    // BookingCategoryLabel's popover (#1857): one for the whole list, opened at the clicked label
    readonly property BookingCategoryPicker categoryPicker: BookingCategoryPicker { parent: stream }
    function openRowMenu(booking, item, x, y) {
        menuBooking = booking
        rowMenu.popup(item, x, y)
    }
    function openPartMenu(booking, part, item, x, y) {
        menuBooking = booking
        menuPart = part
        partMenu.popup(item, x, y)
    }
    AppMenu {
        id: partMenu
        LoanAssignMenu { booking: stream.menuBooking; part: stream.menuPart }
    }
    AppMenu {
        id: rowMenu
        // CategoryAssignMenu (#366): the category tree, search sheet, removal
        BookingCategoryMenu { booking: stream.menuBooking }
        AppMenuItem { text: qsTr("Regel für diesen Händler erstellen …"); icon.name: SF.icon("wand.and.stars"); onTriggered: AppModel.openRuleEditor(stream.menuBooking) }
        AppMenuItem { text: qsTr("Notiz bearbeiten …"); icon.name: SF.icon("note.text"); onTriggered: AppModel.editNote(stream.menuBooking) }
        // TagsMenu (#228)
        TagsMenu { booking: stream.menuBooking }
        // #1663: a common share opens the sheet with that share already in the second part
        AppMenu {
            id: splitMenu
            title: qsTr("Umsatz aufteilen (Splitbuchung)")
            icon.name: SF.icon("arrow.triangle.branch")
            // pending bookings and loan payments linked by hand can't be split (#1662)
            enabled: AppModel.splitBlockReason(stream.menuBooking) === ""
            Instantiator {
                model: AppModel.splitShares
                delegate: AppMenuItem {
                    required property int modelData
                    text: qsTr("%1 %").arg(modelData)
                    onTriggered: AppModel.openSplit(stream.menuBooking, modelData)
                }
                onObjectAdded: (index, item) => splitMenu.insertItem(index, item)
                onObjectRemoved: (index, item) => splitMenu.removeItem(item)
            }
            AppMenuSeparator {}
            AppMenuItem { text: qsTr("Andere Aufteilung …"); onTriggered: AppModel.openSplit(stream.menuBooking) }
        }
        AppMenuItem {
            readonly property var b: stream.menuBooking
            // on a row of a multiple selection: the whole selection, as the export entry (#3399)
            readonly property bool group: b !== null && AppModel.isMultiSelection && !!AppModel.selectedBookingIDs[b.id]
            visible: b !== null && (group || b.amount_cents !== 0 || b.split_count > 0)
            height: visible ? implicitHeight : 0
            text: group ? qsTr("Erstattung zuordnen (%1 Buchungen) …").arg(AppModel.selectedCount)
                : b && b.amount_cents > 0
                ? (["refund", "both"].includes(b.refund_marker) ? qsTr("Ursprüngliche Buchungen bearbeiten …") : qsTr("Ursprüngliche Buchung zuordnen …"))
                : (b && ["original", "both"].includes(b.refund_marker) ? qsTr("Erstattungen bearbeiten …") : qsTr("Erstattung zuordnen …"))
            icon.name: SF.icon("arrow.uturn.backward")
            onTriggered: {
                if (group) AppModel.refundGroupIDs = Object.keys(AppModel.selectedBookingIDs).map(Number)
                else AppModel.refundBookingID = b ? b.id : null
            }
        }
        // LoanAssignMenu(hidesWhenUnavailable: true): left out for loan bookings and unlinked inflows
        Instantiator {
            model: AppModel.loanAssignable(stream.menuBooking) ? 1 : 0
            delegate: LoanAssignMenu { booking: stream.menuBooking }
            onObjectAdded: (index, menu) => {
                let at = 0
                for (let i = 0; i < rowMenu.count; ++i)
                    if (rowMenu.itemAt(i) && rowMenu.itemAt(i).subMenu === splitMenu) at = i + 1
                rowMenu.insertMenu(at, menu)
            }
            onObjectRemoved: (index, menu) => rowMenu.removeMenu(menu)
        }
        // OfflineBookingMenu (OfflineAccountsUI.swift, #679): edit / delete by hand, mirror into an offline account
        AppMenuItem { id: editManualItem; readonly property bool shown: OfflineAccounts.isManuallyEditable(stream.menuBooking)
                   visible: shown; height: shown ? implicitHeight : 0
                   text: qsTr("Buchung bearbeiten …"); icon.name: SF.icon("square.and.pencil")
                   onTriggered: OfflineAccounts.editManualBooking(stream.menuBooking) }
        Instantiator {
            model: OfflineAccounts.mirrorTargets(stream.menuBooking).length > 0 ? 1 : 0
            delegate: OfflineMirrorMenu { booking: stream.menuBooking }
            onObjectAdded: (index, menu) => {
                let at = 0
                for (let i = 0; i < rowMenu.count; ++i) if (rowMenu.itemAt(i) === editManualItem) at = i + 2
                rowMenu.insertMenu(at, menu)
            }
            onObjectRemoved: (index, menu) => rowMenu.removeMenu(menu)
        }
        AppMenuSeparator {}
        AppMenuItem {
            readonly property string who: stream.menuBooking ? (stream.menuBooking.counterparty || stream.menuBooking.merchant_name) : ""
            text: qsTr("Nach „%1“ suchen").arg(who); icon.name: SF.icon("magnifyingglass"); enabled: who !== ""
            onTriggered: AppModel.searchText = who
        }
        AppMenuItem { text: qsTr("Neue Überweisung aus Buchung …"); icon.name: SF.icon("paperplane"); enabled: AppModel.canTransfer
                   onTriggered: AppModel.openTransferFrom(stream.menuBooking) }
        AppMenuItem { text: qsTr("Als Dauerauftrag anlegen …"); icon.name: SF.icon("repeat"); enabled: Payments.canMakeStandingOrder(stream.menuBooking)
                   onTriggered: Payments.openStandingOrder("fromBooking", stream.menuBooking) }
        AppMenuItem { text: qsTr("Umsatz kopieren"); icon.name: SF.icon("doc.on.doc"); enabled: AppModel.allowsBookingCopy
                   onTriggered: if (AppModel.allowsBookingCopy) AppModel.copyToClipboard(AppModel.clipboardLine(stream.menuBooking)) }
        // exportMenuButton(for:)
        AppMenuItem {
            readonly property int count: AppModel.isMultiSelection && stream.menuBooking !== null && !!AppModel.selectedBookingIDs[stream.menuBooking.id]
                ? Object.keys(AppModel.selectedBookingIDs).length : 1
            text: count > 1 ? qsTr("%1 Umsätze exportieren …").arg(count) : qsTr("Umsatz exportieren …")
            icon.name: SF.icon("square.and.arrow.up")
            onTriggered: {
                if (!AppModel.selectedBookingIDs[stream.menuBooking.id]) AppModel.selectedBookingID = stream.menuBooking.id
                AppModel.openBookingExport(true)
            }
        }
        AppMenuSeparator {}
        AppMenuItem { text: stream.menuBooking && stream.menuBooking.checked ? qsTr("Als neu markieren") : qsTr("Als geprüft markieren"); icon.name: SF.icon("checkmark.circle")
                   onTriggered: AppModel.setChecked(!stream.menuBooking.checked, stream.menuBooking) }
        AppMenuSeparator {}
        // deleteMenuButton(for:) (#2502): the clicked booking, or the whole selection when the click is in it
        AppMenuItem {
            readonly property int count: stream.menuBooking ? BookingDeletion.idsFor(stream.menuBooking).length : 1
            text: count > 1 ? qsTr("%1 Buchungen löschen …").arg(count) : qsTr("Buchung löschen …")
            icon.name: SF.icon("trash")
            onTriggered: BookingDeletion.ask(stream.menuBooking)
        }
    }

    /// BookingRow.amazonExpanded (`@State` per row on the Mac): booking ids with an
    /// open Amazon drill-down. Kept here, ListView delegates are recycled.
    property var amazonExpanded: ({})
    /// DayCardRow.compactDetailsCollapsed: „Kompakt“ – the selected row the user folded again.
    property var compactCollapsedID: null
    function toggleAmazonExpanded(id) {
        const e = Object.assign({}, amazonExpanded)
        if (e[id]) delete e[id]; else e[id] = true
        amazonExpanded = e
    }

    // BookingListView.swift › BookingRow: exactly three elements, signet · name + subtitle · amount.
    // BookingDensity (#542): „Kompakt“ is one line with the date in front (the active booking opens
    // with all details), „Standard“ adds a short purpose line, „Großzügig“ opens every booking.
    component BookingRow: Item {
        id: br
        property var booking
        readonly property string density: BookingPrefs.density
        readonly property bool compact: density === "compact"
        /// density.showsDetails(isActive:)
        readonly property bool showsDetails: booking !== null && (density === "spacious"
            || (compact && AppModel.selectedBookingID === booking.id && stream.compactCollapsedID !== booking.id))
        /// effectiveDensity: an opened row is laid out like „Großzügig“
        readonly property string effectiveDensity: showsDetails ? "spacious" : density
        readonly property bool isSingleLine: compact && !showsDetails
        readonly property real signetSize: isSingleLine ? 26 : 36
        /// Indent of the lines below the name: signet + spacing (+ the date column in „Kompakt“).
        readonly property real detailInset: Theme.scaled(36) + 12 + (compact ? 80 * Theme.textScale + 4 : 0)
        readonly property real verticalPadding: (effectiveDensity === "compact" ? 4 : effectiveDensity === "spacious" ? 9 : 5) * Theme.textScale
        readonly property bool showsCategoryChip: booking !== null && BookingPrefs.showsCategoryChip(booking.account_id)
        /// The purpose: complete (with line breaks) when opened, else one cleaned line (ListPurpose, #497).
        readonly property string visiblePurpose: booking === null ? ""
            : showsDetails ? BookingDetails.fullPurpose(booking) : BookingDetails.listPurpose(booking)
        /// Amazon orders: items, order code and the drill-down instead of the payment method.
        readonly property var amazonRef: AmazonOrderRef.parse(booking)
        /// Refunds show the refunded order's items (joined via the order code).
        readonly property var refundSource: amazonRef !== null && amazonRef.isRefund ? AmazonOrderRef.refundSource(booking, AppModel.bookings) : null
        readonly property bool expanded: amazonRef !== null && booking !== null && !!stream.amazonExpanded[booking.id]
        readonly property var counterAccount: BookingDetails.counterAccount(booking)
        readonly property bool hasRefund: booking !== null && ["refund", "original", "both"].includes(booking.refund_marker)
        readonly property real refundRoom: hasRefund ? refundBadge.implicitWidth + 8 : 0
        property alias chevron: chevron
        /// The category label's trigger under (x, y) of `item`, or null (the row's MouseArea lies above it).
        function categoryTriggerAt(item, x, y) {
            for (const l of [singleLineCategory, lineCategory]) {
                const t = l.trigger
                if (l.visible && t.contains(t.mapFromItem(item, x, y))) return l
            }
            // the expanded rows show the category among the details
            const f = detailsLoader.item ? detailsLoader.item.categoryField : null
            if (f && f.visible && f.contains(f.mapFromItem(item, x, y))) return { openPicker: () => stream.categoryPicker.show(booking, f) }
            return null
        }
        /// The split part under `(x, y)` of `item`, or null (the row's MouseArea lies above it, #2345).
        function splitPartAt(item, x, y) {
            return splitPartsList.visible ? splitPartsList.partAt(item, x, y) : null
        }
        property alias noteIcon: noteIcon
        /// BookingNoteIndicator.preview(of:): the first three lines of at most 240 characters.
        function notePreview(note) {
            const limited = note.slice(0, 240)
            const lines = limited.split("\n")
            const head = lines.slice(0, 3).join("\n").trim()
            return limited.length < note.length || lines.length > 3 ? head + " …" : head
        }
        /// Width the name line gets in a single line: the row minus date, signet, marks and amount.
        readonly property real nameLineWidth: width - 28 - (compact ? 80 * Theme.textScale + 8 : 0) - Theme.scaled(signetSize) - 8
            - (noteIcon.visible ? noteIcon.width + 8 : 0)
            - (checkIcon.visible ? checkIcon.width + 8 : 0) - (pendingIcon.visible ? pendingIcon.width + 8 : 0)
            - amountColumn.implicitWidth - 8 - refundRoom
        implicitHeight: Math.max((effectiveDensity === "compact" ? 28 : 44) * Theme.textScale, column.implicitHeight) + 2 * verticalPadding
        // DayCard: .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton) (ff91866);
        // name, amount and date follow the redaction like the planned rows.
        Accessible.role: Accessible.Button
        Accessible.name: booking ? AppModel.masking(booking.merchant.name || booking.booking_text) + ", "
            + AppModel.masking(Fmt.money(booking.amount_cents), AppModel.redactAmounts) + ", " + Fmt.medium(booking.booking_date) : ""
        Accessible.selected: booking !== null && (AppModel.selectedBookingID === booking.id || !!AppModel.selectedBookingIDs[booking.id])
        Accessible.onPressAction: {
            let p = parent
            while (p && typeof p.primaryActivate !== "function") p = p.parent
            if (p) p.primaryActivate()
        }

        ColumnLayout {
            id: column
            visible: br.booking !== null
            x: 14; y: br.verticalPadding; width: parent.width - 28
            spacing: 0
            RowLayout {
                id: headLine
                Layout.fillWidth: true
                spacing: br.compact ? 8 : 12
                Text {
                    visible: br.compact
                    text: br.booking ? Fmt.medium(br.booking.booking_date) : ""
                    font.pixelSize: Theme.callout + 1; font.features: { "tnum": 1 }; color: Theme.secondary
                    Layout.preferredWidth: 80 * Theme.textScale
                    Layout.alignment: br.isSingleLine ? Qt.AlignVCenter : Qt.AlignTop
                }
                Item {
                    Layout.alignment: br.isSingleLine ? Qt.AlignVCenter : Qt.AlignTop
                    implicitWidth: rowSignet.width; implicitHeight: rowSignet.height
                    MerchantSignet {
                        id: rowSignet
                        size: br.signetSize
                        merchant: br.booking ? br.booking.merchant : null
                        categorySymbol: br.booking ? br.booking.category_symbol : ""
                        showNewDot: br.booking ? !br.booking.checked : false
                        opacity: br.booking && br.booking.is_pending ? 0.7 : 1
                    }
                    // not booked yet: dashed outline instead of a solid tile (not dimmed, .overlay after .opacity)
                    DashedFrame {
                        anchors.fill: rowSignet
                        visible: br.booking !== null && !!br.booking.is_pending
                        radius: br.signetSize * 0.28; lineWidth: 1.5; dash: [3, 3]; strokeColor: Theme.secondary
                    }
                }
                ColumnLayout {
                    Layout.fillWidth: true
                    // the rest of the line, whatever the texts inside would like (the single
                    // line's category and tag markers depend on this width: no feedback)
                    Layout.preferredWidth: 0
                    Layout.alignment: br.isSingleLine ? Qt.AlignVCenter : Qt.AlignTop
                    spacing: 2
                    RowLayout {
                        id: nameLine
                        spacing: 5
                        Layout.fillWidth: true
                        Text {
                            id: nameText
                            text: br.booking ? (br.booking.merchant.name || br.booking.booking_text) : ""
                            font.pixelSize: Theme.body + 1; font.weight: Font.DemiBold; color: Theme.text
                            wrapMode: br.showsDetails ? Text.Wrap : Text.NoWrap
                            elide: br.showsDetails ? Text.ElideNone : Text.ElideRight
                            Layout.fillWidth: true; Layout.maximumWidth: Math.ceil(implicitWidth)
                            // the name first: in a single line the purpose yields (layoutPriority)
                            Layout.minimumWidth: br.isSingleLine ? Math.min(Math.ceil(implicitWidth), Math.max(0, br.nameLineWidth - 30)) : 0
                            Sensitive {}
                        }
                        SFIcon { id: docIcon; visible: br.booking && br.booking.document_count > 0; symbol: "doc.text.fill"; size: 11; color: Theme.withAlpha(Theme.accent, 0.8)
                                 // BookingListView.swift › BookingRow: .help (#675)
                                 HoverHandler { id: docHover }
                                 ToolTip.visible: docHover.hovered && docIcon.visible; ToolTip.delay: 500
                                 ToolTip.text: br.booking ? qsTr("%1 Beleg(e) – Leertaste für Vorschau").arg(br.booking.document_count) : "" }
                        SFIcon { id: repeatIcon; visible: br.booking !== null && AppModel.recurringSeries(br.booking) !== null; symbol: "repeat"; size: 11 }
                        // BookingListView.swift › BookingRow: a split booking has no type of its own (#1662)
                        SFIcon { id: splitIcon; visible: br.booking !== null && br.booking.split_count > 0; symbol: "arrow.triangle.branch"; size: 11
                                 HoverHandler { id: splitHover }
                                 ToolTip.visible: splitHover.hovered && splitIcon.visible; ToolTip.delay: 500
                                 ToolTip.text: br.booking ? qsTr("Aufgeteilt in %1 Teile").arg(br.booking.split_count) : "" }
                        // Keep the name and amount first. Show the category only when its
                        // complete label fits (ViewThatFits); the purpose yields first.
                        BookingCategoryLabel {
                            id: singleLineCategory
                            booking: br.booking
                            // from widths outside the line's own layout (no recursive rearrange)
                            readonly property real room: br.nameLineWidth - Math.ceil(nameText.implicitWidth)
                                - (docIcon.visible ? docIcon.width + 5 : 0) - (repeatIcon.visible ? repeatIcon.width + 5 : 0)
                                - (splitIcon.visible ? splitIcon.width + 5 : 0) - 5
                            visible: br.isSingleLine && br.showsCategoryChip && room >= implicitWidth
                        }
                        // like the category: only when the markers fit, the purpose yields first
                        BookingTagMarkers {
                            tags: br.booking ? (br.booking.tags || []) : []
                            readonly property real room: singleLineCategory.room - (singleLineCategory.visible ? singleLineCategory.implicitWidth + 5 : 0)
                            visible: br.isSingleLine && tags.length > 0 && room >= implicitWidth
                        }
                        Text {
                            visible: br.isSingleLine && br.visiblePurpose !== ""
                            text: br.visiblePurpose
                            font.pixelSize: Theme.callout + 1; color: Theme.secondary
                            elide: Text.ElideRight; Layout.fillWidth: true
                            Sensitive {}
                        }
                        Item { Layout.fillWidth: true; Layout.preferredWidth: 0 }
                    }
                    RowLayout {
                        visible: !br.showsDetails && !br.isSingleLine
                        spacing: 6
                        Layout.fillWidth: true
                        clip: true
                        AccountChip {
                            visible: AppModel.showsAccountMarkers && br.booking !== null
                            label: br.booking ? AppModel.accountShortLabel(br.booking.account_id) : ""
                            tint: br.booking ? AppModel.accountColor(br.booking.account_id) : Theme.tertiary
                            symbol: br.booking ? AppModel.accountSymbol(br.booking.account_id) : ""
                        }
                        // category with the sidebar's icon and colour (unless hidden for this account, #336)
                        BookingCategoryLabel { id: lineCategory; booking: br.booking; visible: br.showsCategoryChip }
                        BookingTagMarkers { tags: br.booking ? (br.booking.tags || []) : [] }
                        // a transfer to an own account or pocket names it (#523), else the payment method
                        Text {
                            visible: br.amazonRef === null && br.counterAccount !== null
                            text: br.counterAccount ? qsTr("· ⇄ %1").arg(br.counterAccount.name) : ""
                            font.pixelSize: Theme.callout + 1; color: Theme.secondary; elide: Text.ElideRight; Layout.fillWidth: true
                            Sensitive {}
                        }
                        Text {
                            visible: br.amazonRef === null && br.counterAccount === null && br.booking && br.booking.payment_method !== ""
                            text: br.booking ? "· " + br.booking.payment_method : ""
                            font.pixelSize: Theme.callout + 1; color: Theme.secondary; elide: Text.ElideRight; Layout.fillWidth: true
                        }
                        // Amazon order: what was ordered beats the "Bestellung" kind label.
                        // Refund rows start flush like every other row ("· item…");
                        // the ↩ marker goes at the end of the item text.
                        Text {
                            id: amazonItems
                            visible: text !== ""
                            text: br.refundSource ? "· " + br.refundSource.items + "  ↩"
                                : br.amazonRef !== null && br.amazonRef.items !== "" ? "· " + br.amazonRef.items : ""
                            font.pixelSize: Theme.callout + 1; color: Theme.secondary; elide: Text.ElideRight
                            Layout.fillWidth: true; Layout.maximumWidth: Math.ceil(implicitWidth)
                            HoverHandler { id: itemsHover }
                            ToolTip.visible: itemsHover.hovered; ToolTip.delay: 600
                            ToolTip.text: br.amazonRef === null ? "" : br.amazonRef.isRefund
                                ? qsTr("Erstattung für Bestellung #%1").arg(br.amazonRef.code) : br.amazonRef.itemList.join("\n")
                            Sensitive {}
                        }
                        // items beyond the two shown; the drill-down lists everything
                        Text {
                            visible: br.amazonRef !== null && br.amazonRef.moreCount > 0
                            text: visible ? qsTr("+%1 weitere").arg(br.amazonRef.moreCount) : ""
                            font.pixelSize: Theme.caption2; font.weight: Font.Medium; color: Theme.tertiary
                            HoverHandler { id: moreHover }
                            ToolTip.visible: moreHover.hovered; ToolTip.delay: 600
                            ToolTip.text: br.amazonRef !== null ? br.amazonRef.itemList.slice(2).join("\n") : ""
                        }
                        // "D01-…" charges are the recurring Spar-Abo, plain orders are one-off
                        RowLayout {
                            visible: br.amazonRef !== null && br.amazonRef.isSubscription
                            spacing: 3
                            SFIcon { symbol: "arrow.triangle.2.circlepath"; size: 10; color: Theme.tertiary }
                            Text { text: qsTr("Abo"); font.pixelSize: Theme.caption2; font.weight: Font.Medium; color: Theme.tertiary }
                            HoverHandler { id: aboHover }
                            ToolTip.visible: aboHover.hovered; ToolTip.delay: 600
                            ToolTip.text: qsTr("Abonnement (Spar-Abo) – wiederkehrende Abbuchung")
                        }
                        Text {
                            visible: br.amazonRef !== null
                            text: visible ? "· #" + br.amazonRef.code : ""
                            font.pixelSize: Theme.callout + 1; font.features: { "tnum": 1 }; color: Theme.tertiary
                            Sensitive {}
                        }
                        // drill-down when there is more than the head can show (clicks: DayCardRow)
                        SFIcon {
                            id: chevron
                            visible: br.amazonRef !== null && (br.amazonRef.itemList.length > 1 || br.refundSource !== null)
                            symbol: br.expanded ? "chevron.down" : "chevron.right"; size: 10; color: Theme.tertiary
                            HoverHandler { id: chevronHover }
                            ToolTip.visible: chevronHover.hovered; ToolTip.delay: 600
                            ToolTip.text: br.expanded ? qsTr("Artikel einklappen") : qsTr("Alle Artikel anzeigen")
                            // BookingRow: .accessibilityLabel(amazonExpanded ? … : …) (#571)
                            Accessible.role: Accessible.Button
                            Accessible.name: ToolTip.text
                            Accessible.onPressAction: stream.toggleAmazonExpanded(br.booking.id)
                        }
                        Item { Layout.fillWidth: true }
                    }
                }
                // BookingNoteIndicator: a click edits the note (DayCardRow), hovering shows its start
                Item {
                    id: noteIcon
                    readonly property string note: br.booking ? (br.booking.note || "").trim() : ""
                    property bool clicked: false
                    visible: note !== ""
                    implicitWidth: 18 * Theme.textScale; implicitHeight: 16 * Theme.textScale
                    Layout.alignment: br.isSingleLine ? Qt.AlignVCenter : Qt.AlignTop; Layout.topMargin: br.isSingleLine ? 0 : 2
                    // SpiralNotebook
                    Shape {
                        width: 13; height: 14; anchors.centerIn: parent; scale: Theme.textScale
                        preferredRendererType: Shape.CurveRenderer
                        ShapePath {
                            strokeColor: Theme.secondary; strokeWidth: 1.15; fillColor: "transparent"; capStyle: ShapePath.RoundCap
                            PathSvg { path: "M3 2.75 H10 A1.5 1.5 0 0 1 11.5 4.25 V11.75 A1.5 1.5 0 0 1 10 13.25 H3 A1.5 1.5 0 0 1 1.5 11.75 V4.25 A1.5 1.5 0 0 1 3 2.75 Z"
                                             + " M4 1 V4.25 M6.5 1 V4.25 M9 1 V4.25 M4 7 H9 M4 9.5 H8" }
                        }
                    }
                    HoverHandler { id: noteHover; onHoveredChanged: if (!hovered) noteIcon.clicked = false }
                    // no preview of the personal note while it is redacted
                    ToolTip.visible: noteHover.hovered && !clicked && (AppModel.effectiveRedaction & AppModel.redactPersonal) === 0
                    ToolTip.delay: 500
                    ToolTip.text: br.notePreview(note)
                    Accessible.role: Accessible.Button
                    Accessible.name: qsTr("Notiz bearbeiten")
                    Accessible.onPressAction: AppModel.editNote(br.booking)
                }
                // the row just checked in „Neue Umsätze“ or under "Neu" stays without a mark until it leaves
                SFIcon { id: checkIcon; visible: br.booking && br.booking.checked && AppModel.lingeringBookingID !== br.booking.id; symbol: "checkmark"; size: 11; color: Theme.tertiary
                         Layout.alignment: br.isSingleLine ? Qt.AlignVCenter : Qt.AlignTop; Layout.topMargin: br.isSingleLine ? 0 : 4 }
                SFIcon { id: pendingIcon; visible: br.booking && br.booking.is_pending; symbol: "clock"; size: 11; color: Theme.tertiary
                         Layout.alignment: br.isSingleLine ? Qt.AlignVCenter : Qt.AlignTop; Layout.topMargin: br.isSingleLine ? 0 : 4 }
                RowLayout {
                    id: refundBadge
                    visible: br.hasRefund
                    spacing: 3
                    Layout.alignment: br.isSingleLine ? Qt.AlignVCenter : Qt.AlignTop
                    SFIcon { symbol: "arrow.uturn.backward"; size: 12; color: Theme.accent }
                    Text {
                        text: br.booking ? Fmt.money(Math.max(br.booking.refund_cents, br.booking.refunded_cents), br.booking.currency) : ""
                        font.pixelSize: Theme.caption; color: Theme.secondary; font.features: { "tnum": 1 }
                        Sensitive { amounts: true }
                    }
                    HoverHandler { id: refundHover }
                    ToolTip.visible: refundHover.hovered
                    ToolTip.text: qsTr("Erstattung zugeordnet")
                }
                // compact rows stay one line: the balance goes next to the amount (#577)
                GridLayout {
                    id: amountColumn
                    // one cell per child even if a layout counted the hidden ones
                    columns: br.isSingleLine ? 4 : 1
                    columnSpacing: 8; rowSpacing: 1
                    Layout.alignment: br.isSingleLine ? Qt.AlignVCenter : Qt.AlignTop
                    AmountLabel {
                        id: amountLabel; visible: br.amazonRef === null
                        // under a category or a scope only the parts that belong there (#1662)
                        cents: br.booking ? (br.booking.shown_cents ?? br.booking.amount_cents) : 0
                        readonly property bool pending: br.booking !== null && br.booking.is_pending
                        Layout.alignment: Qt.AlignRight | Qt.AlignVCenter
                        // pending: a dashed capsule around the amount
                        Layout.leftMargin: pending ? 6 : 0; Layout.rightMargin: pending ? 6 : 0
                        Layout.topMargin: pending ? 2 : 0; Layout.bottomMargin: pending ? 2 : 0
                        DashedFrame {
                            visible: amountLabel.pending
                            x: -6; y: -2; width: parent.width + 12; height: parent.height + 4
                            radius: height / 2; strokeColor: Theme.secondary; lineWidth: 1; dash: [3, 3]
                        }
                    }
                    // „−50 € von −150 €“: what the whole bank booking is
                    Text {
                        visible: br.amazonRef === null && br.booking !== null && br.booking.shown_cents !== null && br.booking.shown_cents !== undefined
                        Layout.alignment: Qt.AlignRight | Qt.AlignVCenter
                        text: br.booking ? qsTr("von %1").arg(Fmt.money(br.booking.amount_cents, br.booking.currency)) : ""
                        font.pixelSize: Theme.caption; font.features: { "tnum": 1 }; color: Theme.tertiary
                        Sensitive { amounts: true }
                    }
                    // Order account: the direction is never colour alone — charges get a
                    // minus, refunds a plus (#571); both are badged symmetrically.
                    Rectangle {
                        visible: br.amazonRef !== null
                        Layout.alignment: Qt.AlignRight | Qt.AlignVCenter
                        implicitWidth: orderAmount.implicitWidth + 16; implicitHeight: orderAmount.implicitHeight + 6
                        radius: height / 2
                        color: br.amazonRef !== null && br.amazonRef.isRefund ? Theme.inflowBadge : Theme.outflowBadge
                        Text {
                            id: orderAmount
                            anchors.centerIn: parent
                            text: br.amazonRef === null ? "" : br.amazonRef.isRefund ? Fmt.signed(br.booking.amount_cents) : Fmt.money(-Math.abs(br.booking.amount_cents))
                            font.pixelSize: Theme.body; font.weight: Font.DemiBold; font.features: { "tnum": 1 }
                            color: br.amazonRef !== null && br.amazonRef.isRefund ? Theme.inflow : Theme.charge
                            Sensitive { amounts: true }
                        }
                        HoverHandler { id: orderAmountHover }
                        ToolTip.visible: orderAmountHover.hovered; ToolTip.delay: 600
                        ToolTip.text: br.amazonRef !== null && br.amazonRef.isRefund ? qsTr("Gutschrift (Erstattung)") : qsTr("Bestellung")
                    }
                    // balance after this booking (#577); pending ones have none
                    Text {
                        readonly property string balance: br.booking ? ListBalances.bookings[br.booking.id] || "" : ""
                        visible: balance !== ""
                        Layout.alignment: Qt.AlignRight | Qt.AlignVCenter
                        text: balance
                        font.pixelSize: Theme.caption; font.features: { "tnum": 1 }; color: Theme.tertiary
                        HoverHandler { id: balanceHover }
                        ToolTip.visible: balanceHover.hovered; ToolTip.delay: 600; ToolTip.text: qsTr("Saldo nach dieser Buchung")
                        Accessible.name: qsTr("Saldo") + ": " + AppModel.masking(balance, AppModel.redactAmounts)
                        Sensitive { amounts: true }
                    }
                }
            }
            // „Standard“: one line of purpose below the name; opened rows: all of it
            Text {
                visible: (br.showsDetails || br.density === "standard") && br.amazonRef === null && br.visiblePurpose !== ""
                text: br.visiblePurpose
                Layout.fillWidth: true; Layout.leftMargin: br.detailInset
                font.pixelSize: Theme.callout + 1; color: Theme.secondary
                wrapMode: br.showsDetails ? Text.Wrap : Text.NoWrap
                maximumLineCount: br.showsDetails ? 1000 : 1
                elide: br.showsDetails ? Text.ElideNone : Text.ElideRight
                Sensitive {}
            }
            Loader {
                id: detailsLoader
                active: br.showsDetails
                visible: active
                Layout.fillWidth: true; Layout.leftMargin: br.detailInset; Layout.topMargin: 4
                sourceComponent: BookingInlineDetails { booking: br.booking; onCategoryActivated: f => stream.categoryPicker.show(br.booking, f) }
            }
            // an opened split booking lists its parts (#1662)
            SplitPartList {
                id: splitPartsList
                booking: br.booking
                ownContextMenu: false
                visible: br.showsDetails && parts.length > 0
                Layout.fillWidth: true; Layout.leftMargin: br.detailInset; Layout.topMargin: 2; Layout.bottomMargin: 4
            }
            // drill-down: every item on its own line, indented under the signet
            ColumnLayout {
                id: drill
                visible: br.amazonRef !== null && ((br.expanded && !br.compact) || br.showsDetails)
                Layout.fillWidth: true; Layout.leftMargin: br.detailInset; Layout.bottomMargin: 4
                spacing: 2
                Text { visible: br.refundSource !== null; text: qsTr("Erstattung zu:"); font.pixelSize: Theme.caption2; color: Theme.tertiary }
                Repeater {
                    model: !drill.visible ? [] : br.refundSource !== null ? br.refundSource.list : br.amazonRef.itemList
                    Text { required property string modelData; text: modelData; font.pixelSize: Theme.callout + 1; color: Theme.secondary
                           wrapMode: Text.Wrap; Layout.fillWidth: true; Sensitive {} }
                }
            }
        }
    }
    component AccountChip: Rectangle {
        property string label
        property color tint
        property string symbol
        implicitWidth: ac.implicitWidth + 12; implicitHeight: ac.implicitHeight + 3
        radius: height / 2
        color: Theme.withAlpha(tint, 0.12)
        RowLayout { id: ac; anchors.centerIn: parent; spacing: 4
            SFIcon { symbol: parent.parent.symbol; size: 11; color: parent.parent.tint }
            Text { text: parent.parent.label; font.pixelSize: Theme.subheadline + 1; font.weight: Font.Medium; color: parent.parent.tint; Sensitive {} } }
    }

    component BookingCategoryLabel: RowLayout {
        id: cl
        property var booking
        readonly property bool none: !booking || booking.category_name === ""
        readonly property color tint: none ? Theme.warning : Theme.readable(booking.category_color_hex)
        /// The button part (label + chevron); the suggestion hint behind it is not part of it.
        property alias trigger: trigger
        function openPicker() { stream.categoryPicker.show(booking, trigger) }
        // a reused row shows another booking: .onChange(of: booking.id) { showsPicker = false };
        // a reload of the same booking keeps the picker open
        readonly property var bookingID: booking ? booking.id : null
        onBookingIDChanged: if (stream.categoryPicker.parent === trigger) stream.categoryPicker.close()
        spacing: 3
        // Button { showsPicker = true }: the row's MouseArea passes clicks on it to openPicker()
        RowLayout {
            id: trigger
            spacing: 3
            Accessible.role: Accessible.Button
            Accessible.name: AppModel.masking(cl.none ? SidebarModel.uncategorizedLabel : cl.booking.category_name, AppModel.redactLabels)
            Accessible.onPressAction: cl.openPicker()
            // reachable with Tab, opened with Return or Space
            activeFocusOnTab: true
            Keys.onReturnPressed: e => { cl.openPicker(); e.accepted = true }
            Keys.onEnterPressed: e => { cl.openPicker(); e.accepted = true }
            Keys.onSpacePressed: e => { cl.openPicker(); e.accepted = true }
            SFIcon { symbol: cl.none ? "questionmark.folder" : (cl.booking.category_symbol || "tag.fill"); size: 11; color: cl.tint }
            Text { text: cl.none ? SidebarModel.uncategorizedLabel : cl.booking.category_name; font.pixelSize: Theme.callout + 1; font.weight: Font.Medium; color: cl.tint; elide: Text.ElideRight
                   font.underline: trigger.activeFocus   // where the keyboard focus is
                   Sensitive { categoryName: true } }   // also a custom „Ohne Kategorie“ label (#597)
            SFIcon { symbol: "chevron.down"; size: 9; color: cl.tint }
        }
        // BookingListView.swift › BookingSuggestionHint (#664): the history's suggestion behind
        // „Ohne Kategorie“, in the secondary colour so it never reads as assigned
        readonly property var suggested: none ? CategorySuggestions.category(CategorySuggestions.forBooking(booking)) : null
        RowLayout {
            visible: parent.suggested !== null
            Layout.leftMargin: 4
            spacing: 3
            Accessible.name: parent.suggested ? qsTr("Vorschlag: %1").arg(AppModel.masking(parent.suggested.name, AppModel.redactLabels)) : ""
            SFIcon { symbol: "clock.arrow.circlepath"; size: 11; color: Theme.secondary }
            Text { text: parent.parent.suggested ? parent.parent.suggested.name : ""; font.pixelSize: Theme.callout + 1; color: Theme.secondary; elide: Text.ElideRight
                   Sensitive { categoryName: true } }
        }
    }

    // Onboarding.swift › EmptyVaultCard: the personal vault has no accounts yet.
    component EmptyVaultCard: Card {
        ColumnLayout {
            width: parent.width; spacing: 14
            RowLayout {
                spacing: 12
                AnimatedCrabLogo { size: 56 }
                Text { text: qsTr("Willkommen bei GiroCrab"); font.pixelSize: Theme.title3 + 2; font.weight: Font.DemiBold; color: Theme.text }
            }
            Text { text: qsTr("Ihr Tresor ist eingerichtet, enthält aber noch keine Konten. So geht es weiter:")
                   font.pixelSize: Theme.callout + 1; color: Theme.secondary; wrapMode: Text.WordWrap; Layout.fillWidth: true }
            Repeater {
                model: [qsTr("Bank wählen und Anmeldenamen eingeben"),
                        qsTr("Fehlende Angaben ergänzen (z. B. API-Schlüssel) – das Formular öffnet sich automatisch"),
                        qsTr("PIN eingeben und in der Banking-App freigeben")]
                RowLayout {
                    required property string modelData
                    required property int index
                    Layout.fillWidth: true; spacing: 10
                    Rectangle {
                        Layout.alignment: Qt.AlignTop
                        implicitWidth: 20; implicitHeight: 20; radius: 10; color: Theme.selection
                        Text { anchors.centerIn: parent; text: index + 1; font.pixelSize: Theme.caption; font.weight: Font.Bold; color: Theme.accent }
                    }
                    Text { text: modelData; font.pixelSize: Theme.callout + 1; color: Theme.text; wrapMode: Text.WordWrap; Layout.fillWidth: true }
                }
            }
            Button { text: qsTr("Bank suchen und hinzufügen …"); icon.name: SF.icon("magnifyingglass"); icon.color: palette.buttonText; highlighted: true
                     Layout.fillWidth: true; implicitHeight: 34; onClicked: AppModel.showAddBank = true }
            Button { text: qsTr("Vorhandene Daten importieren …"); icon.name: SF.icon("square.and.arrow.down.on.square"); icon.color: palette.buttonText; highlighted: true
                     Layout.fillWidth: true; implicitHeight: 34; onClicked: AppModel.openMoneyMoneyImport() }
            Rectangle { Layout.fillWidth: true; implicitHeight: 1; color: Theme.border }
            RowLayout {
                Layout.fillWidth: true; spacing: 8
                Text { text: qsTr("Erst einmal ansehen?"); font.pixelSize: Theme.caption; color: Theme.secondary }
                Button { flat: true; text: qsTr("Demo-Daten && Demo-Banken laden (Kennung: demo / PIN: 12345)"); font.pixelSize: Theme.caption
                         palette.buttonText: Theme.accent; onClicked: AppModel.showDemo() }
                Item { Layout.fillWidth: true }
            }
        }
    }

    // Onboarding.swift › DemoBanner
    component DemoBanner: Rectangle {
        implicitHeight: db.implicitHeight + 24
        radius: 12
        color: Theme.selection
        border.color: Theme.withAlpha(Theme.accent, 0.18)
        RowLayout {
            id: db
            anchors.fill: parent; anchors.margins: 12
            spacing: 12
            SFIcon { symbol: "theatermasks.fill"; size: 18; color: Theme.accent; Layout.alignment: Qt.AlignTop }
            ColumnLayout {
                spacing: 2
                Layout.fillWidth: true
                Text { text: qsTr("Demo-Daten"); font.pixelSize: Theme.subheadline + 1; font.weight: Font.DemiBold; color: Theme.text }
                Text {
                    // DemoBanner.message: only an own vault without data is called empty
                    text: AppModel.hasOwnVault && AppModel.vaultMayHoldRealData()
                        ? qsTr("Sie sehen gerade erfundene Demo-Daten. Ihr eigener Tresor bleibt unverändert.")
                        : AppModel.hasOwnVault
                            ? qsTr("Ihr eigener Tresor ist noch leer. Hier sehen Sie erfundene Buchungen.")
                            : qsTr("Erfundene Buchungen – keine echte Bank verbunden. Sobald echte Daten da sind, schützt Face ID bzw. Ihr Gerätecode den Tresor automatisch; hier können Sie den Sperrbildschirm testen.")
                    font.pixelSize: Theme.caption; color: Theme.secondary; wrapMode: Text.WordWrap; Layout.fillWidth: true
                }
                Text {
                    // DemoBanner.resetNote (#952): the demo vault is rebuilt on every start
                    text: qsTr("Änderungen werden beim Beenden zurückgesetzt.")
                    font.pixelSize: Theme.caption; font.weight: Font.Medium; color: Theme.secondary; wrapMode: Text.WordWrap; Layout.fillWidth: true
                }
            }
            Button { text: AppModel.hasOwnVault || AppModel.vaultMayHoldRealData() ? qsTr("Zurück zum eigenen Tresor") : qsTr("Eigenes Konto anlegen")
                     Layout.alignment: Qt.AlignTop; onClicked: AppModel.showOwnVault() }
            Button { visible: !AppModel.hasOwnVault && !AppModel.vaultMayHoldRealData(); text: qsTr("Sperrbildschirm testen")
                     Layout.alignment: Qt.AlignTop; onClicked: AppModel.previewLock() }
        }
    }
}

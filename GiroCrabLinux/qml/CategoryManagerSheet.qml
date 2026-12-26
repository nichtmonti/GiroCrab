import QtQuick
import QtQuick.Controls
import QtQuick.Layouts

// CategoryManager.swift › CategoryManagerSheet (#2596, docs/KATEGORIEN_UI.md): „Kategorien bearbeiten …“,
// built like „Kontogruppen bearbeiten …“ (GroupManagerSheet.qml). The category tree with search and +/−,
// the selected category's details beside it. Every change goes through the same AppModel functions as the
// sidebar's context menu and applies immediately – „Fertig“ only closes the sheet. Reordering is by
// „Nach oben“ / „Nach unten“ (the Mac also drags rows).
Sheet {
    id: sheet
    visible: AppModel.showCategoryManager
    onClosed: { detail.commitAll(); AppModel.showCategoryManager = false }
    sheetWidth: 740
    padding: 0
    property var selection: null
    property string search: ""
    readonly property bool isSearching: search.trim() !== ""
    readonly property var rows: listedRows(AppModel.categories, search)
    readonly property var selected: selection === null ? null : AppModel.categoryByID(selection)

    /// CategoryManagerList.rows: all categories in tree order; while searching the hits plus the categories
    /// above them, so a hit keeps its place.
    function listedRows(categories, query) {
        if (query.trim() === "") return categories
        const byID = {}
        for (const c of categories) byID[c.id] = c
        const keep = {}
        for (const c of categories) {
            if (!AppModel.sidebarTextMatches(c.name, query)) continue
            let next = c.id
            while (next !== null && next !== undefined && !keep[next]) { keep[next] = true; next = byID[next] ? byID[next].parent_id : null }
        }
        return categories.filter(c => keep[c.id])
    }
    /// The categories a pick below „Übergeordnete Kategorie“ offers, indented by depth.
    function parentOptions(c) {
        if (!c) return []
        return [{ id: null, text: qsTr("Oberste Ebene") }]
            .concat(AppModel.categoryMoveTargets(c.id).map(t => ({ id: t.id, text: " ".repeat(t.depth) + t.name })))
    }

    property var knownIDs: []
    onAboutToShow: {
        knownIDs = AppModel.categories.map(c => c.id)
        if (selection === null || !selected) selection = AppModel.categories.length ? AppModel.categories[0].id : null
    }
    // select a category just created here; leave a deleted one
    Connections {
        target: AppModel
        function onCategoriesChanged() {
            if (!sheet.visible) return
            const now = AppModel.categories.map(c => c.id)
            const added = now.find(id => sheet.knownIDs.indexOf(id) < 0)
            // first: saving a pending edit below changes the categories again
            sheet.knownIDs = now
            if (added !== undefined) sheet.select(added)
            else if (sheet.selection !== null && now.indexOf(sheet.selection) < 0) sheet.selection = now.length ? now[0] : null
        }
    }
    /// Another category in the form: the edits of the current one are saved first.
    function select(id) {
        detail.commitAll()
        selection = id
    }
    /// Up/down in the list: the neighbouring row of the shown tree.
    function step(delta) {
        const i = rows.findIndex(c => c.id === selection)
        const next = Math.max(0, Math.min(rows.length - 1, (i < 0 ? 0 : i + delta)))
        if (rows.length === 0) return
        select(rows[next].id)
        list.positionViewAtIndex(next, ListView.Contain)
    }

    ColumnLayout {
        width: sheet.availableWidth
        height: Math.min(620, sheet.maxBodyHeight)
        spacing: 0
        Rectangle {
            Layout.fillWidth: true
            Layout.leftMargin: 20; Layout.rightMargin: 20; Layout.topMargin: 20
            implicitHeight: searchRow.implicitHeight + 12
            radius: 6
            color: Theme.withAlpha(Theme.tertiary, 0.12)
            Accessible.name: qsTr("Kategorien suchen")
            RowLayout {
                id: searchRow
                anchors.fill: parent; anchors.leftMargin: 8; anchors.rightMargin: 8
                spacing: 6
                SFIcon { symbol: "magnifyingglass"; size: Theme.caption; color: Theme.tertiary }
                TextField {
                    Layout.fillWidth: true
                    padding: 0; leftPadding: 0; rightPadding: 0
                    background: null
                    placeholderText: qsTr("Kategorie suchen …")
                    font.pixelSize: Theme.body
                    color: Theme.text
                    text: sheet.search
                    onTextEdited: sheet.search = text
                    Sensitive { categoryName: true; when: sheet.search !== "" }
                }
                IconButton {
                    visible: sheet.search !== ""
                    symbol: "xmark.circle.fill"; symbolSize: Theme.body; tint: Theme.tertiary
                    implicitWidth: 18; implicitHeight: 18
                    Accessible.name: qsTr("Suche löschen")
                    onClicked: sheet.search = ""
                }
            }
        }
        RowLayout {
            Layout.fillWidth: true; Layout.fillHeight: true
            Layout.margins: 20; Layout.topMargin: 12
            spacing: 20
            ColumnLayout {
                Layout.preferredWidth: 260; Layout.maximumWidth: 260; Layout.fillHeight: true
                spacing: 8
                ListBox {
                    Layout.fillWidth: true; Layout.fillHeight: true
                    ListView {
                        id: list
                        Layout.fillWidth: true; Layout.fillHeight: true
                        clip: true
                        boundsBehavior: Flickable.StopAtBounds
                        model: sheet.rows
                        ScrollBar.vertical: AppScrollBar {}
                        // keyboard: Tab into the list, up/down choose the category in the form
                        activeFocusOnTab: true
                        Keys.onUpPressed: sheet.step(-1)
                        Keys.onDownPressed: sheet.step(1)
                        Accessible.role: Accessible.List
                        Accessible.name: qsTr("Kategorien")
                        delegate: Rectangle {
                            id: row
                            required property var modelData
                            readonly property bool isSelected: modelData.id === sheet.selection
                            width: ListView.view.width
                            height: 28
                            color: isSelected ? Theme.selection : "transparent"
                            border.color: isSelected && list.activeFocus ? Theme.accent : "transparent"
                            Accessible.role: Accessible.ListItem
                            Accessible.name: AppModel.masking(modelData.name, AppModel.redactLabels)
                            Accessible.selected: isSelected
                            TapHandler { onTapped: sheet.select(row.modelData.id) }
                            RowLayout {
                                anchors.fill: parent
                                anchors.leftMargin: 8 + row.modelData.depth * 16; anchors.rightMargin: 8
                                spacing: 6
                                SFIcon { symbol: row.modelData.sf_symbol; size: 14; color: Theme.readable(row.modelData.color_hex) }
                                Text { text: row.modelData.name; font.pixelSize: Theme.body; color: Theme.text; elide: Text.ElideRight
                                       Layout.fillWidth: true; Sensitive { categoryName: true } }
                            }
                        }
                        Text {
                            anchors.centerIn: parent
                            visible: sheet.isSearching && list.count === 0
                            text: qsTr("Keine Treffer")
                            font.pixelSize: Theme.caption; color: Theme.secondary
                        }
                    }
                    SquareButtons {
                        IconButton { symbol: "plus"; symbolSize: 12; implicitWidth: 26; implicitHeight: 22
                                     ToolTip.text: qsTr("Neue Hauptkategorie"); Accessible.name: qsTr("Neue Hauptkategorie")
                                     onClicked: AppModel.createCategory(qsTr("Neue Hauptkategorie"), null, "tag.fill", "#7A808A") }
                        Rectangle { width: 1; height: 16; color: Theme.border }
                        IconButton { symbol: "minus"; symbolSize: 12; implicitWidth: 26; implicitHeight: 22
                                     enabled: sheet.selected !== null
                                     ToolTip.text: qsTr("Kategorie löschen …"); Accessible.name: qsTr("Kategorie löschen")
                                     onClicked: AppModel.deleteCategoryTarget = sheet.selected }
                    }
                }
                Text {
                    Layout.fillWidth: true
                    text: AppModel.categories.length === 0
                        ? qsTr("Mit Kategorien ordnen Sie Ihre Buchungen, z. B. nach Wohnen, Mobilität oder Freizeit.")
                        : qsTr("Reihenfolge mit „Nach oben“ und „Nach unten“ ändern, die Ebene über „Übergeordnete Kategorie“.")
                    font.pixelSize: Theme.caption; color: Theme.secondary; wrapMode: Text.WordWrap
                }
            }
            Item {
                Layout.fillWidth: true; Layout.fillHeight: true
                CategoryDetailEditor {
                    id: detail
                    anchors.fill: parent
                    visible: sheet.selected !== null
                    category: sheet.selected
                }
                ColumnLayout {
                    visible: !detail.visible
                    anchors.centerIn: parent
                    width: parent.width
                    spacing: 6
                    SFIcon { Layout.alignment: Qt.AlignHCenter; symbol: "tag"; size: 32; color: Theme.tertiary }
                    Text { Layout.alignment: Qt.AlignHCenter; text: AppModel.categories.length ? qsTr("Keine Kategorie ausgewählt") : qsTr("Noch keine Kategorien")
                           font.pixelSize: Theme.body + 3; font.weight: Font.Bold; color: Theme.secondary }
                    Text { Layout.alignment: Qt.AlignHCenter; Layout.fillWidth: true; horizontalAlignment: Text.AlignHCenter; wrapMode: Text.WordWrap
                           text: AppModel.categories.length ? qsTr("Wählen Sie links eine Kategorie aus.") : qsTr("Mit + legen Sie die erste Kategorie an.")
                           font.pixelSize: Theme.body; color: Theme.secondary }
                }
            }
        }
        Rectangle { Layout.fillWidth: true; height: 1; color: Theme.border }
        RowLayout {
            Layout.fillWidth: true; Layout.margins: 12
            Item { Layout.fillWidth: true }
            Button { text: qsTr("Fertig"); highlighted: true; onClicked: sheet.close() }
        }
    }

    // „Symbol & Farbe“ of the selected category, next to its button
    IconColorPopover { id: popover; host: "categories"; parent: Overlay.overlay; z: 20 }

    // the list box with square buttons beneath it, as in GroupManagerSheet.qml
    component ListBox: Rectangle {
        default property alias content: box.data
        color: Theme.card
        radius: 6
        border.color: Theme.border
        clip: true
        ColumnLayout { id: box; anchors.fill: parent; anchors.margins: 1; spacing: 0 }
    }
    component SquareButtons: ColumnLayout {
        default property alias buttons: bar.data
        Layout.fillWidth: true
        spacing: 0
        Rectangle { Layout.fillWidth: true; height: 1; color: Theme.border }
        RowLayout { id: bar; Layout.fillWidth: true; Layout.leftMargin: 2; spacing: 0; Layout.preferredHeight: 24 }
    }

    /// CategoryDetailEditor: name, symbol and colour, parent, budget, role, order, duplicate, new
    /// sub-category and delete. A field writes only what was edited here (a change from elsewhere, e.g. a
    /// sync, reaches the fields that were not touched).
    component CategoryDetailEditor: Flickable {
        id: ed
        property var category: null
        contentHeight: form.implicitHeight
        clip: true
        boundsBehavior: Flickable.StopAtBounds
        ScrollBar.vertical: AppScrollBar {}
        /// What the fields were filled with: only a field that differs from it was edited here.
        property string loadedName: ""
        property string loadedBudget: ""
        property var loadedID: null
        function budgetText(c) { return c && c.budget_cents !== null ? Fmt.plain(c.budget_cents) : "" }
        onCategoryChanged: {
            const c = category
            if (!c) { loadedID = null; return }
            if (c.id !== loadedID) {
                loadedID = c.id
                nameField.text = c.edit_name; loadedName = c.edit_name
                budgetField.text = budgetText(c); loadedBudget = budgetField.text
                return
            }
            // the same category changed elsewhere: untouched fields follow
            if (nameField.text === loadedName && !nameField.activeFocus) nameField.text = c.edit_name
            loadedName = c.edit_name
            const b = budgetText(c)
            if (budgetField.text === loadedBudget && !budgetField.activeFocus) budgetField.text = b
            loadedBudget = b
        }
        /// Writes the name only if it was edited here; an empty one is put back.
        function commitName() {
            const c = category ? AppModel.categoryByID(category.id) : null
            if (!c || nameField.text === loadedName) return
            const t = nameField.text.trim()
            if (t === "") { nameField.text = c.edit_name; loadedName = c.edit_name; return }
            // a rejected name stays as a draft (the error shows), so Enter or closing tries again
            if (t !== c.edit_name && !AppModel.renameCategory(c.id, t)) return
            nameField.text = t; loadedName = t
        }
        /// Writes the budget only if it was edited here; anything but an amount above zero is put back.
        function commitBudget() {
            const c = category ? AppModel.categoryByID(category.id) : null
            if (!c || budgetField.text === loadedBudget) return
            const t = budgetField.text.trim()
            const cents = t === "" ? null : AppModel.parseCents(t)
            if (t !== "" && (cents === null || cents <= 0)) { budgetField.text = budgetText(c); loadedBudget = budgetField.text; return }
            if (cents !== c.budget_cents) AppModel.setBudget(cents, c.id)
            loadedBudget = budgetField.text
        }
        function commitAll() { commitName(); commitBudget() }
        readonly property var roleChoices: category ? AppModel.categoryRoleChoices(category) : []

        ColumnLayout {
            id: form
            width: ed.width - 12
            spacing: 14
            SettingsFormSection {
                TextField { id: nameField; Layout.fillWidth: true; placeholderText: qsTr("Name"); Accessible.name: qsTr("Name")
                            onAccepted: ed.commitName(); onActiveFocusChanged: if (!activeFocus) ed.commitName()
                            Sensitive { categoryName: true } }
                SettingsFormRow {
                    label: qsTr("Symbol & Farbe")
                    Rectangle {
                        id: symbolButton
                        implicitWidth: 28; implicitHeight: 24; radius: 6
                        color: Theme.withAlpha(Theme.accent, 0.12)
                        Accessible.role: Accessible.Button
                        Accessible.name: qsTr("Symbol & Farbe …")
                        Accessible.onPressAction: openPopover()
                        SFIcon { anchors.centerIn: parent; size: 16; symbol: ed.category ? ed.category.sf_symbol : ""
                                 color: ed.category ? Theme.readable(ed.category.color_hex) : Theme.accent }
                        TapHandler { onTapped: symbolButton.openPopover() }
                        function openPopover() {
                            const p = symbolButton.mapToItem(null, symbolButton.width + 8, 0)
                            popover.x = Math.min(p.x, (Overlay.overlay ? Overlay.overlay.width : 1000) - popover.width - 8)
                            popover.y = Math.max(8, Math.min(p.y - 40, (Overlay.overlay ? Overlay.overlay.height : 800) - 560))
                            AppModel.iconColorTarget = { type: "category", id: ed.category.id, host: "categories" }
                        }
                    }
                }
            }
            SettingsFormSection {
                SettingsFormRow {
                    label: qsTr("Übergeordnete Kategorie")
                    AppComboBox {
                        readonly property var options: sheet.parentOptions(ed.category)
                        Layout.preferredWidth: 200
                        model: options
                        textRole: "text"
                        currentIndex: ed.category ? Math.max(0, options.findIndex(o => o.id === (ed.category.parent_id ?? null))) : 0
                        onActivated: i => AppModel.moveCategory(ed.category.id, options[i].id)
                        Sensitive { categoryName: true }   // another category's name
                    }
                }
                SettingsFormRow {
                    visible: AppModel.showBudgets
                    label: qsTr("Monatsbudget")
                    RowLayout {
                        spacing: 6
                        TextField { id: budgetField; Layout.preferredWidth: 110; horizontalAlignment: TextInput.AlignRight
                                    placeholderText: Fmt.plain(0); Accessible.name: qsTr("Monatsbudget")
                                    onAccepted: ed.commitBudget(); onActiveFocusChanged: if (!activeFocus) ed.commitBudget()
                                    Sensitive { amounts: true } }
                        Text { text: qsTr("€ pro Monat"); font.pixelSize: Theme.body; color: Theme.secondary }
                    }
                }
                SettingsFormRow {
                    label: qsTr("Rolle in Auswertungen")
                    // the core builds and localizes the entries (#931): shown as they are
                    AppComboBox {
                        Layout.preferredWidth: 250
                        model: ed.roleChoices
                        textRole: "label"
                        currentIndex: Math.max(0, ed.roleChoices.findIndex(r => r.selected))
                        onActivated: i => AppModel.setCategoryRole(ed.category.id, ed.roleChoices[i].role)
                    }
                }
            }
            SettingsFormSection {
                ColumnLayout {
                    Layout.fillWidth: true
                    spacing: 4
                    IconButton { text: qsTr("Nach oben"); symbol: "chevron.up"; display: AbstractButton.TextBesideIcon
                                 enabled: ed.category !== null && SidebarModel.canShiftCategory(ed.category.id, -1)
                                 onClicked: SidebarModel.shiftCategory(ed.category.id, -1) }
                    IconButton { text: qsTr("Nach unten"); symbol: "chevron.down"; display: AbstractButton.TextBesideIcon
                                 enabled: ed.category !== null && SidebarModel.canShiftCategory(ed.category.id, 1)
                                 onClicked: SidebarModel.shiftCategory(ed.category.id, 1) }
                    IconButton { text: qsTr("Duplizieren"); symbol: "doc.on.doc"; display: AbstractButton.TextBesideIcon
                                 onClicked: SidebarModel.duplicateCategory(ed.category.id) }
                    IconButton { text: qsTr("Neue Unterkategorie"); symbol: "plus"; display: AbstractButton.TextBesideIcon
                                 onClicked: AppModel.createCategory(qsTr("Neue Unterkategorie"), ed.category.id, "tag.fill", ed.category.color_hex) }
                    IconButton { text: qsTr("Kategorie löschen …"); symbol: "trash"; display: AbstractButton.TextBesideIcon
                                 textColor: Theme.negative
                                 onClicked: AppModel.deleteCategoryTarget = ed.category }
                }
            }
        }
    }
}

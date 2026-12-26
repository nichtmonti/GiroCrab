import QtQuick
import QtQuick.Controls
import QtQuick.Layouts

// NewCategoryDialog.swift › NewCategorySheet: name, symbol and colour of a new
// category, driven by `AppModel.newCategoryRequest` ({ parent: id | null, bookings: the
// bookings of the row menu's „Neue Kategorie …“, which get the new category; from the
// categorizer (#3053) also name: the search text, choosesParent: true and onCreate: called
// once the category exists }).
// Changing an existing category goes through its context menu.
Sheet {
    id: sheet
    readonly property var request: AppModel.newCategoryRequest
    readonly property bool choosesParent: !!(request && request.choosesParent)
    /// The categorizer knows no parent: picked here (#3053).
    property var chosenParent: null
    readonly property var parentId: choosesParent ? chosenParent : request ? request.parent : null
    onParentIdChanged: adoptParentColor()
    /// A sub-category starts with its main category's colour.
    function adoptParentColor() {
        const p = AppModel.categoryByID(parentId)
        if (p) colorHex = p.color_hex.toUpperCase()
    }
    property string symbol: "tag.fill"
    property string colorHex: "#7A808A"
    readonly property string trimmed: nameField.text.trim()
    visible: request !== null
    sheetWidth: 440
    onAboutToShow: {
        nameField.text = request && request.name ? request.name : ""
        chosenParent = null
        symbol = "tag.fill"
        colorHex = "#7A808A"
        adoptParentColor()
        nameField.forceActiveFocus()
    }
    onClosed: AppModel.newCategoryRequest = null
    function create() {
        if (trimmed === "") return
        const done = request.onCreate
        if (AppModel.createCategory(trimmed, parentId, symbol, colorHex, request.bookings) && done) done()
        close()
    }

    ColumnLayout {
        width: sheet.availableWidth
        spacing: 14
        Text {
            text: sheet.parentId === null ? qsTr("Neue Hauptkategorie") : qsTr("Neue Unterkategorie")
            font.pixelSize: Theme.title3; font.weight: Font.Bold; color: Theme.text
        }
        GridLayout {
            Layout.fillWidth: true
            columns: 2; columnSpacing: 12; rowSpacing: 10
            Text { text: qsTr("Name"); font.pixelSize: Theme.body; color: Theme.text }
            TextField { id: nameField; Layout.fillWidth: true; onAccepted: sheet.create() }
            Text { text: qsTr("Symbol"); font.pixelSize: Theme.body; color: Theme.text }
            // SymbolPickerButton: opens the picker in a popup anchored to the button
            Rectangle {
                id: symbolButton
                implicitWidth: 28; implicitHeight: 24; radius: 6
                color: Theme.withAlpha(Theme.readable(sheet.colorHex), 0.15)
                SFIcon { anchors.centerIn: parent; symbol: sheet.symbol; size: 15; color: Theme.readable(sheet.colorHex) }
                TapHandler { onTapped: symbolPopup.open() }
                Accessible.name: qsTr("Symbol wählen")
                Popup {
                    id: symbolPopup
                    // ReportDialogs.swift › capturablePopover (#384): drawn into the bug report picture
                    onOpened: ReportDialogs.track(symbolPopup)
                    onClosed: ReportDialogs.untrack(symbolPopup)
                    Component.onDestruction: ReportDialogs.untrack(symbolPopup)
                    x: symbolButton.width + 6; y: -40
                    padding: 0
                    background: Rectangle { color: Theme.card; radius: 10; border.color: Theme.border }
                    SymbolPicker {
                        selection: sheet.symbol
                        tint: Theme.readable(sheet.colorHex)
                        onPicked: s => { sheet.symbol = s; symbolPopup.close() }
                    }
                }
            }
            Text { text: qsTr("Farbe"); font.pixelSize: Theme.body; color: Theme.text; Layout.alignment: Qt.AlignTop; topPadding: 4 }
            ColorSwatches {
                Layout.fillWidth: true
                Layout.maximumWidth: 240
                selection: sheet.colorHex
                onChosen: hex => sheet.colorHex = hex
            }
            Text { visible: sheet.choosesParent; text: qsTr("Übergeordnete Kategorie"); font.pixelSize: Theme.body; color: Theme.text }
            ComboBox {
                visible: sheet.choosesParent
                Layout.fillWidth: true
                // "Oberste Ebene", then every category indented by its depth
                readonly property var options: [{ id: null, title: qsTr("Oberste Ebene") }].concat(AppModel.categories.map(c => ({ id: c.id, title: "\u2003".repeat(c.depth) + c.name })))
                model: options
                textRole: "title"
                currentIndex: Math.max(0, options.findIndex(o => o.id === sheet.chosenParent))
                onActivated: i => sheet.chosenParent = options[i].id
                Sensitive { categoryName: true }   // another category's name
            }
        }
        Text {
            readonly property var path: AppModel.categoryPath(sheet.parentId)
            visible: path !== null && !sheet.choosesParent
            text: path !== null ? qsTr("Wird angelegt unter „%1“.").arg(path) : ""
            font.pixelSize: Theme.caption; color: Theme.secondary; wrapMode: Text.WordWrap; Layout.fillWidth: true
            Sensitive { categoryName: true }
        }
        RowLayout {
            Layout.fillWidth: true
            Item { Layout.fillWidth: true }
            Button { text: qsTr("Abbrechen"); onClicked: sheet.close() }
            Button { text: qsTr("Anlegen"); highlighted: true; enabled: sheet.trimmed !== ""; onClicked: sheet.create() }
        }
    }
}

import QtQuick
import QtQuick.Controls
import QtQuick.Layouts

// PurchasePriceSheet.swift (#1987): the purchase price per unit of a depot position, set by hand.
// Depots fetched via FinTS deliver none, so the gain was missing there. The value is stored per unit
// in the account currency; an empty field removes it. A later fetch without a purchase price keeps
// it, a price from the bank wins (girocrab-core › set_holding_purchase_price).
Sheet {
    id: sheet
    sheetWidth: 460
    /// { accountId, isin, wkn, name, currency, currentCents } (DepotPositionsTable › purchasePriceEdit)
    property var request: null
    signal saved()

    property string text: ""
    property string error: ""
    readonly property string trimmed: text.trim()
    /// null while the field holds no valid amount; an empty field is 0 (remove)
    readonly property var cents: {
        if (trimmed === "") return 0
        const c = Fmt.parseCents(trimmed)
        return c !== null && c >= 0 ? c : null
    }

    function show(r) {
        request = r
        error = ""
        text = r.currentCents > 0 ? Fmt.plain(r.currentCents) : ""
        open()
        Qt.callLater(() => field.forceActiveFocus())
    }

    function save() {
        if (cents === null || !request) return
        // Unchanged: the core would clear the bank's profit/loss of this position until the next fetch.
        if (cents === Math.max(request.currentCents, 0)) { close(); return }
        try {
            AppModel.core("set_holding_purchase_price", { account_id: request.accountId, isin: request.isin,
                                                          wkn: request.wkn, purchase_price_cents: cents })
            saved()
            close()
        } catch (e) {
            error = AppModel.parseCoreError(e.message).message
        }
    }

    ColumnLayout {
        width: sheet.availableWidth
        spacing: 14
        Text {
            text: sheet.request ? sheet.request.name : ""
            Layout.fillWidth: true; elide: Text.ElideRight
            font.pixelSize: Theme.body; font.weight: Font.Bold; color: Theme.text
            Accessible.role: Accessible.Heading
            Sensitive { securityName: true }
        }
        ColumnLayout {
            Layout.fillWidth: true
            spacing: 4
            Text { text: qsTr("Einstandskurs pro Stück (%1)").arg(sheet.request ? sheet.request.currency : "EUR")
                   font.pixelSize: Theme.callout; color: Theme.text }
            TextField {
                id: field
                Layout.fillWidth: true
                placeholderText: qsTr("z. B. %1").arg(Fmt.plain(4449))
                text: sheet.text
                onTextEdited: sheet.text = text
                onAccepted: sheet.save()
                Accessible.name: qsTr("Einstandskurs pro Stück (%1)").arg(sheet.request ? sheet.request.currency : "EUR")
                Sensitive { amounts: true; when: parent.text !== "" }
            }
        }
        Text {
            Layout.fillWidth: true; wrapMode: Text.WordWrap
            text: qsTr("Gilt, solange die Bank keinen eigenen Einstandskurs liefert. Ein leeres Feld entfernt den Wert.")
            font.pixelSize: Theme.caption; color: Theme.secondary
        }
        Text {
            visible: sheet.cents === null
            Layout.fillWidth: true; wrapMode: Text.WordWrap
            text: qsTr("Bitte einen Betrag von 0 oder mehr eingeben.")
            font.pixelSize: Theme.caption; color: Theme.negative
        }
        Text {
            visible: sheet.error !== ""
            Layout.fillWidth: true; wrapMode: Text.WordWrap
            text: sheet.error; font.pixelSize: Theme.caption; color: Theme.negative
        }
        RowLayout {
            Layout.fillWidth: true
            Button { text: qsTr("Abbrechen"); onClicked: sheet.close() }
            Item { Layout.fillWidth: true }
            Button { text: qsTr("Speichern"); highlighted: true; enabled: sheet.cents !== null; onClicked: sheet.save() }
        }
    }
}

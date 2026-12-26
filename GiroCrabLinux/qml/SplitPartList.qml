import QtQuick
import QtQuick.Layouts

// BookingListView.swift › SplitPartList (#1662, #2345): the parts of a split booking, each
// with its category, optional loan link and amount, in an opened row and in the inspector.
ColumnLayout {
    id: list
    property var booking: null
    /// True in the inspector (handles right-clicks itself); false in the booking stream
    /// where the list owns one shared context menu and hit-tests via `partAt`.
    property bool ownContextMenu: true
    readonly property var parts: booking && booking.parts ? booking.parts : []
    visible: parts.length > 0
    spacing: 3

    /// The split part under `(x, y)` of `refItem`, or null.
    function partAt(refItem, x, y) {
        for (let i = 0; i < partsRepeater.count; ++i) {
            const it = partsRepeater.itemAt(i)
            if (it && it.visible && it.contains(it.mapFromItem(refItem, x, y))) return it.modelData
        }
        return null
    }

    property var menuPart: null
    Loader {
        id: ownMenuLoader
        active: list.ownContextMenu
        sourceComponent: AppMenu {
            LoanAssignMenu { booking: list.booking; part: list.menuPart }
        }
    }

    Repeater {
        id: partsRepeater
        model: list.parts
        Item {
            id: partRow
            required property var modelData
            readonly property bool named: partRow.modelData.category_id !== null && partRow.modelData.category_id !== undefined
            readonly property bool hasLoan: partRow.modelData.loan_account_id !== null && partRow.modelData.loan_account_id !== undefined && !!partRow.modelData.loan_account_name
            Layout.fillWidth: true
            implicitHeight: rowLayout.implicitHeight
            RowLayout {
                id: rowLayout
                anchors.fill: parent
                spacing: 6
                SFIcon {
                    symbol: partRow.named ? (partRow.modelData.category_symbol || "tag.fill") : "questionmark.folder"
                    size: 11
                    color: partRow.named ? Theme.readable(partRow.modelData.category_color_hex) : Theme.tertiary
                }
                Text {
                    text: partRow.named ? partRow.modelData.category_name : SidebarModel.uncategorizedLabel
                    font.pixelSize: Theme.callout + 1; color: Theme.text
                    elide: Text.ElideRight; Layout.minimumWidth: 0
                    Layout.fillWidth: true; Layout.maximumWidth: Math.ceil(implicitWidth)
                    Sensitive { categoryName: true; when: partRow.named }
                }
                Text {
                    visible: partRow.modelData.note !== ""
                    text: partRow.modelData.note
                    font.pixelSize: Theme.callout + 1; color: Theme.secondary
                    elide: Text.ElideRight; Layout.fillWidth: true; Layout.minimumWidth: 0
                    Sensitive {}
                }
                Rectangle {
                    visible: partRow.hasLoan
                    Layout.maximumWidth: Math.max(70, list.width * 0.45)
                    implicitWidth: loanBadgeRow.implicitWidth + 10
                    implicitHeight: loanBadgeRow.implicitHeight + 2
                    radius: height / 2
                    color: Theme.withAlpha(Theme.secondary, 0.12)
                    RowLayout {
                        id: loanBadgeRow
                        anchors.fill: parent
                        anchors.leftMargin: 5; anchors.rightMargin: 5
                        spacing: 3
                        SFIcon { symbol: "house"; size: 10; color: Theme.secondary }
                        Text {
                            text: partRow.modelData.loan_account_name || ""
                            font.pixelSize: Theme.caption; color: Theme.secondary
                            elide: Text.ElideRight; Layout.fillWidth: true; Layout.minimumWidth: 0
                            Sensitive {}
                        }
                    }
                }
                Item { visible: partRow.modelData.note === ""; Layout.fillWidth: true }
                Text {
                    Layout.alignment: Qt.AlignRight
                    text: list.booking ? Fmt.money(partRow.modelData.amount_cents, list.booking.currency) : ""
                    font.pixelSize: Theme.callout + 1; font.features: { "tnum": 1 }; color: Theme.secondary
                    Sensitive { amounts: true }
                }
            }
            MouseArea {
                anchors.fill: parent
                enabled: list.ownContextMenu && AppModel.partLoanAssignable(partRow.modelData, list.booking)
                acceptedButtons: Qt.RightButton
                onClicked: m => {
                    if (ownMenuLoader.item) {
                        list.menuPart = partRow.modelData
                        ownMenuLoader.item.popup(partRow, m.x, m.y)
                    }
                }
            }
        }
    }
}

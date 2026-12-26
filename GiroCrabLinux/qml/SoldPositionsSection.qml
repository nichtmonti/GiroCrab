import QtQuick
import QtQuick.Controls
import QtQuick.Layouts
import QtCore

// PositionHistorySheet.swift › SoldPositionsSection (#578): positions of a depot that are no
// longer held but have a value history, collapsed below the positions table; each opens its
// history. Open or closed is remembered (`@AppStorage("depotSoldPositionsExpanded")`, QSettings `[holdings]`).
ColumnLayout {
    id: sec
    /// ValuePosition list (`depot_value_positions`, held = false), the latest sale first; with
    /// `depot` (its depot's name) where the list spans several depots (Vermögen › Wertpapiere).
    property var positions: []
    signal open(var position)
    Settings { id: store; category: "holdings"; property bool depotSoldPositionsExpanded: false }
    spacing: 0

    // DisclosureGroup label: „Verkaufte Positionen (3)“
    Item {
        id: disclosure
        Layout.fillWidth: true; Layout.leftMargin: 4; Layout.rightMargin: 4
        implicitHeight: head.implicitHeight + 8
        function toggle() { store.depotSoldPositionsExpanded = !store.depotSoldPositionsExpanded }
        // a DisclosureGroup on the Mac: Tab reaches it, Space / Return folds it
        activeFocusOnTab: true
        Keys.onSpacePressed: toggle()
        Keys.onReturnPressed: toggle()
        Keys.onEnterPressed: toggle()
        Rectangle { visible: disclosure.activeFocus; anchors.fill: parent; anchors.margins: -2
                    radius: 6; color: "transparent"; border.width: 2; border.color: Theme.accent }
        RowLayout {
            id: head
            anchors.verticalCenter: parent.verticalCenter
            spacing: 6
            SFIcon { symbol: "chevron.right"; size: 10; color: Theme.secondary; rotation: store.depotSoldPositionsExpanded ? 90 : 0
                     Behavior on rotation { NumberAnimation { duration: 200 } } }
            Text { text: qsTr("Verkaufte Positionen (%1)").arg(sec.positions.length); font.pixelSize: Theme.callout; font.weight: Font.DemiBold; color: Theme.text }
        }
        MouseArea { anchors.fill: parent; cursorShape: Qt.PointingHandCursor; onClicked: disclosure.toggle() }
        Accessible.role: Accessible.Button
        Accessible.name: qsTr("Verkaufte Positionen (%1)").arg(sec.positions.length)
        Accessible.description: store.depotSoldPositionsExpanded ? qsTr("Ausgeklappt") : qsTr("Eingeklappt")
        Accessible.onPressAction: toggle()
    }
    ColumnLayout {
        visible: store.depotSoldPositionsExpanded
        Layout.fillWidth: true; Layout.leftMargin: 4; Layout.rightMargin: 4; Layout.topMargin: 6
        spacing: 0
        Repeater {
            model: sec.positions
            ColumnLayout {
                id: row
                required property var modelData
                required property int index
                Layout.fillWidth: true
                spacing: 0
                Item {
                    id: rowItem
                    Layout.fillWidth: true
                    implicitHeight: line.implicitHeight + 12
                    activeFocusOnTab: true
                    Keys.onSpacePressed: sec.open(row.modelData)
                    Keys.onReturnPressed: sec.open(row.modelData)
                    Keys.onEnterPressed: sec.open(row.modelData)
                    Rectangle { visible: rowItem.activeFocus; anchors.fill: parent; anchors.margins: -2
                                radius: 6; color: "transparent"; border.width: 2; border.color: Theme.accent }
                    RowLayout {
                        id: line
                        anchors.left: parent.left; anchors.right: parent.right; anchors.verticalCenter: parent.verticalCenter
                        spacing: 10
                        Text { Layout.fillWidth: true; Layout.maximumWidth: implicitWidth
                               text: row.modelData.name !== "" ? row.modelData.name : row.modelData.position
                               elide: Text.ElideRight; font.pixelSize: Theme.callout; color: Theme.text
                               Sensitive { securityName: true } }
                        // SoldPosition.depot (#3096): named where the list spans several depots
                        Text { visible: !!row.modelData.depot; Layout.fillWidth: true; Layout.maximumWidth: implicitWidth
                               text: row.modelData.depot || ""; elide: Text.ElideRight; font.pixelSize: Theme.callout; color: Theme.tertiary
                               Sensitive {} }
                        Item { Layout.fillWidth: true }
                        // "verkauft 12.03.2025" after a closing 0, else "zuletzt 12.03.2025" (no longer reported)
                        Text { text: row.modelData.last_value_cents === 0 ? qsTr("verkauft %1").arg(Fmt.medium(row.modelData.last_date))
                                                                          : qsTr("zuletzt %1").arg(Fmt.medium(row.modelData.last_date))
                               font.pixelSize: Theme.callout; font.features: { "tnum": 1 }; color: Theme.secondary }
                        SFIcon { symbol: "chart.xyaxis.line"; size: 12; color: Theme.secondary }
                    }
                    MouseArea { id: rowArea; anchors.fill: parent; hoverEnabled: true; cursorShape: Qt.PointingHandCursor
                                onClicked: sec.open(row.modelData) }
                    ToolTip.visible: rowArea.containsMouse; ToolTip.delay: 600; ToolTip.text: qsTr("Wertverlauf anzeigen")
                    Accessible.role: Accessible.Button
                    Accessible.name: qsTr("Wertverlauf anzeigen")
                    Accessible.description: AppModel.masking(row.modelData.name !== "" ? row.modelData.name : row.modelData.position)
                    Accessible.onPressAction: sec.open(row.modelData)
                }
                Rectangle { visible: row.index < sec.positions.length - 1; Layout.fillWidth: true; implicitHeight: 1; color: Theme.border }
            }
        }
    }
}

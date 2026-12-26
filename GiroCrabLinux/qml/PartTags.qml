import QtQuick
import QtQuick.Layouts

// TagsUI.swift › PartTags (#2773): the tags of one part of a split booking in the inspector's
// „Tags“ card: the part (category and amount) above its chips and entry field.
ColumnLayout {
    id: pt
    property var booking: null
    property var part: null
    readonly property bool named: !!part && part.category_id !== null && part.category_id !== undefined
    readonly property var partTags: part && part.tags ? part.tags : []
    spacing: 6

    function focusField() { field.focusField() }
    // an edit typed here reads the booking and the list again, and each rebuilds this block: the
    // field keeps the focus until the new list is there (TagsModel.setPartTags ends the request)
    Component.onCompleted: {
        if (!part || TagsModel.pendingPartFocus !== part.uuid) return
        Qt.callLater(field.focusField)
    }

    Rectangle { Layout.fillWidth: true; height: 1; color: Theme.border }
    RowLayout {
        Layout.fillWidth: true
        spacing: 6
        Text {
            text: pt.named ? pt.part.category_name : SidebarModel.uncategorizedLabel
            font.pixelSize: Theme.callout + 1; font.weight: Font.DemiBold; color: Theme.text
            // as in SplitPartList: the name takes what it needs, the note the rest
            elide: Text.ElideRight; Layout.fillWidth: true; Layout.minimumWidth: 0
            Layout.maximumWidth: Math.ceil(implicitWidth)
            Sensitive { categoryName: true; when: pt.named }
        }
        // tells two parts of one category apart
        Text {
            visible: !!pt.part && pt.part.note !== ""
            text: pt.part ? pt.part.note : ""
            font.pixelSize: Theme.callout + 1; color: Theme.secondary
            elide: Text.ElideRight; Layout.fillWidth: true; Layout.minimumWidth: 0
            Sensitive {}
        }
        Item { visible: !pt.part || pt.part.note === ""; Layout.fillWidth: true }
        Text {
            text: pt.booking && pt.part ? Fmt.money(pt.part.amount_cents, pt.booking.currency) : ""
            font.pixelSize: Theme.callout + 1; font.features: { "tnum": 1 }; color: Theme.secondary
            Sensitive { amounts: true }
        }
    }
    Flow {
        id: chips
        visible: pt.partTags.length > 0
        Layout.fillWidth: true
        spacing: 6
        Repeater {
            model: pt.partTags
            TagChip {
                required property var modelData
                name: modelData.name
                colorHex: modelData.color_hex
                maxWidth: chips.width
                removable: true
                onRemoved: TagsModel.removePartTag(modelData.id, pt.booking, pt.part)
            }
        }
    }
    TagEntryField {
        id: field
        Layout.fillWidth: true
        carried: {
            const out = {}
            for (const t of pt.partTags) out[t.id] = true
            return out
        }
        onAdd: name => TagsModel.addPartTagNamed(name, pt.booking, pt.part)
    }
}

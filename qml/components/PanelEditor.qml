import QtQuick
import QtQuick.Controls
import QtQuick.Controls.Material

// What a panel shows, and how.
//
// The metric name is a field that can be typed into as well as picked from MetricPicker, and that
// is deliberate: the catalog is assembled by reading what EMO has stored rather than asked for
// (see EmoClient::fetchCatalog), so a metric quiet for long enough can be missing from it.
// Refusing to chart what the picker cannot offer would make the application useless for exactly
// the series somebody is investigating - the one that stopped.
Dialog {
    id: root
    modal: true
    anchors.centerIn: parent
    // Two panes: the form on the left at the width it has always had, and a preview of the panel
    // on the right. Never wider than the window it is centred in.
    //
    // Resizable from the right edge, the bottom edge and the corner. A size dragged out is kept
    // for as long as the application runs - the dialog is created once and reopened - so a preview
    // made big enough to read a legend stays that big for the next panel. Zero means "not resized":
    // the default width, and the height the contents ask for.
    property real userWidth: 0
    property real userHeight: 0
    readonly property real minimumWidth: 760
    readonly property real minimumHeight: 360
    readonly property real maximumWidth: (parent ? parent.width : 1180) - 40
    readonly property real maximumHeight: (parent ? parent.height : 800) - 40

    width: Math.min(root.userWidth > 0 ? root.userWidth : 1180, root.maximumWidth)
    padding: 24
    standardButtons: Dialog.NoButton

    // The catalog, as EmoClient answers it: [{name, labelKeys, labelValues}].
    property var catalog: []

    // The catalog the dimension pickers are actually built from, which is only ever replaced inside
    // adoptCatalog() below. An editable ComboBox clears its edit text when the *contents* of its
    // model change underneath it, and these models are derived from the catalog - which is refetched
    // every time this dialog opens, so an answer lands a moment after it is on screen. Left to
    // itself that wipes the split and the filter a panel was opened carrying, and the next Save
    // writes the blank fields back over them.
    property var catalogSnapshot: []

    function adoptCatalog() {
        // Captured, swapped, and put back: the swap is the only moment the models change, so it is
        // the only place the values have to be held on to. Reading them from the fields rather than
        // from stored properties keeps whatever was typed since the dialog opened.
        const split = groupByField.editText
        const filterKey = filterKeyField.editText
        const filterValue = filterValueField.editText
        // Its list is every metric name in the catalog, so it is wiped by the swap like the rest.
        const maximumMetric = maximumMetricBox.editText

        root.catalogSnapshot = root.catalog

        groupByField.editText = split
        filterKeyField.editText = filterKey
        filterValueField.editText = filterValue
        maximumMetricBox.editText = maximumMetric
    }

    // The panel being edited, or an empty map for a new one.
    property var panel: ({})
    property bool isNew: false

    // The grid's own limits, passed in rather than repeated: the width of a panel is bounded by the
    // column count, which the grid refuses to let a panel cross, while the height shown here is
    // only how tall a panel can be and still fit the window - the wall scrolls, so taller is
    // allowed, just not visible at once.
    property int gridColumns: 24
    property int visibleRows: 12
    property int minimumSpan: 2
    // Which dimension of the panel's label map the one filter row is showing, so that saving
    // replaces that one rather than the whole map. Empty when the panel had no filter.
    property string loadedFilterKey: ""

    // Not "accepted": Dialog has a signal of that name already, and a second one is an
    // invalid override rather than an addition.
    signal panelSaved(var panel)

    // ── Keyboard: Return saves, Escape cancels ───────────────────────────────────────────
    //
    // Shortcuts on the dialog rather than key handlers on its fields: an event a field takes for
    // itself never reaches a handler above it, and which ones do that - an editable ComboBox, a
    // SpinBox being typed into - is not something to depend on across a form this long.
    //
    // Both stand down while one of the dialog's own lists or the metric picker is open, so that
    // Escape closes the list and Return picks from it, as they would anywhere else.
    readonly property bool childPopupOpen: metricPicker.visible
            || [typeBox, unitBox, groupByField, filterKeyField, filterValueField, matchBox, combineBox,
                reduceBox, maximumMetricBox, pointsBox, fillBox, yMaxModeBox, yMinModeBox].some(box => box.popup.visible)

    // A fixed axis maximum that can be used: a number, and above nothing that would leave the axis
    // upside down. "Fixed" with nothing usable typed saves as Auto, and the label turns red to say so.
    readonly property bool yMaxValid: yMaxField.text.length > 0 && yMaxField.acceptableInput
                                      && isFinite(Number(yMaxField.text))
    readonly property bool yMinValid: yMinField.text.length > 0 && yMinField.acceptableInput
                                      && isFinite(Number(yMinField.text))
    // Both ends fixed, the wrong way round: an axis with nowhere to draw. Refused at Save rather
    // than quietly saved as Auto, since neither number alone is the mistake.
    readonly property bool yRangeInverted: typeBox.currentText === "line"
                                           && yMinModeBox.currentIndex === 1 && root.yMinValid
                                           && yMaxModeBox.currentIndex === 1 && root.yMaxValid
                                           && Number(yMinField.text) >= Number(yMaxField.text)

    // The one way the form is saved, by the button and by the keyboard alike. Guarded on `opened`
    // so a second Return during the closing transition cannot save the panel twice.
    function save() {
        if (!root.opened || !saveButton.enabled) return
        root.panelSaved(root.formPanel())
        root.close()
    }

    Shortcut {
        sequences: ["Return", "Enter"]
        // Not in the description, where Return is a new line - Ctrl+Return saves from there.
        enabled: root.opened && !root.childPopupOpen && !descriptionField.activeFocus
        onActivated: root.save()
    }
    Shortcut {
        sequences: ["Ctrl+Return", "Ctrl+Enter"]
        enabled: root.opened && !root.childPopupOpen
        onActivated: root.save()
    }
    Shortcut {
        sequence: "Escape"
        enabled: root.opened && !root.childPopupOpen
        // Nothing is written: the form is read only when saving, and the next open refills it.
        onActivated: root.close()
    }

    // Asked of Main, which owns the time range and the fetch, under a request id of the editor's
    // own; the answer comes back through previewData. The id changes with every request so that a
    // slow answer to an earlier form cannot land on top of the one for the current form.
    signal previewRequested(var panel, string requestId)

    // The dimensions of the metric in the field, asked for whenever it settles on a new name: the
    // catalog alone can miss a label that was added minutes ago. Answers arrive as a new catalog.
    signal labelsWanted(string metricName)
    Timer {
        id: labelsTimer
        interval: 500
        onTriggered: if (root.visible && metricField.text.length > 0) root.labelsWanted(metricField.text)
    }
    Connections {
        target: metricField
        function onTextChanged() { labelsTimer.restart() }
    }
    property string previewRequestId: ""
    property int previewSequence: 0
    property var previewData: ({})
    readonly property string previewPrefix: "__preview__#"

    // The panel exactly as Save would write it, from the form as it stands. The preview draws
    // this, so that a change of type, unit or decimals shows without anything being fetched.
    function formPanel() {
        const edited = JSON.parse(JSON.stringify(root.panel))
        edited.title = titleField.text.length > 0 ? titleField.text : metricField.text
        edited.description = descriptionField.text
        edited.type = typeBox.currentText
        edited.metric = metricField.text
        edited.groupBy = groupByField.editText
        edited.groupByPattern = groupByField.editText.length > 0 ? groupByPatternField.text : ""
        edited.unit = unitBox.currentText
        edited.decimals = decimalsBox.value
        // Written whatever the type is, so that a panel switched to a line and back
        // finds the figure it was showing still chosen.
        edited.reduce = reduceBox.currentText
        edited.combine = combineBox.currentText
        // Kept whatever the type, like reduce; only a gauge reads it.
        edited.maximumMetric = maximumMetricBox.editText
        edited.w = widthBox.value
        edited.h = heightBox.value
        // A new panel is placed by Main in the first free space, so only an existing one is moved.
        if (!root.isNew) {
            edited.x = columnBox.value
            edited.y = rowBox.value
        }
        // Line drawing, kept whatever the type like reduce, so a switch to bar and back finds them.
        edited.lineWidth = lineWidthBox.value
        edited.points = pointsBox.currentText
        edited.pointSize = pointSizeBox.value
        edited.fill = fillBox.currentText
        // Present only when fixed: a panel without it is one on the automatic scale, the same as
        // every panel saved before there was a choice.
        if (yMaxModeBox.currentIndex === 1 && root.yMaxValid) edited.yMax = Number(yMaxField.text)
        else delete edited.yMax
        if (yMinModeBox.currentIndex === 1 && root.yMinValid) edited.yMin = Number(yMinField.text)
        else delete edited.yMin
        // Built from what the panel already had rather than from the form alone: this
        // dialog edits one dimension, and a dashboard hand-written to filter on two
        // should not lose the second one by being opened here. The row's own dimension
        // is dropped first, so clearing the form clears the filter.
        //
        // The same for the pattern map, and the row goes into whichever of the two its
        // match mode says - never both, or the exact filter would undo the pattern.
        const labels = ({})
        const patterns = ({})
        const existingLabels = root.panel.labels || ({})
        const existingPatterns = root.panel.labelPatterns || ({})
        const rowKey = filterKeyField.editText
        for (const key of Object.keys(existingLabels)) {
            if (key !== root.loadedFilterKey && key !== rowKey) labels[key] = existingLabels[key]
        }
        for (const key of Object.keys(existingPatterns)) {
            if (key !== root.loadedFilterKey && key !== rowKey) patterns[key] = existingPatterns[key]
        }
        if (rowKey.length > 0 && filterValueField.editText.length > 0) {
            if (matchBox.currentIndex === 1) patterns[rowKey] = filterValueField.editText
            else labels[rowKey] = filterValueField.editText
        }
        edited.labels = labels
        edited.labelPatterns = patterns
        return edited
    }

    // Re-evaluated whenever any field it reads changes, which is how the preview follows the form.
    readonly property var draft: root.formPanel()

    // Only what changes the answer EMO gives: a new title or unit is drawn from the draft, not
    // fetched again.
    readonly property string fetchKey: JSON.stringify([root.draft.metric, root.draft.labels,
                                                       root.draft.labelPatterns, root.draft.groupBy,
                                                       root.draft.groupByPattern, root.draft.combine,
                                                       root.draft.type, root.draft.maximumMetric])

    function runPreview() {
        if (!root.visible || root.draft.metric.length === 0) return
        root.previewSequence++
        root.previewRequestId = root.previewPrefix + root.previewSequence
        root.previewData = Object.assign({}, root.previewData, {loading: true, error: "", warning: ""})
        root.previewRequested(root.draft, root.previewRequestId)
    }

    // Called by Main with each piece of an answer; anything for an earlier request is dropped.
    function applyPreview(requestId, state) {
        if (requestId !== root.previewRequestId) return
        root.previewData = Object.assign({}, root.previewData, state)
    }

    // Typing a pattern is a keystroke at a time, and each half-typed one is a request: this waits
    // for a pause rather than fetching on every character.
    onFetchKeyChanged: previewTimer.restart()
    Timer {
        id: previewTimer
        interval: 700
        onTriggered: root.runPreview()
    }

    readonly property var currentMetric: {
        for (const metric of root.catalogSnapshot) {
            if (metric.name === metricField.text) return metric
        }
        return null
    }

    function openFor(existing, creating) {
        // Before any field is filled in, so the models are settled by the time they are.
        root.catalogSnapshot = root.catalog
        root.panel = existing ? JSON.parse(JSON.stringify(existing)) : ({})
        root.isNew = creating === true
        titleField.text = root.panel.title || ""
        descriptionField.text = root.panel.description || ""
        metricField.text = root.panel.metric || ""
        typeBox.currentIndex = Math.max(0, typeBox.model.indexOf(root.panel.type || "line"))
        unitBox.currentIndex = Math.max(0, unitBox.model.indexOf(root.panel.unit || ""))
        reduceBox.currentIndex = Math.max(0, reduceBox.model.indexOf(root.panel.reduce || "latest"))
        combineBox.currentIndex = Math.max(0, combineBox.model.indexOf(root.panel.combine || "none"))
        decimalsBox.value = root.panel.decimals || 0
        // The defaults a new panel is created at, which Main.addPanel used to apply on its own.
        widthBox.value = root.panel.w || 8
        heightBox.value = root.panel.h || 6
        columnBox.value = root.panel.x || 0
        rowBox.value = root.panel.y || 0
        // What a line chart drew before these could be chosen - see LineChart.
        lineWidthBox.value = root.panel.lineWidth > 0 ? root.panel.lineWidth : 2
        pointsBox.currentIndex = Math.max(0, pointsBox.model.indexOf(root.panel.points || "last"))
        pointSizeBox.value = root.panel.pointSize > 0 ? root.panel.pointSize : 3
        fillBox.currentIndex = Math.max(0, fillBox.model.indexOf(root.panel.fill || "auto"))
        const fixedTop = typeof root.panel.yMax === "number" && isFinite(root.panel.yMax)
        yMaxModeBox.currentIndex = fixedTop ? 1 : 0
        yMaxField.text = fixedTop ? String(root.panel.yMax) : ""
        const fixedBottom = typeof root.panel.yMin === "number" && isFinite(root.panel.yMin)
        yMinModeBox.currentIndex = fixedBottom ? 1 : 0
        yMinField.text = fixedBottom ? String(root.panel.yMin) : ""
        // Every panel opens on what it reads, the tab most edits are for.
        tabBar.currentIndex = 0
        groupByField.editText = root.panel.groupBy || ""
        groupByPatternField.text = root.panel.groupByPattern || ""
        maximumMetricBox.editText = root.panel.maximumMetric || ""

        // The filter the panel already carries, put back into the form. It used to be cleared here
        // whatever the panel held, which made the filter look like it had not been saved - and then
        // made that true, because the next save wrote this empty form back over it.
        //
        // One pair, out of a map that can hold several: the form has one row, so the first pair is
        // the one it shows and the key it loaded is remembered for the save below.
        //
        // A pattern filter is shown in preference to an exact one: it is the newer of the two, and
        // the one somebody reaching for this dialog on a renamed queue came to change.
        const labels = root.panel.labels || ({})
        const patterns = root.panel.labelPatterns || ({})
        const patternKeys = Object.keys(patterns)
        const filterKeys = Object.keys(labels)
        const byPattern = patternKeys.length > 0
        root.loadedFilterKey = byPattern ? patternKeys[0] : (filterKeys.length > 0 ? filterKeys[0] : "")
        filterKeyField.editText = root.loadedFilterKey
        filterValueField.editText = root.loadedFilterKey.length > 0
                                    ? (byPattern ? patterns[root.loadedFilterKey] : labels[root.loadedFilterKey]) : ""
        matchBox.currentIndex = byPattern ? 1 : 0

        root.previewData = ({})
        root.open()
        if (metricField.text.length > 0) root.labelsWanted(metricField.text)
        root.runPreview()
    }

    // A refetch answers a moment after this dialog is on screen, and twice - once per tier EMO is
    // asked for. Every one of those goes through adoptCatalog().
    Connections {
        target: root
        function onCatalogChanged() { root.adoptCatalog() }
    }

    // The grips live in the background because it is the one item that spans the whole dialog,
    // padding included: they sit in the 24px margin, outside every field, so they cannot swallow a
    // click meant for the form or the preview.
    background: Rectangle {
        radius: 14
        color: Theme.panel
        border.color: Theme.border
        border.width: 1

        component ResizeGrip: MouseArea {
            // Which way this grip resizes.
            property bool horizontal: false
            property bool vertical: false

            property point pressedAt
            property real startWidth
            property real startHeight

            hoverEnabled: true
            preventStealing: true
            cursorShape: horizontal && vertical ? Qt.SizeFDiagCursor
                         : (horizontal ? Qt.SizeHorCursor : Qt.SizeVerCursor)

            // In scene coordinates rather than this item's own: the grip moves as the dialog grows,
            // and a delta measured against something that moves with the pointer is no delta.
            onPressed: (mouse) => {
                pressedAt = mapToItem(null, mouse.x, mouse.y)
                startWidth = root.width
                startHeight = root.height
            }
            // Doubled because the dialog is centred: it grows on both sides at once, and only
            // twice the pointer's travel keeps the edge under the pointer.
            onPositionChanged: (mouse) => {
                if (!pressed) return
                const now = mapToItem(null, mouse.x, mouse.y)
                if (horizontal) {
                    root.userWidth = Math.max(root.minimumWidth,
                                              Math.min(root.maximumWidth, startWidth + 2 * (now.x - pressedAt.x)))
                }
                if (vertical) {
                    root.userHeight = Math.max(root.minimumHeight,
                                               Math.min(root.maximumHeight, startHeight + 2 * (now.y - pressedAt.y)))
                }
            }
            // Back to the size the dialog picks for itself.
            onDoubleClicked: {
                if (horizontal) root.userWidth = 0
                if (vertical) root.userHeight = 0
            }
        }

        ResizeGrip {
            horizontal: true
            anchors.right: parent.right
            anchors.top: parent.top
            anchors.bottom: parent.bottom
            anchors.topMargin: 14
            anchors.bottomMargin: 20
            width: 10
        }

        ResizeGrip {
            vertical: true
            anchors.left: parent.left
            anchors.right: parent.right
            anchors.bottom: parent.bottom
            anchors.leftMargin: 14
            anchors.rightMargin: 20
            height: 10
        }

        ResizeGrip {
            horizontal: true
            vertical: true
            anchors.right: parent.right
            anchors.bottom: parent.bottom
            width: 20
            height: 20

            // The corner's mark, so there is something to see that the dialog resizes at all.
            Canvas {
                anchors.fill: parent
                anchors.margins: 5
                opacity: parent.containsMouse || parent.pressed ? 1 : 0.5
                onPaint: {
                    const ctx = getContext("2d")
                    ctx.reset()
                    ctx.strokeStyle = Theme.textFaint
                    ctx.lineWidth = 1
                    for (const offset of [0, 4]) {
                        ctx.beginPath()
                        ctx.moveTo(width, offset)
                        ctx.lineTo(offset, height)
                        ctx.stroke()
                    }
                }
            }
        }
    }

    // Parented to the window's overlay rather than to this dialog, so it is centred on and sized
    // against the window: the picker is deliberately wider than the editor that opens it.
    MetricPicker {
        id: metricPicker
        parent: Overlay.overlay
        // One picker for both metric fields; which one it was opened for decides where the
        // choice goes.
        property bool forMaximum: false
        onMetricChosen: (name) => {
            if (forMaximum) maximumMetricBox.editText = name
            else metricField.text = name
        }
    }

    // Never taller than the window it is centred in. The form is long - a metric, eight settings,
    // a filter and a description - and on a laptop screen the bottom of a dialog sized to its
    // contents is the row with Save on it, which is the one row that has to be reachable.
    height: Math.min(root.userHeight > 0 ? root.userHeight : implicitHeight, root.maximumHeight)

    // A ScrollView only because of that clamp: at full height it has nothing to scroll and behaves
    // exactly as the plain Column did.
    contentItem: Item {
        // The preview has no height of its own to offer - it fills what the form leaves - so it
        // claims a floor here instead, for a form short enough to leave it cramped.
        //
        // The tallest tab rather than the open one, so the dialog does not change size as the
        // tabs are switched; an invisible Column still lays its children out, so all three know.
        implicitHeight: formHeading.height + 10 + tabBar.height + 14
                        + Math.max(valuesTab.implicitHeight, positionTab.implicitHeight,
                                   graphicsTab.implicitHeight, 460)
                        + footer.height + 16

    // The heading and the tabs stay put above the scrolling form: the tabs are how one gets
    // around it, and a tab bar scrolled out of sight is no way to.
    Text {
        id: formHeading
        anchors.left: parent.left
        anchors.top: parent.top
        text: root.isNew ? "Add panel" : "Edit panel"
        color: Theme.text
        font.pixelSize: 16
        font.bold: true
    }

    TabBar {
        id: tabBar
        anchors.left: parent.left
        anchors.top: formHeading.bottom
        anchors.topMargin: 10
        width: formScroll.width
        Material.theme: Material.Dark
        Material.accent: Theme.accent
        background: null

        TabButton { text: "Values" }
        TabButton { text: "Size/Position" }
        TabButton { text: "Graphics" }
    }

    ScrollView {
        id: formScroll
        anchors.left: parent.left
        anchors.top: tabBar.bottom
        anchors.topMargin: 14
        anchors.bottom: footer.top
        anchors.bottomMargin: 16
        width: 512
        clip: true
        contentWidth: availableWidth

        Column {
        width: formScroll.availableWidth
        spacing: 14

        Column {
            id: valuesTab
            width: parent.width
            spacing: 14
            visible: tabBar.currentIndex === 0

            // ── Values: what is read, and which of it. ─────────────────────────────────
            Column {
                width: parent.width
                spacing: 3

                Text { text: "Metric"; color: Theme.textFaint; font.pixelSize: 10 }

                Row {
                    width: parent.width
                    spacing: 8

                    TextField {
                        id: metricField
                        width: parent.width - browseButton.width - 8
                        // No placeholder, unlike the other fields: Material floats one up onto the
                        // border as soon as there is text, and this field almost always has some -
                        // which would print a second label directly under the one above.
                        Material.theme: Material.Dark
                        Material.accent: Theme.accent
                        // Typed as well as picked, deliberately - see the note at the top of the file.
                        // The picker is the comfortable way in, not the only one.
                        ToolTip.visible: hovered && metricField.text.length > 0
                        ToolTip.text: metricField.text
                        ToolTip.delay: 600
                    }

                    Button {
                        id: browseButton
                        text: "Browse…"
                        anchors.verticalCenter: parent.verticalCenter
                        Material.theme: Material.Dark
                        Material.accent: Theme.accent
                        onClicked: {
                            metricPicker.forMaximum = false
                            metricPicker.openFor(metricField.text, root.catalog)
                        }
                    }
                }
            }

                Column {
                    width: parent.width
                    spacing: 3
                    Text { text: "Title"; color: Theme.textFaint; font.pixelSize: 10 }
                    TextField {
                        id: titleField
                        width: parent.width
                        placeholderText: "Shown in the panel header"
                        Material.theme: Material.Dark
                        Material.accent: Theme.accent
                    }
                }

            Grid {
                width: parent.width
                columns: 2
                columnSpacing: 14
                rowSpacing: 10

                Column {
                    width: (parent.width - 14) / 2
                    spacing: 3
                    Text { text: "Filter dimension"; color: Theme.textFaint; font.pixelSize: 10 }
                    ComboBox {
                        id: filterKeyField
                        width: parent.width
                        editable: true
                        model: {
                            const keys = [""]
                            if (root.currentMetric) {
                                for (const key of root.currentMetric.labelKeys) keys.push(key)
                            }
                            return keys
                        }
                        Material.theme: Material.Dark
                        Material.accent: Theme.accent
                    }
                }

                Column {
                    width: (parent.width - 14) / 2
                    spacing: 3
                    Text { text: matchBox.currentIndex === 1 ? "matches (regex)" : "equals"; color: Theme.textFaint; font.pixelSize: 10 }
                    ComboBox {
                        id: filterValueField
                        width: parent.width
                        editable: true
                        model: {
                            if (!root.currentMetric || !filterKeyField.editText) return [""]
                            const values = root.currentMetric.labelValues[filterKeyField.editText]
                            return values ? [""].concat(values) : [""]
                        }
                        Material.theme: Material.Dark
                        Material.accent: Theme.accent

                        // The whole value on hover: an ERN is longer than half a dialog, and the field
                        // can only show one end of it at a time.
                        ToolTip.visible: hovered && !popup.visible && editText.length > 0
                        ToolTip.text: editText
                        ToolTip.delay: 600

                        // Values here are ERNs, which share a long prefix and differ only at the end -
                        // cut to the width of this field every row read "ern:eqs:eu-central-1:00000…".
                        // The list is as wide as the dialog instead, and what still does not fit is
                        // cut from the middle, so both the service and the queue name stay readable.
                        delegate: ItemDelegate {
                            id: valueRow
                            required property var modelData
                            required property int index
                            width: ListView.view ? ListView.view.width : implicitWidth
                            highlighted: filterValueField.highlightedIndex === index
                            hoverEnabled: true
                            Material.theme: Material.Dark
                            contentItem: Text {
                                text: valueRow.modelData === "" ? "(any value)" : valueRow.modelData
                                color: valueRow.modelData === "" ? Theme.textFaint : Theme.text
                                font.pixelSize: 13
                                elide: Text.ElideMiddle
                                verticalAlignment: Text.AlignVCenter
                            }
                            ToolTip.visible: hovered && valueRow.modelData !== ""
                                             && contentItem.truncated
                            ToolTip.text: valueRow.modelData
                            ToolTip.delay: 400
                        }

                        // Placed when it opens rather than bound, because where the field sits inside
                        // the dialog is only known once both are laid out: left edge on the dialog's
                        // content, as wide as both panes.
                        Connections {
                            target: filterValueField.popup
                            function onAboutToShow() {
                                const popup = filterValueField.popup
                                popup.width = root.availableWidth
                                popup.x = -filterValueField.mapToItem(root.contentItem, 0, 0).x
                            }
                        }
                    }
                }

                // Exact or by pattern. A pattern is for values that are renamed under the same thing -
                // an internal queue gets a new ERN - and a plain word in it already means "contains".
                Column {
                    width: (parent.width - 14) / 2
                    spacing: 3
                    Text { text: "Filter match"; color: Theme.textFaint; font.pixelSize: 10 }
                    ComboBox {
                        id: matchBox
                        width: parent.width
                        model: ["equals", "matches (regex)"]
                        Material.theme: Material.Dark
                        Material.accent: Theme.accent
                    }
                }

                // What to do when several rows land on the same point of the same line - two instances
                // of one application, or a dimension the split did not name. "none" draws them joined
                // and the panel says so; "average" is the one to reach for across instances.
                Column {
                    width: (parent.width - 14) / 2
                    spacing: 3
                    Text { text: "Rows on one point"; color: Theme.textFaint; font.pixelSize: 10 }
                    ComboBox {
                        id: combineBox
                        width: parent.width
                        model: ["none", "average", "sum", "max", "min"]
                        ToolTip.visible: hovered
                        ToolTip.delay: 600
                        ToolTip.text: "Averaging only means \"across instances\" if the instances carry a "
                                      + "dimension that tells them apart."
                        Material.theme: Material.Dark
                        Material.accent: Theme.accent
                    }
                }

                Column {
                    width: (parent.width - 14) / 2
                    spacing: 3
                    Text {
                        text: "Split by dimension"
                        color: Theme.textFaint
                        font.pixelSize: 10
                    }
                    ComboBox {
                        id: groupByField
                        width: parent.width
                        editable: true
                        // The dimensions this metric has actually been seen with, which is the only
                        // place they exist: EMO stores a label map per row and declares nothing.
                        model: {
                            const keys = [""]
                            if (root.currentMetric) {
                                for (const key of root.currentMetric.labelKeys) keys.push(key)
                            }
                            return keys
                        }
                        Material.theme: Material.Dark
                        Material.accent: Theme.accent
                    }
                }

                // The part of the split value a line is named by. Every value that reduces to the same
                // name is one line, so a queue keeps its line when its ERN changes.
                Column {
                    width: (parent.width - 14) / 2
                    spacing: 3
                    Text { text: "Split value pattern"; color: Theme.textFaint; font.pixelSize: 10 }
                    TextField {
                        id: groupByPatternField
                        width: parent.width
                        placeholderText: "Regex, (group) names the line"
                        enabled: groupByField.editText.length > 0
                        Material.theme: Material.Dark
                        Material.accent: Theme.accent
                        ToolTip.visible: hovered
                        ToolTip.delay: 600
                        ToolTip.text: "The first capture group names the line, or the whole match if there is "
                                      + "none. Values it does not match keep their full name. "
                                      + "Set \"Rows on one point\" to sum or average for where two values meet."
                    }
                }

                // Shown for the two types that reduce a range to one figure; never beside the gauge's
                // maximum below, so the two share the last row and the pairs above do not move.
                Column {
                    width: (parent.width - 14) / 2
                    spacing: 3
                    visible: typeBox.currentText === "stat" || typeBox.currentText === "bar"
                    Text { text: "Value over range"; color: Theme.textFaint; font.pixelSize: 10 }
                    ComboBox {
                        id: reduceBox
                        width: parent.width
                        // The stored words rather than prettier ones: they are what a dashboard file
                        // carries and what BarChart already reads, and one vocabulary across the two
                        // panel types is worth more than one nicer label. "total" is the sum of every
                        // value in the window.
                        model: ["latest", "max", "total"]
                        Material.theme: Material.Dark
                        Material.accent: Theme.accent
                    }
                }

                // A gauge's ceiling as a series rather than a number, for a ceiling that moves - a
                // pool's module-max-instances against its module-instances. Read with the panel's own
                // filter and split, so it is the same module's.
                Column {
                    width: (parent.width - 14) / 2
                    spacing: 3
                    visible: typeBox.currentText === "gauge"
                    Text { text: "Maximum from metric (optional)"; color: Theme.textFaint; font.pixelSize: 10 }
                    Row {
                        width: parent.width
                        spacing: 8

                        ComboBox {
                            id: maximumMetricBox
                            width: parent.width - maximumBrowseButton.width - 8
                            editable: true
                            // Empty first, which is how the setting is taken away again.
                            model: [""].concat(root.catalogSnapshot.map(metric => metric.name))
                            Material.theme: Material.Dark
                            Material.accent: Theme.accent
                            ToolTip.visible: hovered
                            ToolTip.text: "The gauge's maximum is this metric's latest value, under the same filter - "
                                          + "e.g. module-max-instances for module-instances. Empty for a fixed scale."
                            ToolTip.delay: 600
                        }

                        // The same picker the panel's own metric is chosen with: a flat list of every
                        // name is no way to find the one beside the metric already picked.
                        Button {
                            id: maximumBrowseButton
                            text: "Browse…"
                            anchors.verticalCenter: parent.verticalCenter
                            Material.theme: Material.Dark
                            Material.accent: Theme.accent
                            onClicked: {
                                metricPicker.forMaximum = true
                                metricPicker.openFor(maximumMetricBox.editText || metricField.text, root.catalog)
                            }
                        }
                    }
                }
            }

            // Across the whole dialog for the same reason the metric is: it is prose, and prose in half
            // a dialog is two words a line. What goes here is what the panel cannot say for itself -
            // where the number comes from, what counts as normal, what to do when it is not.
            Column {
                width: parent.width
                spacing: 3

                Text { text: "Description"; color: Theme.textFaint; font.pixelSize: 10 }

                // A TextArea rather than a TextField: a sentence or three, and a field that scrolls
                // sideways to show the end of one line hides the rest of what somebody wrote.
                Rectangle {
                    width: parent.width
                    height: 64
                    radius: 6
                    color: Theme.background
                    border.color: descriptionField.activeFocus ? Theme.accent : Theme.border
                    border.width: 1

                    ScrollView {
                        anchors.fill: parent
                        anchors.margins: 1
                        clip: true

                        TextArea {
                            id: descriptionField
                            placeholderText: "What this panel shows, and what to make of it"
                            color: Theme.text
                            font.pixelSize: 12
                            wrapMode: TextEdit.Wrap
                            selectByMouse: true
                            Material.theme: Material.Dark
                            Material.accent: Theme.accent
                            // Its own frame is drawn above; Material would otherwise put a second
                            // underline inside this one.
                            background: null
                        }
                    }
                }

                Text {
                    width: parent.width
                    wrapMode: Text.WordWrap
                    color: Theme.textFaint
                    font.pixelSize: 10
                    text: "Shown on the panel behind an ⓘ in its header - hover it to read, click to keep it open. "
                          + "Panels with nothing to say carry no mark."
                }
            }

            // Why the two dimension pickers are empty, when they are. Without this the answer looks
            // like a broken dialog rather than what it is: EMO stores a label map per row and declares
            // nothing, so a dimension exists here only once something has pushed the metric carrying
            // it - and a metric that stopped being written before its application started tagging has
            // none at all.
            Text {
                width: parent.width
                wrapMode: Text.WordWrap
                color: Theme.warn
                font.pixelSize: 10
                visible: metricField.text.length > 0
                         && (!root.currentMetric || root.currentMetric.labelKeys.length === 0)
                text: root.currentMetric
                      ? "No dimensions have been recorded for this metric, so there is nothing to split "
                        + "or filter by. One appears here as soon as the metric is pushed carrying it."
                      : "This metric is not in the catalog, so its dimensions are unknown. A name can "
                        + "still be typed into either field above."
            }

            Text {
                width: parent.width
                wrapMode: Text.WordWrap
                color: Theme.textFaint
                font.pixelSize: 10
                text: "A filter narrows to one dimension value, or to every value a pattern matches; splitting "
                      + "draws a line per value of a dimension. Leave both empty to chart everything stored "
                      + "under the metric as one series."
            }
        }

        Column {
            id: positionTab
            width: parent.width
            spacing: 14
            visible: tabBar.currentIndex === 1

            // ── Size and position, in grid units. ──────────────────────────────────────
            Grid {
                width: parent.width
                columns: 2
                columnSpacing: 14
                rowSpacing: 10

                // Size in grid units, with the most the wall will take beside each. Width really is
                // bounded - a panel cannot cross the last column - while the height is advisory: the
                // wall scrolls, so a taller panel is allowed and simply does not fit the window.
                Column {
                    width: (parent.width - 14) / 2
                    spacing: 3
                    Text {
                        text: "Width · max " + root.gridColumns
                        color: Theme.textFaint
                        font.pixelSize: 10
                    }
                    SpinBox {
                        id: widthBox
                        width: parent.width
                        from: root.minimumSpan
                        to: root.gridColumns
                        Material.theme: Material.Dark
                        Material.accent: Theme.accent
                    }
                }

                Column {
                    width: (parent.width - 14) / 2
                    spacing: 3
                    Text {
                        text: "Height · " + root.visibleRows + " fills the window"
                        color: Theme.textFaint
                        font.pixelSize: 10
                    }
                    SpinBox {
                        id: heightBox
                        width: parent.width
                        from: root.minimumSpan
                        // Not capped at what fits: a wall people scroll is allowed a tall panel, and a
                        // spin box that refuses one would be inventing a rule the grid does not have.
                        to: 99
                        Material.theme: Material.Dark
                        Material.accent: Theme.accent
                    }
                }

                Column {
                    width: (parent.width - 14) / 2
                    spacing: 3
                    Text { text: "Column · 0 is the left edge, max " + Math.max(0, root.gridColumns - widthBox.value); color: Theme.textFaint; font.pixelSize: 10 }
                    SpinBox {
                        id: columnBox
                        width: parent.width
                        from: 0
                        // Never so far right that the panel would cross the last column.
                        to: Math.max(0, root.gridColumns - widthBox.value)
                        enabled: !root.isNew
                        Material.theme: Material.Dark
                        Material.accent: Theme.accent
                    }
                }

                Column {
                    width: (parent.width - 14) / 2
                    spacing: 3
                    Text { text: "Row · 0 is the top"; color: Theme.textFaint; font.pixelSize: 10 }
                    SpinBox {
                        id: rowBox
                        width: parent.width
                        from: 0
                        // The wall scrolls, so there is no last row to stop at.
                        to: 999
                        enabled: !root.isNew
                        Material.theme: Material.Dark
                        Material.accent: Theme.accent
                    }
                }
            }

            Text {
                width: parent.width
                wrapMode: Text.WordWrap
                color: Theme.textFaint
                font.pixelSize: 10
                text: root.isNew
                  ? "A new panel goes into the first free space big enough for it; move it here or on the wall once it is added."
                  : "A size or position that would overlap another panel is refused on save - the panel then keeps the place and "
                    + "size it had, and says so. Everything else is saved either way."
            }
        }

        Column {
            id: graphicsTab
            width: parent.width
            spacing: 14
            visible: tabBar.currentIndex === 2

            // ── Graphics: how it is drawn. ──────────────────────────────────────────────
            Grid {
                width: parent.width
                columns: 2
                columnSpacing: 14
                rowSpacing: 10

                Column {
                    width: (parent.width - 14) / 2
                    spacing: 3
                    Text { text: "Visualisation"; color: Theme.textFaint; font.pixelSize: 10 }
                    ComboBox {
                        id: typeBox
                        width: parent.width
                        model: ["line", "bar", "stat", "gauge", "status"]
                        Material.theme: Material.Dark
                        Material.accent: Theme.accent
                    }
                }

                Column {
                    width: (parent.width - 14) / 2
                    spacing: 3
                    Text { text: "Unit"; color: Theme.textFaint; font.pixelSize: 10 }
                    ComboBox {
                        id: unitBox
                        width: parent.width
                        model: MetricFormat.units
                        Material.theme: Material.Dark
                        Material.accent: Theme.accent
                    }
                }

                Column {
                    width: (parent.width - 14) / 2
                    spacing: 3
                    Text { text: "Decimals"; color: Theme.textFaint; font.pixelSize: 10 }
                    SpinBox {
                        id: decimalsBox
                        width: parent.width
                        from: 0
                        to: 4
                        Material.theme: Material.Dark
                        Material.accent: Theme.accent
                    }
                }

                // The bottom of the value axis, the same way - a line chart only: a bar always grows
                // from zero. Before the maximum, so that on a bar panel, where this is hidden,
                // Decimals and Scale max still share a row.
                Column {
                    width: (parent.width - 14) / 2
                    spacing: 3
                    visible: typeBox.currentText === "line"
                    Text {
                        text: "Y-axis min"
                        color: yMinModeBox.currentIndex === 1 && (!root.yMinValid || root.yRangeInverted)
                               ? Theme.bad : Theme.textFaint
                        font.pixelSize: 10
                    }
                    Row {
                        width: parent.width
                        spacing: 8

                        ComboBox {
                            id: yMinModeBox
                            width: (parent.width - 8) * 0.45
                            model: ["Auto", "Fixed"]
                            Material.theme: Material.Dark
                            Material.accent: Theme.accent
                            onActivated: if (currentIndex === 1) yMinField.forceActiveFocus()
                        }

                        TextField {
                            id: yMinField
                            width: (parent.width - 8) * 0.55
                            enabled: yMinModeBox.currentIndex === 1
                            placeholderText: enabled ? "e.g. 0" : "from data"
                            validator: DoubleValidator { locale: "C"; notation: DoubleValidator.StandardNotation }
                            inputMethodHints: Qt.ImhFormattedNumbersOnly
                            Material.theme: Material.Dark
                            Material.accent: Theme.accent
                            ToolTip.visible: hovered
                            ToolTip.delay: 600
                            ToolTip.text: "In the metric's own units, before the unit formats it - a ratio's 100% is 1, "
                                          + "bytes are bytes. Values below it run off the bottom of the chart."
                        }
                    }
                }

                // The top of the value axis: worked out from the data, as it always was, or held
                // at a number - so a panel that is mostly quiet is not redrawn at a new scale by
                // every spike, and two panels side by side can be read against one another.
                Column {
                    width: (parent.width - 14) / 2
                    spacing: 3
                    visible: typeBox.currentText === "line" || typeBox.currentText === "bar"
                    Text {
                        text: typeBox.currentText === "bar" ? "Scale max" : "Y-axis max"
                        color: yMaxModeBox.currentIndex === 1 && (!root.yMaxValid || root.yRangeInverted)
                               ? Theme.bad : Theme.textFaint
                        font.pixelSize: 10
                    }
                    Row {
                        width: parent.width
                        spacing: 8

                        ComboBox {
                            id: yMaxModeBox
                            width: (parent.width - 8) * 0.45
                            model: ["Auto", "Fixed"]
                            Material.theme: Material.Dark
                            Material.accent: Theme.accent
                            onActivated: if (currentIndex === 1) yMaxField.forceActiveFocus()
                        }

                        TextField {
                            id: yMaxField
                            width: (parent.width - 8) * 0.55
                            enabled: yMaxModeBox.currentIndex === 1
                            placeholderText: enabled ? "e.g. 100" : "from data"
                            // In the metric's own units, before the unit formats it: a ratio's
                            // 100% is 1, and bytes are bytes.
                            validator: DoubleValidator { locale: "C"; notation: DoubleValidator.StandardNotation }
                            inputMethodHints: Qt.ImhFormattedNumbersOnly
                            Material.theme: Material.Dark
                            Material.accent: Theme.accent
                            ToolTip.visible: hovered
                            ToolTip.delay: 600
                            ToolTip.text: "In the metric's own units, before the unit formats it - a ratio's 100% is 1, "
                                          + "bytes are bytes. Values above it run off the top of the chart."
                        }
                    }
                }
            }

            Column {
                width: parent.width
                spacing: 10
                visible: typeBox.currentText === "line"

                Text { text: "Line chart"; color: Theme.text; font.pixelSize: 12; font.bold: true }

                Grid {
                    width: parent.width
                    columns: 2
                    columnSpacing: 14
                    rowSpacing: 10

                    Column {
                        width: (parent.width - 14) / 2
                        spacing: 3
                        Text { text: "Line width"; color: Theme.textFaint; font.pixelSize: 10 }
                        SpinBox {
                            id: lineWidthBox
                            width: parent.width
                            from: 1
                            to: 8
                            Material.theme: Material.Dark
                            Material.accent: Theme.accent
                        }
                    }

                    Column {
                        width: (parent.width - 14) / 2
                        spacing: 3
                        Text { text: "Points"; color: Theme.textFaint; font.pixelSize: 10 }
                        ComboBox {
                            id: pointsBox
                            width: parent.width
                            // The stored words, as with reduce: "last" is the newest value of each series,
                            // which is what a line chart always marked.
                            model: ["none", "last", "all"]
                            Material.theme: Material.Dark
                            Material.accent: Theme.accent
                        }
                    }

                    Column {
                        width: (parent.width - 14) / 2
                        spacing: 3
                        Text { text: "Point size"; color: Theme.textFaint; font.pixelSize: 10 }
                        SpinBox {
                            id: pointSizeBox
                            width: parent.width
                            from: 1
                            to: 10
                            enabled: pointsBox.currentText !== "none"
                            Material.theme: Material.Dark
                            Material.accent: Theme.accent
                        }
                    }

                    Column {
                        width: (parent.width - 14) / 2
                        spacing: 3
                        Text { text: "Area fill"; color: Theme.textFaint; font.pixelSize: 10 }
                        ComboBox {
                            id: fillBox
                            width: parent.width
                            // "auto" fills under a lone line and leaves several unfilled, as before.
                            model: ["auto", "always", "never"]
                            Material.theme: Material.Dark
                            Material.accent: Theme.accent
                        }
                    }
                }
            }

            Text {
                width: parent.width
                wrapMode: Text.WordWrap
                color: Theme.textFaint
                font.pixelSize: 10
                visible: typeBox.currentText !== "line"
                text: "Drawing options for a " + typeBox.currentText + " panel are its unit and decimals above; the line options "
                  + "appear when the visualisation is a line."
            }
        }
        }
    }

    Rectangle {
        id: divider
        anchors.left: formScroll.right
        anchors.leftMargin: 20
        anchors.top: parent.top
        anchors.bottom: footer.top
        anchors.bottomMargin: 16
        width: 1
        color: Theme.border
    }

    // The panel as it will look, fetched for the dashboard's current range and redrawn as the
    // form changes - so a filter or a split pattern can be tried without saving it first.
    Column {
        id: previewPane
        anchors.left: divider.right
        anchors.leftMargin: 20
        anchors.right: parent.right
        anchors.top: parent.top
        anchors.bottom: footer.top
        anchors.bottomMargin: 16
        spacing: 10

        Item {
            id: previewHeader
            width: parent.width
            height: Math.max(previewTitle.height, refreshButton.height)

            Text {
                id: previewTitle
                anchors.left: parent.left
                anchors.verticalCenter: parent.verticalCenter
                text: "Preview"
                color: Theme.text
                font.pixelSize: 16
                font.bold: true
            }

            Text {
                anchors.left: previewTitle.right
                anchors.leftMargin: 12
                anchors.right: refreshButton.left
                anchors.rightMargin: 12
                anchors.verticalCenter: parent.verticalCenter
                elide: Text.ElideRight
                color: Theme.textFaint
                font.pixelSize: 10
                // What the answer was made of, which is what says why a chart starts where it does:
                // rows read and how far back they went, and - with a pattern filter - how many of
                // them it let through.
                text: {
                    const series = root.previewData.series || []
                    if (root.previewData.loading) return "Fetching…"
                    if (root.previewData.error) return ""
                    if (!root.previewData.series) return "Pick a metric to see it here"
                    let points = 0
                    for (const one of series) points += one.points.length
                    let words = series.length + " series, " + points + (points === 1 ? " point" : " points")
                    const stats = root.previewData.stats
                    if (stats) {
                        words += " · " + stats.rowsFetched + " rows read"
                        if (stats.pages > 1) words += " in " + stats.pages + " requests"
                        if (stats.rowsKept !== stats.rowsFetched) words += ", " + stats.rowsKept + " matched"
                        if (stats.oldest) {
                            const from = new Date(stats.oldest)
                            const sameDay = from.toDateString() === new Date().toDateString()
                            words += " · oldest " + Qt.formatDateTime(from, sameDay ? "hh:mm" : "dd/MM hh:mm")
                        }
                        if (stats.capped) words += " (stopped short)"
                    }
                    return words
                }
                ToolTip.visible: previewStatsArea.containsMouse && truncated
                ToolTip.text: text
                MouseArea {
                    id: previewStatsArea
                    anchors.fill: parent
                    hoverEnabled: true
                    acceptedButtons: Qt.NoButton
                }
            }

            Button {
                id: refreshButton
                anchors.right: parent.right
                anchors.verticalCenter: parent.verticalCenter
                text: "Refresh"
                flat: true
                enabled: metricField.text.length > 0
                Material.theme: Material.Dark
                Material.accent: Theme.accent
                onClicked: root.runPreview()
            }
        }

        PanelFrame {
            width: parent.width
            height: Math.max(200, previewPane.height - previewHeader.height - previewNote.height
                                  - 2 * previewPane.spacing)
            title: root.draft.title
            subtitle: root.draft.metric + (root.draft.groupBy ? " · by " + root.draft.groupBy : "")
            description: root.draft.description || ""
            loading: root.previewData.loading === true
            error: root.previewData.error || ""
            warning: root.previewData.warning || ""

            PanelBody {
                anchors.fill: parent
                panel: root.draft
                panelData: root.previewData
            }
        }

        // The legend is where a split pattern shows whether it worked: one name per queue means
        // it did, an ERN in full means a value the pattern did not match.
        Text {
            id: previewNote
            width: parent.width
            wrapMode: Text.WordWrap
            color: Theme.textFaint
            font.pixelSize: 10
            text: "Fetched for the dashboard's current time range, again whenever the metric, filter, "
                  + "split or \"Rows on one point\" changes. Nothing is saved until Save panel."
        }
    }

    // Cancel and Save, under both panes and outside the form's scroll: with the form taller than
    // the dialog they were the last row of it, and the one row that must always be on screen was
    // the one that scrolled away.
    Item {
        id: footer
        anchors.left: parent.left
        anchors.right: parent.right
        anchors.bottom: parent.bottom
        // As tall as the tallest thing in it. A Material button is 52px against the 36 this
        // row used to claim, so eight pixels of it hung outside the Column - invisible while
        // the dialog was sized to its contents, and unreachable once it can scroll.
        height: Math.max(36, saveButton.height)

        Text {
            anchors.left: parent.left
            anchors.verticalCenter: parent.verticalCenter
            text: "Cancel"
            color: cancelArea.containsMouse ? Theme.text : Theme.textMuted
            font.pixelSize: 12
            MouseArea {
                id: cancelArea
                anchors.fill: parent
                anchors.margins: -8
                hoverEnabled: true
                cursorShape: Qt.PointingHandCursor
                onClicked: root.close()
            }
        }

        Button {
            id: saveButton
            anchors.right: parent.right
            anchors.verticalCenter: parent.verticalCenter
            text: root.isNew ? "Add panel" : "Save panel"
            highlighted: true
            // Also refused for an upside-down axis, which Return obeys too - see save().
            enabled: metricField.text.length > 0 && !root.yRangeInverted
            Material.theme: Material.Dark
            Material.accent: Theme.accent
            onClicked: root.save()

            ToolTip.visible: hovered && root.yRangeInverted
            ToolTip.text: "Y-axis min must be below Y-axis max."
        }
    }
    }
}

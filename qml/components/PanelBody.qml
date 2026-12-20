import QtQuick

// What a panel draws inside its frame, by type: the one place that knows which component a "line",
// "bar", "stat", "gauge" or "status" panel is, and how a fetched answer is handed to it. Shared by
// the wall and by the editor's preview, so that what the preview shows is what the panel will.
Item {
    id: root

    // The panel's settings and its fetched state - {series, latest, minimum, maximum, total,
    // windowFrom, windowTo, limit} - as Main keeps them. `limit` is the latest value of a gauge's
    // maximumMetric, when it has one.
    property var panel: ({})
    property var panelData: ({})

    Loader {
        anchors.fill: parent
        sourceComponent: {
            switch (root.panel.type) {
            case "stat": return statComponent
            case "gauge": return gaugeComponent
            case "bar": return barComponent
            case "status": return statusComponent
            default: return lineComponent
            }
        }
    }

    Component {
        id: lineComponent
        LineChart {
            // The chart takes {name, color, points}; the colour is assigned here so that
            // the legend, the bars and the sparklines all draw the same series the same.
            series: {
                const source = root.panelData.series || []
                const out = []
                for (let i = 0; i < source.length; ++i) {
                    out.push({name: source[i].name, color: Theme.seriesColor(i), points: source[i].points})
                }
                return out
            }
            // The panel's unit, whatever it is. It used to be "%" or nothing, which left
            // every other unit - bytes above all - drawn as a bare number.
            unit: root.panel.unit || ""
            decimals: root.panel.decimals || 0
            timeFormat: "hh:mm"
            // The window that was asked for, so the axis spans the range chosen rather than
            // whatever stretch of it happened to have rows - an hour of data in a six-hour range
            // reads as five empty hours and one drawn, not as an hour.
            windowFrom: root.panelData.windowFrom || ""
            windowTo: root.panelData.windowTo || ""
            // The Graphics tab's settings, each falling back to what was drawn before they existed.
            lineWidth: root.panel.lineWidth > 0 ? root.panel.lineWidth : 2
            pointMode: root.panel.points || "last"
            pointSize: root.panel.pointSize > 0 ? root.panel.pointSize : 3
            fillMode: root.panel.fill || "auto"
            yMax: typeof root.panel.yMax === "number" ? root.panel.yMax : NaN
            yMin: typeof root.panel.yMin === "number" ? root.panel.yMin : NaN
        }
    }
    
    Component {
        id: barComponent
        BarChart {
            series: root.panelData.series || []
            unit: root.panel.unit || ""
            decimals: root.panel.decimals || 0
            reduce: root.panel.reduce || "latest"
            scaleMax: typeof root.panel.yMax === "number" ? root.panel.yMax : NaN
        }
    }
    
    Component {
        id: statusComponent
        StatusStrip {
            series: root.panelData.series || []
            unit: root.panel.unit || ""
            decimals: root.panel.decimals || 0
            // The window the panel was fetched for, so that time with nothing in it is
            // drawn rather than left off the end.
            windowFrom: root.panelData.windowFrom || ""
            windowTo: root.panelData.windowTo || ""
        }
    }
    
    Component {
        id: statComponent
        StatPanel {
            // Which figure over the window the number is, in the vocabulary BarChart
            // already uses. Chosen here rather than inside StatPanel because EmoClient has
            // derived all three already, over every row the query returned - so a metric
            // split into several series totals to the sum of the bars a bar panel would
            // draw for it, rather than to whichever series happened to come first.
            value: {
                switch (root.panel.reduce) {
                case "total": return root.panelData.total || 0
                case "max": return root.panelData.maximum || 0
                default: return root.panelData.latest || 0
                }
            }
            points: (root.panelData.series && root.panelData.series.length > 0)
                    ? root.panelData.series[0].points : []
            unit: root.panel.unit || ""
            decimals: root.panel.decimals || 0
        }
    }
    
    Component {
        id: gaugeComponent
        GaugePanel {
            value: root.panelData.latest || 0
            minimum: root.panel.minimum !== undefined ? root.panel.minimum : 0
            // A gauge needs a ceiling. Read from a second series when the panel names one
            // ("Maximum from metric" - a pool's module-max-instances against its
            // module-instances), since such a ceiling moves; otherwise the panel's own
            // maximum, and failing that the unit: a ratio fills at 1, a percentage at 100.
            maximum: (root.panel.maximumMetric && root.panelData.limit > 0)
                     ? root.panelData.limit
                     : root.panel.maximum !== undefined
                       ? root.panel.maximum
                       : (root.panel.unit === "ratio" ? 1 : 100)
            unit: root.panel.unit || "%"
            decimals: root.panel.decimals || 0
        }
    }
}

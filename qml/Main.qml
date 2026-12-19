import QtQuick
import QtQuick.Controls
import QtQuick.Controls.Material
import "components"

// euclid-amo: a wall of panels over the euclid monitoring module.
//
// The shape of the thing: a dashboard is a list of panels, each a query plus how to draw it. This
// window owns the list, asks EMO for one panel's data at a time, and hands the answers to the grid
// by panel id. Nothing here knows how a line or a bar is drawn, and nothing in a panel knows where
// its numbers came from.
//
// Every panel is fetched separately rather than in one query for the whole wall. EMO's "list"
// filters by one metric name, so a wall of eight panels is eight requests either way - and one
// slow or failing panel then reports its own error rather than emptying the dashboard.
ApplicationWindow {
    id: window

    // Opened in the middle of the screen it lands on, at the size below unless that screen is
    // smaller - a window wider than the display is one whose right-hand panels cannot be reached.
    //
    // Screen.width and Screen.virtualX are this screen's own geometry and its origin in the
    // virtual desktop, which is what "the current display" means here. Screen.desktopAvailableWidth
    // is the whole virtual desktop rather than one screen, and centring in that would put the
    // window over the seam between two monitors.
    readonly property int preferredWidth: 1600
    readonly property int preferredHeight: 980

    width: Screen.width > 0 ? Math.min(window.preferredWidth, Screen.width) : window.preferredWidth
    height: Screen.height > 0 ? Math.min(window.preferredHeight, Screen.height) : window.preferredHeight
    x: Screen.virtualX + (Screen.width - window.width) / 2
    y: Screen.virtualY + (Screen.height - window.height) / 2
    visible: true
    title: "Euclid AMO " + appVersion + (window.dashboard.name ? " · " + window.dashboard.name : "")
    color: Theme.background

    Material.theme: Material.Dark
    Material.accent: Theme.accent

    property bool loggedIn: false
    property string currentUser: ""
    property string currentNamespace: ""

    // The dashboard being shown, as it will be written to disk.
    property var dashboard: dashboardStore.emptyDashboard("Overview")
    // {panelId: {series, latest, minimum, maximum, total, loading, error}}
    property var panelData: ({})
    property bool editing: false
    property string lastUpdated: "—"
    property int outstanding: 0
    property var catalog: []
    // Dashboards opened in windows of their own, as copies taken when they were detached. They
    // are fetched on the same tick as the one on screen - see refresh() - so a wall on a second
    // monitor stays as current as this one.
    // A ListModel rather than a JS array, and dynamicRoles so a row can hold the dashboard
    // itself. Replacing an array makes the Instantiator below destroy and rebuild every window it
    // holds - which, when the thing that changed was a range the user picked *in* one of those
    // windows, tears down the window inside its own click handler. setProperty() changes a row in
    // place, and remove() takes exactly one window down.
    property alias detachedDashboards: detachedModel

    ListModel {
        id: detachedModel
        dynamicRoles: true
    }

    function detachedIndexOf(name) {
        for (let i = 0; i < detachedModel.count; ++i) {
            if (detachedModel.get(i).name === name) return i
        }
        return -1
    }
    // Panel data for the detached windows, one map per dashboard name. Their own, because a
    // detached window can be on a different range than the main one: the panels carry the same
    // ids, so a single shared map would mean the two windows overwriting each other's answers and
    // both showing whichever arrived last.
    property var detachedData: ({})
    // What separates a detached request from the main wall's in the id handed to EmoClient, which
    // echoes it back untouched. "@" cannot occur in a generated panel id ("p" + a timestamp).
    readonly property string detachedMark: "@"
    // Appended to a request id for a gauge's second series, its maximum - see fetchPanelFor().
    // Taken off before anything else reads the id, so a panel, detached or preview id keeps
    // meaning what it did.
    readonly property string limitMark: "|limit"

    readonly property var panels: window.dashboard.panels || []

    // ── Dashboard handling ───────────────────────────────────────────────────

    function openDashboard(name) {
        const loaded = dashboardStore.load(name)
        if (Object.keys(loaded).length === 0) return
        window.dashboard = loaded
        window.panelData = ({})
        window.refresh()
    }

    // Returns whether the write landed, for the one caller that has something to say when it did.
    function persist() {
        // Saved on every change rather than behind a button. A wall is edited by dragging things
        // around, and a drag that has to be confirmed afterwards is a drag somebody will lose.
        if (!dashboardStore.save(window.dashboard.name, window.dashboard)) {
            window.showNotice(dashboardStore.lastError())
            return false
        }
        return true
    }

    // File > Save, and Ctrl+S.
    //
    // Not the only way the dashboard reaches disk - persist() above has already written it on
    // every change - so this is a deliberate re-save rather than the thing that makes edits
    // durable. What it is for is the case where a write failed: a full disk, a directory gone
    // read-only, a file locked by something else. persist() says so and then the window is
    // carrying changes that are not on disk, and this is how somebody acts on that once the cause
    // is fixed, without having to invent an edit to trigger another save.
    //
    // It therefore confirms out loud. A save that reports nothing is indistinguishable from a
    // menu item that does nothing, which for the one case this exists to serve is the whole point.
    function saveDashboard() {
        if (window.persist())
            window.showNotice("Saved \"" + window.dashboard.name + "\".")
    }

    // ── Dashboards in EMO ────────────────────────────────────────────────────
    //
    // The same layout, kept on the server under the signed-in user id, so that a wall built on one
    // machine can be opened on another. Alongside the local files rather than instead of them:
    // persist() still writes every edit to $HOME as it happens, and nothing below runs unless
    // somebody chooses it from the File menu. That keeps the wall working signed out, and keeps a
    // gateway that is down from being able to cost anybody their dashboard.
    //
    // Neither call names a user. EMO takes the owner from the authenticated subject of the
    // request, which is the only reason this is safe to offer to every user rather than only to
    // administrators - there is nothing here that could ask for somebody else's.

    // What is stored under one name is a *configuration*: any number of dashboards, saved and
    // brought back together. A wall is rarely one dashboard, and one entry per dashboard would
    // mean opening six of them on the new machine one at a time.
    readonly property string configurationKind: "euclid-amo/configuration"

    // Which of the two dialogs asked for the list of saved configurations. Both need it - one to
    // choose from, the other to say when a name would replace something - and there is one signal
    // for the answer.
    property string listingFor: ""
    property int lastSavedCount: 0

    function saveDashboardToServer() {
        if (!window.loggedIn) {
            window.showNotice("Sign in to save to EMO.")
            return
        }
        serverSaveDialog.beginFor(dashboardStore.names, window.dashboard.name || "")
        window.listingFor = "save"
        emoClient.listDashboards()
    }

    function openDashboardFromServer() {
        if (!window.loggedIn) {
            window.showNotice("Sign in to open from EMO.")
            return
        }
        serverDashboardDialog.userId = window.currentUser
        serverDashboardDialog.localNames = dashboardStore.names
        serverDashboardDialog.beginLoading()
        window.listingFor = "load"
        emoClient.listDashboards()
    }

    // The chosen dashboards, as a document EMO stores under one name.
    //
    // The one on screen is taken from the window rather than from disk. persist() has already
    // written every edit, so the two agree - but the window is the one that is certainly current,
    // and a save that quietly stored the older of two copies would be the worst kind of wrong.
    function saveConfigurationToServer(name, dashboardNames) {
        const dashboards = []
        for (const dashboardName of dashboardNames) {
            const loaded = dashboardName === window.dashboard.name
                         ? window.dashboard
                         : dashboardStore.load(dashboardName)
            if (Object.keys(loaded).length === 0) {
                window.showNotice("Could not read \"" + dashboardName + "\" - nothing was saved.")
                return
            }
            dashboards.push(Object.assign({}, loaded, {name: dashboardName}))
        }

        // For the notice when the answer comes back: the signal carries the name it saved under,
        // and "6 dashboards" is the part worth confirming.
        window.lastSavedCount = dashboards.length
        emoClient.saveDashboard(name, {
            kind: window.configurationKind,
            version: 1,
            saved: new Date().toISOString(),
            dashboards: dashboards
        })
    }

    // What a stored document holds, as a list of dashboards.
    //
    // Documents saved before configurations existed are a single dashboard, stored flat - so one
    // without a "dashboards" array is that, under the name the entry itself carries. Those are
    // still out there in EMO, and refusing to read them would be this application breaking its own
    // saved work.
    function dashboardsIn(name, document) {
        const held = document.dashboards
        if (held && held.length !== undefined) {
            const dashboards = []
            for (const dashboard of held) {
                // A dashboard with no name of its own cannot be written to disk, and is not worth
                // guessing a name for: it is skipped and counted, not silently renamed.
                if (dashboard && dashboard.name) dashboards.push(dashboard)
            }
            return dashboards
        }
        return [Object.assign({}, document, {name: name})]
    }

    // Dashboards that arrived from the server are written to disk straight away, so that the
    // machine they were opened on now has them the same way every other dashboard is had. Without
    // that, the next edit would persist() them anyway - and a half-adopted dashboard, on screen but
    // not in the list the top bar offers, is a confusing thing to leave somebody with.
    //
    // `preferred` names the one to show, when the caller cares which - --dashboard on start.
    function adoptDashboards(configuration, dashboards, preferred) {
        const written = []
        for (const dashboard of dashboards) {
            if (!dashboardStore.save(dashboard.name, dashboard)) {
                window.showNotice(dashboardStore.lastError())
                return
            }
            written.push(dashboard.name)
        }
        if (written.length === 0) return

        // Onto the first of them, which for a configuration saved from this application is the one
        // whose owner was looking at it when they saved - unless one was asked for by name.
        let shown = dashboards[0]
        if (preferred) {
            const match = dashboards.find(dashboard => dashboard.name === preferred)
            if (match) shown = match
        }
        window.dashboard = Object.assign({}, shown)
        window.panelData = ({})
        window.refresh()

        window.showNotice(written.length === 1
                          ? "Loaded \"" + written[0] + "\" from \"" + configuration + "\"."
                          : "Loaded " + written.length + " dashboards from \"" + configuration + "\": "
                            + written.join(", ") + ".")
    }

    // Every edit to the dashboard goes through here, and here hands back a new object rather than
    // the one it was given. A "var" property notifies when it is assigned something different, and
    // for an object "different" means a different object - so mutating this one and assigning it
    // back is a change nothing can see: no dashboardChanged, and so no redraw and no refetch.
    function updateDashboard(changes) {
        window.dashboard = Object.assign({}, window.dashboard, changes)
        window.persist()
    }

    // QML cannot see a mutation inside an array either, only an assignment - so every edit below
    // rebuilds the list. Cheap at this size, and the alternative is a wall that only redraws when
    // something else happens to change.
    function replacePanel(panelId, updated) {
        const panels = []
        for (const panel of window.panels) panels.push(panel.id === panelId ? updated : panel)
        window.updateDashboard({panels: panels})
    }

    function addPanel(panel) {
        const slot = grid.firstFreeSlot(panel.w || 8, panel.h || 6)
        panel.id = "p" + Date.now() + Math.floor(Math.random() * 1000)
        panel.x = slot.x
        panel.y = slot.y
        panel.w = panel.w || 8
        panel.h = panel.h || 6

        window.updateDashboard({panels: window.panels.concat([panel])})
        window.fetchPanel(panel)
    }

    function removePanel(panelId) {
        const panels = []
        for (const panel of window.panels) {
            if (panel.id !== panelId) panels.push(panel)
        }
        window.updateDashboard({panels: panels})
    }

    // The dashboard's own settings, as the dashboard dialog hands them back.
    //
    // A rename is a new file and then the old one gone, in that order and never the other way: the
    // name is the file name, so losing the old file before the new one is written would lose the
    // dashboard itself. If the write fails there is nothing to clean up and the old one is still
    // the dashboard.
    function applyDashboardSettings(name, range) {
        const previousName = window.dashboard.name
        const dashboard = Object.assign({}, window.dashboard, {name: name, range: range})

        if (!dashboardStore.save(name, dashboard)) {
            window.showNotice(dashboardStore.lastError())
            return
        }
        if (name !== previousName && !dashboardStore.remove(previousName)) {
            // The dashboard is safe either way - it is the new file now - so this is a stray file
            // to mention rather than a failure to undo.
            window.showNotice(dashboardStore.lastError())
        }

        window.dashboard = dashboard
        window.refresh()
    }

    function removeDashboard(name) {
        if (!dashboardStore.remove(name)) {
            window.showNotice(dashboardStore.lastError())
            return
        }

        window.panelData = ({})
        // Whatever is left, or the starter wall again - the alternative is a window showing a
        // dashboard that is no longer on disk, which the next edit would write back.
        if (dashboardStore.names.length > 0) {
            window.openDashboard(dashboardStore.names[0])
        } else {
            window.dashboard = dashboardStore.starterDashboard()
            window.persist()
            window.refresh()
        }
    }

    // Opening the editor asks what there is to chart again, rather than trusting the answer from
    // sign-in.
    //
    // A metric's dimensions are whatever has been pushed with it, and that changes underneath a
    // running wall: a service that starts tagging its metrics with application-name at three
    // o'clock adds a dimension that a catalog fetched at login has never heard of, and the editor
    // then cannot offer the one thing somebody opened it to set. The answer lands in
    // window.catalog, which the dialog's pickers are bound to, so one that arrives while the
    // dialog is already open fills them in where they stand.
    function openPanelEditor(panel, creating) {
        emoClient.fetchCatalog(2000)
        panelEditor.openFor(panel, creating)
    }

    function panelById(panelId) {
        for (const panel of window.panels) {
            if (panel.id === panelId) return panel
        }
        return null
    }

    // ── Fetching ─────────────────────────────────────────────────────────────

    // The window a panel asks for, as an ISO instant. Relative rather than absolute: a wall left
    // running for a week should show the last hour all week, not the hour it was opened in.
    function fromIso() {
        // A custom range is two fixed moments and stays where it was put; everything else is a
        // duration ending now, so that a wall left running for a week still shows the last hour.
        if (window.dashboard.range === "custom" && window.dashboard.customFrom)
            return window.dashboard.customFrom
        const seconds = topBar.currentRange.seconds
        return new Date(Date.now() - seconds * 1000).toISOString()
    }

    // Empty for the relative ranges, which EMO reads as "up to whatever you have".
    function toIso() {
        if (window.dashboard.range === "custom" && window.dashboard.customTo)
            return window.dashboard.customTo
        return ""
    }

    // A *copy* with the one panel replaced, rather than the same map reassigned - see
    // replacePanel(): a "var" property notifies when it is given a different object, and mutating
    // the one it already holds changes nothing anybody can see.
    //
    // This used to get its notification by assigning an empty object first and the real map second,
    // which worked and cost a zoom. Both assignments notify, so every panel on the wall saw its
    // data vanish and come back on each state change - and a line chart reading an empty series
    // takes that for a change of period and drops a window the user had dragged. One "loading"
    // flag at the start of a refresh was enough to undo it, which is why zooming looked broken.
    function setPanelState(panelId, state) {
        const data = Object.assign({}, window.panelData)
        data[panelId] = Object.assign({}, data[panelId] || {}, state)
        window.panelData = data
    }

    function fetchPanel(panel) {
        window.fetchPanelFor(window.dashboard, panel, "")
    }

    // Every panel of one detached window, on that window's range.
    function refreshDetached(name) {
        const at = window.detachedIndexOf(name)
        if (at < 0) return
        const row = detachedModel.get(at)
        // The range the window's own toolbar is set to, not the one the copy was taken with.
        const dashboard = Object.assign({}, row.dashboard, {range: row.range})
        for (const panel of (dashboard.panels || [])) window.fetchPanelFor(dashboard, panel, name)
    }

    function setDetachedState(name, panelId, state) {
        const all = Object.assign({}, window.detachedData)
        const one = Object.assign({}, all[name] || ({}))
        one[panelId] = Object.assign({}, one[panelId] || ({}), state)
        all[name] = one
        window.detachedData = all
    }

    // The same fetch for a dashboard that is not the one on screen. A detached window keeps the
    // range it was detached with, so the window asked for and the tier it is read from come from
    // that dashboard rather than from the bar.
    //
    // `previewId` is the editor's: the panel is fetched the same way, but the answer goes to the
    // editor's preview rather than onto the wall.
    function fetchPanelFor(dashboard, panel, detachedName, previewId) {
        if (!window.loggedIn || !panel.metric) return

        // A detached window's range is the one its toolbar is set to, not the one the copy was
        // taken with; Main keeps it on the copy so the fetch and the window agree.
        const range = topBar.rangeFor(dashboard.range || "1h",
                                      dashboard.customFrom || "", dashboard.customTo || "")
        const from = (dashboard.range === "custom" && dashboard.customFrom)
                   ? dashboard.customFrom
                   : new Date(Date.now() - range.seconds * 1000).toISOString()
        const to = (dashboard.range === "custom" && dashboard.customTo) ? dashboard.customTo : ""

        const state = {loading: true, windowFrom: from, windowTo: to || new Date().toISOString()}
        window.outstanding++
        if (previewId) panelEditor.applyPreview(previewId, state)
        else if (detachedName) window.setDetachedState(detachedName, panel.id, state)
        else window.setPanelState(panel.id, state)

        const requestId = previewId ? previewId
                        : (detachedName ? panel.id + window.detachedMark + detachedName : panel.id)
        emoClient.fetchSeries(requestId, panel.metric, panel.labels || ({}), panel.groupBy || "",
                              from, to, range.resolution, panel.combine || "none",
                              panel.labelPatterns || ({}), panel.groupByPattern || "", 1000)

        // A gauge whose ceiling is itself a series - module-max-instances beside module-instances -
        // reads it with the same filter, so it is the same module's ceiling and over the same window.
        if (panel.type === "gauge" && panel.maximumMetric) {
            window.outstanding++
            emoClient.fetchSeries(requestId + window.limitMark, panel.maximumMetric, panel.labels || ({}),
                                  panel.groupBy || "", from, to, range.resolution, panel.combine || "none",
                                  panel.labelPatterns || ({}), panel.groupByPattern || "", 1000)
        }
    }

    function isLimitRequest(requestId) {
        return requestId.endsWith(window.limitMark)
    }

    function limitOwner(requestId) {
        return requestId.substring(0, requestId.length - window.limitMark.length)
    }

    // Splits what fetchPanelFor() put together, and applies the answer to whichever map asked.
    function applyAnswer(requestId, state) {
        // Before the detached mark is looked for: a preview id is not a panel id, and must not be
        // taken apart as one.
        if (requestId.startsWith(panelEditor.previewPrefix)) {
            panelEditor.applyPreview(requestId, state)
            return
        }
        const mark = requestId.indexOf(window.detachedMark)
        if (mark < 0) {
            window.setPanelState(requestId, state)
            return
        }
        window.setDetachedState(requestId.substring(mark + 1), requestId.substring(0, mark), state)
    }


    function refresh() {
        if (!window.loggedIn) return
        for (const panel of window.panels) window.fetchPanel(panel)

        // Detached windows keep their own beat now - each has a refresh interval on its own
        // toolbar - so the application's timer refreshes the wall on screen and nothing else. A
        // detached window with its interval set to "off" is refreshed by its ⟳ button alone.
        if (window.panels.length === 0) window.lastUpdated = Qt.formatDateTime(new Date(), "hh:mm:ss")
    }

    // ── Detached dashboards ──────────────────────────────────────────────────

    // A copy rather than the dashboard itself: the detached window shows the wall as it stood
    // when it was detached, and nothing in the main window reaches into it afterwards. Detaching
    // the same one again is how it picks up changes.
    function detachDashboard() {
        const name = window.dashboard.name || ""
        if (window.detachedIndexOf(name) >= 0) {
            window.showNotice("\"" + name + "\" is already open in a window of its own.")
            return
        }
        detachedModel.append({name: name,
                              dashboard: JSON.parse(JSON.stringify(window.dashboard)),
                              range: window.dashboard.range || "1h"})
        window.showNotice("Detached \"" + name + "\" into its own window.")
        window.refreshDetached(name)
    }

    function attachDashboard(name) {
        const at = window.detachedIndexOf(name)
        if (at >= 0) detachedModel.remove(at)
        // Its data goes with it, so a window reopened on the same dashboard starts by fetching
        // rather than by showing what it last had, which could be hours old.
        const remaining = Object.assign({}, window.detachedData)
        delete remaining[name]
        window.detachedData = remaining
    }

    // The window's toolbar changed its range, or asked for a refresh. The copy carries the range
    // so that fetchPanelFor() and the window cannot disagree about what is on screen.
    function detachedRangeChanged(name, range) {
        const at = window.detachedIndexOf(name)
        if (at < 0) return
        // In place: the window that asked for this is the delegate of this very row, and replacing
        // the row would destroy it mid-click.
        detachedModel.setProperty(at, "range", range)
        window.refreshDetached(name)
    }

    function showNotice(text) {
        notice.text = text
        notice.visible = text.length > 0
        noticeTimer.restart()
    }

    // Shutting the main window takes the detached walls with it. Without this the application
    // keeps running behind an invisible main window - still signed in, still fetching on the
    // timer - because Qt only quits when the last window has gone.
    //
    // Emptied rather than replaced: it is an alias to the ListModel now, which cannot be assigned.
    onClosing: detachedModel.clear()

    Component.onCompleted: {
        // The geometry above is where to open, not a rule to keep enforcing. Assigning each of the
        // four back to itself drops its binding, so resizing the window does not re-centre it and
        // dragging it onto another monitor does not make it jump to the middle of that one.
        const opened = Qt.rect(window.x, window.y, window.width, window.height)
        window.x = opened.x
        window.y = opened.y
        window.width = opened.width
        window.height = opened.height

        if (cliUser.length > 0 && cliPassword.length > 0)
            loginDialog.autoLogin(cliUser, cliPassword, cliNamespace, cliAccount)
        else
            loginDialog.open()
    }

    // Set while --server-dashboard is being fetched, so that its answer is adopted straight away
    // instead of being shown in the load dialog the way an answer asked for by hand is.
    property string startupConfiguration: ""

    onLoggedInChanged: {
        if (!window.loggedIn) return

        // A configuration from the server is asked for and the wall waits for it, rather than
        // opening a local dashboard first and swapping it a moment later. Only if that fails does
        // start-up fall back to what is on disk - see onDashboardLoadFailed.
        if (cliServerDashboard.length > 0) {
            window.startupConfiguration = cliServerDashboard
            emoClient.loadDashboard(cliServerDashboard)
        } else {
            window.openStartDashboard()
        }

        emoClient.fetchCatalog(2000)
        window.refresh()
    }

    // The dashboard a session starts on from this machine's own: --dashboard if it names one,
    // otherwise the first, otherwise the starter wall.
    function openStartDashboard() {
        const known = dashboardStore.names

        // A name that matches nothing is said out loud rather than ignored. --dashboard exists so
        // a wall can be restarted onto the right dashboard unattended, and a wall that quietly
        // opened a different one would be a wall showing the wrong thing to whoever walks past.
        if (cliDashboard.length > 0 && known.indexOf(cliDashboard) < 0) {
            window.showNotice("No dashboard called \"" + cliDashboard + "\""
                              + (known.length > 0 ? " - opening " + known[0] + " instead." : "."))
        }

        const preferred = (cliDashboard.length > 0 && known.indexOf(cliDashboard) >= 0) ? cliDashboard
                          : (known.length > 0 ? known[0] : "")

        // A first run has no dashboards at all, and an empty grid with an "add panel" button is a
        // poor first impression of a monitoring application. The starter wall is built from the
        // metrics EMO records about itself, which are the ones certain to be there.
        //
        // Only when there are none, though: it is called "Overview" and saving it is how a first
        // run gets one, so reaching here with dashboards on disk - which a mistyped --dashboard
        // used to do - would write it straight over the Overview somebody already had.
        if (preferred.length > 0) {
            window.openDashboard(preferred)
        } else {
            window.dashboard = dashboardStore.starterDashboard()
            window.persist()
        }
    }

    // --server-dashboard's answer: every dashboard in the configuration is adopted, as "Load from
    // server" would with all of them ticked, and --dashboard picks the one shown. A name the
    // configuration does not hold is said, as it is for a local --dashboard.
    function adoptStartupConfiguration(name, document) {
        window.startupConfiguration = ""
        const dashboards = window.dashboardsIn(name, document)
        if (dashboards.length === 0) {
            window.showNotice("\"" + name + "\" on the server holds no dashboards - opening this machine's instead.")
            window.openStartDashboard()
            window.refresh()
            return
        }
        const names = dashboards.map(dashboard => dashboard.name)
        window.adoptDashboards(name, dashboards, cliDashboard)
        if (cliDashboard.length > 0 && names.indexOf(cliDashboard) < 0) {
            window.showNotice("\"" + name + "\" has no dashboard called \"" + cliDashboard + "\" - showing "
                              + names[0] + ". It has: " + names.join(", ") + ".")
        }
    }

    Connections {
        target: emoClient

        function onSeriesLoaded(panelId, series, latest, minimum, maximum, total) {
            if (window.isLimitRequest(panelId)) {
                // Only its latest value matters: the gauge is now against its ceiling now.
                // 0 when nothing was recorded, which PanelBody reads as "use the panel's own".
                window.applyAnswer(window.limitOwner(panelId), {limit: series.length > 0 ? latest : 0})
                window.outstanding = Math.max(0, window.outstanding - 1)
                return
            }
            window.applyAnswer(panelId, {
                series: series, latest: latest, minimum: minimum, maximum: maximum, total: total,
                // Cleared here and set by onSeriesAmbiguous below, which arrives after this one:
                // a split fixed in the editor should take the warning off the panel on the next
                // refresh rather than leave it there for the life of the window.
                loading: false, error: "", warning: ""
            })
            window.outstanding = Math.max(0, window.outstanding - 1)
            window.lastUpdated = Qt.formatDateTime(new Date(), "hh:mm:ss")
        }

        function onSeriesStats(panelId, stats) {
            // The panel's stats are about its own series, not its ceiling's.
            if (window.isLimitRequest(panelId)) return
            window.applyAnswer(panelId, {stats: stats})
        }

        function onSeriesAmbiguous(panelId, message) {
            if (window.isLimitRequest(panelId)) return
            window.applyAnswer(panelId, {warning: message})
        }

        function onSeriesFailed(panelId, message) {
            if (window.isLimitRequest(panelId)) {
                // Not an error on the panel: its value loaded, and the gauge falls back to its
                // own maximum rather than going blank over the ceiling.
                window.applyAnswer(window.limitOwner(panelId), {limit: 0})
                window.outstanding = Math.max(0, window.outstanding - 1)
                return
            }
            window.applyAnswer(panelId, {loading: false, error: message})
            window.outstanding = Math.max(0, window.outstanding - 1)
        }

        function onCatalogLoaded(metrics) {
            window.catalog = metrics
        }

        function onDashboardSaved(name) {
            const count = window.lastSavedCount
            window.showNotice("Saved \"" + name + "\" to EMO as " + window.currentUser
                              + " (" + count + (count === 1 ? " dashboard" : " dashboards") + ").")
        }

        function onDashboardSaveFailed(name, message) {
            window.showNotice("Could not save \"" + name + "\" to EMO: " + message)
        }

        function onDashboardsListed(items) {
            if (window.listingFor === "save") serverSaveDialog.showItems(items)
            else serverDashboardDialog.showItems(items)
        }

        function onDashboardsListFailed(message) {
            if (window.listingFor === "save") serverSaveDialog.showError(message)
            else serverDashboardDialog.showError(message)
        }

        // One stored document, read because somebody selected it in the load dialog - so it goes
        // back to the dialog to be shown rather than onto the screen. Nothing is adopted until the
        // dashboards inside it have been chosen.
        function onDashboardLoaded(name, document) {
            if (name === window.startupConfiguration) {
                window.adoptStartupConfiguration(name, document)
                return
            }
            serverDashboardDialog.showContents(name, window.dashboardsIn(name, document))
        }

        function onDashboardLoadFailed(name, message) {
            // A wall started with --server-dashboard still shows something: this machine's own
            // dashboards, with the reason the server's could not be had.
            if (name === window.startupConfiguration) {
                window.startupConfiguration = ""
                window.showNotice("Could not load \"" + name + "\" from the server: " + message
                                  + " - opening this machine's dashboards instead.")
                window.openStartDashboard()
                window.refresh()
                return
            }
            serverDashboardDialog.showContentsError(name, message)
        }

        function onCatalogFailed(message) {
            // Not shown as a panel error: the catalog only feeds the editor's pickers, and a metric
            // name can be typed. Said once, quietly.
            window.showNotice("Metric list unavailable: " + message)
        }
    }

    Connections {
        target: euclidClient
        function onSessionCleared() {
            window.loggedIn = false
            window.currentUser = ""
            window.panelData = ({})
        }
    }

    // One timer for the application, driven by the interval in Settings rather than by anything
    // the open dashboard carries - every dashboard refreshes on the same beat, including the one
    // nobody has looked at since it was made.
    Timer {
        interval: Math.max(5, appSettings.autoRefreshSeconds) * 1000
        running: window.loggedIn && appSettings.autoRefreshSeconds > 0
        repeat: true
        onTriggered: window.refresh()
    }

    Shortcut {
        sequences: [StandardKey.Refresh]
        onActivated: window.refresh()
    }

    // The menu's own accelerator, declared here beside the other one rather than on the item, so
    // that Ctrl+S works whether or not the menu has ever been opened.
    Shortcut {
        sequences: [StandardKey.Save]
        onActivated: window.saveDashboard()
    }

    Shortcut {
        sequences: ["Ctrl+Shift+S"]
        onActivated: window.saveDashboardToServer()
    }

    // ── Layout ───────────────────────────────────────────────────────────────

    // ApplicationWindow lays this out above contentItem by itself, so everything anchored to
    // parent.top below starts under it and no other geometry here has to change.
    menuBar: MainMenu {
        signedIn: window.loggedIn
        userId: window.currentUser
        onSaveRequested: window.saveDashboard()
        onSaveToServerRequested: window.saveDashboardToServer()
        onOpenFromServerRequested: window.openDashboardFromServer()
        onExitRequested: Qt.quit()
    }

    TimeRangeBar {
        id: topBar
        width: parent.width
        anchors.top: parent.top
        range: window.dashboard.range || "1h"
        editing: window.editing
        dashboardName: window.dashboard.name || ""
        dashboardNames: dashboardStore.names
        refreshSeconds: appSettings.autoRefreshSeconds
        customFrom: window.dashboard.customFrom || ""
        customTo: window.dashboard.customTo || ""

        // Straight to the setting, which the timer and the Settings dialog both read.
        onRefreshSelected: (seconds) => appSettings.setAutoRefreshSeconds(seconds)
        onDetachRequested: window.detachDashboard()
        onCustomRangeRequested: {
            timeRangeDialog.resolutionHint = topBar.currentRange.resolution
            // Seeded with whatever the wall is showing: for a relative range that is the window
            // ending now, which is the obvious thing to start adjusting.
            timeRangeDialog.openFor(window.fromIso(),
                                    window.toIso() || new Date().toISOString())
        }
        onRangeSelected: (label) => {
            window.updateDashboard({range: label})
            // Refetched rather than redrawn: the range is a resolution as much as a window, so the
            // points already on the wall are not the points the new range asks for.
            window.refresh()
        }
        onRefreshRequested: window.refresh()
        onEditingToggled: window.editing = !window.editing
        onAddPanelRequested: window.openPanelEditor({type: "line", unit: "", decimals: 0, w: 8, h: 6}, true)
        onDashboardSelected: (name) => window.openDashboard(name)
        onNewDashboardRequested: newDashboardDialog.open()
        onEditDashboardRequested: dashboardDialog.openFor(window.dashboard)
        onSettingsRequested: settingsDialog.open()
        onAboutRequested: aboutDialog.open()
    }

    Rectangle {
        id: topBarRule
        anchors.top: topBar.bottom
        width: parent.width
        height: 1
        color: Theme.border
    }

    StatusBar {
        id: statusBar
        width: parent.width
        anchors.bottom: parent.bottom
        dashboardName: window.dashboard.name || ""
        panelCount: window.panels.length
        userName: window.currentUser
        namespaceName: window.currentNamespace
        lastUpdated: window.lastUpdated
        busy: window.outstanding > 0
    }

    Flickable {
        id: wall
        anchors.top: topBarRule.bottom
        anchors.left: parent.left
        anchors.right: parent.right
        anchors.bottom: statusBar.top
        contentWidth: width
        contentHeight: grid.contentHeight
        clip: true
        boundsBehavior: Flickable.StopAtBounds

        ScrollBar.vertical: ScrollBar {}

        DashboardGrid {
            id: grid
            width: wall.width
            panels: window.panels
            dataById: window.panelData
            editing: window.editing

            onPanelGeometryChanged: (panelId, x, y, w, h) => {
                const panel = window.panelById(panelId)
                if (!panel) return
                panel.x = x
                panel.y = y
                panel.w = w
                panel.h = h
                window.replacePanel(panelId, panel)
            }
            onPanelEditRequested: (panelId) => window.openPanelEditor(window.panelById(panelId), false)
            onPanelRemoveRequested: (panelId) => window.removePanel(panelId)
            onPanelDuplicateRequested: (panelId) => {
                const original = window.panelById(panelId)
                if (!original) return
                const copy = JSON.parse(JSON.stringify(original))
                copy.title = original.title + " (copy)"
                window.addPanel(copy)
            }
        }
    }

    // What an empty wall says. Not an error - a dashboard with nothing on it is a dashboard
    // somebody is about to build.
    Column {
        anchors.centerIn: wall
        width: 360
        spacing: 10
        visible: window.loggedIn && window.panels.length === 0

        Text {
            width: parent.width
            horizontalAlignment: Text.AlignHCenter
            text: "Nothing on this dashboard yet"
            color: Theme.textMuted
            font.pixelSize: 15
        }
        Text {
            width: parent.width
            horizontalAlignment: Text.AlignHCenter
            wrapMode: Text.WordWrap
            text: "Unlock the wall with the padlock, then use ＋ to place a panel."
            color: Theme.textFaint
            font.pixelSize: 12
        }
    }

    Rectangle {
        id: notice
        property alias text: noticeText.text

        anchors.bottom: statusBar.top
        anchors.left: parent.left
        anchors.margins: 16
        width: noticeText.implicitWidth + 24
        height: 32
        radius: 8
        color: Theme.panelHeader
        border.color: Theme.border
        border.width: 1
        visible: false

        Text {
            id: noticeText
            anchors.centerIn: parent
            color: Theme.textMuted
            font.pixelSize: 11
        }

        Timer {
            id: noticeTimer
            interval: 6000
            onTriggered: notice.visible = false
        }
    }

    PanelEditor {
        id: panelEditor
        catalog: window.catalog
        gridColumns: grid.columns
        minimumSpan: grid.minimumSpan
        // How many rows the wall shows at its current size, which is what the editor offers as the
        // height that fills the window rather than a limit.
        visibleRows: grid.rowsIn(wall.height)
        onPreviewRequested: (panel, requestId) => window.fetchPanelFor(window.dashboard, panel, "", requestId)
        onLabelsWanted: (metricName) => emoClient.fetchMetricLabels(metricName, 1000)
        onPanelSaved: (panel) => {
            if (panelEditor.isNew) {
                window.addPanel(panel)
                return
            }

            // A size typed into the editor has to answer to the wall the same way one dragged out
            // of the corner grip does: the grid refuses an overlap rather than pushing the
            // neighbours aside, so a panel that no longer fits where it stands keeps the size it
            // had and is told why. Everything else on the panel is saved either way.
            //
            // The same for a position typed into the Size & position tab: a place that is taken, or
            // a size that does not fit at the new place, puts the panel back where and as it was.
            const previous = window.panelById(panel.id)
            if (previous && !grid.isFree(panel.id, panel.x, panel.y, panel.w, panel.h)) {
                const moved = panel.x !== previous.x || panel.y !== previous.y
                const resized = panel.w !== previous.w || panel.h !== previous.h
                window.showNotice((moved && !resized
                                   ? "Column " + panel.x + ", row " + panel.y + " is taken"
                                   : "No room for " + panel.w + "×" + panel.h
                                     + (moved ? " at column " + panel.x + ", row " + panel.y : " here"))
                                  + " - \"" + panel.title + "\" stays as it was.")
                panel.x = previous.x
                panel.y = previous.y
                panel.w = previous.w
                panel.h = previous.h
            }

            window.replacePanel(panel.id, panel)
            window.fetchPanel(panel)
        }
    }

    TimeRangeDialog {
        id: timeRangeDialog
        onRangeChosen: (fromIso, toIso) => {
            window.updateDashboard({range: "custom", customFrom: fromIso, customTo: toIso})
            window.refresh()
        }
    }

    DashboardDialog {
        id: dashboardDialog
        dashboardName: window.dashboard.name || ""
        range: window.dashboard.range || "1h"
        panelCount: window.panels.length
        existingNames: dashboardStore.names
        // The two tables live on the bar that has always owned them.
        ranges: topBar.ranges

        onDashboardSaved: (name, range) => window.applyDashboardSettings(name, range)
        onDashboardRemoved: (name) => window.removeDashboard(name)
    }

    ServerDashboardDialog {
        id: serverDashboardDialog
        onContentsRequested: (name) => emoClient.loadDashboard(name)
        onLoadRequested: (name, dashboards) => window.adoptDashboards(name, dashboards)
    }

    ServerSaveDialog {
        id: serverSaveDialog
        onSaveRequested: (name, dashboardNames) => window.saveConfigurationToServer(name, dashboardNames)
    }

    // One window per detached dashboard. An Instantiator rather than a Repeater, because what is
    // being created is a Window and a Repeater only holds Items.
    Instantiator {
        model: window.detachedDashboards

        delegate: DetachedDashboard {
            required property var model

            dashboard: model.dashboard
            dataById: window.detachedData[model.name] || ({})
            lastUpdated: window.lastUpdated
            busy: window.outstanding > 0
            // Starts on the application's interval and is its own from then on.
            refreshSeconds: appSettings.autoRefreshSeconds

            onCloseRequested: (name) => window.attachDashboard(name)
            onRefreshRequested: (name) => window.detachedRangeChanged(name, range)
            // The row is the truth about this window's range, so a window rebuilt for any other
            // reason comes back on the range it was showing.
            Component.onCompleted: range = model.range
        }
    }

    AboutDialog { id: aboutDialog }

    SettingsDialog {
        id: settingsDialog
        userName: window.currentUser
        dashboardDirectory: dashboardStore.directory()
        onSignOutRequested: {
            euclidClient.logout()
            loginDialog.open()
        }
    }

    Dialog {
        id: newDashboardDialog
        modal: true
        anchors.centerIn: parent
        width: 380
        padding: 24
        standardButtons: Dialog.NoButton

        background: Rectangle {
            radius: 14
            color: Theme.panel
            border.color: Theme.border
            border.width: 1
        }

        onOpened: nameField.text = ""

        contentItem: Column {
            width: newDashboardDialog.availableWidth
            spacing: 14

            Text {
                text: "New dashboard"
                color: Theme.text
                font.pixelSize: 16
                font.bold: true
            }

            TextField {
                id: nameField
                width: parent.width
                placeholderText: "Name"
                Material.theme: Material.Dark
                Material.accent: Theme.accent
                onAccepted: createButton.clicked()
            }

            Item {
                width: parent.width
                height: 34

                Button {
                    id: createButton
                    anchors.right: parent.right
                    text: "Create"
                    highlighted: true
                    enabled: nameField.text.trim().length > 0
                    Material.theme: Material.Dark
                    Material.accent: Theme.accent
                    onClicked: {
                        const created = dashboardStore.emptyDashboard(nameField.text.trim())
                        if (!dashboardStore.save(created.name, created)) {
                            window.showNotice(dashboardStore.lastError())
                            return
                        }
                        newDashboardDialog.close()
                        window.editing = true
                        window.openDashboard(created.name)
                    }
                }
            }
        }
    }

    LoginDialog {
        id: loginDialog
        signedIn: window.loggedIn
        onLoggedIn: (username, namespaceName) => {
            window.loggedIn = true
            window.currentUser = username
            window.currentNamespace = namespaceName
            euclidClient.setNamespace(namespaceName)
        }
    }
}

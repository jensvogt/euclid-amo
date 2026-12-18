#pragma once

#include <QJsonArray>
#include <QJsonObject>
#include <QMap>
#include <QObject>
#include <QSet>
#include <QString>
#include <QVariantList>
#include <QVariantMap>

#include <functional>
#include <memory>

class EuclidBaseClient;

// One series being read, across as many pages as it takes. Shared between the requests of one
// fetch and dropped with the last of them.
struct SeriesFetch {
    // Enough for a week of five-minute rows across a few dozen series, and a bound on how long a
    // panel can keep a fetch going for a window it cannot cover.
    static constexpr int maximumPages = 20;

    QString panelId;
    QString fromIso;
    int limit = 500;
    int pages = 0;
    QString lastOldest;
    QJsonArray items;
    QSet<QString> seen;
    // Turns the rows into the chart once every page is in: (rows newest first, pages read,
    // whether the paging stopped short of the window's start).
    std::function<void(const QJsonArray &, int, bool)> process;
};

// EMO (monitoring) reads, shaped for a dashboard rather than for a page.
//
// Two things differ from the same client in the RUI. Every call is keyed by a panel id rather than
// by the metric name, because a wall of panels can perfectly well show one metric three times at
// three resolutions and an answer has to find its way back to the panel that asked for it. And a
// query carries a label map, because a series is identified by however many dimensions the meter
// that produced it carried - {"area": "heap", "id": "G1 Eden Space"} is one series, "area" alone
// is eight of them.
class EmoClient : public QObject {
    Q_OBJECT

public:
    explicit EmoClient(EuclidBaseClient *baseClient, QObject *parent = nullptr);

    // One panel's data. `labels` narrows to the series wanted; `groupBy` names the dimension the
    // rows are split into lines by - empty draws everything that matched as one series.
    //
    // `fromIso`/`toIso` are ISO 8601 instants, or empty for an open end. `resolution` is RAW, HOUR
    // or DAY: the tier to read rather than an aggregation to apply - EMO rolls the tiers up on its
    // own schedule and a query picks one.
    // "combine" decides what happens when several rows fall on the same point of the same line -
    // two instances of an application, or dimensions the query did not name. "none" keeps them
    // apart and reports the panel as ambiguous; "average", "sum", "max" and "min" fold them into
    // one point. Averaging is the one worth naming: it is how a figure "across all instances" is
    // asked for, and it only means that if the instances are told apart by a dimension at all.
    //
    // `labelPatterns` is a filter by regular expression rather than by value, for dimensions whose
    // values are renamed under the same thing - an internal queue gets a new ERN, and an exact
    // filter on the old one charts nothing from then on. EMO filters only on equality, so these
    // keys are left out of the request and applied here to the rows that come back. A plain word
    // is a valid pattern and means "contains"; anchor it with ^ for "starts with".
    //
    // `groupByPattern` names the series by part of the split value instead of all of it: the first
    // capture group if the pattern has one, otherwise the whole match. Every queue whose ERN
    // reduces to the same name lands on the same line, and "combine" decides what overlapping
    // rows become.
    Q_INVOKABLE void fetchSeries(const QString &panelId, const QString &metricName,
                                 const QVariantMap &labels, const QString &groupBy,
                                 const QString &fromIso, const QString &toIso,
                                 const QString &resolution, const QString &combine,
                                 const QVariantMap &labelPatterns = {}, const QString &groupByPattern = {},
                                 int limit = 500);

    // What there is to chart: every metric name stored, with the label keys seen on it and the
    // values seen under each.
    //
    // Assembled here from unfiltered reads rather than asked for, because EMO has no action that
    // enumerates its series - "list" filters, it does not describe. Since a read is bounded by
    // `limit` and answers newest first, what any one of them sees is "whatever was written most
    // recently", which is why this reads two tiers and merges them:
    //
    //   DAY  - one row per series per day, so a tier small enough that `limit` covers all of it.
    //          This is what makes a metric that has stopped - an import job's counters between
    //          runs, a module that was restarted - appear at all.
    //   RAW  - five-minute buckets, where a metric first written minutes ago already is and the
    //          day rollup has not yet reached.
    //
    // Either tier alone leaves a hole; the union has none worth caring about. catalogLoaded() is
    // emitted after each answer with everything known so far, so a failure of one still leaves the
    // picker populated from the other.
    // One metric's dimensions from its own recent rows, merged into what fetchCatalog() has read
    // and emitted the same way. For the editor, so a label added minutes ago is offered for the
    // metric being edited however much else the installation is writing.
    Q_INVOKABLE void fetchMetricLabels(const QString &metricName, int limit = 1000);

    Q_INVOKABLE void fetchCatalog(int limit = 2000);

    // ── Saved dashboards ─────────────────────────────────────────────────────
    //
    // A layout stored in EMO rather than in a file under $HOME, so that the same wall can be
    // opened on whatever machine somebody signs in from. It is the local store's companion, not
    // its replacement: DashboardStore still writes every edit as it happens, and these three are
    // only reached deliberately, from the File menu.
    //
    // None of them names a user. The owner is whoever the session is authenticated as, decided by
    // EMO from the request's own subject - so there is no way from here to read or overwrite
    // somebody else's dashboards, and nothing to get wrong by passing the wrong id.

    // Writes `dashboard` under `name`, replacing whatever this user had stored under that name.
    Q_INVOKABLE void saveDashboard(const QString &name, const QVariantMap &dashboard);

    // Reads one back. Answers with dashboardLoaded(), or dashboardLoadFailed() when this user has
    // nothing stored under that name.
    Q_INVOKABLE void loadDashboard(const QString &name);

    // What this user has stored, for a chooser to offer. Names and times only - the layouts stay
    // on the server until one is actually opened.
    Q_INVOKABLE void listDashboards();

signals:
    void dashboardSaved(const QString &name);
    void dashboardSaveFailed(const QString &name, const QString &message);

    void dashboardLoaded(const QString &name, const QVariantMap &dashboard);
    void dashboardLoadFailed(const QString &name, const QString &message);

    // [{name, created, modified}], most recently modified first.
    void dashboardsListed(const QVariantList &items);
    void dashboardsListFailed(const QString &message);

    // `series` is [{name, points: [{timestamp, value, maxValue}]}], oldest first so a chart can
    // draw it left to right. The four figures are over everything that matched, for the panels that
    // show one number rather than a line.
    void seriesLoaded(const QString &panelId, const QVariantList &series,
                      double latest, double minimum, double maximum, double total);
    void seriesFailed(const QString &panelId, const QString &message);

    // The data loaded, but more than one row landed on the same point of the same line - so the
    // line joins values that are not successive readings of one thing. Its own signal rather than
    // an error: the panel keeps its chart and says what would make it a chart of one series.
    void seriesAmbiguous(const QString &panelId, const QString &message);
    // What was read to draw a panel: {rowsFetched, rowsKept, pages, capped, oldest, newest}.
    // After seriesLoaded and before seriesAmbiguous.
    void seriesStats(const QString &panelId, const QVariantMap &stats);

    // [{name, labelKeys: [...], labelValues: {key: [value, ...]}}], by metric name.
    void catalogLoaded(const QVariantList &metrics);
    void catalogFailed(const QString &message);

private:
    void fetchSeriesPage(const std::shared_ptr<SeriesFetch> &fetch, const QJsonObject &body);

    // One tier's answer folded into m_catalog, then the whole of it emitted. Merging rather than
    // replacing is the point: the two reads arrive separately and neither is complete alone.
    void mergeCatalog(const QJsonArray &items);

    // {metric name: {label key: values seen}}, across every tier read so far. Sorted containers
    // throughout, so the picker's order is the collation order and not the order rows happened to
    // arrive in.
    QMap<QString, QMap<QString, QSet<QString>>> m_catalog;

    EuclidBaseClient *m_base;
};

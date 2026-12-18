#include "EmoClient.h"
#include "EuclidBaseClient.h"

#include <QJsonArray>
#include <QJsonDocument>
#include <QJsonObject>
#include <QMap>
#include <QRegularExpression>
#include <QSet>
#include <algorithm>
#include <limits>

namespace {

// The dimensions of one stored row. EMO answers with the map, and with the first pair flattened
// out beside it for readers that predate the map; the map is the one to trust.
QVariantMap labelsOf(const QJsonObject &item) {
    return item.value("labels").toObject().toVariantMap();
}

// What a series of rows is called once it has been split out of the answer. The dimension's value
// alone ("heap", "G1 Eden Space") reads better on a legend than "area=heap" does, and the panel
// title already says which metric this is.
//
// With a pattern, the part of the value it picks out: the first capture group, or the whole match
// when it has none. A value the pattern does not match keeps its full name rather than vanishing -
// a line named after the raw ERN says the pattern needs work, where a missing one says nothing.
QString seriesNameFor(const QVariantMap &labels, const QString &groupBy, const QRegularExpression &pattern,
                      const QString &fallback) {
    if (groupBy.isEmpty()) return fallback;
    const auto value = labels.value(groupBy).toString();
    if (value.isEmpty()) return QStringLiteral("(no %1)").arg(groupBy);
    if (pattern.pattern().isEmpty() || !pattern.isValid()) return value;
    const auto match = pattern.match(value);
    if (!match.hasMatch()) return value;
    const auto picked = match.lastCapturedIndex() >= 1 ? match.captured(1) : match.captured(0);
    return picked.isEmpty() ? value : picked;
}

}// namespace

EmoClient::EmoClient(EuclidBaseClient *baseClient, QObject *parent) : QObject(parent), m_base(baseClient) {}

void EmoClient::fetchSeries(const QString &panelId, const QString &metricName, const QVariantMap &labels,
                            const QString &groupBy, const QString &fromIso, const QString &toIso,
                            const QString &resolution, const QString &combine,
                            const QVariantMap &labelPatterns, const QString &groupByPattern, const int limit) {

    // Compiled once per fetch rather than once per row. An invalid pattern is reported and the
    // panel fails, rather than quietly charting everything the filter was meant to exclude.
    QHash<QString, QRegularExpression> patterns;
    for (auto it = labelPatterns.constBegin(); it != labelPatterns.constEnd(); ++it) {
        const auto text = it.value().toString();
        if (text.isEmpty()) continue;
        QRegularExpression re(text);
        if (!re.isValid()) {
            emit seriesFailed(panelId, tr("Filter pattern for %1 is not valid: %2").arg(it.key(), re.errorString()));
            return;
        }
        patterns.insert(it.key(), re);
    }
    const QRegularExpression namePattern(groupByPattern);
    if (!groupByPattern.isEmpty() && !namePattern.isValid()) {
        emit seriesFailed(panelId, tr("Split pattern is not valid: %1").arg(namePattern.errorString()));
        return;
    }

    QJsonObject body;
    body["name"] = metricName;
    if (!labels.isEmpty()) {
        QJsonObject filter;
        for (auto it = labels.constBegin(); it != labels.constEnd(); ++it) {
            // Empty means "any value of this dimension", which is not a filter - and sending it as
            // one would ask for the rows whose label is the empty string, of which there are none.
            // A dimension matched by pattern is filtered here, after the answer, not by EMO.
            if (patterns.contains(it.key())) continue;
            if (const auto value = it.value().toString(); !value.isEmpty()) filter[it.key()] = value;
        }
        if (!filter.isEmpty()) body["labels"] = filter;
    }
    if (!fromIso.isEmpty()) body["from"] = fromIso;
    if (!toIso.isEmpty()) body["to"] = toIso;
    if (!resolution.isEmpty()) body["resolution"] = resolution;
    body["limit"] = limit;

    // Everything the answer is turned into a chart with, gathered once and kept until the last
    // page is in.
    auto fetch = std::make_shared<SeriesFetch>();
    fetch->panelId = panelId;
    fetch->limit = limit;
    fetch->fromIso = fromIso;
    fetch->process = [this, panelId, groupBy, metricName, combine, patterns, namePattern](
                             const QJsonArray &items, const int pages, const bool capped) {
        // Grouped in insertion order rather than by name: the first series to appear is drawn
        // first and keeps its colour across refreshes, which a sorted map would shuffle every
        // time a new dimension value turned up.
        QList<QString> order;
        QMap<QString, QVariantList> pointsByName;

        // Rows that land in the same series at the same instant. A series is named by the
        // group-by value alone, so any dimension the query did not name still varies inside
        // it: two instances of one application, or the eight memory pools jvm.memory.used
        // carries under application-name.
        //
        // What to do about that is the caller's decision, because the right answer depends on
        // the question - the mean across instances, the sum of the pools, or one line each
        // from a finer split. "none" keeps every row as its own point, which draws them joined
        // and is reported as ambiguous; anything else folds them into one point here.
        QHash<QString, QVariantMap> firstRowInSlot;
        QHash<QString, int> rowsInSlot;
        QHash<QString, int> pointIndexInSlot;
        QSet<QString> ambiguousKeys;
        int slotsWithCollisions = 0, worstRowsInSlot = 1;
        const bool folding = combine != QLatin1String("none") && !combine.isEmpty();


        // What a pattern filter turned away, so an empty chart can say why it is empty: a
        // pattern that matches nothing and a metric with no rows in the window look the same
        // on a chart, and are fixed in different places.
        int rowsKept = 0;
        QHash<QString, QSet<QString>> rejectedValues;
        // EMO answers newest first; a chart wants oldest first, so this walks backwards.
        for (auto it = items.constEnd(); it != items.constBegin();) {
            --it;
            const QJsonObject item = (*it).toObject();
            const QVariantMap rowLabels = labelsOf(item);

            bool wanted = true;
            for (auto p = patterns.constBegin(); p != patterns.constEnd() && wanted; ++p) {
                const auto seen = rowLabels.value(p.key()).toString();
                wanted = p.value().match(seen).hasMatch();
                if (!wanted) rejectedValues[p.key()].insert(seen.isEmpty() ? tr("(none)") : seen);
            }
            if (!wanted) continue;
            ++rowsKept;

            const QString name = seriesNameFor(rowLabels, groupBy, namePattern, metricName);

            QVariantMap point;
            const auto stamp = item.value("timestamp").toString();
            const auto value = item.value("value").toDouble();
            point["timestamp"] = stamp;
            point["value"] = value;
            // The peak within the bucket as well as its mean. For anything bursty they are
            // different questions, and a five-minute mean reports a twenty-second saturation
            // as though it never happened.
            point["maxValue"] = item.value("maxValue").toDouble();
            point["labels"] = rowLabels;

            // The slot a point occupies on the chart: one series, one instant. A second row
            // in the same slot is the collision above.
            const QString slot = name + QChar(QChar::Null) + stamp;
            if (const auto existing = firstRowInSlot.constFind(slot); existing != firstRowInSlot.constEnd()) {
                const int rows = ++rowsInSlot[slot];
                if (rows == 2) ++slotsWithCollisions;
                worstRowsInSlot = std::max(worstRowsInSlot, rows);

                // Which dimensions actually differ, over the union of both rows' keys: a row
                // that carries no labels at all differs from one that does by every key it is
                // missing, and looking only at the row in hand would miss that.
                QSet<QString> keys;
                for (auto k = rowLabels.constBegin(); k != rowLabels.constEnd(); ++k) keys.insert(k.key());
                for (auto k = existing->constBegin(); k != existing->constEnd(); ++k) keys.insert(k.key());
                for (const auto &key: keys) {
                    if (existing->value(key) != rowLabels.value(key)) ambiguousKeys.insert(key);
                }
            } else {
                firstRowInSlot.insert(slot, rowLabels);
                rowsInSlot.insert(slot, 1);
            }

            if (!pointsByName.contains(name)) order.append(name);

            if (folding && pointIndexInSlot.contains(slot)) {
                // Folded into the point already standing there. The running mean is kept
                // rather than a sum and a count, so a series of any length costs two numbers.
                auto &points = pointsByName[name];
                const int index = pointIndexInSlot.value(slot);
                QVariantMap merged = points.at(index).toMap();
                const double sofar = merged.value(QStringLiteral("value")).toDouble();
                const int rows = rowsInSlot.value(slot);

                if (combine == QLatin1String("average")) merged["value"] = sofar + (value - sofar) / rows;
                else if (combine == QLatin1String("sum")) merged["value"] = sofar + value;
                else if (combine == QLatin1String("max")) merged["value"] = std::max(sofar, value);
                else if (combine == QLatin1String("min")) merged["value"] = std::min(sofar, value);

                // The bucket's peak is a peak however the means are folded: the highest of the
                // rows is the highest anything reached in that bucket.
                merged["maxValue"] = std::max(merged.value(QStringLiteral("maxValue")).toDouble(),
                                              point.value(QStringLiteral("maxValue")).toDouble());
                points[index] = merged;
            } else {
                pointIndexInSlot.insert(slot, static_cast<int>(pointsByName[name].size()));
                pointsByName[name].append(point);
            }
        }

        QVariantList series;
        for (const auto &name: order) {
            QVariantMap entry;
            entry["name"] = name;
            entry["points"] = pointsByName.value(name);
            series.append(entry);
        }

        // The four figures the number panels show, taken from the points as they ended up
        // rather than from the rows that went in. With rows folded together those are no
        // longer the same set, and a stat reading the raw rows would report a total of
        // values its own chart never drew.
        double latest = 0, minimum = std::numeric_limits<double>::max();
        double maximum = std::numeric_limits<double>::lowest(), total = 0;
        QString latestStamp;
        bool any = false;
        for (const auto &entry: series) {
            for (const auto &value: entry.toMap().value(QStringLiteral("points")).toList()) {
                const QVariantMap point = value.toMap();
                const double number = point.value(QStringLiteral("value")).toDouble();
                const QString stamp = point.value(QStringLiteral("timestamp")).toString();
                any = true;
                total += number;
                minimum = std::min(minimum, number);
                maximum = std::max(maximum, number);
                // "Latest" is by timestamp, not by position: the points arrive grouped by
                // series, so the last one walked belongs to whichever series came last.
                if (stamp >= latestStamp) {
                    latestStamp = stamp;
                    latest = number;
                }
            }
        }

        emit seriesLoaded(panelId, series, latest, any ? minimum : 0.0, any ? maximum : 0.0, total);

        // What was read to draw it, for the editor's preview: how far back the answer reached
        // and how much of it a pattern let through is what says whether an empty stretch is
        // the data's or the query's.
        QString oldest, newest;
        for (const auto &value: items) {
            const auto stamp = value.toObject().value("timestamp").toString();
            if (stamp.isEmpty()) continue;
            if (oldest.isEmpty() || stamp < oldest) oldest = stamp;
            if (newest.isEmpty() || stamp > newest) newest = stamp;
        }
        QVariantMap stats;
        stats["rowsFetched"] = static_cast<int>(items.size());
        stats["rowsKept"] = patterns.isEmpty() ? static_cast<int>(items.size()) : rowsKept;
        stats["pages"] = pages;
        stats["capped"] = capped;
        stats["oldest"] = oldest;
        stats["newest"] = newest;
        emit seriesStats(panelId, stats);

        // Still short after every page there is room for: the start of the window was never
        // reached, and the chart begins wherever the last page did.
        if (capped) {
            emit seriesAmbiguous(panelId, tr("Stopped after %1 rows in %2 requests - the oldest part of the "
                                             "range was not read. A longer range reads hourly rows, which go further.")
                                                  .arg(items.size()).arg(pages));
        }

        // A pattern filter is applied here, after EMO has already stopped at `limit` rows -
        // so a full answer may have been filled by values the pattern then threw away, and the
        // rows it would have kept were never sent.
        if (!patterns.isEmpty()) {
            if (items.isEmpty()) {
                emit seriesAmbiguous(panelId, tr("EMO has no rows of %1 in this time range.").arg(metricName));
            } else if (rowsKept == 0) {
                QStringList parts;
                for (auto r = rejectedValues.constBegin(); r != rejectedValues.constEnd(); ++r) {
                    QStringList values(r.value().constBegin(), r.value().constEnd());
                    values.sort();
                    const auto shown = values.mid(0, 4).join(QStringLiteral(", "));
                    parts << tr("%1 was %2%3").arg(r.key(), shown,
                                                   values.size() > 4 ? tr(" and %1 more").arg(values.size() - 4) : QString());
                }
                emit seriesAmbiguous(panelId, tr("None of the %1 rows matched the filter pattern: %2.")
                                                      .arg(items.size()).arg(parts.join(QStringLiteral("; "))));
            }
        }

        // After the data, not instead of it. How wrong the chart is depends on how much of it
        // collides: eight pools on one line at every instant is a chart of nothing, while one
        // bucket from before an application started sending a label is one spurious step in an
        // otherwise honest line. Both are worth saying; neither is worth hiding the line over,
        // so this rides alongside and the panel reports how many points are affected.
        if (slotsWithCollisions > 0 && !folding) {
            QStringList keys(ambiguousKeys.constBegin(), ambiguousKeys.constEnd());
            keys.sort();
            emit seriesAmbiguous(panelId,
                                 tr("%1 rows share one point at %2 of %3 - the line joins them. "
                                    "Split by or filter on %4.")
                                         .arg(worstRowsInSlot)
                                         .arg(slotsWithCollisions)
                                         .arg(firstRowInSlot.size())
                                         .arg(keys.isEmpty() ? tr("another dimension") : keys.join(QStringLiteral(", "))));
        }
    };

    fetchSeriesPage(fetch, body);
}

// One page of a series, and the next if this one came back full.
//
// EMO's list stops at `limit` and has no cursor, so a long window - or every queue of a metric
// fetched for a pattern to sift - is read in pages by time instead: each next request ends where
// the last one's oldest row was. Whether "to" includes that instant is not something EMO says, so
// rows are told apart by instant and labels and a row seen twice is kept once; either way none is
// lost unless more rows than `limit` share one instant, which stops the paging rather than loops.
void EmoClient::fetchSeriesPage(const std::shared_ptr<SeriesFetch> &fetch, const QJsonObject &body) {
    m_base->post("emo", "list", body, true,
         [this, fetch, body](const QJsonObject &response) {
             const QJsonArray page = response.value("items").toArray();
             ++fetch->pages;

             QString oldest;
             for (const auto &value: page) {
                 const QJsonObject item = value.toObject();
                 const auto stamp = item.value("timestamp").toString();
                 if (oldest.isEmpty() || stamp < oldest) oldest = stamp;
                 const auto identity = stamp + QChar(QChar::Null)
                                       + QString::fromUtf8(QJsonDocument(item.value("labels").toObject())
                                                                   .toJson(QJsonDocument::Compact));
                 if (fetch->seen.contains(identity)) continue;
                 fetch->seen.insert(identity);
                 fetch->items.append(item);
             }

             const bool full = page.size() >= fetch->limit;
             const bool moved = !oldest.isEmpty() && oldest != fetch->lastOldest;
             const bool reachedStart = !fetch->fromIso.isEmpty() && oldest <= fetch->fromIso;
             if (full && moved && !reachedStart && fetch->pages < SeriesFetch::maximumPages) {
                 fetch->lastOldest = oldest;
                 QJsonObject next = body;
                 next["to"] = oldest;
                 fetchSeriesPage(fetch, next);
                 return;
             }

             fetch->process(fetch->items, fetch->pages, full && !reachedStart);
         },
         [this, fetch](const QString &message) {
             emit seriesFailed(fetch->panelId, message);
         });
}

void EmoClient::mergeCatalog(const QJsonArray &items) {

    for (const auto &value: items) {
        const QJsonObject item = value.toObject();
        const auto name = item.value("name").toString();
        if (name.isEmpty()) continue;

        // Touched even when it carries no labels, so a metric with no dimensions at all is still
        // a metric the picker offers.
        auto &keys = m_catalog[name];
        const QVariantMap labels = labelsOf(item);
        for (auto it = labels.constBegin(); it != labels.constEnd(); ++it) {
            keys[it.key()].insert(it.value().toString());
        }
    }

    QVariantList metrics;
    for (auto entryIt = m_catalog.constBegin(); entryIt != m_catalog.constEnd(); ++entryIt) {
        QVariantMap entry;
        entry["name"] = entryIt.key();

        QStringList labelKeys;
        QVariantMap labelValues;
        for (auto it = entryIt.value().constBegin(); it != entryIt.value().constEnd(); ++it) {
            labelKeys.append(it.key());
            QStringList values(it.value().constBegin(), it.value().constEnd());
            values.sort();
            labelValues[it.key()] = values;
        }

        entry["labelKeys"] = labelKeys;
        entry["labelValues"] = labelValues;
        metrics.append(entry);
    }

    emit catalogLoaded(metrics);
}

void EmoClient::fetchCatalog(const int limit) {

    m_catalog.clear();

    // DAY first: it is the small, complete one, so the picker is usable from the first answer and
    // the RAW read only ever adds to it.
    for (const auto &resolution: {QStringLiteral("DAY"), QStringLiteral("RAW")}) {
        QJsonObject body;
        body["limit"] = limit;
        body["resolution"] = resolution;

        m_base->post("emo", "list", body, true,
             [this](const QJsonObject &response) {
                 mergeCatalog(response.value("items").toArray());
             },
             [this](const QString &message) {
                 emit catalogFailed(message);
             });
    }
}

// The dimensions of one metric, read from its own recent rows and added to the catalog. The
// catalog's reads cover every metric at once, so a busy installation can fill the RAW read with
// other metrics' rows, and a label first written today is not in the DAY tier until the day is
// rolled up - which together hide a dimension that has just been added, exactly when somebody
// opens the editor to use it.
void EmoClient::fetchMetricLabels(const QString &metricName, const int limit) {
    if (metricName.isEmpty()) return;

    QJsonObject body;
    body["name"] = metricName;
    body["limit"] = limit;
    body["resolution"] = QStringLiteral("RAW");

    m_base->post("emo", "list", body, true,
         [this](const QJsonObject &response) {
             mergeCatalog(response.value("items").toArray());
         },
         [this](const QString &message) {
             emit catalogFailed(message);
         });
}

// ── Saved dashboards ─────────────────────────────────────────────────────────
//
// Thin by design: EMO owns what a dashboard is keyed by and who it belongs to, so there is nothing
// to decide on this side beyond turning a QVariantMap into JSON and back. In particular none of
// these sends a user id - see EmoClient.h.

void EmoClient::saveDashboard(const QString &name, const QVariantMap &dashboard) {

    QJsonObject body;
    body["name"] = name;
    body["dashboard"] = QJsonObject::fromVariantMap(dashboard);

    m_base->post("emo", "save-dashboard", body, true,
         [this, name](const QJsonObject &) {
             emit dashboardSaved(name);
         },
         [this, name](const QString &message) {
             emit dashboardSaveFailed(name, message);
         });
}

void EmoClient::loadDashboard(const QString &name) {

    QJsonObject body;
    body["name"] = name;

    m_base->post("emo", "get-dashboard", body, true,
         [this, name](const QJsonObject &response) {
             const auto layout = response.value("dashboard").toObject();
             // An answer with no layout in it is a failure rather than an empty dashboard: opening
             // it would replace the wall on screen with nothing, which is indistinguishable from
             // having deleted it.
             if (layout.isEmpty()) {
                 emit dashboardLoadFailed(name, QStringLiteral("The server returned no layout for \"%1\".").arg(name));
                 return;
             }
             emit dashboardLoaded(name, layout.toVariantMap());
         },
         [this, name](const QString &message) {
             emit dashboardLoadFailed(name, message);
         });
}

void EmoClient::listDashboards() {

    m_base->post("emo", "list-dashboards", QJsonObject{}, true,
         [this](const QJsonObject &response) {
             QVariantList items;
             for (const auto &item: response.value("items").toArray()) {
                 items.append(item.toObject().toVariantMap());
             }
             emit dashboardsListed(items);
         },
         [this](const QString &message) {
             emit dashboardsListFailed(message);
         });
}

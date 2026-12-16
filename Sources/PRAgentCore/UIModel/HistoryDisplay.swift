import Foundation

extension HistoryStore.HistoryRow {
    /// What the History verdict column shows: who approved wins over the last run verdict.
    public var verdictLabel: String {
        if autoApproved { return "auto-approved" }
        if approvedBy == .other { return "approved by someone else" }
        return verdict ?? ""
    }
}

/// Opens History rows on GitHub; the PR cell, the row menu and double-click all call it.
/// A repeat within `repeatInterval` is dropped, so a double-click on the PR link opens one tab.
@MainActor
public final class HistoryOpener {
    private let repeatInterval: TimeInterval
    private let now: () -> Date
    private let openURL: (URL) -> Void
    private var last: (ids: Set<HistoryStore.HistoryRow.ID>, at: Date)?

    public init(repeatInterval: TimeInterval, now: @escaping () -> Date = Date.init, openURL: @escaping (URL) -> Void) {
        self.repeatInterval = repeatInterval
        self.now = now
        self.openURL = openURL
    }

    public func open(_ ids: Set<HistoryStore.HistoryRow.ID>, in rows: [HistoryStore.HistoryRow]) {
        let at = now()
        if let last, last.ids == ids, at.timeIntervalSince(last.at) <= repeatInterval { return }
        last = (ids, at)
        for row in rows where ids.contains(row.id) { openURL(row.key.url) }
    }
}

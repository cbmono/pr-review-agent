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
public struct HistoryOpener {
    private let openURL: (URL) -> Void

    public init(openURL: @escaping (URL) -> Void) { self.openURL = openURL }

    public func open(_ ids: Set<HistoryStore.HistoryRow.ID>, in rows: [HistoryStore.HistoryRow]) {
        for row in rows where ids.contains(row.id) { openURL(row.key.url) }
    }
}

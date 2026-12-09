import Foundation

extension HistoryStore.HistoryRow {
    /// What the History verdict column shows: who approved wins over the last run verdict.
    public var verdictLabel: String {
        if autoApproved { return "auto-approved" }
        if approvedBy == .other { return "approved by someone else" }
        return verdict ?? ""
    }
}

import AppKit
import PRAgentCore
import SwiftUI

/// Every PR the agent has seen; read-only, opens its own database connection.
struct HistoryView: View {
    private typealias Row = HistoryStore.HistoryRow
    private static let rowCap = 1000

    private struct LoadKey: Equatable {
        var search: String
        var tick: Int
    }

    @State private var rows: [HistoryStore.HistoryRow] = []
    @State private var search = ""
    @State private var selection = Set<HistoryStore.HistoryRow.ID>()
    @State private var loadError: String?
    @State private var truncated = false
    @State private var refreshTick = 0
    @State private var opener = HistoryOpener(repeatInterval: NSEvent.doubleClickInterval) { NSWorkspace.shared.open($0) }

    private static let berlinTime = Date.FormatStyle(timeZone: AnalyticsShaper.berlin).day().month(.abbreviated).hour(.twoDigits(amPM: .omitted)).minute()

    var body: some View {
        VStack(spacing: 0) {
            summary.padding([.horizontal, .top], 16).padding(.bottom, 12)
            table
        }
        .searchable(text: $search, prompt: "Search PR, title or author")
        .toolbar {
            // Toolbar buttons are icon-only by default; this icon reads like Refresh, so show the title.
            Button("Re-review", systemImage: "arrow.triangle.2.circlepath") { reReview(selection) }
                .labelStyle(.titleAndIcon)
                .help(selection.count == 1 ? "Re-review the selected PR" : "Select one PR to re-review it")
                .disabled(selection.count != 1)
            Button("Refresh", systemImage: "arrow.clockwise") { refreshTick += 1 }
        }
        // A re-review changes the menu snapshot; reload so the row's state follows without Refresh.
        .onChange(of: AppModel.shared.snapshot) { refreshTick += 1 }
        // Cancelled when the search or a refresh changes; `load` drops a result that finished after that.
        .task(id: LoadKey(search: search, tick: refreshTick)) {
            if !search.isEmpty { try? await Task.sleep(for: .milliseconds(200)) }
            if !Task.isCancelled { await load() }
        }
        .frame(minWidth: 900, minHeight: 480)
    }

    /// Totals for the rows shown, so they follow the search.
    private var summary: some View {
        let approved = rows.filter { $0.state == .approved }.count
        let requested = rows.filter { $0.everRequestedChanges }.count
        let blocked = rows.filter { $0.state == .changesRequested }.count
        let needsYou = rows.filter { $0.state == .escalated }.count
        let merged = rows.filter(\.merged).count
        let tokens = rows.reduce(0) { $0 + $1.tokens }
        return TileRow(minWidth: 170) {
            StatTile(title: "PRs", value: rows.count.formatted(), symbol: "arrow.triangle.pull", color: .accentColor)
            StatTile(title: "Approved", value: approved.formatted(), symbol: "checkmark", color: .green)
            StatTile(title: "Merged", value: merged.formatted(), symbol: "arrow.triangle.merge", color: .indigo)
            StatTile(
                title: "Changes requested · \(blocked) still open", value: requested.formatted(), symbol: "text.bubble.fill",
                color: .purple)
            StatTile(title: "Needs you", value: needsYou.formatted(), symbol: "exclamationmark", color: .red)
            StatTile(title: "Tokens", value: tokens.formatted(.number.notation(.compactName)), symbol: "sparkles", color: .indigo)
        }
    }

    private var table: some View {
        Table(rows, selection: $selection) {
            TableColumn("PR") { (row: Row) in
                HStack(spacing: 8) {
                    IconBadge(symbol: row.state.symbol, color: row.state.color, size: 18)
                    Button { opener.open([row.id], in: rows) } label: {
                        Text(verbatim: "\(row.key.repo) #\(row.key.number)").fontWeight(.medium)
                    }
                    .buttonStyle(.link)
                    .pointerStyle(.link)
                }
                .help(row.key.url.absoluteString)
            }
            .width(min: 170, ideal: 210)
            TableColumn("Title") { (row: Row) in
                VStack(alignment: .leading, spacing: 2) {
                    Text(row.title).lineLimit(1)
                    if let failure = row.failure {
                        Text(failure).font(.caption).foregroundStyle(.red).lineLimit(2).help(failure)
                    }
                }
            }
            .width(min: 140, ideal: 200)
            TableColumn("Author") { (row: Row) in Text(row.author).foregroundStyle(.secondary).lineLimit(1) }.width(min: 70, ideal: 90)
            TableColumn("Verdict") { (row: Row) in Text(row.verdictLabel).foregroundStyle(.secondary).lineLimit(1) }.width(min: 80, ideal: 110)
            Group {
                TableColumn("Rounds") { (row: Row) in count(row.rounds) }.width(50)
                TableColumn("Runs") { (row: Row) in count(row.claudeRuns) }.width(40)
                TableColumn("Tokens") { (row: Row) in Text(row.tokens.formatted(.number.notation(.compactName))).monospacedDigit() }.width(56)
                TableColumn("Comments") { (row: Row) in count(row.commentsPosted) }.width(68)
                TableColumn("Approved") { (row: Row) in
                    HStack(spacing: 4) {
                        Text(approvedAt(row))
                        if let by = row.approvedBy { Text("· \(by.rawValue)").foregroundStyle(.secondary) }
                    }
                    .lineLimit(1)
                }
                .width(min: 120, ideal: 150)
                TableColumn("State") { (row: Row) in
                    HStack(spacing: 4) {
                        Pill(text: row.state.label, color: row.state.color)
                        if let skip = row.skipReason {
                            Pill(text: skip.label, color: .gray)
                        } else if row.closedAt != nil, row.state != .closed {
                            Pill(text: row.merged ? "Merged" : "Closed", color: row.merged ? .indigo : .gray)
                        } else if row.state == .closed, row.merged {
                            Pill(text: "Merged", color: .indigo)
                        }
                    }
                }
                .width(min: 120, ideal: 190)
            }
        }
        .tableStyle(.inset(alternatesRowBackgrounds: true))
        .contextMenu(forSelectionType: HistoryStore.HistoryRow.ID.self) { ids in
            if ids.count == 1 {
                Button("Open in browser") { opener.open(ids, in: rows) }
                Button("Re-review") { reReview(ids) }
            }
        } primaryAction: { ids in
            opener.open(ids, in: rows)
        }
        .overlay {
            if let loadError {
                ContentUnavailableView("History unavailable", systemImage: "exclamationmark.triangle", description: Text(loadError))
            } else if rows.isEmpty {
                ContentUnavailableView(search.isEmpty ? "No PRs yet" : "No matches", systemImage: "clock")
            }
        }
        .safeAreaInset(edge: .bottom) {
            if truncated {
                Text("Showing the newest \(Self.rowCap.formatted()) PRs; narrow the search to see others.")
                    .font(.caption).foregroundStyle(.secondary).padding(6)
            }
        }
    }

    private func reReview(_ ids: Set<Row.ID>) {
        guard ids.count == 1, let row = rows.first(where: { ids.contains($0.id) }) else { return }
        AppModel.shared.perform(.reReview, on: row.key)
    }

    private func count(_ n: Int) -> some View { Text(n.formatted()).monospacedDigit() }

    private func approvedAt(_ row: Row) -> String {
        row.approvedAt.map { $0.formatted(Self.berlinTime) } ?? ""
    }

    private func load() async {
        let term = search
        let path = AppPaths.standard(home: FileManager.default.homeDirectoryForCurrentUser).database.path
        let result = await Task.detached { () -> Result<[HistoryStore.HistoryRow], Error> in
            Result {
                let db = try Database(path: path, readOnly: true)
                return try HistoryStore(db: db).historyRows(search: term)
            }
        }.value
        guard !Task.isCancelled else { return }
        switch result {
        case .success(let loaded):
            rows = Array(loaded.prefix(Self.rowCap))
            truncated = loaded.count > Self.rowCap
            loadError = nil
        case .failure(let error):
            rows = []
            truncated = false
            loadError = error.localizedDescription
        }
    }
}

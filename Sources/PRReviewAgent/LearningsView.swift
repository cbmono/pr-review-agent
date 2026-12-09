import PRAgentCore
import SwiftUI

/// The Learnings pane: what the agent learned from settled threads, grouped by repo. Changes save at once.
struct LearningsView: View {
    let store: LearningStore?
    @State private var learnings: [Learning] = []
    /// Edited text not yet saved, by learning id.
    @State private var edits: [Int64: String] = [:]
    @State private var error: String?

    /// Read when the pane opens; the pane is rebuilt each time it is selected.
    init(store: LearningStore?) {
        self.store = store
        do { _learnings = State(initialValue: try store?.all() ?? []) } catch {
            _error = State(initialValue: "Could not read learnings: \(error)")
        }
    }

    var body: some View {
        if store == nil {
            Section { Text("Learnings are unavailable: the database did not open.").foregroundStyle(.secondary) }
        } else {
            if let error { Section { Notice(symbol: "exclamationmark.triangle.fill", text: error, color: .red) } }
            let shown = learnings.filter { !$0.deleted }
            if shown.isEmpty {
                Section {
                    Text("Nothing learned yet. The agent learns when a finding is refuted, when it accepts the author's reasoning, and when you press Author is right.")
                        .foregroundStyle(.secondary)
                }
            }
            ForEach(Self.scopes(shown), id: \.self) { scope in
                Section(scope == Learning.global ? "All repos" : scope) {
                    ForEach(shown.filter { $0.scope == scope }) { row($0) }
                }
            }
        }
    }

    private func row(_ l: Learning) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            TextField("Learning", text: Binding(get: { edits[l.id] ?? l.text }, set: { edits[l.id] = $0 }), axis: .vertical)
                .onSubmit { save(l) }
                .foregroundStyle(l.enabled ? .primary : .secondary)
            HStack(spacing: 8) {
                if let area = l.area { Text(area.title).font(.caption).foregroundStyle(.secondary) }
                Text(l.updatedAt, format: .dateTime.day().month().year()).font(.caption).foregroundStyle(.tertiary)
                if let by = l.retiredBy {
                    Text("retired by \(Self.short(by))").font(.caption).foregroundStyle(.orange)
                }
                ForEach(Array(l.sources.enumerated()), id: \.offset) { _, s in
                    Link(LearningCitation.label(s), destination: s.url).font(.caption)
                }
            }
            HStack(spacing: 8) {
                if let text = edits[l.id], text != l.text { Button("Save") { save(l) } }
                Button(l.enabled ? "Disable" : "Enable") { run { try $0.setEnabled(l.id, !l.enabled) } }
                if !l.isGlobal { Button("Make global") { run { try $0.makeGlobal(l.id) } } }
                Button("Delete", role: .destructive) { run { try $0.delete(l.id) } }
            }
            .controlSize(.small)
        }
        .padding(.vertical, 2)
    }

    private func save(_ l: Learning) {
        guard let text = edits[l.id], text != l.text else { return }
        run { try $0.edit(l.id, text: text) }
    }

    private func run(_ change: (LearningStore) throws -> Void) {
        guard let store else { return }
        do { try change(store) } catch { self.error = "Could not save: \(error)" }
        reload()
    }

    private func reload() {
        guard let store else { return }
        do {
            learnings = try store.all()
            edits = [:]
            error = nil
        } catch { self.error = "Could not read learnings: \(error)" }
    }

    /// Repos in name order, then the global ones.
    private static func scopes(_ learnings: [Learning]) -> [String] {
        let scopes = Set(learnings.map(\.scope))
        return scopes.filter { $0 != Learning.global }.sorted() + (scopes.contains(Learning.global) ? [Learning.global] : [])
    }

    /// "acme/monorepo#4500" → "monorepo#4500".
    private static func short(_ prKey: String) -> String {
        prKey.split(separator: "/").last.map(String.init) ?? prKey
    }
}

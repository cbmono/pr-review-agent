import PRAgentCore
import SwiftUI

/// The Learnings pane: what the agent learned from settled threads, grouped by date, repo or category, with search
/// and filters. Changes save at once.
struct LearningsView: View {
    let store: LearningStore?
    @State private var learnings: [Learning] = []
    /// Edited text not yet saved, by learning id.
    @State private var edits: [Int64: String] = [:]
    @State private var error: String?
    @State private var search = ""
    /// Disabled on this visit: stays on screen until the pane reloads.
    @State private var kept: Set<Int64> = []
    @AppStorage("learnings.groupBy") private var grouping: LearningGrouping = .date
    /// "" = every repo.
    @AppStorage("learnings.repo") private var repo = ""
    @AppStorage("learnings.showDisabled") private var showDisabled = false

    /// Read when the pane opens; the pane is rebuilt each time it is selected.
    init(store: LearningStore?) {
        self.store = store
        do { _learnings = State(initialValue: try store?.all() ?? []) } catch {
            _error = State(initialValue: "Could not read learnings: \(error)")
        }
    }

    private var filter: LearningFilter {
        LearningFilter(search: search, repo: repo.isEmpty ? nil : repo, showDisabled: showDisabled, kept: kept)
    }

    private static var calendar: Calendar {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = .current
        c.locale = .current
        c.firstWeekday = 2
        return c
    }

    var body: some View {
        if store == nil {
            Section { Text("Learnings are unavailable: the database did not open.").foregroundStyle(.secondary) }
        } else {
            if let error { Section { Notice(symbol: "exclamationmark.triangle.fill", text: error, color: .red) } }
            if learnings.allSatisfy(\.deleted) {
                Section {
                    Text("Nothing learned yet. The agent learns when a finding is refuted, when it accepts the author's reasoning, and when you press Author is right.")
                        .foregroundStyle(.secondary)
                }
            } else {
                controls
                let sections = LearningsBrowser.sections(learnings, grouping: grouping, filter: filter, now: Date(), calendar: Self.calendar)
                if sections.isEmpty {
                    Section { Text("No learnings match.").foregroundStyle(.secondary) }
                }
                ForEach(sections) { section in
                    Section("\(section.title) (\(section.learnings.count))") {
                        ForEach(section.learnings) { row($0) }
                    }
                }
            }
        }
    }

    private var controls: some View {
        Section {
            TextField("Search", text: $search, prompt: Text("Search text, repo or PR"))
                .labelsHidden()
                .multilineTextAlignment(.leading)
            Picker("Group by", selection: $grouping) {
                ForEach(LearningGrouping.allCases, id: \.self) { Text($0.title).tag($0) }
            }
            .pickerStyle(.segmented)
            Picker("Repo", selection: $repo) {
                Text("All").tag("")
                ForEach(LearningsBrowser.scopes(learnings), id: \.self) { Text(LearningsBrowser.scopeLabel($0)).tag($0) }
            }
            Toggle("Show disabled", isOn: $showDisabled)
        } footer: {
            let hidden = LearningsBrowser.hiddenCount(learnings, filter: filter)
            if hidden > 0 { Text("\(hidden) disabled hidden").foregroundStyle(.secondary) }
        }
    }

    private func row(_ l: Learning) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Text(LearningsBrowser.scopeLabel(l.scope)).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                if let area = l.area { Text(area.title).font(.caption).foregroundStyle(.secondary) }
                Text(Self.dates(l)).font(.caption).foregroundStyle(.tertiary)
                if let by = l.retiredBy {
                    Text("retired by \(Self.short(by))").font(.caption).foregroundStyle(.orange)
                }
                ForEach(Array(l.sources.enumerated()), id: \.offset) { _, s in
                    Link(LearningCitation.label(s), destination: s.url).font(.caption)
                }
            }
            TextField("Learning", text: Binding(get: { edits[l.id] ?? l.text }, set: { edits[l.id] = $0 }), axis: .vertical)
                .labelsHidden()
                .multilineTextAlignment(.leading)
                .frame(maxWidth: .infinity, alignment: .leading)
                .onSubmit { save(l) }
                .foregroundStyle(l.enabled ? .primary : .secondary)
            HStack(spacing: 8) {
                if let text = edits[l.id], text != l.text { Button("Save") { save(l) } }
                Button(l.enabled ? "Disable" : "Enable") {
                    if l.enabled { kept.insert(l.id) }
                    run { try $0.setEnabled(l.id, !l.enabled) }
                }
                if !l.isGlobal { Button("Make global") { run { try $0.makeGlobal(l.id) } } }
                Button("Delete", role: .destructive) { run { try $0.delete(l.id) } }
            }
            .controlSize(.small)
        }
        .padding(.vertical, 2)
    }

    /// "learned 10 Dec", plus ", updated 11 Dec" when it changed on a later day.
    private static func dates(_ l: Learning) -> String {
        let format = Date.FormatStyle.dateTime.day().month(.abbreviated)
        let learned = "learned \(l.createdAt.formatted(format))"
        guard !calendar.isDate(l.updatedAt, inSameDayAs: l.createdAt), l.updatedAt > l.createdAt else { return learned }
        return learned + ", updated \(l.updatedAt.formatted(format))"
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

    /// "acme/monorepo#4500" → "monorepo#4500".
    private static func short(_ prKey: String) -> String {
        prKey.split(separator: "/").last.map(String.init) ?? prKey
    }
}

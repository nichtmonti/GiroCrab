#if os(macOS)
import SwiftUI
import GiroCrabCore

/// Checks and orders the categories of a MoneyMoney database before the import (#2260):
/// the tree by target group, conflicts in red, per category its group (or account group,
/// "Objekt") and name, with what its bookings look like to tell duplicates apart.
/// Design: `docs/MONEYMONEY_CATEGORY_TREE_UI.md`.
struct MoneyMoneyCategoryTreeEditor: View {
    @Binding var tree: MoneyMoneyCategoryTree
    /// The database's accounts: names and account groups for the booking context.
    let accounts: [MoneyMoneyDbAccount]
    @Environment(\.dismiss) private var dismiss
    @Environment(\.textScale) private var textScale
    @State private var onlyConflicts = false
    /// The category whose name field is being edited: it stays in the list while
    /// "Nur Konflikte" is on, even once its new name has solved the conflict.
    @FocusState private var editingName: Int64?
    /// Groups folded by the user (all are open at first).
    @State private var folded = Set<String>()
    /// The category the "Neue Gruppe …" prompt is for.
    @State private var newGroupFor: Int64?
    @State private var newGroupName = ""

    /// The value of the "Gruppe / Objekt" picker.
    enum Target: Hashable { case top, group([String]), newGroup }

    var body: some View {
        let conflicts = tree.conflicts
        VStack(alignment: .leading, spacing: 12) {
            ImportAssistantHeader(title: String(localized: "Kategorien prüfen und ordnen"),
                                  subtitle: String(localized: "Kategorien mit demselben Namen in derselben Gruppe lassen sich nicht übernehmen. Verschieben oder benennen Sie sie um; Buchungen, Regel und Farbe gehen mit."),
                                  symbol: "list.bullet.indent")
            HStack {
                Toggle("Nur Konflikte", isOn: $onlyConflicts)
                    .toggleStyle(.checkbox)
                Spacer()
                if conflicts.isEmpty {
                    Label("Keine Konflikte", systemImage: "checkmark.circle.fill")
                        .appFont(.callout).foregroundStyle(Theme.inflow)
                } else {
                    Label("Konflikte: \(conflicts.count)", systemImage: "exclamationmark.triangle.fill")
                        .appFont(.callout).foregroundStyle(Theme.negative)
                    Button("Vorschlag übernehmen") { tree.applySuggestions() }
                        .help("Benennt doppelte Kategorien eindeutig um, etwa „Strom (2)“. Die Namen lassen sich danach ändern.")
                }
            }
            List {
                ForEach(tree.sections(onlyConflicts: onlyConflicts,
                                      keeping: editingName.map { [$0] } ?? [])) { section in
                    DisclosureGroup(isExpanded: expanded(section.id)) {
                        ForEach(section.entries) { row($0, conflict: conflicts.contains($0.id)) }
                    } label: {
                        sectionLabel(section)
                    }
                }
            }
            .listStyle(.inset)
            .overlay {
                if onlyConflicts && conflicts.isEmpty && editingName == nil {
                    ContentUnavailableView("Keine Konflikte", systemImage: "checkmark.circle")
                }
            }
            HStack {
                Spacer()
                Button("Fertig") { dismiss() }
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 720 * textScale, height: 580)
        .alert("Neue Gruppe", isPresented: Binding(get: { newGroupFor != nil }, set: { if !$0 { newGroupFor = nil } })) {
            TextField("Name der Gruppe", text: $newGroupName)
            Button("Abbrechen", role: .cancel) { newGroupFor = nil }
            Button("Anlegen") {
                let group = MoneyMoneyCategoryTree.split(newGroupName)
                if let id = newGroupFor, !group.contains("") { tree.setGroup(group, for: id) }
                newGroupFor = nil
            }
        } message: {
            Text("Untergruppen mit „›“ trennen, etwa „Haus › Garten“.")
        }
    }

    // MARK: - Rows

    private func expanded(_ id: String) -> Binding<Bool> {
        Binding(get: { !folded.contains(id) },
                set: { open in if open { folded.remove(id) } else { folded.insert(id) } })
    }

    @ViewBuilder
    private func sectionLabel(_ s: MoneyMoneyCategoryTree.Section) -> some View {
        HStack(spacing: 6) {
            if s.group.isEmpty {
                Text("Oberste Ebene").appFont(.body, weight: .semibold)
            } else {
                Text(MoneyMoneyCategoryTree.title(s.group)).appFont(.body, weight: .semibold)
                    .sensitive(.categoryNames)
            }
            Text("\(s.entries.count)").appFont(.caption, monospacedDigit: true).foregroundStyle(Theme.secondary)
                .sensitive(.amounts)
        }
    }

    private func row(_ e: MoneyMoneyCategoryTree.Entry, conflict: Bool) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Image(systemName: conflict ? "exclamationmark.triangle.fill" : "folder")
                    .foregroundStyle(conflict ? Theme.negative : Theme.secondary)
                    .help(conflict ? String(localized: "Eine andere Kategorie oder Gruppe hat denselben Pfad.") : "")
                    .accessibilityLabel(conflict ? Text("Konflikt") : Text("Kategorie"))
                TextField("Name", text: Binding(get: { tree.entry(e.id)?.name ?? "" },
                                                set: { tree.setName($0, for: e.id) }))
                    .focused($editingName, equals: e.id)
                    .textFieldStyle(.roundedBorder)
                    .foregroundStyle(conflict ? Theme.negative : Theme.text)
                    .sensitive(.categoryNames)
                groupPicker(e)
                    .frame(width: 230 * textScale)
            }
            context(e.category)
                .padding(.leading, 26)
        }
        .padding(.vertical, 3)
    }

    private func groupPicker(_ e: MoneyMoneyCategoryTree.Entry) -> some View {
        let groups = tree.groupChoices
        let groupKeys = Set(groups.map { $0.map { $0.lowercased() } })
        let objects = accountGroups.filter { !groupKeys.contains($0.map { $0.lowercased() }) }
        let selection = Binding<Target>(
            get: { e.group.isEmpty ? .top : .group(MoneyMoneyCategoryTree.trimmed(e.group)) },
            set: { target in
                switch target {
                case .top: tree.setGroup([], for: e.id)
                case .group(let g): tree.setGroup(g, for: e.id)
                case .newGroup:
                    newGroupName = ""
                    newGroupFor = e.id
                }
            })
        return Picker("Gruppe / Objekt", selection: selection) {
            Text("Oberste Ebene").tag(Target.top)
            if !groups.isEmpty {
                Section("Gruppen") {
                    ForEach(groups, id: \.self) { Text(MoneyMoneyCategoryTree.title($0)).tag(Target.group($0)) }
                }
            }
            if !objects.isEmpty {
                Section("Objekte (Kontogruppen)") {
                    ForEach(objects, id: \.self) { Text(MoneyMoneyCategoryTree.title($0)).tag(Target.group($0)) }
                }
            }
            Divider()
            Text("Neue Gruppe …").tag(Target.newGroup)
        }
        .labelsHidden()
        .sensitive(e.group.isEmpty ? [] : .labels)
    }

    /// Account groups of the database, offered as groups ("Objekte": a house, a car …).
    private var accountGroups: [[String]] {
        var seen = Set<String>()
        return accounts.map(\.groupName).filter { !$0.isEmpty && seen.insert($0).inserted }
            .map(MoneyMoneyCategoryTree.split)
    }

    /// What the category's bookings look like: count, period, account groups, counterparties.
    @ViewBuilder
    private func context(_ c: MoneyMoneyDbCategory) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 4) {
                Text("Buchungen: \(c.bookingCount)").sensitive(.amounts)
                if let first = Self.day(c.firstDate), let last = Self.day(c.lastDate) {
                    Text(verbatim: "·")
                    Text(verbatim: "\(first) – \(last)")
                }
                if c.hasRule {
                    Text(verbatim: "·")
                    Text("mit Regel")
                }
            }
            let groups = Self.accountGroupCounts(c, accounts: accounts)
            if !groups.isEmpty {
                Text(groups.map { "\($0.name) (\($0.count))" }.joined(separator: ", "))
                    .sensitive([.personal, .amounts])
            }
            if !c.counterparties.isEmpty {
                Text("Häufig: \(c.counterparties.joined(separator: ", "))")
                    .sensitive()
            }
        }
        .appFont(.caption)
        .foregroundStyle(Theme.secondary)
        .lineLimit(1)
        .truncationMode(.tail)
    }

    /// Bookings per account group, most first; an account without group counts by its name.
    static func accountGroupCounts(_ c: MoneyMoneyDbCategory, accounts: [MoneyMoneyDbAccount]) -> [(name: String, count: UInt32)] {
        var order: [String] = [], counts: [String: UInt32] = [:]
        for a in c.accounts {
            guard let acc = accounts.first(where: { $0.mmId == a.mmId }) else { continue }
            let name = acc.groupName.isEmpty ? acc.name : acc.groupName
            if counts[name] == nil { order.append(name) }
            counts[name, default: 0] += a.bookingCount
        }
        // most first; equal counts keep the core's order (most bookings of one account first)
        return order.enumerated().sorted { a, b in
            let (ca, cb) = (counts[a.element] ?? 0, counts[b.element] ?? 0)
            return ca != cb ? ca > cb : a.offset < b.offset
        }.map { (name: $0.element, count: counts[$0.element] ?? 0) }
    }

    /// "2026-03-06" → the user's short date.
    private static func day(_ iso: String?) -> String? {
        guard let iso, let date = isoDay.date(from: iso) else { return nil }
        return date.formatted(date: .numeric, time: .omitted)
    }

    private static let isoDay: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd"
        return f
    }()
}
#endif

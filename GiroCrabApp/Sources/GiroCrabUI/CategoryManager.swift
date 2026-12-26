import SwiftUI
import GiroCrabCore

/// Sheet "Kategorien bearbeiten …" of the main window (sidebar header, View menu,
/// command palette; #2596): the category editor below, built like the group editor.
/// Changes apply immediately – "Fertig" only closes the sheet. Design page: `docs/KATEGORIEN_UI.md`.
struct CategoryManagerSheet: View {
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        #if os(macOS)
        VStack(spacing: 0) {
            CategoryManagerEditor()
            Divider()
            HStack {
                Spacer()
                Button("Fertig") { dismiss() }
                    .keyboardShortcut(.defaultAction)
            }
            .padding(12)
        }
        .desktopFrame(width: 740, height: 620)
        #else
        NavigationStack {
            CategoryManagerEditor()
                .navigationTitle("Kategorien")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Fertig") { dismiss() } } }
        }
        #endif
    }
}

/// The rows of the editor's list.
@MainActor
enum CategoryManagerList {
    /// All categories in tree order (sub-categories are always listed, never folded away). While
    /// searching: the categories whose name matches, plus the ones above them so a hit keeps its place.
    static func rows(_ categories: [GiroCrabCore.Category], query: String) -> [GiroCrabCore.Category] {
        guard !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return categories }
        let byID = Dictionary(categories.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        var keep: Set<Int64> = []
        for c in categories where AppModel.sidebarTextMatches(c.name, query: query) {
            var next: Int64? = c.id
            while let id = next, keep.insert(id).inserted { next = byID[id]?.parentId }
        }
        return categories.filter { keep.contains($0.id) }
    }
}

/// The category editor: tree list with +/− below it (macOS: details beside it; iOS: pushed).
struct CategoryManagerEditor: View {
    @Environment(AppModel.self) private var model
    @State private var selection: Int64?
    @State private var search = ""
    @State private var deleting: GiroCrabCore.Category?

    private var isSearching: Bool { !search.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    private var rows: [GiroCrabCore.Category] { CategoryManagerList.rows(model.categories, query: search) }
    private var selected: GiroCrabCore.Category? { selection.flatMap { id in model.categories.first { $0.id == id } } }

    var body: some View {
        content
            .onAppear { if selection == nil { selection = model.categories.first?.id } }
            .onChange(of: model.categories.map(\.id)) { old, new in
                // select a category just created here; leave a deleted one
                if let added = new.first(where: { !old.contains($0) }) {
                    selection = added
                } else if let s = selection, !new.contains(s) {
                    selection = new.first
                }
            }
            .confirmationDialog(
                deleting.map { Text("Kategorie „\($0.name)“ löschen?") } ?? Text(verbatim: ""),
                isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }),
                titleVisibility: .visible, presenting: deleting
            ) { c in
                Button("Löschen", role: .destructive) { model.deleteCategory(c.id) }
                Button("Abbrechen", role: .cancel) {}
            } message: { _ in
                Text("Die Kategorie wird samt ihren Unterkategorien und Regeln unwiderruflich gelöscht. Zugeordnete Buchungen bleiben erhalten und stehen danach ohne Kategorie da.")
            }
    }

    /// New main category; it gets selected, so its name can be changed right away.
    private func createMainCategory() {
        model.createCategory(name: String(localized: "Neue Hauptkategorie"), parent: nil,
                             symbol: SymbolCatalog.defaultCategorySymbol, color: CategoryDetailEditor.defaultColor)
    }

    private var footer: LocalizedStringKey {
        model.categories.isEmpty
            ? "Mit Kategorien ordnen Sie Ihre Buchungen, z. B. nach Wohnen, Mobilität oder Freizeit."
            : "Reihenfolge und Ebene per Ziehen ändern: auf den Rand einer Zeile legen (davor/danach) oder in die Mitte (darunter)."
    }

    private var searchField: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass").appFont(.caption).foregroundStyle(Theme.tertiary)
            TextField("Kategorie suchen …", text: $search)
                .textFieldStyle(.plain)
                #if os(iOS)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                #endif
            if !search.isEmpty {
                Button { search = "" } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(Theme.tertiary) }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Suche löschen")
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(Theme.tertiary.opacity(0.12), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Kategorien suchen")
    }

    #if os(macOS)
    private var content: some View {
        VStack(alignment: .leading, spacing: 12) {
            searchField
            HStack(alignment: .top, spacing: 20) {
                VStack(alignment: .leading, spacing: 8) {
                    VStack(spacing: 0) {
                        List(selection: $selection) {
                            ForEach(rows) { c in
                                CategoryManagerRow(category: c, dragEnabled: !isSearching).tag(c.id)
                            }
                        }
                        .listStyle(.plain)
                        .scrollContentBackground(.hidden)
                        .overlay {
                            if isSearching, rows.isEmpty {
                                Text("Keine Treffer").appFont(.caption).foregroundStyle(.secondary)
                            }
                        }
                        Divider()
                        // add/remove square buttons beneath the list (HIG: Buttons › Square buttons)
                        HStack(spacing: 0) {
                            Button { createMainCategory() } label: {
                                Image(systemName: "plus").frame(width: 26, height: 22).contentShape(Rectangle())
                            }
                            .help("Neue Hauptkategorie")
                            .accessibilityLabel("Neue Hauptkategorie")
                            Divider().frame(height: 16)
                            Button { deleting = selected } label: {
                                Image(systemName: "minus").frame(width: 26, height: 22).contentShape(Rectangle())
                            }
                            .disabled(selected == nil)
                            .help("Kategorie löschen …")
                            .accessibilityLabel("Kategorie löschen")
                            Spacer()
                        }
                        .buttonStyle(.borderless)
                        .padding(.horizontal, 2)
                    }
                    .background(Color(nsColor: .controlBackgroundColor))
                    .clipShape(RoundedRectangle(cornerRadius: 6))
                    .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Color(nsColor: .separatorColor)))
                    Text(footer)
                        .appFont(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(width: 260)
                Group {
                    if let id = selected?.id {
                        // the detail stays even when the search hides the category
                        CategoryDetailEditor(id: id).id(id)
                    } else {
                        ContentUnavailableView {
                            Label(model.categories.isEmpty ? "Noch keine Kategorien" : "Keine Kategorie ausgewählt", systemImage: "tag")
                        } description: {
                            Text(model.categories.isEmpty ? "Mit + legen Sie die erste Kategorie an." : "Wählen Sie links eine Kategorie aus.")
                        }
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .padding(20)
    }
    #else
    private var content: some View {
        List {
            Section {
                searchField
                    .listRowInsets(EdgeInsets(top: 8, leading: 16, bottom: 8, trailing: 16))
                    .listRowBackground(Color.clear)
            }
            Section {
                ForEach(rows) { c in
                    NavigationLink(value: c.id) { CategoryManagerRow(category: c, dragEnabled: false) }
                }
                .onDelete { idx in deleting = idx.first.map { rows[$0] } }
            } footer: {
                Text(footer).leadingFooter()
            }
            Section {
                Button("Neue Hauptkategorie", systemImage: "plus") { createMainCategory() }
            }
        }
        .navigationDestination(for: Int64.self) { CategoryDetailEditor(id: $0) }
    }
    #endif
}

/// A category in the editor's list: symbol, name, indented by its level. On macOS it can be dragged
/// and takes drops of other categories (the same moves as in the sidebar, #977).
private struct CategoryManagerRow: View {
    @Environment(AppModel.self) private var model
    @Environment(\.textScale) private var textScale
    let category: GiroCrabCore.Category
    let dragEnabled: Bool

    private var rowHeight: CGFloat { 28 * textScale }

    var body: some View {
        let row = HStack(spacing: 10) {
            Image(systemName: category.sfSymbol)
                .foregroundStyle(Color.readable(hex: category.colorHex))
                .frame(width: 22)
                .padding(.leading, CGFloat(category.depth) * 14)
            Text(category.name).lineLimit(1).sensitive(.categoryNames)
            Spacer(minLength: 4)
        }
        .frame(minHeight: rowHeight)
        #if os(macOS)
        // no reordering while a search hides rows: the drop place would be a guess
        if dragEnabled {
            row
                .draggable(GroupDrag.category(category.id))
                .onDrop(of: [.plainText], delegate: CategoryRowDrop(model: model, target: category.id, rowHeight: rowHeight))
        } else {
            row
        }
        #else
        row
        #endif
    }
}

/// A category dropped on a row of the editor: on the upper or lower fifth of the row it goes before or
/// after it, in the middle into it (only where the sidebar allows that too, else after it).
private struct CategoryRowDrop: DropDelegate {
    let model: AppModel
    let target: Int64
    let rowHeight: CGFloat

    func validateDrop(info: DropInfo) -> Bool {
        guard info.hasItemsConforming(to: [.plainText]) else { return false }
        return GroupDrag.draggedCategory.map { model.canDropCategory($0, on: target) } ?? false
    }

    func dropUpdated(info: DropInfo) -> DropProposal? { DropProposal(operation: .move) }

    func performDrop(info: DropInfo) -> Bool {
        let fraction = info.location.y / max(rowHeight, 1)
        var place: CategoryDropPlace = fraction < 0.2 ? .before : fraction > 0.8 ? .after : .into
        if place == .into, !model.categoryTakesDropInto(target) { place = .after }
        let (model, target, place0) = (model, target, place)
        for provider in info.itemProviders(for: [.plainText]) {
            _ = provider.loadObject(ofClass: NSString.self) { object, _ in
                guard let string = object as? String else { return }
                DispatchQueue.main.async { _ = model.dropCategory([string], onto: target, place: place0) }
            }
        }
        return true
    }
}

/// Details of one category: name, symbol and colour, parent, budget, role, order and deleting.
/// Every change goes through the same `AppModel` functions as the sidebar's context menu.
struct CategoryDetailEditor: View {
    /// Colour of a new main category (as in the "new category" sheet).
    static let defaultColor = "#7A808A"

    @Environment(AppModel.self) private var model
    @AppStorage(ViewLayout.budgetsKey) private var showBudgets = true
    let id: Int64
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var budget = ""
    /// What the fields were filled with (the model's value at that time): only a field that differs from it
    /// was edited here, so an untouched one never writes an old value over a newer one (e.g. from a sync).
    @State private var loadedName = ""
    @State private var loadedBudget = ""
    @State private var iconColorOpen = false
    /// Own dialog: one on the list can't appear while this detail is pushed on top of it (iOS).
    @State private var confirmDelete = false
    @FocusState private var focus: Field?
    private enum Field { case name, budget }

    private var category: GiroCrabCore.Category? { model.categories.first { $0.id == id } }

    var body: some View {
        if let c = category {
            Form {
                Section {
                    TextField("Name", text: $name)
                        .focused($focus, equals: .name)
                        .onSubmit(commitName)
                        .sensitive(.categoryNames) // the category's name
                    LabeledContent("Symbol & Farbe") {
                        Button { iconColorOpen = true } label: {
                            Image(systemName: c.sfSymbol)
                                .foregroundStyle(Color.readable(hex: c.colorHex))
                                .frame(width: 24, height: 22)
                                .background(RoundedRectangle(cornerRadius: 6).fill(Theme.accent.opacity(0.12)))
                                .contentShape(RoundedRectangle(cornerRadius: 6))
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(Text("Symbol & Farbe …"))
                        .capturablePopover(isPresented: $iconColorOpen, arrowEdge: .trailing) {
                            IconColorPopover(target: .category(id)).environment(model)
                        }
                    }
                }
                Section {
                    Picker("Übergeordnete Kategorie", selection: Binding<Int64?>(
                        get: { c.parentId },
                        set: { model.moveCategory(id, to: $0) }
                    )) {
                        Text("Oberste Ebene").tag(Int64?.none)
                        ForEach(model.categoryMoveTargets(for: id)) { t in
                            Text(verbatim: String(repeating: "\u{2003}", count: Int(t.depth)) + t.name).tag(Int64?.some(t.id))
                        }
                    }
                    .sensitive(.categoryNames) // another category's name
                    if showBudgets {
                        LabeledContent("Monatsbudget") {
                            HStack(spacing: 6) {
                                TextField(Money.plain(0), text: $budget)
                                    .multilineTextAlignment(.trailing)
                                    .appFont(.body, monospacedDigit: true)
                                    .frame(maxWidth: 110)
                                    .focused($focus, equals: .budget)
                                    .onSubmit(commitBudget)
                                Text("€ pro Monat").foregroundStyle(.secondary)
                            }
                            .sensitive(.amounts)
                        }
                    }
                    let choices = categoryRoleChoices(role: c.role, inheritedRole: c.inheritedRole, hasParent: c.parentId != nil)
                    // the core builds and localizes the entries (#931): shown as they are
                    Picker("Rolle in Auswertungen", selection: Binding(
                        get: { choices.first(where: \.selected)?.label ?? "" },
                        set: { label in
                            if let choice = choices.first(where: { $0.label == label }) { model.setCategoryRole(id, choice.role) }
                        }
                    )) {
                        ForEach(choices, id: \.label) { Text(verbatim: $0.label).tag($0.label) }
                    }
                }
                Section {
                    Button("Nach oben", systemImage: "arrow.up") { model.shiftCategory(id, by: -1) }
                        .disabled(!model.canShiftCategory(id, by: -1))
                    Button("Nach unten", systemImage: "arrow.down") { model.shiftCategory(id, by: 1) }
                        .disabled(!model.canShiftCategory(id, by: 1))
                    Button("Duplizieren", systemImage: "plus.square.on.square") { model.duplicateCategory(id) }
                    Button("Neue Unterkategorie", systemImage: "plus") {
                        model.createCategory(name: String(localized: "Neue Unterkategorie"), parent: id,
                                             symbol: SymbolCatalog.defaultCategorySymbol, color: c.colorHex)
                    }
                    Button("Kategorie löschen …", systemImage: "trash", role: .destructive) { confirmDelete = true }
                }
            }
            .formStyle(.grouped)
            .confirmationDialog(
                Text("Kategorie „\(c.name)“ löschen?"), isPresented: $confirmDelete, titleVisibility: .visible
            ) {
                Button("Löschen", role: .destructive) { model.deleteCategory(id) }
                Button("Abbrechen", role: .cancel) {}
            } message: {
                Text("Die Kategorie wird samt ihren Unterkategorien und Regeln unwiderruflich gelöscht. Zugeordnete Buchungen bleiben erhalten und stehen danach ohne Kategorie da.")
            }
            .onAppear {
                name = c.editName; loadedName = name
                budget = Self.budgetText(c); loadedBudget = budget
            }
            // a change from elsewhere (sync, sidebar menu) reaches the fields that were not edited here
            .onChange(of: c.editName) { _, new in
                if name == loadedName { name = new }
                loadedName = new
            }
            .onChange(of: c.budgetCents) { _, _ in
                let new = Self.budgetText(c)
                if budget == loadedBudget { budget = new }
                loadedBudget = new
            }
            .onChange(of: focus) { old, _ in
                // leaving a field applies it, like „Fertig“ would
                if old == .name { commitName() } else if old == .budget { commitBudget() }
            }
            .onDisappear { commitName(); commitBudget() }
        } else {
            #if os(iOS)
            // the category is gone (deleted here): leave the pushed detail instead of showing it blank
            Color.clear.onAppear { dismiss() }
            #endif
        }
    }

    private static func budgetText(_ c: GiroCrabCore.Category) -> String { c.budgetCents.map { Money.plain($0) } ?? "" }

    /// The cents a budget field means: empty = no budget (valid), an amount above zero, anything else is invalid.
    static func parsedBudget(_ text: String) -> (cents: Int64?, valid: Bool) {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if t.isEmpty { return (nil, true) }
        guard let cents = Money.parseCents(t), cents > 0 else { return (nil, false) }
        return (cents, true)
    }

    /// Writes the name only if it was edited here; an empty one is put back.
    private func commitName() {
        guard let c = category, name != loadedName else { return }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { name = c.editName; loadedName = name; return }
        if trimmed != c.editName { model.renameCategory(id, to: trimmed) }
        name = trimmed; loadedName = trimmed
    }

    /// Writes the budget only if it was edited here; anything that is not an amount above zero is put back.
    private func commitBudget() {
        guard let c = category, budget != loadedBudget else { return }
        let parsed = Self.parsedBudget(budget)
        guard parsed.valid else { budget = Self.budgetText(c); loadedBudget = budget; return }
        if parsed.cents != c.budgetCents { model.setBudget(parsed.cents, for: id) }
        loadedBudget = budget
    }
}

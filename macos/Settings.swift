import AppKit
import Combine
import ServiceManagement
import SwiftUI
import UniformTypeIdentifiers
#if SPARKLE
import Sparkle
#endif

/// State behind the Settings window. Every config change is saved and handed to `onChange` at once.
@MainActor
final class SettingsModel: ObservableObject {
    @Published var config: Config {
        didSet {
            guard config != oldValue else { return }
            config.save()
            onChange(config)
        }
    }
    @Published private(set) var launchAtLogin = SMAppService.mainApp.status == .enabled
    @Published private(set) var message: String?
    /// Positions of clicked rows among the list's top-level ones: ungrouped services, then groups.
    let topRowClicks = PassthroughSubject<Int, Never>()
    /// How many components each page has, by address, as last read; kept between launches so that the list shows
    /// them at once.
    @Published var componentTotals = UserDefaults.standard.dictionary(forKey: totalsKey) as? [String: Int] ?? [:] {
        didSet { UserDefaults.standard.set(componentTotals, forKey: Self.totalsKey) }
    }
    private static let totalsKey = "componentTotals"
    /// Services with a selected component gone from the page, so that the whole page counts.
    @Published var brokenSelections: Set<URL> = []
    /// Pages whose total was read since launch.
    private var totalsRead: Set<URL> = []
    #if SPARKLE
    var updater: SPUUpdater?
    #endif
    private let fetcher: StatusFetcher
    private let onChange: (Config) -> Void

    init(config: Config, fetcher: StatusFetcher, onChange: @escaping (Config) -> Void) {
        self.config = config
        self.fetcher = fetcher
        self.onChange = onChange
    }

    /// Shows `text` under Launch at Login, where the window's other errors go.
    /// `nil` clears it.
    func report(_ text: String?) { message = text }

    func setLaunchAtLogin(_ on: Bool) {
        do {
            if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
            message = nil
        } catch {
            message = "Launch at Login: \(error.localizedDescription)"
        }
        launchAtLogin = SMAppService.mainApp.status == .enabled
    }

    /// `true` when `text` is an address whose status feed answers 200, `false` when not, `nil` when it is no address.
    func probe(_ text: String) async -> Bool? {
        guard let url = ServiceConfig.pageURL(from: text) else { return nil }
        return await fetcher.answers(url)
    }

    /// Reads how many components a page has, for services that aren't polled; once per launch, unless it fails.
    func loadTotal(_ url: URL) async {
        // Rows scrolled past are not worth a request.
        try? await Task.sleep(nanoseconds: 300_000_000)
        guard !Task.isCancelled, !totalsRead.contains(url), let total = try? await fetcher.componentTotal(url) else { return }
        totalsRead.insert(url)
        if componentTotals[url.absoluteString] != total { componentTotals[url.absoluteString] = total }
    }

    /// What can be followed on the page at `text`; `nil` when it can't be read.
    func components(_ text: String) async -> [PageComponent]? {
        guard let url = ServiceConfig.pageURL(from: text) else { return nil }
        return try? await fetcher.components(url)
    }

    /// Adds or updates a service from the service sheet. A new or changed address must serve a readable status feed;
    /// an empty name takes the page's own.
    /// - Returns: why it was refused, or `nil` once saved.
    func save(_ draft: ServiceDraft) async -> String? {
        guard let url = ServiceConfig.pageURL(from: draft.address) else { return "Not a web address." }
        if url != draft.original, config.contains(url) { return "\(url.host ?? "") is already in the list." }
        var pageName: String?
        if url != draft.original {
            do {
                pageName = try await fetcher.pageName(url)
            } catch is DecodingError, FetchError.http(404) {
                return "\(url.host ?? "") is not a status page HealthBar can read."
            } catch {
                return "\(url.host ?? ""): \(error.localizedDescription)"
            }
        }
        // The config may have changed while the page was being read.
        if url != draft.original, config.contains(url) { return "\(url.host ?? "") is already in the list." }
        if let original = draft.original, !config.contains(original) { return "This service was deleted meanwhile." }
        let typed = draft.name.trimmingCharacters(in: .whitespaces)
        let name = typed.isEmpty ? (pageName ?? url.host ?? url.absoluteString) : typed
        var c = config
        if let original = draft.original, let old = (c.ungrouped + c.groups.flatMap(\.services)).first(where: { $0.url == original }) {
            c.replace(original, with: ServiceConfig(name: name, url: url, enabled: old.enabled, components: draft.components), inGroup: draft.group)
        } else {
            c.add(ServiceConfig(name: name, url: url, components: draft.components), toGroup: draft.group)
        }
        // Chosen anew, so not known to be broken until read.
        brokenSelections.remove(url)
        config = c
        return nil
    }

    func newGroup(named name: String) -> String {
        config.addGroup(named: name)
    }

    func renameGroup(_ id: String, to name: String) {
        guard let g = config.groups.firstIndex(where: { $0.id == id }) else { return }
        config.groups[g].name = name
    }

    /// Why `name` can't be used for the group `id` (`nil` for a new one): empty, or taken. `nil` if it can.
    func nameProblem(_ name: String, for id: String?) -> String? {
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        if trimmed.isEmpty { return "" }
        if config.groups.contains(where: { $0.id != id && $0.name.caseInsensitiveCompare(trimmed) == .orderedSame }) {
            return "A group with this name already exists."
        }
        return nil
    }
}

/// What the service sheet edits; `original` is the address of the service being edited, `nil` for a new one.
struct ServiceDraft: Identifiable {
    var original: URL?
    var address: String
    var name: String
    var group: String
    /// Ids of the followed components; `nil` follows the whole page.
    var components: [String]?
    var id: String { original?.absoluteString ?? "new" }
}

/// What the group sheet edits: `group` is the one being edited, `nil` for a new one.
private struct GroupDraft: Identifiable {
    var group: ServiceGroup?
    var id: String { group?.id ?? "new" }
}

struct SettingsView: View {
    @ObservedObject var model: SettingsModel
    /// Unfolded group ids; at first those with something enabled.
    @State private var expanded: Set<String>
    @State private var confirmation: Confirmation?
    /// Selected row: "s:" + a service's URL or "g:" + a group's id. Arrow keys move it once Tab reaches the list.
    @State private var selection: String?
    @FocusState private var listFocused: Bool
    @State private var editingGroup: GroupDraft?
    @State private var editing: ServiceDraft?
    /// What the search field holds; `filter` follows it after a pause in typing.
    @State private var query = ""
    @State private var filter = ""

    init(model: SettingsModel) {
        self.model = model
        let saved = UserDefaults.standard.stringArray(forKey: Self.expandedKey)
        _expanded = State(initialValue: Set(saved ?? model.config.groups.filter { $0.services.contains(where: \.enabled) }.map(\.id)))
    }

    /// Unfolded groups, kept between openings of the window.
    private static let expandedKey = "settingsExpandedGroups"

    private var allExpanded: Bool { model.config.groups.allSatisfy { expanded.contains($0.id) } }

    private var filtering: Bool { !filter.isEmpty }

    private func matches(_ service: ServiceConfig) -> Bool {
        !filtering || service.name.localizedStandardContains(filter)
    }

    /// While filtering, only groups with a match, shown unfolded.
    private func isShown(_ group: ServiceGroup) -> Bool {
        !filtering || group.services.contains(where: matches)
    }

    private var nothingFound: Bool {
        filtering && !model.config.ungrouped.contains(where: matches) && !model.config.groups.contains(where: isShown)
    }

    private func clearFilter() {
        query = ""
        filter = ""
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            services
                .padding(.horizontal, 20)
                .padding(.top, 16)
            Form {
                Section {
                    Picker("Check status every", selection: $model.config.refreshSeconds) {
                        ForEach(Config.refreshChoices, id: \.self) { Text(Self.interval($0)).tag($0) }
                    }
                    Toggle("Launch at Login", isOn: Binding(get: { model.launchAtLogin }, set: { model.setLaunchAtLogin($0) }))
                    if let message = model.message {
                        Text(message).foregroundStyle(.red)
                    }
                    // One row, so that no separator parts the field from the switch it belongs to.
                    VStack(alignment: .leading, spacing: 8) {
                        Toggle("Show network status in the icon", isOn: $model.config.showsNetwork)
                        // Disabled, not hidden: the form is laid out from the bottom, so a new line would move the switch.
                        PingHostsField(hosts: $model.config.pingHosts)
                            .padding(.leading, 16)
                            .disabled(!model.config.showsNetwork)
                    }
                }

                #if SPARKLE
                if let updater = model.updater {
                    Section("Updates") {
                        Toggle("Check for updates automatically", isOn: Binding(
                            get: { updater.automaticallyChecksForUpdates }, set: { updater.automaticallyChecksForUpdates = $0 }))
                        Toggle("Download and install updates automatically", isOn: Binding(
                            get: { updater.automaticallyDownloadsUpdates }, set: { updater.automaticallyDownloadsUpdates = $0 }))
                    }
                }
                #endif
            }
            .formStyle(.grouped)
            .scrollDisabled(true)
            .fixedSize(horizontal: false, vertical: true)
        }
        .frame(width: AppDelegate.settingsSize.width)
        .frame(minHeight: AppDelegate.settingsSize.height, maxHeight: .infinity)
        // The list takes the focus first, not the Expand All link; set again after the window picks its first responder.
        .defaultFocus($listFocused, true)
        .onAppear {
            listFocused = true
            DispatchQueue.main.async { listFocused = true }
        }
        .task(id: query) {
            let text = query.trimmingCharacters(in: .whitespaces)
            if !text.isEmpty { try? await Task.sleep(nanoseconds: 150_000_000) }
            if !Task.isCancelled { filter = text }
        }
        .onReceive(model.topRowClicks) { position in
            let shown = model.config.groups.filter(isShown)
            let index = position - model.config.ungrouped.filter(matches).count
            guard shown.indices.contains(index) else { return }
            select("g:" + shown[index].id)
            toggleFold(shown[index])
        }
        // A selected row may be hidden now, and the list keys would still act on it.
        .onChange(of: filter) { _ in selection = nil }
        .onChange(of: expanded) { UserDefaults.standard.set(Array($0), forKey: Self.expandedKey) }
        .sheet(item: $editingGroup) { draft in
            GroupSheet(group: draft.group, problem: { model.nameProblem($0, for: draft.group?.id) }) { name in
                if let id = draft.group?.id {
                    model.renameGroup(id, to: name)
                } else {
                    expanded.insert(model.newGroup(named: name))
                    clearFilter()
                }
            } delete: { keepServices in
                if let id = draft.group?.id { model.config.removeGroup(id, keepingServices: keepServices) }
            }
        }
        .sheet(item: $confirmation, content: ConfirmSheet.init)
        .sheet(item: $editing) { draft in
            ServiceSheet(draft: draft, groups: model.config.groups, probe: model.probe, load: model.components) { draft in
                let problem = await model.save(draft)
                if problem == nil {
                    if !filtering || draft.original == nil { expanded.insert(draft.group) }
                    if draft.original == nil { clearFilter() }
                }
                return problem
            } delete: { url in
                model.config.remove(url)
            }
        }
    }

    /// Its own scrolling list: inside a `Form` a `List` is clipped instead of scrolled.
    private var services: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                HStack(alignment: .center, spacing: 4) {
                    Text("Services").font(.headline)
                    Image(systemName: "info.circle")
                        .foregroundStyle(.secondary)
                        .help(Self.servicesHelp)
                        .accessibilityLabel(Self.servicesHelp)
                }
                Spacer()
                SearchField(text: $query, prompt: "Filter by name")
                    .frame(width: 180)
                Button(allExpanded ? "Collapse All" : "Expand All") {
                    // Folding hides a selected service, and the list keys would still act on it.
                    if allExpanded { selection = nil }
                    expanded = allExpanded ? [] : Set(model.config.groups.map(\.id))
                }
                .buttonStyle(.link)
                .disabled(filtering)
            }
            List(selection: $selection) {
                ForEach($model.config.ungrouped.filter { matches($0.wrappedValue) }, id: \.wrappedValue.url) { $service in
                    serviceRow($service, in: Config.noGroup)
                        .tag("s:" + service.url.absoluteString)
                }
                .onMove(perform: filtering ? nil : { model.config.ungrouped.move(fromOffsets: $0, toOffset: $1) })
                ForEach($model.config.groups.filter { isShown($0.wrappedValue) }) { $group in
                    DisclosureGroup(isExpanded: Binding(
                        get: { filtering || expanded.contains(group.id) },
                        set: {
                            select("g:" + group.id)
                            if filtering { return }
                            if $0 { expanded.insert(group.id) } else { expanded.remove(group.id) }
                        }
                    )) {
                        ForEach($group.services.filter { matches($0.wrappedValue) }, id: \.wrappedValue.url) { $service in
                            serviceRow($service, in: group.id)
                                .tag("s:" + service.url.absoluteString)
                        }
                        .onMove(perform: filtering ? nil : { from, to in
                            guard let g = model.config.groups.firstIndex(where: { $0.id == group.id }) else { return }
                            model.config.groups[g].services.move(fromOffsets: from, toOffset: to)
                        })
                    } label: {
                        groupHeader(group)
                    }
                    .tag("g:" + group.id)
                }
                .onMove(perform: filtering ? nil : { model.config.groups.move(fromOffsets: $0, toOffset: $1) })
            }
            // A fresh list per filter: unfolded groups that leave the list and come back are drawn folded.
            .id(filter)
            .listStyle(.bordered(alternatesRowBackgrounds: false))
            .frame(minHeight: 200, maxHeight: .infinity)
            .focused($listFocused)
            .onDeleteCommand(perform: deleteSelected)
            .contextMenu(forSelectionType: String.self, menu: { _ in }, primaryAction: { rows in
                guard let row = rows.first else { return }
                selection = row
                editSelected()
            })
            .background(listKeys)
            .overlay {
                if nothingFound { Text("No services match “\(filter)”").foregroundStyle(.secondary) }
            }
            HStack {
                Button("Import…", action: importConfig)
                Button("Export…", action: exportConfig)
                Spacer()
                Button("New Group…") { editingGroup = GroupDraft(group: nil) }
                Button("New Service…") {
                    editing = ServiceDraft(original: nil, address: "", name: "", group: Config.noGroup)
                }
            }
        }
    }

    private static let servicesHelp = "Any Statuspage or incident.io status page, and those of AWS, Azure, Google and Oracle Cloud. Drag rows to reorder; to move a service to another group, use Move to Group in its context menu. The menu follows the order of the checked services, with problems on top."

    /// Writes the whole config (services, groups, interval) as JSON.
    private func exportConfig() {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "HealthBar Settings.json"
        panel.allowedContentTypes = [.json]
        guard let window = NSApp.keyWindow else { return }
        panel.beginSheetModal(for: window) { response in
            guard response == .OK, let url = panel.url else { return }
            do {
                try model.config.exported().write(to: url)
                model.report(nil)
            } catch {
                model.report("Export failed: \(error.localizedDescription)")
            }
        }
    }

    /// Replaces the config with an exported file (or a 0.2.x services.json), after a confirmation.
    private func importConfig() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.json]
        guard let window = NSApp.keyWindow else { return }
        panel.beginSheetModal(for: window) { response in
            guard response == .OK, let url = panel.url else { return }
            do {
                let imported = try Config.importing(Data(contentsOf: url))
                confirmation = Confirmation(
                    title: "Replace your services with “\(url.deletingPathExtension().lastPathComponent)”?",
                    message: "Services, groups, the check interval and the network status settings are replaced by the file’s. This can’t be undone; export first to keep the current ones.",
                    choices: [Confirmation.Choice(title: "Replace") {
                        model.config = imported
                        clearFilter()
                        model.report(nil)
                        expanded = Set(imported.groups.filter { $0.services.contains(where: \.enabled) }.map(\.id))
                    }])
            } catch {
                model.report("\(url.lastPathComponent) is not a HealthBar settings file.")
            }
        }
    }

    /// Keys for the selected row while the list has focus: Space checks a service or folds a group, Return edits,
    /// ⌘↑/↓ move it. Hidden buttons, because `onKeyPress` needs macOS 14.
    private var listKeys: some View {
        Group {
            Button("") { toggleSelected() }.keyboardShortcut(.space, modifiers: [])
            Button("") { editSelected() }.keyboardShortcut(.return, modifiers: [])
            Button("") { shiftSelected(-1) }.keyboardShortcut(.upArrow, modifiers: .command)
            Button("") { shiftSelected(1) }.keyboardShortcut(.downArrow, modifiers: .command)
        }
        .disabled(!listFocused || selection == nil)
        .opacity(0)
        .frame(width: 0, height: 0)
        .accessibilityHidden(true)
    }

    private var selectedService: (service: ServiceConfig, group: String)? {
        guard let sel = selection, sel.hasPrefix("s:"), let url = URL(string: String(sel.dropFirst(2))),
              let group = model.config.group(of: url),
              let service = (model.config.ungrouped + model.config.groups.flatMap(\.services)).first(where: { $0.url == url }),
              matches(service)
        else { return nil }
        return (service, group)
    }

    private var selectedGroup: ServiceGroup? {
        guard let sel = selection, sel.hasPrefix("g:") else { return nil }
        return model.config.groups.first { $0.id == String(sel.dropFirst(2)) && isShown($0) }
    }

    private func toggleSelected() {
        if let (s, group) = selectedService {
            var on = s
            on.enabled.toggle()
            model.config.replace(s.url, with: on, inGroup: group)
        } else if let g = selectedGroup {
            toggleFold(g)
        }
    }

    /// For clicks the list doesn't see: those on a row's own controls.
    private func select(_ row: String) {
        listFocused = true
        selection = row
    }

    private func toggleFold(_ g: ServiceGroup) {
        if filtering { return }
        if expanded.contains(g.id) { expanded.remove(g.id) } else { expanded.insert(g.id) }
    }

    private func editSelected() {
        if let (s, group) = selectedService {
            editing = ServiceDraft(original: s.url, address: s.url.absoluteString, name: s.name, group: group, components: s.components)
        } else if let g = selectedGroup {
            editingGroup = GroupDraft(group: g)
        }
    }

    private func deleteSelected() {
        if let (s, _) = selectedService {
            confirmation = .deleting(s.name) { model.config.remove(s.url) }
        } else if let g = selectedGroup {
            confirmation = .deleting(g) { model.config.removeGroup(g.id, keepingServices: $0) }
        }
    }

    private func shiftSelected(_ offset: Int) {
        if filtering { return }
        if let (s, _) = selectedService {
            model.config.shift(s.url, by: offset)
        } else if let g = selectedGroup {
            model.config.shiftGroup(g.id, by: offset)
        }
    }

    private func pencil(_ help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) { Image(systemName: "pencil") }
            .buttonStyle(.borderless)
            .foregroundStyle(.secondary)
            .help(help)
            .accessibilityLabel(help)
    }

    private func serviceRow(_ service: Binding<ServiceConfig>, in group: String) -> some View {
        let s = service.wrappedValue
        let position = model.config.position(of: s.url)
        let row = "s:" + s.url.absoluteString
        let edit = {
            select(row)
            editing = ServiceDraft(original: s.url, address: s.url.absoluteString, name: s.name, group: group, components: s.components)
        }
        let enabled = Binding(get: { service.wrappedValue.enabled }, set: { service.wrappedValue.enabled = $0; select(row) })
        return HStack {
            HStack(spacing: 5) {
                // On macOS 26 a click on a checkbox's own label switches it, and a double click would not reach the list.
                Toggle(s.name, isOn: enabled).toggleStyle(.checkbox).labelsHidden()
                Text(s.name).accessibilityHidden(true)
            }
            if let chosen = s.components, !model.brokenSelections.contains(s.url) {
                let count = model.componentTotals[s.url.absoluteString].map { "\(chosen.count) of \($0)" } ?? "\(chosen.count) selected"
                Text(count).foregroundStyle(.secondary).lineLimit(1).accessibilityLabel("Watching \(count) components").help("Watching selected components")
            } else if let total = model.componentTotals[s.url.absoluteString], total > 1 {
                Text("all \(total)").foregroundStyle(.secondary).lineLimit(1).accessibilityLabel("Watching all \(total) components").help(s.components == nil ? "Watching the whole page; edit the service to select components"
                    : "A selected component is gone from the page, so the whole page counts; edit the service to choose again")
            }
            Spacer()
            Text(s.url.host ?? s.url.absoluteString).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle).layoutPriority(-1)
            pencil("Edit \(s.name)", action: edit)
            Grip()
        }
        .task(id: s.enabled ? nil : s.url) { if !s.enabled { await model.loadTotal(s.url) } }
        .contextMenu {
            Button("Move Up") { model.config.shift(s.url, by: -1) }
                .disabled(filtering || position?.index == 0)
            Button("Move Down") { model.config.shift(s.url, by: 1) }
                .disabled(filtering || position.map { $0.index == $0.count - 1 } ?? true)
            Menu("Move to Group") {
                Button("No Group") { moveService(s, to: Config.noGroup) }
                    .disabled(group == Config.noGroup)
                Divider()
                ForEach(model.config.groups) { g in
                    Button(g.name) { moveService(s, to: g.id) }
                        .disabled(g.id == group)
                }
            }
            Divider()
            Button("Edit…", action: edit)
            Button("Delete…") { confirmation = .deleting(s.name) { model.config.remove(s.url) } }
        }
    }

    private func moveService(_ s: ServiceConfig, to group: String) {
        model.config.replace(s.url, with: s, inGroup: group)
        if group != Config.noGroup, !filtering { expanded.insert(group) }
    }

    private func groupHeader(_ g: ServiceGroup) -> some View {
        let index = model.config.groups.firstIndex { $0.id == g.id }
        return HStack {
            Text(g.name).fontWeight(.medium)
            Spacer()
            pencil("Edit the group \(g.name)") {
                select("g:" + g.id)
                editingGroup = GroupDraft(group: g)
            }
            Grip()
        }
        .contextMenu {
            Button("Move Up") { model.config.shiftGroup(g.id, by: -1) }
                .disabled(filtering || index == 0)
            Button("Move Down") { model.config.shiftGroup(g.id, by: 1) }
                .disabled(filtering || index == model.config.groups.count - 1)
            Divider()
            Button("Edit…") { editingGroup = GroupDraft(group: g) }
            Button("Delete…") { confirmation = .deleting(g) { model.config.removeGroup(g.id, keepingServices: $0) } }
        }
    }

    /// "30 seconds", "1 minute"… in the user's language.
    private static func interval(_ seconds: Int) -> String {
        let f = DateComponentsFormatter()
        f.unitsStyle = .full
        f.allowedUnits = [.second, .minute]
        return f.string(from: TimeInterval(seconds)) ?? "\(seconds) s"
    }
}

/// The system search field: magnifier, clear button, Escape clears.
private struct SearchField: NSViewRepresentable {
    @Binding var text: String
    let prompt: String

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSSearchField {
        let field = NSSearchField()
        field.placeholderString = prompt
        field.setAccessibilityLabel(prompt)
        field.sendsSearchStringImmediately = true
        field.delegate = context.coordinator
        field.target = context.coordinator
        field.action = #selector(Coordinator.changed)
        return field
    }

    func updateNSView(_ field: NSSearchField, context: Context) {
        context.coordinator.text = $text
        if field.stringValue != text { field.stringValue = text }
    }

    @MainActor
    final class Coordinator: NSObject, NSSearchFieldDelegate {
        var text: Binding<String>?
        @objc func changed(_ field: NSSearchField) { text?.wrappedValue = field.stringValue }

        /// The action comes later than the keystroke; a view update in between would put the old text back.
        func controlTextDidChange(_ note: Notification) {
            if let field = note.object as? NSSearchField { changed(field) }
        }
    }
}

/// A destructive action waiting for confirmation, shown by `ConfirmSheet`.
private struct Confirmation: Identifiable {
    struct Choice {
        let title: String
        let run: () -> Void
    }

    let id = UUID()
    let title: String
    let message: String
    let choices: [Choice]

    static func deleting(_ name: String, delete: @escaping () -> Void) -> Confirmation {
        Confirmation(title: "Delete “\(name)”?", message: "This can’t be undone.", choices: [Choice(title: "Delete", run: delete)])
    }

    /// A group with services offers to keep them (they move out of the group) or delete them too.
    static func deleting(_ group: ServiceGroup, delete: @escaping (_ keepServices: Bool) -> Void) -> Confirmation {
        guard !group.services.isEmpty else { return deleting(group.name) { delete(false) } }
        let count = String(AttributedString(localized: "^[\(group.services.count) service](inflect: true)").characters)
        return Confirmation(
            title: "Delete “\(group.name)”?",
            message: "It has \(count). Delete Group Only moves them out of the group. This can’t be undone.",
            choices: [Choice(title: "Delete Group Only") { delete(true) }, Choice(title: "Delete Group and Services") { delete(false) }])
    }
}

/// Confirmation in the style of the app's other sheets. Cancel is the default button, so Return and Escape both cancel.
private struct ConfirmSheet: View {
    let confirmation: Confirmation
    @Environment(\.dismiss) private var dismiss

    init(_ confirmation: Confirmation) {
        self.confirmation = confirmation
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(confirmation.title).font(.headline)
            Text(confirmation.message)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                ForEach(confirmation.choices, id: \.title) { choice in
                    Button(choice.title, role: .destructive) {
                        dismiss()
                        choice.run()
                    }
                }
                Button("Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 380)
        .onExitCommand { dismiss() }
    }
}

/// Drag handle mark: two columns of three 2-pt dots on a 4-pt pitch, pixel-aligned. The whole row drags; this only shows that it can.
private struct Grip: View {
    var body: some View {
        Canvas { context, _ in
            for x in [0, 4] as [CGFloat] {
                for y in [0, 4, 8] as [CGFloat] {
                    context.fill(Path(ellipseIn: CGRect(x: x, y: y, width: 2, height: 2)), with: .foreground)
                }
            }
        }
        .frame(width: 6, height: 10)
        .foregroundStyle(.secondary)
        .padding(.horizontal, 4)
        .padding(.vertical, 3)
        .accessibilityHidden(true)
    }
}

/// Adds or edits a service: address, name and group. The address is checked when it loses focus.
/// An existing service can be deleted from here.
private struct ServiceSheet: View {
    let groups: [ServiceGroup]
    let probe: (String) async -> Bool?
    let load: (String) async -> [PageComponent]?
    let save: (ServiceDraft) async -> String?
    let delete: (URL) -> Void
    private let isNew: Bool
    @State private var draft: ServiceDraft
    /// Result of the check of `draft.address`: `nil` while unknown.
    @State private var answers: Bool?
    @State private var checking = false
    @FocusState private var addressFocused: Bool
    @State private var problem: String?
    @State private var saving = false
    @State private var confirmation: Confirmation?
    /// The page's components, those chosen at opening first; `nil` until read.
    @State private var available: [PageComponent]?
    /// Chosen before and no longer on the page.
    @State private var missing: [PageComponent] = []
    @State private var unreadable = false
    @State private var choosing: Bool
    @State private var chosen: Set<String>
    @State private var filter = ""
    @Environment(\.dismiss) private var dismiss

    init(draft: ServiceDraft, groups: [ServiceGroup], probe: @escaping (String) async -> Bool?,
         load: @escaping (String) async -> [PageComponent]?,
         save: @escaping (ServiceDraft) async -> String?, delete: @escaping (URL) -> Void) {
        self.groups = groups
        self.probe = probe
        self.load = load
        _choosing = State(initialValue: draft.components != nil)
        _chosen = State(initialValue: Set(draft.components ?? []))
        self.save = save
        self.delete = delete
        isNew = draft.original == nil
        _draft = State(initialValue: draft)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(isNew ? "New Service" : "Edit Service").font(.headline)
            Form {
                TextField("Status page", text: $draft.address, prompt: Text("status.example.com"))
                    .overlay(alignment: .trailing) { addressMark.padding(.trailing, 4) }
                    .focused($addressFocused)
                    .onChange(of: addressFocused) { focused in if !focused { check() } }
                    .onChange(of: draft.address) { _ in
                        answers = nil
                        checking = false
                    }
                    // Ids belong to one page; a trailing slash doesn't make it another.
                    .onChange(of: page) { _ in
                        available = nil
                        missing = []
                        unreadable = false
                        choosing = false
                        chosen = []
                    }
                    .task { if !isNew { check() } }
                TextField("Name", text: $draft.name, prompt: Text(isNew ? "From the page" : ""))
                Picker("Group", selection: $draft.group) {
                    Text("No group").tag(Config.noGroup)
                    Divider()
                    ForEach(groups) { Text($0.name).tag($0.id) }
                }
                if !hasNoComponents {
                    Picker("Watch", selection: $choosing) {
                        Text("Whole page").tag(false)
                        Text("Selected components").tag(true)
                    }
                    .disabled(!choosing && available == nil)
                    .help(unreadable ? "The page's components can't be read now." : "")
                    if choosing { componentList }
                }
            }
            if let problem {
                Text(problem).foregroundStyle(.red).font(.callout)
            }
            HStack {
                if let original = draft.original {
                    Button("Delete…", role: .destructive) {
                        confirmation = .deleting(draft.name.isEmpty ? original.host ?? "" : draft.name) {
                            delete(original)
                            dismiss()
                        }
                    }
                    .disabled(saving)
                }
                if saving { ProgressView().controlSize(.small) }
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                    // A save in flight still writes when it returns; closing now would let it add what was cancelled.
                    .disabled(saving)
                    .keyboardShortcut(.cancelAction)
                Button(isNew ? "Add" : "Save", action: commit)
                    .keyboardShortcut(.defaultAction)
                    .disabled(saving || (choosing && chosen.isEmpty) || draft.address.trimmingCharacters(in: .whitespaces).isEmpty || (!isNew && draft.name.trimmingCharacters(in: .whitespaces).isEmpty))
            }
        }
        .padding(20)
        // Only the components list has a use for more room.
        .frame(minWidth: 380, idealWidth: 380, maxWidth: choosing ? .infinity : 380, maxHeight: choosing ? .infinity : nil)
        .background(ResizableWindow(resizable: choosing, size: Self.listSize, largest: { largestSize }))
        .sheet(item: $confirmation, content: ConfirmSheet.init)
    }

    private var page: URL? { ServiceConfig.pageURL(from: draft.address) }

    private var hasNoComponents: Bool {
        (available?.isEmpty == true && !choosing) || page.map(StatusFetcher.isCloudFeed) == true
    }

    /// The sheet with the components list, as it opens.
    private static let listSize = NSSize(width: 380, height: 452)

    /// Where every name fits on one line and every component is in sight.
    private var largestSize: NSSize {
        let font = NSFont.systemFont(ofSize: NSFont.systemFontSize), all = missing + (available ?? [])
        let widest = all.map { ($0.name as NSString).size(withAttributes: [.font: font]).width }.max() ?? 0
        // Around a name: 128 pt of labels and the checkbox, 26 of padding, 16 for a scroll bar. Around the list: 282, 12 of it padding.
        return NSSize(width: max(Self.listSize.width, ceil(widest) + 170),
                      height: max(Self.listSize.height, 294 + 20.5 * CGFloat(all.count)))
    }

    private var componentList: some View {
        let query = filter.trimmingCharacters(in: .whitespaces)
        let shown = (missing + (available ?? [])).filter { query.isEmpty || $0.name.localizedCaseInsensitiveContains(query) }
        // Without those gone from the page: choosing them again would make the whole page count.
        let ids = Set(shown.map(\.id)).subtracting(missing.map(\.id)), allChosen = !ids.isEmpty && ids.isSubset(of: chosen)
        return VStack(alignment: .leading, spacing: 6) {
            HStack {
                TextField("Filter", text: $filter, prompt: Text("Filter by name")).labelsHidden()
                // Only for what the filter found: everything at once is the whole page.
                Button(allChosen ? "Deselect All" : "Select All") { chosen = allChosen ? chosen.subtracting(ids) : chosen.union(ids) }
                    .disabled(query.isEmpty || ids.isEmpty)
                    .help("Select or deselect all components found by the filter")
                    .accessibilityLabel(allChosen ? "Deselect all found" : "Select all found")
            }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 4) {
                    ForEach(shown) { component in
                        Toggle(component.name, isOn: Binding(
                            get: { chosen.contains(component.id) },
                            set: { if $0 { chosen.insert(component.id) } else { chosen.remove(component.id) } }))
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(6)
            }
            .frame(minHeight: 120, idealHeight: 170, maxHeight: .infinity)
            .border(.separator)
            if let available {
                let gone = missing.contains { chosen.contains($0.id) }
                Text(chosen.isEmpty ? "Select at least one component."
                     : gone ? "One is gone, so the whole page counts." : "\(chosen.count) of \(available.count) selected")
                    .foregroundStyle(gone ? AnyShapeStyle(.red) : AnyShapeStyle(.secondary))
            } else {
                Text(unreadable ? "The components can't be read now." : "Reading the components…").foregroundStyle(.secondary)
            }
        }
    }

    /// Green check when the address answers 200, a warning when it doesn't, a spinner while checking.
    @ViewBuilder
    private var addressMark: some View {
        if checking {
            ProgressView().controlSize(.small)
        } else if answers == true {
            Image(systemName: "checkmark.circle.fill").foregroundStyle(.green).help("Status page answers")
                .accessibilityLabel("Status page found")
        } else if answers == false {
            Image(systemName: "exclamationmark.circle.fill").foregroundStyle(.red).help("No status page at this address")
                .accessibilityLabel("No status page at this address")
        }
    }

    /// Checks the address as it stands; a result for an address since edited is dropped.
    private func check() {
        let address = draft.address
        guard !address.trimmingCharacters(in: .whitespaces).isEmpty else { return }
        checking = true
        Task {
            let result = await probe(address)
            guard address == draft.address else { return }
            checking = false
            answers = result
        }
        // Not after the check above: a page may answer GET but not HEAD. Once read, the list keeps its order.
        guard available == nil, let page else { return }
        unreadable = false
        Task {
            let components = await load(address)
            guard page == self.page, available == nil else { return }
            guard let components else {
                unreadable = true
                return
            }
            unreadable = false
            let known = Set(components.map(\.id))
            missing = chosen.subtracting(known).sorted().map { PageComponent(id: $0, name: "No longer on the page") }
            available = components.filter { chosen.contains($0.id) } + components.filter { !chosen.contains($0.id) }
        }
    }

    private func commit() {
        saving = true
        problem = nil
        draft.components = choosing ? chosen.sorted() : nil
        Task {
            problem = await save(draft)
            saving = false
            if problem == nil { dismiss() }
        }
    }
}

/// Creates a group or edits one: its name, and deleting it, which asks what happens to its services.
private struct GroupSheet: View {
    let group: ServiceGroup?
    let problem: (String) -> String?
    let done: (String) -> Void
    let delete: (_ keepServices: Bool) -> Void
    @State private var name: String
    @State private var confirmation: Confirmation?
    @Environment(\.dismiss) private var dismiss

    init(group: ServiceGroup?, problem: @escaping (String) -> String?, done: @escaping (String) -> Void,
         delete: @escaping (_ keepServices: Bool) -> Void) {
        self.group = group
        self.problem = problem
        self.done = done
        self.delete = delete
        _name = State(initialValue: group?.name ?? "")
    }

    var body: some View {
        let issue = problem(name)
        VStack(alignment: .leading, spacing: 12) {
            Text(group == nil ? "New Group" : "Edit Group").font(.headline)
            TextField("Name", text: $name, prompt: Text("Group name"))
                .onSubmit { if issue == nil { finish() } }
            if let issue, !issue.isEmpty {
                Text(issue).foregroundStyle(.red).font(.callout)
            }
            HStack {
                if let group {
                    Button("Delete…", role: .destructive) { confirmation = .deleting(group) { remove(keeping: $0) } }
                }
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button(group == nil ? "Create" : "Save", action: finish)
                    .keyboardShortcut(.defaultAction)
                    .disabled(issue != nil)
            }
        }
        .padding(20)
        .frame(width: 340)
        .sheet(item: $confirmation, content: ConfirmSheet.init)
    }

    private func remove(keeping: Bool) {
        delete(keeping)
        dismiss()
    }

    private func finish() {
        done(name.trimmingCharacters(in: .whitespaces))
        dismiss()
    }
}

/// ⌘Q, edit commands for the Settings window's text fields and ⌘W: an accessory app has no visible menu bar,
/// but key equivalents still go through `NSApp.mainMenu`.
@MainActor
func editingMainMenu() -> NSMenu {
    let edit = NSMenu(title: "Edit")
    edit.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
    edit.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "Z")
    edit.addItem(.separator())
    edit.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
    edit.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
    edit.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
    edit.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
    let app = NSMenu(title: "HealthBar")
    app.addItem(withTitle: "Quit HealthBar", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
    let window = NSMenu(title: "Window")
    window.addItem(withTitle: "Close", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
    let main = NSMenu()
    for sub in [app, edit, window] {
        let item = NSMenuItem(title: sub.title, action: nil, keyEquivalent: "")
        item.submenu = sub
        main.addItem(item)
    }
    return main
}

/// Saves the addresses shortly after the last keystroke, once they are valid.
private struct PingHostsField: View {
    @Binding var hosts: [String]
    @State private var text = ""
    @State private var invalid = false

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text("Addresses to ping:")
                TextField("Addresses to ping", text: $text, prompt: Text(NetworkCheck.defaultHosts.joined(separator: ", ")))
                    .labelsHidden()
                    .textFieldStyle(.roundedBorder)
                    .help("IPv4 addresses or host names, separated by commas.")
            }
            Text(invalid ? "Up to \(NetworkCheck.maxHosts) IPv4 addresses or host names, separated by commas." : "Online if any of them replies.")
                .font(.caption)
                .foregroundStyle(invalid ? AnyShapeStyle(.red) : AnyShapeStyle(.secondary))
        }
        .onAppear { text = hosts.joined(separator: ", ") }
        .onChange(of: hosts) { new in
            if NetworkCheck.hosts(from: text) != new { text = new.joined(separator: ", ") }
        }
        .onSubmit(save)
        .task(id: text) {
            try? await Task.sleep(nanoseconds: 700_000_000)
            if !Task.isCancelled { save() }
        }
    }

    private func save() {
        let typed = NetworkCheck.hosts(from: text)
        invalid = typed == nil
        if let typed, typed != hosts { hosts = typed }
    }
}

/// Lets the user resize the window this view is in; SwiftUI makes sheets without it.
private struct ResizableWindow: NSViewRepresentable {
    let resizable: Bool
    /// The least content size, and the size at which resizing starts.
    let size: NSSize
    let largest: () -> NSSize

    final class Probe: NSView {
        var settings: ResizableWindow?
        /// What the user made it.
        private var chosen: NSSize?
        private var limit = NSSize.zero

        override func viewDidMoveToWindow() {
            let center = NotificationCenter.default
            center.removeObserver(self)
            guard let window else { return }
            center.addObserver(self, selector: #selector(resizeBegins), name: NSWindow.willStartLiveResizeNotification, object: window)
            center.addObserver(self, selector: #selector(resized), name: NSWindow.didResizeNotification, object: window)
            center.addObserver(self, selector: #selector(resizeEnds), name: NSWindow.didEndLiveResizeNotification, object: window)
            apply()
        }

        @objc private func resizeBegins() {
            limit = settings?.largest() ?? .zero
            setLimits()
        }

        @objc private func resizeEnds() { chosen = window?.contentLayoutRect.size }

        /// SwiftUI resets the limits on each layout, and sizes the sheet anew when its content changes, say by an error.
        @objc private func resized() {
            guard let window, settings?.resizable == true else { return }
            if window.inLiveResize { setLimits() } else { DispatchQueue.main.async { [weak self] in self?.restore() } }
        }

        private func setLimits() {
            guard let window, let settings else { return }
            window.contentMinSize = settings.size
            window.contentMaxSize = limit
        }

        private func restore() {
            guard let window, let settings, settings.resizable, !window.inLiveResize else { return }
            let size = chosen ?? settings.size
            if window.contentLayoutRect.size != size { window.setContentSize(size) }
        }

        func apply() {
            guard let window, let settings, window.styleMask.contains(.resizable) != settings.resizable else { return }
            if settings.resizable {
                window.styleMask.insert(.resizable)
                DispatchQueue.main.async { [weak self] in self?.restore() }
            } else {
                window.styleMask.remove(.resizable)
                chosen = nil
            }
        }
    }

    func makeNSView(context: Context) -> Probe { Probe() }

    func updateNSView(_ view: Probe, context: Context) {
        view.settings = self
        view.apply()
    }
}

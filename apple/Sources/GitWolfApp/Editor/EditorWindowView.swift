import AppKit
import GitWolfCore
import SwiftUI

struct EditorWindowView: View {
    @State private var model: EditorModel
    @State private var settings = EditorSettings.shared
    @State private var extensions = ExtensionManager.shared
    @State private var quickOpen = false
    @State private var showWelcome = !EditorSettings.shared.welcomed
    @State private var closing: String?
    @State private var activity = Activity.files
    @State private var controlsWidth: CGFloat = 230
    @FocusState private var searchFocused: Bool

    enum Activity: String, CaseIterable { case files, search, git, extensions }

    init(root: URL) {
        _model = State(initialValue: EditorModel(root: root))
        #if DEBUG
        if let name = ProcessInfo.processInfo.environment["GITWOLF_EDITOR_ACTIVITY"], let value = Activity(rawValue: name) { _activity = State(initialValue: value) }
        #endif
    }

    var body: some View {
        HStack(spacing: 8) {
            activityBar.frame(width: 48).editorPanel(fill: sidebarFill)
            sidebar.frame(width: 260).editorPanel(fill: sidebarFill)
            ZStack(alignment: .topTrailing) {
                VStack(spacing: 0) {
                    tabBar
                    HStack(spacing: 0) {
                        Color.primary.opacity(0.12).frame(height: 1)
                        Color.clear.frame(width: max(0, notchWidth - Self.notchHeight / 2), height: 1)
                    }
                    editor
                    Divider()
                    statusBar
                }
                .editorPanel(fill: Color(nsColor: settings.theme.backgroundColor), notch: CGSize(width: notchWidth, height: Self.notchHeight))
                .overlay(alignment: .bottomTrailing) { ExtensionNotices(host: model.extensionHost).padding(.trailing, 14).padding(.bottom, 40) }
                topBar
                    .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { controlsWidth = $0 }
                    .padding(.trailing, Self.notchInset).padding(.top, (Self.notchHeight - Self.controlHeight) / 2)
            }
        }
        .padding(.horizontal, 8).padding(.bottom, 8).padding(.top, 2)
        .containerBackground(for: .window) {
            Color(nsColor: settings.theme.windowColor)
        }
        .toolbarBackgroundVisibility(.hidden, for: .windowToolbar)
        .modifier(ThemedChrome(theme: settings.theme))
        .background(WindowThemer(theme: settings.theme))
        #if DEBUG
        .background(SnapshotProbe(model: model))
        #endif
        .frame(minWidth: 820, minHeight: 500)
        .navigationTitle("\(model.title) • GitWolf IDE")
        .task { await model.reload() }
        .task(id: extensions.revision) {
            model.host.extensions(extensions.payload())
            model.extensionHost.sync()
        }
        .focusedSceneValue(\.editor, model)
        .onChange(of: model.settingsRequested) { _, value in if value { showWelcome = true; model.settingsRequested = false } }
        .onChange(of: model.searchRequested) { _, value in if value { activity = .search; DispatchQueue.main.async { searchFocused = true }; model.searchRequested = false } }
        .onChange(of: model.quickOpenRequested) { _, value in if value { quickOpen = true; model.quickOpenRequested = false } }
        .onChange(of: model.requestClose) { _, path in if let path { requestClose(path); model.requestClose = nil } }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            Task { await model.refreshOnActivate() }
        }
        .background(WindowCloseGuard(model: model))
        .sheet(isPresented: $quickOpen) { QuickOpenSheet(model: model, isPresented: $quickOpen).modifier(ThemedChrome(theme: settings.theme)) }
        .sheet(isPresented: $showWelcome) {
            EditorWelcomeSheet(settings: settings, isFirstRun: !settings.welcomed) { showWelcome = false }
                .modifier(ThemedChrome(theme: settings.theme))
        }
        .alert("Run “\(model.extensionHost.trustRequest?.displayName ?? "")”?", isPresented: Binding(get: { model.extensionHost.trustRequest != nil }, set: { _ in })) {
            Button("Trust and Run") { if let item = model.extensionHost.trustRequest { model.extensionHost.grantTrust(item) } }
            Button("Not Now", role: .cancel) { if let item = model.extensionHost.trustRequest { model.extensionHost.declineTrust(item) } }
        } message: {
            Text("This extension from \(model.extensionHost.trustRequest?.publisher ?? "") contains code. Running it lets it do anything you can do on this Mac: read and change your files, use the network and start programs. Only continue if you trust its publisher.")
        }
        .alert("Error", isPresented: Binding(get: { model.errorMessage != nil }, set: { if !$0 { model.errorMessage = nil } })) {
            Button("OK") { model.errorMessage = nil }
        } message: { Text(model.errorMessage ?? "") }
        .confirmationDialog("Save changes to “\((closing.map { ($0 as NSString).lastPathComponent }) ?? "")”?",
                            isPresented: Binding(get: { closing != nil }, set: { if !$0 { closing = nil } })) {
            Button("Save") { if let path = closing { Task { await model.save(path); model.close(path) } }; closing = nil }
            Button("Don’t Save", role: .destructive) { if let path = closing { model.close(path) }; closing = nil }
            Button("Cancel", role: .cancel) { closing = nil }
        }
    }

    private func requestClose(_ path: String) {
        if model.tabs.first(where: { $0.id == path })?.isDirty == true { closing = path } else { model.close(path) }
    }

    private var sidebarFill: Color? { settings.theme.isSystem ? nil : Color(nsColor: settings.theme.chromeColor) }

    private var accentFill: Color { Theme.brand.opacity(0.16) }

    private static let notchHeight: CGFloat = 46
    private static let controlHeight: CGFloat = 34
    private static let notchInset: CGFloat = 6
    private var notchWidth: CGFloat { controlsWidth + Self.notchInset * 2 }

    private var topBar: some View {
        HStack(spacing: 8) {
            Button { quickOpen = true } label: {
                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass")
                    Text("Go to file")
                    Text("⌘P").foregroundStyle(.secondary)
                }
                .font(.system(size: 12.5, weight: .medium)).padding(.horizontal, 12)
                .frame(height: Self.controlHeight).barSurface()
            }
            .buttonStyle(.plain)
            if !FolderAccess.isSandboxed, !settings.selectedAssistants.isEmpty {
                Menu {
                    ForEach(settings.selectedAssistants) { assistant in
                        Button("Open \(assistant.name) in Terminal") { assistant.openInTerminal(at: model.root) }
                    }
                } label: {
                    Image(systemName: "sparkles").font(.system(size: 12.5, weight: .medium))
                        .frame(width: Self.controlHeight, height: Self.controlHeight).barSurface()
                }
                .menuStyle(.button).menuIndicator(.hidden).buttonStyle(.plain).fixedSize()
            }
            Button { showWelcome = true } label: {
                Image(systemName: "gearshape").font(.system(size: 12.5, weight: .medium))
                    .frame(width: Self.controlHeight, height: Self.controlHeight).barSurface()
            }
            .buttonStyle(.plain).help("Editor Settings")
        }
        .frame(height: Self.controlHeight)
    }

    // MARK: Sidebar

    private var activityBar: some View {
        VStack(spacing: 6) {
            activityButton(.files, "doc.on.doc", "Files")
            activityButton(.search, "magnifyingglass", "Search")
            activityButton(.git, "arrow.triangle.branch", "Source Control", badge: model.gitPanel.badge)
            activityButton(.extensions, "puzzlepiece.extension", "Extensions")
            Spacer()
        }
        .padding(.top, 10)
    }

    private func activityButton(_ value: Activity, _ icon: String, _ help: String, badge: Int = 0) -> some View {
        let on = activity == value
        return Button { activity = value; if value == .search { DispatchQueue.main.async { searchFocused = true } } } label: {
            Image(systemName: icon).font(.system(size: 15, weight: .medium))
                .foregroundStyle(on ? Theme.brand : .secondary)
                .frame(width: 36, height: 36)
                .modifier(RowHighlight(selected: on, fill: accentFill))
                .overlay(alignment: .topTrailing) {
                    if badge > 0 {
                        Text(badge > 99 ? "99+" : "\(badge)").font(.system(size: 9, weight: .bold)).foregroundStyle(.white)
                            .padding(.horizontal, 4).frame(minWidth: 15, minHeight: 15)
                            .background(Theme.brand, in: Capsule()).offset(x: 3, y: -3)
                    }
                }
        }
        .buttonStyle(.plain).help(help)
    }

    private var sidebar: some View {
        VStack(spacing: 0) {
            switch activity {
            case .files:
                HStack(spacing: 6) {
                    Text("FILES").font(.system(size: 10.5, weight: .semibold)).tracking(0.6).foregroundStyle(.secondary)
                    Text("\(model.files.count)").font(.system(size: 10.5, weight: .semibold)).foregroundStyle(.secondary)
                        .padding(.horizontal, 6).padding(.vertical, 1).background(Color.primary.opacity(0.08), in: Capsule())
                    Spacer()
                }
                .padding(.horizontal, 16).padding(.top, 14).padding(.bottom, 4)
                fileTree
            case .search:
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                    TextField("Search in files", text: $model.query)
                        .textFieldStyle(.plain)
                        .focused($searchFocused)
                        .onChange(of: model.query) { _, value in model.search(value) }
                    if !model.query.isEmpty {
                        Button { model.query = "" } label: { Image(systemName: "xmark.circle.fill") }
                            .buttonStyle(.plain).foregroundStyle(.secondary)
                    }
                }
                .padding(.horizontal, 12).frame(height: 32)
                .background(Color.primary.opacity(0.06), in: Capsule())
                .padding(.horizontal, 10).padding(.top, 10).padding(.bottom, 6)
                if model.query.trimmingCharacters(in: .whitespaces).count >= 2 { searchResults } else {
                    Text("Type at least two characters").font(.system(size: 12)).foregroundStyle(.secondary).padding(16)
                    Spacer()
                }
            case .git:
                GitPanelView(panel: model.gitPanel) { model.open($0) }
            case .extensions:
                ExtensionsPanel(manager: extensions, runtime: model.extensionHost, selected: model.extensionDetail?.id) { model.extensionDetail = $0 }
            }
        }
    }

    private var fileTree: some View {
        ScrollView {
            LazyVStack(spacing: 0) {
                ForEach(model.rows) { row in
                    let node = row.node
                    let isFolder = node.children != nil
                    HStack(spacing: 6) {
                        Color.clear.frame(width: CGFloat(row.depth) * 14, height: 1)
                        if isFolder {
                            Image(systemName: model.expanded.contains(node.id) ? "chevron.down" : "chevron.right")
                                .font(.system(size: 9, weight: .bold)).foregroundStyle(.secondary).frame(width: 10)
                        } else {
                            Color.clear.frame(width: 10, height: 1)
                        }
                        PackIcon(pack: settings.iconPack, path: node.id, isFolder: isFolder, expanded: model.expanded.contains(node.id))
                        Text(node.name).lineLimit(1)
                        Spacer(minLength: 4)
                        if !isFolder, let mark = model.status[node.id] {
                            Text(String(mark)).font(.system(size: 10, weight: .bold, design: .monospaced)).foregroundStyle(color(for: mark))
                        }
                    }
                    .padding(.horizontal, 10).frame(height: 28)
                    .modifier(RowHighlight(selected: !isFolder && model.selected == node.id, fill: accentFill))
                    .padding(.horizontal, 6)
                    .contentShape(Rectangle())
                    .onTapGesture { if isFolder { model.toggle(node.id) } else { model.open(node.id) } }
                    .simultaneousGesture(TapGesture(count: 2).onEnded { if !isFolder { model.pin(node.id) } })
                }
            }
            .padding(.bottom, 8)
        }
    }

    private var searchResults: some View {
        List {
            if model.searching { HStack { ProgressView().controlSize(.small); Text("Searching…").foregroundStyle(.secondary) } }
            else if model.hits.isEmpty { Text("No results").foregroundStyle(.secondary) }
            ForEach(Dictionary(grouping: model.hits, by: \.path).keys.sorted(), id: \.self) { path in
                Section(path) {
                    ForEach(model.hits.filter { $0.path == path }) { hit in
                        Button { model.open(hit.path, line: hit.line) } label: {
                            HStack(alignment: .firstTextBaseline, spacing: 6) {
                                Text("\(hit.line)").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                                Text(hit.text).lineLimit(1).font(.system(size: 12, design: .monospaced))
                            }
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
        .listStyle(.sidebar)
        .scrollContentBackground(.hidden)
    }

    private func color(for mark: Character) -> Color {
        switch mark {
        case "M": .orange
        case "A", "U": .green
        case "D": .red
        case "R": .blue
        default: .secondary
        }
    }

    // MARK: Tabs and editor

    private var tabBar: some View {
        HStack(spacing: 0) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 0) {
                    if let target = model.extensionDetail {
                        HStack(spacing: 6) {
                            Image(systemName: "puzzlepiece.extension").font(.system(size: 11, weight: .semibold))
                            Text(target.title).lineLimit(1)
                            Button { model.extensionDetail = nil } label: {
                                Image(systemName: "xmark").font(.system(size: 9, weight: .bold)).frame(width: 14, height: 14)
                            }
                            .buttonStyle(.plain)
                        }
                        .font(.system(size: 12.5, weight: .semibold))
                        .padding(.horizontal, 12).frame(height: Self.controlHeight)
                        .modifier(RowHighlight(selected: true, fill: accentFill, capsule: true))
                        .padding(.horizontal, 2)
                    }
                    ForEach(model.tabs) { tab in
                        let isSelected = tab.id == model.selected && model.extensionDetail == nil
                        HStack(spacing: 6) {
                            Text(tab.name).italic(!tab.pinned).lineLimit(1)
                            Button { requestClose(tab.id) } label: {
                                Image(systemName: tab.isDirty ? "circle.fill" : "xmark")
                                    .font(.system(size: tab.isDirty ? 8 : 9, weight: .bold))
                                    .frame(width: 14, height: 14)
                            }
                            .buttonStyle(.plain)
                        }
                        .font(.system(size: 12.5, weight: isSelected ? .semibold : .regular))
                        .padding(.horizontal, 12).frame(height: Self.controlHeight)
                        .modifier(RowHighlight(selected: isSelected, fill: accentFill, capsule: true))
                        .padding(.horizontal, 2)
                        .contentShape(Rectangle())
                        .onTapGesture { model.extensionDetail = nil; model.selected = tab.id }
                        .simultaneousGesture(TapGesture(count: 2).onEnded { model.pin(tab.id) })
                        .help(tab.id)
                    }
                }
            }
            Spacer(minLength: 0)
            if let tab = model.current, tab.hasPreview, model.extensionDetail == nil {
                ModeSwitch(mode: tab.mode) { model.setMode($0, for: tab.id) }
                    .padding(.trailing, 6)
            }
            Color.clear.frame(width: notchWidth + Self.notchHeight / 2 + 8, height: 1)
        }
        .padding(.leading, 6)
        .frame(height: Self.notchHeight)
    }

    @ViewBuilder private var editor: some View {
        if let target = model.extensionDetail {
            ExtensionDetailView(target: target, manager: extensions, runtime: model.extensionHost, theme: settings.theme)
        } else if let tab = model.current {
            if tab.unreadable {
                ContentUnavailable(title: "Can’t display this file", detail: "It is binary or larger than 4 MB.")
            } else if tab.hasPreview, tab.mode == .preview {
                PreviewView(root: model.root, path: tab.id, text: tab.text, theme: settings.theme) { model.open($0) }
            } else {
                MonacoView(
                    host: model.host, path: tab.id, theme: settings.theme, fontSize: settings.fontSize,
                    tabSize: settings.tabSize, wrap: settings.wordWrap,
                    line: model.jump?.path == tab.id ? model.jump?.line : nil,
                    onJumped: { model.jump = nil })
                .overlay(alignment: .topTrailing) {
                    if model.find.revealed {
                        FindBar(model: model, background: Color(nsColor: settings.theme.backgroundColor))
                            .onGeometryChange(for: CGRect.self) { $0.frame(in: .named("monaco")) } action: { model.host.webView.passthrough = $0 }
                            .onDisappear { model.host.webView.passthrough = .zero }
                            .padding(.top, 10).padding(.trailing, 22)
                    }
                }
                .coordinateSpace(.named("monaco"))
            }
        } else {
            EmptyEditor(repository: model.title)
        }
    }

    private var statusBar: some View {
        HStack(spacing: 12) {
            Text(model.selected ?? model.root.path).lineLimit(1).truncationMode(.middle)
            Spacer()
            ForEach(model.extensionHost.statusItems.sorted { $0.priority > $1.priority }) { item in
                Button { if let command = item.command { model.extensionHost.runCommand(command) } } label: { Text(item.text) }
                    .buttonStyle(.plain).help(item.tooltip ?? item.extensionID)
            }
            if let path = model.selected {
                Text("Ln \(model.cursor.line), Col \(model.cursor.column)")
                Text(model.languages[path] ?? "Plain Text")
                if model.current?.isDirty == true { Text("Unsaved").foregroundStyle(.orange) }
            }
        }
        .font(.caption).foregroundStyle(.secondary)
        .padding(.horizontal, 14).frame(height: 26)
    }
}

private struct ThemedChrome: ViewModifier {
    let theme: EditorTheme

    @ViewBuilder func body(content: Content) -> some View {
        if theme.isSystem {
            content
        } else {
            content
                .preferredColorScheme(theme.colorScheme)
                .tint(Theme.brand)
                .foregroundStyle(Color(nsColor: theme.foregroundColor))
        }
    }
}

private final class ThemerView: NSView {
    var theme = EditorTheme.all[0] { didSet { applied = nil; apply() } }
    private var applied: NSColor?
    private var observer: NSObjectProtocol?

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        observer.map(NotificationCenter.default.removeObserver)
        observer = nil
        guard let window else { return }
        apply()
        observer = NotificationCenter.default.addObserver(forName: NSWindow.didUpdateNotification, object: window, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, let window = self.window else { return }
                if !window.titlebarAppearsTransparent || window.backgroundColor !== self.applied { self.apply() }
            }
        }
    }

    func apply() {
        guard let window else { return }
        let color = theme.windowColor
        applied = color
        window.appearance = theme.appearance
        window.isMovableByWindowBackground = true
        window.titleVisibility = .visible
        if !window.styleMask.contains(.fullSizeContentView) { window.styleMask.insert(.fullSizeContentView) }
        window.titlebarAppearsTransparent = true
        window.titlebarSeparatorStyle = .none
        window.backgroundColor = color
    }
}

private struct WindowThemer: NSViewRepresentable {
    let theme: EditorTheme

    func makeNSView(context: Context) -> ThemerView {
        let view = ThemerView()
        view.theme = theme
        return view
    }

    func updateNSView(_ view: ThemerView, context: Context) { view.theme = theme }
}

private struct ContentUnavailable: View {
    let title: String
    let detail: String

    var body: some View {
        VStack(spacing: 6) {
            Text(title).font(.headline)
            Text(detail).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

private struct EmptyEditor: View {
    let repository: String

    private let shortcuts: [(String, String)] = [
        ("Go to file", "⌘P"), ("Search in files", "⇧⌘F"), ("Command palette", "⇧⌘P"), ("Find in file", "⌘F"),
    ]

    var body: some View {
        VStack(spacing: 22) {
            VStack(spacing: 10) {
                if let mark = BrandArt.mark {
                    Image(nsImage: mark).resizable().scaledToFit().frame(width: 54, height: 54)
                        .foregroundStyle(Color.primary.opacity(0.22))
                }
                Text(repository).font(.system(size: 17, weight: .semibold))
                Text("Pick a file on the left to start editing").font(.system(size: 13)).foregroundStyle(.secondary)
            }
            VStack(spacing: 0) {
                ForEach(Array(shortcuts.enumerated()), id: \.offset) { index, item in
                    if index > 0 { Divider().opacity(0.5) }
                    HStack {
                        Text(item.0).font(.system(size: 13))
                        Spacer(minLength: 24)
                        Text(item.1).font(.system(size: 12, weight: .medium)).foregroundStyle(.secondary)
                            .padding(.horizontal, 8).frame(height: 22)
                            .background(Color.primary.opacity(0.07), in: Capsule())
                    }
                    .padding(.horizontal, 14).frame(height: 38)
                }
            }
            .frame(width: 280)
            .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

private struct QuickOpenSheet: View {
    let model: EditorModel
    @Binding var isPresented: Bool
    @State private var text = ""
    @State private var selection: String?
    @FocusState private var focused: Bool

    private var matches: [String] { model.quickOpenMatches(text) }

    private var settings: EditorSettings { EditorSettings.shared }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass").font(.system(size: 13, weight: .medium)).foregroundStyle(.secondary)
                TextField("Go to file", text: $text)
                    .textFieldStyle(.plain).font(.system(size: 15)).focused($focused)
                    .onSubmit { open(selection ?? matches.first) }
                    .onChange(of: text) { _, _ in selection = matches.first }
                    .onKeyPress(.downArrow) { move(1); return .handled }
                    .onKeyPress(.upArrow) { move(-1); return .handled }
                    .onKeyPress(.escape) { isPresented = false; return .handled }
            }
            .padding(.horizontal, 14).frame(height: 38)
            .background(Color.primary.opacity(0.06), in: Capsule())
            .padding(12)
            HStack(spacing: 6) {
                Text("FILES").font(.system(size: 10.5, weight: .semibold)).tracking(0.6).foregroundStyle(.secondary)
                Text("\(matches.count)").font(.system(size: 10.5, weight: .semibold)).foregroundStyle(.secondary)
                    .padding(.horizontal, 6).padding(.vertical, 1).background(Color.primary.opacity(0.08), in: Capsule())
                Spacer()
            }
            .padding(.horizontal, 20).padding(.bottom, 4)
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(matches, id: \.self) { path in
                            row(path)
                        }
                    }
                    .padding(.horizontal, 6).padding(.bottom, 8)
                }
                .onChange(of: selection) { _, value in if let value { proxy.scrollTo(value) } }
            }
        }
        .frame(width: 560, height: 420)
        .background(Color(nsColor: settings.theme.windowColor))
        .onAppear { focused = true; selection = matches.first }
    }

    private func row(_ path: String) -> some View {
        let folder = (path as NSString).deletingLastPathComponent
        return HStack(spacing: 8) {
            PackIcon(pack: settings.iconPack, path: path, isFolder: false)
            Text((path as NSString).lastPathComponent).lineLimit(1)
            if !folder.isEmpty {
                Text(folder).font(.system(size: 12)).foregroundStyle(.secondary).lineLimit(1).truncationMode(.head)
            }
            Spacer(minLength: 4)
        }
        .padding(.horizontal, 10).frame(height: 28)
        .modifier(RowHighlight(selected: selection == path, fill: Theme.brand.opacity(0.16)))
        .id(path)
        .contentShape(Rectangle())
        .onTapGesture { open(path) }
    }

    private func move(_ delta: Int) {
        guard let current = selection.flatMap({ matches.firstIndex(of: $0) }) else { selection = matches.first; return }
        selection = matches[max(0, min(matches.count - 1, current + delta))]
    }

    private func open(_ path: String?) {
        guard let path else { return }
        model.open(path)
        isPresented = false
    }
}

/// Asks before the window closes with unsaved files, and shows the usual dot in the close button.
private struct WindowCloseGuard: NSViewRepresentable {
    let model: EditorModel

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        DispatchQueue.main.async {
            guard let window = view.window else { return }
            let proxy = CloseProxy(model: model, original: window.delegate)
            context.coordinator.proxy = proxy
            window.delegate = proxy
        }
        return view
    }

    func updateNSView(_ view: NSView, context: Context) {
        view.window?.isDocumentEdited = !model.dirtyTabs.isEmpty
    }

    func makeCoordinator() -> Coordinator { Coordinator() }
    final class Coordinator { var proxy: CloseProxy? }
}

private final class CloseProxy: NSObject, NSWindowDelegate {
    private let model: EditorModel
    private weak var original: NSWindowDelegate?

    init(model: EditorModel, original: NSWindowDelegate?) {
        self.model = model
        self.original = original
    }

    override func responds(to selector: Selector!) -> Bool {
        super.responds(to: selector) || (original?.responds(to: selector) ?? false)
    }

    override func forwardingTarget(for selector: Selector!) -> Any? { original }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        let dirty = MainActor.assumeIsolated { model.dirtyTabs.count }
        guard dirty > 0 else { return true }
        let alert = NSAlert()
        alert.messageText = "You have unsaved changes"
        alert.informativeText = "\(dirty) file\(dirty == 1 ? " has" : "s have") changes that haven’t been saved."
        alert.addButton(withTitle: "Save All")
        alert.addButton(withTitle: "Don’t Save")
        alert.addButton(withTitle: "Cancel")
        switch alert.runModal() {
        case .alertFirstButtonReturn:
            let model = self.model
            Task { @MainActor in
                await model.saveAll()
                sender.close()
            }
            return false
        case .alertSecondButtonReturn: return true
        default: return false
        }
    }
}

struct RowHighlight: ViewModifier {
    let selected: Bool
    let fill: Color
    var capsule = false
    @State private var hovering = false

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: capsule ? 13 : 10, style: .continuous)
        content
            .background(selected ? fill : (hovering ? Color.primary.opacity(0.055) : .clear), in: shape)
            .onHover { hovering = $0 }
    }
}

private struct NotchedPanel: Shape {
    var radius: CGFloat
    var notch: CGSize?

    func path(in rect: CGRect) -> Path {
        var path = Path()
        guard let notch, notch.width > 0 else {
            path.addRoundedRect(in: rect, cornerSize: CGSize(width: radius, height: radius), style: .continuous)
            return path
        }
        let x0 = rect.maxX - notch.width
        let r = notch.height / 2
        path.move(to: CGPoint(x: rect.minX + x0 / 2, y: rect.minY))
        path.addArc(tangent1End: CGPoint(x: x0, y: rect.minY), tangent2End: CGPoint(x: x0, y: rect.minY + notch.height), radius: r)
        path.addArc(tangent1End: CGPoint(x: x0, y: rect.minY + notch.height), tangent2End: CGPoint(x: rect.maxX, y: rect.minY + notch.height), radius: r)
        path.addArc(tangent1End: CGPoint(x: rect.maxX, y: rect.minY + notch.height), tangent2End: CGPoint(x: rect.maxX, y: rect.maxY), radius: radius)
        path.addArc(tangent1End: CGPoint(x: rect.maxX, y: rect.maxY), tangent2End: CGPoint(x: rect.minX, y: rect.maxY), radius: radius)
        path.addArc(tangent1End: CGPoint(x: rect.minX, y: rect.maxY), tangent2End: CGPoint(x: rect.minX, y: rect.minY), radius: radius)
        path.addArc(tangent1End: CGPoint(x: rect.minX, y: rect.minY), tangent2End: CGPoint(x: x0, y: rect.minY), radius: radius)
        path.closeSubpath()
        return path
    }
}

private struct EditorPanel: ViewModifier {
    let fill: Color?
    var notch: CGSize?
    @Environment(\.colorScheme) private var scheme

    func body(content: Content) -> some View {
        let light = scheme == .light
        let shape = NotchedPanel(radius: Theme.panelRadius, notch: notch)
        let base = fill ?? (light ? Color(nsColor: .textBackgroundColor) : Color(red: 0.118, green: 0.122, blue: 0.149))
        content
            .background {
                shape.fill(base).shadow(color: .black.opacity(light ? 0.09 : 0.35), radius: light ? 14 : 16, y: light ? 5 : 6)
            }
            .clipShape(shape)
            .overlay(shape.stroke(Color.primary.opacity(light ? 0.11 : 0.12), lineWidth: 2).clipShape(shape))
    }
}

private extension View {
    func editorPanel(fill: Color?, notch: CGSize? = nil) -> some View { modifier(EditorPanel(fill: fill, notch: notch)) }
}

#if DEBUG
private struct SnapshotProbe: NSViewRepresentable {
    let model: EditorModel

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        let env = ProcessInfo.processInfo.environment
        guard let output = env["GITWOLF_EDITOR_SNAPSHOT"] else { return view }
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
            if let file = env["GITWOLF_EDITOR_FILE"] { model.open(file) }
            if let id = env["GITWOLF_EDITOR_EXTENSION"], let item = ExtensionManager.shared.installed.first(where: { $0.id == id }) { model.extensionDetail = .installed(item) }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 4) {
            if let command = env["GITWOLF_EDITOR_COMMAND"] {
                if command == "find" { model.openFind(replace: true); model.setSearch(env["GITWOLF_EDITOR_SEARCH"] ?? "let") } else { model.command(command) }
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) {
            if let js = env["GITWOLF_EDITOR_JS"] { model.host.webView.evaluateJavaScript(js) { value, error in print("[js]", value ?? "nil", error.map { "\($0)" } ?? "") } }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 6) {
            guard let content = view.window?.contentView?.superview ?? view.window?.contentView, let rep = content.bitmapImageRepForCachingDisplay(in: content.bounds) else { exit(1) }
            content.cacheDisplay(in: content.bounds, to: rep)
            let web = model.host.webView
            web.takeSnapshot(with: nil) { image, _ in
                let size = content.bounds.size
                let canvas = NSImage(size: size)
                canvas.lockFocus()
                NSColor(white: 0.1, alpha: 1).setFill()
                NSRect(origin: .zero, size: size).fill()
                NSImage(cgImage: rep.cgImage!, size: size).draw(in: NSRect(origin: .zero, size: size))
                if let image, web.window != nil {
                    var frame = web.convert(web.bounds, to: content)
                    if content.isFlipped { frame.origin.y = size.height - frame.maxY }
                    image.draw(in: frame)
                    let scale = CGFloat(rep.pixelsWide) / size.width
                    let overlay = NSRect(x: frame.maxX - 640, y: frame.maxY - 130, width: 640, height: 130)
                    let source = NSRect(x: overlay.minX * scale, y: (size.height - overlay.maxY) * scale, width: overlay.width * scale, height: overlay.height * scale)
                    if env["GITWOLF_EDITOR_COMMAND"] == "find", let full = rep.cgImage, let piece = full.cropping(to: source) {
                        NSImage(cgImage: piece, size: overlay.size).draw(in: overlay)
                    }
                }
                canvas.unlockFocus()
                if let tiff = canvas.tiffRepresentation, let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]) {
                    try? png.write(to: URL(fileURLWithPath: output))
                }
                exit(0)
            }
        }
        return view
    }

    func updateNSView(_ view: NSView, context: Context) {}
}
#endif

private struct ModeSwitch: View {
    let mode: EditorTab.Mode
    let select: (EditorTab.Mode) -> Void
    @Namespace private var pill
    @State private var hovered: EditorTab.Mode?

    var body: some View {
        HStack(spacing: 0) {
            segment(.preview, "Preview", "eye")
            segment(.edit, "Edit", "pencil")
        }
        .padding(2)
        .background(Color.primary.opacity(0.06), in: Capsule())
        .help("Switch between preview and edit (⇧⌘V)")
    }

    private func segment(_ value: EditorTab.Mode, _ title: String, _ icon: String) -> some View {
        let on = mode == value
        return HStack(spacing: 5) {
            Image(systemName: icon).font(.system(size: 11, weight: .semibold))
            Text(title).font(.system(size: 12.5, weight: on ? .semibold : .medium))
        }
        .foregroundStyle(on ? Theme.brand : .secondary)
        .padding(.horizontal, 12).frame(height: 30)
        .background {
            if on {
                Capsule().fill(Theme.brand.opacity(0.16)).matchedGeometryEffect(id: "pill", in: pill)
            } else if hovered == value {
                Capsule().fill(Color.primary.opacity(0.055))
            }
        }
        .contentShape(Capsule())
        .onHover { hovered = $0 ? value : (hovered == value ? nil : hovered) }
        .onTapGesture { withAnimation(.snappy(duration: 0.18)) { select(value) } }
    }
}

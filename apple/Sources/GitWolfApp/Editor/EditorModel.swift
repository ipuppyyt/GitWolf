import SwiftUI
import AppKit
import GitWolfCore
import Observation

struct FileNode: Identifiable, Hashable {
    let id: String
    let name: String
    var children: [FileNode]?
}

struct EditorTab: Identifiable, Equatable {
    enum Mode { case edit, preview }

    let id: String
    var text: String
    var dirty = false
    var diskDate: Date?
    var unreadable = false
    var pinned = false
    var mode = Mode.edit

    var hasPreview: Bool { ["md", "markdown", "html", "htm"].contains((id as NSString).pathExtension.lowercased()) }

    var name: String { (id as NSString).lastPathComponent }
    var isDirty: Bool { dirty }
}

struct SearchHit: Identifiable, Hashable {
    let id = UUID()
    let path: String
    let line: Int
    let text: String
}

private final class Folder {
    var folders: [String: Folder] = [:]
    var files: [String] = []
}

struct FindState: Equatable {
    var revealed = false
    var showReplace = false
    var search = ""
    var replace = ""
    var regex = false
    var word = false
    var matchCase = false
    var preserve = false
    var inSelection = false
    var count = 0
    var position = 0
}

@MainActor @Observable
final class EditorModel {
    let root: URL
    private let git: GitRunner

    var files: [String] = []
    var tree: [FileNode] = []
    var status: [String: Character] = [:]
    var tabs: [EditorTab] = []
    var selected: String?
    var extensionDetail: ExtensionTarget?
    var jump: (path: String, line: Int)?
    var errorMessage: String?
    var query = ""
    var hits: [SearchHit] = []
    var searching = false
    var expanded: Set<String> = []
    private var searchTask: Task<Void, Never>?
    private var saveTask: Task<Void, Never>?
    let host = MonacoHost()
    let extensionHost: ExtensionHostController
    let gitPanel: GitPanelModel
    var languages: [String: String] = [:]
    var cursor = (line: 1, column: 1)
    var quickOpenRequested = false
    var requestClose: String?
    var settingsRequested = false
    var find = FindState()
    var findFocusTick = 0
    var findFocusReplace = false
    var searchRequested = false

    struct Row: Identifiable {
        let node: FileNode
        let depth: Int
        var id: String { node.id }
    }

    var rows: [Row] {
        var result: [Row] = []
        func walk(_ nodes: [FileNode], depth: Int) {
            for node in nodes {
                result.append(Row(node: node, depth: depth))
                if let children = node.children, expanded.contains(node.id) { walk(children, depth: depth + 1) }
            }
        }
        walk(tree, depth: 0)
        return result
    }

    func toggle(_ folder: String) {
        if expanded.contains(folder) { expanded.remove(folder) } else { expanded.insert(folder) }
    }

    private func reveal(_ path: String) {
        var prefix = ""
        for part in path.split(separator: "/").dropLast() {
            prefix += part + "/"
            expanded.insert(prefix)
        }
    }

    init(root: URL) {
        self.root = root
        git = GitRunner(workingDirectory: root)
        gitPanel = GitPanelModel(root: root)
        extensionHost = ExtensionHostController(root: root, monaco: host)
        gitPanel.didChange = { [weak self] in Task { await self?.refreshOnActivate() } }
        host.onDirty = { [weak self] path, dirty in self?.markDirty(path, dirty) }
        host.onSave = { [weak self] path in Task { await self?.save(path) } }
        host.onSaveAll = { [weak self] in Task { await self?.saveAll() } }
        host.onQuickOpen = { [weak self] in self?.quickOpenRequested = true }
        host.onClose = { [weak self] path in self?.requestClose = path }
        host.onCursor = { [weak self] line, column in self?.cursor = (line, column) }
        host.onFind = { [weak self] body in self?.applyFind(body) }
        host.onFindRequest = { [weak self] replace in self?.openFind(replace: replace) }
        host.onLanguage = { [weak self] path, name in self?.languages[path] = name }
        extensionHost.onOpenFile = { [weak self] path, line in self?.open(path, line: line) }
    }

    var title: String { root.lastPathComponent }
    var dirtyTabs: [EditorTab] { tabs.filter(\.isDirty) }
    var current: EditorTab? { tabs.first { $0.id == selected } }

    // MARK: Files

    func reload() async {
        async let list = try? git.run(["ls-files", "-z", "--cached", "--others", "--exclude-standard"], readOnly: true)
        async let state = try? git.run(["status", "--porcelain", "-z", "-uall"], readOnly: true)
        let (listed, changed) = await (list, state)
        if let listed {
            let manager = FileManager.default
            files = String(decoding: listed, as: UTF8.self).split(separator: "\0").map(String.init)
                .filter { manager.fileExists(atPath: root.appendingPathComponent($0).path) }
            tree = Self.buildTree(files)
        }
        if let changed { status = Self.parseStatus(changed) }
        await gitPanel.refresh()
    }

    func refreshStatus() async {
        if let data = try? await git.run(["status", "--porcelain", "-z", "-uall"], readOnly: true) {
            status = Self.parseStatus(data)
        }
        await gitPanel.refresh()
    }

    func refreshOnActivate() async {
        await reload()
        for index in tabs.indices where !tabs[index].isDirty && !tabs[index].unreadable {
            let url = root.appendingPathComponent(tabs[index].id)
            guard let date = Self.modified(url), date != tabs[index].diskDate,
                  let text = try? String(contentsOf: url, encoding: .utf8) else { continue }
            tabs[index].text = text
            tabs[index].diskDate = date
            host.replace(tabs[index].id, text: text)
        }
    }

    private static func parseStatus(_ data: Data) -> [String: Character] {
        var result: [String: Character] = [:]
        let entries = String(decoding: data, as: UTF8.self).split(separator: "\0", omittingEmptySubsequences: true)
        var index = 0
        while index < entries.count {
            let entry = entries[index]
            index += 1
            guard entry.count > 3 else { continue }
            let x = entry[entry.startIndex]
            let y = entry[entry.index(after: entry.startIndex)]
            let path = String(entry.dropFirst(3))
            if x == "R" || x == "C" { index += 1 }
            let mark: Character = x == "?" ? "U" : (y != " " ? y : x)
            result[path] = mark
        }
        return result
    }

    private static func buildTree(_ paths: [String]) -> [FileNode] {
        let rootFolder = Folder()
        for path in paths {
            let parts = path.split(separator: "/").map(String.init)
            guard let last = parts.last else { continue }
            var folder = rootFolder
            for part in parts.dropLast() {
                if let next = folder.folders[part] { folder = next } else {
                    let next = Folder()
                    folder.folders[part] = next
                    folder = next
                }
            }
            folder.files.append(last)
        }
        func nodes(_ folder: Folder, prefix: String) -> [FileNode] {
            let order: (String, String) -> Bool = { $0.localizedStandardCompare($1) == .orderedAscending }
            let dirs = folder.folders.keys.sorted(by: order).map { name in
                FileNode(id: prefix + name + "/", name: name, children: nodes(folder.folders[name]!, prefix: prefix + name + "/"))
            }
            let leaves = folder.files.sorted(by: order).map { FileNode(id: prefix + $0, name: $0, children: nil) }
            return dirs + leaves
        }
        return nodes(rootFolder, prefix: "")
    }

    private static func modified(_ url: URL) -> Date? {
        (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date
    }

    // MARK: Tabs

    func open(_ path: String, line: Int? = nil, pin: Bool = false) {
        extensionDetail = nil
        if let line { jump = (path, line) }
        reveal(path)
        if let index = tabs.firstIndex(where: { $0.id == path }) {
            selected = path
            if pin { tabs[index].pinned = true }
            return
        }
        let url = root.appendingPathComponent(path)
        guard let data = try? Data(contentsOf: url) else {
            errorMessage = "Couldn’t read \(path)."
            return
        }
        var tab: EditorTab
        if data.count > 4_000_000 || data.prefix(8000).contains(0) {
            tab = EditorTab(id: path, text: "", unreadable: true)
        } else if let text = String(data: data, encoding: .utf8) {
            tab = EditorTab(id: path, text: text)
        } else {
            tab = EditorTab(id: path, text: "", unreadable: true)
        }
        tab.diskDate = Self.modified(url)
        tab.pinned = pin || line != nil
        if tab.hasPreview, line == nil { tab.mode = .preview }
        if !tab.unreadable { host.open(path, text: tab.text) }
        if !tab.pinned, let index = tabs.firstIndex(where: { !$0.pinned && !$0.isDirty }) {
            host.close(tabs[index].id)
            tabs[index] = tab
        } else {
            tabs.append(tab)
        }
        selected = path
    }

    func pin(_ path: String) {
        if let index = tabs.firstIndex(where: { $0.id == path }) { tabs[index].pinned = true }
    }

    func setMode(_ mode: EditorTab.Mode, for path: String) {
        guard tabs.contains(where: { $0.id == path }) else { return }
        Task {
            if mode == .preview, let text = await host.text(path), let index = tabs.firstIndex(where: { $0.id == path }) {
                tabs[index].text = text
            }
            if let index = tabs.firstIndex(where: { $0.id == path }) { tabs[index].mode = mode }
        }
    }

    func markDirty(_ path: String, _ dirty: Bool) {
        guard let index = tabs.firstIndex(where: { $0.id == path }) else { return }
        tabs[index].dirty = dirty
        guard dirty else { return }
        tabs[index].pinned = true
        if EditorSettings.shared.autoSave {
            saveTask?.cancel()
            saveTask = Task {
                try? await Task.sleep(for: .seconds(1))
                if !Task.isCancelled { await save(path) }
            }
        }
    }

    func save(_ path: String) async {
        guard let index = tabs.firstIndex(where: { $0.id == path }), !tabs[index].unreadable,
              let text = await host.text(path) else { return }
        let url = root.appendingPathComponent(path)
        do {
            try Data(text.utf8).write(to: url)
            if let index = tabs.firstIndex(where: { $0.id == path }) {
                tabs[index].text = text
                tabs[index].diskDate = Self.modified(url)
            }
            host.markSaved(path)
            await refreshStatus()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func saveCurrent() { if let path = selected { Task { await save(path) } } }
    func selectTab(offset: Int) {
        guard tabs.count > 1, let index = tabs.firstIndex(where: { $0.id == selected }) else { return }
        selected = tabs[(index + offset + tabs.count) % tabs.count].id
    }
    func closeCurrent() { requestClose = selected }
    func command(_ id: String) { host.command(id) }

    private func applyFind(_ body: [String: Any]) {
        var next = find
        next.revealed = body["revealed"] as? Bool ?? false
        next.showReplace = body["showReplace"] as? Bool ?? false
        next.search = body["search"] as? String ?? ""
        next.replace = body["replace"] as? String ?? ""
        next.regex = body["regex"] as? Bool ?? false
        next.word = body["word"] as? Bool ?? false
        next.matchCase = body["matchCase"] as? Bool ?? false
        next.preserve = body["preserve"] as? Bool ?? false
        next.inSelection = body["inSelection"] as? Bool ?? false
        next.count = body["count"] as? Int ?? 0
        next.position = body["position"] as? Int ?? 0
        if next.revealed && !find.revealed { findFocusReplace = next.showReplace && !next.search.isEmpty; findFocusTick += 1 }
        if next != find { find = next }
    }

    func openFind(replace: Bool) {
        host.findStart(replace: replace)
        findFocusReplace = replace && !find.search.isEmpty
        findFocusTick += 1
    }
    func closeFind() { host.findCall("findClose") }
    func setSearch(_ text: String) { find.search = text; host.findSet(["search": text]) }
    func setReplace(_ text: String) { find.replace = text; host.findSet(["replace": text]) }
    func toggleRegex() { find.regex.toggle(); host.findSet(["regex": find.regex]) }
    func toggleWord() { find.word.toggle(); host.findSet(["word": find.word]) }
    func toggleCase() { find.matchCase.toggle(); host.findSet(["matchCase": find.matchCase]) }
    func togglePreserve() { find.preserve.toggle(); host.findSet(["preserve": find.preserve]) }
    func toggleReplaceRow() { find.showReplace.toggle(); host.findSet(["showReplace": find.showReplace]) }
    func toggleInSelection() { find.inSelection.toggle(); host.findCall("findInSelection", find.inSelection) }
    func findNext() { host.findCall("findNext") }
    func findPrevious() { host.findCall("findPrev") }
    func replaceOne() { host.findCall("findReplace") }
    func replaceAll() { host.findCall("findReplaceAll") }
    func selectAllMatches() { host.findCall("findSelectAll") }
    func togglePreview() {
        guard let tab = current, tab.hasPreview else { return }
        setMode(tab.mode == .preview ? .edit : .preview, for: tab.id)
    }

    func saveAll() async {
        for tab in dirtyTabs { await save(tab.id) }
    }

    func close(_ path: String) {
        guard let index = tabs.firstIndex(where: { $0.id == path }) else { return }
        host.close(path)
        tabs.remove(at: index)
        if selected == path { selected = tabs.isEmpty ? nil : tabs[min(index, tabs.count - 1)].id }
    }

    // MARK: Search

    func search(_ text: String) {
        searchTask?.cancel()
        guard text.trimmingCharacters(in: .whitespaces).count >= 2 else {
            hits = []
            searching = false
            return
        }
        searching = true
        searchTask = Task {
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled else { return }
            let output = try? await git.run(["grep", "-n", "-I", "-i", "-F", "--null", "--untracked", "-e", text],
                                            readOnly: true, allowedExitCodes: [0, 1])
            guard !Task.isCancelled else { return }
            var found: [SearchHit] = []
            for line in String(decoding: output ?? Data(), as: UTF8.self).split(separator: "\n", omittingEmptySubsequences: true) {
                let parts = line.split(separator: "\0", maxSplits: 2, omittingEmptySubsequences: false)
                guard parts.count == 3, let number = Int(parts[1]) else { continue }
                found.append(SearchHit(path: String(parts[0]), line: number,
                                       text: parts[2].trimmingCharacters(in: .whitespaces)))
                if found.count >= 300 { break }
            }
            hits = found
            searching = false
        }
    }

    // MARK: Quick open

    func quickOpenMatches(_ text: String) -> [String] {
        let needle = text.lowercased().filter { !$0.isWhitespace }
        guard !needle.isEmpty else { return Array(files.prefix(50)) }
        var scored: [(String, Int)] = []
        for path in files {
            if let score = Self.fuzzy(needle, in: path) { scored.append((path, score)) }
        }
        return scored.sorted { $0.1 != $1.1 ? $0.1 > $1.1 : $0.0.count < $1.0.count }.prefix(50).map(\.0)
    }

    private static func fuzzy(_ needle: String, in path: String) -> Int? {
        let hay = Array(path.lowercased())
        let name = (path as NSString).lastPathComponent.lowercased()
        var score = 0
        var position = 0
        var previous = -2
        for ch in needle {
            guard let found = hay[position...].firstIndex(of: ch) else { return nil }
            score += found == previous + 1 ? 6 : 1
            if found == 0 || hay[found - 1] == "/" || hay[found - 1] == "." || hay[found - 1] == "_" || hay[found - 1] == "-" { score += 4 }
            previous = found
            position = found + 1
        }
        if name.contains(needle) { score += 40 }
        if name.hasPrefix(needle) { score += 20 }
        return score
    }
}

extension FocusedValues {
    @Entry var editor: EditorModel?
}

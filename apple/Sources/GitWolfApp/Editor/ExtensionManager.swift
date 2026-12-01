import AppKit
import GitWolfCore
import Observation
import SwiftUI

@MainActor @Observable
final class ExtensionManager {
    static let shared = ExtensionManager()

    private let store = ExtensionStore(root: ExtensionStore.defaultRoot)

    private(set) var installed: [InstalledExtension] = []
    private(set) var disabled: Set<String> = []
    private(set) var results: [RegistryExtension] = []
    private(set) var busy: Set<String> = []
    private(set) var searching = false
    private(set) var revision = 0
    var query = ""
    var message: String?
    private var searchTask: Task<Void, Never>?

    private init() { reload() }

    func isInstalled(_ item: RegistryExtension) -> Bool { installed.contains { $0.id == item.id } }

    struct IconThemeChoice: Identifiable { let id: String; let label: String; let extensionName: String }

    private var iconIndexes: [String: IconThemeIndex] = [:]
    private var iconCache: [URL: NSImage] = [:]

    var iconThemes: [IconThemeChoice] {
        installed.filter { !disabled.contains($0.id) }.flatMap { item in
            item.iconThemes.filter { iconIndexes["ext:\(item.id):\($0.id)"] != nil }
                .map { IconThemeChoice(id: "ext:\(item.id):\($0.id)", label: $0.label, extensionName: item.displayName) }
        }
    }

    func icon(themeID: String, name: String, isFolder: Bool, expanded: Bool) -> IconThemeIcon? {
        guard !themeID.isEmpty, let index = iconIndexes[themeID] else { return nil }
        return index.icon(forName: name, isFolder: isFolder, expanded: expanded)
    }

    func image(_ url: URL) -> NSImage? {
        if let cached = iconCache[url] { return cached }
        guard let image = NSImage(contentsOf: url) else { return nil }
        iconCache[url] = image
        return image
    }

    private var fontDescriptors: [URL: CTFontDescriptor] = [:]

    func font(_ url: URL, size: CGFloat) -> CTFont? {
        if fontDescriptors[url] == nil {
            guard var data = try? Data(contentsOf: url) else { return nil }
            if url.pathExtension.lowercased() == "woff" { guard let converted = WOFFConverter.sfnt(from: data) else { return nil }; data = converted }
            guard let descriptor = (CTFontManagerCreateFontDescriptorsFromData(data as CFData) as? [CTFontDescriptor])?.first else { return nil }
            fontDescriptors[url] = descriptor
        }
        return fontDescriptors[url].map { CTFontCreateWithFontDescriptor($0, size, nil) }
    }

    func reload() {
        installed = store.installed()
        disabled = store.disabled()
        iconCache = [:]
        fontDescriptors = [:]
        iconIndexes = [:]
        for item in installed where !disabled.contains(item.id) {
            for theme in item.iconThemes {
                guard let url = Self.inside(item.directory, theme.path), let index = IconThemeIndex(file: url, root: item.directory), index.usable else { continue }
                iconIndexes["ext:\(item.id):\(theme.id)"] = index
            }
        }
        EditorTheme.fromExtensions = installed.filter { !disabled.contains($0.id) }.flatMap(Self.themes)
        revision += 1
    }

    func search(_ text: String) {
        searchTask?.cancel()
        query = text
        searchTask = Task {
            try? await Task.sleep(for: .milliseconds(350))
            guard !Task.isCancelled else { return }
            searching = true
            defer { searching = false }
            do {
                let found = try await OpenVSX.search(text)
                guard !Task.isCancelled else { return }
                results = found
                message = nil
            } catch {
                guard !Task.isCancelled else { return }
                message = "Could not reach Open VSX. Check your connection."
            }
        }
    }

    func install(_ item: RegistryExtension) {
        busy.insert(item.id)
        Task {
            defer { busy.remove(item.id) }
            do {
                let file = try await OpenVSX.download(item)
                defer { try? FileManager.default.removeItem(at: file) }
                try await Task.detached { [store] in try store.install(vsix: file) }.value
                message = nil
                reload()
            } catch {
                message = error.localizedDescription
            }
        }
    }

    func installFile() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.init(filenameExtension: "vsix") ?? .zip]
        panel.allowsMultipleSelection = false
        panel.message = "Choose a VS Code extension (.vsix)"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        busy.insert(url.path)
        Task {
            defer { busy.remove(url.path) }
            do {
                try await Task.detached { [store] in try store.install(vsix: url) }.value
                message = nil
                reload()
            } catch {
                message = error.localizedDescription
            }
        }
    }

    func uninstall(_ item: InstalledExtension) {
        store.uninstall(id: item.id)
        reload()
    }

    func setEnabled(_ item: InstalledExtension, _ enabled: Bool) {
        var off = disabled
        if enabled { off.remove(item.id) } else { off.insert(item.id) }
        store.setDisabled(off)
        reload()
    }

    func payload() -> [String: Any] {
        let active = installed.filter { !disabled.contains($0.id) }
        var languages: [[String: Any]] = []
        var snippetGroups: [[String: Any]] = []
        for item in active {
            for language in item.languages {
                var entry: [String: Any] = ["id": language.id, "aliases": language.aliases, "extensions": language.extensions, "filenames": language.filenames]
                if let path = language.configuration, let url = Self.inside(item.directory, path),
                   let data = try? Data(contentsOf: url), let json = JSONC.parse(data) as? [String: Any] {
                    let keep = ["comments", "brackets", "autoClosingPairs", "surroundingPairs", "colorizedBracketPairs"]
                    entry["config"] = json.filter { keep.contains($0.key) }
                }
                languages.append(entry)
            }
            for file in item.snippets {
                guard let url = Self.inside(item.directory, file.path), let data = try? Data(contentsOf: url) else { continue }
                let items = ExtensionSnippets.parse(data).map { ["name": $0.name, "prefixes": $0.prefixes, "body": $0.body, "detail": $0.detail] as [String: Any] }
                if !items.isEmpty { snippetGroups.append(["language": file.language, "items": items]) }
            }
        }
        var grammars: [[String: Any]] = []
        for item in active {
            for grammar in item.grammars {
                guard let url = Self.inside(item.directory, grammar.path), let json = GrammarLoader.json(from: url) else { continue }
                var entry: [String: Any] = ["scopeName": grammar.scopeName, "json": json]
                if let language = grammar.language { entry["language"] = language }
                grammars.append(entry)
            }
        }
        return ["languages": languages, "snippets": snippetGroups, "grammars": grammars]
    }

    private static func inside(_ directory: URL, _ relative: String) -> URL? {
        let base = directory.standardizedFileURL
        let url = URL(fileURLWithPath: relative, relativeTo: base).standardizedFileURL
        return url.path.hasPrefix(base.path + "/") ? url : nil
    }

    private static func themes(of item: InstalledExtension) -> [EditorTheme] {
        item.themes.compactMap { theme in
            guard let url = inside(item.directory, theme.path), let converted = VSCodeThemeConverter.convert(file: url, dark: theme.dark) else { return nil }
            let d = theme.dark
            let colors = converted.colors.filter { $0.value.hasPrefix("#") }
            return EditorTheme(
                id: "ext:\(item.id):\(theme.label)", name: theme.label, dark: d,
                background: converted.background ?? (d ? 0x1E1E1E : 0xFFFFFF), foreground: converted.foreground ?? (d ? 0xD4D4D4 : 0x333333),
                comment: converted.comment ?? (d ? 0x6A9955 : 0x008000), string: converted.string ?? (d ? 0xCE9178 : 0xA31515),
                number: converted.number ?? (d ? 0xB5CEA8 : 0x098658), keyword: converted.keyword ?? (d ? 0x569CD6 : 0x0000FF),
                overlay: ThemeOverlay(colors: colors, rules: converted.rules))
        }
    }
}

struct ThemedIcon: View {
    let icon: IconThemeIcon
    let size: CGFloat

    var body: some View {
        switch icon {
        case .image(let url):
            if let image = ExtensionManager.shared.image(url) {
                Image(nsImage: image).resizable().scaledToFit().frame(width: size, height: size)
            } else { Color.clear.frame(width: size, height: size) }
        case .glyph(let fontURL, let character, let color, let scale):
            if let font = ExtensionManager.shared.font(fontURL, size: size * scale) {
                Text(character).font(Font(font)).foregroundStyle(Self.color(color)).frame(width: size, height: size)
            } else { Color.clear.frame(width: size, height: size) }
        }
    }

    private static func color(_ hex: String?) -> Color {
        guard var text = hex, text.hasPrefix("#") else { return .primary }
        text.removeFirst()
        if text.count == 3 { text = text.map { "\($0)\($0)" }.joined() }
        guard let value = UInt32(text.prefix(6), radix: 16) else { return .primary }
        return Color(hex: value)
    }
}

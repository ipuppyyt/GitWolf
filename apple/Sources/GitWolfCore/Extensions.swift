import Compression
import Foundation

/// Strips `//` and `/* */` comments and trailing commas so VS Code's JSON-with-comments files parse with `JSONSerialization`.
public enum JSONC {
    public static func parse(_ data: Data) -> Any? {
        guard let text = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1) else { return nil }
        return try? JSONSerialization.jsonObject(with: Data(clean(text).utf8), options: .fragmentsAllowed)
    }

    public static func clean(_ text: String) -> String {
        let chars = Array(text.unicodeScalars)
        var out = String.UnicodeScalarView()
        var i = 0
        var inString = false
        while i < chars.count {
            let c = chars[i]
            if inString {
                out.append(c)
                if c == "\\", i + 1 < chars.count { out.append(chars[i + 1]); i += 2; continue }
                if c == "\"" { inString = false }
                i += 1
                continue
            }
            if c == "\"" { inString = true; out.append(c); i += 1; continue }
            if c == "/", i + 1 < chars.count, chars[i + 1] == "/" {
                while i < chars.count, chars[i] != "\n" { i += 1 }
                continue
            }
            if c == "/", i + 1 < chars.count, chars[i + 1] == "*" {
                i += 2
                while i + 1 < chars.count, !(chars[i] == "*" && chars[i + 1] == "/") { i += 1 }
                i += 2
                continue
            }
            if c == "," {
                var j = i + 1
                while j < chars.count, chars[j] == " " || chars[j] == "\n" || chars[j] == "\t" || chars[j] == "\r" { j += 1 }
                if j < chars.count, chars[j] == "}" || chars[j] == "]" { i += 1; continue }
            }
            out.append(c)
            i += 1
        }
        if out.first == "\u{FEFF}" { out.removeFirst() }
        return String(out)
    }
}

public struct ExtensionTheme: Sendable, Equatable {
    public let label: String
    public let dark: Bool
    public let path: String
}

public struct ExtensionLanguage: Sendable, Equatable {
    public let id: String
    public let aliases: [String]
    public let extensions: [String]
    public let filenames: [String]
    public let configuration: String?
}

public struct ExtensionSnippetFile: Sendable, Equatable {
    public let language: String
    public let path: String
}

public struct ExtensionGrammar: Sendable, Equatable {
    public let language: String?
    public let scopeName: String
    public let path: String
}

public struct ExtensionIconTheme: Sendable, Equatable, Identifiable {
    public let id: String
    public let label: String
    public let path: String
}

public struct InstalledExtension: Identifiable, Sendable, Equatable {
    public var id: String { "\(publisher).\(name)".lowercased() }
    public let publisher: String
    public let name: String
    public let version: String
    public let displayName: String
    public let summary: String
    public let directory: URL
    public let themes: [ExtensionTheme]
    public let languages: [ExtensionLanguage]
    public let snippets: [ExtensionSnippetFile]
    public let grammars: [ExtensionGrammar]
    public let iconThemes: [ExtensionIconTheme]
    public let runsCode: Bool

    /// What this extension adds that GitWolf can use.
    public var supportedSummary: [String] {
        var parts: [String] = []
        if !themes.isEmpty { parts.append(themes.count == 1 ? "1 theme" : "\(themes.count) themes") }
        if !snippets.isEmpty { parts.append("snippets") }
        if !languages.isEmpty { parts.append(languages.count == 1 ? "1 language" : "\(languages.count) languages") }
        if !grammars.isEmpty { parts.append("syntax colouring") }
        if !iconThemes.isEmpty { parts.append(iconThemes.count == 1 ? "1 file icon theme" : "\(iconThemes.count) file icon themes") }
        return parts
    }

    /// True when the extension also contains code that needs a VS Code extension host, which GitWolf does not have.
    public var hasUnsupported: Bool { runsCode }
}

public enum ExtensionError: LocalizedError {
    case notAnExtension
    case unzipFailed(String)
    case invalidDownload

    public var errorDescription: String? {
        switch self {
        case .notAnExtension: "This file is not a VS Code extension (.vsix)."
        case .unzipFailed(let detail): "Could not unpack the extension. \(detail)"
        case .invalidDownload: "The download was not a valid extension."
        }
    }
}

public enum ExtensionManifest {
    /// Reads `package.json` (resolving `%key%` placeholders through `package.nls.json`) from an extracted extension folder.
    public static func read(directory: URL) -> InstalledExtension? {
        guard let data = try? Data(contentsOf: directory.appendingPathComponent("package.json")),
              let json = JSONC.parse(data) as? [String: Any],
              let name = json["name"] as? String, let publisher = json["publisher"] as? String else { return nil }
        let nls = (try? Data(contentsOf: directory.appendingPathComponent("package.nls.json"))).flatMap { JSONC.parse($0) as? [String: Any] } ?? [:]
        func resolve(_ value: Any?) -> String? {
            guard let s = value as? String else { return nil }
            if s.hasPrefix("%"), s.hasSuffix("%"), s.count > 2 {
                let key = String(s.dropFirst().dropLast())
                if let v = nls[key] as? String { return v }
                if let o = nls[key] as? [String: Any], let v = o["message"] as? String { return v }
            }
            return s
        }
        let contributes = json["contributes"] as? [String: Any] ?? [:]

        let themes: [ExtensionTheme] = (contributes["themes"] as? [[String: Any]] ?? []).compactMap { item in
            guard let path = item["path"] as? String else { return nil }
            let ui = item["uiTheme"] as? String ?? "vs-dark"
            let label = resolve(item["label"]) ?? (path as NSString).lastPathComponent
            return ExtensionTheme(label: label, dark: ui != "vs" && ui != "hc-light", path: path)
        }
        let languages: [ExtensionLanguage] = (contributes["languages"] as? [[String: Any]] ?? []).compactMap { item in
            guard let id = item["id"] as? String else { return nil }
            return ExtensionLanguage(id: id, aliases: item["aliases"] as? [String] ?? [], extensions: item["extensions"] as? [String] ?? [],
                                     filenames: item["filenames"] as? [String] ?? [], configuration: item["configuration"] as? String)
        }
        let snippets: [ExtensionSnippetFile] = (contributes["snippets"] as? [[String: Any]] ?? []).compactMap { item in
            guard let language = item["language"] as? String, let path = item["path"] as? String else { return nil }
            return ExtensionSnippetFile(language: language, path: path)
        }
        let grammars: [ExtensionGrammar] = (contributes["grammars"] as? [[String: Any]] ?? []).compactMap { item in
            guard let scope = item["scopeName"] as? String, let path = item["path"] as? String else { return nil }
            return ExtensionGrammar(language: item["language"] as? String, scopeName: scope, path: path)
        }
        let iconThemes: [ExtensionIconTheme] = (contributes["iconThemes"] as? [[String: Any]] ?? []).compactMap { item in
            guard let id = item["id"] as? String, let path = item["path"] as? String else { return nil }
            return ExtensionIconTheme(id: id, label: resolve(item["label"]) ?? id, path: path)
        }
        let main = json["main"] as? String ?? json["browser"] as? String
        return InstalledExtension(
            publisher: publisher, name: name, version: json["version"] as? String ?? "0",
            displayName: resolve(json["displayName"]) ?? name, summary: resolve(json["description"]) ?? "", directory: directory,
            themes: themes, languages: languages, snippets: snippets,
            grammars: grammars, iconThemes: iconThemes, runsCode: main != nil)
    }
}

public struct ExtensionStore: Sendable {
    public let root: URL

    public init(root: URL) { self.root = root }

    public static var defaultRoot: URL {
        if let path = ProcessInfo.processInfo.environment["GITWOLF_EXTENSIONS_DIR"], !path.isEmpty { return URL(fileURLWithPath: path) }
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        return base.appendingPathComponent("GitWolf/Extensions")
    }

    private var stateURL: URL { root.appendingPathComponent("state.json") }

    public func installed() -> [InstalledExtension] {
        let fm = FileManager.default
        let folders = (try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: [.isDirectoryKey])) ?? []
        return folders.compactMap { ExtensionManifest.read(directory: $0) }.sorted { $0.displayName.localizedCaseInsensitiveCompare($1.displayName) == .orderedAscending }
    }

    public func disabled() -> Set<String> {
        guard let data = try? Data(contentsOf: stateURL), let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [] }
        return Set(json["disabled"] as? [String] ?? [])
    }

    public func setDisabled(_ ids: Set<String>) {
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        if let data = try? JSONSerialization.data(withJSONObject: ["disabled": ids.sorted()]) { try? data.write(to: stateURL, options: .atomic) }
    }

    /// Unpacks a `.vsix` (a zip with an `extension/` folder) and replaces any earlier version of the same extension.
    @discardableResult
    public func install(vsix: URL) throws -> InstalledExtension {
        let fm = FileManager.default
        let work = fm.temporaryDirectory.appendingPathComponent("gitwolf-vsix-\(UUID().uuidString)")
        try fm.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: work) }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/unzip")
        process.arguments = ["-q", "-o", vsix.path, "-d", work.path]
        let errors = Pipe()
        process.standardError = errors
        process.standardOutput = Pipe()
        do { try process.run() } catch { throw ExtensionError.unzipFailed(error.localizedDescription) }
        let detail = String(data: errors.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw ExtensionError.unzipFailed(detail.trimmingCharacters(in: .whitespacesAndNewlines)) }

        let source = work.appendingPathComponent("extension")
        guard let manifest = ExtensionManifest.read(directory: source) else { throw ExtensionError.notAnExtension }
        try rejectEscapingLinks(in: source)

        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        for old in installed() where old.id == manifest.id { try? fm.removeItem(at: old.directory) }
        let safe = manifest.id.replacingOccurrences(of: "/", with: "_")
        let destination = root.appendingPathComponent("\(safe)-\(manifest.version)")
        if fm.fileExists(atPath: destination.path) { try fm.removeItem(at: destination) }
        try fm.moveItem(at: source, to: destination)
        guard let result = ExtensionManifest.read(directory: destination) else { throw ExtensionError.notAnExtension }
        return result
    }

    public func uninstall(id: String) {
        for item in installed() where item.id == id { try? FileManager.default.removeItem(at: item.directory) }
        var off = disabled()
        if off.remove(id) != nil { setDisabled(off) }
    }

    private func rejectEscapingLinks(in directory: URL) throws {
        let fm = FileManager.default
        guard let walker = fm.enumerator(at: directory, includingPropertiesForKeys: [.isSymbolicLinkKey]) else { return }
        for case let url as URL in walker where (try? url.resourceValues(forKeys: [.isSymbolicLinkKey]))?.isSymbolicLink == true {
            try fm.removeItem(at: url)
        }
    }
}

public struct ConvertedTheme: Sendable {
    public var dark: Bool
    public var colors: [String: String]
    public var rules: [[String: String]]
    public var background: UInt32?
    public var foreground: UInt32?
    public var comment: UInt32?
    public var string: UInt32?
    public var number: UInt32?
    public var keyword: UInt32?
}

public enum VSCodeThemeConverter {
    public static func convert(file: URL, dark: Bool, depth: Int = 0) -> ConvertedTheme? {
        guard depth < 6, let data = try? Data(contentsOf: file), let json = JSONC.parse(data) as? [String: Any] else { return nil }
        var base = ConvertedTheme(dark: dark, colors: [:], rules: [])
        if let include = json["include"] as? String,
           let parent = convert(file: file.deletingLastPathComponent().appendingPathComponent(include).standardizedFileURL, dark: dark, depth: depth + 1) {
            base = parent
        }
        if let colors = json["colors"] as? [String: Any] {
            for (key, value) in colors { if let s = value as? String, s.hasPrefix("#") { base.colors[key] = s } }
        }
        for token in json["tokenColors"] as? [[String: Any]] ?? [] {
            guard let settings = token["settings"] as? [String: Any] else { continue }
            let scopes: [String]
            if let s = token["scope"] as? String { scopes = s.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) } }
            else if let a = token["scope"] as? [String] { scopes = a }
            else { scopes = [""] }
            var rule: [String: String] = [:]
            if let fg = settings["foreground"] as? String, fg.hasPrefix("#") { rule["foreground"] = String(fg.dropFirst().prefix(6)) }
            if let style = settings["fontStyle"] as? String { rule["fontStyle"] = style }
            if rule.isEmpty { continue }
            for scope in scopes {
                var r = rule
                r["token"] = monacoToken(for: scope)
                base.rules.append(r)
                if r["token"] != scope, !scope.isEmpty {
                    var original = rule
                    original["token"] = scope
                    base.rules.append(original)
                }
            }
        }
        base.background = hex(base.colors["editor.background"])
        base.foreground = hex(base.colors["editor.foreground"])
        base.comment = firstColor(in: base.rules, matching: ["comment"])
        base.string = firstColor(in: base.rules, matching: ["string"])
        base.number = firstColor(in: base.rules, matching: ["constant.numeric", "number"])
        base.keyword = firstColor(in: base.rules, matching: ["keyword", "storage"])
        return base
    }

    /// TextMate scope names map onto Monaco's built-in tokenizer names.
    static func monacoToken(for scope: String) -> String {
        let table: [(String, String)] = [
            ("constant.numeric", "number"), ("entity.name.type", "type"), ("entity.name.class", "type"), ("support.type", "type"),
            ("entity.name.function", "function"), ("support.function", "function"), ("variable.parameter", "variable.parameter"),
            ("string.regexp", "regexp"), ("punctuation.definition.tag", "delimiter.html"), ("entity.name.tag", "tag"),
            ("entity.other.attribute-name", "attribute.name"), ("storage", "keyword"), ("constant.language", "keyword"),
            ("keyword.operator", "operators"), ("invalid", "invalid"),
        ]
        for (prefix, token) in table where scope == prefix || scope.hasPrefix(prefix + ".") { return token }
        return scope
    }

    private static func hex(_ value: String?) -> UInt32? {
        guard var s = value, s.hasPrefix("#") else { return nil }
        s.removeFirst()
        if s.count == 3 || s.count == 4 { s = s.prefix(3).map { "\($0)\($0)" }.joined() }
        return UInt32(s.prefix(6), radix: 16)
    }

    private static func firstColor(in rules: [[String: String]], matching names: [String]) -> UInt32? {
        for rule in rules {
            guard let token = rule["token"], let fg = rule["foreground"] else { continue }
            if names.contains(where: { token == $0 || token.hasPrefix($0 + ".") }) { return hex("#" + fg) }
        }
        return nil
    }
}

public struct ExtensionSnippet: Sendable, Equatable {
    public let name: String
    public let prefixes: [String]
    public let body: String
    public let detail: String
}

public enum ExtensionSnippets {
    public static func parse(_ data: Data) -> [ExtensionSnippet] {
        guard let json = JSONC.parse(data) as? [String: Any] else { return [] }
        return json.keys.sorted().compactMap { name in
            guard let item = json[name] as? [String: Any] else { return nil }
            let prefixes = (item["prefix"] as? [String]) ?? (item["prefix"] as? String).map { [$0] } ?? []
            let body = (item["body"] as? [String])?.joined(separator: "\n") ?? item["body"] as? String ?? ""
            guard !prefixes.isEmpty, !body.isEmpty else { return nil }
            return ExtensionSnippet(name: name, prefixes: prefixes, body: body, detail: item["description"] as? String ?? name)
        }
    }
}

public struct RegistryExtension: Identifiable, Sendable, Equatable {
    public var id: String { "\(namespace).\(name)".lowercased() }
    public let namespace: String
    public let name: String
    public let version: String
    public let displayName: String
    public let summary: String
    public let downloads: Int
    public let downloadURL: URL
    public var iconURL: URL? = nil
}

public struct ExtensionDetails: Sendable, Equatable {
    public let namespace: String
    public let name: String
    public let version: String
    public let displayName: String
    public let summary: String
    public let downloads: Int
    public let rating: Double?
    public let reviewCount: Int
    public let license: String?
    public let repository: URL?
    public let homepage: URL?
    public let categories: [String]
    public let tags: [String]
    public let verified: Bool
    public let published: Date?
    public let iconURL: URL?
    public let readmeURL: URL?
    public let changelogURL: URL?
    public let manifestURL: URL?
    public let downloadURL: URL?
}

/// What a package.json contributes, shown before installing and on an installed extension's page.
public struct ExtensionFeatures: Sendable, Equatable {
    public var themes: [String] = []
    public var languages: [String] = []
    public var snippetLanguages: [String] = []
    public var grammars = 0
    public var iconThemes = 0
    public var commands = 0
    public var runsCode = false

    /// Everything this extension adds that GitWolf can apply today.
    public var supported: Bool { !themes.isEmpty || !languages.isEmpty || !snippetLanguages.isEmpty || grammars > 0 || iconThemes > 0 }
    /// Parts that need a VS Code extension host or features GitWolf does not have yet.
    public var unsupportedParts: [String] {
        var parts: [String] = []
        if runsCode { parts.append("Code that runs inside VS Code (needs a VS Code extension host)") }
        return parts
    }

    public static func parse(_ data: Data) -> ExtensionFeatures? {
        guard let json = JSONC.parse(data) as? [String: Any] else { return nil }
        let contributes = json["contributes"] as? [String: Any] ?? [:]
        var f = ExtensionFeatures()
        f.themes = (contributes["themes"] as? [[String: Any]] ?? []).compactMap { $0["label"] as? String ?? ($0["id"] as? String) }
        f.languages = (contributes["languages"] as? [[String: Any]] ?? []).compactMap { ($0["aliases"] as? [String])?.first ?? $0["id"] as? String }
        f.snippetLanguages = (contributes["snippets"] as? [[String: Any]] ?? []).compactMap { $0["language"] as? String }
        f.grammars = (contributes["grammars"] as? [Any])?.count ?? 0
        f.iconThemes = (contributes["iconThemes"] as? [Any])?.count ?? 0
        f.commands = (contributes["commands"] as? [Any])?.count ?? 0
        f.runsCode = json["main"] != nil || json["browser"] != nil
        return f
    }
}

/// Open VSX (open-vsx.org): the open registry used by VSCodium and Eclipse Theia.
/// The Microsoft Visual Studio Marketplace is not used; its terms limit it to Microsoft's own products.
public enum OpenVSX {
    public static let host = "open-vsx.org"

    public static func searchURL(query: String, limit: Int = 30) -> URL? {
        var parts = URLComponents()
        parts.scheme = "https"
        parts.host = host
        parts.path = "/api/-/search"
        parts.queryItems = [URLQueryItem(name: "query", value: query), URLQueryItem(name: "size", value: String(limit)),
                            URLQueryItem(name: "sortBy", value: query.isEmpty ? "downloadCount" : "relevance"),
                            URLQueryItem(name: "sortOrder", value: "desc")]
        if query.isEmpty { parts.queryItems?.append(URLQueryItem(name: "category", value: "Themes")) }
        return parts.url
    }

    public static func parseSearch(_ data: Data) -> [RegistryExtension] {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let items = json["extensions"] as? [[String: Any]] else { return [] }
        return items.compactMap { item in
            guard let namespace = item["namespace"] as? String, let name = item["name"] as? String,
                  let files = item["files"] as? [String: Any], let download = files["download"] as? String,
                  let url = URL(string: download), url.scheme == "https" else { return nil }
            return RegistryExtension(namespace: namespace, name: name, version: item["version"] as? String ?? "",
                                     displayName: (item["displayName"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? name,
                                     summary: item["description"] as? String ?? "", downloads: item["downloadCount"] as? Int ?? 0, downloadURL: url,
                                     iconURL: (files["icon"] as? String).flatMap(secureURL))
        }
    }

    static func secureURL(_ text: String) -> URL? {
        guard let url = URL(string: text), url.scheme == "https" else { return nil }
        return url
    }

    public static func parseDetails(_ data: Data) -> ExtensionDetails? {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let namespace = json["namespace"] as? String, let name = json["name"] as? String else { return nil }
        let files = json["files"] as? [String: Any] ?? [:]
        let stamp = (json["timestamp"] as? String).flatMap { text -> Date? in
            let fractional = ISO8601DateFormatter()
            fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            return fractional.date(from: text) ?? ISO8601DateFormatter().date(from: text)
        }
        let rating = json["averageRating"] as? Double
        return ExtensionDetails(
            namespace: namespace, name: name, version: json["version"] as? String ?? "",
            displayName: (json["displayName"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? name,
            summary: json["description"] as? String ?? "", downloads: json["downloadCount"] as? Int ?? 0,
            rating: rating, reviewCount: json["reviewCount"] as? Int ?? 0, license: json["license"] as? String,
            repository: (json["repository"] as? String).flatMap(secureURL), homepage: (json["homepage"] as? String).flatMap(secureURL),
            categories: json["categories"] as? [String] ?? [], tags: json["tags"] as? [String] ?? [], verified: json["verified"] as? Bool ?? false,
            published: stamp, iconURL: (files["icon"] as? String).flatMap(secureURL), readmeURL: (files["readme"] as? String).flatMap(secureURL),
            changelogURL: (files["changelog"] as? String).flatMap(secureURL), manifestURL: (files["manifest"] as? String).flatMap(secureURL),
            downloadURL: (files["download"] as? String).flatMap(secureURL))
    }

    public static func details(namespace: String, name: String) async throws -> ExtensionDetails? {
        var parts = URLComponents()
        parts.scheme = "https"
        parts.host = host
        parts.path = "/api/\(namespace)/\(name)"
        guard let url = parts.url else { return nil }
        let (data, _) = try await URLSession.shared.data(from: url)
        return parseDetails(data)
    }

    /// Text of a README, changelog or manifest. Only https, and capped so a hostile file cannot flood memory.
    public static func text(_ url: URL?) async -> String? {
        guard let url, url.scheme == "https" else { return nil }
        guard let (data, response) = try? await URLSession.shared.data(from: url), (response as? HTTPURLResponse)?.statusCode == 200,
              data.count < 2_000_000 else { return nil }
        return String(data: data, encoding: .utf8)
    }

    public static func search(_ query: String) async throws -> [RegistryExtension] {
        guard let url = searchURL(query: query.trimmingCharacters(in: .whitespacesAndNewlines)) else { return [] }
        let (data, _) = try await URLSession.shared.data(from: url)
        return parseSearch(data)
    }

    public static func download(_ item: RegistryExtension) async throws -> URL {
        let (temp, response) = try await URLSession.shared.download(from: item.downloadURL)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw ExtensionError.invalidDownload }
        let target = FileManager.default.temporaryDirectory.appendingPathComponent("\(item.id)-\(item.version).vsix")
        try? FileManager.default.removeItem(at: target)
        try FileManager.default.moveItem(at: temp, to: target)
        return target
    }
}



public enum GrammarLoader {
    /// A TextMate grammar as JSON text. Accepts `.json`, `.tmLanguage.json` and the older plist `.tmLanguage`.
    public static func json(from file: URL) -> String? {
        guard let data = try? Data(contentsOf: file), data.count < 8_000_000 else { return nil }
        let object: Any?
        if data.starts(with: Data("bplist".utf8)) || String(data: data.prefix(64), encoding: .utf8)?.contains("<?xml") == true {
            object = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil)
        } else {
            object = JSONC.parse(data)
        }
        guard let object, JSONSerialization.isValidJSONObject(object),
              let out = try? JSONSerialization.data(withJSONObject: object) else { return nil }
        return String(data: out, encoding: .utf8)
    }
}

public enum IconThemeIcon: Sendable, Equatable {
    case image(URL)
    /// A character from an icon font, with the font file, an optional colour (`#RRGGBB`) and a size multiplier.
    case glyph(font: URL, character: String, color: String?, scale: Double)
}

/// A VS Code file icon theme (`iconThemes` contribution). Icons are image files or characters from an icon font.
public struct IconThemeIndex: Sendable {
    private struct Definition: Sendable {
        var image: String?
        var character: String?
        var color: String?
        var fontID: String?
        var scale: Double
    }

    private let base: URL
    private let root: URL
    private let definitions: [String: Definition]
    private let fonts: [String: String]
    private let defaultFont: String?
    private let file: String?
    private let folder: String?
    private let folderExpanded: String?
    private let fileExtensions: [String: String]
    private let fileNames: [String: String]
    private let folderNames: [String: String]
    private let folderNamesExpanded: [String: String]
    public let usable: Bool

    public init?(file themeFile: URL, root: URL? = nil) {
        guard let data = try? Data(contentsOf: themeFile), let json = JSONC.parse(data) as? [String: Any] else { return nil }
        base = themeFile.deletingLastPathComponent()
        self.root = (root ?? themeFile.deletingLastPathComponent()).standardizedFileURL
        var fontPaths: [String: String] = [:]
        var firstFont: String?
        for font in json["fonts"] as? [[String: Any]] ?? [] {
            guard let id = font["id"] as? String, let sources = font["src"] as? [[String: Any]] else { continue }
            let paths = sources.compactMap { $0["path"] as? String }
            guard let path = paths.first(where: { $0.hasSuffix(".ttf") || $0.hasSuffix(".otf") }) ?? paths.first(where: { $0.hasSuffix(".woff") }) else { continue }
            fontPaths[id] = path
            if firstFont == nil { firstFont = id }
        }
        fonts = fontPaths
        defaultFont = firstFont
        var defs: [String: Definition] = [:]
        for (key, value) in json["iconDefinitions"] as? [String: Any] ?? [:] {
            guard let item = value as? [String: Any] else { continue }
            if let path = item["iconPath"] as? String {
                defs[key] = Definition(image: path, scale: 1)
            } else if let raw = item["fontCharacter"] as? String, let character = Self.character(raw) {
                let size = (item["fontSize"] as? String).flatMap { Double($0.replacingOccurrences(of: "%", with: "")) }.map { $0 / 100 } ?? 1
                defs[key] = Definition(character: character, color: item["fontColor"] as? String, fontID: item["fontId"] as? String, scale: size)
            }
        }
        definitions = defs
        file = json["file"] as? String
        folder = json["folder"] as? String
        folderExpanded = json["folderExpanded"] as? String
        fileExtensions = json["fileExtensions"] as? [String: String] ?? [:]
        fileNames = (json["fileNames"] as? [String: String] ?? [:]).reduce(into: [:]) { $0[$1.key.lowercased()] = $1.value }
        folderNames = (json["folderNames"] as? [String: String] ?? [:]).reduce(into: [:]) { $0[$1.key.lowercased()] = $1.value }
        folderNamesExpanded = (json["folderNamesExpanded"] as? [String: String] ?? [:]).reduce(into: [:]) { $0[$1.key.lowercased()] = $1.value }
        usable = !defs.isEmpty
    }

    /// `"\\E001"` (a backslash and hex digits, as VS Code themes write it) or the character itself.
    static func character(_ raw: String) -> String? {
        if raw.hasPrefix("\\"), let code = UInt32(raw.dropFirst(), radix: 16), let scalar = Unicode.Scalar(code) { return String(Character(scalar)) }
        return raw.isEmpty ? nil : raw
    }

    private func inside(_ path: String) -> URL? {
        let resolved = URL(fileURLWithPath: path, relativeTo: base).standardizedFileURL
        return resolved.path.hasPrefix(root.path + "/") ? resolved : nil
    }

    private func resolve(_ id: String?) -> IconThemeIcon? {
        guard let id, let def = definitions[id] else { return nil }
        if let image = def.image { return inside(image).map { .image($0) } }
        guard let character = def.character, let fontID = def.fontID ?? defaultFont, let path = fonts[fontID], let url = inside(path) else { return nil }
        return .glyph(font: url, character: character, color: def.color, scale: def.scale)
    }

    public func icon(forName name: String, isFolder: Bool, expanded: Bool = false) -> IconThemeIcon? {
        let lower = name.lowercased()
        if isFolder {
            if expanded, let id = folderNamesExpanded[lower], let u = resolve(id) { return u }
            if let id = folderNames[lower], let u = resolve(id) { return u }
            return resolve(expanded ? (folderExpanded ?? folder) : folder)
        }
        if let id = fileNames[lower], let u = resolve(id) { return u }
        var parts = lower.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
        while parts.count > 1 {
            parts.removeFirst()
            if let id = fileExtensions[parts.joined(separator: ".")], let u = resolve(id) { return u }
        }
        return resolve(file)
    }
}

/// Icon fonts are often shipped as WOFF, which macOS cannot load. This rebuilds the plain font (SFNT) from a WOFF 1 file.
public enum WOFFConverter {
    public static func sfnt(from data: Data) -> Data? {
        let bytes = [UInt8](data)
        func u32(_ o: Int) -> Int { o + 4 <= bytes.count ? Int(bytes[o]) << 24 | Int(bytes[o + 1]) << 16 | Int(bytes[o + 2]) << 8 | Int(bytes[o + 3]) : -1 }
        func u16(_ o: Int) -> Int { o + 2 <= bytes.count ? Int(bytes[o]) << 8 | Int(bytes[o + 1]) : -1 }
        guard bytes.count > 44, u32(0) == 0x774F4646 else { return nil }
        let flavor = u32(4), count = u16(12)
        guard count > 0, count < 100, bytes.count >= 44 + count * 20 else { return nil }
        struct Table { var tag: [UInt8]; var checksum: Int; var data: [UInt8] }
        var tables: [Table] = []
        for index in 0..<count {
            let entry = 44 + index * 20
            let offset = u32(entry + 4), compressed = u32(entry + 8), original = u32(entry + 12)
            guard offset >= 0, compressed >= 0, original >= 0, offset + compressed <= bytes.count, original < 64_000_000 else { return nil }
            var table = Array(bytes[offset..<offset + compressed])
            if compressed < original {
                guard table.count > 6 else { return nil }
                let raw = Array(table[2..<table.count - 4])
                var out = [UInt8](repeating: 0, count: original)
                let written = raw.withUnsafeBufferPointer { src in out.withUnsafeMutableBufferPointer { dst in
                    compression_decode_buffer(dst.baseAddress!, original, src.baseAddress!, raw.count, nil, COMPRESSION_ZLIB)
                } }
                guard written == original else { return nil }
                table = out
            }
            tables.append(Table(tag: Array(bytes[entry..<entry + 4]), checksum: u32(entry + 16), data: table))
        }
        func be32(_ v: Int) -> [UInt8] { [UInt8((v >> 24) & 255), UInt8((v >> 16) & 255), UInt8((v >> 8) & 255), UInt8(v & 255)] }
        func be16(_ v: Int) -> [UInt8] { [UInt8((v >> 8) & 255), UInt8(v & 255)] }
        var entrySelector = 0
        while (1 << (entrySelector + 1)) <= count { entrySelector += 1 }
        let searchRange = (1 << entrySelector) * 16
        var out = be32(flavor) + be16(count) + be16(searchRange) + be16(entrySelector) + be16(count * 16 - searchRange)
        var offset = 12 + count * 16
        var body: [UInt8] = []
        for table in tables {
            out += table.tag + be32(table.checksum) + be32(offset) + be32(table.data.count)
            body += table.data
            let pad = (4 - table.data.count % 4) % 4
            body += [UInt8](repeating: 0, count: pad)
            offset += table.data.count + pad
        }
        return Data(out + body)
    }
}

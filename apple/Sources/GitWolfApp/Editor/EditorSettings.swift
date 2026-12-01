import AppKit
import Observation
import SwiftUI

extension NSColor {
    convenience init(hex: UInt32) {
        self.init(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255,
                  blue: CGFloat(hex & 0xFF) / 255, alpha: 1)
    }
}

struct ThemeOverlay: Sendable {
    let colors: [String: String]
    let rules: [[String: String]]
}

struct EditorTheme: Identifiable, Sendable {
    let id: String
    let name: String
    let dark: Bool?
    let background: UInt32
    let foreground: UInt32
    let comment: UInt32
    let string: UInt32
    let number: UInt32
    let keyword: UInt32
    var overlay: ThemeOverlay?

    var isSystem: Bool { id == "system" }
    private static func dynamic(dark: UInt32, light: UInt32) -> NSColor {
        NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? NSColor(hex: dark) : NSColor(hex: light)
        }
    }
    var backgroundColor: NSColor { isSystem ? Self.dynamic(dark: 0x1E1F26, light: 0xFFFFFF) : NSColor(hex: background) }
    var windowColor: NSColor { isSystem ? Self.dynamic(dark: 0x13141A, light: 0xF1F2F8) : chromeColor }
    var foregroundColor: NSColor { isSystem ? .textColor : NSColor(hex: foreground) }
    var commentColor: NSColor { isSystem ? Self.dynamic(dark: 0x7D8590, light: 0x6E7781) : NSColor(hex: comment) }
    var stringColor: NSColor { isSystem ? .systemOrange : NSColor(hex: string) }
    var numberColor: NSColor { isSystem ? .systemBlue : NSColor(hex: number) }
    var keywordColor: NSColor { isSystem ? .systemPink : NSColor(hex: keyword) }
    var chromeColor: NSColor {
        isSystem ? .windowBackgroundColor : NSColor(hex: background).blended(withFraction: dark == true ? 0.07 : 0.05, of: NSColor(hex: foreground)) ?? NSColor(hex: background)
    }
    var selectionColor: NSColor { isSystem ? .selectedTextBackgroundColor : NSColor(hex: keyword).withAlphaComponent(0.28) }
    var appearance: NSAppearance? {
        guard let dark else { return nil }
        return NSAppearance(named: dark ? .darkAqua : .aqua)
    }
    var colorScheme: ColorScheme? { dark.map { $0 ? .dark : .light } }
    var isDark: Bool { dark ?? (NSAppearance.currentDrawing().bestMatch(from: [.darkAqua, .aqua]) == .darkAqua) }

    nonisolated(unsafe) static var fromExtensions: [EditorTheme] = []

    static var all: [EditorTheme] { builtIn + fromExtensions }

    static let builtIn: [EditorTheme] = [
        EditorTheme(id: "system", name: "System", dark: nil, background: 0, foreground: 0, comment: 0, string: 0, number: 0, keyword: 0),
        EditorTheme(id: "gitwolf-dark", name: "GitWolf Dark", dark: true, background: 0x1B1D23, foreground: 0xD8DAE0,
                    comment: 0x6B7280, string: 0xF2A65A, number: 0x7FB2FF, keyword: 0xC792EA),
        EditorTheme(id: "gitwolf-light", name: "GitWolf Light", dark: false, background: 0xFFFFFF, foreground: 0x1F2328,
                    comment: 0x6E7781, string: 0x0A3069, number: 0x0550AE, keyword: 0xCF222E),
        EditorTheme(id: "github-dark", name: "GitHub Dark", dark: true, background: 0x0D1117, foreground: 0xE6EDF3,
                    comment: 0x8B949E, string: 0xA5D6FF, number: 0x79C0FF, keyword: 0xFF7B72),
        EditorTheme(id: "monokai", name: "Monokai", dark: true, background: 0x272822, foreground: 0xF8F8F2,
                    comment: 0x75715E, string: 0xE6DB74, number: 0xAE81FF, keyword: 0xF92672),
        EditorTheme(id: "dracula", name: "Dracula", dark: true, background: 0x282A36, foreground: 0xF8F8F2,
                    comment: 0x6272A4, string: 0xF1FA8C, number: 0xBD93F9, keyword: 0xFF79C6),
        EditorTheme(id: "solarized-dark", name: "Solarized Dark", dark: true, background: 0x002B36, foreground: 0x93A1A1,
                    comment: 0x586E75, string: 0x2AA198, number: 0xD33682, keyword: 0x859900),
        EditorTheme(id: "solarized-light", name: "Solarized Light", dark: false, background: 0xFDF6E3, foreground: 0x586E75,
                    comment: 0x93A1A1, string: 0x2AA198, number: 0xD33682, keyword: 0x859900),
    ]

    static func named(_ id: String) -> EditorTheme { all.first { $0.id == id } ?? builtIn[0] }

    func css(_ hex: UInt32) -> String { String(format: "#%06X", hex) }
}

struct AIAssistant: Identifiable, Sendable {
    let id: String
    let name: String
    let command: String

    static let all = [
        AIAssistant(id: "claude", name: "Claude Code", command: "claude"),
        AIAssistant(id: "codex", name: "Codex", command: "codex"),
        AIAssistant(id: "gemini", name: "Gemini CLI", command: "gemini"),
        AIAssistant(id: "copilot", name: "GitHub Copilot CLI", command: "copilot"),
    ]

    func openInTerminal(at root: URL) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        process.arguments = [
            "-e", "on run argv",
            "-e", "tell application \"Terminal\"",
            "-e", "activate",
            "-e", "do script (\"cd \" & quoted form of item 1 of argv & \" && \" & item 2 of argv)",
            "-e", "end tell",
            "-e", "end run",
            root.path, command,
        ]
        try? process.run()
    }

    static func isInstalled(_ command: String) async -> Bool {
        await withCheckedContinuation { continuation in
            DispatchQueue.global().async {
                let process = Process()
                process.executableURL = URL(fileURLWithPath: "/bin/zsh")
                process.arguments = ["-lc", "command -v \(command)"]
                process.standardOutput = Pipe()
                process.standardError = Pipe()
                do {
                    try process.run()
                    process.waitUntilExit()
                    continuation.resume(returning: process.terminationStatus == 0)
                } catch {
                    continuation.resume(returning: false)
                }
            }
        }
    }
}

enum IconPack: String, CaseIterable, Identifiable {
    case colourful, tiles, outline, monoLogos, dots, classic, monochrome, minimal
    var id: String { rawValue }
    var name: String {
        switch self {
        case .colourful: "Colourful"
        case .tiles: "Tiles"
        case .outline: "Outline"
        case .monoLogos: "Mono Logos"
        case .dots: "Dots"
        case .classic: "Classic"
        case .monochrome: "Monochrome"
        case .minimal: "Minimal"
        }
    }
    var detail: String {
        switch self {
        case .colourful: "Language logos, coloured folders"
        case .tiles: "Coloured tiles with the extension"
        case .outline: "Line icons in your accent colour"
        case .monoLogos: "Language logos in one grey"
        case .dots: "A coloured dot per file type"
        case .classic: "Blue folders, plain documents"
        case .monochrome: "Plain symbols in one colour"
        case .minimal: "Folders only, no file icons"
        }
    }
}

@MainActor @Observable
final class EditorSettings {
    static let shared = EditorSettings()

    var welcomed: Bool { didSet { UserDefaults.standard.set(welcomed, forKey: "editor.welcomed") } }
    var themeID: String { didSet { UserDefaults.standard.set(themeID, forKey: "editor.theme") } }
    var iconPack: IconPack { didSet { UserDefaults.standard.set(iconPack.rawValue, forKey: "editor.iconPack") } }
    var iconThemeID: String { didSet { UserDefaults.standard.set(iconThemeID, forKey: "editor.iconTheme") } }
    var fontSize: Double { didSet { UserDefaults.standard.set(fontSize, forKey: "editor.fontSize") } }
    var tabSize: Int { didSet { UserDefaults.standard.set(tabSize, forKey: "editor.tabSize") } }
    var wordWrap: Bool { didSet { UserDefaults.standard.set(wordWrap, forKey: "editor.wordWrap") } }
    var autoSave: Bool { didSet { UserDefaults.standard.set(autoSave, forKey: "editor.autoSave") } }
    var assistants: Set<String> { didSet { UserDefaults.standard.set(Array(assistants).sorted(), forKey: "editor.assistants") } }

    var theme: EditorTheme { EditorTheme.named(themeID) }
    var selectedAssistants: [AIAssistant] { AIAssistant.all.filter { assistants.contains($0.id) } }

    private init() {
        let d = UserDefaults.standard
        welcomed = d.bool(forKey: "editor.welcomed")
        themeID = d.string(forKey: "editor.theme") ?? "system"
        iconPack = IconPack(rawValue: d.string(forKey: "editor.iconPack") ?? "") ?? .colourful
        iconThemeID = d.string(forKey: "editor.iconTheme") ?? ""
        fontSize = d.object(forKey: "editor.fontSize") as? Double ?? 13
        tabSize = d.object(forKey: "editor.tabSize") as? Int ?? 4
        wordWrap = d.bool(forKey: "editor.wordWrap")
        autoSave = d.bool(forKey: "editor.autoSave")
        assistants = Set(d.stringArray(forKey: "editor.assistants") ?? [])
    }
}

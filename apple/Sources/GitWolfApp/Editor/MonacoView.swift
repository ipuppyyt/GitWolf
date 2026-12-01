import AppKit
import SwiftUI
import WebKit

final class MonacoWebView: WKWebView {
    var passthrough = CGRect.zero

    private func inHole(_ event: NSEvent) -> Bool {
        guard !passthrough.isEmpty else { return false }
        let local = convert(event.locationInWindow, from: nil)
        let y = isFlipped ? local.y : bounds.height - local.y
        return passthrough.contains(CGPoint(x: local.x, y: y))
    }

    override func cursorUpdate(with event: NSEvent) {
        if inHole(event) { NSCursor.arrow.set(); return }
        super.cursorUpdate(with: event)
    }

    override func mouseMoved(with event: NSEvent) {
        if inHole(event) { return }
        super.mouseMoved(with: event)
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        if !passthrough.isEmpty, let parent = superview {
            let local = convert(point, from: parent)
            let y = isFlipped ? local.y : bounds.height - local.y
            if passthrough.contains(CGPoint(x: local.x, y: y)) { return nil }
        }
        return super.hitTest(point)
    }
}

@MainActor
final class MonacoHost: NSObject, WKNavigationDelegate {
    let webView: MonacoWebView
    private var ready = false
    private var queue: [String] = []
    private var styleKey = ""
    private(set) var shown: String?

    var onDirty: (String, Bool) -> Void = { _, _ in }
    var onSave: (String) -> Void = { _ in }
    var onSaveAll: () -> Void = {}
    var onQuickOpen: () -> Void = {}
    var onClose: (String) -> Void = { _ in }
    var onCursor: (Int, Int) -> Void = { _, _ in }
    var onFind: ([String: Any]) -> Void = { _ in }
    var onFindRequest: (Bool) -> Void = { _ in }
    var onLanguage: (String, String) -> Void = { _, _ in }
    /// Document lifecycle for the extension host: `open`, `change`, `close`, `save`, `language`.
    var onDocument: ([String: Any]) -> Void = { _ in }
    /// A provider request from Monaco (completion, hover, ...) that an extension should answer.
    var onExtRequest: ([String: Any]) -> Void = { _ in }
    var onExtCancel: (Int) -> Void = { _ in }
    var onExtCommand: (String, [Any]) -> Void = { _, _ in }
    var onExtOpen: (String, Int) -> Void = { _, _ in }

    override init() {
        let config = WKWebViewConfiguration()
        let controller = WKUserContentController()
        config.userContentController = controller
        webView = MonacoWebView(frame: .zero, configuration: config)
        super.init()
        controller.add(Bridge(self), name: "gw")
        webView.navigationDelegate = self
        webView.setValue(false, forKey: "drawsBackground")
        if let page = Self.pageURL() { webView.loadFileURL(page, allowingReadAccessTo: page.deletingLastPathComponent()) }
    }

    private static func pageURL() -> URL? {
        let candidates = [Bundle.main.resourceURL?.appendingPathComponent("monaco/index.html"),
                          URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent("Resources/monaco/index.html")]
        return candidates.compactMap { $0 }.first { FileManager.default.fileExists(atPath: $0.path) }
    }

    private static var grammarIndex: [String: String]?

    /// Grammars VS Code ships with, which extension grammars refer to when they embed HTML, CSS, JavaScript and so on.
    private static func builtinGrammar(_ scope: String) -> String? {
        guard let page = pageURL() else { return nil }
        let folder = page.deletingLastPathComponent().appendingPathComponent("tm/grammars")
        if grammarIndex == nil {
            grammarIndex = (try? Data(contentsOf: folder.appendingPathComponent("index.json"))).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: String] } ?? [:]
        }
        guard let file = grammarIndex?[scope] else { return nil }
        return try? String(contentsOf: folder.appendingPathComponent(file), encoding: .utf8)
    }

    private static func json(_ value: Any) -> String {
        (try? JSONSerialization.data(withJSONObject: value, options: .fragmentsAllowed)).flatMap { String(data: $0, encoding: .utf8) } ?? "null"
    }

    private func run(_ script: String) {
        if ready { webView.evaluateJavaScript(script) } else { queue.append(script) }
    }

    func open(_ path: String, text: String) { run("gw.open(\(Self.json(path)),\(Self.json(text)))") }
    func show(_ path: String, line: Int? = nil) {
        shown = path
        run("gw.show(\(Self.json(path)),\(line ?? 0))")
    }
    func close(_ path: String) {
        if shown == path { shown = nil }
        run("gw.close(\(Self.json(path)))")
    }
    func markSaved(_ path: String) { run("gw.markSaved(\(Self.json(path)))") }
    func replace(_ path: String, text: String) { run("gw.replace(\(Self.json(path)),\(Self.json(text)))") }
    func focus() { run("gw.focus()") }
    func findStart(replace: Bool) { run("gw.findStart(\(replace))") }
    func findSet(_ values: [String: Any]) { run("gw.findSet(\(Self.json(values)))") }
    func findCall(_ name: String, _ argument: Any? = nil) { run("gw.\(name)(\(argument.map { Self.json($0) } ?? ""))") }
    func command(_ id: String) { run("gw.command(\(Self.json(id)))") }
    private var onigSent = false

    // MARK: Extension host bridge

    func extEnable(_ on: Bool) { run("gw.ext.enable(\(on))") }
    func extRegister(handle: Int, kind: String, languages: [String], extra: [String: Any]) {
        run("gw.ext.register(\(handle),\(Self.json(kind)),\(Self.json(languages)),\(Self.json(extra)))")
    }
    func extUnregister(handle: Int) { run("gw.ext.unregister(\(handle))") }
    func extMarkers(owner: String, path: String, markers: [Any]) { run("gw.ext.markers(\(Self.json(owner)),\(Self.json(path)),\(Self.json(markers)))") }
    func extResult(_ id: Int, _ value: Any) { run("gw.ext.result(\(id),\(Self.json(value)))") }
    func extCommand(_ id: String, registered: Bool) { run(registered ? "gw.ext.command(\(Self.json(id)))" : "gw.ext.uncommand(\(Self.json(id)))") }

    func extensions(_ payload: [String: Any]) {
        if !onigSent, !((payload["grammars"] as? [[String: Any]]) ?? []).isEmpty,
           let page = Self.pageURL(), let wasm = try? Data(contentsOf: page.deletingLastPathComponent().appendingPathComponent("tm/onig.wasm")) {
            onigSent = true
            run("gw.setOnig(\"\(wasm.base64EncodedString())\")")
        }
        run("gw.extensions(\(Self.json(payload)))")
    }

    func text(_ path: String) async -> String? {
        guard ready else { return nil }
        return try? await webView.evaluateJavaScript("gw.text(\(Self.json(path)))") as? String
    }

    func style(theme: EditorTheme, fontSize: Double, tabSize: Int, wrap: Bool) {
        let key = "\(theme.id)|\(fontSize)|\(tabSize)|\(wrap)|\(theme.isDark)"
        guard key != styleKey else { return }
        styleKey = key
        run("gw.theme(\(theme.monacoJSON));gw.options(\(Self.json(["fontSize": fontSize, "tabSize": tabSize, "wordWrap": wrap])))")
    }

    fileprivate func receive(_ body: [String: Any]) {
        switch body["type"] as? String {
        case "ready":
            ready = true
            let pending = queue
            queue = []
            pending.forEach { webView.evaluateJavaScript($0) }
        case "dirty": if let path = body["path"] as? String { onDirty(path, body["dirty"] as? Bool ?? false) }
        case "save": if let path = body["path"] as? String { onSave(path) }
        case "saveAll": onSaveAll()
        case "quickOpen": onQuickOpen()
        case "close": if let path = body["path"] as? String { onClose(path) }
        case "cursor": onCursor(body["line"] as? Int ?? 1, body["column"] as? Int ?? 1)
        case "find": onFind(body)
        case "findRequest": onFindRequest(body["replace"] as? Bool ?? false)
        case "grammar":
            if let scope = body["scope"] as? String {
                let text = Self.builtinGrammar(scope)
                run("gw.grammar(\(Self.json(scope)),\(text.map { Self.json($0) } ?? "null"))")
            }
        case "doc": onDocument(body)
        case "extRequest": onExtRequest(body)
        case "extCancel": if let id = body["reqId"] as? Int { onExtCancel(id) }
        case "extCommand": if let id = body["id"] as? String { onExtCommand(id, body["args"] as? [Any] ?? []) }
        case "extOpen": if let path = body["path"] as? String { onExtOpen(path, body["line"] as? Int ?? 1) }
        case "log": print("[monaco]", body["message"] as? String ?? "")
        case "language": if let path = body["path"] as? String { onLanguage(path, body["name"] as? String ?? "") }
        default: break
        }
    }

    private final class Bridge: NSObject, WKScriptMessageHandler {
        weak var host: MonacoHost?
        init(_ host: MonacoHost) { self.host = host }
        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
            guard let body = message.body as? [String: Any] else { return }
            host?.receive(body)
        }
    }
}

struct MonacoView: NSViewRepresentable {
    let host: MonacoHost
    let path: String
    let theme: EditorTheme
    let fontSize: Double
    let tabSize: Int
    let wrap: Bool
    var line: Int?
    let onJumped: () -> Void

    func makeNSView(context: Context) -> WKWebView { host.webView }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: WKWebView, context: Context) -> CGSize? {
        CGSize(width: proposal.width ?? 400, height: proposal.height ?? 300)
    }

    func updateNSView(_ view: WKWebView, context: Context) {
        host.style(theme: theme, fontSize: fontSize, tabSize: tabSize, wrap: wrap)
        if host.shown != path || line != nil {
            host.show(path, line: line)
            if line != nil { DispatchQueue.main.async { onJumped() } }
        }
    }
}

extension EditorTheme {
    private func hex(_ color: NSColor) -> String {
        var result = "000000"
        NSAppearance.currentDrawing().performAsCurrentDrawingAppearance {
            if let rgb = color.usingColorSpace(.sRGB) {
                result = String(format: "%02X%02X%02X", Int(round(rgb.redComponent * 255)), Int(round(rgb.greenComponent * 255)),
                                Int(round(rgb.blueComponent * 255)))
            }
        }
        return result
    }

    private func mix(_ base: String, _ top: String, _ fraction: Double) -> String {
        func channels(_ value: String) -> [Double] {
            let number = UInt32(value, radix: 16) ?? 0
            return [Double((number >> 16) & 0xFF), Double((number >> 8) & 0xFF), Double(number & 0xFF)]
        }
        let a = channels(base), b = channels(top)
        let mixed = zip(a, b).map { Int(round($0 + ($1 - $0) * fraction)) }
        return String(format: "%02X%02X%02X", mixed[0], mixed[1], mixed[2])
    }

    var monacoJSON: String {
        let background = hex(backgroundColor), foreground = hex(foregroundColor)
        let accent = hex(NSColor(Theme.brand).usingColorSpace(.sRGB) ?? .systemIndigo)
        let comment = hex(commentColor), string = hex(stringColor), number = hex(numberColor), keyword = hex(keywordColor)
        let theme: [String: Any] = [
            "base": isDark ? "vs-dark" : "vs", "inherit": true,
            "rules": [["token": "comment", "foreground": comment], ["token": "string", "foreground": string],
                      ["token": "number", "foreground": number], ["token": "keyword", "foreground": keyword],
                      ["token": "regexp", "foreground": string], ["token": "type", "foreground": number],
                      ["token": "", "foreground": foreground]],
            "colors": [
                "editor.background": "#" + background, "editor.foreground": "#" + foreground,
                "editorLineNumber.foreground": "#" + foreground + "66", "editorLineNumber.activeForeground": "#" + foreground,
                "editor.selectionBackground": "#" + keyword + "55", "editor.inactiveSelectionBackground": "#" + keyword + "30",
                "editor.lineHighlightBackground": "#" + foreground + "0E", "editorCursor.foreground": "#" + foreground,
                "minimap.background": "#" + background, "editorGutter.background": "#" + background,
                "editorWidget.background": "#" + mix(background, foreground, 0.07), "editorWidget.border": "#00000000",
                "input.background": "#" + foreground + "14", "input.border": "#00000000", "input.foreground": "#" + foreground,
                "inputOption.activeBackground": "#" + accent + "33", "inputOption.activeBorder": "#00000000",
                "inputOption.activeForeground": "#" + accent, "focusBorder": "#00000000",
                "editor.findMatchBackground": "#" + accent + "66", "editor.findMatchHighlightBackground": "#" + accent + "30",
                "editor.findMatchBorder": "#" + accent, "widget.shadow": "#00000040",
            ],
        ]
        var merged = theme
        if let overlay {
            var colors = theme["colors"] as? [String: Any] ?? [:]
            for (key, value) in overlay.colors { colors[key] = value }
            merged["colors"] = colors
            merged["rules"] = (theme["rules"] as? [[String: String]] ?? []) + overlay.rules
        }
        let data = try? JSONSerialization.data(withJSONObject: ["theme": merged])
        return data.flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
    }
}

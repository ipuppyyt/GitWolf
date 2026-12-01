import AppKit
import GitWolfCore
import Observation

/// One extension host per IDE window. Starts a Node process, relays editor events to it and its answers (providers, diagnostics,
/// messages, status bar items) back to Monaco and the window. See docs/EXTENSION-HOST.md for the protocol and the trust model.
@MainActor @Observable
final class ExtensionHostController {
    enum Status: Equatable {
        case unavailable(String)
        case idle
        case starting
        case running(node: String)
        case failed(String)
    }

    struct RuntimeInfo: Equatable {
        var state = "inactive"
        var error: String?
        var unsupported: [String] = []
    }

    struct StatusItem: Identifiable, Equatable {
        let id: String
        var extensionID: String
        var text: String
        var tooltip: String?
        var command: String?
        var right: Bool
        var priority: Double
    }

    struct Notice: Identifiable, Equatable {
        let id: Int
        let extensionID: String
        let level: String
        let text: String
        let items: [String]
    }

    private(set) var status: Status = .idle
    private(set) var runtime: [String: RuntimeInfo] = [:]
    private(set) var statusItems: [StatusItem] = []
    private(set) var notices: [Notice] = []
    private(set) var output: [String: String] = [:]
    private(set) var hostLog: [String] = []
    /// The extension waiting for the user's yes or no before its code runs.
    var trustRequest: InstalledExtension?

    let root: URL
    @ObservationIgnored private let monaco: MonacoHost
    @ObservationIgnored private let manager: ExtensionManager
    @ObservationIgnored private let trust = ExtensionTrust(file: ExtensionStore.defaultRoot.appendingPathComponent("trust.json"))
    @ObservationIgnored private var process: ExtensionHostProcess?
    @ObservationIgnored private var runtimeNode: NodeRuntime?
    @ObservationIgnored private var loaded: Set<String> = []
    @ObservationIgnored private var declined: Set<String> = []
    @ObservationIgnored private var docLanguages: [String: String] = [:]
    @ObservationIgnored private var noticeReplies: [Int: CheckedContinuation<JSONValue, Never>] = [:]
    @ObservationIgnored private var nextNotice = 1
    @ObservationIgnored private var generation = 0

    private static let maxOutput = 200_000

    init(root: URL, monaco: MonacoHost, manager: ExtensionManager = .shared) {
        self.root = root
        self.monaco = monaco
        self.manager = manager
        #if APPSTORE
        status = .unavailable("Extensions that run code are not available in the Mac App Store version, which cannot start helper processes.")
        #else
        if let located = NodeRuntime.locate(resources: Self.resources) { runtimeNode = located }
        else { status = .unavailable("Node.js was not found. The direct-download build includes it; development builds need Node 18 or newer (set GITWOLF_NODE).") }
        if Self.hostScript == nil { status = .unavailable("The extension host script is missing from this build.") }
        #endif
        monaco.onDocument = { [weak self] body in self?.document(body) }
        monaco.onExtRequest = { [weak self] body in self?.providerRequest(body) }
        monaco.onExtCancel = { [weak self] id in self?.process?.connection.notify("provider/cancel", ["requestId": .number(Double(id))]) }
        monaco.onExtCommand = { [weak self] id, args in self?.runCommand(id, args: args) }
        monaco.onExtOpen = { [weak self] path, line in self?.onOpenFile(path, line) }
    }

    deinit { MainActor.assumeIsolated { shutdown() } }

    /// Set by the window: open a file (relative to the repository) at a line, for go to definition across files.
    @ObservationIgnored var onOpenFile: (String, Int) -> Void = { _, _ in }

    var isAvailable: Bool { if case .unavailable = status { false } else { true } }

    // MARK: Locations

    private static var resources: URL? {
        let candidates = [Bundle.main.resourceURL, URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent("Resources")]
        return candidates.compactMap { $0 }.first { FileManager.default.fileExists(atPath: $0.appendingPathComponent("exthost/host.js").path) }
    }

    private static var hostScript: URL? { resources?.appendingPathComponent("exthost/host.js") }

    private static var supportFolder: URL { ExtensionStore.defaultRoot.deletingLastPathComponent().appendingPathComponent("ExtensionHost") }

    // MARK: Which extensions run

    private func candidates() -> [InstalledExtension] {
        manager.installed.filter { $0.runsCode && !manager.disabled.contains($0.id) && ExtensionActivation.read(directory: $0.directory)?.main != nil }
    }

    private func isTrusted(_ item: InstalledExtension) -> Bool { trust.isTrusted(id: item.id, version: item.version) }

    private func needsPrompt(_ item: InstalledExtension) -> Bool {
        guard let activation = ExtensionActivation.read(directory: item.directory) else { return false }
        return activation.startsEarly || docLanguages.values.contains { activation.activates(forLanguage: $0) }
    }

    /// Reconciles what is installed, enabled and trusted with what is running. Call after any of those change.
    func sync() {
        guard isAvailable else { return }
        let wanted = candidates()
        let trusted = wanted.filter(isTrusted)
        let trustedIDs = Set(trusted.map(\.id))
        if process != nil, !loaded.isSubset(of: trustedIDs) { stopHost() }
        if !trusted.isEmpty {
            if process == nil { startHost(trusted) } else { addToRunningHost(trusted.filter { !loaded.contains($0.id) }) }
        }
        if trustRequest == nil {
            trustRequest = wanted.first { !isTrusted($0) && needsPrompt($0) && !declined.contains($0.id) }
        }
        for item in wanted where runtime[item.id] == nil { runtime[item.id] = RuntimeInfo() }
    }

    func grantTrust(_ item: InstalledExtension) {
        trust.grant(id: item.id, version: item.version)
        declined.remove(item.id)
        if trustRequest?.id == item.id { trustRequest = nil }
        sync()
    }

    func declineTrust(_ item: InstalledExtension) {
        declined.insert(item.id)
        if trustRequest?.id == item.id { trustRequest = nil }
        sync()
    }

    /// Withdraws permission and stops the extension.
    func revokeTrust(_ item: InstalledExtension) {
        trust.revoke(id: item.id)
        declined.insert(item.id)
        sync()
    }

    func isTrustedForDisplay(_ item: InstalledExtension) -> Bool { isTrusted(item) }

    func restart() {
        stopHost()
        declined = []
        sync()
    }

    // MARK: Process lifecycle

    private func startHost(_ items: [InstalledExtension]) {
        guard let runtimeNode, let script = Self.hostScript else { return }
        generation += 1
        let mine = generation
        status = .starting
        do {
            try FileManager.default.createDirectory(at: Self.supportFolder, withIntermediateDirectories: true)
            let host = try ExtensionHostProcess(runtime: runtimeNode, script: script, workingDirectory: root)
            process = host
            host.connection.setHandlers(
                request: { [weak self] method, params in await self?.handleRequest(method, params) ?? .null },
                notification: { [weak self] method, params in
                    DispatchQueue.main.async { MainActor.assumeIsolated { self?.handleNotification(method, params) } }
                })
            host.onLog { [weak self] line in DispatchQueue.main.async { MainActor.assumeIsolated { self?.log(line) } } }
            host.onExit { [weak self] code in
                DispatchQueue.main.async { MainActor.assumeIsolated { self?.hostExited(code, generation: mine) } }
            }
            loaded = Set(items.map(\.id))
            let list = items.map { extensionInfo($0) }
            let params: JSONValue = [
                "root": .string(root.path), "storageRoot": .string(Self.supportFolder.appendingPathComponent("storage").path),
                "userSettings": .string(Self.supportFolder.appendingPathComponent("settings.json").path),
                "appRoot": .string(Self.resources?.path ?? ""), "extensions": .array(list),
            ]
            Task {
                do {
                    let info = try await host.connection.request("initialize", params, timeout: 20)
                    guard mine == generation else { return }
                    status = .running(node: info["node"]?.string ?? runtimeNode.version)
                    monaco.extEnable(true)
                } catch {
                    guard mine == generation else { return }
                    status = .failed(error.localizedDescription)
                    stopHost(keepStatus: true)
                }
            }
        } catch {
            status = .failed("Could not start the extension host: \(error.localizedDescription)")
        }
    }

    private func extensionInfo(_ item: InstalledExtension) -> JSONValue { ["id": .string(item.id), "path": .string(item.directory.path)] }

    private func addToRunningHost(_ items: [InstalledExtension]) {
        guard let process else { return }
        for item in items {
            loaded.insert(item.id)
            let params = extensionInfo(item)
            Task { _ = try? await process.connection.request("extension/add", params, timeout: 10) }
        }
    }

    private func stopHost(keepStatus: Bool = false) {
        generation += 1
        process?.terminate()
        process = nil
        loaded = []
        monaco.extEnable(false)
        statusItems = []
        for key in runtime.keys { runtime[key]?.state = "inactive" }
        if !keepStatus { status = .idle }
        for (id, reply) in noticeReplies { reply.resume(returning: .null); noticeReplies[id] = nil }
        notices = []
    }

    func shutdown() { stopHost() }

    private func hostExited(_ code: Int32, generation mine: Int) {
        guard mine == generation else { return }
        process = nil
        loaded = []
        monaco.extEnable(false)
        statusItems = []
        for key in runtime.keys { runtime[key]?.state = "stopped" }
        status = .failed("The extension host stopped (exit code \(code)). Restart it from the Extensions panel.")
    }

    private func log(_ line: String) {
        hostLog.append(line)
        if hostLog.count > 500 { hostLog.removeFirst(hostLog.count - 500) }
    }

    // MARK: Paths

    private func uri(_ path: String) -> String { root.appendingPathComponent(path).absoluteString }

    private static func real(_ path: String) -> String {
        guard let resolved = realpath(path, nil) else { return path }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    /// The path inside the repository for a `file://` URI, or nil for files outside it. Compares real paths too, because the
    /// host may report `/private/tmp/...` for a repository opened as `/tmp/...`.
    private func relative(_ uri: String) -> String? {
        guard uri.hasPrefix("file://"), let path = URL(string: uri)?.path else { return nil }
        let bases = Set([root.path, Self.real(root.path)])
        for candidate in [path, Self.real(path)] {
            for base in bases where candidate.hasPrefix(base + "/") { return String(candidate.dropFirst(base.count + 1)) }
        }
        return nil
    }

    /// Rewrites `file://` URIs inside a host answer to the URIs Monaco's models use (`file:///<path in repository>`).
    private func toMonaco(_ value: JSONValue) -> JSONValue {
        value.mapStrings { text in
            guard let rel = relative(text) else { return text }
            return "file:///" + (rel.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? rel)
        }
    }

    // MARK: From Monaco

    private func document(_ body: [String: Any]) {
        guard let event = body["event"] as? String, let path = body["path"] as? String else { return }
        let language = body["languageId"] as? String
        switch event {
        case "lang": if let language { docLanguages[path] = language; sync() }
        case "open":
            if let language { docLanguages[path] = language }
            forward("document/open", ["uri": .string(uri(path)), "languageId": .string(language ?? "plaintext"),
                                      "version": .number(body["version"] as? Double ?? 0), "text": .string(body["text"] as? String ?? "")])
            sync()
        case "language":
            if let language { docLanguages[path] = language }
            forward("document/language", ["uri": .string(uri(path)), "languageId": .string(language ?? "plaintext")])
            sync()
        case "change":
            forward("document/change", ["uri": .string(uri(path)), "version": JSONValue(any: body["version"]), "changes": JSONValue(any: body["changes"])])
        case "close":
            docLanguages[path] = nil
            forward("document/close", ["uri": .string(uri(path))])
        case "save": forward("document/save", ["uri": .string(uri(path))])
        default: break
        }
    }

    private func forward(_ method: String, _ params: JSONValue) {
        guard case .running = status else { return }
        process?.connection.notify(method, params)
    }

    private func providerRequest(_ body: [String: Any]) {
        guard let reqId = body["reqId"] as? Int, let path = body["path"] as? String, case .running = status, let process else {
            if let id = body["reqId"] as? Int { monaco.extResult(id, NSNull()) }
            return
        }
        var params: [String: JSONValue] = ["uri": .string(uri(path)), "requestId": .number(Double(reqId))]
        for key in ["handle", "method", "position", "range", "context", "options", "itemId"] {
            if let value = body[key] { params[key] = JSONValue(any: value) }
        }
        Task {
            do {
                let result = try await process.connection.request("provider/invoke", .object(params), timeout: 20)
                monaco.extResult(reqId, toMonaco(result).any)
            } catch {
                monaco.extResult(reqId, NSNull())
            }
        }
    }

    func runCommand(_ id: String, args: [Any] = []) {
        guard let process else { return }
        let params: JSONValue = ["id": .string(id), "args": JSONValue(any: args)]
        Task { _ = try? await process.connection.request("command/execute", params, timeout: 30) }
    }

    // MARK: From the host

    private func handleRequest(_ method: String, _ params: JSONValue) async -> JSONValue {
        switch method {
        case "window/message": return await notice(params)
        case "window/openExternal":
            guard let text = params["url"]?.string, let url = URL(string: text), ["http", "https", "mailto"].contains(url.scheme ?? "") else { return false }
            NSWorkspace.shared.open(url)
            return true
        default: return .null
        }
    }

    private func notice(_ params: JSONValue) async -> JSONValue {
        let items = params["items"]?.array?.compactMap(\.string) ?? []
        let id = nextNotice
        nextNotice += 1
        let item = Notice(id: id, extensionID: params["extensionId"]?.string ?? "", level: params["level"]?.string ?? "info", text: params["message"]?.string ?? "", items: items)
        notices.append(item)
        if notices.count > 4 { dismiss(notices[0].id, choice: nil) }
        if items.isEmpty {
            DispatchQueue.main.asyncAfter(deadline: .now() + 10) { [weak self] in MainActor.assumeIsolated { self?.dismiss(id, choice: nil) } }
            return .null
        }
        return await withCheckedContinuation { noticeReplies[id] = $0 }
    }

    func dismiss(_ id: Int, choice: String?) {
        notices.removeAll { $0.id == id }
        noticeReplies.removeValue(forKey: id)?.resume(returning: choice.map { .string($0) } ?? .null)
    }

    private func handleNotification(_ method: String, _ params: JSONValue) {
        switch method {
        case "extension/state":
            guard let id = params["id"]?.string else { return }
            runtime[id, default: RuntimeInfo()].state = params["state"]?.string ?? "inactive"
            runtime[id]?.error = params["error"]?.string
        case "extension/unsupported":
            guard let id = params["id"]?.string, let api = params["api"]?.string else { return }
            if runtime[id, default: RuntimeInfo()].unsupported.contains(api) == false { runtime[id]?.unsupported.append(api) }
        case "host/log": if let text = params["text"]?.string { text.split(separator: "\n").forEach { log(String($0)) } }
        case "output/append": append(params)
        case "diagnostics/set":
            guard let owner = params["owner"]?.string, let target = params["uri"]?.string, let rel = relative(target) else { return }
            let markers = toMonaco(params["markers"] ?? .array([])).array ?? []
            monaco.extMarkers(owner: owner, path: rel, markers: markers.map(\.any))
        case "languages/register":
            guard let handle = params["handle"]?.int, let kind = params["kind"]?.string else { return }
            let languages = params["languageIDs"]?.array?.compactMap(\.string) ?? params["languages"]?.array?.compactMap(\.string) ?? ["*"]
            var extra: [String: Any] = ["extensionId": params["extensionId"]?.string ?? ""]
            if let triggers = params["triggerCharacters"] { extra["triggerCharacters"] = triggers.any }
            if let kinds = params["kinds"] { extra["kinds"] = kinds.any }
            monaco.extRegister(handle: handle, kind: kind, languages: languages, extra: extra)
        case "languages/unregister": if let handle = params["handle"]?.int { monaco.extUnregister(handle: handle) }
        case "commands/register": if let id = params["id"]?.string { monaco.extCommand(id, registered: true) }
        case "commands/unregister": if let id = params["id"]?.string { monaco.extCommand(id, registered: false) }
        case "statusBar/update":
            guard let id = params["id"]?.string else { return }
            statusItems.removeAll { $0.id == id }
            if params["visible"]?.bool == true, let text = params["text"]?.string, !text.isEmpty {
                statusItems.append(StatusItem(id: id, extensionID: params["extensionId"]?.string ?? "", text: text, tooltip: params["tooltip"]?.string,
                                              command: params["command"]?.string, right: (params["alignment"]?.int ?? 1) == 2, priority: params["priority"]?.double ?? 0))
            }
        case "statusBar/remove": if let id = params["id"]?.string { statusItems.removeAll { $0.id == id } }
        default: break
        }
    }

    private func append(_ params: JSONValue) {
        guard let id = params["extensionId"]?.string, var text = params["text"]?.string else { return }
        var current = output[id] ?? ""
        if text.hasPrefix("\u{0}clear\u{0}") { current = ""; text.removeFirst("\u{0}clear\u{0}".count) }
        current += text
        if current.count > Self.maxOutput { current = String(current.suffix(Self.maxOutput)) }
        output[id] = current
    }

    // MARK: For the Extensions panel

    enum Summary: Equatable {
        case unavailable(String)
        case needsApproval
        case declined
        case state(String, error: String?)
    }

    func summary(for item: InstalledExtension) -> Summary {
        if case .unavailable(let reason) = status { return .unavailable(reason) }
        if !isTrusted(item) { return declined.contains(item.id) ? .declined : .needsApproval }
        let info = runtime[item.id] ?? RuntimeInfo()
        return .state(info.state, error: info.error)
    }

    func info(for id: String) -> RuntimeInfo { runtime[id] ?? RuntimeInfo() }
}

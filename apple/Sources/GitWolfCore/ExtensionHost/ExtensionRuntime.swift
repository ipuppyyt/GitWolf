import Foundation

/// Where the Node.js runtime for the extension host comes from.
///
/// Trade-off (see docs/EXTENSION-HOST.md): GitWolf bundles a pinned, checksum-verified Node binary in the direct-download
/// build (Scripts/fetch-node.sh) so extensions behave the same on every Mac and nothing has to be installed. A system Node is
/// accepted as a fallback for development builds and for people who set `GITWOLF_NODE`.
public struct NodeRuntime: Sendable, Equatable {
    public enum Source: String, Sendable { case override, bundled, system }

    public let executable: URL
    public let version: String
    public let source: Source

    public static let minimumMajor = 18

    /// Order: `GITWOLF_NODE`, the bundled binary, then well-known system locations.
    public static func locate(resources: URL?, environment: [String: String] = ProcessInfo.processInfo.environment) -> NodeRuntime? {
        var candidates: [(URL, Source)] = []
        if let path = environment["GITWOLF_NODE"], !path.isEmpty { candidates.append((URL(fileURLWithPath: path), .override)) }
        if let resources { candidates.append((resources.appendingPathComponent("node/bin/node"), .bundled)) }
        for path in ["/opt/homebrew/bin/node", "/usr/local/bin/node"] { candidates.append((URL(fileURLWithPath: path), .system)) }
        // Development convenience: a `node` on PATH (a terminal launch) or the newest nvm install.
        for dir in (environment["PATH"] ?? "").split(separator: ":") { candidates.append((URL(fileURLWithPath: String(dir)).appendingPathComponent("node"), .system)) }
        let nvm = URL(fileURLWithPath: environment["HOME"] ?? NSHomeDirectory()).appendingPathComponent(".nvm/versions/node")
        let versions = ((try? FileManager.default.contentsOfDirectory(atPath: nvm.path)) ?? []).sorted { $0.compare($1, options: .numeric) == .orderedDescending }
        for version in versions { candidates.append((nvm.appendingPathComponent(version).appendingPathComponent("bin/node"), .system)) }
        for (url, source) in candidates where FileManager.default.isExecutableFile(atPath: url.path) {
            if let version = version(of: url), major(of: version) >= minimumMajor { return NodeRuntime(executable: url, version: version, source: source) }
        }
        return nil
    }

    static func version(of node: URL) -> String? {
        let process = Process()
        process.executableURL = node
        process.arguments = ["--version"]
        process.environment = ["PATH": "/usr/bin:/bin"]
        let out = Pipe()
        process.standardOutput = out
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { return nil }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0, let text = String(data: data, encoding: .utf8) else { return nil }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.hasPrefix("v") ? String(trimmed.dropFirst()) : nil
    }

    static func major(of version: String) -> Int { Int(version.split(separator: ".").first ?? "") ?? 0 }
}

/// What the extension host process may see. Extensions are untrusted code, so it starts from an empty environment
/// and gets only what Node and language servers need: no tokens, no SSH agent, no GIT_ASKPASS, no proxy URLs that may carry passwords.
public enum HostEnvironment {
    static let passthrough = ["HOME", "USER", "LOGNAME", "LANG", "LC_ALL", "LC_CTYPE", "TMPDIR", "SHELL", "__CF_USER_TEXT_ENCODING"]

    public static func sanitized(from base: [String: String] = ProcessInfo.processInfo.environment, node: URL?) -> [String: String] {
        var env: [String: String] = [:]
        for key in passthrough { if let value = base[key] { env[key] = value } }
        var path = ["/usr/bin", "/bin", "/usr/sbin", "/sbin", "/opt/homebrew/bin", "/usr/local/bin"]
        if let node { path.insert(node.deletingLastPathComponent().path, at: 0) }
        env["PATH"] = path.joined(separator: ":")
        env["GITWOLF_EXTENSION_HOST"] = "1"
        return env
    }
}

/// A running extension-host process and its JSON-RPC connection.
public final class ExtensionHostProcess: @unchecked Sendable {
    public let connection: JSONRPCConnection
    public var processIdentifier: Int32 { process.processIdentifier }
    private let process: Process
    private let stdinHandle: FileHandle
    private let lock = NSLock()
    private var exitHandler: (@Sendable (Int32) -> Void)?
    private var logHandler: (@Sendable (String) -> Void)?
    private var stderrBuffer = Data()

    /// Called on an arbitrary thread when the process exits.
    public func onExit(_ handler: @escaping @Sendable (Int32) -> Void) { lock.lock(); exitHandler = handler; lock.unlock() }
    /// Called with each complete line the host writes to stderr (console output and crashes of the host itself).
    public func onLog(_ handler: @escaping @Sendable (String) -> Void) { lock.lock(); logHandler = handler; lock.unlock() }

    public init(runtime: NodeRuntime, script: URL, environment: [String: String]? = nil, workingDirectory: URL? = nil) throws {
        let process = Process()
        process.executableURL = runtime.executable
        process.arguments = [script.path]
        process.environment = environment ?? HostEnvironment.sanitized(node: runtime.executable)
        process.currentDirectoryURL = workingDirectory ?? FileManager.default.temporaryDirectory
        let stdin = Pipe(), stdout = Pipe(), stderr = Pipe()
        process.standardInput = stdin
        process.standardOutput = stdout
        process.standardError = stderr
        self.process = process
        self.stdinHandle = stdin.fileHandleForWriting
        let handle = stdin.fileHandleForWriting
        connection = JSONRPCConnection { data in try? handle.write(contentsOf: data) }
        let connection = self.connection
        stdout.fileHandleForReading.readabilityHandler = { reader in
            let data = reader.availableData
            if data.isEmpty { reader.readabilityHandler = nil } else { connection.receive(data) }
        }
        stderr.fileHandleForReading.readabilityHandler = { [weak self] reader in
            let data = reader.availableData
            if data.isEmpty { reader.readabilityHandler = nil; return }
            self?.appendLog(data)
        }
        process.terminationHandler = { [weak self] proc in
            connection.close()
            self?.lock.lock(); let handler = self?.exitHandler; self?.lock.unlock()
            handler?(proc.terminationStatus)
        }
        try process.run()
    }

    private func appendLog(_ data: Data) {
        lock.lock()
        stderrBuffer.append(data)
        var lines: [String] = []
        while let newline = stderrBuffer.firstIndex(of: 0x0A) {
            lines.append(String(decoding: stderrBuffer.subdata(in: stderrBuffer.startIndex..<newline), as: UTF8.self))
            stderrBuffer.removeSubrange(stderrBuffer.startIndex...newline)
        }
        if stderrBuffer.count > 1 << 20 { stderrBuffer.removeAll() }
        let handler = logHandler
        lock.unlock()
        for line in lines { handler?(line) }
    }

    public var isRunning: Bool { process.isRunning }

    /// Asks the host to stop, then kills it if it does not.
    public func terminate() {
        connection.notify("shutdown")
        connection.close()
        try? stdinHandle.close()
        let process = process
        DispatchQueue.global().asyncAfter(deadline: .now() + 1) { if process.isRunning { process.terminate() } }
    }
}

/// Which extensions the user has allowed to run code. Keyed by id and version, so an update asks again.
public struct ExtensionTrust: Sendable {
    public let file: URL
    public init(file: URL) { self.file = file }

    public static func key(id: String, version: String) -> String { "\(id.lowercased())@\(version)" }

    public func isTrusted(id: String, version: String) -> Bool { granted().contains(Self.key(id: id, version: version)) }

    public func grant(id: String, version: String) {
        var all = granted()
        all.insert(Self.key(id: id, version: version))
        save(all)
    }

    public func revoke(id: String) {
        save(granted().filter { !$0.hasPrefix(id.lowercased() + "@") })
    }

    private func granted() -> Set<String> {
        guard let data = try? Data(contentsOf: file), let json = JSONValue.parse(data) else { return [] }
        return Set(json["trusted"]?.array?.compactMap(\.string) ?? [])
    }

    private func save(_ all: Set<String>) {
        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        let json = JSONValue.object(["trusted": .array(all.sorted().map { .string($0) })])
        try? Data(json.serialized().utf8).write(to: file, options: .atomic)
    }
}

/// The part of an extension's manifest the host needs: its entry point and when it wants to start.
public struct ExtensionActivation: Sendable, Equatable {
    public let main: String?
    public let events: Set<String>

    public init(main: String?, events: Set<String>) { self.main = main; self.events = events }

    /// Explicit `activationEvents` plus the ones VS Code implies from `contributes.languages` and `contributes.commands`.
    public static func read(directory: URL) -> ExtensionActivation? {
        guard let data = try? Data(contentsOf: directory.appendingPathComponent("package.json")),
              let json = JSONC.parse(data) as? [String: Any] else { return nil }
        var events = Set(json["activationEvents"] as? [String] ?? [])
        let contributes = json["contributes"] as? [String: Any] ?? [:]
        for language in contributes["languages"] as? [[String: Any]] ?? [] { if let id = language["id"] as? String { events.insert("onLanguage:" + id) } }
        for command in contributes["commands"] as? [[String: Any]] ?? [] { if let id = command["command"] as? String { events.insert("onCommand:" + id) } }
        return ExtensionActivation(main: json["main"] as? String, events: events)
    }

    /// Runs at startup, whatever file is open (the user is asked once when the window opens).
    public var startsEarly: Bool { events.contains("*") || events.contains("onStartupFinished") || events.contains { $0.hasPrefix("workspaceContains:") } }

    public func activates(forLanguage id: String) -> Bool { events.contains("onLanguage:" + id) }
}

import Foundation
import Testing
@testable import GitWolfCore

private let appleRoot = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
private let hostScript = appleRoot.appendingPathComponent("Resources/exthost/host.js")
private let fixtures = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Fixtures")
private let node = NodeRuntime.locate(resources: nil)

/// A pair of connections wired to each other in memory.
private func loopback() -> (JSONRPCConnection, JSONRPCConnection) {
    final class Box: @unchecked Sendable { var other: JSONRPCConnection? }
    let aBox = Box(), bBox = Box()
    let a = JSONRPCConnection { data in bBox.other?.receive(data) }
    let b = JSONRPCConnection { data in aBox.other?.receive(data) }
    aBox.other = a
    bBox.other = b
    return (a, b)
}

private final class Recorder: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [(String, JSONValue)] = []
    func add(_ method: String, _ params: JSONValue) { lock.lock(); items.append((method, params)); lock.unlock() }
    func all(_ method: String) -> [JSONValue] { lock.lock(); defer { lock.unlock() }; return items.filter { $0.0 == method }.map(\.1) }
}

@Suite struct JSONRPCTests {
    @Test func requestAndResponse() async throws {
        let (client, server) = loopback()
        server.setHandlers(request: { method, params in
            #expect(method == "echo")
            return .object(["got": params["value"] ?? .null])
        }, notification: nil)
        let result = try await client.request("echo", ["value": "héllo \u{1F600}"])
        #expect(result["got"]?.string == "héllo \u{1F600}")
    }

    @Test func errorsComeBack() async throws {
        let (client, server) = loopback()
        server.setHandlers(request: { _, _ in throw JSONRPCError(code: 42, message: "nope") }, notification: nil)
        do {
            _ = try await client.request("x")
            Issue.record("expected an error")
        } catch let error as JSONRPCError {
            #expect(error.code == 42)
            #expect(error.message == "nope")
        }
    }

    @Test func unknownMethodIsMethodNotFound() async throws {
        let (client, _) = loopback()
        do {
            _ = try await client.request("missing")
            Issue.record("expected an error")
        } catch let error as JSONRPCError {
            #expect(error.code == JSONRPCError.methodNotFound)
        }
    }

    @Test func notificationsArriveInOrder() async throws {
        let (client, server) = loopback()
        let recorder = Recorder()
        server.setHandlers(request: { _, _ in .null }, notification: { method, params in recorder.add(method, params) })
        for i in 0..<50 { client.notify("n", ["i": .number(Double(i))]) }
        _ = try await client.request("flush")
        let seen = recorder.all("n").compactMap { $0["i"]?.int }
        #expect(seen == Array(0..<50))
    }

    @Test func framesSplitAcrossReads() async throws {
        let received = Recorder()
        let connection = JSONRPCConnection { _ in }
        connection.setHandlers(request: nil, notification: { method, params in received.add(method, params) })
        let line = Data("{\"jsonrpc\":\"2.0\",\"method\":\"hello\",\"params\":{\"a\":1}}\n{\"jsonrpc\":\"2.0\",\"method\":\"again\"}\n".utf8)
        for byte in line { connection.receive(Data([byte])) }
        #expect(received.all("hello").count == 1)
        #expect(received.all("hello").first?["a"]?.int == 1)
        #expect(received.all("again").count == 1)
    }

    @Test func garbageLinesAreIgnored() {
        let received = Recorder()
        let connection = JSONRPCConnection { _ in }
        connection.setHandlers(request: nil, notification: { method, params in received.add(method, params) })
        connection.receive(Data("not json\n[1,2]\n{\"jsonrpc\":\"2.0\",\"method\":\"ok\"}\n".utf8))
        #expect(received.all("ok").count == 1)
    }

    @Test func closeFailsPendingRequests() async throws {
        let connection = JSONRPCConnection { _ in }
        async let result = connection.request("never")
        try await Task.sleep(for: .milliseconds(50))
        connection.close()
        do {
            _ = try await result
            Issue.record("expected failure")
        } catch {
            #expect((error as? JSONRPCError) == .connectionClosed)
        }
        do { _ = try await connection.request("later"); Issue.record("expected failure") } catch {}
    }

    @Test func requestsTimeOut() async throws {
        let connection = JSONRPCConnection { _ in }
        do {
            _ = try await connection.request("slow", timeout: 0.1)
            Issue.record("expected a timeout")
        } catch let error as JSONRPCError {
            #expect(error.message.contains("timed out"))
        }
    }

    @Test func jsonValueRoundTrip() throws {
        let value: JSONValue = ["a": [1, 2.5, "x", nil, true], "b": ["c": false]]
        let parsed = try #require(JSONValue.parse(Data(value.serialized().utf8)))
        #expect(parsed == value)
        #expect(JSONValue(any: ["k": [1, "two", NSNull()] as [Any], "t": true])["t"]?.bool == true)
        #expect(JSONValue(any: 3)["x"] == nil)
        let mapped = value.mapStrings { $0.uppercased() }
        #expect(mapped["a"]?[2]?.string == "X")
    }
}

@Suite struct ExtensionRuntimeTests {
    @Test func environmentCarriesNoSecrets() {
        let base = ["HOME": "/Users/x", "PATH": "/weird", "GITHUB_TOKEN": "ghp_secret", "GIT_ASKPASS": "/x", "SSH_AUTH_SOCK": "/s",
                    "HTTPS_PROXY": "http://user:pw@proxy", "LANG": "en_US.UTF-8", "AWS_SECRET_ACCESS_KEY": "k"]
        let env = HostEnvironment.sanitized(from: base, node: URL(fileURLWithPath: "/opt/node/bin/node"))
        #expect(env["HOME"] == "/Users/x")
        #expect(env["LANG"] == "en_US.UTF-8")
        #expect(env["GITHUB_TOKEN"] == nil)
        #expect(env["GIT_ASKPASS"] == nil)
        #expect(env["SSH_AUTH_SOCK"] == nil)
        #expect(env["HTTPS_PROXY"] == nil)
        #expect(env["AWS_SECRET_ACCESS_KEY"] == nil)
        #expect(env["PATH"]?.hasPrefix("/opt/node/bin:") == true)
        #expect(!(env["PATH"] ?? "").contains("/weird"))
    }

    @Test func trustIsPerVersion() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("gw-trust-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let trust = ExtensionTrust(file: dir.appendingPathComponent("trust.json"))
        #expect(!trust.isTrusted(id: "Pub.Ext", version: "1.0.0"))
        trust.grant(id: "Pub.Ext", version: "1.0.0")
        #expect(trust.isTrusted(id: "pub.ext", version: "1.0.0"))
        #expect(!trust.isTrusted(id: "pub.ext", version: "1.0.1"))
        trust.revoke(id: "pub.ext")
        #expect(!trust.isTrusted(id: "pub.ext", version: "1.0.0"))
    }

    @Test func activationEventsIncludeImpliedOnes() throws {
        let activation = try #require(ExtensionActivation.read(directory: fixtures.appendingPathComponent("fake-ext")))
        #expect(activation.main == "./extension.js")
        #expect(activation.activates(forLanguage: "fixture"))
        #expect(!activation.activates(forLanguage: "other"))
        #expect(!activation.startsEarly)
        #expect(ExtensionActivation(main: "x", events: ["*"]).startsEarly)
        #expect(ExtensionActivation(main: "x", events: ["workspaceContains:**/*.toml"]).startsEarly)
    }

    @Test func overrideRuntimeIsUsed() throws {
        guard let found = node else { return }
        let located = NodeRuntime.locate(resources: nil, environment: ["GITWOLF_NODE": found.executable.path])
        #expect(located?.source == .override)
        #expect(NodeRuntime.major(of: found.version) >= NodeRuntime.minimumMajor)
        #expect(NodeRuntime.locate(resources: nil, environment: ["GITWOLF_NODE": "/nonexistent/node"])?.source != .override)
    }
}

/// Runs the real host script under Node against the fixture extensions, as the app does.
@Suite(.enabled(if: node != nil, "needs Node.js 18 or newer")) struct ExtensionHostIntegrationTests {
    private final class Session: @unchecked Sendable {
        let process: ExtensionHostProcess
        let recorder = Recorder()
        let workspace: URL

        init(extensions: [String]) async throws {
            workspace = FileManager.default.temporaryDirectory.appendingPathComponent("gw-host-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
            process = try ExtensionHostProcess(runtime: try #require(node), script: hostScript, workingDirectory: workspace)
            let recorder = self.recorder
            process.connection.setHandlers(request: { method, params in
                recorder.add(method, params)
                return .null
            }, notification: { method, params in recorder.add(method, params) })
            let list = extensions.map { name -> JSONValue in
                ["id": .string("gw." + name.replacingOccurrences(of: "-ext", with: "")), "path": .string(fixtures.appendingPathComponent(name).path)]
            }
            _ = try await process.connection.request("initialize", ["root": .string(workspace.path), "storageRoot": .string(workspace.appendingPathComponent(".storage").path),
                                                                    "extensions": .array(list)], timeout: 10)
        }

        func open(_ name: String, language: String, text: String) -> String {
            let uri = workspace.appendingPathComponent(name).absoluteString
            process.connection.notify("document/open", ["uri": .string(uri), "languageId": .string(language), "version": 1, "text": .string(text)])
            return uri
        }

        func state() async throws -> JSONValue { try await process.connection.request("debug/state", timeout: 5) }

        func wait(_ what: String, seconds: Double = 10, _ condition: () async throws -> Bool) async throws {
            let deadline = Date().addingTimeInterval(seconds)
            while Date() < deadline {
                if try await condition() { return }
                try await Task.sleep(for: .milliseconds(50))
            }
            Issue.record("timed out waiting for \(what)")
        }

        func stop() { process.terminate(); try? FileManager.default.removeItem(at: workspace) }
    }

    @Test func activatesOnLanguageAndPublishesDiagnostics() async throws {
        let session = try await Session(extensions: ["fake-ext"])
        defer { session.stop() }
        let before = try await session.state()
        #expect(before["extensions"]?[0]?["state"]?.string == "inactive")   // nothing activates until a matching document opens

        let uri = session.open("a.fix", language: "fixture", text: "one\nthis is a TODO here\n")
        try await session.wait("activation") { try await session.state()["extensions"]?[0]?["state"]?.string == "active" }
        try await session.wait("diagnostics") { !session.recorder.all("diagnostics/set").isEmpty }

        let published = try #require(session.recorder.all("diagnostics/set").last)
        #expect(published["uri"]?.string == uri)
        let marker = try #require(published["markers"]?[0])
        #expect(marker["message"]?.string == "Found a TODO")
        #expect(marker["severity"]?.int == 4)            // Monaco: Warning
        #expect(marker["startLineNumber"]?.int == 2)
        #expect(marker["startColumn"]?.int == 11)        // 1-based
        #expect(marker["endColumn"]?.int == 15)
        #expect(marker["code"]?.string == "todo")

        // Editing re-runs the extension's check: the TODO is gone.
        session.process.connection.notify("document/change", ["uri": .string(uri), "version": 2, "changes": [[
            "rangeOffset": 14, "rangeLength": 4, "text": "done",
            "range": ["startLineNumber": 2, "startColumn": 11, "endLineNumber": 2, "endColumn": 15],
        ]]])
        try await session.wait("cleared diagnostics") { session.recorder.all("diagnostics/set").last?["markers"]?.array?.isEmpty == true }
    }

    @Test func providersAnswerLikeMonacoExpects() async throws {
        let session = try await Session(extensions: ["fake-ext"])
        defer { session.stop() }
        let uri = session.open("a.fix", language: "fixture", text: "hello world  \nsecond\n")
        try await session.wait("providers") { try await session.state()["providers"]?.array?.count == 4 }
        let providers = try await session.state()["providers"]?.array ?? []
        func handle(_ kind: String) throws -> JSONValue { try #require(providers.first { $0["kind"]?.string == kind }?["handle"]) }
        let rpc = session.process.connection

        let completion = try await rpc.request("provider/invoke", ["handle": handle("completion"), "method": "complete", "uri": .string(uri),
                                                                     "position": ["lineNumber": 1, "column": 1], "context": ["triggerKind": 0]], timeout: 5)
        let items = try #require(completion["suggestions"]?.array)
        #expect(items.map { $0["label"]?.string } == ["alpha", "beta"])
        #expect(items[0]["kind"]?.int == 17)             // Monaco Keyword
        #expect(items[1]["kind"]?.int == 27)             // Monaco Snippet
        #expect(items[1]["insertText"]?.string == "beta(${1:x})")
        #expect(items[1]["insertTextRules"]?.int == 4)

        let hover = try await rpc.request("provider/invoke", ["handle": handle("hover"), "uri": .string(uri), "position": ["lineNumber": 1, "column": 3]], timeout: 5)
        #expect(hover["contents"]?[0]?["value"]?.string == "**hello**")
        #expect(hover["range"]?["startColumn"]?.int == 1)
        #expect(hover["range"]?["endColumn"]?.int == 6)

        let definition = try await rpc.request("provider/invoke", ["handle": handle("definition"), "uri": .string(uri), "position": ["lineNumber": 1, "column": 1]], timeout: 5)
        #expect(definition[0]?["uri"]?.string == uri)
        #expect(definition[0]?["range"]?["endColumn"]?.int == 4)

        let edits = try await rpc.request("provider/invoke", ["handle": handle("documentFormatting"), "uri": .string(uri), "options": ["tabSize": 2, "insertSpaces": true]], timeout: 5)
        #expect(edits[0]?["text"]?.string == "")
        #expect(edits[0]?["range"]?["startColumn"]?.int == 12)
        #expect(edits[0]?["range"]?["endColumn"]?.int == 14)
    }

    @Test func commandsOutputStatusAndConfiguration() async throws {
        let session = try await Session(extensions: ["fake-ext"])
        defer { session.stop() }
        _ = session.open("a.fix", language: "fixture", text: "x")
        try await session.wait("activation") { try await session.state()["extensions"]?[0]?["state"]?.string == "active" }

        let result = try await session.process.connection.request("command/execute", ["id": "fixture.hello", "args": ["there"]], timeout: 5)
        #expect(result.string == "hi there")
        let message = try #require(session.recorder.all("window/message").last)
        #expect(message["message"]?.string == "Hello there")
        #expect(message["level"]?.string == "info")

        #expect(session.recorder.all("output/append").contains { $0["text"]?.string == "activated with level 3\n" })
        let status = try #require(session.recorder.all("statusBar/update").last)
        #expect(status["text"]?.string == "fixture ready")
        #expect(status["visible"]?.bool == true)
        #expect(status["command"]?.string == "fixture.hello")
        #expect(session.recorder.all("commands/register").contains { $0["id"]?.string == "fixture.hello" })
    }

    @Test func unsupportedCallsAreRecordedNotFatal() async throws {
        let session = try await Session(extensions: ["fake-ext"])
        defer { session.stop() }
        _ = session.open("a.fix", language: "fixture", text: "x")
        try await session.wait("unsupported report") { session.recorder.all("extension/unsupported").count >= 3 }
        let apis = Set(session.recorder.all("extension/unsupported").compactMap { $0["api"]?.string })
        #expect(apis.contains("window.showQuickPick"))
        #expect(apis.contains("window.createTreeView"))
        #expect(apis.contains("commands.executeCommand('editor.action.unknownBuiltin')"))
        let extensions = try await session.state()["extensions"]?.array ?? []
        #expect(extensions[0]["state"]?.string == "active")          // still running
        #expect(extensions[0]["unsupported"]?.array?.count == 3)
    }

    @Test func languageServerExtensionBridgesDiagnosticsAndProviders() async throws {
        let session = try await Session(extensions: ["lsp-ext"])
        defer { session.stop() }
        let uri = session.open("a.flsp", language: "fixturelsp", text: "fine\nFIXME later\n")
        try await session.wait("server diagnostics") { !session.recorder.all("diagnostics/set").isEmpty }
        let marker = try #require(session.recorder.all("diagnostics/set").last?["markers"]?[0])
        #expect(marker["message"]?.string == "FIXME found")
        #expect(marker["source"]?.string == "fixture-lsp")
        #expect(marker["severity"]?.int == 8)
        #expect(marker["startLineNumber"]?.int == 2)

        try await session.wait("providers") { try await session.state()["providers"]?.array?.count == 3 }
        let providers = try await session.state()["providers"]?.array ?? []
        func handle(_ kind: String) throws -> JSONValue { try #require(providers.first { $0["kind"]?.string == kind }?["handle"]) }
        let rpc = session.process.connection
        let completion = try await rpc.request("provider/invoke", ["handle": handle("completion"), "method": "complete", "uri": .string(uri), "position": ["lineNumber": 1, "column": 1]], timeout: 10)
        #expect(completion["suggestions"]?[0]?["label"]?.string == "serverItem")
        #expect(completion["suggestions"]?[0]?["detail"]?.string == "from server")
        let hover = try await rpc.request("provider/invoke", ["handle": handle("hover"), "uri": .string(uri), "position": ["lineNumber": 1, "column": 1]], timeout: 10)
        #expect(hover["contents"]?[0]?["value"]?.string == "hover from server")

        // Typing a new FIXME reaches the server through the document sync.
        session.process.connection.notify("document/change", ["uri": .string(uri), "version": 2, "changes": [[
            "rangeOffset": 0, "rangeLength": 0, "text": "FIXME ",
            "range": ["startLineNumber": 1, "startColumn": 1, "endLineNumber": 1, "endColumn": 1],
        ]]])
        try await session.wait("second diagnostics") { session.recorder.all("diagnostics/set").last?["markers"]?.array?.count == 2 }
    }

    @Test func hostSurvivesClosingTheConnection() async throws {
        let session = try await Session(extensions: ["fake-ext"])
        let exited = Recorder()
        session.process.onExit { status in exited.add("exit", .number(Double(status))) }
        session.process.terminate()
        let deadline = Date().addingTimeInterval(5)
        while exited.all("exit").isEmpty && Date() < deadline { try await Task.sleep(for: .milliseconds(50)) }
        #expect(!exited.all("exit").isEmpty)
        try? FileManager.default.removeItem(at: session.workspace)
    }
}

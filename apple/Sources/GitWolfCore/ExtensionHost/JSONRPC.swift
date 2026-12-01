import Foundation

public struct JSONRPCError: Error, LocalizedError, Equatable {
    public let code: Int
    public let message: String
    public init(code: Int, message: String) { self.code = code; self.message = message }
    public var errorDescription: String? { message }

    public static let methodNotFound = -32601
    public static let internalError = -32000
    public static let connectionClosed = JSONRPCError(code: -32099, message: "The extension host is not running.")
}

/// JSON-RPC 2.0 over newline-delimited JSON. Transport-agnostic: bytes arrive through `receive`, frames leave through `write`.
/// Requests from the peer run concurrently; notifications are delivered in order on the thread that called `receive`.
public final class JSONRPCConnection: @unchecked Sendable {
    public typealias RequestHandler = @Sendable (_ method: String, _ params: JSONValue) async throws -> JSONValue
    public typealias NotificationHandler = @Sendable (_ method: String, _ params: JSONValue) -> Void

    private let write: @Sendable (Data) -> Void
    private let lock = NSLock()
    private var nextID = 1
    private var pending: [Int: CheckedContinuation<JSONValue, Error>] = [:]
    private var buffer = Data()
    private var closed = false
    private var requestHandler: RequestHandler?
    private var notificationHandler: NotificationHandler?

    /// Longest line accepted, so a misbehaving peer cannot make the app buffer without limit.
    public static let maxLine = 64 * 1024 * 1024

    public init(write: @escaping @Sendable (Data) -> Void) { self.write = write }

    public func setHandlers(request: RequestHandler?, notification: NotificationHandler?) {
        lock.lock(); defer { lock.unlock() }
        requestHandler = request
        notificationHandler = notification
    }

    // MARK: Sending

    public func notify(_ method: String, _ params: JSONValue = .object([:])) {
        send(["jsonrpc": "2.0", "method": .string(method), "params": params])
    }

    public func request(_ method: String, _ params: JSONValue = .object([:]), timeout: TimeInterval? = nil) async throws -> JSONValue {
        let id: Int = try {
            lock.lock(); defer { lock.unlock() }
            if closed { throw JSONRPCError.connectionClosed }
            nextID += 1
            return nextID - 1
        }()
        return try await withCheckedThrowingContinuation { continuation in
            lock.lock()
            if closed { lock.unlock(); continuation.resume(throwing: JSONRPCError.connectionClosed); return }
            pending[id] = continuation
            lock.unlock()
            send(["jsonrpc": "2.0", "id": .number(Double(id)), "method": .string(method), "params": params])
            if let timeout {
                DispatchQueue.global().asyncAfter(deadline: .now() + timeout) { [weak self] in
                    self?.fail(id, JSONRPCError(code: JSONRPCError.internalError, message: "\(method) timed out."))
                }
            }
        }
    }

    private func send(_ message: [String: JSONValue]) {
        var data = Data(JSONValue.object(message).serialized().utf8)
        data.append(0x0A)
        write(data)
    }

    private func fail(_ id: Int, _ error: Error) {
        lock.lock()
        let continuation = pending.removeValue(forKey: id)
        lock.unlock()
        continuation?.resume(throwing: error)
    }

    // MARK: Receiving

    public func receive(_ data: Data) {
        lock.lock()
        buffer.append(data)
        var lines: [Data] = []
        while let newline = buffer.firstIndex(of: 0x0A) {
            lines.append(buffer.subdata(in: buffer.startIndex..<newline))
            buffer.removeSubrange(buffer.startIndex...newline)
        }
        if buffer.count > Self.maxLine { buffer.removeAll() }
        lock.unlock()
        for line in lines where !line.isEmpty { dispatch(line) }
    }

    private func dispatch(_ line: Data) {
        guard let message = JSONValue.parse(line), case .object = message else { return }
        if let method = message["method"]?.string {
            let params = message["params"] ?? .object([:])
            lock.lock()
            let requestHandler = requestHandler, notificationHandler = notificationHandler
            lock.unlock()
            if let id = message["id"], !id.isNull {
                Task { [weak self] in
                    guard let requestHandler else {
                        self?.send(["jsonrpc": "2.0", "id": id, "error": ["code": .number(Double(JSONRPCError.methodNotFound)), "message": .string("Method not found: \(method)")]])
                        return
                    }
                    do {
                        let result = try await requestHandler(method, params)
                        self?.send(["jsonrpc": "2.0", "id": id, "result": result])
                    } catch {
                        let code = (error as? JSONRPCError)?.code ?? JSONRPCError.internalError
                        self?.send(["jsonrpc": "2.0", "id": id, "error": ["code": .number(Double(code)), "message": .string(error.localizedDescription)]])
                    }
                }
            } else {
                notificationHandler?(method, params)
            }
        } else if let id = message["id"]?.int {
            lock.lock()
            let continuation = pending.removeValue(forKey: id)
            lock.unlock()
            if let error = message["error"] {
                continuation?.resume(throwing: JSONRPCError(code: error["code"]?.int ?? JSONRPCError.internalError, message: error["message"]?.string ?? "Unknown error"))
            } else {
                continuation?.resume(returning: message["result"] ?? .null)
            }
        }
    }

    /// Fails every request still waiting and refuses new ones.
    public func close() {
        lock.lock()
        closed = true
        let waiting = pending
        pending = [:]
        lock.unlock()
        for continuation in waiting.values { continuation.resume(throwing: JSONRPCError.connectionClosed) }
    }
}

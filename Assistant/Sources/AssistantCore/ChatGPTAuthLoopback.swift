#if os(macOS)
import AppKit
import CryptoKit
import Network

/// One short-lived listener per OAuth attempt. Only the local browser gets a
/// response and callback bytes never reach diagnostics.
@MainActor final class SIWCLoopback {
    private let request: SIWCTransaction
    private let listener: NWListener
    private var connections: [NWConnection] = []
    private let result = AsyncThrowingStream<SIWCTransaction.Grant, Error>.makeStream()
    private var redirect: String?
    private var closed = false

    init(request: SIWCTransaction) throws {
        self.request = request
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
    }

    func run() async throws -> SIWCTransaction.Grant {
        try Task.checkCancellation()
        let timeout = Task {
            try await Task.sleep(for: .seconds(300))
            result.continuation.finish(throwing: ChatGPTAuthError.expired)
        }
        defer {
            timeout.cancel()
            closed = true
            listener.cancel()
            connections.forEach { $0.cancel() }
            result.continuation.finish()
        }
        listener.stateUpdateHandler = { [weak self] state in
            Task { @MainActor in
                guard let self, !self.closed else { return }
                switch state {
                case .ready:
                    guard self.redirect == nil, let port = self.listener.port else { return }
                    let redirect = "http://127.0.0.1:\(port.rawValue)/auth/callback"
                    self.redirect = redirect
                    let challenge = Data(SHA256.hash(data: Data(self.request.verifier.utf8)))
                        .base64EncodedString().replacingOccurrences(of: "+", with: "-")
                        .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
                    let url = self.request.authorization(redirect: redirect, challenge: challenge)
                    if !NSWorkspace.shared.open(url) {
                        self.result.continuation.finish(throwing: ChatGPTAuthError.unavailable)
                    }
                case .failed, .waiting:
                    self.result.continuation.finish(throwing: ChatGPTAuthError.unavailable)
                default: break
                }
            }
        }
        listener.newConnectionHandler = { [weak self] connection in
            Task { @MainActor in
                guard let self, !self.closed, self.connections.count < 8 else {
                    connection.cancel()
                    return
                }
                self.connections.append(connection)
                connection.start(queue: .main)
                self.receive(connection, previous: Data())
            }
        }
        listener.start(queue: .main)
        for try await grant in result.stream {
            try Task.checkCancellation()
            return grant
        }
        throw CancellationError()
    }

    private func receive(_ connection: NWConnection, previous: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 8192) { [weak self] bytes, _, done, error in
            Task { @MainActor in
                guard let self, !self.closed else { connection.cancel(); return }
                let data = previous + (bytes ?? Data())
                guard error == nil, data.count <= 16384 else { self.close(connection); return }
                guard let end = data.range(of: Data("\r\n\r\n".utf8)) else {
                    if done { self.close(connection) }
                    else { self.receive(connection, previous: data) }
                    return
                }
                let lines = String(decoding: data[..<end.lowerBound], as: UTF8.self).components(separatedBy: "\r\n")
                let parts = lines[0].split(separator: " ")
                guard parts.count == 3, parts[0] == "GET",
                      let redirect = self.redirect, let port = self.listener.port,
                      lines.filter({ $0.lowercased().hasPrefix("host:") }).map({ $0.lowercased() })
                        == ["host: 127.0.0.1:\(port.rawValue)"] else { self.close(connection); return }
                do {
                    guard let grant = try self.request.callback(target: String(parts[1]), redirect: redirect)
                    else { self.close(connection); return }
                    self.respond(connection)
                    self.result.continuation.yield(grant)
                } catch {
                    self.respond(connection)
                    self.result.continuation.finish(throwing: error)
                }
                self.closed = true
            }
        }
    }

    private func close(_ connection: NWConnection) {
        connection.cancel()
        connections.removeAll { $0 === connection }
    }

    private func respond(_ connection: NWConnection) {
        connections.removeAll { $0 === connection }
        let message = "HTTP/1.1 200 OK\r\nCache-Control: no-store\r\nReferrer-Policy: no-referrer\r\nContent-Type: text/plain\r\nConnection: close\r\n\r\nReturn to the Skydive companion."
        connection.send(content: Data(message.utf8), completion: .contentProcessed { _ in connection.cancel() })
    }
}
#endif

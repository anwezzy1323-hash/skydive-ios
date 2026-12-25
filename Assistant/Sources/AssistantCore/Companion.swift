#if os(macOS)
import CryptoKit
import Foundation
import Network

/// Single-client, foreground Mac process. A fresh listener and secret are required
/// for every connection. No OAuth credentials cross this boundary.
@MainActor public final class Companion {
    private let inference = Inference()
    private var job: Task<Void, Never>?
    private var current: UUID?

    public init() {}

    public func serve(host: String, profile: Int?, add: Bool, renew: Bool, model: String?) async throws {
        guard PairingCode.local(host), let terminal = FileHandle(forWritingAtPath: "/dev/tty") else {
            throw ProviderError.pairing
        }
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: NWEndpoint.Host(host), port: .any)
        let listener = try NWListener(using: parameters)
        let secret = SymmetricKey(size: .bits256)
        let (connections, sink) = AsyncThrowingStream<NWConnection, Error>.makeStream()
        listener.stateUpdateHandler = { [weak listener] state in
            switch state {
            case .ready:
                guard let port = listener?.port else { sink.finish(throwing: ProviderError.pairing); return }
                let code = secret.withUnsafeBytes { Data($0).base64EncodedString() }
                let prompt = "Private pairing code (2 minutes, do not share): \(host):\(port.rawValue):\(code)\n"
                try? terminal.write(contentsOf: Data(prompt.utf8))
            case .failed, .waiting: sink.finish(throwing: ProviderError.pairing)
            default: break
            }
        }
        listener.newConnectionHandler = { connection in
            if case .terminated = sink.yield(connection) { connection.cancel() }
        }
        let deadline = Task {
            try await Task.sleep(for: .seconds(120))
            sink.finish(throwing: ProviderError.pairing)
        }
        defer {
            deadline.cancel()
            listener.cancel()
            sink.finish()
        }
        listener.start(queue: .main)
        for try await socket in connections {
            sink.finish()
            listener.cancel()
            deadline.cancel()
            let channel = PairedChannel(socket, secret: secret, server: true)
            defer {
                job?.cancel()
                channel.close()
            }
            let handshake = Task {
                try await Task.sleep(for: .seconds(10))
                channel.close()
            }
            defer { handshake.cancel() }
            var paired = false
            while true {
                let packet = try await channel.receive(Request.self)
                if !paired {
                    guard case .connect = packet.payload else { throw ProviderError.pairing }
                    paired = true
                    handshake.cancel()
                } else if case .connect = packet.payload { throw ProviderError.pairing }
                if case .cancel = packet.payload {
                    if packet.id == current { job?.cancel(); current = nil }
                    continue
                }
                guard current == nil else { throw ProviderError.invalid }
                current = packet.id
                job = Task {
                    defer { if current == packet.id { current = nil } }
                    let reply: Reply
                    do {
                        try Task.checkCancellation()
                        switch packet.payload {
                        case .connect:
                            reply = .connected(try await inference.connect(profile: profile, add: add, renew: renew, requested: model))
                        case .turn(let turn):
                            let actions = try await inference.run(turn) { delta in
                                if !Task.isCancelled {
                                    channel.send(Packet(id: packet.id, payload: Reply.delta(delta)))
                                }
                            }
                            reply = .completed(actions)
                        case .revoke:
                            try await inference.revoke()
                            reply = .revoked
                        case .cancel: return
                        }
                    } catch let error as ProviderError {
                        reply = .error(error)
                    } catch let error as ChatGPTAuthError {
                        print(error.localizedDescription)
                        reply = .error(error == .scope || error == .denied ? .denied : .auth)
                    } catch {
                        reply = .error(.unavailable)
                    }
                    guard !Task.isCancelled else { return }
                    channel.send(Packet(id: packet.id, payload: reply))
                }
            }
        }
    }
}
#endif

import Foundation

struct PairingCode {
    let host: String
    let port: UInt16
    let key: Data

    init(_ code: String) throws {
        let fields = code.trimmingCharacters(in: .whitespacesAndNewlines)
            .split(separator: ":", omittingEmptySubsequences: false).map(String.init)
        guard fields.count == 3, Self.local(fields[0]), let port = UInt16(fields[1]), port > 0,
              let key = Data(base64Encoded: fields[2]), key.count == 32 else { throw ProviderError.pairing }
        self.host = fields[0]
        self.port = port
        self.key = key
    }

    static func local(_ host: String) -> Bool {
        let octets = host.split(separator: ".").compactMap { UInt8($0) }
        guard octets.count == 4, octets.map(String.init).joined(separator: ".") == host else { return false }
        return host == "127.0.0.1" || octets[0] == 10 || octets.starts(with: [192, 168])
            || (octets[0] == 172 && (16...31).contains(octets[1]))
    }
}

enum Request: Codable, Sendable {
    case connect, turn(Turn), cancel, revoke
}

enum Reply: Codable, Sendable {
    case connected(String), delta(String), completed([CounterAction]), error(ProviderError), revoked
}

struct Packet<Payload: Codable & Sendable>: Codable, Sendable {
    let id: UUID
    let payload: Payload
}

#if canImport(Network)
import Network
import CryptoKit

/// The companion accepts exactly one TCP connection per randomly generated 256-bit
/// pairing key. Derive independent record keys and authenticate ordering in each direction.
@MainActor final class PairedChannel {
    private let connection: NWConnection
    private var outbound: Records
    private var inbound: Records

    struct Records {
        private let key: SymmetricKey
        private var index: UInt64 = 0

        init(_ secret: SymmetricKey, direction: String) {
            key = HKDF<SHA256>.deriveKey(inputKeyMaterial: secret, info: Data(direction.utf8), outputByteCount: 32)
        }

        private mutating func context() -> Data {
            defer { index += 1 }
            return Data("skydive-v1-\(index)".utf8)
        }

        mutating func seal(_ data: Data) throws -> Data {
            let aad = context()
            return try ChaChaPoly.seal(data, using: key, authenticating: aad).combined
        }

        mutating func open(_ data: Data) throws -> Data {
            let aad = context()
            return try ChaChaPoly.open(.init(combined: data), using: key, authenticating: aad)
        }
    }

    init(_ connection: NWConnection, secret: SymmetricKey, server: Bool) {
        self.connection = connection
        outbound = Records(secret, direction: server ? "reply" : "request")
        inbound = Records(secret, direction: server ? "request" : "reply")
        connection.start(queue: .main)
    }

    func close() { connection.cancel() }

    func send<T>(_ packet: Packet<T>) {
        do {
            let record = try outbound.seal(JSONEncoder().encode(packet))
            guard record.count <= 65535 else { throw ProviderError.invalid }
            let header = withUnsafeBytes(of: UInt16(record.count).bigEndian) { Data($0) }
            connection.send(content: header + record, completion: .contentProcessed { [connection] error in
                if error != nil { connection.cancel() }
            })
        } catch { close() }
    }

    private func read(_ count: Int) async throws -> Data {
        try await withCheckedThrowingContinuation { continuation in
            connection.receive(minimumIncompleteLength: count, maximumLength: count) { data, _, _, error in
                guard error == nil, let data, data.count == count else {
                    continuation.resume(throwing: ProviderError.pairing)
                    return
                }
                continuation.resume(returning: data)
            }
        }
    }

    func receive<T>(_ type: T.Type) async throws -> Packet<T> {
        let header = try await read(2)
        let length = Int(header[0]) * 256 + Int(header[1])
        guard length > 28 else { throw ProviderError.pairing }
        let record = try await read(length)
        return try JSONDecoder().decode(Packet<T>.self, from: inbound.open(record))
    }
}

@MainActor final class CompanionProvider: AssistantProvider {
    private var channel: PairedChannel?
    private var reader: Task<Void, Never>?
    private var timeout: Task<Void, Never>?
    private var current: UUID?
    private var pending: CheckedContinuation<Reply, Error>?
    private var emit: Emit?

    func connect(pairing: String) async throws -> String {
        let code = try PairingCode(pairing)
        guard let port = NWEndpoint.Port(rawValue: code.port) else { throw ProviderError.pairing }
        let tcp = NWConnection(host: NWEndpoint.Host(code.host), port: port, using: .tcp)
        let channel = PairedChannel(tcp, secret: SymmetricKey(data: code.key), server: false)
        self.channel = channel
        reader = Task { [weak self] in
            do {
                while !Task.isCancelled {
                    let packet = try await channel.receive(Reply.self)
                    guard let self, packet.id == current else { continue }
                    switch packet.payload {
                    case .delta(let text): emit?(text)
                    case .error(let error): finish(.failure(error))
                    default: finish(.success(packet.payload))
                    }
                }
            } catch { self?.close() }
        }
        guard case let .connected(label) = try await request(.connect) else { throw ProviderError.invalid }
        return label
    }

    private func request(_ value: Request, emit: Emit? = nil) async throws -> Reply {
        try Task.checkCancellation()
        guard let channel, pending == nil else { throw ProviderError.pairing }
        let id = UUID()
        self.current = id
        self.emit = emit
        timeout = Task { [weak self] in
            try? await Task.sleep(for: .seconds(300))
            if !Task.isCancelled, self?.current == id { self?.close() }
        }
        return try await withCheckedThrowingContinuation { continuation in
            pending = continuation
            channel.send(Packet(id: id, payload: value))
        }
    }

    private func finish(_ result: Result<Reply, Error>) {
        timeout?.cancel()
        current = nil
        emit = nil
        pending?.resume(with: result)
        pending = nil
    }

    func run(_ turn: Turn, emit: @escaping Emit) async throws -> [CounterAction] {
        guard case let .completed(actions) = try await request(.turn(turn), emit: emit) else {
            throw ProviderError.invalid
        }
        return actions
    }

    func cancel() {
        if let current { channel?.send(Packet(id: current, payload: Request.cancel)) }
        finish(.failure(CancellationError()))
    }

    func close() {
        channel?.close()
        channel = nil
        reader?.cancel()
        finish(.failure(ProviderError.pairing))
    }

    func revoke() async throws {
        guard case .revoked = try await request(.revoke) else { throw ProviderError.revoked }
    }
}
#endif

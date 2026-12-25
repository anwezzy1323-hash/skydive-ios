#if os(macOS)
import AppKit
import Darwin
import Foundation
import Network
import Security

private final class NoAuthRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

@MainActor final class SIWCMacService: SIWCService {
    private let http = URLSession(configuration: .ephemeral, delegate: NoAuthRedirects(), delegateQueue: nil)
    // Hold an advisory lock from the first Keychain read through the lifetime
    // of this companion. The empty lock file contains no credentials.
    private var lock: Int32 = -1
    deinit { if lock >= 0 { Darwin.close(lock) } }

    private func acquireLock() throws {
        guard lock < 0 else { return }
        let directory = try FileManager.default.url(
            for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true
        )
        let path = directory.appendingPathComponent("org.skydive.companion.siwc.lock").path
        let flags = O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW | O_EXLOCK | O_NONBLOCK
        lock = Darwin.open(path, flags, mode_t(0o600))
        guard lock >= 0 else {
            throw errno == EWOULDBLOCK ? ChatGPTAuthError.busy : ChatGPTAuthError.keychain
        }
    }

    private var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: "org.skydive.companion.siwc",
         kSecAttrAccount as String: "local-profiles",
         kSecAttrSynchronizable as String: false]
    }

    func read() throws -> SIWCStore? {
        try acquireLock()
        var attributes = query
        attributes[kSecReturnData as String] = true
        var item: CFTypeRef?
        let result = SecItemCopyMatching(attributes as CFDictionary, &item)
        if result == errSecItemNotFound { return nil }
        guard result == errSecSuccess, let data = item as? Data,
              let store = try? JSONDecoder().decode(SIWCStore.self, from: data),
              store.selected.map({ store.profiles.indices.contains($0) }) ?? true
        else { throw ChatGPTAuthError.keychain }
        return store
    }

    func save(_ store: SIWCStore) throws {
        try acquireLock()
        let update: [String: Any] = [
            kSecValueData as String: try JSONEncoder().encode(store),
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        ]
        var result = SecItemUpdate(query as CFDictionary, update as CFDictionary)
        if result == errSecItemNotFound {
            result = SecItemAdd(query.merging(update) { _, v in v } as CFDictionary, nil)
        }
        guard result == errSecSuccess else { throw ChatGPTAuthError.keychain }
    }

    func authorize(_ request: SIWCTransaction) async throws -> SIWCTransaction.Grant {
        try await SIWCLoopback(request: request).run()
    }

    private func send(_ url: URL, form: [String: String]? = nil) async throws -> (Int, Data) {
        var request = URLRequest(url: url, timeoutInterval: 15)
        request.httpShouldHandleCookies = false
        if let form {
            var components = URLComponents()
            components.queryItems = form.map { URLQueryItem(name: $0.key, value: $0.value) }
            request.httpBody = components.percentEncodedQuery?
                .replacingOccurrences(of: "+", with: "%2B").data(using: .utf8)
            request.httpMethod = "POST"
            request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        }
        do {
            let (data, response) = try await http.data(for: request)
            guard let response = response as? HTTPURLResponse else { throw ChatGPTAuthError.unavailable }
            return (response.statusCode, data)
        } catch {
            try Task.checkCancellation()
            throw ChatGPTAuthError.unavailable
        }
    }

    func exchange(_ form: [String: String]) async throws -> SIWCResponse {
        struct Failure: Decodable { let error: String }
        let endpoint = URL(string: SIWCTransaction.issuer + "/api/accounts/oauth/token")!
        let (status, data) = try await send(endpoint, form: form)
        if status == 400 || status == 401,
           let failure = try? JSONDecoder().decode(Failure.self, from: data),
           ["invalid_grant", "invalid_refresh_token", "token_expired", "refresh_token_expired",
            "refresh_token_invalidated", "refresh_token_reused"].contains(failure.error) {
            throw ChatGPTAuthError.expired
        }
        guard status == 200, let response = try? JSONDecoder().decode(SIWCResponse.self, from: data)
        else { throw ChatGPTAuthError.unavailable }
        return response
    }

    func revoke(client: String, refresh: String) async -> Bool {
        struct Discovery: Decodable { let issuer: String; let revocation_endpoint: URL }
        let discovery = URL(string: SIWCTransaction.issuer + "/.well-known/openid-configuration")!
        for attempt in 0...1 {
            if attempt > 0 { try? await Task.sleep(for: .seconds(1)) }
            do {
                let (status, data) = try await send(discovery)
                if status >= 500 { continue }
                guard status == 200 else { return false }
                let doc = try JSONDecoder().decode(Discovery.self, from: data)
                let endpoint = doc.revocation_endpoint
                guard doc.issuer == SIWCTransaction.issuer, endpoint.scheme == "https",
                      endpoint.host == "auth.openai.com", endpoint.port == nil,
                      endpoint.user == nil, endpoint.password == nil else { return false }
                let (result, _) = try await send(endpoint, form: [
                    "token": refresh, "token_type_hint": "refresh_token", "client_id": client
                ])
                if result < 500 { return result == 200 }
            } catch { if Task.isCancelled { return false } }
        }
        return false
    }

    func verifiedIdentity(_ token: String) async throws -> SIWCIdentity {
        struct Header: Decodable { let alg, kid: String }
        struct JWK: Decodable {
            let kty: String
            let alg, use, kid, n, e: String?
            let key_ops: [String]?
        }
        struct JWKS: Decodable { let keys: [JWK] }
        let parts = token.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3, token.utf8.count <= 65536,
              let headerData = Data(base64URL: String(parts[0])),
              let header = try? JSONDecoder().decode(Header.self, from: headerData),
              header.alg == "RS256", !header.kid.isEmpty,
              let signature = Data(base64URL: String(parts[2])) else { throw ChatGPTAuthError.identity }

        let (status, data) = try await send(URL(string: SIWCTransaction.issuer + "/.well-known/jwks.json")!)
        guard status == 200, let jwks = try? JSONDecoder().decode(JWKS.self, from: data)
        else { throw ChatGPTAuthError.unavailable }
        let matches = jwks.keys.filter { $0.kid == header.kid }
        guard matches.count == 1, let key = matches.first, key.kty == "RSA",
              key.alg == nil || key.alg == "RS256", key.use == nil || key.use == "sig",
              key.key_ops?.contains("verify") != false,
              let n = Data(base64URL: key.n ?? ""), n.count >= 256, n.first != 0,
              let e = Data(base64URL: key.e ?? ""), !e.isEmpty else { throw ChatGPTAuthError.identity }

        // SecKey imports RSA public keys as a PKCS#1 sequence of positive integers.
        let attributes = [kSecAttrKeyType as String: kSecAttrKeyTypeRSA, kSecAttrKeyClass as String: kSecAttrKeyClassPublic]
        let der = Data.der(0x30, Data.der(0x02, n) + Data.der(0x02, e))
        let message = Data(parts.prefix(2).joined(separator: ".").utf8)
        guard let publicKey = SecKeyCreateWithData(der as CFData, attributes as CFDictionary, nil),
              SecKeyVerifySignature(publicKey, .rsaSignatureMessagePKCS1v15SHA256,
                                    message as CFData, signature as CFData, nil),
              let payload = Data(base64URL: String(parts[1])),
              let identity = try? JSONDecoder().decode(SIWCIdentity.self, from: payload)
        else { throw ChatGPTAuthError.identity }
        return identity
    }
}

private extension Data {
    init?(base64URL: String) {
        var input = base64URL.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while input.utf8.count % 4 != 0 { input += "=" }
        self.init(base64Encoded: input)
    }

    static func der(_ tag: UInt8, _ bytes: Data) -> Data {
        let value = tag == 0x02 && (bytes.first ?? 0) >= 128 ? Data([0]) + bytes : bytes
        var prefix = Data([tag])
        if value.count < 128 { prefix.append(UInt8(value.count)) }
        else {
            let length = Swift.withUnsafeBytes(of: value.count.bigEndian) { Data($0.drop(while: { $0 == 0 })) }
            prefix.append(0x80 | UInt8(length.count))
            prefix.append(length)
        }
        return prefix + value
    }
}
#endif

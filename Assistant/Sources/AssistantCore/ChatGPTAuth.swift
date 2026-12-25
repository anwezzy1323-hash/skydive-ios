import Foundation

// SIWC open-source clients register on the local host. Never import a Glide,
// Codex, or browser session. Only the companion's inference client gets a token.
public enum ChatGPTAuthError: LocalizedError, Equatable {
    case denied, scope, callback, identity, unavailable, expired, keychain, busy

    public var errorDescription: String? {
        switch self {
        case .denied: "ChatGPT sign-in was declined."
        case .scope: "ChatGPT plan access disabled. Sign in again to grant plan usage."
        case .callback: "Invalid or incomplete ChatGPT authorization callback."
        case .identity: "Could not verify the ChatGPT identity for this registration."
        case .unavailable: "ChatGPT authorization unavailable. Try again later."
        case .expired: "ChatGPT session expired. Sign in again."
        case .keychain: "Could not access the companion Keychain. Check that it is unlocked."
        case .busy: "Another ChatGPT account operation is in progress."
        }
    }
}

struct SIWCTransaction {
    static let issuer = "https://auth.openai.com"
    static let resource = "https://api.openai.com/v1"
    static let initial = "dynamic_agent_client"
    let host: String
    let client: String?
    let state = UUID().uuidString
    let nonce = UUID().uuidString
    let verifier = UUID().uuidString + UUID().uuidString
    let consent: Bool

    func authorization(redirect: String, challenge: String) -> URL {
        var url = URLComponents(string: Self.issuer + "/api/accounts/authorize")!
        var values = [
            "client_id": client ?? Self.initial, "ext_agent_host_id": host,
            "response_type": "code", "redirect_uri": redirect,
            "scope": "openid profile email offline_access resource.invoke chatgpt.tokens.use.direct",
            "resource": Self.resource, "state": state, "nonce": nonce,
            "code_challenge_method": "S256", "code_challenge": challenge
        ]
        if client == nil { values["agent_name_hint"] = "Skydive" }
        if consent { values["prompt"] = "consent" }
        url.queryItems = values.map { URLQueryItem(name: $0.key, value: $0.value) }
        return url.url!
    }

    struct Grant {
        let client: String
        let form: [String: String]
    }

    // Return nil for unrelated requests (including callbacks from other attempts).
    func callback(target: String, redirect: String) throws -> Grant? {
        guard let url = URLComponents(string: target),
              url.scheme == nil, url.host == nil, url.fragment == nil,
              url.percentEncodedPath == "/auth/callback", let items = url.queryItems else { return nil }
        let fields = Dictionary(grouping: items, by: \.name)
        guard fields["state"]?.count == 1, fields["state"]?.first?.value == state else { return nil }
        guard fields["error"] == nil else { throw ChatGPTAuthError.denied }
        guard fields["code"]?.count == 1, let code = fields["code"]?.first?.value, !code.isEmpty,
              (fields["client_id"]?.count ?? 0) <= 1 else { throw ChatGPTAuthError.callback }
        let returned = fields["client_id"]?.first?.value
        guard fields["client_id"] == nil || returned != nil,
              let issued = returned ?? client, issued != Self.initial, !issued.isEmpty,
              client == nil || client == issued else { throw ChatGPTAuthError.callback }
        return Grant(client: issued, form: [
            "grant_type": "authorization_code", "client_id": issued,
            "code": code, "code_verifier": verifier, "redirect_uri": redirect,
            "resource": Self.resource
        ])
    }
}

struct SIWCIdentity: Decodable {
    let iss, sub, nonce: String
    let aud: [String]
    let exp, iat: Double
    let azp: String?

    enum Keys: CodingKey { case iss, sub, nonce, aud, exp, iat, azp }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        iss = try c.decode(String.self, forKey: .iss)
        sub = try c.decode(String.self, forKey: .sub)
        nonce = try c.decode(String.self, forKey: .nonce)
        exp = try c.decode(Double.self, forKey: .exp)
        iat = try c.decode(Double.self, forKey: .iat)
        azp = try c.decodeIfPresent(String.self, forKey: .azp)
        if let single = try? c.decode(String.self, forKey: .aud) { aud = [single] }
        else { aud = try c.decode([String].self, forKey: .aud) }
    }

    func verify(client: String, expectedNonce: String, now: Date = Date()) throws -> String {
        guard iss == SIWCTransaction.issuer, aud.contains(client), nonce == expectedNonce,
              (aud.count == 1 && azp == nil) || azp == client,
              !sub.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              exp > now.timeIntervalSince1970, iat <= now.timeIntervalSince1970 + 5,
              iat < exp else { throw ChatGPTAuthError.identity }
        return sub
    }
}

struct SIWCResponse: Decodable {
    let access_token, token_type: String
    let scope, refresh_token, id_token: String?
    let expires_in: Double

    func credentials() throws -> SIWCCredentials {
        guard token_type.lowercased() == "bearer", !access_token.isEmpty, expires_in > 0 else {
            throw ChatGPTAuthError.unavailable
        }
        return SIWCCredentials(access: access_token, refresh: refresh_token,
                              expires: Date().addingTimeInterval(expires_in),
                              scopes: Set((scope ?? "").split(separator: " ").map(String.init)))
    }
}

struct SIWCCredentials: Codable {
    let access: String
    let refresh: String?
    let expires: Date
    let scopes: Set<String>
    var enabled: Bool { scopes.isSuperset(of: ["resource.invoke", "chatgpt.tokens.use.direct"]) }
}

struct SIWCStore: Codable {
    struct Profile: Codable {
        let client: String
        var subject: String?
        var credentials: SIWCCredentials?
    }
    var host = "urn:uuid:" + UUID().uuidString.lowercased()
    var profiles = [Profile]()
    var selected: Int?
}

@MainActor protocol SIWCService {
    func read() throws -> SIWCStore?
    func save(_ store: SIWCStore) throws
    func authorize(_ request: SIWCTransaction) async throws -> SIWCTransaction.Grant
    func exchange(_ form: [String: String]) async throws -> SIWCResponse
    func verifiedIdentity(_ token: String) async throws -> SIWCIdentity
    func revoke(client: String, refresh: String) async -> Bool
}

@MainActor public final class ChatGPTAuth {
    private let service: any SIWCService
    private var busy = false
    init(service: any SIWCService) { self.service = service }

    #if os(macOS)
    public convenience init() { self.init(service: SIWCMacService()) }
    #endif

    private func label(_ index: Int) -> String { "ChatGPT \(index + 1)" }
    public var profiles: [String] {
        guard let store = try? service.read() else { return [] }
        return store.profiles.indices.map { label($0) }
    }
    public var accountLabel: String? {
        guard let store = try? service.read(), let i = store.selected,
              store.profiles[i].credentials?.enabled == true else { return nil }
        return label(i)
    }

    public func signIn(profile: Int? = nil, newAccount: Bool = false) async throws {
        guard !busy else { throw ChatGPTAuthError.busy }
        busy = true
        defer { busy = false }
        var store = try service.read() ?? SIWCStore()
        try service.save(store) // Persist the host before opening the browser.
        let index = newAccount ? nil : profile ?? store.selected ?? store.profiles.indices.first
        if let index, !store.profiles.indices.contains(index) { throw ChatGPTAuthError.callback }
        let existing = index.map { store.profiles[$0] }
        let request = SIWCTransaction(host: store.host, client: existing?.client,
                                      consent: existing?.credentials?.enabled == false)
        let grant = try await service.authorize(request)
        let i: Int
        if let index { i = index }
        else {
            guard !store.profiles.contains(where: { $0.client == grant.client }) else {
                throw ChatGPTAuthError.callback
            }
            i = store.profiles.count
            store.profiles.append(.init(client: grant.client))
            try service.save(store) // Registration survives even an expired first code.
        }
        let response = try await service.exchange(grant.form)
        guard let token = response.id_token else { throw ChatGPTAuthError.identity }
        let identity = try await service.verifiedIdentity(token)
        let subject = try identity.verify(client: grant.client, expectedNonce: request.nonce)
        guard existing?.subject == nil || existing?.subject == subject else { throw ChatGPTAuthError.identity }
        let credentials = try response.credentials()
        try Task.checkCancellation()
        store.profiles[i].subject = subject
        store.profiles[i].credentials = credentials
        store.selected = i
        try service.save(store)
        guard credentials.enabled else { throw ChatGPTAuthError.scope }
    }

    public func accessToken() async throws -> String {
        guard !busy else { throw ChatGPTAuthError.busy }
        guard var store = try service.read(), let i = store.selected,
              let old = store.profiles[i].credentials else { throw ChatGPTAuthError.expired }
        guard old.enabled else { throw ChatGPTAuthError.scope }
        try Task.checkCancellation()
        if old.expires.timeIntervalSinceNow > 60 { return old.access }
        busy = true
        defer { busy = false }
        do {
            guard let refresh = old.refresh, !refresh.isEmpty else { throw ChatGPTAuthError.expired }
            let response = try await service.exchange([
                "client_id": store.profiles[i].client, "grant_type": "refresh_token",
                "refresh_token": refresh, "resource": SIWCTransaction.resource
            ])
            let next = try response.credentials()
            store.profiles[i].credentials = next
            try service.save(store)
            guard next.enabled else { throw ChatGPTAuthError.scope }
            try Task.checkCancellation()
            return next.access
        } catch ChatGPTAuthError.expired {
            store.profiles[i].credentials = nil
            try service.save(store)
            throw ChatGPTAuthError.expired
        }
    }

    /// False means local deletion succeeded but remote revocation wasn't confirmed.
    @discardableResult public func signOut() async throws -> Bool {
        guard !busy else { throw ChatGPTAuthError.busy }
        busy = true
        defer { busy = false }
        guard var store = try service.read(), let i = store.selected else { return true }
        let account = store.profiles[i]
        var confirmed = account.credentials == nil
        if let refresh = account.credentials?.refresh {
            confirmed = await service.revoke(client: account.client, refresh: refresh)
        }
        store.profiles[i].credentials = nil
        try service.save(store)
        return confirmed
    }
}

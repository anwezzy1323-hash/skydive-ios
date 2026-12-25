import Foundation
import XCTest
@testable import AssistantCore

private let redirect = "http://127.0.0.1:40123/auth/callback"

@MainActor private final class FakeSIWC: SIWCService {
    var store: SIWCStore?
    var request: SIWCTransaction?
    var lastGrant = [String: String]()
    var scopes = "resource.invoke chatgpt.tokens.use.direct"
    var subject = "account"
    var failure: ChatGPTAuthError?
    var revoked: String?
    var lifetime = 3600.0
    var wrongNonce = false

    func read() throws -> SIWCStore? { store }
    func save(_ store: SIWCStore) throws { self.store = store }

    func authorize(_ request: SIWCTransaction) async throws -> SIWCTransaction.Grant {
        self.request = request
        let client = request.client ?? "new-\(store?.profiles.count ?? 0)"
        let target = "/auth/callback?state=\(request.state)&code=test&client_id=\(client)"
        return try XCTUnwrap(request.callback(target: target, redirect: redirect))
    }

    func exchange(_ form: [String: String]) async throws -> SIWCResponse {
        lastGrant = form
        if let failure { throw failure }
        let refresh = form["grant_type"] == "refresh_token"
        return SIWCResponse(access_token: refresh ? "second" : "first", token_type: "Bearer",
                            scope: scopes, refresh_token: refresh ? "rotated" : "original",
                            id_token: "test", expires_in: lifetime)
    }

    func verifiedIdentity(_ token: String) async throws -> SIWCIdentity {
        let fields: [String: Any] = [
            "sub": subject, "nonce": wrongNonce ? "other" : request!.nonce,
            "iss": SIWCTransaction.issuer, "aud": lastGrant["client_id"]!,
            "iat": Date().timeIntervalSince1970, "exp": Date().timeIntervalSince1970 + 120
        ]
        return try JSONDecoder().decode(SIWCIdentity.self, from: JSONSerialization.data(withJSONObject: fields))
    }

    func revoke(client: String, refresh: String) async -> Bool {
        revoked = refresh
        return false
    }
}

final class AuthTests: XCTestCase {
    func testCallbackRequiresStateCodeAndRegistration() throws {
        let attempt = SIWCTransaction(host: "host", client: nil, consent: false)
        let callback = "/auth/callback?state=\(attempt.state)"
        XCTAssertNil(try attempt.callback(target: "/auth/callback?state=bad", redirect: redirect))
        XCTAssertNil(try attempt.callback(target: callback + "&state=bad", redirect: redirect))
        for suffix in ["&code=abc", "&code=x&client_id=dynamic_agent_client", "&client_id=c",
                       "&code=x&code=y&client_id=c", "&error=access_denied&code=x&client_id=c"] {
            XCTAssertThrowsError(try attempt.callback(target: callback + suffix, redirect: redirect))
        }
        let grant = try XCTUnwrap(attempt.callback(target: callback + "&code=abc&client_id=issued", redirect: redirect))
        XCTAssertEqual(grant.form["client_id"], "issued")
        XCTAssertEqual(grant.form["code_verifier"], attempt.verifier)
        XCTAssertEqual(grant.form["redirect_uri"], redirect)
        XCTAssertEqual(grant.form["resource"], "https://api.openai.com/v1")
    }

    func testReauthorizationRejectsSubstitutedClientAndUsesFreshVerifier() throws {
        let first = SIWCTransaction(host: "host", client: nil, consent: false)
        let next = SIWCTransaction(host: "host", client: "issued", consent: true)
        XCTAssertNotEqual(first.verifier, next.verifier)
        XCTAssertNotEqual(first.nonce, next.nonce)
        XCTAssertNotEqual(first.state, next.state)
        let start = next.authorization(redirect: redirect, challenge: "challenge").absoluteString
        XCTAssertFalse(start.contains("agent_name_hint"))
        XCTAssertTrue(start.contains("prompt=consent"))
        XCTAssertTrue(start.contains("code_challenge_method=S256"))
        let callback = "/auth/callback?state=\(next.state)&code=abc"
        XCTAssertThrowsError(try next.callback(target: callback + "&client_id=other", redirect: redirect))
        XCTAssertEqual(try next.callback(target: callback, redirect: redirect)?.client, "issued")
    }

    @MainActor func testIdentityAloneCannotAuthorizeInference() async throws {
        for scope in ["", "openid profile email", "resource.invoke chatgpt.tokens.use.direct.fake",
                      "chatgpt.tokens.use.direct"] {
            let service = FakeSIWC()
            service.scopes = scope
            let auth = ChatGPTAuth(service: service)
            do { try await auth.signIn(); XCTFail() } catch ChatGPTAuthError.scope {}
            XCTAssertNil(auth.accountLabel)
            do { _ = try await auth.accessToken(); XCTFail() } catch ChatGPTAuthError.scope {}
            service.scopes = "resource.invoke chatgpt.tokens.use.direct"
            try await auth.signIn()
            XCTAssertTrue(service.request?.consent == true)
            XCTAssertEqual(auth.accountLabel, "ChatGPT 1")
        }
    }

    @MainActor func testFailedExchangeRetainsRegistrationAndBadIdentityCannotReplaceAccount() async throws {
        let service = FakeSIWC()
        let auth = ChatGPTAuth(service: service)
        service.failure = .expired
        do { try await auth.signIn(); XCTFail() } catch ChatGPTAuthError.expired {}
        let host = service.request?.host
        XCTAssertEqual(service.store?.profiles.first?.client, "new-0")
        service.failure = nil
        service.wrongNonce = true
        do { try await auth.signIn(); XCTFail() } catch ChatGPTAuthError.identity {}
        XCTAssertNil(auth.accountLabel)
        service.wrongNonce = false
        try await auth.signIn()
        XCTAssertEqual(service.request?.host, host)
        XCTAssertEqual(service.request?.client, "new-0")
        service.subject = "different"
        do { try await auth.signIn(); XCTFail() } catch ChatGPTAuthError.identity {}
        XCTAssertEqual(service.store?.profiles.first?.subject, "account")
        try await auth.signIn(newAccount: true)
        XCTAssertEqual(auth.accountLabel, "ChatGPT 2")
        XCTAssertEqual(auth.profiles.count, 2)
        XCTAssertEqual(service.request?.host, host)
    }

    @MainActor func testRefreshRotatesTokenAndUnconfirmedRevocationStillClearsSecrets() async throws {
        let service = FakeSIWC()
        let auth = ChatGPTAuth(service: service)
        service.lifetime = 20
        try await auth.signIn()
        let token = try await auth.accessToken()
        XCTAssertEqual(token, "second")
        XCTAssertEqual(service.lastGrant["refresh_token"], "original")
        XCTAssertNil(service.lastGrant["scope"])
        let confirmed = try await auth.signOut()
        XCTAssertFalse(confirmed)
        XCTAssertEqual(service.revoked, "rotated")
        XCTAssertNil(service.store?.profiles.first?.credentials)
        XCTAssertEqual(service.store?.profiles.first?.client, "new-0")
        do { _ = try await auth.accessToken(); XCTFail() } catch ChatGPTAuthError.expired {}
    }

    @MainActor func testNewAndRestoredSessionReturnGrantedBearerBeforeExpiry() async throws {
        let service = FakeSIWC()
        let auth = ChatGPTAuth(service: service)
        try await auth.signIn()
        let token = try await auth.accessToken()
        XCTAssertEqual(token, "first")
        let restored = ChatGPTAuth(service: service)
        let same = try await restored.accessToken()
        XCTAssertEqual(same, token)
        XCTAssertEqual(service.lastGrant["grant_type"], "authorization_code")
    }

    @MainActor func testRefreshScopeLossStopsExistingSession() async throws {
        let service = FakeSIWC()
        let auth = ChatGPTAuth(service: service)
        service.lifetime = 20
        try await auth.signIn()
        service.scopes = "openid profile email"
        do { _ = try await auth.accessToken(); XCTFail() } catch ChatGPTAuthError.scope {}
        XCTAssertNil(auth.accountLabel)
        XCTAssertEqual(service.store?.profiles.first?.credentials?.refresh, "rotated")
        do { _ = try await auth.accessToken(); XCTFail() } catch ChatGPTAuthError.scope {}
    }

    func testIdentityBindsIssuerAudienceLifetimeAndNonce() throws {
        let now = Date(timeIntervalSince1970: 2000)
        let valid: [String: Any] = [
            "iss": SIWCTransaction.issuer, "sub": "first", "aud": ["issued"], "iat": 1900,
            "exp": 3000, "nonce": "random"
        ]
        func subject(_ changes: [String: Any]) throws -> String {
            let fields = valid.merging(changes) { _, new in new }
            let data = try JSONSerialization.data(withJSONObject: fields)
            return try JSONDecoder().decode(SIWCIdentity.self, from: data)
                .verify(client: "issued", expectedNonce: "random", now: now)
        }
        XCTAssertEqual(try subject([:]), "first")
        XCTAssertThrowsError(try subject(["iss": "https://auth.openai.com.example.org"]))
        XCTAssertThrowsError(try subject(["exp": 1999]))
        XCTAssertThrowsError(try subject(["iat": 2500]))
        XCTAssertThrowsError(try subject(["nonce": "old"]))
        XCTAssertThrowsError(try subject(["aud": "other"]))
        XCTAssertThrowsError(try subject(["aud": ["issued", "also"], "azp": "also"]))
        XCTAssertThrowsError(try subject(["sub": " "]))
    }

    @MainActor func testRefreshFailuresPreserveOnlyRecoverableCredentials() async throws {
        let service = FakeSIWC()
        let auth = ChatGPTAuth(service: service)
        service.lifetime = 20
        try await auth.signIn()
        service.failure = .unavailable
        do { _ = try await auth.accessToken(); XCTFail() } catch ChatGPTAuthError.unavailable {}
        XCTAssertNotNil(auth.accountLabel)
        service.failure = .expired
        do { _ = try await auth.accessToken(); XCTFail() } catch ChatGPTAuthError.expired {}
        XCTAssertNil(service.store?.profiles.first?.credentials)
    }
}

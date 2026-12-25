import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Testing
@testable import AssistantCore

/// Exercise the same sign-in, probe, parser, session and executor as a paired
/// turn. Substitute only browser/Keychain, network, and the Apple socket.
@MainActor private final class FixtureTransport: ResponsesTransport {
    var requests: [URLRequest] = []
    var truncateProbe = false

    func catalog(_ request: URLRequest) async throws -> Data {
        requests.append(request)
        return Data(#"{"models":[{"slug":"fixture","visibility":"list"}]}"#.utf8)
    }

    func stream(_ request: URLRequest, consume: @MainActor (String) throws -> Bool) async throws {
        requests.append(request)
        _ = try consume(#"data: {"type":"response.output_text.delta","delta":"Ready"}"#)
        if requests.count == 2 {
            if truncateProbe { return }
            _ = try consume(#"data: {"type":"response.completed","response":{"status":"completed","output":[]}}"#)
        } else {
            _ = try consume(#"data: {"type":"response.completed","response":{"status":"completed","output":[{"type":"function_call","namespace":"counter","name":"change","status":"completed","arguments":"{\"action\":\"increment\"}"}]}}"#)
        }
    }
}

@MainActor private final class InProcessProvider: AssistantProvider {
    let inference: Inference
    init(_ inference: Inference) { self.inference = inference }
    func connect(pairing: String) async throws -> String {
        try await inference.connect(profile: nil, add: false, renew: false)
    }
    func run(_ turn: Turn, emit: @escaping Emit) async throws -> [CounterAction] {
        try await inference.run(turn, emit: emit)
    }
    func revoke() async throws { try await inference.revoke() }
    func cancel() {}
    func close() {}
}

@MainActor struct IntegrationTests {
    @Test func simulatedSignInThroughToolResult() async throws {
        let http = FixtureTransport()
        let inference = Inference(auth: ChatGPTAuth(service: FakeSIWC()), http: http)
        let info = ProviderInfo(id: "fixture", name: "Fixture", unavailableReason: nil,
                                capabilities: [.counterActions, .counterObservation, .streamingText])
        let session = AssistantSession(registry: [Registration(info: info) { InProcessProvider(inference) }])
        session.connect()
        while session.phase == .connecting { await Task.yield() }
        try #require(session.connected)
        #expect(session.status.contains("plan verified"))
        #expect(session.response.isEmpty)
        session.submit("increment", shareCounter: true)
        while session.phase == .thinking { await Task.yield() }
        #expect(session.phase == .ready)
        #expect(session.count == 1)
        #expect(session.result == "The simulated count is 1.")
        #expect(http.requests.map { $0.url?.absoluteString } == [
            "https://api.openai.com/v1/models", "https://api.openai.com/v1/responses",
            "https://api.openai.com/v1/responses"
        ])
        #expect(http.requests.allSatisfy { $0.value(forHTTPHeaderField: "Authorization") == "Bearer first" })
    }

    @Test func loginAndTextDeltaCannotEnableAnIncompleteConnection() async throws {
        let http = FixtureTransport()
        http.truncateProbe = true
        let inference = Inference(auth: ChatGPTAuth(service: FakeSIWC()), http: http)
        do {
            _ = try await inference.connect(profile: nil, add: false, renew: false)
            Issue.record("Incomplete probe accepted")
        } catch ProviderError.invalid {}
        do {
            _ = try await inference.run(Turn(text: "increment", count: 0)) { _ in }
            Issue.record("Turn accepted before verification")
        } catch ProviderError.invalid {}
        #expect(http.requests.count == 2)
    }
}

import Testing
@testable import AssistantCore

@MainActor
struct SessionTests {
    private let session = AssistantSession()

    private func eventually(_ predicate: () -> Bool,
                            sourceLocation: SourceLocation = #_sourceLocation) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while !predicate() && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(predicate(), sourceLocation: sourceLocation)
    }

    private func connect() async throws {
        session.connect()
        try await eventually { session.phase == .ready }
    }

    @Test func interruptAfterFirstQueuedActionKeepsCompletedEffectOnly() async throws {
        try await connect()
        session.submit("increment three times", shareCounter: true)
        try await eventually { session.count == 1 }
        session.interrupt()
        #expect(session.phase == .ready)
        // Run another full turn so late work from the old queue has time to arrive.
        session.submit("increment three times", shareCounter: true)
        try await eventually { session.phase == .ready }
        #expect(session.count == 4)
    }

    @Test func textStreamsBeforeTheOfflineResult() async throws {
        try await connect()
        session.submit("what is the count", shareCounter: true)
        try await eventually { !session.response.isEmpty }
        let partial = session.response
        #expect(session.phase == .thinking)
        #expect(session.result.isEmpty)
        try await eventually { session.phase == .ready }
        #expect(session.result.hasPrefix(partial))
        #expect(session.result.count > partial.count)
        #expect(session.result.contains("0"))
    }

    @Test(arguments: ["claude", "gemini"])
    func unavailableProvidersNeverConnectOrFallback(_ name: String) async throws {
        try await connect()
        session.select(name)
        #expect(session.selected.id == name)
        #expect(session.selected.unavailableReason != nil)
        session.connect()
        #expect(session.phase == .idle)
        #expect(!session.connected)
    }

    @Test func providerSwitchRevokesPendingConfirmation() async throws {
        try await connect()
        session.submit("increment", shareCounter: true)
        try await eventually { session.phase == .ready }
        #expect(session.count == 1)
        session.submit("reset", shareCounter: true)
        try await eventually { session.phase == .confirming }
        session.select("claude")
        session.confirm()
        #expect(session.phase == .idle)
        #expect(session.count == 1)
    }

    @Test func resetWaitsForLocalConsent() async throws {
        try await connect()
        session.submit("increment", shareCounter: true)
        try await eventually { session.phase == .ready }
        session.submit("reset", shareCounter: true)
        try await eventually { session.phase == .confirming }
        #expect(session.count == 1)
        session.confirm()
        try await eventually { session.phase == .ready }
        #expect(session.count == 0)
    }

    @Test func noApprovalMeansTextOnlyEvenAfterApprovedTurn() async throws {
        try await connect()
        session.submit("increment", shareCounter: true)
        try await eventually { session.phase == .ready }
        #expect(session.count == 1)
        session.submit("increment three times", shareCounter: false)
        try await eventually { session.phase == .ready }
        #expect(session.count == 1)
    }

    @Test func pauseDropsPendingWorkAndIgnoresNewInputUntilResume() async throws {
        try await connect()
        session.submit("increment three times", shareCounter: true)
        session.pause()
        session.submit("increment", shareCounter: true)
        #expect(session.phase == .paused)
        session.resume()
        try await eventually { session.phase == .ready }
        session.submit("increment", shareCounter: true)
        try await eventually { session.phase == .ready }
        #expect(session.count == 1)
    }
}

/// A deliberately misbehaving adapter. The session must enforce its own
/// observation and cancellation checks, even when an adapter ignores them.
@MainActor private final class UntrustedProvider: AssistantProvider {
    var received: Turn?
    var waitForCancel = false
    var finished = false
    var actions: [CounterAction] = [.increment]

    var registration: Registration {
        Registration(info: .init(id: "offline", name: "Fixture", unavailableReason: nil,
                                 capabilities: [.streamingText, .counterObservation, .counterActions])) { self }
    }

    func connect(pairing: String) async throws -> String { "Fixture" }
    func run(_ turn: Turn, emit: @escaping Emit) async throws -> [CounterAction] {
        received = turn
        if waitForCancel { try? await Task.sleep(for: .seconds(10)) }
        emit("untrusted output")
        finished = true
        return actions
    }
    func cancel() {}
    func close() {}
    func revoke() async throws {}
}

extension SessionTests {
    @Test func unapprovedCounterIsOmittedAndReturnedActionIgnored() async throws {
        let provider = UntrustedProvider()
        let client = AssistantSession(registry: [provider.registration])
        client.connect()
        try await eventually { client.phase == .ready }
        client.submit("increment", shareCounter: false)
        try await eventually { provider.finished && client.phase == .ready }
        let sent = try #require(provider.received)
        #expect(sent.text == "increment")
        #expect(sent.count == nil)
        #expect(client.count == 0)
    }

    @Test func lateResultsAfterStopCannotSpeakOrAct() async throws {
        let provider = UntrustedProvider()
        provider.waitForCancel = true
        let client = AssistantSession(registry: [provider.registration])
        client.connect()
        try await eventually { client.phase == .ready }
        client.submit("increment", shareCounter: true)
        try await eventually { provider.received != nil }
        client.stop()
        try await eventually { provider.finished }
        #expect(client.phase == .idle)
        #expect(client.count == 0)
        #expect(client.response.isEmpty)
        #expect(client.result.isEmpty)
    }

    @Test(arguments: [[CounterAction.increment, .reset], Array(repeating: .increment, count: 4)])
    func rejectInvalidQueueBeforeFirstEffect(_ actions: [CounterAction]) async throws {
        let provider = UntrustedProvider()
        provider.actions = actions
        let client = AssistantSession(registry: [provider.registration])
        client.connect()
        try await eventually { client.phase == .ready }
        client.submit("increment", shareCounter: true)
        try await eventually { provider.finished && client.phase == .ready }
        #expect(client.count == 0)
    }

    @Test func synchronousPausePreventsSubmittingQueuedTranscript() async throws {
        let provider = UntrustedProvider()
        let client = AssistantSession(registry: [provider.registration])
        client.connect()
        try await eventually { client.phase == .ready }
        client.submit("cancel this", shareCounter: true)
        client.pause()
        try await Task.sleep(for: .milliseconds(100))
        #expect(provider.received == nil)
    }
}

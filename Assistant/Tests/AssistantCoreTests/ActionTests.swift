import Foundation
import Testing
@testable import AssistantCore

@MainActor
struct ActionTests {
    let executor = ActionExecutor()
    let turn = UUID()

    @Test func onlyAllowListedActionsDecode() throws {
        let decoder = JSONDecoder()
        for value in [#""shell""#, #""increment; reset""#, #""computer.text""#,
                      #"{"action":"reset","confirmed":true}"#, #"["increment"]"#] {
            #expect(throws: DecodingError.self) {
                try decoder.decode(CounterAction.self, from: Data(value.utf8))
            }
        }
        let action = try decoder.decode(CounterAction.self, from: Data(#""increment""#.utf8))
        #expect(action == .increment)
    }

    @Test func denialRevokesPriorConsent() throws {
        let seen = try executor.observe(turn: turn, approved: true)
        #expect(throws: ActionError.approvalRequired) {
            try executor.observe(turn: turn, approved: false)
        }
        #expect(throws: ActionError.staleObservation) {
            try executor.execute(.increment, turn: turn, observation: seen)
        }
    }

    @Test(arguments: [ScreenKind.security, .credentials, .unknown])
    func protectedOrUnknownScreensRevokeQueuedWork(_ screen: ScreenKind) throws {
        let seen = try executor.observe(turn: turn, approved: true)
        #expect(throws: ActionError.blockedScreen) {
            try executor.observe(turn: turn, approved: true, screen: screen)
        }
        #expect(throws: ActionError.staleObservation) {
            try executor.execute(.increment, turn: turn, observation: seen)
        }
        #expect(executor.count == 0)
    }

    @Test func observationContainsOnlyStructuredState() throws {
        let seen = try executor.observe(turn: turn, approved: true)
        let encoded = try JSONEncoder().encode(seen)
        let fields = try #require(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        #expect(Set(fields.keys) == ["id", "count"])
    }

    @Test func replacedWrongTurnAndAlteredObservationsCannotAct() throws {
        let old = try executor.observe(turn: turn, approved: true)
        let seen = try executor.observe(turn: turn, approved: true)
        let altered = CounterObservation(id: seen.id, count: seen.count + 1)
        for (id, invalid) in [(turn, old), (UUID(), seen), (turn, altered)] {
            #expect(throws: ActionError.staleObservation) {
                try executor.execute(.increment, turn: id, observation: invalid)
            }
        }
        #expect(executor.count == 0)
        try executor.execute(.increment, turn: turn, observation: seen)
        #expect(executor.count == 1)
    }

    @Test func cancelMidQueueLeavesOnlyCompletedEffects() throws {
        let seen = try executor.observe(turn: turn, approved: true)
        try executor.execute(.increment, turn: turn, observation: seen)
        executor.cancel()
        #expect(throws: ActionError.staleObservation) {
            try executor.execute(.increment, turn: turn, observation: seen)
        }
        #expect(executor.count == 1)
    }

    @Test func onlyThreeIncrementsAndNoMixedActionsPerObservation() throws {
        let seen = try executor.observe(turn: turn, approved: true)
        for _ in 0..<3 {
            try executor.execute(.increment, turn: turn, observation: seen)
        }
        for action in [CounterAction.increment, .reset] {
            #expect(throws: ActionError.actionLimit) {
                try executor.execute(action, turn: turn, observation: seen, confirmed: true)
            }
        }
        #expect(executor.count == 3)
    }

    @Test func resetConfirmationIsSingleUse() throws {
        let seen = try executor.observe(turn: turn, approved: true)
        try executor.execute(.increment, turn: turn, observation: seen)
        let next = try executor.observe(turn: turn, approved: true)
        #expect(throws: ActionError.confirmationRequired) {
            try executor.execute(.reset, turn: turn, observation: next)
        }
        #expect(executor.count == 1)
        try executor.execute(.reset, turn: turn, observation: next, confirmed: true)
        #expect(executor.count == 0)
        #expect(throws: ActionError.staleObservation) {
            try executor.execute(.reset, turn: turn, observation: next, confirmed: true)
        }
    }

    @Test func waitingForConfirmationDoesNotExtendFreshness() throws {
        var now = ContinuousClock.now
        let executor = ActionExecutor(now: { now })
        let seen = try executor.observe(turn: turn, approved: true)
        now += .seconds(29)
        #expect(throws: ActionError.confirmationRequired) {
            try executor.execute(.reset, turn: turn, observation: seen)
        }
        now += .seconds(1)
        #expect(throws: ActionError.staleObservation) {
            try executor.execute(.reset, turn: turn, observation: seen, confirmed: true)
        }
    }
}

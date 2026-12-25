import Foundation

/// The complete action vocabulary of the simulator. No text, coordinates,
/// URLs, confirmation flags or commands can be supplied as arguments.
public enum CounterAction: String, Codable, Sendable {
    case increment, reset
}

/// Local classification only. Never take the screen kind from the provider.
public enum ScreenKind: Sendable {
    case counter, credentials, security, unknown
}

/// Only structured counter data may leave the simulator. No OCR or screen text.
public struct CounterObservation: Codable, Sendable, Equatable {
    public let id: UUID
    public let count: Int
}

public enum ActionError: Error, Equatable {
    case approvalRequired, blockedScreen, staleObservation, actionLimit, confirmationRequired
}

/// Serializes approval, freshness checks and simulated effects without a suspension point.
/// Real phone inputs must use a new frame for each decision. Only the fixed, local
/// counter permits a bounded series of identical increments from one observation.
@MainActor
public final class ActionExecutor {
    private struct Grant {
        let turn: UUID
        let observation: CounterObservation
        let capturedAt: ContinuousClock.Instant
        var increments = 0
    }

    private var grant: Grant?
    private let now: () -> ContinuousClock.Instant
    public private(set) var count = 0

    public convenience init() {
        self.init(now: { .now })
    }

    init(now: @escaping () -> ContinuousClock.Instant) {
        self.now = now
    }

    public func observe(turn: UUID, approved: Bool, screen: ScreenKind = .counter) throws -> CounterObservation {
        // A denied or unsafe replacement observation also revokes the old one.
        cancel()
        guard approved else { throw ActionError.approvalRequired }
        guard screen == .counter else { throw ActionError.blockedScreen }
        let observation = CounterObservation(id: UUID(), count: count)
        grant = Grant(turn: turn, observation: observation, capturedAt: now())
        return observation
    }

    public func cancel() {
        grant = nil
    }

    /// The session supplies the original observation and turn. Only local UI
    /// confirmation may set confirmed, and never extends the observation lifetime.
    @discardableResult
    public func execute(_ action: CounterAction, turn: UUID, observation: CounterObservation,
                        confirmed: Bool = false) throws -> Int {
        try Task.checkCancellation()
        guard var current = grant, current.turn == turn, current.observation == observation,
              (.zero ..< .seconds(30)).contains(current.capturedAt.duration(to: now())) else {
            throw ActionError.staleObservation
        }
        switch action {
        case .increment:
            guard current.increments < 3 else { throw ActionError.actionLimit }
            current.increments += 1
            grant = current
            count += 1
        case .reset:
            guard current.increments == 0 else { throw ActionError.actionLimit }
            guard confirmed else { throw ActionError.confirmationRequired }
            cancel()
            count = 0
        }
        return count
    }
}

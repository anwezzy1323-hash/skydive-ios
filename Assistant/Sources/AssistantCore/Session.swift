import Foundation

public enum AssistantPhase: String, Sendable {
    case idle, connecting, ready, thinking, acting, confirming, paused
}

#if canImport(Darwin)
import Observation
#endif
#if canImport(Darwin)
@Observable
#endif
@MainActor public final class AssistantSession {
    public let providers: [ProviderInfo]
    public private(set) var selected: ProviderInfo
    public private(set) var phase: AssistantPhase = .idle
    public private(set) var status = "Disconnected"
    public private(set) var connected = false
    public private(set) var response = ""
    public private(set) var result = ""
    public private(set) var count = 0

    private let registry: [Registration]
    private let executor = ActionExecutor()
    private var adapter: (any AssistantProvider)?
    private var task: Task<Void, Never>?
    private var generation = UUID()
    private var pending: CounterObservation?
    private var account = ""

    public convenience init() { self.init(registry: Registration.defaults) }

    init(registry: [Registration]) {
        self.registry = registry
        providers = registry.map(\.info)
        selected = registry[0].info
    }

    public func select(_ id: String) {
        guard let next = providers.first(where: { $0.id == id }), next != selected else { return }
        stop()
        selected = next
    }

    public func connect(pairing: String = "") {
        guard phase == .idle, let provider = registry.first(where: { $0.info == selected })?.make() else { return }
        adapter = provider
        phase = .connecting
        status = selected.id == "chatgpt" ? "Finish sign-in on Mac. Verifying plan access…" : "Connecting…"
        let id = generation
        task = Task {
            guard generation == id, !Task.isCancelled else { return }
            do {
                let label = try await provider.connect(pairing: pairing)
                guard id == generation else { return }
                account = label
                connected = true
                ready()
            } catch {
                guard id == generation else { return }
                stop()
                status = (error as? ProviderError ?? .pairing).rawValue
            }
        }
    }

    public func submit(_ text: String, shareCounter: Bool) {
        guard connected, let provider = adapter, phase != .paused else { return }
        interrupt()
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, text.utf8.count <= 4096 else {
            status = "Use a short, nonempty request."
            return
        }
        phase = .thinking
        let id = generation
        task = Task {
            guard generation == id, !Task.isCancelled else { return }
            do {
                let approved = shareCounter && selected.capabilities.contains(.counterObservation)
                let observation = approved ? try executor.observe(turn: id, approved: true) : nil
                let turn = Turn(text: text, count: observation?.count)
                let actions = try await provider.run(turn) { [weak self] delta in
                    guard let self, generation == id, phase == .thinking else { return }
                    response += delta
                }
                guard id == generation else { return }
                if actions.isEmpty {
                    result = response
                    ready()
                    return
                }
                guard let observation, selected.capabilities.contains(.counterActions),
                      actions == [.reset] || (actions.count <= 3 && actions.allSatisfy({ $0 == .increment }))
                else { throw ProviderError.invalid }
                if actions == [.reset] {
                    pending = observation
                    phase = .confirming
                    return
                }
                phase = .acting
                for index in actions.indices {
                    if index > 0 { try await Task.sleep(for: .milliseconds(850)) }
                    guard id == generation else { return }
                    count = try executor.execute(actions[index], turn: id, observation: observation)
                }
                finishAction()
            } catch {
                guard id == generation else { return }
                ready()
                response = ""
                if let failure = error as? ProviderError {
                    if [.auth, .denied, .pairing, .quota, .unavailable].contains(failure) { stop() }
                    status = failure.rawValue
                } else {
                    status = "Action interrupted or expired. Try a fresh request."
                }
            }
        }
    }

    public func confirm() {
        guard phase == .confirming, let pending else { return }
        do {
            count = try executor.execute(.reset, turn: generation, observation: pending, confirmed: true)
            finishAction()
        } catch {
            ready()
            status = "Confirmation expired. Try a fresh request."
        }
    }

    private func finishAction() {
        result = "The simulated count is \(count)."
        ready()
    }

    private func ready() {
        executor.cancel()
        pending = nil
        task = nil
        phase = .ready
        status = account
    }

    private func invalidate() {
        generation = UUID()
        executor.cancel()
        pending = nil
        task?.cancel()
        task = nil
        adapter?.cancel()
        response = ""
        result = ""
    }

    public func interrupt() {
        guard connected, phase != .paused else { return }
        invalidate()
        ready()
    }

    public func pause() {
        guard connected else { return }
        invalidate()
        phase = .paused
    }

    public func resume() {
        if phase == .paused { ready() }
    }

    public func stop() {
        invalidate()
        adapter?.close()
        adapter = nil
        connected = false
        phase = .idle
        account = ""
        status = "Disconnected"
    }

    public func disconnect() {
        guard connected, let provider = adapter else { stop(); return }
        invalidate()
        connected = false
        phase = .connecting
        status = "Signing out…"
        let id = generation
        task = Task {
            guard generation == id, !Task.isCancelled else { return }
            do {
                try await provider.revoke()
                guard generation == id else { return }
                stop()
                status = "Signed out"
            } catch {
                guard generation == id else { return }
                stop()
                status = ProviderError.revoked.rawValue
            }
        }
    }
}

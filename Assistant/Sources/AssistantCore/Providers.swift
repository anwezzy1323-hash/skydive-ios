import Foundation

public enum Capability: Hashable, Sendable {
    case streamingText, counterObservation, counterActions, onDevice
}

public struct ProviderInfo: Identifiable, Equatable, Sendable {
    public let id: String
    public let name: String
    public let unavailableReason: String?
    public let capabilities: Set<Capability>
}

struct Turn: Codable, Sendable {
    let text: String
    let count: Int?
}

enum ProviderError: String, Error, Codable {
    case model = "Requested model unavailable. Restart the Mac companion without --model."
    case denied = "ChatGPT plan permission denied. Reauthorize plan use on the Mac."
    case quota = "ChatGPT plan limit reached. Check usage in ChatGPT and retry later."
    case unavailable = "ChatGPT plan usage unavailable. Check your workspace and plan."
    case invalid = "Invalid or incomplete response. No actions accepted."
    case pairing = "Connection failed. Restart the companion and check your pairing code."
    case auth = "Sign-in failed. Reconnect and authorize plan use on the Mac."
    case revoked = "Remote revocation unverified. Remove access in ChatGPT settings."
}

typealias Emit = @MainActor (String) -> Void

@MainActor protocol AssistantProvider: AnyObject {
    func connect(pairing: String) async throws -> String
    func run(_ turn: Turn, emit: @escaping Emit) async throws -> [CounterAction]
    func cancel()
    func close()
    func revoke() async throws
}

struct Registration {
    let info: ProviderInfo
    let make: @MainActor () -> (any AssistantProvider)?

    @MainActor static var defaults: [Registration] {
        let tools: Set<Capability> = [.streamingText, .counterObservation, .counterActions]
        #if canImport(Network)
        let chatGPT = Registration(info: .init(id: "chatgpt", name: "ChatGPT", unavailableReason: nil,
                                              capabilities: tools)) { CompanionProvider() }
        #else
        let chatGPT = disabled("chatgpt", "ChatGPT", "Requires the Apple pairing client.")
        #endif
        return [
            Registration(info: .init(id: "offline", name: "Offline demo", unavailableReason: nil,
                                     capabilities: tools.union([.onDevice]))) { OfflineProvider() },
            chatGPT,
            disabled("claude", "Claude", "Anthropic prohibits third-party Claude.ai subscription login."),
            disabled("gemini", "Gemini", "Google restricts Gemini CLI subscription access to approved clients.")
        ]
    }

    private static func disabled(_ id: String, _ name: String, _ reason: String) -> Registration {
        Registration(info: .init(id: id, name: name, unavailableReason: reason, capabilities: [])) { nil }
    }
}

@MainActor final class OfflineProvider: AssistantProvider {
    func connect(pairing: String) async throws -> String { "Offline simulation · no account" }
    func cancel() {}
    func close() {}
    func revoke() async throws {}

    func run(_ turn: Turn, emit: @escaping Emit) async throws -> [CounterAction] {
        let prompt = turn.text.lowercased().split { !$0.isLetter && !$0.isNumber }.joined(separator: " ")
        let reply: String
        var actions: [CounterAction] = []
        if let count = turn.count {
            switch prompt {
            case "increment", "increment once", "increment the counter", "add one":
                reply = "I'll increment the counter."
                actions = [.increment]
            case "increment three times", "increment 3 times", "increment the counter three times":
                reply = "I'll increment three times."
                actions = Array(repeating: .increment, count: 3)
            case "reset", "reset the counter":
                reply = "Please confirm the reset."
                actions = [.reset]
            case "what is the count", "what s the count":
                reply = "The count is \(count)."
            default: reply = "Try saying increment three times."
            }
        } else {
            reply = "Allow the simulated counter for this request to read or change it."
        }
        for word in reply.split(separator: " ") {
            try await Task.sleep(for: .milliseconds(55))
            emit(String(word) + " ")
        }
        return actions
    }
}

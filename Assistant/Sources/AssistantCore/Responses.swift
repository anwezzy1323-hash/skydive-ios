import Foundation

enum Responses {
    static func model(from data: Data, requested: String? = nil) throws -> String {
        struct Catalog: Decodable {
            struct Model: Decodable { let slug, visibility: String }
            let models: [Model]
        }
        let list = try JSONDecoder().decode(Catalog.self, from: data)
        guard let choice = list.models.first(where: {
            $0.visibility == "list" && !$0.slug.isEmpty && (requested == nil || $0.slug == requested)
        }) else {
            throw requested == nil ? ProviderError.unavailable : ProviderError.model
        }
        return choice.slug
    }

    static func body(model: String, turn: Turn) throws -> Data {
        var body: [String: Any] = [
            "model": model, "store": false, "stream": true,
            "input": [["role": "user", "content": turn.text]],
            "instructions": "Reply briefly. No device access. Do not claim to have performed actions."
        ]
        if let count = turn.count {
            body["instructions"] = """
            The approved simulated counter is \(count). Reply briefly. Use at most one counter tool
            only when explicitly asked to increment (one to three times) or reset. No other device access.
            Announce the proposed change. Never claim success. The app validates and announces the result.
            """
            let tool: [String: Any] = [
                "type": "function", "name": "change", "strict": true,
                "description": "Request a simulated change. Reset needs local confirmation.",
                "parameters": [
                    "type": "object", "additionalProperties": false, "required": ["action"],
                    "properties": ["action": ["type": "string", "enum": ["increment", "twice", "thrice", "reset"]]]
                ] as [String: Any]
            ]
            body["tools"] = [["type": "namespace", "name": "counter",
                              "description": "Simulated counter only", "tools": [tool]] as [String: Any]]
        }
        return try JSONSerialization.data(withJSONObject: body)
    }

    static func failure(status: Int, code: String? = nil) -> ProviderError {
        switch (status, code) {
        case (429, _), (_, "subscription_sharing_usage_limit_exceeded"): .quota
        case (401, _), (_, "subscription_sharing_invalid_user"): .auth
        case (_, "subscription_sharing_user_not_eligible"), (503, _),
             (_, "subscription_sharing_usage_unavailable"), (_, "subscription_sharing_user_unavailable"): .unavailable
        case (403, _): .denied
        default: .invalid
        }
    }
}

/// Only terminal, complete output can authorize a proposal. Argument deltas are never executable.
struct ResponseStream {
    private(set) var text = ""
    private(set) var actions: [CounterAction]?
    private var failed = false
    typealias Object = [String: Any]

    mutating func consume(_ line: String) throws -> String? {
        guard !failed, actions == nil else { throw ProviderError.invalid }
        guard line.hasPrefix("data:") else { return nil }
        failed = true
        guard line.utf8.count <= 1_048_576,
              let event = try? JSONSerialization.jsonObject(with: Data(line.dropFirst(5).utf8)) as? Object,
              let type = event["type"] as? String else { throw ProviderError.invalid }
        let response = event["response"] as? Object
        var delta: String?
        switch type {
        case "response.output_text.delta":
            guard let value = event["delta"] as? String,
                  text.utf8.count + value.utf8.count <= 32768 else { throw ProviderError.invalid }
            text += value
            delta = value
        case "error", "response.failed", "response.incomplete":
            let error = (response?["error"] ?? event["error"]) as? Object
            throw Responses.failure(status: 0, code: (error?["code"] ?? event["code"]) as? String)
        case "response.completed":
            guard response?["status"] as? String == "completed",
                  let output = response?["output"] as? [Object] else { throw ProviderError.invalid }
            var proposed = [CounterAction]()
            for item in output {
                switch item["type"] as? String {
                case "message", "reasoning": continue
                case "function_call":
                    guard proposed.isEmpty, item["namespace"] as? String == "counter",
                          item["name"] as? String == "change", item["status"] as? String == "completed",
                          let args = item["arguments"] as? String,
                          let values = try? JSONDecoder().decode([String: String].self, from: Data(args.utf8)),
                          values.count == 1 else { throw ProviderError.invalid }
                    switch values["action"] {
                    case "increment": proposed = [.increment]
                    case "twice": proposed = [.increment, .increment]
                    case "thrice": proposed = [.increment, .increment, .increment]
                    case "reset": proposed = [.reset]
                    default: throw ProviderError.invalid
                    }
                default: throw ProviderError.invalid
                }
            }
            guard !proposed.isEmpty || !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw ProviderError.invalid
            }
            actions = proposed
        default: break
        }
        failed = false
        return delta
    }

    func finish(allowTools: Bool) throws -> [CounterAction] {
        guard !failed, let actions, allowTools || actions.isEmpty else { throw ProviderError.invalid }
        return actions
    }
}

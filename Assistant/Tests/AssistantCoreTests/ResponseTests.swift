import Foundation
import Testing
@testable import AssistantCore
#if canImport(Network)
import CryptoKit
#endif

struct ResponseTests {
    @Test func modelSelectionRequiresVisibleCatalogEntry() throws {
        let hidden = #"{"slug":"hidden","visibility":"hide"}"#
        let visible = #"{"slug":"available","visibility":"list"}"#
        let catalog = Data(#"{"models":[\#(hidden),\#(visible)]}"#.utf8)
        #expect(try Responses.model(from: catalog) == "available")
        let other = #"{"slug":"other","visibility":"list"}"#
        let changed = Data(#"{"models":[\#(hidden),\#(visible),\#(other)]}"#.utf8)
        #expect(try Responses.model(from: changed, requested: "other") == "other")
        for slug in ["hidden", "missing"] {
            #expect(throws: ProviderError.model) { try Responses.model(from: changed, requested: slug) }
        }
        #expect(throws: ProviderError.unavailable) {
            try Responses.model(from: Data(#"{"models":[\#(hidden)]}"#.utf8))
        }
    }

    @Test func requestRequiresOptInForToolsAndObservations() throws {
        func request(count: Int?) throws -> [String: Any] {
            let body = try Responses.body(model: "available", turn: .init(text: "increment", count: count))
            return try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
        }
        let plain = try request(count: nil)
        #expect(plain["model"] as? String == "available")
        #expect(plain["stream"] as? Bool == true)
        #expect(plain["store"] as? Bool == false)
        #expect(plain["input"] as? [[String: String]] == [["role": "user", "content": "increment"]])
        #expect(plain["tools"] == nil)
        let approved = try request(count: 42)
        #expect((approved["instructions"] as? String)?.contains("42") == true)
        let namespaces = try #require(approved["tools"] as? [[String: Any]])
        try #require(namespaces.count == 1)
        #expect(namespaces[0]["name"] as? String == "counter")
        let tools = try #require(namespaces[0]["tools"] as? [[String: Any]])
        try #require(tools.count == 1)
        #expect(tools[0]["name"] as? String == "change")
        #expect(tools[0]["strict"] as? Bool == true)
        let schema = try #require(tools[0]["parameters"] as? [String: Any])
        #expect(schema["additionalProperties"] as? Bool == false)
        #expect(schema["required"] as? [String] == ["action"])
    }

    @Test func streamedTextRequiresTerminalSuccess() throws {
        var stream = ResponseStream()
        _ = try stream.consume("event: response.output_text.delta")
        let first = try stream.consume(#"data: {"type":"response.output_text.delta","delta":"hel"}"#)
        let second = try stream.consume(#"data: {"type":"response.output_text.delta","delta":"lo"}"#)
        #expect(first == "hel")
        #expect(second == "lo")
        #expect(stream.text == "hello")
        #expect(throws: ProviderError.invalid) { try stream.finish(allowTools: false) }
        _ = try stream.consume(#"data: {"type":"response.completed","response":{"status":"completed","output":[{"type":"message"}]}}"#)
        #expect(try stream.finish(allowTools: false).isEmpty)
    }

    private func call(_ args: String) -> [String: String] {
        ["type": "function_call", "namespace": "counter", "name": "change",
         "status": "completed", "arguments": args]
    }

    private func completed(_ items: [[String: String]]) throws -> String {
        let payload: [String: Any] = ["status": "completed", "output": items]
        let event: [String: Any] = ["type": "response.completed", "response": payload]
        return "data: " + String(decoding: try JSONSerialization.data(withJSONObject: event), as: UTF8.self)
    }

    @Test func callDeltasNeverExecuteAndTerminalActionsRequireApproval() throws {
        for (name, expected) in ["increment": [CounterAction.increment], "twice": [.increment, .increment],
                                 "thrice": [.increment, .increment, .increment], "reset": [.reset]] {
            var stream = ResponseStream()
            _ = try stream.consume(#"data: {"type":"response.function_call_arguments.delta","delta":"reset"}"#)
            #expect(throws: ProviderError.invalid) { try stream.finish(allowTools: true) }
            _ = try stream.consume(completed([call(#"{"action":"\#(name)"}"#)]))
            #expect(throws: ProviderError.invalid) { try stream.finish(allowTools: false) }
            #expect(try stream.finish(allowTools: true) == expected)
        }
    }

    @Test func malformedAndUnapprovedCallsFailClosed() throws {
        let valid = call(#"{"action":"increment"}"#)
        var invalid = [
            [call(#"{"action":"shell"}"#)], [call(#"{"action":"reset","confirmed":"true"}"#)],
            [call("bad JSON")], [valid, valid], [["type": "computer_call"]]
        ]
        for key in ["name", "namespace", "status"] {
            var item = valid
            item[key] = "unexpected"
            invalid.append([item])
        }
        for items in invalid {
            var stream = ResponseStream()
            let event = try completed(items)
            #expect(throws: ProviderError.invalid) { try stream.consume(event) }
            #expect(throws: ProviderError.invalid) { try stream.finish(allowTools: true) }
        }
    }

    @Test func quotaAndAuthorizationFailures() throws {
        #expect(Responses.failure(status: 429) == .quota)
        #expect(Responses.failure(status: 401) == .auth)
        #expect(Responses.failure(status: 403) == .denied)
        #expect(Responses.failure(status: 403, code: "subscription_sharing_user_not_eligible") == .unavailable)
        var stream = ResponseStream()
        let event = #"data: {"type":"response.failed","response":{"error":{"code":"subscription_sharing_usage_limit_exceeded"}}}"#
        #expect(throws: ProviderError.quota) { try stream.consume(event) }
        let success = try completed([call(#"{"action":"reset"}"#)])
        #expect(throws: ProviderError.invalid) { try stream.consume(success) }
    }

    @Test(arguments: [
        "data: [DONE]", "data: invalid",
        #"data: {"type":"response.incomplete"}"#,
        #"data: {"type":"response.completed","response":{"status":"failed","output":[]}}"#,
        #"data: {"type":"response.completed","response":{"status":"completed","output":[]}}"#
    ])
    func missingOrEmptyCompletionCannotVerifyPlan(_ event: String) {
        var stream = ResponseStream()
        #expect(throws: ProviderError.invalid) { try stream.consume(event) }
        #expect(throws: ProviderError.invalid) { try stream.finish(allowTools: false) }
    }

    @Test func pairingRequiresLocalNumericAddressPortAndFullKey() throws {
        let key = Data(repeating: 123, count: 32)
        let token = key.base64EncodedString()
        for host in ["127.0.0.1", "192.168.0.20", "10.1.1.1", "172.16.1.1", "172.31.1.1"] {
            let code = try PairingCode("\(host):3210:\(token)")
            #expect(code.host == host)
            #expect(code.port == 3210)
            #expect(code.key == key)
        }
        for code in ["example.com:3210:\(token)", "8.8.8.8:3210:\(token)", "172.32.1.1:3210:\(token)",
                     "10.01.1.1:3210:\(token)", "10.1.1.1:0:\(token)", "10.1.1.1:65536:\(token)",
                     "10.1.1.1:3210:AA==", "10.1.1.1:3210:\(token):extra"] {
            #expect(throws: ProviderError.pairing) { try PairingCode(code) }
        }
    }

    #if canImport(Network)
    @MainActor @Test func pairedRecordsAuthenticateDirectionAndSequence() throws {
        let secret = SymmetricKey(size: .bits256)
        var sender = PairedChannel.Records(secret, direction: "request")
        var receiver = PairedChannel.Records(secret, direction: "request")
        var opposite = PairedChannel.Records(secret, direction: "reply")
        let message = Data("counter".utf8)
        let record = try sender.seal(message)
        #expect(record != message)
        let result = try receiver.open(record)
        #expect(result == message)
        #expect(throws: (any Error).self) { try receiver.open(record) }
        #expect(throws: (any Error).self) { try opposite.open(record) }
    }
    #endif
}

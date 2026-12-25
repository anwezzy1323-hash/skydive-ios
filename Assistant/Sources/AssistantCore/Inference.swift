#if os(macOS)
import Foundation

private final class RefuseRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

@MainActor final class Inference {
    private let http = URLSession(configuration: .ephemeral, delegate: RefuseRedirects(), delegateQueue: nil)
    private let auth = ChatGPTAuth()
    private var model: String?

    private func request(_ path: String) async throws -> URLRequest {
        let token = try await auth.accessToken()
        try Task.checkCancellation()
        var request = URLRequest(url: URL(string: SIWCTransaction.resource + path)!, timeoutInterval: 60)
        request.httpShouldHandleCookies = false
        request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        return request
    }

    private func check(_ response: URLResponse) throws {
        guard let http = response as? HTTPURLResponse else { throw ProviderError.invalid }
        guard http.statusCode == 200 else { throw Responses.failure(status: http.statusCode) }
    }

    func connect(profile: Int?, add: Bool, renew: Bool) async throws -> String {
        guard model == nil else { throw ProviderError.invalid }
        if renew || profile != nil || add || auth.accountLabel == nil {
            try await auth.signIn(profile: profile, newAccount: add)
        }
        let catalog = try await request("/models")
        let (data, response) = try await http.data(for: catalog)
        try check(response)
        let chosen = try Responses.model(from: data)
        let probe = Turn(text: "Reply with just the word ready.", count: nil)
        _ = try await stream(probe, model: chosen) { _ in }
        try Task.checkCancellation()
        guard let account = auth.accountLabel else { throw ProviderError.denied }
        model = chosen
        return "\(account) · plan verified · \(chosen)"
    }

    func run(_ turn: Turn, emit: @escaping Emit) async throws -> [CounterAction] {
        guard let model, !turn.text.isEmpty, turn.text.utf8.count <= 4096 else { throw ProviderError.invalid }
        return try await stream(turn, model: model, emit: emit)
    }

    private func stream(_ turn: Turn, model: String, emit: @escaping Emit) async throws -> [CounterAction] {
        var post = try await request("/responses")
        post.httpMethod = "POST"
        post.httpBody = try Responses.body(model: model, turn: turn)
        post.setValue("application/json", forHTTPHeaderField: "Content-Type")
        post.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        let (bytes, response) = try await http.bytes(for: post)
        defer { bytes.task.cancel() }
        try check(response)
        var stream = ResponseStream()
        for try await line in bytes.lines {
            try Task.checkCancellation()
            if let delta = try stream.consume(line) { emit(delta) }
            if stream.actions != nil { break }
        }
        try Task.checkCancellation()
        return try stream.finish(allowTools: turn.count != nil)
    }

    func revoke() async throws {
        model = nil
        guard try await auth.signOut() else { throw ProviderError.revoked }
    }
}
#endif

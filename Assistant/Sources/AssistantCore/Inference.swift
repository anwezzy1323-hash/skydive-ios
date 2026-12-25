import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

@MainActor protocol ResponsesTransport {
    func catalog(_ request: URLRequest) async throws -> Data
    func stream(_ request: URLRequest, consume: @MainActor (String) throws -> Bool) async throws
}

#if os(macOS)

private final class RefuseRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

@MainActor private final class PublicHTTP: ResponsesTransport {
    private let http = URLSession(configuration: .ephemeral, delegate: RefuseRedirects(), delegateQueue: nil)
    private func check(_ response: URLResponse) throws {
        guard let http = response as? HTTPURLResponse else { throw ProviderError.invalid }
        guard http.statusCode == 200 else { throw Responses.failure(status: http.statusCode) }
    }

    func catalog(_ request: URLRequest) async throws -> Data {
        let (data, response) = try await http.data(for: request)
        try check(response)
        return data
    }

    func stream(_ request: URLRequest, consume: @MainActor (String) throws -> Bool) async throws {
        let (bytes, response) = try await http.bytes(for: request)
        defer { bytes.task.cancel() }
        try check(response)
        for try await line in bytes.lines {
            try Task.checkCancellation()
            if try consume(line) { break }
        }
    }
}
#endif

@MainActor final class Inference {
    private let http: any ResponsesTransport
    private let auth: ChatGPTAuth

    init(auth: ChatGPTAuth, http: any ResponsesTransport) {
        self.auth = auth
        self.http = http
    }

    #if os(macOS)
    convenience init() { self.init(auth: ChatGPTAuth(), http: PublicHTTP()) }
    #endif
    private var model: String?

    private func request(_ path: String) async throws -> URLRequest {
        let token = try await auth.accessToken()
        try Task.checkCancellation()
        var request = URLRequest(url: URL(string: SIWCTransaction.resource + path)!, timeoutInterval: 60)
        request.httpShouldHandleCookies = false
        request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        return request
    }

    func connect(profile: Int?, add: Bool, renew: Bool, requested: String? = nil) async throws -> String {
        guard model == nil else { throw ProviderError.invalid }
        if renew || profile != nil || add || auth.accountLabel == nil {
            try await auth.signIn(profile: profile, newAccount: add)
        }
        let catalog = try await request("/models")
        let data = try await http.catalog(catalog)
        let chosen = try Responses.model(from: data, requested: requested)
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
        var stream = ResponseStream()
        try await http.stream(post) { line in
            try Task.checkCancellation()
            if let delta = try stream.consume(line) { emit(delta) }
            return stream.actions != nil
        }
        try Task.checkCancellation()
        return try stream.finish(allowTools: turn.count != nil)
    }

    func revoke() async throws {
        model = nil
        guard try await auth.signOut() else { throw ProviderError.revoked }
    }
}

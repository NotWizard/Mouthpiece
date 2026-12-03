import Foundation

/// Immutable identity with a live permission predicate. Copies of request
/// configuration share the same session decision, including buffered sends.
struct RequestAuthorization: Equatable, Sendable {
    private let identity = UUID()
    let isAuthorized: @Sendable () -> Bool

    init(_ isAuthorized: @escaping @Sendable () -> Bool) { self.isAuthorized = isAuthorized }
    static func == (lhs: Self, rhs: Self) -> Bool { lhs.identity == rhs.identity }

    func check() throws {
        try Task.checkCancellation()
        guard isAuthorized() else { throw CancellationError() }
    }
}

extension URLSessionWebSocketTask {
    func send(_ message: Message, authorization: RequestAuthorization?,
              onSubmit: @Sendable () -> Void = {}) async throws {
        try Task.checkCancellation()
        try authorization?.check()
        onSubmit()
        try await send(message)
    }
}

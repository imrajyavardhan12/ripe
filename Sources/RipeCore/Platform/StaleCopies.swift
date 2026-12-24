import Foundation

/// The expired cached copies served during one run, so the report can say its answers may be old.
actor StaleCopies {
    private(set) var oldest: Date?

    func record(_ fetchedAt: Date) {
        oldest = min(oldest ?? fetchedAt, fetchedAt)
    }

    /// Passes every request through, noting each response that was an expired copy.
    struct Recording: HTTPClient {
        let upstream: any HTTPClient
        let copies: StaleCopies

        func get(_ request: HTTPRequest) async throws -> HTTPResponse {
            let response = try await upstream.get(request)
            if response.cache == .stale, let fetchedAt = response.fetchedAt { await copies.record(fetchedAt) }
            return response
        }
    }
}

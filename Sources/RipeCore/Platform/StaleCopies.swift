import Foundation

/// The expired cached copies served during one run because a server couldn't be reached, so the
/// report can say its answers may be old. A server that answered with an error (a feed that now
/// returns 404) isn't counted: running again wouldn't help, and the note would never go away.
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
            if response.cache == .stale, response.refreshError?.isUnreachable == true,
                let fetchedAt = response.fetchedAt
            {
                await copies.record(fetchedAt)
            }
            return response
        }
    }
}

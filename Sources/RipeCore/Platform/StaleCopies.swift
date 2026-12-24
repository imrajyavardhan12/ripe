import Foundation

/// The expired cached copies served during one run because no server could be reached, so the
/// report can say its answers may be old. If any server answered (even with an error, like a feed
/// that now returns 404), the Mac is online: a copy that couldn't be refreshed then has a cause
/// running again won't fix, and a note telling people to retry when online would never go away.
actor StaleCopies {
    private var oldest: Date?
    private var reachedAServer = false

    /// When the oldest copy was saved, if this run was offline.
    var offlineSince: Date? { reachedAServer ? nil : oldest }

    func record(_ fetchedAt: Date) {
        oldest = min(oldest ?? fetchedAt, fetchedAt)
    }

    func reached() {
        reachedAServer = true
    }

    /// Passes every request through, noting expired copies and whether any server answered.
    struct Recording: HTTPClient {
        let upstream: any HTTPClient
        let copies: StaleCopies

        func get(_ request: HTTPRequest) async throws -> HTTPResponse {
            let response: HTTPResponse
            do {
                response = try await upstream.get(request)
            } catch let error as HTTPError {
                if case .status = error { await copies.reached() }
                throw error
            }
            switch response.cache {
            case .network, .revalidated: await copies.reached()
            case .stale:
                if let error = response.refreshError, !error.isUnreachable {
                    await copies.reached()
                } else if let fetchedAt = response.fetchedAt {
                    await copies.record(fetchedAt)
                }
            case .fresh: break
            }
            return response
        }
    }
}

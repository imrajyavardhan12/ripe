import Foundation

/// Old answers in a run: cached copies served because their server couldn't be reached.
public struct StaleData: Sendable, Hashable {
    /// When the oldest such copy was saved.
    public var since: Date
    /// The servers that couldn't be reached, sorted.
    public var hosts: [String]
    /// The Mac reported no internet connection and no server answered: running again online will fix
    /// it. A timeout or a refused connection with nothing else answering (every other answer came
    /// from a fresh saved copy) could be one dead host, so it's named instead.
    public var offline: Bool

    public init(since: Date, hosts: [String], offline: Bool) {
        self.since = since
        self.hosts = hosts
        self.offline = offline
    }
}

/// Collects `StaleData` during one run. Every copy served because its server couldn't be reached
/// counts, even when other servers answered: a blocked or dead feed host must not freeze an app's
/// answer silently. A server that answered with an error (a feed that now returns 404) isn't
/// "unreachable"; its old copy is still served, as before, without a note.
actor StaleCopies {
    private var oldestByHost: [String: Date] = [:]
    private var reachedAServer = false
    private var sawNoConnection = false

    var summary: StaleData? {
        guard let since = oldestByHost.values.min() else { return nil }
        return StaleData(since: since, hosts: oldestByHost.keys.sorted(), offline: sawNoConnection && !reachedAServer)
    }

    func record(_ fetchedAt: Date, host: String, error: HTTPError) {
        oldestByHost[host] = min(oldestByHost[host] ?? fetchedAt, fetchedAt)
        if error == .offline { sawNoConnection = true }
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
                switch response.refreshError {
                case .status?: await copies.reached()
                case let error? where error.isUnreachable:
                    if let fetchedAt = response.fetchedAt {
                        await copies.record(
                            fetchedAt, host: request.url.host() ?? request.url.absoluteString, error: error)
                    }
                default: break  // a refused redirect or oversized body: neither reached nor offline
                }
            case .fresh: break
            }
            return response
        }
    }
}

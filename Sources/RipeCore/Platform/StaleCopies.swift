import Foundation

/// Old answers in a run: cached copies served because their server couldn't be reached.
public struct StaleData: Sendable, Hashable {
    /// When the oldest such copy was saved.
    public var since: Date
    /// The servers that couldn't be reached, sorted.
    public var hosts: [String]
    /// The servers whose refresh failed for a reason other than being unreachable (a feed that now
    /// returns 404 or 503, an oversized body, a refused insecure URL), and the error: the answer
    /// stays frozen until they recover. A host listed here isn't repeated in `hosts`.
    public var errors: [String: HTTPError]
    /// The Mac reported no internet connection and no server answered: running again online will fix
    /// it. A timeout or a refused connection with nothing else answering (every other answer came
    /// from a fresh saved copy) could be one dead host, so it's named instead.
    public var offline: Bool

    public init(since: Date, hosts: [String], errors: [String: HTTPError] = [:], offline: Bool) {
        self.since = since
        self.hosts = hosts
        self.errors = errors
        self.offline = offline
    }
}

/// Collects `StaleData` during one run. Every expired copy served because a refresh failed counts,
/// even when other servers answered: a blocked, dead or broken feed must not freeze an app's answer
/// silently. A server that answered with an error (a feed that now returns 404) is up, so it's
/// reported with its error, never as "offline".
actor StaleCopies {
    private var oldestByHost: [String: Date] = [:]
    private var errors: [String: HTTPError] = [:]
    private var reachedAServer = false
    private var sawNoConnection = false

    var summary: StaleData? {
        guard let since = oldestByHost.values.min() else { return nil }
        return StaleData(
            since: since, hosts: oldestByHost.keys.filter { errors[$0] == nil }.sorted(), errors: errors,
            offline: sawNoConnection && !reachedAServer)
    }

    func record(_ fetchedAt: Date, host: String, error: HTTPError) {
        oldestByHost[host] = min(oldestByHost[host] ?? fetchedAt, fetchedAt)
        if error == .offline { sawNoConnection = true }
        if !error.isUnreachable { errors[host] = errors[host] ?? error }
        if Self.answered(error) { reachedAServer = true }
    }

    func reached() {
        reachedAServer = true
    }

    /// Whether this error means a server sent something back. Not a refused insecure URL: that can
    /// be refused before any request is made.
    static func answered(_ error: HTTPError) -> Bool {
        switch error {
        case .status, .tooLarge: true
        case .insecureURL, .timedOut, .offline, .connection, .cancelled: false
        }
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
                if StaleCopies.answered(error) { await copies.reached() }
                throw error
            }
            switch response.cache {
            case .network, .revalidated: await copies.reached()
            case .stale:
                if let error = response.refreshError, let fetchedAt = response.fetchedAt {
                    // Never the whole URL: its path or query can hold an ID, and reports get pasted.
                    await copies.record(fetchedAt, host: request.url.host() ?? "no host name", error: error)
                } else if let error = response.refreshError, StaleCopies.answered(error) {
                    await copies.reached()
                }
            case .fresh: break
            }
            return response
        }
    }
}

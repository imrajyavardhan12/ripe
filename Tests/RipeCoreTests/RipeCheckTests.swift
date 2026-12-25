import Foundation
import Testing

@testable import RipeCore

/// The whole pipeline: real bundles on disk, fixture-backed network, real sources.
struct RipeCheckTests {
    @Test func endToEnd() async throws {
        let fixture = try AppFixture()
        defer { fixture.remove() }
        try fixture.app(
            "OBS.app",
            info: [
                "CFBundleIdentifier": "com.obsproject.obs-studio", "CFBundleShortVersionString": "32.2.1",
                "CFBundleVersion": "31000000000", "SUFeedURL": "https://obsproject.com/osx_update/updates_arm64_v2.xml",
            ])
        try fixture.app(
            "Dropover.app",
            info: ["CFBundleIdentifier": "me.damir.dropover-mac", "CFBundleShortVersionString": "5.3.1"],
            appStoreReceipt: true)
        try fixture.app(
            "Brave Browser.app",
            info: ["CFBundleIdentifier": "com.brave.Browser", "CFBundleShortVersionString": "154.1.96.59"])
        try fixture.app(
            "Mullvad VPN.app", info: ["CFBundleIdentifier": "net.mullvad.vpn", "CFBundleShortVersionString": "2026.3"])
        try fixture.app(
            "Homemade.app", info: ["CFBundleIdentifier": "dev.example.homemade", "CFBundleShortVersionString": "0.1"])

        let environment = Ripe.Environment(
            scanner: AppScanner(roots: [fixture.root]),
            sources: [AppStoreSource(), SparkleSource(), HomebrewCaskSource()],
            context: SourceContext(http: try FakeHTTPClient.fixtures(), machine: .test())
        )
        let report = await Ripe.check(environment)
        let verdicts = Dictionary(uniqueKeysWithValues: report.apps.map { ($0.app.name, $0.verdict) })

        #expect(report.outdated.map(\.app.name) == ["Mullvad VPN", "OBS"])
        guard case .outdated(let obs)? = verdicts["OBS"], case .current(let brave)? = verdicts["Brave Browser"],
            case .current(let dropover)? = verdicts["Dropover"]
        else {
            Issue.record("unexpected verdicts \(verdicts)")
            return
        }
        #expect(obs.source == .sparkle && obs.version == "32.2.2")
        #expect(brave.source == .homebrewCask)
        #expect(dropover.source == .appStore)
        #expect(verdicts["Homemade"] == .unknown(.noSource))
    }

    @Test func anOfflineRunSaysHowOldItsDataIs() async throws {
        struct OfflineHTTP: HTTPClient {
            let fetchedAt: [String: Date]
            func get(_ request: HTTPRequest) async throws -> HTTPResponse {
                switch request.url.host() {
                case "up.example": return HTTPResponse(url: request.url, status: 200, body: Data())
                case "saved.example": return HTTPResponse(url: request.url, status: 200, body: Data(), cache: .fresh)
                case "huge.example": throw HTTPError.tooLarge(limit: 5_000_000)  // a body arrived, uncached
                case nil:
                    return HTTPResponse(
                        url: request.url, status: 200, body: Data(), cache: .stale, fetchedAt: Date(),
                        refreshError: .insecureURL(request.url))
                default: break
                }
                guard let date = fetchedAt[request.url.absoluteString] else { throw HTTPError.offline }
                let error: HTTPError =
                    switch request.url.host() {
                    case "gone.example": .status(404)
                    case "busy.example": .status(503)
                    case "big.example": .tooLarge(limit: 5_000_000)
                    case "slow.example": .timedOut
                    default: .offline
                    }
                return HTTPResponse(
                    url: request.url, status: 200, body: Data(), cache: .stale, fetchedAt: date, refreshError: error)
            }
        }
        struct Fetching: UpdateSource {
            let id = SourceID.sparkle
            let urls: [String]
            func applies(to app: InstalledApp) -> Bool { true }
            func check(_ apps: [InstalledApp], context: SourceContext) async -> [InstalledApp.ID: SourceOutcome] {
                for case let url? in urls.map(URL.init(string:)) {
                    _ = try? await context.http.get(HTTPRequest(url: url, cacheTTL: 60))
                }
                return [:]
            }
        }
        let fixture = try AppFixture()
        defer { fixture.remove() }
        try fixture.app(
            "Tool.app", info: ["CFBundleIdentifier": "dev.example.tool", "CFBundleShortVersionString": "1.0"])
        let old = Date(timeIntervalSince1970: 1_700_000_000)
        let http = OfflineHTTP(fetchedAt: [
            "https://a.example/1": old.addingTimeInterval(3600), "https://a.example/2": old,
            "https://gone.example/feed": old.addingTimeInterval(-86400), "https://slow.example/feed": old,
            "https://busy.example/feed": old, "https://big.example/feed": old,
        ])
        func run(_ urls: [String]) async -> Report {
            await Ripe.check(
                Ripe.Environment(
                    scanner: AppScanner(roots: [fixture.root]), sources: [Fetching(urls: urls)],
                    context: SourceContext(http: http, machine: .test())))
        }
        let offline = await run(["https://a.example/1", "https://a.example/2"]).staleData
        #expect(offline == StaleData(since: old, hosts: ["a.example"], offline: true), "the oldest copy")
        #expect(await run([]).staleData == nil)
        // A server that answers with an error is up, so not offline, but its old copy still freezes
        // the answer: it's reported by name, with the status.
        #expect(
            await run(["https://busy.example/feed"]).staleData
                == StaleData(since: old, hosts: [], errors: ["busy.example": .status(503)], offline: false))
        #expect(
            await run(["https://gone.example/feed"]).staleData
                == StaleData(
                    since: old.addingTimeInterval(-86400), hosts: [], errors: ["gone.example": .status(404)],
                    offline: false))
        #expect(
            await run(["https://big.example/feed"]).staleData
                == StaleData(
                    since: old, hosts: [], errors: ["big.example": .tooLarge(limit: 5_000_000)], offline: false))
        // An oversized body that wasn't cached still means a server answered, in either order.
        #expect(await run(["https://huge.example/feed", "https://a.example/2"]).staleData?.offline == false)
        #expect(await run(["https://a.example/2", "https://huge.example/feed"]).staleData?.offline == false)
        // Without a host name, the URL's path and query (which can hold an ID) are never kept.
        let hostless = await run(["file:///private-path?label=sample-value"]).staleData
        #expect(hostless?.errors.keys.contains { $0.contains("private") || $0.contains("sample") } == false)
        // A server answered (503) while another copy failed with no connection: not "offline".
        #expect(
            await run(["https://busy.example/feed", "https://a.example/2"]).staleData
                == StaleData(since: old, hosts: ["a.example"], errors: ["busy.example": .status(503)], offline: false))
        // Online, an unreachable host is still reported, by name: a blocked feed mustn't freeze silently.
        #expect(
            await run(["https://up.example/feed", "https://a.example/2"]).staleData
                == StaleData(since: old, hosts: ["a.example"], offline: false))
        #expect(await run(["https://gone.example/feed", "https://a.example/2"]).staleData?.offline == false)
        // One dead host while everything else comes from fresh saved copies: no server answered, but
        // the Mac isn't offline, so the host is named rather than told to "run again when online".
        #expect(
            await run(["https://saved.example/feed", "https://slow.example/feed"]).staleData
                == StaleData(since: old, hosts: ["slow.example"], offline: false))
    }

    @Test func slowSourceIsCutOffAtTheDeadline() async throws {
        let fixture = try AppFixture()
        defer { fixture.remove() }
        try fixture.app(
            "Tool.app", info: ["CFBundleIdentifier": "dev.example.tool", "CFBundleShortVersionString": "1.0"])

        let environment = Ripe.Environment(
            scanner: AppScanner(roots: [fixture.root]),
            sources: [StuckSource()],
            context: SourceContext(http: FakeHTTPClient([]), machine: .test()),
            deadline: .milliseconds(100)
        )
        let started = ContinuousClock.now
        let report = await Ripe.check(environment)
        #expect(ContinuousClock.now - started < .seconds(2))
        let evidence = try #require(report.apps.first?.evidence.first)
        guard case .failed(let message) = evidence.outcome else {
            Issue.record("expected a timeout, got \(evidence.outcome)")
            return
        }
        #expect(message.contains("no answer within"))
        #expect(report.apps.first?.verdict == .unknown(.sourcesFailed))
    }

    @Test func fastSourcesAreNotMistakenForTimeouts() async throws {
        let fixture = try AppFixture()
        defer { fixture.remove() }
        try fixture.app(
            "Tool.app", info: ["CFBundleIdentifier": "dev.example.tool", "CFBundleShortVersionString": "1.0"])
        let environment = Ripe.Environment(
            scanner: AppScanner(roots: [fixture.root]),
            sources: [HomebrewCaskSource()],
            context: SourceContext(http: try FakeHTTPClient.fixtures(), machine: .test())
        )
        // Homebrew answered in time and simply doesn't know this app.
        #expect(await Ripe.check(environment).apps.first?.verdict == .unknown(.noSource))
    }
}

/// Never answers until cancelled, then returns nothing, like a source whose requests were cut off.
struct StuckSource: UpdateSource {
    let id = SourceID.homebrewCask
    func applies(to app: InstalledApp) -> Bool { true }
    func check(_ apps: [InstalledApp], context: SourceContext) async -> [InstalledApp.ID: SourceOutcome] {
        try? await Task.sleep(for: .seconds(30))
        return [:]
    }
}

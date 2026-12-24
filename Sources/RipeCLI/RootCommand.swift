import ArgumentParser
import Foundation
import RipeCore

public struct RootCommand: AsyncParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "ripe",
        abstract: "Your apps, always ripe. See every outdated app on your Mac, wherever it came from.",
        version: Ripe.version,
        subcommands: [
            ListCommand.self, PickCommand.self, SkipCommand.self, UnskipCommand.self, WhyCommand.self,
            DoctorCommand.self,
            FeedCommand.self,
        ],
        defaultSubcommand: ListCommand.self
    )

    public init() {}
}

/// Flags every checking command shares.
struct CheckOptions: ParsableArguments {
    @Flag(help: "Ignore cached results and ask every source again.")
    var refresh = false

    @Flag(help: "Print debug details (sources, cache hits, timings) to stderr.")
    var verbose = false

    func environment() throws -> Ripe.Environment {
        .live(
            refresh: refresh, log: verbose ? .standardError : .silent,
            skips: try SkipStore(url: SkipStore.defaultURL()).load())
    }

    /// Runs a check with a one-line progress note on stderr when it's a terminal.
    func check(including filter: (@Sendable (InstalledApp) -> Bool)? = nil) async throws -> Report {
        let environment: Ripe.Environment
        do {
            environment = try self.environment()
        } catch {
            throw RipeError("\(error)")
        }
        let showProgress = isatty(STDERR_FILENO) == 1 && !verbose
        if showProgress { FileHandle.standardError.write(Data("Checking your apps…".utf8)) }
        let report = await Ripe.check(environment, including: filter)
        if showProgress { FileHandle.standardError.write(Data("\r\u{1B}[K".utf8)) }
        return report
    }
}

/// `ripe` with no arguments: what's ripe?
struct ListCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "list",
        abstract: "List apps with available updates."
    )

    @Flag(name: .shortAndLong, help: "Show every app, not only those with updates.")
    var all = false

    @Flag(help: "Print the full report as JSON (always includes every app).")
    var json = false

    @OptionGroup var options: CheckOptions

    func run() async throws {
        let report = try await options.check()
        if json {
            print(try JSONReport(report).encoded())
        } else {
            let renderer = ReportRenderer(terminal: .current(), tools: .find())
            print(all ? renderer.renderAll(report) : renderer.renderOutdated(report))
        }
    }
}

/// `ripe why <app>`: every source consulted and the rule that decided.
struct WhyCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "why",
        abstract: "Explain where an app's version information came from and how it updates."
    )

    @Argument(
        help: ArgumentHelp(
            "App name as shown in Finder (case-insensitive), or its bundle ID. Quotes are optional.", valueName: "app"),
        completion: AppCompletion.explainable)
    var words: [String]

    /// `ripe why LM Studio` arrives as two arguments; it names one app.
    var app: String { words.joined(separator: " ") }

    @Flag(help: "Print the explanation as JSON.")
    var json = false

    @OptionGroup var options: CheckOptions

    func run() async throws {
        let query = app
        let report = try await options.check { AppQuery(query).matches($0) }
        let matches = AppQuery(query).best(report.apps)

        guard !matches.isEmpty else {
            if let skipped = report.skipped.first(where: {
                AppQuery(query).matches(name: $0.url.deletingPathExtension().lastPathComponent)
            }) {
                print(ReportRenderer(terminal: .current()).renderSkipped(skipped))
                return
            }
            throw RipeError("No app named \"\(query)\" in /Applications or ~/Applications.")
        }
        if json {
            let apps = matches.map(JSONReport.App.init)
            print(try JSONReport.encode(apps.count == 1 ? AnyEncodable(apps[0]) : AnyEncodable(apps)))
        } else {
            let renderer = ReportRenderer(terminal: .current(), tools: .find())
            print(matches.map(renderer.renderWhy).joined(separator: "\n\n"))
            if let note = renderer.staleNote(report) { print("\n" + note) }
        }
    }
}

struct RipeError: Error, CustomStringConvertible {
    var description: String
    init(_ description: String) { self.description = description }
}

/// Finds apps by what a person would type: the Finder name, a bundle ID, or a unique prefix.
struct AppQuery: Sendable {
    /// For names: without a trailing `.app` (`OBS.app` → `obs`).
    let text: String
    /// For bundle IDs: as typed, lowercased. A bundle ID can end in `.app` (`com.objective-see.lulu.app`).
    let raw: String

    /// Several words meant as one name: `ripe pick LM Studio`. When some word on its own matches no
    /// app but all of them together do, they're one app; otherwise each word is its own app.
    static func resolve(_ words: [String], in reports: [AppReport]) -> [AppQuery] {
        let separate = words.map(AppQuery.init)
        guard words.count > 1 else { return separate }
        let together = AppQuery(words.joined(separator: " "))
        let unmatched = separate.contains { $0.best(reports).isEmpty }
        return unmatched && !together.best(reports).isEmpty ? [together] : separate
    }

    /// A trailing `.app` is the bundle's extension; one inside the text is part of a bundle ID
    /// (`com.apple.dt.Xcode`).
    init(_ text: String) {
        let lowered = text.lowercased()
        self.raw = lowered
        self.text = lowered.hasSuffix(".app") ? String(lowered.dropLast(4)) : lowered
    }

    func matches(bundleID: String) -> Bool {
        let id = bundleID.lowercased()
        return id == raw || id == text
    }

    func matches(_ app: InstalledApp) -> Bool {
        matches(name: app.name) || matches(bundleID: app.bundleID)
    }

    func matches(name: String) -> Bool {
        name.lowercased().hasPrefix(text)
    }

    /// The bundle ID exactly as typed wins, then an exact name or bundle ID, then prefix matches.
    func best(_ reports: [AppReport]) -> [AppReport] {
        let typed = reports.filter { $0.app.bundleID.lowercased() == raw }
        if !typed.isEmpty { return typed }
        let exact = reports.filter { $0.app.name.lowercased() == text || matches(bundleID: $0.app.bundleID) }
        return exact.isEmpty ? reports.filter { matches($0.app) } : exact
    }
}

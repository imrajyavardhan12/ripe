import Foundation
import RipeCore

/// Human-readable output. Pure: takes a report, returns a string.
struct ReportRenderer {
    var terminal: Terminal
    /// brew and mas as `ripe pick` would find them, so "Update with" says what pick would do.
    var tools = HandOffTools(brew: nil, mas: nil)

    // MARK: ripe

    func renderOutdated(_ report: Report) -> String {
        let outdated = report.outdated
        guard !outdated.isEmpty else {
            let lines = [
                terminal.style(
                    "Nothing ripe. All \(report.current.count) apps with a known version are up to date.", .green),
                footer(report),
            ]
            return lines.joined(separator: "\n")
        }
        var table = TextTable(header: ["App", "Installed", "Latest", "Source", "Update with"])
        for item in outdated {
            guard case .outdated(let release) = item.verdict else { continue }
            let (installed, latest) = versions(item.app.version, release)
            table.rows.append([
                terminal.style(item.app.name, .bold), installed, terminal.style(latest, .green),
                release.source.displayName, terminal.style(updateWith(item, release), .dim),
            ])
        }
        return table.render(terminal: terminal) + "\n\n" + footer(report)
    }

    // MARK: ripe --all

    func renderAll(_ report: Report) -> String {
        var table = TextTable(header: ["App", "Installed", "Latest", "Status", "Source"])
        for item in report.apps {
            let release = item.verdict.release
            let (installed, latest) = release.map { versions(item.app.version, $0) } ?? (item.app.version.display, "—")
            table.rows.append([
                item.app.name, installed, latest, status(item.verdict), release?.source.displayName ?? "—",
            ])
        }
        return table.render(terminal: terminal) + "\n\n" + footer(report, hintAll: false)
    }

    // MARK: ripe why

    func renderWhy(_ item: AppReport) -> String {
        let app = item.app
        let build = app.version.build.map { $0 == app.version.short ? "" : " (\($0))" } ?? ""
        var lines = [
            "\(terminal.style(app.name, .bold)) \(app.version.display)\(build)  \(terminal.style(Self.displayPath(app.url), .dim))",
            "\(app.bundleID)",
            "",
            "\(status(item.verdict)): \(item.explanation)",
            "Updates through: \(updateChannel(item))",
        ]
        if case .plan(let plan) = Planner.decide(item, tools: tools) {
            if case .manual(let reason, _) = plan.method {
                lines.append("With ripe pick: not automatic, because \(reason)")
            } else {
                lines.append("With ripe pick: \(PickRenderer(terminal: terminal).how(plan.method, tools: tools))")
            }
        }
        lines += [
            "",
            terminal.style("Sources, most authoritative first:", .bold),
        ]
        if let catalog = app.catalog {
            lines.append("  \(terminal.style("◆", .yellow)) orchard    \(catalog.changes.joined(separator: "; "))")
        }
        if item.evidence.isEmpty {
            lines.append("  none apply. Ripe can't check this app yet; an orchard catalog entry would fix that.")
        }
        for evidence in item.evidence {
            let name = evidence.source.displayName.padding(toLength: 10, withPad: " ", startingAt: 0)
            switch evidence.outcome {
            case .found(let release, let confidence, let note):
                let build = release.build.map { " (build \($0))" } ?? ""
                let marker = evidence.decisive ? terminal.style("✓", .green) : terminal.style("·", .dim)
                let details = [note, "\(confidence) confidence", evidence.decisive ? "decided" : "not needed"]
                    .compactMap { $0 }.joined(separator: " · ")
                lines.append("  \(marker) \(name) \(release.version)\(build)  \(terminal.style(details, .dim))")
            case .failed(let message):
                lines.append("  \(terminal.style("✗", .red)) \(name) \(message)")
            case .notApplicable:
                continue
            }
        }
        if let notes = app.catalog?.entry.notes {
            lines += ["", "Note: \(notes)"]
        }
        if let url = item.verdict.release?.pageURL {
            lines += ["", "More: \(url.absoluteString)"]
        }
        return lines.joined(separator: "\n")
    }

    func renderSkipped(_ skipped: SkippedBundle) -> String {
        let name = skipped.url.deletingPathExtension().lastPathComponent
        let reason =
            switch skipped.reason {
            case .appleSystemApp: "it's part of macOS and updates with the system (Software Update)."
            case .safariWebApp: "it's a Safari web app; it always runs the live website."
            case .setapp: "it's managed by Setapp, which keeps it updated."
            case .installer: "it looks like an installer or uninstaller, not the app itself."
            case .missingBundleID: "its Info.plist has no bundle identifier."
            case .missingVersion: "its Info.plist declares no version."
            case .unreadableInfoPlist: "its Info.plist couldn't be read."
            }
        return
            "\(terminal.style(name, .bold)) isn't checked: \(reason)\n\(terminal.style(Self.displayPath(skipped.url), .dim))"
    }

    // MARK: Pieces

    private func footer(_ report: Report, hintAll: Bool = true) -> String {
        let seconds = Double(report.duration.components.seconds) + Double(report.duration.components.attoseconds) / 1e18
        var parts = ["\(report.outdated.count) ripe", "\(report.current.count) up to date"]
        if !report.unknown.isEmpty { parts.append("\(report.unknown.count) unknown") }
        if !report.skippedByUser.isEmpty { parts.append("\(report.skippedByUser.count) skipped") }
        parts.append(String(format: "%.1fs", seconds))
        var lines = [terminal.style(parts.joined(separator: " · "), .dim)]
        var hints = ["`ripe why <app>` explains any result"]
        if hintAll { hints.append("`ripe --all` lists every app") }
        lines.append(terminal.style(hints.joined(separator: "; ") + ".", .dim))
        if let note = staleNote(report) { lines.append(note) }
        return lines.joined(separator: "\n")
    }

    /// Says when some answers came from an expired cached copy because a refresh failed.
    func staleNote(_ report: Report) -> String? {
        guard let stale = report.staleData else { return nil }
        let seconds = max(0, report.generatedAt.timeIntervalSince(stale.since))
        let age =
            switch seconds {
            case ..<3600: Self.count(max(1, Int(seconds / 60)), "minute")
            case ..<(48 * 3600): Self.count(Int(seconds / 3600), "hour")
            default: Self.count(Int(seconds / 86400), "day")
            }
        if stale.offline {
            return terminal.style(
                "Offline: answers come from data saved \(age) ago and may miss a newer release. "
                    + "Run `ripe` again when online.", .yellow)
        }
        func list(_ items: [String]) -> String {
            items.prefix(3).joined(separator: ", ") + (items.count > 3 ? " and \(items.count - 3) more" : "")
        }
        let answered = stale.errors.sorted { $0.key < $1.key }.map { host, error in
            switch error {
            case .status(let code): "\(host) answered HTTP \(code)"
            case .insecureURL: "\(host) failed (refused insecure URL)"  // never the URL's path or query
            default: "\(host) failed (\(error))"
            }
        }
        let causes = [
            stale.hosts.isEmpty ? nil : "Couldn't reach \(list(stale.hosts))",
            answered.isEmpty ? nil : list(answered),
        ].compactMap { $0 }.joined(separator: ", and ")
        return terminal.style(
            "\(causes), so answers from there come from data saved \(age) ago and may miss a newer release.",
            .yellow)
    }

    private static func count(_ number: Int, _ unit: String) -> String {
        "\(number) \(unit)\(number == 1 ? "" : "s")"
    }

    /// Shows build numbers only when the visible versions are equal but builds differ.
    private func versions(_ installed: AppVersion, _ release: Release) -> (String, String) {
        let installedText = installed.display
        guard installedText == release.version, let build = release.build, let installedBuild = installed.build,
            build != installedBuild
        else { return (installedText, release.version) }
        return ("\(installedText) (\(installedBuild))", "\(release.version) (\(build))")
    }

    private func status(_ verdict: Verdict) -> String {
        switch verdict {
        case .outdated: terminal.style("ripe", .yellow)
        case .current: terminal.style("up to date", .green)
        case .unknown(let reason): terminal.style(Self.describe(reason), .dim)
        case .skippedByUser(_, .always): terminal.style("skipped (always)", .dim)
        case .skippedByUser(_, .version(let version)): terminal.style("skipped \(version)", .dim)
        }
    }

    /// Paths under the home folder as `~/…`: tidier, and pasting `ripe why` into a bug report
    /// doesn't reveal the username.
    static func displayPath(_ url: URL, home: String = FileManager.default.homeDirectoryForCurrentUser.path) -> String {
        let path = url.path
        guard path == home || path.hasPrefix(home + "/") else { return path }
        return "~" + path.dropFirst(home.count)
    }

    static func describe(_ reason: UnknownReason) -> String {
        switch reason {
        case .noSource: "unknown: no update source"
        case .sourcesFailed: "unknown: source failed"
        case .incomparable: "unknown: versions not comparable"
        case .lowConfidence: "unknown: possible update, weak match"
        case .requiresNewerMacOS(let release): "needs macOS \(release.minimumSystemVersion ?? "newer")"
        }
    }

    /// What `ripe pick` would do, from the same planner, so the list and the plan never disagree.
    private func updateWith(_ item: AppReport, _ release: Release) -> String {
        guard case .plan(let plan) = Planner.decide(item, tools: tools) else { return "—" }
        switch plan.method {
        case .homebrew(let token): return "brew upgrade --cask \(token)"
        case .appStore: return "App Store"
        case .direct: return item.managedBy == .selfUpdating ? "ripe pick, or the app" : "ripe pick"
        case .manual(_, let url):
            if item.managedBy == .selfUpdating { return "the app's updater" }
            return (url ?? release.pageURL)?.host().map { "download from \($0)" } ?? "the vendor's website"
        }
    }

    private func updateChannel(_ item: AppReport) -> String {
        switch item.managedBy {
        case .appStore: "the Mac App Store"
        case .homebrew(let token): "Homebrew (brew upgrade --cask \(token))"
        case .selfUpdating: "its own built-in updater (runs when the app is open)"
        case .none: "manual download"
        }
    }
}

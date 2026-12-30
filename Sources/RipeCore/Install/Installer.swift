import Foundation

public enum InstallOutcome: Sendable, Hashable {
    /// Replaced by Ripe. The previous version is in the Trash.
    case updated(to: AppVersion, previousVersionAt: URL, relaunched: Bool)
    /// Brew or mas did the update. `restart`: the copy that was open during the update is still
    /// running the old version, since brew and mas replace the bundle without quitting the app.
    case handedOff(String, restart: String? = nil)
    /// A person has to finish it (App Store button, manual download).
    case needsYou(String)
}

/// Runs install plans. Every step that could hurt an app comes after every check that could
/// refuse it, so a refusal always means "nothing was changed".
public struct Installer: Sendable {
    public struct Environment: Sendable {
        public var downloader: any Downloader
        public var runner: any ProcessRunner
        public var signatures: any CodeSignatureChecking
        public var apps: any RunningAppControl
        public var trash: any Trash
        public var tools: HandOffTools
        public var machine: Machine
        /// Scratch space for downloads, emptied after each install.
        public var workDirectory: URL
        public var journalDirectory: URL

        public init(
            downloader: any Downloader, runner: any ProcessRunner, signatures: any CodeSignatureChecking,
            apps: any RunningAppControl, trash: any Trash, tools: HandOffTools, machine: Machine,
            workDirectory: URL, journalDirectory: URL
        ) {
            self.downloader = downloader
            self.runner = runner
            self.signatures = signatures
            self.apps = apps
            self.trash = trash
            self.tools = tools
            self.machine = machine
            self.workDirectory = workDirectory
            self.journalDirectory = journalDirectory
        }

        /// Where interrupted updates are recorded until `recoverInterrupted()` settles them.
        public static var defaultJournalDirectory: URL {
            let support =
                FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? FileManager.default.homeDirectoryForCurrentUser.appending(path: "Library/Application Support")
            return support.appending(path: "ripe/journal", directoryHint: .isDirectory)
        }

        public static func live(machine: Machine = .current()) -> Environment {
            let runner = LiveProcessRunner()
            let cache = DiskCache.defaultDirectory()
            return Environment(
                downloader: URLSessionDownloader(), runner: runner,
                signatures: LiveCodeSignatureChecker(runner: runner), apps: WorkspaceAppControl(),
                trash: SystemTrash(), tools: .find(), machine: machine,
                workDirectory: cache.appending(path: "downloads", directoryHint: .isDirectory),
                journalDirectory: defaultJournalDirectory
            )
        }
    }

    public var environment: Environment

    public init(environment: Environment) {
        self.environment = environment
    }

    var replacer: Replacer { Replacer(trash: environment.trash, journalDirectory: environment.journalDirectory) }

    /// Undo or finish updates a crash interrupted. Run before any new install.
    public func recoverInterrupted() -> [String] { replacer.recoverInterrupted() }

    public func run(_ plan: InstallPlan, progress: @Sendable (String) -> Void = { _ in }) async throws -> InstallOutcome
    {
        switch plan.method {
        case .homebrew(let token):
            return try await handOffToHomebrew(plan, token: token, progress: progress)
        case .appStore(let id):
            return try await handOffToAppStore(plan, id: id, progress: progress)
        case .direct(let download):
            return try await install(plan, download: download, progress: progress)
        case .manual(let reason, let url):
            return .needsYou(
                [reason, url.map { "get it from \($0.absoluteString)" }].compactMap { $0 }.joined(separator: "; "))
        }
    }

    // MARK: Hand-offs

    private func handOffToHomebrew(_ plan: InstallPlan, token: String, progress: (String) -> Void) async throws
        -> InstallOutcome
    {
        guard let brew = environment.tools.brew else {
            throw InstallError(.handOff, "`brew` isn't available")
        }
        let before = await openCopy(of: plan.app)
        // --greedy: an explicitly named auto-updating cask is still skipped without it.
        progress("brew upgrade --cask --greedy \(token)")
        let result = try await environment.runner.run(
            brew, ["upgrade", "--cask", "--greedy", token], interactive: true)
        guard result.succeeded else {
            throw InstallError(.handOff, "`brew upgrade --cask \(token)` failed (exit \(result.status))")
        }
        let now = BundleInfo(url: plan.app.url)
        return .handedOff(
            "Homebrew updated it to \(now?.version.display ?? "the latest version")",
            restart: await restartNotice(plan.app, before: before, now: now))
    }

    private func handOffToAppStore(_ plan: InstallPlan, id: Int?, progress: (String) -> Void) async throws
        -> InstallOutcome
    {
        if let mas = environment.tools.mas, let id {
            let before = await openCopy(of: plan.app)
            progress("mas upgrade \(id)")
            let result = try await environment.runner.run(mas, ["upgrade", String(id)], interactive: true)
            guard result.succeeded else {
                throw InstallError(.handOff, "`mas upgrade \(id)` failed (exit \(result.status))")
            }
            return .handedOff(
                "updated through the App Store (mas)",
                restart: await restartNotice(plan.app, before: before, now: BundleInfo(url: plan.app.url)))
        }
        let page = id.map { "macappstore://apps.apple.com/app/id\($0)" } ?? "macappstore://showUpdatesPage"
        _ = try? await environment.runner.run(URL(filePath: "/usr/bin/open"), [page])
        return .needsYou("opened the App Store; click Update there (or `brew install mas` to let Ripe do it)")
    }

    /// The app's processes and the bundle on disk right before a hand-off. Not the scan's version:
    /// the app may have updated itself since (while the person answered the prompt, or during
    /// earlier picks), and that's no change of brew's or mas's.
    private struct OpenCopy {
        var processes: Set<Int32>
        var onDisk: BundleInfo?
    }

    private func openCopy(of app: InstalledApp) async -> OpenCopy {
        // Processes, then the bundle: keep this order. If the app updates itself and reopens just
        // as Ripe looks, the new process is paired with the new version, so no notice. Read the
        // other way round, it would be paired with the version before and blamed on brew.
        let processes = await environment.apps.processes(of: app)
        return OpenCopy(processes: processes, onDisk: BundleInfo(url: app.url))
    }

    /// After brew or mas: a process that was open before the update and is still running started
    /// from the old bundle, so the new version only takes effect once it's reopened. Said only when
    /// the hand-off really changed the bundle on disk and that same process is still there, so an
    /// app the update quit, or one that reopened itself, gets no notice.
    private func restartNotice(_ app: InstalledApp, before: OpenCopy, now: BundleInfo?) async -> String? {
        func isTheApp(_ info: BundleInfo) -> Bool { info.bundleID.lowercased() == app.bundleID.lowercased() }
        guard !before.processes.isEmpty, let then = before.onDisk, let now, isTheApp(then), isTheApp(now),
            now.version != then.version
        else { return nil }
        let stillOpen = before.processes.intersection(await environment.apps.processes(of: app))
        guard !stillOpen.isEmpty else { return nil }
        return
            "\(app.name) is still running the version from before the update; quit and reopen it to use \(now.version.display)"
    }

    // MARK: Direct install

    private func install(_ plan: InstallPlan, download: Download, progress: (String) -> Void) async throws
        -> InstallOutcome
    {
        let app = plan.app
        let unchanged = "Nothing was changed."

        // Who made the installed app is the anchor for everything else.
        let installedIdentity: SigningIdentity
        do {
            installedIdentity = try environment.signatures.identity(of: app.url)
        } catch {
            throw InstallError(.verify, "couldn't read who signed the installed app. \(unchanged)")
        }
        guard let teamID = installedIdentity.teamID, !installedIdentity.isAdHoc else {
            throw InstallError(
                .verify,
                "the installed app isn't signed by an identified developer, so Ripe can't confirm an update comes from the same one. \(unchanged)"
            )
        }

        let workspace = environment.workDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: workspace) }

        progress("downloading \(download.url.host() ?? download.url.absoluteString)")
        let archive = try await environment.downloader.fetch(download, into: workspace)

        guard let integrity = download.integrity else {
            throw InstallError(.integrity, "no checksum or signature to verify the download. \(unchanged)")
        }
        progress(integrity.isEdDSA ? "verifying EdDSA signature" : "verifying SHA-256")
        try Integrity.verify(archive, against: integrity, publicKey: app.signals.sparklePublicEDKey)

        progress("unpacking")
        let newApp = try await Unpacker(runner: environment.runner)
            .extractApp(from: archive, bundleID: app.bundleID, workspace: workspace)

        guard let newInfo = BundleInfo(url: newApp) else {
            throw InstallError(.verify, "the downloaded app has no readable Info.plist. \(unchanged)")
        }
        let comparison = VersionMatcher.compare(
            app.version,
            with: Release(
                version: newInfo.version.short ?? newInfo.version.display, build: newInfo.version.build,
                source: plan.release.source, comparison: plan.release.comparison))
        guard comparison.order == .older else {
            throw InstallError(
                .verify,
                "the download is \(newInfo.version.display), which isn't newer than the installed \(app.version.display). \(unchanged)"
            )
        }

        progress("checking code signature and Team ID")
        let newIdentity = try environment.signatures.validatedIdentity(of: newApp)
        guard newIdentity.teamID == teamID, !newIdentity.isAdHoc else {
            throw InstallError(
                .verify,
                "Team ID mismatch: the installed app is signed by \(teamID), the download by \(newIdentity.teamID ?? "nobody"). Not installing. \(unchanged)"
            )
        }
        if await environment.signatures.passesGatekeeper(app.url),
            await !environment.signatures.passesGatekeeper(newApp)
        {
            throw InstallError(
                .verify,
                "Gatekeeper accepts the installed app but rejects the download (not notarized or revoked). \(unchanged)"
            )
        }
        guard Self.runs(newApp, on: environment.machine.architecture, replacing: app.url) else {
            throw InstallError(
                .verify,
                "the download doesn't run natively on this Mac's processor, but the installed version does. \(unchanged)"
            )
        }

        // The plan was made from the bundle as it was then. An app that updated itself since
        // could be downgraded by this download, so the bundle on disk must still be the one
        // scanned, field for field (the Info.plist fields, not `app.version`, which orchard may
        // read from elsewhere). Checked before quitting, so an app that updated itself during the
        // download isn't interrupted, and again after, for one that updated as it quit. An
        // updater that swaps the bundle only after the app has exited can still race this.
        try checkUnchanged(app, unchanged: unchanged)

        let wasRunning = await environment.apps.isRunning(app)
        if wasRunning {
            progress("quitting \(app.name)")
            guard await environment.apps.quit(app, timeout: .seconds(20)) else {
                throw InstallError(
                    .quit, "\(app.name) didn't quit (it may have unsaved work). Quit it and try again. \(unchanged)")
            }
        }

        let trashed: URL
        do {
            try checkUnchanged(app, unchanged: unchanged)
            progress("replacing (old version → Trash)")
            trashed = try replacer.replace(app.url, with: newApp)
        } catch {
            // Ripe quit the app; whatever stopped the update, reopen it, but only if what's there is
            // still that app (same bundle ID, any version): a different bundle is never launched.
            if wasRunning, BundleInfo(url: app.url)?.bundleID.lowercased() == app.bundleID.lowercased() {
                await environment.apps.launch(app.url)
            }
            throw error
        }

        let installed = BundleInfo(url: app.url)?.version ?? newInfo.version
        if wasRunning { await environment.apps.launch(app.url) }
        return .updated(to: installed, previousVersionAt: trashed, relaunched: wasRunning)
    }

    /// Throws unless the bundle on disk is still the one the plan was made from.
    private func checkUnchanged(_ app: InstalledApp, unchanged: String) throws {
        func describe(_ version: AppVersion) -> String {
            [version.short, version.build.map { "(\($0))" }].compactMap { $0 }.joined(separator: " ")
        }
        let now = BundleInfo(url: app.url)
        guard let now, now.bundleID.lowercased() == app.bundleID.lowercased(), now.version == app.bundleVersion else {
            let found = now.map { describe($0.version) } ?? "gone"
            throw InstallError(
                .verify,
                "\(app.name) changed since the plan (it was \(describe(app.bundleVersion)), now \(found)). \(unchanged) Run `ripe` again to see where it stands."
            )
        }
    }

    /// The update must run natively, unless the installed version didn't either (an Intel-only
    /// app on Apple silicon may stay Intel-only, but a native app must never become emulated).
    static func runs(_ bundle: URL, on architecture: Machine.Architecture, replacing installed: URL) -> Bool {
        func architectures(_ url: URL) -> [Int]? { Bundle(url: url)?.executableArchitectures?.map(\.intValue) }
        // No executable info (rare, script-based apps): let the signature checks speak for it.
        guard let new = architectures(bundle), !new.isEmpty else { return true }
        let native = architecture == .arm64 ? NSBundleExecutableArchitectureARM64 : NSBundleExecutableArchitectureX86_64
        if new.contains(native) { return true }
        let installedIsNative = architectures(installed)?.contains(native) ?? true
        return !installedIsNative && new.contains(NSBundleExecutableArchitectureX86_64)
    }
}

extension Download.Integrity {
    public var isEdDSA: Bool { if case .edDSA = self { true } else { false } }
}

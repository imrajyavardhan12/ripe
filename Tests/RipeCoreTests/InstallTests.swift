import CryptoKit
import Foundation
import Testing

@testable import RipeCore

struct IntegrityTests {
    @Test func sha256MatchAndMismatch() throws {
        let sandbox = try Sandbox()
        defer { sandbox.remove() }
        let file = sandbox.url("archive.zip")
        try Data("hello".utf8).write(to: file)
        let digest = "2cf24dba5fb0a30e26e83b2ac5b9e29e1b161e5c1fa7425e73043362938b9824"
        try Integrity.verify(file, against: .sha256(digest.uppercased()), publicKey: nil)
        #expect(throws: InstallError.self) {
            try Integrity.verify(file, against: .sha256(String(repeating: "0", count: 64)), publicKey: nil)
        }
    }

    @Test func edDSAUsesTheInstalledAppsKey() throws {
        let sandbox = try Sandbox()
        defer { sandbox.remove() }
        let file = sandbox.url("archive.zip")
        let data = Data("the real archive".utf8)
        try data.write(to: file)
        let (publicKey, signature) = try TestKeys.sign(data)

        try Integrity.verify(file, against: .edDSA(signature: signature), publicKey: publicKey)

        // Tampered bytes, a different key, and a missing key all refuse.
        try Data("tampered archive".utf8).write(to: file)
        #expect(throws: InstallError.self) {
            try Integrity.verify(file, against: .edDSA(signature: signature), publicKey: publicKey)
        }
        try data.write(to: file)
        let (otherKey, _) = try TestKeys.sign(data)
        #expect(throws: InstallError.self) {
            try Integrity.verify(file, against: .edDSA(signature: signature), publicKey: otherKey)
        }
        #expect(throws: InstallError.self) {
            try Integrity.verify(file, against: .edDSA(signature: signature), publicKey: nil)
        }
        #expect(throws: InstallError.self) {
            try Integrity.verify(file, against: .edDSA(signature: "%%%"), publicKey: publicKey)
        }
    }
}

/// One at a time: parallel `hdiutil create` and `attach` runs make the disk image service refuse
/// ("Resource temporarily unavailable"), on CI runners and on Macs alike.
@Suite(.serialized)
struct UnpackerTests {
    @Test func detectsArchivesByContent() async throws {
        let sandbox = try Sandbox()
        defer { sandbox.remove() }
        let app = try sandbox.app("src/Tool.app", version: "2.0")
        // No extension, like real download URLs (`…/stable`).
        #expect(try Unpacker.kind(of: try await sandbox.zip(app, to: "stable")) == .zip)
        #expect(try Unpacker.kind(of: try await sandbox.diskImage(app, to: "tool.dmg")) == .diskImage)

        let pkg = sandbox.url("x.pkg")
        try Data("xar!rest".utf8).write(to: pkg)
        #expect(try Unpacker.kind(of: pkg) == .installerPackage)

        let junk = sandbox.url("junk")
        try Data("<html>nope</html>".utf8).write(to: junk)
        #expect(try Unpacker.kind(of: junk) == .unknown)
    }

    /// Fails the first `busy` mounts the way a busy disk image service does, then runs for real.
    actor BusyDiskImages: ProcessRunner {
        var busy: Int
        let message: String
        private(set) var attaches = 0
        init(busy: Int, message: String = "hdiutil: attach failed - Resource temporarily unavailable") {
            self.busy = busy
            self.message = message
        }
        func run(_ executable: URL, _ arguments: [String], interactive: Bool) async throws -> ProcessResult {
            if arguments.first == "attach" {
                attaches += 1
                if busy > 0 {
                    busy -= 1
                    return ProcessResult(status: 1, output: "", errorOutput: message)
                }
            }
            return try await LiveProcessRunner().run(executable, arguments, interactive: interactive)
        }
    }

    @Test func aBusyDiskImageServiceIsRetried() async throws {
        let sandbox = try Sandbox()
        defer { sandbox.remove() }
        _ = try sandbox.app("src/Tool.app", bundleID: "dev.example.tool", version: "2.0")
        let image = try await sandbox.diskImage(sandbox.url("src"), to: "tool.dmg")

        let busy = BusyDiskImages(busy: 2)
        let app = try await Unpacker(runner: busy, busyRetryDelay: .milliseconds(10))
            .extractApp(from: image, bundleID: "dev.example.tool", workspace: sandbox.url("work"))
        #expect(app.lastPathComponent == "Tool.app")
        // Both simulated refusals were retried past; the real hdiutil may itself need another try.
        #expect(await busy.busy == 0)
        #expect(await busy.attaches >= 3)

        // Busy every time: it gives up after four tries with hdiutil's own words.
        let always = BusyDiskImages(busy: 99)
        let error = try await #require(throws: InstallError.self) {
            try await Unpacker(runner: always, busyRetryDelay: .milliseconds(10))
                .extractApp(from: image, bundleID: "dev.example.tool", workspace: sandbox.url("work2"))
        }
        #expect(error.message.contains("Resource temporarily unavailable"))
        #expect(await always.attaches == 4)

        // Any other failure (a license prompt) is final at once.
        let license = BusyDiskImages(busy: 99, message: "hdiutil: attach failed - license agreement declined")
        await #expect(throws: InstallError.self) {
            try await Unpacker(runner: license, busyRetryDelay: .milliseconds(10))
                .extractApp(from: image, bundleID: "dev.example.tool", workspace: sandbox.url("work3"))
        }
        #expect(await license.attaches == 1)
    }

    /// GrandPerspective 3.8.1's DMG starts with bzip2 bytes; it was once mistaken for a tarball.
    @Test func diskImageTrailerWinsOverCompressedHead() throws {
        let sandbox = try Sandbox()
        defer { sandbox.remove() }
        var bytes = Data("BZh91AY&SY".utf8) + Data(count: 2000)
        var trailer = Data("koly".utf8)
        trailer.append(Data(count: 508))
        bytes.append(trailer)
        let file = sandbox.url("image")
        try bytes.write(to: file)
        #expect(try Unpacker.kind(of: file) == .diskImage)
    }

    @Test(arguments: ["zip", "dmg", "tgz"])
    func extractsTheMatchingApp(format: String) async throws {
        let sandbox = try Sandbox()
        defer { sandbox.remove() }
        let app = try sandbox.app("src/Tool.app", version: "2.0")
        try sandbox.app("src/Uninstall Tool.app", bundleID: "dev.example.uninstaller", version: "1.0")
        let archive: URL
        switch format {
        case "zip": archive = try await sandbox.zip(app, to: "tool.zip")
        case "dmg": archive = try await sandbox.diskImage(sandbox.url("src"), to: "tool.dmg")
        default:
            archive = sandbox.url("tool.tar.gz")
            _ = try await LiveProcessRunner().run(
                URL(filePath: "/usr/bin/tar"), ["-czf", archive.path, "-C", sandbox.url("src").path, "Tool.app"])
        }
        let extracted = try await Unpacker(runner: LiveProcessRunner())
            .extractApp(from: archive, bundleID: "dev.example.tool", workspace: sandbox.url("work-\(format)"))
        #expect(BundleInfo(url: extracted)?.version.short == "2.0")
        #expect(extracted.lastPathComponent == "Tool.app")
    }

    @Test func refusesPackagesAndMissingOrDuplicateApps() async throws {
        let sandbox = try Sandbox()
        defer { sandbox.remove() }
        let pkg = sandbox.url("update")
        try Data("xar!".utf8).write(to: pkg)
        await #expect(throws: InstallError.self) {
            try await Unpacker(runner: LiveProcessRunner()).extractApp(
                from: pkg, bundleID: "x.y", workspace: sandbox.url("w1"))
        }
        try sandbox.app("two/A.app", version: "1")
        try sandbox.app("two/B.app", version: "1")
        #expect(throws: InstallError.self) {
            try Unpacker.findApp(bundleID: "dev.example.tool", in: sandbox.url("two"))
        }
        #expect(throws: InstallError.self) { try Unpacker.findApp(bundleID: "other.app", in: sandbox.url("two")) }
    }
}

/// Trashes, then occupies the path so neither the new version nor the restore can move in.
private struct SquattingTrash: Trash {
    var folder: URL
    func trash(_ url: URL) throws -> URL {
        let moved = try FolderTrash(folder: folder).trash(url)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        try Data().write(to: url.appending(path: "squatter"))
        return moved
    }
}

struct ReplacerTests {
    @Test func swapsBundlesAndKeepsTheOldOneInTheTrash() throws {
        let sandbox = try Sandbox()
        defer { sandbox.remove() }
        let installed = try sandbox.app("Applications/Tool.app", version: "1.0")
        let new = try sandbox.app("work/Tool.app", version: "2.0")
        let replacer = Replacer(
            trash: FolderTrash(folder: sandbox.url("Trash")), journalDirectory: sandbox.url("journal"))

        let trashed = try replacer.replace(installed, with: new)

        #expect(BundleInfo(url: installed)?.version.short == "2.0")
        #expect(BundleInfo(url: trashed)?.version.short == "1.0")
        #expect(try FileManager.default.contentsOfDirectory(atPath: sandbox.url("Applications").path) == ["Tool.app"])
        #expect((try? FileManager.default.contentsOfDirectory(atPath: sandbox.url("journal").path)) ?? [] == [])
    }

    @Test func failedTrashChangesNothing() throws {
        struct BrokenTrash: Trash {
            func trash(_ url: URL) throws -> URL { throw CocoaError(.fileWriteNoPermission) }
        }
        let sandbox = try Sandbox()
        defer { sandbox.remove() }
        let installed = try sandbox.app("Applications/Tool.app", version: "1.0")
        let new = try sandbox.app("work/Tool.app", version: "2.0")
        let replacer = Replacer(trash: BrokenTrash(), journalDirectory: sandbox.url("journal"))

        #expect(throws: InstallError.self) { try replacer.replace(installed, with: new) }
        #expect(BundleInfo(url: installed)?.version.short == "1.0")
        #expect(try FileManager.default.contentsOfDirectory(atPath: sandbox.url("Applications").path) == ["Tool.app"])
    }

    @Test func reportsWhereTheOldVersionIsWhenRestoreFails() throws {
        let sandbox = try Sandbox()
        defer { sandbox.remove() }
        let installed = try sandbox.app("Applications/Tool.app", version: "1.0")
        let new = try sandbox.app("work/Tool.app", version: "2.0")
        let replacer = Replacer(
            trash: SquattingTrash(folder: sandbox.url("Trash")), journalDirectory: sandbox.url("journal"))

        let error = try #require(throws: InstallError.self) { try replacer.replace(installed, with: new) }
        #expect(error.message.contains("old version is in the Trash"))
        // The journal stays, so the next run can still recover.
        #expect(try FileManager.default.contentsOfDirectory(atPath: sandbox.url("journal").path).count == 1)
    }

    @Test func failedRollbackKeepsTheVerifiedCopy() throws {
        let files = FileManager.default
        let sandbox = try Sandbox()
        defer { sandbox.remove() }
        let installed = try sandbox.app("Applications/Tool.app", version: "1.0")
        let new = try sandbox.app("work/Tool.app", version: "2.0")
        let replacer = Replacer(
            trash: SquattingTrash(folder: sandbox.url("Trash")), journalDirectory: sandbox.url("journal"))

        let error = try #require(throws: InstallError.self) { try replacer.replace(installed, with: new) }
        let staged = try #require(
            try files.contentsOfDirectory(atPath: sandbox.url("Applications").path).first {
                $0.hasPrefix(".Tool.ripe-")
            })
        #expect(BundleInfo(url: sandbox.url("Applications/\(staged)"))?.version.short == "2.0")
        #expect(error.message.contains(staged))

        // The squatter leaves and the Trash is emptied: the verified new copy is all that's left.
        try files.removeItem(at: installed)
        try files.removeItem(at: sandbox.url("Trash"))
        let actions = replacer.recoverInterrupted()
        #expect(actions.contains { $0.contains("finished an interrupted update of Tool.app") })
        #expect(BundleInfo(url: installed)?.version.short == "2.0")
        #expect(try files.contentsOfDirectory(atPath: sandbox.url("journal").path) == [])
    }

    @Test func somethingElseInTheAppsPlaceKeepsBothCopies() throws {
        let files = FileManager.default
        let sandbox = try Sandbox()
        defer { sandbox.remove() }
        let installed = try sandbox.app("Applications/Tool.app", version: "1.0")
        let new = try sandbox.app("work/Tool.app", version: "2.0")
        let replacer = Replacer(
            trash: SquattingTrash(folder: sandbox.url("Trash")), journalDirectory: sandbox.url("journal"))
        _ = try? replacer.replace(installed, with: new)
        let staged = try #require(
            try files.contentsOfDirectory(atPath: sandbox.url("Applications").path).first {
                $0.hasPrefix(".Tool.ripe-")
            })

        // The squatter isn't the app: nothing is thrown away, and the user is told where both are.
        let actions = replacer.recoverInterrupted()
        #expect(actions.contains { $0.contains("isn't the app") && $0.contains(staged) && $0.contains("Trash") })
        #expect(BundleInfo(url: sandbox.url("Applications/\(staged)"))?.version.short == "2.0")
        #expect(try files.contentsOfDirectory(atPath: sandbox.url("journal").path).count == 1)

        // The app itself turns up (its own updater won the race): the kept copy is no longer needed.
        try files.removeItem(at: installed)
        _ = try sandbox.app("Applications/Tool.app", version: "2.1")
        let later = replacer.recoverInterrupted()
        #expect(later.contains { $0.contains("Tool.app is in place") })
        #expect(!files.fileExists(atPath: sandbox.url("Applications/\(staged)").path))
        #expect(try files.contentsOfDirectory(atPath: sandbox.url("journal").path) == [])
    }

    @Test func aBundleIDThatDiffersOnlyInCaseIsTheApp() throws {
        // Bundle IDs are case-insensitive on macOS, and the unpacker accepts a case-only change.
        let sandbox = try Sandbox()
        defer { sandbox.remove() }
        let journal = sandbox.url("journal")
        try FileManager.default.createDirectory(at: journal, withIntermediateDirectories: true)
        let app = try sandbox.app("Applications/Tool.app", bundleID: "dev.example.Tool", version: "1.0")
        let staged = try sandbox.app("Applications/.Tool.ripe-1.app", bundleID: "dev.example.tool", version: "2.0")
        let entry = Replacer.JournalEntry(appPath: app.path, stagedPath: staged.path)
        try JSONEncoder().encode(entry).write(to: journal.appending(path: "tool.json"))
        let replacer = Replacer(trash: FolderTrash(folder: sandbox.url("Trash")), journalDirectory: journal)

        let actions = replacer.recoverInterrupted()
        #expect(!actions.contains { $0.contains("isn't the app") })
        #expect(try FileManager.default.contentsOfDirectory(atPath: journal.path) == [])
    }

    @Test func anUnreadableKeptCopyIsNeverThrownAway() throws {
        // Nothing to tell the app from something else by: keep the staged copy.
        let sandbox = try Sandbox()
        defer { sandbox.remove() }
        let journal = sandbox.url("journal")
        try FileManager.default.createDirectory(at: journal, withIntermediateDirectories: true)
        let staged = sandbox.url("Applications/.Tool.ripe-1.app")
        try FileManager.default.createDirectory(at: staged, withIntermediateDirectories: true)
        let occupant = sandbox.url("Applications/Tool.app")
        try FileManager.default.createDirectory(at: occupant, withIntermediateDirectories: true)
        let entry = Replacer.JournalEntry(appPath: occupant.path, stagedPath: staged.path)
        try JSONEncoder().encode(entry).write(to: journal.appending(path: "tool.json"))
        let replacer = Replacer(trash: FolderTrash(folder: sandbox.url("Trash")), journalDirectory: journal)

        let actions = replacer.recoverInterrupted()
        #expect(actions.contains { $0.contains("isn't the app") })
        #expect(FileManager.default.fileExists(atPath: staged.path))
        #expect(try FileManager.default.contentsOfDirectory(atPath: journal.path).count == 1)
    }

    @Test func aJournalWithNothingLeftToRestoreIsDropped() throws {
        let sandbox = try Sandbox()
        defer { sandbox.remove() }
        let journal = sandbox.url("journal")
        try FileManager.default.createDirectory(at: journal, withIntermediateDirectories: true)
        let entry = Replacer.JournalEntry(
            appPath: sandbox.url("gone/Tool.app").path, stagedPath: sandbox.url("gone/.Tool.ripe-1.app").path,
            trashedPath: sandbox.url("gone/Trash/Tool.app").path)
        try JSONEncoder().encode(entry).write(to: journal.appending(path: "tool.json"))
        let replacer = Replacer(trash: FolderTrash(folder: sandbox.url("Trash")), journalDirectory: journal)

        let actions = replacer.recoverInterrupted()
        #expect(actions.contains { $0.contains("Tool.app") && $0.contains("nothing is left") })
        #expect(try FileManager.default.contentsOfDirectory(atPath: journal.path) == [])
        #expect(replacer.recoverInterrupted() == [])
    }

    @Test func failedRecoveryKeepsTheStagedCopyAndJournalForRetry() throws {
        let sandbox = try Sandbox()
        defer { sandbox.remove() }
        let journal = sandbox.url("journal")
        try FileManager.default.createDirectory(at: journal, withIntermediateDirectories: true)
        let record = journal.appending(path: "tool.json")
        let staged = try sandbox.app("Applications/.Tool.ripe-1.app", version: "2.0")
        // The destination's parent is temporarily unavailable. A missing directory works even as root.
        let destination = sandbox.url("unavailable/Tool.app")
        let entry = Replacer.JournalEntry(appPath: destination.path, stagedPath: staged.path)
        try JSONEncoder().encode(entry).write(to: record)
        let replacer = Replacer(trash: FolderTrash(folder: sandbox.url("Trash")), journalDirectory: journal)

        let messages = replacer.recoverInterrupted()
        #expect(messages.contains { $0.contains("Tool.app") && $0.contains("retry") })
        #expect(BundleInfo(url: staged)?.version.short == "2.0")
        #expect(FileManager.default.fileExists(atPath: record.path))

        try FileManager.default.createDirectory(at: sandbox.url("unavailable"), withIntermediateDirectories: true)
        _ = replacer.recoverInterrupted()
        #expect(BundleInfo(url: destination)?.version.short == "2.0")
        #expect(!FileManager.default.fileExists(atPath: record.path))
    }

    @Test func recoversEveryInterruptedState() throws {
        let sandbox = try Sandbox()
        defer { sandbox.remove() }
        let journal = sandbox.url("journal")
        try FileManager.default.createDirectory(at: journal, withIntermediateDirectories: true)
        func record(_ entry: Replacer.JournalEntry) throws {
            try JSONEncoder().encode(entry).write(to: journal.appending(path: "\(UUID().uuidString).json"))
        }

        // A: crashed after trashing, before the rename: the old version comes back.
        let trashedA = try sandbox.app("Trash/A.app", bundleID: "dev.a", version: "1.0")
        let stagedA = try sandbox.app("Applications/.A.ripe-1.app", bundleID: "dev.a", version: "2.0")
        try record(
            .init(appPath: sandbox.url("Applications/A.app").path, stagedPath: stagedA.path, trashedPath: trashedA.path)
        )
        // B: crashed after trashing, before the journal recorded where: the verified new copy finishes it.
        let stagedB = try sandbox.app("Applications/.B.ripe-2.app", bundleID: "dev.b", version: "2.0")
        try record(.init(appPath: sandbox.url("Applications/B.app").path, stagedPath: stagedB.path, trashedPath: nil))
        // C: crashed after staging only: the app is intact, the staged copy goes.
        try sandbox.app("Applications/C.app", bundleID: "dev.c", version: "1.0")
        let stagedC = try sandbox.app("Applications/.C.ripe-3.app", bundleID: "dev.c", version: "2.0")
        try record(.init(appPath: sandbox.url("Applications/C.app").path, stagedPath: stagedC.path, trashedPath: nil))
        // D: garbage.
        try Data("not json".utf8).write(to: journal.appending(path: "bad.json"))

        let actions = Replacer(trash: FolderTrash(folder: sandbox.url("Trash")), journalDirectory: journal)
            .recoverInterrupted()

        #expect(BundleInfo(url: sandbox.url("Applications/A.app"))?.version.short == "1.0")
        #expect(BundleInfo(url: sandbox.url("Applications/B.app"))?.version.short == "2.0")
        #expect(BundleInfo(url: sandbox.url("Applications/C.app"))?.version.short == "1.0")
        #expect(
            try FileManager.default.contentsOfDirectory(atPath: sandbox.url("Applications").path).sorted() == [
                "A.app", "B.app", "C.app",
            ])
        #expect(try FileManager.default.contentsOfDirectory(atPath: journal.path).isEmpty)
        #expect(actions.count == 2)
    }
}

struct PlannerTests {
    static let tools = HandOffTools(brew: URL(filePath: "/opt/homebrew/bin/brew"), mas: nil)

    func report(
        _ release: Release, managedBy: ManagedBy = .selfUpdating, edKey: String? = nil, verdict: Verdict? = nil,
        evidence: [Evidence] = []
    ) -> AppReport {
        let app = InstalledApp.test(
            "Tool.app", bundleID: "dev.example.tool", version: "1.0", signals: .init(sparklePublicEDKey: edKey))
        return AppReport(
            app: app, verdict: verdict ?? .outdated(release), evidence: evidence, explanation: "", managedBy: managedBy)
    }

    func method(_ report: AppReport, tools: HandOffTools = PlannerTests.tools) -> InstallPlan.Method? {
        if case .plan(let plan) = Planner.decide(report, tools: tools) { return plan.method }
        return nil
    }

    let download = Download(
        url: URL(staticString: "https://example.com/tool.zip"), integrity: .sha256(String(repeating: "a", count: 64)))

    @Test func delegatesToHomebrewAndTheAppStore() {
        let release = Release(
            version: "2.0", source: .homebrewCask, comparison: .shortVersion, download: download, appStoreID: 42)
        #expect(method(report(release, managedBy: .homebrew(token: "tool"))) == .homebrew(token: "tool"))
        #expect(method(report(release, managedBy: .appStore)) == .appStore(id: 42))
        guard
            case .manual? = method(
                report(release, managedBy: .homebrew(token: "tool")), tools: HandOffTools(brew: nil, mas: nil))
        else {
            Issue.record("no brew means a manual step")
            return
        }
    }

    @Test func installsDirectlyOnlyWhenTheDownloadCanBeVerified() {
        let verified = Release(version: "2.0", source: .homebrewCask, comparison: .shortVersion, download: download)
        #expect(method(report(verified)) == .direct(download))

        var unverified = download
        unverified.integrity = nil
        var package = download
        package.isInstallerPackage = true
        let signed = Download(url: download.url, integrity: .edDSA(signature: "sig"))
        for (release, why) in [
            (Release(version: "2.0", source: .homebrewCask, comparison: .shortVersion), "no download"),
            (
                Release(version: "2.0", source: .homebrewCask, comparison: .shortVersion, download: unverified),
                "no checksum"
            ),
            (Release(version: "2.0", source: .homebrewCask, comparison: .shortVersion, download: package), "pkg"),
            (
                Release(version: "2.0", source: .sparkle, comparison: .bundleVersion, download: signed),
                "EdDSA without app key"
            ),
        ] {
            guard case .manual? = method(report(release)) else {
                Issue.record("\(why) must not install directly")
                continue
            }
        }
        let withKey = Release(version: "2.0", source: .sparkle, comparison: .bundleVersion, download: signed)
        #expect(method(report(withKey, edKey: "key")) == .direct(signed))
    }

    @Test func usesHomebrewsVerifiedCopyOfTheSameVersion() {
        // Maccy (2026-10-03): its own feed decides 2.7.1 but publishes no signature; Homebrew's
        // cask has the same 2.7.1 with a SHA-256. That download can be verified, so use it.
        let feedDownload = Download(
            url: URL(staticString: "https://github.com/p0deje/Maccy/Maccy.app.zip"), integrity: nil)
        let sparkle = Release(
            version: "2.7.1", build: "999", source: .sparkle, comparison: .bundleVersion, download: feedDownload)
        func cask(_ version: String, _ confidence: Confidence = .high, download: Download? = nil) -> [Evidence] {
            let release = Release(
                version: version, source: .homebrewCask, comparison: .shortVersion, caskToken: "maccy",
                download: download ?? self.download)
            return [
                Evidence(source: .sparkle, outcome: .found(sparkle, .high, note: nil), decisive: true),
                Evidence(source: .homebrewCask, outcome: .found(release, confidence, note: nil), decisive: false),
            ]
        }
        #expect(method(report(sparkle, evidence: cask("2.7.1"))) == .direct(download))
        #expect(method(report(sparkle, evidence: cask("2.7.1.0"))) == .direct(download), "1.2 equals 1.2.0")

        var package = download
        package.isInstallerPackage = true
        var unverified = download
        unverified.integrity = nil
        for (evidence, why) in [
            (cask("2.7.0"), "a different version is never a substitute"),
            (cask("2.7.1", .medium), "only a high-confidence match"),
            (cask("2.7.1", download: package), "never a .pkg"),
            (cask("2.7.1", download: unverified), "the cask must have a checksum itself"),
        ] {
            guard case .manual? = method(report(sparkle, evidence: evidence)) else {
                Issue.record("\(why)")
                continue
            }
        }
    }

    @Test func skipsAnythingNotOutdated() {
        let release = Release(version: "2.0", source: .homebrewCask, comparison: .shortVersion, download: download)
        #expect(
            Planner.decide(report(release, verdict: .current(release)), tools: Self.tools)
                == .skip("already up to date"))
        guard
            case .skip = Planner.decide(report(release, verdict: .unknown(.lowConfidence(release))), tools: Self.tools)
        else {
            Issue.record("unknown verdicts are never picked")
            return
        }
    }
}

/// The whole direct-install path with real archives and real file moves, fake signatures and apps.
struct InstallerTests {
    struct Setup {
        let sandbox: Sandbox
        let installed: InstalledApp
        let plan: InstallPlan

        /// `orchardVersion`: the installed version as an orchard entry read it from elsewhere.
        init(newVersion: String = "2.0", orchardVersion: String? = nil) async throws {
            sandbox = try Sandbox()
            let installedURL = try sandbox.app("Applications/Tool.app", version: "1.0")
            var app = InstalledApp(
                name: "Tool", bundleID: "dev.example.tool", url: installedURL,
                version: AppVersion(short: "1.0", build: nil))
            if let orchardVersion { app.version = AppVersion(short: orchardVersion, build: nil) }
            installed = app
            let new = try sandbox.app("release/Tool.app", version: newVersion)
            let archive = try await sandbox.zip(new, to: "tool.zip")
            let download = Download(
                url: URL(staticString: "https://example.com/tool.zip"),
                integrity: .sha256(try Integrity.sha256(of: archive)))
            let release = Release(
                version: newVersion, source: .homebrewCask, comparison: .shortVersion, download: download)
            plan = InstallPlan(
                report: AppReport(
                    app: installed, verdict: .outdated(release), evidence: [], explanation: "", managedBy: .none),
                release: release, method: .direct(download))
            archiveURL = archive
        }

        let archiveURL: URL

        func installer(
            installedTeam: String? = "TEAM123", downloadTeam: String? = "TEAM123", apps: FakeApps = FakeApps(),
            downloadPassesGatekeeper: Bool = true, trash: (any Trash)? = nil
        ) -> Installer {
            Installer(
                environment: .init(
                    downloader: FakeDownloader(archive: archiveURL), runner: LiveProcessRunner(),
                    signatures: FakeSignatures(
                        installed: SigningIdentity(teamID: installedTeam, isAdHoc: installedTeam == nil),
                        download: SigningIdentity(teamID: downloadTeam, isAdHoc: downloadTeam == nil),
                        downloadPassesGatekeeper: downloadPassesGatekeeper),
                    apps: apps, trash: trash ?? FolderTrash(folder: sandbox.url("Trash")),
                    tools: HandOffTools(brew: nil, mas: nil),
                    machine: .test(), workDirectory: sandbox.url("work"), journalDirectory: sandbox.url("journal")))
        }

        var installedVersion: String? { BundleInfo(url: installed.url)?.version.short }
    }

    @Test func updatesQuitsAndRelaunches() async throws {
        let setup = try await Setup()
        defer { setup.sandbox.remove() }
        let apps = FakeApps(running: true)
        let outcome = try await setup.installer(apps: apps).run(setup.plan)

        guard case .updated(let version, let trashed, let relaunched) = outcome else {
            Issue.record("expected an update, got \(outcome)")
            return
        }
        #expect(version.short == "2.0" && relaunched)
        #expect(setup.installedVersion == "2.0")
        #expect(BundleInfo(url: trashed)?.version.short == "1.0")
        #expect(await apps.launched == [setup.installed.url])
        #expect((try? FileManager.default.contentsOfDirectory(atPath: setup.sandbox.url("work").path)) ?? [] == [])
    }

    /// Each refusal must leave the installed app exactly as it was.
    @Test(arguments: ["team mismatch", "ad-hoc installed", "gatekeeper", "not newer", "won't quit"])
    func refusesWithoutChangingAnything(_ scenario: String) async throws {
        let setup = try await Setup(newVersion: scenario == "not newer" ? "1.0" : "2.0")
        defer { setup.sandbox.remove() }
        let installer: Installer
        switch scenario {
        case "team mismatch": installer = setup.installer(downloadTeam: "EVIL999")
        case "ad-hoc installed": installer = setup.installer(installedTeam: nil)
        case "gatekeeper": installer = setup.installer(downloadPassesGatekeeper: false)
        case "won't quit": installer = setup.installer(apps: FakeApps(running: true, refusesToQuit: true))
        default: installer = setup.installer()
        }
        let error = try await #require(throws: InstallError.self) { try await installer.run(setup.plan) }
        #expect(error.message.contains("Nothing was changed"))
        #expect(setup.installedVersion == "1.0")
        #expect((try? FileManager.default.contentsOfDirectory(atPath: setup.sandbox.url("Trash").path)) ?? [] == [])
    }

    @Test func anOrchardVersionIsntAChangeOnDisk() async throws {
        // The bundle says 1.0, orchard read 1.5 from the app's downloaded files: the bundle on
        // disk is still the one scanned, so the update goes ahead.
        let setup = try await Setup(orchardVersion: "1.5")
        defer { setup.sandbox.remove() }
        let outcome = try await setup.installer().run(setup.plan)
        guard case .updated(let version, _, _) = outcome else {
            Issue.record("expected an update, got \(outcome)")
            return
        }
        #expect(version.short == "2.0")
    }

    /// The plan was made from the version installed then. If the app updated itself since, the
    /// download may now be older: stop, leave the app as it is, and reopen it if Ripe quit it,
    /// but only if it's still the same app: a different bundle at that path is never launched.
    @Test(arguments: [
        "updated while downloading", "updated while not running", "updated on quit", "removed on quit",
        "replaced by another app on quit",
    ])
    func refusesWhenTheAppChangedSinceThePlan(_ scenario: String) async throws {
        let setup = try await Setup()
        defer { setup.sandbox.remove() }
        let url = setup.installed.url
        let write: @Sendable (String) -> Void = { bundleID in
            let info: [String: Any] = ["CFBundleIdentifier": bundleID, "CFBundleShortVersionString": "3.0"]
            let data = try? PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
            try? data?.write(to: url.appending(path: "Contents/Info.plist"))
        }
        // Bundle IDs compare case-insensitively, as everywhere else.
        let selfUpdate: @Sendable () -> Void = { write("Dev.Example.Tool") }
        let apps: FakeApps
        switch scenario {
        case "updated while downloading":
            selfUpdate()
            apps = FakeApps(running: true)
        case "updated while not running":
            selfUpdate()
            apps = FakeApps(running: false)
        case "updated on quit": apps = FakeApps(running: true, onQuit: selfUpdate)
        case "replaced by another app on quit": apps = FakeApps(running: true, onQuit: { write("com.example.other") })
        default: apps = FakeApps(running: true, onQuit: { try? FileManager.default.removeItem(at: url) })
        }

        let error = try await #require(throws: InstallError.self) {
            try await setup.installer(apps: apps).run(setup.plan)
        }
        #expect(error.message.contains("changed since"))
        #expect(error.message.contains("Nothing was changed"))
        #expect((try? FileManager.default.contentsOfDirectory(atPath: setup.sandbox.url("Trash").path)) ?? [] == [])
        switch scenario {
        case "removed on quit":
            #expect(!FileManager.default.fileExists(atPath: url.path))
            #expect(await apps.launched == [])
        case "updated on quit":
            #expect(setup.installedVersion == "3.0")
            #expect(await apps.launched == [url], "Ripe quit it, so Ripe reopens it")
        case "replaced by another app on quit":
            #expect(await apps.launched == [], "not the app Ripe quit")
        case "updated while not running":
            #expect(setup.installedVersion == "3.0")
            #expect(await !apps.running, "a closed app stays closed")
            #expect(await apps.launched == [])
        default:
            #expect(setup.installedVersion == "3.0")
            #expect(await apps.running, "noticed before quitting: the app is left running")
            #expect(await apps.launched == [])
        }
    }

    @Test func aBuildOnlyChangeIsNamedInTheRefusal() async throws {
        let setup = try await Setup()
        defer { setup.sandbox.remove() }
        let url = setup.installed.url
        let bump: @Sendable () -> Void = {
            let info: [String: Any] = [
                "CFBundleIdentifier": "dev.example.tool", "CFBundleShortVersionString": "1.0", "CFBundleVersion": "101",
            ]
            let data = try? PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
            try? data?.write(to: url.appending(path: "Contents/Info.plist"))
        }
        let apps = FakeApps(running: true, onQuit: bump)
        let error = try await #require(throws: InstallError.self) {
            try await setup.installer(apps: apps).run(setup.plan)
        }
        #expect(error.message.contains("it was 1.0, now 1.0 (101)"))
    }

    @Test func anyFailureAfterQuittingReopensTheApp() async throws {
        struct RefusingTrash: Trash {
            func trash(_ url: URL) throws -> URL { throw CocoaError(.fileWriteNoPermission) }
        }
        let setup = try await Setup()
        defer { setup.sandbox.remove() }
        let apps = FakeApps(running: true)
        let error = try await #require(throws: InstallError.self) {
            try await setup.installer(apps: apps, trash: RefusingTrash()).run(setup.plan)
        }
        #expect(error.message.contains("Nothing was changed"))
        #expect(setup.installedVersion == "1.0")
        #expect(await apps.launched == [setup.installed.url])
    }

    @Test func refusesATamperedDownload() async throws {
        let setup = try await Setup()
        defer { setup.sandbox.remove() }
        var plan = setup.plan
        let tampered = Download(
            url: URL(staticString: "https://example.com/tool.zip"),
            integrity: .sha256(String(repeating: "0", count: 64)))
        plan.method = .direct(tampered)
        await #expect(throws: InstallError.self) { try await setup.installer().run(plan) }
        #expect(setup.installedVersion == "1.0")
    }

    @Test func handsOffToHomebrewWithGreedy() async throws {
        let setup = try await Setup()
        defer { setup.sandbox.remove() }
        let runner = RecordingRunner()
        var environment = setup.installer().environment
        environment.runner = runner
        environment.tools = HandOffTools(brew: URL(filePath: "/opt/homebrew/bin/brew"), mas: nil)
        var plan = setup.plan
        plan.method = .homebrew(token: "tool")

        guard case .handedOff = try await Installer(environment: environment).run(plan) else {
            Issue.record("expected a hand-off")
            return
        }
        #expect(await runner.commands == [["brew", "upgrade", "--cask", "--greedy", "tool"]])

        let failing = RecordingRunner(status: 1)
        environment.runner = failing
        await #expect(throws: InstallError.self) { try await Installer(environment: environment).run(plan) }
    }

    /// Runs a hand-off whose tool puts `installs` in place, and returns the restart notice.
    func restartNotice(
        _ setup: Setup, apps: FakeApps, method: InstallPlan.Method = .homebrew(token: "tool"),
        onDiskAtHandOff: String = "1.0", installs newVersion: String? = "2.0",
        alsoDuringUpdate: @escaping @Sendable () async -> Void = {}
    ) async throws -> String? {
        let sandbox = setup.sandbox
        _ = try sandbox.app("Applications/Tool.app", version: onDiskAtHandOff)  // the scan saw 1.0
        let runner = RecordingRunner {
            if let newVersion { _ = try sandbox.app("Applications/Tool.app", version: newVersion) }
            await alsoDuringUpdate()
        }
        var environment = setup.installer(apps: apps).environment
        environment.runner = runner
        environment.tools = HandOffTools(
            brew: URL(filePath: "/opt/homebrew/bin/brew"), mas: URL(filePath: "/opt/homebrew/bin/mas"))
        var plan = setup.plan
        plan.method = method
        guard case .handedOff(_, let restart) = try await Installer(environment: environment).run(plan) else {
            Issue.record("expected a hand-off")
            return nil
        }
        return restart
    }

    @Test func aHandOffSaysWhenTheOpenCopyIsStillTheOldVersion() async throws {
        // brew and mas replace the bundle without quitting the app: AeroSpace kept running
        // 0.22.2-Beta after `brew upgrade` put 0.23.0-Beta on disk, and Ripe only said "updated".
        let setup = try await Setup()
        defer { setup.sandbox.remove() }
        let notice = "Tool is still running the version from before the update; quit and reopen it to use 2.0"
        #expect(try await restartNotice(setup, apps: FakeApps(running: true)) == notice)
        #expect(
            try await restartNotice(setup, apps: FakeApps(running: true), method: .appStore(id: 1)) == notice, "mas")
    }

    @Test func noRestartNoticeUnlessTheOldProcessIsStillThere() async throws {
        let setup = try await Setup()
        defer { setup.sandbox.remove() }
        #expect(try await restartNotice(setup, apps: FakeApps(running: false)) == nil, "wasn't open")

        let quitByTheUpdate = FakeApps(running: true)
        let quitNotice = try await restartNotice(setup, apps: quitByTheUpdate) {
            _ = await quitByTheUpdate.quit(setup.installed, timeout: .zero)
        }
        #expect(quitNotice == nil, "the update quit it")

        let reopened = FakeApps(running: true)
        #expect(try await restartNotice(setup, apps: reopened) { await reopened.reopen() } == nil, "a new process")

        #expect(
            try await restartNotice(setup, apps: FakeApps(running: true), installs: nil) == nil,
            "brew changed nothing on disk")
    }

    @Test func anUpdateBeforeTheHandOffIsNotTheHandOffs() async throws {
        // The scan saw 1.0, then the app updated itself to 2.0 and reopened (while the person
        // answered the prompt, or during earlier picks). brew then changes nothing, or mas puts
        // the same 2.0 back: the open copy already is 2.0, so no notice.
        let setup = try await Setup()
        defer { setup.sandbox.remove() }
        #expect(
            try await restartNotice(setup, apps: FakeApps(running: true), onDiskAtHandOff: "2.0", installs: nil)
                == nil, "brew changed nothing")
        #expect(
            try await restartNotice(
                setup, apps: FakeApps(running: true), method: .appStore(id: 1), onDiskAtHandOff: "2.0",
                installs: "2.0") == nil, "mas reinstalled the same version")
        // The app updates itself to 2.0 and reopens just as Ripe looks: the new process goes with
        // 2.0 on disk. Reading the bundle before the processes would pair it with 1.0 and blame brew.
        let sandbox = setup.sandbox
        let reopensUpdated = FakeApps(
            running: true, updatesAtFirstLook: { _ = try sandbox.app("Applications/Tool.app", version: "2.0") })
        #expect(try await restartNotice(setup, apps: reopensUpdated, installs: nil) == nil, "updated as Ripe looked")
        // An update on disk the app hasn't reopened for, then a real hand-off: still worth saying.
        #expect(
            try await restartNotice(setup, apps: FakeApps(running: true), onDiskAtHandOff: "1.5", installs: "2.0")
                == "Tool is still running the version from before the update; quit and reopen it to use 2.0")
    }

    @Test func appStoreWithoutMasOpensTheStore() async throws {
        let setup = try await Setup()
        defer { setup.sandbox.remove() }
        let runner = RecordingRunner()
        var environment = setup.installer().environment
        environment.runner = runner
        var plan = setup.plan
        plan.method = .appStore(id: 1_355_679_052)

        guard case .needsYou = try await Installer(environment: environment).run(plan) else {
            Issue.record("the person has to click Update")
            return
        }
        #expect(await runner.commands == [["open", "macappstore://apps.apple.com/app/id1355679052"]])
    }

    @Test func nativeArchitectureRule() throws {
        let sandbox = try Sandbox()
        defer { sandbox.remove() }
        // Bundles without an executable can't be judged; signature checks decide.
        let bundle = try sandbox.app("A.app", version: "1")
        #expect(Installer.runs(bundle, on: .arm64, replacing: bundle))
    }
}

/// The real Security framework against bundles we can make in a test: unsigned and ad-hoc.
struct LiveCodeSignatureTests {
    @Test func unsignedBundlesFailValidation() throws {
        let sandbox = try Sandbox()
        defer { sandbox.remove() }
        let bundle = try sandbox.app("Unsigned.app", version: "1.0")
        #expect(throws: InstallError.self) { try LiveCodeSignatureChecker().validatedIdentity(of: bundle) }
    }

    @Test func adHocSignaturesHaveNoTeam() async throws {
        let sandbox = try Sandbox()
        defer { sandbox.remove() }
        let bundle = try sandbox.app("AdHoc.app", version: "1.0")
        let executable = bundle.appending(path: "Contents/MacOS/AdHoc")
        try FileManager.default.createDirectory(
            at: executable.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: URL(filePath: "/usr/bin/true"), to: executable)
        let signed = try await LiveProcessRunner().run(
            URL(filePath: "/usr/bin/codesign"), ["--force", "--sign", "-", bundle.path])
        try #require(signed.succeeded, "codesign failed: \(signed.errorOutput)")

        let identity = try LiveCodeSignatureChecker().validatedIdentity(of: bundle)
        #expect(identity.teamID == nil)
        #expect(identity.isAdHoc)
    }

    @Test func appleAppsValidate() throws {
        let calculator = URL(filePath: "/System/Applications/Calculator.app")
        try #require(FileManager.default.fileExists(atPath: calculator.path))
        let identity = try LiveCodeSignatureChecker().validatedIdentity(of: calculator)
        #expect(!identity.isAdHoc)
    }
}

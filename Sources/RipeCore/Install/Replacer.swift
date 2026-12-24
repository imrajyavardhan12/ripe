import Foundation

/// Moves things to the Trash. Behind a protocol so tests never touch the real Trash.
public protocol Trash: Sendable {
    /// Returns where the item ended up, so it can be put back.
    func trash(_ url: URL) throws -> URL
}

public struct SystemTrash: Trash {
    public init() {}

    public func trash(_ url: URL) throws -> URL {
        var resulting: NSURL?
        try FileManager.default.trashItem(at: url, resultingItemURL: &resulting)
        return (resulting as URL?) ?? url
    }
}

/// Swaps an installed app for a verified new copy, as a recoverable transaction.
///
/// Only whole bundles are ever moved. macOS's App Management protection blocks writing *inside*
/// another developer's app once it has been launched, but allows renaming, trashing and moving
/// whole bundles (verified on macOS 27, see docs/architecture.md §11), so no permission is needed.
///
/// Steps, each recorded in a journal first so a crash or power loss can be undone:
/// 1. stage the new bundle next to the old one under a hidden name (same volume, so step 3 is a rename);
/// 2. move the old bundle to the Trash;
/// 3. rename the staged bundle into place. If that fails, the old bundle comes back from the Trash.
struct Replacer: Sendable {
    var trash: any Trash
    var journalDirectory: URL

    struct JournalEntry: Codable, Sendable, Hashable {
        var appPath: String
        var stagedPath: String
        var trashedPath: String?
    }

    /// - Returns: where the old version now is in the Trash.
    func replace(_ installed: URL, with newApp: URL) throws -> URL {
        let fileManager = FileManager.default
        let id = UUID().uuidString
        let staged = installed.deletingLastPathComponent()
            .appending(path: ".\(installed.deletingPathExtension().lastPathComponent).ripe-\(id).app")
        var entry = JournalEntry(appPath: installed.path, stagedPath: staged.path)
        let journal = journalDirectory.appending(path: "\(id).json")

        do {
            try fileManager.moveItem(at: newApp, to: staged)
        } catch {
            throw InstallError(
                .replace,
                "couldn't place the new version next to the old one (\(error.localizedDescription)). Nothing was changed."
            )
        }
        do {
            try write(entry, to: journal)
        } catch {
            try? fileManager.removeItem(at: staged)
            throw InstallError(
                .replace, "couldn't record the update journal (\(error.localizedDescription)). Nothing was changed.")
        }

        let trashed: URL
        do {
            trashed = try trash.trash(installed)
        } catch {
            try? fileManager.removeItem(at: staged)
            try? fileManager.removeItem(at: journal)
            throw InstallError(
                .replace,
                "couldn't move the old version to the Trash (\(error.localizedDescription)). Nothing was changed.")
        }
        entry.trashedPath = trashed.path
        try? write(entry, to: journal)

        do {
            try fileManager.moveItem(at: staged, to: installed)
        } catch {
            let restored = (try? fileManager.moveItem(at: trashed, to: installed)) != nil
            // With the app missing, the verified new copy and the journal are the way back: if the
            // Trash is emptied, the next run finishes the update with that copy.
            if restored {
                try? fileManager.removeItem(at: staged)
                try? fileManager.removeItem(at: journal)
            }
            throw InstallError(
                .replace,
                restored
                    ? "couldn't move the new version into place (\(error.localizedDescription)); the old version was restored."
                    : "couldn't move the new version into place, and restoring failed. The old version is in the Trash at \(trashed.path), and the verified new version is kept at \(staged.path). The next `ripe pick` puts one of them back, or removes the kept copy once \(installed.lastPathComponent) is in place again."
            )
        }
        try? fileManager.removeItem(at: journal)
        return trashed
    }

    /// Finishes or undoes replacements interrupted by a crash. Returns what it did, for the user.
    func recoverInterrupted() -> [String] {
        let fileManager = FileManager.default
        let journals =
            (try? fileManager.contentsOfDirectory(at: journalDirectory, includingPropertiesForKeys: nil)) ?? []
        var actions: [String] = []
        for journal in journals where journal.pathExtension == "json" {
            guard let data = try? Data(contentsOf: journal),
                let entry = try? JSONDecoder().decode(JournalEntry.self, from: data)
            else {
                try? fileManager.removeItem(at: journal)
                continue
            }
            let app = URL(filePath: entry.appPath)
            let staged = URL(filePath: entry.stagedPath)
            let trashed = entry.trashedPath.map { URL(filePath: $0) }
            let name = app.lastPathComponent
            let hasStaged = fileManager.fileExists(atPath: staged.path)
            let hasTrashed = trashed.map { fileManager.fileExists(atPath: $0.path) } ?? false
            var copies: [String] = []
            if hasTrashed, let trashed { copies.append("the old version is in the Trash at \(trashed.path)") }
            if hasStaged { copies.append("the verified new version is at \(staged.path)") }

            if fileManager.fileExists(atPath: app.path) {
                // Something is where the app goes. Unless it's confirmed to be the app (the bundle ID
                // of a copy this journal kept; macOS ignores case in bundle IDs), throw nothing away:
                // the kept copies may be all that's left.
                let expected = BundleInfo(url: staged)?.bundleID ?? trashed.flatMap { BundleInfo(url: $0)?.bundleID }
                let isTheApp = expected.map { BundleInfo(url: app)?.bundleID.lowercased() == $0.lowercased() } ?? false
                if !copies.isEmpty, !isTheApp {
                    actions.append(
                        "something at \(app.path) isn't the app, so nothing was changed: \(copies.joined(separator: ", and ")). Move it away and the next `ripe pick` puts the app back, or delete those copies to stop this message"
                    )
                    continue
                }
                if hasStaged {
                    try? fileManager.removeItem(at: staged)
                    if hasTrashed, let trashed {
                        actions.append(
                            "\(name) is in place again; removed the unused new copy (the old version is in the Trash at \(trashed.path))"
                        )
                    }
                }
                try? fileManager.removeItem(at: journal)
                continue
            }

            if hasTrashed, let trashed, (try? fileManager.moveItem(at: trashed, to: app)) != nil {
                // Interrupted between trashing and renaming: put the old, known-good version back.
                actions.append("restored \(name) from the Trash after an interrupted update")
            } else if hasStaged, (try? fileManager.moveItem(at: staged, to: app)) != nil {
                // The old version is gone: the staged copy already passed every check, so finish with it.
                actions.append("finished an interrupted update of \(name)")
            } else if copies.isEmpty {
                actions.append("\(name) is gone and nothing is left to restore it from; reinstall it")
                try? fileManager.removeItem(at: journal)
                continue
            } else {
                // Only discard recovery state once there's an app back in place.
                actions.append(
                    "couldn't put \(name) back (\(copies.joined(separator: ", and "))); the next `ripe pick` will retry"
                )
                continue
            }
            if fileManager.fileExists(atPath: staged.path) {
                try? fileManager.removeItem(at: staged)
            }
            try? fileManager.removeItem(at: journal)
        }
        return actions
    }

    private func write(_ entry: JournalEntry, to journal: URL) throws {
        try FileManager.default.createDirectory(at: journalDirectory, withIntermediateDirectories: true)
        try JSONEncoder().encode(entry).write(to: journal, options: .atomic)
    }
}

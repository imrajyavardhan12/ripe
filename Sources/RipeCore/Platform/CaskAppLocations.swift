import Foundation

/// Where Homebrew put each installed cask's app bundles, read from its install receipt and the
/// `appdir` it was installed with. A cask token alone can't tell Homebrew's copy of an app from a
/// second copy installed some other way, and `ripe pick` must hand only Homebrew's copy to brew.
enum CaskAppLocations {
    /// Token → keys (`pathKey`) of the bundles the cask installed. A cask whose receipt names no
    /// app (installed before Homebrew wrote receipts, or a `.pkg` cask) is left out.
    static func installed(prefixes: [String], home: String) -> [String: Set<String>] {
        var locations: [String: Set<String>] = [:]
        for prefix in Set(prefixes) {
            let caskroom = URL(filePath: prefix).appending(path: "Caskroom")
            let tokens = (try? FileManager.default.contentsOfDirectory(atPath: caskroom.path)) ?? []
            for token in tokens where !token.hasPrefix(".") {
                let metadata = caskroom.appending(path: "\(token)/.metadata")
                guard let receipt = try? Data(contentsOf: metadata.appending(path: "INSTALL_RECEIPT.json")) else {
                    continue
                }
                let config = try? Data(contentsOf: metadata.appending(path: "config.json"))
                let paths = appPaths(receipt: receipt, config: config, home: home)
                if !paths.isEmpty { locations[token, default: []].formUnion(paths) }
            }
        }
        return locations
    }

    /// Homebrew's rule (`Artifact::Relocated`): the target is the source's file name unless the
    /// cask sets `target:`; `~` expands, an absolute target stands, anything else is under `appdir`.
    static func appPaths(receipt data: Data, config: Data?, home: String) -> Set<String> {
        guard let receipt = try? JSONDecoder().decode(TapCaskReader.Receipt.self, from: data) else { return [] }
        let appdir = self.appdir(config: config, home: home)
        var paths = Set<String>()
        for artifact in receipt.uninstallArtifacts ?? [] {
            guard let app = artifact["app"], let source = app.strings.first else { continue }
            let target = expand(app.target ?? URL(filePath: source).lastPathComponent, home: home)
            let url = target.hasPrefix("/") ? URL(filePath: target) : URL(filePath: appdir).appending(path: target)
            paths.insert(pathKey(url))
        }
        return paths
    }

    /// The `appdir` the cask was installed with, in Homebrew's order (`Cask::Config`): `--appdir`,
    /// then `HOMEBREW_CASK_OPTS` (saved as `env`), then the default.
    static func appdir(config: Data?, home: String) -> String {
        struct Config: Decodable {
            struct Dirs: Decodable { var appdir: String? }
            var explicit: Dirs?
            var env: Dirs?
            var `default`: Dirs?
        }
        let decoded = config.flatMap { try? JSONDecoder().decode(Config.self, from: $0) }
        let appdir = decoded?.explicit?.appdir ?? decoded?.env?.appdir ?? decoded?.default?.appdir
        return expand(appdir ?? "/Applications", home: home)
    }

    /// One spelling per bundle: standardized, symlinks resolved, case folded (APFS ignores case).
    static func pathKey(_ url: URL) -> String {
        url.standardizedFileURL.resolvingSymlinksInPath().path.lowercased()
    }

    private static func expand(_ path: String, home: String) -> String {
        path == "~" || path.hasPrefix("~/") ? home + path.dropFirst() : path
    }
}

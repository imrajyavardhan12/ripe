import Foundation
import Testing

@testable import RipeCore

struct CaskAppLocationsTests {
    let home = "/Users/me"

    func receipt(_ artifacts: String) -> Data {
        Data(#"{"source": {"tap": "homebrew/cask"}, "uninstall_artifacts": [\#(artifacts)]}"#.utf8)
    }

    func config(appdir: String, env: String? = nil, explicit: String? = nil) -> Data {
        func dirs(_ path: String?) -> String { path.map { #"{"appdir": "\#($0)"}"# } ?? "{}" }
        return Data(
            #"{"default": {"appdir": "\#(appdir)"}, "env": \#(dirs(env)), "explicit": \#(dirs(explicit))}"#.utf8)
    }

    @Test(
        arguments: [
            // Raycast's real receipt (2026-11-29).
            (#"{"app": ["Raycast.app"]}"#, "/applications/raycast.app"),
            // AeroSpace's: the bundle sits in a folder inside the download.
            (#"{"app": ["AeroSpace-v0.21.3-Beta/AeroSpace.app"]}"#, "/applications/aerospace.app"),
            (#"{"app": ["Foo Beta.app", {"target": "Foo.app"}]}"#, "/applications/foo.app"),
            (
                #"{"app": ["Foo.app", {"target": "/Applications/Utilities/Foo.app"}]}"#,
                "/applications/utilities/foo.app"
            ),
            (#"{"app": ["Foo.app", {"target": "~/Tools/Foo.app"}]}"#, "/users/me/tools/foo.app"),
        ] as [(String, String)])
    func installedPath(_ artifact: String, _ expected: String) {
        let paths = CaskAppLocations.appPaths(
            receipt: receipt(artifact), config: config(appdir: "/Applications"), home: home)
        #expect(paths == [expected])
    }

    @Test func followsTheAppdirTheCaskWasInstalledWith() {
        let app = receipt(#"{"app": ["Firefox.app"]}"#)
        let explicit = config(appdir: "/Applications", explicit: "~/Applications")
        #expect(
            CaskAppLocations.appPaths(receipt: app, config: explicit, home: home) == [
                "/users/me/applications/firefox.app"
            ])
        #expect(CaskAppLocations.appPaths(receipt: app, config: nil, home: home) == ["/applications/firefox.app"])
        // `HOMEBREW_CASK_OPTS="--appdir=~/Applications"`, the usual way to keep casks there: Homebrew
        // saves it expanded under `env`, and an explicit `--appdir` still wins over it.
        let env = config(appdir: "/Applications", env: "/Users/me/Applications")
        #expect(
            CaskAppLocations.appPaths(receipt: app, config: env, home: home) == ["/users/me/applications/firefox.app"])
        let both = config(appdir: "/Applications", env: "/Users/me/Applications", explicit: "/Volumes/Apps")
        #expect(CaskAppLocations.appPaths(receipt: app, config: both, home: home) == ["/volumes/apps/firefox.app"])
    }

    @Test func receiptsThatNameNoAppGiveNoLocation() {
        let pkg = receipt(#"{"pkg": ["Zoom.pkg"]}, {"uninstall": [{"pkgutil": "us.zoom.pkg.videomeeting"}]}"#)
        #expect(CaskAppLocations.appPaths(receipt: pkg, config: nil, home: home).isEmpty)
        #expect(CaskAppLocations.appPaths(receipt: Data("not json".utf8), config: nil, home: home).isEmpty)
    }

    /// An option that isn't a string or a dictionary used to stop the decoder from advancing.
    @Test func oddArtifactShapesAreSkipped() {
        let odd = receipt(#"{"app": ["Foo.app", 3, ["x"], {"target": "Bar.app"}]}, {"zap": {"trash": "~/x"}}"#)
        #expect(CaskAppLocations.appPaths(receipt: odd, config: nil, home: home) == ["/applications/bar.app"])
    }

    @Test func readsEveryCaskroom() throws {
        let prefix = FileManager.default.temporaryDirectory.appending(path: "brew-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: prefix) }
        for (token, artifact) in [("firefox", #"{"app": ["Firefox.app"]}"#), ("zoom", #"{"pkg": ["Zoom.pkg"]}"#)] {
            let metadata = prefix.appending(path: "Caskroom/\(token)/.metadata")
            try FileManager.default.createDirectory(at: metadata, withIntermediateDirectories: true)
            try receipt(artifact).write(to: metadata.appending(path: "INSTALL_RECEIPT.json"))
            try config(appdir: "/Applications").write(to: metadata.appending(path: "config.json"))
        }
        try FileManager.default.createDirectory(
            at: prefix.appending(path: "Caskroom/old-install"), withIntermediateDirectories: true)

        let locations = CaskAppLocations.installed(prefixes: [prefix.path], home: home)
        #expect(locations == ["firefox": ["/applications/firefox.app"]])
    }
}

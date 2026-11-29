import Testing

@testable import RipeCore

struct VersionMatcherTests {
    func release(_ version: String, build: String? = nil, comparison: Release.Comparison = .shortVersion) -> Release {
        Release(version: version, build: build, source: .homebrewCask, comparison: comparison)
    }

    func order(_ short: String?, build: String? = nil, vs release: Release) -> VersionOrder? {
        VersionMatcher.compare(AppVersion(short: short, build: build), with: release).order
    }

    @Test func sparkleComparesBuildNumbers() {
        let latest = release("32.2.2", build: "31845296735", comparison: .bundleVersion)
        #expect(order("32.2.2", build: "31845296735", vs: latest) == .same)
        #expect(order("32.2.1", build: "31000000000", vs: latest) == .older)
        // Build wins even when the visible versions look equal.
        #expect(order("32.2.2", build: "31000000000", vs: latest) == .older)
    }

    @Test func sparkleFallsBackToShortVersionWithoutBuilds() {
        #expect(order("42.1", vs: release("42.2", build: "42.2", comparison: .bundleVersion)) == .older)
        #expect(order("2.7.12", build: nil, vs: release("2.7.12", comparison: .bundleVersion)) == .same)
    }

    // MARK: Cross-checked (orchard fallback feeds)

    @Test func crossCheckedAgreesWhenBothFieldsDo() {
        let latest = release("32.2.2", build: "31845296735", comparison: .crossChecked)
        #expect(order("32.2.2", build: "31845296735", vs: latest) == .same)
        #expect(order("32.2.1", build: "31000000000", vs: latest) == .older)
        #expect(order("32.3.0", build: "32000000000", vs: latest) == .newer)
    }

    @Test func crossCheckedRefusesWhenFieldsDisagree() {
        // The feed's build says the app is ahead while its version says the app is behind: one of
        // them doesn't count the way the app does. Unknown, not an update.
        let latest = release("2.1", build: "250", comparison: .crossChecked)
        let result = VersionMatcher.compare(AppVersion(short: "2.0", build: "300"), with: latest)
        #expect(result.order == nil)
        #expect(result.basis.contains("disagree"))
        // Same visible version, newer build: Sparkle would offer it, but an unverified feed isn't
        // enough to say so.
        #expect(order("2.1", build: "100", vs: release("2.1", build: "101", comparison: .crossChecked)) == nil)
    }

    @Test func crossCheckedUsesWhicheverFieldExists() {
        #expect(order("2.0", build: nil, vs: release("2.1", build: "210", comparison: .crossChecked)) == .older)
        #expect(order(nil, build: "209", vs: release("2.1", build: "210", comparison: .crossChecked)) == .older)
        #expect(order("b40acce58", build: nil, vs: release("1.3.1", comparison: .crossChecked)) == nil)
    }

    @Test func crossCheckedNeedsAReadableVisibleVersion() {
        // Ghostty tip (2026-09-28): short version is a git hash, CFBundleVersion 17955. The seeded
        // feed is the stable channel; comparing builds alone would judge a tip build by it.
        let stable = release("1.3.1", build: "12345", comparison: .crossChecked)
        #expect(order("b40acce58", build: "17955", vs: stable) == nil)
        // Same app on 2026-10-02: a hash that starts with digits.
        let today = VersionMatcher.compare(AppVersion(short: "0081d4530", build: "18035"), with: stable)
        #expect(today.order == nil)
        #expect(today.basis == "installed version \"0081d4530\" isn't a comparable version")
    }

    @Test func crossCheckedExplainsTheSideThatCantBeCompared() {
        let result = VersionMatcher.compare(
            AppVersion(short: "2.0", build: "154000"), with: release("2.1", build: "12", comparison: .crossChecked))
        #expect(result.order == nil)
        #expect(result.basis == "build 154000 vs 12: numbering schemes differ")
    }

    // MARK: Homebrew more precise than the app (accuracy run, extended list, 2026-10-02)

    @Test func appBuildCarriesTheFullVersion() {
        // Opera shows 136.0; its CFBundleVersion is the full 136.0.6008.80.
        #expect(order("136.0", build: "136.0.6008.80", vs: release("136.0.6008.80")) == .same)
        #expect(order("136.0", build: "136.0.6008.40", vs: release("136.0.6008.80")) == .older)
    }

    @Test func matchingCaskBuildMeansSameRelease() {
        // WeChat 4.1.15 (270102), cask `4.1.15.22,270102`.
        #expect(order("4.1.15", build: "270102", vs: release("4.1.15.22", build: "270102")) == .same)
    }

    @Test func extraBuildNumberTheAppDoesntShowIsUnknown() {
        // CapCut shows 9.5.0 (build 9.5.0); Homebrew says 9.5.0.4590.
        #expect(order("9.5.0", build: "9.5.0", vs: release("9.5.0.4590")) == nil)
        // A plain patch release is still an update.
        #expect(order("1.2", build: "1.2", vs: release("1.2.1")) == .older)
        #expect(order("4.1.15", build: "1", vs: release("4.1.15.22")) == .older)
        #expect(order("9.5.0", vs: release("9.5.1.4590")) == .older)
    }

    @Test func explainsLabelsThatCantBeOrdered() {
        let lens = VersionMatcher.compare(
            AppVersion(short: "2026.9.181013-latest", build: nil), with: release("2026.9.181013"))
        #expect(lens.order == nil)
        #expect(
            lens.basis == "version 2026.9.181013-latest vs 2026.9.181013: the labels after the numbers can't be ordered"
        )
    }

    @Test func placeholderVersionsAreUnknown() {
        // Hermes' bundle says 0.0.1 (npm's default) whatever it runs; Homebrew says 0.21.2.
        #expect(order("0.0.1", build: "0.0.1", vs: release("0.21.2")) == nil)
        #expect(order("0.0.0", vs: release("1.0")) == nil)
        #expect(order("0.0.1", vs: release("0.0.1")) == .same)
        #expect(order("0.0.2", vs: release("0.1.0")) == .older)
    }

    @Test func aCatalogReleaseMayCarryABetaLabel() {
        // DBX (accuracy run, extended list, 2026-11-15): Homebrew's 0.6.70 installs a bundle that
        // calls itself 0.6.70-beta.20261112.1. A catalog lists releases, so a beta of exactly its
        // version may be that release.
        let dbx = VersionMatcher.compare(
            AppVersion(short: "0.6.70-beta.20261112.1", build: nil), with: release("0.6.70"))
        #expect(dbx.order == nil)
        #expect(dbx.basis.contains("may be the 0.6.70 release itself"))
        #expect(order("2.0b3", vs: release("2.0.0")) == nil)
        // A newer release is still an update, a beta of an older one is still behind, and the
        // app's own feed keeps Sparkle's rule (a beta is older than its release).
        #expect(order("0.6.70-beta.1", vs: release("0.6.71")) == .older)
        #expect(order("0.6.69-beta.1", vs: release("0.6.70")) == .older)
        #expect(order("2.0b3", build: nil, vs: release("2.0", comparison: .bundleVersion)) == .older)
        #expect(order("2.0b3", vs: release("2.0b4")) == .older)
    }

    @Test func caskBuildPartIsDisplayOnly() {
        // `6.0,9001`: the build part may be a download ID, never compared.
        #expect(order("6.0", build: "1", vs: release("6.0", build: "9001")) == .same)
    }

    @Test func usesBuildWhenShortVersionIsMissing() {
        #expect(order(nil, build: "1.0", vs: release("1.1")) == .older)
    }

    // MARK: Numbering schemes

    @Test func alignsChromiumPrefixedVersions() {
        // Brave: installed 154.1.96.59 (Chromium 154 + Brave 1.96.59), Homebrew says 1.96.59.0.
        #expect(order("154.1.96.59", vs: release("1.96.59.0")) == .same)
        #expect(order("154.1.96.59", vs: release("1.97.10.0")) == .older)
        #expect(order("155.1.97.10", vs: release("1.96.59.0")) == .newer)
    }

    @Test func refusesToCompareDifferentSchemes() {
        // No alignment possible and the leading numbers are an order of magnitude apart.
        #expect(order("154.2.0", vs: release("3.1.0")) == nil)
        #expect(order("2.0", vs: release("2026.5")) == nil)
        #expect(order("1.0", vs: release("10.0")) == nil)
    }

    @Test func ordinaryMajorUpgradesStillCompare() {
        #expect(order("1.104.24", vs: release("2.5.3.0")) == .older)
        #expect(order("9.9", vs: release("10.0")) == .older)
        #expect(order("0.9", vs: release("1.0")) == .older)
    }

    @Test func unparseableVersionsAreIncomparable() {
        let ghostty = VersionMatcher.compare(AppVersion(short: "b40acce58", build: "17955"), with: release("1.3.1"))
        #expect(ghostty.order == nil)
        #expect(ghostty.basis.contains("b40acce58"))
        #expect(order("1.0", vs: release("latest")) == nil)
    }
}

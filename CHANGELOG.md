# Changelog

All notable changes to Ripe. The release workflow publishes each version's section as its release notes and refuses to release a version without one.

## [Unreleased]

**`ripe pick`**
- When `brew` or `mas` updates an app that's open, `ripe pick` now says the open copy is still the old version: "AeroSpace is still running the version from before the update; quit and reopen it to use 0.23.0-Beta." Both replace the app on disk without quitting it, so the old version kept running while Ripe said only "updated". It says so only when that same process is still running, not when the update quit the app or the app reopened itself. Found updating AeroSpace.

## [0.5.1] - 2026-12-27

**Fewer false updates**
- A version from a third-party Homebrew tap now applies only to the copy of the app that tap installed, read from Homebrew's install receipt. Before, any app with the same file name got the tap's version, so an unrelated app that happened to share the name could show a false update. Found in review.

**`ripe pick`**
- `ripe pick` no longer hangs when `brew` asks a question. Homebrew 7 asks "Do you want to proceed? [y/n]" when an upgrade involves more than the named cask, and a cask's installer can ask for your password; Ripe started `brew` where it couldn't read the terminal, so macOS paused it and `ripe pick` waited forever. `brew` and `mas` now run in the foreground like any command you type, so they can ask, and Ctrl-C stops them. Found updating AeroSpace.
- An app that updated itself after Ripe made its plan (while Ripe was downloading, or as the app quit) is no longer replaced. The download could be older than what the app just installed. Ripe now checks the app on disk before quitting it and again right before swapping, and stops with nothing changed. Found in review.
- When an update stops after Ripe has quit the app (for example, the old version can't be moved to the Trash), the app is reopened. Before, it stayed closed. Only that app is reopened: if a different app now sits at its path, Ripe launches nothing.
- If an update can't move the new version into place and can't put the old one back either, the verified new copy is now kept next to the app instead of deleted, so the next `ripe pick` can finish with it even if the Trash was emptied. Recovery that can't put an app back keeps its record for the next try; if something other than the app now sits where the app goes, it changes nothing and says where both copies are.
- `ripe pick --dry-run` no longer recovers interrupted updates (it moved apps back from the Trash or finished a swap, though a dry run should change nothing). It now only lists them; the next real `ripe pick` recovers them, as before.
- When macOS's disk image service is briefly busy ("Resource temporarily unavailable"), `ripe pick` now tries to open the download's disk image up to four times instead of failing the update. Any other failure, like a license prompt, still stops at once. Found on CI runners.

**`ripe skip`**
- Skipping an update from an app's own Sparkle feed now skips that build (`2.0 (100)` in `skips.json`, or `2.0 (2.0)` for an app whose build is its version), so a later build of the same version, which the app's updater would offer, shows up again. Skips recorded before stay as they were. Found in review.

**Saved data**
- When Ripe answers from its saved copy of a server's data because the server couldn't be reached or answered with an error, `ripe`, `ripe --all`, `ripe why` and `ripe pick` now say how old the saved data is (the oldest copy, when it comes from several servers): "Offline: answers come from data saved 3 days ago…" when the Mac has no internet connection, "Couldn't reach example.com, so answers from there come from data saved 3 days ago…" when only some servers couldn't, and "example.com answered HTTP 503, so…" when a server is up but answers with an error (a feed that now returns 404 can otherwise freeze an app's answer for good). Before, those answers looked fresh. Found in review.
- `ripe doctor` now says why it used a saved copy: "unreachable (timed out)", "unreachable (no internet connection)", "answered HTTP 503" or "refresh failed (…)". Before, it called a saved copy of the catalog "offline" and the other saved copies "unreachable", even when the server was up and answering with an error.

**Fixes**
- `ripe why`, `pick`, `skip` and `unskip` find an app by a bundle ID that contains or ends in `.app`, like Xcode's `com.apple.dt.Xcode` or LuLu's `com.objective-see.lulu.app`. Found in review.

## [0.5.0] - 2026-12-24

**New**
- Tab completion for app names: `ripe pick Pro⇥` completes to `ripe pick Proton\ Pass`, in `pick`, `why`, `skip` (installed apps) and `unskip` (skipped apps). It only looks at the Applications folders, so it's instant and works offline.

**Fewer false updates**
- An app whose released build calls itself a beta of the same version (DBX `0.6.70-beta.20261112.1`, installed by Homebrew's `dbx` 0.6.70) no longer shows as outdated against Homebrew or the App Store: it reads as unknown. A newer release is still an update, and an app's own update feed still ranks betas below their release. Found by the accuracy workflow.
- A packaging revision after a two-part version is no longer read as part of the version: Emacs 31.1 against Homebrew's `emacs-app` 31.1-1 is up to date (it read as 31.1.1). The same applies to casks that put a build after the dash, like Receipts `1.18-818`. Revisions after three or more parts were already handled. Found by the accuracy workflow.

**`ripe pick`**
- `ripe pick` hands an app to `brew upgrade` only when Homebrew installed that copy. A second copy of a Homebrew app (in `~/Applications`, or one you downloaded yourself) used to be sent to brew too, which updated Homebrew's copy and left that one as it was. Ripe now reads where each cask put its apps from Homebrew's install receipt.

## [0.4.1] - 2026-10-30

**Fewer false updates**
- In a Sparkle feed that lists a Windows build before the macOS one, Ripe read the version from the Windows build while downloading the macOS one, so an up-to-date app could show as outdated. Versions now come from the build Ripe would actually download. Found in code review.

## [0.4.0] - 2026-10-07

Ripe now checks itself in public: a weekly workflow installs the latest version of popular apps on clean Macs (macOS 26, macOS 15, Intel) and fails if Ripe calls any of them outdated, and another updates real apps end to end with `ripe pick`. Most of the fixes below came from those runs.

**Fewer false updates**
- Nine version formats that used to look like updates now compare correctly, or honestly as unknown: a commit hash after a dash (GitHub Desktop `3.6.6-8b85519e`) or on its own (Ghostty tip `0081d4530`); labels that aren't pre-releases (`-latest`, `.CE`); packaging revisions (`154.0.8037.57-1.1`); apps whose build number carries the full version (Opera) or matches Homebrew's (WeChat); build numbers only Homebrew shows (CapCut); placeholder versions (`0.0.1`); and hashes after a version (Vienna `3.10.8 :0294d207:`). Seven of the nine were found by the accuracy workflow.
- A `@nightly` or `@beta` cask no longer outranks the stable cask for the same app (Freelens was offered a nightly). Found by the accuracy workflow.
- Obsidian, and any app with an orchard `installed_version` rule, no longer shows as outdated right after you update it: Ripe uses the newer of the app bundle and its downloaded copies, as the app itself does.

**`ripe pick`**
- Sparkle apps that also publish delta patches (Rectangle and many others) now update: Ripe downloads the full archive instead of a patch it can't install. In cross-platform feeds it takes the macOS archive. Found by the pick workflow.
- When an app's own feed offers no signature (Maccy), Ripe uses Homebrew's SHA-256-verified copy of the same version instead of sending you to update by hand. Every other check still applies.
- The "Update with" column now says what `ripe pick` would actually do (`ripe pick`, `ripe pick, or the app`, `brew upgrade --cask …`, App Store, or where to download it yourself), decided by the same planner, so the list and the plan can't disagree. `ripe why` adds a "With ripe pick:" line.

**New**
- `ripe doctor` checks what Ripe depends on: app folders, Homebrew and mas, the Homebrew, App Store and orchard sources (live, or offline from cache), the skips file and interrupted updates. Exits 1 when something is broken; its output is the first thing to paste into a bug report.
- Apps installed from third-party Homebrew taps (like `nikitabobko/tap/aerospace`) are checked against the tap's cask, read locally; they used to show as unknown.
- orchard fallback feeds: the catalog can give Sparkle feeds to apps that set theirs in code (first: Ghostty, KeepingYouAwake). Used only when the app declares no feed and its name matches, and an update is reported only when the build number and the visible version agree.
- App names with spaces no longer need quotes: `ripe why LM Studio`. `ripe pick LM Studio` treats the words as one name when they only match together.
- `ripe why` shows paths under your home folder as `~/…`, so pasting it into a bug report doesn't reveal your username.
- `RIPE_APPLICATIONS_DIR` (colon-separated) points Ripe at other folders instead of `/Applications` and `~/Applications`, for testing and demos.

## [0.3.0] - 2026-10-02

- `ripe skip <app>` skips the update on offer; the app shows up again when a newer version ships, so a later fix is never hidden. `--always` ignores the app until `ripe unskip <app>`; `ripe skip --list` shows what's skipped. Skips live in `~/.config/ripe/skips.json` (respects `XDG_CONFIG_HOME`). `ripe pick --all` respects skips; naming an app (`ripe pick Raycast`) overrides them. Skipped apps stay visible in `--all`, `why`, the summary line and `--json` (`status: "skipped"`).

## [0.2.0] - 2026-10-02

First release: see what's outdated, and update it safely.

- `ripe` lists apps with updates: App Store apps, Sparkle apps and anything in Homebrew's cask database, whether or not Homebrew installed it.
- `ripe --all` shows every app with its status; `ripe why <app>` shows every source consulted and the rule that decided.
- `--json` output with a versioned schema (`schemaVersion: 1`).
- Never guesses: weak matches, unreadable versions (git hashes) and different numbering schemes are reported as `unknown` with the reason, not as updates.
- Understands Sparkle channels, per-CPU and minimum-macOS rules, Homebrew per-OS variations, and Chromium-style version prefixes.
- orchard catalog support: community entries add missing Sparkle feeds, pin Homebrew casks and read the real version of apps that update in place. `RIPE_CATALOG_URL` tests a local catalog.
- Fast and offline-friendly: about 1 s cold and 0.2 s warm for 30 apps; cached answers are used when the network is down.
- `ripe pick <app>…` and `ripe pick --all` update apps. Homebrew apps go through `brew upgrade --cask`, App Store apps through `mas` or the App Store. Other apps are downloaded and installed only after every check passes: SHA-256 or Sparkle EdDSA signature, strict code signature, the **same Team ID as the installed app**, Gatekeeper, no downgrade. The app is quit politely and reopened, the old version goes to the Trash, and an interrupted update is recovered on the next run. `.pkg` installers are never run. Shows the plan and asks first; `--dry-run` and `--yes` for scripts.
- Needs no special macOS permission: Ripe only moves whole app bundles, which App Management allows.

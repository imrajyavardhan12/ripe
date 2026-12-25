"""Grades an accuracy run: Ripe's report on freshly installed casks.

    python3 scripts/accuracy/evaluate.py installed.tsv report.json [casks expected]

Every app was just installed at the cask's current version, so:
- outdated, decided by the Homebrew cask itself, to the version just installed: impossible unless
  Ripe misread a version. A false positive; the run fails.
- outdated to a *different* cask version: Homebrew moved on during the run, or the machine
  installed from stale cask data. A harness problem, reported separately; too many fail the run.
- outdated, decided by a higher source (Sparkle, App Store): either a false positive or the app's
  own feed is ahead of Homebrew. Listed for review with both versions; doesn't fail the run.
- current: right. unknown: a coverage gap, counted by reason.

Saying nothing would also produce no false positives, so the run also fails when Ripe finds fewer
than MIN_FOUND of the installed apps, or answers (current or outdated) fewer than MIN_ANSWERED of
those it finds. Clean runs from 2026-11 and 2026-12 found 100% and answered 93-99%.

Writes a Markdown summary to $GITHUB_STEP_SUMMARY when set, and to stdout.
"""

from __future__ import annotations

import collections
import json
import os
import sys

MIN_FOUND = 0.95
MIN_ANSWERED = 0.85


def same_version(latest: str | None, cask_version: str) -> bool:
    """`1.2.0` vs cask `1.2,345`: the cask's first part, ignoring trailing zeros."""

    def norm(value: str) -> list[str]:
        parts = value.split(",")[0].strip().split(".")
        while len(parts) > 1 and parts[-1] == "0":
            parts.pop()
        return parts

    return latest is not None and norm(latest) == norm(cask_version)


def main(installed_path: str, report_path: str, expected: str = "80") -> int:
    min_installed = int(expected) // 2
    installed, elsewhere = {}, []
    with open(installed_path, encoding="utf-8") as handle:
        for line in handle:
            token, app, version = line.rstrip("\n").split("\t")
            if app:
                installed[app.lower()] = (token, version)
            else:
                elsewhere.append(token)  # already on the machine, so nothing landed in the test folder
    report = json.load(open(report_path, encoding="utf-8"))

    false_positives, review, stale, unknown, current = [], [], [], collections.Counter(), 0
    # An app found more than once (a leftover copy elsewhere) counts once toward coverage, and none
    # of its copies is graded: which verdict is right can't be known, and the result mustn't depend
    # on the report's order. The run fails below.
    found = collections.Counter(app["name"].lower() for app in report["apps"] if app["name"].lower() in installed)
    matched = len(found)
    shown = {}
    for app in report["apps"]:
        shown.setdefault(app["name"].lower(), app["name"])
    duplicates = sorted((shown[name] for name, count in found.items() if count > 1), key=str.lower)
    for app in report["apps"]:
        cask = installed.get(app["name"].lower())
        if cask is None or found[app["name"].lower()] > 1:
            continue
        token, cask_version = cask
        latest = app.get("latest") or {}
        installed_version = app["installed"].get("version") or app["installed"].get("build") or "?"
        row = (app["name"], token, cask_version, installed_version, latest.get("version"), latest.get("source"), app["explanation"])
        if app["status"] == "outdated":
            if latest.get("source") != "homebrew-cask":
                review.append(row)
            elif same_version(latest.get("version"), cask_version):
                false_positives.append(row)
            else:
                stale.append(row)
        elif app["status"] == "current":
            current += 1
        elif app["status"] == "unknown":
            unknown[app.get("reason", "unknown")] += 1

    reported = len(false_positives) + len(review)
    answered = current + len(false_positives) + len(review) + len(stale)
    found_rate = matched / len(installed) if installed else 0.0
    answered_rate = answered / matched if matched else 0.0
    lines = [
        "## Ripe accuracy run",
        "",
        f"{len(installed)} casks installed, {matched} found by Ripe ({report.get('ripeVersion')}, {report.get('durationSeconds', 0):.1f} s).",
        f"Coverage: {matched}/{len(installed)} found ({found_rate:.1%}, floor {MIN_FOUND:.0%}), "
        f"{answered}/{matched} of those answered ({answered_rate:.1%}, floor {MIN_ANSWERED:.0%}).",
        "",
        f"- **{len(false_positives)} false positives** (outdated by the very cask just installed)",
        f"- {len(stale)} installed from stale cask data (Homebrew lists a newer version; not Ripe's fault)",
        f"- {len(review)} outdated by the app's own feed, to review (feed ahead of Homebrew, or a false positive)",
        f"- {current} current",
        f"- {sum(unknown.values())} unknown: " + (", ".join(f"{reason} {count}" for reason, count in unknown.most_common()) or "none"),
        "",
    ]
    for title, rows in (("False positives", false_positives), ("To review", review), ("Stale installs", stale)):
        if rows:
            lines += [f"### {title}", "", "| App | Cask | Cask version | Installed | Ripe says | Source | Why |", "|---|---|---|---|---|---|---|"]
            lines += ["| " + " | ".join(str(value).replace("|", "\\|") for value in row) + " |" for row in rows]
            lines.append("")
    if duplicates:
        lines += [f"Found more than once (can't be graded): {', '.join(duplicates)}", ""]
    if elsewhere:
        lines += [f"Not graded (already installed outside the test folder): {', '.join(sorted(elsewhere))}", ""]
    missing = sorted(set(installed) - {app["name"].lower() for app in report["apps"]})
    if missing:
        lines += [f"Installed but not found by Ripe: {', '.join(missing)}", ""]

    summary = "\n".join(lines)
    print(summary)
    if os.environ.get("GITHUB_STEP_SUMMARY"):
        with open(os.environ["GITHUB_STEP_SUMMARY"], "a", encoding="utf-8") as handle:
            handle.write(summary + "\n")
    print(f"precision: {reported - len(false_positives)}/{reported} reported updates not known to be false", file=sys.stderr)
    # A run that installed little proves nothing; never let a broken harness pass as clean.
    if len(installed) < min_installed:
        print(f"only {len(installed)} casks installed (need {min_installed}); the harness itself is broken", file=sys.stderr)
        return 2
    if duplicates:
        print(f"{len(duplicates)} apps found more than once ({', '.join(duplicates)}); the run can't be graded", file=sys.stderr)
        return 2
    if found_rate < MIN_FOUND:
        print(f"Ripe found {matched} of {len(installed)} installed apps (need {MIN_FOUND:.0%}); discovery is broken", file=sys.stderr)
        return 2
    if answered_rate < MIN_ANSWERED:
        print(f"Ripe answered {answered} of {matched} apps (need {MIN_ANSWERED:.0%}); a source is down or broken", file=sys.stderr)
        return 2
    if len(stale) > len(installed) // 10:
        print(f"{len(stale)} stale installs; the machine's cask data is out of date", file=sys.stderr)
        return 2
    return 1 if false_positives else 0


if __name__ == "__main__":
    sys.exit(main(*sys.argv[1:4]))

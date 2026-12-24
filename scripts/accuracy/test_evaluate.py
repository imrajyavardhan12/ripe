"""Tests for the accuracy grader: python3 -m unittest discover -s scripts/accuracy"""

import contextlib
import io
import json
import os
import tempfile
import unittest

import evaluate


def app(name, status, latest=None, source="homebrew-cask"):
    entry = {"name": name, "status": status, "installed": {"version": "1.0"}, "explanation": "", "reason": "noSource"}
    if latest:
        entry["latest"] = {"version": latest, "source": source}
    return entry


class GraderTests(unittest.TestCase):
    def grade(self, installed, apps):
        """installed: {app name: cask version}; apps: Ripe's report entries."""
        with tempfile.TemporaryDirectory() as work:
            tsv = os.path.join(work, "installed.tsv")
            with open(tsv, "w", encoding="utf-8") as handle:
                for name, version in installed.items():
                    handle.write(f"{name.lower()}\t{name}\t{version}\n")
            report = os.path.join(work, "report.json")
            with open(report, "w", encoding="utf-8") as handle:
                json.dump({"apps": apps, "ripeVersion": "test"}, handle)
            with contextlib.redirect_stdout(io.StringIO()), contextlib.redirect_stderr(io.StringIO()):
                return evaluate.main(tsv, report, str(len(installed)))

    installed = {f"App{i}": "1.0" for i in range(20)}

    def test_clean_run_passes(self):
        self.assertEqual(self.grade(self.installed, [app(n, "current", "1.0") for n in self.installed]), 0)

    def test_a_false_positive_fails(self):
        apps = [app(n, "current", "1.0") for n in self.installed]
        apps[0] = app("App0", "outdated", "1.0")
        self.assertEqual(self.grade(self.installed, apps), 1)

    def test_finding_nothing_fails(self):
        # No false positives, because Ripe found none of the apps: proves nothing.
        self.assertEqual(self.grade(self.installed, []), 2)

    def test_finding_too_few_fails(self):
        apps = [app(n, "current", "1.0") for n in list(self.installed)[:18]]  # 90%
        self.assertEqual(self.grade(self.installed, apps), 2)

    def test_answering_nothing_fails(self):
        # Every app unknown: a source is down, not a clean run.
        self.assertEqual(self.grade(self.installed, [app(n, "unknown") for n in self.installed]), 2)

    def test_a_few_unknowns_pass(self):
        apps = [app(n, "current", "1.0") for n in self.installed]
        apps[0] = app("App0", "unknown")
        apps[1] = app("App1", "unknown")  # 90% answered
        self.assertEqual(self.grade(self.installed, apps), 0)

    def test_feed_ahead_of_homebrew_counts_as_answered(self):
        apps = [app(n, "current", "1.0") for n in self.installed]
        apps[0] = app("App0", "outdated", "2.0", source="sparkle")
        self.assertEqual(self.grade(self.installed, apps), 0)


if __name__ == "__main__":
    unittest.main()

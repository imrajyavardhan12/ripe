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

    def at_the_floor(self, last):
        """17 of 20 answered (exactly 85%) when `last` counts as answered; 16 (80%) when not."""
        apps = [app(n, "current", "1.0") for n in self.installed]
        for i in range(3):
            apps[i] = app(f"App{i}", "unknown")
        apps[19] = last
        return self.grade(self.installed, apps)

    def test_feed_ahead_of_homebrew_counts_as_answered(self):
        self.assertEqual(self.at_the_floor(app("App19", "outdated", "2.0", source="sparkle")), 0)

    def test_stale_cask_data_counts_as_answered(self):
        self.assertEqual(self.at_the_floor(app("App19", "outdated", "2.0")), 0)

    def test_one_more_unknown_at_the_floor_fails(self):
        self.assertEqual(self.at_the_floor(app("App19", "unknown")), 2)

    def test_a_duplicate_never_counts_toward_coverage(self):
        # 18 of 20 found, plus App0 twice: was graded 19/20 (95%) and passed.
        apps = [app(n, "current", "1.0") for n in list(self.installed)[:18]] + [app("App0", "current", "1.0")]
        self.assertEqual(self.grade(self.installed, apps), 2)

    def test_a_duplicate_fails_the_run_even_at_full_coverage(self):
        # Two copies of one app: which verdict is right can't be known, so neither is graded, and
        # the summary doesn't depend on which copy the report lists first.
        others = [app(n, "current", "1.0") for n in self.installed if n != "App3"]
        copies = [app("App3", "current", "1.0"), app("App3", "outdated", "1.0")]
        summaries = []
        for pair in (copies, copies[::-1]):
            out, err = io.StringIO(), io.StringIO()
            with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
                code = self.grade_visible(self.installed, others[:3] + pair + others[3:])
            self.assertEqual(code, 2)
            summary = out.getvalue()
            self.assertIn("20/20 found", summary)
            self.assertIn("- **0 false positives**", summary)
            self.assertIn("- 19 current", summary)
            self.assertEqual(summary.count("Found more than once (can't be graded): App3\n"), 1)
            summaries.append((summary, [line for line in err.getvalue().splitlines() if "precision" in line]))
        self.assertEqual(summaries[0], summaries[1])

    def grade_visible(self, installed, apps):
        """Like `grade`, but leaves stdout alone so a test can read the summary."""
        with tempfile.TemporaryDirectory() as work:
            tsv, report = os.path.join(work, "i.tsv"), os.path.join(work, "r.json")
            with open(tsv, "w", encoding="utf-8") as handle:
                handle.writelines(f"{n.lower()}\t{n}\t{v}\n" for n, v in installed.items())
            with open(report, "w", encoding="utf-8") as handle:
                json.dump({"apps": apps, "ripeVersion": "test"}, handle)
            return evaluate.main(tsv, report, str(len(installed)))

    def test_coverage_line_never_rounds_up_to_the_floor(self):
        installed = {f"App{i}": "1.0" for i in range(116)}
        apps = [app(f"App{i}", "current", "1.0") for i in range(110)]
        out = io.StringIO()
        with tempfile.TemporaryDirectory() as work:
            tsv, report = os.path.join(work, "i.tsv"), os.path.join(work, "r.json")
            with open(tsv, "w", encoding="utf-8") as handle:
                handle.writelines(f"{n.lower()}\t{n}\t1.0\n" for n in installed)
            with open(report, "w", encoding="utf-8") as handle:
                json.dump({"apps": apps, "ripeVersion": "test"}, handle)
            with contextlib.redirect_stdout(out), contextlib.redirect_stderr(io.StringIO()):
                self.assertEqual(evaluate.main(tsv, report, "116"), 2)
        self.assertIn("110/116 found (94.8%, floor 95%)", out.getvalue())


if __name__ == "__main__":
    unittest.main()

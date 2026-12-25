#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
"""scripts/v2/measure/budget-track.py, with a GitHub that is a table.

    python3 -I scripts/v2/measure/budget_track_test.py
"""
import contextlib, importlib.util, io, sys, unittest
from pathlib import Path
from unittest import mock

sys.dont_write_bytecode = True
HERE = Path(__file__).resolve().parent
spec = importlib.util.spec_from_file_location("budget_track", HERE / "budget-track.py")
track = importlib.util.module_from_spec(spec)
spec.loader.exec_module(track)


def at(seconds):
    return f"2026-12-26T{seconds // 3600:02}:{seconds // 60 % 60:02}:{seconds % 60:02}Z"


def merged_at(number):
    """When the pull request `number` was merged: a minute after the one before."""
    return 10_000 + number * 60


class GitHub:
    """main's merges, each with what its pull request's runs took."""

    def __init__(self, took, issues=()):
        self.pulls, self.runs, self.jobs, self.issues, self.wrote = [], [], {}, list(issues), []
        self.since, self.before = at(0), {}
        # What happens on GitHub right after a pull request's runs were listed.
        self.listed = lambda: None
        for number, seconds in enumerate(took, 1):
            merged = None if seconds == "closed" else at(merged_at(number))
            self.pulls.append({"number": number, "merged_at": merged, "updated_at": at(merged_at(number)), "head": {"sha": f"sha{number}"}})
            if isinstance(seconds, (int, float)):
                self.run(f"sha{number}", seconds)

    def run(self, sha, seconds, created=0, conclusion="success"):
        run = len(self.runs) + 1
        self.runs.append({"id": run, "run_number": run, "head_sha": sha, "run_attempt": 1, "conclusion": conclusion,
                          "created_at": at(created), "run_started_at": at(created)})
        self.jobs[run, 1] = self.ended(created, seconds)

    def again(self, run, seconds, began, conclusion="success"):
        """The run is run again, by its number, and is its last attempt from then on."""
        was = self.runs[run - 1]
        self.before[run, was["run_attempt"]] = was
        self.runs[run - 1] = {**was, "run_attempt": was["run_attempt"] + 1, "run_started_at": at(began), "conclusion": conclusion}
        self.jobs[run, was["run_attempt"] + 1] = self.ended(began, seconds)

    @staticmethod
    def ended(began, seconds):
        return [{"completed_at": at(began + seconds), "conclusion": "success"},
                {"completed_at": at(began + min(5, seconds)), "conclusion": "success"},
                {"completed_at": at(80_000), "conclusion": "skipped"},
                {"completed_at": None, "conclusion": None}]

    def ask(self, path):
        if path.startswith("pulls?"):
            self.pages = int(path.rsplit("page=", 1)[1])
            touched = sorted(self.pulls, key=lambda pull: pull["updated_at"], reverse=True)
            return touched[(self.pages - 1) * 100 : self.pages * 100]
        if path.startswith("issues?"):
            return self.issues
        if path == "actions/workflows/v2-fast-product.yml":
            return {"created_at": self.since}
        if path.startswith("actions/workflows/v2-fast-product.yml/runs?"):
            sha = path.split("head_sha=")[1].split("&")[0]
            listed = [run for run in self.runs if run["head_sha"] == sha]
            self.listed()
            return {"workflow_runs": listed}
        run, *attempt = [int(part) for part in path.split("?")[0].split("/") if part.isdigit()]
        if not path.split("?")[0].endswith("/jobs"):
            return self.before[run, attempt[0]]
        return {"jobs": self.jobs[run, attempt[0] if attempt else self.runs[run - 1]["run_attempt"]]}

    def says(self, *args):
        """What the script prints, asked with `args`, and its exit."""
        out, err = io.StringIO(), io.StringIO()
        with mock.patch.object(track, "ask", self.ask), \
             mock.patch.object(track, "write", lambda *args: self.wrote.append(args)), \
             mock.patch.object(sys, "argv", ["budget-track.py", *args]), \
             contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
            code = track.main()
        return code, out.getvalue() + err.getvalue()


OPEN = {"number": 7, "title": track.TITLE}


class Median(unittest.TestCase):
    def test_twenty_slow_merges_are_over_and_open_one_issue(self):
        github = GitHub([310] * 11 + [100] * 9)
        code, said = github.says("--file-issue")
        self.assertEqual(code, 0)
        self.assertIn("the median of the last 20 merges is 310s: over its 300s", said)
        [(where, _, title, _, body)] = github.wrote
        self.assertTrue(where.endswith("/issues"))
        self.assertEqual(title, f"title={track.TITLE}")
        self.assertIn("310s", body)

    def test_the_budget_itself_is_over_and_less_is_not(self):
        for seconds, word in ((300, "over"), (299, "within")):
            self.assertIn(f"{word} its 300s", GitHub([seconds] * 20).says()[1])

    def test_a_few_slow_ones_are_not(self):
        github = GitHub([900] * 9 + [100] * 11)
        self.assertIn("within", github.says("--file-issue")[1])
        self.assertEqual(github.wrote, [])

    def test_only_the_last_twenty_count(self):
        github = GitHub([900] * 30 + [100] * 20)
        self.assertIn("is 100s: within", github.says()[1])

    def test_a_merge_with_no_run_and_one_never_merged_are_none_of_them(self):
        github = GitHub([None, "closed"] * 5 + [100] * 19)
        code, said = github.says("--file-issue")
        self.assertEqual((code, github.wrote), (0, []))
        self.assertIn("19 merges of 20: too few to judge", said)

    def test_a_page_of_pull_requests_nobody_merged_hides_no_merge(self):
        github = GitHub([310] * 20 + ["closed"] * 100)
        self.assertIn("the median of the last 20 merges is 310s: over", github.says()[1])
        self.assertEqual(github.pages, 2)

    def test_an_old_merge_somebody_wrote_on_since_hides_no_later_one(self):
        github = GitHub([900] * 20 + [100] * 20 + ["closed"] * 80)
        for pull in github.pulls[:20]:
            pull["updated_at"] = at(80_000)
        self.assertIn("is 100s: within", github.says()[1])

    def test_a_later_run_of_the_same_commit_hides_no_merge(self):
        # Twenty merges on page two, each passed again since for a commit
        # another pull request has too: no run is from before those of page one.
        github = GitHub([310] * 20 + ["closed"] * 100)
        for number in range(1, 21):
            github.run(f"sha{number}", 5, created=50_000)
        self.assertIn("the median of the last 20 merges is 310s: over", github.says()[1])
        # What passed it only after it was merged held no merge up.
        github = GitHub([310] * 20 + [None])
        github.run("sha21", 5, created=50_000)
        self.assertNotIn("#21", github.says()[1])

    def test_no_page_is_asked_for_that_can_hold_none(self):
        github = GitHub([100] * 250)
        self.assertIn("is 100s: within", github.says()[1])
        self.assertEqual(github.pages, 1)
        # Too few, and the rest are from before the workflow's first run.
        github = GitHub([None] * 250 + [100] * 5)
        github.since = at(merged_at(250))
        self.assertIn("5 merges of 20", github.says()[1])
        self.assertEqual(github.pages, 1)

    def test_a_run_is_its_last_and_a_rerun_its_last_attempt(self):
        github = GitHub([900])
        github.run("sha1", 200)
        self.assertIn("  200s  #1", github.says("--merges", "1")[1])
        github.again(2, 40, began=1000)
        self.assertIn("   40s  #1", github.says("--merges", "1")[1])

    def test_what_ended_after_the_merge_held_nobody_up_whenever_it_began(self):
        merge = merged_at(1)
        # One passed in a minute, and a later one began before the merge and
        # took ten minutes, most of them after it.
        github = GitHub([None])
        github.run("sha1", 60, created=merge - 300)
        github.run("sha1", 630, created=merge - 100)
        self.assertIn("   60s  #1", github.says("--merges", "1")[1])
        # The same of another attempt of the one run, whether it passed or not.
        for conclusion in ("success", "failure", None):
            github = GitHub([None])
            github.run("sha1", 60, created=merge - 300)
            github.again(1, 630, began=merge - 100, conclusion=conclusion)
            self.assertIn("   60s  #1", github.says("--merges", "1")[1], conclusion)
        # A run that ends as the merge is made was waited for, and one that
        # ends a second after was not.
        for late, said in ((0, "  100s  #1"), (1, "0 merges of 1")):
            github = GitHub([None])
            github.run("sha1", 100, created=merge - 100 + late)
            self.assertIn(said, github.says("--merges", "1")[1])

    def test_a_run_that_is_begun_again_as_it_is_read_is_the_attempt_that_was_listed(self):
        github = GitHub([200])

        def again():
            github.again(1, 0, began=merged_at(2), conclusion=None)
            # It has only begun: no job of it has ended.
            github.jobs[1, 2] = [{"completed_at": None, "conclusion": None}]

        github.listed = again
        asked, ask = [], github.ask
        github.ask = lambda path: asked.append(path) or ask(path)
        code, said = github.says("--merges", "1")
        self.assertEqual(code, 0, said)
        self.assertIn("  200s  #1", said)
        jobs = [path.split("?")[0] for path in asked if "/jobs" in path]
        self.assertEqual(jobs, ["actions/runs/1/attempts/1/jobs"])

    def test_a_run_that_did_not_pass_is_none(self):
        github = GitHub([200])
        github.run("sha1", 40, conclusion="failure")
        github.run("sha1", 40, conclusion="cancelled")
        self.assertIn("  200s  #1", github.says("--merges", "1")[1])


class Issue(unittest.TestCase):
    def test_nothing_is_filed_unasked(self):
        github = GitHub([310] * 20)
        github.says()
        self.assertEqual(github.wrote, [])

    def test_an_open_one_is_not_opened_again(self):
        github = GitHub([310] * 20, [OPEN])
        self.assertIn("#7 is open for it", github.says("--file-issue")[1])
        self.assertEqual(github.wrote, [])

    def test_an_open_one_is_closed_once_it_is_within(self):
        github = GitHub([100] * 20, [{"number": 3, "title": "Another"}, OPEN])
        self.assertIn("#7 is closed", github.says("--file-issue")[1])
        self.assertEqual([call[0].rsplit("/issues/")[1] for call in github.wrote], ["7/comments", "7"])


class Unmeasured(unittest.TestCase):
    def test_a_github_that_does_not_answer_is_a_failure(self):
        github = GitHub([100] * 20)
        github.ask = mock.Mock(side_effect=track.Unmeasured("gh api: no"))
        code, said = github.says("--file-issue")
        self.assertEqual(code, 1)
        self.assertIn("gh api: no", said)

    def test_a_run_with_no_job_that_ended_is_a_failure(self):
        github = GitHub([100] * 20)
        github.jobs[4, 1] = []
        self.assertEqual(github.says()[0], 1)

    def test_usage(self):
        with self.assertRaises(SystemExit) as ended:
            GitHub([]).says("--merges", "0")
        self.assertEqual(ended.exception.code, 64)


if __name__ == "__main__":
    unittest.main()

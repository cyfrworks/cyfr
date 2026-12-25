#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
"""scripts/v2/revert.py on repositories of its own: a main with merges of V2
and of the released product, one of which is planted red, and a `gh` that
answers from a table and notes what it was asked to write.

    python3 -I scripts/v2/revert_test.py
"""
import json, os, subprocess, sys, tempfile, unittest
from pathlib import Path

HERE = Path(__file__).resolve().parent
GH = """#!/usr/bin/env python3
import json, os, sys
world = json.load(open(os.environ["WORLD"]))
path = sys.argv[2].removeprefix("repos/o/r/")
if len(sys.argv) > 3:
    open(os.environ["WROTE"], "a").write(json.dumps(sys.argv[2:]) + "\\n")
elif path.startswith("commits/"):
    sha = path.split("/")[1]
    print(json.dumps([{"number": 12, "merge_commit_sha": sha}, {"number": 9, "merge_commit_sha": "other"}]))
elif path.startswith("actions/workflows/v2-full.yml/runs?"):
    sha = path.split("head_sha=")[1].split("&")[0]
    runs = world["runs"].get(sha, [])
    print(json.dumps({"workflow_runs": [{"run_number": n, "run_attempt": 1, "conclusion": it} for n, it in enumerate(runs)]}))
else:
    sys.exit(f"no answer for {path}")
"""


class Main(unittest.TestCase):
    """A bare repository, whoever merges to it, and the clone a run has."""

    def setUp(self):
        folder = tempfile.TemporaryDirectory(prefix="cyfr-revert-")
        self.addCleanup(folder.cleanup)
        self.folder = Path(folder.name)
        self.env = {"PATH": f"{self.folder}/bin:{os.environ['PATH']}", "HOME": str(self.folder), "GIT_CONFIG_NOSYSTEM": "1",
                    "GIT_AUTHOR_NAME": "a", "GIT_AUTHOR_EMAIL": "a@invalid", "GIT_COMMITTER_NAME": "a", "GIT_COMMITTER_EMAIL": "a@invalid",
                    "GITHUB_REPOSITORY": "o/r", "GITHUB_RUN_ID": "5", "WORLD": f"{self.folder}/world", "WROTE": f"{self.folder}/wrote"}
        (self.folder / "bin").mkdir()
        (self.folder / "bin/gh").write_text(GH)
        (self.folder / "bin/gh").chmod(0o755)
        (self.folder / "wrote").touch()
        self.runs = {}
        self.git("init", "--quiet", "--bare", "--initial-branch=main", str(self.folder / "origin"), at=self.folder)
        self.git("clone", "--quiet", str(self.folder / "origin"), str(self.folder / "work"), at=self.folder)
        self.work = self.folder / "work"
        self.git("checkout", "--quiet", "-B", "main")
        self.first = self.commit({"README.md": "one\n", "apps/cyfr/a.ex": "a\n", "crates/aqua/a.rs": "a\nb\nc\n"})
        self.git("push", "--quiet", "origin", "main")
        self.passes(self.first)

    def git(self, *args, at=None):
        done = subprocess.run(["git", *args], cwd=at or self.work, env=self.env, capture_output=True, text=True)
        self.assertEqual(done.returncode, 0, done.stderr)
        return done.stdout.strip()

    def commit(self, files):
        for path, text in files.items():
            (self.work / path).parent.mkdir(parents=True, exist_ok=True)
            (self.work / path).write_text(text)
        self.git("add", "--all")
        self.git("commit", "--quiet", "--allow-empty", "--message", "x")
        return self.git("rev-parse", "HEAD")

    def merge(self, files, verdict="success"):
        """A pull request's merge to main, and how v2-full.yml ended for it."""
        self.git("checkout", "--quiet", "-b", "change")
        self.commit(files)
        self.git("checkout", "--quiet", "main")
        self.git("merge", "--quiet", "--no-ff", "--message", "Merge pull request #12", "change")
        self.git("branch", "--quiet", "-D", "change")
        self.git("push", "--quiet", "origin", "main")
        sha = self.git("rev-parse", "HEAD")
        self.runs[sha] = [verdict]
        return sha

    def passes(self, sha):
        self.runs[sha] = ["success"]

    def revert(self, red, *more, before=None):
        """The exit and what was said, `red` having been pushed on top of `before`, or alone."""
        before = before or subprocess.run(["git", "rev-parse", f"{red}^"], cwd=self.work, env=self.env, capture_output=True, text=True).stdout.strip()
        clone = Path(tempfile.mkdtemp(dir=self.folder)) / "clone"
        self.git("clone", "--quiet", str(self.folder / "origin"), str(clone), at=self.folder)
        (self.folder / "world").write_text(json.dumps({"runs": self.runs}))
        done = subprocess.run([sys.executable, "-I", str(HERE / "revert.py"), "--red", red, "--before", before, *more], cwd=clone, env=self.env, capture_output=True, text=True)
        self.assertNotIn("Traceback", done.stderr)
        return done.returncode, done.stdout + done.stderr

    def tip(self):
        return self.git("rev-parse", "main", at=self.folder / "origin")

    def file(self, path):
        done = subprocess.run(["git", "show", f"main:{path}"], cwd=self.folder / "origin", env=self.env, capture_output=True, text=True)
        return done.stdout if done.returncode == 0 else None

    def wrote(self):
        return [json.loads(line) for line in (self.folder / "wrote").read_text().splitlines()]

    def is_left(self, red, why, before=None):
        tip = self.tip()
        code, said = self.revert(red, "--push", before=before)
        self.assertEqual((code, self.tip()), (3, tip), said)
        self.assertIn(why, said)
        [(where, _, body)] = self.wrote()
        self.assertEqual(where, "repos/o/r/issues/12/comments")
        self.assertIn(why, body)


class Reverted(Main):
    def test_a_planted_red_merge_is_taken_back_and_nothing_else_is(self):
        red = self.merge({"crates/aqua/a.rs": "a\nbroken\nc\n", "crates/aqua/new.rs": "x\n"}, "failure")
        # The released product's, merged while the run went on.
        later = self.merge({"apps/cyfr/a.ex": "b\n"}, "failure")
        code, said = self.revert(red, "--push")
        self.assertEqual(code, 0, said)
        self.assertEqual(self.git("rev-parse", "main^", at=self.folder / "origin"), later)
        self.assertEqual((self.file("crates/aqua/a.rs"), self.file("crates/aqua/new.rs"), self.file("apps/cyfr/a.ex")), ("a\nb\nc\n", None, "b\n"))
        message = self.git("log", "-1", "--format=%B", "main", at=self.folder / "origin")
        self.assertIn("Revert: Merge pull request #12", message)
        self.assertIn(f"Reverts-Merge: {red}", message)
        comment, dispatch = self.wrote()
        self.assertEqual(comment[0], "repos/o/r/issues/12/comments")
        self.assertIn(self.tip(), comment[2])
        self.assertEqual(dispatch, ["repos/o/r/actions/workflows/v2-full.yml/dispatches", "-f", "ref=main"])

    def test_a_commit_that_is_no_merge_is_too(self):
        red = self.commit({"crates/aqua/a.rs": "broken\n"})
        self.git("push", "--quiet", "origin", "main")
        self.assertEqual(self.revert(red, "--push")[0], 0)
        self.assertEqual(self.file("crates/aqua/a.rs"), "a\nb\nc\n")

    def test_a_main_that_moves_as_it_is_pushed_is_tried_again(self):
        red = self.merge({"crates/aqua/a.rs": "broken\n"}, "failure")
        moved = self.commit({"apps/cyfr/a.ex": "moved\n"})
        self.git("push", "--quiet", "origin", "main:refs/heads/next")
        hook = self.folder / "origin/hooks/pre-receive"
        hook.write_text(f"#!/bin/sh\nunset GIT_QUARANTINE_PATH\nrm -- \"$0\"\ngit update-ref refs/heads/main {moved}\n")
        hook.chmod(0o755)
        code, said = self.revert(red, "--push")
        self.assertEqual(code, 0, said)
        self.assertEqual((self.file("crates/aqua/a.rs"), self.file("apps/cyfr/a.ex")), ("a\nb\nc\n", "moved\n"))

    def test_without_push_nothing_is_written(self):
        red = self.merge({"crates/aqua/a.rs": "broken\n"}, "failure")
        before = self.tip()
        code, said = self.revert(red)
        self.assertEqual((code, self.tip(), self.wrote()), (0, before, []))
        self.assertIn("would be reverted", said)


class LeftAlone(Main):
    def test_a_change_of_the_released_product(self):
        for path in ("apps/cyfr/a.ex", "seed/aqua/aqua.md", "wit/host.wit", "rust-toolchain.toml", ".github/workflows/v2-full.yml",
                     "scripts/stage.sh", "docker-compose.yml", "Dockerfile", "Dockerfile.locus", "apps/codex/internal/ops/a.go", "cratesque/a"):
            with self.subTest(path):
                (self.folder / "wrote").write_text("")
                red = self.merge({"crates/aqua/a.rs": f"{path}\n", path: "broken\n"}, "failure")
                self.is_left(red, f"not V2's alone: {path}")
                self.passes(red)

    def test_a_commit_after_one_that_was_not_green(self):
        red = self.merge({"crates/aqua/a.rs": "broken\n"}, "failure")
        next_one = self.merge({"crates/aqua/b.rs": "fine\n"}, "failure")
        self.is_left(next_one, "(failure)")
        (self.folder / "wrote").write_text("")
        # Still running, and never run.
        for runs in ([None], []):
            self.runs[red] = runs
            self.is_left(next_one, "(no run that ended)")
            (self.folder / "wrote").write_text("")
        # Its last run is the one that counts.
        self.runs[red] = ["failure", "success"]
        self.assertEqual(self.revert(next_one, "--push")[0], 0)

    def test_a_revert_of_its_own_and_what_was_reverted_already(self):
        red = self.merge({"crates/aqua/a.rs": "broken\n"}, "failure")
        self.assertEqual(self.revert(red, "--push")[0], 0)
        (self.folder / "wrote").write_text("")
        self.is_left(red, "has reverted it already")
        (self.folder / "wrote").write_text("")
        self.runs[red] = ["success"]
        self.git("fetch", "--quiet", "origin")
        self.is_left(self.tip(), "a revert this made")

    def test_the_last_of_several_merges_in_one_push(self):
        # The one between has a green run of its own, by hand or by an
        # earlier push of the same commit, and that says nothing of this push.
        self.merge({"crates/aqua/a.rs": "one\n"})
        last = self.merge({"crates/aqua/b.rs": "two\n"}, "failure")
        self.is_left(last, "it did not come alone", before=self.first)
        (self.folder / "wrote").write_text("")
        # Nor does a branch that was made or put elsewhere by the push.
        self.is_left(last, "it did not come alone", before="0" * 40)

    def test_one_that_main_was_built_on_since(self):
        red = self.merge({"crates/aqua/a.rs": "a\nbroken\nc\n"}, "failure")
        self.merge({"crates/aqua/a.rs": "a\nbroken and more\nc\n"})
        self.is_left(red, "does not apply")

    def test_one_that_is_not_on_mains_line_or_changed_nothing(self):
        red = self.merge({"crates/aqua/a.rs": "broken\n"}, "failure")
        self.is_left(self.git("rev-parse", f"{red}^2"), "not on main's own line")
        (self.folder / "wrote").write_text("")
        self.passes(red)
        self.is_left(self.merge({}, "failure"), "it changed no file")


class Fails(Main):
    def test_usage(self):
        sha = "0" * 40
        for red, before, more in (("main", sha, []), ("abc", sha, ["--push"]), (sha, "main", []), (sha, sha, ["--force"])):
            self.assertEqual(self.revert(red, *more, before=before)[0], 64, (red, before, more))

    def test_a_github_that_does_not_answer_reverts_nothing(self):
        red = self.merge({"crates/aqua/a.rs": "broken\n"}, "failure")
        before = self.tip()
        (self.folder / "bin/gh").write_text("#!/bin/sh\nexit 1\n")
        self.assertEqual(self.revert(red, "--push")[0], 1)
        self.assertEqual(self.tip(), before)


class Step(unittest.TestCase):
    """What v2-full.yml makes of how a script of its own ended."""

    def ends(self, job, code):
        """The step of `job` that runs a script here, whose Python ends with `code`."""
        try:
            import yaml
        except ImportError:
            self.skipTest("PyYAML is not installed")
        jobs = yaml.safe_load((HERE.parents[1] / ".github/workflows/v2-full.yml").read_text())["jobs"]
        [script] = [step["run"] for step in jobs[job]["steps"] if "scripts/v2/" in step.get("run", "")]
        with tempfile.TemporaryDirectory() as folder:
            stub = Path(folder, "python3")
            stub.write_text(f"#!/bin/sh\necho said\nexit {code}\n")
            stub.chmod(0o755)
            env = {"PATH": f"{folder}:{os.environ['PATH']}", "GITHUB_STEP_SUMMARY": f"{folder}/summary", "GITHUB_SHA": "a", "BEFORE": "b"}
            # As GitHub runs a step that names no shell.
            done = subprocess.run(["bash", "-e", "-c", script], env=env, capture_output=True, text=True)
            self.assertEqual((done.stdout, Path(folder, "summary").read_text()), ("said\n", "said\n"))
            return done.returncode

    def test_a_revert_that_failed_is_a_failure_and_one_that_left_it_alone_is_not(self):
        self.assertEqual([self.ends("revert", code) for code in (0, 3, 1, 64)], [0, 0, 1, 64])

    def test_a_budget_that_was_not_measured_is_a_failure(self):
        self.assertEqual([self.ends("budget", code) for code in (0, 1)], [0, 1])


if __name__ == "__main__":
    unittest.main()

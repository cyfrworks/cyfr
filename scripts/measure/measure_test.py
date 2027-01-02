#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
"""scripts/measure: how its numbers are made of what Cargo, a stage, GitHub
and a process say. It builds nothing and asks no other host.

    python3 -I scripts/measure/measure_test.py
"""
import contextlib, http.server, importlib.util, io, os, subprocess, sys, tempfile, threading, unittest
from pathlib import Path
from unittest import mock

sys.dont_write_bytecode = True
HERE = Path(__file__).resolve().parent


def script(name):
    spec = importlib.util.spec_from_file_location(Path(name).stem, HERE / name)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


measure, bench, k11 = script("measure.py"), script("hosting/bench.py"), script("hosting/k11.py")

TESTS = """\
   Compiling aqua v0.0.0 (/x/crates/aqua)
    Finished `test` profile [unoptimized] target(s) in 1m 4.50s
     Running unittests src/lib.rs (target/debug/x)
test result: ok. 3 passed; 0 failed; 0 ignored; 0 measured; 0 filtered out; finished in 0.25s
test result: ok. 1 passed; 0 failed; 0 ignored; 0 measured; 0 filtered out; finished in 0.50s
all doctests ran in 0.30s; merged doctests compilation took 0.20s
"""


def whole(run):
    return round(sum(run.values()), 6)


class Arithmetic(unittest.TestCase):
    def test_a_second_two_links_share_is_one(self):
        self.assertEqual(measure.union([(1, 3), (2, 4), (6, 7), (6.2, 6.5)]), 4)
        self.assertEqual(measure.union([]), 0)

    def test_the_median_runs_buckets_add_up_to_the_median(self):
        runs = [measure.buckets(compile=c, link=l) for c, l in ((9, 1), (1, 1), (2, 4), (3, 1), (100, 0))]
        self.assertEqual(measure.median_run(runs), measure.buckets(compile=2, link=4))
        self.assertEqual(measure.median_run(runs[:4]), measure.buckets(compile=2.5, link=2.5))

    def test_a_percentile_is_one_of_the_values(self):
        values = list(range(1, 101))
        self.assertEqual((measure.percentile(values, 0.5), measure.percentile(values, 0.95)), (50, 95))
        self.assertEqual(measure.percentile([7], 0.95), 7)


class Verdict(unittest.TestCase):
    def test_k1_is_judged_by_its_tests_alone(self):
        slow_build = [measure.buckets(compile=9, infra_boot=3, test_exec=0.9)] * 3
        self.assertEqual(measure.verdict("k1", 1, slow_build), "within")
        self.assertEqual(measure.verdict("k1", 1, [measure.buckets(test_exec=1.0)]), "over")

    def test_k1_is_the_median_of_the_tests_and_not_the_median_runs(self):
        # By their whole the middle run is the one whose tests took 0.5 s.
        runs = [measure.buckets(infra_boot=0.1, test_exec=1.2), measure.buckets(infra_boot=5, test_exec=0.5),
                measure.buckets(infra_boot=9, test_exec=1.3)]
        self.assertEqual(measure.median_run(runs)["test_exec"], 0.5)
        self.assertEqual(measure.judged("k1", runs), 1.2)
        self.assertEqual(measure.verdict("k1", 1, runs), "over")

    def test_every_fast_run_has_to_be_within_k5(self):
        within = [measure.buckets(compile=60)] * 4
        self.assertEqual(measure.verdict("k5", 300, [*within, measure.buckets(compile=299)]), "within")
        self.assertEqual(measure.verdict("k5", 300, [*within, measure.buckets(compile=300)]), "over")
        self.assertEqual(measure.verdict("k5", 300, within), "4 runs of 5")

    def test_any_other_is_judged_by_its_median_and_the_rule_by_its_own_edit(self):
        runs = [measure.buckets(compile=seconds) for seconds in (1, 9, 100)]
        self.assertEqual(measure.verdict("k2", 10, runs), "within")
        self.assertEqual(measure.verdict("k2", 9, runs), "over")
        self.assertEqual(measure.verdict("k2", 10, runs, synthetic=True), "not the rule's edit")


class Edits(unittest.TestCase):
    """The one-line edits, in a repository with a stand-in contracts-gen."""

    THREAD = "contracts/catalog/thread.yaml"

    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.root = Path(folder.name)
        self.put(".gitignore", "/target/\n")
        self.put(self.THREAD, "operations:\n  thread.stop:\n    summary: Stop.\n    words: { title: Stop }\n")
        self.put(measure.RULE, "fn rule() {}\n\n#[cfg(test)]\nmod tests {}\n")
        self.put("target/debug/contracts-gen", "#!/bin/sh\necho $1 >>target/calls\n"
                 "cp contracts/catalog/thread.yaml generated\necho '30 fragments, 6 changed'\n")
        (self.root / "target/debug/contracts-gen").chmod(0o755)
        for command in (["init", "-q"], ["add", "-A"],
                        ["-c", "user.name=t", "-c", "user.email=t@invalid", "commit", "-qm", "x"]):
            subprocess.run(["git", *command], cwd=self.root, check=True)

    def put(self, path, text):
        (self.root / path).parent.mkdir(parents=True, exist_ok=True)
        (self.root / path).write_text(text)

    def text(self, path):
        return (self.root / path).read_text()

    def calls(self):
        return self.text("target/calls").split()

    def test_an_edit_of_the_catalog_is_generated_whether_it_is_given_or_not(self):
        tree = measure.Worktree(self.root)
        tree.edit(self.THREAD)
        self.assertIn("summary: Stop. 1\n", self.text(self.THREAD))
        self.assertEqual((self.calls(), self.text("generated")), (["write"], self.text(self.THREAD)))
        given = measure.Worktree(self.root, [(self.THREAD, "title: Stop", "title: Stop it")])
        given.edit(self.THREAD)
        self.assertIn("title: Stop it", self.text("generated"))
        self.assertEqual(self.calls(), ["write"] * 2)

    def test_an_edit_that_generates_nothing_is_not_measured(self):
        self.put("target/debug/contracts-gen", "#!/bin/sh\necho '30 fragments, 0 changed'\n")
        with self.assertRaises(measure.Unmeasured):
            measure.Worktree(self.root).edit(self.THREAD)

    def test_a_given_edit_is_a_change_each_time_and_is_taken_back(self):
        tree = measure.Worktree(self.root, [(measure.RULE, "fn rule() {}", "fn rule() { stop() }")])
        for expected in ("fn rule() { stop() }", "fn rule() {}"):
            tree.edit(measure.RULE)
            self.assertIn(expected, self.text(measure.RULE))
            self.assertNotEqual(tree.run("git", "status", "--porcelain")[0], "")
            tree.commit()
        tree.edit(measure.RULE)
        tree.restore()
        self.assertEqual(tree.run("git", "rev-parse", "HEAD")[0].strip(), tree.head)
        self.assertNotIn("stop()", self.text(measure.RULE))
        with self.assertRaises(measure.Unmeasured):
            measure.Worktree(self.root, [(measure.RULE, "not there", "x")]).edit(measure.RULE)

    def test_a_given_edit_that_changes_no_byte_is_refused(self):
        for path, text in ((measure.RULE, "fn rule() {}"), (self.THREAD, "title: Stop")):
            tree = measure.Worktree(self.root, [(path, text, text)])
            with self.assertRaisesRegex(measure.Unmeasured, "changes nothing in it"):
                tree.edit(path)

    def test_a_given_edit_is_one_again_after_an_odd_number_of_them(self):
        tree = measure.Worktree(self.root, [(measure.RULE, "fn rule() {}", "fn rule() { stop() }")])
        for _ in range(2):
            tree.edit(measure.RULE)
            self.assertIn("stop()", self.text(measure.RULE))
            tree.restore()

    def test_an_item_goes_above_a_files_tests(self):
        measure.Worktree(self.root).edit(measure.RULE)
        self.assertEqual(self.text(measure.RULE), "fn rule() {}\n\n#[used]\nstatic MEASURED: u32 = 1;\n\n#[cfg(test)]\nmod tests {}\n")


class Cargo(unittest.TestCase):
    def test_a_test_run_is_split_and_adds_up(self):
        run = measure.cargo_test(TESTS, 70.0, 2.0, True)
        self.assertEqual(whole(run), 70)
        self.assertAlmostEqual(run["compile"], 62.7)
        self.assertEqual((run["link"], run["test_exec"]), (2.0, 0.75))
        # The build was timed by itself, and only the doctests' is in it.
        run = measure.cargo_test(TESTS, 1.5, 0.05, False)
        self.assertEqual(whole(run), 1.5)
        self.assertAlmostEqual(run["compile"], 0.15)

    def test_a_run_of_no_test_measures_nothing(self):
        for said in ("", "test result: FAILED. 1 passed; 1 failed; finished in 0.1s\n"):
            with self.assertRaises(measure.Unmeasured):
                measure.cargo_test(said, 1, 0, False)
        with self.assertRaises(measure.Unmeasured):
            measure.cargo_test(TESTS.replace("Finished", "Ended"), 70, 0, True)

    def test_the_linker_is_timed_and_ends_as_it_did(self):
        with tempfile.TemporaryDirectory() as folder:
            log = Path(folder) / "links.log"
            env = {**os.environ, "CYFR_LINK_LOG": str(log)}
            linker = HERE / "linker.sh"
            self.assertEqual(subprocess.run([linker, "--version"], env=env, capture_output=True).returncode, 0)
            self.assertNotEqual(subprocess.run([linker, "no-such.o"], env=env, capture_output=True).returncode, 0)
            spans = measure.spans(log)
            self.assertEqual(len(spans), 2)
            self.assertTrue(all(start < end for start, end in spans), spans)
            self.assertEqual(measure.spans(Path(folder) / "none"), [])


class Stage(unittest.TestCase):
    def test_a_handoff_is_split_and_adds_up(self):
        rows = {"tools": (0, 2), "format": (2, 3), "clippy": (3, 8), "tests": (8, 80), "prism": (3, 85)}
        run = measure.stage(rows, 90.0, 2.0, TESTS)
        self.assertEqual(whole(run), 90)
        self.assertEqual(run["test_exec"], 0.75)
        self.assertAlmostEqual(run["compile"], 2 + 5 + 64.5 + 0.2 - 2)
        # What the tests waited for, the second only the format ran, and what
        # Prism outlasted Cargo by.
        self.assertAlmostEqual(run["infra_boot"], 72 - 64.7 - 0.75 + 1 + 5)
        self.assertEqual(run["ci_overhead"], 5)

    def test_a_handoff_with_no_crate_adds_up(self):
        run = measure.stage({"lane": (1, 2)}, 3.0, 0.0, "")
        self.assertEqual(run, measure.buckets(infra_boot=1, ci_overhead=2))


def step(name, start, end, conclusion="success"):
    at = "2026-12-25T10:{:02}:{:02}Z".format
    return {"name": name, "conclusion": conclusion, "started_at": at(*divmod(start, 60)), "completed_at": at(*divmod(end, 60))}


class GitHub(unittest.TestCase):
    ended = {"id": 1, "name": "Fast product", "status": "completed", "conclusion": "success", "created_at": "2026-12-25T10:00:00Z"}

    def jobs(self):
        steps = [step("Set up job", 10, 12), step("Run actions/checkout@v7", 12, 20), step("Compile the tests", 20, 80),
                 step("Test the crates", 80, 90), step("Check Prism", 90, 90, "skipped"), step("Post Run actions/checkout@v7", 90, 91)]
        return [{"id": 7, **step("gate", 10, 92), "steps": steps}, {"id": 8, **step("prism", 5, 30), "steps": []},
                {"id": 9, **step("left out", 5, 95, "skipped"), "steps": []}]

    def test_a_run_is_its_last_job_and_adds_up(self):
        asked = []
        run = measure.ci_run(self.ended, self.jobs(), lambda job: asked.append(job["id"]) or 12.5)
        self.assertEqual(asked, [7])
        self.assertEqual(run, {"compile": 47.5, "link": 12.5, "test_exec": 10.0, "infra_boot": 11.0, "ci_overhead": 11.0})
        self.assertEqual(whole(run), 92)

    def test_the_jobs_the_last_one_waited_for_are_part_of_it(self):
        lane = [step("Compile contracts-gen", 5, 25), step("Check the lane", 25, 26)]
        aside = [step("Test Prism", 28, 60)]
        crates = [step("Set up job", 30, 40), step("Test them", 40, 70)]
        jobs = [{"id": 1, **step("lane", 5, 27), "steps": lane}, {"id": 2, **step("prism", 28, 60), "steps": aside},
                {"id": 3, **step("crates", 30, 71), "steps": crates}]
        run = measure.ci_run(self.ended, jobs, lambda job: {1: 4.0}[job["id"]])
        self.assertEqual(run, {"compile": 16.0, "link": 4.0, "test_exec": 31.0, "infra_boot": 10.0, "ci_overhead": 10.0})
        self.assertEqual(whole(run), 71)

    def test_five_times_the_same_run_is_not_five_runs(self):
        run = {**self.ended, "path": f".github/workflows/{measure.CI_WORKFLOW}", "head_sha": "0" * 40, "event": "push"}
        # The path of a run ends in its id, of its jobs in jobs.
        answers = lambda path: measure.json.dumps({"jobs": self.jobs()} if "/jobs" in path else {**run, "id": int(path.split("/")[-1])})
        of_links = subprocess.CompletedProcess([], 0, "link_seconds=1.0\n", "")
        args = {"sha": [], "json": None}
        with mock.patch.object(measure, "gh", answers), mock.patch.object(measure.subprocess, "run", lambda *_, **__: of_links), \
                contextlib.redirect_stdout(io.StringIO()) as said:
            with self.assertRaisesRegex(measure.Unmeasured, "more than once: 1$"):
                measure.ci_command(measure.argparse.Namespace(run=["1"] * 5, **args))
            measure.ci_command(measure.argparse.Namespace(run=list("12345"), **args))
        self.assertRegex(said.getvalue(), r"(?m)^k5 .* within$")

    def test_what_has_not_ended_or_has_no_bucket_is_not_measured(self):
        with self.assertRaises(measure.Unmeasured):
            measure.ci_run({**self.ended, "status": "in_progress"}, self.jobs(), lambda _: 0)
        with self.assertRaises(measure.Unmeasured):
            measure.ci_run({**self.ended, "conclusion": "failure"}, self.jobs(), lambda _: 0)
        jobs = self.jobs()
        jobs[0]["steps"].append(step("Something", 91, 92))
        with self.assertRaises(measure.Unmeasured):
            measure.ci_run(self.ended, jobs, lambda _: 0)

    def test_every_step_of_the_lanes_has_a_bucket(self):
        try:
            import yaml
        except ImportError:
            if os.environ.get("CI"):
                raise
            self.skipTest("PyYAML is not installed")
        named = 0
        for name in ("fast-product", "kernel-fortress", "suites", "full", "tryout"):
            path = measure.ROOT / f".github/workflows/{name}.yml"
            for job in yaml.safe_load(path.read_text())["jobs"].values():
                for each in job.get("steps", []):
                    if "name" in each:
                        named += 1
                        self.assertIn(each["name"].split()[0], measure.STEPS, f"{path.name}: {each['name']}")
        self.assertGreater(named, 10)


class Home(unittest.TestCase):
    def say(self, command, **args):
        out = io.StringIO()
        with contextlib.redirect_stdout(out):
            command(measure.argparse.Namespace(**args))
        return out.getvalue()

    @unittest.skipUnless(sys.platform == "linux", "a process's private memory is read from /proc")
    def test_a_processs_private_memory_grows_with_what_it_holds(self):
        before = measure.private_bytes(os.getpid())
        held = bytearray(os.urandom(20_000_000))
        self.assertGreater(measure.private_bytes(os.getpid()) - before, len(held) * 0.9)
        self.assertIn("k7  1 processes", self.say(measure.rss_command, pids=[os.getpid()], match=[]))
        with self.assertRaises(measure.Unmeasured):
            self.say(measure.rss_command, pids=[], match=["no-such-program"])

    def test_a_wake_is_timed_to_the_homes_own_answer(self):
        status = 200

        class Answer(http.server.BaseHTTPRequestHandler):
            def do_GET(self):
                self.send_response(status)
                self.end_headers()

            def log_message(self, *_):
                pass

        server = http.server.HTTPServer(("127.0.0.1", 0), Answer)
        threading.Thread(target=server.serve_forever, daemon=True).start()
        self.addCleanup(server.server_close)
        self.addCleanup(server.shutdown)
        with tempfile.TemporaryDirectory() as folder:
            asleep = Path(folder) / "asleep"
            args = {"url": f"http://127.0.0.1:{server.server_port}/", "host": None, "unix": None,
                    "sleep": f"echo x >>{asleep}", "runs": 3}
            self.assertIn("k8  3 cold wakes", self.say(measure.wake_command, **args))
            self.assertEqual(asleep.read_text(), "x\n" * 3)
            # A front door that says the home is not there, a page that is
            # not, and one that is elsewhere.
            for status in (502, 404, 302):
                with self.assertRaises(measure.Unmeasured):
                    self.say(measure.wake_command, **args)
            status = 200
            with self.assertRaisesRegex(measure.Unmeasured, "not put to sleep"):
                self.say(measure.wake_command, **{**args, "sleep": "exit 3"})
        # A wake with no word of how the home sleeps is refused.
        ran = subprocess.run([sys.executable, "-I", HERE / "measure.py", "wake", "--url", "http://x/"], capture_output=True)
        self.assertEqual(ran.returncode, 64)

    def test_a_bundle_is_weighed_gzipped(self):
        with tempfile.TemporaryDirectory() as folder:
            path = Path(folder) / "kernel.js"
            path.write_bytes(b"x" * 1_000_000)
            self.assertRegex(self.say(measure.bundle_command, files=[str(path)]), r"^k9  1\.\d\d kB of 20, gzipped")


class Hosting(unittest.TestCase):
    def test_a_home_has_no_neighbour_but_another(self):
        home, other = ({"place": f"/srv/homes/{name}"} for name in "ab")
        for program, theirs in (("cyfrd", "teller"), ("teller", "home")):
            alone = bench.attempts_of(program, home, None)
            self.assertEqual(alone[f"reads {theirs}/"], ("EACCES", os.listdir, Path("/srv/homes/a") / theirs))
            self.assertFalse([what for what in alone if "neighbour" in what])
            beside = bench.attempts_of(program, home, other)
            across = {what: attempt for what, attempt in beside.items() if what not in alone}
            self.assertEqual(len(across), 5)
            for wanted, _, path in across.values():
                self.assertEqual((wanted, path.parts[:4]), ("EACCES", ("/", "srv", "homes", "b")))

    def test_an_only_home_is_asked_for_its_two_users_alone(self):
        home = {"place": "/srv/homes/a", "host": "a", "uid_cyfrd": 1, "uid_teller": 2, "home_gid": 3}
        asked = []

        def as_user(user, group, attempts):
            asked.append((user, len(attempts)))
            return [wanted for wanted, *_ in bench.attempts_of("cyfrd", home, None).values()]

        with mock.patch.object(bench, "as_user", as_user), contextlib.redirect_stdout(io.StringIO()):
            bench.isolation([home])
        self.assertEqual(asked, [(1, 5), (2, 5)])

    def cut_short(self, before_its_thread=False):
        """What Compose is asked, in order, of a start that a signal ends once
        Compose is under way, and of the removal after it. Or the signal comes
        as the thread is started that asks it, which then runs all the same,
        when the removal is over."""
        made, order, late = threading.Event(), [], []
        start = threading.Thread.start

        def signalled(thread):
            late.append(thread)
            raise SystemExit(130)

        def compose(locus, *args, check=True):
            order.append(args[0])
            if args[0] == "up":
                made.wait(10)
                order.append("up is over")
            elif args[0] == "ps":
                threading.Timer(0.2, made.set).start()
                raise SystemExit(130)
            return subprocess.CompletedProcess(args, 0, "", "")

        # The home's file is another container's to write, before any of it.
        with mock.patch.multiple(k11.stack.Stack, compose=compose, known=mock.Mock()), contextlib.redirect_stdout(io.StringIO()):
            locus = k11.Locus("image", mock.Mock())
            try:
                with mock.patch.object(threading.Thread, "start", signalled if before_its_thread else start), self.assertRaises(SystemExit) as ended:
                    locus.start_timed()
                self.assertEqual(ended.exception.code, 130)
            finally:
                locus.down()
            for thread in late:
                thread.start()
                thread.join()
        return order

    def test_a_start_that_is_cut_short_is_over_before_the_stack_is_removed(self):
        # On CI a stack says its logs as it goes.
        for ci, removal in (("", ["down"]), ("true", ["logs", "down"])):
            with self.subTest(ci=ci), mock.patch.dict(os.environ, CI=ci):
                order = self.cut_short()
                self.assertEqual(sorted(order[:2]), ["ps", "up"])
                self.assertEqual(order[2:], ["up is over", *removal])

    def test_a_start_that_never_began_is_removed_and_does_not_begin_after(self):
        with mock.patch.dict(os.environ, CI=""):
            self.assertEqual(self.cut_short(before_its_thread=True), ["down"])


if __name__ == "__main__":
    unittest.main()

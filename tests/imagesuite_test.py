#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
"""The image suites' shared plumbing, without Docker: a suite that TERM or INT
stops tears its stacks and temporary directories down, a second signal does
not cut that teardown short, a `docker compose down` that fails is retried
a bounded number of times and a teardown that never succeeds keeps its stack
registered and fails the run, the runtime suite's namespace prerequisite
refuses the hosts it names and passes the others, the runtime stack waits
out a restart Docker reports running before the container is started again
and a port compose publishes late, and fails within its bound where either
never comes, a guard's failure is read from its inspect record whether the
guard has exited or is between one exit and its next start, and no entry
script writes bytecode for anything under tests/, whatever cache is already
there. What a container holds and what a probe answers are read as
imagesuite.py defines them, each suite's stub test of its observations
(tests/<suite>/*_test.py) runs here as its own entry script, and every `.stdout`
a suite takes straight from an exec is on the roster of direct reads, exactly.

Usage: python3 -I tests/imagesuite_test.py
"""

import ast
import glob
import http.server
import json
import os
import re
import shutil
import signal
import subprocess
import sys
import tempfile
import threading
import time
import types
import unittest
from unittest import mock

sys.dont_write_bytecode = True
TESTS = os.path.dirname(os.path.abspath(__file__))
SUITES = ("builder-image", "locus-runtime-image", "locus-backends-image")
sys.path.insert(0, TESTS)
import imagesuite  # noqa: E402

# A suite as the harnesses run one: a stack whose compose records its calls
# instead of calling Docker, a temporary directory, and a body that waits.
# `down` sleeps when told to, so a second signal can arrive inside it, and
# fails as many times as the suite's fourth argument says ("always" for
# every time).
SUITE = r"""
import json, os, subprocess, sys, time
sys.dont_write_bytecode = True
sys.path.append(sys.argv[1])
import imagesuite

imagesuite.stop_on_signals()
imagesuite.DOWN_RETRY_S = 0.05
calls, slow, body, failing = sys.argv[2], sys.argv[3] == "slow", sys.argv[4], sys.argv[5]
downs = []


class Fake(imagesuite.Stack):
    def compose(self, *args, check=True):
        with open(calls, "a") as f:
            f.write(json.dumps(["start", *args]) + "\n")
        if slow and args[0] == "down":
            time.sleep(1.5)
        with open(calls, "a") as f:
            f.write(json.dumps(["end", *args]) + "\n")
        if args[0] == "down":
            downs.append(True)
            if failing == "always" or len(downs) <= int(failing):
                return subprocess.CompletedProcess(args, 1, "", "Cannot connect to the Docker daemon\n")
        return subprocess.CompletedProcess(args, 0, "", "")

    def logs(self):
        return ""


stack = Fake("imagesuite-test")
directory = imagesuite.temporary_directory("imagesuite-test-")
print(json.dumps({"project": stack.project_dir, "directory": directory}), flush=True)
if body == "guarded":
    try:
        time.sleep(60)
    finally:
        stack.down()
elif body == "bare":
    time.sleep(60)
elif body == "returns":
    try:
        pass
    finally:
        stack.down()
    print(json.dumps({"registered": stack in imagesuite._stacks}), flush=True)
"""


class Teardown(unittest.TestCase):
    def suite(self, slow=False, body="guarded", failing="0"):
        calls = os.path.join(self.scratch, "calls")
        # The suite's stdout carries only its JSON lines, and its stderr
        # names its project, wherever this runs: under CI `down` prints the
        # stack's logs to stdout, and PROOF_RUN_PREFIX renames the project.
        env = {name: value for name, value in os.environ.items() if name not in ("CI", "PROOF_RUN_PREFIX")}
        process = subprocess.Popen(
            [sys.executable, "-I", "-c", SUITE, TESTS, calls, "slow" if slow else "fast", body, failing],
            stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, env=env)
        self.addCleanup(process.stderr.close)
        self.addCleanup(process.stdout.close)
        self.addCleanup(lambda: process.poll() is None and process.kill())
        paths = json.loads(process.stdout.readline())
        for path in paths.values():
            self.assertTrue(os.path.isdir(path), path)
        self.assertTrue(os.path.isfile(os.path.join(paths["project"], "docker-compose.yml")))
        return process, paths, calls

    def setUp(self):
        self.scratch = tempfile.mkdtemp(prefix="imagesuite-test-calls-")
        self.addCleanup(shutil.rmtree, self.scratch, True)

    def records(self, calls):
        with open(calls) as f:
            return [json.loads(line) for line in f]

    def assert_torn_down(self, process, paths, calls, signum):
        self.assertEqual(process.wait(timeout=30), 128 + signum)
        for path in paths.values():
            self.assertFalse(os.path.exists(path), f"{path} is left behind")
        downs = [record for record in self.records(calls) if record[1] == "down"]
        self.assertEqual(downs, [["start", "down", "--volumes", "--remove-orphans", "--timeout", "10"],
                                 ["end", "down", "--volumes", "--remove-orphans", "--timeout", "10"]])

    def test_term_runs_the_finally_teardown(self):
        process, paths, calls = self.suite()
        process.send_signal(signal.SIGTERM)
        self.assert_torn_down(process, paths, calls, signal.SIGTERM)

    def test_int_runs_the_finally_teardown(self):
        process, paths, calls = self.suite()
        process.send_signal(signal.SIGINT)
        self.assert_torn_down(process, paths, calls, signal.SIGINT)

    def test_a_stack_made_outside_any_try_is_torn_down_at_exit(self):
        process, paths, calls = self.suite(body="bare")
        process.send_signal(signal.SIGTERM)
        self.assert_torn_down(process, paths, calls, signal.SIGTERM)

    def wait_for_down(self, calls):
        deadline = time.monotonic() + 10
        while not os.path.exists(calls) or not any(record[:2] == ["start", "down"] for record in self.records(calls)):
            self.assertLess(time.monotonic(), deadline, "the teardown never began")
            time.sleep(0.02)

    def test_a_second_signal_does_not_cut_the_teardown_short(self):
        process, paths, calls = self.suite(slow=True)
        process.send_signal(signal.SIGTERM)
        self.wait_for_down(calls)
        process.send_signal(signal.SIGTERM)
        self.assert_torn_down(process, paths, calls, signal.SIGTERM)

    def test_a_first_signal_inside_the_exit_teardown_runs_it_again(self):
        # The suite ends without a signal and leaves its stack to the exit
        # hook, whose down the signal interrupts.
        process, paths, calls = self.suite(slow=True, body="ends")
        self.wait_for_down(calls)
        process.send_signal(signal.SIGTERM)
        process.wait(timeout=30)
        for path in paths.values():
            self.assertFalse(os.path.exists(path), f"{path} is left behind")
        downs = [record for record in self.records(calls) if record[1] == "down"]
        self.assertEqual(downs, [["start", "down", "--volumes", "--remove-orphans"],
                                 ["start", "down", "--volumes", "--remove-orphans", "--timeout", "10"],
                                 ["end", "down", "--volumes", "--remove-orphans", "--timeout", "10"]])


    def downs(self, calls):
        return [record for record in self.records(calls) if record[:2] == ["end", "down"]]

    def test_a_down_that_fails_is_retried_until_it_succeeds(self):
        process, paths, calls = self.suite(body="returns", failing="2")
        self.assertEqual(json.loads(process.stdout.readline()), {"registered": False})
        self.assertEqual(process.wait(timeout=30), 0)
        self.assertEqual(len(self.downs(calls)), 3)
        self.assertFalse(os.path.exists(paths["project"]), "the project directory is left behind")
        self.assertIn("attempt 2 of 3", process.stderr.read())

    def test_a_down_that_always_fails_keeps_the_stack_and_fails_the_run(self):
        # A daemon that does not answer the teardown: the stack stays
        # registered with its project directory, the run ends with the FAIL
        # named, and the exit hook's retries do not turn it into a pass.
        process, paths, calls = self.suite(body="returns", failing="always")
        stderr = process.stderr.read()
        self.assertNotEqual(process.wait(timeout=30), 0)
        self.assertIn("FAIL: docker compose down of imagesuite-test failed 3 times", stderr)
        self.assertEqual(len(self.downs(calls)), 3 + 3, "the exit hook retried the down once more, bounded")
        self.assertFalse(os.path.exists(paths["project"]), "the exit hook left the project directory behind")

    def test_a_down_that_fails_beside_a_failing_suite_keeps_its_failure(self):
        # The suite fails first; the teardown in its `finally` fails too and
        # says so without hiding the suite's own failure, and the exit hook
        # fails the run however its retries end.
        process, paths, calls = self.suite(failing="always")
        process.send_signal(signal.SIGTERM)
        stderr = process.stderr.read()
        self.assertEqual(process.wait(timeout=30), 128 + signal.SIGTERM)
        self.assertIn("FAIL: docker compose down of imagesuite-test failed 3 times", stderr)
        self.assertIn("FAIL: the teardown of imagesuite-test failed; the run fails", stderr)
        for path in paths.values():
            self.assertFalse(os.path.exists(path), f"{path} is left behind")


class FailedDown(unittest.TestCase):
    def test_a_failed_down_stays_registered_with_its_directory(self):
        # In process: a down whose compose exits 1 every time keeps the
        # stack for the exit hook to retry, with the project directory
        # whose docker-compose.yml compose reads.
        sys.path.insert(0, TESTS)
        self.addCleanup(sys.path.remove, TESTS)
        import imagesuite

        class Failing(imagesuite.Stack):
            def compose(self, *args, check=True):
                return subprocess.CompletedProcess(args, 1, "", "daemon unavailable")

            def logs(self):
                return ""

        patched = mock.patch.object(imagesuite, "DOWN_RETRY_S", 0)
        patched.start()
        self.addCleanup(patched.stop)
        stack = Failing("teardown-fault-probe")
        self.addCleanup(shutil.rmtree, stack.project_dir, True)
        self.addCleanup(lambda: stack in imagesuite._stacks and imagesuite._stacks.remove(stack))
        with self.assertRaises(SystemExit) as raised:
            stack.down()
        self.assertIn("failed 3 times", str(raised.exception))
        self.assertIn(stack, imagesuite._stacks)
        self.assertTrue(os.path.isfile(os.path.join(stack.project_dir, "docker-compose.yml")))


class NamespacePrerequisite(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        sys.path.insert(0, os.path.join(TESTS, "locus-runtime-image"))
        import namespace
        cls.refusal = staticmethod(namespace.userns_refusal)

    def test_no_user_namespaces_at_all_is_refused_by_name(self):
        for restrict in ("absent", "0", "1"):
            refusal = self.refusal("0", restrict, ["name=apparmor"])
            self.assertIn("user.max_user_namespaces is 0", refusal)

    def test_restricted_userns_without_dockers_apparmor_profile_is_refused_by_name(self):
        for options in ([], ["name=seccomp,profile=builtin", "name=cgroupns"], ["name=selinux"]):
            refusal = self.refusal("63000", "1", options)
            self.assertIn("kernel.apparmor_restrict_unprivileged_userns is 1", refusal)
            self.assertIn("name=apparmor", refusal)

    def test_hosts_that_allow_the_namespaces_pass(self):
        allowed = [
            ("63000", "1", ["name=apparmor", "name=seccomp,profile=builtin"]),
            ("63000", "0", []),
            ("63000", "absent", []),
            ("absent", "absent", []),
        ]
        for limit, restrict, options in allowed:
            self.assertIsNone(self.refusal(limit, restrict, options), (limit, restrict, options))


class RuntimeRestart(unittest.TestCase):
    """The runtime stack's restart wait and listener wait, against Docker's answers as a restart gives them."""

    @classmethod
    def setUpClass(cls):
        sys.path.insert(0, os.path.join(TESTS, "locus-runtime-image"))
        import stack
        cls.module = stack

    def inspection(self, status, restarts, port):
        # `docker inspect` of a container its restart policy restarts: from
        # its process's exit until it is started again Docker reports it
        # running and restarting, its restart counted, with no port.
        state = {"Status": status, "Running": status in ("running", "restarting"), "Restarting": status == "restarting",
                 "StartedAt": "2026-10-15T09:42:51Z"}
        ports = {f"{self.module.PORT}/tcp": [{"HostIp": "127.0.0.1", "HostPort": str(port)}]} if port else {}
        return json.dumps([{"State": state, "RestartCount": restarts, "NetworkSettings": {"Ports": ports}}])

    def fake(self, inspections=(), ports=()):
        """A runtime stack whose Docker answers `inspections` in turn and whose compose answers `ports` in turn. Its Locus
        says who it is the second time it is asked, and answers a status once the plane was told where it is."""
        module, test = self.module, self
        inspected, published, public, joined = list(inspections), list(ports), [None, "who it is"], []

        class Fake(module.Stack):
            def compose(self, *args, check=True):
                if args[0] == "port":
                    answer = published.pop(0) if len(published) > 1 else published[0]
                    return subprocess.CompletedProcess(args, 0 if answer else 1, f"{answer}\n" if answer else "",
                                                       "" if answer else f"no port {module.PORT}/tcp for container test-1\n")
                return subprocess.CompletedProcess(args, 0, "", "")

            def logs(self):
                return "the service's log\n"

            def status(self):
                return (200, {"ok": {"boot": "boot_after"}}) if joined else (None, {"unreachable": "no stream"})

        def run(*args, **_options):
            test.assertEqual(args[:2], ("docker", "inspect"))
            answer = inspected.pop(0) if len(inspected) > 1 else inspected[0]
            return subprocess.CompletedProcess(args, 0, answer, "")

        patched = mock.patch.object(module, "run", run)
        patched.start()
        self.addCleanup(patched.stop)
        stack = Fake("imagesuite-test", "image", plane=types.SimpleNamespace(streams=[], join=lambda *its: joined.append(its)))
        stack.folder = types.SimpleNamespace(public=lambda: public.pop(0) if len(public) > 1 else public[0])
        stack.joined = joined
        self.addCleanup(stack.down)
        stack.container = "test-1"
        return stack

    def test_a_restarting_container_is_not_restarted_until_it_runs(self):
        before = self.inspection("running", 0, 33584)
        restarting = self.inspection("restarting", 1, None)
        started = self.inspection("running", 1, 33585)
        stack = self.fake([before, restarting, restarting, started])
        state = stack.container_state()
        self.assertEqual((state["running"], state["restarting"], state["restarts"]), (True, False, 0))
        restarted = stack.wait_restarted(state, 5)
        self.assertEqual((restarted["running"], restarted["restarting"], restarted["restarts"]), (True, False, 1))

    def test_a_container_that_never_starts_again_fails_the_restart_wait(self):
        stack = self.fake([self.inspection("running", 0, 33584), self.inspection("restarting", 1, None)])
        state = stack.container_state()
        with self.assertRaises(SystemExit) as failure:
            stack.wait_restarted(state, 0.5)
        self.assertIn("the container to restart in place", str(failure.exception))

    def test_the_listener_wait_reads_a_port_published_late(self):
        stack = self.fake(ports=[None, None, "127.0.0.1:33585"])
        self.assertEqual(stack.wait_listener(timeout=10), {"boot": "boot_after"})
        self.assertEqual((stack.joined, stack.boot), ([("127.0.0.1:33585", "who it is")], "boot_after"))

    def test_a_port_never_published_fails_the_listener_wait_naming_it(self):
        stack = self.fake(ports=[None])
        with self.assertRaises(SystemExit) as failure:
            stack.wait_listener(timeout=1)
        message = str(failure.exception)
        self.assertIn(f"compose never published port {self.module.PORT}", message)
        self.assertIn(f"no port {self.module.PORT}/tcp for container test-1", message)
        self.assertIn("the service's log", message)


class SuiteObservations(unittest.TestCase):
    """The image suites' stub tests of what their observations read (tests/<suite>/*_test.py), each run as its own entry script."""

    def run_entry(self, path):
        script = os.path.join(os.path.dirname(TESTS), path)
        result = subprocess.run([sys.executable, "-I", "-B", script], capture_output=True, text=True, timeout=120)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)

    def test_runtime_stack_observations(self):
        self.run_entry("tests/locus-runtime-image/stack_test.py")

    def test_builder_stack_observations(self):
        self.run_entry("tests/builder-image/stack_test.py")

    def test_namespace_runner_kills(self):
        self.run_entry("tests/locus-runtime-image/namespace_test.py")

    def test_backends_listing_and_home_probe(self):
        self.run_entry("tests/locus-backends-image/harness_test.py")

    def test_backends_residue_reads(self):
        self.run_entry("tests/locus-backends-image/residue_test.py")

    def test_backends_memory_cgroup_reads(self):
        self.run_entry("tests/locus-backends-image/memory_test.py")

    def test_builder_isolation_ipc_tables(self):
        self.run_entry("tests/builder-image/isolation_test.py")

    def test_builder_memory_keeper_groups(self):
        self.run_entry("tests/builder-image/memory_test.py")

    def test_builder_headroom_cgroup_reads(self):
        self.run_entry("tests/builder-image/headroom_test.py")

    def test_runtime_memory_cgroup_reads(self):
        self.run_entry("tests/locus-runtime-image/memory_test.py")

    def test_runtime_runner_observations(self):
        self.run_entry("tests/locus-runtime-image/runners_test.py")


# Every `.stdout` taken straight from an exec or guard_exec result in the
# suites, outside their read helpers, by the suite's file and the function
# holding it. A command that failed is read as whatever it printed, so each
# such read is either converted to a read helper or kept here with the reason
# it decides no verdict. The count is exact.
DIRECT_READ_CALLS = ("exec", "guard_exec")
DIRECT_READ_ROSTER = {
    ("locus-runtime-image/memory.py", "group_stat"):
        (1, "diagnostic: printed on the round lines, never checked"),
}


def _callee(call):
    return call.func.attr if isinstance(call.func, ast.Attribute) else getattr(call.func, "id", None)


def direct_stdout_reads(path):
    """(qualified function, line) of each `.stdout` taken straight from an exec or guard_exec call in `path`."""
    reads = []

    def visit(node, scope):
        for child in ast.iter_child_nodes(node):
            if isinstance(child, (ast.FunctionDef, ast.AsyncFunctionDef, ast.ClassDef)):
                visit(child, scope + [child.name])
                continue
            if (isinstance(child, ast.Attribute) and child.attr == "stdout" and isinstance(child.value, ast.Call)
                    and _callee(child.value) in DIRECT_READ_CALLS):
                reads.append((".".join(scope) or "<module>", child.lineno))
            visit(child, scope)

    with open(path) as source:
        visit(ast.parse(source.read(), path), [])
    return reads


def suite_sources(tests=TESTS):
    """Each Python file below a suite's directory under `tests`, at any depth, in order; `__pycache__` is the only directory skipped."""
    for suite in SUITES:
        for dirpath, dirnames, filenames in os.walk(os.path.join(tests, suite)):
            dirnames[:] = sorted(name for name in dirnames if name != "__pycache__")
            for name in sorted(filenames):
                if name.endswith(".py"):
                    yield os.path.join(dirpath, name)


def scan_direct_reads(tests=TESTS):
    """Every direct read in the Python files below the three suites under `tests`, keyed by (file, function) to its lines."""
    reads = {}
    for path in suite_sources(tests):
        for scope, line in direct_stdout_reads(path):
            reads.setdefault((os.path.relpath(path, tests), scope), []).append(line)
    return reads


def roster_failures(roster, reads):
    """Each way the reads and the roster disagree: an unlisted read, a count that differs, an entry whose read is gone."""
    failures = []
    for key in sorted(set(reads) | set(roster)):
        path, function = key
        lines = reads.get(key, [])
        if key not in roster:
            failures.append(f"{path} {function}: {len(lines)} unlisted direct read(s) of .stdout, at lines {lines}")
        elif not lines:
            failures.append(f"{path} {function}: the roster lists {roster[key][0]} read(s), but the function holds none (stale)")
        elif roster[key][0] != len(lines):
            failures.append(f"{path} {function}: {len(lines)} direct read(s) at lines {lines}, the roster lists {roster[key][0]}")
    return failures


class DirectStdoutReads(unittest.TestCase):
    """The suites' direct `.stdout` reads are the roster's, exactly: an unlisted read, a wrong count and a stale entry each fail."""

    def tree(self, appended=None, replaced=None, created=None):
        """A copy of the suites' Python files below their directories, with `created` files, `appended` text and `replaced` pairs."""
        root = tempfile.mkdtemp(prefix="imagesuite-test-reads-")
        self.addCleanup(shutil.rmtree, root, True)
        for path in suite_sources(TESTS):
            target = os.path.join(root, os.path.relpath(path, TESTS))
            os.makedirs(os.path.dirname(target), exist_ok=True)
            shutil.copy(path, target)
        for relative, text in (created or {}).items():
            os.makedirs(os.path.dirname(os.path.join(root, relative)), exist_ok=True)
            with open(os.path.join(root, relative), "w") as target:
                target.write(text)
        for relative, text in (appended or {}).items():
            with open(os.path.join(root, relative), "a") as target:
                target.write(text)
        for relative, pairs in (replaced or {}).items():
            path = os.path.join(root, relative)
            with open(path) as source:
                text = source.read()
            for old, new in pairs:
                self.assertIn(old, text, relative)
                text = text.replace(old, new, 1)
            with open(path, "w") as target:
                target.write(text)
        return root

    def test_the_tree_holds_exactly_the_roster(self):
        self.assertEqual(roster_failures(DIRECT_READ_ROSTER, scan_direct_reads()), [])

    def test_with_an_empty_roster_every_read_is_refused(self):
        reads = scan_direct_reads()
        failures = roster_failures({}, reads)
        self.assertEqual(len(failures), len(reads))
        for path, function in reads:
            self.assertTrue(any(failure.startswith(f"{path} {function}:") for failure in failures), (path, function))

    def test_a_planted_bare_read_fails_naming_its_file_and_function(self):
        root = self.tree(appended={"locus-runtime-image/stack.py":
                                   "\n\ndef planted_probe(stack):\n    return stack.exec(\"id\").stdout\n"})
        failures = roster_failures(DIRECT_READ_ROSTER, scan_direct_reads(root))
        self.assertEqual(len(failures), 1, failures)
        self.assertTrue(failures[0].startswith("locus-runtime-image/stack.py planted_probe:"), failures)

    def test_a_read_through_a_helper_is_not_a_read(self):
        root = self.tree(appended={"locus-runtime-image/stack.py":
                                   "\n\ndef through_helper(stack):\n    return read_output(stack.exec(\"id\"), \"the id\")\n"})
        self.assertEqual(roster_failures(DIRECT_READ_ROSTER, scan_direct_reads(root)), [])

    def test_a_second_read_in_a_listed_function_fails_its_count(self):
        root = self.tree(replaced={"locus-runtime-image/memory.py": [
            ("def group_stat(stack, uid):\n", "def group_stat(stack, uid):\n    stack.exec(\"true\").stdout\n")]})
        failures = roster_failures(DIRECT_READ_ROSTER, scan_direct_reads(root))
        self.assertEqual(len(failures), 1, failures)
        self.assertTrue(failures[0].startswith("locus-runtime-image/memory.py group_stat:"), failures)
        self.assertIn("the roster lists 1", failures[0])

    def test_a_listed_function_that_holds_no_read_is_a_stale_entry(self):
        roster = dict(DIRECT_READ_ROSTER)
        roster[("builder-image/headroom.py", "read")] = (1, "pending")
        failures = roster_failures(roster, scan_direct_reads())
        self.assertEqual(len(failures), 1, failures)
        self.assertTrue(failures[0].startswith("builder-image/headroom.py read:") and "(stale)" in failures[0], failures)

    def test_a_direct_read_in_a_file_below_a_suite_directory_is_refused(self):
        # A helper below a suite's directory, imported by one of its entry scripts: the scan reads every Python file below the suite.
        root = self.tree(
            created={"builder-image/helpers/direct_read.py": 'def observation(stack):\n    return stack.exec("id").stdout\n'},
            appended={"builder-image/isolation.py": "\nfrom helpers.direct_read import observation as planted_read\n\n\n"
                                                    "def planted_nested(stack):\n    return planted_read(stack)\n"})
        self.assertEqual(direct_stdout_reads(os.path.join(root, "builder-image", "helpers", "direct_read.py")), [("observation", 2)])
        failures = roster_failures(DIRECT_READ_ROSTER, scan_direct_reads(root))
        self.assertEqual(len(failures), 1, failures)
        self.assertTrue(failures[0].startswith("builder-image/helpers/direct_read.py observation:"), failures)

    def test_a_file_in_a_pycache_directory_is_not_scanned(self):
        root = self.tree(created={"builder-image/__pycache__/cached.py": 'def cached(stack):\n    return stack.exec("id").stdout\n'})
        self.assertEqual(roster_failures(DIRECT_READ_ROSTER, scan_direct_reads(root)), [])


class ObservationAnswers(unittest.TestCase):
    """What a probe's output or a container's state may answer: a word from a successful exec, and no process in a stopped container."""

    def probe(self, returncode, stdout):
        return subprocess.CompletedProcess([], returncode, stdout, "daemon error")

    def test_the_word_of_a_successful_probe_is_read(self):
        self.assertEqual(imagesuite.read_word(self.probe(0, "present\n"), ("present", "absent"), "the probe"), "present")

    def test_a_failed_probe_is_no_answer_whatever_it_printed(self):
        for returncode, stdout in ((1, "absent\n"), (125, "")):
            with self.subTest(returncode=returncode, stdout=stdout):
                with self.assertRaises(SystemExit):
                    imagesuite.read_word(self.probe(returncode, stdout), ("present", "absent"), "the probe")

    def test_output_of_neither_word_is_no_answer(self):
        with self.assertRaises(SystemExit):
            imagesuite.read_word(self.probe(0, ""), ("present", "absent"), "the probe")

    def test_a_call_refused_as_not_running_or_restarting_lists_nothing(self):
        for refusal in ("container e1 is not running",
                        "Container e1 is restarting, wait until the container is running"):
            with self.subTest(refusal=refusal):
                done = subprocess.CompletedProcess([], 1, "", f"Error response from daemon: {refusal}")
                self.assertEqual(imagesuite.listing(done, "the listing"), "")

    def test_any_other_failed_call_fails_the_listing(self):
        for stderr in ("Error response from daemon: Container e1 is paused, unpause the container before exec",
                       "OCI runtime exec failed"):
            with self.subTest(stderr=stderr):
                with self.assertRaises(SystemExit):
                    imagesuite.listing(subprocess.CompletedProcess([], 1, "", stderr), "the listing")

    def test_a_successful_call_lists_its_output(self):
        self.assertEqual(imagesuite.listing(subprocess.CompletedProcess([], 0, "a\n", ""), "the listing"), "a\n")

    def test_a_required_reading_is_a_successful_commands_output_of_the_facts_shape(self):
        self.assertEqual(imagesuite.required(self.probe(0, "user:[31]\n"), r"user:\[([0-9]+)\]", "the namespace").group(1),
                         "31")
        self.assertEqual(imagesuite.required("max", r"max|[0-9]+", "the limit").group(0), "max")
        for reading in (self.probe(1, "user:[31]\n"), self.probe(0, ""), "", None, "user:", "net:[31]"):
            with self.subTest(reading=reading):
                with self.assertRaises(SystemExit) as failed:
                    imagesuite.required(reading, r"user:\[[0-9]+\]", "the namespace")
                self.assertIn("the namespace was not read", str(failed.exception.code))

    def test_a_role_is_killed_only_when_listed_and_its_kill_must_be_delivered(self):
        class Container:
            def __init__(self, returncode):
                self.returncode, self.commands = returncode, []

            def exec(self, command):
                self.commands.append(command)
                return subprocess.CompletedProcess([], self.returncode, "", "kill: no such process")

        delivered = Container(0)
        imagesuite.kill_role(delivered, 41, "the role killed")
        self.assertEqual(delivered.commands, ["kill -9 41"])
        for pid in (None, 0, -1, "41"):
            with self.subTest(pid=pid):
                unlisted = Container(0)
                with self.assertRaises(SystemExit) as failed:
                    imagesuite.kill_role(unlisted, pid, "the role killed")
                self.assertIn("no role process is listed", str(failed.exception.code))
                self.assertEqual(unlisted.commands, [])
        undelivered = Container(1)
        with self.assertRaises(SystemExit) as failed:
            imagesuite.kill_role(undelivered, 41, "the role killed")
        self.assertIn("the kill of process 41 exited 1", str(failed.exception.code))

    def test_a_listing_in_word_form_is_read_from_a_command_that_exits_zero(self):
        self.assertEqual(imagesuite.read_listing(self.probe(0, "present\n/a: 1\n"), "the listing"), ["/a: 1"])
        self.assertEqual(imagesuite.read_listing(self.probe(0, "absent\n"), "the listing"), [])

    def test_a_failed_or_wordless_listing_is_no_answer(self):
        for returncode, stdout in ((1, "absent\n"), (125, ""), (0, ""), (0, "present\n"), (0, "absent\n/a: 1\n")):
            with self.subTest(returncode=returncode, stdout=stdout):
                with self.assertRaises(SystemExit):
                    imagesuite.read_listing(self.probe(returncode, stdout), "the listing")

    def test_a_counter_that_is_not_read_is_refused_not_read_as_zero(self):
        self.assertEqual(imagesuite.parse_counters("oom 0\noom_kill 1\n", ("oom", "oom_kill"), "the events"),
                         {"oom": 0, "oom_kill": 1})
        with self.assertRaises(SystemExit):
            imagesuite.parse_counters("oom 0\n", ("oom", "oom_kill"), "the events")

    def test_a_table_is_read_only_from_a_command_that_exits_zero(self):
        self.assertEqual(imagesuite.read_output(self.probe(0, "table\n"), "the table"), "table\n")
        with self.assertRaises(SystemExit):
            imagesuite.read_output(self.probe(1, "table\n"), "the table")


class SelfRoles(unittest.TestCase):
    """A self role's process is the keeper's own executable as `role NAME`, and nothing else is."""

    def test_a_self_role_is_cyfr_locus_role_name_alone(self):
        for name in ("runtime", "builds"):
            self.assertTrue(imagesuite.self_role(f"/usr/local/bin/cyfr-locus role {name}", name))
            self.assertTrue(imagesuite.self_role(f"cyfr-locus role {name}", name))
        self.assertFalse(imagesuite.self_role("/usr/local/bin/cyfr-locus role runtime --runner /x", "runtime"))
        self.assertFalse(imagesuite.self_role("/usr/local/bin/cyfr-locus role builds", "runtime"))
        self.assertFalse(imagesuite.self_role("/usr/local/bin/cyfr-locus role runtime", "builds"))
        self.assertFalse(imagesuite.self_role("/usr/local/bin/cyfr-locus serve --self-role builds", "builds"))
        self.assertFalse(imagesuite.self_role("/usr/local/bin/node service.js role builds", "builds"))

# A suite's one-off containers as its functions start them, each call to
# `run` recorded instead of made: the first `docker run` ends the call.
ONE_OFF = r"""
import json, os, sys, types
suite, case = sys.argv[1:]
sys.path.insert(0, suite)
calls = []
class Started(Exception):
    pass
def fake(*args, **kwargs):
    calls.append(list(args))
    if args[:2] == ("docker", "run"):
        raise Started
    return types.SimpleNamespace(returncode=0, stdout="", stderr="")
if case == "keeper_run":
    import namespace as m
    m.run = fake
    call = lambda: m.keeper_run("image", "true")
elif case == "prerequisites":
    import namespace as m
    m.run = fake
    m.shutil = types.SimpleNamespace(which=lambda name: "/usr/bin/docker")
    m.os = types.SimpleNamespace(path=types.SimpleNamespace(isfile=lambda path: True), getpid=os.getpid)
    call = lambda: m.prerequisites("image")
elif case == "dial":
    import runners as m
    m.run = fake
    call = lambda: m.dial(types.SimpleNamespace(project="project", container="c", image="image"), 7, "host:1")
try:
    call()
except Started:
    pass
print(json.dumps([c for c in calls if c[:2] == ["docker", "run"]]))
"""


class OneOffNames(unittest.TestCase):
    """A one-off container a suite starts is named only under
    PROOF_RUN_PREFIX, so CI, which sets none, starts it unnamed."""

    def started(self, suite, case, prefix):
        env = {k: v for k, v in os.environ.items() if k != "PROOF_RUN_PREFIX"}
        if prefix:
            env["PROOF_RUN_PREFIX"] = prefix
        result = subprocess.run([sys.executable, "-I", "-B", "-c", ONE_OFF, os.path.join(TESTS, suite), case],
                                capture_output=True, text=True, timeout=60, env=env)
        self.assertEqual(result.returncode, 0, result.stderr)
        runs = json.loads(result.stdout)
        self.assertEqual(len(runs), 1, runs)
        return runs[0]

    def test_run_name_is_nothing_without_the_prefix(self):
        with mock.patch.object(imagesuite, "PROJECT_PREFIX", ""):
            self.assertEqual(imagesuite.run_name("x"), [])
        with mock.patch.object(imagesuite, "PROJECT_PREFIX", "cyfr-0123456789-1-"):
            self.assertEqual(imagesuite.run_name("cyfr-0123456789-1-x"), ["--name", "cyfr-0123456789-1-x"])

    def test_each_one_off_container_is_named_only_under_the_prefix(self):
        for suite, case in (("locus-runtime-image", "keeper_run"), ("locus-runtime-image", "prerequisites"),
                            ("locus-runtime-image", "dial")):
            with self.subTest(case=case):
                self.assertNotIn("--name", self.started(suite, case, None))
                args = self.started(suite, case, "cyfr-0123456789-1-")
                self.assertIn("--name", args)
                name = args[args.index("--name") + 1]
                self.assertTrue(name.startswith("cyfr-0123456789-1-") or name.startswith("project-"), name)


class Bytecode(unittest.TestCase):
    def test_no_entry_script_writes_bytecode(self):
        # Under `-X pycache_prefix` Python reads and writes every bytecode
        # cache below a fresh directory and ignores the __pycache__
        # directories beside the sources, so a stale cache under tests/ (an
        # empty directory, or a valid .pyc) neither hides a write nor answers
        # an import. A .pyc below the directory's copy of tests/ is one an
        # entry script wrote; the standard library's land elsewhere in it.
        prefix = tempfile.mkdtemp(prefix="imagesuite-test-pycache-")
        self.addCleanup(shutil.rmtree, prefix, True)
        mirror = os.path.join(prefix, TESTS.lstrip(os.sep))
        ran = set()
        for suite in SUITES:
            for script in sorted(glob.glob(os.path.join(TESTS, suite, "*.py"))):
                with open(script) as f:
                    if '__name__ == "__main__"' not in f.read():
                        continue
                # The script's own module code runs, its siblings' imports
                # among it, and its __main__ block does not.
                result = subprocess.run(
                    [sys.executable, "-I", "-X", f"pycache_prefix={prefix}", "-c",
                     "import runpy, sys; runpy.run_path(sys.argv[1], run_name='imported')", script],
                    capture_output=True, text=True, timeout=60)
                self.assertEqual(result.returncode, 0, f"{script}\n{result.stderr}")
                ran.add(suite)
                written = sorted(os.path.relpath(path, mirror)
                                 for path in glob.glob(os.path.join(mirror, "**", "*.pyc"), recursive=True))
                self.assertEqual(written, [], f"{os.path.relpath(script, TESTS)} wrote bytecode")
        # Each suite's entry scripts ran, so a glob that matched nothing
        # does not pass the case.
        self.assertEqual(ran, set(SUITES))


class GuardFailed(unittest.TestCase):
    """A guard's failure read from its `docker inspect` record (`imagesuite.guard_failed`)."""

    def record(self, status, exit_code, restarts, health=None):
        # RestartCount is the record's own field, beside State.
        state = {"Status": status, "Running": status in ("running", "restarting"), "Restarting": status == "restarting",
                 "ExitCode": exit_code}
        if health:
            state["Health"] = {"Status": health}
        return {"State": state, "RestartCount": restarts}

    def test_a_guard_that_exited_with_an_error_failed(self):
        self.assertTrue(imagesuite.guard_failed(self.record("exited", 1, 0)))

    def test_a_guard_between_one_exit_and_its_next_start_failed_by_its_restart_count(self):
        # Inspected mid-restart, Docker reports it running and restarting
        # with ExitCode 0: only RestartCount says it failed, and the count
        # is not under State (reading it there raises KeyError).
        self.assertTrue(imagesuite.guard_failed(self.record("restarting", 0, 1)))
        self.assertTrue(imagesuite.guard_failed(self.record("running", 0, 2, health="starting")))

    def test_a_healthy_guard_has_not_failed(self):
        self.assertFalse(imagesuite.guard_failed(self.record("running", 0, 0, health="healthy")))
        self.assertFalse(imagesuite.guard_failed(self.record("running", 0, 1, health="healthy")))

    def test_a_guard_still_starting_for_the_first_time_has_not_failed(self):
        self.assertFalse(imagesuite.guard_failed(self.record("running", 0, 0, health="starting")))


class PoolBounds(unittest.TestCase):
    """The bound of each kind of spawn as the keeper sets it, and the settings that size the pool's work."""

    MIB = 1 << 20

    def test_a_build_is_bounded_alike_on_every_pool(self):
        for work in (0, 512 * self.MIB, 64 << 30):
            self.assertEqual(imagesuite.cap_bytes("build", work), 1 << 30)

    def test_a_runner_and_a_session_take_half_of_the_work_never_under_their_least(self):
        least = imagesuite.LEAST_CAP_BYTES
        self.assertEqual(least, {"runner": 416 * self.MIB, "session": 384 * self.MIB})
        self.assertEqual([imagesuite.cap_bytes(kind, 0) for kind in ("warm", "run", "program", "terminal")],
                         [least["runner"], least["runner"], least["session"], least["session"]])
        self.assertEqual(imagesuite.cap_bytes("run", 2 * least["runner"] + 1), least["runner"])
        self.assertEqual(imagesuite.cap_bytes("run", 2 * least["runner"] + 2), least["runner"] + 1)
        self.assertEqual(imagesuite.cap_bytes("program", 1000 * self.MIB + 2), 500 * self.MIB + 1)

    def meminfo(self, status, stdout):
        calls = []

        def run(*args, check=True, env=None, timeout=None):
            calls.append(args)
            return subprocess.CompletedProcess(args, status, stdout, "" if status == 0 else "daemon error")

        patch = mock.patch.object(imagesuite, "run", run)
        patch.start()
        self.addCleanup(patch.stop)
        return calls

    def test_the_reserve_leaves_exactly_the_work_and_no_share(self):
        calls = self.meminfo(0, "16000000\n")
        self.assertEqual(imagesuite.work_settings("image", 1 << 30),
                         {"LOCUS_CORE_RESERVE_BYTES": str(16_000_000 * 1024 - (1 << 30)), "LOCUS_SERVICE_BYTES": "0"})
        self.assertEqual(calls[0][:2], ("docker", "run"))
        self.assertIn("/proc/meminfo", calls[0])

    def test_a_failed_read_or_a_machine_too_small_is_no_pool(self):
        for status, stdout, work in ((1, "16000000\n", 1 << 30), (0, "\n", 1 << 30), (0, "1024\n", 1 << 30)):
            with self.subTest(status=status, stdout=stdout):
                self.meminfo(status, stdout)
                with self.assertRaises(SystemExit):
                    imagesuite.work_settings("image", work)


class PoolWire(unittest.TestCase):
    """The pool wire's signer is the wire's own: each service's pool key and header, from what it holds of a home, are
    the vector's, and a service's route is asked in its own route, header and body."""

    def test_each_services_key_and_header_are_the_vectors(self):
        wire = imagesuite.POOL_WIRE
        # What the backends service holds of the home, and what the builds service does: the request key.
        held = {"backends": wire["key_hex"], "builds": wire["services"]["builds"]["request_key_hex"]}
        # Those with a listener: the runtime is asked over its home's stream.
        self.assertEqual(sorted([*wire["services"], "runtime"]), sorted(imagesuite.ROLE_KINDS))
        for service, vector in wire["services"].items():
            pool_key = imagesuite.pool_key(service, bytes.fromhex(held[service]))
            self.assertEqual(pool_key.hex(), vector["pool_key_hex"])
            home = re.search(r" home=(\S+) ", vector["header"])[1]
            self.assertEqual(imagesuite.pool_header(service, home, pool_key, wire["ts"], wire["body"].encode()), vector["header"])
        self.assertEqual(imagesuite.pool_body(512), wire["body"])

    def test_a_report_is_asked_on_the_route_under_the_signers_key(self):
        seen = []
        # The wall the stand-in's report names; a report naming none fails the suite.
        walls, counters = ["lacking"], []

        class Handler(http.server.BaseHTTPRequestHandler):
            def do_POST(self):
                body = self.rfile.read(int(self.headers["content-length"]))
                seen.append((self.path, self.headers[imagesuite.POOL_WIRE["auth_header"]], body))
                answer = json.dumps({"v": 2, "report": {"boot": "0" * 32, "budget": 0, "work": 0, "floor": 0, "used": 0,
                                                        "wall": walls[0], "counters": counters}}).encode()
                self.send_response(200)
                self.send_header("content-length", str(len(answer)))
                self.end_headers()
                self.wfile.write(answer)

            def log_message(self, *_args):
                pass

        server = http.server.HTTPServer(("127.0.0.1", 0), Handler)
        threading.Thread(target=server.serve_forever, daemon=True).start()
        try:
            home = imagesuite.Home(secret=bytes(range(32)))
            base = f"http://127.0.0.1:{server.server_port}"
            ask = imagesuite.pool_asks(base, "builds", home)
            self.assertEqual(imagesuite.pool_reports(ask, "builds"), ("0" * 32, []))
            imagesuite.pool_ask(base, "builds", home, after=7, signer="backends")
            counters.append({"rev": 1, "day": "2026-12-29", "kind": "build", "athanor": f"{home.id}/ath_one", "bytes": 5})
            self.assertEqual([c["athanor"] for c in imagesuite.pool_reports(ask, "builds")[1]], ["ath_one"])
            counters[0]["athanor"] = f"{imagesuite.Home().id}/ath_one"
            with self.assertRaises(SystemExit):
                imagesuite.pool_reports(ask, "builds")
            counters.clear()
            for wall in (None, "vm"):
                walls[0] = wall
                with self.assertRaises(SystemExit):
                    imagesuite.pool_reports(ask, "builds")
        finally:
            server.shutdown()
            server.server_close()
        (path, header, body), (_, other, _) = seen[:2]
        self.assertEqual(path, imagesuite.POOL_WIRE["route"])
        self.assertEqual(body, b'{"v":2,"after":0}')
        ts = int(header.split("ts=")[1].split()[0])
        self.assertEqual(header, imagesuite.pool_header("builds", home.id, imagesuite.pool_key("builds", home.key("builds")), ts, body))
        self.assertNotEqual(header.split("mac=")[1], other.split("mac=")[1])


class TheStack(unittest.TestCase):
    """The stack a suite runs is docker-compose.yml's, laid down in the project's own directory, at its fixed addresses."""

    def release(self, **environment):
        with open(os.path.join(TESTS, "..", "contracts", "vectors", "locus_roles.json"), encoding="utf-8") as handle:
            table = json.load(handle)
        with mock.patch.dict(os.environ, environment, clear=False):
            if "CYFR_NET" not in environment:
                os.environ.pop("CYFR_NET", None)
            return imagesuite.release_of(table["release"])

    def test_the_release_has_the_stacks_addresses(self):
        for net, environment in (("172.16.241", {}), ("172.16.241", {"CYFR_NET": ""}), ("172.16.242", {"CYFR_NET": "172.16.242"})):
            with self.subTest(environment=environment):
                release = self.release(**environment)
                self.assertEqual(release["endpoint_address"], f"{net}.130")
                self.assertEqual(release["home_address"], f"{net}.2")
                self.assertEqual(release["subnet"], f"{net}.0/25")
        # They are the ones docker-compose.yml gives cyfrd and names to the guard.
        with open(imagesuite.COMPOSE_FILE, encoding="utf-8") as handle:
            shipped = handle.read()
        for line in ("        ipv4_address: ${CYFR_NET:-172.16.241}.130\n", "        ipv4_address: ${CYFR_NET:-172.16.241}.2\n",
                     "        - subnet: ${CYFR_NET:-172.16.241}.0/25\n",
                     "      - CYFR_GUARD_CONTROL_PLANE=${CYFR_NET:-172.16.241}.130,${CYFR_NET:-172.16.241}.2\n"):
            self.assertEqual(shipped.count(line), 1, line)

    def test_the_projects_file_is_docker_compose_yml_in_a_folder_of_its_own(self):
        scratch = tempfile.mkdtemp(prefix="imagesuite-test-stack-")
        self.addCleanup(shutil.rmtree, scratch, True)
        dest = imagesuite.materialize_compose(scratch)
        self.assertEqual(dest, os.path.join(scratch, "docker-compose.yml"))
        with open(dest, encoding="utf-8") as handle:
            text = handle.read()
        with open(imagesuite.COMPOSE_FILE, encoding="utf-8") as handle:
            shipped = handle.read()
        # The four things a checkout has and a folder of its own does not are in the shipped file, and none of them
        # in the project's.
        for gone in ("name: cyfr-checkout\n", '    profiles: ["locus"]\n', "./apps/locus/keeper/seccomp/", "${CYFRD_IMAGE:?"):
            self.assertIn(gone, shipped)
            self.assertNotIn(gone, text)
        self.assertNotRegex(text, r"(?m)^name:")
        self.assertIn("seccomp=./container.seccomp.json", text)
        self.assertIn("seccomp=./keeper.seccomp.json", text)
        self.assertIn("image: ${CYFRD_IMAGE:-cyfr:unused}\n", text)
        # Every other line is the shipped file's.
        changed = set(text.splitlines()) - set(shipped.splitlines())
        self.assertEqual(sorted(line.strip() for line in changed),
                         ["- seccomp=./container.seccomp.json", "- seccomp=./keeper.seccomp.json", "image: ${CYFRD_IMAGE:-cyfr:unused}"])

    def test_every_suite_mounts_a_folder_of_homes_of_its_own_where_the_shipped_stack_does(self):
        with open(imagesuite.COMPOSE_FILE, encoding="utf-8") as handle:
            shipped = handle.read()
        self.assertEqual(shipped.count(f"      - ./data/locus:{imagesuite.LocusFolder.PATH}\n"), 1)
        for rel in (os.path.join("locus-runtime-image", "compose.runtime.yml"), os.path.join("builder-image", "compose.builds.yml"),
                    os.path.join("locus-backends-image", "compose.backends.yml")):
            with open(os.path.join(TESTS, rel), encoding="utf-8") as handle:
                text = handle.read()
            self.assertIn(f"      - locus-folder:{imagesuite.LocusFolder.PATH}\n", text)
            self.assertIn("volumes:\n  locus-folder:\n", text)

    def test_a_home_is_known_by_the_vectors_file(self):
        with open(os.path.join(TESTS, "..", "contracts", "vectors", "locus_homes.json"), encoding="utf-8") as handle:
            vectors = json.load(handle)
        file = vectors["homes"][0]
        self.assertEqual(imagesuite.home_file(file["secret_hex"]), file["text"])
        keys = vectors["keys"]
        home = imagesuite.Home(secret=bytes.fromhex(keys["secret_hex"]))
        for role in ("builds", "backends"):
            self.assertEqual(home.key(role).hex(), keys[f"{role}_hex"])
            self.assertEqual(home.unseen(role), [keys["secret_hex"], keys[f"{role}_hex"]])

    def test_a_home_is_drawn_and_no_two_are_one(self):
        one, other = imagesuite.Home(), imagesuite.Home()
        self.assertRegex(one.id, r"\A[a-z2-7]{16}\Z")
        self.assertEqual(len(one.secret), 32)
        self.assertNotEqual((one.id, one.secret), (other.id, other.secret))

    def test_a_stacks_homes_have_their_files_once_and_what_a_suite_then_does_stands(self):
        calls = []

        class Folder:
            def __init__(self, image, project):
                calls.append(("made", image, project))

            def knows(self, home, secret):
                calls.append(("knows", home, secret))

        class Suite(imagesuite.Stack):
            image, served = "image", [imagesuite.Home(), imagesuite.Home()]

            def compose(self, *args, check=True):
                return subprocess.CompletedProcess(args, 0, "", "")

            def logs(self):
                return ""

        with mock.patch.object(imagesuite, "LocusFolder", Folder):
            stack = Suite("imagesuite-test-homes")
            self.addCleanup(stack.down)
            stack.known()
            stack.known()
        self.assertEqual(calls, [("made", "image", stack.project)] + [("knows", home.id, home.secret.hex()) for home in Suite.served])


class Health(unittest.TestCase):
    """The image's probe asks each role at its own port by its own wire, and none where no folder of homes starts one."""

    SCRIPT = os.path.join(TESTS, "..", "apps", "locus", "health.sh")

    def test_each_role_is_asked_at_its_port(self):
        with open(self.SCRIPT, encoding="utf-8") as handle:
            script = handle.read()
        with open(os.path.join(TESTS, "..", "contracts", "vectors", "locus_roles.json"), encoding="utf-8") as handle:
            ports = {role["name"]: role["port"] for role in json.load(handle)["roles"]}
        for role in ("runtime", "builds", "backends"):
            self.assertIn(f'cyfr-locus role-check {role} "$address:{ports[role]}"', script)
        # A home that is made in a checkout asks for each there too (scripts/prepare-home.sh).
        with open(os.path.join(TESTS, "..", "scripts", "prepare-home.sh"), encoding="utf-8") as handle:
            prepares = handle.read()
        for member, role in (("address", "runtime"), ("builds", "builds"), ("backends", "backends")):
            self.assertIn(f'"{member}": "locus:{ports[role]}"', prepares)

    def probe(self, folder):
        """The probe's end where the folder of homes is `folder`, on a machine whose guard has no address: what is asked
        first is whether there is anybody to ask."""
        with open(self.SCRIPT, encoding="utf-8") as handle:
            script = handle.read().replace("/srv/locus/homes", folder)
        quiet = "awk() { :; }\n"
        return subprocess.run(["sh", "-c", quiet + script], capture_output=True, text=True)

    def test_without_the_folder_of_homes_it_is_unhealthy_and_says_so(self):
        scratch = tempfile.mkdtemp(prefix="imagesuite-test-health-")
        self.addCleanup(shutil.rmtree, scratch, True)
        gone = self.probe(os.path.join(scratch, "homes"))
        self.assertEqual(gone.returncode, 1)
        self.assertIn("no role is started", gone.stderr)
        there = self.probe(scratch)
        self.assertEqual(there.returncode, 1)
        self.assertIn("no island address", there.stderr)


class Redaction(unittest.TestCase):
    """What a teardown prints under CI carries no registered value and no credential's shape."""

    def test_ci_teardown_log_dump_scrubs_registered_secrets(self):
        import io
        from contextlib import redirect_stderr, redirect_stdout

        canary = "canary-secret-value-for-redaction-test"
        setup_token = "a1" * 32
        cookie = "sess_cookie_secret_value_12345"

        class LeakingStack(imagesuite.Stack):
            def __init__(self, project):
                super().__init__(project)
                self.down_calls = 0

            def compose(self, *args, check=True):
                self.down_calls += 1
                if self.down_calls == 1:
                    return subprocess.CompletedProcess(
                        list(args), 1,
                        f"down stdout normal diagnostic\nleaked canary {canary}\n",
                        f"down stderr normal detail\nSet-Cookie: __Host-cyfr_session={cookie}; Path=/\n"
                        f"http://localhost:4000/setup#{setup_token}\n",
                    )
                return subprocess.CompletedProcess(list(args), 0, "", "")

            def logs(self):
                return (
                    f"normal log line 1\n"
                    f"leaked={canary}\n"
                    f"link=http://localhost:4000/setup#{setup_token}\n"
                    f"Cookie: cyfr_session={cookie}\n"
                    f"normal log line 2"
                )

        stack = LeakingStack("redaction-probe")
        stack.redact_in_logs(canary)
        stack.redact_in_logs(setup_token)
        stack.redact_in_logs(cookie)
        stdout, stderr = io.StringIO(), io.StringIO()
        with mock.patch.dict(os.environ, {"CI": "true"}, clear=False), mock.patch.object(imagesuite, "DOWN_RETRY_S", 0):
            with redirect_stdout(stdout), redirect_stderr(stderr):
                stack.down()
        out, err = stdout.getvalue(), stderr.getvalue()
        for secret in (canary, setup_token, cookie):
            self.assertNotIn(secret, out)
            self.assertNotIn(secret, err)
        self.assertIn("normal log line 1", out)
        self.assertIn("normal log line 2", out)
        self.assertIn("down stdout normal diagnostic", err)
        self.assertIn("down stderr normal detail", err)
        self.assertIn(imagesuite.MARKER, out)
        self.assertIn(imagesuite.MARKER, err)

        helper_diag = imagesuite.redact_diagnostics(
            f"helper failed cleanly\nhttp://localhost:4000/setup#{setup_token}\n"
            f"cyfr_session={cookie}\nvalue={canary}\n"
            f'{{"cookie": "unregistered_json_cookie_999", "setup_token": "unregistered_setup_888", '
            f'"token": "unregistered_tok_777", "status": "ok", "count": 42}}\n'
            f"kept context line",
            (canary, setup_token, cookie),
        )
        for item in (canary, setup_token, cookie, "unregistered_json_cookie_999", "unregistered_setup_888", "unregistered_tok_777"):
            self.assertNotIn(item, helper_diag)
        self.assertIn("helper failed cleanly", helper_diag)
        self.assertIn('"status": "ok", "count": 42', helper_diag)
        self.assertIn("kept context line", helper_diag)

    def test_it_prints_what_the_proofs_print(self):
        """The cases that the proofs' own redaction is held to (tests/browser/lib-test.mjs)."""
        with open(os.path.join(imagesuite.ROOT, "tests/lib/redaction.json"), encoding="utf-8") as file:
            for case in json.load(file)["cases"]:
                with self.subTest(case["why"]):
                    self.assertEqual(imagesuite.redact_diagnostics(case["text"], case["secrets"]), case["printed"])


if __name__ == "__main__":
    unittest.main()

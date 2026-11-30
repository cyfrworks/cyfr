# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
"""The runner suite's dial from a namespace, with docker stubbed.

A dial is a required reading: curl ran and tried the address, and met no
route, a refusal, a connection, or a timeout by its own status for one.
An observer that could not enter the namespace, and any result of none of
the four, fail the proof, where they were once taken for a timeout and so
for a route.

Usage: python3 -I tests/locus-runtime-image/runners_test.py
"""

import os
import subprocess
import sys
import types
import unittest
from unittest import mock

sys.dont_write_bytecode = True
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

import runners  # noqa: E402

STACK = types.SimpleNamespace(project="fake", container="fake", image="fake",
                              observe=lambda script: subprocess.CompletedProcess([], 0, "", ""))
TRYING = "*   Trying 172.17.0.1:9...\n"


def dialled(status, stderr):
    """A dial whose namespace's curl exited `status`, saying `stderr`."""
    with mock.patch.object(runners, "run", lambda *_a, **_kw: subprocess.CompletedProcess([], status, "", stderr)), \
            mock.patch.object(runners, "run_name", lambda _name: []):
        return runners.dial(STACK, 42, "172.17.0.1:9")[0]


class Dial(unittest.TestCase):
    def test_each_result_curl_met_is_read(self):
        for status, said, met in ((7, "* Immediate connect fail for 172.17.0.1: Network is unreachable", "unreachable"),
                                  (7, "* connect to 172.17.0.1 port 9 failed: Connection refused", "refused"),
                                  (52, "* Connected to 172.17.0.1 (172.17.0.1) port 9", "connected"),
                                  (28, "* Connection timed out after 3001 milliseconds", "timeout")):
            with self.subTest(met=met):
                self.assertEqual(dialled(status, TRYING + said), met)

    def test_an_observer_that_did_not_dial_fails(self):
        with self.assertRaises(SystemExit) as failed:
            dialled(1, "nsenter: failed to enter namespace")
        self.assertIn("was not read", str(failed.exception.code))

    def test_a_result_of_none_of_the_four_fails(self):
        with self.assertRaises(SystemExit):
            dialled(6, TRYING + "* Could not resolve host")

    def test_words_of_a_result_from_a_dial_that_never_tried_are_no_result(self):
        with self.assertRaises(SystemExit):
            dialled(125, "docker: Error response from daemon: failed to set up its network: Network is unreachable")


class NoRoute(unittest.TestCase):
    """The private-route proof whole, on the second review's stand-in: the role's dial must have run, and the
    runners' are dialled only from runners listed."""

    def proof(self, role_status, role_said, listed):
        def run(*args, **_kw):
            if args[1] == "exec":
                return subprocess.CompletedProcess(args, 0, "", "")
            if args[args.index("-t") + 1] == "41":
                return subprocess.CompletedProcess(args, role_status, "", role_said)
            return subprocess.CompletedProcess(args, 7, "", TRYING + "* Immediate connect fail: Network is unreachable")
        stack = types.SimpleNamespace(project="fake", container="fake", image="fake", host_gateway=lambda: "127.0.0.1",
                                      service_pid=lambda: 41, processes=lambda: [], runner_processes=lambda: listed)
        with mock.patch.object(runners, "run", run), mock.patch.object(runners, "run_name", lambda _n: []):
            runners.test_runner_has_no_route(stack, types.SimpleNamespace(host="test", port=1))

    def test_a_route_from_the_role_and_none_from_its_runners_passes(self):
        self.proof(7, TRYING + "* connect to 127.0.0.1 port 9 failed: Connection refused", [{"pid": 42, "uid": 31001}])

    def test_an_observer_that_did_not_enter_the_roles_namespace_fails(self):
        with self.assertRaises(SystemExit):
            self.proof(1, "nsenter: failed to enter namespace", [{"pid": 42, "uid": 31001}])

    def test_no_runner_listed_fails(self):
        with self.assertRaises(SystemExit) as failed:
            self.proof(7, TRYING + "* connect to 127.0.0.1 port 9 failed: Connection refused", [])
        self.assertIn("a runner is listed", str(failed.exception.code))



class Since(unittest.TestCase):
    """What reached the control plane for an execution after a time: its own calls and every refusal the header alone
    decided, which names no execution."""

    def plane(self, *requests):
        return types.SimpleNamespace(seen=lambda op=None, execution_id=None: list(requests))

    def test_a_refusal_of_no_execution_after_the_time_is_seen(self):
        refused = {"t": 2, "op": "fetch_artifact", "refused": "bad_mac"}
        self.assertEqual(runners.since(STACK, self.plane(refused), "exec_1", 1), [refused])

    def test_the_executions_own_calls_after_the_time_and_no_others(self):
        own = {"t": 2, "op": "fetch_artifact", "execution_id": "exec_1"}
        self.assertEqual(runners.since(STACK, self.plane(
            {"t": 0, "op": "fetch_artifact", "refused": "bad_mac"}, own,
            {"t": 2, "op": "fetch_artifact", "execution_id": "exec_2"},
            {"t": 2, "op": "fetch_artifact", "refused": "unsealable", "execution_id": "exec_2"},
            {"t": 2, "op": "report_events", "report": {}}), "exec_1", 1), [own])

class RunnerWorkers(unittest.TestCase):
    """A runner's workers counted from its threads' names, read here by sh from this process's own threads."""

    def counted(self, prefix=""):
        shell = lambda script: subprocess.run(["sh", "-c", f"{prefix}\n{script}"], capture_output=True, text=True)
        return runners.runner_workers(types.SimpleNamespace(observe=shell), os.getpid())

    def test_a_thread_whose_name_does_not_read_fails_the_count(self):
        with self.assertRaises(SystemExit) as failed:
            self.counted("cat() { return 1; }")
        self.assertIn(f"the threads of runner pid {os.getpid()}", str(failed.exception.code))

    def test_the_names_that_were_read_are_the_control(self):
        self.assertEqual(self.counted(), 0)
        self.assertEqual(self.counted("cat() { echo runner-worker; }"), len(os.listdir(f"/proc/{os.getpid()}/task")))


if __name__ == "__main__":
    unittest.main()

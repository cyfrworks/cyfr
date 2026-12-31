# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
"""The runtime stack's listings of its container, with docker stubbed.

A failed `docker exec`, `docker top` or `docker exec --privileged` is no
answer about what the container holds: the listings fail the observation.
Docker's refusal that the container is not running, or is restarting,
is the one exception, and it is read from the call.

Usage: python3 -I tests/locus-runtime-image/stack_test.py
"""

import json
import os
import shutil
import subprocess
import sys
import tempfile
import types
import unittest
from unittest import mock

sys.dont_write_bytecode = True
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

import runners  # noqa: E402
import stack  # noqa: E402
import imagesuite  # noqa: E402

CONTAINER = "cyfr-locus-runtime-1"
UID = 1001
HOME = os.path.join(stack.HOME_ROOT, "runner-a1")
PROCESS_LINE = "4242|1001,1001,1001,1001|00000000000000e0|/usr/local/bin/cyfr-runner\n"
HOME_LINE = "runner-a1\n"

# Docker's refusals of a call, as its error response names them.
OTHER = "OCI runtime exec failed: unable to start container process"
NOT_RUNNING = f"container {CONTAINER} is not running"
RESTARTING = f"Container {CONTAINER} is restarting, wait until the container is running"
PAUSED = f"Container {CONTAINER} is paused, unpause the container before exec"


def state(status, running, restarting):
    return {"Status": status, "Running": running, "Restarting": restarting, "StartedAt": "2026-10-28T00:00:00Z"}


RUNNING = state("running", True, False)
STOPPED = state("exited", False, False)
RESTARTING_STATE = state("restarting", True, True)


def docker(refusal=None, stdout="", container_state=RUNNING):
    """`run` standing in for docker: a call the daemon refuses exits 1 with its refusal on stderr, and any other call
    exits 0 with `stdout`. The inspection reports `container_state`, which a later read may find already changed."""

    def run(*args, check=True, env=None, timeout=None):
        if args[1] == "inspect":
            code, out, err = 0, json.dumps([{"State": container_state, "RestartCount": 0}]), ""
        elif refusal:
            code, out, err = 1, "", f"Error response from daemon: {refusal}"
        else:
            code, out, err = 0, stdout, ""
        if check and code != 0:
            sys.exit(f"FAIL: {' '.join(args)} exited {code}")
        return subprocess.CompletedProcess(args, code, out, err)

    return run


class Listings(unittest.TestCase):
    def container(self, refusal=None, stdout="", container_state=RUNNING):
        fake = docker(refusal, stdout, container_state)
        for module in (stack, imagesuite):
            patch = mock.patch.object(module, "run", fake)
            patch.start()
            self.addCleanup(patch.stop)
        observed = stack.Stack.__new__(stack.Stack)
        observed.container = CONTAINER
        return observed

    def test_a_failed_exec_fails_the_process_listing(self):
        with self.assertRaises(SystemExit):
            self.container(OTHER).processes()

    def test_a_failed_exec_fails_the_home_listing(self):
        with self.assertRaises(SystemExit):
            self.container(OTHER).homes()

    def test_a_failed_top_fails_the_host_listing(self):
        with self.assertRaises(SystemExit):
            self.container(OTHER).host_processes()

    def test_a_failed_privileged_exec_fails_the_runner_listing(self):
        with self.assertRaises(SystemExit):
            self.container(OTHER).runner_processes()

    def test_a_paused_container_fails_the_listing_it_was_read_for(self):
        with self.assertRaises(SystemExit):
            self.container(PAUSED).processes()

    def test_a_failed_exec_is_not_read_as_cleanup(self):
        observed = self.container(OTHER)
        with self.assertRaises(SystemExit):
            runners.uid_gone(observed, UID)
        with self.assertRaises(SystemExit):
            runners.os_cleanup(observed, {"uid": UID, "home": HOME}, "retired runner")

    def test_a_runner_whose_environment_did_not_read_fails_the_listing(self):
        class Observed(stack.Stack):
            def __init__(self, rows):
                self.rows = rows

            def observe(self, script):
                return subprocess.CompletedProcess([], 0, self.rows, "")

        good = f"4242|{UID}|run_01a1|{HOME}\n"
        self.assertEqual(Observed(good).runner_processes(), [{"pid": 4242, "uid": UID, "runner": "run_01a1", "home": HOME}])
        for rows in (f"4242|{UID}|unread|unread\n", f"4242|{UID}||\n", f"4242|{UID}|run_01a1|/tmp\n"):
            with self.subTest(rows=rows):
                with self.assertRaises(SystemExit) as failed:
                    Observed(rows).runner_processes()
                self.assertIn("was not read", str(failed.exception.code))

    def test_a_runner_exiting_between_the_listings_reads_is_no_runner_and_a_live_one_unread_fails_it(self):
        # The listing's own script over a process tree of one pooled runner. Its environment is `environ`: a directory,
        # which no read takes, an empty file, as a runner whose memory is gone reads, or the environment as written.
        # `ends` is what the runner does as its environment is read: "exits" sets PF_EXITING in its stat, as do_exit
        # does before it releases the memory, "gone" removes its entry, as its reaping does, and None leaves it live.
        # A stat that is a directory does not read. The tr shim knows the environment's read by its arguments, and
        # fails every read of the command line after it, as the kernel may of a live process's (ENOMEM).
        live_stat, exiting_stat = "4242 (cyfr runner) S 1 4242 4242 0 -1 4194560 0 0\n", "4242 (cyfr runner) S 1 4242 4242 0 -1 4194564 0 0\n"

        def listed(environ, ends, stat=live_stat):
            root = tempfile.mkdtemp()
            self.addCleanup(shutil.rmtree, root)
            proc = os.path.join(root, "proc", "4242")
            os.makedirs(proc)
            files = {"status": f"Name:\tcyfr-runner\nUid:\t{stack.POOL_FIRST}\t{stack.POOL_FIRST}\t{stack.POOL_FIRST}\t{stack.POOL_FIRST}\n",
                     "cmdline": "/usr/local/bin/cyfr-runner\0", "environ": environ, "stat": stat}
            for name, contents in files.items():
                if contents is None:
                    os.makedirs(os.path.join(proc, name))
                else:
                    with open(os.path.join(proc, name), "w") as f:
                        f.write(contents)
            end = {"exits": f"printf '%s' '{exiting_stat}' > '{proc}/stat'", "gone": f"rm -r '{proc}'", None: ":"}[ends]
            bindir = os.path.join(root, "bin")
            os.makedirs(bindir)
            with open(os.path.join(bindir, "tr"), "w") as f:
                f.write(f"#!/bin/sh\nif [ \"$2\" = '\\n' ]; then : > '{root}/environ-read'; {end}; "
                        f"elif [ -e '{root}/environ-read' ]; then exit 1; fi\nexec {shutil.which('tr')} \"$@\"\n")
            os.chmod(os.path.join(bindir, "tr"), 0o700)

            class Observed(stack.Stack):
                def observe(self, script):
                    return subprocess.run(["/bin/sh", "-c", script.replace("/proc", os.path.join(root, "proc"))],
                                          env={**os.environ, "PATH": bindir + os.pathsep + os.environ["PATH"]},
                                          text=True, capture_output=True)

            return Observed.__new__(Observed).runner_processes()

        environ = f"RUNTIME_RUNNER_ID=run_01a1\0HOME={HOME}\0"
        self.assertEqual(listed(environ, None), [{"pid": 4242, "uid": stack.POOL_FIRST, "runner": "run_01a1", "home": HOME}])
        self.assertEqual(listed(environ, "exits"), [{"pid": 4242, "uid": stack.POOL_FIRST, "runner": "run_01a1", "home": HOME}])
        for unread in (None, "", f"HOME={HOME}\0"):
            with self.subTest(environ=unread):
                self.assertEqual(listed(unread, "exits"), [])
                self.assertEqual(listed(unread, "gone"), [])
                for stat in (live_stat, None):
                    with self.subTest(stat=stat):
                        with self.assertRaises(SystemExit) as failed:
                            listed(unread, None, stat)
                        self.assertIn(f"runner 4242's home (uid {stack.POOL_FIRST}) was not read", str(failed.exception.code))

    def test_a_stopped_container_holds_no_process_and_no_home(self):
        observed = self.container(NOT_RUNNING, container_state=STOPPED)
        self.assertEqual(observed.processes(), [])
        self.assertEqual(observed.homes(), [])
        self.assertEqual(observed.host_processes(), [])
        self.assertEqual(observed.runner_processes(), [])
        self.assertTrue(runners.uid_gone(observed, UID))
        self.assertTrue(runners.home_scrubbed(observed, {"home": HOME}))

    def test_a_container_restarting_between_one_keeper_and_the_next_holds_none(self):
        observed = self.container(RESTARTING, container_state=RESTARTING_STATE)
        self.assertEqual(observed.processes(), [])
        self.assertEqual(observed.homes(), [])

    def test_a_restart_refused_and_finished_before_the_inspection_holds_none(self):
        # The call is refused while the restart runs; the inspection reads the container once it runs again.
        observed = self.container(RESTARTING, container_state=RUNNING)
        self.assertEqual(observed.processes(), [])
        self.assertEqual(observed.host_processes(), [])

    def test_the_runtime_role_is_the_keepers_own_executable_as_role_runtime_under_its_uid(self):
        uid, pooled = stack.SERVICE_UID, stack.POOL_FIRST
        lines = (f"9|{uid},{uid},{uid},{uid}|0000000000000000|/usr/local/bin/cyfr-locus relay\n"
                 f"10|0,0,0,0|00000000000000e0|cyfr-locus serve --self-role runtime\n"
                 f"11|{pooled},{pooled},{pooled},{pooled}|0000000000000000|/usr/local/bin/cyfr-locus role runtime\n"
                 f"12|{uid},{uid},{uid},{uid}|0000000000000000|/usr/local/bin/cyfr-locus role runtime\n")
        self.assertEqual(self.container(stdout=lines).service_pid(), 12)
        self.assertIsNone(self.container(stdout=lines.replace("|/usr/local/bin/cyfr-locus role runtime\n", "|x\n")).service_pid())

    def test_a_live_process_whose_status_did_not_read_fails_the_listing(self):
        with self.assertRaises(SystemExit) as failed:
            self.container(stdout="4242|unread||\n").processes()
        self.assertIn("process 4242's uids was not read", str(failed.exception.code))

    def test_a_readable_container_lists_what_it_holds(self):
        observed = self.container(stdout=PROCESS_LINE)
        self.assertEqual(observed.processes(), [{"pid": 4242, "uids": [UID] * 4, "cap_eff": "00000000000000e0",
                                                 "cmd": "/usr/local/bin/cyfr-runner"}])
        self.assertFalse(runners.uid_gone(observed, UID))
        observed = self.container(stdout=HOME_LINE)
        self.assertEqual(observed.homes(), ["runner-a1"])
        self.assertFalse(runners.home_scrubbed(observed, {"home": HOME}))


class Folder:
    """The folder of homes standing in for a volume: it keeps what it was told, in order."""

    def __init__(self, image, project):
        self.told = []

    def knows(self, home, secret):
        self.told.append((home, secret))


class Known(unittest.TestCase):
    """The runtime stack's Locus knows the plane's home from its first start."""

    def test_the_homes_file_is_there_before_the_service_starts(self):
        said, plane = [], types.SimpleNamespace(home="abcdefghijklmnop", root=bytes(range(32)))

        class Suite(stack.Stack):
            def compose(self, *args, check=True):
                said.append((args[0], self.folder and list(self.folder.told)))
                return subprocess.CompletedProcess(args, 0, "", "")

            def wait_listener(self):
                pass

        fake = docker(stdout=HOME_LINE)
        with mock.patch.object(imagesuite, "LocusFolder", Folder), mock.patch.object(stack, "run", fake), \
                mock.patch.object(imagesuite, "run", fake):
            suite = Suite("stack-test", "image", plane)
            self.addCleanup(suite.down)
            suite.up(wait_pool=False)
            suite.up(wait_pool=False)
            suite.container = CONTAINER
            # What a runner's home is among is another thing than the home the Locus runs for.
            self.assertEqual(suite.homes(), ["runner-a1"])
        self.assertEqual([told for command, told in said if command == "up"], [[(plane.home, plane.root.hex())]] * 2)


class Logs(unittest.TestCase):
    """The container's log is read whole from a compose call that exits 0: a failed read fails, and the text that
    was read is the control."""

    def observed(self, returncode, stdout):
        observed = stack.Stack.__new__(stack.Stack)
        observed.container = CONTAINER
        observed.compose = lambda *args, **kwargs: subprocess.CompletedProcess(
            [], returncode, stdout, "" if returncode == 0 else "daemon error")
        return observed

    def test_a_failed_read_of_the_log_fails_it(self):
        with self.assertRaises(SystemExit):
            self.observed(1, "").logs()

    def test_the_log_that_was_read_is_the_control(self):
        self.assertIn("quarantined", self.observed(0, "quarantined\n").logs())


class CpuShare(unittest.TestCase):
    """The container's CPU time is read only from a command that exits 0: a failed read fails the share, whatever its
    stdout holds, and the time that was read is the control."""

    def observed(self, status, stdout):
        observed = stack.Stack.__new__(stack.Stack)
        observed.exec = lambda *args, **kwargs: subprocess.CompletedProcess(
            [], status, stdout, "" if status == 0 else "read error")
        return observed

    def test_a_failed_read_with_a_number_on_stdout_fails_the_share(self):
        with self.assertRaises(SystemExit):
            self.observed(1, "123456\n").cpu_share(0.01)

    def test_the_cpu_time_that_was_read_is_the_control(self):
        self.assertEqual(self.observed(0, "123456\n").cpu_usec(), 123456)


class HostGateway(unittest.TestCase):
    """The host gateway is the address the control plane listens on, which the runtime's role reaches as a private address."""

    def test_the_gateway_is_the_planes_address(self):
        observed = stack.Stack.__new__(stack.Stack)
        observed.plane = type("Plane", (), {"host": "172.17.0.1"})()
        self.assertEqual(observed.host_gateway(), "172.17.0.1")


if __name__ == "__main__":
    unittest.main()

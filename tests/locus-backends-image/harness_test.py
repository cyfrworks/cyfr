# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
"""The backends suite's listing of its container and its home probe, with docker stubbed, and its session client.

A failed `docker exec` is no answer about the processes of the container or
about whether a home is there: the listing and the probe fail the
observation. Docker's refusal that the container is not running, or is
restarting, is the one exception to the listing, and it is read from the call.

A stalled client sends its signed messages whole but for the last's body, and
reads nothing.

A brain's driver is read by the events of its wire: a line that is none, or
has a member too few or too many, fails the suite.

The session client signs every session message as the wire's vectors do,
writes an absent optional member as absent, and its MCP client, against a
service stood in for here, initializes once, opens the session again and
initializes afresh when a send finds it ended, and fails a request whose
session ends before it is answered without sending it again. A terminal
open names its size, typed bytes go as padded base64, and the bytes read
back are decoded in order.

Usage: python3 -I tests/locus-backends-image/harness_test.py
"""

import json
import os
import shlex
import shutil
import socket
import subprocess
import sys
import tempfile
import unittest
from unittest import mock

sys.dont_write_bytecode = True
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

import driver  # noqa: E402
import e2e  # noqa: E402
import egress  # noqa: E402
import harness  # noqa: E402
import isolation  # noqa: E402
import residue  # noqa: E402
import vm  # noqa: E402
import imagesuite  # noqa: E402

CONTAINER = "cyfr-locus-1"
PROCESS_LINE = ("4242|4000|1001,1001,1001,1001|00000000000000e0|00000000000000e0|00000000000000e0|0|"
                "/usr/local/bin/cyfr-locus role backends\n")
HOME = os.path.join(harness.HOME_ROOT, "backend-a1")

OTHER = "OCI runtime exec failed: unable to start container process"
NOT_RUNNING = f"container {CONTAINER} is not running"
RESTARTING = f"Container {CONTAINER} is restarting, wait until the container is running"


def state(status, running, restarting):
    return {"Status": status, "Running": running, "Restarting": restarting, "StartedAt": "2026-10-28T00:00:00Z"}


RUNNING = state("running", True, False)
STOPPED = state("exited", False, False)
RESTARTING_STATE = state("restarting", True, True)


def docker(refusal=None, stdout="", container_state=RUNNING, status=1):
    """`run` standing in for docker: a call the daemon refuses exits `status` with its refusal on stderr, and any other
    call exits 0 with `stdout`. The inspection reports `container_state`, which a later read may find already changed."""

    def run(*args, check=True, env=None, timeout=None):
        if args[1] == "inspect":
            code, out, err = 0, json.dumps([{"State": container_state, "RestartCount": 0}]), ""
        elif refusal:
            code, out, err = status, "", f"Error response from daemon: {refusal}"
        else:
            code, out, err = 0, stdout, ""
        if check and code != 0:
            sys.exit(f"FAIL: {' '.join(args)} exited {code}")
        return subprocess.CompletedProcess(args, code, out, err)

    return run


class Stub(unittest.TestCase):
    def container(self, refusal=None, stdout="", container_state=RUNNING, status=1):
        fake = docker(refusal, stdout, container_state, status)
        for module in (harness, imagesuite):
            patch = mock.patch.object(module, "run", fake)
            patch.start()
            self.addCleanup(patch.stop)
        observed = harness.Stack.__new__(harness.Stack)
        observed.container = CONTAINER
        return observed


class Processes(Stub):
    def test_a_failed_exec_fails_the_process_listing(self):
        with self.assertRaises(SystemExit):
            self.container(OTHER).processes()

    def test_a_stopped_container_holds_no_process(self):
        self.assertEqual(self.container(NOT_RUNNING, container_state=STOPPED).processes(), [])

    def test_a_container_restarting_between_one_keeper_and_the_next_holds_none(self):
        self.assertEqual(self.container(RESTARTING, container_state=RESTARTING_STATE).processes(), [])

    def test_a_restart_refused_and_finished_before_the_inspection_holds_none(self):
        self.assertEqual(self.container(RESTARTING, container_state=RUNNING).processes(), [])

    def test_a_readable_container_lists_what_it_holds(self):
        self.assertEqual(self.container(stdout=PROCESS_LINE).processes(), [{
            "pid": 4242, "sid": 4000, "uids": [1001] * 4, "cap_eff": "00000000000000e0", "cap_prm": "00000000000000e0",
            "cap_bnd": "00000000000000e0", "no_new_privs": False, "cmd": "/usr/local/bin/cyfr-locus role backends"}])

    def test_a_process_the_kernel_lets_go_as_it_is_listed_is_not_listed(self):
        ending = PROCESS_LINE.replace("4242|4000|", "4243|-1|")
        listed = self.container(stdout=ending + PROCESS_LINE).processes()
        self.assertEqual([process["pid"] for process in listed], [4242])

    def test_a_process_whose_session_did_not_read_fails_the_listing(self):
        with self.assertRaises(SystemExit) as failed:
            self.container(stdout=PROCESS_LINE.replace("4242|4000|", "4242||")).processes()
        self.assertIn("the session of process 4242 was not read", str(failed.exception.code))


class Outside(Stub):
    """The process of a space, found by the observer's scan of pid namespaces beside the listing."""

    def observed(self, scan):
        def fake(*args, check=True, **_kw):
            if "--privileged" in args:
                return scan
            return subprocess.CompletedProcess(args, 0, PROCESS_LINE, "")
        for module in (harness, imagesuite):
            patch = mock.patch.object(module, "run", fake)
            patch.start()
            self.addCleanup(patch.stop)
        observed = harness.Stack.__new__(harness.Stack)
        observed.container = CONTAINER
        return observed

    def test_a_failed_scan_fails_and_is_not_read_as_no_process(self):
        with self.assertRaises(SystemExit) as failed:
            self.observed(subprocess.CompletedProcess([], 1, "", OTHER)).outside({"pidns": "pid:[4026531836]"})
        self.assertIn("the scan for the space's pid namespace", str(failed.exception.code))

    def test_the_process_the_scan_found_is_the_control(self):
        found = self.observed(subprocess.CompletedProcess([], 0, "4242\n", "")).outside({"pidns": "pid:[4026531836]"})
        self.assertEqual(found["pid"], 4242)


class Scans(unittest.TestCase):
    """The scans of /proc that declare an absence: an entry gone or a zombie is dropped, a live one that does not
    read fails the scan. Each scan's own script runs here by sh over this machine's /proc, with one command failing."""

    def shell(self, failing):
        return lambda script: subprocess.run(["sh", "-c", f"{failing}() {{ return 1; }}\n{script}"], capture_output=True,
                                             text=True)

    def live(self, path):
        return subprocess.run(["sh", "-c", f'{harness.LIVE}\nlive "$1"', "sh", path]).returncode == 0

    def test_a_live_process_is_live_and_one_gone_or_a_zombie_is_not(self):
        self.assertTrue(self.live(f"/proc/{os.getpid()}"))
        zombie = subprocess.Popen(["true"])
        self.addCleanup(zombie.wait)
        harness.eventually(lambda: open(f"/proc/{zombie.pid}/stat").read().rsplit(") ", 1)[1].startswith("Z"),
                           "the child to end unreaped", timeout_s=10)
        self.assertFalse(self.live(f"/proc/{zombie.pid}"))
        zombie.wait()
        self.assertFalse(self.live(f"/proc/{zombie.pid}"))

    def test_a_live_process_whose_namespace_does_not_read_fails_the_space_scan(self):
        observed = harness.Stack.__new__(harness.Stack)
        observed.container = CONTAINER
        scan = self.shell("readlink")
        with mock.patch.object(harness, "run", lambda *args, **_kw: scan(args[-1])), \
                self.assertRaises(SystemExit) as failed:
            observed.outside({"pidns": "pid:[4026531836]"})
        self.assertIn("the scan for the space's pid namespace", str(failed.exception.code))

    def test_a_live_descriptor_that_does_not_read_fails_the_holders_scan(self):
        with self.assertRaises(SystemExit) as failed:
            residue.namespace_holders(mock.Mock(observe=self.shell("readlink")), "ipc:[4026531839]")
        self.assertIn("the holders of ipc:[4026531839]", str(failed.exception.code))

    def test_a_live_status_that_does_not_read_fails_the_machine_scan(self):
        scan = self.shell("awk")
        with mock.patch.object(vm, "run", lambda *args, **_kw: scan(args[-1])), self.assertRaises(SystemExit) as failed:
            vm.processes(CONTAINER)
        self.assertIn(f"the processes of {CONTAINER}", str(failed.exception.code))

    def test_every_scan_reads_this_machines_own_processes(self):
        # The control: with nothing failing, each scan reads this machine's /proc where it can, its own process found.
        own = subprocess.run(["sh", "-c", 'readlink /proc/$$/ns/ipc'], capture_output=True, text=True).stdout.strip()
        scan = residue.namespace_holders(mock.Mock(observe=lambda script: subprocess.run(
            ["sh", "-c", script.replace("/proc/[0-9]*", f"/proc/{os.getpid()}")], capture_output=True, text=True)), own)
        self.assertEqual(scan, [str(os.getpid())])
        listed = mock.patch.object(vm, "run", lambda *args, **_kw: subprocess.run(
            ["sh", "-c", args[-1].replace("/proc/[0-9]*", f"/proc/{os.getpid()}")], capture_output=True, text=True))
        with listed:
            self.assertEqual([pid for pid, *_ in vm.processes(CONTAINER)], [str(os.getpid())])


class GuardReads(unittest.TestCase):
    """The egress suite's reads of the guard: its routes, its connection table and a space's own address."""

    def guard(self, status, stdout):
        return mock.Mock(guard_exec=lambda _script: subprocess.CompletedProcess([], status, stdout, "daemon error"))

    def test_a_failed_read_of_the_routes_fails_them(self):
        with self.assertRaises(SystemExit):
            egress.routes(self.guard(1, ""))

    def test_the_routes_that_were_read_are_the_control(self):
        self.assertEqual(egress.routes(self.guard(0, "== sp3\n-A CYFR_GUARD_R3 -j REJECT\n")),
                         {"sp3": ["-A CYFR_GUARD_R3 -j REJECT"]})

    def routes_read(self, cat):
        """egress.routes's own script run by sh over a folder of two routes, sp3 and sp4, with `cat` defined first."""
        folder = tempfile.mkdtemp()
        self.addCleanup(shutil.rmtree, folder)
        for slot in (3, 4):
            with open(os.path.join(folder, f"sp{slot}"), "w") as route:
                route.write(f"-A CYFR_GUARD_R{slot} -j REJECT\n")
        shell = mock.Mock(guard_exec=lambda script: subprocess.run(["sh", "-c", f"{cat}\n{script}"], capture_output=True,
                                                                   text=True))
        with mock.patch.object(egress, "ROUTES", folder):
            return egress.routes(shell)

    def test_a_route_that_is_there_and_does_not_read_fails_the_routes(self):
        with self.assertRaises(SystemExit):
            self.routes_read('cat() { case "$1" in */sp3) return 1;; esac; command cat "$1"; }')

    def test_a_route_withdrawn_before_its_read_is_no_route(self):
        self.assertEqual(self.routes_read('cat() { case "$1" in */sp3) rm -f "$1"; return 1;; esac; command cat "$1"; }'),
                         {"sp4": ["-A CYFR_GUARD_R4 -j REJECT"]})
        self.assertEqual(self.routes_read(""), {"sp3": ["-A CYFR_GUARD_R3 -j REJECT"], "sp4": ["-A CYFR_GUARD_R4 -j REJECT"]})

    def test_a_failed_read_of_the_connection_table_is_no_kernel_without_one(self):
        with self.assertRaises(SystemExit):
            egress.connections_of(self.guard(1, ""), "10.200.0.2")
        with self.assertRaises(SystemExit):
            egress.connections_of(self.guard(0, ""), "10.200.0.2")

    def test_the_connection_table_that_was_read_is_the_control(self):
        self.assertIsNone(egress.connections_of(self.guard(0, "absent\n"), "10.200.0.2"))
        entry = "ipv4 2 udp 17 29 src=10.200.0.2 dst=1.1.1.1 sport=40000 dport=53"
        self.assertEqual(egress.connections_of(self.guard(0, f"present\n{entry}\n"), "10.200.0.2"), [entry])
        self.assertEqual(egress.connections_of(self.guard(0, "present\n"), "10.200.0.2"), [])

    def test_an_address_the_space_did_not_print_fails(self):
        for printed in ("", "\n", "undefined\n"):
            with self.subTest(printed=printed), mock.patch.object(egress, "run_in", lambda *_a, **_kw: {"stdout": printed}):
                with self.assertRaises(SystemExit):
                    egress.inner_address(None, egress.OPEN)
        with mock.patch.object(egress, "run_in", lambda *_a, **_kw: {"stdout": "10.200.0.2\n"}):
            self.assertEqual(egress.inner_address(None, egress.OPEN), "10.200.0.2")


class HomeProbe(Stub):
    def test_a_home_the_probe_finds_is_not_gone(self):
        self.assertFalse(isolation.home_gone(self.container(stdout="present\n"), HOME))

    def test_a_home_the_probe_does_not_find_is_gone(self):
        self.assertTrue(isolation.home_gone(self.container(stdout="absent\n"), HOME))

    def test_a_failed_probe_is_no_answer_whatever_its_status(self):
        for status in (1, 125):
            with self.subTest(status=status):
                with self.assertRaises(SystemExit):
                    isolation.home_gone(self.container(OTHER, status=status), HOME)


class Logs(unittest.TestCase):
    """The logs are read whole from a compose call that exits 0: a failed read fails the predicate that reads them,
    and the text that was read is the control."""

    def observed(self, cls, returncode, stdout):
        observed = cls.__new__(cls)
        observed.container = CONTAINER
        observed.compose = lambda *args, **kwargs: subprocess.CompletedProcess(
            [], returncode, stdout, "" if returncode == 0 else "daemon error")
        return observed

    def test_a_failed_read_of_the_service_log_fails_it(self):
        with self.assertRaises(SystemExit):
            self.observed(harness.Stack, 1, "").logs()

    def test_a_failed_read_of_the_guard_log_fails_it(self):
        with self.assertRaises(SystemExit):
            self.observed(harness.Stack, 1, "").guard_logs()

    def test_a_failed_read_of_the_homes_logs_fails_it(self):
        for read in ("cyfrd_logs", "teller_logs"):
            with self.subTest(read=read), self.assertRaises(SystemExit):
                getattr(self.observed(e2e.CyfrdStack, 1, ""), read)()

    def test_the_service_log_that_was_read_is_the_control(self):
        self.assertIn("[cyfr-locus] info: stopped", self.observed(harness.Stack, 0, "[cyfr-locus] info: stopped\n").logs())


class GuardCounters(unittest.TestCase):
    """The guard's rule counters come from a command chain: `iptables-save` failing ends the read, whatever `ip6tables-save` printed."""

    def guard(self, iptables, ip6tables):
        """A guard whose `guard_exec` runs its script under sh, with fake `*-save` commands on the path that print their text and exit their status."""
        bin_dir = tempfile.mkdtemp(prefix="backends-guard-counters-")
        self.addCleanup(shutil.rmtree, bin_dir, True)
        for name, (status, text) in (("iptables-save", iptables), ("ip6tables-save", ip6tables)):
            tool = os.path.join(bin_dir, name)
            with open(tool, "w") as f:
                f.write(f"#!/bin/sh\nprintf '%s' {shlex.quote(text)}\nexit {status}\n")
            os.chmod(tool, 0o700)
        observed = harness.Stack.__new__(harness.Stack)
        observed.guard_exec = lambda script: subprocess.run(
            ["/bin/sh", "-c", script], env={**os.environ, "PATH": bin_dir + os.pathsep + os.environ["PATH"]},
            capture_output=True, text=True)
        return observed

    def test_a_failed_iptables_save_fails_the_counters(self):
        with self.assertRaises(SystemExit):
            self.guard((1, "[1:2] -A INPUT -j DROP\n"), (0, "[3:4] -A OUTPUT -j ACCEPT\n")).guard_counters()

    def test_a_failed_ip6tables_save_fails_the_counters(self):
        with self.assertRaises(SystemExit):
            self.guard((0, "[1:2] -A INPUT -j DROP\n"), (1, "")).guard_counters()

    def test_the_counters_that_were_read_are_the_control(self):
        self.assertEqual(self.guard((0, "[1:2] -A INPUT -j DROP\n"), (0, "[3:4] -A OUTPUT -j ACCEPT\n")).guard_counters(),
                         {"-A INPUT -j DROP": 1, "-A OUTPUT -j ACCEPT": 3})


class ExecAnswering:
    """An observer whose exec exits `status` with `stdout`, and records the user each command was run as."""

    def __init__(self, status, stdout):
        self.status = status
        self.stdout = stdout
        self.users = []

    def exec(self, script, user=None):
        self.users.append(user)
        return subprocess.CompletedProcess([], self.status, self.stdout, "" if self.status == 0 else "daemon error")

    def observe(self, script):
        self.users.append("observer")
        return subprocess.CompletedProcess([], self.status, self.stdout, "" if self.status == 0 else "daemon error")


class BackendEnviron(unittest.TestCase):
    """A backend's environment is read from a command that exits 0, run by the privileged observer: a failed read is no answer."""

    def test_a_failed_read_is_no_answer(self):
        with self.assertRaises(SystemExit):
            harness.backend_environ(ExecAnswering(1, ""), 4242, 30001)

    def test_the_environment_that_was_read_is_the_observers(self):
        observer = ExecAnswering(0, "PROBE_SECRET=x\nLOG_LEVEL=info\n")
        self.assertEqual(harness.backend_environ(observer, 4242, 30001), "PROBE_SECRET=x\nLOG_LEVEL=info\n")
        self.assertEqual(observer.users, ["observer"])


class ImageUserName(unittest.TestCase):
    """A uid's name in the image is read from a lookup that exits 0: a failed lookup is no answer, not an empty name."""

    def lookup(self, status, stdout):
        """An observer whose exec runs its script under sh, with a fake getent on the path that prints `stdout` and exits `status`."""
        bin_dir = tempfile.mkdtemp(prefix="backends-image-user-")
        self.addCleanup(shutil.rmtree, bin_dir, True)
        tool = os.path.join(bin_dir, "getent")
        with open(tool, "w") as f:
            f.write(f"#!/bin/sh\nprintf '%s' {shlex.quote(stdout)}\nexit {status}\n")
        os.chmod(tool, 0o700)

        class Shell:
            def exec(self, script, user=None):
                return subprocess.run(["/bin/sh", "-c", script],
                                      env={**os.environ, "PATH": bin_dir + os.pathsep + os.environ["PATH"]},
                                      capture_output=True, text=True)

        return Shell()

    def test_a_failed_lookup_is_no_answer(self):
        with self.assertRaises(SystemExit):
            harness.image_user_name(self.lookup(2, ""), 30001)

    def test_the_name_that_was_read_is_the_control(self):
        self.assertEqual(harness.image_user_name(self.lookup(0, "cyfr-pool-1:x:30001:30001::/home/x:/bin/sh\n"), 30001),
                         "cyfr-pool-1")


OWNER = {"athanor": "ath_unit", "server": "mcp_unit", "e": 3}
VERSION = harness.VERSION


class Service:
    """A backends service's session route as data: a run session's program answers MCP's lines, and a terminal
    session's echoes the bytes typed into it."""

    def __init__(self):
        self.sessions = {}
        self.opened = 0
        self.received = []
        self.end_on = None

    def post(self, url, headers, body, timeout=60):
        message = json.loads(body)
        self.received.append(message)
        kind = message.get("type", "close")
        if kind == "close":
            return 200, {"version": VERSION, "status": "closed"}, "bb"
        if kind == "open":
            self.opened += 1
            session = "ss_" + f"{self.opened:032x}"
            self.sessions[session] = {"lines": [], "chunks": [], "seq": 0, "running": True}
            return 200, {"version": VERSION, "status": "running", "session": session, "resumed": False}, "bb"
        state = self.sessions[message["session"]]
        if kind == "input":
            state["seq"] += 1
            state["chunks"].append({"seq": state["seq"], "bytes": message["bytes"]})
            return 200, {"version": VERSION, "status": "running"}, "bb"
        if kind == "output":
            chunks = [x for x in state["chunks"] if x["seq"] > message["after"]]
            return 200, {"version": VERSION, "chunks": chunks, "dropped": 0, "running": state["running"]}, "bb"
        if kind == "send":
            if not state["running"]:
                return 200, {"version": VERSION, "status": "ended"}, "bb"
            for line in message["lines"]:
                request = json.loads(line)
                if self.end_on and request.get("params", {}).get("name") == self.end_on:
                    state["running"] = False
                    continue
                if "id" in request:
                    state["seq"] += 1
                    state["lines"].append({"seq": state["seq"], "text": json.dumps(
                        {"jsonrpc": "2.0", "id": request["id"], "result": {"method": request["method"]}})})
            return 200, {"version": VERSION, "status": "running"}, "bb"
        if kind == "recv":
            lines = [x for x in state["lines"] if x["seq"] > message["after"]]
            return 200, {"version": VERSION, "lines": lines, "dropped": 0, "running": state["running"]}, "bb"
        return 200, {"version": VERSION, "status": "closed"}, "bb"


class Known(unittest.TestCase):
    """The backends stack's Locus knows its homes from its first start, and a second instance of it the same ones."""

    class Folder:
        """The folder of homes standing in for a volume: it keeps what it was told, in order."""

        PATH, made = imagesuite.LocusFolder.PATH, []

        def __init__(self, image, project):
            self.project, self.told = project, []
            self.made.append(self)

        def knows(self, home, secret):
            self.told.append((home, secret))

        def mounted(self):
            return ["--volume", f"{self.project}:{self.PATH}"]

    def test_the_file_of_each_home_is_there_before_a_service_starts(self):
        ran, started = [], []

        class Suite(harness.Stack):
            def compose(self, *args, check=True, env=None):
                started.append((args[0], self.folder and list(self.folder.told)))
                return subprocess.CompletedProcess(args, 0, "", "")

            def inspect(self, container):
                return {"Name": "/one", "Config": {"Env": [], "Entrypoint": ["cyfr-locus", "serve"]},
                        "State": {"Health": {"Status": "healthy"}},
                        "HostConfig": {"Mounts": [{"Type": "volume", "Source": "theirs", "Target": imagesuite.LocusFolder.PATH},
                                                  {"Type": "volume", "Source": "kept", "Target": harness.KEPT_ROOT}]}}

        def run(*args, check=True, env=None, timeout=None):
            ran.append(args)
            return subprocess.CompletedProcess(args, 0, "", "")

        with mock.patch.object(imagesuite, "LocusFolder", self.Folder), mock.patch.object(harness, "run", run), \
                mock.patch.object(imagesuite, "run", run):
            suite = Suite("harness-test", "image", homes=[imagesuite.Home(), imagesuite.Home()])
            self.addCleanup(suite.down)
            homes = [(home.id, home.secret.hex()) for home in suite.served]
            with self.assertRaises(SystemExit):
                suite.up()
            suite.guard = suite.container = CONTAINER
            suite.alone("lost")
        self.assertEqual(started[0], ("up", homes))
        first, second = self.Folder.made
        self.assertEqual((first.project, second.project, second.told), (suite.project, f"{suite.project}-lost", homes))
        service = " ".join(ran[-1])
        self.assertIn(f"--volume {suite.project}-lost:{self.Folder.PATH} ", service)
        self.assertNotIn("theirs", service)


class Places(unittest.TestCase):
    """Where the container has what is kept is by the home it is of, and where a program has it is not."""

    def test_two_homes_of_people_of_one_id_have_nothing_in_one_place(self):
        stack = harness.Stack.__new__(harness.Stack)
        stack.served = [imagesuite.Home(), imagesuite.Home()]
        stack.home = stack.served[0]
        person = harness.person_of(OWNER)
        self.assertRegex(person, r"\A[0-9a-f]{64}\Z")
        for home in stack.served:
            root = f"{harness.KEPT_ROOT}/{home.id}"
            self.assertEqual((stack.disk_of(OWNER, home), stack.home_of(OWNER, "mcp_row", home), stack.record_of(OWNER, home)),
                             (f"{root}/{person}", f"{root}/{person}/programs/mcp_row", f"{root}/.disks/{person}.json"))
        self.assertEqual(stack.disk_of(OWNER), stack.disk_of(OWNER, stack.served[0]))
        self.assertEqual(harness.home_of(OWNER, "mcp_row"), f"{harness.KEPT_ROOT}/{person}/programs/mcp_row")


class Stalled(unittest.TestCase):
    """A client that reads nothing: what it sends, and how little it lets the service send it."""

    def setUp(self):
        self.listener = socket.create_server(("127.0.0.1", 0))
        self.addCleanup(self.listener.close)
        self.url = f"http://127.0.0.1:{self.listener.getsockname()[1]}/locus/v1/backends/session"

    def test_it_sends_each_request_whole_and_the_last_as_far_as_it_is_told(self):
        first = harness.Request(self.url, {"content-type": "application/json", harness.AUTH_HEADER: "v1 one"}, b'{"a":1}')
        last = harness.Request(self.url, {harness.AUTH_HEADER: "v1 two"}, b"x" * 5000)
        with harness.stalled([first, last], sent=10):
            service, _ = self.listener.accept()
            with service:
                service.settimeout(10)
                heard = b""
                while not heard.endswith(b"\r\n\r\n" + b"x" * 10):
                    came = service.recv(65_536)
                    self.assertTrue(came, heard)
                    heard += came
                self.assertEqual(heard.split(b"\r\n"), [
                    b"POST /locus/v1/backends/session HTTP/1.1", b"host: 127.0.0.1", b"content-type: application/json",
                    harness.AUTH_HEADER.encode() + b": v1 one", b"content-length: 7", b"",
                    b'{"a":1}POST /locus/v1/backends/session HTTP/1.1', b"host: 127.0.0.1",
                    harness.AUTH_HEADER.encode() + b": v1 two", b"content-length: 5000", b"", b"x" * 10])

    def test_it_takes_little_of_what_it_is_sent(self):
        with harness.stalled([harness.Request(self.url, {}, b"{}")]) as sock:
            service, _ = self.listener.accept()
            with service:
                service.setsockopt(socket.SOL_SOCKET, socket.SO_SNDBUF, 65_536)
                service.settimeout(0.3)
                sent = 0
                with self.assertRaises(TimeoutError):
                    while sent < 8 << 20:
                        sent += service.send(b"y" * 65_536)
                self.assertLess(sent, 1 << 20)
            self.assertGreater(sock.fileno(), 0)


class Sessions(unittest.TestCase):
    def setUp(self):
        self.service = Service()
        patch = mock.patch.object(harness, "post", self.service.post)
        patch.start()
        self.addCleanup(patch.stop)
        self.home = imagesuite.Home(secret=bytes(32))
        self.c = harness.Controller("http://unit", self.home)
        self.c.boot = "bb"

    def test_a_session_message_names_its_signer_and_leaves_an_absent_member_absent(self):
        request = self.c.sign_session(OWNER, {"type": "open", "program": "probe", "key": "k", "mode": "run",
                                              "argv": []}, ts=1, nonce="n_1")
        body = json.loads(request.body)
        self.assertEqual((body["owner"], body["e"], body["version"]),
                         ({"athanor": "ath_unit", "server": "mcp_unit"}, 3, harness.VERSION))
        self.assertNotIn("home_id", body)
        self.assertRegex(body["lifetime"], r"\Alt_[0-9a-f]{32}_[0-9a-f]{32}\Z")
        self.assertEqual(body["lifetime"], harness.new_lifetime("bb", body["lifetime"][-32:]))
        self.assertTrue(request.url.endswith(harness.ROUTES["session"]))
        signing = harness.owner_key(self.home.key("backends"), "ath_unit", "mcp_unit", 1, 3)
        fields = {"home": self.home.id, "athanor": "ath_unit", "server": "mcp_unit", "generation": 1, "epoch": 3,
                  "boot": "bb", "ts": 1, "nonce": "n_1"}
        self.assertEqual(request.headers[harness.AUTH_HEADER], harness.invoke_header(signing, fields, request.body))
        self.assertIn(f"v1 kind=invoke home={self.home.id} athanor=ath_unit ", request.headers[harness.AUTH_HEADER])

    def test_one_home_that_says_to_be_another_signs_with_its_own_key(self):
        other = imagesuite.Home()
        stranger = harness.Controller("http://unit", imagesuite.Home(other.id, self.home.secret))
        stranger.boot = "bb"
        signed = [c.sign_session(OWNER, {"type": "recv"}, ts=1, nonce="n_1").headers[harness.AUTH_HEADER]
                  for c in (stranger, self.controller(other))]
        named, macs = zip(*(header.rsplit(" mac=", 1) for header in signed))
        self.assertEqual(named[0], named[1])
        self.assertNotEqual(macs[0], macs[1])

    def controller(self, home):
        c = harness.Controller("http://unit", home)
        c.boot = "bb"
        return c

    def test_each_open_is_a_lifetime_of_its_own_and_a_close_names_the_one_that_opened_its_session(self):
        _status, first = self.c.open(OWNER, "probe")
        opened = self.service.received[-1]
        self.c.open(OWNER, "probe")
        self.assertNotEqual(self.service.received[-1]["lifetime"], opened["lifetime"])
        self.c.open(OWNER, "probe", lifetime=self.c.lifetime(first["session"]))
        self.assertEqual(self.service.received[-1]["lifetime"], opened["lifetime"])
        self.c.close(OWNER, first["session"])
        closed = self.service.received[-1]
        self.assertEqual(sorted(closed), ["e", "key", "lifetime", "mode", "owner", "program", "version"])
        self.assertEqual(closed["lifetime"], opened["lifetime"])

    def test_a_program_names_only_the_members_it_has(self):
        self.assertEqual(harness.program_wire(harness.probe()),
                         {"name": "probe", "command": harness.PROBE, "env_names": [], "home": "scratch"})
        kept = harness.program_wire(harness.probe(home="kept", home_max_bytes=7))
        self.assertEqual(kept, {"name": "probe", "command": harness.PROBE, "env_names": [], "home": "kept",
                                "home_max_bytes": 7})
        self.assertEqual(harness.program_wire(harness.probe(home="kept", shared=True))["shared"], True)

    def test_a_terminal_names_its_size_and_carries_its_bytes_in_padded_base64(self):
        status, opened = self.c.open(OWNER, "probe", key="person", mode="terminal", argv=["login"], rows=24, cols=80)
        self.assertEqual(status, 200)
        self.c.input(OWNER, opened["session"], b"y\r")
        self.c.input(OWNER, opened["session"], b"\xff\xfe")
        read, after, running = self.c.output_until(OWNER, opened["session"], lambda read: len(read) >= 4)
        self.assertEqual((read, after, running), (b"y\r\xff\xfe", 2, True))
        sent = [m for m in self.service.received if m["type"] != "output"]
        self.assertEqual([(m["mode"], m["argv"], m["rows"], m["cols"]) for m in sent[:1]],
                         [("terminal", ["login"], 24, 80)])
        self.assertEqual([m["bytes"] for m in sent[1:]], ["eQ0=", "//4="])
        self.c.open(OWNER, "probe")
        run_open = self.service.received[-1]
        self.assertEqual((run_open["mode"], "rows" in run_open, "cols" in run_open), ("run", False, False))

    def test_the_mcp_client_initializes_once_and_answers_a_call(self):
        status, answer = self.c.call(OWNER, "probe__whoami", {})
        self.assertEqual((status, answer["result"]), (200, {"method": "tools/call"}))
        self.c.call(OWNER, "probe__whoami", {})
        client = self.c.mcp(OWNER, "probe")
        self.assertEqual((client.initializations, self.service.opened), (1, 1))
        methods = [json.loads(line)["method"] for m in self.service.received if m["type"] == "send"
                   for line in m["lines"]]
        self.assertEqual(methods, ["initialize", "notifications/initialized", "tools/call", "tools/call"])

    def test_a_send_that_finds_the_session_ended_opens_it_again_and_initializes_afresh(self):
        self.c.call(OWNER, "probe__whoami", {})
        client = self.c.mcp(OWNER, "probe")
        self.service.sessions[client.session]["running"] = False
        status, answer = self.c.call(OWNER, "probe__whoami", {})
        self.assertEqual((status, answer["result"]), (200, {"method": "tools/call"}))
        self.assertEqual((client.initializations, self.service.opened, client.resumed), (2, 2, False))

    def test_a_session_that_ends_before_it_answers_fails_the_request_once(self):
        self.service.end_on = "hog"
        status, answer = self.c.call(OWNER, "probe__hog", {})
        self.assertEqual((status, answer["ended"]), (200, "before_answer"))
        calls = [line for m in self.service.received if m["type"] == "send" for line in m["lines"]
                 if '"hog"' in line]
        self.assertEqual(len(calls), 1)
        self.assertIsNone(self.c.mcp(OWNER, "probe").session)


class DriverLines(unittest.TestCase):
    """A driver whose session writes `lines`, one answer each."""

    class Client:
        def __init__(self, lines):
            self.left = list(lines)

        def open(self, *_args, **_options):
            return 200, {"resumed": False, "session": "ses_1"}

        def lines_until(self, _owner, _session, _found, after, timeout_s):
            return [self.left.pop(0)], after + 1, True

    def reading(self, *events):
        client = self.Client(json.dumps(event) for event in events)
        return driver.Driver(client, harness.owner_of("lines"), "mcp_lines", "brain", "lines")

    def test_events_are_read_up_to_the_one_asked_for(self):
        pinned = driver.VECTORS["events"]
        hello, gone, accepted = (pinned[t]["example"] for t in ("hello", "gone", "accepted"))
        read = self.reading(hello, gone, accepted)
        self.assertEqual(read.expect("hello", "the hello"), hello)
        self.assertEqual(read.until("accepted"), [gone, accepted])
        read = self.reading(accepted, hello, gone)
        self.assertEqual(read.until_each("gone", "accepted"), [accepted, hello, gone])

    def test_a_line_that_is_no_event_of_the_wire_fails(self):
        hello = driver.VECTORS["events"]["hello"]["example"]
        for line in ({"t": "nothing"}, {**hello, "more": 1}, {k: v for k, v in hello.items() if k != "boot"}):
            with self.assertRaises(SystemExit, msg=line):
                self.reading(line).event()


if __name__ == "__main__":
    unittest.main()

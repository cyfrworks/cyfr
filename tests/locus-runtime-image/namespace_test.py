# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
"""The namespace suite's kill of a runner, with docker stubbed, and its measure step's client, service and verdict.

A runner's keeper group counts as removed only on a probe whose successful
exec says so. A failed exec is no answer, whatever its status, and it fails
the kill. The measure step's client speaks the keeper's protocol to a
keeper that answers as cyfr-locus does, beside a stand-in for this
machine's marks, naming no bound on its spawn, and its verdict refuses a
place answered without a runner's bound, a refused assign, a place read under
another owner, a reading at the work taken before the work held its memory
or not holding it, a reading answered only after `released`, and a reading
of a place after `released`. The service's frames reproduce the control
and relay vectors, and the work's verdict refuses an unclean `complete`
and an emit not held for the client.

Usage: python3 -I tests/locus-runtime-image/namespace_test.py
"""

import base64
import json
import os
import socket
import subprocess
import sys
import shutil
import tempfile
import threading
import unittest
from unittest import mock

sys.dont_write_bytecode = True
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

import namespace  # noqa: E402
import stack  # noqa: E402
import imagesuite  # noqa: E402

CONTAINER = "cyfr-locus-runtime-1"
UID = stack.POOL_FIRST
RUNNER = {"pid": 4242, "uid": UID, "home": os.path.join(stack.HOME_ROOT, "runner-a1"), "runner": "a1"}


def docker(group, status=0, before=None):
    """`run` standing in for docker. The keeper group is `absent` or `present`, or `failed`: the exec itself exits
    `status` and prints nothing; `before` is what the first probe finds, when it differs. A probe exits as `test -e`
    does, and prints its word when it is written with one, so the same container reads the same whichever form the
    code runs. Every other exec succeeds with an empty listing. A checked call exits as imagesuite.run's does."""
    probes = []

    def run(*args, check=True, env=None, timeout=None):
        script = args[-1]
        group_now = before if before and "test -e" in script and not probes else group
        if "test -e" in script:
            probes.append(script)
        if "test -e" not in script:
            code, out = 0, ""
        elif group_now == "failed":
            code, out = status, ""
        elif "echo absent" in script:
            code, out = 0, "present\n" if group_now == "present" else "absent\n"
        else:
            code, out = (0 if group_now == "present" else 1), ""
        if check and code != 0:
            sys.exit(f"FAIL: {' '.join(args)} exited {code}")
        return subprocess.CompletedProcess(args, code, out, "" if code == 0 else "daemon error")

    return run


def settle(predicate, timeout, what, interval=None):
    """The kill's waits, each read once: a predicate that is not met at once is a timeout."""
    if predicate():
        return True
    sys.exit(f"FAIL: timed out after {timeout}s waiting for {what}")


class KillRunner(unittest.TestCase):
    def kill(self, group, status=0, before="present"):
        fake = docker(group, status, before)
        for module in (stack, imagesuite):
            patch = mock.patch.object(module, "run", fake)
            patch.start()
            self.addCleanup(patch.stop)
        patch = mock.patch.object(namespace, "wait_until", settle)
        patch.start()
        self.addCleanup(patch.stop)
        observed = namespace.IsolatedStack.__new__(namespace.IsolatedStack)
        observed.container = CONTAINER
        namespace.kill_runner(observed, RUNNER, "retired runner")

    def test_an_absent_group_ends_the_kill(self):
        self.kill("absent")

    def test_a_group_absent_before_the_kill_fails_it(self):
        with self.assertRaises(SystemExit) as failed:
            self.kill("absent", before="absent")
        self.assertIn("is there before the kill", str(failed.exception.code))

    def test_a_present_group_does_not_end_the_kill(self):
        with self.assertRaises(SystemExit):
            self.kill("present")

    def test_a_failed_exec_fails_the_kill(self):
        with self.assertRaises(SystemExit):
            self.kill("failed", status=125)

    def test_a_failed_exec_with_status_one_fails_the_kill(self):
        with self.assertRaises(SystemExit):
            self.kill("failed", status=1)


class RunnerFacts(unittest.TestCase):
    """The facts of a runner are read whole from the observer, which must exit 0: a failed read fails the observation
    that reads them, and the facts read are the control."""

    def observed(self, returncode, stdout):
        class Observer:
            def observe(self, script):
                return subprocess.CompletedProcess([], returncode, stdout, "" if returncode == 0 else "daemon error")

        return Observer()

    def test_a_failed_observer_fails_the_runner_facts(self):
        with self.assertRaises(SystemExit):
            namespace.runner_facts(self.observed(1, ""), {"pid": 4242, "uid": UID})

    IDENTITIES = "net=net:[21]\nuser=user:[31]\nipc=ipc:[41]\nroutes=0\n"

    def test_the_facts_that_were_read_are_the_control(self):
        facts = namespace.runner_facts(self.observed(0, f"uid_map={UID} {UID} 1\n{self.IDENTITIES}fd=3 socket:[9]\n"),
                                       {"pid": 4242, "uid": UID})
        self.assertEqual(facts["uid_map"], f"{UID} {UID} 1")
        self.assertEqual((facts["user"], facts["fds"]), ("user:[31]", {3: "socket:[9]"}))

    def test_an_identity_or_a_descriptor_target_that_did_not_read_fails_naming_it(self):
        for output, unread in ((self.IDENTITIES.replace("user:[31]", ""), "user namespace"),
                               (self.IDENTITIES.replace("net=net:[21]\n", ""), "net namespace"),
                               (self.IDENTITIES.replace("routes=0\n", ""), "routes"),
                               (self.IDENTITIES + "fd=3 socket:[9]\nfd=5 \n", "descriptor 5 was not read")):
            with self.subTest(unread=unread):
                with self.assertRaises(SystemExit) as failed:
                    namespace.runner_facts(self.observed(0, output), {"pid": 4242, "uid": UID})
                self.assertIn(unread, str(failed.exception.code))


class RunnerSteps(unittest.TestCase):
    """The network, descriptor and cgroup steps compare a runner's identities with the role's, as the observer read
    them (the second review's stand-in): each holds only on readings that were read, and on a runner it examined."""

    SERVICE = "net:[20]\nuser:[30]\nipc:[40]\nsocket:[50]\n"
    RUNNER = ("net=net:[21]\nuser=user:[31]\nipc=ipc:[41]\ninterfaces=lo\nroutes=0\nfd=0 pipe:[10]\nfd=1 pipe:[11]\n"
              "fd=2 pipe:[12]\nfd=3 socket:[13]\nfd=4 socket:[14]\ncgroup=0::" +
              imagesuite.work_group(namespace.ROLE).removeprefix(imagesuite.CGROUP) + f"/keeper-{UID}/bound\n")

    class Observer:
        def __init__(self, service, runner, runners=True, status=0):
            self.service, self.runner, self.listed, self.status = service, runner, runners, status

        def service_pid(self):
            return 123

        def runner_processes(self):
            return [{"pid": 234, "uid": UID}] if self.listed else []

        def observe(self, command):
            if command.startswith("readlink /proc/123/"):
                return subprocess.CompletedProcess([], self.status, self.service, "")
            return subprocess.CompletedProcess([], 0, self.runner, "")

    def test_every_step_passes_on_readings_that_were_read(self):
        for step in (namespace.test_network, namespace.test_descriptors, namespace.test_cgroup):
            with self.subTest(step=step.__name__):
                step(self.Observer(self.SERVICE, self.RUNNER))

    def test_an_unread_runner_user_namespace_fails_the_network_step(self):
        with self.assertRaises(SystemExit) as failed:
            namespace.test_network(self.Observer(self.SERVICE, self.RUNNER.replace("user=user:[31]", "user=")))
        self.assertIn("user namespace was not read", str(failed.exception.code))

    def test_a_descriptor_whose_target_did_not_read_fails_the_descriptor_step(self):
        with self.assertRaises(SystemExit) as failed:
            namespace.test_descriptors(self.Observer(self.SERVICE, self.RUNNER + "fd=5 \n"))
        self.assertIn("descriptor 5 was not read", str(failed.exception.code))

    def test_the_roles_links_that_did_not_read_fail(self):
        for service, status in ((self.SERVICE.replace("user:[30]\n", ""), 0), (self.SERVICE, 1)):
            with self.subTest(status=status):
                with self.assertRaises(SystemExit) as failed:
                    namespace.test_network(self.Observer(service, self.RUNNER, status=status))
                self.assertIn("namespaces and keeper channel was not read", str(failed.exception.code))

    def test_a_step_with_no_runner_listed_fails(self):
        for step in (namespace.test_network, namespace.test_descriptors, namespace.test_cgroup):
            with self.subTest(step=step.__name__):
                with self.assertRaises(SystemExit) as failed:
                    step(self.Observer(self.SERVICE, self.RUNNER, runners=False))
                self.assertIn("a runner is listed to examine", str(failed.exception.code))


SPAWN_ID = "ab" * 16
V = namespace.V


def memtotal_kb():
    """This machine's MemTotal, in kB, which the client prints."""
    with open("/proc/meminfo") as meminfo:
        return next(int(line.split()[1]) for line in meminfo if line.startswith("MemTotal:"))


# The bound the keeper answers the runner's place with: half of the machine's memory, never under a runner's least.
BOUND = imagesuite.cap_bytes("warm", memtotal_kb() * 1024)


def keeper(sock, requests, marks):
    """A keeper on the client's channel, answering as cyfr-locus does: a place `placed` with a runner's bound, a spawn `spawned`, an assign
    `assigned` under its id; a measure `unmeasured` until the place's first reading, which the first measure finds
    missing, then the reading under the place's owner of the moment, 64 MiB more while the work holds its memory (from
    the mark `holding` to `complete` in `marks`); a measure sent with a release is answered before `exited` and
    `released`, and one after is `unmeasured`. Every request is kept in `requests`."""

    def send(reply):
        sock.sendall(json.dumps(reply, separators=(",", ":")).encode() + b"\n")

    def holding():
        return os.path.exists(os.path.join(marks, "holding")) and not os.path.exists(os.path.join(marks, "complete"))

    owner, measures, releasing, free = None, 0, False, False
    for line in sock.makefile("rb"):
        request = json.loads(line)
        requests.append(request)
        if request["type"] == "place":
            owner = {key: request[key] for key in ("kind", "athanor") if key in request}
            send({"v": V, "type": "placed", "id": request["id"], "memory_bytes": BOUND})
        elif request["type"] == "spawn":
            send({"v": V, "type": "spawned", "id": request["id"], "spawn_id": SPAWN_ID, "uid": UID, "pid": 4242})
        elif request["type"] == "assign":
            owner = {key: request[key] for key in ("kind", "athanor") if key in request}
            send({"v": V, "type": "assigned", "id": request["id"]})
        elif request["type"] == "release":
            releasing = True
        elif request["type"] == "measure":
            measures += 1
            if free or measures == 1:
                send({"v": V, "type": "error", "id": request["id"], "code": "unmeasured"})
            else:
                send({"v": V, "type": "measured", "id": request["id"], **owner, "bytes": (180 << 20) + (64 << 20) * holding(),
                      "lesser": False, "cpu_us": 41_250, "age_ms": 412})
            if releasing:
                send({"v": V, "type": "exited", "spawn_id": SPAWN_ID, "code": None, "signal": "SIGTERM", "memory": None, "retired": False})
                send({"v": V, "type": "released", "spawn_id": SPAWN_ID})
                releasing, free = False, True


def service_marks(marks):
    """This machine's marks as serve_work and the plane leave them: `holding` once the client marks `assigned`, then
    `complete` once it marks `measured`."""
    for theirs, ours in (("assigned", "holding"), ("measured", "complete")):
        stack.wait_until(lambda: os.path.exists(os.path.join(marks, theirs)), 20, f"the client's mark {theirs}")
        open(os.path.join(marks, ours), "w").close()


class PlacesClient(unittest.TestCase):
    """The measure step's client, run by this machine's /bin/sh against a keeper on its fd 3, and the verdict on what it read."""

    @classmethod
    def setUpClass(cls):
        marks = tempfile.mkdtemp(prefix=os.environ.get("PROOF_RUN_PREFIX", "") + "cyfr-marks-")
        parent, child = socket.socketpair()
        script = namespace.places_client(namespace.RUNNER_ENV, marks=marks, client_marks=marks)
        process = subprocess.Popen(["/bin/sh", "-c", f"exec 3<&{child.fileno()}\n{script}"], pass_fds=(child.fileno(),),
                                   stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
        child.close()
        cls.requests = []
        serving = threading.Thread(target=keeper, args=(parent, cls.requests, marks), daemon=True)
        serving.start()
        marking = threading.Thread(target=service_marks, args=(marks,), daemon=True)
        marking.start()
        try:
            cls.stdout, cls.stderr = process.communicate(timeout=30)
        finally:
            process.kill()
            serving.join(5)
            marking.join(5)
            parent.close()
            shutil.rmtree(marks, ignore_errors=True)
        cls.returncode = process.returncode
        cls.read = namespace.transcript(cls.stdout)

    def judge(self, read):
        namespace.judge_places(read, {"read": read})

    def fails(self, read, check):
        """The verdict on `read` fails at the check whose message holds `check`."""
        with self.assertRaises(SystemExit) as failed:
            self.judge(read)
        self.assertIn(check, str(failed.exception.code).splitlines()[0])

    def edited(self, step, edit):
        """What the client read, the replies of `step`, which it read together, given in their place by `edit` of them."""
        at = [n for n, (read_in, _) in enumerate(self.read) if read_in == step]
        return self.read[:at[0]] + [(step, reply) for reply in edit([self.read[n][1] for n in at])] + self.read[at[-1] + 1:]

    def test_the_client_speaks_the_protocols_version_and_places_before_its_spawn_naming_no_bound(self):
        self.assertEqual(self.returncode, 0, self.stderr)
        place = namespace.RUNNER
        assign = {"v": V, "type": "assign", "place": place, "athanor": namespace.ATHANOR}
        self.assertEqual([r["type"] for r in self.requests],
                         ["place", "spawn", "measure", "measure", "assign", "measure", "measure", "assign", "measure", "assign",
                          "measure", "release", "measure", "measure"])
        self.assertEqual(self.requests[0], {"v": V, "type": "place", "id": place, "kind": "warm"})
        spawn = self.requests[1]
        self.assertNotIn("isolation", spawn)
        self.assertFalse({"memory_bytes", "cpu_quota"} & spawn.keys(), spawn)
        self.assertEqual({key: spawn[key] for key in ("v", "id", "place", "pool", "argv", "env", "control")},
                         {"v": V, "id": "1", "place": place, "pool": stack.ROLE["pool"], "argv": namespace.RUNNER_ARGV,
                          "env": namespace.RUNNER_ENV, "control": True})
        self.assertEqual([r for r in self.requests if r["type"] == "assign"],
                         [{**assign, "id": "as1", "kind": "run"}, {**assign, "id": "as2", "kind": "warm"},
                          {**assign, "id": "as3", "kind": "run"}])
        self.assertEqual(self.requests[11], {"v": V, "type": "release", "spawn_id": SPAWN_ID, "grace_ms": namespace.RELEASE_GRACE_MS})
        self.assertEqual([r["id"] for r in self.requests if r["type"] == "measure"], [f"m{n}" for n in range(1, 9)])
        self.assertTrue(all(r["place"] == place for r in self.requests if r["type"] == "measure"))

    def test_a_runner_read_under_each_owner_and_free_only_after_released_passes(self):
        self.assertEqual([step for step, _ in self.read],
                         ["memtotal", "placed", "spawned", "fresh", "fresh", "assigned.assign", "assigned", "working", "warm.assign",
                          "warm", "reused.assign", "reused", "release", "release", "release", "after"])
        self.judge(self.read)

    def test_a_place_answered_without_a_runners_bound_fails(self):
        for edit in ({"memory_bytes": BOUND // 2}, {"memory_bytes": None}):
            self.fails(self.edited("placed", lambda got: [{**reply, **edit} for reply in got]), "with a runner's bound")
        self.fails(self.edited("memtotal", lambda got: ["no meminfo"]), "with a runner's bound")

    def test_a_refused_assign_fails(self):
        self.fails(self.edited("warm.assign", lambda got: [{"v": V, "type": "error", "id": got[0]["id"], "code": "bad_request"}]),
                   "before warm, the keeper applied the assign")

    def test_a_reading_at_the_work_under_nobody_or_another_fails(self):
        for edit in ({"kind": "warm"}, {"athanor": "ath_other"}):
            self.fails(self.edited("working", lambda got: [{**reply, **edit} for reply in got]), f"at the work of {namespace.ATHANOR}")
        self.fails(self.edited("working", lambda got: [{k: v for k, v in reply.items() if k != "athanor"} for reply in got]),
                   f"at the work of {namespace.ATHANOR}")

    def test_a_reading_at_the_work_taken_before_it_held_its_memory_fails(self):
        self.fails(self.edited("working", lambda got: [{**reply, "age_ms": namespace.SETTLE_MS} for reply in got]),
                   "the reading at the work was taken while")

    def test_a_reading_at_the_work_without_its_memory_fails(self):
        before = dict(self.read)["assigned"]["bytes"]
        self.fails(self.edited("working", lambda got: [{**reply, "bytes": before} for reply in got]),
                   "the reading at the work was taken while")

    def test_a_reading_under_another_owner_fails(self):
        self.fails(self.edited("assigned", lambda got: [{**reply, "athanor": "ath_other"} for reply in got]),
                   f"assigned a run of {namespace.ATHANOR}")

    def test_a_reading_without_its_processor_time_or_below_zero_fails(self):
        without = lambda got: [{key: value for key, value in reply.items() if key != "cpu_us"} for reply in got]
        for edit in (without, lambda got: [{**reply, "cpu_us": -1} for reply in got]):
            self.fails(self.edited("assigned", edit), f"assigned a run of {namespace.ATHANOR}")

    def test_a_reading_of_zero_fails(self):
        self.fails(self.edited("reused", lambda got: [{**reply, "bytes": 0} for reply in got]), "reused for another run")

    def test_a_runner_that_ended_before_its_release_fails(self):
        exited = {"v": V, "type": "exited", "spawn_id": SPAWN_ID, "code": 1, "signal": None, "memory": None, "retired": False}
        self.fails(self.edited("warm", lambda got: [exited] + got), "back at rest")

    def test_a_reading_answered_only_after_released_fails(self):
        self.fails(self.edited("release", lambda got: [reply for reply in got if reply["type"] != "measured"]
                               + [reply for reply in got if reply["type"] == "measured"]),
                   "answered before its released")

    def test_a_place_read_after_released_fails(self):
        self.fails(self.edited("after", lambda got: [{"v": V, "type": "measured", "id": got[0]["id"], "kind": "run",
                                                      "athanor": namespace.ATHANOR, "bytes": 1 << 20, "lesser": False,
                                                      "cpu_us": 0, "age_ms": 9}]),
                   "the runner's place is free")


class AfterPlaced(unittest.TestCase):
    """The keeper steps' first reply is the place's `placed` with a runner's bound, half of the memory the client
    printed, never under a runner's least; anything else fails the step."""

    def ran(self, memtotal_kb, placed):
        stdout = (f"memtotal:{memtotal_kb}\nreply:{json.dumps(placed)}\n"
                  + 'reply:{"v": 21, "type": "spawned", "id": "1", "spawn_id": "x", "uid": 1, "pid": 2}\n')
        return subprocess.CompletedProcess([], 0, stdout, "")

    def test_the_place_placed_with_half_the_machine_passes_and_the_rest_is_answered(self):
        half = {**namespace.placed(namespace.PLACE, 4 << 30)}
        self.assertEqual([r["type"] for r in namespace.after_placed(self.ran(8 << 20, half), "step")], ["spawned"])

    def test_a_small_machine_bounds_a_runner_at_its_least(self):
        least = namespace.placed(namespace.PLACE, imagesuite.LEAST_CAP_BYTES["runner"])
        namespace.after_placed(self.ran(512 << 10, least), "step")

    def test_another_bound_or_none_fails(self):
        for placed in (namespace.placed(namespace.PLACE, 2 << 30), {"v": V, "type": "placed", "id": namespace.PLACE}):
            with self.subTest(placed=placed), self.assertRaises(SystemExit):
                namespace.after_placed(self.ran(8 << 20, placed), "step")


with open(os.path.join(stack.ROOT, "contracts", "vectors", "runner_control.json")) as f:
    CONTROL = json.load(f)
with open(os.path.join(stack.ROOT, "contracts", "vectors", "runner_relay.json")) as f:
    RELAY = json.load(f)


class ServiceFrames(unittest.TestCase):
    """What serve_work writes and reads reproduces the vectors of the control channel and of the relay."""

    def test_the_assign_is_the_vectors_line(self):
        vector = CONTROL["valid"][0]
        message = vector["message"]
        keys = message["keys"]
        attempt = {**keys["attempt"], "call_key": bytes.fromhex(keys["call"]), "seal_key": bytes.fromhex(keys["seal"])}
        self.assertEqual(namespace.control_assign(message["assignment"], message["input"], namespace.opened_keys(attempt)),
                         vector["line"].encode() + b"\n")

    def test_a_host_answer_is_the_vectors_frame_and_a_host_call_reads_whole(self):
        call, answer = (json.loads(RELAY["exchange"][n]["json"]) for n in (0, 1))
        self.assertEqual(namespace.relay_frame(answer)[4:], RELAY["exchange"][1]["json"].encode())
        self.assertEqual(namespace.PIECE_BYTES, RELAY["max_piece_bytes"])
        body = base64.b64decode(answer["body"])
        self.assertEqual([{**frame, "seq": 0} for frame in namespace.host_answers(call, 200, body)], [answer])
        long = list(namespace.host_answers(call, 200, bytes(namespace.PIECE_BYTES + 5)))
        self.assertEqual([(frame["status"], frame["left"]) for frame in long], [(200, 5), (None, 0)])
        self.assertEqual([(frame["status"], frame["left"], frame["body"]) for frame in namespace.host_answers(call, None, b"")],
                         [(None, 0, "")])
        sent = namespace.relay_frame(call) + namespace.relay_frame(answer)
        self.assertEqual(namespace.relay_frames(sent[:-1]), ([call], sent[len(namespace.relay_frame(call)):-1]))
        self.assertEqual(namespace.relay_frames(sent), ([call, answer], b""))


class Work(unittest.TestCase):
    """The work's verdict on what this machine served and the plane's calls."""

    ATTEMPT = {"execution_id": "exec_measured"}

    def served(self, clean=True, entered=True):
        execution_id = self.ATTEMPT["execution_id"]
        event = {"v": 1, "type": "event", "name": "engine.authority_entered", "measurements": {},
                 "metadata": {"execution_id": execution_id, "reference": namespace.PROBE_REF}}
        complete = {"v": 1, "type": "complete", "execution_id": execution_id, "clean": clean}
        control = [json.dumps(frame, separators=(",", ":")) for frame in ([event] if entered else []) + [complete]]
        return {"relay": list(namespace.WORK_CALLS), "control": control, "stderr": b""}

    def calls(self, let=True):
        calls = [{"op": op, "answered": "ok", "runner": namespace.RUNNER, "args": {}} for op in namespace.WORK_CALLS]
        calls[2]["events"], calls[3]["events"] = namespace.WORK_EVENTS
        if let:
            calls[3]["let"] = True
        calls[4]["args"] = {"outcome": {"output": {"results": [{"ok": "nothing"}, {"ok": {"size": namespace.HOLD_BYTES}},
                                                                {"ok": "nothing"}], "millis": 12}}}
        return calls

    def test_work_run_whole_and_completed_clean_passes(self):
        namespace.judge_work(self.served(), self.calls(), self.ATTEMPT)

    def test_an_unclean_complete_fails(self):
        with self.assertRaises(SystemExit) as failed:
            namespace.judge_work(self.served(clean=False), self.calls(), self.ATTEMPT)
        self.assertIn("complete and clean", str(failed.exception.code).splitlines()[0])

    def test_a_control_stream_without_the_authoritys_event_fails(self):
        with self.assertRaises(SystemExit) as failed:
            namespace.judge_work(self.served(entered=False), self.calls(), self.ATTEMPT)
        self.assertIn("entered the work's authority", str(failed.exception.code).splitlines()[0])

    def test_an_answer_that_is_not_the_holding_calls_fails(self):
        for output in ({"results": [{"ok": "nothing"}, {"ok": {"size": namespace.HOLD_BYTES // 2 - 1}}, {"ok": "nothing"}],
                        "millis": 12},
                       {"results": [{"ok": "nothing"}, {"ok": {"size": namespace.HOLD_BYTES}}], "millis": 12},
                       {"results": [{"ok": "nothing"}, {"err": {"kind": "x"}}, {"ok": "nothing"}], "millis": 12}):
            calls = self.calls()
            calls[4]["args"] = {"outcome": {"output": output}}
            with self.assertRaises(SystemExit) as failed:
                namespace.judge_work(self.served(), calls, self.ATTEMPT)
            self.assertIn("ran it to its answer", str(failed.exception.code).splitlines()[0])

    def test_an_emit_not_held_for_the_client_fails(self):
        with self.assertRaises(SystemExit) as failed:
            namespace.judge_work(self.served(), self.calls(let=False), self.ATTEMPT)
        self.assertIn("was held until the client had read it", str(failed.exception.code).splitlines()[0])


class Restart(unittest.TestCase):
    """The runtime role's restart is read only from a kill of a role that was listed and a signal delivered: no
    first pid, or a kill that failed, fails the proof before any pid is taken for the role started again."""

    class Stand:
        container = CONTAINER

        def __init__(self, pids, status):
            self.pids, self.status, self.commands = iter(pids), status, []

        def container_state(self):
            return {"restarts": 0}

        def service_pid(self):
            return next(self.pids)

        def exec(self, command):
            self.commands.append(command)
            return subprocess.CompletedProcess([], self.status, "", "" if self.status == 0 else "kill: failed")

        def wait_listener(self):
            pass

        def wait_pool(self, timeout):
            pass

        def runner_processes(self):
            return [RUNNER]

        def logs(self):
            return ""

    def restart(self, pids, status):
        stand = self.Stand(pids, status)
        with mock.patch.object(namespace, "run"), mock.patch.object(namespace, "assert_isolated"):
            namespace.test_restart(stand)
        return stand

    def test_a_listed_role_killed_and_started_again_passes(self):
        self.assertEqual(self.restart([41, 42], 0).commands, ["kill -9 41"])

    def test_no_first_pid_fails_before_any_kill(self):
        with self.assertRaises(SystemExit) as failed:
            self.restart([None, 42], 0)
        self.assertIn("no role process is listed", str(failed.exception.code))

    def test_a_kill_that_failed_fails(self):
        for first in (None, 41):
            with self.subTest(first=first):
                with self.assertRaises(SystemExit):
                    self.restart([first, 42], 1)


if __name__ == "__main__":
    unittest.main()

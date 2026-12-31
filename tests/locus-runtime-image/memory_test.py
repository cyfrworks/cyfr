# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
"""The runtime memory suite's reads of the cgroups, the service and the sampler's probe, with docker stubbed.

A read that feeds an absence assertion is a successful read or the observation
fails: a missing OOM counter is refused rather than read as zero, a failed
read is no group, no start time and no probe answer.

Usage: python3 -I tests/locus-runtime-image/memory_test.py
"""

import os
import shutil
import subprocess
import sys
import tempfile
import threading
import unittest
from unittest import mock

sys.dont_write_bytecode = True
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

import stack  # noqa: E402
import memory  # noqa: E402

UID = stack.POOL_FIRST


def answer(returncode, stdout):
    return subprocess.CompletedProcess([], returncode, stdout, "" if returncode == 0 else "daemon error")


class FakeStack:
    """An observer whose exec answers `result`, and whose runtime role is `role` (None when the listing has none)."""

    def __init__(self, result, role=4242):
        self.result = result
        self.role = role

    def exec(self, script, user=None):
        return self.result

    def service_pid(self):
        return self.role


class ContainerMemory(unittest.TestCase):
    def test_a_failed_read_fails_the_container_memory(self):
        with self.assertRaises(SystemExit):
            memory.container_memory(FakeStack(answer(1, "")))

    def test_the_container_events_that_were_read_are_the_control(self):
        out = "max\n1048576\noom 0\noom_kill 0\n"
        read = memory.container_memory(FakeStack(answer(0, out)))
        self.assertEqual(read["events_local"], {"oom": 0, "oom_kill": 0})
        self.assertEqual(read["current"], 1048576)

    def test_a_missing_oom_kill_counter_fails_the_read(self):
        with self.assertRaises(SystemExit):
            memory.container_memory(FakeStack(answer(0, "max\n1048576\noom 0\n")))


class Groups(unittest.TestCase):
    def test_an_absent_group_is_none_from_a_successful_read(self):
        self.assertIsNone(memory.read_group(FakeStack(answer(0, "absent\n")), UID))

    def test_a_failed_read_fails_the_group_instead_of_reading_absent(self):
        with self.assertRaises(SystemExit):
            memory.read_group(FakeStack(answer(1, "")), UID)

    def test_a_present_group_with_its_counters_is_the_control(self):
        out = "present|1048576|max|0|0|4096|oom 0 oom_kill 0 oom_group_kill 0 \n"
        group = memory.read_group(FakeStack(answer(0, out)), UID)
        self.assertEqual(group["events"], {"oom": 0, "oom_kill": 0, "oom_group_kill": 0})
        self.assertEqual((group["peak"], group["current"]), (0, 4096))

    def test_a_group_whose_events_lack_a_kill_counter_fails_the_read(self):
        with self.assertRaises(SystemExit):
            memory.read_group(FakeStack(answer(0, "present|1048576|max|0|0|4096|oom 0 \n")), UID)


class Keeper(unittest.TestCase):
    def test_a_failed_read_fails_the_keeper_group(self):
        with self.assertRaises(SystemExit):
            memory.keeper_group(FakeStack(answer(1, "")))

    def test_the_keeper_group_that_was_read_is_the_control(self):
        self.assertEqual(memory.keeper_group(FakeStack(answer(0, "4096\n8192\n"))), {"peak": 4096, "current": 8192})


class RoleIdentity(unittest.TestCase):
    def test_no_service_vm_fails_the_identity(self):
        with self.assertRaises(SystemExit):
            memory.role_identity(FakeStack(answer(0, ""), role=None))

    def test_a_failed_start_time_read_fails_the_identity(self):
        with self.assertRaises(SystemExit):
            memory.role_identity(FakeStack(answer(1, "")))

    def test_the_identity_that_was_read_is_the_control(self):
        self.assertEqual(memory.role_identity(FakeStack(answer(0, "812345\n"))), (4242, "812345"))


class ProcessProbe(unittest.TestCase):
    def probe(self, returncode, stdout):
        with mock.patch.object(memory, "run", lambda *args, **kwargs: answer(returncode, stdout)):
            return memory.process_alive("cyfr-locus-1", 4242)

    def test_a_process_the_probe_finds_running_is_alive(self):
        self.assertTrue(self.probe(0, "alive\n"))

    def test_a_process_the_probe_does_not_find_is_dead(self):
        self.assertFalse(self.probe(0, "dead\n"))

    def test_a_failed_probe_is_no_answer(self):
        with self.assertRaises(SystemExit):
            self.probe(1, "dead\n")


class ReadGroup(unittest.TestCase):
    """A group is read only from commands that exit 0: a failed read of any of its fields fails the observation, however
    much its command printed, and the group that was read is the control."""

    FIELDS = {"memory.max": "1048576", "memory.swap.max": "max", "memory.oom.group": "0", "memory.peak": "0",
              "memory.current": "4096", "memory.events": "oom 0\noom_kill 0"}

    def group(self, tr_status, removed=False):
        root = tempfile.mkdtemp()
        self.addCleanup(shutil.rmtree, root)
        fs = os.path.join(root, "fs")
        role = os.path.relpath(memory.ROLE_GROUP, "/sys/fs/cgroup")
        os.makedirs(os.path.join(fs, role, f"keeper-{UID}", "bound"))
        for name, value in self.FIELDS.items():
            with open(os.path.join(fs, role, f"keeper-{UID}", "bound", name), "w") as f:
                f.write(value + "\n")
        bindir = os.path.join(root, "bin")
        os.makedirs(bindir)
        tool = os.path.join(bindir, "tr")
        with open(tool, "w") as f:
            # The events are read last: `removed` takes the group away as they are read, as the keeper's removal of
            # a retiring runner's group does between two of its reads.
            gone = f"rm -r '{os.path.join(fs, role, f'keeper-{UID}')}'\n" if removed else ""
            f.write(f"#!/bin/sh\n{gone}printf 'oom 0 oom_kill 0 '\nexit {tr_status}\n")
        os.chmod(tool, 0o700)

        class Shell:
            def exec(self, script, user=None):
                return subprocess.run(
                    ["/bin/sh", "-c", script.replace("/sys/fs/cgroup", fs)],
                    env={**os.environ, "PATH": bindir + os.pathsep + os.environ["PATH"]},
                    text=True, capture_output=True)

        return memory.read_group(Shell(), UID)

    def test_a_failed_tr_fails_the_group_read_whatever_it_printed(self):
        with self.assertRaises(SystemExit):
            self.group(1)

    def test_the_group_that_was_read_is_the_control(self):
        self.assertEqual(self.group(0)["events"], {"oom": 0, "oom_kill": 0})

    def test_a_group_removed_while_it_is_read_is_absent(self):
        self.assertIsNone(self.group(1, removed=True))



class Guests(unittest.TestCase):
    def test_the_bound_cases_guests_are_where_the_suite_reads_them(self):
        # The suite's own check before any stack starts: a guest missing
        # from where it reads it stops the suite there.
        memory.prerequisites()


class FullShare(unittest.TestCase):
    """The peak case's posts fill their share, as the runner's own text derives it: once the witness's argument is
    reserved beside the call's arguments, the reads and the write, nothing of it remains, so the witness waits."""

    def test_the_figures_read_from_the_runners_source_are_the_ones_its_crate_pins(self):
        figures, room = memory.budget()
        # apps/locus/runner/tests/runner/budget.rs and boundary.rs pin these.
        self.assertEqual((figures["RESERVE_BYTES"], figures["HOST_BUDGET_BYTES"], figures["FETCH_ANSWER_BYTES"],
                          figures["VAL_BYTES"]), (13_798_912, 24 * 1024 * 1024, 2_144_512, 48))
        self.assertEqual(room(6, 33), 6 + 6 * 33 + 4096)

    def test_a_figure_the_rig_cannot_read_is_left_out(self):
        read = memory.constants("const A: u64 = 2 * 1024;\npub const B: usize = A + relay::C as u64;\n"
                                "pub const D: u64 = budget_of(1);\npub const E: u64 = D + 1;\n"
                                "const _: () = assert!(true);\nconst _: () = assert!(true);\n", {"relay__C": 3})
        self.assertEqual(read, {"relay__C": 3, "A": 2048, "B": 2051})
        with self.assertRaises(ValueError):
            memory.figure("x.div_ceil(3)", {"x": 1})

    def test_a_second_definition_of_what_the_rig_reads_stops_it(self):
        with self.assertRaisesRegex(ValueError, "A"):
            memory.constants("pub const A: u64 = 1;\nmod tests {\n    pub(crate) const A: u64 = 2;\n}\n")
        # Two unrelated tests' local constants of one name are no figure of the rig's, and do not stop it.
        self.assertEqual(memory.constants(
            "pub const A: u64 = 1;\n#[cfg(test)]\nmod tests {\n    #[test]\n    fn one() {\n        const EXPECTED: u64 = 2;\n"
            "    }\n    #[test]\n    fn two() {\n        const EXPECTED: u64 = 3;\n    }\n}\n"), {"A": 1})
        room = "pub const fn call_room(lifted: u64, args_text: u64) -> u64 {\n    lifted + 6 * args_text + 4096\n}\n"
        self.assertEqual(memory.call_room_of(room), "lifted + 6 * args_text + 4096")
        for source in ("", room + "#[cfg(not(test))]\n" + room.replace("4096", "4097"),
                       room + "#[cfg(test)]\nfn call_room(lifted: u64) -> u64 { lifted }\n"):
            with self.assertRaises(ValueError):
                memory.call_room_of(source)

    def test_a_calls_arguments_built_are_counted_as_the_boundary_counts_them(self):
        # The parameter's slot, five ops each a slot, each case a slot and its name, a string its text, a tuple a
        # slot for each element, a number nothing more.
        ops = memory.peak_ops(("held/1", "held/2"), "held/3", 5, "held/4")
        self.assertEqual(memory.arguments_built(ops),
                         48 + 5 * 48 + (48 + 4) + 2 * (48 + 4 + 6) + (48 + 12 + 2 * 48 + 6) + (48 + 6 + 6))

    def test_nothing_of_the_share_remains_once_the_witness_queues(self):
        share = memory.full_share(("held/1", "held/2"), "held/4")
        self.assertEqual(share["remainder"], 0)
        self.assertEqual(share["built"] + memory.storage_room("read", "held/1", 1, answer=5_242_880)
                         + memory.storage_room("read", "held/2", 2, answer=5_242_880) + share["write_room"]
                         + share["witness_argument"], share["share"])
        self.assertLess(0, share["contents"])
        self.assertLessEqual(share["contents"], 1_048_576)
        self.assertLess(share["after_write"], share["witness"])
        # The review's arithmetic (post 10064): the two reads leave 3,304,420 bytes beside the call's arguments, each
        # read's number (`,"ask_no":1`, 11 bytes of its args) counted six times by call_room.
        self.assertEqual(share["after_reads"] + share["built"], 3_304_420)


class Plane:
    """The control plane as the peak case reads it, on a clock of its own that the case's sleeps move: a storage
    post reaches it when its runner sends it, or, delivered late, once the clock passes its time."""

    def __init__(self):
        self.lock = threading.Lock()
        self.records, self.scripts, self.late, self.threads = [], {}, [], []
        self.clock = 0.0

    def elapsed(self):
        self.deliver()
        return self.clock

    def sleep(self, seconds):
        self.clock += seconds
        self.deliver()

    def script(self, op, answer, _execution_id=None):
        self.scripts[op] = answer

    def post(self, path, at=None):
        entry = {"op": "storage", "execution_id": "exec_peak", "args": {"path": path}, "t": self.clock if at is None else at}
        with self.lock:
            self.records.append(entry)
        return self.scripts["storage"](entry["args"], None, entry)

    def deliver(self):
        due = [(path, at) for path, at in self.late if at <= self.clock]
        self.late = [(path, at) for path, at in self.late if at > self.clock]
        for path, at in due:
            self.post(path, at)

    def seen(self, op=None, _execution_id=None):
        self.deliver()
        with self.lock:
            return [r for r in self.records if op is None or r["op"] == op]

    def wait_for(self, predicate, _timeout, _what):
        for thread in self.threads:
            thread.join(10)
        self.clock = max([self.clock] + [at for _, at in self.late])
        self.deliver()
        self.records.append({"op": "complete", "execution_id": "exec_peak"})
        return predicate()


class Witness(unittest.TestCase):
    """The peak case's witness: a post that waits in the line passes, and one the runner admitted with the reads and
    the write fails the case, though it is delivered after them, where it was once read as having waited."""

    def peak(self, admitted_at_once):
        plane, document = Plane(), {}
        ceiling = {"current": memory.CEILING_BYTES}
        sampler = mock.Mock(samples=[], group_peak=mock.Mock(return_value=memory.CEILING_BYTES),
                            last_events=mock.Mock(return_value={"oom": 0, "oom_kill": 0}))

        def mint(_plane, _stack, _ref, _wasm, call, *_args, **_options):
            document.update(call)
            return {"execution_id": "exec_peak"}

        def start(_attempt):
            ops = document["args"]["ops"]
            paths = [op["read"] for op in ops if "read" in op]
            write = next(op["write-filled"][0] for op in ops if "write-filled" in op)
            witness = next(op["exists"] for op in ops if "exists" in op)
            for path in paths:
                plane.threads.append(threading.Thread(target=plane.post, args=(path,)))

            def write_then_witness():
                plane.post(write)
                if not admitted_at_once:
                    # Admitted once the write retired, after the release.
                    plane.post(witness, at=plane.clock + 0.01)

            plane.threads.append(threading.Thread(target=write_then_witness))
            for thread in plane.threads:
                thread.start()
            if admitted_at_once:
                # Sent with the others, its delivery half a second behind theirs.
                plane.late.append((witness, 0.5))
            return 200, {"v": 5, "ok": True}

        def close(*_args):
            ops = document["args"]["ops"]
            sizes = [memory.CEILING_BYTES] + [memory.largest_read() for op in ops if "read" in op] + [
                next(op["write-filled"][1] for op in ops if "write-filled" in op), 0]
            return {"op": "complete", "args": {"outcome": {"output": [{"ok": size} for size in sizes]}}}

        with mock.patch.object(memory, "mint", side_effect=mint), \
                mock.patch.object(memory, "wasm", return_value=b""), \
                mock.patch.object(memory, "attached_runner", return_value={"uid": UID, "runner": "runner_peak"}), \
                mock.patch.object(memory, "GroupSampler", return_value=sampler), \
                mock.patch.object(memory, "read_group", side_effect=[ceiling, {"peak": memory.CEILING_BYTES,
                                                                              "events": {"oom": 0, "oom_kill": 0}}, None]), \
                mock.patch.object(memory, "terminal", side_effect=close), \
                mock.patch.object(memory, "group_stat", return_value={}), \
                mock.patch.object(memory, "brief_stat", return_value=""), \
                mock.patch.object(memory.time, "sleep", side_effect=plane.sleep), \
                mock.patch("builtins.print"):
            memory.peak_case(mock.Mock(start=mock.Mock(side_effect=start), idle_ttl_ms=0, container="c"), plane,
                             416 * memory.MIB, {})

    def test_a_witness_that_waits_in_the_line_passes(self):
        self.peak(admitted_at_once=False)

    def test_a_witness_admitted_with_the_reads_and_the_write_fails_the_case(self):
        with self.assertRaises(SystemExit) as failed:
            self.peak(admitted_at_once=True)
        self.assertIn("the witness's post waits in the line", str(failed.exception.code))


if __name__ == "__main__":
    unittest.main()

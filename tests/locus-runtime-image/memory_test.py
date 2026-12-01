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

    def group(self, tr_status):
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
            f.write(f"#!/bin/sh\nprintf 'oom 0 oom_kill 0 '\nexit {tr_status}\n")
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



class Guests(unittest.TestCase):
    def test_the_bound_cases_guests_are_where_the_suite_reads_them(self):
        # The suite's own check before any stack starts: a guest missing
        # from where it reads it stops the suite there.
        memory.prerequisites()


class FullShare(unittest.TestCase):
    """The peak case's posts fill their share, as budget.rs's own text derives it: what the reads and the write leave
    takes the witness's argument and not its answer, so the witness waits in the line."""

    def test_the_figures_read_from_budget_rs_are_the_ones_its_crate_pins(self):
        figures, room = memory.budget()
        # apps/locus/runner/tests/budget.rs pins these.
        self.assertEqual((figures["RESERVE_BYTES"], figures["HOST_BUDGET_BYTES"], figures["FETCH_ANSWER_BYTES"]),
                         (13_798_912, 24 * 1024 * 1024, 2_144_512))
        self.assertEqual(room(6, 33), 6 + 6 * 33 + 4096)

    def test_a_figure_the_rig_cannot_read_is_left_out(self):
        read = memory.constants("const A: u64 = 2 * 1024;\npub const B: usize = A + relay::C as u64;\n"
                                "pub const D: u64 = budget_of(1);\npub const E: u64 = D + 1;\n", {"relay__C": 3})
        self.assertEqual(read, {"relay__C": 3, "A": 2048, "B": 2051})
        with self.assertRaises(ValueError):
            memory.figure("x.div_ceil(3)", {"x": 1})


    def test_the_write_leaves_the_witness_its_argument_and_not_its_answer(self):
        share = memory.full_share(("held/1", "held/2"), "held/4", "held/3")
        self.assertGreater(share["contents"], 0)
        self.assertLessEqual(share["contents"], 1_048_576)
        self.assertLess(share["witness_argument"], share["after_write"])
        self.assertLess(share["after_write"], share["witness"])
        # The review's arithmetic (post 10064): the two reads leave 3,304,552 bytes.
        self.assertEqual(share["after_reads"], 3_304_552)


if __name__ == "__main__":
    unittest.main()

# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
"""The all-role proof's read of each role process's namespaces, with docker stubbed.

Each identity is a successful, well-formed read before any is compared: a
readlink that fails, or one that prints no identity for a link, fails the
proof naming what was not read, where an empty reading beside three real
ones would count as a namespace of its own.

Usage: python3 -I tests/locus-backends-image/roles_test.py
"""

import os
import re
import subprocess
import sys
import unittest

sys.dont_write_bytecode = True
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

import roles  # noqa: E402

PIDS = {"runtime": 41, "builds": 42, "backends": 43}


class Stand:
    """A container whose role processes `PIDS` and itself (`self`) each have namespaces of their own; `unread`'s
    readlink prints nothing for every link, and `failed`'s exits 1. `told` is what more a role's environment holds."""

    told = {}

    def __init__(self, unread=None, failed=None):
        self.unread, self.failed = unread, failed
        self.home = roles.imagesuite.Home()

    def observe(self, command):
        return self.exec(command)

    def exec(self, command):
        name = next((name for name, pid in PIDS.items() if re.search(rf"/proc/{pid}\b", command)), "container")
        pid = PIDS.get(name, 1)
        if command.startswith("readlink "):
            if name == self.failed:
                return subprocess.CompletedProcess([], 1, "", "readlink: permission denied")
            out = "" if name == self.unread else "".join(f"{ns}:[40265{pid}{i}]\n" for i, ns in enumerate(roles.NAMESPACES))
        elif command.startswith("stat -c"):
            out = str(roles.ROLES[name]["uid"])
        elif "/environ" in command:
            out = f"LANG=C\nKEEPER_RUN_DIR={roles.ROLES[name]['run_dir']}\n" + self.told.get(name, "")
        elif command.startswith("awk "):
            out = f"00000000:{roles.ROLES[name]['port']:04X}"
        elif command.startswith("cat ") and "mountinfo" in command:
            out = "1 2 3 4 " + roles.ROLES[name]["run_dir"]
        else:
            raise AssertionError(command)
        return subprocess.CompletedProcess([], 0, out, "")


class Apart(unittest.TestCase):
    def test_every_namespace_read_and_none_shared_passes(self):
        roles.test_apart(Stand(), PIDS)

    def test_a_role_whose_links_print_no_identity_fails_naming_them(self):
        with self.assertRaises(SystemExit) as failed:
            roles.test_apart(Stand(unread="runtime"), PIDS)
        self.assertIn("pid, ipc, mnt, net, user namespace(s) of 41 were not read", str(failed.exception.code))

    def test_a_readlink_that_fails_fails(self):
        with self.assertRaises(SystemExit) as failed:
            roles.test_apart(Stand(failed="runtime"), PIDS)
        self.assertIn("the namespaces of 41 exited 1", str(failed.exception.code))


    def test_a_word_of_the_home_in_a_roles_environment_fails(self):
        for word in ("secret", "key"):
            with self.subTest(word=word):
                stand = Stand()
                secret, key = stand.home.unseen("backends")
                stand.told = {"builds": f"LOCUS_BUILDS_X={secret if word == 'secret' else key}\n"}
                with self.assertRaises(SystemExit) as failed:
                    roles.test_apart(stand, PIDS)
                self.assertIn("with no secret or key of the home's", str(failed.exception.code))
                self.assertNotIn(secret, str(failed.exception.code))


class Bounds:
    """A container whose role processes `PIDS` run in their leaves, every read of a limit answered by the shell
    functions the second review's stand-in gave: `memory` is what memory.max reads (None: it fails at every
    level), up to the container's own group."""

    def __init__(self, memory="max"):
        self.memory = memory

    def exec(self, command):
        name = next(name for name, pid in PIDS.items() if f"/proc/{pid}/" in command)
        leaf = roles.imagesuite.service_leaf(roles.ROLES[name]).removeprefix(roles.imagesuite.CGROUP)
        memory = "return 1" if self.memory is None else f"echo {self.memory}"
        prelude = f"""
sed() {{ echo '{leaf}'; }}
cat() {{ case "$1" in
    */memory.max) {memory};;
    */memory.swap.max) echo 0;;
    /sys/fs/cgroup/service/*/cpu.max) echo '{roles.BOUNDS[name][2]}';;
    */cpu.max) echo 'max 100000';;
    *) return 1;;
esac; }}
"""
        return subprocess.run(["sh", "-c", prelude + command], capture_output=True, text=True)


class RoleBounds(unittest.TestCase):
    def test_limits_read_in_every_group_pass(self):
        roles.test_bounds(Bounds(), PIDS)

    def test_a_memory_limit_that_did_not_read_fails_where_it_once_read_as_unlimited(self):
        with self.assertRaises(SystemExit) as failed:
            roles.test_bounds(Bounds(memory=None), PIDS)
        self.assertIn("memory.max of runtime's group 0 above its own was not read", str(failed.exception.code))

    def test_a_limit_read_elsewhere_than_its_shape_fails(self):
        with self.assertRaises(SystemExit):
            roles.test_bounds(Bounds(memory="a lot"), PIDS)


class Reach(unittest.TestCase):
    """What a space reaches of the others is read beside what the same reads find of its own: a read that found
    nothing of its own read nothing of the others' either."""

    def got(self, **change):
        got = {"own": "listed", "cmdlines": "3", "environ": "12", "ipc_headers": "3", "roles": "0", "settings": "0", "ipc": "0",
               **{f"path {p}": "refused" for p in [r["run_dir"] for r in roles.ROLES.values()]
                  + [r["home_root"] for r in roles.ROLES.values()] + [roles.ROLES["backends"]["kept_root"]]},
               **{f"port {r['port']}": "refused" for r in roles.ROLES.values()}}
        return {**got, **change}

    def test_nothing_of_the_others_and_all_of_its_own_passes(self):
        roles.judge_reach("a program", self.got(), "backends")

    def test_reads_that_found_nothing_of_its_own_fail(self):
        for change in ({"own": "refused"}, {"cmdlines": "0"}, {"environ": "0"}, {"ipc_headers": "0"}, {"ipc_headers": None}):
            with self.subTest(change=change):
                with self.assertRaises(SystemExit) as failed:
                    roles.judge_reach("a program", self.got(**change), "backends")
                self.assertIn("the reads find the space's own", str(failed.exception.code))


if __name__ == "__main__":
    unittest.main()

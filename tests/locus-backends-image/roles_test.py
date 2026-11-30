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
    readlink prints nothing for every link, and `failed`'s exits 1."""

    def __init__(self, unread=None, failed=None):
        self.unread, self.failed = unread, failed

    def exec(self, command):
        name = next((name for name, pid in PIDS.items() if re.search(rf"/proc/{pid}\b", command)), "container")
        pid = PIDS.get(name, 1)
        if command.startswith("readlink "):
            if name == self.failed:
                return subprocess.CompletedProcess([], 1, "", "readlink: permission denied")
            out = "" if name == self.unread else "".join(f"{ns}:[40265{pid}{i}]\n" for i, ns in enumerate(roles.NAMESPACES))
        elif command.startswith("stat -c"):
            out = str(roles.ROLES[name]["uid"])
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


if __name__ == "__main__":
    unittest.main()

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


if __name__ == "__main__":
    unittest.main()

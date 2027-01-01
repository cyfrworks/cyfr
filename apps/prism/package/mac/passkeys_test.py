#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
"""What passkeys.py takes for Apple's word, on any machine."""

import datetime
import json
import pathlib
import plistlib
import re
import subprocess
import sys
import tempfile
import unittest

HERE = pathlib.Path(__file__).resolve().parent
APP = json.loads((HERE.parents[1] / "shell" / "tauri.conf.json").read_text())["identifier"]
NAME = f"ABCDE12345.{APP}"
DOMAINS = "com.apple.developer.associated-domains"
WANT = {
    "com.apple.application-identifier": NAME,
    "com.apple.developer.team-identifier": "ABCDE12345",
    DOMAINS: ["webcredentials:cyfr.run"],
}


def profile(given=(), **more):
    return {
        "ProvisionsAllDevices": True,
        "ExpirationDate": datetime.datetime(2040, 1, 1),
        "DeveloperCertificates": [b"one", b"other"],
        "Entitlements": {**WANT, DOMAINS: ["*"], **dict(given)},
        **more,
    }


class Passkeys(unittest.TestCase):
    def setUp(self):
        scratch = tempfile.TemporaryDirectory()
        self.addCleanup(scratch.cleanup)
        self.at = pathlib.Path(scratch.name)

    def asks(self, what, *files, of=()):
        paths = []
        for nth, held in enumerate(files):
            path = self.at / str(nth)
            path.write_bytes(held if isinstance(held, bytes) else plistlib.dumps(held))
            paths.append(str(path))
        ran = subprocess.run([sys.executable, "-I", HERE / "passkeys.py", what, *paths, *of], capture_output=True)
        return ran.returncode, ran.stdout, ran.stderr.decode()

    def test_an_app_is_given_the_one_site_and_its_own_name(self):
        for domains in ("*", ["*"], ["webcredentials:cyfr.run", "applinks:cyfr.run"]):
            status, said, why = self.asks("given", profile({DOMAINS: domains}))
            self.assertEqual((status, plistlib.loads(said)), (0, WANT), why)

    def test_a_profile_that_allows_something_else_is_refused(self):
        for why, held in {
            "handed out": profile(ProvisionsAllDevices=False),
            "for the app ABCDE12345.com.cyfrworks.cyfr": profile({"com.apple.application-identifier": "ABCDE12345.com.cyfrworks.cyfr"}),
            f"for the app OTHER12345.{APP}": profile({"com.apple.application-identifier": f"OTHER12345.{APP}"}),
            "does not allow": profile({DOMAINS: ["webcredentials:elsewhere.example"]}),
            "ran out on 2020-01-01": profile(ExpirationDate=datetime.datetime(2020, 1, 1)),
            "does not read": b"no list",
        }.items():
            status, said, told = self.asks("given", held)
            self.assertEqual((status, said), (1, b""))
            self.assertIn(why, told)
        nothing = {name: held for name, held in profile().items() if name != "Entitlements"}
        self.assertEqual(self.asks("given", nothing)[0], 1)

    def test_it_is_for_what_its_own_certificates_signed(self):
        self.assertEqual(self.asks("signer", profile(), b"other")[0], 0)
        self.assertIn("does not name", self.asks("signer", profile(), b"third")[2])

    def test_a_program_has_exactly_that(self):
        its = ["ABCDE12345"]
        self.assertEqual(self.asks("has", WANT, profile(), of=its)[0], 0)
        for has in ({**WANT, "com.apple.security.get-task-allow": True}, {**WANT, DOMAINS: ["*"]}, {}):
            self.assertIn("is given", self.asks("has", has, profile(), of=its)[2])

    def test_it_is_of_the_team_whose_the_app_is(self):
        status, _, why = self.asks("has", WANT, profile(), of=["OTHER12345"])
        self.assertEqual(status, 1)
        self.assertIn("is of the team ABCDE12345, and not of OTHER12345", why)

    def test_the_site_is_the_one_whose_accounts_the_app_is_of(self):
        shell = (HERE.parents[1] / "shell/src/shell.rs").read_text()
        directory = re.search(r'^const DIRECTORY: &str = "https://([^"]+)";$', shell, re.M)
        self.assertEqual(WANT[DOMAINS], [f"webcredentials:{directory[1]}"])


if __name__ == "__main__":
    unittest.main()

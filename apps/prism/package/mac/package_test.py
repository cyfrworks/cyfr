#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
"""What package.sh does with the certificate before it signs, on any machine:
Apple's `security` is stood in for by one that says whose the certificate is at
every turn, and fails where it is told to."""

import base64
import os
import pathlib
import subprocess
import sys
import tempfile
import unittest

HERE = pathlib.Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
from passkeys_test import KEY, NEW, OLD, WHO, der, known, profile, sealed

SECURITY = """#!/bin/sh
echo "$1" >>"$ASKED"
echo "security: $1: Developer ID Application: $WHO (ABCDE12345)" >&2
[ "$1" != "$FAILS" ] || exit 44
case $1 in
  create-keychain) for at; do :; done; : >"$at" ;;
  find-identity) echo "  1) $KNOWN \\"Developer ID Application: $WHO (ABCDE12345)\\"" ;;
esac
"""


class Package(unittest.TestCase):
    def setUp(self):
        scratch = tempfile.TemporaryDirectory()
        self.addCleanup(scratch.cleanup)
        at = pathlib.Path(scratch.name)
        self.asked, self.room, tools = at / "asked", at / "room", at / "tools"
        for folder in (self.room, tools):
            folder.mkdir()
        (tools / "security").write_text(SECURITY)
        (tools / "security").chmod(0o755)
        self.path = f"{tools}:{os.environ['PATH']}"
        one, key = at / "one", at / "key"
        one.write_bytes(OLD), key.write_bytes(KEY)
        self.held = subprocess.run(["openssl", "pkcs12", "-export", "-in", one, "-inkey", key, "-passout", "pass:it"], check=True, capture_output=True).stdout

    def key(self, fails="", opens="it", its=None):
        """Has package.sh look at who signs. What it says, and what it asked `security` for, in the order of both."""
        self.asked.write_text("")
        its = profile(DeveloperCertificates=[der(OLD)]) if its is None else its
        ran = subprocess.run([HERE / "package.sh", "key"], stdout=subprocess.PIPE, stderr=subprocess.STDOUT, env={
            "PATH": self.path, "TMPDIR": str(self.room), "ASKED": str(self.asked), "WHO": WHO, "KNOWN": known(OLD), "FAILS": fails, "GITHUB_ACTIONS": "true",
            "APPLE_CERTIFICATE": base64.b64encode(self.held).decode(), "APPLE_CERTIFICATE_PASSWORD": opens,
            "APPLE_PROVISIONING_PROFILE": base64.b64encode(its if isinstance(its, bytes) else sealed(its)).decode()})
        # Whatever became of it, nothing that was written is there any more.
        self.assertEqual(list(self.room.iterdir()), [], f"{fails or 'nothing'} failed")
        return ran.returncode, ran.stdout.decode(), self.asked.read_text().split()

    def unhidden(self, said):
        """Each line that says the name before it was hidden."""
        masks, lines = [], []
        for line in said.splitlines():
            if line.startswith("::add-mask::"):
                masks.append(line.removeprefix("::add-mask::").replace("%25", "%"))
            elif "Hara" in line and not any(mask in line for mask in masks):
                lines.append(line)
        return lines

    def test_it_says_who_signs_and_nobodys_name(self):
        status, said, asked = self.key()
        self.assertEqual(status, 0, said)
        self.assertIn(f"the app is signed by the certificate {known(OLD)}\n", said)
        self.assertIn("import", asked)
        self.assertEqual(self.unhidden(said), [])

    def test_whatever_fails_nothing_stays_and_nobody_is_named(self):
        _, _, asked = self.key()
        for fails in dict.fromkeys(asked):
            status, said, _ = self.key(fails=fails)
            self.assertEqual(self.unhidden(said), [], fails)
            self.assertEqual(status == 0, fails == "delete-keychain", f"{fails}: {said}")

    def test_what_is_not_known_to_be_hidden_is_shown_to_no_tool(self):
        for how in ({"opens": "another"}, {"its": b"no profile"}, {"its": {}}):
            status, said, asked = self.key(**how)
            self.assertEqual((status, asked), (1, []), said)
            self.assertIn("refused: ", said)
            self.assertEqual(self.unhidden(said), [])

    def test_a_profile_for_another_certificate_signs_nothing(self):
        status, said, _ = self.key(its=profile())
        self.assertEqual(status, 1)
        self.assertIn(f"is for the certificate {known(NEW)}, and the one that is stored is {known(OLD)}", said)


if __name__ == "__main__":
    unittest.main()

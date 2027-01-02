#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
"""What package.sh does with the certificate before it signs, and how it asks the
notary, on any machine: Apple's `security` is stood in for by one that says whose the
certificate is at every turn, and fails where it is told to, and its notary by one
that has the number 7 for whatever it is sent, and answers what it is told to."""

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


XCRUN = """#!/bin/sh
[ "$1" != stapler ] || { shift 3; echo "staples $*"; exit; }
echo "asks: $2 $3" >&2
echo "$2" >>"$ASKED"
nth=$(grep -cx "$2" "$ASKED")
case $2 in
  submit) [ "$ANSWERS" != refused ] || { echo "HTTP status code: 401" >&2; exit 69; }
    [ "$ANSWERS$nth" != hangs1 ] || exec /bin/sleep 98765
    echo '{"id": "7", "message": "Successfully uploaded file"}' ;;
  wait) [ "$ANSWERS$nth" != late1 ] && [ "$ANSWERS" != silent ] || { echo '{"id": "7", "message": "Timeout of 540.0 second(s) was reached"}'; exit 124; }
    case $ANSWERS in hangs | late) ANSWERS=Accepted ;; esac
    echo "{\\"id\\": \\"7\\", \\"status\\": \\"$ANSWERS\\"}" ;;
  log) echo '{"issues": "what was wrong"}' ;;
esac
"""


class Notary(unittest.TestCase):
    def asks(self, answers):
        """What the script's own `notarise` ends with, and says, in the order of both. What hangs has two seconds."""
        script = (HERE / "package.sh").read_text()
        begins, ends = script.index("notary() {\n"), script.index("\n}\n", script.index("notarise() {\n")) + 3
        does = f'set -euo pipefail\nretry={HERE.parents[3]}/scripts/ci/retry.sh work=. APPLE_API_KEY_ID=id APPLE_API_ISSUER=issuer\n' + \
            script[begins:ends].replace("RETRY_WITHIN=600", "RETRY_WITHIN=2") + 'notarise sent.zip shown/CYFR.app\necho "goes on"\n'
        with tempfile.TemporaryDirectory() as tools:
            # The gaps between the tries are not waited, and nothing comes over the network.
            quiet = '#!/bin/sh\n[ "$1" = /proc/net/dev ] || exec /bin/cat "$@"\n'
            for name, text in (("xcrun", XCRUN), ("sleep", "#!/bin/sh\n"), ("cat", quiet)):
                pathlib.Path(tools, name).write_text(text)
                pathlib.Path(tools, name).chmod(0o755)
            ran = subprocess.run(["bash", "-c", does], stdout=subprocess.PIPE, stderr=subprocess.STDOUT, timeout=60,
                                 env={"PATH": f"{tools}:{os.environ['PATH']}", "ASKED": f"{tools}/asked", "ANSWERS": answers, "RETRY_WITHIN": "2"})
        return ran.returncode, ran.stdout.decode().splitlines()

    def test_its_number_is_said_before_it_is_waited_for(self):
        status, said = self.asks("Accepted")
        self.assertEqual(status, 0, said)
        self.assertEqual(said, ["asks: submit sent.zip", "the notary has CYFR.app: 7", "asks: wait 7",
                                "the notary accepted CYFR.app: 7", "staples shown/CYFR.app", "goes on"])

    def test_one_that_hangs_or_is_late_is_asked_again(self):
        for answers, what in (("hangs", "submit sent.zip"), ("late", "wait 7")):
            status, said = self.asks(answers)
            self.assertEqual((status, said[-1], said.count(f"asks: {what}")), (0, "goes on", 2), said)
            self.assertIn("the notary accepted CYFR.app: 7", said)

    def test_one_that_is_silent_or_says_no_staples_nothing(self):
        silent = "the notary has not answered about CYFR.app, and may still: 7"
        for answers, says in (("silent", silent), ("In Progress", silent), ("Invalid", '{"issues": "what was wrong"}'), ("refused", "HTTP status code: 401")):
            status, said = self.asks(answers)
            self.assertNotEqual(status, 0, answers)
            self.assertIn(says, said)
            self.assertFalse([line for line in said if line.startswith(("staples", "goes on"))], answers)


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

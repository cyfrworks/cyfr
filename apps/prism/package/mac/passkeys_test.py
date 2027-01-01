#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
"""What passkeys.py takes for Apple's word, on any machine."""

import base64
import datetime
import json
import os
import pathlib
import plistlib
import re
import ssl
import subprocess
import sys
import tempfile
import unicodedata
import unittest
import urllib.parse
import xml.sax.saxutils

HERE = pathlib.Path(__file__).resolve().parent
APP = json.loads((HERE.parents[1] / "shell" / "tauri.conf.json").read_text())["identifier"]
NAME = f"ABCDE12345.{APP}"
DOMAINS = "com.apple.developer.associated-domains"
WANT = {
    "com.apple.application-identifier": NAME,
    "com.apple.developer.team-identifier": "ABCDE12345",
    DOMAINS: ["webcredentials:cyfr.run"],
}


NOW = datetime.datetime.now(datetime.timezone.utc).replace(tzinfo=None)
# Invented, with all that a tool writes otherwise than it is.
WHO = 'Zoë O\'Hara, "Søn" & 1/2%'


def made(days, who=WHO):
    """A certificate that ends in so many days, with its key beside it, as PEM.
    `openssl ca` makes it: in OpenSSL 3.0, which Ubuntu 24.04 has, nothing else can
    be told both dates."""
    with tempfile.TemporaryDirectory() as folder:
        conf, key, asks, one, index, serial = (pathlib.Path(folder, name) for name in ("conf", "key", "asks", "one", "index", "serial"))
        index.touch()
        serial.write_text(f"01{os.urandom(15).hex()}\n")
        said = re.sub(r"([\\\\\"'#$])", r"\\\1", who)
        conf.write_text(f"[req]\ndistinguished_name=of\nprompt=no\nutf8=yes\nstring_mask=utf8only\n[of]\nCN=Developer ID Application: {said} (ABCDE12345)\nOU=ABCDE12345\nO={said}\nC=US\n"
                        f"[ca]\ndefault_ca=it\n[it]\ndatabase={index}\nserial={serial}\nnew_certs_dir={folder}\ndefault_md=sha256\npolicy=any\nx509_extensions=has\n"
                        "[any]\ncommonName=supplied\n[has]\nbasicConstraints=critical,CA:TRUE\n")
        ends = (NOW + datetime.timedelta(days=days)).strftime("%Y%m%d%H%M%SZ")
        for does in (["req", "-new", "-newkey", "ec", "-pkeyopt", "ec_paramgen_curve:P-256", "-nodes", "-keyout", key, "-out", asks],
                     ["ca", "-batch", "-selfsign", "-preserveDN", "-notext", "-keyfile", key, "-in", asks, "-out", one,
                      "-startdate", "20200101000000Z", "-enddate", ends]):
            subprocess.run(["openssl", *does, "-config", conf], check=True, capture_output=True)
        return one.read_bytes(), key.read_bytes()


def der(one):
    return ssl.PEM_cert_to_DER_cert(one.decode())


def known(one):
    said = subprocess.run(["openssl", "x509", "-noout", "-fingerprint", "-sha1"], input=one, check=True, capture_output=True).stdout
    return said.decode().strip().partition("=")[2].replace(":", "")


(OLD, KEY), (NEW, _) = made(20), made(400)


def profile(given=(), **more):
    return {
        "TeamName": WHO,
        "ProvisionsAllDevices": True,
        "ExpirationDate": datetime.datetime(2040, 1, 1),
        "DeveloperCertificates": [der(NEW)],
        "Entitlements": {**WANT, DOMAINS: ["*"], **dict(given)},
        **more,
    }


def sealed(held):
    """It as Apple hands it out, in an envelope that somebody signed."""
    with tempfile.TemporaryDirectory() as folder:
        one, key = pathlib.Path(folder, "one"), pathlib.Path(folder, "key")
        one.write_bytes(OLD), key.write_bytes(KEY)
        return subprocess.run(["openssl", "smime", "-sign", "-nodetach", "-binary", "-outform", "DER", "-signer", one, "-inkey", key],
                              input=plistlib.dumps(held), check=True, capture_output=True).stdout


class Passkeys(unittest.TestCase):
    def setUp(self):
        scratch = tempfile.TemporaryDirectory()
        self.addCleanup(scratch.cleanup)
        self.at = pathlib.Path(scratch.name)

    def asks(self, what, *files, of=(), **env):
        paths = []
        for nth, held in enumerate(files):
            if isinstance(held, str):
                paths.append(held)
                continue
            path = self.at / str(nth)
            path.write_bytes(held if isinstance(held, bytes) else plistlib.dumps(held))
            paths.append(str(path))
        ran = subprocess.run([sys.executable, "-I", HERE / "passkeys.py", what, *paths, *of], capture_output=True,
                             env={"PATH": os.environ["PATH"], **env})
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

    def test_it_reads_as_apple_hands_it_out(self):
        status, said, why = self.asks("given", sealed(profile()))
        self.assertEqual((status, plistlib.loads(said)), (0, WANT), why)

    def test_the_app_is_signed_by_the_certificate_its_profile_is_for(self):
        for held, at_hand in ((NEW, [NEW]), (OLD + NEW, [OLD, NEW]), (NEW + OLD, [NEW, OLD])):
            status, said, why = self.asks("signer", profile(), held, of=map(known, at_hand))
            self.assertEqual((status, said.decode().strip()), (0, known(NEW)), why)

    def test_what_nobody_could_sign_is_refused(self):
        both = [der(OLD), der(NEW)]
        for why, (its, held, at_hand) in {
            f"is for the certificate {known(NEW)}, and the one that is stored is {known(OLD)}": (profile(), OLD, [OLD]),
            "that is stored is none": (profile(), b"", []),
            "for 2 certificates that are stored": (profile(DeveloperCertificates=both), OLD + NEW, [OLD, NEW]),
            "its key is not there": (profile(), NEW, []),
            "for the app ABCDE12345.com.cyfrworks.cyfr": (profile({"com.apple.application-identifier": "ABCDE12345.com.cyfrworks.cyfr"}), NEW, [NEW]),
        }.items():
            status, said, told = self.asks("signer", its, held, of=map(known, at_hand))
            self.assertEqual((status, said), (1, b""), why)
            self.assertIn(why, told)

    def test_what_ran_out_signs_nothing(self):
        over, _ = made(-1)
        status, _, told = self.asks("signer", profile(DeveloperCertificates=[der(over)]), over)
        self.assertEqual(status, 1)
        self.assertIn(f"the certificate that signs the app for macOS ran out on {NOW - datetime.timedelta(days=1):%Y-%m-%d}", told)

    def test_a_release_is_signed_by_nothing_that_soon_runs_out(self):
        soon = {"the certificate that signs the app for macOS": profile(DeveloperCertificates=[der(OLD)]),
                "the profile": profile(ExpirationDate=(NOW + datetime.timedelta(days=20)).replace(microsecond=0))}
        for what, its in soon.items():
            held = OLD if what != "the profile" else NEW
            for release in ("true", "false"):
                for asked in (lambda **env: self.asks("signer", its, held, of=[known(held)], **env),
                              lambda **env: self.asks("lasts", APPLE_PROVISIONING_PROFILE=base64.b64encode(sealed(its)).decode(), **env)):
                    status, _, told = asked(FOR_RELEASE=release)
                    self.assertEqual(status, int(release == "true"), told)
                    if release == "true":
                        self.assertIn(f"{what} runs out on {NOW + datetime.timedelta(days=20):%Y-%m-%d}, and a release is signed by nothing that has less than 30 days", told)
                        self.assertIn("At developer.apple.com", told)
        self.assertEqual(self.asks("lasts", FOR_RELEASE="true", APPLE_PROVISIONING_PROFILE=base64.b64encode(sealed(profile())).decode())[0], 0)

    def test_a_release_without_a_profile_is_refused(self):
        for stored in ({}, {"APPLE_PROVISIONING_PROFILE": ""}, {"APPLE_PROVISIONING_PROFILE": "%%%"}, {"APPLE_PROVISIONING_PROFILE": "bm90aGluZw=="}):
            status, _, told = self.asks("lasts", FOR_RELEASE="true", **stored)
            self.assertEqual((status, told), (1, "refused: APPLE_PROVISIONING_PROFILE is no profile in base64\n"))

    def hidden(self, *files):
        """A run's log as GitHub shows it, once these files were asked whose they are."""
        status, said, why = self.asks("hides", *files, GITHUB_ACTIONS="true")
        self.assertEqual((status, why), (0, ""))
        lines = said.decode().splitlines()
        self.assertTrue(lines and all(line.startswith("::add-mask::") for line in lines))
        masks = [line.removeprefix("::add-mask::").replace("%0D", "\r").replace("%0A", "\n").replace("%25", "%") for line in lines]

        def shown(text):
            for mask in sorted(masks, key=len, reverse=True):
                text = text.replace(mask, "***")
            return text

        return shown

    def test_a_runs_log_says_nothing_of_whose_they_are(self):
        by = ["openssl", "x509", "-noout", "-subject"]
        # What the tools themselves make of it, and each way that Apple's have.
        says = [subprocess.run([*by, *how], input=NEW, check=True, capture_output=True).stdout.decode() for how in (
            [], ["-nameopt", "RFC2253"], ["-nameopt", "oneline"], ["-nameopt", "oneline,utf8,-esc_msb"], ["-nameopt", "multiline"], ["-nameopt", "compat"])]
        says += [json.dumps({"name": WHO}), json.dumps({"name": WHO}, ensure_ascii=False), json.dumps({"at": WHO}).replace("/", "\\/")]
        says += [plistlib.dumps(profile(DeveloperCertificates=[])).decode(), f"Authority=Developer ID Application: {WHO} (ABCDE12345)", f"{WHO}: no identity found"]
        says += [urllib.parse.quote(f"/Users/it/{WHO}.app"), urllib.parse.quote_plus(WHO), urllib.parse.urlencode({"name": WHO}), WHO.encode().hex().upper()]
        says += [unicodedata.normalize("NFD", WHO), xml.sax.saxutils.quoteattr(WHO), WHO.encode("ascii", "xmlcharrefreplace").decode()]
        says += ["".join(c if c.isascii() else f"\\U{ord(c):04x}" for c in WHO.replace('"', '\\"'))]
        says += ["".join(c if c.isascii() else "".join(f"\\{byte:03o}" for byte in c.encode()) for c in WHO)]
        for files in ([NEW], [der(NEW)], [b"Bag Attributes\n    friendlyName: it\n" + OLD + b"between\n" + NEW], [sealed(profile())],
                      [plistlib.dumps(profile(DeveloperCertificates=[]), fmt=plistlib.FMT_BINARY)], [NEW, sealed(profile())]):
            shown = self.hidden(*files)
            # A certificate that is printed has it in base64, wherever in three bytes it begins.
            for before in range(3):
                held = base64.b64encode(b"." * before + der(NEW)).decode()
                # It stands there twice, as the certificate's name and as its maker's, and as its issuer's again.
                self.assertEqual(shown(held).count("***"), 4)
            for text in says:
                self.assertNotRegex(shown(text), r"Zo|Hara|S(ø|\\|%|&#)|1.{1,3}2", text)
        # Nobody else is hidden, nor the team or the app.
        text = "CYFR of ABCDE12345: Ada Lovelace, O'Hara & Co, S/2"
        self.assertEqual(shown(text), text)

    def test_anywhere_else_it_is_not_said(self):
        self.assertEqual(self.asks("hides", NEW), (0, b"", ""))

    def test_what_does_not_say_whose_it_is_ends_the_run(self):
        nobody = subprocess.run(["openssl", "req", "-x509", "-newkey", "ec", "-pkeyopt", "ec_paramgen_curve:P-256", "-nodes", "-keyout", os.devnull, "-subj", "/C=US"],
                                check=True, capture_output=True).stdout
        for held in (b"", b"no certificate", der(NEW)[:-9], OLD.replace(b"M", b"!"), nobody, plistlib.dumps({}), plistlib.dumps({"TeamName": ""}), sealed(profile())[:900]):
            for github in ("true", "false"):
                status, said, why = self.asks("hides", held, GITHUB_ACTIONS=github)
                self.assertEqual((status, said), (1, b""), held[:40])
                self.assertIn("does not say whose it is", why)
                self.assertNotIn("Hara", why)
        # Nor does one that is good hide the other that is not.
        self.assertEqual(self.asks("hides", NEW, b"", GITHUB_ACTIONS="true")[0], 1)

    def test_a_release_hides_the_name_before_it_says_anything(self):
        its = profile(DeveloperCertificates=[der(OLD)])
        status, said, told = self.asks("lasts", FOR_RELEASE="true", GITHUB_ACTIONS="true", APPLE_PROVISIONING_PROFILE=base64.b64encode(sealed(its)).decode())
        self.assertEqual(status, 1)
        self.assertIn(f"::add-mask::{WHO.replace('%', '%25')}\n".encode(), said)
        self.assertIn("runs out on", told)

    def test_no_refusal_says_whose_they_are(self):
        name = "Hara"
        for asked in (self.asks("signer", profile(), OLD, of=[known(OLD)]), self.asks("signer", profile(), OLD + NEW),
                      self.asks("has", {}, profile(), "ABCDE12345", der(NEW)), self.asks("has", WANT, profile(), "OTHER12345", der(NEW)),
                      self.asks("signer", profile(DeveloperCertificates=[der(OLD)]), OLD, of=[known(OLD)], FOR_RELEASE="true")):
            self.assertEqual(asked[0], 1)
            self.assertNotIn(name, asked[1].decode() + asked[2])

    def test_a_program_has_exactly_that(self):
        its = ["ABCDE12345"]
        self.assertEqual(self.asks("has", WANT, profile(), its[0], der(NEW))[0], 0)
        for has in ({**WANT, "com.apple.security.get-task-allow": True}, {**WANT, DOMAINS: ["*"]}, {}):
            self.assertIn("is given", self.asks("has", has, profile(), its[0], der(NEW))[2])

    def test_it_is_of_the_team_whose_the_app_is(self):
        status, _, why = self.asks("has", WANT, profile(), "OTHER12345", der(NEW))
        self.assertEqual(status, 1)
        self.assertIn("is of the team ABCDE12345, and not of OTHER12345", why)

    def test_it_is_for_the_certificate_that_signed_the_app(self):
        for its, by in ((profile(), OLD), (profile(DeveloperCertificates=[]), NEW)):
            status, _, why = self.asks("has", WANT, its, "ABCDE12345", der(by))
            self.assertEqual((status, why), (1, "refused: the profile is for another certificate than the one that signed the app\n"))

    def test_the_site_is_the_one_whose_accounts_the_app_is_of(self):
        shell = (HERE.parents[1] / "shell/src/shell.rs").read_text()
        directory = re.search(r'^const DIRECTORY: &str = "https://([^"]+)";$', shell, re.M)
        self.assertEqual(WANT[DOMAINS], [f"webcredentials:{directory[1]}"])


if __name__ == "__main__":
    unittest.main()

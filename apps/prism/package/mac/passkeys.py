#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
"""By what macOS gives the app the passkeys of the account pages' site, and by
which certificate the app is signed.

Apple's word for the passkeys is a provisioning profile: that an app of the
team's, called as this one is and signed by a certificate that the profile holds,
may say that it belongs to a site. Every app that is signed holds it. The site
names the app too (/.well-known/apple-app-site-association). An app that claims
what no profile allows is ended by macOS as it starts.

    passkeys.py given PROFILE          what an app with it is signed to have
    passkeys.py has GIVEN PROFILE TEAM CERT
                                       that GIVEN is that and nothing more, and
                                       the profile of the team TEAM, and for the
                                       certificate CERT, in DER
    passkeys.py signer PROFILE CERTS [FINGERPRINT ...]
                                       which of the certificates in CERTS whose
                                       key is at hand signs the app, by its
                                       fingerprint: the one that PROFILE holds
    passkeys.py lasts                  that the profile in the environment, and
                                       the certificate it holds, do not run out
    passkeys.py hides FILE ...         at GitHub, has the run's log say nothing of
                                       whose each certificate or profile is, in any
                                       form in which a tool writes a name. One that
                                       does not say whose it is, is refused

PROFILE is Apple's file, GIVEN a property list of what a program has, and CERTS
are certificates in PEM. In the environment the profile is
APPLE_PROVISIONING_PROFILE, in base64. Where FOR_RELEASE is `true` there, a
certificate or a profile that has less than 30 days is refused too: an app that
is out stays good, and what has to follow it in a hurry could not be signed.
Nothing here says whose a certificate is. Exit 0, 1 when it is not so, 64 on
usage.
"""

import base64
import datetime
import html
import json
import os
import pathlib
import plistlib
import re
import ssl
import struct
import subprocess
import sys
import unicodedata
import urllib.parse

CONF = pathlib.Path(__file__).resolve().parents[2] / "shell" / "tauri.conf.json"
SITE = "webcredentials:cyfr.run"
APP = "com.apple.application-identifier"
TEAM = "com.apple.developer.team-identifier"
DOMAINS = "com.apple.developer.associated-domains"
PEM = re.compile(rb"-----BEGIN CERTIFICATE-----.+?-----END CERTIFICATE-----", re.DOTALL)
# The least that is left of what a release is signed by.
DAYS = 30
RENEWS = """
At developer.apple.com, under Certificates, Identifiers & Profiles, make:
  1. a certificate of the kind Developer ID Application (G2 Sub-CA), if it is what runs out;
  2. a profile of the kind Developer ID for {app}, with that certificate.
Both go into the environment `signing` at GitHub, in base64: the certificate and its key, as one .p12,
are APPLE_CERTIFICATE, and APPLE_CERTIFICATE_PASSWORD opens it. The profile is APPLE_PROVISIONING_PROFILE.
"""


def refuse(why):
    sys.exit(f"refused: {why}")


def called():
    """What the app is called to every system."""
    return json.loads(CONF.read_text())["identifier"]


def openssl(*args, of=None):
    return subprocess.run(["openssl", *args], input=of, capture_output=True)


def listed(held):
    """The property list in `held`, in Apple's envelope or as it is."""
    if not held.startswith((b"<?xml", b"bplist")):
        opened = openssl("smime", "-verify", "-noverify", "-inform", "DER", of=held)
        if opened.returncode:
            raise ValueError("no envelope of Apple's")
        held = opened.stdout
    return plistlib.loads(held)


def read(path):
    try:
        return listed(pathlib.Path(path).read_bytes())
    except (OSError, plistlib.InvalidFileException, ValueError) as why:
        refuse(f"{path} does not read: {why}")


def stored():
    """The profile in the environment, whose name no log says from here on."""
    try:
        held = base64.b64decode(os.environ.get("APPLE_PROVISIONING_PROFILE", ""))
        profile = listed(held)
    except (plistlib.InvalidFileException, ValueError):
        refuse("APPLE_PROVISIONING_PROFILE is no profile in base64")
    hides(held)
    return profile


def certificates(held):
    """Each certificate in `held`, which has any number in PEM, whatever stands between them."""
    return [ssl.PEM_cert_to_DER_cert(one.decode()) for one in PEM.findall(held)]


def whose(held):
    """Every name that certificates or a profile say of who has them. The team's ID is none: it is public. Nor is what a profile is called, which whoever makes it chooses."""
    names = set()
    ones = certificates(held) or [held]
    for one in ones:
        said = openssl("x509", "-inform", "DER", "-noout", "-subject", "-nameopt", "sep_multiline,utf8,sname", of=one)
        if said.returncode:
            # Then it is a profile, or nothing that is known here.
            profile = listed(one)
            names |= {profile["TeamName"]}.union(*map(whose, profile.get("DeveloperCertificates", [])))
            continue
        for line in said.stdout.decode().splitlines():
            kind, _, name = line.strip().partition("=")
            if kind in ("CN", "O", "SN", "GN", "emailAddress"):
                # A certificate is called "Developer ID Application: NAME (TEAM)".
                names |= {name, re.sub(r"^[^:]*: | \([A-Z0-9]{10}\)$", "", name)}
    if not any(names):
        raise ValueError("it names nobody")
    return names - {""}


def sixteens(letter):
    """A letter's units of sixteen bits."""
    held = letter.encode("utf-16-be")
    return struct.unpack(f">{len(held) // 2}H", held)


def numbered(text):
    """The text in each way of writing its letters beyond ASCII as numbers: by their bytes, by their units of sixteen bits, and by their own number."""
    for how, units in (("\\{:02X}", str.encode), ("\\x{:02X}", str.encode), ("\\{:03o}", str.encode),
                       ("\\u{:04x}", sixteens), ("\\u{:04X}", sixteens), ("\\U{:04x}", sixteens),
                       ("&#{};", lambda c: [ord(c)]), ("&#x{:X};", lambda c: [ord(c)]), ("&#x{:x};", lambda c: [ord(c)])):
        yield "".join(c if c.isascii() else "".join(map(how.format, units(c))) for c in text)
    # As OpenSSL has a certificate's where nobody asks it for anything else.
    yield "".join(c if c.isascii() else ("\\{:02X}" if c < "\u0100" else "\\U{:04X}" if c < "\U00010000" else "\\W{:08X}").format(ord(c)) for c in text)


def forms(name):
    """A name in every form in which a tool writes it. Here alone it is said which there are."""
    for it in {name, unicodedata.normalize("NFC", name), unicodedata.normalize("NFD", name)}:
        # In a certificate's own notation, in quotation marks, and in XML.
        notated = re.sub(r'([,+"\\<>;=])', r"\\\1", it)
        quoted = it.replace("\\", "\\\\").replace('"', '\\"')
        marked = html.escape(it, quote=False)
        marked = [marked, *(marked.replace('"', "&quot;").replace("'", one) for one in ("'", "&apos;", "&#39;", "&#x27;"))]
        every = [it, notated, quoted, *marked]
        every += [one for text in every for one in numbered(text)]
        # In JSON a slash may have a mark before it, and in an address each of these is a number or is not.
        every += [one.replace("/", "\\/") for one in every]
        every += [urllib.parse.quote(it, safe=safe) for safe in ("", "/", "!'()*~", "!$&'()*+,;=:@/")] + [urllib.parse.quote_plus(it)]
        every += [it.encode().hex(), it.encode().hex().upper()]
        # In base64 it looks otherwise by where in three bytes it begins. What its neighbours change is left out.
        for before in range(3):
            held = base64.b64encode(bytes(before) + it.encode()).decode().rstrip("=")
            every.append(held[(before * 4 + 2) // 3:len(held) - (len(held) % 4 > 0)])
        yield from every


def hides(held):
    """Has the log of a run at GitHub say nothing of whose `held` is. Where that is not known, nothing else may speak: it ends here."""
    try:
        names = whose(held)
    except (ValueError, KeyError, plistlib.InvalidFileException):
        refuse("a certificate or a profile does not say whose it is, so nobody knows what this run must not say")
    if os.environ.get("GITHUB_ACTIONS") == "true":
        for form in sorted({form for name in names for form in forms(name)}):
            print("::add-mask::" + form.replace("%", "%25").replace("\r", "%0D").replace("\n", "%0A"), flush=True)


def fingerprint(certificate):
    """What Apple's tools call a certificate by."""
    said = openssl("x509", "-inform", "DER", "-noout", "-fingerprint", "-sha1", of=certificate).stdout.decode()
    return said.strip().partition("=")[2].replace(":", "")


def ends(certificate):
    said = openssl("x509", "-inform", "DER", "-noout", "-enddate", of=certificate).stdout.decode().strip()
    try:
        return datetime.datetime.strptime(said, "notAfter=%b %d %H:%M:%S %Y GMT")
    except ValueError:
        refuse(f"a certificate does not say when it ends: {said!r}")


def lasts(what, end, now):
    """Refuses what ran out, and for a release what soon does."""
    days = DAYS if os.environ.get("FOR_RELEASE") == "true" else 0
    if end <= now:
        refuse(f"{what} ran out on {end:%Y-%m-%d}{RENEWS.format(app=called())}")
    if end < now + datetime.timedelta(days=days):
        refuse(f"{what} runs out on {end:%Y-%m-%d}, and a release is signed by nothing that has less than {days} days{RENEWS.format(app=called())}")


def given(profile, now):
    """What an app with `profile` is signed to have: who it is, and the one site."""
    name = called()
    allows = profile.get("Entitlements", {})
    team, app, domains = allows.get(TEAM), allows.get(APP), allows.get(DOMAINS)
    if profile.get("ProvisionsAllDevices") is not True:
        refuse("the profile is for no app that is handed out by its developer")
    if not team or app != f"{team}.{name}":
        refuse(f"the profile is for the app {app}, and not for {name}")
    # Either every site is allowed, in one word or a list of that, or this one is.
    if not {"*", SITE} & set([domains] if isinstance(domains, str) else domains or []):
        refuse(f"the profile does not allow {SITE}")
    lasts("the profile", profile["ExpirationDate"], now)
    return {APP: app, TEAM: team, DOMAINS: [SITE]}


def signer(profile, held, at_hand, now):
    """The certificate that signs the app, of those whose key is at hand. By its name it is not known: a certificate and the one that follows it have the same."""
    given(profile, now)
    ours = {fingerprint(one): one for one in held}
    # One that ran out is at hand no more, and is what there is to say.
    usable = [one for one in ours if one in at_hand] or list(ours)
    named = profile.get("DeveloperCertificates", [])
    meant = [one for one in usable if ours[one] in named]
    if not meant:
        refuse(f"the profile is for the certificate {' or '.join(map(fingerprint, named)) or 'of nobody'}, and the one that is stored is "
               f"{' and '.join(usable) or 'none'}: both have to be of one making{RENEWS.format(app=called())}")
    if len(meant) != 1:
        refuse(f"the profile is for {len(meant)} certificates that are stored, and the app is signed by one: {', '.join(meant)}")
    lasts("the certificate that signs the app for macOS", ends(ours[meant[0]]), now)
    if meant[0] not in at_hand:
        refuse(f"this Mac signs nothing by the certificate {meant[0]}: its key is not there, or nobody it trusts has issued it")
    return meant[0]


def main(args):
    now = datetime.datetime.now(datetime.timezone.utc).replace(tzinfo=None)
    match args:
        case ["given", profile]:
            sys.stdout.buffer.write(plistlib.dumps(given(read(profile), now)))
        case ["has", has, profile, team, by]:
            has, profile = read(has), read(profile)
            want = given(profile, now)
            if pathlib.Path(by).read_bytes() not in profile.get("DeveloperCertificates", []):
                refuse("the profile is for another certificate than the one that signed the app")
            if want[TEAM] != team:
                refuse(f"the profile is of the team {want[TEAM]}, and not of {team}")
            if has != want:
                refuse(f"the app is given {has}, and not {want}")
        case ["signer", profile, held, *at_hand]:
            print(signer(read(profile), certificates(pathlib.Path(held).read_bytes()), at_hand, now))
        case ["lasts"]:
            profile = stored()
            given(profile, now)
            for one in profile.get("DeveloperCertificates", []):
                lasts("the certificate that signs the app for macOS", ends(one), now)
        case ["hides", *files] if files:
            for file in files:
                hides(pathlib.Path(file).read_bytes())
        case _:
            print(__doc__, file=sys.stderr)
            sys.exit(64)


if __name__ == "__main__":
    main(sys.argv[1:])

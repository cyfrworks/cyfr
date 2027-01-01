#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
"""By what macOS gives the app the passkeys of the account pages' site.

Apple's word for that is CYFR.provisionprofile, beside this file: that an app of
the team's, called as this one is, may say that it belongs to a site. It is no
secret, and every app that is handed out holds it. The site names the app too
(/.well-known/apple-app-site-association). An app that claims what no such file
allows is ended by macOS as it starts, so while there is none here the app is
signed without, and signs its person in by their browser.

    passkeys.py given PROFILE          what an app with it is signed to have
    passkeys.py signer PROFILE CERT    that it is for what CERT signed
    passkeys.py has GIVEN PROFILE TEAM that GIVEN is that and nothing more, and
                                       the profile of the team TEAM

PROFILE and GIVEN are property lists: of the file, as `security cms -D` reads it,
and of what a program has. CERT is a certificate in DER. Exit 0, 1 when it is not
so, 64 on usage.
"""

import datetime
import json
import pathlib
import plistlib
import sys

CONF = pathlib.Path(__file__).resolve().parents[2] / "shell" / "tauri.conf.json"
SITE = "webcredentials:cyfr.run"
APP = "com.apple.application-identifier"
TEAM = "com.apple.developer.team-identifier"
DOMAINS = "com.apple.developer.associated-domains"


def refuse(why):
    sys.exit(f"refused: {why}")


def read(path):
    try:
        return plistlib.loads(pathlib.Path(path).read_bytes())
    except (OSError, plistlib.InvalidFileException, ValueError) as why:
        refuse(f"{path} does not read: {why}")


def given(profile, now):
    """What an app with `profile` is signed to have: who it is, and the one site."""
    name = json.loads(CONF.read_text())["identifier"]
    allows = profile.get("Entitlements", {})
    team, app, domains = allows.get(TEAM), allows.get(APP), allows.get(DOMAINS)
    if profile.get("ProvisionsAllDevices") is not True:
        refuse("the profile is for no app that is handed out by its developer")
    if not team or app != f"{team}.{name}":
        refuse(f"the profile is for the app {app}, and not for {name}")
    # Either every site is allowed, in one word or a list of that, or this one is.
    if not {"*", SITE} & set([domains] if isinstance(domains, str) else domains or []):
        refuse(f"the profile does not allow {SITE}")
    if profile["ExpirationDate"] <= now:
        refuse(f"the profile ran out on {profile['ExpirationDate']:%Y-%m-%d}")
    return {APP: app, TEAM: team, DOMAINS: [SITE]}


def main(args):
    now = datetime.datetime.now(datetime.timezone.utc).replace(tzinfo=None)
    match args:
        case ["given", profile]:
            sys.stdout.buffer.write(plistlib.dumps(given(read(profile), now)))
        case ["signer", profile, certificate]:
            signer = pathlib.Path(certificate).read_bytes()
            if signer not in read(profile).get("DeveloperCertificates", []):
                refuse("the profile does not name the certificate that the app is signed by")
        case ["has", has, profile, team]:
            has, want = read(has), given(read(profile), now)
            if want[TEAM] != team:
                refuse(f"the profile is of the team {want[TEAM]}, and not of {team}")
            if has != want:
                refuse(f"the app is given {has}, and not {want}")
        case _:
            print(__doc__, file=sys.stderr)
            sys.exit(64)


if __name__ == "__main__":
    main(sys.argv[1:])

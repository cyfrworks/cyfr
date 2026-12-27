#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
#
# Writes a release's manifest, release.json, to stdout:
#   scripts/v2/release/manifest.sh SCAFFOLD VERSION CYFR ENTERPRISE LOCUS SCHEMA
#
# SCAFFOLD is the file scaffold.sh packed, CYFR, ENTERPRISE and LOCUS the
# digests of the release's three images, and SCHEMA the fingerprint both of
# CYFR's answer `cyfrd admin schema` with. The digests of Caddy and Tailscale
# are the packed stack's own. It has the four members a `cyfr` reads and no
# other (apps/codex/internal/release/manifest.go), and signs nothing.
#
# Exit 0, 1 when an argument is not what it is to be, 64 on usage.
set -euo pipefail

[ "$#" = 6 ] || { echo "usage: $0 SCAFFOLD VERSION CYFR ENTERPRISE LOCUS SCHEMA" >&2; exit 64; }
python3 -I - "$@" <<'PY'
import hashlib, json, re, sys, tarfile

scaffold, version, cyfr, enterprise, locus, schema = sys.argv[1:]
if not re.fullmatch("[0-9a-f]{64}", schema):
    sys.exit(f"{schema!r} is no schema's fingerprint")
with tarfile.open(scaffold) as packed:
    stack = packed.extractfile("docker-compose.yml").read().decode()


def pinned(image):
    found = re.findall(rf"(?m)^\s*image:.*[ /]{image}:[^@\s]*@(sha256:[0-9a-f]{{64}})$", stack)
    if len(found) != 1:
        sys.exit(f"the scaffold's stack names {image} by {len(found)} digests")
    return found[0]


images = {"cyfr": cyfr, "cyfr_enterprise": enterprise, "cyfr_locus": locus, "caddy": pinned("caddy"), "tailscale": pinned("tailscale")}
for name, digest in images.items():
    if not re.fullmatch("sha256:[0-9a-f]{64}", digest):
        sys.exit(f"{digest!r} is no digest of {name}")
packed = "sha256:" + hashlib.sha256(open(scaffold, "rb").read()).hexdigest()
json.dump({"version": version, "images": images, "scaffold": packed, "schema_fingerprint": schema}, sys.stdout, indent=2)
print()
PY

#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
#
# Packs what `cyfr up` lays down in CYFR's folder:
#   scripts/v2/release/scaffold.sh OUTPUT [VERSION CYFR_DIGEST LOCUS_DIGEST]
#
# It is deploy/v2's stack at the root of a folder of its own: its
# docker-compose.yml, its Caddyfile and its .env.example, the seccomp
# profiles beside them by the names the stack gives them there, Locus's own
# settings, wit/ and the licences.
#
# VERSION and the digests are a release's: every image of CYFR's is then named
# as ghcr.io/cyfrworks/cyfr:VERSION@CYFR_DIGEST, and Locus's the same way, so
# that a CYFR runs the images its release signed and no others. Without them
# CYFR's image is the one .env names, which it then has to (CYFRD_IMAGE), and
# Locus's the one it names or the latest. VERSION is a release
# version by tests/fixtures/release_manifest.json's rule, and a digest
# sha256: and 64 lowercase hexadecimal digits.
#
# Exit 0 once OUTPUT is written, 1 when the stack is not what this expects of
# it, 64 on usage. The repository's files are left as they are.
set -euo pipefail
# Byte by byte: another locale's ranges have letters outside ASCII.
export LC_ALL=C

usage() { echo "usage: $0 OUTPUT [VERSION CYFR_DIGEST LOCUS_DIGEST]" >&2; exit 64; }
release='^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)(-(0|[1-9][0-9]*|[0-9]*[A-Za-z-][0-9A-Za-z-]*)(\.(0|[1-9][0-9]*|[0-9]*[A-Za-z-][0-9A-Za-z-]*))*)?$'
version='' cyfr='' locus=''
case $# in
  1) ;;
  4)
    version=$2 cyfr=$3 locus=$4
    [[ $version =~ $release && $cyfr =~ ^sha256:[0-9a-f]{64}$ && $locus =~ ^sha256:[0-9a-f]{64}$ ]] || usage
    ;;
  *) usage ;;
esac
[ -n "$1" ] || usage
output=$(python3 -I -c 'import os, sys; print(os.path.realpath(sys.argv[1]))' "$1")
cd "$(dirname "${BASH_SOURCE[0]}")/../../.."

stage=$(mktemp -d "${TMPDIR:-/tmp}/${PROOF_RUN_PREFIX:-}cyfr-scaffold.XXXXXX")
trap 'rm -rf "$stage"' EXIT
cp LICENSE .env.locus.example deploy/v2/Caddyfile deploy/v2/.env.example "$stage/"
cp -r LICENSES wit "$stage/"
for profile in container keeper; do
  cp "apps/locus/keeper/seccomp/$profile.json" "$stage/$profile.seccomp.json"
done

# What the stack is told otherwise in a folder of its own, each said as often
# as it is there, so that a line that moved on is not left as it was.
python3 -I - deploy/v2/docker-compose.yml "$stage/docker-compose.yml" "$version" "$cyfr" "$locus" <<'PY'
import re, sys

source, target, version, cyfr, locus = sys.argv[1:]
text = open(source).read()


def swap(old, new, times):
    global text
    found = text.count(old)
    if found != times:
        sys.exit(f"{source} has {old!r} {found} times, not {times}")
    text = text.replace(old, new)


# The profiles are beside it.
swap("seccomp=../../apps/locus/keeper/seccomp/container.json", "seccomp=./container.seccomp.json", 1)
swap("seccomp=../../apps/locus/keeper/seccomp/keeper.json", "seccomp=./keeper.seccomp.json", 1)
# Docker names it after its folder, and Locus is part of every CYFR there.
swap("name: cyfr-v2\n\n", "", 1)
swap('    profiles: ["locus"]\n', "", 2)
# One computer has one, whose addresses nothing else changes.
swap("${CYFR_NET:-172.16.241}", "172.16.241", 10)
start = text.index("# Without `cyfr`, deploy/v2/prepare.sh")
text = text[:start].removesuffix("#\n") + text[text.index("\nx-program:", start) :]
swap(
    " CYFR_NET is the network both are\n# of, which a second stack on one machine has another of.\n",
    "\n",
    1,
)
if version:
    swap("${CYFRD_IMAGE:?names the image, which docker build -f Dockerfile.cyfrd makes}", f"ghcr.io/cyfrworks/cyfr:{version}@{cyfr}", 1)
    swap("${CYFR_LOCUS_IMAGE:-ghcr.io/cyfrworks/cyfr-locus:latest}", f"ghcr.io/cyfrworks/cyfr-locus:{version}@{locus}", 2)
    loose = [line for line in text.splitlines() if re.match(r"\s*image:", line) and not re.search(r"@sha256:[0-9a-f]{64}$", line)]
    if loose:
        sys.exit(f"{source} names images by no digest: {loose}")
left = [line for line in text.splitlines() if "../" in line or "deploy/v2" in line or "CYFR_NET" in line]
if left:
    sys.exit(f"{source} says of its checkout: {left}")
open(target, "w").write(text)
PY

# The same bytes of the same files, whoever packs them and when, and by Python,
# since the `tar` and `find` of macOS are told none of this.
python3 -I - "$stage" <<'PY' | gzip -n -9 >"$output"
import os, sys, tarfile
from datetime import datetime, timezone

stage = sys.argv[1]


def anyones(it):
    it.uid = it.gid = 0
    it.uname = it.gname = ""
    it.mode = 0o755 if it.isdir() or it.mode & 0o111 else 0o644
    it.mtime = int(datetime(2026, 1, 1, tzinfo=timezone.utc).timestamp())
    return it


with tarfile.open(fileobj=sys.stdout.buffer, mode="w|", format=tarfile.PAX_FORMAT) as archive:
    for item in sorted(os.listdir(stage)):
        archive.add(os.path.join(stage, item), item, filter=anyones)
PY
items=$(cd "$stage" && ls -A | wc -l)
echo "packed $((items)) items into $output"

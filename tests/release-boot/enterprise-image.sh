#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
#
# The two images a release has of one tree: a home's (Dockerfile), and a hosting
# machine's, made on it (scripts/release/enterprise.Dockerfile).
#
#   tests/release-boot/enterprise-image.sh [HOSTING_IMAGE HOME_IMAGE]
#
#   ordinary    labelled Apache-2.0 alone; it holds what a home's image is known
#               to hold and nothing more (test_seams.py), and runs `cyfrd` as
#               the home's user.
#   enterprise  labelled `Apache-2.0 AND FSL-1.1-Apache-2.0`, and runs
#               `cyfr-hostd` as root, which says which cyfr-hostd it is: of
#               this tree's release where the image is made here.
#   whole       every file of the ordinary image is in it as it was, and exactly
#               these beside them: cyfr-hostd, FAIR_SOURCE.md, and what the
#               machine's Locus is started by, each but the program the
#               checkout's. So
#               are LICENSE and both licence texts. cyfr-hostd says that it is
#               made of the hosting module, and no file of the ordinary image
#               does.
#   start       cyfr-hostd, started from the image with the programs, the screen
#               and the seed it has, makes a home, which its first person sets
#               up and calls, and ends well (tests/multi-home-smoke/hosted.sh).
#
# Named no image, it takes the home's from RELEASE_BOOT_IMAGE and makes the
# hosting machine's on it here, as a release does (scripts/release/rehearse.sh),
# under a name of this run's own, which it removes again.
# RELEASE_BOOT_HOSTING_IMAGE is another name to make it under, where a run that
# passes leaves it, for what is to be read of that image after. An image it is
# given is left where it is, and none is pulled.
#
# It needs Docker Engine 28 or later on a cgroup v2 host, Node and Python, and
# takes about a quarter of a minute. RELEASE_BOOT_READY_TIMEOUT bounds the
# seconds the daemon has to serve (180).
set -euo pipefail

# The name this run makes the hosting machine's image under, where it makes
# one, and that image once it has begun to: nothing else is this run's to
# remove.
MAKES="" MADE=""
if [ "$#" -eq 0 ] && [ -n "${RELEASE_BOOT_IMAGE:-}" ]; then
  MAKES="${RELEASE_BOOT_HOSTING_IMAGE:-${PROOF_RUN_PREFIX:-}cyfr-hosting-image-$$:made}"
  set -- "$MAKES" "$RELEASE_BOOT_IMAGE"
fi
if [ "$#" -ne 2 ] || [ -z "$1" ] || [ -z "$2" ]; then
  echo "usage: $0 [HOSTING_IMAGE HOME_IMAGE], or none and RELEASE_BOOT_IMAGE" >&2
  exit 64
fi
HOSTING="$1"
OF_A_HOME="$2"

WORK="$(mktemp -d "${TMPDIR:-/tmp}/${PROOF_RUN_PREFIX:-}cyfr-hosting-image-XXXXXX")"
# shellcheck source=release.sh
source "$(cd "$(dirname "$0")" && pwd)/release.sh"
HOSTED_IMAGE="$HOSTING"
# shellcheck source=../multi-home-smoke/hosted.sh
source "$ROOT/tests/multi-home-smoke/hosted.sh"
cd "$ROOT"

READ="${PROOF_RUN_PREFIX:-}hosting-image-$$-read"
BEGAN=$SECONDS
ok() { printf 'ok %3ss  %s\n' "$((SECONDS - BEGAN))" "$*"; }
cleanup() {
  local code=$?
  [ "$code" -eq 0 ] || hosted_said
  hosted_clear || [ "$code" -ne 0 ] || code=1
  docker rm --force "$READ" >/dev/null 2>&1 || true
  [ "$code" -ne 0 ] || [ -z "${RELEASE_BOOT_HOSTING_IMAGE:-}" ] || MADE=""
  if [ -n "$MADE" ] && docker image inspect "$MADE" >/dev/null 2>&1 && ! docker image rm "$MADE" >/dev/null; then
    echo "the hosting machine's image this run made, $MADE, could not be removed" >&2
    [ "$code" -ne 0 ] || code=1
  fi
  rm -rf "${WORK:?}"
  exit "$code"
}
trap cleanup EXIT

step "the hosting stack requires the release's Locus image"
bash tests/release-boot/enterprise-compose.sh

# is_as IMAGE FORMAT WANTED: fails unless what the image says of itself is that.
is_as() {
  local said
  said="$(docker image inspect --format "$2" "$1")"
  [ "$said" = "$3" ] || fail "$1 has '$said' for $2, not '$3'"
}
# read_out IMAGE NAME: all its files, as $WORK/NAME.tar, without starting it.
read_out() {
  docker create --name "$READ" "$1" >/dev/null
  docker export --output "$WORK/$2.tar" "$READ"
  docker rm "$READ" >/dev/null
}
LICENCES='{{index .Config.Labels "org.opencontainers.image.licenses"}}'
RUNS='{{json .Config.Entrypoint}} {{.Config.User}}'
docker image inspect "$OF_A_HOME" >/dev/null 2>&1 || fail "no local image $OF_A_HOME"
if [ -n "$MAKES" ]; then
  ! docker image inspect "$MAKES" >/dev/null 2>&1 || fail "there is an image $MAKES already, which this run did not make"
  MADE="$MAKES"
  step "the hosting machine's image, made on $OF_A_HOME as a release makes it"
  docker buildx build --builder default --quiet --load --tag "$MADE" --build-arg "CYFR=$OF_A_HOME" \
    --build-arg "VERSION=$(scripts/release/version.sh)" \
    --build-context hosting=enterprise --file scripts/release/enterprise.Dockerfile . >/dev/null ||
    fail "the hosting machine's image was not made on $OF_A_HOME"
fi
docker image inspect "$HOSTING" >/dev/null 2>&1 || fail "no local image $HOSTING"

step "the home's image ($OF_A_HOME)"
is_as "$OF_A_HOME" "$LICENCES" Apache-2.0
is_as "$OF_A_HOME" "$RUNS" '["/usr/local/bin/cyfrd"] 10001:10001'
python3 -I tests/release-boot/test_seams.py --image "$OF_A_HOME" || fail "$OF_A_HOME holds what no home's image has"
ok "it is Apache-2.0 alone, runs cyfrd, and holds what a home's image has and nothing more"

step "the hosting machine's image ($HOSTING)"
is_as "$HOSTING" "$LICENCES" 'Apache-2.0 AND FSL-1.1-Apache-2.0'
is_as "$HOSTING" "$RUNS" '["/usr/local/bin/cyfr-hostd"] 0:0'
# Made here it is of this tree's release, and says so.
which="$(docker run --rm --name "$READ" --network none "$HOSTING" version)" || fail "cyfr-hostd does not say which it is"
[[ $which == "cyfr-hostd "* ]] && { [ -z "$MADE" ] || [[ $which == "cyfr-hostd $(scripts/release/version.sh) ("* ]]; } ||
  fail "cyfr-hostd says it is '$which'"
read_out "$OF_A_HOME" ordinary
read_out "$HOSTING" enterprise
python3 -I - "$ROOT" "$WORK/ordinary.tar" "$WORK/enterprise.tar" <<'PY' || fail "the hosting machine's image is not the home's and what hosting adds"
import pathlib, sys, tarfile

root, ordinary, enterprise = pathlib.Path(sys.argv[1]), *sys.argv[2:]
# What a Go program says it is built of.
MODULE = b"github.com/cyfrworks/cyfr/enterprise"
HOSTD = "usr/local/bin/cyfr-hostd"
# What hosting adds of the checkout's, and where that has it.
ADDED = {
    "usr/share/doc/cyfr/FAIR_SOURCE.md": "FAIR_SOURCE.md",
    "usr/local/share/cyfr/locus/docker-compose.yml": "docker-compose.yml",
    "usr/local/share/cyfr/locus/locus.compose.yml": "enterprise/locus.compose.yml",
    "usr/local/share/cyfr/locus/apps/locus/keeper/seccomp/container.json": "apps/locus/keeper/seccomp/container.json",
    "usr/local/share/cyfr/locus/apps/locus/keeper/seccomp/keeper.json": "apps/locus/keeper/seccomp/keeper.json",
    "usr/local/share/cyfr/locus/apparmor-profile": "apps/codex/internal/apparmor/name",
}
NOTICES = {f"usr/share/doc/cyfr/{name.rsplit('/')[-1]}": name
           for name in ("LICENSE", "LICENSES/Apache-2.0.txt", "LICENSES/FSL-1.1-Apache-2.0.txt")}


def held(archive):
    with tarfile.open(archive) as tar:
        return {it.name: (it.type, it.mode, it.uid, it.gid, it.linkname, tar.extractfile(it).read() if it.isreg() else b"")
                for it in tar if not it.isdir()}


home, hosting = held(ordinary), held(enterprise)
beside, wanted = hosting.keys() - home.keys(), {HOSTD, *ADDED}
found = [f"it lacks the home's {name}" for name in sorted(home.keys() - hosting.keys())]
found += [f"its {name} is not the home's" for name in sorted(home.keys() & hosting.keys()) if home[name] != hosting[name]]
found += [f"it has {name} beside a home's" for name in sorted(beside - wanted)]
found += [f"it has no {name}" for name in sorted(wanted - beside)]
found += [f"its {name} is not the checkout's {source}" for name, source in (ADDED | NOTICES).items()
          if name in hosting and hosting[name][-1] != (root / source).read_bytes()]
found += [f"it has no {name}" for name in NOTICES if name not in hosting]
if HOSTD in hosting and MODULE not in hosting[HOSTD][-1]:
    found.append(f"its {HOSTD} does not say that it is made of the hosting module, so nothing is told of a home's files")
found += [f"the home's {name} is made of the hosting module" for name, file in sorted(home.items()) if MODULE in file[-1]]
for why in found:
    print(f"::error::{why}", file=sys.stderr)
print(f"the home's {len(home)} files, and {', '.join(sorted(beside))}")
sys.exit(1 if found else 0)
PY
ok "it is the home's image, file for file, and cyfr-hostd beside it, under both licences"

step "cyfr-hostd, started from the image"
hosted_start
hosted_home "$WORK/alpha" alpha.test
token="$(field "$(server_fixture "$WORK/alpha" sets-up alice)" token)" || fail "nobody set https://alpha.test up"
LOG_SECRETS+=("$token")
[ "$(hosted_call "$WORK/alpha" "$token")" = 200 ] || fail "https://alpha.test does not answer its person"
hosted_stop
ok "it makes a home, which opens as it is asked for and lets its person in, and it ends well"

step "the hosting machine's image runs homes of the home's image, which holds nothing of it"

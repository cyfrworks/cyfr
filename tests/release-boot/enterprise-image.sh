#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
#
# The two images the Dockerfile builds from one tree, read out of the built
# images (the image-build action's `enterprise` and `app` images), in order:
#
#   ordinary    the app image, built with the default context, labelled
#               Apache-2.0 alone; its /app holds the release, the seed, the
#               entrypoint and the notices it holds on main and nothing more;
#               its release holds nothing of the hosting application
#               (release.sh `release_zone_free`: no `enterprise-*` library,
#               no `enterprise` in its boot configuration or bin/, no asset
#               of it), and its bin/cyfr is the cyfr release's own script.
#
#   enterprise  the enterprise image, built with the hosting application as
#               its build context `enterprise` and CYFR_RELEASE=
#               cyfr_enterprise, labelled `Apache-2.0 AND FSL-1.1-Apache-2.0`;
#               its /app holds the same names; its bin/cyfr is a link to the
#               release's own bin/cyfr_enterprise, and LICENSE, FAIR_SOURCE.md
#               and LICENSES/ (both licence texts) are the checkout's.
#
#   whole       the enterprise image's libraries are the ordinary image's
#               and exactly enterprise-<version>, which the ordinary image's
#               lack; the applications its release file boots are the
#               ordinary release's and exactly `enterprise`. The word
#               search for "enterprise" stays only where no list can be
#               read: the text of bin/ and releases/ (scripts, sys.config,
#               vm.args) and the core's assets.
#
#   eval        `/app/bin/cyfr eval` in the enterprise image runs the
#               cyfr_enterprise release: Enterprise.Hosting.Operator, the
#               operator's entry, loads and its five applications are the
#               release's.
#
#   start       the enterprise image started as a hosting machine starts it,
#               naming no CYFR (CYFR_BROWSER and a key base alone): healthy by
#               its own HEALTHCHECK, its loopback listener answering
#               /api/health/ready 200 `{"status": "ready", "checks": {}}` with
#               no CYFR open; then `/app/bin/cyfr rpc` into it answers
#               `Enterprise.Hosting.Index.ready?()` true, from the
#               cyfr_enterprise release, and prints no warning of the
#               runtime's own (`=ESOCK`).
#
# Usage:  tests/release-boot/enterprise-image.sh ENTERPRISE_IMAGE ORDINARY_IMAGE
#
# Both images are local (no pull). The container is the script's own and is
# removed however it ends; on a failure its log's last lines are printed.
# The key base reaches docker through its environment, never its arguments.
# RELEASE_BOOT_READY_TIMEOUT bounds the seconds the start has to turn
# healthy (180).
#
# With RELEASE_BOOT_STACK=v2 the ordinary image is a home's (Dockerfile.cyfrd)
# and the enterprise image a hosting machine's, made on it
# (scripts/v2/release/enterprise.Dockerfile), and the cases are:
#
#   ordinary    labelled Apache-2.0 alone; it holds what a home's image is known
#               to hold and nothing more (test_seams.py), and runs `cyfrd` as
#               the home's user.
#   enterprise  labelled `Apache-2.0 AND FSL-1.1-Apache-2.0`, and runs
#               `cyfr-hostd` as root, which says which cyfr-hostd it is: of
#               this tree's release where the image is made here.
#   whole       every file of the ordinary image is in it as it was, and exactly
#               these beside them: cyfr-hostd, FAIR_SOURCE.md, and what a home's
#               Locus is confined with, each but the program the checkout's. So
#               are LICENSE and both licence texts. cyfr-hostd says that it is
#               made of the hosting module, and no file of the ordinary image
#               does.
#   start       cyfr-hostd, started from the image with the programs, the screen
#               and the seed it has, makes a home, which its first person sets
#               up and calls, and ends well (tests/multi-home-smoke/hosted.sh).
#
# Named no image, that side takes the home's from RELEASE_BOOT_IMAGE and makes
# the hosting machine's on it here, as a release does
# (scripts/v2/release/rehearse.sh), under a name of this run's own, which it
# removes again. RELEASE_BOOT_HOSTING_IMAGE is another name to make it under,
# where a run that passes leaves it, for what is to be read of that image after.
# An image it is given is left where it is.
#
# That side needs Docker Engine 28 or later on a cgroup v2 host, Node and
# Python, and takes about a quarter of a minute.
set -euo pipefail

# The name this run makes the hosting machine's image under, where it makes
# one, and that image once it has begun to: nothing else is this run's to
# remove.
MAKES="" MADE=""
if [ "${RELEASE_BOOT_STACK:-v1}" = v2 ] && [ "$#" -eq 0 ] && [ -n "${RELEASE_BOOT_IMAGE:-}" ]; then
  MAKES="${RELEASE_BOOT_HOSTING_IMAGE:-${PROOF_RUN_PREFIX:-}cyfr-hosting-image-$$:made}"
  set -- "$MAKES" "$RELEASE_BOOT_IMAGE"
fi
if [ "$#" -ne 2 ] || [ -z "$1" ] || [ -z "$2" ]; then
  echo "usage: $0 ENTERPRISE_IMAGE ORDINARY_IMAGE" >&2
  exit 64
fi
ENTERPRISE="$1"
ORDINARY="$2"

if [ "${RELEASE_BOOT_STACK:-v1}" = v2 ]; then
  WORK="$(mktemp -d "${TMPDIR:-/tmp}/${PROOF_RUN_PREFIX:-}cyfr-hosting-image-XXXXXX")"
  # shellcheck source=release.sh
  source "$(cd "$(dirname "$0")" && pwd)/release.sh"
  HOSTED_IMAGE="$ENTERPRISE"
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
  docker image inspect "$ORDINARY" >/dev/null 2>&1 || fail "no local image $ORDINARY"
  if [ -n "$MAKES" ]; then
    ! docker image inspect "$MAKES" >/dev/null 2>&1 || fail "there is an image $MAKES already, which this run did not make"
    MADE="$MAKES"
    step "the hosting machine's image, made on $ORDINARY as a release makes it"
    docker buildx build --builder default --quiet --load --tag "$MADE" --build-arg "CYFR=$ORDINARY" \
      --build-arg "VERSION=$(scripts/v2/release/version.sh)" \
      --build-context hosting=enterprise --file scripts/v2/release/enterprise.Dockerfile . >/dev/null ||
      fail "the hosting machine's image was not made on $ORDINARY"
  fi
  docker image inspect "$ENTERPRISE" >/dev/null 2>&1 || fail "no local image $ENTERPRISE"

  step "the home's image ($ORDINARY)"
  is_as "$ORDINARY" "$LICENCES" Apache-2.0
  is_as "$ORDINARY" "$RUNS" '["/usr/local/bin/cyfrd"] 10001:10001'
  python3 -I tests/release-boot/test_seams.py --image "$ORDINARY" || fail "$ORDINARY holds what no home's image has"
  ok "it is Apache-2.0 alone, runs cyfrd, and holds what a home's image has and nothing more"

  step "the hosting machine's image ($ENTERPRISE)"
  is_as "$ENTERPRISE" "$LICENCES" 'Apache-2.0 AND FSL-1.1-Apache-2.0'
  is_as "$ENTERPRISE" "$RUNS" '["/usr/local/bin/cyfr-hostd"] 0:0'
  # Made here it is of this tree's release, and says so.
  which="$(docker run --rm --name "$READ" --network none "$ENTERPRISE" version)" || fail "cyfr-hostd does not say which it is"
  [[ $which == "cyfr-hostd "* ]] && { [ -z "$MADE" ] || [[ $which == "cyfr-hostd $(scripts/v2/release/version.sh) ("* ]]; } ||
    fail "cyfr-hostd says it is '$which'"
  read_out "$ORDINARY" ordinary
  read_out "$ENTERPRISE" enterprise
  python3 -I - "$ROOT" "$WORK/ordinary.tar" "$WORK/enterprise.tar" <<'PY' || fail "the hosting machine's image is not the home's and what hosting adds"
import pathlib, sys, tarfile

root, ordinary, enterprise = pathlib.Path(sys.argv[1]), *sys.argv[2:]
# What a Go program says it is built of.
MODULE = b"github.com/cyfrworks/cyfr/enterprise"
HOSTD = "usr/local/bin/cyfr-hostd"
# What hosting adds of the checkout's, and where that has it.
ADDED = {
    "usr/share/doc/cyfr/FAIR_SOURCE.md": "FAIR_SOURCE.md",
    "usr/local/share/cyfr/locus/guard.json": "apps/locus/keeper/seccomp/container.json",
    "usr/local/share/cyfr/locus/keeper.json": "apps/locus/keeper/seccomp/keeper.json",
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
  exit 0
fi

WORK="$(mktemp -d "${TMPDIR:-/tmp}/${PROOF_RUN_PREFIX:-}cyfr-enterprise-image-XXXXXX")"
# shellcheck source=release.sh
source "$(cd "$(dirname "$0")" && pwd)/release.sh"
cd "$ROOT"

KEY="org.opencontainers.image.licenses"
BOTH="Apache-2.0 AND FSL-1.1-Apache-2.0"
# What /app holds in both images, an erts-<version> named erts.
APP_NAMES="FAIR_SOURCE.md LICENSE LICENSES aqua-defaults bin data docker-entrypoint.sh erts lib releases seed"
# The umbrella's applications the enterprise release carries.
PRODUCT="arca cyfr enterprise prima sanctum"
NAME="${PROOF_RUN_PREFIX:-}enterprise-image-$$"
STARTED=""

cleanup() {
  local code=$?
  if [ "$code" -ne 0 ] && [ -n "$STARTED" ]; then
    echo "----- the last 80 lines of the enterprise container's log -----" >&2
    docker logs --tail 80 "$NAME" >&2 2>&1 || true
  fi
  docker rm -f "$NAME" "$NAME-read" >/dev/null 2>&1 || true
  rm -rf "$WORK"
  exit "$code"
}
trap cleanup EXIT

for image in "$ENTERPRISE" "$ORDINARY"; do
  docker image inspect "$image" >/dev/null 2>&1 || fail "no local image $image"
done

# The image `$1`'s licence label.
label_of() {
  docker image inspect --format "{{ index .Config.Labels \"$KEY\" }}" "$1"
}

# The image `$1`'s /app, copied out to `$2` without starting it.
read_out() {
  docker create --name "$NAME-read" "$1" >/dev/null
  docker cp "$NAME-read:/app" "$2"
  docker rm -f "$NAME-read" >/dev/null
}

# The names /app at `$1` holds, sorted, an erts-<version> named erts.
app_names() {
  (cd "$1" && for entry in *; do case "$entry" in erts-*) echo erts ;; *) echo "$entry" ;; esac; done) |
    LC_ALL=C sort | paste -sd ' ' -
}

# ---------------------------------------------------------------------------
# The ordinary image
# ---------------------------------------------------------------------------

step "the ordinary image ($ORDINARY) is labelled Apache-2.0 alone"
[ "$(label_of "$ORDINARY")" = Apache-2.0 ] || fail "the ordinary image's $KEY is '$(label_of "$ORDINARY")', not Apache-2.0"
echo "$KEY=$(label_of "$ORDINARY")"

step "its /app holds what it holds on main, and its release nothing of the hosting application"
read_out "$ORDINARY" "$WORK/ordinary"
[ "$(app_names "$WORK/ordinary")" = "$APP_NAMES" ] ||
  fail "the ordinary image's /app holds '$(app_names "$WORK/ordinary")', not '$APP_NAMES'"
release_zone_free "$WORK/ordinary"
[ -f "$WORK/ordinary/bin/cyfr" ] && [ ! -L "$WORK/ordinary/bin/cyfr" ] && [ ! -e "$WORK/ordinary/bin/cyfr_enterprise" ] ||
  fail "the ordinary image's bin/cyfr is not the cyfr release's own script, or bin/ holds cyfr_enterprise"
echo "/app: $APP_NAMES; no enterprise library, boot configuration or asset"

# ---------------------------------------------------------------------------
# The enterprise image
# ---------------------------------------------------------------------------

step "the enterprise image ($ENTERPRISE) is labelled with both licences"
[ "$(label_of "$ENTERPRISE")" = "$BOTH" ] || fail "the enterprise image's $KEY is '$(label_of "$ENTERPRISE")', not '$BOTH'"
echo "$KEY=$(label_of "$ENTERPRISE")"

step "its bin/cyfr is the cyfr_enterprise release's, which it carries with both licences' notices"
read_out "$ENTERPRISE" "$WORK/enterprise"
[ "$(app_names "$WORK/enterprise")" = "$APP_NAMES" ] ||
  fail "the enterprise image's /app holds '$(app_names "$WORK/enterprise")', not '$APP_NAMES'"
[ -L "$WORK/enterprise/bin/cyfr" ] && [ "$(readlink "$WORK/enterprise/bin/cyfr")" = cyfr_enterprise ] &&
  [ -f "$WORK/enterprise/bin/cyfr_enterprise" ] ||
  fail "the enterprise image's bin/cyfr is not a link to the release's own bin/cyfr_enterprise"
for file in LICENSE FAIR_SOURCE.md; do
  cmp -s "$ROOT/$file" "$WORK/enterprise/$file" || fail "the enterprise image's $file is not the checkout's"
done
diff -r "$ROOT/LICENSES" "$WORK/enterprise/LICENSES" >/dev/null || fail "the enterprise image's LICENSES/ is not the checkout's"
[ -f "$WORK/enterprise/LICENSES/FSL-1.1-Apache-2.0.txt" ] && [ -f "$WORK/enterprise/LICENSES/Apache-2.0.txt" ] ||
  fail "the enterprise image's LICENSES/ does not hold both licence texts"
echo "bin/cyfr -> $(readlink "$WORK/enterprise/bin/cyfr"); LICENSE, FAIR_SOURCE.md and LICENSES/ ($(cd "$WORK/enterprise/LICENSES" && echo *)) are the checkout's"

step "its libraries and its boot configuration's applications are the ordinary image's and the hosting application's, whole"
# The two sets, compared whole: the enterprise image's libraries are the
# ordinary image's and exactly one more, enterprise-<version>, which the
# ordinary image's do not hold; the applications its release file (.rel)
# boots are the ordinary release's and exactly `enterprise`.
python3 -I - "$WORK/ordinary" "$WORK/enterprise" <<'PY' || fail "the two images' libraries or boot applications differ by other than the hosting application"
import glob, os, re, sys
ordinary, enterprise = sys.argv[1:]

def libraries(app):
    return set(os.listdir(os.path.join(app, "lib")))

def booted(app):
    rels = glob.glob(os.path.join(app, "releases", "*", "*.rel"))
    if len(rels) != 1:
        sys.exit(f"{app}: {len(rels)} release files, not one")
    text = open(rels[0]).read()
    return set(re.findall(r'\{\s*(\w+)\s*,\s*"', text[text.index("["):]))

ord_libs, ent_libs = libraries(ordinary), libraries(enterprise)
extra, missing = ent_libs - ord_libs, ord_libs - ent_libs
print(f"libraries: the enterprise image's are the ordinary image's {len(ord_libs)} and {sorted(extra)}; it lacks {sorted(missing)}")
ok = not missing and len(extra) == 1 and re.fullmatch(r"enterprise-\d[\w.+-]*", next(iter(extra), ""))
ok = ok and not any(name.startswith("enterprise-") for name in ord_libs)
ord_apps, ent_apps = booted(ordinary), booted(enterprise)
print(f"boot applications: the enterprise release's are the ordinary release's {len(ord_apps)} and {sorted(ent_apps - ord_apps)}; it lacks {sorted(ord_apps - ent_apps)}")
ok = ok and "cyfr" in ord_apps and ent_apps == ord_apps | {"enterprise"} and "enterprise" not in ord_apps
sys.exit(0 if ok else 1)
PY

step "/app/bin/cyfr eval runs the cyfr_enterprise release"
eval_probe='apps = for app <- ~w(prima arca sanctum cyfr enterprise)a, Application.load(app) in [:ok, {:error, {:already_loaded, app}}], do: Atom.to_string(app)
IO.puts("PROBE=" <> Jason.encode!(%{release: System.get_env("RELEASE_NAME"), loaded: Code.ensure_loaded?(Enterprise.Hosting.Operator), apps: Enum.sort(apps)}))'
answer="$(CYFR_SECRET_KEY_BASE="$(od -An -N48 -tx1 /dev/urandom | tr -d ' \n')" \
  timeout -k 5 120 docker run --rm -e CYFR_BROWSER=none -e CYFR_SECRET_KEY_BASE "$ENTERPRISE" \
  /app/bin/cyfr eval "$eval_probe" | sed -n 's/^PROBE=//p' | tail -1)" || answer=""
[ -n "$answer" ] || fail "/app/bin/cyfr eval answered nothing"
[ "$(field "$answer" release)" = cyfr_enterprise ] && [ "$(field "$answer" loaded)" = true ] &&
  [ "$(field "$answer" apps | python3 -I -c 'import json, sys; print(" ".join(json.load(sys.stdin)))')" = "$PRODUCT" ] ||
  fail "/app/bin/cyfr eval answered $answer, not the cyfr_enterprise release with Enterprise.Hosting.Operator and $PRODUCT"
echo "eval: $answer"

step "started naming no CYFR, the enterprise image turns healthy with no CYFR open"
CYFR_SECRET_KEY_BASE="$(od -An -N48 -tx1 /dev/urandom | tr -d ' \n')" \
  docker run --detach --name "$NAME" -e CYFR_BROWSER=none -e CYFR_SECRET_KEY_BASE "$ENTERPRISE" >/dev/null
STARTED=1
health="" closes=$((SECONDS + READY_TIMEOUT))
while [ "$SECONDS" -lt "$closes" ]; do
  read -r state health <<<"$(docker inspect --format '{{.State.Status}} {{.State.Health.Status}}' "$NAME")"
  [ "$state" = running ] || fail "the enterprise container stopped ($state) before it was healthy"
  [ "$health" = healthy ] && break
  sleep 2
done
[ "$health" = healthy ] || fail "the enterprise container is ${health:-without health} after ${READY_TIMEOUT}s"
ready="$(docker exec "$NAME" curl -fsS -m 10 "http://127.0.0.1:4000/api/health/ready")" ||
  fail "the enterprise container's loopback listener did not answer /api/health/ready with 200"
python3 -I -c '
import json, sys
sys.exit(0 if json.loads(sys.argv[1]) == {"status": "ready", "checks": {}} else 1)' "$ready" ||
  fail "the enterprise container's readiness is $ready, not {\"status\": \"ready\", \"checks\": {}}"
echo "healthy; GET /api/health/ready -> 200 $ready"

step "/app/bin/cyfr rpc into it answers from the cyfr_enterprise release, its index ready"
rpc_probe='IO.puts("PROBE=" <> Jason.encode!(%{release: System.get_env("RELEASE_NAME"), ready: Enterprise.Hosting.Index.ready?()}))'
said="$(timeout -k 5 60 docker exec "$NAME" /app/bin/cyfr rpc "$rpc_probe" 2>&1)" || said=""
answer="$(printf '%s\n' "$said" | sed -n 's/^PROBE=//p' | tail -1)"
[ -n "$answer" ] && [ "$(field "$answer" release)" = cyfr_enterprise ] && [ "$(field "$answer" ready)" = true ] ||
  fail "/app/bin/cyfr rpc answered '$answer', not the cyfr_enterprise release with its index ready"
# The operator reads every line rpc prints: the runtime's own warnings are
# none of them (a library the image lacks, libsctp1's, printed one).
if grep -q '^=ESOCK' <<<"$said"; then
  fail "/app/bin/cyfr rpc printed the runtime's warning: $(grep -A1 '^=ESOCK' <<<"$said")"
fi
echo "rpc: $answer"

step "the enterprise image runs cyfr_enterprise through /app/bin/cyfr, and the ordinary image holds nothing of it"

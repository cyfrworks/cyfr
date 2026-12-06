#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
#
# The release proofs' shared plumbing, against stand-ins: no release is
# built and no browser runs. The reuse of a built release
# (tests/release-boot/release.sh `release_build`, RELEASE_BOOT_SKIP_BUILD=1)
# against a git tree of the test's own; the inspection that a release
# holds nothing of the hosting application (`release_zone_free`) against
# a stand-in release, clean and with each kind of trace planted; the
# readiness window of
# `server_start` against a listener that accepts and never answers, and
# the redaction of the boot log it prints; a cell's directory, which runs
# while its server does; a cell's deployment file from
# the command line (`cell_new`, `cell_hostname`, `cell_cli`), with a
# stand-in `cyfr` that records how it was run, and the dotenv reading of
# it (`cell_assignments`); the identity front's readiness
# (tests/identity-proof/front.sh) against a stranger answering on its
# address, with `docker` a stand-in; and the proofs' redaction
# (tests/browser/lib.mjs `redact`) against a case of every pattern it
# hides, run by node; and the browser harness's socket lifetimes against
# peer resets (tests/browser/lib-test.mjs), without launching a browser.
# The old proof ports are held while release cells and browser homes bind
# their own listeners. This check needs the verification host exclusively.
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
scratch=$(mktemp -d "${TMPDIR:-/tmp}/${PROOF_RUN_PREFIX:-}cyfr-release-boot-test.XXXXXX")
servers=()
cleanup() {
  local pid
  for pid in ${servers[@]+"${servers[@]}"}; do
    kill "$pid" 2>/dev/null || :
    wait "$pid" 2>/dev/null || :
  done
  [ ! -f "$scratch/own.pid" ] || kill "$(cat "$scratch/own.pid")" 2>/dev/null || :
  [ ! -f "$scratch/cell/stub.pid" ] || kill "$(cat "$scratch/cell/stub.pid")" 2>/dev/null || :
  rm -rf "$scratch"
}
trap cleanup EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }
pass() { echo "ok: $*"; }
status_of() { local s=0; "$@" >"$scratch/out" 2>&1 || s=$?; echo "$s"; }
has() { grep -qF -- "$1" "$scratch/out" || { cat "$scratch/out" >&2; fail "$2"; }; }
free_port() { python3 -c 'import socket; s = socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1])'; }
free_port_range() {
  python3 -I - "$1" <<'PY'
import random, socket, sys
count = int(sys.argv[1])
for port in random.sample(range(20000, 30001 - count), 50):
    held = []
    try:
        for offset in range(count):
            listener = socket.socket()
            held.append(listener)
            listener.bind(("127.0.0.1", port + offset))
        print(port)
        break
    except OSError:
        continue
    finally:
        for listener in held:
            listener.close()
else:
    raise SystemExit(f"no free {count}-port range for the explicit override")
PY
}
# A bounded wait on an observable condition: `until_true 10 cmd...`.
until_true() {
  local limit=$(($1 * 10)) n=0
  shift
  until "$@" 2>/dev/null; do
    n=$((n + 1))
    [ "$n" -lt "$limit" ] || return 1
    sleep 0.1
  done
}
accepts() { python3 -c 'import socket, sys; socket.create_connection((sys.argv[1], int(sys.argv[2])), 1).close()' "$1" "$2"; }

# Run the release boot proof's actual version read on every accepted
# release version, so its live-slot comparison keeps pre-release suffixes.
# The compose proof reads no version: its snapshots are cyfr backup's,
# whose snapshot.json carries the release the image answers
# (TestBackupKeepsTheReleaseVersionWhole).
python3 -I - "$root" "$scratch" <<'PY'
import json, pathlib, subprocess, sys
root, scratch = map(pathlib.Path, sys.argv[1:])
versions = json.loads((root / "tests/fixtures/release_manifest.json").read_text())["versions"]["accepted"]
tree = scratch / "versions"
mix = tree / "apps/prima/mix.exs"
mix.parent.mkdir(parents=True)
for proof in ("tests/release-boot/boot.sh",):
    reads = [line.strip() for line in (root / proof).read_text().splitlines()
             if line.lstrip().startswith(("VERSION=", "version=")) and '"$ROOT/apps/prima/mix.exs"' in line]
    if len(reads) != 1:
        sys.exit(f"FAIL: {proof} has {len(reads)} version reads, expected one")
    statement = reads[0]
    variable = statement.split("=", 1)[0]
    for version in versions:
        mix.write_text(f'    version: "{version}",\n')
        result = subprocess.run(["bash", "-eu", "-c", 'ROOT=$1\n' + statement +
                                 f'\nprintf \'%s\' "${variable}"', "_", str(tree)],
                                capture_output=True, text=True, timeout=5)
        if result.returncode != 0 or result.stdout != version:
            sys.exit(f"FAIL: {proof} read {result.stdout!r} from version {version!r}: {result.stderr}")
print(f"ok: the release boot proof reads all {len(versions)} accepted release versions intact")
PY

# The stand-in listeners: `hang ADDR PORT` accepts every connection and
# never answers; `json ADDR PORT BODY` answers every GET 200 with BODY.
cat >"$scratch/serve.py" <<'PY'
import http.server, socket, sys, time
mode, addr, port = sys.argv[1], sys.argv[2], int(sys.argv[3])
if mode == "hang":
    listener = socket.create_server((addr, port))
    held = []
    while True:
        held.append(listener.accept()[0])
else:
    body = sys.argv[4].encode()
    class Answer(http.server.BaseHTTPRequestHandler):
        def do_GET(self):
            self.send_response(200)
            self.send_header("content-type", "application/json")
            self.send_header("content-length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)
        def log_message(self, *args):
            pass
    http.server.ThreadingHTTPServer((addr, port), Answer).serve_forever()
PY

# The driver: the real release.sh, harness.sh and front.sh, sourced as a
# proof sources them, with the tree, the build and the cell the test's.
cat >"$scratch/drive.sh" <<'SH'
set -euo pipefail
WORK="$DRIVE_SCRATCH/work"
mkdir -p "$WORK"
source "$DRIVE_CHECKOUT/tests/release-boot/release.sh"
source "$DRIVE_CHECKOUT/tests/browser/harness.sh"
source "$DRIVE_CHECKOUT/tests/identity-proof/front.sh"
ROOT="$DRIVE_SCRATCH/tree"
BUILD_PATH="$DRIVE_SCRATCH/build"
REL="$BUILD_PATH/rel/cyfr"
case "$1" in
  record) release_source >"$BUILD_PATH/release-source" ;;
  reuse) RELEASE_BOOT_SKIP_BUILD=1 release_build ;;
  build) PATH="$DRIVE_SCRATCH/bin:$PATH" release_build ;;
  zone-free) release_zone_free "$2" ;;
  start)
    READY_TIMEOUT="$2"
    server_start "$DRIVE_SCRATCH/cell"
    ;;
  front)
    BROWSER_AUTHORITY="$DRIVE_SCRATCH/authority"
    identity_directory dir.test "$2"
    identity_front_start dir.test "$(cell_proxy_port "$DRIVE_SCRATCH/dir")"
    ;;
  cell)
    # A cell function, `$2...`, on a checkout of the test's own and the
    # stand-in command line.
    ROOT="$DRIVE_SCRATCH/checkout"
    CELL_CLI="$DRIVE_SCRATCH/bin/cyfr"
    shift
    "$@"
    ;;
esac
SH
drive() { DRIVE_SCRATCH="$scratch" DRIVE_CHECKOUT="$root" bash "$scratch/drive.sh" "$@"; }

# --- the reuse key -----------------------------------------------------------

tree="$scratch/tree"
mkdir -p "$tree" "$scratch/build/rel/cyfr/bin" "$scratch/bin"
printf '#!/bin/sh\nexit 0\n' >"$scratch/build/rel/cyfr/bin/cyfr"
chmod +x "$scratch/build/rel/cyfr/bin/cyfr"
git -C "$tree" init -q
git -C "$tree" config user.email test@example.com
git -C "$tree" config user.name test
printf 'one\n' >"$tree/a.txt"
printf 'two\n' >"$tree/b.txt"
# The checkout's own ignore rules, so the build's output is ignored here
# as it is there, and one directory of the test's.
{ cat "$root/.gitignore"; printf 'ignored/\n'; } >"$tree/.gitignore"
# A static source mix assets.deploy digests, and a .gz it does not write.
mkdir -p "$tree/apps/cyfr/priv/static" "$tree/apps/cyfr/assets"
printf 'User-agent: *\n' >"$tree/apps/cyfr/priv/static/robots.txt"
printf 'vendored\n' | gzip -n >"$tree/apps/cyfr/assets/vendor.js.gz"
# The prebuilt binary fetch the build runs after mix deps.get, standing in.
mkdir -p "$tree/scripts"
printf '#!/bin/sh\nexit 0\n' >"$tree/scripts/fetch-prebuilt-binaries.sh"
chmod +x "$tree/scripts/fetch-prebuilt-binaries.sh"
git -C "$tree" add -A
git -C "$tree" commit -qm base

reused() { [ "$(status_of drive reuse)" = 0 ] || { cat "$scratch/out" >&2; fail "$1"; }; has "reusing the release at" "$1"; }
refused() {
  [ "$(status_of drive reuse)" = 1 ] || { cat "$scratch/out" >&2; fail "reused the release: $1"; }
  has "the reused release was built from another tree" "$1"
  has "$2" "$1: the refusal names $2"
  has "run without RELEASE_BOOT_SKIP_BUILD=1" "$1: the refusal says how to rebuild"
}

drive record
grep -Eqx "head=$(git -C "$tree" rev-parse HEAD)" "$scratch/build/release-source" || fail "the record names another HEAD"
reused "a matching tree"
pass "a release is reused from the tree it was built from"

mkdir -p "$tree/ignored"
printf 'build output\n' >"$tree/ignored/out.txt"
reused "an ignored file changed the key"
pass "an ignored file leaves the key"

printf 'new\n' >"$tree/c.txt"
refused "an untracked file" "tree (built from"
rm "$tree/c.txt"
reused "the tree again after the untracked file went"
printf 'first\n' >"$tree/c.txt"
drive record
reused "a tree holding an untracked file"
printf 'second\n' >"$tree/c.txt"
refused "an untracked file's content rewritten under its path" "tree (built from"
rm "$tree/c.txt"
drive record
reused "the tree again after the untracked file went"
pass "an untracked file, and its content, change the key"

printf 'changed\n' >>"$tree/a.txt"
refused "a modified tracked file" "tree (built from"
git -C "$tree" add a.txt
refused "a staged tracked file" "tree (built from"
git -C "$tree" reset -q --hard
reused "the tree again after the change was undone"
pass "a modified and a staged file change the key"

rm "$tree/b.txt"
refused "a deleted tracked file" "tree (built from"
git -C "$tree" checkout -q -- b.txt
pass "a deleted tracked file changes the key"

printf 'three\n' >"$tree/d.txt"
git -C "$tree" add d.txt
git -C "$tree" commit -qm next
refused "another HEAD" "head (built from"
git -C "$tree" reset -q --hard HEAD~1
reused "the first HEAD again"
pass "another HEAD changes the key"

drive record
cp "$scratch/build/release-source" "$scratch/record"

rm "$scratch/build/release-source"
refused "a missing record" "release-source is missing"
head -n 1 "$scratch/record" >"$scratch/build/release-source"
refused "a record of one line" "release-source is malformed"
{ cat "$scratch/record"; printf 'tree=%064d\n' 0; } >"$scratch/build/release-source"
refused "a record of three lines" "release-source is malformed"
sed 's/^tree=.*/tree=not-a-digest/' "$scratch/record" >"$scratch/build/release-source"
refused "a record with no digest" "release-source is malformed"
sed 's/^head=.*/head=not-a-commit/' "$scratch/record" >"$scratch/build/release-source"
refused "a record with no commit" "release-source is malformed"
cp "$scratch/record" "$scratch/build/release-source"
reused "the record restored"
pass "a missing or malformed record is refused"

# A stand-in `mix`: assets.deploy writes what phx.digest writes beside a
# static source, its gzip companion and digested copies (ignored, as the
# checkout's rules ignore them), and `release` leaves a release. With
# STUB_MIX_EDIT=PATH, a developer's save lands on PATH while the release
# builds.
static=apps/cyfr/priv/static
digested="$static/sw-0123456789abcdef0123456789abcdef.js"
cat >"$scratch/bin/mix" <<SH
#!/usr/bin/env bash
case "\$1" in
  assets.deploy)
    gzip -n -c $static/robots.txt >$static/robots.txt.gz
    cp $static/robots.txt $static/robots-9e2c81b0855bbff2baa8371bc4a78186.txt
    gzip -n -c $static/robots.txt >$static/robots-9e2c81b0855bbff2baa8371bc4a78186.txt.gz
    printf 'self.addEventListener("fetch", () => {});\\n' >"$digested"
    gzip -n -c "$digested" >"$digested.gz"
    ;;
  release)
    mkdir -p "\$MIX_BUILD_PATH/rel/cyfr/bin"
    printf '#!/bin/sh\\nexit 0\\n' >"\$MIX_BUILD_PATH/rel/cyfr/bin/cyfr"
    chmod +x "\$MIX_BUILD_PATH/rel/cyfr/bin/cyfr"
    [ -z "\${STUB_MIX_EDIT:-}" ] || printf 'saved while the release built\\n' >>"\$STUB_MIX_EDIT"
    ;;
esac
exit 0
SH
chmod +x "$scratch/bin/mix"
# The tree as a checkout leaves it: the sources, none of the build's output.
unbuilt() {
  git -C "$tree" checkout -q -- .
  git -C "$tree" clean -q -fdX -- "$static"
}
edited_mid_build() {
  [ "$(STUB_MIX_EDIT="$1" status_of drive build)" = 1 ] || { cat "$scratch/out" >&2; fail "a release built around a mid-build edit of $1 was recorded"; }
  has "the tree changed while the release built" "a mid-build edit of $1: the refusal says the tree changed"
  [ ! -e "$scratch/build/release-source" ] || fail "a release built around a mid-build edit of $1 left a record"
  refused "the release built around a mid-build edit of $1" "release-source is missing"
  unbuilt
}
edited_mid_build a.txt
pass "a tracked file edited while the release builds leaves the release unrecorded"
edited_mid_build apps/cyfr/priv/static/robots.txt
pass "a static source under apps/cyfr/priv/static edited while the release builds leaves it unrecorded"
edited_mid_build apps/cyfr/assets/vendor.js.gz
pass "a .gz outside apps/cyfr/priv/static edited while the release builds leaves it unrecorded"

[ "$(status_of drive build)" = 0 ] || { cat "$scratch/out" >&2; fail "a build that wrote only its own output was not recorded"; }
for f in "$static/robots.txt.gz" "$digested" "$digested.gz"; do [ -f "$tree/$f" ] || fail "the stand-in build wrote no $f"; done
[ -z "$(git -C "$tree" status --porcelain -- "$static")" ] || { git -C "$tree" status --porcelain -- "$static" >&2; fail "the build's output under $static is not ignored"; }
[ -s "$scratch/build/release-source" ] || fail "a build that wrote only its own output left no record"
reused "the release whose build wrote its digested copies and .gz"
unbuilt
pass "a build that writes digested copies and .gz into the ignored paths is recorded and reused"

# What a build at another version left in the release folder, as a build
# folder restored from a cache holds it.
mkdir -p "$scratch/build/rel/cyfr/lib/cyfr-0.0.9/priv/static"
[ "$(status_of drive build)" = 0 ] || { cat "$scratch/out" >&2; fail "a build over an earlier version's release was not recorded"; }
[ ! -e "$scratch/build/rel/cyfr/lib/cyfr-0.0.9" ] || fail "the release still holds the library of the version built before it"
[ -x "$scratch/build/rel/cyfr/bin/cyfr" ] || fail "the build over an earlier version's release left no release"
unbuilt
pass "a release is assembled into a folder holding nothing of the version built there before"

# --- nothing of the hosting application in the release -----------------------

# A release as `mix release cyfr` lays one out, in the parts the
# inspection reads, and the time zone data, third-party text that names
# a town called Enterprise.
clean="$scratch/zone/clean"
mkdir -p "$clean/bin" "$clean/releases/1.0.0" "$clean/lib/cyfr-1.0.0/priv/static/assets" \
  "$clean/lib/arca-1.0.0/ebin" "$clean/lib/tz-0.28.4/priv/tzdata"
printf '#!/bin/sh\nRELEASE_NAME=cyfr\n' >"$clean/bin/cyfr"
printf '%s\n' '{release,{"cyfr","1.0.0"},{erts,"17.1.1"},[{kernel,"11.0.4",permanent},{cyfr,"1.0.0",permanent}]}.' \
  >"$clean/releases/1.0.0/cyfr.rel"
printf '%s\n' "[{elixir,[{config_provider_init,#{providers => [{'Elixir.Config.Reader',[]}]}}]}]." \
  >"$clean/releases/1.0.0/sys.config"
printf 'export RELEASE_NODE=cyfr\n' >"$clean/releases/1.0.0/env.sh"
printf -- '-sname cyfr\n' >"$clean/releases/1.0.0/vm.args"
printf 'console.log("cyfr")\n' >"$clean/lib/cyfr-1.0.0/priv/static/assets/app.js"
printf 'Rule Enterprise 1943 only - Mar 1 0:00 1:00 D\n' >"$clean/lib/tz-0.28.4/priv/tzdata/northamerica"
zone_free() { status_of drive zone-free "$1"; }

[ "$(zone_free "$clean")" = 0 ] || { cat "$scratch/out" >&2; fail "a release holding nothing of the hosting application was refused"; }
pass "a release with no word of the hosting application in its boot configuration or assets, the time zone data's town aside, holds nothing of it"

# Each case: what is planted in a copy of the clean release (a path under
# it and the line a file there gains, or none for a directory), then what
# the refusal names.
while IFS='|' read -r case path line named; do
  planted="$scratch/zone/planted"
  rm -rf "$planted"
  cp -R "$clean" "$planted"
  if [ -z "$line" ]; then mkdir -p "$planted/$path"; else printf '%s\n' "$line" >>"$planted/$path"; fi
  [ "$(zone_free "$planted")" = 1 ] || { cat "$scratch/out" >&2; fail "the release with $case was not refused"; }
  has "holds the hosting application's: $named $planted/$path" "the refusal of $case names it"
  pass "a release with $case is refused, naming it"
done <<'CASES'
the hosting application's library|lib/enterprise-1.0.0||a library:
its application in the .rel|releases/1.0.0/cyfr.rel|{enterprise,"1.0.0",permanent}|the boot configuration:
its config provider in sys.config|releases/1.0.0/sys.config|%% 'Elixir.Enterprise.Hosting.ConfigProvider'|the boot configuration:
its name in env.sh, in capitals|releases/1.0.0/env.sh|export RELEASE_NAME=CYFR_ENTERPRISE|the boot configuration:
its name in the release's command|bin/cyfr|# cyfr_enterprise|the boot configuration:
an asset of its name|lib/cyfr-1.0.0/priv/static/assets/enterprise-0123abcd.js|console.log("hosting")|an asset path:
an asset built from its sources|lib/cyfr-1.0.0/priv/static/assets/app.js|//# sources: ../../../enterprise/assets/hosting.js|an asset:
CASES

planted="$scratch/zone/planted"
rm -rf "$planted"
cp -R "$clean" "$planted"
rm -rf "$planted/lib/cyfr-1.0.0"
[ "$(zone_free "$planted")" = 1 ] || { cat "$scratch/out" >&2; fail "a release with no core assets to read was not refused"; }
has "holds no one lib/cyfr-*/priv/static" "the refusal of a release with no core assets names what it lacks"
pass "a release whose core assets are not there is refused, not passed unread"

# --- the readiness window ------------------------------------------------------

# A release whose `start` holds a listener on the cell's port that accepts
# and never answers, and whose `stop` ends it. Its log first writes every
# secret the cell holds, and a bearer credential, which the failure's dump
# of that log must not show.
port=$(free_port)
mkdir -p "$scratch/cell"
{
  printf 'CYFR_PORT=%s\n' "$port"
  echo "CYFR_SECRET_KEY_BASE=key-base-Q7w9e2r4t6y8u0i1o3p5"
  echo "CYFR_LOCUS_BACKENDS_KEY=backends-key-5f1e9d3c7b"
  echo "CYFR_REGISTRY_URL=https://cyfr:reg-pass-8642@registry.example/"
} >"$scratch/cell/.env"
printf '{"primary":"k1","keys":{"k1":"keyring-key-A1b2C3d4E5f6="}}' >"$scratch/cell/keyring.json"
cat >"$scratch/build/rel/cyfr/bin/cyfr" <<SH
#!/usr/bin/env bash
case "\$1" in
  start)
    echo "key base \$CYFR_SECRET_KEY_BASE, backends \$CYFR_LOCUS_BACKENDS_KEY"
    echo "registry at \$CYFR_REGISTRY_URL, password reg-pass-8642"
    echo "keyring \$CYFR_CRYPTO_KEYRING, key keyring-key-A1b2C3d4E5f6="
    echo "authorization: Bearer bearer-cred-9753"
    echo \$\$ >"\$PWD/stub.pid"; exec python3 "$scratch/serve.py" hang 127.0.0.1 "\$CYFR_PORT" ;;
  stop) kill "\$(cat "\$PWD/stub.pid")" 2>/dev/null; exit 0 ;;
esac
SH
ready=4
probe=$(sed -n 's/^READY_PROBE_SECONDS=//p' "$root/tests/release-boot/release.sh")
[[ "$probe" =~ ^[0-9]+$ ]] || fail "release.sh names no READY_PROBE_SECONDS"
started=$SECONDS
status=$(status_of timeout -k 5 120 bash -c 'DRIVE_SCRATCH="$1" DRIVE_CHECKOUT="$2" bash "$1/drive.sh" start "$3"' _ "$scratch" "$root" "$ready")
took=$((SECONDS - started))
[ "$status" = 1 ] || { cat "$scratch/out" >&2; fail "a listener that never answers ended server_start with $status, not 1"; }
has "did not answer /api/health/ready on 127.0.0.1:$port within ${ready}s" "the failure names the port and the window"
has "CYFR $scratch/cell" "the failure names the CYFR"
has "----- boot log of CYFR $scratch/cell -----" "the failure prints the boot log"
has "[secret]" "the boot log's secrets are masked"
for secret in key-base-Q7w9e2r4t6y8u0i1o3p5 backends-key-5f1e9d3c7b reg-pass-8642 keyring-key-A1b2C3d4E5f6 bearer-cred-9753; do
  if grep -qF -- "$secret" "$scratch/out"; then cat "$scratch/out" >&2; fail "the failed start's boot log shows $secret"; fi
done
# The window, one probe, and the stop of a listener that ends on `stop`.
[ "$took" -le $((ready + probe + 5)) ] || fail "server_start gave up after ${took}s, past ${ready}s and one ${probe}s probe"
if accepts 127.0.0.1 "$port" 2>/dev/null; then fail "a listener outlived the failed start on $port"; fi
if kill -0 "$(cat "$scratch/cell/stub.pid")" 2>/dev/null; then fail "the started server outlived the failed start"; fi
pass "a listener that never answers fails server_start in ${took}s, naming the CYFR and port, printing its log with no secret of the CYFR's, and leaves no server"

# A cell as the first run of cyfr up writes it: the keyring single-quoted JSON in .env
# and no keyring file. A process that prints that JSON bare, or one of
# its keys alone, shows neither through the proofs' redaction.
mkdir -p "$scratch/init-cell"
printf '%s\n' "CYFR_CRYPTO_KEYRING='{\"primary\":\"k1\",\"keys\":{\"k1\":\"init-key-Z9y8X7w6V5u4T3s2=\"}}'" >"$scratch/init-cell/.env"
redacted=$(printf '%s\n' 'ring {"primary":"k1","keys":{"k1":"init-key-Z9y8X7w6V5u4T3s2="}}' 'key init-key-Z9y8X7w6V5u4T3s2=' |
  drive cell redact_log "$scratch/init-cell")
if grep -qF -- init-key-Z9y8X7w6V5u4T3s2 <<<"$redacted"; then printf '%s\n' "$redacted" >&2; fail "a log shows the keyring cyfr up wrote into .env"; fi
[ "$(grep -cF '[secret]' <<<"$redacted")" = 2 ] || { printf '%s\n' "$redacted" >&2; fail "the keyring's JSON and its key were not each masked"; }
pass "the keyring cyfr up writes into .env, bare or one key alone, is masked in a log"

# A fixture that raised, as `bin/cyfr rpc` prints it: the exception, the
# term it holds on lines of their own, and its frames, the evaluated
# file's without an application. What a failed sign-in says of it names
# the exception and where, and none of the term's values.
cat >"$scratch/raised.err" <<'ERR'
** (MatchError) no match of right hand side value:

    {:error, %{token: "fixture-token-Q7w8E9r0", seed: <<91, 12, 200>>}}

    /home/runner/work/cyfr/cyfr/tests/release-boot/fixture.exs:871: (file)
    (elixir 1.20.5) lib/code.ex:649: Code.validated_eval_string/4
ERR
said=$(drive cell fixture_raised "$scratch/raised.err")
[ "$said" = "** (MatchError); /home/runner/work/cyfr/cyfr/tests/release-boot/fixture.exs:871; lib/code.ex:649 (elixir)" ] ||
  fail "a raised fixture is said as: $said"
if grep -qE 'fixture-token|91, 12' <<<"$said"; then fail "a raised fixture's values are said: $said"; fi
printf 'unrelated\n' >"$scratch/raised.err"
[ "$(drive cell fixture_raised "$scratch/raised.err")" = "nothing it printed names an exception (1 lines)" ] ||
  fail "a fixture that printed no exception is not said so"
pass "a raised fixture is said by its exception and frames, with none of its values"

# --- a cell's deployment file, from the command line --------------------------

# A checkout holding what cell_new reads of one: .env.example, docker-compose.yml, a seed tree
# and a wasm-tools installer that installs nothing; and the directory a
# cell's server starts beside it.
mkdir -p "$scratch/checkout/scripts" "$scratch/checkout/seed/aqua" "$scratch/bin" "$scratch/checkout/tests/registry-stand-in"
cp "$root/.env.example" "$scratch/checkout/.env.example"
cp "$root/docker-compose.yml" "$scratch/checkout/docker-compose.yml"
cp "$root/tests/registry-stand-in/standin.py" "$scratch/checkout/tests/registry-stand-in/standin.py"
printf '#!/bin/sh\nexit 0\n' >"$scratch/checkout/scripts/wasm-tools.sh"
chmod +x "$scratch/checkout/scripts/wasm-tools.sh"
# The stand-in `cyfr`: it records how each run was made (its arguments,
# HOME, CYFR's folder and the directory it started in, the names in its
# environment and whether .env.example is the checkout's) in calls.log,
# then, in CYFR's folder as cyfr enters it, does what the first run and access do
# to .env, or exits as $scratch/cli-fails says. It reads nothing of the
# caller's environment, which cell_cli clears.
cat >"$scratch/bin/cyfr" <<SH
#!/usr/bin/env bash
started="\$PWD"
cd "\${CYFR_FOLDER:?}" || exit 8
{
  printf 'args=%s\\n' "\$*"
  printf 'home=%s\\n' "\$HOME"
  printf 'folder=%s\\n' "\$CYFR_FOLDER"
  printf 'started=%s\\n' "\$started"
  printf 'env=%s\\n' "\$(env | cut -d= -f1 | sort | tr '\\n' ' ')"
  if cmp -s .env.example "$scratch/checkout/.env.example"; then echo example=same; else echo example=other; fi
  if [ ! -e docker-compose.yml ]; then echo compose=none; elif cmp -s docker-compose.yml "$scratch/checkout/docker-compose.yml"; then echo compose=same; else echo compose=other; fi
} >>"$scratch/calls.log"
if [ -s "$scratch/cli-fails" ]; then
  # Failing after it wrote .env and printed a secret of it.
  sed -e 's/^CYFR_SECRET_KEY_BASE=\$/CYFR_SECRET_KEY_BASE=stub-key-base-0123456789abcdef/' .env.example >.env
  echo "the key base: stub-key-base-0123456789abcdef"
  exit "\$(cat "$scratch/cli-fails")"
fi
command="\$1" domain=""
while [ \$# -gt 0 ]; do [ "\$1" = --domain ] && domain="\$2"; shift; done
case "\$command" in
  up)
    [ ! -e .env ] || exit 9
    sed -e 's/^CYFR_SECRET_KEY_BASE=\$/CYFR_SECRET_KEY_BASE=stub-key-base-0123456789abcdef/' -e 's/^CYFR_LINK=\$/CYFR_LINK=on/' .env.example >.env
    ;;
  access) [ -e .env ] || exit 9 ;;
esac
if [ -n "\$domain" ]; then
  sed -i -e 's/^CYFR_BROWSER=.*/CYFR_BROWSER=domain/' -e "s/^CYFR_HOST=.*/CYFR_HOST=\$domain/" .env
  [ -e "$scratch/cli-writes-no-url" ] || echo "CYFR_PUBLIC_URL=https://\$domain" >>.env
fi
exit 0
SH
chmod +x "$scratch/bin/cyfr"
cell() { DRIVE_SCRATCH="$scratch" DRIVE_CHECKOUT="$root" RELEASE_BOOT_PORT=4399 RELEASE_BOOT_HOST_API_PORT=4398 COMPOSE_PROFILES=domain CYFR_LEFTOVER=1 bash "$scratch/drive.sh" cell "$@"; }
calls() { sed -n "s/^$1=//p" "$scratch/calls.log"; }
assigned() { grep -c "^$2=" "$scratch/cells/$1/.env"; }
value() { sed -n "s/^$2=//p" "$scratch/cells/$1/.env"; }
mkdir -p "$scratch/cells"

: >"$scratch/calls.log"
[ "$(status_of cell cell_new "$scratch/cells/local")" = 0 ] || { cat "$scratch/out" >&2; fail "cell_new failed on the stand-in command line"; }
[ "$(calls args)" = "up --no-interactive --no-pull" ] || fail "cell_new ran cyfr $(calls args), not up --no-interactive --no-pull"
[ "$(calls home)" = "$scratch/cells/local/home" ] || fail "the command line ran with HOME $(calls home), not the CYFR's"
[[ "$(calls folder)" == /*/cyfr-cell-local-* ]] || fail "the command line's folder (CYFR_FOLDER) is $(calls folder), not a full path to a folder of the run's own"
[ "$(calls started)" != "$(calls folder)" ] || fail "the command line started in its folder, so CYFR_FOLDER is not what points it there"
[ "$(calls example)" = same ] || fail "the command line's .env.example is not the checkout's"
[ "$(calls compose)" = none ] || fail "the first run's folder holds a docker-compose.yml, so cyfr up would start the CYFR"
case " $(calls env) " in
  *" COMPOSE_PROFILES "* | *" CYFR_LEFTOVER "*) fail "the caller's environment reached the command line: $(calls env)" ;;
esac
for key in CYFR_PUBLIC_URL CYFR_BIND_ADDRESS CYFR_DATABASE CYFR_AUTO_MIGRATE; do
  [ "$(assigned local "$key")" = 0 ] || fail "the local CYFR's deployment file assigns $key"
done
for pair in CYFR_BROWSER=none CYFR_HOST=localhost CYFR_PORT=4399 \
  CYFR_HOST_API_BIND=127.0.0.1 CYFR_HOST_API_PORT=4398 LOCUS_RUNTIME_SERVICE_ID=wrk_locus CYFR_LINK=off \
  CYFR_SECRET_KEY_BASE=stub-key-base-0123456789abcdef; do
  [ "$(assigned local "${pair%%=*}")" = 1 ] && [ "$(value local "${pair%%=*}")" = "${pair#*=}" ] ||
    fail "the local CYFR's deployment file does not assign $pair once: $(grep "^${pair%%=*}=" "$scratch/cells/local/.env" | tr '\n' ' ')"
done
# The backends' URL as compose's cyfr service sets it, beside the builds
# key init mints: a boot refuses the key without it.
[ "$(assigned local CYFR_LOCUS_BACKENDS_URL)" = 1 ] &&
  [ "$(value local CYFR_LOCUS_BACKENDS_URL)" = "$(sed -n 's|^ *- CYFR_LOCUS_BACKENDS_URL=${CYFR_LOCUS_BACKENDS_URL:-\([^}]*\)}$|\1|p' "$root/docker-compose.yml")" ] ||
  fail "the local CYFR's backends URL is '$(value local CYFR_LOCUS_BACKENDS_URL)', not compose's"
# The cell's own directory, on loopback, a private egress target beside
# the ones init wrote.
[[ "$(value local CYFR_DIRECTORY_URL)" =~ ^http://127\.78\.0\.2:[0-9]+$ ]] &&
  [ "$(value local CYFR_DIRECTORY_URL)" = "$(cat "$scratch/cells/local/directory/url")" ] ||
  fail "the local CYFR names no directory of its own: $(value local CYFR_DIRECTORY_URL)"
[ "$(value local CYFR_PRIVATE_EGRESS_TARGETS)" = "$(sed -n 's/^CYFR_PRIVATE_EGRESS_TARGETS=//p' "$root/.env.example"),127.78.0.2" ] ||
  fail "the local CYFR's private egress targets are $(value local CYFR_PRIVATE_EGRESS_TARGETS)"
# init's own lines stay where init wrote them; the test's settings
# rewrite in place.
[ "$(grep -n '^CYFR_PORT=' "$scratch/cells/local/.env" | cut -d: -f1)" = "$(grep -n '^CYFR_PORT=' "$root/.env.example" | cut -d: -f1)" ] ||
  fail "CYFR_PORT moved from the line init wrote it on"
pass "a local CYFR is the first run's deployment file with the test's settings beside it, none of the caller's environment reaching the command line"

: >"$scratch/calls.log"
[ "$(status_of cell cell_new "$scratch/cells/named")" = 0 ] || { cat "$scratch/out" >&2; fail "cell_new failed for a named CYFR"; }
[ "$(status_of cell cell_hostname "$scratch/cells/named" cyfr.example.com 4500 4501 4502)" = 0 ] || { cat "$scratch/out" >&2; fail "cell_hostname failed"; }
[ "$(calls args)" = "$(printf '%s\n' "up --no-interactive --no-pull" "access browser domain --domain cyfr.example.com --yes")" ] ||
  fail "a named CYFR ran cyfr $(calls args)"
[ "$(status_of cell cell_hostname "$scratch/cells/named" cyfr.example.com 4500 4501 4502)" = 0 ] || { cat "$scratch/out" >&2; fail "cell_hostname failed again"; }
[ "$(grep -c '^args=' "$scratch/calls.log")" = 2 ] || fail "cell_hostname ran the command line again on a CYFR with a domain address at its name: $(calls args)"
for pair in CYFR_BROWSER=domain CYFR_HOST=cyfr.example.com CYFR_PUBLIC_URL=https://cyfr.example.com CYFR_PORT=4500 CYFR_HOST_API_PORT=4501 CYFR_PROXY_PORT=4502; do
  [ "$(assigned named "${pair%%=*}")" = 1 ] && [ "$(value named "${pair%%=*}")" = "${pair#*=}" ] ||
    fail "the named CYFR's deployment file does not assign $pair once"
done
[ "$(cat "$scratch/cells/named/node")" = "cyfr-cyfr-example-com-$(cat "$scratch/cells/named/node" | sed 's/.*-//')" ] ||
  fail "the named CYFR's node name is not its own: $(cat "$scratch/cells/named/node")"
[ "$(DRIVE_SCRATCH="$scratch" DRIVE_CHECKOUT="$root" bash "$scratch/drive.sh" cell cell_proxy_port "$scratch/cells/named")" = 4502 ] ||
  fail "cell_proxy_port does not answer the named CYFR's proxy listener port"
pass "a named CYFR has the domain address cyfr access browser domain makes at its name, on three ports of its own, its proxy listener's the third"

: >"$scratch/calls.log"
: >"$scratch/cli-writes-no-url"
cp -a "$scratch/cells/local" "$scratch/cells/moved"
key_before="$(value moved CYFR_SECRET_KEY_BASE)"
[ "$(status_of cell cell_hostname "$scratch/cells/moved" other.example.com 4600)" = 0 ] || { cat "$scratch/out" >&2; fail "cell_hostname failed on a local CYFR"; }
[ "$(calls args)" = "access browser domain --domain other.example.com --yes" ] || fail "cell_hostname ran cyfr $(calls args) on a local CYFR"
[ "$(calls compose)" = same ] || fail "the folder of a CYFR cell_hostname changes holds no docker-compose.yml, the checkout's"
[ "$(value moved CYFR_SECRET_KEY_BASE)" = "$key_before" ] || fail "the switch lost the CYFR's key base"
[ "$(value moved CYFR_BROWSER)" = domain ] && [ "$(value moved CYFR_HOST)" = other.example.com ] || fail "the switched CYFR has no domain address at other.example.com"
[ "$(assigned moved CYFR_PUBLIC_URL)" = 0 ] || fail "the fixture wrote a CYFR_PUBLIC_URL the command line did not"
rm -f "$scratch/cli-writes-no-url"
pass "a local CYFR gets a domain address through cyfr access browser domain, its keys kept, and the fixture writes no address of its own"

printf '3\n' >"$scratch/cli-fails"
[ "$(status_of cell cell_new "$scratch/cells/failed")" = 1 ] || fail "a command line that failed did not fail cell_new"
has "cyfr up exited 3 for CYFR $scratch/cells/failed" "the failure names the command and the CYFR"
has "the command line's output for CYFR" "the failure prints the command line's output"
if grep -qF stub-key-base-0123456789abcdef "$scratch/out"; then fail "the failure printed the key base the command line wrote"; fi
rm -f "$scratch/cli-fails"
pass "a failed command line fails the CYFR, printing its output redacted"

mkdir -p "$scratch/cells/dotenv"
cat >"$scratch/cells/dotenv/.env" <<'ENV'
# a comment
export EXPORTED=1

SINGLE='a b # c $HOME'
DOUBLE="plain"
EMPTY=
PLAIN=x=y
ENV
DRIVE_SCRATCH="$scratch" DRIVE_CHECKOUT="$root" bash "$scratch/drive.sh" cell cell_assignments "$scratch/cells/dotenv" >"$scratch/assignments"
[ "$(cat "$scratch/assignments")" = "$(printf '%s\n' 'EXPORTED=1' 'SINGLE=a b # c $HOME' 'DOUBLE=plain' 'EMPTY=' 'PLAIN=x=y')" ] ||
  fail "cell_assignments read $(tr '\n' '|' <"$scratch/assignments")"
for line in 'INLINE=x # comment' 'OPEN="x' 'ESCAPED="a\nb"' 'not an assignment'; do
  printf '%s\n' "$line" >"$scratch/cells/dotenv/.env"
  [ "$(status_of bash -c 'DRIVE_SCRATCH="$1" DRIVE_CHECKOUT="$2" bash "$1/drive.sh" cell cell_assignments "$1/cells/dotenv"' _ "$scratch" "$root")" = 1 ] ||
    fail "cell_assignments read '$line' instead of refusing it"
  has "cannot read as the release does" "the refusal of '$line' says why"
done
pass "a deployment file's lines are read as a dotenv reader reads them, and a line that cannot be is refused"

cat >"$scratch/ports.py" <<'PY'
import http.server, pathlib, socket, sys, threading
held = []
for port in map(int, filter(None, sys.argv[2:])):
    listener = socket.socket()
    listener.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    try:
        listener.bind(("127.0.0.1", port))
    except OSError as error:
        raise SystemExit(f"cannot hold 127.0.0.1:{port}: {error}")
    listener.listen()
    held.append(listener)
pathlib.Path(sys.argv[1]).touch()
class Answer(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        self.send_response(200)
        self.end_headers()
        self.wfile.write(b"{}")
    def log_message(self, *args):
        pass
for listener in held:
    server = http.server.HTTPServer(listener.getsockname(), Answer, bind_and_activate=False)
    server.socket.close()
    server.socket = listener
    threading.Thread(target=server.serve_forever, daemon=True).start()
threading.Event().wait()
PY
python3 -I "$scratch/ports.py" "$scratch/ports-held" 4398 4399 {4409..4428} {4480..4482} &
servers+=("$!")
until_true 10 test -f "$scratch/ports-held" || fail "the old proof ports could not be held"

cat >"$scratch/build/rel/cyfr/bin/cyfr" <<SH
#!/usr/bin/env bash
case "\$1" in
  start)
    echo \$\$ >"\$PWD/stub.pid"
    exec python3 -I "$scratch/ports.py" "\$PWD/listening" "\$CYFR_PORT" "\$CYFR_HOST_API_PORT" "\${CYFR_PROXY_PORT:-}"
    ;;
  stop) kill "\$(cat "\$PWD/stub.pid")" 2>/dev/null; exit 0 ;;
esac
SH
cat >"$scratch/ports.sh" <<'SH'
set -euo pipefail
WORK="$DRIVE_SCRATCH/ports-$1"
mkdir -p "$WORK"
source "$DRIVE_CHECKOUT/tests/release-boot/release.sh"
source "$DRIVE_CHECKOUT/tests/browser/harness.sh"
ROOT="$DRIVE_SCRATCH/checkout"
REL="$DRIVE_SCRATCH/build/rel/cyfr"
CELL_CLI="$DRIVE_SCRATCH/bin/cyfr"
READY_TIMEOUT=5
trap 'server_stop' EXIT
unique_ports() {
  python3 -I - "$@" <<'PY'
import pathlib, sys
seen = {}
for cell in map(pathlib.Path, sys.argv[1:]):
    for line in (cell / ".env").read_text().splitlines():
        key, _, value = line.partition("=")
        if key not in ("CYFR_PORT", "CYFR_HOST_API_PORT", "CYFR_PROXY_PORT"):
            continue
        value = int(value)
        owner = f"{cell.name}/{key}"
        if value in seen:
            raise SystemExit(f"listener {owner} repeats {seen[value]} on {value}")
        seen[value] = owner
print("distinct listeners: " + ", ".join(f"{owner}={port}" for port, owner in seen.items()))
PY
}
case "$1" in
  release|busy|race)
    cell_new "$WORK/cell"
    if [ "$1" = race ]; then
      python3 -I "$DRIVE_SCRATCH/ports.py" "$WORK/held" "$(cell_port "$WORK/cell")" &
      holder=$!
      trap 'kill "$holder" 2>/dev/null || :; wait "$holder" 2>/dev/null || :; server_stop' EXIT
      n=0
      until [ -f "$WORK/held" ] || [ "$n" = 100 ]; do n=$((n + 1)); sleep 0.1; done
      [ -f "$WORK/held" ] || fail "the picked port could not be held"
    fi
    echo "chosen listener $(cell_port "$WORK/cell")"
    server_start "$WORK/cell"
    if [ "$1" = release ]; then
      # The cell's directory serves while its server runs, and stops with it.
      directory="$(cell_value "$WORK/cell" CYFR_DIRECTORY_URL)"
      pid="$(cat "$WORK/cell/directory/pid")"
      curl -fsS -m 5 -o /dev/null "$directory/account/config.json" || fail "the CYFR's directory does not answer at $directory"
      server_stop "$WORK/cell"
      ! kill -0 "$pid" 2>/dev/null || fail "the CYFR's directory outlived its server"
      ! curl -fsS -m 5 -o /dev/null "$directory/account/config.json" 2>/dev/null || fail "something still answers at $directory"
    fi
    ;;
  address)
    ADDRESS="$WORK/cell"
    cell_new "$ADDRESS"
    source "$DRIVE_SCRATCH/address-call.sh"
    server_start "$ADDRESS"
    ;;
  host-api-override|host-api-leading-zero-override|cell-host-api-override)
    cell_new "$WORK/cell"
    if [ "$1" = cell-host-api-override ]; then
      cell_hostname "$WORK/cell" cell.test "" "$FORCE_PORT"
    fi
    [ "$(cell_value "$WORK/cell" CYFR_HOST_API_PORT)" -eq "$FORCE_PORT" ] || fail "the host API override changed"
    unique_ports "$WORK/cell"
    server_start "$WORK/cell"
    ;;
  browser|override)
    browser_authority
    browser_home "$WORK/a" a.test
    browser_home "$WORK/b" b.test
    if [ "$1" = override ]; then
      for key in CYFR_PORT CYFR_HOST_API_PORT CYFR_PROXY_PORT; do
        case "$key" in CYFR_PORT) offset=0 ;; CYFR_HOST_API_PORT) offset=1 ;; CYFR_PROXY_PORT) offset=2 ;; esac
        [ "$(cell_value "$WORK/a" "$key")" = "$((BROWSER_HOMES_PORT + offset))" ] || fail "the first home lost the explicit $key"
        [ "$(cell_value "$WORK/b" "$key")" = "$((BROWSER_HOMES_PORT + 3 + offset))" ] || fail "the second home lost the explicit $key"
      done
    fi
    server_start "$WORK/a"
    server_start "$WORK/b"
    ;;
esac
SH
sed -n '/^cell_hostname "\$ADDRESS" /p' "$root/tests/release-boot/boot.sh" >"$scratch/address-call.sh"
[ "$(wc -l <"$scratch/address-call.sh")" = 1 ] || fail "boot.sh names no single address-cell port call"
mkdir "$scratch/force-bin"
cat >"$scratch/force-bin/python3" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
if [ "$#" = 6 ] && [ "$1" = -I ] && [ "$2" = -c ] && [[ "$3" == *'import random, socket, sys'* ]]; then
  if [ ! -e "$FORCE_PORT_STATE" ]; then
    : >"$FORCE_PORT_STATE"
    printf '%s\n' "$FORCE_PORT"
    exit 0
  fi
fi
SH
printf 'exec %q "$@"\n' "$(command -v python3)" >>"$scratch/force-bin/python3"
chmod +x "$scratch/force-bin/python3"
override_base=$(free_port_range 1)
override_failures=0
for scenario in host-api-override host-api-leading-zero-override cell-host-api-override; do
  forced=$override_base
  release_port=10001
  release_host_api=10002
  case "$scenario" in
    host-api-override) release_port=""; release_host_api=$forced ;;
    host-api-leading-zero-override) release_port=""; release_host_api="0$forced" ;;
  esac
  status=$(status_of env RELEASE_BOOT_PORT="$release_port" RELEASE_BOOT_HOST_API_PORT="$release_host_api" \
    BROWSER_HOMES_PORT="" FORCE_PORT="$forced" FORCE_PORT_STATE="$scratch/forced-$scenario" \
    PATH="$scratch/force-bin:$PATH" DRIVE_SCRATCH="$scratch" DRIVE_CHECKOUT="$root" bash "$scratch/ports.sh" "$scenario")
  [ -f "$scratch/forced-$scenario" ] || fail "$scenario did not force an automatic port choice"
  if [ "$status" != 0 ]; then
    cat "$scratch/out" >&2
    echo "FAIL: $scenario collided with the forced automatic choice" >&2
    override_failures=$((override_failures + 1))
  else
    pass "$scenario boots with its override reserved before the forced automatic choice"
  fi
done
[ "$override_failures" = 0 ] || fail "$override_failures override reservation regressions"
ports() { env -u RELEASE_BOOT_PORT -u RELEASE_BOOT_HOST_API_PORT -u BROWSER_HOMES_PORT \
  DRIVE_SCRATCH="$scratch" DRIVE_CHECKOUT="$root" bash "$scratch/ports.sh" "$@"; }
port_failures=0
for scenario in release address browser; do
  if [ "$scenario" = address ]; then
    status=$(status_of env -u BROWSER_HOMES_PORT RELEASE_BOOT_PORT=4399 RELEASE_BOOT_HOST_API_PORT=4398 \
      DRIVE_SCRATCH="$scratch" DRIVE_CHECKOUT="$root" bash "$scratch/ports.sh" "$scenario")
  else
    status=$(status_of ports "$scenario")
  fi
  if [ "$status" != 0 ]; then
    cat "$scratch/out" >&2
    echo "FAIL: $scenario cannot boot beside listeners on the old proof ports" >&2
    port_failures=$((port_failures + 1))
  else
    pass "$scenario boots beside listeners on the old proof ports"
  fi
done
[ "$port_failures" = 0 ] || fail "$port_failures free-port regressions"
[ "$(status_of env RELEASE_BOOT_PORT=4399 RELEASE_BOOT_HOST_API_PORT=4398 \
  DRIVE_SCRATCH="$scratch" DRIVE_CHECKOUT="$root" bash "$scratch/ports.sh" busy)" = 1 ] || fail "an explicit busy port was accepted"
has "something already answers on 127.0.0.1:4399" "the guard names the explicit busy port"
[ "$(status_of ports race)" = 1 ] || fail "a port taken after selection was accepted"
chosen=$(sed -n 's/^chosen listener //p' "$scratch/out")
has "something already answers on 127.0.0.1:$chosen" "the guard names the picked port taken before binding"
pass "an explicit busy port and a picked port taken before binding are refused by the port guard"
home_port=$(free_port_range 6)
[ "$(status_of env BROWSER_HOMES_PORT="$home_port" DRIVE_SCRATCH="$scratch" DRIVE_CHECKOUT="$root" \
  bash "$scratch/ports.sh" override)" = 0 ] || { cat "$scratch/out" >&2; fail "the explicit browser port ranges did not boot"; }
pass "BROWSER_HOMES_PORT keeps both homes' explicit consecutive port ranges"

# --- the identity front's readiness -----------------------------------------

# `docker` as the front sees it: `run` starts a listener on the control
# address the front was given, answering the token it was given
# (STUB_FRONT=own) or none, a stranger there beside a front that could not
# listen (STUB_FRONT=dead), and records that address and the pid of the
# shell that asked; `inspect` says which.
mkdir -p "$scratch/bin" "$scratch/authority" "$scratch/dir"
: >"$scratch/authority/dir.test.pem"
printf 'CYFR_HOST=dir.test\nCYFR_PORT=%s\nCYFR_PROXY_PORT=%s\n' "$(free_port)" "$(free_port)" >"$scratch/dir/.env"
cat >"$scratch/bin/docker" <<SH
#!/usr/bin/env bash
case "\$1" in
  run)
    for ((i = 1; i <= \$#; i++)); do
      case "\${!i}" in *:443) address="\${!i%:443}"; next=\$((i + 1)); control="\${!next}" ;; esac
    done
    token=""
    [ "\$STUB_FRONT" != own ] || token=",\"token\":\"\${!#}\""
    python3 "$scratch/serve.py" json "\$address" "\$control" "{\"name\":\"dir.test\",\"mode\":\"none\"\$token}" >/dev/null 2>&1 &
    echo \$! >"$scratch/front.pid"
    echo "\$address \$PPID" >"$scratch/front.asked"
    for _ in \$(seq 1 100); do
      python3 -c 'import socket, sys; socket.create_connection((sys.argv[1], int(sys.argv[2])), 1).close()' "\$address" "\$control" 2>/dev/null && break
      sleep 0.1
    done
    echo stub-container
    ;;
  inspect) if [ "\$STUB_FRONT" = own ]; then echo true; else echo false; fi ;;
  logs) echo "the stand-in front's log" ;;
esac
exit 0
SH
chmod +x "$scratch/bin/docker"
# front MODE CONTROL: the front's start, its output in $scratch/out and
# its status FRONT_STATUS, on FRONT_ADDRESS, which must be the address
# made from the pid of the shell that started it.
front() {
  local pid
  FRONT_STATUS=$(PATH="$scratch/bin:$PATH" STUB_FRONT="$1" status_of drive front "$2")
  kill "$(cat "$scratch/front.pid")" 2>/dev/null || :
  read -r FRONT_ADDRESS pid <"$scratch/front.asked"
  [ "$FRONT_ADDRESS" = "127.$((128 + (pid >> 16))).$(((pid >> 8) & 255)).$((pid & 255))" ] ||
    fail "the front of the run $pid stood on $FRONT_ADDRESS, not on its pid's address"
}

control=$(free_port)
front dead "$control"
[ "$FRONT_STATUS" = 1 ] || { cat "$scratch/out" >&2; fail "a stranger's health answer was taken for the front's"; }
has "the front of dir.test stopped before it answered on http://$FRONT_ADDRESS:$control, where another front answers" \
  "the refusal names the front and the stranger"
pass "a stranger answering on the front's address without the front's token is refused"
stranger=$FRONT_ADDRESS

front own "$control"
[ "$FRONT_STATUS" = 0 ] || { cat "$scratch/out" >&2; fail "the front's own health answer was refused"; }
[ "$FRONT_ADDRESS" != "$stranger" ] || fail "two runs' fronts stood on one address, $FRONT_ADDRESS"
pass "the front's own health answer, with its token, is accepted, on an address of its run's own"

# --- the redaction --------------------------------------------------------------

cat >"$scratch/redact-check.mjs" <<'JS'
import { pathToFileURL } from "node:url";
const { redact, MARKER } = await import(pathToFileURL(process.argv[2]).href);

// The keys and attributes whose values a proof's record never shows.
const SECRET_KEYS = ["session", "static", "_csrf_token", "token", "plan_token", "proof"];
const SECRET_ATTRIBUTES = ["data-phx-session", "data-phx-static", "data-csrf"];

// Each case: a text, the secrets the proof knew, and what must not be
// written of it.
const cases = [
  { text: "cookie=k3y-c00kie-value; seen", secrets: ["k3y-c00kie-value"], hidden: ["k3y-c00kie-value"] },
  { text: '{"kit":"line-one-of-the-kit"}', secrets: ["line-one-of-the-kit"], hidden: ["line-one-of-the-kit"] },
  { text: "a frame cut short at k3y-c0", secrets: ["k3y-c00kie-value"], hidden: ["k3y-c0"] },
  ...SECRET_KEYS.map((key) => ({ text: `{"${key}":"v-${key}-1234"}`, secrets: [], hidden: [`v-${key}-1234`] })),
  { text: '[\\"phx\\",{\\"session\\":\\"escaped-session-5678\\"}]', secrets: [], hidden: ["escaped-session-5678"] },
  { text: '{"plan_token":"cut-short-plan-tok', secrets: [], hidden: ["cut-short-plan-tok"] },
  { text: '{"proof":"preview-proof-2468"}', secrets: [], hidden: ["preview-proof-2468"] },
  ...SECRET_ATTRIBUTES.map((a) => ({ text: `<div ${a}="attr-${a}-9876">`, secrets: [], hidden: [`attr-${a}-9876`] })),
  { text: '<div data-phx-session=\\"escaped-attr-4321\\">', secrets: [], hidden: ["escaped-attr-4321"] },
  { text: 'src="/_s/AbC-123_xyz/local/n/1.0.0/dist/index.html"', secrets: [], hidden: ["AbC-123_xyz"] },
  { text: "GET /_s/Pr3fixCred/x.js 200", secrets: [], hidden: ["Pr3fixCred"] },
  { text: "/_s/cut-short-pr3fix", secrets: [], hidden: ["cut-short-pr3fix"] },
  { text: '"/_c/v1/HostCred-77/app.js"', secrets: [], hidden: ["HostCred-77"] },
  { text: "token SFMyNTY.g2gDbQ.AAAA-bbbb_cc and on", secrets: [], hidden: ["g2gDbQ.AAAA-bbbb_cc"] },
  { text: "authorization: Bearer bearer-cred-42", secrets: [], hidden: ["bearer-cred-42"] },
  { text: '{"authorization":"bearer lower-cred-43"}', secrets: [], hidden: ["lower-cred-43"] },
];

const failures = [];
for (const c of cases) {
  for (const h of c.hidden) if (!c.text.includes(h)) failures.push(`the case ${JSON.stringify(c.text)} does not hold ${h}`);
  const out = redact(c.text, c.secrets);
  for (const h of c.hidden) if (out.includes(h)) failures.push(`${JSON.stringify(c.text)} is written ${JSON.stringify(out)}, holding ${h}`);
  if (redact(out, c.secrets) !== out) failures.push(`redacting ${JSON.stringify(out)} again changed it`);
}

// The marker forms.
const forms = redact('src="/_s/Cred/x" "/_c/v1/Cred/y" SFMyNTY.a.b Bearer z known-secret-1', ["known-secret-1"]);
for (const marker of ["/_s/[credential]/", "/_c/v1/[credential]/", "[signed token]", `Bearer ${MARKER}`, ` ${MARKER}`]) {
  if (!forms.includes(marker)) failures.push(`the marker ${marker} is not in ${JSON.stringify(forms)}`);
}
// JSON text stays JSON: a masked value before an escaped quote keeps the
// escape. The approval record's resolved policy (escaped JSON holding the
// attach template) and an asset address inside a string, written as the
// approval proof writes its record (`recordText`, indented) and as the
// hostile-frame proof's brief and the canvas proof's record are read back
// (`JSON.parse(redact(JSON.stringify(x)))`).
const shapes = {
  approval: { resolved_policy: JSON.stringify({ attach: { in: "header", name: "Authorization", template: "Bearer {value}" } }) },
  asset: { m: 'loaded "/_s/Cred99" and stopped', host: 'framed "/_c/v1/HostCred" too' },
  brief: { src: "/_s/Cred", frame: JSON.stringify({ src: "/_s/Cred", auth: "Bearer tok" }) },
};
for (const [name, value] of Object.entries(shapes)) {
  for (const indent of [2, undefined]) {
    const out = redact(JSON.stringify(value, null, indent), []);
    try {
      JSON.parse(out);
    } catch (error) {
      failures.push(`the ${name} shape${indent ? ", indented," : ""} is not JSON once redacted: ${out.replace(/\s+/g, " ")} (${error.message})`);
    }
    for (const kept of ["Cred99", "HostCred", "/_s/Cred", "Bearer tok"]) if (out.includes(kept)) failures.push(`the ${name} shape kept ${kept}: ${out}`);
  }
}

// What a proof asserts on is not a secret, and stays: a key that only ends
// in a secret-named key's name is not one.
const plain = '{"name":"proof-game","reproof":"kept-1357","suite":"canvas","path":"/t/@person/local/proof-game","held":true}';
if (redact(plain, []) !== plain) failures.push(`a record with no secret is written ${JSON.stringify(redact(plain, []))}`);

for (const f of failures) console.error(`FAIL: ${f}`);
if (failures.length) process.exit(1);
console.log(`ok: ${cases.length} cases, each value hidden`);
JS
node "$scratch/redact-check.mjs" "$root/tests/browser/lib.mjs" || fail "the redaction leaves a value it hides"
pass "the redaction hides every case's values, keeps JSON JSON and keeps what is not a secret"

node --test "$root/tests/browser/lib-test.mjs" || fail "the browser harness did not handle a peer reset"
pass "the browser harness records idle resets and fails active transfers without ending the process"

echo "release-boot-test: all checks passed"

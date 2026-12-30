# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
# shellcheck shell=bash
#
# A home as the release proofs start it, sourced by boot.sh, locus.sh and the
# browser harness's scripts: `cyfrd` and `cyfr-teller` as they are released, each
# under a user of its own, and stopped as they are where they are deployed.
#
# The sourcing script sets WORK (a scratch directory it owns) first. A cell is
# where one home keeps its state, and every function that starts, asks or stops
# one names the cell it runs.
#
# No program here has a way in for a proof. A cell is made before its programs
# start, by `cyfr-fixture` (crates/cyfr-fixture), which is no part of a
# release, or by nobody, and then its operator is given a setup link, as
# anyone's is. Once they run, a proof uses `cyfrd admin` and the home's own
# addresses, and signs in at them (fixture.mjs). The two never overlap: every
# cell of a run is made, and seeded, before the first home of it is opened, and
# cyfr-fixture is refused after that until all of them are stopped. The accounts
# of a proof's people are no home's, and are made at any time
# (tests/lib/accounts.mjs).
#
# A cell is
#   home/ teller/ run/ home.json   the home, as cyfr-fixture's `cell` makes it
#   .env          the harness's own: the ports, the names and who is asked of
#                 accounts
#   setup         the setup link, for a home nobody was put in, until its use
#   people.json   who the proof signed in, and by which cookie (fixture.mjs)
#   boot.log      the home's log, with its status lines
#   teller.log    what Teller wrote
#                 the custody proof names each log by its pass too
#   directory/    the account directory's stand-in (`cell_directory_start`)
#   locus/        of a cell with a Locus: its settings, the folder it and the
#                 home find each other in, and `locus.log` beside it what it
#                 wrote (`cell_locus`)
#   outside/      of a cell that is told of a world outside: who is where, and
#                 who vouches for them (`cell_outside`)
#
# The two programs are static, and run in containers of a pinned image with
# nothing in it, on the host's network, with a read-only root and no right.
# The home is this user, so that a proof can look at its folder. Its teller is
# user TELLER_UID in this user's group, and its folder is that user's while
# it runs and this one's once it has stopped. Neither container has the
# other's folder.
#
# A home has a Locus beside it where its proof says so, and none otherwise: the
# runtime role as this tree builds it for tests (scripts/locus-bins.sh), which
# starts each runner itself and needs no right to, under a user of its own.
#
# Cells answer on the default port, one at a time. One given a hostname of its
# own (`cell_hostname`) answers at it too, behind a front that ends TLS, on
# ports of its own, so several such cells run at once.
#
# Environment: RELEASE_BOOT_PORT chooses the default port (picked free when
# unset), RELEASE_BOOT_READY_TIMEOUT the seconds a home has to answer readiness
# (180), and RELEASE_BOOT_SKIP_BUILD=1 reuses the release a previous run built
# from the same tree. RELEASE_BOOT_IMAGE names an image that Dockerfile built,
# whose programs, Prism and seed are then the ones that run, and nothing of them
# is built here.

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
source "$ROOT/scripts/lib/run-names.sh"
# The proofs' one redaction (`redact_log`), named from this checkout.
REDACTION="$ROOT/tests/browser/lib.mjs"
READY_TIMEOUT="${RELEASE_BOOT_READY_TIMEOUT:-180}"
BUILD_PATH="$ROOT/_build/release_boot"
REL="$BUILD_PATH/rel"
# What the proofs have beside the release, and no release has.
FIXTURE="$BUILD_PATH/tools/cyfr-fixture"
RUNS_IN="busybox:1.37-musl@sha256:ab3c17bffe320906cb217e1ef8d840a2c188a4a133b53216f6f10acb6360981d"
TELLER_UID=10002
# What a Locus runs in, whose runner is no static program: Dockerfile.locus's own.
LOCUS_RUNS_IN="debian:trixie-slim@sha256:8aa5a7bf5a1955bddbe7d74fcdd0b91ab30e74362a8b73af672b0481b35b44a0"
LOCUS_UID=10003
# The runner and the role, as every Locus of the run has them.
LOCUS_BINS="$BUILD_PATH/tools/locus"
BOOT_RUN="${PROOF_RUN_PREFIX:-}cyfr-boot-$$"
# How long each program has to end once it is told to: its own bound, and a
# little more.
STOP_SECONDS=40

# Every home running, in the order started: SERVER_PIDS[i] is the background
# job that follows the log of the cell SERVER_CELLS[i].
SERVER_PIDS=()
SERVER_CELLS=()

step() { printf '\n=== %s\n' "$*"; }

fail() {
  echo "::error::$*" >&2
  exit 1
}

# Keep picks distinct even before the cells bind them. Explicit ports keep
# their meaning, including ports reused by cells that run one at a time.
CELL_PORTS=()
cell_reserve_ports() {
  local port
  for port in "$@"; do
    [ -z "$port" ] || CELL_PORTS+=("$port")
  done
}
cell_pick_port() {
  local target="$1" candidate="${2:-}" used attempt
  if [ -z "$candidate" ]; then
    for ((attempt = 0; attempt < 50; attempt++)); do
      candidate="$(run_names_free_port)" || return 1
      for used in ${CELL_PORTS[@]+"${CELL_PORTS[@]}"}; do
        if [ "$candidate" -eq "$used" ] 2>/dev/null; then candidate=""; break; fi
      done
      [ -z "$candidate" ] || break
    done
    [ -n "$candidate" ] || fail "could not pick a distinct listener port for $target"
  fi
  CELL_PORTS+=("$candidate")
  printf -v "$target" '%s' "$candidate"
}
cell_reserve_ports "${RELEASE_BOOT_PORT:-}"
cell_pick_port PORT "${RELEASE_BOOT_PORT:-}" || fail "could not pick the home's listener port"

# ---------------------------------------------------------------------------
# The release
# ---------------------------------------------------------------------------

# The two programs, Prism and the seed in `$REL`, as the image has them under
# /usr: bin/cyfrd, bin/cyfr-teller, share/cyfr/prism and share/cyfr/seed; and
# cyfr-fixture outside of it. What building a seed entry leaves in the tree is in
# neither (Dockerfile.dockerignore).
#
# A built release records the tree it was built from in
# `$BUILD_PATH/release-source` (`release_source`), and a reuse
# (RELEASE_BOOT_SKIP_BUILD=1) is refused unless the tree is still that one: a
# proof never runs a release that is not the source it checks. The tree is read
# before the build and again once it has finished, and the release is recorded
# only when the two readings agree: an edit saved during the build may be newer
# than what was compiled, so a release built around it names no tree and is not
# kept for reuse. The build's own output (_build, target, web/prism/dist) is
# ignored by git, so it changes neither reading.
release_build() {
  local before after
  if [ -n "${RELEASE_BOOT_IMAGE:-}" ]; then
    step "taking the release out of $RELEASE_BOOT_IMAGE"
    release_unpack "$RELEASE_BOOT_IMAGE"
    fixture_build
    return
  fi
  if [ "${RELEASE_BOOT_SKIP_BUILD:-}" = 1 ] && [ -x "$REL/bin/cyfrd" ] && [ -x "$FIXTURE" ]; then
    release_source_matches
    step "reusing the release at $REL"
    return
  fi
  step "building cyfrd, cyfr-teller and Prism, as Dockerfile builds them"
  rm -f "$BUILD_PATH/release-source"
  before="$(release_source)" || fail "the checkout's tree could not be read before the release built"
  release_assemble
  after="$(release_source)" || fail "the checkout's tree could not be read after the release built"
  [ "$before" = "$after" ] ||
    fail "the tree changed while the release built, so the release is not recorded for reuse; build it again once the tree holds still"
  printf '%s\n' "$after" >"$BUILD_PATH/release-source" || fail "the release's source could not be recorded"
}

# The programs, cyfr-fixture and Prism, side by side. The fixture is a build of
# its own, so that what it is made with turns nothing on in the programs.
release_assemble() {
  local triple target pid failed=""
  local -a pids=()
  triple="$(rustc -vV | sed -n 's/^host: //p')"
  [ -n "$triple" ] || fail "there is no rustc to build the release with"
  target="$(cd "$ROOT" && cargo metadata --locked --no-deps --format-version 1 |
    python3 -I -c 'import json, sys; print(json.load(sys.stdin)["target_directory"])')" ||
    fail "the workspace could not be read"
  mkdir -p "$BUILD_PATH"
  (cd "$ROOT" && RUSTFLAGS='-C target-feature=+crt-static' \
    cargo build --locked --release --target "$triple" -p cyfrd -p teller --bins) &
  pids+=("$!")
  fixture_build &
  pids+=("$!")
  (cd "$ROOT/web/prism" &&
    { [ node_modules/.package-lock.json -nt package-lock.json ] || npm ci --ignore-scripts --no-audit --no-fund; } &&
    npm run build) &
  pids+=("$!")
  for pid in "${pids[@]}"; do wait "$pid" || failed=1; done
  [ -z "$failed" ] || fail "the release did not build"
  rm -rf "${REL:?}"
  mkdir -p "$REL/bin" "$REL/share/cyfr/seed"
  cp "$target/$triple/release/cyfrd" "$target/$triple/release/cyfr-teller" "$REL/bin/" &&
    cp -R "$ROOT/web/prism/dist" "$REL/share/cyfr/prism" &&
    tar --exclude=target --exclude=node_modules --exclude='*.tsbuildinfo' --exclude=entries/local/t -C "$ROOT/seed" -cf - entries | tar -C "$REL/share/cyfr/seed" -xf - &&
    cp -R "$ROOT/seed/aqua" "$REL/share/cyfr/seed/aqua" ||
    fail "no release could be put at $REL"
  chmod -R a+rX "$REL"
}

fixture_build() {
  local built
  built="$(cd "$ROOT" && cargo build --locked -p cyfr-fixture --message-format json-render-diagnostics |
    python3 -I -c '
import json, sys
for line in sys.stdin:
    said = json.loads(line)
    if said.get("executable") and said["target"]["name"] == "cyfr-fixture": print(said["executable"])')" &&
    [ -x "$built" ] || fail "cyfr-fixture did not build"
  mkdir -p "${FIXTURE%/*}"
  cp "$built" "$FIXTURE" || fail "cyfr-fixture could not be put at $FIXTURE"
}

# The release the image `$1` holds, in `$REL`: the very bytes that would be
# deployed. The link service, which the image has too and no cell starts, stays
# in it. No reuse is made of it, so the tree it is from is not recorded.
release_unpack() (
  image="$1" held="" program=""
  rm -rf "${REL:?}" "${BUILD_PATH:?}/release-source"
  mkdir -p "$REL/bin" "$REL/share"
  trap '[ -z "$held" ] || docker rm --force "$held" >/dev/null 2>&1' EXIT
  held="$(docker create "$image" 2>/dev/null)" || fail "there is no image $image"
  for program in cyfrd cyfr-teller; do
    docker cp "$held:/usr/local/bin/$program" "$REL/bin/" >/dev/null || fail "$image holds no $program"
  done
  docker cp "$held:/usr/share/cyfr" "$REL/share/cyfr" >/dev/null || fail "$image holds no home's release"
  chmod -R a+rX "$REL"
)

# The release at `$1` holds nothing of the hosting daemon, and nothing that is
# for proofs: test_seams.py holds it to the files it is made of, and each
# program to having no test double in it.
release_zone_free() {
  python3 -I "$ROOT/tests/release-boot/test_seams.py" "$1" || fail "the release at $1 holds what no release has"
}

# The tree the checkout holds, as two lines: `head=` the commit HEAD
# names and `tree=` one SHA-256 over every
# difference from HEAD — `git diff HEAD`, staged and unstaged, deletions
# and renames included — and the path and content of every untracked file
# git does not ignore, so a source file not yet added changes it too. Each
# part is hashed apart and named, so no two trees share a text. A file
# that vanishes between the listing and its read counts as vanished, and a
# symlink as its target, never its target's content.
release_source() {
  local head tree
  head="$(git -C "$ROOT" rev-parse --verify HEAD)" || return 1
  tree="$(
    set -o pipefail
    cd "$ROOT" || exit 1
    diff="$(git diff HEAD --binary --no-ext-diff --no-textconv --no-color | sha256sum)" || exit 1
    untracked="$(mktemp "${TMPDIR:-/tmp}/${PROOF_RUN_PREFIX:-}cyfr-release-source-XXXXXX")" || exit 1
    trap 'rm -f "$untracked"' EXIT
    git ls-files -z --others --exclude-standard >"$untracked" || exit 1
    {
      printf 'diff\0%s\0' "${diff:0:64}"
      while IFS= read -r -d '' path; do
        if [ -L "$path" ]; then
          printf 'link\0%s\0%s\0' "$path" "$(readlink -- "$path")"
        elif [ -f "$path" ] && content="$(sha256sum <"$path" 2>/dev/null)"; then
          printf 'file\0%s\0%s\0' "$path" "${content:0:64}"
        else
          printf 'vanished\0%s\0' "$path"
        fi
      done <"$untracked"
    } | sha256sum | cut -c1-64
  )" || return 1
  [[ "$head" =~ ^[0-9a-f]{40,64}$ && "$tree" =~ ^[0-9a-f]{64}$ ]] || return 1
  printf 'head=%s\ntree=%s\n' "$head" "$tree"
}

# Refuse a reuse whose release was built from another tree, naming each
# part that differs and how to build one from this tree.
release_source_matches() {
  local recorded="$BUILD_PATH/release-source" now part differs=""
  local rebuild="build it again: run without RELEASE_BOOT_SKIP_BUILD=1 (or tests/browser/run.sh, which builds it)"
  [ -f "$recorded" ] ||
    fail "the reused release was built from another tree: $recorded is missing, so the tree it was built from is unknown; $rebuild"
  grep -Eqx 'head=[0-9a-f]{40,64}' "$recorded" && grep -Eqx 'tree=[0-9a-f]{64}' "$recorded" &&
    [ "$(wc -l <"$recorded")" -eq 2 ] ||
    fail "the reused release was built from another tree: $recorded is malformed; $rebuild"
  now="$(release_source)" || fail "the checkout's tree could not be read, so the reused release cannot be matched to it"
  for part in head tree; do
    if [ "$(sed -n "s/^$part=//p" "$recorded")" != "$(printf '%s\n' "$now" | sed -n "s/^$part=//p")" ]; then
      differs="${differs:+$differs, }$part (built from $(sed -n "s/^$part=//p" "$recorded" | cut -c1-12), now $(printf '%s\n' "$now" | sed -n "s/^$part=//p" | cut -c1-12))"
    fi
  done
  [ -z "$differs" ] ||
    fail "the reused release was built from another tree: $differs differs; $rebuild"
}

# ---------------------------------------------------------------------------
# Cells
# ---------------------------------------------------------------------------

# Set NAME `$2` to `$3` in cell `$1`'s .env: its first
# assignment rewritten in place and any later one removed, or the line
# added at the end, every other line kept as it was. The file is written
# over, not replaced, so it keeps its mode.
cell_set() {
  NAME="$2" VALUE="$3" awk '
    BEGIN { name = ENVIRON["NAME"]; line = name "=" ENVIRON["VALUE"] }
    index($0, name "=") == 1 { if (!done) print line; done = 1; next }
    { print }
    END { if (!done) print line }
  ' "$1/.env" >"$1/.env.part" && cat "$1/.env.part" >"$1/.env" && rm -f "$1/.env.part" ||
    fail "CYFR $1's .env could not be written"
}

# The value cell `$1`'s .env assigns NAME `$2`, its last assignment.
cell_value() {
  NAME="$2" awk 'index($0, ENVIRON["NAME"] "=") == 1 { value = substr($0, length(ENVIRON["NAME"]) + 2) } END { print value }' "$1/.env"
}

# The port cell `$1`'s loopback listener answers on.
cell_port() { cell_value "$1" CYFR_PORT; }

# The port cell `$1`'s proxy listener answers on, which a cell with a hostname
# of its own has (`cell_hostname`).
cell_proxy_port() {
  local port
  port="$(cell_value "$1" CYFR_PROXY_PORT)"
  [ -n "$port" ] || fail "CYFR $1 has no proxy listener: give it a hostname first (cell_hostname)"
  printf '%s\n' "$port"
}

# The cells whose homes are open, or being opened, by their folders.
declare -gA OPEN_CELLS=()

# Asks cyfr-fixture for `$1` with the JSON on standard input: its one line.
fixture_asked() {
  [ "${#OPEN_CELLS[@]}" -eq 0 ] || fail "cyfr-fixture runs before a home is opened and never beside one: make and seed every cell first"
  "$FIXTURE" "$1" || fail "cyfr-fixture $1 was refused"
}

# A JSON object of the pairs `$@`: NAME=value for text, NAME:=json for anything
# else.
json_of() {
  python3 -I -c '
import json, sys
made = {}
for pair in sys.argv[1:]:
    name, value = pair.split("=", 1)
    made[name.removesuffix(":")] = json.loads(value) if name.endswith(":") else value
print(json.dumps(made))' "$@"
}

# A new cell at `$1`, whose home answers at http://localhost on the default
# port and asks a directory of its own of accounts, which runs while the cell
# does. Nobody is in it, and nothing has its file yet.
cell_new() {
  local cell="$1" directory_port
  mkdir -p "$cell"
  cell_pick_port directory_port || fail "could not pick CYFR $cell's directory port"
  mkdir -p "$cell/directory"
  printf 'http://%s:%s\n' "$CELL_DIRECTORY_ADDRESS" "$directory_port" >"$cell/directory/url"
  (umask 077 && : >"$cell/.env")
  cell_set "$cell" CYFR_PORT "$PORT"
  cell_set "$cell" CYFR_BROWSER none
  cell_set "$cell" CYFR_DIRECTORY_URL "$(cat "$cell/directory/url")"
  cell_set "$cell" CYFR_STAND_IN_URL "$(cat "$cell/directory/url")"
  json_of cell="$cell" directory="$(cat "$cell/directory/url")" description:="$(cell_description "$cell")" |
    fixture_asked cell >/dev/null
}

# What the harness says of cell `$1`'s home, from its .env: where it listens,
# what it serves and that its status goes to its log.
cell_description() {
  local cell="$1" port proxy host
  port="$(cell_port "$cell")" proxy="$(cell_value "$cell" CYFR_PROXY_PORT)" host="$(cell_value "$cell" CYFR_HOST)"
  python3 -I -c '
import json, sys
release, port, proxy, host = sys.argv[1:]
listeners = {"loopback": {"bind": f"127.0.0.1:{port}", "hosts": ["localhost", "127.0.0.1"]}}
said = {"listeners": listeners, "prism": f"{release}/share/cyfr/prism", "seed": f"{release}/share/cyfr/seed", "status_fd": 5}
if host:
    listeners["proxy"] = {"bind": f"127.0.0.1:{proxy}", "hosts": [host]}
    said["trusted_proxies"] = ["127.0.0.1"]
print(json.dumps(said))' "$REL" "$port" "$proxy" "$host"
}

# Changes cell `$1`'s description by the members of the JSON object `$2`, as
# the operator of a home edits it: null takes one away.
cell_describe() {
  python3 -I - "$1/home.json" "$2" <<'PY' || fail "CYFR $1's description could not be written"
import json, os, sys
path, more = sys.argv[1], json.loads(sys.argv[2])
said = json.load(open(path))
for name, value in more.items():
    if value is None: said.pop(name, None)
    else: said[name] = value
with os.fdopen(os.open(path + ".part", os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o400), "w") as file:
    json.dump(said, file)
os.replace(path + ".part", path)
PY
}

# A cell's directory: the cyfr.run stand-in
# (tests/registry-stand-in/standin.py) on CELL_DIRECTORY_ADDRESS, at the
# port cell_new picked, its state, ready file and log in `$cell/directory/`.
# Its people's accounts are published there (`cell_accounts`), so nothing
# reaches cyfr.run. It starts with the cell's home (`server_start`) while
# the cell asks it, a proof being free to name another directory
# (`cell_directory`), and stops with it (`server_halt`).
CELL_DIRECTORY_ADDRESS=127.78.0.2

# Start cell `$1`'s directory, if the cell reads it. One that ends, or does
# not serve within 30 s, fails the run.
cell_directory_start() {
  local cell="$1" url pid closes=$((SECONDS + 30))
  [ -f "$cell/directory/url" ] || return 0
  url="$(cat "$cell/directory/url")"
  [ "$(cell_value "$cell" CYFR_DIRECTORY_URL)" = "$url" ] || return 0
  rm -f "$cell/directory/ready"
  python3 -I "$ROOT/tests/registry-stand-in/standin.py" --address "$CELL_DIRECTORY_ADDRESS" \
    --port "${url##*:}" --state "$cell/directory/state.json" --ready-file "$cell/directory/ready" \
    </dev/null >>"$cell/directory/log" 2>&1 &
  pid=$!
  printf '%s\n' "$pid" >"$cell/directory/pid"
  until [ -s "$cell/directory/ready" ]; do
    if ! kill -0 "$pid" 2>/dev/null; then
      tail -n 20 "$cell/directory/log" >&2 || true
      cell_directory_stop "$cell"
      fail "CYFR $cell's directory ended before it served at $url"
    fi
    if [ "$SECONDS" -ge "$closes" ]; then
      cell_directory_stop "$cell"
      fail "CYFR $cell's directory did not serve at $url within 30 s"
    fi
    sleep 0.1
  done
}

# Stop cell `$1`'s directory, if it runs, by SIGTERM, which it takes,
# killing it after five seconds.
cell_directory_stop() {
  local cell="$1" pid _
  [ -f "$cell/directory/pid" ] || return 0
  pid="$(cat "$cell/directory/pid")"
  kill "$pid" 2>/dev/null || true
  for _ in $(seq 1 50); do
    kill -0 "$pid" 2>/dev/null || break
    sleep 0.1
  done
  kill -9 "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  rm -f "$cell/directory/pid"
}

# Cell `$1` answers at https://`$2` too, through a front that ends TLS and
# forwards to its proxy listener, on listeners of its own, picked free.
cell_hostname() {
  local cell="$1" host="$2" port proxy_port
  [[ "$host" =~ ^[a-z0-9]([a-z0-9-]*[a-z0-9])?(\.[a-z0-9]([a-z0-9-]*[a-z0-9])?)+$ ]] ||
    fail "not a lowercase dotted hostname: '$host'"
  cell_pick_port port || fail "could not pick CYFR $cell's listener port"
  cell_pick_port proxy_port || fail "could not pick CYFR $cell's proxy listener port"
  cell_set "$cell" CYFR_PORT "$port"
  cell_set "$cell" CYFR_PROXY_PORT "$proxy_port"
  cell_set "$cell" CYFR_BROWSER domain
  cell_set "$cell" CYFR_HOST "$host"
  cell_describe "$cell" "$(cell_description "$cell")"
}

# Cell `$1` asks the account directory at `$2` instead of one of its own: one
# that the run started, which it writes accounts to at `$3` and the home finds
# at the address `$4`. `$5` is a file with the authority that vouches for it.
cell_directory() {
  local cell="$1" url="$2" stand_in="$3" address="$4" root="$5"
  rm -rf "${cell:?}/directory"
  cell_set "$cell" CYFR_DIRECTORY_URL "$url"
  cell_set "$cell" CYFR_STAND_IN_URL "$stand_in"
  cell_set "$cell" CYFR_DIRECTORY_ADDRESS "$address"
  cell_describe "$cell" "$(python3 -I -c '
import json, sys
print(json.dumps({"directory": sys.argv[1], "directory_roots": [open(sys.argv[2]).read()]}))' "$url" "$root")"
}

# Cell `$1`, whose home is not open, finds the world outside where the run has
# it: each of `$3...`, NAME=ADDRESS, is at that address for its home, its teller
# and its Locus alike, and whatever serves there is vouched for by the authority
# in the file `$2`. The addresses are of a network of this machine's own and none
# of loopback's, which no run and no credential reaches whoever lists it.
cell_outside() {
  local cell="$1" root="$2"
  shift 2
  mkdir -p "$cell/outside"
  cp "$root" "$cell/outside/authority.pem"
  chmod 0644 "$cell/outside/authority.pem"
  printf '%s\n' "${@/=/:}" >"$cell/outside/hosts"
  python3 -I - "$cell" "$@" <<'PY' || fail "CYFR $cell was not told of the world outside"
import json, os, sys
cell, *there = sys.argv[1:]
policy = {"private_hosts": [one.split("=")[0] for one in there], "certificate_roots": [open(f"{cell}/outside/authority.pem").read()]}
with open(f"{cell}/teller/policy.json", "w") as file: json.dump(policy, file)
PY
  cell_describe "$cell" "$(python3 -I -c 'import json, sys; print(json.dumps({"private_hosts": [one.split("=")[0] for one in sys.argv[1:]]}))' "$@")"
}

# Gives cell `$1`, whose home is not open, a Locus of its own, which starts and
# stops with it. The home dials it on this machine's loopback, at a port picked
# here. The two find each other in one folder, of which the home has `public`:
# Locus knows the home by the secret drawn here, and says there who it is.
cell_locus() {
  local cell="$1" port told
  locus_build
  cell_pick_port port || fail "could not pick the port of CYFR $cell's Locus"
  mkdir -p -m 700 "$cell/locus"
  told="$(python3 -I - "$cell" "$port" <<'PY'
import json, os, secrets, sys
cell, port = sys.argv[1:]
service, secret, found = "wrk_proof", secrets.token_hex(32), f"{cell}/locus/found"
settings = {
    "LOCUS_RUNTIME_SERVICE_ID": service, "LOCUS_RUNTIME_BIND": "127.0.0.1", "LOCUS_RUNTIME_PORT": port,
    "LOCUS_LOG_LEVEL": "warning", "LOCUS_LOG_FORMAT": "json", "TMPDIR": "/tmp",
}
for folder, mode in {"": 0o711, "/homes": 0o700, "/public": 0o755}.items():
    os.mkdir(found + folder)
    os.chmod(found + folder, mode)
known = json.dumps({"memory_bytes": None, "processors": None, "secret": secret, "v": 1}, separators=(",", ":"))
home = json.load(open(f"{cell}/home.json"))["home_id"]
for path, mode, text in (
    (f"{cell}/locus/env", 0o600, "".join(f"{name}={value}\n" for name, value in settings.items())),
    (f"{found}/homes/{home}.json", 0o400, known),
):
    with os.fdopen(os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, mode), "w") as file:
        file.write(text)
print(json.dumps({"locus": {"address": f"127.0.0.1:{port}", "service": service, "identities": f"{found}/public/locus.json", "secret": secret}}))
PY
)" || fail "CYFR $cell was given no Locus"
  LOG_SECRETS+=("$(field "$told" locus secret)")
  cell_describe "$cell" "$told"
}

# The runner and the role as this tree has them, built where they are not.
locus_build() {
  local pair
  pair="$("$ROOT/scripts/locus-bins.sh" build)" || fail "Locus's runner and role did not build"
  # Every user may read and run them, whatever this one's umask is: Locus is
  # another user than this one.
  install -d -m 0755 "$LOCUS_BINS" &&
    install -m 0755 "$(sed -n 1p <<<"$pair")" "$LOCUS_BINS/runner" &&
    install -m 0755 "$(sed -n 2p <<<"$pair")" "$LOCUS_BINS/role" || fail "Locus's runner and role could not be put at $LOCUS_BINS"
}

# The run's one directory for cells that share one, once `directory_shared`
# declared it: the folder of its stand-in, whose `serves` file is how it is
# started.
SHARED_DIRECTORY=""

# Declares the directory https://`$1`, whose certificate and key are `$2` and
# `$3`: the stand-in serves this tree's account pages, at a port of 127.0.0.1
# for whoever is behind a front, and over TLS at one of CELL_DIRECTORY_ADDRESS
# for the homes, which read it themselves. It runs from the first cell that
# asks it is started until every server is stopped, and keeps what was written
# to it between.
directory_shared() {
  local host="$1" cert="$2" key="$3" port tls_port
  [ -z "$SHARED_DIRECTORY" ] || fail "the run has a directory for its cells already"
  SHARED_DIRECTORY="$WORK/directory-$host"
  mkdir -p "$SHARED_DIRECTORY"
  cell_pick_port port || fail "could not pick the directory's port"
  cell_pick_port tls_port || fail "could not pick the directory's TLS port"
  DIRECTORY_URL="https://$host:$tls_port" DIRECTORY_PORT="$port"
  printf '%s\n' --port "$port" --origin "$DIRECTORY_URL" --pages "$ROOT/web/account/dist" \
    --also-tls "$CELL_DIRECTORY_ADDRESS:$tls_port" "$cert" "$key" >"$SHARED_DIRECTORY/serves"
}

directory_shared_start() {
  local dir="$SHARED_DIRECTORY" closes=$((SECONDS + 30)) pid
  local -a serves
  [ -n "$dir" ] || fail "the run declared no directory for its cells"
  [ ! -f "$dir/pid" ] || return 0
  mapfile -t serves <"$dir/serves"
  rm -f "$dir/ready"
  python3 -I "$ROOT/tests/registry-stand-in/standin.py" --address 127.0.0.1 "${serves[@]}" \
    --state "$dir/state.json" --ready-file "$dir/ready" </dev/null >>"$dir/log" 2>&1 &
  pid=$!
  printf '%s\n' "$pid" >"$dir/pid"
  until [ -s "$dir/ready" ]; do
    kill -0 "$pid" 2>/dev/null && [ "$SECONDS" -lt "$closes" ] || {
      tail -n 20 "$dir/log" >&2 || true
      directory_shared_stop
      fail "the directory of the run's cells did not serve"
    }
    sleep 0.1
  done
}

# Stops it, and answers once it has ended: its state is in the scratch folder.
directory_shared_stop() {
  local pid _
  [ -n "$SHARED_DIRECTORY" ] && [ -f "$SHARED_DIRECTORY/pid" ] || return 0
  pid="$(cat "$SHARED_DIRECTORY/pid")"
  kill "$pid" 2>/dev/null || true
  for _ in $(seq 1 50); do
    # One that ended is a zombie until whoever started it waits for it.
    case "$(ps -o stat= -p "$pid" 2>/dev/null)" in '' | Z*) break ;; esac
    sleep 0.1
  done
  kill -9 "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  rm -f "$SHARED_DIRECTORY/pid"
}

# The directory cell `$1` asks, its own or the run's.
directory_start() {
  if [ -n "$(cell_value "$1" CYFR_DIRECTORY_ADDRESS)" ]; then directory_shared_start; else cell_directory_start "$1"; fi
}

# The file of the accounts at cell `$1`'s directory, with their keys: every
# cell that asks one directory has the same people.
cell_accounts_file() {
  local url
  url="$(cell_value "$1" CYFR_DIRECTORY_URL)"
  mkdir -p -m 700 "$WORK/accounts"
  printf '%s/accounts/%s.json' "$WORK" "$(printf '%s' "$url" | sha256sum | cut -c1-16)"
}

# The accounts `$3...` at cell `$1`'s directory, made where there are none, and
# written to the directory at `$2`, which runs, unless that is empty.
cell_accounts() {
  local cell="$1" stand_in="$2"
  shift 2
  json_of file="$(cell_accounts_file "$cell")" directory="$(cell_value "$cell" CYFR_DIRECTORY_URL)" \
    ${stand_in:+stand_in="$stand_in"} names:="$(python3 -I -c 'import json, sys; print(json.dumps(sys.argv[1:]))' "$@")" |
    node "$ROOT/tests/lib/accounts.mjs" || fail "the accounts of CYFR $cell were not made"
}

# Puts in cell `$1`'s home, which nobody has opened yet, what the JSON object
# `$2` says (cyfr-fixture's `seed`, without the cell and the accounts), and
# prints who and what that is. Every name in it is an account's, made here.
cell_seed() {
  local cell="$1" seeds="$2" names
  mapfile -t names < <(python3 -I -c '
import json, sys
seeds = json.loads(sys.argv[1])
print("\n".join([seeds["administrator"], *seeds.get("people", []), *seeds.get("allowed", [])]))' "$seeds")
  cell_accounts "$cell" "" "${names[@]}" >/dev/null
  printf '%s\n' "${names[@]}" >>"$cell/accounts-to-write"
  python3 -I -c '
import json, sys
print(json.dumps({**json.loads(sys.argv[1]), "cell": sys.argv[2], "accounts": sys.argv[3]}))' \
    "$seeds" "$cell" "$(cell_accounts_file "$cell")" | fixture_asked seed
}

# Values a log of this run must not show, such as a session a proof was
# given or a Locus's secret; a sourcing script appends to it.
LOG_SECRETS=()

# Standard input on standard output with nothing the run holds secret,
# through the proofs' one redaction (REDACTION's `redact`): it is given
# LOG_SECRETS, and the setup link of cell `$1` while it is not used, and it
# masks a bearer credential and the values its rules name. The values travel
# in the environment, never on a command line. A log that cannot be redacted
# is not printed: the function fails instead.
redact_log() {
  local link=""
  [ ! -f "$1/setup" ] || link="$(cat "$1/setup")"
  REDACT_LIB="$REDACTION" REDACT_SECRETS="$(printf '%s\n' "${link##*#}" ${LOG_SECRETS[@]+"${LOG_SECRETS[@]}"})" \
    node --input-type=module -e '
import { readFileSync } from "node:fs";
import { pathToFileURL } from "node:url";
const { redact } = await import(pathToFileURL(process.env.REDACT_LIB).href);
// Longest first, so a value that holds another goes whole.
const known = [...new Set(process.env.REDACT_SECRETS.split("\n"))].filter((s) => s.length >= 4).sort((a, b) => b.length - a.length);
process.stdout.write(redact(readFileSync(0, "utf8"), known));
'
}

# ---------------------------------------------------------------------------
# The two programs
# ---------------------------------------------------------------------------

cell_container() {
  printf '%s-%s-%s' "$BOOT_RUN" "$(printf '%s' "$1" | sha256sum | cut -c1-8)" "$2"
}

# What every container of cell `$1` runs with, for the user `$2`, in RUNS_WITH.
runs_as() {
  RUNS_WITH=(--network host --user "$2" --read-only --cap-drop ALL --security-opt no-new-privileges
    --ulimit core=1:1 --log-opt max-size=20m
    ${HEAVY_CHECK_CPUS:+--cpuset-cpus "$HEAVY_CHECK_CPUS"} --volume "$REL:$REL:ro")
  local address
  address="$(cell_value "$1" CYFR_DIRECTORY_ADDRESS)"
  [ -z "$address" ] || RUNS_WITH+=(--add-host "$(cell_value "$1" CYFR_DIRECTORY_URL | sed -E 's|^https?://([^:/]+).*|\1|'):$address")
  [ ! -f "$1/outside/hosts" ] || while IFS= read -r address; do RUNS_WITH+=(--add-host "$address"); done <"$1/outside/hosts"
}

# The folders of cell `$1`'s home, which its teller has none of. A cell whose
# home is on a filesystem of its own names the volume in `home-volume`.
home_folders() {
  local cell="$1" home="$1/home"
  [ ! -f "$cell/home-volume" ] || home="$(cat "$cell/home-volume")"
  RUNS_WITH+=(--volume "$home:$cell/home" --volume "$cell/run:$cell/run" --volume "$cell/home.json:$cell/home.json:ro")
  [ ! -d "$cell/locus" ] || RUNS_WITH+=(--volume "$cell/locus/found/public:$cell/locus/found/public:ro")
}

# Gives the folder `$2` of cell `$1` to the user `$3`, which only root can.
folder_to() {
  docker run --rm --network none --cap-drop ALL --cap-add CHOWN --cap-add DAC_OVERRIDE --cap-add FOWNER \
    --volume "$1/$2:/$2" "$RUNS_IN" chown -R "$3" "/$2" >/dev/null ||
    fail "the folder $2 of CYFR $1 could not be given to $3"
}

# `cyfrd admin $2...` of cell `$1`, as its operator runs it: beside the home
# that is open, or by its folder when none is. Its exit is the command's.
cell_admin() {
  local cell="$1"
  local -a RUNS_WITH=()
  shift
  runs_as "$cell" "$(id -u):$(id -g)"
  home_folders "$cell"
  docker run --rm "${RUNS_WITH[@]}" "$RUNS_IN" "$REL/bin/cyfrd" admin "$@" --description "$cell/home.json"
}

# The home's program itself in cell `$1`, in the foreground, until it ends:
# for one that is to refuse. `$2...` are its arguments.
cell_cyfr() {
  local cell="$1"
  local -a RUNS_WITH=()
  shift
  runs_as "$cell" "$(id -u):$(id -g)"
  home_folders "$cell"
  timeout -k 10 "${BOOT_DEADLINE:-60}" docker run --rm --name "$(cell_container "$cell" once)" "${RUNS_WITH[@]}" "$RUNS_IN" \
    sh -c 'exec "$@" 5>&1' sh "$REL/bin/cyfrd" "$@"
}

# Starts cell `$1`'s teller. It ends by itself once it was idle, and is started
# again, as wherever it is deployed. Where the cell has a Locus it reads who that
# is from where the home does.
cell_teller_start() {
  local cell="$1"
  local -a RUNS_WITH=() LOG_COMMAND=() reads=()
  [ ! -d "$cell/locus" ] || reads=(--locus-identities "$cell/locus/found/public/locus.json")
  folder_to "$cell" teller "$TELLER_UID:$(id -g)"
  runs_as "$cell" "$TELLER_UID:$(id -g)"
  [ ! -d "$cell/locus" ] || RUNS_WITH+=(--volume "$cell/locus/found/public:$cell/locus/found/public:ro")
  cell_log_command teller
  docker run --detach --name "$(cell_container "$cell" teller)" --restart unless-stopped --memory 128m --memory-swap 128m \
    "${RUNS_WITH[@]}" --volume "$cell/teller:$cell/teller" --volume "$cell/run:$cell/run" "$RUNS_IN" \
    "${LOG_COMMAND[@]}" "$REL/bin/cyfr-teller" --dir "$cell/teller" --socket "$cell/run/teller.sock" --home-uid "$(id -u)" \
    ${reads[@]+"${reads[@]}"} >/dev/null ||
    fail "the teller of CYFR $cell did not start"
}

# Starts the Locus of cell `$1`, where it has one, and waits until it takes runs.
# Its standard input is its keeper's, and stays open.
cell_locus_start() {
  local cell="$1" container closes=$((SECONDS + 30))
  local -a RUNS_WITH=() LOG_COMMAND=() trusts=()
  [ -d "$cell/locus" ] || return 0
  container="$(cell_container "$cell" locus)"
  folder_to "$cell" locus/found "$LOCUS_UID:$LOCUS_UID"
  runs_as "$cell" "$LOCUS_UID:$LOCUS_UID"
  cell_log_command locus
  [ ! -d "$cell/outside" ] || trusts=(--volume "$cell/outside/authority.pem:/authority.pem:ro" --env SSL_CERT_FILE=/authority.pem)
  docker run --detach --interactive --name "$container" --env-file "$cell/locus/env" ${trusts[@]+"${trusts[@]}"} \
    "${RUNS_WITH[@]}" --tmpfs /tmp:mode=1777 --volume "$LOCUS_BINS:/locus:ro" --volume "$cell/locus/found:/found" "$LOCUS_RUNS_IN" \
    "${LOG_COMMAND[@]}" /locus/role role runtime --runner /locus/runner --locus /found >/dev/null || fail "the Locus of CYFR $cell did not start"
  until docker logs "$container" 2>&1 | grep -qF 'runtime ready'; do
    if [ "$(docker inspect --format '{{.State.Running}}' "$container" 2>/dev/null)" != true ] || [ "$SECONDS" -ge "$closes" ]; then
      docker logs "$container" 2>&1 | tail -n 20 | redact_log "$cell" >&2 || true
      fail "the Locus of CYFR $cell takes no runs"
    fi
    sleep 0.1
  done
}

# The custody log bookends share the child's Docker log. Wait for the child
# before writing the stop line, including when Docker sends TERM to the shell.
cell_log_command() {
  [ -n "${CELL_LOG_PASS:-}" ] || return 0
  LOG_COMMAND=(sh -c '
    role=$1 pass=$2
    shift 2
    printf "custody %s %s start\n" "$pass" "$role"
    trap '\''printf "\ncustody %s %s stop\n" "$pass" "$role"'\'' EXIT
    exec 3<&0
    "$@" <&3 3<&- &
    child=$!
    trap '\''kill -TERM "$child" 2>/dev/null || :; wait "$child"; exit "$?"'\'' TERM
    wait "$child"
  ' sh "$1" "$CELL_LOG_PASS")
}

cell_log() {
  printf '%s/%s%s.log\n' "$1" "$2" "${CELL_LOG_PASS:+-$CELL_LOG_PASS}"
}

cell_collect_log() {
  if ! docker logs "$1" >>"$2" 2>&1; then
    printf '::error::could not collect the log of %s\n' "$1" >&2
    return 1
  fi
}

cell_locus_stop() {
  local container collected=0
  [ -d "$1/locus" ] || return 0
  container="$(cell_container "$1" locus)"
  docker stop "$container" >/dev/null 2>&1 || true
  cell_collect_log "$container" "$(cell_log "$1" locus)" || collected=1
  docker rm --force "$container" >/dev/null 2>&1 || true
  (folder_to "$1" locus/found "$(id -u):$(id -g)") || true
  return "$collected"
}

# Counts cell `$1` among the servers of the run, before anything of it is
# started: whatever ends the run from here on stops what there is of it by then
# (`server_halt`). Nothing follows its log yet.
cell_opens() {
  OPEN_CELLS[$1]=1
  SERVER_CELLS+=("$1")
  SERVER_PIDS+=("")
}

# Starts the directory cell `$1` asks, with the accounts it was seeded with.
cell_accounts_start() {
  local cell="$1"
  local -a names
  directory_start "$cell"
  [ -s "$cell/accounts-to-write" ] || return 0
  mapfile -t names <"$cell/accounts-to-write"
  cell_accounts "$cell" "$(cell_value "$cell" CYFR_STAND_IN_URL)" "${names[@]}" >/dev/null
  rm "$cell/accounts-to-write"
}

# How long one probe of a home's readiness takes at most.
READY_PROBE_SECONDS=5

# Starts the home of cell `$1`, its teller, the directory it asks and its Locus,
# where it has one, and waits until it answers readiness on its own loopback
# listener. One that nobody was put in is given a setup link first, which
# `$cell/setup` keeps. What ends before it answers, or never does, fails the run
# with its log.
server_start() {
  local cell="$1" port container
  local -a RUNS_WITH=()
  port="$(cell_port "$cell")"
  [ -n "$port" ] || fail "CYFR $cell names no CYFR_PORT"
  ! curl -fsS -m 2 -o /dev/null "http://127.0.0.1:$port/api/health" 2>/dev/null ||
    fail "something already answers on 127.0.0.1:$port — stop it before this proof"
  cell_opens "$cell"
  cell_accounts_start "$cell"
  if [ ! -e "$cell/home/home.db" ] && [ ! -e "$cell/home-volume" ]; then
    (umask 077 && cell_admin "$cell" setup-link >"$cell/setup") || fail "CYFR $cell gave its operator no setup link"
  fi
  cell_teller_start "$cell"
  cell_locus_start "$cell"
  runs_as "$cell" "$(id -u):$(id -g)"
  home_folders "$cell"
  container="$(cell_container "$cell" cyfrd)"
  docker run --detach --name "$container" --stop-timeout "$STOP_SECONDS" "${RUNS_WITH[@]}" "$RUNS_IN" \
    sh -c 'exec "$@" 5>&1' sh "$REL/bin/cyfrd" serve --description "$cell/home.json" >/dev/null ||
    fail "the home of CYFR $cell did not start"
  local log
  log="$(cell_log "$cell" boot)"
  rm -f "$log.status"
  (
    status=0
    docker logs --follow "$container" >>"$log" 2>&1 || status=$?
    printf '%s\n' "$status" >"$log.status"
  ) &
  SERVER_PIDS[-1]="$!"

  local closes=$((SECONDS + READY_TIMEOUT))
  until curl -fsS -m "$READY_PROBE_SECONDS" -o "$cell/ready.json" "http://127.0.0.1:$port/api/health/ready" 2>/dev/null; do
    if [ "$(docker inspect --format '{{.State.Running}}' "$container" 2>/dev/null)" != true ] || [ "$SECONDS" -ge "$closes" ]; then
      echo "----- boot log of CYFR $cell -----" >&2
      docker logs "$container" 2>&1 | redact_log "$cell" >&2 || echo "(the boot log could not be redacted, so it is not printed)" >&2
      docker logs "$(cell_container "$cell" teller)" 2>&1 | redact_log "$cell" >&2 || true
      echo "::error::the home in $cell did not answer /api/health/ready on 127.0.0.1:$port" >&2
      server_stop "$cell"
      exit 1
    fi
    sleep 0.1
  done
}

# Starts the home of cell `$1` for one that is to refuse: with its teller and
# its directory there, in the foreground, until it ends, and stops them again.
# It answers what the home ended with, and what it said is the output.
cell_refused() {
  local cell="$1" status=0
  cell_opens "$cell"
  cell_accounts_start "$cell"
  cell_teller_start "$cell"
  cell_cyfr "$cell" serve --description "$cell/home.json" || status=$?
  server_stop "$cell"
  return "$status"
}

# Stop the home of cell `$1`, or, with no cell, every home running, the last
# started first. Each listener is gone before the next start asks its port; a
# home whose listener outlives its stop fails the run, named.
server_stop() {
  local only="${1:-}" i failed=0
  local -a pids=() cells=()
  for ((i = ${#SERVER_CELLS[@]} - 1; i >= 0; i--)); do
    if [ -n "$only" ] && [ "${SERVER_CELLS[i]}" != "$only" ]; then
      pids=("${SERVER_PIDS[i]}" ${pids[@]+"${pids[@]}"})
      cells=("${SERVER_CELLS[i]}" ${cells[@]+"${cells[@]}"})
    elif ! server_halt "${SERVER_PIDS[i]}" "${SERVER_CELLS[i]}"; then
      failed=1
    fi
  done
  SERVER_PIDS=(${pids[@]+"${pids[@]}"})
  SERVER_CELLS=(${cells[@]+"${cells[@]}"})
  return "$failed"
}

# Stops all there is of the home of cell `$2`, whether or not all of it was
# started: its program, whose log the background job `$1` follows if there is
# one, its Locus, its teller and its directory, and with the last home of the run
# the directory they share. Logs must be collected and the listener gone.
# What the home ended with is in `$cell/exit`: 0 for one that closed.
server_halt() {
  local pid="$1" cell="$2" container failed=0
  container="$(cell_container "$cell" cyfrd)"
  docker stop "$container" >/dev/null 2>&1 || true
  docker inspect --format '{{.State.ExitCode}}' "$container" >"$cell/exit" 2>/dev/null || echo none >"$cell/exit"
  if [ -n "$pid" ]; then
    local status deadline=$((SECONDS + 5))
    status="$(cell_log "$cell" boot).status"
    # The cleanup trap can run in a subshell that cannot wait for the job.
    while [ ! -s "$status" ] && kill -0 "$pid" 2>/dev/null && [ "$SECONDS" -lt "$deadline" ]; do
      sleep 0.1
    done
    if [ "$(cat "$status" 2>/dev/null)" != 0 ]; then
      printf '::error::could not follow the log of %s\n' "$container" >&2
      failed=1
    fi
  fi
  docker rm --force "$container" "$(cell_container "$cell" once)" >/dev/null 2>&1 || true
  cell_locus_stop "$cell" || failed=1
  cell_teller_stop "$cell" || failed=1
  cell_directory_stop "$cell"
  unset "OPEN_CELLS[$cell]"
  [ "${#OPEN_CELLS[@]}" -gt 0 ] || directory_shared_stop
  if curl -fsS -m 1 -o /dev/null "http://127.0.0.1:$(cell_port "$cell")/api/health" 2>/dev/null; then
    printf '::error::the home in %s on 127.0.0.1:%s outlived its stop\n' "$cell" "$(cell_port "$cell")" >&2
    failed=1
  fi
  return "$failed"
}

cell_teller_stop() {
  local container collected=0
  container="$(cell_container "$1" teller)"
  docker stop "$container" >/dev/null 2>&1 || true
  cell_collect_log "$container" "$(cell_log "$1" teller)" || collected=1
  docker rm --force "$container" >/dev/null 2>&1 || true
  # Whoever removes the cell is this user.
  (folder_to "$1" teller "$(id -u):$(id -g)") || true
  return "$collected"
}

# ---------------------------------------------------------------------------
# What a proof does at a home
# ---------------------------------------------------------------------------

# The release proofs' fixture (fixture.mjs) on cell `$1`, run on this machine,
# which reaches the home as a person's browser does and as nobody else. `$2...`
# are its arguments, and the answer is the JSON of its last line that begins
# `FIXTURE=`: one that fails prints no such line, and its caller decides
# whether that fails the run.
server_fixture() {
  local cell="$1"
  shift
  CELL_ACCOUNTS="$(cell_accounts_file "$cell")" \
    node "$ROOT/tests/release-boot/fixture.mjs" "$cell" "$@" | sed -n 's/^FIXTURE=//p' | tail -1
}

# What the JSON `$1` is made of, for a failure to say: its members, numbers and
# truths, why something was refused, and of every other text how long it is. A
# session, a token and what somebody stored are texts, so an answer of a home's
# is printed no other way.
outline() {
  python3 -I -c '
import json, sys
SAID = {"class", "reason", "stage", "state"}
def of(value, name=None):
    if isinstance(value, dict): return {key: of(held, key) for key, held in value.items()}
    if isinstance(value, list): return [of(held) for held in value[:4]] + ["..."] * (len(value) > 4)
    if isinstance(value, str) and name not in SAID: return f"<{len(value)} characters>"
    return value
try: print(json.dumps(of(json.loads(sys.argv[1]))))
except ValueError: print(f"<{len(sys.argv[1])} characters that are no JSON>")' "$1"
}

# The value at the path `$2...` of the JSON document `$1`, each step a key,
# or an index into a list (`-1`, the last): a string or a number as itself,
# anything else (an object, a list, a boolean, null) as JSON. A step that
# is not there fails.
field() {
  printf '%s' "$1" | python3 -c '
import json, sys
value = json.load(sys.stdin)
for step in sys.argv[1:]:
    value = value[int(step)] if isinstance(value, list) else value[step]
plain = isinstance(value, (str, int, float)) and not isinstance(value, bool)
print(value if plain else json.dumps(value))' "${@:2}"
}

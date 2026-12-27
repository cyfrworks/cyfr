# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
# shellcheck shell=bash
#
# A home on V2 as the release proofs start it, sourced by release.sh under
# RELEASE_BOOT_STACK=v2: `cyfrd` and `cyfr-teller` as they are released, each
# under a user of its own. It defines again what release.sh defines for the
# `cyfr` release, under the same names, so a proof's script is one script for
# both; whatever is not here (the ports, `field`, the redaction, the account
# directory's stand-in) is release.sh's own.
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
# A cell V2 has is
#   home/ teller/ run/ home.json   the home, as cyfr-fixture's `cell` makes it
#   .env          the harness's own, which release.sh reads ports and names from
#   setup         the setup link, for a home nobody was put in, until its use
#   people.json   who the proof signed in, and by which cookie (fixture.mjs)
#   boot.log      what both programs wrote, the home's status among it
#   directory/    the account directory's stand-in, as release.sh has it
#   locus/        of a cell with a Locus: its settings, and `locus.log` beside
#                 it what it wrote (`cell_locus`)
#   outside/      of a cell that is told of a world outside: who is where, and
#                 who vouches for them (`cell_outside`)
#
# The two programs are static, and run in containers of a pinned image with
# nothing in it, on the host's network, with a read-only root and no right.
# The home is this user, so that a proof can look at its folder. Its teller is
# user V2_TELLER_UID in this user's group, and its folder is that user's while
# it runs and this one's once it has stopped. Neither container has the
# other's folder.
#
# A home has a Locus beside it where its proof says so, and none otherwise: the
# runtime role as this tree builds it for tests (scripts/locus-bins.sh), which
# starts each runner itself and needs no right to, under a user of its own.
#
# Environment, beside release.sh's: RELEASE_BOOT_IMAGE names an image that
# Dockerfile.cyfrd built, whose programs, Prism and seed are then the ones that
# run, and nothing of them is built here.

BUILD_PATH="$ROOT/_build/v2_release_boot"
REL="$BUILD_PATH/rel"
# What the proofs have beside the release, and no release has.
V2_FIXTURE="$BUILD_PATH/tools/cyfr-fixture"
V2_RUNS_IN="busybox:1.37-musl@sha256:ab3c17bffe320906cb217e1ef8d840a2c188a4a133b53216f6f10acb6360981d"
V2_TELLER_UID=10002
# What a Locus runs in, whose runner is no static program: Dockerfile.locus's own.
V2_LOCUS_IN="debian:trixie-slim@sha256:8aa5a7bf5a1955bddbe7d74fcdd0b91ab30e74362a8b73af672b0481b35b44a0"
V2_LOCUS_UID=10003
# The runner and the role, as every Locus of the run has them.
V2_LOCUS_BINS="$BUILD_PATH/tools/locus"
V2_RUN="${PROOF_RUN_PREFIX:-}cyfr-v2-boot-$$"
# How long each program has to end once it is told to: its own bound, and a
# little more.
V2_STOP_SECONDS=40

# ---------------------------------------------------------------------------
# The release
# ---------------------------------------------------------------------------

# The two programs, Prism and the seed in `$REL`, as the image has them under
# /usr: bin/cyfrd, bin/cyfr-teller, share/cyfr/prism and share/cyfr/seed; and
# cyfr-fixture outside of it. What building a seed entry leaves in the tree is in
# neither (Dockerfile.cyfrd.dockerignore). A reuse is held to the tree it was built from as
# the other release's is (`release_source_matches`).
release_build() {
  local before after
  if [ -n "${RELEASE_BOOT_IMAGE:-}" ]; then
    step "taking the release out of $RELEASE_BOOT_IMAGE"
    release_unpack "$RELEASE_BOOT_IMAGE"
    v2_fixture_build
    return
  fi
  if [ "${RELEASE_BOOT_SKIP_BUILD:-}" = 1 ] && [ -x "$REL/bin/cyfrd" ] && [ -x "$V2_FIXTURE" ]; then
    release_source_matches
    step "reusing the release at $REL"
    return
  fi
  step "building cyfrd, cyfr-teller and Prism, as Dockerfile.cyfrd builds them"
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
  v2_fixture_build &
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
    tar --exclude=target --exclude=node_modules --exclude='*.tsbuildinfo' -C "$ROOT/seed" -cf - entries | tar -C "$REL/share/cyfr/seed" -xf - &&
    cp -R "$ROOT/seed/aqua-v2" "$REL/share/cyfr/seed/aqua" ||
    fail "no release could be put at $REL"
  chmod -R a+rX "$REL"
}

v2_fixture_build() {
  local built
  built="$(cd "$ROOT" && cargo build --locked -p cyfr-fixture --message-format json-render-diagnostics |
    python3 -I -c '
import json, sys
for line in sys.stdin:
    said = json.loads(line)
    if said.get("executable") and said["target"]["name"] == "cyfr-fixture": print(said["executable"])')" &&
    [ -x "$built" ] || fail "cyfr-fixture did not build"
  mkdir -p "${V2_FIXTURE%/*}"
  cp "$built" "$V2_FIXTURE" || fail "cyfr-fixture could not be put at $V2_FIXTURE"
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

# A release of V2 holds nothing of the hosting application, and nothing that is
# for proofs: test_seams.py holds it to the files it is made of, and each
# program to having no test double in it.
release_zone_free() {
  python3 -I "$ROOT/tests/release-boot/test_seams.py" "$1" || fail "the release at $1 holds what no release has"
}

# ---------------------------------------------------------------------------
# Cells
# ---------------------------------------------------------------------------

# The cells whose homes are open, or being opened, by their folders.
declare -gA V2_OPEN=()

# Asks cyfr-fixture for `$1` with the JSON on standard input: its one line.
v2_fixture() {
  [ "${#V2_OPEN[@]}" -eq 0 ] || fail "cyfr-fixture runs before a home is opened and never beside one: make and seed every cell first"
  "$V2_FIXTURE" "$1" || fail "cyfr-fixture $1 was refused"
}

# A JSON object of the pairs `$@`: NAME=value for text, NAME:=json for anything
# else.
v2_json() {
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
  v2_json cell="$cell" directory="$(cat "$cell/directory/url")" description:="$(v2_description "$cell")" |
    v2_fixture cell >/dev/null
}

# What the harness says of cell `$1`'s home, from its .env: where it listens,
# what it serves and that its status goes to its log.
v2_description() {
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

# Cell `$1` answers at https://`$2` too, through a front that ends TLS and
# forwards to its proxy listener, on listeners of its own.
cell_hostname() {
  local cell="$1" host="$2" port proxy_port value
  [[ "$host" =~ ^[a-z0-9]([a-z0-9-]*[a-z0-9])?(\.[a-z0-9]([a-z0-9-]*[a-z0-9])?)+$ ]] ||
    fail "not a lowercase dotted hostname: '$host'"
  # The host API's place is taken and left empty: a Locus finds one of its own
  # (`cell_locus`).
  cell_reserve_ports "${3:-}" "${4:-}" "${5:-}"
  cell_pick_port port "${3:-}" || fail "could not pick CYFR $cell's listener port"
  cell_pick_port proxy_port "${5:-}" || fail "could not pick CYFR $cell's proxy listener port"
  for value in "$port" "$proxy_port"; do
    [[ "$value" =~ ^[0-9]+$ ]] && [ "$value" -ge 1024 ] && [ "$value" -le 65535 ] ||
      fail "CYFR $cell needs listener ports from 1024 to 65535, not '$value'"
  done
  cell_set "$cell" CYFR_PORT "$port"
  cell_set "$cell" CYFR_PROXY_PORT "$proxy_port"
  cell_set "$cell" CYFR_BROWSER domain
  cell_set "$cell" CYFR_HOST "$host"
  cell_describe "$cell" "$(v2_description "$cell")"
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
# stops with it. The two find each other on this machine's loopback, at ports
# picked here, and hold one secret, drawn here: the home has it, and Locus the
# key of its role, which is made of it.
cell_locus() {
  local cell="$1" worker host_api told
  v2_locus_build
  cell_pick_port worker || fail "could not pick the port of CYFR $cell's Locus"
  cell_pick_port host_api || fail "could not pick CYFR $cell's host API port"
  mkdir -p -m 700 "$cell/locus"
  told="$(python3 -I - "$cell/locus/env" "$worker" "$host_api" <<'PY'
import hashlib, hmac, json, os, secrets, sys
env, worker, host_api = sys.argv[1:]
service, secret = "wrk_proof", secrets.token_bytes(32)
key = hmac.new(secret, f"cyfr-locus/v1/runtime\n{service}".encode(), hashlib.sha256).hexdigest()
settings = {
    "LOCUS_RUNTIME_SERVICE_ID": service, "LOCUS_RUNTIME_KEY": key, "LOCUS_RUNTIME_HOST_API_URL": f"http://127.0.0.1:{host_api}",
    "LOCUS_RUNTIME_BIND": "127.0.0.1", "LOCUS_RUNTIME_PORT": worker, "LOCUS_LOG_LEVEL": "warning", "LOCUS_LOG_FORMAT": "json", "TMPDIR": "/tmp",
}
with os.fdopen(os.open(env, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600), "w") as file:
    file.writelines(f"{name}={value}\n" for name, value in settings.items())
print(json.dumps({"locus": {"worker": f"http://127.0.0.1:{worker}", "service": service, "host_api": f"http://127.0.0.1:{host_api}", "host_bind": f"127.0.0.1:{host_api}", "secret": secret.hex()}}))
PY
)" || fail "CYFR $cell was given no Locus"
  LOG_SECRETS+=("$(field "$told" locus secret)" "$(sed -n 's/^LOCUS_RUNTIME_KEY=//p' "$cell/locus/env")")
  cell_describe "$cell" "$told"
}

# The runner and the role as this tree has them, built where they are not.
v2_locus_build() {
  local pair
  pair="$("$ROOT/scripts/locus-bins.sh" build)" || fail "Locus's runner and role did not build"
  # Every user may read and run them, whatever this one's umask is: Locus is
  # another user than this one.
  install -d -m 0755 "$V2_LOCUS_BINS" &&
    install -m 0755 "$(sed -n 1p <<<"$pair")" "$V2_LOCUS_BINS/runner" &&
    install -m 0755 "$(sed -n 2p <<<"$pair")" "$V2_LOCUS_BINS/role" || fail "Locus's runner and role could not be put at $V2_LOCUS_BINS"
}

# The run's one directory for cells that share one, once `directory_shared`
# declared it: the folder of its stand-in, whose `serves` file is how it is
# started.
V2_SHARED_DIRECTORY=""

# Declares the directory https://`$1`, whose certificate and key are `$2` and
# `$3`: the stand-in serves this tree's account pages, at a port of 127.0.0.1
# for whoever is behind a front, and over TLS at one of CELL_DIRECTORY_ADDRESS
# for the homes, which read it themselves. It runs from the first cell that
# asks it is started until every server is stopped, and keeps what was written
# to it between.
directory_shared() {
  local host="$1" cert="$2" key="$3" port tls_port
  [ -z "$V2_SHARED_DIRECTORY" ] || fail "the run has a directory for its cells already"
  V2_SHARED_DIRECTORY="$WORK/directory-$host"
  mkdir -p "$V2_SHARED_DIRECTORY"
  cell_pick_port port || fail "could not pick the directory's port"
  cell_pick_port tls_port || fail "could not pick the directory's TLS port"
  DIRECTORY_URL="https://$host:$tls_port" DIRECTORY_PORT="$port"
  printf '%s\n' --port "$port" --origin "$DIRECTORY_URL" --pages "$(account_pages)" \
    --also-tls "$CELL_DIRECTORY_ADDRESS:$tls_port" "$cert" "$key" >"$V2_SHARED_DIRECTORY/serves"
}

directory_shared_start() {
  local dir="$V2_SHARED_DIRECTORY" closes=$((SECONDS + 30)) pid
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
  [ -n "$V2_SHARED_DIRECTORY" ] && [ -f "$V2_SHARED_DIRECTORY/pid" ] || return 0
  pid="$(cat "$V2_SHARED_DIRECTORY/pid")"
  kill "$pid" 2>/dev/null || true
  for _ in $(seq 1 50); do
    # One that ended is a zombie until whoever started it waits for it.
    case "$(ps -o stat= -p "$pid" 2>/dev/null)" in '' | Z*) break ;; esac
    sleep 0.1
  done
  kill -9 "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  rm -f "$V2_SHARED_DIRECTORY/pid"
}

# The directory cell `$1` asks, its own or the run's.
v2_directory_start() {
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
  v2_json file="$(cell_accounts_file "$cell")" directory="$(cell_value "$cell" CYFR_DIRECTORY_URL)" \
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
    "$seeds" "$cell" "$(cell_accounts_file "$cell")" | v2_fixture seed
}

# ---------------------------------------------------------------------------
# The two programs
# ---------------------------------------------------------------------------

v2_container() {
  printf '%s-%s-%s' "$V2_RUN" "$(printf '%s' "$1" | sha256sum | cut -c1-8)" "$2"
}

# What every container of cell `$1` runs with, for the user `$2`, in V2_RUNS.
v2_runs_as() {
  V2_RUNS=(--network host --user "$2" --read-only --cap-drop ALL --security-opt no-new-privileges
    --ulimit core=1:1 --log-opt max-size=20m
    ${HEAVY_CHECK_CPUS:+--cpuset-cpus "$HEAVY_CHECK_CPUS"} --volume "$REL:$REL:ro")
  local address
  address="$(cell_value "$1" CYFR_DIRECTORY_ADDRESS)"
  [ -z "$address" ] || V2_RUNS+=(--add-host "$(cell_value "$1" CYFR_DIRECTORY_URL | sed -E 's|^https?://([^:/]+).*|\1|'):$address")
  [ ! -f "$1/outside/hosts" ] || while IFS= read -r address; do V2_RUNS+=(--add-host "$address"); done <"$1/outside/hosts"
}

# The folders of cell `$1`'s home, which its teller has none of. A cell whose
# home is on a filesystem of its own names the volume in `home-volume`.
v2_home_folders() {
  local cell="$1" home="$1/home"
  [ ! -f "$cell/home-volume" ] || home="$(cat "$cell/home-volume")"
  V2_RUNS+=(--volume "$home:$cell/home" --volume "$cell/run:$cell/run" --volume "$cell/home.json:$cell/home.json:ro")
}

# Gives cell `$1`'s teller's folder to the user `$2`, which only root can.
v2_teller_folder_to() {
  docker run --rm --network none --cap-drop ALL --cap-add CHOWN --cap-add DAC_OVERRIDE --cap-add FOWNER \
    --volume "$1/teller:/teller" "$V2_RUNS_IN" chown -R "$2" /teller >/dev/null ||
    fail "the teller's folder of CYFR $1 could not be given to $2"
}

# `cyfrd admin $2...` of cell `$1`, as its operator runs it: beside the home
# that is open, or by its folder when none is. Its exit is the command's.
cell_admin() {
  local cell="$1"
  local -a V2_RUNS=()
  shift
  v2_runs_as "$cell" "$(id -u):$(id -g)"
  v2_home_folders "$cell"
  docker run --rm "${V2_RUNS[@]}" "$V2_RUNS_IN" "$REL/bin/cyfrd" admin "$@" --description "$cell/home.json"
}

# The home's program itself in cell `$1`, in the foreground, until it ends:
# for one that is to refuse. `$2...` are its arguments.
cell_cyfr() {
  local cell="$1"
  local -a V2_RUNS=()
  shift
  v2_runs_as "$cell" "$(id -u):$(id -g)"
  v2_home_folders "$cell"
  timeout -k 10 "${BOOT_DEADLINE:-60}" docker run --rm --name "$(v2_container "$cell" once)" "${V2_RUNS[@]}" "$V2_RUNS_IN" \
    sh -c 'exec "$@" 5>&1' sh "$REL/bin/cyfrd" "$@"
}

# Starts cell `$1`'s teller. It ends by itself once it was idle, and is started
# again, as wherever it is deployed.
cell_teller_start() {
  local cell="$1"
  local -a V2_RUNS=()
  v2_teller_folder_to "$cell" "$V2_TELLER_UID:$(id -g)"
  v2_runs_as "$cell" "$V2_TELLER_UID:$(id -g)"
  docker run --detach --name "$(v2_container "$cell" teller)" --restart unless-stopped --memory 128m --memory-swap 128m \
    "${V2_RUNS[@]}" --volume "$cell/teller:$cell/teller" --volume "$cell/run:$cell/run" "$V2_RUNS_IN" \
    "$REL/bin/cyfr-teller" --dir "$cell/teller" --socket "$cell/run/teller.sock" --home-uid "$(id -u)" >/dev/null ||
    fail "the teller of CYFR $cell did not start"
}

# Starts the Locus of cell `$1`, where it has one, and waits until it takes runs.
# Its standard input is its keeper's, and stays open.
cell_locus_start() {
  local cell="$1" container closes=$((SECONDS + 30))
  local -a V2_RUNS=() trusts=()
  [ -d "$cell/locus" ] || return 0
  container="$(v2_container "$cell" locus)"
  v2_runs_as "$cell" "$V2_LOCUS_UID:$V2_LOCUS_UID"
  [ ! -d "$cell/outside" ] || trusts=(--volume "$cell/outside/authority.pem:/authority.pem:ro" --env SSL_CERT_FILE=/authority.pem)
  docker run --detach --interactive --name "$container" --env-file "$cell/locus/env" ${trusts[@]+"${trusts[@]}"} \
    "${V2_RUNS[@]}" --tmpfs /tmp:mode=1777 --volume "$V2_LOCUS_BINS:/locus:ro" "$V2_LOCUS_IN" \
    /locus/role role runtime --runner /locus/runner >/dev/null || fail "the Locus of CYFR $cell did not start"
  until docker logs "$container" 2>&1 | grep -qF 'runtime ready'; do
    if [ "$(docker inspect --format '{{.State.Running}}' "$container" 2>/dev/null)" != true ] || [ "$SECONDS" -ge "$closes" ]; then
      docker logs "$container" 2>&1 | tail -n 20 | redact_log "$cell" >&2 || true
      fail "the Locus of CYFR $cell takes no runs"
    fi
    sleep 0.1
  done
}

cell_locus_stop() {
  local container
  [ -d "$1/locus" ] || return 0
  container="$(v2_container "$1" locus)"
  docker stop "$container" >/dev/null 2>&1 || true
  docker logs "$container" >>"$1/locus.log" 2>&1 || true
  docker rm --force "$container" >/dev/null 2>&1 || true
}

# Counts cell `$1` among the servers of the run, before anything of it is
# started: whatever ends the run from here on stops what there is of it by then
# (`server_halt`). Nothing follows its log yet.
v2_opens() {
  V2_OPEN[$1]=1
  SERVER_CELLS+=("$1")
  SERVER_PIDS+=("")
}

# Starts the directory cell `$1` asks, with the accounts it was seeded with.
v2_accounts_start() {
  local cell="$1"
  local -a names
  v2_directory_start "$cell"
  [ -s "$cell/accounts-to-write" ] || return 0
  mapfile -t names <"$cell/accounts-to-write"
  cell_accounts "$cell" "$(cell_value "$cell" CYFR_STAND_IN_URL)" "${names[@]}" >/dev/null
  rm "$cell/accounts-to-write"
}

# Starts the home of cell `$1`, its teller, the directory it asks and its Locus,
# where it has one, and waits
# until it answers readiness on its own loopback listener. One that nobody was
# put in is given a setup link first, which `$cell/setup` keeps. What ends
# before it answers, or never does, fails the run with its log.
server_start() {
  local cell="$1" port container
  local -a V2_RUNS=()
  port="$(cell_port "$cell")"
  [ -n "$port" ] || fail "CYFR $cell names no CYFR_PORT"
  ! curl -fsS -m 2 -o /dev/null "http://127.0.0.1:$port/api/health" 2>/dev/null ||
    fail "something already answers on 127.0.0.1:$port — stop it before this proof"
  v2_opens "$cell"
  v2_accounts_start "$cell"
  if [ ! -e "$cell/home/home.db" ] && [ ! -e "$cell/home-volume" ]; then
    (umask 077 && cell_admin "$cell" setup-link >"$cell/setup") || fail "CYFR $cell gave its operator no setup link"
  fi
  cell_teller_start "$cell"
  cell_locus_start "$cell"
  v2_runs_as "$cell" "$(id -u):$(id -g)"
  v2_home_folders "$cell"
  container="$(v2_container "$cell" cyfrd)"
  docker run --detach --name "$container" --stop-timeout "$V2_STOP_SECONDS" "${V2_RUNS[@]}" "$V2_RUNS_IN" \
    sh -c 'exec "$@" 5>&1' sh "$REL/bin/cyfrd" serve --description "$cell/home.json" >/dev/null ||
    fail "the home of CYFR $cell did not start"
  docker logs --follow "$container" >>"$cell/boot.log" 2>&1 &
  SERVER_PIDS[-1]="$!"

  local closes=$((SECONDS + READY_TIMEOUT))
  until curl -fsS -m "$READY_PROBE_SECONDS" -o "$cell/ready.json" "http://127.0.0.1:$port/api/health/ready" 2>/dev/null; do
    if [ "$(docker inspect --format '{{.State.Running}}' "$container" 2>/dev/null)" != true ] || [ "$SECONDS" -ge "$closes" ]; then
      echo "----- boot log of CYFR $cell -----" >&2
      docker logs "$container" 2>&1 | redact_log "$cell" >&2 || echo "(the boot log could not be redacted, so it is not printed)" >&2
      docker logs "$(v2_container "$cell" teller)" 2>&1 | redact_log "$cell" >&2 || true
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
  v2_opens "$cell"
  v2_accounts_start "$cell"
  cell_teller_start "$cell"
  cell_cyfr "$cell" serve --description "$cell/home.json" || status=$?
  server_stop "$cell"
  return "$status"
}

# Stops all there is of the home of cell `$2`, whether or not all of it was
# started: its program, whose log the background job `$1` follows if there is
# one, its Locus, its teller and its directory, and with the last home of the run the
# directory they share. Answers whether its listener is gone. What the home
# ended with is in `$cell/exit`: 0 for one that closed.
server_halt() {
  local pid="$1" cell="$2" container
  container="$(v2_container "$cell" cyfrd)"
  docker stop "$container" >/dev/null 2>&1 || true
  docker inspect --format '{{.State.ExitCode}}' "$container" >"$cell/exit" 2>/dev/null || echo none >"$cell/exit"
  [ -z "$pid" ] || wait "$pid" 2>/dev/null || true
  docker rm --force "$container" "$(v2_container "$cell" once)" >/dev/null 2>&1 || true
  cell_locus_stop "$cell"
  cell_teller_stop "$cell"
  cell_directory_stop "$cell"
  unset "V2_OPEN[$cell]"
  [ "${#V2_OPEN[@]}" -gt 0 ] || directory_shared_stop
  ! curl -fsS -m 1 -o /dev/null "http://127.0.0.1:$(cell_port "$cell")/api/health" 2>/dev/null
}

cell_teller_stop() {
  local container
  container="$(v2_container "$1" teller)"
  docker stop "$container" >/dev/null 2>&1 || true
  docker logs "$container" >>"$1/boot.log" 2>&1 || true
  docker rm --force "$container" >/dev/null 2>&1 || true
  # Whoever removes the cell is this user.
  (v2_teller_folder_to "$1" "$(id -u):$(id -g)") || true
}

# ---------------------------------------------------------------------------
# What a proof does at a home
# ---------------------------------------------------------------------------

# The V2 side of the fixture `$2` on cell `$1`: the file beside it that ends
# in .mjs, run on this machine, which reaches the home as a person's browser
# does and as nobody else. `$4...` are its arguments, and the answer is the
# value of its last line that begins `$3=`.
cell_fixture() {
  local cell="$1" file="$2" prefix="$3"
  shift 3
  [ -f "${file%.exs}.mjs" ] || fail "${file#"$ROOT"/} has no V2 side beside it"
  CELL_ACCOUNTS="$(cell_accounts_file "$cell")" \
    node "${file%.exs}.mjs" "$cell" "$@" | sed -n "s/^$prefix=//p" | tail -1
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

# The account pages this tree built, for the directory's stand-in to serve: V2's
# own build of them, and where the tree has none yet the other release's, which
# is of the same source, and which it says.
account_pages() {
  local dist="$ROOT/web/account/dist" other="$ROOT/apps/cyfr/priv/static/account"
  if [ -d "$dist" ]; then
    printf '%s' "$dist"
  else
    echo "note: this tree has no web/account/dist, so the account directory serves ${other#"$ROOT"/}" >&2
    printf '%s' "$other"
  fi
}

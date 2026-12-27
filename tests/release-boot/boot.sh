#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
#
# The `cyfr` release, built as `Dockerfile` builds it (MIX_ENV=prod,
# `mix release cyfr`), booted against a FRESH SQLite database file
# (tests/release-boot/release.sh). The built release first holds nothing
# of the hosting application (release.sh `release_zone_free`); the
# workflow builds it from a tree without apps/enterprise, as the public
# image's build context is. Six cases, in order:
#
#   boots    the deployment file `cyfr up`'s first run writes, no browser address — the
#            stack's keys, the empty CORS allowlist, authentication
#            configured. The release migrates its fresh file itself as it
#            opens it (nothing else can: the file carries no schema before
#            the release starts) and answers /api/health/ready, the
#            readiness check the image's HEALTHCHECK runs. A boot that
#            raises, exits or never answers fails here, with its whole log.
#            The first run wrote the setup token, and the boot says no one
#            is set up and names the setup link, never the token.
#            `Cyfr.Release.holders/0`, the offline read `cyfr update`
#            makes before it snapshots a CYFR, run as the update runs it
#            (`bin/cyfr eval`, which starts no application), answers the
#            running CYFR's one holder under this release, none once
#            the CYFR has stopped, and none for a database file that is
#            not there, which it does not make. Through the same cold eval,
#            with no application of CYFR's started, on a file of its own:
#            `holders/0` answers none for no file, `migrate/0` makes it,
#            `mark_restore/0` declares a restore in it, printing that
#            file's CYFR and the restore whose marker the file then holds
#            and their count, and leaves no holder, `cipher_audit/0` reads
#            it and `rotate_cipher_keys/0`, as README runs it, re-seals it
#            and leaves no holder. The schema fingerprint `cyfr update` reads
#            before it stops anything, by the expression it runs, answers the
#            fingerprint the database records, over `bin/cyfr rpc` while the
#            cell runs and offline through `bin/cyfr eval` once it stopped.
#            The fresh cell serves its sign-in page at /login, which says
#            no one is set up yet, and every file its pages load from
#            /assets. The running release reads none of Arca's,
#            Sanctum's or the host's test seams, with each seam's key the probe reads and
#            the test permission set at runtime: it still holds its slot,
#            writes on its own pool and takes write turns, and starts every
#            switched process as it ships (tests/release-boot/test_seams.exs).
#            Then the domain address `cyfr access browser domain
#            --domain cyfr.example.com` writes gives out https://cyfr.example.com
#            (`Sanctum.shared_address/1`), and its loopback listener keeps
#            the private address the tunnel key the first run minted names
#            (`Sanctum.address/2` of `:loopback`), with nothing written for either
#            but the test's ports, and its proxy listener answers readiness.
#
#   refuses  the same environment with the wildcard CORS allowlist, which a
#            release with authentication configured must refuse at boot.
#            The release must exit non-zero naming CORS: a boot that raises
#            is loud, never a container that looks started.
#
#   access   every boot refusal of tests/fixtures/access.json's `boot`
#            vectors that a release can be given: the release exits
#            non-zero printing `[Cyfr] FATAL: <the vector's sentence>`. A
#            copy of the release, the run's own, reads the vector's `file`
#            as the .env at its root, where a release reads one, and the
#            vector's `process` reaches it as its environment, so the
#            source rules (an access setting .env and the environment assign
#            differently, the compose file's assertion from .env) are the
#            release's own read. Then the bare release in a network
#            namespace of its own (a container's, with no network, holding
#            172.16.230.2/24 on a dummy interface, the compose stack's
#            loopback-listener address) is refused that bind with `none`
#            without the compose file's assertion, while the same address
#            binds there and the same boot with the assertion in its
#            environment configures.
#
#   restores a cell's backup, which is four parts copied while the cell is
#            stopped: the database file, the storage root, the keyring and
#            the deployment file. A cell of its own keeps its keyring in a
#            file apart from its deployment file, signs a person in, holds a
#            tincture and a thread, and is stopped; the four parts are
#            copied to a fresh location and the copy booted with no switch
#            set: its file is not fresh, so the boot checks it. The copy
#            must pass the schema fingerprint
#            (`Arca.SchemaFingerprint.verify!/0`) and the keyring
#            fingerprint its boot checks, serve the tincture and the
#            thread to the person's session and admit their API key at
#            /mcp, which the copy still honours:
#            an undeclared restore keeps the backup's authority, the stated
#            limit. Before the stop, the person's namespace, once recorded,
#            is cached for its shipped lifetime with the test seam's key set
#            to 0 in the running release.
#
#   marked restore  the same copy, stopped and declared restored as
#            `cyfr restore` declares one (`bin/cyfr eval` of
#            `Cyfr.Release.mark_restore/0`, its one CYFR's line and the
#            count 1), then booted: the boot consumes
#            the marker before its gate opens, so the pre-backup key is
#            suspended and refused at /mcp, the pre-backup session is
#            refused on the console, the person's vault entry answers `entry_unavailable`
#            to a host-side read, and the standing allow the person gave
#            before the backup is gone.
#            The copy, handed at start-up the switch the sandboxed suite
#            turns the boot's database checks off with
#            (`ERL_AFLAGS=-cyfr database_checks_enabled false`), which a
#            release compiles out (`Prima.TestSeam.value/2`), is then
#            refused for a keyring other than the one its database was
#            sealed with, and for a database another version of the schema
#            built; handed the test permission itself, it refuses to boot.
#
#   reserve  a cell whose storage reserve (`Cyfr.StorageReserve`) shares a
#            size-limited filesystem with its database: the data directory,
#            which holds the database file, the storage root and the
#            reserve's directory. The filesystem is a tmpfs a container of
#            this user's holds, since the host offers no mount to an
#            unprivileged user: the cell's server runs in that container
#            (the host's own `/usr` and this checkout's release, so the
#            same binaries), and the host reads and fills the tmpfs
#            through the container's root (`/proc/<pid>/root`).
#            The cell boots holding its reserve file, its first person is
#            set up with a paired device (the release fixture's `person`),
#            and the filesystem is filled below the mark: the cell latches
#            `depleted` and frees the file, a note write is refused, and the
#            device's removal is opened, listed, confirmed by that
#            device's answer to the CYFR's request and committed through
#            the gate, and is still there once the cell, still depleted,
#            has restarted.
#
# Nothing else boots a release: the suite starts the application under its
# test configuration, which migrates nothing and reads no `.env`, so a boot
# that cannot migrate its database is invisible to it.
#
# Usage:  tests/release-boot/boot.sh
# With RELEASE_BOOT_STACK=v2 it is boot-v2.sh, whose header says what it proves.
#
# The cells' deployment files come from the `cyfr` command line, built from
# apps/codex with this host's go, whose access switch asks Docker for the
# project's containers. The access case's namespace is a debian:trixie-slim
# container with CAP_NET_ADMIN, on a kernel with the dummy network
# interface. Set RELEASE_BOOT_SKIP_BUILD=1 to reuse the release a previous
# run built, and RELEASE_BOOT_KEEP=1 to keep the scratch directory and its
# logs.

# This run's name for its containers: its process id and eight random hex
# digits.
RUN_ID="$$_$(od -An -N4 -tx1 /dev/urandom | tr -d ' \n')"

# The access case's vectors: every refused vector of the boot vectors `$1`
# a release can be given, one directory each under `$2`, and the count on
# stdout. Each holds `name`, `sentence`, `file.env` (the vector's file,
# each value single-quoted, so the release's reader takes it literally;
# absent when the vector reads no .env) and `process` (NUL-terminated
# NAME=value words that make the environment merged over that file the
# vector's process: each it assigns that the file does not, or assigns
# otherwise), and an empty builds key, which the release would refuse
# without the backends' URL no vector names. `$2/strip` lists every
# name a vector assigns and the compose file's assertion: the settings a
# vector's boot starts from hold none of them (`access_settings`).
access_vectors() {
  python3 -I - "$1" "$2" <<'PY'
import json, os, sys
vectors, out = json.load(open(sys.argv[1]))["boot"], sys.argv[2]
names = {"CYFR_LOCAL_INGRESS_ASSERTED"}
for v in vectors:
    for side in ("file", "process"):
        names |= set((v["input"].get(side) or {}).keys())
open(os.path.join(out, "strip"), "w").write("\n".join(sorted(names)) + "\n")
n = 0
for v in vectors:
    if not v["input"]["release?"] or "refusal" not in v:
        continue
    file, process = v["input"]["file"], v["input"]["process"]
    # A merged environment holds every name .env assigns; a blank one the
    # vector's process may leave out, since blank counts as unset.
    for key, val in (file or {}).items():
        if key not in process and val.strip() != "":
            sys.exit(f"the vector {v['name']!r} assigns {key} in .env alone, which no merged environment does")
    words = [f"{k}={val}" for k, val in sorted(process.items()) if file is None or file.get(k) != val]
    # The cell's builds key, which a boot refuses without the backends'
    # URL the access vectors never name: builds are off for every vector.
    words.append("CYFR_LOCUS_BUILDS_KEY=")
    n += 1
    d = os.path.join(out, f"{n:03d}")
    os.mkdir(d)
    open(os.path.join(d, "name"), "w").write(v["name"])
    open(os.path.join(d, "sentence"), "w").write(v["refusal"]["sentence"])
    open(os.path.join(d, "process"), "wb").write(b"".join(w.encode() + b"\0" for w in words))
    if file is not None:
        lines = []
        for k, val in sorted(file.items()):
            if "'" in val or "\n" in val:
                sys.exit(f"the vector {v['name']!r}'s .env value of {k} cannot be written single-quoted")
            lines.append(f"{k}='{val}'\n")
        open(os.path.join(d, "file.env"), "w").write("".join(lines))
print(n)
PY
}

# The deployment file `$1` without any name `$2` (a `strip` list) lists.
access_settings() {
  grep -v -E "^($(paste -sd '|' "$2"))=" "$1" || true
}

# A refused boot's deadline: `timeout -k BOOT_KILL_AFTER BOOT_DEADLINE`,
# whose exit is 124 when the release ended at TERM and 137 when it had to
# be killed.
BOOT_DEADLINE="${BOOT_DEADLINE:-120}"
BOOT_KILL_AFTER="${BOOT_KILL_AFTER:-10}"

# Whether a boot that exited `$1`, its output in `$2`, refused with
# `[Cyfr] FATAL: $3`: a non-zero exit of its own, never the deadline's
# (124, or 137 for a release killed after it), and the sentence in its
# output. A release that prints the sentence and then hangs is no refusal.
boot_refused() {
  local status="$1" log="$2" sentence="$3"
  [ "$status" -ne 0 ] && [ "$status" -ne 124 ] && [ "$status" -ne 137 ] &&
    grep -qF -- "[Cyfr] FATAL: $sentence" "$log"
}

# The boot of vector `$1` by the release copy `$2` on cell `$3`: the
# vector's file as the .env at the copy's root, or none, and the cell's
# settings with the vector's process words over them; the boot's output
# on stdout and its exit status the boot's, ended at the deadline.
access_vector_boot() {
  local vector="$1" release="$2" cell="$3"
  local -a words=()
  rm -f "$release/.env"
  [ ! -f "$vector/file.env" ] || cp "$vector/file.env" "$release/.env"
  mapfile -d '' -t words <"$vector/process"
  cell_env "$cell" ${words[@]+"${words[@]}"} timeout -k "$BOOT_KILL_AFTER" "$BOOT_DEADLINE" "$release/bin/cyfr" start
}

# Sourced (tests/release-boot/access-test.sh), the script defines the
# functions above and runs nothing.
if [ "${BASH_SOURCE[0]}" != "$0" ]; then return 0; fi

set -euo pipefail

# RELEASE_BOOT_STACK=v2 proves the same of `cyfrd` and `cyfr-teller`.
if [ "${RELEASE_BOOT_STACK:-v1}" = v2 ]; then
  exec bash "$(cd "$(dirname "$0")" && pwd)/boot-v2.sh" "$@"
fi

WORK="$(mktemp -d "${TMPDIR:-/tmp}/${PROOF_RUN_PREFIX:-}cyfr-release-boot-XXXXXX")"
# shellcheck source=release.sh
source "$(cd "$(dirname "$0")" && pwd)/release.sh"
cd "$ROOT"

# The private address cell `$1`'s tunnel key names on that cell's own
# port (apps/codex/internal/link's derivation), whatever its browser
# address: both read from the cell's deployment file, so another cell's
# port is never taken for it.
private_of() {
  python3 -I -c 'import base64, hashlib, sys
public = bytes.fromhex(sys.argv[1])
if len(public) != 32 or not sys.argv[2].isdigit(): sys.exit(1)
name = base64.b32encode(hashlib.sha256(public).digest()).decode().lower()[:16]
print("http://h-%s.localhost%s" % (name, "" if sys.argv[2] == "80" else ":" + sys.argv[2]))' "$(cell_value "$1" CYFR_LINK_PUBLIC)" "$(cell_port "$1")"
}

# The scratch directory holds the cells' keys and databases, so it goes
# even when a stop fails. `server_stop` ends in `fail`, an `exit`, when a
# listener outlives its stop, and an exit inside this trap would end it
# before the removals, so the stop runs in a subshell, whose exit ends only
# that subshell; the stop's failure still fails the run.
cleanup() {
  local code=$?
  # The cell started last is the one a failed step was asking.
  if [ "$code" -ne 0 ]; then
    local cell
    for cell in "$RESERVE" "$COPY" "$ORIGIN" "$ADDRESS" "$CELL"; do
      if [ -n "$cell" ] && [ -f "$cell/boot.log" ]; then
        log_tail "$cell"
        break
      fi
    done
  fi
  ( server_stop ) || [ "$code" -ne 0 ] || code=1
  # The reserve case's directory, which the cell in its container starts
  # apart.
  [ -z "$RESERVE" ] || cell_directory_stop "$RESERVE"
  # The reserve case's filesystem goes with the container that holds it,
  # and the access case's namespace with its own.
  [ -z "$RESERVE_HOLDER" ] || docker rm -f "$RESERVE_HOLDER" >/dev/null 2>&1 || true
  [ -z "$NS_HOLDER" ] || docker rm -f "$NS_HOLDER" >/dev/null 2>&1 || true
  if [ "${RELEASE_BOOT_KEEP:-}" = 1 ]; then
    echo "kept $WORK"
  else
    rm -rf "$WORK"
  fi
  exit "$code"
}
# The cells whose log a failed run prints, named before the trap reads
# them.
CELL="" ADDRESS="" ORIGIN="" COPY="" RESERVE="" RESERVE_HOLDER="" NS_HOLDER=""
trap cleanup EXIT

# How many of a server's last log lines a failed run prints.
LOG_TAIL_LINES=200

# The last LOG_TAIL_LINES lines of cell `$1`'s server log on stderr, for a
# run that failed, so the failure carries what the server said, redacted
# (`redact_log`).
log_tail() {
  local cell="$1"
  echo "----- the last $LOG_TAIL_LINES lines of $cell/boot.log -----" >&2
  tail -n "$LOG_TAIL_LINES" "$cell/boot.log" | redact_log "$cell" >&2 ||
    echo "(the log could not be redacted, so it is not printed)" >&2
}

release_build

step "the release holds nothing of the hosting application"
release_zone_free "$REL"
echo "no enterprise library, and the word in no boot configuration file and no asset of the core's"

# ---------------------------------------------------------------------------
# Case 1: a fresh database, migrated by the boot, answering its health check
# ---------------------------------------------------------------------------

CELL="$WORK/cell"
cell_new "$CELL"

step "no database file is there before the release starts"
for file in "$CELL/db/cyfr.db" "$CELL/data/cyfr.db"; do
  [ ! -e "$file" ] || fail "a database file is there before the release starts: $file"
done
echo "no database file before the boot"

step "booting the release against a fresh database file, which it migrates as it opens it"
server_start "$CELL"
echo "GET /api/health/ready -> 200 $(cat "$CELL/ready.json")"

step "the boot names the setup link of the token the first run wrote, never the token"
token="$(cell_value "$CELL" CYFR_SETUP_TOKEN)"
[[ "$token" =~ ^[0-9a-f]{64}$ ]] || fail "the first run wrote no setup token of 64 lowercase hexadecimal characters"
grep -q '\[Cyfr\] Not set up:.*/setup#…' "$CELL/boot.log" ||
  fail "the boot did not name the setup link"
! grep -qF "$token" "$CELL/boot.log" || fail "the boot log records the setup token"
echo "the boot: $(grep -o '\[Cyfr\] Not set up:.*' "$CELL/boot.log" | head -1)"

step "the boot migrated the schema itself"
# No file was there before the boot, so what the file records the boot
# wrote: read on a read-only SQLite connection of the proof's own, which
# makes and changes no file, and held to the migrations this release
# carries, each by the version its file name begins with.
migrated="$(python3 -I -c '
import pathlib, sqlite3, sys
db = sqlite3.connect(pathlib.Path(sys.argv[1]).absolute().as_uri() + "?mode=ro", uri=True)
print(" ".join(str(v) for (v,) in db.execute("SELECT version FROM schema_migrations ORDER BY version")))' \
  "$CELL/data/cyfr.db")" || fail "the database file the boot made records no migration"
carried="$(for file in "$ROOT"/apps/arca/priv/repo/migrations/*.exs; do
  file="${file##*/}"
  printf '%s\n' "${file%%_*}"
done | sort | paste -sd ' ')"
[ "$migrated" = "$carried" ] ||
  fail "the database file the boot made records the migrations '$migrated', not this release's '$carried'"
echo "the boot's file records this release's migrations: $migrated"

# Liveness beside readiness, so a half-open server cannot pass as a boot.
curl -fsS -m 10 "http://127.0.0.1:$PORT/api/health" >"$CELL/health.json"
echo "GET /api/health -> 200 $(cat "$CELL/health.json")"

step "the fresh CYFR serves its sign-in page at its private address, which says no one is set up yet"
private="$(private_of "$CELL")" || fail "the CYFR's .env holds no tunnel key the first run minted, or no port"
private_host="${private#http://}"
private_host="${private_host%%:*}"
# Asked for under the loopback's own name, the page is sent to the
# private address (CyfrWeb.Plugs.PrivateName).
sent="$(curl -sS -m 10 -o /dev/null -w '%{http_code} %{redirect_url}' "http://127.0.0.1:$PORT/login")" || sent=""
[ "$sent" = "302 $private/login" ] || fail "GET http://127.0.0.1:$PORT/login answered '${sent:-nothing}', not 302 to $private/login"
status="$(curl -sS -m 10 --resolve "$private_host:$PORT:127.0.0.1" -o "$CELL/login.html" -w '%{http_code}' "$private/login")" || status=""
[ "$status" = 200 ] || fail "GET $private/login answered ${status:-nothing}, not 200"
grep -q 'data-test="not-set-up"' "$CELL/login.html" || fail "the sign-in page does not say no one is set up yet"
echo "GET /login -> 302 to $private/login -> 200, the sign-in page saying no one is set up yet"

step "the fresh CYFR serves every file its pages load from /assets"
assets="$(grep -rhoE '~p"/assets/[^"]+"' "$ROOT/apps/cyfr/lib" | cut -d'"' -f2 | sort -u)"
[ -n "$assets" ] || fail "no page under apps/cyfr/lib names a file of /assets"
for asset in $assets; do
  status="$(curl -sS -m 10 --resolve "$private_host:$PORT:127.0.0.1" -o /dev/null -w '%{http_code}' "$private$asset")" || status=""
  [ "$status" = 200 ] || fail "GET $asset answered ${status:-nothing}, not 200: the release was built without it"
  echo "GET $asset -> 200"
done

# Who holds the CYFR's file as `cyfr update` reads it, by the expression it
# runs: the one `CYFR_LIVE_SLOTS=` line, holding this release and the
# holders. A run that prints no such line, or two, fails the case.
live_slots() {
  local out
  out="$(cell_cyfr "$1" eval \
    'IO.puts("CYFR_LIVE_SLOTS=" <> JSON.encode!(%{release: Prima.Version.current(), slots: Cyfr.Release.holders()}))' \
    | grep '^CYFR_LIVE_SLOTS=')" || fail "holders/0 printed no answer"
  [ "$(printf '%s\n' "$out" | wc -l)" -eq 1 ] || fail "holders/0 answered twice: $out"
  printf '%s\n' "${out#CYFR_LIVE_SLOTS=}"
}

step "holders: the running CYFR's one holder, under this release"
VERSION="$(sed -n 's/^ *version: "\([^"]*\)",$/\1/p' "$ROOT/apps/prima/mix.exs")"
running="$(live_slots "$CELL")"
printf '%s' "$running" | python3 -c '
import json, sys
answer = json.load(sys.stdin)
node_prefix, version = sys.argv[1] + "@", sys.argv[2]
slots = answer["slots"]
ok = (answer["release"] == version and len(slots) == 1
      and slots[0]["node"].startswith(node_prefix) and slots[0]["release"] == version)
sys.exit(0 if ok else 1)' "$(cell_node "$CELL")" "$VERSION" ||
  fail "the holders of the running CYFR's file were not its one under $VERSION: $running"
echo "the running CYFR: $running"

# The schema fingerprint as `cyfr update` reads it, by the expression it
# runs: through the running cell's node (rpc) or offline (eval). A run that
# prints no `CYFR_SCHEMA=` line, or two, fails the case.
schema_read() {
  local out
  out="$(cell_cyfr "$1" "$2" 'IO.puts("CYFR_SCHEMA=" <> Arca.SchemaFingerprint.current())' |
    grep '^CYFR_SCHEMA=')" || fail "the schema read ($2) printed no answer"
  [ "$(printf '%s\n' "$out" | wc -l)" -eq 1 ] || fail "the schema read ($2) answered twice: $out"
  printf '%s\n' "${out#CYFR_SCHEMA=}"
}

step "schema: the running CYFR's fingerprint over RPC is the one its database records"
recorded="$(cell_cyfr "$CELL" rpc \
  '[instance] = Cyfr.Instances.open_instances()
  {:ok, value} = Arca.Instance.bind(instance, fn -> Arca.ServerMetaStorage.get(instance, Arca.SchemaFingerprint.key()) end)
  IO.puts("CYFR_RECORDED=" <> value)' |
  sed -n 's/^CYFR_RECORDED=//p')"
[[ "$recorded" =~ ^[0-9a-f]{64}$ ]] || fail "the database records no schema fingerprint: $recorded"
running_schema="$(schema_read "$CELL" rpc)"
[ "$running_schema" = "$recorded" ] ||
  fail "the running CYFR's schema over RPC is $running_schema, the database records $recorded"
echo "the running CYFR's schema: $running_schema"

# Every application's test seams, held to this release's compiled
# permission (tests/release-boot/test_seams.exs): the permission and every
# seam's key the probe reads set at runtime, and the release answers as it
# ships.
step "the running release reads none of the test seams"
seams="$(cell_cyfr "$CELL" rpc \
  "Code.eval_file(\"$ROOT/tests/release-boot/test_seams.exs\")" 2>&1)" ||
  fail "the test-seam probe failed in the release: $seams"
printf '%s\n' "$seams" | grep -qx 'CYFR_TEST_SEAMS=ok' ||
  fail "the test-seam probe printed no answer: $seams"
echo "the release keeps every seam's shipped value"

server_stop

step "holders: none once the CYFR has stopped"
stopped="$(live_slots "$CELL")"
printf '%s' "$stopped" | python3 -c '
import json, sys
sys.exit(0 if json.load(sys.stdin)["slots"] == [] else 1)' ||
  fail "the stopped CYFR's file still had a holder: $stopped"
echo "the stopped CYFR: $stopped"

step "holders: none for a database file that is not there, which the read does not make"
UNMADE="$WORK/unmade/cyfr.db"
mkdir -p "${UNMADE%/*}"
unmade="$(cell_cyfr "$CELL" CYFR_DATABASE_PATH="$UNMADE" eval \
  'IO.puts("CYFR_LIVE_SLOTS=" <> JSON.encode!(Cyfr.Release.holders()))' |
  sed -n 's/^CYFR_LIVE_SLOTS=//p')" || true
[ "$unmade" = "[]" ] || fail "the holders of a database file that is not there were not none: ${unmade:-no answer}"
[ ! -e "$UNMADE" ] || fail "reading the holders made the database file $UNMADE"
echo "a database file that is not there: none, and the read made none"

step "schema: the stopped CYFR's fingerprint offline is the one its database records"
stopped_schema="$(schema_read "$CELL" eval)"
[ "$stopped_schema" = "$recorded" ] ||
  fail "the stopped CYFR's schema offline is $stopped_schema, the database records $recorded"
echo "the stopped CYFR's schema: $stopped_schema"

# The release's maintenance tasks through a cold `bin/cyfr eval`, on a file
# of their own beside the CYFR's: each reaches the file it is given and
# starts no application of CYFR's.
step "maintenance: a cold eval reads, makes, marks, audits and re-seals a file of its own, starting no CYFR application"
MADE="$CELL/made/cyfr.db"
cold="$(cell_cyfr "$CELL" CYFR_DATABASE_PATH="$MADE" eval '
[] = Cyfr.Release.holders()
:ok = Cyfr.Release.migrate()
[] = Cyfr.Release.holders()
:ok = Cyfr.Release.mark_restore()
[] = Cyfr.Release.holders()
# The marker is in the file made, read on a repo of its own.
{:ok, restore_id} =
  Arca.Instance.on_own_repo(System.fetch_env!("CYFR_DATABASE_PATH"), fn _repo ->
    Arca.ServerMetaStorage.get("restore_pending")
  end)
[{_id, {:ok, %{}}}] = Map.to_list(Cyfr.Release.cipher_audit())
# As README runs it: no dry run.
[{_id, {:ok, %{dry_run: false}}}] = Map.to_list(Cyfr.Release.rotate_cipher_keys())
[] = Cyfr.Release.holders()
started = Enum.map(Application.started_applications(), &elem(&1, 0))
[] = Enum.filter(started, &(&1 in [:prima, :arca, :sanctum, :cyfr]))
IO.puts("COLD_RESTORE_ID=" <> restore_id)')"
declared="$(printf '%s\n' "$cold" | sed -n 's/^CYFR_RESTORE_ID=[A-Za-z0-9_-]*://p')"
cold="$(printf '%s\n' "$cold" | sed -n 's/^COLD_RESTORE_ID=//p')"
[[ "$cold" =~ ^rst_ ]] || fail "the cold eval's maintenance did not run through: ${cold:-no answer}"
[ "$declared" = "$cold" ] || fail "mark_restore/0 printed ${declared:-no declaration}, the file holds $cold"
[ -f "$MADE" ] || fail "migrate/0 made no file at $MADE"
echo "made, marked ($cold, read back from $MADE), audited and re-sealed $MADE with no CYFR application started"

step "a CYFR given a domain address gives out the https origin that name implies, and keeps its private address"
ADDRESS="$WORK/address"
cell_new "$ADDRESS"
cell_hostname "$ADDRESS" cyfr.example.com
server_start "$ADDRESS"
home="$(cell_cyfr "$ADDRESS" rpc '[instance] = Cyfr.Instances.open_instances(); IO.puts("CYFR_HOME=" <> Sanctum.shared_address(instance))' | sed -n 's/^CYFR_HOME=//p' | tail -1)"
[ "$home" = "https://cyfr.example.com" ] ||
  fail "the CYFR given cyfr.example.com gives out '$home', not https://cyfr.example.com"
echo "Sanctum.shared_address(instance) -> $home"
# The private address its tunnel key names, whatever its browser address.
private="$(private_of "$ADDRESS")" || fail "the CYFR's .env holds no tunnel key the first run minted, or no port"
loopback="$(cell_cyfr "$ADDRESS" rpc '[instance] = Cyfr.Instances.open_instances(); IO.puts("CYFR_PRIVATE=" <> Sanctum.address(instance, :loopback))' | sed -n 's/^CYFR_PRIVATE=//p' | tail -1)"
[ "$loopback" = "$private" ] ||
  fail "the CYFR's loopback listener is at '$loopback', not its private address $private"
echo "Sanctum.address(instance, :loopback) -> $loopback"
# The listener its TLS front forwards to, as a front forwards.
proxied="$(curl -sS -m 10 -o "$ADDRESS/proxied.json" -w '%{http_code}' \
  -H 'host: cyfr.example.com' -H 'x-forwarded-proto: https' -H 'x-forwarded-for: 127.0.0.1' \
  "http://127.0.0.1:$(cell_proxy_port "$ADDRESS")/api/health/ready")" || proxied="none"
[ "$proxied" = 200 ] || fail "the domain address's proxy listener answered readiness with $proxied, not 200"
echo "its proxy listener on 127.0.0.1:$(cell_proxy_port "$ADDRESS"): GET /api/health/ready -> 200 $(cat "$ADDRESS/proxied.json")"
server_stop "$ADDRESS"

# ---------------------------------------------------------------------------
# Case 2: a boot that raises is loud
# ---------------------------------------------------------------------------

step "a boot that raises exits non-zero and says why (the wildcard CORS allowlist)"
REFUSAL_LOG="$WORK/refusal.log"
set +e
cell_cyfr "$CELL" "CYFR_CORS_ALLOWED_ORIGINS=*" start >"$REFUSAL_LOG" 2>&1
status=$?
set -e

if [ "$status" -eq 0 ]; then
  echo "::error::the release booted with the wildcard CORS allowlist and authentication configured" >&2
  redact_log "$CELL" <"$REFUSAL_LOG" >&2 || echo "(the log could not be redacted, so it is not printed)" >&2
  exit 1
fi

if ! grep -q "CORS wildcard" "$REFUSAL_LOG"; then
  echo "::error::the refused boot did not name the CORS wildcard" >&2
  redact_log "$CELL" <"$REFUSAL_LOG" >&2 || echo "(the log could not be redacted, so it is not printed)" >&2
  exit 1
fi

echo "the boot exited $status, naming the wildcard:"
grep -o "FATAL: CORS wildcard.*" "$REFUSAL_LOG" | head -1

# ---------------------------------------------------------------------------
# Case 3: every boot refusal of the access vectors, and the bind a namespace
# shows the release refusing
# ---------------------------------------------------------------------------

ACCESS="$WORK/access"
ACCESS_REL="$WORK/access-release"
ACCESS_VECTORS="$ACCESS/vectors"

step "access: the release's own copy, which reads a vector's .env at its root"
# A release reads .env only at its own root (RELEASE_ROOT, which the
# release's script computes and no caller sets), so each vector's file is
# written into a copy of this run's own, never into the release the other
# cases and proofs share.
cp -a "$REL" "$ACCESS_REL"
mkdir -p "$ACCESS/home" "$ACCESS_VECTORS"
cp -R "$CELL/data" "$ACCESS/data"
cp -R "$ROOT/seed" "$ACCESS/seed"
echo "copied $REL to $ACCESS_REL"

ACCESS_COUNT="$(access_vectors "$ROOT/tests/fixtures/access.json" "$ACCESS_VECTORS")"
[ "$ACCESS_COUNT" -gt 0 ] || fail "the access vectors hold no boot refusal a release can be given"
# The copy holds the cell's keys, so it is as private as the .env it
# copies, whatever the umask.
(umask 077 && access_settings "$CELL/.env" "$ACCESS_VECTORS/strip" >"$ACCESS/.env")
chmod 0600 "$ACCESS/.env"
grep -q '^CYFR_SECRET_KEY_BASE=.' "$ACCESS/.env" || fail "the access case's settings lost the CYFR's key base"
grep -q '^CYFR_CRYPTO_KEYRING=.' "$ACCESS/.env" || fail "the access case's settings lost the CYFR's keyring"

step "access: $ACCESS_COUNT boot refusals, each the vector's FATAL sentence and a non-zero exit"
for vector in "$ACCESS_VECTORS"/*/; do
  vector="${vector%/}"
  name="$(cat "$vector/name")"
  sentence="$(cat "$vector/sentence")"
  set +e
  access_vector_boot "$vector" "$ACCESS_REL" "$ACCESS" >"$vector/boot.log" 2>&1
  status=$?
  set -e
  if ! boot_refused "$status" "$vector/boot.log" "$sentence"; then
    echo "----- the boot log of the vector '$name' -----" >&2
    redact_log "$ACCESS" <"$vector/boot.log" >&2 || echo "(the log could not be redacted, so it is not printed)" >&2
    fail "the vector '$name' did not refuse the boot with exit non-zero and '[Cyfr] FATAL: $sentence' (exit $status)"
  fi
  echo "refused, exit $status: $name"
done
rm -f "$ACCESS_REL/.env"

step "access: in a network namespace holding 172.16.230.2, a release with no browser address and without the assertion is refused that bind"
# The namespace is a container's of this run's own, with no network and
# CAP_NET_ADMIN, which adds a dummy interface holding the compose stack's
# loopback-listener address: unshare -r's uid map is what the host's
# AppArmor restriction on unprivileged user namespaces refuses, here and
# on the runner, and it stays as the host sets it. The release, this
# checkout's, runs in it as this user on the host's own /usr.
NS_ADDRESS=172.16.230.2
NS="$WORK/ns"
mkdir -p "$NS/home" "$NS/tmp"
cp "$ACCESS/.env" "$NS/.env"
cp -R "$CELL/data" "$NS/data"
cp -R "$ROOT/seed" "$NS/seed"
NS_HOLDER="$(docker run -d ${PROOF_RUN_PREFIX:+--name "${PROOF_RUN_PREFIX}cyfr-release-boot-$RUN_ID-ns"} --network none --cap-add NET_ADMIN --user 0 --hostname "$(hostname)" \
  -v /usr:/usr:ro -v /etc/ld.so.cache:/etc/ld.so.cache:ro -v "$ROOT:$ROOT:ro" -v "$WORK:$WORK" \
  debian:trixie-slim sleep infinity)" || fail "no container could hold the namespace"
docker exec "$NS_HOLDER" sh -c "ip link add cyfrdummy0 type dummy && ip addr add $NS_ADDRESS/24 dev cyfrdummy0 &&
  ip link set cyfrdummy0 up && ip link set lo up" ||
  fail "no dummy interface could hold $NS_ADDRESS in the namespace (the kernel's dummy network interface is needed)"
docker exec "$NS_HOLDER" ip -4 -o addr show dev cyfrdummy0 | grep -q " $NS_ADDRESS/24 " ||
  fail "the namespace's dummy interface does not hold $NS_ADDRESS"
docker exec -u "$(id -u):$(id -g)" "$NS_HOLDER" python3 -I -c '
import socket, sys
s = socket.socket()
s.bind((sys.argv[1], int(sys.argv[2])))
s.listen()
print("bound", s.getsockname())' "$NS_ADDRESS" "$PORT" ||
  fail "this user cannot bind $NS_ADDRESS:$PORT in the namespace, so a refusal there would prove nothing"
echo "the namespace holds $NS_ADDRESS on a dummy interface, which this user binds"

# The bind's sentence, the vectors' own.
NS_SENTENCE="$(python3 -I -c '
import json, sys
for v in json.load(open(sys.argv[1]))["boot"]:
    r = v.get("refusal")
    if r and r["code"] == "access_bind_not_loopback" and r["payload"].get("address") == sys.argv[2]:
        print(r["sentence"]); break' "$ROOT/tests/fixtures/access.json" "$NS_ADDRESS")"
[ -n "$NS_SENTENCE" ] || fail "the access vectors hold no refusal of a bind to $NS_ADDRESS"

# The release in the namespace: cell `$NS`'s environment, no browser address
# with builds off binding the namespace's address, and `$@`'s NAME=value
# words, then the release's command; its output on stdout.
ns_cyfr() {
  local words=()
  while [ $# -gt 0 ] && [[ "$1" == [A-Z]*=* ]]; do
    words+=("$1")
    shift
  done
  cell_env "$NS" CYFR_BROWSER=none CYFR_BIND_ADDRESS="$NS_ADDRESS" CYFR_LOCUS_BUILDS_KEY= \
    RELEASE_TMP="$NS/tmp" RELEASE_DISTRIBUTION=none \
    ${words[@]+"${words[@]}"} env >"$NS/container.env"
  docker exec -u "$(id -u):$(id -g)" -w "$NS" --env-file "$NS/container.env" "$NS_HOLDER" \
    timeout -k "$BOOT_KILL_AFTER" "$BOOT_DEADLINE" "$REL/bin/cyfr" "$@"
}

set +e
ns_cyfr start >"$NS/refused.log" 2>&1
status=$?
set -e
if ! boot_refused "$status" "$NS/refused.log" "$NS_SENTENCE"; then
  redact_log "$NS" <"$NS/refused.log" >&2 || echo "(the log could not be redacted, so it is not printed)" >&2
  fail "the release bound $NS_ADDRESS with no browser address and without the assertion, or refused it otherwise (exit $status)"
fi
echo "refused, exit $status: $(grep -oF -- "[Cyfr] FATAL: $NS_SENTENCE" "$NS/refused.log" | head -1)"

set +e
ns_cyfr CYFR_LOCAL_INGRESS_ASSERTED=true eval 'IO.puts("CYFR_RELEASE_CONFIGURED")' >"$NS/asserted.log" 2>&1
status=$?
set -e
if [ "$status" -ne 0 ] || ! grep -qx 'CYFR_RELEASE_CONFIGURED' "$NS/asserted.log"; then
  redact_log "$NS" <"$NS/asserted.log" >&2 || echo "(the log could not be redacted, so it is not printed)" >&2
  fail "with the compose file's assertion in its environment, the release in the namespace did not configure (exit $status)"
fi
echo "with CYFR_LOCAL_INGRESS_ASSERTED=true in its environment, the same release configures for $NS_ADDRESS"
docker rm -f "$NS_HOLDER" >/dev/null
NS_HOLDER=""

# ---------------------------------------------------------------------------
# Case 4: a backup of the four parts, restored and booted elsewhere
# ---------------------------------------------------------------------------

step "a CYFR of its own, with its keyring kept apart from its deployment file"
ORIGIN="$WORK/origin"
cell_new "$ORIGIN"
# The database file in a directory of its own, so it is a part apart from
# the storage root.
mkdir -p "$ORIGIN/db"
# Before the cell's first boot, its keyring leaves the deployment file for
# a file of its own, so the two are parts apart.
sed -i 's/^CYFR_CRYPTO_KEYRING=.*/CYFR_CRYPTO_KEYRING=/' "$ORIGIN/.env"
printf '{"primary":"k1","keys":{"k1":"%s"}}' "$(openssl rand -base64 32 | tr -d '\n')" >"$ORIGIN/keyring.json"

server_start "$ORIGIN"
# The first boot of a database records its keyring's fingerprint; the
# copy's boot must match it rather than record one.
grep -q "Recorded the crypto keyring fingerprint" "$ORIGIN/boot.log" ||
  fail "the CYFR's first boot did not record its keyring fingerprint"
person="$(server_fixture "$ORIGIN" person release-boot-backup)"
[ -n "$person" ] || fail "the fixture signed nobody in"
user_id="$(field "$person" user_id)"
token="$(field "$person" token)"
LOG_SECRETS+=("$token")

TINCTURE_DIR="$WORK/tincture"
mkdir -p "$TINCTURE_DIR"
cat >"$TINCTURE_DIR/cyfr-manifest.json" <<'JSON'
{"name": "backup-proof", "version": "1.0.0", "publisher": "local",
 "tincture": {"entry": "index.html"}}
JSON
echo '<!doctype html><html><head></head><body>the backup proof tincture</body></html>' >"$TINCTURE_DIR/index.html"
tincture="$(server_fixture "$ORIGIN" tincture "$user_id" "$TINCTURE_DIR" backup-proof)"
[ -n "$tincture" ] || fail "the fixture published no tincture"
thread_id="$(field "$(server_fixture "$ORIGIN" thread "$user_id" "the backup proof thread")" thread_id)"
# An entry of the person's, for the marked restore to block.
server_fixture "$ORIGIN" vault "$token" restore-proof api_key backup-proof-value >/dev/null ||
  fail "the fixture wrote no vault entry"
LOG_SECRETS+=("backup-proof-value")
# The person's API key, made on the API Keys page's path: what their client
# presents to /mcp.
key="$(field "$(server_fixture "$ORIGIN" key "$token" release-boot)" key)"
[ -n "$key" ] || fail "the fixture made no API key"
LOG_SECRETS+=("$key")
# A standing allow of the person's, for the marked restore to delete: the
# shipped OpenAI reagent may reach its host for the person's own runs, as
# the line card's "Always" leaves it, through the console's own path.
line="http api.openai.com"
standing="$(server_fixture "$ORIGIN" console "$token" question.set \
  "{\"publisher\":\"local\",\"name\":\"openai\",\"line\":\"$line\",\"declaration_digest\":\"$(printf '%s' "$line" | sha256sum | cut -d' ' -f1)\",\"standing\":{\"effect\":\"allow\",\"until\":null,\"caller\":\"person\"}}")"
printf '%s' "$standing" | grep -q '"ok"' || fail "the person's standing allow was not written: $standing"
allow_id="$(field "$standing" ok id)"
[ -n "$allow_id" ] || fail "the person's standing allow answered no id: $standing"
# The standing answer `$allow_id` as cell `$1` holds it: its id, athanor,
# publisher, name, line, caller, effect and `always` for no until; `none`
# when no row has that id.
allow_row() {
  cell_cyfr "$1" rpc \
    "[instance] = Cyfr.Instances.open_instances()
    row = Arca.Instance.bind(instance, fn -> Arca.Repo.get(Arca.Schemas.QuestionAnswer, \"$allow_id\") end)
    text = if row, do: Enum.join([row.id, row.athanor_id, row.publisher, row.name, row.line, row.caller, row.effect, row.until || \"always\"], \" \"), else: \"none\"
    IO.puts(\"ALLOW=\" <> text)" |
    sed -n 's/^ALLOW=//p'
}

athanor_id="$(field "$person" athanor_id)"
echo "the CYFR holds backup-proof, $thread_id, the vault entry restore-proof and a standing allow"

# The tincture page as the person's session opens it, under an asset
# credential minted from that session on the cell `$2`, the thread's
# events as the console replays them for the person, and the person's key
# over /mcp, which lists itself.
serves() {
  local what="$1" cell="$2"
  local page status tincture_path
  tincture_path="$(field "$(server_fixture "$cell" page "$token" backup-proof)" path)"
  [ -n "$tincture_path" ] || fail "$what: no asset credential was minted from the person's session"
  # The path carries the credential: no log shows it, nor does this one.
  LOG_SECRETS+=("$tincture_path")
  status="$(curl -sS -m 30 -o "$WORK/page" -w '%{http_code}' "http://127.0.0.1:$PORT$tincture_path")" ||
    fail "$what: the tincture's page did not answer"
  # A refusal's body is the error's JSON, its code and message.
  [ "$status" = 200 ] ||
    fail "$what: the tincture's page was not served to the person: $status $(head -c 300 "$WORK/page")"
  page="$(cat "$WORK/page")"
  case "$page" in
    *"the backup proof tincture"*) echo "$what: GET the page under its asset credential -> the tincture's page" ;;
    *) fail "$what: the page under its asset credential answered without the tincture's page" ;;
  esac

  local answer
  answer="$(server_fixture "$cell" console "$token" thread.events "{\"thread\":\"$thread_id\"}")" ||
    fail "$what: the thread was not served on the console"
  # The replay from the start: the thread's one message, and the cursor
  # at its seq.
  if printf '%s' "$answer" | python3 -c '
import json, sys
events = json.load(sys.stdin)["ok"]
messages = events["messages"]
sys.exit(0 if events["thread"] == sys.argv[1]
         and [m["content"] for m in messages] == ["the backup proof thread"]
         and events["cursor"] == messages[-1]["seq"] else 1)' "$thread_id"; then
    echo "$what: thread.events on the console -> the thread's message"
  else
    fail "$what: thread.events answered without the message: $answer"
  fi

  # The person's key over /mcp: it lists itself.
  status="$(mcp_status)" || fail "$what: /mcp did not answer"
  [ "$status" = 200 ] && python3 -c '
import json, sys
result = json.load(open(sys.argv[1]))["result"]
keys = json.loads(result["content"][0]["text"])["keys"]
sys.exit(0 if not result["isError"] and "release-boot" in [k["name"] for k in keys] else 1)' "$WORK/mcp" ||
    fail "$what: key.list under the person's key answered $status $(head -c 300 "$WORK/mcp")"
  echo "$what: key.list over /mcp under the person's key -> the key itself"
}

# What `$1` answers to the person's key over /mcp: the HTTP status of a
# `key.list` call, its body in $WORK/mcp.
mcp_status() {
  local body
  body='{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"key","arguments":{"action":"list"},"_meta":{"io.modelcontextprotocol/protocolVersion":"2026-07-28","io.modelcontextprotocol/clientInfo":{"name":"release-boot","version":"0"},"io.modelcontextprotocol/clientCapabilities":{}}}}'
  curl -sS -m 30 -o "$WORK/mcp" -w '%{http_code}' -X POST "http://127.0.0.1:$PORT/mcp" \
    -H "authorization: Bearer $key" -H 'content-type: application/json' \
    -H 'accept: application/json, text/event-stream' -H 'mcp-protocol-version: 2026-07-28' \
    -H 'mcp-method: tools/call' -H 'mcp-name: key' -d "$body"
}
serves "the CYFR" "$ORIGIN"

step "the namespace cache keeps its shipped lifetime whatever :namespace_cache_ttl_ms says"
# The person's namespace recorded, as a registry answer records it, then
# looked up with `:namespace_cache_ttl_ms` set to 0 in the running release,
# which compiles that test seam out (tests/release-boot/test_seams.exs holds
# the others): a build that read the key would cache nothing.
cached="$(cell_cyfr "$ORIGIN" rpc '
  [instance] = Cyfr.Instances.open_instances()

  Arca.Instance.bind(instance, fn ->
    {:ok, user} = Sanctum.Tenancy.Users.get(instance, "'"$user_id"'")
    {:ok, _} = Sanctum.Tenancy.Users.set_namespace(instance, user, "release-boot-backup")
    key = {:namespace_slug, "'"$user_id"'"}
    Application.put_env(:sanctum, :namespace_cache_ttl_ms, 0)
    :ok = Sanctum.Namespace.invalidate(instance, "'"$user_id"'")
    {:ok, slug} = Sanctum.Namespace.lookup_status(instance, "'"$user_id"'")
    IO.puts("CYFR_NAMESPACE_CACHED=" <> to_string(Sanctum.CyfrCache.get(instance, key) == {:ok, slug}))
    Application.delete_env(:sanctum, :namespace_cache_ttl_ms)
  end)' |
  sed -n 's/^CYFR_NAMESPACE_CACHED=//p' | tail -1)"
[ "$cached" = true ] ||
  fail "the release did not cache $user_id's namespace for its shipped lifetime with the seam's key set to 0 (answered '$cached')"
echo "the namespace cache keeps its shipped lifetime whatever :namespace_cache_ttl_ms says"

step "the CYFR stopped, its four parts copied to a fresh location"
server_stop
COPY="$WORK/copy"
mkdir -p "$COPY/home"
cp -R "$ORIGIN/data" "$COPY/data"
cp "$ORIGIN/keyring.json" "$COPY/keyring.json"
cp "$ORIGIN/.env" "$COPY/.env"
# The seed tree is install media, not the cell's: the copy gets the release's.
cp -R "$ROOT/seed" "$COPY/seed"
cp -R "$ORIGIN/db" "$COPY/db"
# The origin goes, its database file and storage root, so a copy that
# still reached either could not pass.
rm -rf "$ORIGIN"
echo "copied: the database file, the storage root, keyring.json and .env"

step "the copy boots, passing both fingerprints"
server_start "$COPY"
if grep -q "Recorded the crypto keyring fingerprint\|Accepted a different crypto keyring" "$COPY/boot.log"; then
  fail "the copy's boot recorded a keyring fingerprint anew instead of matching the one the CYFR recorded"
fi
echo "GET /api/health/ready -> 200 $(cat "$COPY/ready.json")"
serves "the copy" "$COPY"
# The allow the person gave before the backup, as the copy holds it: the
# row of its id, whole (`allow_row`), which the marked restore must delete.
held_allow="$(allow_row "$COPY")"
[ "$held_allow" = "$allow_id $athanor_id local openai http api.openai.com person allow always" ] ||
  fail "the copy does not hold the person's standing allow as given: ${held_allow:-unread}"
echo "the copy holds the person's standing allow $allow_id"
server_stop

# ---------------------------------------------------------------------------
# Case 5: the same backup, declared restored
# ---------------------------------------------------------------------------

step "the copy, stopped, declared restored as cyfr restore declares one"
# The restore id of the copy's one CYFR, read from the declaration's lines
# (tests/fixtures/restore_barrier.json): its one line and the count 1.
declare_copy() {
  local out
  out="$(cell_cyfr "$COPY" eval 'Cyfr.Release.mark_restore()')" || fail "mark_restore/0 failed: $out"
  printf '%s\n' "$out" | grep -qx 'CYFR_RESTORE_DECLARED=1' || fail "mark_restore/0 did not count one CYFR: $out"
  printf '%s\n' "$out" | sed -n 's/^CYFR_RESTORE_ID=[A-Za-z0-9_-]*:\(rst_[A-Za-z0-9_-]*\)$/\1/p'
}
marked="$(declare_copy)"
[ -n "$marked" ] || fail "mark_restore/0 printed no restore id"
again="$(declare_copy)"
[ "$again" = "$marked" ] || fail "a second mark declared another restore: $again, not $marked"
echo "declared restore $marked"

step "the marked copy boots, consuming the marker before its gate opens"
server_start "$COPY"
grep -q "declared restore $marked applied" "$COPY/boot.log" ||
  fail "the boot log does not report the declared restore applied"
echo "GET /api/health/ready -> 200 $(cat "$COPY/ready.json")"

status="$(mcp_status)" || fail "/mcp did not answer"
[ "$status" = 401 ] ||
  fail "the pre-backup key was not refused after a declared restore: $status $(head -c 300 "$WORK/mcp")"
echo "the pre-backup key, suspended: POST /mcp -> 401"

# The person's pre-backup session, on the console, the door a session comes
# in by: the restore retired it, so the console's call establishes nobody
# and answers nothing (`fixture_raised` names where it stopped).
refused_console="$(server_fixture "$COPY" console "$token" session.whoami '{}' 2>"$WORK/console.err")" ||
  refused_console=""
[ -z "$refused_console" ] && fixture_raised "$WORK/console.err" | grep -q "MatchError" ||
  fail "the pre-backup session acted on the console after a declared restore: ${refused_console:-$(fixture_raised "$WORK/console.err")}"
echo "the pre-backup session: refused on the console"

read_entry="$(cell_cyfr "$COPY" rpc \
  "[instance] = Cyfr.Instances.open_instances()
  read = Arca.Instance.bind(instance, fn -> Sanctum.VaultReader.unseal_disclosed(instance, \"$athanor_id\", \"restore-proof\") end)
  IO.puts(\"VAULT=\" <> inspect(read))" |
  sed -n 's/^VAULT=//p')"
[ "$read_entry" = '{:error, {:entry_unavailable, "needs_reauth"}}' ] ||
  fail "the vault entry was read after a declared restore: $read_entry"
echo "the vault entry restore-proof: $read_entry"

left_allow="$(allow_row "$COPY")"
[ "$left_allow" = none ] || fail "the person's standing allow stands after a declared restore: ${left_allow:-unread}"
echo "the person's standing allow $allow_id: gone"
server_stop

step "a second boot of the restored copy finds no marker and applies nothing"
# The server log grows across a cell's boots: only this boot's lines count.
seen="$(wc -l <"$COPY/boot.log")"
server_start "$COPY"
if tail -n +"$((seen + 1))" "$COPY/boot.log" | grep -q "declared restore"; then
  fail "the second boot applied a declared restore again"
fi
server_stop

# The switch the sandboxed suite turns the boot's database checks off with
# (`config/test.exs`), handed to the release at start-up as `sys.config` or
# `ERL_AFLAGS` could hand it. It is a test seam (`Prima.TestSeam.value/2`),
# which a release compiles out: the boots below still check the keyring and
# the schema.
SUITE_DATABASE_CHECKS="-cyfr database_checks_enabled false"

# `$1`'s boot under the refusal deadline, its log in `$2`, with the
# suite's switch and the rest of the arguments as overrides: it must stop on
# its own, non-zero, naming `$3` after `$4`. 124 and 137 are the deadline's.
refused_with_suite_switch() {
  local cell="$1" log="$2" sentence="$3" prefix="$4" status
  shift 4
  set +e
  cell_env "$cell" ERL_AFLAGS="$SUITE_DATABASE_CHECKS" "$@" \
    timeout -k "$BOOT_KILL_AFTER" "$BOOT_DEADLINE" "$REL/bin/cyfr" start >"$log" 2>&1
  status=$?
  set -e
  if [ "$status" -eq 0 ] || [ "$status" -eq 124 ] || [ "$status" -eq 137 ]; then
    echo "::error::the release did not refuse on its own (exit $status; 124 and 137 are the deadline's)" >&2
    redact_log "$cell" <"$log" >&2 || echo "(the log could not be redacted, so it is not printed)" >&2
    exit 1
  fi
  if ! grep -qF -- "$prefix" "$log" || ! grep -qF -- "$sentence" "$log"; then
    echo "::error::the refused boot did not say: $sentence" >&2
    redact_log "$cell" <"$log" >&2 || echo "(the log could not be redacted, so it is not printed)" >&2
    exit 1
  fi
  echo "the boot exited $status:"
  grep -oF -- "$sentence" "$log" | head -1
}

step "a keyring other than the one the database was sealed with is refused, with the suite's database-checks switch handed to the release"
# The copy's own keyring is set aside for one boot and a fresh one stands
# in its place; the next case boots with its own again.
mv "$COPY/keyring.json" "$COPY/keyring.json.own"
printf '{"primary":"k1","keys":{"k1":"%s"}}' "$(openssl rand -base64 32 | tr -d '\n')" >"$COPY/keyring.json"
refused_with_suite_switch "$COPY" "$WORK/keyring-refused.log" \
  "the crypto keyring is not the one this database was sealed with" "[Cyfr] FATAL: "
mv "$COPY/keyring.json.own" "$COPY/keyring.json"

step "a release handed the test permission refuses to boot"
# Arca, Sanctum and the host each compile the permission in
# (`Prima.TestSeam.value/2`) and record it in their own compile-time
# environment, which tests/release-boot/test_seams.exs reads: a release
# handed another value at start-up stops before any application starts.
refused_with_suite_switch "$COPY" "$WORK/permission-refused.log" \
  "has a different value set for key :test_seams_permitted during runtime compared to compile time" \
  "ERROR! the application " "ERL_AFLAGS=-prima test_seams_permitted true"

# ---------------------------------------------------------------------------
# Case 5b: the same copy, its database built from another version of the
# schema
# ---------------------------------------------------------------------------

step "a database built from another version of the schema is refused as that, before anything reads a row it lacks"
# The copy's database is made what an older release's is: the recorded
# fingerprint is another release's, and a column of the lease's row
# (leases.release) is gone. The schema check precedes every read of the
# file's rows, the settings' among them, so the boot reports the database
# to recreate, never a store it could not read. The boot runs under the
# refusal deadline: a release that does not stop on its own is no refusal
# (`boot_refused`'s rule on 124 and 137).
staled="$(cell_cyfr "$COPY" eval '[d] = Cyfr.Instances.Configured.held()
{:ok, :ok} = Arca.Instance.Offline.with_file(Cyfr.Instances.Description.target(d), d.id, fn instance, _slot ->
  :ok = Arca.ServerMetaStorage.compare_and_put(instance, Arca.SchemaFingerprint.key(), Arca.SchemaFingerprint.current(), "an-older-schema")
  %{} = Arca.Repo.query!("ALTER TABLE leases DROP COLUMN release")
  :ok
end); IO.puts("STALE_SCHEMA=ok")' | grep -c '^STALE_SCHEMA=ok' || true)"
[ "$staled" = 1 ] || fail "the copy's database could not be made an older schema's"

# Handed the suite's database-checks switch too: the schema check still
# runs.
STALE_LOG="$WORK/stale.log"
STALE_SENTENCE="was built from a different schema (an-older-schema)"
refused_with_suite_switch "$COPY" "$STALE_LOG" "$STALE_SENTENCE" "[Arca] FATAL: " CYFR_LOG_LEVEL=info

if grep -q "platform settings could not be read" "$STALE_LOG"; then
  echo "::error::the settings read the database before the schema check refused it" >&2
  redact_log "$COPY" <"$STALE_LOG" >&2 || echo "(the log could not be redacted, so it is not printed)" >&2
  exit 1
fi

# ---------------------------------------------------------------------------
# Case 6: the storage reserve, on a filesystem that fills
# ---------------------------------------------------------------------------

# The reserve's size and the limited filesystem's: room for the schema and
# the reserve, filled below the mark after.
RESERVE_BYTES=$((64 * 1024 * 1024))
RESERVE_FS_SIZE=512m

# The bytes an unprivileged writer may still use under `$1`, as the
# reserve reads them (statvfs's available blocks).
free_bytes() {
  local blocks size
  read -r blocks size < <(stat -f -c '%a %S' "$1") || fail "no free space reading for $1"
  echo $((blocks * size))
}

# A tmpfs of RESERVE_FS_SIZE owned by this user at cell `$1`'s data
# directory, held by a container of this user's whose root this user may
# enter and in which the cell runs: the host's own `/usr`, this checkout
# and the run's scratch directory, the host's network and name. The
# container's id is in RESERVE_HOLDER, which the cleanup removes, and the
# tmpfs's path from the host in LIMITED.
reserve_holder() {
  local mount="$1/data" pid
  RESERVE_HOLDER="$(docker run -d ${PROOF_RUN_PREFIX:+--name "${PROOF_RUN_PREFIX}cyfr-release-boot-$RUN_ID-reserve"} --user "$(id -u):$(id -g)" \
    --tmpfs "$mount:size=$RESERVE_FS_SIZE,uid=$(id -u),gid=$(id -g),mode=0700" \
    --hostname "$(hostname)" --network host -v /usr:/usr:ro -v /etc/ld.so.cache:/etc/ld.so.cache:ro \
    -v "$ROOT:$ROOT:ro" -v "$WORK:$WORK" debian:trixie-slim sleep infinity)" ||
    fail "no container could hold the reserve case's filesystem"
  pid="$(docker inspect -f '{{.State.Pid}}' "$RESERVE_HOLDER")"
  [ -n "$pid" ] && [ "$pid" != 0 ] || fail "the reserve case's container is not running"
  LIMITED="/proc/$pid/root$mount"
  [ -w "$LIMITED" ] || fail "the reserve case's filesystem is not this user's to write: $LIMITED"
}

# What the reserve case asks of the running cell, evaluated in it by
# `bin/cyfr rpc` (`cell_fixture`): every change goes through the gate,
# a fresh confirmation is given by the device the release fixture's
# hello paired with the person (its `device_confirm`, which alone reads
# that device's seed from this cell and answers the CYFR's `confirm`
# request with its key), and each command answers one `RESERVE=` line.
RESERVE_FIXTURE="$WORK/reserve.exs"
cat >"$RESERVE_FIXTURE" <<'ELIXIR'
fn args ->
  # The one CYFR the cell has open, which every command binds to.
  [instance] = Cyfr.Instances.open_instances()

  Arca.Instance.bind(instance, fn ->
    import Ecto.Query, only: [from: 2]

    answer = fn map -> "RESERVE=" <> Jason.encode!(map) end
    call = fn ctx, tool, args -> Sanctum.Gate.call_external(tool, ctx, args) end

    case args do
      ["device", token] ->
        # The device the person's hello paired with them.
        {:ok, ctx} = Sanctum.Caller.establish(instance, {:session, token}, entry: :loopback, via: :screen)

        [client_id] =
          Arca.Repo.all(
            from(c in Arca.Schemas.PairedClient,
              where: c.user_id == ^ctx.user_id and c.source_kind == "device_cert" and c.standing == "active",
              select: c.id
            )
          )

        answer.(%{client_id: client_id})

      ["remove", root, token, client_id] ->
        {:ok, ctx} = Sanctum.Caller.establish(instance, {:session, token}, entry: :loopback, via: :screen)
        remove = %{"action" => "remove", "client_id" => client_id}

        {:error, {:confirmation_required, %{id: id}}} = call.(ctx, "pairing", remove)
        ref = Prima.Confirmation.ref(id)

        # The list answers only records of an authority-reducing change.
        {:ok, %{confirmations: [%{ref: ^ref}]}} =
          call.(ctx, "confirmation", %{"action" => "pending"})

        {release_fixture, _binding} =
          Code.eval_file(Path.join(root, "tests/release-boot/fixture.exs"))

        "FIXTURE=" <> confirmed = release_fixture.(["device_confirm", ref])
        %{"ok" => %{"state" => "confirmed"}} = Jason.decode!(confirmed)

        {:ok, %{standing: standing}} = call.(%{ctx | confirmation_id: id}, "pairing", remove)
        answer.(%{standing: standing})

      ["note", token] ->
        {:ok, ctx} = Sanctum.Caller.establish(instance, {:session, token}, entry: :loopback, via: :screen)

        case call.(ctx, "notes", %{"action" => "keep", "name" => "reserve", "content" => "a note"}) do
          {:ok, _kept} -> answer.(%{note: "kept"})
          {:error, %Prima.Refusal{reason: reason}} -> answer.(%{note: inspect(reason)})
          {:error, reason} -> answer.(%{note: inspect(reason)})
        end

      ["state"] ->
        answer.(%{state: Arca.StorageReserve.state(instance)})

      ["standing", client_id] ->
        answer.(%{standing: Arca.Repo.get!(Arca.Schemas.PairedClient, client_id).standing})
    end
  end)
end
ELIXIR

reserve() { cell_fixture "$RESERVE" "$RESERVE_FIXTURE" RESERVE "$@"; }

# The latch as the running cell reads it, waited for to read `$1` across
# the monitor's 5 s polls.
reserve_awaits() {
  local want="$1" state="" closes=$((SECONDS + 60))
  while [ "$SECONDS" -lt "$closes" ]; do
    state="$(field "$(reserve state)" state)" || state=""
    [ "$state" = "$want" ] && return 0
    sleep 2
  done
  fail "the storage reserve did not read $want within 60 s: ${state:-no answer}"
}

# Start and stop the reserve case's cell: in the container holding its
# data directory, under the environment the host's would run with, its
# database file moved onto that directory's filesystem, where the
# reserve's directory defaults to, and the cell's own directory on the
# host, which the container shares the network of.
reserve_start() {
  local mark closes
  cell_directory_start "$RESERVE"
  mark="$( [ -f "$RESERVE/boot.log" ] && wc -l <"$RESERVE/boot.log" || echo 0)"
  cell_env "$RESERVE" CYFR_DATABASE_PATH="$RESERVE/data/cyfr.db" RELEASE_TMP="$RESERVE/tmp" \
    env >"$RESERVE/container.env"
  docker exec -d -w "$RESERVE" --env-file "$RESERVE/container.env" "$RESERVE_HOLDER" \
    bash -c 'exec "$0" start >>"$1" 2>&1' "$REL/bin/cyfr" "$RESERVE/boot.log" ||
    fail "the reserve case's CYFR could not be started in its container"
  closes=$((SECONDS + READY_TIMEOUT))
  until curl -fsS -m 5 -o "$RESERVE/ready.json" "http://127.0.0.1:$PORT/api/health/ready" 2>/dev/null; do
    if tail -n "+$((mark + 1))" "$RESERVE/boot.log" | grep -q "Kernel pid terminated\|Application cyfr exited\|application_start_failure"; then
      fail "the reserve case's server exited while booting"
    fi
    [ "$SECONDS" -lt "$closes" ] || fail "the reserve case's CYFR did not answer readiness within $READY_TIMEOUT s"
    sleep 1
  done
}

reserve_stop() {
  local closes=$((SECONDS + 60))
  cell_cyfr "$RESERVE" stop >/dev/null 2>&1 || fail "the reserve case's CYFR did not take its stop"
  while curl -fsS -m 2 -o /dev/null "http://127.0.0.1:$PORT/api/health" 2>/dev/null; do
    [ "$SECONDS" -lt "$closes" ] || fail "the reserve case's CYFR outlived its stop"
    sleep 1
  done
  cell_directory_stop "$RESERVE"
}

step "the storage reserve: a server on a size-limited filesystem"
RESERVE="$WORK/reserve"
cell_new "$RESERVE"
mkdir -p "$RESERVE/tmp"
reserve_holder "$RESERVE"
echo "CYFR_STORAGE_RESERVE_BYTES=$RESERVE_BYTES" >>"$RESERVE/.env"

reserve_start
[ "$(field "$(reserve state)" state)" = ok ] || fail "the CYFR did not boot holding its reserve"
[ "$(stat -c %s "$LIMITED/cyfr-storage-reserve")" = "$RESERVE_BYTES" ] ||
  fail "the CYFR did not preallocate its reserve file of $RESERVE_BYTES bytes"
echo "booted ok, holding a reserve file of $RESERVE_BYTES bytes"

reserve_person="$(server_fixture "$RESERVE" person release-boot-reserve)"
[ -n "$reserve_person" ] || fail "the fixture signed nobody in"
reserve_token="$(field "$reserve_person" token)"
LOG_SECRETS+=("$reserve_token")
client_id="$(field "$(reserve device "$reserve_token")" client_id)" ||
  fail "the person's setup paired no device"
echo "the person's setup paired $client_id"

step "the filesystem filled below the mark: the CYFR latches depleted and frees its reserve"
free="$(free_bytes "$LIMITED")"
fill=$((free - RESERVE_BYTES + 8 * 1024 * 1024))
[ "$fill" -gt 0 ] || fail "the limited filesystem is already below the mark: $free bytes free"
fallocate -l "$fill" "$LIMITED/filler" || fail "the limited filesystem could not be filled"
echo "free before the fill: $free bytes; after: $(free_bytes "$LIMITED") bytes"
reserve_awaits depleted
[ ! -e "$LIMITED/cyfr-storage-reserve" ] || fail "the depleted server kept its reserve file"
before="$(free_bytes "$LIMITED")"
echo "depleted, the reserve file freed: $before bytes free"

note="$(field "$(reserve note "$reserve_token")" note)"
[ "$note" = "{:unavailable, :storage_reserve}" ] || fail "a note write was not refused: $note"
echo "notes.keep -> $note"

standing="$(field "$(reserve remove "$ROOT" "$reserve_token" "$client_id")" standing)" ||
  fail "the device's removal did not complete while depleted"
[ "$standing" = removed ] || fail "the removal answered $standing"
after="$(free_bytes "$LIMITED")"
echo "pairing.remove, confirmed by the device's answer to its request -> $standing; it spent $((before - after)) bytes of the reserve"

step "the depleted server restarted: still depleted, the removal still there"
reserve_stop
reserve_start
[ "$(field "$(reserve state)" state)" = depleted ] || fail "the restart reopened ordinary admission"
[ "$(field "$(reserve standing "$client_id")" standing)" = removed ] ||
  fail "the removal is not there after the restart"
echo "restarted depleted; $client_id is removed"
reserve_stop
docker rm -f "$RESERVE_HOLDER" >/dev/null
RESERVE_HOLDER=""

step "the cyfr release boots on a fresh database file, migrates it itself, answers at the address its CYFR_BROWSER implies, serves its sign-in page, refuses loudly, refuses every access setting the vectors refuse and a bind no assertion covers, restores from its backup, consumes a declared restore, refuses a database another schema built before reading it and keeps its storage reserve"

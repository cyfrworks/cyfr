#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
#
# The Compose proof: docker-compose.yml brought up as a project of its own by
# the `cyfr` command line built from this tree, with `cyfrd` and `cyfr-teller`
# from the image Dockerfile makes, Caddy, the Tailscale stand-in
# (tests/compose-proof/tailscale-standin/, which certifies no Tailscale
# binary; tests/tailnet-real/run.sh is the real tailnet's run), and Locus:
# its real image in the runtime and update cases, an idle helper in the
# others (compose.yml, the project's overlay). Its cases:
#
#   bind     in each browser address kind, switched with the stack stopped:
#            cyfrd binds its port to its fixed address on that one network
#            alone, nothing for its Locus, and the edge's socket in domain and
#            tailnet alone; Docker publishes what the kind publishes and no more; no
#            other network and no other address of the host reaches cyfrd; the
#            kind's proxy serves the browser address alone; and cyfrd, the
#            teller and the proxy run under the container seccomp profile. A
#            proxy with no trust stated is refused, .env as it was.
#   modes    one running project switched through every ordered pair of none,
#            tailnet and domain: the whole head is in .env and home.json, that
#            head's proxy alone runs, forged forwarding and identity headers
#            change no answer, a session opens its own address alone, and
#            /sync takes its own origin alone. Before that, each .env `cyfr up`
#            has to refuse is refused, nothing started.
#   interrupt
#            `cyfr access` killed or failed in the middle of a switch, and
#            recovered by the command its own sentence prints, to one head, a
#            receipt and no journal; then the tailnet join's own instructions
#            followed as printed. A docker of the run's own, first on PATH,
#            pauses or fails the calls the case names, and runs every other.
#   sign-ins who is signed in in a browser after each change of CYFR's address by
#            `cyfr access`, behind the person's own proxy: one goes on where CYFR
#            starts again at its address or never started without it, and is over
#            once CYFR has started without it, also when the address is back: after
#            another port, none at all, a Tailscale name, a change that was rolled
#            back once CYFR had started, and one that was killed and resumed.
#   restore-identity
#            a restore whose .env names one tailnet machine while the state
#            volume holds another: Serve stays closed, the home answers on this
#            machine alone, and the preview shows one head to the other.
#   shutdown `docker compose stop cyfrd` ends within its grace, on its own, while
#            it holds a /sync stream and a tool call its upstream never answers.
#   restore  a home with the restore's record there does not open, and the one-off
#            declaration `cyfr restore` runs lifts it.
#   restore-person
#            `cyfr backup` and `cyfr restore` by a person who is not root: what
#            the snapshot held is back, what came after it is gone, each folder
#            has its own owner again, and the person can list none of it.
#   enterprise
#            `cyfr up --enterprise` is refused, naming cyfr-hostd, and leaves the
#            folder as it was.
#   runtime  a person's runs of r:local.files on the real Locus, the keeper's
#            device wall and seccomp profile, and the folders programs keep
#            through `cyfr backup`, the volume's removal and `cyfr restore`.
#   update, update-refused, update-fail, update-interrupt
#            `cyfr update` between two candidate releases made from this tree
#            (tests/lib/candidate-release.sh), left unsigned: one that ends on
#            the new release, one refused before the stop for its schema, one
#            whose new release does not start and is put back by the command it
#            prints, and one interrupted while the stack is stopped and while
#            the new release starts. The new release is of the very images the
#            run was given, but for the one that does not start; the old one is
#            of a home's image made on that.
#
# proof.Caddyfile is Caddyfile with its site address made plain HTTP, so that
# Caddy needs no certificate and forwards as the shipped file has it; the run
# fails before any case when the copy differs from the shipped file other than
# by exactly this diff:
#
#   -{$CYFR_HOST:localhost} {
#   +http://{$CYFR_HOST:localhost} {
#
# The project is the run's own and goes whole when the run ends, however it ends
# (cleanup.sh), and what an earlier run killed before its teardown left goes at
# the start of the next (cleanup.sh `sweep_dead_runs`).
#
# Usage: tests/compose-proof/run.sh --case CASE [--locus-image LOCUS_IMAGE]
#
# LOCUS_IMAGE is the image Dockerfile.locus makes, which the runtime and update
# cases need and the run does not build. COMPOSE_PROOF_IMAGE names the home's
# image (default cyfr:compose-proof), and COMPOSE_PROOF_SKIP_BUILD=1 uses it as
# it is; COMPOSE_PROOF_KEEP=1 keeps the scratch directory. It needs docker, go,
# node, python3 and curl.
set -euo pipefail

CASES="bind|modes|interrupt|sign-ins|restore-identity|shutdown|restore|restore-person|enterprise|runtime|update|update-refused|update-fail|update-interrupt"
usage() {
  echo "usage: $0 --case $CASES [--locus-image LOCUS_IMAGE]" >&2
  exit 2
}

CASE=""
LOCUS_IMAGE=""
while [ $# -gt 0 ]; do
  case "$1" in
    --case)
      [ $# -ge 2 ] || usage
      CASE="$2"
      shift 2
      ;;
    --locus-image)
      [ $# -ge 2 ] || usage
      LOCUS_IMAGE="$2"
      shift 2
      ;;
    *) usage ;;
  esac
done
case "$CASE" in
  bind | modes | interrupt | sign-ins | restore-identity | shutdown | restore | restore-person | enterprise | runtime | update | update-refused | update-fail | update-interrupt) ;;
  *) usage ;;
esac
if [ "$CASE" = runtime ] || [ "$CASE" = update ] || [ "$CASE" = update-refused ] || [ "$CASE" = update-fail ] || [ "$CASE" = update-interrupt ]; then
  [ -n "$LOCUS_IMAGE" ] || { echo "error: --case $CASE requires --locus-image" >&2; exit 2; }
fi

HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
# shellcheck source=scripts/lib/run-names.sh
. "$ROOT/scripts/lib/run-names.sh"
# shellcheck source=tests/compose-proof/predicates.sh
. "$HERE/predicates.sh"
# shellcheck source=tests/compose-proof/cleanup.sh
. "$HERE/cleanup.sh"
# shellcheck source=tests/lib/candidate-release.sh
. "$ROOT/tests/lib/candidate-release.sh"

RUN="${PROOF_RUN_PREFIX:-}cyfr-compose-proof-$$-$(od -An -N4 -tx1 /dev/urandom | tr -d ' \n')"
WORK="${TMPDIR:-/tmp}/$RUN"
IMAGE="${COMPOSE_PROOF_IMAGE:-cyfr:compose-proof}"
DEBIAN_HELPER="debian:trixie-slim@sha256:8aa5a7bf5a1955bddbe7d74fcdd0b91ab30e74362a8b73af672b0481b35b44a0"
CHOWN_IMAGE="$DEBIAN_HELPER"
STANDIN_IMAGE="${PROOF_RUN_PREFIX:-}cyfr-tailscale-standin:$RUN"
CYFR="$WORK/bin/cyfr"
NEW_CYFR="$WORK/bin/cyfr-new"
RELEASES="$WORK/releases"
UPSTREAM=""
DIR_PID=""
DIR_PORT=""
FREE_PORT=""
PROXY_PUBLISH=""
PROOF_NET="172.16.241"
ACCOUNTS_FILE="$WORK/accounts.json"
AUTH_KEY_FILE="$WORK/tailnet-auth-key"
KEEPER_PROFILE="$ROOT/apps/locus/keeper/seccomp/keeper.json"
CONTAINER_PROFILE="$ROOT/apps/locus/keeper/seccomp/container.json"
REAL_DOCKER="$(command -v docker)"
CLI_PATH="$PATH"
RELEASE_IMAGES=()
cyfr_id=""
PERSON_NAME="compose-proof"
PERSON_ATHANOR=""
PERSON_COOKIE=""
BROWSER_COOKIE=""
SETUP_TOKEN=""
MARK=""
SNAPSHOT=""
RESTORE_ARGS=()
TREE_VERSION=""
OLD_VERSION=""
NEW_VERSION=""
OLD_DIGEST=""
NEW_DIGEST=""
LOCUS_DIGEST=""
HSTS="$(python3 -I -c 'import json, sys; print(json.load(open(sys.argv[1]))["value"])' "$ROOT/contracts/vectors/transport_security.json")"
[ -n "$HSTS" ] || { echo "FAIL: transport_security.json has no value" >&2; exit 1; }

step() { printf '\n==> %s\n' "$*"; }
ok() { printf '  ok  %s\n' "$*"; }
fail() { printf 'FAIL: %s\n' "$(printf '%s' "$*" | redact_text)" >&2; exit 1; }

teardown() {
  local code=$?
  set +e
  if [ -n "$DIR_PID" ]; then
    kill "$DIR_PID" 2>/dev/null || true
    wait "$DIR_PID" 2>/dev/null || true
  fi
  (exit "$code")
  cleanup
}
trap teardown EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM

mkdir -m 755 "$WORK"

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------

pick_port() {
  python3 -I -c 'import socket; s = socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1]); s.close()'
}

jget() {
  python3 -I -c '
import json, sys
v = json.loads(sys.argv[1])
for k in sys.argv[2:]:
    v = v[int(k)] if isinstance(v, list) else v.get(k)
    if v is None:
        break
if v is None:
    print("null")
elif isinstance(v, bool):
    print("true" if v else "false")
elif isinstance(v, (dict, list)):
    print(json.dumps(v, separators=(",", ":")))
else:
    print(v)' "$@"
}

env_value() {
  python3 -I - "$WORK/.env" "$1" <<'PY'
import sys
path, want = sys.argv[1:3]
val = ""
try:
    lines = open(path).read().splitlines()
except FileNotFoundError:
    lines = []
for line in lines:
    s = line.strip()
    if not s or s.startswith("#") or "=" not in s:
        continue
    k, _, v = s.partition("=")
    if k.strip() == want:
        v = v.strip()
        if len(v) >= 2 and v[0] == v[-1] and v[0] in "'\"":
            v = v[1:-1]
        val = v
print(val)
PY
}

env_set() {
  local key="$1"
  if [ "$#" -lt 2 ]; then
    python3 -I - "$WORK/.env" "$key" <<'PY'
import sys
path, key = sys.argv[1:3]
lines = [l for l in open(path).read().splitlines() if not l.lstrip().startswith(key + "=")]
open(path, "w").write("\n".join(lines) + ("\n" if lines else ""))
PY
    return
  fi
  local val="$2"
  python3 -I - "$WORK/.env" "$key" "$val" <<'PY'
import sys
path, key, val = sys.argv[1:4]
lines = open(path).read().splitlines() if open(path) else []
out, done = [], False
for l in lines:
    if l.lstrip().startswith(key + "="):
        if not done:
            out.append(f"{key}={val}")
            done = True
        continue
    out.append(l)
if not done:
    out.append(f"{key}={val}")
open(path, "w").write("\n".join(out) + "\n")
PY
}

compose() {
  [ -f "$WORK/docker-compose.yml" ] || return 0
  local files=(-f "$WORK/docker-compose.yml")
  [ ! -f "$WORK/docker-compose.override.yml" ] || files+=(-f "$WORK/docker-compose.override.yml")
  (
    cd "$WORK"
    docker compose --project-name "$RUN" "${files[@]}" --profile domain --profile tailnet --profile link --profile locus "$@"
  )
}

cyfr_cli() {
  local extra_env=()
  while [ $# -gt 0 ] && [[ "$1" == *=* ]]; do
    extra_env+=("$1")
    shift
  done
  (
    umask 022
    [ -z "${CLI_PIDFILE:-}" ] || echo "$BASHPID" >"$CLI_PIDFILE"
    exec env -i CYFR_FOLDER="$WORK" HOME="$WORK/home" PATH="$CLI_PATH" LANG=C.UTF-8 TERM=dumb \
      DOCKER_CONFIG="${DOCKER_CONFIG:-$HOME/.docker}" \
      ${DOCKER_HOST:+DOCKER_HOST="$DOCKER_HOST"} ${DOCKER_CONTEXT:+DOCKER_CONTEXT="$DOCKER_CONTEXT"} \
      ${extra_env[@]+"${extra_env[@]}"} \
      "$CYFR" "$@"
  )
}

cli_run() {
  local log="$WORK/$1.log"
  local CLI_PIDFILE="$WORK/$1.pid"
  shift
  rm -f "$CLI_PIDFILE"
  printf '$ cyfr %s\n' "$*" >"$log"
  cyfr_cli "$@" </dev/null >>"$log" 2>&1
}

cli_pid() {
  local closes=$((SECONDS + 30))
  until [ -s "$WORK/$1.pid" ]; do
    [ "$SECONDS" -lt "$closes" ] || fail "the command line run $1 wrote no pid"
    sleep 0.1
  done
  cat "$WORK/$1.pid"
}

# Redacts setup links, cyfr:// links, cookies, session tokens and QR blocks
# before printing diagnostic logs or failure messages. Uses `-c` so stdin
# stays attached to the caller's pipe.
redact_text() {
  python3 -I -c '
import re, sys
text = sys.stdin.buffer.read().decode("utf-8", "replace")
text = re.sub(r"/setup#[0-9a-f]{64}", "/setup#<redacted>", text)
text = re.sub(r"cyfr://\S+", "cyfr://<redacted>", text)
text = re.sub(r"(?im)^([ \t]*(?:set-cookie|cookie)[ \t]*:).*$", r"\1 <redacted>", text)
text = re.sub(r"((?:__Host-)?cyfr_session=)[^;\s\"\x27&,}]+", r"\1<redacted>", text)
for secret in sys.argv[1:]:
    if secret:
        text = text.replace(secret, "<redacted>")
lines = [line for line in text.splitlines(True) if not any(ch in line for ch in "█▀▄")]
sys.stdout.write("".join(lines))
' "${PERSON_COOKIE:-}" "${BROWSER_COOKIE:-}" "${SETUP_TOKEN:-}"
}

redact_log() {
  redact_text <"$1"
}

# Prefixed container name for one-off `docker run --rm` containers.
one_off_name() {
  printf '%s-%s-%s\n' "$RUN" "$1" "$(od -An -N4 -tx1 /dev/urandom | tr -d ' \n')"
}

cli_ok() {
  local name="$1" status=0
  cli_run "$@" || status=$?
  [ "$status" -eq 0 ] || fail "cyfr ${*:2} exited $status: $(redact_log "$WORK/$name.log" | tail -n 30)"
}

# shellcheck disable=SC2016
SENTENCE_PY='
import json, re, sys
vectors, code, path = json.load(open(sys.argv[1])), sys.argv[2], sys.argv[3]
given = dict(a.split("=", 1) for a in sys.argv[4:])
text = re.sub(r"\s+", " ", open(path, errors="replace").read())
templates = [v["template"] for r in vectors["refusals"] if r["code"] == code for v in r["variants"]]
templates += [v["refusal"]["sentence"] for v in vectors["heads"] if "refusal" in v and v["refusal"]["code"] == code]
for template in templates:
    template = re.sub(r"\s+", " ", template)
    pattern, slots = "", []
    for part in re.split(r"(\{[a-z_]+\})", template):
        if re.fullmatch(r"\{[a-z_]+\}", part):
            slot = part[1:-1]
            if slot in given:
                pattern += re.escape(given[slot])
            elif slot in slots:
                pattern += "(?P=%s)" % slot
            else:
                slots.append(slot)
                pattern += "(?P<%s>.+?)" % slot
        else:
            pattern += re.escape(part)
    match = re.search(pattern, text)
    if match:
        commands = re.findall(r"`(cyfr [^`{}]*)`", template)
        print(json.dumps({"slots": match.groupdict(), "commands": commands}))
        sys.exit(0)
sys.exit(1)'
sentence() {
  python3 -I -c "$SENTENCE_PY" "$ROOT/contracts/vectors/access.json" "$@"
}

render() {
  python3 -I -c '
import json, re, sys
vectors, code = json.load(open(sys.argv[1])), sys.argv[2]
given = dict(a.split("=", 1) for a in sys.argv[3:])
for r in vectors["refusals"]:
    if r["code"] != code:
        continue
    for v in r["variants"]:
        rest = {k: x for k, x in given.items() if k not in v["fixed"]}
        if sorted(v["slots"]) == sorted(rest) and all(given.get(k) == x for k, x in v["fixed"].items()):
            print(re.sub(r"\{([a-z_]+)\}", lambda m: given[m.group(1)], v["template"]))
            sys.exit(0)
sys.exit(1)' "$ROOT/contracts/vectors/access.json" "$@" || fail "no variant of $1 is filled by $*"
}

expected() {
  local what="$1" value
  shift
  value="$("$@")" || fail "no $what: $* failed"
  [ -n "$value" ] || fail "no $what: $* answered nothing"
  printf '%s\n' "$value"
}

head_sentence() {
  python3 -I -c '
import json, sys
for v in json.load(open(sys.argv[1]))["heads"]:
    if v["name"] == sys.argv[2]:
        print(v["refusal"]["sentence"]); break
else:
    sys.exit(1)' "$ROOT/contracts/vectors/access.json" "$1"
}

mark() { printf 'm%s' "$(od -An -N8 -tx1 /dev/urandom | tr -d ' \n')"; }
seconds() { python3 -I -c 'import sys; print(f"{float(sys.argv[2]) - float(sys.argv[1]):.3f}")' "$1" "$2"; }

running() {
  local out
  out="$(docker ps --filter "label=com.docker.compose.project=$RUN" --format '{{.Label "com.docker.compose.service"}}')" ||
    { echo "(docker ps failed)"; return 1; }
  printf '%s\n' "$out" | sort | tr '\n' ' ' | sed 's/ $//'
}

has_container() {
  local ids
  ids="$(docker ps -aq --filter "label=com.docker.compose.project=$RUN" --filter "label=com.docker.compose.service=$1")" ||
    fail "docker ps failed for $1"
  [ -n "$ids" ]
}

# Wait until cyfrd reports state == "open" through `cyfrd admin roster`.
await_open() {
  local id="" out="" line="" state="" closes=$((SECONDS + 180))
  while [ "$SECONDS" -lt "$closes" ]; do
    id="$(compose ps -q cyfrd 2>/dev/null || true)"
    if [ -n "$id" ]; then
      out="$(docker exec "$id" /usr/local/bin/cyfrd admin roster --description /srv/cyfr/home/home.json 2>/dev/null || true)"
      line="$(printf '%s\n' "$out" | sed -n 's/^CYFR_ROSTER=//p' | tail -1)"
      if [ -n "$line" ]; then
        state="$(jget "$line" state 2>/dev/null || true)"
        if [ "$state" = open ]; then
          cyfr_id="$id"
          return 0
        fi
      fi
    fi
    sleep 0.5
  done
  fail "cyfrd is ${state:-not open} after 180 s"
}

read_home_json() {
  docker run --rm --name "$(one_off_name home-json)" --network none --user 10001:10001 \
    -v "$WORK/data/home:/srv/cyfr/home:ro" "$CHOWN_IMAGE" \
    cat /srv/cyfr/home/home.json
}

published() { printf '127.0.0.1:%s\n' "$(env_value CYFR_PORT)"; }

proxy_publish() { printf '%s\n' "$PROXY_PUBLISH"; }

publication_answer() {
  local code status=0
  code="$(curl -gsS -o /dev/null -w '%{http_code}' -m 10 "$@" 2>/dev/null)" || status=$?
  case "$status" in
    0) printf '{"status": %s}\n' "$code" ;;
    7) printf '{"refused": true}\n' ;;
    *) printf '{"error": %d}\n' "$status" ;;
  esac
}

# HTTP probe from a container on network `$1` (`bridge` or project network)
# using standin fetch (cyfrd is FROM scratch and has no curl). Prints `IP=...`
# followed by fetch's JSON answer.
from_network() {
  local network="$1"
  shift
  [ "$network" = bridge ] || network="${RUN}_${network}"
  docker run --rm ${PROOF_RUN_PREFIX:+--name "$RUN-net-$(od -An -N4 -tx1 /dev/urandom | tr -d ' \n')"} \
    --network "$network" --entrypoint sh "$STANDIN_IMAGE" -c '
      echo "IP=$(hostname -i | cut -d" " -f1)"
      exec standin fetch "$@"
    ' sh "$@" || true
}

fetched() { printf '%s\n' "$1" | sed -n '/^{/p' | tail -1; }

hsts_of() {
  printf '%s' "$1" | python3 -I -c '
import json, sys
for value in json.load(sys.stdin).get("headers", {}).get("Strict-Transport-Security", []):
    print(value)'
}

hsts_in() {
  printf '%s\n' "$1" | python3 -I -c '
import sys
for line in sys.stdin.read().replace("\r", "").splitlines():
    name, _, value = line.partition(":")
    if name.strip().lower() == "strict-transport-security":
        print(value.strip())'
}

# Where whoever is in container `$1`'s network namespace listens over TCP, each
# as address:port, but for Docker's own resolver there (cyfrd is FROM scratch,
# so a helper joins its network namespace).
listens_at() {
  docker run --rm --name "$(one_off_name tcp)" --network "container:$1" "$CHOWN_IMAGE" cat /proc/net/tcp /proc/net/tcp6 2>/dev/null |
    python3 -I -c '
import socket, sys
seen = set()
for line in sys.stdin:
    parts = line.split()
    if len(parts) < 4 or parts[3] != "0A":
        continue
    addr_hex, port_hex = parts[1].split(":")
    raw = b"".join(bytes.fromhex(addr_hex[i:i+8])[::-1] for i in range(0, len(addr_hex), 8))
    ip = socket.inet_ntop(socket.AF_INET if len(raw) == 4 else socket.AF_INET6, raw)
    if ip != "127.0.0.11":
        seen.add(f"{ip}:{int(port_hex, 16)}")
print(" ".join(sorted(seen)))
'
}

# Whether Unix socket path `$2` is bound and listening in container `$1`'s
# network namespace.
listening_unix() {
  local cid="$1" sock="$2"
  docker run --rm --name "$(one_off_name unix)" --network "container:$cid" "$CHOWN_IMAGE" cat /proc/net/unix 2>/dev/null |
    awk -v s="$sock" '$6 == "01" && $8 == s { found = 1 } END { exit !found }'
}

standin_ca() {
  local ts
  ts="$(compose ps -q tailscale)"
  [ -n "$ts" ] || fail "no tailscale container runs"
  docker exec "$ts" standin ca >"$WORK/standin-ca.pem" || fail "the stand-in has no authority"
  chmod 644 "$WORK/standin-ca.pem"
}

tailnet_fetch() {
  docker run --rm ${PROOF_RUN_PREFIX:+--name "$RUN-fetch-$(od -An -N4 -tx1 /dev/urandom | tr -d ' \n')"} \
    --network "${RUN}_proof-tailnet" -v "$WORK/standin-ca.pem:/ca.pem:ro" "$STANDIN_IMAGE" \
    sh -c 'echo "IP=$(hostname -i | cut -d" " -f1)"; exec standin fetch --ca /ca.pem --connect tailscale:443 "$@"' sh "$@" || true
}

proof_caddyfile() {
  local diff
  python3 -I - "$ROOT/Caddyfile" "$WORK/proof.Caddyfile" <<'PY' || fail "Caddyfile has no single site address"
import re, sys
lines = open(sys.argv[1]).read().splitlines(keepends=True)
sites = [i for i, line in enumerate(lines) if re.fullmatch(r"(?!#)\S.* \{\n", line)]
if len(sites) != 1 or lines[sites[0]].startswith("http://"):
    sys.exit(1)
lines[sites[0]] = "http://" + lines[sites[0]]
open(sys.argv[2], "w").write("".join(lines))
PY
  chmod 644 "$WORK/proof.Caddyfile"
  diff="$(python3 -I - "$HERE/run.sh" "$ROOT/Caddyfile" "$WORK/proof.Caddyfile" <<'PY'
import difflib, re, sys
header = []
for line in open(sys.argv[1]).read().splitlines()[1:]:
    if not line.startswith("#"):
        break
    header.append(line)
shown = [l[4:] for l in header if re.match(r"#   [-+](?![-+]{2} )", l)]
shipped = open(sys.argv[2]).read().splitlines()
made = open(sys.argv[3]).read().splitlines()
actual = [l for l in difflib.unified_diff(shipped, made, lineterm="", n=0)
          if l[:1] in "-+" and not l.startswith(("---", "+++"))]
print("\n".join(actual))
sys.exit(0 if shown and actual == shown else 1)
PY
)" || fail "proof.Caddyfile differs from Caddyfile other than by the header diff: $(printf '%s' "$diff" | tr '\n' ';')"
  ok "proof.Caddyfile is Caddyfile but for: $(printf '%s' "$diff" | tr '\n' ';')"
}

helper() {
  local cmd="$1" payload="$2"
  printf '%s' "$payload" | node "$HERE/helper.mjs" "$cmd"
}

setup_person() {
  local log="$1" tok res port
  tok="$(sed -nE 's|.*/setup#([0-9a-f]{64}).*|\1|p' "$WORK/$log.log" | tail -1)"
  if [ -z "$tok" ]; then
    cli_ok setup-link setup-link --yes
    tok="$(sed -nE 's|.*/setup#([0-9a-f]{64}).*|\1|p' "$WORK/setup-link.log" | tail -1)"
  fi
  [ -n "$tok" ] || fail "no setup link token found"
  SETUP_TOKEN="$tok"
  port="$(env_value CYFR_PORT)"
  res="$(helper setup "$(python3 -I -c 'import json, sys; print(json.dumps({
    "accounts_file": sys.argv[1], "directory": f"http://dir.test:{sys.argv[2]}",
    "stand_in": f"http://127.0.0.1:{sys.argv[2]}", "name": sys.argv[3],
    "origin": f"http://localhost:{sys.argv[4]}", "port": int(sys.argv[4]), "token": sys.argv[5]
  }))' "$ACCOUNTS_FILE" "$DIR_PORT" "$PERSON_NAME" "$port" "$SETUP_TOKEN")")" || fail "person setup failed"
  PERSON_ATHANOR="$(jget "$res" athanor)"
  PERSON_COOKIE="$(jget "$res" cookie)"
  [ -n "$PERSON_ATHANOR" ] && [ "$PERSON_ATHANOR" != null ] || fail "setup returned no athanor (cookie redacted)"
  [ -n "$PERSON_COOKIE" ] && [ "$PERSON_COOKIE" != null ] || fail "setup returned no session cookie"
  ok "set up $PERSON_NAME ($PERSON_ATHANOR)"
}

# ---------------------------------------------------------------------------
# Tailscale stand-in & heads
# ---------------------------------------------------------------------------

await_join() {
  local join="" closes=$((SECONDS + 120)) state=""
  while [ "$SECONDS" -lt "$closes" ]; do
    join="$(docker ps -q --filter "label=com.cyfr.access.project=$RUN" | sed -n '1p')"
    if [ -n "$join" ]; then
      state="$(docker exec "$join" tailscale status --json 2>/dev/null || true)"
      if [ -n "$state" ] && [ "$(jget "$state" BackendState)" = NeedsLogin ] &&
        [[ "$(jget "$state" AuthURL)" == https://* ]]; then
        printf '%s\n' "$join"
        return 0
      fi
    fi
    sleep 0.5
  done
  fail "no join container of the project waited for approval within 120 s"
}

tailnet_join() {
  local log="$1" args="$2" https="" join status=0
  shift 2
  if [ "${1:-}" = https-off ]; then
    https=off
    shift
  fi
  # shellcheck disable=SC2086
  cli_run "$log" access browser tailnet $args &
  local pid=$!
  join="$(await_join)"
  local link
  link="$(jget "$(docker exec "$join" tailscale status --json)" AuthURL)"
  [ -z "$https" ] || docker exec "$join" standin tailnet --https off
  docker exec "$join" standin approve "$@" >/dev/null
  wait "$pid" || status=$?
  grep -qF -- "$link" "$WORK/$log.log" || fail "cyfr access browser tailnet did not print approval link $link: $(redact_log "$WORK/$log.log" | tail -n 20)"
  return "$status"
}

node_name() {
  local name
  name="$(jget "$(docker exec "$(compose ps -q tailscale)" tailscale status --json)" Self DNSName)"
  [[ "$name" == ?*. ]] || fail "the tailnet state names no machine: ${name:-nothing}"
  printf '%s\n' "${name%.}"
}

expect_head() {
  local kind="$1" host="$2" want profiles node="" dns_name="" public_url="" publish="" head why proxy id state port home_json
  [ -n "$host" ] || fail "no host to expect the $kind head at"
  port="$(env_value CYFR_PORT)"
  case "$kind" in
    none) want="cyfrd locus locus-guard teller" profiles='[]' ;;
    domain) want="caddy cyfrd locus locus-guard teller" profiles='["domain"]' public_url="https://$host" ;;
    proxy)
      want="cyfrd locus locus-guard teller" profiles='[]' public_url="https://$host"
      publish="$(proxy_publish)"
      ;;
    tailnet)
      want="cyfrd locus locus-guard tailscale teller" profiles='["tailnet"]' public_url="https://$host"
      state="$(docker exec "$(compose ps -q tailscale)" tailscale status --json)"
      node="$(jget "$state" Self ID)"
      dns_name="$(jget "$state" Self DNSName)"
      [ -n "$node" ] && [ "$node" != null ] || fail "the tailnet state names no node"
      ;;
    *) fail "no head of a kind '$kind'" ;;
  esac
  await_open
  home_json="$(read_home_json)"
  head="$(python3 -I -c '
import json, sys
browser, host, port, url, node, profiles, publish = sys.argv[1:8]
head = {"browser": browser, "host": host, "port": int(port), "profiles": json.loads(profiles)}
if url: head["public_url"] = url
if node: head["node_id"] = node
if publish: head["publish"] = publish
print(json.dumps(head))' "$kind" "$host" "$port" "$public_url" "$node" "$profiles" "$publish")"
  why="$(head_holds "$head" "$WORK/.env" "$home_json" "$(running)" "$node" "$dns_name")" ||
    fail "the project does not run the $kind head at $host: $why"
  for proxy in caddy tailscale; do
    case " $want " in
      *" $proxy "*)
        id="$(compose ps -q "$proxy")"
        why="$(capabilities_hold "$proxy" "$(docker inspect -f '{{json .HostConfig}}' "$id")" "$(docker exec "$id" cat /proc/1/status)" "$CONTAINER_PROFILE")" ||
          fail "the $proxy proxy runs with other privileges than the shipped file's: $why"
        ;;
      *) ! has_container "$proxy" || fail "in $kind the project still has a $proxy container" ;;
    esac
  done
  ok "CYFR runs the $kind head at $host: .env, home.json, '$want', open, and no other proxy container"
}

serving() { docker exec "$(compose ps -q tailscale)" standin serving; }

expect_serve_open() {
  local name="$1" closes=$((SECONDS + 60)) config="" why=""
  while [ "$SECONDS" -lt "$closes" ]; do
    config="$(serving 2>/dev/null || true)"
    if why="$(serve_config_holds "$config" "$name")"; then
      ok "Serve holds exactly the engine's configuration for $name (unix:/run/cyfr-edge/http.sock)"
      return 0
    fi
    sleep 0.5
  done
  fail "Serve does not hold the engine's configuration for $name within 60 s: $why"
}

expect_serve_closed() {
  local name="$1" status port control target
  status="$(docker exec "$(compose ps -q tailscale)" tailscale status --json)"
  port="$(jget "$status" Self PeerAPIURL 0)"
  port="${port##*:}"
  [[ "$port" =~ ^[0-9]+$ ]] || fail "the node's status names no PeerAPI URL: $status"
  control="$(fetched "$(docker run --rm ${PROOF_RUN_PREFIX:+--name "$RUN-peerapi-$(od -An -N4 -tx1 /dev/urandom | tr -d ' \n')"} --network "${RUN}_proof-tailnet" "$STANDIN_IMAGE" \
    standin fetch --connect "tailscale:$port" "http://$name/" || true)")"
  [[ "$(jget "$control" status)" =~ ^[0-9]{3}$ ]] || fail "PeerAPI did not answer through the tailnet: ${control:-nothing}"
  target="$(fetched "$(tailnet_fetch "https://$name/api/health")")"
  [ "$(jget "$target" error)" = refused ] || fail "through Serve, https://$name/ was not refused: ${target:-nothing}"
}

# ---------------------------------------------------------------------------
# Seccomp profiles
# ---------------------------------------------------------------------------

seccomp_probes() {
  [ -d "$WORK/seccomp-probes" ] && return
  mkdir -m 755 "$WORK/seccomp-probes"
  python3 -I - "$WORK/seccomp-probes" <<'PY' || fail "the seccomp probes could not be written"
import os, struct, sys
out = sys.argv[1]
SOCK_STREAM, SOCK_RAW = 1, 3
def elf64(code):
    base = 0x400000
    size = 64 + 56 + len(code)
    header = b"\x7fELF\x02\x01\x01\x00" + b"\x00" * 8 + struct.pack(
        "<HHIQQQIHHHHHH", 2, 0x3E, 1, base + 120, 64, 0, 0, 64, 56, 1, 0, 0, 0)
    program = struct.pack("<IIQQQQQQ", 1, 5, 0, base, base, size, size, 0x1000)
    return header + program + code
def socket64(nr, domain, kind):
    return elf64(b"\x48\x83\xec\x10" b"\x49\x89\xe2" b"\x48\xbf" + struct.pack("<Q", domain) +
                 b"\xbe" + struct.pack("<I", kind) + b"\x31\xd2" b"\xb8" + struct.pack("<I", nr) + b"\x0f\x05" +
                 b"\x48\x89\xc7" b"\x48\xf7\xdf" b"\xb8\x3c\x00\x00\x00" b"\x0f\x05")
def socketcall32(domain):
    base = 0x08048000
    code = (b"\x6a\x00" b"\x6a\x01" b"\x68" + struct.pack("<I", domain) +
            b"\x89\xe1" b"\xbb\x01\x00\x00\x00" b"\xb8\x66\x00\x00\x00" b"\xcd\x80" +
            b"\x89\xc3" b"\xf7\xdb" b"\xb8\x01\x00\x00\x00" b"\xcd\x80")
    size = 52 + 32 + len(code)
    header = b"\x7fELF\x01\x01\x01\x00" + b"\x00" * 8 + struct.pack(
        "<HHIIIIIHHHHHH", 2, 3, 1, base + 84, 52, 0, 0, 52, 32, 1, 40, 0, 0)
    program = struct.pack("<IIIIIIII", 1, 0, base, base, size, size, 5, 0x1000)
    return header + program + code
probes = {
    "socket_unix": socket64(41, 1, SOCK_STREAM),
    "socket_inet": socket64(41, 2, SOCK_STREAM),
    "socket_inet6": socket64(41, 10, SOCK_STREAM),
    "socket_netlink": socket64(41, 16, SOCK_RAW),
    "socket_vsock": socket64(41, 40, SOCK_STREAM),
    "socket_vsock_widened": socket64(41, 0x100000028, SOCK_STREAM),
    "socketpair_unix": socket64(53, 1, SOCK_STREAM),
    "socketpair_vsock_widened": socket64(53, 0x100000028, SOCK_STREAM),
    "socketcall_inet": socketcall32(2),
    "socketcall_vsock": socketcall32(40),
}
for name, program in probes.items():
    path = os.path.join(out, name)
    with open(path, "wb") as f:
        f.write(program)
    os.chmod(path, 0o755)
PY
}

# Holds running service `$1` to seccomp profile `$2`, and when `$3` is `probe`,
# runs every static probe under the service's exact user, capabilities,
# read-only root and seccomp profile (using CHOWN_IMAGE as shell carrier when
# the service itself is FROM scratch, e.g. cyfrd/teller).
seccomp_holds() {
  local service="$1" profile="$2" probe="${3:-}" id args=() got arch probe_img=""
  id="$(compose ps -q "$service")"
  [ -n "$id" ] || fail "no $service container runs to hold to its seccomp profile"
  case "$service" in cyfrd | teller) probe_img="$CHOWN_IMAGE" ;; esac
  docker inspect "$id" >"$WORK/seccomp-$service.inspect" || fail "docker inspect $service failed"
  python3 -I - "$WORK/seccomp-$service.inspect" "$profile" "$WORK/seccomp-$service.json" "$probe_img" >"$WORK/seccomp-$service.args" 2>"$WORK/seccomp-$service.why" <<'PY' ||
import json, sys
inspect, profile_path, out, probe_img = sys.argv[1:5]
info = json.load(open(inspect))[0]
host, config = info["HostConfig"], info["Config"]
seccomp = [o.removeprefix("seccomp=") for o in host.get("SecurityOpt") or [] if o.startswith("seccomp=")]
if len(seccomp) != 1:
    sys.exit(f"it runs under Docker's default seccomp profile, not {profile_path}")
if json.loads(seccomp[0]) != json.load(open(profile_path)):
    sys.exit(f"it runs under another seccomp profile than {profile_path}")
open(out, "w").write(seccomp[0])
args = ["--network", "none", "--entrypoint", "sh"]
if config.get("User"):
    args += ["--user", config["User"]]
if host.get("ReadonlyRootfs"):
    args.append("--read-only")
for cap in host.get("CapDrop") or []:
    args += ["--cap-drop", cap]
for cap in host.get("CapAdd") or []:
    args += ["--cap-add", cap]
for option in host.get("SecurityOpt") or []:
    args += ["--security-opt", f"seccomp={out}" if option.startswith("seccomp=") else option]
args.append(probe_img or config["Image"])
sys.stdout.write("".join(a + "\0" for a in args))
PY
    fail "$service: $(cat "$WORK/seccomp-$service.why")"
  mapfile -d '' -t args <"$WORK/seccomp-$service.args"
  [ "${#args[@]}" -gt 0 ] || fail "$service: no container shape was read"
  ok "$service runs under $profile, as Docker reports it"
  [ "$probe" = probe ] || return 0
  arch="$(docker version --format '{{.Server.Arch}}')"
  if [ "$arch" != amd64 ]; then
    ok "$service: seccomp probes are x86-64; host is $arch: skipped"
    return 0
  fi
  seccomp_probes
  got="$(docker run --rm ${PROOF_RUN_PREFIX:+--name "$RUN-seccomp-$(od -An -N4 -tx1 /dev/urandom | tr -d ' \n')"} \
    --volume "$WORK/seccomp-probes:/cyfr-seccomp-probes:ro" "${args[@]}" \
    -c 'for p in /cyfr-seccomp-probes/*; do "$p"; echo "${p##*/}=$?"; done' 2>&1)" ||
    fail "$service: the probe container did not run: $got"
  python3 -I - "$service" "$got" <<'PY' || fail "$service: seccomp probes answered otherwise:
$got"
import sys
service, text = sys.argv[1:]
got = dict(line.split("=", 1) for line in text.splitlines() if "=" in line)
MADE, PAIR, EPERM, KILLED = "253", "0", "1", "159"
want = {
    "socket_unix": MADE, "socket_inet": MADE, "socket_inet6": MADE, "socket_netlink": MADE,
    "socket_vsock": EPERM, "socket_vsock_widened": EPERM,
    "socketpair_unix": PAIR, "socketpair_vsock_widened": EPERM,
    "socketcall_inet": KILLED, "socketcall_vsock": KILLED,
}
wrong = [f"{name}: exit {got.get(name)}, want {code}" for name, code in want.items() if got.get(name) != code]
for w in wrong: print(w)
sys.exit(1 if wrong else 0)
PY
  ok "$service: seccomp probes pass (AF_VSOCK EPERM incl. widened, 32-bit socketcall SIGSYS)"
}

# ---------------------------------------------------------------------------
# Project setup
# ---------------------------------------------------------------------------

update_case() {
  case "$CASE" in update | update-refused | update-fail | update-interrupt) return 0 ;; esac
  return 1
}

pick_net() {
  python3 -I - <<'PY'
import ipaddress, subprocess
ids = subprocess.check_output(["docker", "network", "ls", "-q"], text=True).split()
used_nets = []
if ids:
    raw = subprocess.check_output(
        ["docker", "network", "inspect", *ids, "--format", "{{range .IPAM.Config}}{{.Subnet}} {{end}}"],
        text=True, stderr=subprocess.DEVNULL,
    )
    for token in raw.split():
        try:
            used_nets.append(ipaddress.ip_network(token, strict=False))
        except ValueError:
            pass
for octet in range(241, 255):
    cand = ipaddress.ip_network(f"172.16.{octet}.0/24")
    if not any(net.version == 4 and net.overlaps(cand) for net in used_nets):
        print(f"172.16.{octet}")
        raise SystemExit(0)
raise SystemExit("no free 172.16.241-254 subnet")
PY
}

materialize_compose() {
  python3 -I - "$ROOT/docker-compose.yml" "$1" "$PROOF_NET" <<'PY'
import sys
text = open(sys.argv[1]).read()
for old, new, times in [
    ("seccomp=./apps/locus/keeper/seccomp/container.json", "seccomp=./container.seccomp.json", 1),
    ("seccomp=./apps/locus/keeper/seccomp/keeper.json", "seccomp=./keeper.seccomp.json", 1),
    ("name: cyfr-checkout\n\n", "", 1),
    ('    profiles: ["locus"]\n', "", 2),
    ("${CYFR_NET:-172.16.241}", sys.argv[3], 9),
    ("${CYFRD_IMAGE:?names the image, which docker build -f Dockerfile makes}", "${PROOF_APP_IMAGE:?set PROOF_APP_IMAGE}", 1),
]:
    assert text.count(old) == times, (old, text.count(old), times)
    text = text.replace(old, new)
open(sys.argv[2], "w").write(text)
PY
}

runtime_overlay() {
  python3 -I - "$WORK/docker-compose.override.yml" <<'PY'
import sys
path = sys.argv[1]
text = open(path).read()
start = text.index("  locus-guard:\n")
end = text.index("\nnetworks:\n", start) + 1
replacement = (
    "  locus-guard:\n"
    "    image: ${PROOF_LOCUS_IMAGE:?set PROOF_LOCUS_IMAGE}\n"
    "    pull_policy: never\n"
    "  locus:\n"
    "    image: ${PROOF_LOCUS_IMAGE:?set PROOF_LOCUS_IMAGE}\n"
    "    pull_policy: never\n"
)
open(path, "w").write(text[:start] + replacement + text[end:])
PY
}

update_overlay() {
  python3 -I - "$WORK/docker-compose.override.yml" <<'PY'
import sys
path = sys.argv[1]
text = open(path).read()
start = text.index("  locus-guard:\n")
end = text.index("\nnetworks:\n", start) + 1
replacement = (
    "  locus-guard:\n"
    "    pull_policy: never\n"
    "  locus:\n"
    "    pull_policy: never\n"
)
text = text[:start] + replacement + text[end:]
lines = text.splitlines(keepends=True)
out = []
cur = ""
for line in lines:
    if line.startswith("  ") and not line.startswith("    ") and line.rstrip().endswith(":"):
        cur = line.strip()[:-1]
    if cur in ("cyfrd", "teller") and line.lstrip().startswith("image:"):
        continue
    out.append(line)
open(path, "w").write("".join(out))
PY
}

scaffold_on_net() {
  [ "$2" != "172.16.241" ] || return 0
  python3 -I - "$1" "172.16.241" "$2" <<'PY' || fail "could not move scaffold $1 onto subnet $2"
import io, sys, tarfile
path, shipped, net = sys.argv[1:]
with tarfile.open(path) as packed:
    held = [(it, packed.extractfile(it).read() if it.isfile() else None) for it in packed]
moved = 0
with tarfile.open(path, "w:gz") as packed:
    for it, data in held:
        if it.name == "docker-compose.yml":
            moved = data.count(shipped.encode())
            data = data.replace(shipped.encode(), net.encode())
            it.size = len(data)
        packed.addfile(it, None if data is None else io.BytesIO(data))
assert moved == 10, f"expected 10 occurrences of {shipped} in docker-compose.yml, found {moved}"
PY
}

update_releases() {
  local versions schema caddy tailscale v
  TREE_VERSION="$("$ROOT/scripts/release/version.sh")"
  versions="$(candidate_versions "$RUN" "$TREE_VERSION")" || exit 1
  read -r OLD_VERSION NEW_VERSION <<<"$versions"
  step "candidate releases from $TREE_VERSION: $OLD_VERSION and $NEW_VERSION"
  release_build "ghcr.io/cyfrworks/cyfr:$OLD_VERSION" <<DOCKERFILE
FROM $IMAGE
LABEL org.opencontainers.image.version=$OLD_VERSION
DOCKERFILE
  if [ "$CASE" = update-fail ]; then
    # cyfrd is FROM scratch: overriding CMD to a missing description lets
    # `cyfrd admin schema` succeed while `serve` immediately logs `cyfrd: ...`
    # and exits 78 (refused).
    release_build "ghcr.io/cyfrworks/cyfr:$NEW_VERSION" <<DOCKERFILE
FROM $IMAGE
CMD ["serve", "--description", "/srv/cyfr/home/missing.json"]
DOCKERFILE
  else
    release_tag "ghcr.io/cyfrworks/cyfr:$NEW_VERSION" "$IMAGE"
  fi
  for v in "$OLD_VERSION" "$NEW_VERSION"; do
    release_tag "ghcr.io/cyfrworks/cyfr-locus:$v" "$LOCUS_IMAGE"
  done
  OLD_DIGEST="$(store_digest "ghcr.io/cyfrworks/cyfr:$OLD_VERSION")" || exit 1
  NEW_DIGEST="$(store_digest "ghcr.io/cyfrworks/cyfr:$NEW_VERSION")" || exit 1
  LOCUS_DIGEST="$(store_digest "ghcr.io/cyfrworks/cyfr-locus:$NEW_VERSION")" || exit 1
  [ "$OLD_DIGEST" != "$NEW_DIGEST" ] || fail "new release image digest equals old: $OLD_DIGEST"
  [ "$CASE" = update-fail ] || [ "$NEW_DIGEST" = "$(image_digest "$IMAGE")" ] || fail "the new release is of $NEW_DIGEST, which is not the image the run was given"
  [ "$LOCUS_DIGEST" = "$(image_digest "$LOCUS_IMAGE")" ] || fail "the new release's Locus is $LOCUS_DIGEST, which is not the image the run was given"

  mkdir -p "$RELEASES/$TREE_VERSION" "$RELEASES/$NEW_VERSION"
  "$ROOT/scripts/release/scaffold.sh" "$RELEASES/$TREE_VERSION/cyfr-scaffold.tar.gz" "$OLD_VERSION" "$OLD_DIGEST" "$LOCUS_DIGEST" >"$WORK/scaffold.log" 2>&1 ||
    fail "old scaffold did not build: $(tail -n 20 "$WORK/scaffold.log")"
  "$ROOT/scripts/release/scaffold.sh" "$RELEASES/$NEW_VERSION/cyfr-scaffold.tar.gz" "$NEW_VERSION" "$NEW_DIGEST" "$LOCUS_DIGEST" >"$WORK/scaffold.log" 2>&1 ||
    fail "new scaffold did not build: $(tail -n 20 "$WORK/scaffold.log")"
  scaffold_on_net "$RELEASES/$TREE_VERSION/cyfr-scaffold.tar.gz" "$PROOF_NET"
  scaffold_on_net "$RELEASES/$NEW_VERSION/cyfr-scaffold.tar.gz" "$PROOF_NET"

  schema="$(release_schema "ghcr.io/cyfrworks/cyfr:$NEW_VERSION")" || exit 1
  if [ "$CASE" = update-refused ]; then
    schema="$(printf 'not %s' "$schema" | sha256sum | cut -c1-64)"
  fi
  caddy="$(pinned_digest caddy "$ROOT/docker-compose.yml")"
  tailscale="$(pinned_digest tailscale/tailscale "$ROOT/docker-compose.yml")"
  release_manifest "$RELEASES/$NEW_VERSION" "$NEW_VERSION" "$NEW_DIGEST" "$NO_ENTERPRISE_IMAGE" "$LOCUS_DIGEST" "$caddy" "$tailscale" "$schema"
  ok "old $OLD_VERSION (${OLD_DIGEST:7:12}), new $NEW_VERSION (${NEW_DIGEST:7:12}), Locus ${LOCUS_DIGEST:7:12}, schema ${schema:0:12}"

  release_cli "$ROOT/apps/codex" "$NEW_VERSION" "$RELEASES" "$NEW_CYFR"
  ok "built $NEW_CYFR (the releaseproof tag) reading $RELEASES"
}

project_new() {
  step "building the cyfr CLI and the Tailscale stand-in"
  mkdir -p "$WORK/bin" "$WORK/home"
  (cd "$ROOT/apps/codex" && CGO_ENABLED=0 go build -mod=readonly -o "$CYFR" .) || fail "the cyfr CLI did not build"
  if [ "$CASE" = enterprise ]; then
    STANDIN_IMAGE=""
    ok "built $CYFR"
    return
  fi
  "$HERE/tailscale-standin/build.sh" image "$STANDIN_IMAGE"
  if [ "$CASE" = shutdown ]; then
    (cd "$HERE" && CGO_ENABLED=0 go build -o "$WORK/bin/mcp-hold" mcp_hold.go) || fail "mcp-hold did not build"
  fi
  ok "built $CYFR and $STANDIN_IMAGE"

  FREE_PORT="$(pick_port)"
  PROXY_PUBLISH="127.0.0.1:$(pick_port)"
  while [ "$PROXY_PUBLISH" = "127.0.0.1:$FREE_PORT" ]; do
    PROXY_PUBLISH="127.0.0.1:$(pick_port)"
  done

  step "starting local account directory stand-in"
  DIR_PORT="$(pick_port)"
  python3 -I "$ROOT/tests/registry-stand-in/standin.py" \
    --address 0.0.0.0 --port "$DIR_PORT" --origin "http://dir.test:$DIR_PORT" \
    --state "$WORK/dir.state.json" --ready-file "$WORK/dir.ready" >"$WORK/dir.log" 2>&1 &
  DIR_PID=$!
  local closes=$((SECONDS + 30))
  until [ -s "$WORK/dir.ready" ]; do
    [ "$SECONDS" -lt "$closes" ] || fail "directory stand-in did not start: $(cat "$WORK/dir.log" 2>/dev/null || true)"
    sleep 0.1
  done
  ok "directory stand-in listening on 0.0.0.0:$DIR_PORT (http://dir.test:$DIR_PORT)"

  if update_case; then
    PROOF_NET="$(pick_net)" || fail "no free 172.16.241-254 subnet for the project"
    update_releases
    step "extracting the old release's scaffold and writing .env (net ${PROOF_NET}.0/24)"
    tar -xzf "$RELEASES/$TREE_VERSION/cyfr-scaffold.tar.gz" -C "$WORK" || fail "old scaffold did not extract"
    mv "$WORK/docker-compose.yml" "$WORK/docker-compose.yml.held"
  else
    PROOF_NET="$(pick_net)" || fail "no free 172.16.241-254 subnet for the project"
    step "laying down the stack files and writing .env via cyfr up (net ${PROOF_NET}.0/24)"
    if ! docker image inspect "$DEBIAN_HELPER" >/dev/null 2>&1; then
      "$ROOT/scripts/ci/retry.sh" docker pull --quiet "$DEBIAN_HELPER" >/dev/null || fail "could not pull $DEBIAN_HELPER"
    fi
    cp "$ROOT/apps/locus/keeper/seccomp/keeper.json" "$WORK/keeper.seccomp.json"
    cp "$ROOT/apps/locus/keeper/seccomp/container.json" "$WORK/container.seccomp.json"
    cp "$ROOT/.env.example" "$WORK/.env.example"
    cp "$ROOT/Caddyfile" "$WORK/Caddyfile"
    cp "$ROOT/.env.locus.example" "$WORK/.env.locus.example"
  fi
  cli_ok init up --no-interactive --no-pull
  [ -f "$WORK/.env" ] || fail "cyfr up's first run wrote no .env"
  local named
  named="$(env_value COMPOSE_PROJECT_NAME)"
  [ -n "$named" ] || update_case || fail "cyfr up's first run wrote no COMPOSE_PROJECT_NAME"
  if [ -n "$named" ]; then
    # The first run took the name it wrote; the project is the run's own instead.
    docker volume rm "${named}_cyfr-folder" >/dev/null || fail "cyfr up's first run did not mark its project as the folder's"
    env_set COMPOSE_PROJECT_NAME "$RUN"
  fi

  if update_case; then
    mv "$WORK/docker-compose.yml.held" "$WORK/docker-compose.yml"
    cp "$HERE/compose.yml" "$WORK/docker-compose.override.yml"
    update_overlay
  else
    materialize_compose "$WORK/docker-compose.yml"
    cp "$HERE/compose.yml" "$WORK/docker-compose.override.yml"
    if [ "$CASE" = runtime ]; then
      runtime_overlay
    fi
  fi

  env_set CYFR_PORT "$FREE_PORT"
  env_set CYFR_DIRECTORY_URL "http://dir.test:$DIR_PORT"
  if [ "$CASE" = shutdown ]; then
    env_set CYFR_PRIVATE_EGRESS_TARGETS "locus,shutdown-upstream"
  fi
  if ! update_case; then
    env_set PROOF_APP_IMAGE "$IMAGE"
    if [ "$CASE" = runtime ]; then
      env_set PROOF_LOCUS_IMAGE "$LOCUS_IMAGE"
    else
      env_set PROOF_LOCUS_IMAGE "$DEBIAN_HELPER"
    fi
  fi
  env_set PROOF_GATEWAY "${PROOF_NET}.129"
  env_set PROOF_TAILSCALE_IMAGE "$STANDIN_IMAGE"
  (umask 077 && printf 'tskey-auth-proof%s\n' "$(od -An -N16 -tx1 /dev/urandom | tr -d ' \n')" >"$AUTH_KEY_FILE")
  ok "wrote $WORK/.env (CYFR_PORT=$FREE_PORT, CYFR_BROWSER=$(env_value CYFR_BROWSER))"
  proof_caddyfile
}

# ---------------------------------------------------------------------------
# enterprise (`cyfr up --enterprise` is refused with cyfr-hostd guidance)
# ---------------------------------------------------------------------------

enterprise_case() {
  local status=0
  step "enterprise: cyfr up --enterprise refuses cleanly and points to cyfr-hostd"
  cli_run enterprise-init up --enterprise --no-interactive --no-pull || status=$?
  [ "$status" -ne 0 ] || fail "cyfr up --enterprise exited 0: $(cat "$WORK/enterprise-init.log")"
  for expected_text in "cyfr-hostd" "ghcr.io/cyfrworks/cyfr-enterprise" "nothing was changed"; do
    grep -qF -- "$expected_text" "$WORK/enterprise-init.log" ||
      fail "cyfr up --enterprise refusal missing '$expected_text': $(cat "$WORK/enterprise-init.log")"
  done
  [ ! -e "$WORK/.env" ] && [ ! -e "$WORK/data" ] || fail "refused --enterprise created .env or data/"
  ok "cyfr up --enterprise exited $status with cyfr-hostd guidance and left folder untouched"
}

# ---------------------------------------------------------------------------
# bind
# ---------------------------------------------------------------------------

host_address() {
  ip -4 -o addr show scope global 2>/dev/null |
    awk '!done && $2 !~ /^(docker|br-|veth)/ { split($4, a, "/"); print a[1]; done = 1 }'
}

shipped_ports() {
  local profile=()
  case "$1" in domain | tailnet) profile=(--profile "$1") ;; esac
  (cd "$WORK" && docker compose --project-name "$RUN-shipped" -f "$WORK/docker-compose.yml" ${profile[@]+"${profile[@]}"} config --format json) |
    python3 -I -c '
import json, sys
for name, s in sorted(json.load(sys.stdin)["services"].items()):
    for p in s.get("ports", []):
        print("%s %s:%s:%s/%s" % (name, p.get("host_ip", ""), p.get("published", ""), p["target"], p.get("protocol", "tcp")))' | sort
}

proxy_trust_refused() {
  local status=0
  ! grep -qE '^CYFR_TRUSTED_PROXY_(HOPS|CIDRS)=' "$WORK/.env" || fail ".env already states proxy trust"
  cp "$WORK/.env" "$WORK/.env.untrusted"
  cli_run proxy-untrusted access browser proxy --domain proof-home.example --yes || status=$?
  [ "$status" -eq 1 ] || fail "cyfr access browser proxy without trust exited $status, not 1"
  sentence access_proxy_trust_missing "$WORK/proxy-untrusted.log" >/dev/null ||
    fail "missing access_proxy_trust_missing sentence: $(tail -n 10 "$WORK/proxy-untrusted.log")"
  cmp -s "$WORK/.env" "$WORK/.env.untrusted" || fail "refused switch changed .env"
  [ -z "$(running)" ] || fail "refused switch left '$(running)' running"
  ok "without trust, cyfr access browser proxy exits 1, .env unchanged, nothing running"
}

bind_checks() {
  local kind="$1" port publish publication bound answer gateway hostip why front service id path said
  port="$(env_value CYFR_PORT)"
  publish="$(env_value CYFR_PROXY_PUBLISH)"

  step "$kind: cyfrd holds fixed addresses (${PROOF_NET}.130 on default, ${PROOF_NET}.2 on locus)"
  for pair in "default=${PROOF_NET}.130" "locus=${PROOF_NET}.2"; do
    answer="$(docker inspect "$cyfr_id" --format "{{(index .NetworkSettings.Networks \"${RUN}_${pair%%=*}\").IPAddress}}")"
    [ "$answer" = "${pair#*=}" ] || fail "cyfrd's ${pair%%=*} address is $answer, not ${pair#*=}"
  done
  ok "cyfrd is ${PROOF_NET}.130 on default and ${PROOF_NET}.2 on locus"

  step "$kind: listeners bind their fixed addresses and sockets alone"
  bound="$(listens_at "$cyfr_id")"
  [ "$bound" = "${PROOF_NET}.130:$port" ] || fail "cyfrd listens at '$bound', not at ${PROOF_NET}.130:$port alone"
  case "$kind" in
    domain | tailnet)
      listening_unix "$cyfr_id" /run/cyfr-edge/http.sock || fail "in $kind cyfrd is not listening on /run/cyfr-edge/http.sock"
      ok "cyfrd listens on ${PROOF_NET}.130:$port and /run/cyfr-edge/http.sock, and nowhere else"
      ;;
    *)
      ! listening_unix "$cyfr_id" /run/cyfr-edge/http.sock || fail "in $kind cyfrd still listens on /run/cyfr-edge/http.sock"
      ok "cyfrd listens on ${PROOF_NET}.130:$port and nowhere else, with no edge socket"
      ;;
  esac

  step "$kind: published ports on cyfrd, proxies and shipped compose file"
  if [ "$kind" = proxy ]; then
    publication="$(publication_answer -H 'host: proof-home.example' -H 'x-forwarded-proto: https' "http://$publish/api/health")"
  else
    publication="$(publication_answer "http://$(proxy_publish)/api/health")"
  fi
  why="$(proxy_publication_holds "$kind" "$publish" "$(docker inspect "$cyfr_id" --format '{{json .NetworkSettings.Ports}}')" \
    "$port" "$publication" "$(proxy_publish)")" || fail "in $kind: $why"
  if [ "$kind" = proxy ]; then
    # nginx writes where it goes to as the Host until it is told otherwise.
    for path in /login /api/health; do
      answer="$(curl -sS -m 10 -H 'host: proof-home.example' -w ' %{http_code}' "http://$publish$path")"
      [[ "$answer" == *'"reason":"scheme_unsaid"'*' 503' ]] || fail "a proxy that says no scheme is answered '$answer' at $path"
      for said in 'x-forwarded-proto: https' 'accept: */*'; do
        answer="$(curl -sS -m 10 -H "$said" -w ' %{http_code}' "http://$publish$path")"
        [[ "$answer" == *'"reason":"host_unsaid"'*' 503' ]] || fail "a proxy that says $publish as the Host is answered '$answer' at $path ($said)"
      done
      curl -fsS -m 10 -o /dev/null "http://localhost:$port$path" || fail "$path is not answered at http://localhost:$port"
    done
    for said in 'does not say once in X-Forwarded-Proto' 'writes where it goes to as the Host'; do
      for _ in {1..20}; do
        answer="$(docker logs "$cyfr_id" 2>&1 | grep -c "$said" || true)"
        [ "$answer" = 0 ] || break
        sleep 0.5
      done
      [ "$answer" = 1 ] || fail "cyfrd's log says $answer times, not once, that a proxy $said"
    done
    ok "a proxy that leaves out the scheme or the host serves nobody, and the log says each once"
  fi
  for id in $(docker ps -q --no-trunc --filter "label=com.docker.compose.project=$RUN"); do
    [ "$id" = "$cyfr_id" ] && continue
    service="$(docker inspect -f '{{index .Config.Labels "com.docker.compose.service"}}' "$id")"
    answer="$(docker port "$id" || true)"
    case "$service" in
      caddy)
        [ "$(printf '%s\n' "$answer" | sed 's/:[0-9]*$//')" = "80/tcp -> 127.0.0.1" ] ||
          fail "caddy publishes '$answer', not loopback port 80 alone"
        ;;
      *)
        [ -z "$answer" ] || fail "$service publishes '$answer', expected none"
        ;;
    esac
  done
  answer="$(shipped_ports "$kind")"
  case "$kind" in
    domain) expected="$(printf '%s\n' "caddy :443:443/tcp" "caddy :443:443/udp" "caddy :80:80/tcp" | sort)" ;;
    *) expected="" ;;
  esac
  why="$(published_ports_hold "$answer" "$expected")" || fail "in $kind shipped ports: $why"
  ok "ports hold in $kind"

  step "$kind: seccomp container profile on cyfrd, teller and active proxy"
  seccomp_holds cyfrd "$CONTAINER_PROFILE" probe
  seccomp_holds teller "$CONTAINER_PROFILE" probe
  case "$kind" in
    domain) seccomp_holds caddy "$CONTAINER_PROFILE" probe ;;
    tailnet) seccomp_holds tailscale "$CONTAINER_PROFILE" probe ;;
  esac

  step "$kind: loopback health & isolation from edge, teller, bridge, locus and host IP"
  curl -fsS -m 10 "http://$(published)/api/health/ready" >"$WORK/ready.json" || fail "GET /api/health/ready failed"
  curl -fsS -m 10 "http://$(published)/api/health" >"$WORK/health.json" || fail "GET /api/health failed"
  ok "loopback /api/health/ready and /api/health -> 200"
  if docker network inspect "${RUN}_edge" >/dev/null 2>&1; then
    answer="$(fetched "$(from_network edge "http://${PROOF_NET}.130:$port/api/health")")"
    case "$(jget "$answer" error)" in refused | timeout) ;; *) fail "edge reached cyfrd:$port: $answer" ;; esac
  fi
  answer="$(fetched "$(from_network teller "http://${PROOF_NET}.130:$port/api/health")")"
  case "$(jget "$answer" error)" in refused | timeout) ;; *) fail "teller reached cyfrd:$port: $answer" ;; esac
  answer="$(fetched "$(from_network locus "http://${PROOF_NET}.130:$port/api/health")")"
  case "$(jget "$answer" error)" in refused | timeout) ;; *) fail "locus reached cyfrd:$port: $answer" ;; esac
  gateway="$(docker network inspect bridge --format '{{range .IPAM.Config}}{{.Gateway}} {{end}}' | awk '{print $1}')"
  answer="$(fetched "$(from_network bridge "http://${PROOF_NET}.130:$port/api/health")")"
  case "$(jget "$answer" error)" in refused | timeout) ;; *) fail "bridge reached cyfrd:$port: $answer" ;; esac
  answer="$(fetched "$(from_network bridge "http://$gateway:$port/api/health")")"
  case "$(jget "$answer" error)" in refused | timeout) ;; *) fail "bridge reached gateway:$port: $answer" ;; esac
  hostip="$(host_address)"
  [ -n "$hostip" ] || fail "this host has no non-loopback IPv4 address outside Docker's bridges to ask"
  local st=0
  curl -sS -o /dev/null -w '%{http_code}' -m 5 "http://$hostip:$port/api/health" >/dev/null 2>&1 || st=$?
  [ "$st" -eq 7 ] || fail "host address $hostip:$port did not refuse (curl $st)"
  answer="$(fetched "$(from_network locus "http://${PROOF_NET}.2:$port/api/health")")"
  case "$(jget "$answer" error)" in refused | timeout) ;; *) fail "locus reached cyfrd at ${PROOF_NET}.2:$port: $answer" ;; esac
  ok "isolation holds, and nobody on the locus network reaches cyfrd at either address"

  step "$kind: readiness through active proxy and 421 on foreign Host"
  case "$kind" in
    domain)
      front="$(compose port caddy 80)"
      curl -fsS -m 10 -H "host: $(env_value CYFR_HOST)" "http://$front/api/health/ready" >"$WORK/caddy-ready.json" ||
        fail "readiness through Caddy failed"
      [ -s "$WORK/caddy-ready.json" ] || fail "readiness through Caddy returned an empty body"
      local bad_code bad_body
      rm -f "$WORK/caddy-wrong.head" "$WORK/caddy-wrong.body"
      bad_code="$(curl -sS -D "$WORK/caddy-wrong.head" -o "$WORK/caddy-wrong.body" -w '%{http_code}' -m 10 -H 'host: wrong.example' "http://$front/api/health")"
      bad_body="$(cat "$WORK/caddy-wrong.body")"
      [ -z "$bad_body" ] && [ -z "$(hsts_in "$(cat "$WORK/caddy-wrong.head")")" ] ||
        fail "Caddy proxied or answered foreign Host wrong.example (status $bad_code, body '$bad_body')"
      bad_code="$(curl -sS -o /dev/null -w '%{http_code}' -m 10 -H 'host: wrong.example' "http://$(published)/api/health")"
      [ "$bad_code" = 421 ] || fail "foreign Host answered $bad_code, not 421"
      ok "Caddy serves $(env_value CYFR_HOST) alone and foreign Host answers 421 at cyfrd"
      ;;
    tailnet)
      standin_ca
      answer="$(fetched "$(tailnet_fetch "https://$(env_value CYFR_HOST)/api/health/ready")")"
      [ "$(jget "$answer" status)" = 200 ] || fail "readiness through Serve answered: $answer"
      answer="$(fetched "$(tailnet_fetch --host wrong.example "https://$(env_value CYFR_HOST)/api/health")")"
      [ "$(jget "$answer" status)" = 421 ] || fail "foreign Host through Serve answered: $answer"
      ok "Serve serves $(env_value CYFR_HOST) -> 200 and foreign Host -> 421"
      ;;
    proxy)
      curl -fsS -m 10 -H "host: $(env_value CYFR_HOST)" -H 'x-forwarded-proto: https' "http://$publish/api/health/ready" >/dev/null ||
        fail "readiness through proxy publication failed"
      local bad_code
      bad_code="$(curl -sS -o /dev/null -w '%{http_code}' -m 10 -H 'host: wrong.example' -H 'x-forwarded-proto: https' "http://$publish/api/health")"
      [ "$bad_code" = 421 ] || fail "foreign Host at proxy publication answered $bad_code, not 421"
      ok "proxy publication serves $(env_value CYFR_HOST) -> 200 and foreign Host -> 421"
      ;;
    none)
      local bad_code
      bad_code="$(curl -sS -o /dev/null -w '%{http_code}' -m 10 -H 'host: wrong.example' "http://$(published)/api/health")"
      [ "$bad_code" = 421 ] || fail "foreign Host in none answered $bad_code, not 421"
      ok "none serves localhost -> 200 and foreign Host -> 421"
      ;;
  esac
}

bind_case() {
  local kind name
  for kind in none tailnet domain proxy; do
    step "bind: $kind"
    case "$kind" in
      none) ;;
      tailnet)
        cli_ok down down
        cli_ok access-tailnet access browser tailnet --tailscale-auth-key-file "$AUTH_KEY_FILE" --yes
        ;;
      domain)
        cli_ok down down
        cli_ok access-domain access browser domain --domain proof-home.example --yes
        ;;
      proxy)
        cli_ok down down
        proxy_trust_refused
        cli_ok access-proxy access browser proxy --domain proof-home.example --publish "$(proxy_publish)" --proxy-hops 1 --yes
        ;;
    esac
    cli_ok "up-$kind" up
    case "$kind" in
      none) expect_head none localhost ;;
      tailnet)
        name="$(node_name)"
        [[ "$name" == *.proof.ts.net ]] || fail "joined node name is ${name:-none}"
        expect_head tailnet "$name"
        expect_serve_open "$name"
        ;;
      domain) expect_head domain proof-home.example ;;
      proxy) expect_head proxy proof-home.example ;;
    esac
    bind_checks "$kind"
  done
}

# ---------------------------------------------------------------------------
# modes
# ---------------------------------------------------------------------------

FORGED_IDENTITY=(
  "X-Forwarded-For: 203.0.113.9" "X-Forwarded-Proto: https" "X-Forwarded-Host: evil.example"
  "Forwarded: for=198.51.100.1" "Tailscale-User-Login: operator@example.com" "Tailscale-User-Name: Operator"
  "Tailscale-User-Profile-Pic: https://evil.example/p.png" "Tailscale-Funnel-Request: ?1"
  "Tailscale-Headers-Info: https://evil.example/info" 'Tailscale-App-Capabilities: {"evil.example/cap":[{}]}'
)

refused_before_start() {
  local what="$1" code="$2" status=0
  shift 2
  cli_run refused-up up || status=$?
  [ "$status" -ne 0 ] || fail "$what: cyfr up started the stack"
  if [ "$code" != "-" ]; then
    sentence "$code" "$WORK/refused-up.log" "$@" >/dev/null ||
      fail "$what: cyfr up did not say $code: $(tail -n 10 "$WORK/refused-up.log")"
  fi
  [ -z "$(running)" ] || fail "$what: left '$(running)' running"
  ok "$what refused before starting anything"
}

modes_domain_checks() {
  local front host unsigned signed plain forged why res port
  front="$(compose port caddy 80)"
  host="$(env_value CYFR_HOST)"
  port="$(env_value CYFR_PORT)"

  # HSTS through Caddy
  rm -f "$WORK/caddy.head"
  curl -fsS -m 10 -D "$WORK/caddy.head" -o /dev/null -H "host: $host" "http://$front/api/health" || fail "Caddy /api/health failed"
  [ "$(hsts_in "$(cat "$WORK/caddy.head")")" = "$HSTS" ] ||
    fail "through Caddy HSTS is '$(hsts_in "$(cat "$WORK/caddy.head")")', not '$HSTS'"

  # Anonymous refusal plain & forged (proof.Caddyfile serves plain HTTP, so Caddy
  # sets X-Forwarded-Proto: http and strips any client-forged X-Forwarded-Proto: https).
  local hargs=() h forged_proto
  for h in "${FORGED_IDENTITY[@]}"; do hargs+=(--header "$h"); done
  forged_proto="$(fetched "$(from_network edge --method POST --host "$host" --header "origin: https://$host" --header 'content-type: application/json' --body '{}' "${hargs[@]}" "http://caddy:80/api/v2/call/athanor.get")")"
  [ "$(jget "$forged_proto" status)" = 403 ] || fail "Caddy did not strip forged X-Forwarded-Proto: https ($forged_proto)"
  plain="$(fetched "$(from_network edge --method POST --host "$host" --header "origin: http://$host" --header 'content-type: application/json' --body '{}' "http://caddy:80/api/v2/call/athanor.get")")"
  forged="$(fetched "$(from_network edge --method POST --host "$host" --header "origin: http://$host" --header 'content-type: application/json' --body '{}' "${hargs[@]}" "http://caddy:80/api/v2/call/athanor.get")")"
  why="$(anonymous_refused "$plain" "$forged")" || fail "domain anonymous refusal: $why"

  # Sign in at http://proof-home.example through Caddy and verify cookie + localhost cookie isolation
  res="$(helper sign-in "$(python3 -I -c 'import json, sys; print(json.dumps({
    "accounts_file": sys.argv[1], "name": sys.argv[2],
    "origin": f"http://{sys.argv[3]}", "at": f"http://{sys.argv[4]}"
  }))' "$ACCOUNTS_FILE" "$PERSON_NAME" "$host" "$front")")" || fail "domain sign-in failed"
  BROWSER_COOKIE="$(jget "$res" cookie)"
  unsigned="$plain"
  signed="$(fetched "$(from_network edge --method POST --host "$host" --header "origin: http://$host" --header 'content-type: application/json' --header "cookie: cyfr_session=$BROWSER_COOKIE" --body '{}' "http://caddy:80/api/v2/call/athanor.get")")"
  why="$(cookie_holds "$unsigned" "$signed" "$PERSON_ATHANOR")" || fail "domain cookie check: $why"
  # Positive control: confirm PERSON_COOKIE is still live on the loopback listener
  # before asserting that Caddy/domain rejects it.
  local lo_code lo_body
  lo_body="$(curl -sS -m 10 -X POST -H "host: localhost:$port" -H "origin: http://localhost:$port" \
    -H 'content-type: application/json' -H "cookie: cyfr_session=$PERSON_COOKIE" \
    -w '\n%{http_code}' --data '{}' "http://$(published)/api/v2/call/athanor.get")"
  lo_code="$(printf '%s\n' "$lo_body" | tail -n 1)"
  lo_body="$(printf '%s\n' "$lo_body" | sed '$d')"
  [ "$lo_code" = 200 ] && [ "$(jget "$lo_body" athanor athanor)" = "$PERSON_ATHANOR" ] ||
    fail "positive control failed: loopback cookie did not open localhost ($lo_code)"
  # Loopback session cookie must not open http://proof-home.example
  local leak
  leak="$(fetched "$(from_network edge --method POST --host "$host" --header "origin: http://$host" --header 'content-type: application/json' --header "cookie: cyfr_session=$PERSON_COOKIE; __Host-cyfr_session=$PERSON_COOKIE" --body '{}' "http://caddy:80/api/v2/call/athanor.get")")"
  why="$(anonymous_refused "$unsigned" "$leak")" || fail "loopback cookie leaked at domain: $why"

  # Origin & /sync WebSocket check through Caddy
  helper check-origin-ws "$(python3 -I -c 'import json, sys; print(json.dumps({
    "accounts_file": sys.argv[1], "name": sys.argv[2],
    "origin": f"http://{sys.argv[3]}", "at": f"http://{sys.argv[4]}",
    "cookie": sys.argv[5]
  }))' "$ACCOUNTS_FILE" "$PERSON_NAME" "$host" "$front" "$BROWSER_COOKIE")" >/dev/null || fail "domain origin/ws check failed"
  ok "domain: HSTS, forged-header refusal, session cookie isolation, Origin and /sync WebSocket hold"
}

modes_tailnet_checks() {
  local name answer values hargs=() h plain forged why host code res
  name="$(env_value CYFR_HOST)"

  # HSTS on 200, 404, 401; 421 + no HSTS for loopback hosts
  for spec in "/api/health:200" "/proof-no-such-route:404"; do
    local path="${spec%:*}" want_code="${spec#*:}"
    answer="$(fetched "$(tailnet_fetch "https://$name$path")")"
    [ "$(jget "$answer" status)" = "$want_code" ] || fail "through Serve $path answered $(jget "$answer" status), not $want_code"
    values="$(hsts_of "$answer")"
    [ "$values" = "$HSTS" ] || fail "through Serve $path HSTS is '${values:-none}', not '$HSTS'"
  done
  for h in "${FORGED_IDENTITY[@]}"; do hargs+=(--header "$h"); done
  plain="$(fetched "$(tailnet_fetch --method POST --header "origin: https://$name" --header 'content-type: application/json' --body '{}' "https://$name/api/v2/call/athanor.get")")"
  forged="$(fetched "$(tailnet_fetch --method POST --header "origin: https://$name" --header 'content-type: application/json' --body '{}' "${hargs[@]}" "https://$name/api/v2/call/athanor.get")")"
  [ "$(hsts_of "$plain")" = "$HSTS" ] || fail "401 through Serve missing HSTS"
  why="$(anonymous_refused "$plain" "$forged")" || fail "tailnet anonymous refusal: $why"

  for host in localhost 127.0.0.1 LocalHost; do
    answer="$(fetched "$(tailnet_fetch --host "$host" "https://$name/api/health")")"
    [ "$(jget "$answer" status)" = 421 ] || fail "through Serve with Host $host answered $answer, not 421"
    [ -z "$(hsts_of "$answer")" ] || fail "421 for Host $host carried HSTS"
  done

  # Loopback listener carries no HSTS
  rm -f "$WORK/lo.head"
  code="$(curl -sS -o /dev/null -D "$WORK/lo.head" -w '%{http_code}' -m 10 "http://$(published)/api/health")"
  [ "$code" = 200 ] && [ -z "$(hsts_in "$(cat "$WORK/lo.head")")" ] || fail "loopback carried HSTS or failed ($code)"

  # Origin, session cookie, and /sync WebSocket checks over Serve TLS.
  # Emissary enforces Origin before upgrading /sync (403 on foreign origin) and
  # checks the session cookie inside the WebSocket handshake after upgrade.
  local key
  key="$(od -An -N16 -tx1 /dev/urandom | tr -d ' \n' | python3 -I -c 'import base64, sys; print(base64.b64encode(bytes.fromhex(sys.stdin.read().strip())).decode())')"
  answer="$(fetched "$(tailnet_fetch --header "origin: https://evil.example" --header 'connection: Upgrade' --header 'upgrade: websocket' --header 'sec-websocket-version: 13' --header "sec-websocket-key: $key" "https://$name/sync")")"
  [ "$(jget "$answer" status)" = 403 ] || fail "/sync through Serve with evil origin answered $(jget "$answer" status), not 403"
  local challenge_resp req_frag signed_frag signin_resp ts_cookie
  challenge_resp="$(fetched "$(tailnet_fetch --method POST --header "origin: https://$name" --header 'content-type: application/json' --body '{}' "https://$name/auth/sign-in")")"
  [ "$(jget "$challenge_resp" status)" = 200 ] || fail "tailnet /auth/sign-in challenge failed: $challenge_resp"
  req_frag="$(python3 -I -c 'import json, sys; print(json.loads(json.loads(sys.argv[1])["body"])["request"])' "$challenge_resp")"
  signed_frag="$(cd "$ROOT" && node --input-type=module -e '
    import { accountsIn } from "./tests/lib/accounts.mjs";
    import { passkeySigns } from "./tests/lib/home.mjs";
    const acc = accountsIn(process.argv[1])[process.argv[2]];
    console.log(passkeySigns(acc, process.argv[3]));
  ' "$ACCOUNTS_FILE" "$PERSON_NAME" "$req_frag")"
  signin_resp="$(fetched "$(tailnet_fetch --method POST --header "origin: https://$name" --header 'content-type: application/json' --body "{\"signed\":\"$signed_frag\"}" "https://$name/auth/sign-in")")"
  [ "$(jget "$signin_resp" status)" = 200 ] || fail "tailnet /auth/sign-in verify failed: $signin_resp"
  ts_cookie="$(python3 -I -c '
import json, sys
for line in json.loads(sys.argv[1]).get("headers", {}).get("Set-Cookie", []):
    part = line.split(";", 1)[0]
    if part.startswith("__Host-cyfr_session="):
        print(part.split("=", 1)[1]); break
' "$signin_resp")"
  [ -n "$ts_cookie" ] || fail "tailnet /auth/sign-in returned no __Host-cyfr_session cookie"

  local signed_ath evil_ath ws_evil ws_ok
  signed_ath="$(fetched "$(tailnet_fetch --method POST --header "origin: https://$name" --header 'content-type: application/json' --header "cookie: __Host-cyfr_session=$ts_cookie" --body '{}' "https://$name/api/v2/call/athanor.get")")"
  why="$(cookie_holds "$plain" "$signed_ath" "$PERSON_ATHANOR")" || fail "tailnet cookie check: $why"
  evil_ath="$(fetched "$(tailnet_fetch --method POST --header "origin: https://evil.example" --header 'content-type: application/json' --header "cookie: __Host-cyfr_session=$ts_cookie" --body '{}' "https://$name/api/v2/call/athanor.get")")"
  [ "$(jget "$evil_ath" status)" = 403 ] || fail "tailnet foreign origin answered $(jget "$evil_ath" status), not 403"
  ws_evil="$(fetched "$(tailnet_fetch --header "origin: https://evil.example" --header "cookie: __Host-cyfr_session=$ts_cookie" --header 'connection: Upgrade' --header 'upgrade: websocket' --header 'sec-websocket-version: 13' --header "sec-websocket-key: $key" "https://$name/sync")")"
  [ "$(jget "$ws_evil" status)" = 403 ] || fail "tailnet /sync with foreign origin + cookie answered $(jget "$ws_evil" status), not 403"
  ws_ok="$(fetched "$(tailnet_fetch --header "origin: https://$name" --header "cookie: __Host-cyfr_session=$ts_cookie" --header 'connection: Upgrade' --header 'upgrade: websocket' --header 'sec-websocket-version: 13' --header "sec-websocket-key: $key" "https://$name/sync")")"
  [ "$(jget "$ws_ok" status)" = 101 ] || fail "tailnet /sync with own origin + cookie answered $(jget "$ws_ok" status), not 101"
  ok "tailnet: HSTS, 421 on loopback Host, forged-header refusal, session cookie, Origin and /sync 101 hold"
}

modes_case() {
  local m sentence_text name JOINED=""
  step "modes: initial up in none and person setup"
  cli_ok up-none up
  expect_head none localhost
  setup_person up-none

  step "modes: COMPOSE_PROFILES in environment starts neither proxy"
  cli_ok down down
  [ -z "$(running)" ] || fail "cyfr down left '$(running)' running"
  cli_ok up-profiles COMPOSE_PROFILES=domain,tailnet up
  expect_head none localhost

  step "modes: refusals before start (COMPOSE_PROFILES, incoherent host, CYFR_CRYPTO_KEYRING, unknown CYFR_*)"
  cli_ok down down
  env_set COMPOSE_PROFILES domain,tailnet
  refused_before_start "COMPOSE_PROFILES in .env" compose_env_refused key=COMPOSE_PROFILES
  env_set COMPOSE_PROFILES

  env_set CYFR_HOST cyfr.example.com
  refused_before_start "none with another host" access_none_mismatch key=CYFR_HOST value=cyfr.example.com
  sentence_text="$(expected "sentence of the head 'none with a host'" head_sentence 'none with a host')" || exit 1
  grep -qF -- "$sentence_text" "$WORK/refused-up.log" || fail "cyfr up's sentence is not the refused head's own"
  env_set CYFR_HOST localhost

  env_set CYFR_CRYPTO_KEYRING '{"primary":"k1","keys":{"k1":"deadbeef"}}'
  refused_before_start "CYFR_CRYPTO_KEYRING in .env" -
  grep -qF "CYFR_CRYPTO_KEYRING" "$WORK/refused-up.log" || fail "keyring refusal did not name CYFR_CRYPTO_KEYRING"
  env_set CYFR_CRYPTO_KEYRING

  env_set CYFR_UNKNOWN_PROOF_VAR 1
  refused_before_start "unknown CYFR_* in .env" -
  grep -qF "CYFR_UNKNOWN_PROOF_VAR" "$WORK/refused-up.log" || fail "unknown setting refusal did not name it"
  env_set CYFR_UNKNOWN_PROOF_VAR

  step "modes: empty CYFR_BROWSER finishes as none"
  env_set CYFR_BROWSER
  cli_ok up-no-kind up
  expect_head none localhost

  step "modes: every ordered pair of none, tailnet and domain while running"
  for m in domain tailnet none tailnet domain none; do
    step "modes: switch to $m"
    case "$m" in
      none) cli_ok "to-$m" access browser none --yes ;;
      domain) cli_ok "to-$m" access browser domain --domain proof-home.example --yes ;;
      tailnet)
        if [ -z "$JOINED" ]; then
          tailnet_join "to-$m" "--yes" || fail "tailnet join failed: $(redact_log "$WORK/to-$m.log" | tail -n 20)"
          JOINED="$(env_value CYFR_TAILNET_NODE_ID)"
        else
          cli_ok "to-$m" access browser tailnet --yes
          [ "$(env_value CYFR_TAILNET_NODE_ID)" = "$JOINED" ] ||
            fail "second switch to tailnet changed node id from $JOINED to $(env_value CYFR_TAILNET_NODE_ID)"
        fi
        ;;
    esac
    case "$m" in
      none) expect_head none localhost ;;
      domain)
        expect_head domain proof-home.example
        modes_domain_checks
        ;;
      tailnet)
        name="$(node_name)"
        expect_head tailnet "$name"
        expect_serve_open "$name"
        standin_ca
        modes_tailnet_checks
        ;;
    esac
  done
}

# ---------------------------------------------------------------------------
# interrupt
# ---------------------------------------------------------------------------

FAULTS="$WORK/faults"

shim_install() {
  mkdir -p "$WORK/shim" "$FAULTS"
  cat >"$WORK/shim/docker" <<SH
#!/usr/bin/env bash
stops() { printf '%s\n' "\$@" | grep -qxE 'stop|rm|down|kill'; }
pause() {
  mv "$FAULTS/pause-\$1" "$FAULTS/pausing.\$\$" 2>/dev/null || return 0
  echo "\$\$" >"$FAULTS/paused"
  kill -STOP "\$\$"
}
if [ "\${1:-}" = compose ] && printf '%s\n' "\$@" | grep -qx up; then
  pause up
  if mv "$FAULTS/refuse-up" "$FAULTS/refusing.\$\$" 2>/dev/null; then
    echo "docker (the proof's): this up fails before it runs, as the run asked" >&2
    exit 1
  fi
  if mv "$FAULTS/late-fail-up" "$FAULTS/failing-late.\$\$" 2>/dev/null; then
    "$REAL_DOCKER" "\$@"
    for _ in {1..120}; do
      curl -fsS -m 2 -o /dev/null "http://$(published)/api/health/ready" 2>/dev/null && : >"$FAULTS/had-opened" && break
      sleep 0.5
    done
    echo "docker (the proof's): this up fails once CYFR has opened, as the run asked" >&2
    exit 1
  fi
  if mv "$FAULTS/fail-up" "$FAULTS/failing.\$\$" 2>/dev/null; then
    "$REAL_DOCKER" "\$@"
    : >"$FAULTS/fail-stop"
    echo "docker (the proof's): this up fails once it has run, as the run asked" >&2
    exit 1
  fi
fi
if [ -e "$FAULTS/release-pulls" ]; then
  printf '%s\n' "\$*" >>"$FAULTS/calls"
  if [ "\$#" -eq 2 ] && [ "\$1" = pull ] && grep -qxF -- "\$2" "$FAULTS/release-pulls"; then
    "$REAL_DOCKER" image inspect "\$2" >/dev/null || exit 1
    echo "docker (the proof's): \$2 is in the image store by that digest"
    exit 0
  fi
fi
if printf '%s\n' "\$@" | grep -qx holders; then
  pause slots
fi
if stops "\$@"; then
  pause stop
  if [ -e "$FAULTS/fail-stop" ]; then
    echo "docker (the proof's): this call fails, as the run asked" >&2
    exit 1
  fi
fi
exec "$REAL_DOCKER" "\$@"
SH
  chmod +x "$WORK/shim/docker"
  CLI_PATH="$WORK/shim:$PATH"
}

await_paused() {
  local closes=$((SECONDS + 120)) pid
  while [ "$SECONDS" -lt "$closes" ]; do
    pid="$(cat "$FAULTS/paused" 2>/dev/null || true)"
    if [ -n "$pid" ] && [ "$(ps -o stat= -p "$pid" 2>/dev/null | cut -c1)" = T ]; then
      printf '%s\n' "$pid"
      return 0
    fi
    sleep 0.2
  done
  fail "no docker call paused within 120 s"
}

journal() {
  [ -f "$WORK/.cyfr/journal.json" ] || return 0
  jget "$(cat "$WORK/.cyfr/journal.json")" "$1"
}

uncertain_kept() {
  python3 -I - "$WORK" "$1" <<'PY' || fail "uncertain journal incomplete: $(cat "$WORK/.cyfr/journal.json")"
import json, os, sys
work, need = sys.argv[1], sys.argv[2]
j = json.load(open(os.path.join(work, ".cyfr", "journal.json")))
files = j.get("files") or []
assert j.get("old_head") and j.get("new_head"), "heads"
assert need == "any" or files, "no file named"
assert all(os.path.isfile(os.path.join(work, f)) for f in files), files
PY
}

converged() {
  local id="$1" kind
  [ ! -e "$WORK/.cyfr/journal.json" ] || fail "journal still exists: $(cat "$WORK/.cyfr/journal.json")"
  ! compgen -G "$WORK/.cyfr/compose.resolved.*" >/dev/null || fail "materialized configs left: $(ls "$WORK/.cyfr")"
  [ -f "$WORK/.cyfr/receipts/$id.json" ] || fail "no receipt for $id"
  [ "$(jget "$(cat "$WORK/.cyfr/receipts/$id.json")" state)" = completed ] || fail "receipt not completed"
  kind="$(env_value CYFR_BROWSER)"
  case "$kind" in
    "$2" | "$3") ;;
    *) fail ".env head is $kind, neither $2 nor $3" ;;
  esac
  case "$kind" in
    none) expect_head none localhost ;;
    domain) expect_head domain proof-home.example ;;
    tailnet) expect_head tailnet "$(node_name)" ;;
  esac
  ok "converged on $kind"
}

as_printed() {
  local code="$1" file="$2" count="$3" found cmd n=0
  found="$(sentence "$code" "$file")" || fail "$file holds no $code sentence: $(tail -n 10 "$file")"
  while IFS= read -r cmd; do
    [ "$n" -lt "$count" ] || break
    n=$((n + 1))
    # shellcheck disable=SC2086
    set -- ${cmd#cyfr }
    case "$1 ${2:-} ${3:-}" in "access browser none" | "access browser tailnet" | "access browser domain" | "access browser proxy") set -- "$@" --yes ;; esac
    step "as the $code sentence says: cyfr $*"
    if [ "$1 ${2:-} ${3:-}" = "access browser tailnet" ] && printf '%s\n' "$@" | grep -qx -- --new-node; then
      shift 3
      tailnet_join "printed-$n" "$*" --name cyfr-1.proof.ts.net || fail "cyfr $cmd failed"
    else
      cli_ok "printed-$n" "$@"
    fi
  done < <(jget "$found" commands | python3 -I -c 'import json, sys; print("\n".join(json.load(sys.stdin)))')
  [ "$n" -eq "$count" ] || fail "$code sentence named $n commands, expected $count"
}

interrupt_case() {
  local cli job pid id status
  shim_install
  cli_ok up-none up
  expect_head none localhost

  step "interrupt: killed after acceptance, before stop runs"
  : >"$FAULTS/pause-stop"
  cli_run kill-accepted access browser domain --domain proof-home.example --yes &
  job=$!
  cli="$(cli_pid kill-accepted)"
  pid="$(await_paused)"
  [ "$(journal phase)" = accepted ] || fail "phase is '$(journal phase)', not accepted"
  id="$(journal request_id)"
  kill -KILL "$cli"
  kill -KILL "$pid"
  wait "$job" 2>/dev/null || true
  rm -f "$FAULTS/paused"
  cli_run status-killed access status || fail "cyfr access status failed"
  # shellcheck disable=SC2016
  grep -qF -- '`cyfr access --resume`' "$WORK/status-killed.log" || fail "access status missing resume hint"
  cli_ok resume-killed access --resume
  converged "$id" none domain

  step "interrupt: killed alone while start docker child is paused"
  [ "$(env_value CYFR_BROWSER)" = none ] || cli_ok back-none access browser none --yes
  : >"$FAULTS/pause-up"
  cli_run kill-start access browser domain --domain proof-home.example --yes &
  job=$!
  cli="$(cli_pid kill-start)"
  pid="$(await_paused)"
  id="$(journal request_id)"
  [ -n "$id" ] && [ "$(env_value CYFR_BROWSER)" = domain ] || fail "start did not pause after committing domain"
  kill -KILL "$cli"
  wait "$job" 2>/dev/null || true
  status=0
  cli_run busy access --resume || status=$?
  [ "$status" -ne 0 ] || fail "resume took lock while orphan held it"
  sentence access_busy "$WORK/busy.log" >/dev/null || fail "missing access_busy sentence"
  kill -CONT "$pid"
  local closes=$((SECONDS + 180))
  while kill -0 "$pid" 2>/dev/null; do
    [ "$SECONDS" -lt "$closes" ] || fail "released docker call did not exit"
    sleep 0.5
  done
  rm -f "$FAULTS/paused"
  as_printed access_busy "$WORK/busy.log" 1
  converged "$id" none domain

  step "interrupt: failed stop leaves change uncertain and resumable"
  [ "$(env_value CYFR_BROWSER)" = domain ] || cli_ok to-domain access browser domain --domain proof-home.example --yes
  : >"$FAULTS/fail-stop"
  status=0
  cli_run uncertain access browser none --yes || status=$?
  [ "$status" -ne 0 ] || fail "switch with failed stop exited 0"
  sentence access_uncertain "$WORK/uncertain.log" >/dev/null || fail "missing access_uncertain"
  [ "$(journal phase)" = uncertain ] || fail "phase is '$(journal phase)', not uncertain"
  id="$(journal request_id)"
  [ ! -e "$WORK/.cyfr/receipts/$id.json" ] || fail "uncertain op wrote receipt"
  uncertain_kept any
  rm -f "$FAULTS/fail-stop"
  as_printed access_uncertain "$WORK/uncertain.log" 1
  converged "$id" domain none

  step "interrupt: failed start + failed rollback stop leaves uncertain with config"
  [ "$(env_value CYFR_BROWSER)" = domain ] || cli_ok to-domain-again access browser domain --domain proof-home.example --yes
  : >"$FAULTS/fail-up"
  status=0
  cli_run rollback-uncertain access browser none --yes || status=$?
  [ "$status" -ne 0 ] && [ ! -e "$FAULTS/fail-up" ] || fail "rollback-uncertain did not trigger fail-up"
  sentence access_uncertain "$WORK/rollback-uncertain.log" >/dev/null || fail "missing access_uncertain on rollback"
  [ "$(journal phase)" = uncertain ] || fail "rollback phase is '$(journal phase)'"
  id="$(journal request_id)"
  [ ! -e "$WORK/.cyfr/receipts/$id.json" ] || fail "uncertain rollback wrote receipt"
  uncertain_kept some
  rm -f "$FAULTS/fail-stop"
  as_printed access_uncertain "$WORK/rollback-uncertain.log" 1
  converged "$id" domain none

  step "interrupt: tailnet join with HTTPS off, then instruction"
  [ "$(env_value CYFR_BROWSER)" = none ] || cli_ok to-none access browser none --yes
  status=0
  tailnet_join https-off "--new-node --yes" https-off || status=$?
  [ "$status" -ne 0 ] || fail "join with HTTPS off switched"
  sentence tailnet_https_off "$WORK/https-off.log" name=cyfr.proof.ts.net >/dev/null || fail "missing tailnet_https_off"
  expect_head none localhost
  local enrolled first_id
  enrolled="$(jget "$(docker run --rm --name "$(one_off_name ts-state)" -v "${RUN}_tailscale_state:/var/lib/tailscale" "$STANDIN_IMAGE" standin state)" id)"
  [ -n "$enrolled" ] && [ "$enrolled" != null ] || fail "stand-in state has no node"
  docker run --rm --name "$(one_off_name ts-https)" -v "${RUN}_tailscale_state:/var/lib/tailscale" "$STANDIN_IMAGE" standin tailnet --https on
  as_printed tailnet_https_off "$WORK/https-off.log" 1
  expect_head tailnet cyfr.proof.ts.net
  [ "$(env_value CYFR_TAILNET_NODE_ID)" = "$enrolled" ] || fail "re-enrolled instead of reusing $enrolled"
  expect_serve_open cyfr.proof.ts.net
  first_id="$enrolled"

  step "interrupt: tailnet_active, then its two printed commands"
  status=0
  cli_run active access browser tailnet --new-node --yes || status=$?
  [ "$status" -ne 0 ] || fail "tailnet --new-node while active succeeded"
  sentence tailnet_active "$WORK/active.log" name=cyfr.proof.ts.net >/dev/null || fail "missing tailnet_active"
  as_printed tailnet_active "$WORK/active.log" 2
  expect_head tailnet cyfr-1.proof.ts.net
  [ "$(env_value CYFR_TAILNET_NODE_ID)" != "$first_id" ] || fail "new node kept old id $first_id"
  expect_serve_open cyfr-1.proof.ts.net
  ok "interrupt: all fault and tailnet recovery scenarios passed"
}

# ---------------------------------------------------------------------------
# sign-ins
# ---------------------------------------------------------------------------

PORTED=proof-home.example:8443

# What a browser at https://$1 does, by helper.mjs's command $2: the person's own
# proxy ends its TLS, and says so to the port that CYFR publishes for it.
at_proxy() {
  helper "$2" "$(python3 -I -c 'import json, sys; print(json.dumps({
    "accounts_file": sys.argv[1], "name": sys.argv[2],
    "origin": f"https://{sys.argv[3]}", "at": f"http://{sys.argv[4]}", "cookie": sys.argv[5]
  }))' "$ACCOUNTS_FILE" "$PERSON_NAME" "$1" "$(proxy_publish)" "$BROWSER_COOKIE")"
}

signs_in_at() {
  local said
  BROWSER_COOKIE=""
  said="$(at_proxy "$1" sign-in)" || fail "no sign-in at https://$1"
  BROWSER_COOKIE="$(jget "$said" cookie)"
  [ "$(jget "$said" athanor)" = "$PERSON_ATHANOR" ] || fail "the sign-in at https://$1 is another person's"
}

# Holds the last sign-in, made at https://$1, to be there still or to be over, and
# the person's own list to say the same.
sign_in_is() {
  local at="$1" is="$2" when="$3" said want="" list
  case "$is" in
    there) want="$PERSON_ATHANOR" list="http://localhost:$(env_value CYFR_PORT) https://$at" ;;
    over) list="http://localhost:$(env_value CYFR_PORT)" ;;
  esac
  said="$(at_proxy "$at" lets-in)" || fail "$when: https://$at does not answer a browser that was signed in"
  [ "$(jget "$said" athanor)" = "$want" ] || fail "$when: the sign-in at https://$at is not $is"
  lists_sign_ins_at "$when" "$list"
}

# The person's list, as their session on this computer has it.
lists_sign_ins_at() {
  local said
  said="$(helper signed-in-at "$(python3 -I -c 'import json, sys; print(json.dumps({
    "accounts_file": sys.argv[1], "name": sys.argv[2],
    "origin": f"http://localhost:{sys.argv[3]}", "port": int(sys.argv[3]), "cookie": sys.argv[4]
  }))' "$ACCOUNTS_FILE" "$PERSON_NAME" "$(env_value CYFR_PORT)" "$PERSON_COOKIE")")" || fail "$1: the sign-in on this computer is over"
  [ "$(jget "$said" addresses)" = "$2" ] || fail "$1: the person is signed in at '$(jget "$said" addresses)', not '$2'"
  ok "$1: the person is signed in at $2"
}

# `cyfr access` to the person's own proxy at $2, its log $1.
to_proxy() { cli_ok "$1" access browser proxy --domain "$2" --publish "$(proxy_publish)" --proxy-hops 1 --yes; }

# Fails unless the log $1 says $2, or with `not` before that it does not.
says() {
  local log="$1" not=""
  shift
  if [ "$1" = not ]; then not=1; shift; fi
  if tr -s '[:space:]' ' ' <"$WORK/$log.log" | grep -qF -- "$1"; then
    [ -z "$not" ] || fail "cyfr said '$1' where it is not so"
  else
    [ -n "$not" ] || fail "cyfr did not say '$1': $(redact_log "$WORK/$log.log" | tail -n 20)"
  fi
}

sign_ins_case() {
  local job cli pid id status
  local OVER="are signed out for good once CYFR starts without it." AGAIN="Browsers that used it may have to sign in again."
  shim_install
  cli_ok up-none up
  expect_head none localhost
  setup_person up-none

  step "sign-ins: a first address for a browser, and CYFR started again at it"
  to_proxy first "$PORTED"
  says first not "signed out"
  expect_head proxy "$PORTED"
  signs_in_at "$PORTED"
  cli_ok down down
  cli_ok up-again up
  expect_head proxy "$PORTED"
  sign_in_is "$PORTED" there "CYFR started again"

  step "sign-ins: another port, and the first again"
  to_proxy other-port proof-home.example
  says other-port "$OVER"
  expect_head proxy proof-home.example
  lists_sign_ins_at "at another port" "http://localhost:$(env_value CYFR_PORT)"
  to_proxy first-port "$PORTED"
  sign_in_is "$PORTED" over "the first port is back"

  step "sign-ins: no address, and the address again"
  signs_in_at "$PORTED"
  cli_ok off access browser none --yes
  says off "$OVER"
  expect_head none localhost
  lists_sign_ins_at "without an address" "http://localhost:$(env_value CYFR_PORT)"
  to_proxy on "$PORTED"
  sign_in_is "$PORTED" over "the address is back"

  step "sign-ins: a Tailscale name, and the address again"
  signs_in_at "$PORTED"
  cli_ok to-tailnet access browser tailnet --tailscale-auth-key-file "$AUTH_KEY_FILE" --yes
  says to-tailnet "$OVER"
  expect_head tailnet "$(node_name)"
  lists_sign_ins_at "at a Tailscale name" "http://localhost:$(env_value CYFR_PORT)"
  to_proxy from-tailnet "$PORTED"
  sign_in_is "$PORTED" over "the address is back after a Tailscale name"

  step "sign-ins: turned off and on while CYFR is stopped"
  signs_in_at "$PORTED"
  cli_ok down-for-it down
  cli_ok off-stopped access browser none --yes
  to_proxy on-stopped "$PORTED"
  cli_ok up-after-it up
  sign_in_is "$PORTED" there "CYFR never started without the address"

  step "sign-ins: a change that fails before CYFR starts"
  : >"$FAULTS/refuse-up"
  status=0
  cli_run rolled-back access browser none --yes || status=$?
  [ "$status" -ne 0 ] && [ ! -e "$FAULTS/refuse-up" ] || fail "no start was refused"
  sentence access_rolled_back "$WORK/rolled-back.log" >/dev/null || fail "missing access_rolled_back: $(redact_log "$WORK/rolled-back.log" | tail -n 20)"
  says rolled-back "$AGAIN"
  expect_head proxy "$PORTED"
  sign_in_is "$PORTED" there "rolled back before CYFR had started"

  step "sign-ins: a change that fails once CYFR has started without the address"
  : >"$FAULTS/late-fail-up"
  status=0
  cli_run rolled-back-late access browser none --yes || status=$?
  [ "$status" -ne 0 ] && [ -e "$FAULTS/had-opened" ] || fail "CYFR did not start without the address before the failure"
  sentence access_rolled_back "$WORK/rolled-back-late.log" >/dev/null || fail "missing access_rolled_back: $(redact_log "$WORK/rolled-back-late.log" | tail -n 20)"
  says rolled-back-late "$AGAIN"
  expect_head proxy "$PORTED"
  sign_in_is "$PORTED" over "rolled back once CYFR had started"
  signs_in_at "$PORTED"
  sign_in_is "$PORTED" there "signed in again"

  step "sign-ins: a change broken off before .env has it"
  : >"$FAULTS/fail-stop"
  status=0
  cli_run broken-off access browser none --yes || status=$?
  [ "$status" -ne 0 ] || fail "a change whose stop failed exited 0"
  rm -f "$FAULTS/fail-stop"
  as_printed access_uncertain "$WORK/broken-off.log" 1
  expect_head proxy "$PORTED"
  sign_in_is "$PORTED" there "broken off before .env had it"

  step "sign-ins: a change killed once .env has it, and resumed"
  : >"$FAULTS/pause-up"
  cli_run killed access browser none --yes &
  job=$!
  cli="$(cli_pid killed)"
  pid="$(await_paused)"
  id="$(journal request_id)"
  [ -n "$id" ] && [ "$(env_value CYFR_BROWSER)" = none ] || fail "the start did not pause once .env had no address"
  kill -KILL "$cli"
  kill -KILL "$pid"
  wait "$job" 2>/dev/null || true
  rm -f "$FAULTS/paused"
  cli_ok resumed access --resume
  converged "$id" none none
  lists_sign_ins_at "resumed" "http://localhost:$(env_value CYFR_PORT)"
  to_proxy on-after-it "$PORTED"
  sign_in_is "$PORTED" over "the address is back after a change that was resumed"
}

# ---------------------------------------------------------------------------
# restore-identity
# ---------------------------------------------------------------------------

backup_take() {
  cli_ok "$1" backup
  grep -qxF "CYFR runs again." "$WORK/$1.log" || fail "cyfr backup did not restart stack: $(redact_log "$WORK/$1.log" | tail -n 20)"
  printed_restore "$1"
  await_open
}

restore_identity_case() {
  local snapshot a_id b_id status mismatch port old_head new_head why receipts receipt
  port="$(env_value CYFR_PORT)"
  step "restore-identity: home serving node A"
  cli_ok down-first down
  cli_ok join-a access browser tailnet --tailscale-auth-key-file "$AUTH_KEY_FILE" --yes
  cli_ok up-a up
  expect_head tailnet cyfr.proof.ts.net
  expect_serve_open cyfr.proof.ts.net
  a_id="$(env_value CYFR_TAILNET_NODE_ID)"

  step "restore-identity: cyfr backup of A"
  backup_take backup-a
  snapshot="$SNAPSHOT"
  expect_head tailnet cyfr.proof.ts.net
  expect_serve_open cyfr.proof.ts.net

  step "restore-identity: switch to none, then join as node B"
  cli_ok to-none access browser none --yes
  tailnet_join join-b "--new-node --yes" --name cyfr-1.proof.ts.net || fail "joining B failed"
  cli_ok up-b up
  expect_head tailnet cyfr-1.proof.ts.net
  b_id="$(env_value CYFR_TAILNET_NODE_ID)"
  [ "$b_id" != "$a_id" ] || fail "node B has A's id"
  receipts="$(find "$WORK/.cyfr/receipts" -maxdepth 1 -name '*.json' -printf '%f\n' 2>/dev/null | sort | tr '\n' ' ')"
  [ -n "$receipts" ] || fail "switches left no receipts"

  step "restore-identity: cyfr restore of A keeps Serve closed with tailnet_node_mismatch"
  status=0
  cli_run restore restore "$snapshot" || status=$?
  [ "$status" -eq 3 ] || fail "cyfr restore exited $status, not 3: $(redact_log "$WORK/restore.log" | tail -n 20)"
  mismatch="$(expected "tailnet_node_mismatch sentence" render tailnet_node_mismatch node=cyfr-1.proof.ts.net env=cyfr.proof.ts.net)" || exit 1
  grep -qF -- "$mismatch" "$WORK/restore.log" || fail "missing mismatch sentence: $(redact_log "$WORK/restore.log" | tail -n 20)"
  [ "$(env_value CYFR_HOST)" = cyfr.proof.ts.net ] && [ "$(env_value CYFR_TAILNET_NODE_ID)" = "$a_id" ] ||
    fail ".env does not hold A after restore"
  await_open
  [ "$(serving)" = "{}" ] || fail "Serve is open after mismatch: $(serving)"
  standin_ca
  expect_serve_closed cyfr-1.proof.ts.net
  curl -fsS -m 10 "http://$(published)/api/health/ready" >/dev/null || fail "loopback health failed after mismatch"
  [ "$(jget "$(docker exec "$(compose ps -q tailscale)" tailscale status --json)" Self ID)" = "$b_id" ] ||
    fail "state volume lost node B"
  [ ! -e "$WORK/.cyfr/join.json" ] || fail "join.json left after restore"
  for receipt in $receipts; do
    [ -f "$WORK/.cyfr/receipts/$receipt" ] || fail "restore removed receipt $receipt"
  done

  step "restore-identity: cyfr access browser tailnet previews A -> B without changing .env"
  cp "$WORK/.env" "$WORK/.env.restored"
  status=0
  cli_run preview access browser tailnet || status=$?
  [ "$status" -ne 0 ] || fail "unconfirmed preview made a change"
  old_head="{\"browser\":\"tailnet\",\"host\":\"cyfr.proof.ts.net\",\"port\":$port,\"public_url\":\"https://cyfr.proof.ts.net\",\"node_id\":\"$a_id\",\"profiles\":[\"tailnet\"]}"
  new_head="{\"browser\":\"tailnet\",\"host\":\"cyfr-1.proof.ts.net\",\"port\":$port,\"public_url\":\"https://cyfr-1.proof.ts.net\",\"node_id\":\"$b_id\",\"profiles\":[\"tailnet\"]}"
  why="$(head_holds "$old_head" "$WORK/.env" "$(read_home_json)" "$(running)" -)" || fail "pre-preview head failed: $why"
  why="$(preview_holds "$WORK/preview.log" "$old_head" "$new_head")" || fail "preview mismatch: $why"
  cmp -s "$WORK/.env" "$WORK/.env.restored" || fail "declined preview changed .env"
  ok "restore-identity passed"
}

# ---------------------------------------------------------------------------
# shutdown
# ---------------------------------------------------------------------------

shutdown_case() {
  local config grace port started stopped stop_s exit_code oom task_held
  port="$(env_value CYFR_PORT)"
  config="$(compose config --format json)"
  grace="$(printf '%s' "$config" | python3 -I -c '
import json, re, sys
period = json.load(sys.stdin)["services"]["cyfrd"].get("stop_grace_period") or "10s"
units = {"h": 3600, "m": 60, "s": 1, "ms": 1e-3, "us": 1e-6, "ns": 1e-9}
parts = re.findall(r"(\d+(?:\.\d+)?)(ms|us|ns|h|m|s)", period)
assert parts and "".join(n + u for n, u in parts) == period, period
print(f"{sum(float(n) * units[u] for n, u in parts):g}")')"
  ok "cyfrd stop_grace_period is ${grace} s"

  setup_person up-none

  step "shutdown: starting MCP hold upstream on default network"
  UPSTREAM="${RUN}-upstream"
  docker run --detach --name "$UPSTREAM" --user 65534:65534 \
    --network "${RUN}_default" --network-alias shutdown-upstream \
    -v "$WORK/bin/mcp-hold:/mcp-hold:ro" --entrypoint /mcp-hold "$CHOWN_IMAGE" :8080 >/dev/null
  for _ in $(seq 1 30); do
    docker logs "$UPSTREAM" 2>/dev/null | grep -x listening >/dev/null && break
    sleep 0.5
  done
  docker logs "$UPSTREAM" 2>/dev/null | grep -x listening >/dev/null || fail "mcp-hold never listened"
  ok "mcp-hold listens at http://shutdown-upstream:8080"

  step "shutdown: registering toolserver and holding open /sync stream + in-flight toolserver.call"
  helper shutdown-create "$(python3 -I -c 'import json, sys; print(json.dumps({
    "accounts_file": sys.argv[1], "name": sys.argv[2],
    "origin": f"http://localhost:{sys.argv[3]}", "port": int(sys.argv[3]),
    "cookie": sys.argv[4], "server": "upstream", "url": "http://shutdown-upstream:8080/mcp"
  }))' "$ACCOUNTS_FILE" "$PERSON_NAME" "$port" "$PERSON_COOKIE")" >/dev/null || fail "toolserver.create failed"

  helper shutdown-hold "$(python3 -I -c 'import json, sys; print(json.dumps({
    "accounts_file": sys.argv[1], "name": sys.argv[2],
    "origin": f"http://localhost:{sys.argv[3]}", "port": int(sys.argv[3]),
    "cookie": sys.argv[4], "server": "upstream",
    "ready_file": sys.argv[5], "stream_end": sys.argv[6], "task_end": sys.argv[7]
  }))' "$ACCOUNTS_FILE" "$PERSON_NAME" "$port" "$PERSON_COOKIE" "$WORK/stream.ready" "$WORK/stream.end" "$WORK/task.end")" >"$WORK/hold.log" 2>&1 &
  local hold_pid=$!

  local closes=$((SECONDS + 45))
  until [ -s "$WORK/stream.ready" ] && docker logs "$UPSTREAM" 2>/dev/null | grep -x 'held tools/call' >/dev/null; do
    [ "$SECONDS" -lt "$closes" ] || fail "stream/call never reached held state: $(cat "$WORK/hold.log" 2>/dev/null || true)"
    sleep 0.3
  done
  ok "/sync stream open and upstream holds tools/call"

  step "shutdown: docker compose stop cyfrd, timed against ${grace} s grace"
  [ ! -e "$WORK/stream.end" ] && [ ! -e "$WORK/task.end" ] || fail "stream or call ended before stop"
  started="$(date +%s.%N)"
  compose stop cyfrd >"$WORK/stop.log" 2>&1 || fail "docker compose stop cyfrd failed: $(cat "$WORK/stop.log")"
  stopped="$(date +%s.%N)"
  stop_s="$(seconds "$started" "$stopped")"
  read -r exit_code oom <<<"$(docker inspect --format '{{.State.ExitCode}} {{.State.OOMKilled}}' "$cyfr_id")"
  local hold_deadline=$((SECONDS + 20)) hold_status=0
  while kill -0 "$hold_pid" 2>/dev/null; do
    if [ "$SECONDS" -ge "$hold_deadline" ]; then
      kill -KILL "$hold_pid" 2>/dev/null || true
      wait "$hold_pid" 2>/dev/null || true
      fail "shutdown-hold client did not exit within 20 s after cyfrd stopped: $(cat "$WORK/hold.log" 2>/dev/null || true)"
    fi
    sleep 0.2
  done
  wait "$hold_pid" || hold_status=$?

  echo "stop: ${stop_s} s against grace ${grace} s; exit ${exit_code}, OOMKilled ${oom}"
  [ "$oom" = false ] || fail "cyfrd was OOM-killed during stop"
  [ "$exit_code" = 0 ] || fail "cyfrd exited $exit_code, expected 0"
  [ "$hold_status" -eq 0 ] || fail "shutdown-hold exited $hold_status: $(cat "$WORK/hold.log" 2>/dev/null || true)"
  python3 -I -c 'import sys; sys.exit(0 if float(sys.argv[1]) <= float(sys.argv[2]) else 1)' "$stop_s" "$grace" ||
    fail "stop took ${stop_s} s, past grace ${grace} s"
  [ -s "$WORK/stream.end" ] && [ -s "$WORK/task.end" ] || fail "stream or call did not close on stop"
  python3 -I - "$started" "$stopped" "$WORK/stream.end" "$WORK/task.end" <<'PY' || fail "stream or call ended outside the stop window"
import sys
started, stopped = float(sys.argv[1]), float(sys.argv[2])
for label, path in [("stream", sys.argv[3]), ("call", sys.argv[4])]:
    parts = open(path).read().strip().split(None, 2)
    at = float(parts[1])
    if at < started - 0.5 or at > stopped + 5.0:
        sys.stderr.write(f"{label} ended at {at}, outside stop window [{started}, {stopped}]\n")
        sys.exit(1)
PY
  ok "cyfrd stopped cleanly in ${stop_s} s (exit 0) and drained stream and call"
}

# ---------------------------------------------------------------------------
# restore (host_control.json restore_bar)
# ---------------------------------------------------------------------------

restore_case() {
  local name barred_exit snapshot container exit_code logs out restore_id home_id
  read -r name barred_exit <<<"$(python3 -I -c 'import json, sys; b = json.load(open(sys.argv[1]))["restore_bar"]; print(b["name"], b["code"])' "$ROOT/contracts/vectors/host_control.json")"
  snapshot="/srv/cyfr/backups/20261018T000000Z"
  home_id="$(env_value CYFR_INSTANCE_ID)"

  step "restore: stopping and removing cyfrd, writing $name in .cyfr/restore.env"
  compose stop cyfrd >"$WORK/stop.log" 2>&1 || fail "compose stop cyfrd failed"
  compose rm --force cyfrd >"$WORK/rm.log" 2>&1 || fail "compose rm cyfrd failed"
  printf "%s='%s'\n" "$name" "$snapshot" >"$WORK/.cyfr/restore.env"

  step "restore: starting barred cyfrd refuses with exit $barred_exit"
  compose up --no-start --no-deps cyfrd >"$WORK/up.log" 2>&1 || fail "compose up --no-start cyfrd failed"
  container="$(compose ps --all --quiet cyfrd)"
  [ -n "$container" ] || fail "no cyfrd container created"
  docker update --restart no "$container" >/dev/null
  docker start "$container" >/dev/null
  exit_code="$(timeout 60 docker wait "$container")" || exit_code="timeout"
  logs="$(docker logs "$container" 2>&1 | tail -n 20)"
  compose rm --stop --force cyfrd >"$WORK/rm.log" 2>&1 || fail "compose rm cyfrd failed"
  [ "$exit_code" = "$barred_exit" ] || fail "barred cyfrd exited $exit_code, expected $barred_exit: $logs"
  [[ "$logs" == *"$name"* ]] && [[ "$logs" == *"cyfr restore"* ]] ||
    fail "barred cyfrd refusal did not name both $name and 'cyfr restore': $logs"
  ok "barred cyfrd exited $barred_exit: $(printf '%s\n' "$logs" | sed -n '1p')"

  step "restore: one-off cyfrd admin restore-declare with $name empty declares the restore"
  out="$(compose run --rm --no-deps -T -e "$name=" cyfrd admin restore-declare --description /srv/cyfr/home/home.json 2>&1)" ||
    fail "restore-declare failed: $out"
  restore_id="$(printf '%s\n' "$out" | sed -n "s/^CYFR_RESTORE_ID=${home_id}://p" | tail -n 1)"
  case "$restore_id" in rst_?*) ;; *) fail "no CYFR_RESTORE_ID=${home_id}:rst_... in: $out" ;; esac
  printf '%s\n' "$out" | grep -qx 'CYFR_RESTORE_DECLARED=1' || fail "missing CYFR_RESTORE_DECLARED=1 in: $out"
  ok "declared restore $restore_id for home $home_id"
}

# ---------------------------------------------------------------------------
# restore-person
# ---------------------------------------------------------------------------

data_closed() {
  local sub listed
  for sub in home teller; do
    [ -d "$WORK/data/$sub" ] || fail "$1: data/$sub missing"
    ! listed="$(ls -A "$WORK/data/$sub" 2>/dev/null)" ||
      fail "$1: person can list data/$sub: $listed"
  done
}

restore_person_case() {
  local snapshot status owners port before_mark after_mark bodies
  [ "$(id -u)" != 0 ] || fail "restore-person must run as non-root"
  port="$(env_value CYFR_PORT)"
  data_closed "after first start"

  setup_person up-none
  before_mark="before-$(mark)"
  after_mark="after-$(mark)"
  helper note-add "$(python3 -I -c 'import json, sys; print(json.dumps({
    "accounts_file": sys.argv[1], "name": sys.argv[2],
    "origin": f"http://localhost:{sys.argv[3]}", "port": int(sys.argv[3]),
    "cookie": sys.argv[4], "body": sys.argv[5]
  }))' "$ACCOUNTS_FILE" "$PERSON_NAME" "$port" "$PERSON_COOKIE" "$before_mark")" >/dev/null || fail "pre-backup note.add failed"

  step "restore-person: cyfr backup, then write post-backup note"
  backup_take backup-person
  snapshot="$SNAPSHOT"
  expect_head none localhost

  helper note-add "$(python3 -I -c 'import json, sys; print(json.dumps({
    "accounts_file": sys.argv[1], "name": sys.argv[2],
    "origin": f"http://localhost:{sys.argv[3]}", "port": int(sys.argv[3]),
    "body": sys.argv[4]
  }))' "$ACCOUNTS_FILE" "$PERSON_NAME" "$port" "$after_mark")" >/dev/null || fail "post-backup note.add failed"

  step "restore-person: cyfr restore as non-root person"
  status=0
  cli_run restore-person restore "$snapshot" || status=$?
  [ "$status" -eq 0 ] || fail "cyfr restore exited $status: $(redact_log "$WORK/restore-person.log" | tail -n 20)"
  ! grep -q sudo "$WORK/restore-person.log" || fail "restore mentioned sudo"
  grep -qE "^Restored \([^ ]+ in CYFR $(env_value CYFR_INSTANCE_ID)\)\. " "$WORK/restore-person.log" ||
    fail "cyfr restore does not say that it was declared in this CYFR: $(redact_log "$WORK/restore-person.log" | tail -n 20)"
  expect_head none localhost

  # Sign in anew (declared restore invalidates old sessions) and verify data
  bodies="$(helper note-list "$(python3 -I -c 'import json, sys; print(json.dumps({
    "accounts_file": sys.argv[1], "name": sys.argv[2],
    "origin": f"http://localhost:{sys.argv[3]}", "port": int(sys.argv[3])
  }))' "$ACCOUNTS_FILE" "$PERSON_NAME" "$port")")" || fail "post-restore note.list failed"
  python3 -I - "$bodies" "$before_mark" "$after_mark" <<'PY' || fail "notes mismatch after restore: $bodies"
import json, sys
b = json.loads(sys.argv[1])["bodies"]
assert sys.argv[2] in b and sys.argv[3] not in b, b
PY

  owners="$(docker run --rm --name "$(one_off_name owners)" --network none --user 0 -v "$WORK/data:/d:ro" "$CHOWN_IMAGE" sh -c 'echo "$(stat -c %u:%g /d/home) $(stat -c %u:%g /d/teller)"')"
  [ "$owners" = "10001:10001 10002:10001" ] || fail "unexpected data owners after restore: $owners"
  data_closed "after restore"
  for f in .env docker-compose.yml; do
    [ "$(stat -c %u "$WORK/$f")" = "$(id -u)" ] || fail "$f not owned by person after restore"
  done
  [ ! -e "$WORK/.cyfr/restore.env" ] || fail "the restore's record is left"
  ok "restore-person passed: snapshot notes restored, owners 10001:10001 / 10002:10001, config owned by person"
}

# ---------------------------------------------------------------------------
# runtime (real Locus image + r:local.files + kept homes backup/restore)
# ---------------------------------------------------------------------------

service_env() {
  printf '%s' "$1" | python3 -I -c '
import json, sys
env = json.load(sys.stdin)["services"][sys.argv[2]].get("environment") or {}
print(env.get(sys.argv[1]) or "")' "$2" "$3"
}

kept_folder_round_trip() {
  local volume file sign_in before after status long shapes
  step "runtime: kept folder survives cyfr backup, volume removal and cyfr restore"
  cli_ok homes-up up
  await_open
  volume="$(jget "$(compose config --format json)" volumes homes name)"
  [ -n "$volume" ] && [ "$volume" != null ] || fail "compose names no homes volume"
  file=/k/0a1b/programs/mcp_proof/.config/sign-in
  sign_in="$(mark)"
  docker run --rm --name "$(one_off_name kept-write)" --network none --user 0 -v "$volume:/k" "$CHOWN_IMAGE" \
    sh -c "set -e; mkdir -p ${file%/*}; printf %s '$sign_in' > $file; chown -R 40001:40001 /k/0a1b; chmod -R 700 /k/0a1b; chmod 600 $file" ||
    fail "could not write kept folder"
  kept_file() {
    docker run --rm --name "$(one_off_name kept-file)" --network none --user 0 -v "$volume:/k:ro" "$CHOWN_IMAGE" \
      sh -c "stat -c '%u %g %a %s' $file && cat $file"
  }
  kept_long() {
    docker run --rm --name "$(one_off_name kept-long)" --network none --user 0 -v "$volume:/k" "$CHOWN_IMAGE" \
      sh -c 'set -e; mkdir -p /k/0a1b/work; cd /k/0a1b/work; d=$(printf "d%.0s" $(seq 200)); i=0
        while [ $i -lt 20 ]; do mkdir -p $d; cd $d; i=$((i+1)); done
        : > "$(printf "l%.0s" $(seq '"$1"'))"; chown -R 40001:40001 /k/0a1b'
  }
  kept_longest() {
    docker run --rm --name "$(one_off_name kept-len)" --network none --user 0 -e LC_ALL=C -v "$volume:/k:ro" "$CHOWN_IMAGE" \
      sh -c 'cd /k && find . -printf "%p\n" | awk "{ if (length(\$0) > n) n = length(\$0) } END { print n }"'
  }
  kept_shapes() {
    docker run --rm --name "$(one_off_name kept-shapes)" --network none --user 0 -v "$volume:/k" "$CHOWN_IMAGE" \
      sh -c 'set -e; s=/k/0a1b/work/shapes; mkdir -p $s/gomod/mod $s/closed $s/ro $s/a $s/b
        printf module > $s/gomod/mod/go.mod; printf closed > $s/closed/file; ln -s go.mod $s/ro/link; printf one > $s/a/one; ln $s/a/one $s/b/two
        chown -R 40001:40001 /k/0a1b; chmod 0444 $s/gomod/mod/go.mod; chmod 0555 $s/gomod/mod $s/gomod $s/ro; chmod 0000 $s/closed; chmod 0700 $s/a $s/b'
  }
  kept_shapes_read() {
    docker run --rm --name "$(one_off_name kept-read)" --network none --user 0 -v "$volume:/k:ro" "$CHOWN_IMAGE" \
      sh -c 'set -e; cd /k/0a1b/work/shapes; find . -printf "%p %U %G %m %y %l %n\n" | sort
        find . -type f -exec md5sum {} + | sort; [ a/one -ef b/two ] && echo "a/one and b/two are one file"'
  }
  kept_shapes || fail "could not write shapes"
  shapes="$(kept_shapes_read)" || fail "could not read shapes"
  kept_long 63 || fail "could not write 4095-byte path"
  [ "$(kept_longest)" = 4095 ] || fail "longest path is $(kept_longest), not 4095"
  before="$(kept_file)" || fail "could not read sign-in"
  backup_take homes-backup
  python3 -I -c 'import json, sys; sys.exit("homes" not in json.load(open(sys.argv[1]))["parts"])' "$SNAPSHOT/snapshot.json" ||
    fail "snapshot missing homes part"
  cli_ok homes-down down
  docker volume rm "$volume" >"$WORK/homes-rm.log" 2>&1 || fail "could not remove homes volume"
  status=0
  cli_run homes-restore restore "$SNAPSHOT" || status=$?
  [ "$status" -eq 0 ] || fail "homes restore exited $status: $(redact_log "$WORK/homes-restore.log" | tail -n 20)"
  after="$(kept_file)" || fail "sign-in missing after restore"
  [ "$after" = "$before" ] || fail "sign-in mismatch: '$after' vs '$before'"
  long="$(kept_longest)"
  [ "$long" = 4095 ] || fail "4095-byte path missing: longest is $long"
  [ "$(kept_shapes_read)" = "$shapes" ] || fail "shapes mismatch after restore"
  ok "kept folder, closed modes, hardlink, symlink and 4095-byte path survived restore"

  step "runtime: 4096-byte path refuses cyfr backup before stopping"
  await_open
  kept_long 64 || fail "could not write 4096-byte path"
  status=0
  cli_run homes-long backup || status=$?
  [ "$status" -ne 0 ] || fail "backup accepted 4096-byte path"
  grep -qF "the programs' folders hold a path that is too long to be restored, in a folder that CYFR has no record of" "$WORK/homes-long.log" &&
    grep -qF "; nothing was stopped or changed" "$WORK/homes-long.log" ||
    fail "unexpected 4096-byte refusal: $(tail -n 20 "$WORK/homes-long.log")"
  ! grep -q 'llllllll\|dddddddd' "$WORK/homes-long.log" || fail "refusal leaked kept path name"
  await_open
  ok "4096-byte path refused cleanly before stopping"
}

runtime_case() {
  local shipped project wired runtime_id health kvm_node tun_node why m port out
  port="$(env_value CYFR_PORT)"
  step "runtime: Locus wiring matches docker-compose.yml"
  shipped="$(cd "$WORK" && docker compose --project-name "$RUN-shipped" -f "$WORK/docker-compose.yml" config --format json)"
  project="$(compose config --format json)"
  wired="$(service_env "$project" CYFR_GUARD_CONTROL_PLANE locus-guard)"
  [ "$wired" = "${PROOF_NET}.130,${PROOF_NET}.2" ] || fail "Locus's guard keeps it from '$wired', not from both of cyfrd's addresses"
  [ "$(service_env "$project" LOCUS_RUNTIME_SERVICE_ID locus)" = "$(service_env "$shipped" LOCUS_RUNTIME_SERVICE_ID locus)" ] ||
    fail "Locus's service differs from shipped"
  [ -n "$(env_value CYFR_LOCUS_RUNTIME_ROOT)" ] || fail "first run wrote no runtime root"
  ! grep -qF -- "$(env_value CYFR_LOCUS_RUNTIME_ROOT)" <<<"$project" || fail "a container is given the runtime root in its configuration"
  ok "Locus is kept from both of cyfrd's addresses, and no container is given the runtime root"

  step "runtime: waiting for Locus healthy"
  health="" runtime_id=""
  for _ in $(seq 1 120); do
    runtime_id="$(compose ps -q locus 2>/dev/null || true)"
    [ -z "$runtime_id" ] || health="$(docker inspect --format '{{.State.Health.Status}}' "$runtime_id" 2>/dev/null || true)"
    [ "$health" = healthy ] && break
    sleep 1
  done
  [ "$health" = healthy ] || fail "Locus is ${health:-not running} after 120 s: $(docker logs --tail 30 "$runtime_id" 2>&1 || true)"
  ok "Locus is healthy"

  step "runtime: keeper device wall and seccomp profiles"
  kvm_node="$(stat -L -c '%F %t %T %g %a' /dev/kvm 2>/dev/null || true)"
  tun_node="$(stat -L -c '%F %t %T %g %a' /dev/net/tun 2>/dev/null || true)"
  why="$(keeper_wall_holds "$kvm_node" "$tun_node" "$(env_value CYFR_LOCUS_KVM)" "$(env_value CYFR_LOCUS_TUN)" "$(docker logs "$runtime_id" 2>&1)")" || fail "$why"
  seccomp_holds locus "$KEEPER_PROFILE"
  seccomp_holds locus-guard "$CONTAINER_PROFILE" probe

  step "runtime: signed-in person has r:local.files write, read, replace and search a file"
  setup_person up-none
  m="$(mark)"
  out="$(helper runtime-files "$(python3 -I -c 'import json, sys; print(json.dumps({
    "accounts_file": sys.argv[1], "name": sys.argv[2],
    "origin": f"http://localhost:{sys.argv[3]}", "port": int(sys.argv[3]),
    "cookie": sys.argv[4], "mark": sys.argv[5]
  }))' "$ACCOUNTS_FILE" "$PERSON_NAME" "$port" "$PERSON_COOKIE" "$m")")" || fail "r:local.files run failed"
  ok "r:local.files round-trip passed: $out"

  kept_folder_round_trip
}

# ---------------------------------------------------------------------------
# update, update-refused, update-fail, update-interrupt
# ---------------------------------------------------------------------------

person_data() {
  local port
  port="$(env_value CYFR_PORT)"
  setup_person up-old
  MARK="update-$(mark)"
  helper note-add "$(python3 -I -c 'import json, sys; print(json.dumps({
    "accounts_file": sys.argv[1], "name": sys.argv[2],
    "origin": f"http://localhost:{sys.argv[3]}", "port": int(sys.argv[3]),
    "cookie": sys.argv[4], "body": sys.argv[5]
  }))' "$ACCOUNTS_FILE" "$PERSON_NAME" "$port" "$PERSON_COOKIE" "$MARK")" >/dev/null || fail "note.add failed"
  ok "wrote note $MARK"
}

data_served() {
  local svc image running_image want bodies port teller_id cfg_json
  port="$(env_value CYFR_PORT)"
  await_open
  cfg_json="$(compose config --format json)"
  want="$(docker image inspect --format '{{.Id}}' "ghcr.io/cyfrworks/cyfr:$1")"
  for svc in cyfrd teller; do
    image="$(printf '%s' "$cfg_json" | python3 -I -c 'import json, sys; print(json.load(sys.stdin)["services"][sys.argv[1]]["image"])' "$svc")"
    [ "$image" = "ghcr.io/cyfrworks/cyfr:$1@$2" ] || fail "docker-compose.yml names $image for $svc, not ghcr.io/cyfrworks/cyfr:$1@$2"
  done
  running_image="$(docker inspect --format '{{.Image}}' "$cyfr_id")"
  [ "$running_image" = "$want" ] || fail "cyfrd runs $running_image, not $1's $want"
  teller_id="$(compose ps -q teller)"
  [ -n "$teller_id" ] || fail "no teller container running on release $1"
  running_image="$(docker inspect --format '{{.Image}}' "$teller_id")"
  [ "$running_image" = "$want" ] || fail "teller runs $running_image, not $1's $want"
  bodies="$(helper note-list "$(python3 -I -c 'import json, sys; print(json.dumps({
    "accounts_file": sys.argv[1], "name": sys.argv[2],
    "origin": f"http://localhost:{sys.argv[3]}", "port": int(sys.argv[3])
  }))' "$ACCOUNTS_FILE" "$PERSON_NAME" "$port")")" || fail "note.list failed on release $1"
  python3 -I - "$bodies" "$MARK" <<'PY' || fail "release $1 missing note $MARK: $bodies"
import json, sys
assert sys.argv[2] in json.loads(sys.argv[1])["bodies"]
PY
  ok "release $1 runs cyfrd and teller on its own image and serves note $MARK"
}

calls_reset() { : >"$FAULTS/calls"; }

update_old_home() {
  local ref caddy_ref ts_ref
  step "starting old release $OLD_VERSION with person data"
  caddy_ref="$(pinned_ref caddy)"
  ts_ref="$(pinned_ref tailscale/tailscale)"
  for ref in "$caddy_ref" "$ts_ref"; do
    if ! docker image inspect "$ref" >/dev/null 2>&1; then
      "$ROOT/scripts/ci/retry.sh" docker pull --quiet "$ref" >/dev/null || fail "could not pre-pull $ref"
    fi
  done
  shim_install
  printf '%s\n' "ghcr.io/cyfrworks/cyfr@$NEW_DIGEST" "ghcr.io/cyfrworks/cyfr-locus@$LOCUS_DIGEST" "$caddy_ref" "$ts_ref" >"$FAULTS/release-pulls"
  cli_ok up-old up
  await_open
  person_data
  data_served "$OLD_VERSION" "$OLD_DIGEST"
  CYFR="$NEW_CYFR"
  calls_reset
  ok "switched CLI to release $NEW_VERSION"
}

project_state() {
  (cd "$WORK" && {
    printf '%s\n' .env
    tar -tzf "$RELEASES/$TREE_VERSION/cyfr-scaffold.tar.gz" | sed 's|^\./||' | grep -v '/$'
  } | sort -u | while IFS= read -r f; do
    if [ -f "$f" ]; then sha256sum "$f"; else echo "missing $f"; fi
  done
   [ ! -e backups ] || echo "backups: $(ls -A backups)")
}

snapshot_complete() {
  [ -f "$SNAPSHOT/snapshot.json" ] || fail "snapshot missing snapshot.json: '$SNAPSHOT'"
  [ "$(jget "$(cat "$SNAPSHOT/snapshot.json")" complete)" = true ] || fail "snapshot not complete"
}

only_snapshot() {
  local found
  found="$(find "$WORK/backups" -mindepth 1 -maxdepth 1 -type d 2>/dev/null)"
  [ "$(printf '%s\n' "$found" | grep -c .)" = 1 ] || fail "expected 1 snapshot, found: '$found'"
  SNAPSHOT="$found"
  snapshot_complete
}

printed_restore() {
  local line
  line="$(sed -n 's/^  \(CYFR_FOLDER=.* \)cyfr \(restore .*\)$/\1\2/p' "$WORK/$1.log")"
  [ "$(printf '%s\n' "$line" | grep -c .)" = 1 ] || fail "expected 1 printed restore line: $(tail -n 20 "$WORK/$1.log")"
  read -r -a RESTORE_ARGS <<<"$line"
  [ "${#RESTORE_ARGS[@]}" = 3 ] && [ "${RESTORE_ARGS[0]}" = "CYFR_FOLDER=$WORK" ] || fail "unexpected printed restore: $line"
  SNAPSHOT="${RESTORE_ARGS[2]}"
  snapshot_complete
}

pinned_ref() {
  printf '%s@%s\n' "$1" "$(pinned_digest "$1" "$WORK/docker-compose.yml")"
}

pulled_before_stop() {
  python3 -I - "$FAULTS/calls" "ghcr.io/cyfrworks/cyfr@$NEW_DIGEST" "ghcr.io/cyfrworks/cyfr-locus@$LOCUS_DIGEST" \
    "$(pinned_ref caddy)" "$(pinned_ref tailscale/tailscale)" <<'PY' || fail "images not pulled before stop: $(cat "$FAULTS/calls")"
import sys
calls = open(sys.argv[1]).read().splitlines()
stops = [i for i, c in enumerate(calls) if "stop" in c.split()]
assert stops, "no stop"
for ref in sys.argv[2:]:
    at = [i for i, c in enumerate(calls) if c == "pull " + ref]
    assert at and at[0] < stops[0], ref
PY
  ok "all four images pulled before stop"
}

update_success_case() {
  update_old_home
  step "update: cyfr update --continue-as $NEW_VERSION --yes"
  cli_ok update update --continue-as "$NEW_VERSION" --yes
  pulled_before_stop
  only_snapshot
  data_served "$NEW_VERSION" "$NEW_DIGEST"
}

update_refused_case() {
  local before container started status said
  update_old_home
  before="$(project_state)"
  container="$cyfr_id"
  started="$(docker inspect --format '{{.State.StartedAt}}' "$cyfr_id")"
  step "update-refused: schema mismatch refused before stop"
  status=0
  cli_run refused update --continue-as "$NEW_VERSION" --yes || status=$?
  [ "$status" -ne 0 ] || fail "update to mismatched schema exited 0"
  for said in "Release $NEW_VERSION cannot use the database of your CYFR, so nothing was stopped, and nothing else was changed (the cyfr command is now release $NEW_VERSION)." \
    "To have the cyfr command of your CYFR's own release again, run 'cyfr update --version $TREE_VERSION', then 'cyfr up --force'," \
    "If you may want to go back, run 'cyfr backup', then move backups/ out of CYFR's folder: everything in that folder is deleted."; do
    grep -qF -- "$said" "$WORK/refused.log" || fail "missing '$said': $(tail -n 20 "$WORK/refused.log")"
  done
  ! grep -qw stop "$FAULTS/calls" || fail "refused update made a stop"
  [ "$(project_state)" = "$before" ] || fail "refused update changed project state"
  [ "$(compose ps -q cyfrd)" = "$container" ] && [ "$(docker inspect --format '{{.State.StartedAt}}' "$container")" = "$started" ] ||
    fail "refused update restarted cyfrd"
  data_served "$OLD_VERSION" "$OLD_DIGEST"
}

update_fail_case() {
  local status said
  update_old_home
  step "update-fail: new release refuses boot and prints cyfr restore"
  status=0
  cli_run fail update --continue-as "$NEW_VERSION" --yes || status=$?
  [ "$status" -ne 0 ] || fail "update with failing boot exited 0"
  for said in "Release $NEW_VERSION did not start" "CYFR is left stopped." \
    "A part of CYFR refused to start, and its log says why:" \
    "cyfrd: the description at /srv/cyfr/home/missing.json cannot be read"; do
    grep -qF -- "$said" "$WORK/fail.log" || fail "missing '$said': $(tail -n 20 "$WORK/fail.log")"
  done
  pulled_before_stop
  printed_restore fail
  [ -z "$(running)" ] || fail "failed update left running: $(running)"
  step "update-fail: running printed restore command"
  cli_run restore-fail "${RESTORE_ARGS[@]}" || fail "printed restore failed: $(tail -n 20 "$WORK/restore-fail.log")"
  data_served "$OLD_VERSION" "$OLD_DIGEST"
}

update_interrupt_case() {
  local before cli job pid status said
  update_old_home
  before="$(project_state)"

  step "update-interrupt: SIGINT during offline holders read restarts old release"
  : >"$FAULTS/pause-slots"
  cli_run int-stopped update --continue-as "$NEW_VERSION" --yes &
  job=$!
  cli="$(cli_pid int-stopped)"
  pid="$(await_paused)"
  [ -z "$(running)" ] || fail "stack still running during offline read: $(running)"
  pulled_before_stop
  kill -INT "$cli"
  kill -CONT "$pid"
  status=0
  wait "$job" || status=$?
  rm -f "$FAULTS/paused"
  [ "$status" -ne 0 ] || fail "interrupted update exited 0"
  for said in "cyfr update was interrupted while it checked that nothing else uses the database" "CYFR was started again as it was"; do
    grep -qF -- "$said" "$WORK/int-stopped.log" || fail "missing '$said': $(tail -n 20 "$WORK/int-stopped.log")"
  done
  [ "$(project_state)" = "$before" ] || fail "interrupted update changed project state"
  data_served "$OLD_VERSION" "$OLD_DIGEST"

  step "update-interrupt: SIGKILL during offline holders read recovered by cyfr up"
  : >"$FAULTS/pause-slots"
  cli_run kill-stopped update --continue-as "$NEW_VERSION" --yes &
  job=$!
  cli="$(cli_pid kill-stopped)"
  pid="$(await_paused)"
  kill -KILL "$cli"
  kill -KILL "$pid"
  wait "$job" 2>/dev/null || true
  rm -f "$FAULTS/paused"
  [ -z "$(running)" ] && [ "$(project_state)" = "$before" ] || fail "killed update altered stack or files"
  cli_ok up-after-kill up
  data_served "$OLD_VERSION" "$OLD_DIGEST"

  step "update-interrupt: SIGINT during new release start completes to new release"
  : >"$FAULTS/pause-up"
  cli_run int-start update --continue-as "$NEW_VERSION" --yes &
  job=$!
  cli="$(cli_pid int-start)"
  pid="$(await_paused)"
  grep -qF "ghcr.io/cyfrworks/cyfr:$NEW_VERSION@$NEW_DIGEST" "$WORK/docker-compose.yml" ||
    fail "start paused before switching docker-compose.yml"
  kill -INT "$cli"
  kill -CONT "$pid"
  status=0
  wait "$job" || status=$?
  rm -f "$FAULTS/paused"
  [ "$status" -eq 0 ] || fail "update interrupted during start exited $status: $(tail -n 20 "$WORK/int-start.log")"
  grep -qF "You interrupted the update while it switched releases. It finished first, so that CYFR is not left half updated." "$WORK/int-start.log" ||
    fail "missing interrupt-past-switch report"
  data_served "$NEW_VERSION" "$NEW_DIGEST"
}

# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------

if [ "$CASE" != enterprise ]; then
  if [ "${COMPOSE_PROOF_SKIP_BUILD:-}" != 1 ]; then
    step "building the home's image ($IMAGE) from Dockerfile"
    docker build -f "$ROOT/Dockerfile" -t "$IMAGE" "$ROOT" >"$WORK/build.log" 2>&1 || {
      tail -n 60 "$WORK/build.log" >&2
      fail "Dockerfile did not build"
    }
    ok "built $IMAGE"
  fi
  docker image inspect "$IMAGE" >/dev/null 2>&1 || fail "image $IMAGE is not built"
  [ -z "$LOCUS_IMAGE" ] || docker image inspect "$LOCUS_IMAGE" >/dev/null 2>&1 || fail "Locus image $LOCUS_IMAGE is not built"
fi

sweep_dead_runs
project_new

case "$CASE" in
  enterprise) enterprise_case ;;
  bind) bind_case ;;
  modes) modes_case ;;
  interrupt) interrupt_case ;;
  sign-ins) sign_ins_case ;;
  restore-identity) restore_identity_case ;;
  shutdown | restore | restore-person)
    step "up: initial start in none"
    cli_ok up-none up
    expect_head none localhost
    case "$CASE" in
      shutdown) shutdown_case ;;
      restore) restore_case ;;
      restore-person) restore_person_case ;;
    esac
    ;;
  update) update_success_case ;;
  update-refused) update_refused_case ;;
  update-fail) update_fail_case ;;
  update-interrupt) update_interrupt_case ;;
  runtime)
    step "up: initial start in none with real Locus"
    cli_ok up-none up
    await_open
    runtime_case
    ;;
  *) fail "unhandled case '$CASE'" ;;
esac

echo
echo "compose proof: $CASE passed"

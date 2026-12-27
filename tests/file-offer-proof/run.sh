#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
#
# The file-offer proof (README.md): a `cyfr` release started as the browser
# harness starts a home (tests/browser/harness.sh), home.test behind the
# harness's HTTPS front, three people signed in, two of them seated
# together in one shared thread and the third in no thread with them. In
# Chromium (proof.mjs), each person in a browser context of their own, the
# sender offers files from the Files page, the recipient answers them in
# its Inbox, the sender edits an offered original and withdraws an offer,
# and the outsider is offered nothing; the release's own storage copies
# the bytes, and each snapshot and the recipient's accepted copy are read
# back.
#
# The proof asks the server for its part through the output directory
# (`ask-N.json`), and this script answers each (`answer-N.json`) through
# the proof's fixture (tests/file-offer-proof/fixture.exs): writing the
# sender's files, making the sender's crew member, and reading the rows, the storage counts, and the
# digests of the snapshots and the accepted copy the steps left.
#
# The harness runs no execution engine and no model, and nothing here
# needs one: an offer and an acceptance copy bytes in the release itself.
#
# Usage: tests/file-offer-proof/run.sh
# VAULT_PROOF_VIEWPORT is `desktop` (1280×900, the default) or `720x720`,
# the viewport every person's browser context has. Writes
# file-offer-proof.json and file-offer-proof.md into PROOF_OUT (default:
# the scratch directory, kept with RELEASE_BOOT_KEEP=1). The release is
# the one a previous build left (RELEASE_BOOT_SKIP_BUILD=1, which this
# proof requires): build it as release.sh's `release_build` does, without
# fetching dependencies.
#
# With RELEASE_BOOT_STACK=v2 it is run-v2.sh, whose header says what it shows.
set -euo pipefail

if [ "${RELEASE_BOOT_STACK:-v1}" = v2 ]; then
  exec bash "$(cd "$(dirname "$0")" && pwd)/run-v2.sh" "$@"
fi

VIEWPORT="${VAULT_PROOF_VIEWPORT:-desktop}"
case "$VIEWPORT" in
  desktop | 720x720) ;;
  *)
    echo "::error::VAULT_PROOF_VIEWPORT is desktop or 720x720, not '$VIEWPORT'" >&2
    exit 64
    ;;
esac

# Every argument and environment check runs before WORK is made, so a
# refused start leaves nothing behind.
[ "${RELEASE_BOOT_SKIP_BUILD:-}" = 1 ] || {
  echo "::error::build the release first and run with RELEASE_BOOT_SKIP_BUILD=1 (README.md)" >&2
  exit 1
}

WORK="$(mktemp -d "${TMPDIR:-/tmp}/${PROOF_RUN_PREFIX:-}cyfr-file-offer-proof-XXXXXX")"
HERE="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=../release-boot/release.sh
source "$HERE/../release-boot/release.sh"
# shellcheck source=../browser/harness.sh
source "$ROOT/tests/browser/harness.sh"
OUT="${PROOF_OUT:-$WORK/out}"
PROOF_PID=""

# The scratch directory holds the run's keys, the cell's deployment file
# and its database, so it goes even when a stop fails. `server_stop` ends
# in `fail`, an `exit`, when a listener outlives its stop, and an exit
# inside this trap would end it before the removal, so the stop runs in a
# subshell, whose exit ends only that subshell; the stop's failure still
# fails the run. The asks and answers go on every exit, a kept or outside
# PROOF_OUT included; the record stays.
cleanup() {
  local code=$?
  [ -n "$PROOF_PID" ] && kill "$PROOF_PID" 2>/dev/null || true
  stop_proof_container
  rm -f "$OUT"/ask-* "$OUT"/answer-*
  ( server_stop ) || [ "$code" -ne 0 ] || code=1
  if [ "${RELEASE_BOOT_KEEP:-}" = 1 ]; then
    echo "kept $WORK"
  else
    rm -rf "$WORK"
  fi
  exit "$code"
}
trap cleanup EXIT

# The proof's fixture inside the running server, as `bin/cyfr rpc`.
offer_fixture() {
  cell_fixture "$CELL" "$HERE/fixture.exs" OFFER "$@"
}

release_build
mkdir -p "$OUT"
rm -f "$OUT"/ask-* "$OUT"/answer-* "$OUT"/setup.json "$OUT"/file-offer-proof.*

# The cases the README names as shown elsewhere, each found in the tree
# as a test of that name in that file before it is listed in the record.
step "the cases shown elsewhere, found in the tree"
python3 - "$HERE/README.md" "$ROOT" "$OUT/shown-elsewhere.json" <<'PY' ||
import json, re, sys

readme, root, out = sys.argv[1:]
text = open(readme, encoding="utf-8").read()
section = text.split("\n## Shown elsewhere\n", 1)
if len(section) != 2:
    sys.exit("README.md has no 'Shown elsewhere' section")
rows = []
for line in section[1].split("\n## ", 1)[0].splitlines():
    cells = [cell.strip() for cell in line.strip().strip("|").split("|")]
    if len(cells) != 4 or cells[0] in ("Claim", "") or set(cells[0]) <= set("-"):
        continue
    claim, path, name, owner = cells
    path, name = path.strip("`"), name.strip("`")
    try:
        source = open(f"{root}/{path}", encoding="utf-8").read().splitlines()
    except OSError:
        sys.exit(f"{path} is not in the tree")
    found = [n for n, code in enumerate(source, 1) if re.search(r'\btest\s+"' + re.escape(name) + '"', code)]
    if len(found) != 1:
        sys.exit(f"{path} holds {len(found)} tests named {name!r}, not one")
    rows.append({"claim": claim, "file": path, "test": name, "line": found[0], "owner": owner})
if len(rows) != 3:
    sys.exit(f"the Shown elsewhere table lists {len(rows)} cases, not three")
json.dump(rows, open(out, "w"), indent=2)
print("\n".join(f"  {r['file']}:{r['line']} {r['test']}" for r in rows))
PY
  fail "a case the README names as shown elsewhere is not in the tree"

step "the run's authority and the home home.test"
browser_authority
CELL="$WORK/home"
browser_home "$CELL" home.test

step "starting home.test on a fresh SQLite cell"
server_start "$CELL"

step "three people signed in, the sender the administrator, who opens the door to the other two"
sender="$(offer_fixture person file-offer-sender)"
[ -n "$sender" ] || fail "the fixture signed the sender in nowhere"
sender_token="$(field "$sender" token)"
admitted="$(offer_fixture admit "$sender_token")"
printf '%s' "$admitted" | grep -q '"open":true' || fail "the door was not opened: $admitted"
recipient="$(offer_fixture person file-offer-recipient)"
outsider="$(offer_fixture person file-offer-outsider)"
[ -n "$recipient" ] && [ -n "$outsider" ] || fail "the fixture signed the recipient or the outsider in nowhere"
sender_id="$(field "$sender" user_id)"
recipient_id="$(field "$recipient" user_id)"
outsider_id="$(field "$outsider" user_id)"

step "the sender's shared thread, with the recipient seated in it"
thread="$(offer_fixture thread "$sender_token" "$recipient_id" "File offer proof")"
printf '%s' "$thread" | grep -q '"added":"added"' || fail "the thread was not made with the recipient in it: $thread"

step "each person's session as their browser's cookie, and each one's own athanor filled"
declare -A cookie
for role in sender recipient outsider; do
  cookie[$role]="$(browser_cookie "$CELL" "$(field "${!role}" token)")"
done
# The counts are read from each whole tree, which a fill still running, or
# one retried after a failure, would write into while the proof counts, as
# would Aqua's seed, made by a page's first read of Aqua's agents.
settled="$(offer_fixture settle "$sender_id" "$recipient_id" "$outsider_id")"
python3 -c "import json, sys; s = json.loads(sys.argv[1]); sys.exit(set(s['states'].values()) != {'ready'} or set(s['seeds'].values()) != {'ok'})" "$settled" ||
  fail "an athanor is not filled and seeded: $settled"

# What the proof is told of the run: the people without their session
# tokens, the thread, the viewport and the cases shown elsewhere.
python3 - "$OUT/setup.json" "$VIEWPORT" "$sender" "$recipient" "$outsider" "$thread" "$settled" \
  "$OUT/shown-elsewhere.json" <<'PY'
import json, sys

out, viewport, sender, recipient, outsider, thread, settled, shown = sys.argv[1:]
people = {}
for role, raw in (("sender", sender), ("recipient", recipient), ("outsider", outsider)):
    person = json.loads(raw)
    person.pop("token")
    people[role] = person
setup = {
    "viewport": viewport,
    "people": people,
    "thread": json.loads(thread),
    "settled": json.loads(settled)["states"],
    "shown_elsewhere": json.load(open(shown)),
}
json.dump(setup, open(out, "w"), indent=2)
PY

# Each step the proof asks for (harness.sh `answer_asks`).
answer_ask() {
  local ask="$1" op content
  op="$(asked "$ask" op)"
  case "$op" in
    file)
      content="$(python3 -c "import base64, json, sys; print(base64.b64encode(json.load(open(sys.argv[1]))['content'].encode()).decode())" "$ask")"
      ANSWER="$(offer_fixture file "$sender_token" "$(asked "$ask" path)" "$content")"
      ;;
    crew) ANSWER="$(offer_fixture crew "$sender_token" "$(asked "$ask" name)")" ;;
    facts) ANSWER="$(offer_fixture facts "$sender_id" "$recipient_id" "$outsider_id")" ;;
    *) fail "the proof asked for '$op', which this script does not do" ;;
  esac
}

step "the file-offer proof in Chromium at the $VIEWPORT viewport, in $PLAYWRIGHT_IMAGE"
playwright_run file-offer-proof proof.mjs /authority/homes.json /out \
  "${cookie[sender]}" "${cookie[recipient]}" "${cookie[outsider]}" &
PROOF_PID=$!
proof_await answer_ask

echo "the record: $OUT/file-offer-proof.json and $OUT/file-offer-proof.md"
exit "$PROOF_STATUS"

#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
#
# The update proof's readings and teardown (tests/update-proof/lib.sh) on
# stand-ins: for each, what a broken update or a failed teardown shows it,
# which it must answer red, beside what a sound one shows, which it must
# pass. docker is a function of this file's, so nothing reaches a daemon. And where a tree
# has what a release of it is made by (tree_layout, tests/lib/candidate-release.sh).
#
# Usage: bash tests/update-proof/lib-test.sh
# Exits 0 when every case held, 1 otherwise.
set -uo pipefail

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
ROOT=$(cd "$HERE/../.." && pwd)
# shellcheck source=tests/update-proof/lib.sh
. "$HERE/lib.sh"

S=$(mktemp -d)
trap 'rm -rf "$S"' EXIT
UPDATE_PROOF_PAUSE=0
failures=0
# passes WHAT COMMAND...: the reading passes. red WHAT WORDS COMMAND...: it is
# red, and says WORDS of why.
passes() {
  local what="$1" out
  shift
  if out="$("$@" 2>&1)"; then echo "ok: $what"; else echo "FAIL: $what: answered red: $out"; failures=$((failures + 1)); fi
}
red() {
  local what="$1" words="$2" out
  shift 2
  if out="$("$@" 2>&1)"; then
    echo "FAIL: $what: passed"
    failures=$((failures + 1))
  elif ! grep -qF -- "$words" <<<"$out"; then
    echo "FAIL: $what: red for something else: $out"
    failures=$((failures + 1))
  else
    echo "ok: $what (red: ${out:0:160})"
  fi
}
is() { [ "$1" = "$2" ] || { echo "'$1', not '$2'"; return 1; }; }

# 1. Every declared service has a container, running and healthy.
declared=$'cyfrd\nlocus\nlocus-guard'
healthy=$'cyfrd=running/Up 2 minutes (healthy)\nlocus=running/Up 2 minutes (healthy)\nlocus-guard=running/Up 2 minutes (healthy)'
passes "every declared service running healthy passes" all_running "$declared" "$healthy"
red "a declared service with no container is red" "" all_running "$declared" 'cyfrd=running/Up 2 minutes (healthy)'
red "a declared service that exited is red" "" all_running "$declared" $'cyfrd=running/Up 2 minutes (healthy)\nlocus=exited/Exited (0) 1 minute ago\nlocus-guard=running/Up 2 minutes (healthy)'
red "a declared service still starting is red" "" all_running "$declared" $'cyfrd=running/Up 9 seconds (health: starting)\nlocus=running/Up 2 minutes (healthy)\nlocus-guard=running/Up 2 minutes (healthy)'
red "a container of a service the file does not declare is red" "" undeclared "$declared" "$healthy"$'\nlocus-builds=exited/Exited (0) 1 minute ago'

# 2. The advice of a line of .env: there, and naming the replacement.
report() { printf '%s\n' "$@" >"$S/update.log"; }
closing="Until each of these lines is changed so and 'cyfr up' is run, CYFR cannot reach locus."
advice='  CYFR_PRIVATE_EGRESS_TARGETS, line 35, names locus-backends: put locus in place of locus-backends in that line, keeping the rest of it as it is'
report "$advice" "$closing" 'Updated to release 9.9.9.'
passes "the advice that names the replacement, with its closing sentence, passes" report_sane "$S/update.log" locus-backends,fixture.test locus,fixture.test
report 'Updated to release 9.9.9.'
red "no advice where the egress line names a retired service is red" "" report_sane "$S/update.log" locus-backends,fixture.test locus,fixture.test
report '  CYFR_PRIVATE_EGRESS_TARGETS, line 35, names locus-backends: put nowhere in place of locus-backends in that line, keeping the rest of it as it is' \
  "Until each of these lines is changed so and 'cyfr up' is run, CYFR cannot reach nowhere."
red "advice naming another replacement is red" "" report_sane "$S/update.log" locus-backends,fixture.test locus,fixture.test
report '  CYFR_PRIVATE_EGRESS_TARGETS, line 35, names locus-backends: put locus in place of locus-backends in that line, keeping only the first item' "$closing"
red "advice that keeps less than the rest of the line is red" "" report_sane "$S/update.log" locus-backends,fixture.test locus,fixture.test
report "$advice" "Until each of these lines is changed so and 'cyfr up' is run, CYFR cannot reach elsewhere."
red "a closing sentence that names another host is red" "" report_sane "$S/update.log" locus-backends,fixture.test locus,fixture.test
report '  CYFR_PRIVATE_EGRESS_TARGETS, line 35, names locus-backends: write locus there' "$closing"
red "the old 'write locus there' advice is red" "" report_sane "$S/update.log" locus-backends,fixture.test locus,fixture.test
report 'Updated to release 9.9.9.'
passes "no advice where the egress line names no retired service passes" report_sane "$S/update.log" locus,fixture.test locus,fixture.test
report "$advice" "$closing"
red "advice where the egress line names no retired service is red" "" report_sane "$S/update.log" locus,fixture.test locus,fixture.test

# 3. The removal sentences against the proof's own inventories.
before_services=$'cyfrd\nlocus-backends\nlocus-backends-guard\nlocus-runtime'
after_services=$'cyfrd\nlocus\nlocus-guard'
report "Removed this project's containers of services release 9.9.9 does not run: locus-backends, locus-backends-guard, locus-runtime." \
  "Removed this project's networks release 9.9.9 does not use: locus-backends, locus-runtime."
passes "removal sentences that name what was there and is gone pass" \
  removed_as_said "Removed this project's containers of services" "$S/update.log" "$before_services" "$after_services" "containers of"
passes "the network sentence that names what was there and is gone passes" \
  removed_as_said "Removed this project's networks" "$S/update.log" $'default\nlocus-backends\nlocus-runtime' $'default\nlocus' networks
report "Removed this project's networks release 9.9.9 does not use: locus-backends, never-existed."
red "a removal sentence naming a network that never existed is red" "" \
  removed_as_said "Removed this project's networks" "$S/update.log" $'default\nlocus-backends\nlocus-runtime' $'default\nlocus' networks
report 'Updated to release 9.9.9.'
red "no removal sentence where containers were removed is red" "" \
  removed_as_said "Removed this project's containers of services" "$S/update.log" "$before_services" "$after_services" "containers of"
report "Removed this project's containers of services release 9.9.9 does not run: locus-backends."
red "a removal sentence naming fewer than were removed is red" "" \
  removed_as_said "Removed this project's containers of services" "$S/update.log" "$before_services" "$after_services" "containers of"

# 4. The kept home's owners from the filesystem.
home=/var/lib/locus/kept/mcp_1
passes "a home and marker owned by the program's uid pass" kept_home "{\"uid\":40001,\"home\":\"$home\",\"home_owner\":40001,\"mark\":\"m1\",\"mark_owner\":40001}" "$home" m1 40001
red "a home owned by root that 40001 can still read is red" "" kept_home "{\"uid\":40001,\"home\":\"$home\",\"home_owner\":0,\"mark\":\"m1\",\"mark_owner\":40001}" "$home" m1 40001
red "a marker owned by root is red" "" kept_home "{\"uid\":40001,\"home\":\"$home\",\"home_owner\":40001,\"mark\":\"m1\",\"mark_owner\":0}" "$home" m1 40001
red "a program under another uid is red" "" kept_home "{\"uid\":40002,\"home\":\"$home\",\"home_owner\":40002,\"mark\":\"m1\",\"mark_owner\":40002}" "$home" m1 40001
# Each red names the program's whole answer, so a reader sees what it found.
names_answer() {
  local out
  if out="$(kept_home "$1" "$home" m1 40001)"; then echo "it passed"; return 1; fi
  grep -qF -- "the program answered $1" <<<"$out" || { echo "the red does not name the answer: $out"; return 1; }
}
passes "a marker emptied is red, naming the program's whole answer" names_answer "{\"uid\":40001,\"home\":\"$home\",\"home_owner\":40001,\"mark\":\"\",\"mark_owner\":40001}"
passes "another home is red, naming the program's whole answer" names_answer "{\"uid\":40001,\"home\":\"/elsewhere\",\"home_owner\":40001,\"mark\":\"m1\",\"mark_owner\":40001}"
passes "a marker owned by root is red, naming the program's whole answer" names_answer "{\"uid\":40001,\"home\":\"$home\",\"home_owner\":40001,\"mark\":\"m1\",\"mark_owner\":0}"

# 5. The snapshot holds every part its manifest lists.
snap="$S/snapshot"
mkdir -p "$snap/scaffold" "$snap/storage"
printf 'x' >"$snap/database"
printf 'x' >"$snap/keyring"
printf 'A=1\n' >"$snap/.env"
printf 'services: {}\n' >"$snap/compose"
: >"$snap/scaffold/guide.md"
: >"$snap/storage/file"
printf '{"parts":["database","storage","scaffold","keyring",".env","compose"],"complete":true}\n' >"$snap/snapshot.json"
passes "a snapshot holding every listed part passes" snapshot_parts "$snap"
rm "$snap/.env"
red "a snapshot missing its .env is red" "" snapshot_parts "$snap"
: >"$snap/.env"
red "a snapshot with an empty .env is red" "" snapshot_parts "$snap"
printf 'A=1\n' >"$snap/.env"
rm "$snap/storage/file"
red "a snapshot with an empty storage folder is red" "" snapshot_parts "$snap"

# 6. Who holds what the stack fixes, by overlap, and a start that fails
# looked at once more.
printf 'name cyfr\nsubnet 172.16.231.0/24\n' >"$S/fixed"
held() { [ -n "$(holders "$S/fixed" "$1" "$2" proj)" ]; }
red_if_held() { ! held "$@"; }
red "a network of 172.16.230.0/23 holds 172.16.231.0/24" "" red_if_held "" "other_net 172.16.230.0/23"
red "a network of 172.16.231.0/24 holds it" "" red_if_held "" "other_net 172.16.231.0/24"
red "another project's container named cyfr holds the name" "" red_if_held "cyfr other Up 1 minute" ""
passes "a network of 172.16.232.0/24 does not hold it" red_if_held "" "other_net 172.16.232.0/24"
passes "the project's own network and container are its own" red_if_held "cyfr proj Up 1 minute" "proj_locus 172.16.231.0/24"
start_case() { # HOLDER: a start that fails with HOLDER (or none) there now
  (
    cli() { return 1; }
    fixed_holders() { printf '%s' "$HOLDER"; }
    missing() { echo "not run: $*"; exit 69; }
    fail() { echo "red: $*"; exit 1; }
    PROOF=$S
    start cyfr up-old up
  )
}
status_of() { local s=0; "$@" >/dev/null 2>&1 || s=$?; [ "$s" = "$want" ] || { echo "exited $s, not $want"; return 1; }; }
want=69 HOLDER="the subnet 172.16.231.0/24 is held by the network other" passes "a failed start with a holder there now is not run" status_of start_case
want=1 HOLDER="" passes "a failed start with no holder there is red" status_of start_case

# 7. The teardown: a listing that fails is nothing gone, the tags go
# before the folder, the folder stays until both are known gone, and a
# failed teardown is red.
docker() {
  echo "$*" >>"$S/calls"
  case "$*" in
    "ps -aq --filter"*) [ -z "${FAIL_LIST:-}" ] || return 1 ;;
    "network ls"* | "volume ls"*) [ -z "${FAIL_LIST:-}" ] || return 1 ;;
    "image inspect"*) return 0 ;;
    "image rm"*)
      [ ! -d "$S/run" ] || echo "the folder was there when $* ran" >>"$S/calls"
      [ -z "${FAIL_TAG:-}" ] || return 1
      ;;
  esac
  return 0
}
gone_case() { FAIL_LIST=1 project_gone proj; }
red "a project whose listings fail is not gone" "" gone_case
torn_case() { # the teardown of a folder, with FAIL_TAG or FAIL_LIST as set
  : >"$S/calls"
  mkdir -p "$S/run"
  teardown proj "$S/run" app:image "" tag:1 tag:2
}
FAIL_TAG=1 red "a teardown whose tag removal fails is red" "" torn_case
kept_case() { [ -d "$S/run" ] || { echo "the folder went"; return 1; }; }
passes "and keeps the folder for the next run's sweep" kept_case
FAIL_LIST=1 red "a teardown whose listings fail is red" "" torn_case
passes "and keeps the folder" kept_case
passes "a teardown that removes everything passes" torn_case
order_case() {
  local tags project
  [ ! -d "$S/run" ] || { echo "the folder stayed"; return 1; }
  grep -qxF "the folder was there when image rm tag:2 ran" "$S/calls" || { echo "the tags went after the folder: $(tr '\n' ';' <"$S/calls")"; return 1; }
  tags="$(grep -n '^image rm' "$S/calls" | head -n 1 | cut -d: -f1)"
  project="$(grep -n '^ps -aq' "$S/calls" | head -n 1 | cut -d: -f1)"
  [ -n "$tags" ] && [ -n "$project" ] && [ "$project" -lt "$tags" ] || { echo "the calls ran as: $(tr '\n' ';' <"$S/calls")"; return 1; }
}
passes "it removes the project, then the tags, then the folder" order_case
passes "a run that passed, its teardown failed, is red" is "$(exit_status 0 1)" 1
passes "a run that did not run, its teardown failed, is red, not not run" is "$(exit_status 69 1)" 1
passes "a run that did not run, its teardown done, is not run" is "$(exit_status 69 0)" 69
passes "a run that failed keeps its own status" is "$(exit_status 3 1)" 3

# 8. The setup link, told once, and what a log shows of a secret.
token=$(printf 'ab%.0s' {1..32})
printf 'CYFR runs.\nOpen http://localhost:20001/setup#%s to set it up.\n' "$token" >"$S/up.log"
passes "the one setup link's token is read" is "$(setup_token "$S/up.log")" "$token"
cat "$S/up.log" >"$S/twice.log"
sed "s/$token/${token//ab/cd}/" "$S/up.log" >>"$S/twice.log"
red "two setup links are red" "2 setup links" setup_token "$S/twice.log"
echo 'CYFR runs.' >"$S/none.log"
red "no setup link is red" "0 setup links" setup_token "$S/none.log"
echo 'the-cookie' >"$S/secrets"
passes "a log is shown with neither the token nor a secret" is \
  "$(printf 'x/setup#%s the-cookie.' "$token" | without_secrets "$S/secrets")" 'x/setup#[redacted] [redacted].'
passes "and without a file of secrets still with no token" is \
  "$(printf 'x/setup#%s the-cookie.' "$token" | without_secrets "$S/nothing")" 'x/setup#[redacted] the-cookie.'

# 9. A network of the run's own.
every() { for at in {20..219}; do echo "net$at 172.16.$at.0/24"; done; }
but() { every | grep -v "^net$1 "; }
passes "the one network nobody has is found" is "$(free_net "$(but 77)")" 172.16.77
red "none is found where each is held" "is held" free_net "$(every)"
red "one that holds them all holds each" "is held" free_net "other 172.16.0.0/12"
passes "an address of version 6 and a word that is none hold nothing" is "$(free_net "$(but 78) fdf1::/64 default via eth0")" 172.16.78
pack() { # the scaffold of a stack whose compose file has the words $1
  rm -rf "$S/pack"
  mkdir "$S/pack"
  printf '%s\n' "$1" >"$S/pack/docker-compose.yml"
  echo 'CYFR_PORT=4000' >"$S/pack/.env.example"
  tar -czf "$S/scaffold.tar.gz" -C "$S/pack" .env.example docker-compose.yml
}
of_stack() { tar -xzOf "$S/scaffold.tar.gz" "$1"; }
pack 'subnet: 172.16.241.0/25 172.16.241.128/25'
passes "a scaffold is put on another network" on_net "$S/scaffold.tar.gz" 172.16.77
passes "in each place" is "$(of_stack docker-compose.yml)" 'subnet: 172.16.77.0/25 172.16.77.128/25'
passes "and no other file of it is another" is "$(of_stack .env.example)" CYFR_PORT=4000
red "one that is not on the shipped network is red" "is not on 172.16.241" on_net "$S/scaffold.tar.gz" 172.16.78

# 10. What runs after the update.
passes "none started again passes" none_restarted $'cyfrd 0 30\nlocus 0 30\nteller 0 30'
passes "a teller that ended idle twice in three minutes passes" none_restarted $'cyfrd 0 200\nteller 2 200'
red "a teller that ends sooner than it is idle is red" "teller was started again 3 times" none_restarted $'cyfrd 0 130\nteller 3 130'
red "a cyfrd that was started again is red" "cyfrd was started again 1 times" none_restarted $'cyfrd 1 200\nteller 0 200'
new=ghcr.io/cyfrworks/cyfr:9.9.9@sha256:1 locus=ghcr.io/cyfrworks/cyfr-locus:9.9.9@sha256:2
passes "each service on one of the release's images passes" on_release "cyfrd $new"$'\n'"teller $new"$'\n'"locus $locus" "$new" "$locus"
red "a service on the image before is red" "teller runs ghcr.io/cyfrworks/cyfr:9.9.8" on_release "cyfrd $new"$'\n'"teller ghcr.io/cyfrworks/cyfr:9.9.8@sha256:0"$'\n'"locus $locus" "$new" "$locus"
red "a release's image that nothing runs is red" "nothing runs $locus" on_release "cyfrd $new" "$new" "$locus"
passes "networks that are all declared pass" none_left networks $'default\nlocus\nteller' $'default\nlocus'
red "a network that is not declared is red" "the networks edge" none_left networks $'default\nlocus' $'default\nedge\nlocus'

# 11. What the update says.
said() { printf '%s\n' "$@" >"$S/update.log"; }
said 'Taking a snapshot into /x...' '' 'Updated to release 9.9.9.' 'CYFR runs release 9.9.9.'
passes "an update that says it updated passes" updated "$S/update.log" 9.9.9
red "one to another release is red" "does not say once" updated "$S/update.log" 9.9.8
said 'Starting release 9.9.9...'
red "one that never says so is red" "does not say once" updated "$S/update.log" 9.9.9
for failure in '[Locus] FATAL: no profile' 'cyfrd: the description: directory is not an address' 'The snapshot failed: no room' 'error: pull'; do
  said 'Updated to release 9.9.9.' "$failure"
  red "one that updated and says '$failure' is red" "tells of a failure" updated "$S/update.log" 9.9.9
done

# 12. What the person had.
had='{"person":"usr_1","notes":[{"note":"1","body":"m"}],"file":{"size":3,"sha256":"a"}}'
passes "what they had, whole, passes in whatever order it is said" as_before "$had" '{"file":{"sha256":"a","size":3},"notes":[{"body":"m","note":"1"}],"person":"usr_1"}'
red "a file of other bytes is red" "their file was" as_before "$had" '{"person":"usr_1","notes":[{"note":"1","body":"m"}],"file":{"size":3,"sha256":"b"}}'
red "a note beside theirs is red" "their notes was" as_before "$had" '{"person":"usr_1","notes":[{"note":"2","body":"x"},{"note":"1","body":"m"}],"file":{"size":3,"sha256":"a"}}'
red "a thing that is gone is red" "their person was" as_before "$had" '{"notes":[{"note":"1","body":"m"}],"file":{"size":3,"sha256":"a"}}'
red "no answer is red" "did not answer" as_before "$had" ""
red "nothing read before the update is red" "nothing was read" as_before '{}' '{}'

# 13. .env, as its person left it.
printf '# mine\nCYFR_PORT=20001\nCYFR_LINK=\nCYFR_INSTANCE_ID=aaaabbbbccccdddd\n' >"$S/env"
printf '# theirs\nCYFR_LINK=\nCYFR_PORT=20001\nCYFR_NEW=1\nCYFR_INSTANCE_ID=aaaabbbbccccdddd\n' >"$S/env-now"
report="$S/env-report"
: >"$report"
passes ".env with each of their settings passes" settings_stand "$S/env-now" "$S/env" "$report"
sed 's/20001/4000/' "$S/env-now" >"$S/env-other"
red "a setting that was put back is red" "CYFR_PORT" settings_stand "$S/env-other" "$S/env" "$report"
passes "but one that the report had them change" settings_stand "$S/env-other" "$S/env" "$report" CYFR_PORT
grep -v CYFR_LINK "$S/env-now" >"$S/env-less"
red "a setting that is gone is red" "CYFR_LINK" settings_stand "$S/env-less" "$S/env" "$report"
red "permission to edit a setting does not excuse its removal" "CYFR_LINK" settings_stand "$S/env-less" "$S/env" "$report" CYFR_LINK
removed="Removed from .env the settings release 0.8.0 shipped and release 0.9.0-alpha.1 no longer reads"
printf '%s: CYFR_LINK, CYFR_PORT.\n' "$removed" >"$report"
grep -Ev '^CYFR_(LINK|PORT)=' "$S/env-now" >"$S/env-retired"
passes "a report accounts for each retired setting" settings_stand "$S/env-retired" "$S/env" "$report"
red "a report of removal does not permit changing a retained setting" "CYFR_PORT" settings_stand "$S/env-other" "$S/env" "$report"
printf '%s: CYFR_LINK_KEY, CYFR_PORT.\n' "$removed" >"$report"
red "only exact reported names excuse missing settings" "CYFR_LINK" settings_stand "$S/env-retired" "$S/env" "$report"
printf '%s: CYFR_LINK, CYFR_PORT. extra words\n' "$removed" >"$report"
red "a lookalike line does not excuse missing settings" "CYFR_LINK" settings_stand "$S/env-retired" "$S/env" "$report"

# 14. The snapshot.
echo 'services: {}' >"$S/compose"
echo 'a certificate' >"$S/roots"
keys=$(echo keys | sha256sum | cut -d ' ' -f 1)
all='"home","teller","certificate-roots","homes","scaffold",".env","compose","Caddyfile"'
record() { # PARTS COMPLETE TAKEN_BY
  printf '{"version":"1.0.0","parts":[%s],"complete":%s,"taken_by":"%s"}\n' "$1" "$2" "$3" >"$S/snap/snapshot.json"
}
takes() { # a snapshot that is whole, at $S/snap
  rm -rf "$S/snap" "$S/copy" "$S/kept"
  mkdir -p "$S/snap/home" "$S/snap/teller" "$S/snap/scaffold" "$S/kept/one"
  python3 -I - "$S/snap/home/home.db" <<'PY'
import sqlite3, sys
db = sqlite3.connect(sys.argv[1])
db.execute("CREATE TABLE sanctum_people (person_id TEXT PRIMARY KEY)")
db.execute("INSERT INTO sanctum_people VALUES ('usr_1')")
db.commit()
PY
  echo '{"home_id":"aaaabbbbccccdddd"}' >"$S/snap/home/home.json"
  echo keys >"$S/snap/teller/keyring.json"
  echo floor >"$S/snap/teller/floor"
  echo policy >"$S/snap/teller/policy.json"
  echo kept >"$S/kept/one/mark"
  tar -cf "$S/snap/homes" -C "$S/kept" .
  echo x >"$S/snap/scaffold/Caddyfile"
  cp "$S/env" "$S/snap/.env"
  cp "$S/compose" "$S/snap/compose"
  cp "$S/roots" "$S/snap/certificate-roots"
  echo ':80 {}' >"$S/snap/Caddyfile"
  record "$all" true update
  chmod -R go= "$S/snap"
}
whole() { snapshot_whole "$S/snap" 1.0.0 "$keys" "$S/env" "$S/compose" "$S/roots" "${1:-usr_1}" "$S/copy"; }
writes() { echo "$2" >"$S/snap/$1"; }
adds() { echo "$2" >>"$S/snap/$1"; }
kept_empty() {
  rm "$S/kept/one/mark"
  tar -cf "$S/snap/homes" -C "$S/kept" .
}
takes
passes "a snapshot that is whole passes" whole
passes "and is left as it was taken" is "$(cd "$S/snap/home" && echo *)" 'home.db home.json'
# broken WHAT WORDS COMMAND...: the whole one after COMMAND is red.
broken() {
  local what="$1" words="$2"
  shift 2
  takes
  "$@"
  red "$what" "$words" whole
}
broken "one that is not complete is red" "is complete" record "$all" false update
broken "one a backup took is red" "taken by backup" record "$all" true backup
broken "one without the teller is red" "holds home certificate-roots homes" record '"home","certificate-roots","homes","scaffold",".env","compose"' true update
broken "one that does not name the certificates is red" "holds home teller homes" record '"home","teller","homes","scaffold",".env","compose"' true update
broken "one that lost the certificates is red" "certificate-roots, which its manifest lists, is missing or empty" rm "$S/snap/certificate-roots"
broken "one that lost its manifest is red" "no snapshot.json" rm "$S/snap/snapshot.json"
broken "one whose folder of files is empty is red" "scaffold is an empty folder" rm "$S/snap/scaffold/Caddyfile"
broken "one without the teller's floor is red" "lacks teller/floor" rm "$S/snap/teller/floor"
broken "one whose keyring is empty is red" "lacks teller/keyring.json" truncate -s 0 "$S/snap/teller/keyring.json"
broken "one others may read is red" "open to others" chmod 0640 "$S/snap/home/home.db"
broken "one with another keyring is red" "another keyring" writes teller/keyring.json other
broken "one with another .env is red" ".env is not" adds .env X=1
broken "one with another compose file is red" "compose file is not" adds compose x
broken "one with other certificates is red" "certificates are not" writes certificate-roots other
broken "one of another home is red" "not the one its .env names" writes home/home.json '{"home_id":"other"}'
broken "one whose kept folders hold no file is red" "hold no file" kept_empty
broken "one whose kept folders are no archive is red" "are no archive" writes homes x
broken "one whose database is none is red" "does not read" writes home/home.db 'no database, but words that go on for longer than one has a head for: this is more than a hundred bytes of them'
takes
red "one without the person is red" "has the person 0 times" whole usr_2
red "one of another release is red" "of release 1.0.0, not of 2.0.0" snapshot_whole "$S/snap" 2.0.0 "$keys" "$S/env" "$S/compose" "$S/roots" usr_1 "$S/copy"

# 15. Where a tree has what a release of it is made by.
# shellcheck source=tests/lib/candidate-release.sh
. "$HERE/../lib/candidate-release.sh"
fail() { echo "$*" >&2; exit 1; }
layout() (tree_layout "$1" && echo "$TREE_DOCKERFILE|$TREE_RELEASE|$TREE_CLI_TAGS")
made_by() (
  tree_layout "$1"
  for its in "$TREE_DOCKERFILE" "$TREE_RELEASE"/{version,schema,scaffold,manifest}.sh; do
    [ -f "$1/$its" ] || fail "there is no $its"
  done
)
mkdir -p "$S/bare" "$S/newer/tests/update-proof" "$S/partial/tests/update-proof"
printf '%s\n' TREE_DOCKERFILE=Dockerfile TREE_RELEASE=scripts/release TREE_CLI_TAGS= >"$S/newer/tests/update-proof/tree-layout.sh"
printf '%s\n' TREE_DOCKERFILE=Dockerfile TREE_CLI_TAGS= >"$S/partial/tests/update-proof/tree-layout.sh"
passes "this tree has every file its layout names" made_by "$HERE/../.."
passes "a tree's own layout is what it is made by" is "$(layout "$S/newer")" 'Dockerfile|scripts/release|'
red "a tree with no layout is red" "tree-layout.sh" layout "$S/bare"
red "a layout that leaves a place out is red, and is not another tree's" "does not say where all of it is" layout "$S/partial"
red "a layout that names what is not there is red" "there is no Dockerfile" made_by "$S/newer"

passes "the two releases come after the later of the two trees, whichever says it" is \
  "$(candidate_versions run 0.6.0-alpha.25 0.5.0-alpha.1) $(candidate_versions run 0.5.0-alpha.1 0.6.0-alpha.25)" '0.6.1-run.1 0.6.1-run.2 0.6.1-run.1 0.6.1-run.2'
red "a tree of no version makes none" "no release version" candidate_versions run 0.5.0 none

[ "$failures" = 0 ] || { echo "$failures case(s) failed"; exit 1; }
echo "every case held"

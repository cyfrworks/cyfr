#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
#
# scripts/stage.sh and its table: what each kind of change selects in
# this checkout, planned and not run; and whole runs in a toy repository,
# where cargo, contracts-gen, workspace-check and scripts/heavy-check.sh are
# stand-ins that record each call.
set -euo pipefail

root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)
S=$(mktemp -d "${TMPDIR:-/tmp}/${PROOF_RUN_PREFIX:-}cyfr-stage-test.XXXXXX")
S=$(cd "$S" && pwd -P)
trap 'rm -rf "$S"' EXIT
unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE STAGE_BASE CARGO_TARGET_DIR HEAVY_CHECK_HELD
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1

case_name=
begin() { case_name=$1; echo "case $1"; }
fail() { echo "FAIL: $case_name: $*" >&2; exit 1; }

mkdir "$S/bin"
export CALLS=$S/calls

# --- this checkout's table -------------------------------------------------

# planned PATH...: the checks a handoff of a change to PATHS would run.
planned() {
  STAGE_BASE=HEAD "$root/scripts/stage.sh" -l "$S/plan" -n handoff -- "$@" >"$S/out" 2>"$S/err" ||
    fail "the plan for $*: $(cat "$S/out" "$S/err")"
  sed -n 's/^would run \([a-z0-9-]*\) .*/\1/p' "$S/out" | paste -sd ' '
}
every='contracts deps lane licence vocabulary'

begin 'a change of Aqua alone runs nothing of Prism and no suite'
[ "$(planned crates/aqua-core/src/turn.rs)" = "format $every clippy tests" ] || fail "a rule: $(cat "$S/out")"
[ "$(planned crates/aqua/src/lib.rs crates/aqua-memory/src/lib.rs)" = "format $every clippy tests" ] || fail "its crates: $(cat "$S/out")"

begin 'an edit of the catalog runs what its fragments are read by'
thread=(contracts/catalog/thread.yaml contracts/generated/conformance/thread.json crates/aqua/src/gen/thread.rs
  crates/cyfrd/src/gen/roster/thread.rs web/prism/app/src/gen/thread.ts web/prism/kernel/src/gen/allow/thread.ts
  apps/prism/host/src/gen/catalog.rs)
native='native-format native-clippy native-tests'
[ "$(planned "${thread[@]}")" = "format $every clippy tests prism $native" ] || fail "thread: $(cat "$S/out")"

begin 'the native client is checked for what is its own and for what it reads, and Prism in a browser for neither'
[ "$(planned apps/prism/host/src/realm.rs)" = "$every $native" ] || fail "its host: $(cat "$S/out")"
[ "$(planned apps/prism/shell/capabilities/main.json)" = "$every $native" ] || fail "its shell: $(cat "$S/out")"
# A family of Sanctum's is every reader's of the wires, the harness's among them.
[ "$(planned contracts/catalog/vault.yaml)" = "format $every clippy tests prism $native account harness" ] || fail "the catalog: $(cat "$S/out")"
[ "$(planned web/prism/app/src/thread.ts)" = "$every prism" ] || fail "Prism in a browser: $(cat "$S/out")"

begin 'the runner is checked by rows of its own, for what is its own and for what it is built from'
runner='runner-lint runner-tests'
[ "$(planned apps/locus/runner/src/host.rs)" = "$every $runner" ] || fail "its source: $(cat "$S/out")"
[ "$(planned crates/prima/src/seal.rs)" = "format $every clippy tests $runner prism $native account harness" ] || fail "Prima: $(cat "$S/out")"
for of in crates/prima/Cargo.toml Cargo.toml Cargo.lock wit/host.wit; do
  [[ " $(planned "$of") " == *" $runner "* ]] || fail "$of: $(cat "$S/out")"
done
[ "$(planned apps/locus/keeper/internal/runtime/environment_test.go)" = "$every" ] || fail "the keeper: $(cat "$S/out")"

begin 'a part of its own is tested by its own row, and what a merge or a home is run with by the scripts tests'
[ "$(planned scripts/measure/hosting/hostd/main.go)" = "$every hostd scripts-test" ] || fail "hostd: $(cat "$S/out")"
[ "$(planned tests/lib/home.mjs)" = "$every harness" ] || fail "the harness: $(cat "$S/out")"
[ "$(planned scripts/stack-files)" = "$every scripts-test" ] || fail "the stack: $(cat "$S/out")"
[ "$(planned scripts/ci/world-checks.sh)" = "format $every clippy tests scripts-test" ] || fail "what blocks a scan: $(cat "$S/out")"

begin 'a file at the root, which a row names with no slash, selects that row'
[ "$(planned docker-compose.yml)" = "$every scripts-test tailnet-guard" ] || fail "the stack's services: $(cat "$S/out")"
[ "$(planned Caddyfile)" = "$every scripts-test" ] || fail "the proxy: $(cat "$S/out")"
[ "$(planned .env.example)" = "$every scripts-test" ] || fail "the settings: $(cat "$S/out")"

begin 'the account pages and the seed are each checked by a row of their own'
[ "$(planned web/account/build.mjs web/account/src/main.js)" = "$every account" ] || fail "the pages: $(cat "$S/out")"
[ "$(planned scripts/test-reagents.sh)" = "$every seed scripts-test" ] || fail "the seed: $(cat "$S/out")"

begin "a night is the janitor and the host's four proofs, and asks of no change"
env -u STAGE_BASE "$root/scripts/stage.sh" -l "$S/plan" -n nightly >"$S/out" 2>"$S/err" || fail "$(cat "$S/out" "$S/err")"
[ "$(sed -n 's/^would run \([a-z0-9-]*\) .*/\1/p' "$S/out" | paste -sd ' ')" = 'janitor install-server-proof handle-proof publish-proof update-proof' ] || fail "$(cat "$S/out")"
if grep -v '^would run ' "$S/out" | grep -v '^_'; then fail 'it says more than its rows'; fi

begin 'a handoff of the paths it is given judges those and no other'
# The files are this checkout's own, so its own programs say what they are,
# and nothing differs from HEAD where it is clean.
got=0
STAGE_BASE=HEAD "$root/scripts/stage.sh" -l "$S/readme" handoff -- README.md >"$S/out" 2>"$S/err" || got=$?
[ "$got" = 0 ] || fail "exit $got: $(cat "$S/out" "$S/err" "$S/readme/lane.log")"
grep -qx 'fast      README.md: prose' "$S/readme/lane.log" && [ "$(tail -n 1 "$S/readme/lane.log")" = fast ] ||
  fail "the lane: $(cat "$S/readme/lane.log")"

# --- a toy repository ------------------------------------------------------

repo=$S/repo
mkdir -p "$repo/scripts" "$repo/crates/aqua" "$repo/crates/workspace-check" "$repo/contracts/gen"
cp "$root/scripts/stage.sh" "$root/scripts/stages.tsv" "$repo/scripts/"
cp -r "$root/scripts/lib" "$repo/scripts/"
touch "$repo/crates/aqua/lib.rs" "$repo/Cargo.toml" "$repo/Cargo.lock" "$repo/rust-toolchain.toml"
echo /target/ >"$repo/.gitignore"
cat >"$repo/scripts/heavy-check.sh" <<'STUB'
#!/usr/bin/env bash
while [ "$1" != -- ]; do shift; done
shift
echo "ticket" >>"$CALLS"
exec "$@"
STUB
cat >"$S/bin/cargo" <<'STUB'
#!/usr/bin/env bash
echo "cargo $*" >>"$CALLS"
case $1 in
  build)
    mkdir -p target/debug
    printf '#!/usr/bin/env bash\necho "contracts-gen $*" >>"$CALLS"\n' >target/debug/contracts-gen
    printf '#!/usr/bin/env bash\necho "workspace-check $*" >>"$CALLS"\nprintf "changed=aqua\\npackages=aqua cyfrd\\nsuites=\\n"\n[ -z "${FAKE_LATE:-}" ] || [ "$1" != affected ] || echo late >>crates/aqua/lib.rs\n' >target/debug/workspace-check
    chmod +x target/debug/* ;;
  "${FAKE_RED:-}") echo 'the red one'; exit 7 ;;
  "${FAKE_EDITS:-}") echo more >>crates/aqua/lib.rs ;;
  "${FAKE_HANGS:-}") echo "$$" >"$S_HANGS"; sleep 300 ;;
esac
STUB
chmod +x "$repo/scripts/heavy-check.sh" "$S/bin/cargo"
printf '%s\t' handoff format - 60 crates >"$repo/scripts/stages.tsv"
{
  echo 'cargo fmt'
  printf 'handoff\tlane\t-\t60\talways\t"$STAGE_TOOLS/workspace-check" lane --files-from "$STAGE_LOGDIR/paths"\n'
  printf 'handoff\tclippy\tcargo\t60\tcrates\tcargo clippy $STAGE_PACKAGES\n'
  printf 'handoff\ttests\tcargo\t60\tcrates\tcargo test $STAGE_CHANGED\n'
  printf 'handoff\tprism\tnode\t60\tprism-app\tfalse\n'
  printf 'save\ttests\tcargo\t60\tcrates\tcargo test $STAGE_CHANGED\n'
} >>"$repo/scripts/stages.tsv"
git -C "$repo" init -q -b main
git -C "$repo" add -A
git -C "$repo" -c user.name=test -c user.email=test@invalid commit -q -m toy

# stage WANT ARGS...: the toy's stage, which exits WANT.
stage() {
  local want=$1 got=0
  shift
  : >"$CALLS"
  rm -rf "$S/logs"
  PATH="$S/bin:$PATH" STAGE_BASE=HEAD "$repo/scripts/stage.sh" -l "$S/logs" "$@" >"$S/out" 2>"$S/err" || got=$?
  [ "$got" = "$want" ] || fail "exit $got, not $want: $(cat "$S/out" "$S/err")"
  [ "$(tail -n 1 "$S/out" | cut -d' ' -f2)" = "$want" ] || fail "the last line is not _EXIT: $(cat "$S/out")"
}
lines() { grep -v '^_' "$S/out" | sed 's/ [0-9]*s$//' | paste -sd '|'; }

begin 'a handoff builds its programs, runs what the change selects and says what it was of'
echo edit >>"$repo/crates/aqua/lib.rs"
stage 0 handoff
[ "$(lines)" = 'format: ok|lane: ok|clippy: ok|tests: ok|prism: skipped (the change needs no prism-app)' ] || fail "$(lines)"
grep -qx 'cargo build --quiet --locked -p contracts-gen -p workspace-check' "$CALLS" || fail "$(cat "$CALLS")"
grep -qx 'cargo clippy -p aqua -p cyfrd' "$CALLS" || fail "$(cat "$CALLS")"
grep -qx 'cargo test -p aqua' "$CALLS" || fail "$(cat "$CALLS")"
grep -qx "workspace-check affected --contracts-gen $repo/target/debug/contracts-gen --base $(git -C "$repo" rev-parse HEAD) --files-from $S/logs/paths" "$CALLS" &&
  grep -qx "workspace-check lane --files-from $S/logs/paths" "$CALLS" || fail "$(cat "$CALLS")"
[ "$(tr '\0' '|' <"$S/logs/paths")" = 'crates/aqua/lib.rs|' ] || fail "the change is $(tr '\0' '|' <"$S/logs/paths")"
[ "$(grep -c ticket "$CALLS")" = 2 ] || fail "not one ticket for the build and one for Cargo's rows: $(cat "$CALLS")"
grep -q "handoff passed, commit $(git -C "$repo" rev-parse HEAD), .* uncommitted," "$S/err" || fail "$(cat "$S/err")"
[ "$(cut -f1 "$S/logs/times.tsv" | sort | paste -sd ' ')" = 'clippy format lane tests tools' ] || fail "$(cat "$S/logs/times.tsv")"

begin 'its programs are built again only when a source of theirs is newer'
stage 0 handoff
if grep -q 'cargo build' "$CALLS"; then fail "built again: $(cat "$CALLS")"; fi
touch -d '+2 seconds' "$repo/contracts/gen"
stage 0 handoff
grep -q 'cargo build' "$CALLS" || fail 'not built again'

begin 'a red row fails the stage, says why, and stops no other'
FAKE_RED=clippy stage 1 handoff
[ "$(lines)" = 'format: ok|lane: ok|clippy: failed 7|tests: ok|prism: skipped (the change needs no prism-app)' ] || fail "$(lines)"
grep -q 'the red one' "$S/err" || fail "the row's output is not shown: $(cat "$S/err")"
grep -q 'handoff failed' "$S/err" || fail "$(cat "$S/err")"

begin 'a file that changes while a handoff runs fails it'
FAKE_EDITS=test stage 1 handoff
grep -q 'moved: the files changed while it ran' "$S/err" || fail "$(cat "$S/err")"

begin 'a file that changes while the change is read fails it too, and a row is told the tree'
FAKE_LATE=1 stage 1 handoff
grep -q 'moved: the files changed while it ran' "$S/err" || fail "$(cat "$S/err")"
printf 'handoff\ttold\t-\t60\talways\techo "told $STAGE_TREE" >>"$CALLS"\n' >>"$repo/scripts/stages.tsv"
stage 0 handoff
grep -q "handoff passed, .* tree $(sed -n 's/^told //p' "$CALLS")," "$S/err" || fail "told $(grep told "$CALLS"), and $(cat "$S/err")"

begin 'save runs its own rows for the changed crates alone'
stage 0 save
[ "$(lines)" = 'tests: ok' ] || fail "$(lines)"

# nightly WANT: the toy's night, on a PATH that has this machine's tools and no
# Cargo, for a person who has none either, with no word of a base.
mkdir "$S/unit" "$S/person"
for name in /usr/bin/* /bin/*; do
  case ${name##*/} in cargo* | rust* | contracts-gen | workspace-check) ;; *) ln -sf "$name" "$S/unit/" ;; esac
done
ln -sf "$(command -v bash)" "$S/unit/bash"
ln -sf "$(command -v git)" "$S/unit/git"
nightly() {
  local want=$1 got=0
  : >"$CALLS"
  rm -rf "$S/logs"
  env -u STAGE_BASE -u CARGO_HOME HOME="$S/person" PATH="$S/unit" "$repo/scripts/stage.sh" -l "$S/logs" nightly >"$S/out" 2>"$S/err" || got=$?
  [ "$got" = "$want" ] || fail "exit $got, not $want: $(cat "$S/out" "$S/err")"
}

begin 'a night runs every row of a clean checkout, one after another on tickets of their own, with no Cargo and no program of its own'
cp "$repo/scripts/stages.tsv" "$S/table"
git -C "$repo" stash -q
rm -rf "$repo/target"
[ -z "$(git -C "$repo" status --porcelain)" ] || fail "the toy is not clean: $(git -C "$repo" status --porcelain)"
if PATH=$S/unit command -v cargo; then fail 'there is a Cargo on the PATH'; fi
{
  printf 'nightly\tone\tnight\t60\talways\techo "one begins" >>"$CALLS"; sleep 0.3; echo "one ends" >>"$CALLS"\n'
  printf 'nightly\ttwo\tnight\t60\talways\techo "two, of ${STAGE_BASE-no base}" >>"$CALLS"; [ ! -e red ]\n'
  printf 'nightly\tthree\t-\t60\talways\techo "three, with $(command -v cargo || echo no Cargo)" >>"$CALLS"\n'
} >>"$repo/scripts/stages.tsv"
git -C "$repo" -c user.name=test -c user.email=test@invalid commit -q -a -m night
nightly 0
[ "$(lines)" = 'one: ok|two: ok|three: ok' ] || fail "$(lines)"
[ "$(paste -sd '|' "$CALLS")" = 'ticket|one begins|one ends|ticket|two, of no base|three, with no Cargo' ] || fail "$(cat "$CALLS")"
[ ! -e "$repo/target" ] || fail 'it built'
if grep -v '^_' "$S/out" | grep -vE '^[a-z0-9-]+: (ok|failed [0-9]+|not run [0-9]+) [0-9]+s$'; then fail 'a line the night cannot report'; fi
if grep -q receipt "$S/err"; then fail "a receipt of a night: $(cat "$S/err")"; fi

begin "a row of a night finds the person's own Cargo, after what is on the PATH"
mkdir -p "$S/person/.cargo/bin"
cp "$S/bin/cargo" "$S/person/.cargo/bin/cargo"
printf '#!/usr/bin/env bash\necho "the wrong git" >>"$CALLS"\nexit 1\n' >"$S/person/.cargo/bin/git"
chmod +x "$S/person/.cargo/bin/git"
nightly 0
[ "$(tail -n 1 "$CALLS")" = "three, with $S/person/.cargo/bin/cargo" ] || fail "$(cat "$CALLS")"
if grep -E 'wrong git|^cargo ' "$CALLS"; then fail 'the stage ran something of that folder'; fi
rm -r "$S/person/.cargo"

begin 'a red row of a night fails it and stops no other'
touch "$repo/red"
nightly 1
[ "$(lines)" = 'one: ok|two: failed 1|three: ok' ] || fail "$(lines)"
rm "$repo/red"
cp "$S/table" "$repo/scripts/stages.tsv"
git -C "$repo" -c user.name=test -c user.email=test@invalid commit -q -a -m 'no night'
git -C "$repo" stash pop -q

begin 'a stage that is stopped stops its rows'
rm -f "$S/hangs"
: >"$CALLS"
# An ignored INT cannot be trapped, and a background job's is: TERM is not.
PATH="$S/bin:$PATH" STAGE_BASE=HEAD FAKE_HANGS=clippy S_HANGS=$S/hangs \
  "$repo/scripts/stage.sh" -l "$S/logs" handoff >"$S/out" 2>"$S/err" &
stopped=$!
for _ in $(seq 100); do [ ! -s "$S/hangs" ] || break; sleep 0.1; done
[ -s "$S/hangs" ] || fail 'the row did not start'
kill -TERM "$stopped"
got=0
wait "$stopped" || got=$?
[ "$got" = 143 ] || fail "exit $got: $(cat "$S/out" "$S/err")"
if kill -0 "$(cat "$S/hangs")" 2>/dev/null; then fail 'the row still runs'; fi

begin 'usage, a held quarter, a missing base and a table that is not one are refused'
stage 64
stage 64 handoff --
stage 64 nightly -- README.md
git -C "$repo" checkout -q -- .
stage 1 save
grep -q 'nothing differs from' "$S/err" || fail "$(cat "$S/err")"
echo edit >>"$repo/crates/aqua/lib.rs"
HEAVY_CHECK_HELD=1 stage 64 handoff
got=0
PATH="$S/bin:$PATH" STAGE_BASE=no-such "$repo/scripts/stage.sh" -l "$S/logs" save >"$S/out" 2>&1 || got=$?
[ "$got" = 69 ] || fail "a missing base: $got"
cp "$repo/scripts/stages.tsv" "$S/table"
printf 'handoff\tformat\t-\t60\tcrates\ttrue\n' >>"$repo/scripts/stages.tsv"
stage 65 handoff
grep -q 'two rows named format' "$S/err" || fail "$(cat "$S/err")"
printf 'handoff\tx\t-\tsoon\tcrates\ttrue\n' >"$repo/scripts/stages.tsv"
stage 65 handoff
for when in 'crates,' ',crates' 'crates,,seed'; do
  printf 'handoff\tx\t-\t60\t%s\ttrue\n' "$when" >"$repo/scripts/stages.tsv"
  stage 65 handoff
  grep -q 'a word of when is empty' "$S/err" || fail "$when: $(cat "$S/err")"
done
echo '# nothing' >"$repo/scripts/stages.tsv"
stage 65 handoff
grep -q 'no row for handoff' "$S/err" || fail "$(cat "$S/err")"
printf 'nightly\tx\t-\t60\tcrates\ttrue\n' >"$repo/scripts/stages.tsv"
stage 65 nightly
grep -q "a night's row runs always" "$S/err" || fail "$(cat "$S/err")"

echo 'every case passed'

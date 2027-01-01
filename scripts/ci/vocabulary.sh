#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
#
# Refuse a retired name and a layout of a home that is not the one it has: scripts/ci/vocabulary.sh
#
# fast-product.yml runs this script, and so does the handoff stage's
# vocabulary row (scripts/stages.tsv): its patterns are defined here only.
#
# The tenancy unit is the athanor and a conversation is a thread. Code,
# configuration and the operator-facing docs spell none of the retired
# names below: the org/project tenancy vocabulary and conversation and
# topic subscription with the prism: PubSub prefix, in every form (the
# scheme of the app's links ends in that word, after a dot); the
# athanor's retired second name and the WASM engine's, as words; and
# apps, images, environment variables and paths that are gone: Porta and the separate Prism endpoint, spawn
# and its spawner, the standalone Opus app and its worker image, the
# keeper's retired home and the worker settings; and the sign-in label
# a person's session carried before it was `:session`, as the atom and
# as the words (cosign's keyless OIDC issuer is another thing, and
# neither pattern reads it); and the words that asked a person to
# create an account, since what a person gets is their @name. Other
# retired module and function names are not listed: a call to one fails
# to compile.
# Each name is matched as a word or inside an identifier, never inside
# an English word that merely contains its letters; the free words
# "org" and "project" are not gated (OCI annotations, Go module paths
# and "project directory" prose are legitimate). macOS git
# grep -E ignores \b, so there the patterns run as PCRE, which reads them
# the same way.
#
# It reads the tracked tree from the root, whatever directory it is run
# from. Exit 0 when clean, 1 naming each finding as a ::error:: line on
# stdout, 64 when given any argument.
set -euo pipefail

[ "$#" -eq 0 ] || { echo "usage: $0" >&2; exit 64; }
cd "$(git rev-parse --show-toplevel)"
regex=-E
if [ "$(uname -s)" = Darwin ]; then regex=-P; fi

paths='apps wit scripts tests .github Caddyfile docker-compose.yml Dockerfile Dockerfile.dockerignore Dockerfile.locus
  .env.example .env.locus.example .gitignore .dockerignore README.md CONTRIBUTING.md architecture
  Cargo.lock Cargo.toml clippy.toml deny.toml rust-toolchain.toml web/account web/prism seed/aqua seed/entries/local/s
  contracts/admission.json contracts/authority.json contracts/catalog contracts/gen contracts/generated contracts/schema contracts/vectors
  crates/aqua crates/aqua-core crates/aqua-memory crates/arca crates/bridges crates/build crates/canvas crates/compendium
  crates/opus crates/prima crates/sanctum crates/teller crates/workspace-check'
# Antigravity's own command that removes a session is held in one file of
# its driver's, which its stand-in answers, and Claude Code's stand-in says
# what Claude Code says of a session it does not hold: the programs' words,
# not CYFR's.
# Codex's own words for its questions, as its approval screen words each
# request and choice, are held in one file of its driver's and shown to the
# person exactly as Codex has them; nothing of CYFR's wording is in it.
# This script spells every pattern it refuses.
excl=':(exclude)**/node_modules/** :(exclude)**/package-lock.json :(exclude)**/priv/static/** :(exclude)tests/locus-backends-image/fake-claude.mjs :(exclude)tests/locus-backends-image/fake-acp.mjs :(exclude)apps/locus/keeper/cmd/cyfr-acp/antigravity_words.go :(exclude)apps/locus/keeper/cmd/cyfr-codex/codex_words.go :(exclude)scripts/ci/vocabulary.sh'
fail=0
# A path the list names that is gone, or a pattern git grep cannot
# read (exit 2 or more), fails: either would end that part of the
# scan silently.
for f in $paths; do
  [ -e "$f" ] || { echo "::error::the scanned path $f does not exist"; fail=1; }
done
for p in \
  '\borg_id\b' \
  '\bproject_id\b' \
  '\bnormalize_(org|project|athanor)_id\b' \
  '\bscope_type\b' \
  '\bno_org\b' \
  '\buser_active_in_org\?' \
  'Arca\.Schemas\.(Org|Project)\b' \
  'Sanctum\.Tenancy\.(Orgs|Projects|Memberships)\b' \
  'Compendium\.ProjectSeeder\b' \
  ':org([^a-z_]|$)' \
  ':project([^a-z_]|$)' \
  'CYFR_PRISM_' \
  '(^|[^1]|(^|[^.])1|(^|[^0])\.1|(^|[^.])0\.1|(^|[^0])\.0\.1|(^|[^.])0\.0\.1|(^|[^7])\.0\.0\.1|(^|[^2])7\.0\.0\.1|(^|[^1])27\.0\.0\.1|[A-Za-z0-9_.:-]127\.0\.0\.1):4001\b|4001:4001' \
  'CYFR_PORTA_' \
  'cyfr-porta' \
  'apps/porta/' \
  '[Cc]onversation|CONVERSATION' \
  'topic_subscription|TopicSubscription' \
  'Cyfr\.Topics\b' \
  '(^|[^.])prism:[a-z_]' \
  '[Cc]rucible|CRUCIBLE' \
  'apps/spawn/' \
  'cyfr-spawn' \
  'spawn_protocol\.json' \
  'CYFR_SPAWN_CHANNEL' \
  'cyfr-worker/v1' \
  'cyfr\.worker\.key' \
  '(^|[^A-Za-z])([Ss]pawners?([^a-z]|$)|SPAWNERS?([^A-Z]|$))|[a-z]Spawner' \
  'apps/opus\b' \
  '"apps", *"(opus|keeper)"' \
  'apps/\{([^},]*,)*(opus|keeper)[,}]' \
  'Dockerfile\.opus' \
  '\.env\.opus' \
  'cyfr-opus([^-A-Za-z0-9_]|$)' \
  '(^|[^A-Z0-9_])OPUS_' \
  '\bOPUS\b' \
  'CYFR_OPUS_(KEY|WORKERS|WATCH_)' \
  'wrk_opus' \
  'cyfr\.opus\.key' \
  'http:\\?/\\?/opus:' \
  '/app/bin/opus\b' \
  '/run/opus\b' \
  '/var/lib/opus\b' \
  '\bopus-runner' \
  'cyfr-opus-(canary|memory|namespace|runners|unbounded)\b' \
  '\bintegration/opus\b' \
  '"integration", *"opus"' \
  '\.\./opus/(lib|test)\b' \
  '\bworker-image\b' \
  'compose\.worker\.yml' \
  'opus-independence' \
  'LOCUS_BUILDS_LOG_' \
  'cyfr-keeper' \
  'apps/keeper\b' \
  'github\.com/cyfr/keeper\b' \
  'CYFR_WORKER_KEY' \
  'CYFR_WORKERS\b' \
  'CYFR_EXECUTION_EVENTS_' \
  'CYFR_MAX_CONCURRENT_EXECUTIONS' \
  'CYFR_WORKER_WATCH_' \
  '(^|[^A-Za-z])([Ee]states?([^a-z]|$)|ESTATES?([^A-Z]|$))|[a-z]Estate' \
  ':"oidc"|:oidc([^A-Za-z0-9_?!]|$)' \
  '\b[Oo][Ii][Dd][Cc] [Ss][Ee][Ss][Ss][Ii][Oo][Nn][Ss]?\b' \
  '\b[Cc]reat(e|ing) (an|your) account\b' \
  ; do
  status=0
  hits="$(git grep -In "$regex" "$p" -- $paths $excl)" || status=$?
  if [ "$status" -gt 1 ]; then
    echo "::error::fossil pattern $p could not be searched (git grep exited $status)"
    fail=1
  elif [ -n "$hits" ]; then
    echo "::error::fossil pattern $p"
    echo "$hits"
    fail=1
  fi
done
# A card is CYFR's own question to its person and nothing else. What a
# person's Aqua puts into a thread is a tile, and what stands on a canvas is
# an item, whose plain frame is a box. The names under which each of these was
# a card, and a card an approval, are spelled nowhere but in the migrations
# that made the tables. What a person reads is held to it below.
for p in \
  'ThreadCard|THREAD_CARD|[Tt]hread[ _-]cards?\b' \
  '\bput_cards\b|\bPUT_CARDS\b|\bPutCards?\b' \
  '\bcard_(kind|key)\b' \
  '\btcd_[0-9a-f]' \
  '\bcard[.](act|list|open_link)\b|\bCard(Act|List|OpenLink)(Args|Answer)?\b' \
  '\bcards_stream\b|\bCardsChanges\b' \
  '\bcards[.]changes\b' \
  '\bturn_approval\b|\bTurnApproval\b' \
  '\b([Aa]pproval|[Ss]ystem) cards?\b' \
  ; do
  status=0
  # What a test makes an older home of has each by its older name. A
  # tincture's manifest names the stream by one: its versions never change, and
  # CYFR runs none.
  case $p in
    '\bput_cards'* | '\bcard_('* | '\bcard[.]'*) older=':(exclude)crates/aqua/src/testkit.rs' ;;
    '\bcards[.]'*) older=':(exclude)crates/compendium/src/manifest.rs' ;;
    *) older='' ;;
  esac
  hits="$(git grep -In "$regex" "$p" -- $paths $excl ':(exclude)crates/*/migrations/*' $older)" || status=$?
  if [ "$status" -gt 1 ]; then
    echo "::error::the word $p could not be searched for (git grep exited $status)"
    fail=1
  elif [ -n "$hits" ]; then
    echo "::error::a card is CYFR's own question; an Aqua puts tiles, and a canvas holds items: $p"
    echo "$hits"
    fail=1
  fi
done
# What somebody else wrote is said among our own words by one function, which
# leaves nothing in it that reads as a mark: a value between marks typed by hand
# ends them, and goes on as if CYFR said it, to a person and to a model. So no
# code has a mark beside a value, in a template or where two texts are joined,
# but the lines below, each whole:
# - The function itself, for the pages and for everything in Rust.
# - A pattern of tools on a card, which is spelled exactly as it is signed for.
# An element of a page's HTML is filled as text and stands by itself, and is not
# read here.
by_hand="$(cat <<'EOF'
web/prism/shared/src/names.ts	return `“${said.replace(MARKS, (run) => (APOSTROPHE.test(run) ? run : "'"))}”`;
crates/prima/src/words.rs	Some(format!("“{text}”"))
crates/opus/src/core/tools.rs	format!("“{}”", spelled(pattern))
EOF
)"
marks_hits=''
for p in \
  '[“‘]\$?\{|\}”' \
  '[“‘]%[a-z]|%[a-z]”' \
  '[“‘]["'"'"'`]|["'"'"'`]”' \
  ; do
  status=0
  # A mark alone in Rust, '“', is one that is looked for.
  hits="$(LC_ALL=C.UTF-8 git grep -In "$regex" "$p" -- 'web/prism/*.ts' 'web/prism/*.js' 'web/prism/*.mjs' 'web/account/*.js' 'web/account/*.mjs' 'crates/*.rs' 'apps/*.rs' 'apps/*.go' \
    ':(exclude)**/test/**' ':(exclude)**/tests/**' ':(exclude)**/tests.rs' ':(exclude)**/*_test.go' ':(exclude)web/account/dist/**' |
    LC_ALL=C.UTF-8 grep -vE "'[“”]'")" || status=$?
  if [ "$status" -gt 1 ]; then
    echo "::error::marks typed by hand, $p, could not be searched for (git grep exited $status)"
    fail=1
  fi
  marks_hits+="$hits"$'\n'
done
if ! stray="$(printf '%s' "$marks_hits" | STAYS="$by_hand" awk '
  BEGIN { n = split(ENVIRON["STAYS"], a, "\n"); for (i = 1; i <= n; i++) stays[a[i]] = 1 }
  $0 == "" { next }
  { path = $0; sub(/:[0-9]+:.*/, "", path); text = $0; sub(/^[^:]*:[0-9]+:/, "", text); sub(/^[ \t]+/, "", text); key = path "\t" text
    if (key in stays) left[key] = 1; else if (!($0 in told)) { told[$0] = 1; print } }
  END { for (key in stays) if (!(key in left)) print "no such line any more, take it out of by_hand: " key }')"; then
  echo "::error::the marks typed by hand could not be judged"; fail=1
fi
if [ -n "$stray" ]; then
  echo "::error::marks typed by hand around a value; quoted() puts it between them (web/prism/shared/src/names.ts, crates/prima/src/words.rs)"
  echo "$stray"
  fail=1
fi
# Folders and files that are gone, spelled as one path or in parts, as a
# program joins them. They are refused in every tracked file but the seed's
# shipped entries, which never change once a release has them, and this script.
for p in \
  '\bapps/(cyfr|prima|arca|sanctum|enterprise)\b' \
  '\b(scripts|deploy)/v2\b' \
  '\bseed/aqua[-]v2\b' \
  'Dockerfile\.cyfrd' \
  '\bmix\.(exs|lock)\b' \
  '\bcyfr[_]v2\b' \
  '\bRELEASE_BOOT[_]STACK\b' \
  'tests/fixtures/[a-z0-9_-]+\.json' \
  '"apps", *"(cyfr|prima|arca|sanctum|enterprise)"' \
  '"(scripts|deploy)", *"v2"' \
  '"tests", *"fixtures", *"[a-z0-9_-]+\.json"' \
  ; do
  status=0
  hits="$(git grep -In "$regex" "$p" -- ':(exclude)seed/entries/**' ':(exclude)scripts/ci/vocabulary.sh')" || status=$?
  if [ "$status" -gt 1 ]; then
    echo "::error::the path $p could not be searched for (git grep exited $status)"
    fail=1
  elif [ -n "$hits" ]; then
    echo "::error::a path that is gone, $p"
    echo "$hits"
    fail=1
  fi
done
# CYFR's unit is the reagent or the tincture, an entry of the
# Compendium. The words it was called before, catalyst and formula, are
# spelled nowhere, as words or inside an identifier; component is refused
# in the identifiers CYFR named the unit by: the modules, functions,
# fields, reasons and entry-id prefix renamed to entry and reagent, in
# snake and camel case (an exported Go name's capital among them), alone
# or inside a longer identifier; a form ends where no lowercase letter or
# digit follows it, so wit-component's own embed_component_metadata is
# not read as component_meta. The
# free word component is not gated: it is the WebAssembly Component
# Model's word for the binary a reagent is built as, and ordinary English
# (a path component).
# The exceptions are exact lines, each a third party's word or a check
# that spells the retired words to refuse them; one that no longer
# matches a line fails, so the list stays exact:
# - Homebrew's formula: the release graph's Homebrew case
#   (ci-release-graph.py).
unit_stays='tests/ci-release-graph.py	("a Homebrew formula", lambda c: c.update(brews=[{"name": "cyfr"}])),'
unit_hits=''
for p in \
  '[Cc]atalyst|CATALYST' \
  '[Ff]ormula($|[^t])|FORMULA' \
  'Component(Ref|Path|Features|Row|Source|Namespace|Id|Storage|Helpers|DetailLive)|ComponentsLive|(Compendium|Schemas|Providers)\.Component|(Consent|Bus)\.Components' \
  '(get|get_latest|put|insert|delete|list|inspect|resolve|create|seed|tenant|lock|fetch|yank|deprecate|register_test)_components?($|[^a-z0-9])' \
  '([Gg]et|[Gg]etLatest|[Pp]ut|[Ii]nsert|[Dd]elete|[Ll]ist|[Ii]nspect|[Rr]esolve|[Cc]reate|[Ss]eed|[Tt]enant|[Ll]ock|[Ff]etch|[Yy]ank|[Dd]eprecate|[Rr]egisterTest)Components?($|[^a-z0-9])' \
  '(component_(refs?|digest|attrs|id|meta|members|path|storage|features|row|source|namespace|facts|graph|invalid|unreadable|validator_unavailable|not_found)|(undeclared|by)_component)($|[^a-z0-9])' \
  '([Cc]omponent(Refs?|Digest|Attrs|Id|Meta|Members|Path|Storage|Features|Row|Source|Namespace|Facts|Graph|Invalid|Unreadable|ValidatorUnavailable|NotFound)|([Uu]ndeclared|[Bb]y)Component)($|[^a-z0-9])' \
  '"comp_' \
  ; do
  status=0
  hits="$(git grep -In "$regex" "$p" -- $paths $excl)" || status=$?
  if [ "$status" -gt 1 ]; then
    echo "::error::unit word pattern $p could not be searched (git grep exited $status)"
    fail=1
    continue
  fi
  unit_hits="$unit_hits$hits
"
  # A hit is path:line:text; it stays when its path and its text, leading
  # blanks taken off, are one of unit_stays' lines.
  hits="$(printf '%s\n' "$hits" | STAYS="$unit_stays" awk '
    BEGIN { n = split(ENVIRON["STAYS"], a, "\n"); for (i = 1; i <= n; i++) stays[a[i]] = 1 }
    $0 == "" { next }
    { path = $0; sub(/:[0-9]+:.*/, "", path); text = $0; sub(/^[^:]*:[0-9]+:/, "", text); sub(/^[ \t]+/, "", text)
      if (!((path "\t" text) in stays)) print }')"
  if [ -n "$hits" ]; then
    echo "::error::CYFR's unit is a reagent or a tincture, an entry; retired word $p"
    echo "$hits"
    fail=1
  fi
done
missing="$(printf '%s\n' "$unit_hits" | STAYS="$unit_stays" awk '
  BEGIN { n = split(ENVIRON["STAYS"], a, "\n"); for (i = 1; i <= n; i++) left[a[i]] = 1 }
  $0 != "" { path = $0; sub(/:[0-9]+:.*/, "", path); text = $0; sub(/^[^:]*:[0-9]+:/, "", text); sub(/^[ \t]+/, "", text); delete left[path "\t" text] }
  END { for (line in left) print line }')"
if [ -n "$missing" ]; then
  echo "::error::an exception for CYFR's unit words matches no line; take it out of unit_stays:"
  echo "$missing"
  fail=1
fi
# The CYFR app has one name to every system, a domain read backwards, and its
# package says it (apps/prism/shell/tauri.conf.json). Whatever else looks like
# one is another spelling of it, in any tracked file, with its dots escaped too,
# but for what Docker's labels are called, which are of a home and its images. In
# the app's own tree it is written in that one place, and read from there,
# whatever stands between its parts.
conf=apps/prism/shell/tauri.conf.json
app="$(sed -n 's/^  "identifier": "\([a-z0-9.]*\)",$/\1/p' "$conf")"
[ -n "$app" ] || { echo "::error::$conf does not say what the app is called"; fail=1; app=none; }
status=0
hits="$(git grep -IinoE '(run|works)\\*[._-]cyfr\\*[._-][a-z0-9_-]+(\\*\.[a-z0-9_-]+)*' -- . ':(exclude)scripts/ci/vocabulary.sh')" || status=$?
if [ "$status" -ne 0 ]; then
  echo "::error::the app's name could not be searched for (git grep exited $status)"; fail=1
fi
hits="$hits
$(git ls-files | grep -iE '(run|works)[._-]cyfr[._-]' || true)"
hits="$(printf '%s\n' "$hits" | APP="$app" awk '
  { name = tolower($0); sub(/^.*:/, "", name); gsub(/\\/, "", name) }
  $0 == "" || name == ENVIRON["APP"] || index(name, ENVIRON["APP"] ".") == 1 { next }
  name ~ /^run\.cyfr\.(folder|home|smoke|started-with)$/ || name == "works.cyfr.image-inputs" { next }
  { print }')"
if [ -n "$hits" ]; then
  echo "::error::the app is called $app ($conf), and by no other name"
  echo "$hits"
  fail=1
fi
if hits="$(git grep -IinE '(^|[^a-z0-9])(run|works)\\*[./_-]cyfr\\*[./_-][a-z]' -- apps/prism ":(exclude)$conf")"; then
  echo "::error::the app's name is read from $conf, and not written again beside it"
  echo "$hits"
  fail=1
fi
# The assistant is written Aqua wherever it is written, in every tracked
# file.
status=0
hits="$(git grep -In 'AQUA' -- . ':(exclude)scripts/ci/vocabulary.sh')" || status=$?
if [ "$status" -gt 1 ]; then
  echo "::error::the assistant's spelling could not be searched (git grep exited $status)"; fail=1
elif [ -n "$hits" ]; then
  echo "::error::the assistant is written Aqua, not AQUA"
  echo "$hits"
  fail=1
fi
# Whose a row is, is said by each table that has a tenant's: a column
# athanor_id is NOT NULL, and has no default, so that a row whose athanor was
# forgotten fails and is nobody else's. The one table of the athanors
# themselves has it as its key.
if migrations="$(git ls-files 'crates/*/migrations/*.sql' 'crates/arca/src/schema/*.sql')" && [ -n "$migrations" ]; then
  # shellcheck disable=SC2086 # one word each
  loose="$(grep -HnE '^[[:space:]]*athanor_id[[:space:]]+[A-Z]' $migrations |
    grep -vE 'athanor_id[[:space:]]+TEXT[[:space:]]+(NOT NULL|PRIMARY KEY)' || true)"
  # shellcheck disable=SC2086
  loose+="$(grep -HnE '^[[:space:]]*athanor_id[[:space:]].*DEFAULT' $migrations || true)"
  if [ -n "$loose" ]; then
    echo "::error::a column athanor_id is NOT NULL and has no default"
    echo "$loose"
    fail=1
  fi
else
  echo "::error::there is no migration to read"; fail=1
fi
# Runtime storage stays under data/, which the repository ignores.
if ! grep -q '^/data/$' .gitignore; then
  echo "::error::.gitignore must ignore /data/"; fail=1
fi
# The template the first run (`cyfr up`) writes ignores it too. Anchored as the
# .gitignore check above is: an unanchored '/data/' also matches the
# config template's `./data/cyfr.db` and a code comment, and would
# pass with the ignore entry itself deleted.
if ! grep -q '^/data/$' apps/codex/cmd/lifecycle.go; then
  echo "::error::lifecycle.go .gitignore template must ignore /data/"; fail=1
fi
# Tracked seed media holds its roots alone: entries/ and aqua/. The list is
# read whole before it is judged, so that neither a git that fails nor a pipe
# that closes early reads as nothing found.
if seeds="$(git ls-files 'seed/*')"; then
  strays=''
  while IFS= read -r path; do
    case $path in
      seed/entries/* | seed/aqua/*) ;;
      *) strays+="$path"$'\n' ;;
    esac
  done <<< "$seeds"
  if [ -n "$strays" ]; then
    echo "::error::seed/ carries only its roots, entries/ and aqua/"
    printf '%s' "$strays"
    fail=1
  fi
else
  echo "::error::the tracked files of seed/ could not be listed"; fail=1
fi
# The stack, the image and the command line each spell where a home's folders
# and its seed are, as `cyfrd` and the teller have them. Witness each, so that
# one that moves cannot silently leave the others behind; workspace-check holds
# what each of the two programs may reach.
# A comment that mentions the spelling is not the spelling: whole-
# line comments are stripped first, so deleting the code a guard
# names fails even when a comment above it still names the string.
# No pipe: `grep -q` exits at the first match, and the strip
# upstream of it would then die of SIGPIPE, which `pipefail`
# reports as a failed pipeline although the string was found.
assert_spelling() {
  stripped="$(grep -vE '^[[:space:]]*(#|//)' "$1" || true)"
  case "$stripped" in
    *"$2"*) : ;;
    *) echo "::error::$1 does not spell '$2' — a home's layout is not where the others have it"; fail=1 ;;
  esac
}
assert_spelling docker-compose.yml './data/home:/srv/cyfr/home'
assert_spelling docker-compose.yml './data/teller:/srv/cyfr/teller'
assert_spelling Dockerfile 'COPY seed/entries/ /usr/share/cyfr/seed/entries/'
assert_spelling Dockerfile 'COPY seed/aqua/ /usr/share/cyfr/seed/aqua/'
assert_spelling apps/codex/cmd/stack.go 'filepath.Join("data", "home", "home.db")'
# The prose surfaces (README.md, the reagents' guide and the access
# vector's words and refusal templates, which `cyfr`
# prints) name the installation CYFR and the assistant Aqua, and
# carry none of the concept words home, hub, cell, door or glass
# where a person reads them: an always-on CYFR, a server, a sign-in
# method and a device or browser say so. "node"
# and "member" are not gated: each is also
# ordinary English and technical vocabulary (Node.js, a tree's or a
# graph's nodes, Tailscale's nodes, a person who is a
# member), so their installation senses (a CYFR, a machine or a
# server) are the reviewer's to check. In Markdown
# and in the vector a `code span`
# (delimited by a run of backticks, closed by a run of the same
# length) is not prose: an identifier, event name, wire field or
# command is spelled as the code spells it (`door.*`, a program's
# `home`), so the check skips code spans. A refusal template is read
# with its `{slot}` placeholders taken out, since a slot is a payload
# key. The other exceptions, exact, all of the word home:
# - "Add to Home Screen": the phone's own wording for installing Prism.
# - $HOME and ${HOME}: the environment variable.
# - "home directory": the operating system's, a person's files.
# "Homebrew", UserHomeDir and home_dir are not the
# words: the letters around each make it another word.
python3 -I - <<'PY' || fail=1
import json, re, subprocess, sys
def word(spelled):
    return re.compile(r"(?<![A-Za-z0-9_])(?:" + spelled + r")(?![A-Za-z0-9_])", re.I)
code = re.compile(r"(?<!`)(`+)(?!`).*?(?<!`)\1(?!`)")
words = {
    "home": (word(r"homes?|home's"),
             re.compile(r"Add to Home Screen|\$\{?HOME\b\}?|\b[Hh]ome director(?:y|ies)\b")),
    "hub": (word(r"hubs?|hub's"), None),
    "cell": (word(r"cells?|cell's"), None),
    "door": (word(r"doors?|door's"), None),
    "glass": (word(r"glass(?:es)?|glass's"), None),
}
def found(where, text):
    bad = False
    for line in text.split("\n"):
        prose = code.sub("", line)
        for name, (pattern, stays) in words.items():
            if pattern.search(stays.sub("", prose) if stays else prose):
                print(f"::error::{where} says {name}: {line.strip()}")
                bad = True
    return bad
files = ["README.md", "seed/entries/local/s/cyfr/1.2.7/skills/builder/references/reagent-guide.md"]
bad = False
for path in files:
    data = open(path, "rb").read()
    if b"\0" in data:
        continue
    for n, line in enumerate(data.decode().split("\n"), 1):
        bad |= found(f"{path}:{n}", line)
vector = json.load(open("contracts/vectors/access.json"))
for words_row in vector["words"]:
    for sentence in words_row["sentences"]:
        bad |= found("contracts/vectors/access.json words", sentence)
for refusal in vector["refusals"]:
    for variant in refusal["variants"]:
        template = re.sub(r"\{[a-z_]+\}", "", variant["template"])
        bad |= found(f"contracts/vectors/access.json refusals {refusal['code']}", template)
# On a person's screen, and in what their Aqua reads, a card is CYFR's own
# question alone, and what they allow is not called an approval or their leave.
# - What draws or tells of tiles and items spells the word nowhere, a graphics
#   card, and a card of the home's or the kernel's, apart.
# - The application says it in the literals below, each whole as its file has
#   it, in that file and once. Each is of that question. One that is said no
#   more fails, so the list stays exact.
card = word(r"cards?|card's")
allowed = word(r"approvals?|(?:your|their|for) leave")
others = re.compile(r"graphics cards?(?:'s)?|card'?s? of the (?:home|kernel)'s|(?:kernel|home)'s own cards", re.I)
none = ["web/prism/app/src/tiles.ts", "web/prism/app/src/thread.ts", "web/prism/app/src/thread-view.ts", "web/prism/app/src/canvas",
        "contracts/catalog/tile.yaml", "contracts/catalog/tiles.yaml", "crates/aqua-core/src/tiles.rs", "crates/aqua-core/src/parse.rs",
        "crates/aqua/src/tiles.rs", "crates/aqua/src/canvas.rs", "crates/canvas/src/scene/kinds.rs",
        "seed/entries/local/s/cyfr/1.2.7/skills/planner", "seed/entries/local/s/cyfr/1.2.7/skills/canvas"]
said = {
    ("web/prism/app/src/entries.ts", r'''`Version ${version} goes to ${registry} as ${digest}${to_sign ? ", with the signature you pasted, which is checked before anything is sent" : ", unsigned"}. That is the release’s digest. ${words("entry.publish").sentence} Your CYFR asks you to sign for it on a card that says the same. ${PUBLIC[named.charAt(0)]}${to_sign ? "" : " To publish it signed, give your namespace a signing key first, in Settings → Registries."}`'''),
    ("web/prism/app/src/bridge.ts", r'''"cards"'''),
    ("web/prism/app/src/kernel.ts", r'''"cards"'''),
    ("web/prism/app/src/workspace.ts", r'''"1 card waiting"'''),
    ("web/prism/app/src/workspace.ts", r'''`${cardsWait} cards waiting`'''),
    ("web/prism/app/src/unanswered.ts", r'''"It needed your answer to a card and didn’t get one. Ask again, and answer the card."'''),
    ("web/prism/app/src/workspace.ts", r'''"A card from your CYFR is open."'''),
    ("web/prism/app/src/settings/chats.ts", r'''"can allow a card once"'''),
    ("web/prism/app/src/workspace.ts", r'''` ${waiting} cards waiting.`'''),
}
def tracked(*paths):
    listed = subprocess.run(["git", "ls-files", "-z", "--", *paths], check=True, capture_output=True, text=True).stdout
    return [path for path in listed.split("\0") if path]
for path in none:
    if not tracked(path):
        print(f"::error::{path}, which says nothing of a card, is not there")
        bad = True
for path in tracked(*none):
    for n, line in enumerate(open(path, encoding="utf-8"), 1):
        if card.search(others.sub("", line)):
            print(f"::error::{path}:{n} calls something else than CYFR's own question a card: {line.strip()}")
            bad = True
# Every literal of a program, with the line it begins on: a template whole,
# and each one within what is put into it as well. A comment is none, nor is a
# regular expression, which in TypeScript stands where a value begins.
def literals(text, quotes):
    found = []
    typed = "`" in quotes
    begins_value = re.compile(r"(?:^|[(,=:\[!&|?{};+*%<>~-]|\b(?:return|typeof|case|in|of))\s*\Z")
    def program(at, within):
        deep = 0
        while at < len(text):
            if text.startswith("//", at):
                at = text.index("\n", at)
            elif text.startswith("/*", at):
                at = text.index("*/", at + 2) + 2
            elif text[at] in quotes:
                at = literal(at)
            elif typed and text[at] == "/" and begins_value.search(text[max(0, at - 40):at]):
                at, held = at + 1, False
                while held or text[at] != "/":
                    held = {"[": True, "]": False}.get(text[at], held)
                    at += 2 if text[at] == "\\" else 1
                at += 1
            elif within and text[at] == "}" and deep == 0:
                return at + 1
            else:
                deep += {"{": 1, "}": -1}.get(text[at], 0)
                at += 1
        return at
    def literal(begins):
        at, quote = begins + 1, text[begins]
        while text[at] != quote:
            if typed and quote != "`" and text[at] == "\n":
                raise ValueError(f"a quote on line {text.count(chr(10), 0, begins) + 1} does not close")
            if quote == "`" and text.startswith("${", at):
                at = program(at + 2, True)
            else:
                at += 2 if text[at] == "\\" else 1
        found.append((text.count("\n", 0, begins) + 1, text[begins:at + 1]))
        return at + 1
    program(0, False)
    return found
times = dict.fromkeys(said, 0)
for path in tracked("web/prism/app/src", "web/prism/kernel/src", "crates/emissary/src/chat/unanswered.rs"):
    if "/gen/" in path or not path.endswith((".ts", ".rs")):
        continue
    try:
        spoken = literals(open(path, encoding="utf-8").read(), "\"'`" if path.endswith(".ts") else '"')
    except (ValueError, IndexError) as why:
        print(f"::error::{path} could not be read for what it says: {why}")
        bad = True
        continue
    for n, literal in spoken:
        if allowed.search(literal):
            print(f"::error::{path}:{n} says approval or leave, where a card or what was allowed is meant: {literal}")
            bad = True
        if "/app/" not in path or not card.search(others.sub("", literal)):
            continue
        if (path, literal) in times:
            times[path, literal] += 1
        else:
            print(f"::error::{path}:{n} says card in words that are not among those of CYFR's own question: {literal}")
            bad = True
for (path, literal), count in times.items():
    if count != 1:
        print(f"::error::{path} says this {count} times and not once, as the list of what says card has it: {literal}")
        bad = True
for path in files + ["seed/aqua/aqua.md", "seed/aqua/rules.md"]:
    for n, line in enumerate(open(path, encoding="utf-8"), 1):
        if allowed.search(code.sub("", line)):
            print(f"::error::{path}:{n} says approval or leave, where a card or what was allowed is meant: {line.strip()}")
            bad = True
sys.exit(1 if bad else 0)
PY
exit $fail

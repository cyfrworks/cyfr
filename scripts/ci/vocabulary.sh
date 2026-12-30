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
# topic subscription with the prism: PubSub prefix, in every form; the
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
# The passphrase word list is BIP-0039's English list, third-party
# data pinned by its SHA-256 (internal/holder), not CYFR's words.
# Antigravity's own command that removes a session is held in one file of
# its driver's, which its stand-in answers, and Claude Code's stand-in says
# what Claude Code says of a session it does not hold: the programs' words,
# not CYFR's.
# Codex's own words for its questions, as its approval screen words each
# request and choice, are held in one file of its driver's and shown to the
# person exactly as Codex has them; nothing of CYFR's wording is in it.
# This script spells every pattern it refuses.
excl=':(exclude)**/node_modules/** :(exclude)**/package-lock.json :(exclude)**/priv/static/** :(exclude)apps/codex/internal/holder/bip39_english.txt :(exclude)tests/locus-backends-image/fake-claude.mjs :(exclude)tests/locus-backends-image/fake-acp.mjs :(exclude)apps/locus/keeper/cmd/cyfr-acp/antigravity_words.go :(exclude)apps/locus/keeper/cmd/cyfr-codex/codex_words.go :(exclude)scripts/ci/vocabulary.sh'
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
  'prism:[a-z_]' \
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
# - Homebrew's formula: the cask flag's reason (program.go), brew's own
#   JSON member formulae (machine_test.go) and the release graph's
#   Homebrew case (ci-release-graph.py).
unit_stays='apps/codex/cmd/program.go	// --cask avoids the same-name formula->cask ambiguity.
apps/codex/cmd/machine_test.go	fmt.Printf("{\"formulae\":[],\"casks\":[{\"token\":\"cyfr\",\"version\":%q,\"sha256\":%q}]}\n", strings.TrimSpace(string(to)), strings.TrimSpace(string(sum)))
tests/ci-release-graph.py	("a Homebrew formula", lambda c: c.update(brews=[{"name": "cyfr"}])),'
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
# The prose surfaces (README.md, the reagents' guide, the CYFR app's chooser
# and the access vector's words and refusal templates, which `cyfr`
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
# `home`), so the check skips code spans. In the chooser's files a
# backtick delimits a JavaScript template literal, whose text a
# person reads, so they are scanned with only ${...} placeholders
# taken out; a refusal template is likewise read with its `{slot}`
# placeholders taken out, since a slot is a payload key. The other
# exceptions, exact, all of the word home:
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
placeholder = re.compile(r"\$\{[^}]*\}")
words = {
    "home": (word(r"homes?|home's"),
             re.compile(r"Add to Home Screen|\$\{?HOME\b\}?|\b[Hh]ome director(?:y|ies)\b")),
    "hub": (word(r"hubs?|hub's"), None),
    "cell": (word(r"cells?|cell's"), None),
    "door": (word(r"doors?|door's"), None),
    "glass": (word(r"glass(?:es)?|glass's"), None),
}
def found(where, text, markdown=True):
    bad = False
    for line in text.split("\n"):
        prose = code.sub("", line) if markdown else placeholder.sub("", line)
        for name, (pattern, stays) in words.items():
            if pattern.search(stays.sub("", prose) if stays else prose):
                print(f"::error::{where} says {name}: {line.strip()}")
                bad = True
    return bad
files = ["README.md", "seed/entries/local/s/cyfr/1.1.0/skills/builder/references/reagent-guide.md"]
files += subprocess.run(["git", "ls-files", "apps/codex/internal/desktop/assets"],
                        capture_output=True, text=True, check=True).stdout.split()
bad = False
for path in files:
    data = open(path, "rb").read()
    if b"\0" in data:
        continue
    for n, line in enumerate(data.decode().split("\n"), 1):
        bad |= found(f"{path}:{n}", line, markdown=path.endswith(".md"))
vector = json.load(open("contracts/vectors/access.json"))
for words_row in vector["words"]:
    for sentence in words_row["sentences"]:
        bad |= found("contracts/vectors/access.json words", sentence)
for refusal in vector["refusals"]:
    for variant in refusal["variants"]:
        template = re.sub(r"\{[a-z_]+\}", "", variant["template"])
        bad |= found(f"contracts/vectors/access.json refusals {refusal['code']}", template)
sys.exit(1 if bad else 0)
PY
exit $fail

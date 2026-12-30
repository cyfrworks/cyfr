#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
#
# What a command has to find on the machine that runs it, from the
# repository's root: COMMAND=... scripts/ci/command-needs.sh
#
# Printed, as a step's outputs (one-check.yml):
#   rust=true|false     the Rust release, and Cargo's cache
#   runner=true|false   the cache scripts/runner.sh builds into
#   go=FOLDER           Go, by the go.mod in FOLDER, or nothing
#   node=true|false     Node
#
# It is read from the programs the command names, itself or in a shell script
# of the repository's that it names, whose comments do not count. What another
# program starts is not seen: name the program in the command as well, as in
# `bash -c ': cargo; python3 -I tests/ci-release-graph.py'`.
set -euo pipefail

said=${COMMAND:?}
while read -r word; do
  [ -f "$word" ] && head -n 1 -- "$word" | grep -qE '^#!.*sh$' || continue
  said+=$'\n'$(grep -vE '^[[:space:]]*#' -- "$word" || true)
done < <(grep -oE '[[:alnum:]_./-]+' <<<"$said")

# Whether one of the programs is named: a word of its own, or the end of a path.
names() { grep -qE "(^|[^[:alnum:]_.-])($1)([^[:alnum:]_-]|\$)" <<<"$said"; }
yes() { if names "$1"; then echo true; else echo false; fi; }

echo "rust=$(yes 'cargo|rustc|rustfmt|rustup')"
echo "runner=$(yes 'runner\.sh')"
go=
if names 'gofmt|go[\\]?[[:space:]]+(build|env|fmt|generate|install|list|mod|run|test|tool|version|vet)'; then
  # The module it names, or else the command line's.
  go=apps/codex
  while read -r module; do
    module=${module%/go.mod}
    if grep -qF -- "$module" <<<"$said"; then go=$module; break; fi
  done < <(git ls-files '*/go.mod')
fi
echo "go=$go"
echo "node=$(yes 'node|npm|npx')"

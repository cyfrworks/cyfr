#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
#
# Which languages a run of codeql.yml analyzes: scripts/ci/codeql-languages.sh
#
# On a pull request, those that a file it changes, adds or takes away is of.
# Everywhere else, every one: a push to main, the schedule, a run by hand and a
# run with no event. It prints `languages=<JSON>`, as GITHUB_OUTPUT takes it: a
# list, empty where nothing is to be analyzed, of `language` and the
# `build-mode` its database is made by. Go's alone is made by building.
#
# It compares the merge commit a pull request's run checks out with that
# commit's first parent, the base, so the job's checkout takes fetch-depth: 2.
#
# Exit 0, 64 when given any argument, git's status where the change cannot be
# read: a run that does not know what changed is red, and not empty.
set -euo pipefail

[ "$#" -eq 0 ] || { echo "usage: $0" >&2; exit 64; }

# What each language's files are, by git's own patterns.
of_language() {
  case "$1" in
    actions) echo ':(glob).github/**' ;;
    go) printf '%s\n' '*.go' ':(glob)**/go.mod' ':(glob)**/go.sum' ':(glob)**/go.work' ;;
    # A page's inline script is read too.
    javascript-typescript) printf '%s\n' '*.js' '*.jsx' '*.mjs' '*.cjs' '*.ts' '*.tsx' '*.mts' '*.cts' '*.html' ':(glob)**/package*.json' ;;
    python) echo '*.py' ;;
    rust) printf '%s\n' '*.rs' ':(glob)**/Cargo.toml' ':(glob)**/Cargo.lock' ':(glob)**/rust-toolchain.toml' ;;
  esac
}

analyzed=()
for language in actions go javascript-typescript python rust; do
  if [ "${GITHUB_EVENT_NAME:-}" = pull_request ]; then
    mapfile -t patterns < <(of_language "$language")
    status=0
    git diff --quiet HEAD^1 HEAD -- "${patterns[@]}" || status=$?
    case "$status" in
      0) continue ;;
      1) ;;
      *) echo "::error::what the pull request changes could not be read" >&2; exit "$status" ;;
    esac
  fi
  mode=none
  [ "$language" != go ] || mode=autobuild
  analyzed+=("{\"language\":\"$language\",\"build-mode\":\"$mode\"}")
done
(IFS=,; echo "languages=[${analyzed[*]-}]")

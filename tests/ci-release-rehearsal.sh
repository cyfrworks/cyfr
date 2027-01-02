#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
#
# GoReleaser's release, run on .goreleaser.yml as the tag's run runs it
# and publishing nothing: a snapshot at a version of its own, with
# stand-ins for the scaffold and for the signed manifest, and no signature
# made. And then a release, at a stand-in for GitHub (tests/lib/
# release_standin.py), signed by one for cosign. Each check prints one PASS or FAIL line, and one FAIL fails the
# run:
#
#   summed   checksums.txt names exactly the CLI's five archives (none for
#            an Intel Mac), the scaffold, the installer, the browser kernel, the
#            archive of the schema and each file of the desktop app by digest
#   version  the cyfr in this machine's own archive says that it is of the
#            release's version
#   missing  without the scaffold, GoReleaser fails naming it, and writes no
#            checksums.txt: the release stops before any upload
#   noapp    nor does it without what the desktop app updates by
#   nocask   GoReleaser writes nothing for Homebrew
#   draft    it leaves a draft, in the place of the one an earlier run left, with
#            every file but the attestation and the provenance, which
#            scripts/release/publish.py adds: and nobody sees any of it
#
# Needs goreleaser (the version release.yml pins), go, curl and jq on PATH. It writes
# apps/codex/cyfr-scaffold.tar.gz and apps/codex/dist, which git ignores, and
# removes them. APP is a folder of the desktop app's packages as
# scripts/release/app.py sets them out, and without it a stand-in's.
#
# Usage: bash tests/ci-release-rehearsal.sh [APP]
set -uo pipefail

[ "$#" -le 1 ] && [ -d "${1:-.}" ] || { echo "usage: bash tests/ci-release-rehearsal.sh [APP]" >&2; exit 64; }
APP=${1:+$(cd "$1" && pwd)}
ROOT=$(cd "$(dirname "$0")/.." && pwd)
CODEX=$ROOT/apps/codex
command -v goreleaser >/dev/null || { echo "rehearsal: goreleaser is not on PATH" >&2; exit 69; }
[ ! -e "$CODEX/cyfr-scaffold.tar.gz" ] && [ ! -e "$CODEX/dist" ] || {
  echo "rehearsal: refused: apps/codex already holds cyfr-scaffold.tar.gz or dist" >&2; exit 64; }
RUN=$(mktemp -d "${RUNNER_TEMP:-${TMPDIR:-/tmp}}/${PROOF_RUN_PREFIX:-}cyfr-release-rehearsal.XXXXXX") || exit 1
trap 'rm -rf "$RUN" "$CODEX/cyfr-scaffold.tar.gz" "$CODEX/dist"; kill "${SITE_PID:-}" 2>/dev/null' EXIT
VERSION=0.0.0-rehearsal
failed=0
pass() { echo "PASS $*"; }
fail() { echo "FAIL $*"; failed=1; }

# The release's own configuration at a fixed snapshot version.
cp "$CODEX/.goreleaser.yml" "$RUN/goreleaser.yml"
printf '\nsnapshot:\n  version_template: "%s"\n' "$VERSION" >> "$RUN/goreleaser.yml"
mkdir -p "$RUN/manifest"
printf 'the scaffold stand-in\n' > "$CODEX/cyfr-scaffold.tar.gz"
printf '{}\n' > "$RUN/manifest/release.json"
printf '{}\n' > "$RUN/manifest/release.json.sigstore.json"
printf 'the browser kernel stand-in\n' > "$RUN/manifest/prism-kernel.js"
printf 'the schema stand-in\n' > "$RUN/manifest/cyfr-schema.tar.gz"
mkdir "$RUN/manifest/app"
if [ -n "$APP" ]; then
  cp "$APP"/* "$RUN/manifest/app/"
else
  for name in CYFR-0.0.0-macos-arm64.dmg CYFR-0.0.0-macos-arm64.app.tar.gz latest.json; do
    printf 'the stand-in of %s\n' "$name" > "$RUN/manifest/app/$name"
  done
fi
app=("$RUN"/manifest/app/*)
app=("${app[@]##*/}")

release() {
  (cd "$CODEX" && RELEASE_MANIFEST_DIR="$RUN/manifest" GITHUB_TOKEN=unused \
    goreleaser release --config "$RUN/goreleaser.yml" --snapshot --clean --skip=sign 2>&1)
}

archives=(linux_amd64.tar.gz linux_arm64.tar.gz darwin_arm64.tar.gz windows_amd64.zip windows_arm64.zip)
archives=("${archives[@]/#/cyfr_${VERSION}_}")
if ! out=$(release); then
  fail "summed: GoReleaser failed: ${out: -2000}"
else
  want=$(printf '%s\n' "${archives[@]}" cyfr-scaffold.tar.gz install.sh prism-kernel.js cyfr-schema.tar.gz "${app[@]}" | sort)
  got=$(awk '{print $2}' "$CODEX/dist/checksums.txt" | sort)
  if [ "$got" != "$want" ]; then
    fail "summed: checksums.txt names [$(echo $got)], not [$(echo $want)]"
  else
    wrong=""
    for name in $want; do
      file=$CODEX/dist/$name
      [ "$name" != cyfr-scaffold.tar.gz ] || file=$CODEX/$name
      [ "$name" != install.sh ] || file=$ROOT/scripts/$name
      [ ! -e "$RUN/manifest/$name" ] || file=$RUN/manifest/$name
      [ ! -e "$RUN/manifest/app/$name" ] || file=$RUN/manifest/app/$name
      grep -qx "$(sha256sum "$file" | cut -d' ' -f1)  $name" "$CODEX/dist/checksums.txt" || wrong="$wrong $name"
    done
    if [ -n "$wrong" ]; then fail "summed: checksums.txt's digests are not the files' for:$wrong"
    else
      pass "summed: checksums.txt names the five archives, the scaffold, the installer, the browser kernel, the schema and the desktop app by their digests:"
      sed 's/^/    /' "$CODEX/dist/checksums.txt"
    fi
  fi

  # The archive of this machine's own system, whose program runs here.
  mkdir "$RUN/held"
  tar -xzf "$CODEX/dist/cyfr_${VERSION}_$(go env GOHOSTOS)_$(go env GOHOSTARCH).tar.gz" -C "$RUN/held"
  said=$("$RUN/held/cyfr" --version 2>&1 | head -n 1)
  if [ "$said" = "cyfr version $VERSION" ]; then pass "version: the archived cyfr says it is $VERSION"
  else fail "version: the archived cyfr says '$said', not that it is $VERSION"; fi

  if find "$CODEX/dist" -name '*.rb' | grep -q .; then fail "nocask: GoReleaser wrote $(find "$CODEX/dist" -name '*.rb')"
  else pass "nocask: GoReleaser writes nothing for Homebrew"; fi
fi

# A release, and not a snapshot: at the stand-in, whose draft of an earlier run
# it takes the place of.
coproc SITE { exec python3 -I "$ROOT/tests/lib/release_standin.py"; }
read -r site <&"${SITE[0]}"
mkdir "$RUN/bin"
cat > "$RUN/bin/cosign" <<'COSIGN'
#!/usr/bin/env bash
[ "$1 $2 $5" = "sign-blob --new-bundle-format --yes" ] && echo "signed by nobody" > "${3#--bundle=}"
COSIGN
chmod +x "$RUN/bin/cosign"
cp "$CODEX/.goreleaser.yml" "$RUN/release.yml"
printf '\ngithub_urls:\n  api: %s/api/v3/\n  upload: %s/api/uploads/\n' "$site" "$site" >> "$RUN/release.yml"
echo "what it changes" > "$RUN/notes.md"
# listed [HEADER]: each release and its files, as whoever brings that is told.
listed() { curl -fsS ${1:+-H "$1"} "$site/repos/cyfrworks/cyfr/releases"; }
# The tag is at an origin of this run's own, which stands in for the checkout's.
git init -q --bare "$RUN/origin"
commit=$(git -C "$RUN/origin" -c user.name=a -c user.email=a@b commit-tree -m one "$(git -C "$RUN/origin" mktree </dev/null)")
git -C "$RUN/origin" update-ref "refs/tags/$VERSION" "$commit"
theirs=$(git -C "$ROOT" remote get-url origin)
publish() {
  GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0="url.$RUN/origin.insteadOf" GIT_CONFIG_VALUE_0=$theirs \
    GITHUB_API_URL=$site GH_TOKEN=may-write RETRY_PAUSE=0.1 python3 -I "$ROOT/scripts/release/publish.py" "$@"
}
may='Authorization: Bearer may-write'
drafted() {
  publish clear "$VERSION" "$commit" && (cd "$CODEX" && PATH="$RUN/bin:$PATH" RELEASE_MANIFEST_DIR="$RUN/manifest" GITHUB_TOKEN=may-write GORELEASER_CURRENT_TAG=$VERSION \
    goreleaser release --config "$RUN/release.yml" --clean --skip=validate --release-notes "$RUN/notes.md")
}
if ! out=$(drafted 2>&1 && drafted 2>&1); then
  fail "draft: GoReleaser failed: $(tail -c 2000 <<<"$out")"
else
  printf '{}' | tee "$RUN/checksums.txt.attestation.json" > "$RUN/multiple.intoto.jsonl"
  out=$(publish add "$VERSION" "$commit" "$RUN/checksums.txt.attestation.json" "$RUN/multiple.intoto.jsonl" 2>&1) || fail "draft: nothing is added: $out"
  said=$(listed "$may" | jq -r '.[] | "\(.tag_name) \(.draft) \(.prerelease) \(.body)"')
  has=$(curl -fsS -H "$may" "$(listed "$may" | jq -r '.[0].url')/assets?per_page=100" | jq -r '.[].name' | sort)
  want=$(printf '%s\n' $want checksums.txt checksums.txt.sigstore.json checksums.txt.attestation.json multiple.intoto.jsonl release.json release.json.sigstore.json | sort)
  if [ "$said" != "$VERSION true true what it changes" ]; then fail "draft: there is [$said], and not one draft"
  elif [ "$has" != "$want" ]; then fail "draft: it has [$(echo $has)], not [$(echo $want)]"
  elif [ "$(listed | jq -c .)" != '[]' ]; then fail "draft: somebody outside sees $(listed)"
  else pass "draft: GoReleaser leaves one draft, with every file of a release, and nobody outside sees it"; fi
fi

# without WHAT NAME SAID: GoReleaser fails, and says SAID
without() {
  if out=$(release); then
    fail "$1: GoReleaser succeeded without $2"
  elif [ -e "$CODEX/dist/checksums.txt" ]; then
    fail "$1: GoReleaser failed without $2 and still wrote checksums.txt"
  elif ! grep -qF -- "$3" <<<"$out"; then
    fail "$1: GoReleaser failed without naming $2: ${out: -1000}"
  else
    pass "$1: without $2 GoReleaser fails naming it, writing no checksums.txt"
  fi
}
rm "$RUN/manifest/app/latest.json"
without noapp "what the desktop app updates by" app/latest.json
rm "$CODEX/cyfr-scaffold.tar.gz"
without missing "the scaffold" cyfr-scaffold.tar.gz

exit "$failed"

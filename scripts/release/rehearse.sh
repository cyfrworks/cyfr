#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
#
# Makes in a folder all that a release of this tree has but the desktop app
# (.github/workflows/desktop.yml), and holds it to what a release is held to:
#   scripts/release/rehearse.sh --image IMAGE --locus IMAGE --output FOLDER
#
# --image is Dockerfile's and --locus Dockerfile.locus's. The hosting
# machine's image is made here on the first (hosting-image.sh), and is
# removed after. FOLDER, which is not there yet, is then given
#
#   cyfr-scaffold.tar.gz   what `cyfr up` lays down, its images by digest
#   release.json           what `cyfr` reads a release by
#   cyfr-schema.tar.gz     what the releases after it are held to
#   cyfr-SYSTEM-ARCH       `cyfr` for each system one is for
#
# It is no release: it is signed by nobody, so no `cyfr` takes it, and it is
# told to no registry. It needs Docker with the containerd image store, which
# alone names a local image by its digest, Go, and python3 with PyYAML.
#
# Exit 0 when all held, 1 at the first that did not, 64 on usage.
set -euo pipefail

usage="usage: $0 --image IMAGE --locus IMAGE --output FOLDER"
refuse() { echo "$1" >&2; exit 64; }
image='' locus='' output=''
while [ "$#" -gt 0 ]; do
  [ "$#" -ge 2 ] && [ -n "$2" ] || refuse "$usage"
  case $1 in
    --image | --locus | --output) printf -v "${1#--}" %s "$2" ;;
    *) refuse "$usage" ;;
  esac
  shift 2
done
[ -n "$image" ] && [ -n "$locus" ] && [ -n "$output" ] || refuse "$usage"
[ ! -e "$output" ] || refuse "$output is there already"
output=$(realpath -m -- "$output")
cd "$(dirname "${BASH_SOURCE[0]}")/../.."

name=${PROOF_RUN_PREFIX:-}cyfr-rehearsal-$$
made=()
cleanup() {
  status=$?
  trap - EXIT
  for one in "${made[@]}"; do docker image rm "$one" >/dev/null 2>&1 || true; done
  exit "$status"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

began=$EPOCHSECONDS
ok() { printf 'ok  %3ss  %s\n' "$((EPOCHSECONDS - began))" "$*"; }
fail() { echo "FAIL: $*" >&2; exit 1; }

version=$(scripts/release/version.sh)
ok "this tree is release $version"

made+=("$name:enterprise")
scripts/release/hosting-image.sh "$image" "$name:enterprise"
# Its lines end the reader's pipe early, so what it says is read whole first.
told=$(docker run --rm --network none "$name:enterprise" help 2>&1 || true)
[[ $told == *'home create --address https://NAME'* ]] || fail "the hosting machine's image does not make homes: $told"
told=$(docker run --rm --network none "$name:enterprise" version 2>&1 || true)
[[ $told == "cyfr-hostd $version ("* ]] || fail "the hosting machine's cyfr-hostd is not of $version: $told"
[ "$(docker image inspect --format '{{index .Config.Labels "org.opencontainers.image.licenses"}}' "$name:enterprise")" = 'Apache-2.0 AND FSL-1.1-Apache-2.0' ] ||
  fail "the hosting machine's image is not labelled with both licences"
ok "the hosting machine's image is made on the home's"

schema=$(scripts/release/schema.sh "$version" "$image" "$name:enterprise")
ok "both are of $version, with one schema"

mkdir -p "$output"
# digest IMAGE NAME: the digest IMAGE has as ghcr.io/cyfrworks/NAME here.
digest() {
  docker tag "$1" "$name/$2:$version"
  docker image inspect --format '{{range .RepoDigests}}{{println .}}{{end}}' "$name/$2:$version" | sed -n 's/^.*@//p' | head -n 1
}
made+=("$name/cyfr:$version" "$name/cyfr-enterprise:$version" "$name/cyfr-locus:$version")
cyfr=$(digest "$image" cyfr) enterprise=$(digest "$name:enterprise" cyfr-enterprise) runs=$(digest "$locus" cyfr-locus)
[ -n "$cyfr" ] && [ -n "$enterprise" ] && [ -n "$runs" ] || fail 'Docker names no local image by its digest: it needs the containerd image store'
packed=$output/cyfr-scaffold.tar.gz
scripts/release/scaffold.sh "$packed" "$version" "$cyfr" "$runs"
scripts/release/manifest.sh "$packed" "$version" "$cyfr" "$enterprise" "$runs" "$schema" >"$output/release.json"
# The one check release.yml holds its own to.
told=$(python3 -I tests/ci-release-graph.py --manifest "$output/release.json" --version "$version" --scaffold "$packed" 2>&1) ||
  fail "release.json is none that cyfr reads: $told"
ok 'what a CYFR is set up from is packed, and release.json is one that cyfr reads'

python3 -I scripts/release/schema-archive.py make . "$version" "$image" "$schema" "$output/cyfr-schema.tar.gz"
python3 -I scripts/release/schema-archive.py read . "$version" "$output/cyfr-schema.tar.gz" "$image"
ok 'its schema is archived, and a home of it opens'

compiled=()
for system in linux/amd64 linux/arm64 darwin/arm64 windows/amd64 windows/arm64; do
  (cd apps/codex && CGO_ENABLED=0 GOOS=${system%/*} GOARCH=${system#*/} go build -mod=readonly -trimpath -o "$output/cyfr-${system/\//-}" \
    -ldflags "-s -w -X github.com/cyfr/codex/internal/version.Version=$version" .) &
  compiled+=("$!")
done
for one in "${compiled[@]}"; do wait "$one"; done
here=$output/cyfr-$(go env GOHOSTOS)-$(go env GOHOSTARCH)
[ "$("$here" --version)" = "cyfr version $version" ] || fail "$here is of another version"
ok 'cyfr compiles for every system a release is for'

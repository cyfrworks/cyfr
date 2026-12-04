#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
#
# scripts/wac.sh against upstream's release, each install into a folder of
# the test's own:
#   - an install into an empty folder lays down a wac that reports the
#     pinned version, and a second one keeps it;
#   - a download served with those same bytes is installed, and one served
#     with a byte changed is refused for its digest, with nothing laid down;
#   - on macOS on Apple silicon, upstream's macOS binary is laid down, and
#     one with a byte changed is refused for its digest, with nothing laid
#     down; this Linux machine cannot run it, so the install's last step,
#     printing its version, fails to execute it (126);
#   - Linux on another processor and macOS on x86_64 have no pinned release
#     and are refused, with nothing laid down.
# The served downloads come from a curl on PATH that copies a file to
# curl's output, and the machine is the answer of a uname on PATH; the
# first install and the macOS binary download from GitHub.
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd -P)
wac="$root/scripts/wac.sh"
scratch=$(mktemp -d "${TMPDIR:-/tmp}/${PROOF_RUN_PREFIX:-}cyfr-wac-test.XXXXXX")
trap 'rm -rf "$scratch"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }
version=$("$wac" version)

"$wac" install "$scratch/real" >/dev/null
[ "$("$scratch/real/wac" --version)" = "wac-cli $version" ] ||
  fail "the installed wac is not the pinned $version: $("$scratch/real/wac" --version)"

# curl and uname as the script calls them: curl writes the file named by
# SERVE to its -o argument; uname answers -s with UNAME_S and -m with
# UNAME_M when set.
mkdir "$scratch/bin"
cat >"$scratch/bin/curl" <<'EOF'
#!/usr/bin/env bash
while [ "$#" -gt 0 ]; do
  case "$1" in -o) out=$2; shift ;; esac
  shift
done
cp "$SERVE" "$out"
EOF
cat >"$scratch/bin/uname" <<'EOF'
#!/usr/bin/env bash
case "${1:-}" in
  -s) [ -n "${UNAME_S:-}" ] && { echo "$UNAME_S"; exit 0; } ;;
  -m) [ -n "${UNAME_M:-}" ] && { echo "$UNAME_M"; exit 0; } ;;
esac
exec /usr/bin/uname "$@"
EOF
chmod +x "$scratch/bin/curl" "$scratch/bin/uname"
served() { env PATH="$scratch/bin:$PATH" "$@"; }

# A kept wac downloads nothing: the served download is absent.
before=$(stat -c %Y.%i "$scratch/real/wac")
served env SERVE="$scratch/absent" "$wac" install "$scratch/real" >/dev/null ||
  fail "an installed wac at the pinned version was not kept"
[ "$(stat -c %Y.%i "$scratch/real/wac")" = "$before" ] || fail "an installed wac at the pinned version was replaced"

cp "$scratch/real/wac" "$scratch/same"
served env SERVE="$scratch/same" "$wac" install "$scratch/served" >/dev/null ||
  fail "the release's own bytes, served, were refused"
cmp -s "$scratch/served/wac" "$scratch/same" || fail "the served release was not what was laid down"

# FILE COPY: COPY is FILE with one byte changed in the middle.
tamper() {
  cp "$1" "$2"
  printf 'X' | dd of="$2" bs=1 seek=$(($(stat -c %s "$2") / 2)) conv=notrunc status=none
  ! cmp -s "$1" "$2" || fail "the tampered copy of $1 is the same bytes"
}
# DIR [ENV...]: the served download, tampered, is refused for its digest
# and nothing is laid down.
refused_digest() {
  local dir=$1
  shift
  if served env "$@" "$wac" install "$dir" >/dev/null 2>"$scratch/err"; then
    fail "a download that does not match the pinned digest was installed ($*)"
  fi
  grep -q 'does not match its pinned sha256' "$scratch/err" ||
    fail "the refusal does not name the digest check: $(cat "$scratch/err")"
  [ ! -e "$dir/wac" ] || fail "a refused download was laid down ($*)"
}

tamper "$scratch/same" "$scratch/tampered"
refused_digest "$scratch/tampered-dir" SERVE="$scratch/tampered"

# macOS on Apple silicon: upstream's binary for it, fetched as the script
# names it.
curl --proto '=https' --tlsv1.2 -sSfL --max-time 120 --connect-timeout 20 -o "$scratch/darwin" \
  "https://github.com/bytecodealliance/wac/releases/download/v$version/wac-cli-aarch64-apple-darwin"
status=0
served env SERVE="$scratch/darwin" UNAME_S=Darwin UNAME_M=arm64 "$wac" install "$scratch/darwin-dir" \
  >/dev/null 2>"$scratch/err" || status=$?
[ "$status" = 126 ] || fail "macOS on arm64 did not end at running the binary it laid down (exit $status): $(cat "$scratch/err")"
cmp -s "$scratch/darwin-dir/wac" "$scratch/darwin" || fail "macOS on arm64 did not have upstream's macOS binary laid down"
tamper "$scratch/darwin" "$scratch/darwin-tampered"
refused_digest "$scratch/darwin-tampered-dir" SERVE="$scratch/darwin-tampered" UNAME_S=Darwin UNAME_M=arm64

for machine in "Linux riscv64" "Darwin x86_64"; do
  set -- $machine
  if served env SERVE="$scratch/same" UNAME_S="$1" UNAME_M="$2" "$wac" install "$scratch/other" 2>"$scratch/err"; then
    fail "$machine has no pinned release and was not refused"
  fi
  grep -q "no pinned release for $machine" "$scratch/err" || fail "the refusal does not name $machine: $(cat "$scratch/err")"
  [ ! -e "$scratch/other/wac" ] || fail "$machine had wac laid down"
done

echo "wac-test: ok"

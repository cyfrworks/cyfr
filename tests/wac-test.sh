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
#   - a machine with no pinned release is refused, with nothing laid down.
# The served downloads come from a curl on PATH that copies a file to
# curl's output; the first install downloads from GitHub.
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
# SERVE to its -o argument; uname answers -s with UNAME_S when set.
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
if [ "${1:-}" = -s ] && [ -n "${UNAME_S:-}" ]; then echo "$UNAME_S"; else exec /usr/bin/uname "$@"; fi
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

# One byte changed in the middle of the binary.
cp "$scratch/real/wac" "$scratch/tampered"
size=$(stat -c %s "$scratch/tampered")
printf 'X' | dd of="$scratch/tampered" bs=1 seek=$((size / 2)) conv=notrunc status=none
cmp -s "$scratch/tampered" "$scratch/same" && fail "the tampered binary is the release's"
if served env SERVE="$scratch/tampered" "$wac" install "$scratch/tampered-dir" >/dev/null 2>"$scratch/err"; then
  fail "a download that does not match the pinned digest was installed"
fi
grep -q 'checksum did NOT match' "$scratch/err" || fail "the refusal does not name the digest check: $(cat "$scratch/err")"
[ ! -e "$scratch/tampered-dir/wac" ] || fail "a refused download was laid down"

if served env SERVE="$scratch/same" UNAME_S=Darwin "$wac" install "$scratch/other" 2>"$scratch/err"; then
  fail "a machine with no pinned release was not refused"
fi
grep -q 'no pinned release for Darwin' "$scratch/err" || fail "the refusal does not name the machine: $(cat "$scratch/err")"
[ ! -e "$scratch/other/wac" ] || fail "a machine with no pinned release had wac laid down"

echo "wac-test: ok"

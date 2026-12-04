#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
#
# scripts/wasm-tools.sh's download against upstream's release, each install
# into a folder of the test's own:
#   - the release archive, served, is installed, and asked for once;
#   - an archive refused once and then served is installed on its second
#     try; one refused every time fails after three tries with the last
#     refusal's words, nothing laid down;
#   - an archive with a byte changed is refused for its digest, asked for
#     once, with nothing laid down.
# The served downloads come from a curl on PATH that copies the file named
# by SERVE to curl's output; the archive itself downloads from GitHub,
# retried. The retry's pause is a sleep on PATH that returns at once.
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd -P)
installer="$root/scripts/wasm-tools.sh"
scratch=$(mktemp -d "${TMPDIR:-/tmp}/${PROOF_RUN_PREFIX:-}cyfr-wasm-tools-test.XXXXXX")
trap 'rm -rf "$scratch"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }
version=$("$installer" version)

case "$(uname -m)" in
  x86_64 | amd64) arch=x86_64 ;;
  aarch64 | arm64) arch=aarch64 ;;
  *) echo "wasm-tools-test: no pinned release for $(uname -m)" >&2; exit 1 ;;
esac
name="wasm-tools-$version-$arch-linux"
# The archive itself, fetched through the same retry, apart from the
# installer under test.
"$root/scripts/ci/retry.sh" curl --proto '=https' --tlsv1.2 -sSfL --max-time 120 --connect-timeout 20 -o "$scratch/release.tar.gz" \
  "https://github.com/bytecodealliance/wasm-tools/releases/download/v$version/$name.tar.gz"

# curl as the script calls it: it counts its calls in CALLS, refuses the
# first REFUSE of them (none unset) as GitHub's download did five times
# (HTTP 618), then writes the file named by SERVE to its -o argument.
mkdir "$scratch/bin"
cat >"$scratch/bin/curl" <<'EOF'
#!/usr/bin/env bash
n=$(($(cat "$CALLS" 2>/dev/null || echo 0) + 1))
echo "$n" >"$CALLS"
if [ "$n" -le "${REFUSE:-0}" ]; then
  echo "curl: (22) The requested URL returned error: 618 (call $n)" >&2
  exit 22
fi
while [ "$#" -gt 0 ]; do
  case "$1" in -o) out=$2; shift ;; esac
  shift
done
cp "$SERVE" "$out"
EOF
printf '#!/bin/sh\nexit 0\n' >"$scratch/bin/sleep"
chmod +x "$scratch/bin/curl" "$scratch/bin/sleep"
served() { rm -f "$scratch/calls"; env PATH="$scratch/bin:$PATH" CALLS="$scratch/calls" "$@"; }
calls() { cat "$scratch/calls" 2>/dev/null || echo 0; }
installed() { "$1/wasm-tools" --version | grep -q "^wasm-tools $version "; }

served env SERVE="$scratch/release.tar.gz" "$installer" install "$scratch/first" >/dev/null 2>"$scratch/err" ||
  fail "the release's own archive, served, was refused: $(cat "$scratch/err")"
installed "$scratch/first" || fail "the installed wasm-tools is not the pinned $version"
[ "$(calls)" = 1 ] || fail "an archive served at once was asked for $(calls) times, not once"

served env SERVE="$scratch/release.tar.gz" REFUSE=1 "$installer" install "$scratch/second-try" >/dev/null 2>"$scratch/err" ||
  fail "an archive refused once and then served was not installed: $(cat "$scratch/err")"
installed "$scratch/second-try" || fail "the second try's archive did not install the pinned $version"
[ "$(calls)" = 2 ] || fail "an archive refused once was asked for $(calls) times, not 2"

if served env SERVE="$scratch/release.tar.gz" REFUSE=3 "$installer" install "$scratch/never" >/dev/null 2>"$scratch/err"; then
  fail "an archive refused every time was installed"
fi
[ "$(calls)" = 3 ] || fail "an archive refused every time was asked for $(calls) times, not 3"
grep -q 'returned error: 618 (call 3)' "$scratch/err" || fail "the failure does not carry the last refusal: $(cat "$scratch/err")"
[ ! -e "$scratch/never/wasm-tools" ] || fail "an archive refused every time laid something down"

cp "$scratch/release.tar.gz" "$scratch/tampered.tar.gz"
printf 'X' | dd of="$scratch/tampered.tar.gz" bs=1 seek=$(($(stat -c %s "$scratch/tampered.tar.gz") / 2)) conv=notrunc status=none
! cmp -s "$scratch/release.tar.gz" "$scratch/tampered.tar.gz" || fail "the tampered archive is the same bytes"
if served env SERVE="$scratch/tampered.tar.gz" "$installer" install "$scratch/tampered" >/dev/null 2>"$scratch/err"; then
  fail "an archive that does not match the pinned digest was installed"
fi
grep -q 'did NOT match' "$scratch/err" || fail "the refusal does not name the digest check: $(cat "$scratch/err")"
[ "$(calls)" = 1 ] || fail "an archive refused for its digest was asked for $(calls) times, not once"
[ ! -e "$scratch/tampered/wasm-tools" ] || fail "a refused archive was laid down"

echo "wasm-tools-test: ok"

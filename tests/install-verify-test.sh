#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
# Tests for scripts/install.sh: its release selection, required signature
# and checksum, binary replacement, and ending with or without a terminal.
# Needs dash, setsid and script (util-linux).
#
# Usage: sh tests/install-verify-test.sh
#
# It is run directly, not through scripts/heavy-check.sh: that runner
# starts its command with SIGINT ignored, and a shell cannot trap a signal
# ignored when it started, so the Ctrl-C cases would fail there.
set -u

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO_ROOT="$(dirname "$SCRIPT_DIR")"
INSTALL_SH="$REPO_ROOT/scripts/install.sh"

# The installer's functions: install.sh without its last line, the call to
# main, so a case runs them and installs nothing.
FUNCTIONS="$(mktemp)"
trap 'rm -f "$FUNCTIONS"' EXIT
if [ "$(tail -n 1 "$INSTALL_SH")" != 'main "$@"' ]; then
    echo "FAIL: scripts/install.sh no longer ends by calling main"
    exit 1
fi
sed '$d' "$INSTALL_SH" >"$FUNCTIONS"

failures=0
for tool in dash setsid script; do
    command -v "$tool" >/dev/null 2>&1 || { echo "FAIL: install-verify-test needs $tool"; exit 1; }
done

# Run a snippet in a shell that sources the installer's functions: sh, or
# with runner=notty dash in a session of its own, which has no terminal,
# or with runner=tty dash on a terminal of its own (script's).
# $1 = description, $2 = expected exit (0, nonzero via "fail", or a
# number), $3 = snippet, $4 = optional text the output must contain, which
# pins the refusal reached
runner=sh
run_case() {
    desc="$1"
    expect="$2"
    snippet="$3"
    message="${4:-}"

    printf '. %s\n%s\n' "$FUNCTIONS" "$snippet" >"$fixture/case.sh"
    case "$runner" in
        sh) output="$(sh "$fixture/case.sh" 2>&1)" ;;
        notty) output="$(setsid -w dash "$fixture/case.sh" 2>&1 </dev/null)" ;;
        tty) output="$(printf '%s' "${typed:-}" | script -qec "dash $fixture/case.sh" /dev/null 2>&1)" ;;
    esac
    code=$?
    output="$(printf '%s' "$output" | tr -d '\r')"

    if [ "$expect" = "ok" ] && [ "$code" -eq 0 ]; then
        reason=""
    elif [ "$expect" = "fail" ] && [ "$code" -ne 0 ]; then
        reason=""
    elif [ "$expect" = "$code" ]; then
        reason=""
    else
        reason="exit=$code, expected $expect"
    fi

    if [ -z "$reason" ] && [ -n "$message" ]; then
        case "$output" in
            *"$message"*) ;;
            *) reason="output lacks \"$message\"" ;;
        esac
    fi

    if [ -z "$reason" ]; then
        printf 'PASS: %s\n' "$desc"
    else
        printf 'FAIL: %s (%s)\n' "$desc" "$reason"
        printf '%s\n' "$output" | sed 's/^/    /'
        failures=$((failures + 1))
    fi
}

# Print the first executable named $1 on PATH. `command -v` would name a
# shell builtin such as printf instead of its file.
find_tool() {
    saved_ifs="$IFS"
    IFS=:
    for dir in $PATH; do
        if [ -n "$dir" ] && [ -f "$dir/$1" ] && [ -x "$dir/$1" ]; then
            IFS="$saved_ifs"
            printf '%s\n' "$dir/$1"
            return 0
        fi
    done
    IFS="$saved_ifs"
    return 1
}

fixture="$(mktemp -d)"
trap 'rm -rf "$fixture" "$FUNCTIONS"' EXIT

# Build a valid fixture: archive + matching checksums.txt
printf 'binary-bytes-v1' > "$fixture/cyfr_test.tar.gz"
if command -v sha256sum >/dev/null 2>&1; then
    sum="$(sha256sum "$fixture/cyfr_test.tar.gz" | awk '{print $1}')"
else
    sum="$(shasum -a 256 "$fixture/cyfr_test.tar.gz" | awk '{print $1}')"
fi
printf '%s  cyfr_test.tar.gz\n' "$sum" > "$fixture/checksums.txt"

run_case "valid checksum passes" ok \
    "verify_checksum '$fixture' 'cyfr_test.tar.gz'"

run_case "tampered archive fails closed" fail \
    "printf 'tampered' >> '$fixture/cyfr_test.tar.gz'
     verify_checksum '$fixture' 'cyfr_test.tar.gz'
     status=\$?
     # restore fixture for later cases regardless
     exit \$status"

# Restore the fixture after the tamper case
printf 'binary-bytes-v1' > "$fixture/cyfr_test.tar.gz"

run_case "missing checksum line fails closed" fail \
    "printf '%s  some-other-file.tar.gz\n' '$sum' > '$fixture/checksums.txt'
     verify_checksum '$fixture' 'cyfr_test.tar.gz'"

run_case "a checksum for a filename containing the archive name is refused" fail \
    "printf '%s  %s\n' '$sum' 'cyfr_test.tar.gz.old' > '$fixture/checksums.txt'
     verify_checksum '$fixture' 'cyfr_test.tar.gz'"

run_case "a checksum line with trailing fields is refused" fail \
    "printf '%s  %s\n' '$sum' 'cyfr_test.tar.gz extra' > '$fixture/checksums.txt'
     verify_checksum '$fixture' 'cyfr_test.tar.gz'"

run_case "duplicate checksum entries are refused" fail \
    "printf '%s  cyfr_test.tar.gz\n' '$sum' '$sum' > '$fixture/checksums.txt'
     verify_checksum '$fixture' 'cyfr_test.tar.gz'"

# Restore checksums.txt
printf '%s  cyfr_test.tar.gz\n' "$sum" > "$fixture/checksums.txt"

# Keep the checksum parser on PATH and leave out both SHA-256 tools.
no_sha_path="$fixture/no-sha-path"
mkdir "$no_sha_path"
for tool in sh grep awk cat printf; do
    if ! tool_file="$(find_tool "$tool")"; then
        printf 'install-verify-test: %s is not on PATH\n' "$tool" >&2
        exit 1
    fi
    ln -s "$tool_file" "$no_sha_path/$tool"
done

run_case "missing sha tool fails closed" fail \
    "PATH='$no_sha_path'
     verify_checksum '$fixture' 'cyfr_test.tar.gz'" \
    "sha256sum or shasum is required"

run_case "a tampered archive is refused even with CYFR_INSECURE_SKIP_VERIFY=1" fail \
    "CYFR_INSECURE_SKIP_VERIFY=1
     export CYFR_INSECURE_SKIP_VERIFY
     printf 'garbage' > '$fixture/cyfr_test.tar.gz'
     verify_checksum '$fixture' 'cyfr_test.tar.gz'" \
    "checksum mismatch"

# Restore the fixture
printf 'binary-bytes-v1' > "$fixture/cyfr_test.tar.gz"

bundle_url='https://example.invalid/checksums.txt.sigstore.json'

run_case "cosign absent refuses" fail \
    "PATH='/nonexistent'
     verify_signature '$fixture' '$bundle_url' 1.2.3" \
    "cosign is required"

run_case "missing cosign is refused even with CYFR_ALLOW_UNVERIFIED=1" fail \
    "CYFR_ALLOW_UNVERIFIED=1
     PATH='/nonexistent'
     verify_signature '$fixture' '$bundle_url' 1.2.3" \
    "cosign is required"

run_case "missing cosign is refused even with CYFR_INSECURE_SKIP_VERIFY=1" fail \
    "CYFR_INSECURE_SKIP_VERIFY=1
     PATH='/nonexistent'
     verify_signature '$fixture' '$bundle_url' 1.2.3" \
    "cosign is required"

# A cosign on PATH that writes its arguments one per line to cosign.args,
# the folder TUF_ROOT names to cosign.tuf, and exits with the status in
# cosign.exit (0 when absent); its version runs, unless cosign.broken holds
# the words of a cosign that cannot start. The bundle downloads through an
# override of download, so no case reaches the network.
cosign_bin="$fixture/cosign-bin"
mkdir "$cosign_bin"
printf '#!/bin/sh\nif [ "$1" = version ]; then\n    [ -f "%s/cosign.broken" ] || { echo "cosign v2"; exit 0; }\n    cat "%s/cosign.broken" >&2\n    exit 127\nfi\nprintf "%%s\\n" "$@" > "%s/cosign.args"\nprintf "%%s\\n" "${TUF_ROOT:-}" > "%s/cosign.tuf"\nexit "$(cat "%s/cosign.exit" 2>/dev/null || echo 0)"\n' \
    "$fixture" "$fixture" "$fixture" "$fixture" "$fixture" > "$cosign_bin/cosign"
chmod +x "$cosign_bin/cosign"
with_cosign="PATH='$cosign_bin:$PATH'"
bundle_ok='download() { printf bundle > "$2"; }'
bundle_missing='download() { return 22; }'

run_case "the release workflow's signature for the version passes" ok \
    "$with_cosign
     $bundle_ok
     verify_signature '$fixture' '$bundle_url' 1.2.3" \
    "Signature verified (the release workflow of 1.2.3"

# The identity cosign was given is exactly the release workflow's at the
# version's tag, under GitHub Actions' issuer; no regexp admits another.
desc="cosign verifies the exact identity release.yml@refs/tags/<version>"
args="$(cat "$fixture/cosign.args" 2>/dev/null)"
expected_args="verify-blob
--bundle
$fixture/checksums.txt.sigstore.json
--certificate-identity
https://github.com/cyfrworks/cyfr/.github/workflows/release.yml@refs/tags/1.2.3
--certificate-oidc-issuer
https://token.actions.githubusercontent.com
$fixture/checksums.txt"
if [ "$args" = "$expected_args" ]; then
    printf 'PASS: %s\n' "$desc"
else
    printf 'FAIL: %s\n' "$desc"
    printf '%s\n' "$args" | sed 's/^/    /'
    failures=$((failures + 1))
fi
# cosign's trust root cache is the install's temporary folder's, never
# ~/.sigstore, which would outlive the install.
if [ "$(cat "$fixture/cosign.tuf" 2>/dev/null)" = "$fixture/sigstore" ]; then
    printf 'PASS: cosign keeps its trust root in the install'"'"'s folder\n'
else
    printf 'FAIL: cosign kept its trust root at "%s"\n' "$(cat "$fixture/cosign.tuf" 2>/dev/null)"
    failures=$((failures + 1))
fi

printf '1' > "$fixture/cosign.exit"
run_case "a signature cosign refuses fails closed" fail \
    "$with_cosign
     $bundle_ok
     verify_signature '$fixture' '$bundle_url' 1.2.3" \
    "verification FAILED"
rm -f "$fixture/cosign.exit"

# A cosign on PATH that does not run is said as that, with its own words,
# never as a signature that failed, and is treated as a cosign missing.
printf 'mise ERROR no version is set for cosign\n' > "$fixture/cosign.broken"
run_case "a cosign that does not run refuses, saying so in its own words" fail \
    "$with_cosign
     $bundle_ok
     verify_signature '$fixture' '$bundle_url' 1.2.3" \
    "Error: cosign, at $cosign_bin/cosign, does not run (mise ERROR no version is set for cosign), so it cannot verify that checksums.txt is the release workflow's — refusing to install."
case "$output" in
    *FAILED*|*tampered*)
        printf 'FAIL: a cosign that does not run was called a failed signature:\n%s\n' "$output"
        failures=$((failures + 1))
        ;;
esac
case "$output" in
    *"Repair or reinstall that cosign"*) ;;
    *)
        printf 'FAIL: a cosign that does not run was not advised to be repaired:\n%s\n' "$output"
        failures=$((failures + 1))
        ;;
esac
# One that does not run and says nothing is said without empty brackets.
: > "$fixture/cosign.broken"
run_case "a cosign that does not run and says nothing refuses without empty brackets" fail \
    "$with_cosign
     $bundle_ok
     verify_signature '$fixture' '$bundle_url' 1.2.3" \
    "Error: cosign, at $cosign_bin/cosign, does not run, so it cannot verify that checksums.txt is the release workflow's — refusing to install."
rm -f "$fixture/cosign.broken"

run_case "a signature bundle that does not download refuses" fail \
    "$with_cosign
     $bundle_missing
     verify_signature '$fixture' '$bundle_url' 1.2.3" \
    "could not be downloaded"

run_case "a missing bundle is refused even with CYFR_ALLOW_UNVERIFIED=1" fail \
    "CYFR_ALLOW_UNVERIFIED=1
     $with_cosign
     $bundle_missing
     verify_signature '$fixture' '$bundle_url' 1.2.3" \
    "could not be downloaded"

run_case "release downloads keep curl configuration and require HTTPS throughout" ok \
    "curl() {
         [ \"\$*\" = '--proto =https --proto-redir =https -fsSL -o $fixture/archive https://example.invalid/archive' ]
     }
     download https://example.invalid/archive '$fixture/archive'"

# resolve_version reads the releases API through a curl on PATH that prints
# a listing, and takes from each of contracts/vectors/release_manifest.json's
# selection rows the release the row names, refusing a listing with none,
# from the listing as the API answers it and minified alike. The curl
# answers the row's page the URL asks for, an empty page past them, and
# notes each URL, so the pages read are the rule's.
api_bin="$fixture/api-bin"
mkdir "$api_bin"
python3 -I - "$REPO_ROOT/contracts/vectors/release_manifest.json" "$fixture/selection" <<'PY' || { echo "FAIL: the selection rows do not read"; exit 1; }
import json, os, sys
rows = json.load(open(sys.argv[1]))["selection"]
assert rows, "no selection rows"
os.mkdir(sys.argv[2])
for i, row in enumerate(rows):
    base = os.path.join(sys.argv[2], str(i))
    for n, page in enumerate(row["pages"], 1):
        with open("%s.json.%d" % (base, n), "w") as f:
            json.dump(page, f, indent=2)
        with open("%s.min.json.%d" % (base, n), "w") as f:
            json.dump(page, f, separators=(",", ":"))
    full = len(row["pages"][-1]) == 100
    with open(base + ".asked", "w") as f:
        f.write("".join("per_page=100&page=%d\n" % n for n in range(1, len(row["pages"]) + 1 + full)))
    with open(base + ".name", "w") as f:
        f.write(row["name"])
    with open(base + ".picks", "w") as f:
        f.write(row["picks"] or "")
    with open(base + ".incomplete", "w") as f:
        f.write("yes" if row.get("incomplete") else "")
PY

no_release="Error: no CYFR release is published yet (https://github.com/cyfrworks/cyfr/releases lists them)"
for name_file in "$fixture"/selection/*.name; do
    row="${name_file%.name}"
    name="$(cat "$name_file")"
    picks="$(cat "$row.picks")"
    incomplete="$(cat "$row.incomplete")"
    for listing in "$row.json" "$row.min.json"; do
        rm -f "$fixture/asked"
        cat > "$api_bin/curl" <<CURL
#!/bin/sh
url=\$(for a in "\$@"; do :; done; printf '%s' "\$a")
printf '%s\\n' "\${url#*\\?}" >> "$fixture/asked"
page=\${url##*page=}
if [ -f "$listing.\$page" ]; then cat "$listing.\$page"; else echo '[]'; fi
CURL
        chmod +x "$api_bin/curl"
        if [ -n "$incomplete" ]; then
            run_case "selection: $name ($(basename "$listing")) refuses" fail \
                "PATH='$api_bin:$PATH'
                 unset CYFR_VERSION
                 resolve_version" \
                "Error: the list of releases could not be read completely: it has more than 1000 releases"
        elif [ -n "$picks" ]; then
            run_case "selection: $name ($(basename "$listing"))" ok \
                "PATH='$api_bin:$PATH'
                 unset CYFR_VERSION
                 version=\$(resolve_version) || exit 1
                 printf 'resolved %s\n' \"\$version\"
                 [ \"\$version\" = '$picks' ] && cmp -s '$fixture/asked' '$row.asked'" \
                "resolved $picks"
        else
            run_case "selection: $name ($(basename "$listing")) refuses" fail \
                "PATH='$api_bin:$PATH'
                 unset CYFR_VERSION
                 resolve_version" \
                "$no_release"
        fi
    done
done

# A page is held to the release tags it yields: a later page that yields
# none and is not the empty list refuses, garbled or cut short, and the
# first page's releases are never taken alone; the empty list ends the
# listing.
python3 -I -c 'import json; print(json.dumps([{"tag_name": "2.0.0-alpha.%d" % i, "draft": False, "prerelease": True} for i in range(100)]))' > "$fixture/full-page.json"
later_page_case() {
    printf '%s' "$2" > "$fixture/later-page.json"
    cat > "$api_bin/curl" <<CURL
#!/bin/sh
case "\$*" in
  *page=1) cat "$fixture/full-page.json" ;;
  *) cat "$fixture/later-page.json" ;;
esac
CURL
    chmod +x "$api_bin/curl"
    run_case "$1 on page 2 refuses" fail \
        "PATH='$api_bin:$PATH'
         unset CYFR_VERSION
         resolve_version" \
        "Error: the list of releases could not be read completely: page 2 has no release"
}
later_page_case "[garbage]" '[garbage]'
later_page_case "[{]" '[{]'
later_page_case "an object" '{'
later_page_case "a page cut short before its first release" '[{"url": "https://api.github.com/repos/cyfrworks/cyfr/releases/1", "author": {"lo'
printf '[]' > "$fixture/later-page.json"
run_case "the empty list on page 2 ends the listing" ok \
    "PATH='$api_bin:$PATH'
     unset CYFR_VERSION
     version=\$(resolve_version) || exit 1
     printf 'resolved %s\n' \"\$version\"
     [ \"\$version\" = 2.0.0-alpha.99 ]" \
    "resolved 2.0.0-alpha.99"

# The install says which release it took.
run_case "a release taken from the listing is the newest release" ok \
    "unset CYFR_VERSION; which_release 0.9.1" \
    "the newest release"
run_case "a pre-release taken from the listing says no release is published yet" ok \
    "unset CYFR_VERSION; which_release 0.6.0-alpha.15" \
    "the newest pre-release, since no release that is not a pre-release is published yet"
run_case "a version CYFR_VERSION names says so" ok \
    "CYFR_VERSION=0.6.0-alpha.1; which_release 0.6.0-alpha.1" \
    "the version CYFR_VERSION names"

# CYFR_VERSION names the exact version, a pre-release included, and no
# listing is read: the curl on PATH fails.
printf '#!/bin/sh\nexit 22\n' > "$api_bin/curl"
run_case "CYFR_VERSION names a pre-release exactly" ok \
    "PATH='$api_bin:$PATH'
     CYFR_VERSION=0.6.0-alpha.1
     version=\$(resolve_version) || exit 1
     printf 'resolved %s\n' \"\$version\"
     [ \"\$version\" = 0.6.0-alpha.1 ]" \
    "resolved 0.6.0-alpha.1"

# A destination that the package records name is refused before anything is
# downloaded. A file of the person's own, or none, is installed over.
dests="$fixture/dests"
mkdir -p "$dests/bin" "$dests/records"
printf 'mine' > "$dests/bin/mine"
ln -s "$dests/bin/mine" "$dests/bin/to-mine"
printf '#!/bin/sh\n[ "$1 $2 $3" = "--search -- %s" ]\n' "$dests/bin/owned" > "$dests/records/dpkg-query"
chmod +x "$dests/records/dpkg-query"
printf 'owned' > "$dests/bin/owned"

run_case "a package's cyfr is refused" fail \
    "PATH='$dests/records:'\"\$PATH\"
     resolve_install_target '$dests/bin/owned'" \
    "which a package of this system's installed, and this script does not change it; nothing was installed. Remove that package first, or set CYFR_INSTALL_DIR to another folder."
for dest in mine absent; do
    run_case "a destination of the person's own ($dest) can be replaced" ok \
        "PATH='$dests/records:'\"\$PATH\" CYFR_INSTALL_DIR='$dests/bin'
         [ \"\$(resolve_install_target '$dests/bin/$dest')\" = '$dests/bin/$dest' ]"
done
mkdir "$fixture/bin"
run_case "a relative installation directory is resolved from the working directory" ok \
    "cd '$dests'
     CDPATH='$fixture'
     export CDPATH
     CYFR_INSTALL_DIR=bin
     [ \"\$(resolve_install_target 'bin/mine')\" = '$dests/bin/mine' ]"
ln -s loop "$dests/bin/loop"
run_case "an installation destination with a symlink loop is refused" fail \
    "resolve_install_target '$dests/bin/loop'" \
    "could not resolve the installation path"
gone="$dests/taken-away/cyfr"
ln -s "$gone" "$dests/bin/removed"
run_case "a dangling link names its target and what to do" fail \
    "resolve_install_target '$dests/bin/removed'" \
    "$dests/bin/removed is a link to $gone, whose folder is missing or inaccessible. Remove the link or set CYFR_INSTALL_DIR to another folder."

# A Unix shell on Windows can have a GNU tar on PATH. The ZIP needs
# Windows' tar and Windows paths, and a missing tool must stop discovery.
win="$fixture/windows"
mkdir -p "$win/System32"
windows_shell="uname() { case \"\$1\" in -s) echo MINGW64_NT ;; -m) echo x86_64 ;; esac; }
     SYSTEMROOT='C:/Windows'
     cygpath() { case \"\$1\" in -u) echo '$win' ;; -w) printf 'C:/tmp/%s\\n' \"\${2##*/}\" ;; esac; }"
run_case "missing Windows tar is reported before release discovery" fail \
    "$windows_shell
     resolve_version() { echo 'unexpected release discovery' >&2; return 1; }
     main" \
    "Windows tar.exe is required to extract the release ZIP"
case "$output" in *"unexpected release discovery"*) failures=$((failures + 1)) ;; esac
cat >"$win/System32/tar.exe" <<'TAR'
#!/bin/sh
[ "$#" -eq 4 ] && [ "$1" = -xf ] && [ "$2" = 'C:/tmp/cyfr.zip' ] &&
    [ "$3" = -C ] && [ "$4" = 'C:/tmp/unpacked' ]
TAR
chmod +x "$win/System32/tar.exe"
run_case "a Windows ZIP uses Windows tar and Windows paths" ok \
    "$windows_shell
     unzip() { return 88; }
     extractor=\$(archive_extractor zip)
     extract /tmp/cyfr.zip /tmp/unpacked zip \"\$extractor\""

# A Mac is Apple silicon, asked of the processor (a shell under Rosetta
# reads x86_64 from uname there); an Intel Mac is refused in one sentence.
run_case "an Apple silicon Mac is arm64" ok \
    "sysctl() { [ \"\$1 \$2\" = '-in hw.optional.arm64' ] && echo 1; }
     [ \"\$(detect_mac_arch)\" = arm64 ]"
run_case "an Intel Mac is refused" fail \
    "sysctl() { echo 0; }
     detect_mac_arch" \
    "Error: CYFR runs on Apple silicon Macs, and this Mac has an Intel processor; nothing was installed."
# Asked for a release, the stand-in leaves its mark and fails, so no
# release is ever fetched; the Intel row asserts the mark is not there.
asked="$(mktemp -u)"
run_case "the install on an Intel Mac stops before it asks for any release" fail \
    "uname() { case \"\$1\" in -s) echo Darwin ;; -m) echo x86_64 ;; esac; }
     sysctl() { echo 0; }
     resolve_version() { : > '$asked'; return 1; }
     main" \
    "Error: CYFR runs on Apple silicon Macs, and this Mac has an Intel processor; nothing was installed."
if [ -e "$asked" ]; then
    printf 'FAIL: %s (a release was asked for)\n' "the install on an Intel Mac stops before it asks for any release"
    failures=$((failures + 1))
    rm -f "$asked"
fi
run_case "a Mac that does not answer is refused as an Intel Mac" fail \
    "sysctl() { return 1; }
     detect_mac_arch" \
    "CYFR runs on Apple silicon Macs"

# CYFR_VERSION may carry a leading v, and a version GitHub has no release
# for is refused in one sentence before anything is downloaded: the
# release itself is asked for, never the tag's page, which this curl
# answers 200 for as GitHub does while a tag stands whose release is
# deleted.
status_curl="$fixture/status-bin"
mkdir "$status_curl"
printf '#!/bin/sh\nfor a in "$@"; do :; done\nprintf "%%s\\n" "$a" >> "%s/status.asked"\ncase "$a" in */releases/tag/*) printf 200 ;; *) cat "%s/status.code" ;; esac\n' "$fixture" "$fixture" >"$status_curl/curl"
chmod +x "$status_curl/curl"
printf 200 >"$fixture/status.code"
run_case "CYFR_VERSION's leading v is dropped" ok \
    "PATH='$status_curl:$PATH'
     CYFR_VERSION=v0.6.0-alpha.16
     version=\$(resolve_version) || exit 1
     printf 'resolved %s\n' \"\$version\"
     [ \"\$version\" = 0.6.0-alpha.16 ]" \
    "resolved 0.6.0-alpha.16"
if [ "$(cat "$fixture/status.asked")" != "https://github.com/cyfrworks/cyfr/releases/download/0.6.0-alpha.16/checksums.txt" ]; then
    printf 'FAIL: the release asked for is %s\n' "$(cat "$fixture/status.asked")"
    failures=$((failures + 1))
fi
printf 404 >"$fixture/status.code"
run_case "a version with no release is refused, naming where releases are listed" fail \
    "PATH='$status_curl:$PATH'
     CYFR_VERSION=9.9.9
     resolve_version" \
    "Error: there is no release 9.9.9 of CYFR, so nothing was installed; https://github.com/cyfrworks/cyfr/releases lists them."
run_case "a version whose tag stands and whose release is deleted is refused as one with no release" fail \
    "PATH='$status_curl:$PATH'
     CYFR_VERSION=0.6.0-alpha.15
     resolve_version" \
    "Error: there is no release 0.6.0-alpha.15 of CYFR, so nothing was installed; https://github.com/cyfrworks/cyfr/releases lists them."

rm -f "$fixture/status.asked"
for invalid in latest 01.2.3 1.2.3-rc.01 1.2.3+build v1.2.3-rc/1 '1.2.3
1.2.4'; do
    run_case "invalid CYFR_VERSION is refused before any request ($(printf '%s' "$invalid" | tr '\n' ' '))" fail \
        "PATH='$status_curl:$PATH'
         CYFR_VERSION='$invalid'
         resolve_version" \
        "CYFR_VERSION must be a release version"
done
if [ -e "$fixture/status.asked" ]; then
    printf 'FAIL: invalid CYFR_VERSION made a request\n'
    failures=$((failures + 1))
fi

# The whole install, its downloads and checks stood in for: the cyfr it
# installs is a stand-in that notes each run, whether a terminal was its
# input, and answers folder-holds-cyfr from holds; where up.int is, its
# up is interrupted as Ctrl-C interrupts it, its whole process group
# signalled, and says so a moment later. HOME is a new folder, whose
# .local/bin is the install's, and TMPDIR another; sudo is a stand-in that
# notes its runs and answers sudo.exit. SHELL is none that is known, but where a
# case names one. script_args are the script's own arguments.
fake_cyfr="$fixture/fake-cyfr"
printf '#!/bin/sh\nprintf "%%s\\n" "$*" >> "%s/cyfr.runs"\n[ -t 0 ] && echo "(a terminal)" >> "%s/cyfr.runs"\n[ "$*" = "internal folder-holds-cyfr" ] && cat "%s/holds"\nif [ "$1" = up ] && [ -f "%s/up.int" ]; then\n    trap "sleep 1; echo Interrupted, as cyfr says it.; exit 130" INT\n    kill -INT 0\n    while :; do sleep 1; done\nfi\nexit 0\n' "$fixture" "$fixture" "$fixture" "$fixture" >"$fake_cyfr"
chmod +x "$fake_cyfr"
printf 'old binary' >"$dests/bin/cyfr"
ln "$dests/bin/cyfr" "$dests/bin/old-cyfr"
run_case "a failed staging write leaves the installed binary intact" fail \
    "install() { return 1; }
     install_binary '$fake_cyfr' '$dests/bin/cyfr'"
if [ "$(cat "$dests/bin/cyfr")" != 'old binary' ] || [ -n "$(find "$dests/bin" -name '.cyfr-install.*' -print)" ]; then
    printf 'FAIL: a failed staging write touched the installed binary or left a staging directory\n'
    failures=$((failures + 1))
fi
run_case "a successful installation replaces the binary by rename" ok \
    "install_binary '$fake_cyfr' '$dests/bin/cyfr'
     [ -x '$dests/bin/cyfr' ]
     cmp '$fake_cyfr' '$dests/bin/cyfr'
     [ \"\$(cat '$dests/bin/old-cyfr')\" = 'old binary' ]"

run_case "installation through an existing symlink replaces its binary" ok \
    "CYFR_INSTALL_DIR='$dests/bin'
     target=\$(resolve_install_target '$dests/bin/to-mine')
     install_binary '$fake_cyfr' \"\$target\"
     [ -L '$dests/bin/to-mine' ]
     cmp '$fake_cyfr' '$dests/bin/mine'"

sudo_bin="$fixture/sudo-bin"
mkdir "$sudo_bin"
printf '#!/bin/sh\nprintf "%%s\\n" "$*" >> "%s/sudo.runs"\nexit "$(cat "%s/sudo.exit" 2>/dev/null || echo 0)"\n' "$fixture" "$fixture" >"$sudo_bin/sudo"
chmod +x "$sudo_bin/sudo"
install_case() {
    rm -rf "$fixture/home" "$fixture/tmp" "$fixture/cyfr.runs" "$fixture/sudo.runs" "$fixture/sudo.exit" "$fixture/up.int" "$fixture/verification.runs"
    mkdir "$fixture/home" "$fixture/tmp"
    printf '%s\n' "${holds:-no}" >"$fixture/holds"
    run_case "$1" "$2" "HOME='$fixture/home'
         export TMPDIR='$fixture/tmp'
         PATH='$sudo_bin:/usr/local/bin:/usr/bin:/bin'
         unset CYFR_INSTALL_DIR
         SHELL=
         fail_check=''
         $3
         [ -n \"\${CYFR_VERSION:-}\" ] || resolve_version() { echo 1.2.3; }
         download() { :; }
         verify_signature() { echo signature >> '$fixture/verification.runs'; [ \"\$fail_check\" != signature ]; }
         verify_checksum() { echo checksum >> '$fixture/verification.runs'; [ \"\$fail_check\" != checksum ]; }
         extract() { echo extract >> '$fixture/verification.runs'; }
         install_binary() { cp '$fake_cyfr' \"\$2\"; }
         main ${script_args:-}" "$4"
}
bin="$fixture/home/.local/bin"
# What the open terminal is given to paste.
here='export PATH="$HOME/.local/bin:$PATH"'
runs() { cat "$fixture/$1.runs" 2>/dev/null; }

# With no terminal, under dash, the install ends on its last line, names
# what sets CYFR up, runs nothing of cyfr's but the question, and exits 0.
runner=notty
install_case "with no terminal it ends naming cyfr up, and exits 0" ok "" \
    "cyfr v1.2.3 installed successfully to $bin/cyfr

Next, at a terminal, to set up CYFR and start it, paste this:
  $here && cyfr up"
if [ "$(runs cyfr)" != "internal folder-holds-cyfr" ] || [ -n "$(runs sudo)" ]; then
    printf 'FAIL: with no terminal cyfr ran as\n%s\nand sudo as\n%s\n' "$(runs cyfr)" "$(runs sudo)"
    failures=$((failures + 1))
fi
if [ "$(runs verification)" != "signature
checksum
extract" ]; then
    printf 'FAIL: installation did not verify signature and checksum before extracting, in order\n%s\n' "$(runs verification)"
    failures=$((failures + 1))
fi
for check in signature checksum; do
    install_case "a failed $check stops the installation before extraction" fail "fail_check=$check" ""
    expected=signature
    if [ "$check" = checksum ]; then
        expected="signature
checksum"
    fi
    if [ "$(runs verification)" != "$expected" ] || [ -e "$bin/cyfr" ] || [ -n "$(runs cyfr)" ]; then
        printf 'FAIL: installation went on after %s failed\n' "$check"
        failures=$((failures + 1))
    fi
done
script_args="--enterprise --no-pull" install_case "with no terminal its line names the script's arguments" ok "" \
    "Next, at a terminal, to set up CYFR and start it, paste this:
  $here && cyfr up --enterprise --no-pull"
run_case "has_tty answers no terminal under dash and ends nothing" ok \
    "has_tty && exit 1
     echo after" \
    "after"
# With no terminal, on Ubuntu 26.04, a missing cosign is refused, showing
# the commands that install it before sigstore's page.
cosign_install_lines="  sudo apt-get update
  sudo apt-get install -y -o DPkg::Lock::Timeout=-1 cosign"
run_case "with no terminal, on Ubuntu 26.04, a missing cosign is refused, showing the commands that install it" fail \
    "PATH='/nonexistent'
     ubuntu_2604() { return 0; }
     verify_signature '$fixture' '$bundle_url' 1.2.3" \
    "Error: cosign is required to verify that checksums.txt is the release workflow's — refusing to install.
These commands install it, then run the install again:
$cosign_install_lines
Install cosign (https://docs.sigstore.dev/cosign/system_config/installation/)."
run_case "on macOS a missing cosign is refused, showing Homebrew's command" fail \
    "PATH='/nonexistent'
     ubuntu_2604() { return 1; }
     uname() { echo Darwin; }
     verify_signature '$fixture' '$bundle_url' 1.2.3" \
    "refusing to install.
This command installs it, then run the install again:
  brew install cosign
Install cosign (https://docs.sigstore.dev/cosign/system_config/installation/)."
run_case "elsewhere a missing cosign is refused, naming sigstore's page alone" fail \
    "PATH='/nonexistent'
     ubuntu_2604() { return 1; }
     uname() { echo Linux; }
     verify_signature '$fixture' '$bundle_url' 1.2.3" \
    "refusing to install.
Install cosign (https://docs.sigstore.dev/cosign/system_config/installation/)."

# On Ubuntu 26.04 at a terminal, a missing cosign is installed with a
# notice, asking nothing of the script's own: what is installed and why,
# the commands, then, where sudo asks, whose password and that Ctrl-C at
# its prompt stops with nothing installed; sudo runs the two commands. A
# cosign still missing after them is refused as above. Ctrl-C at sudo's
# prompt ends the install, exit 130, saying nothing was installed.
runner=tty
cosign_sudo="sudo() {
         printf '%s\\n' \"\$*\" >> '$fixture/sudo.runs'
         [ \"\$1\" = -n ] && return 1
         [ -f '$fixture/sudo.int' ] && kill -INT \$\$
         return 0
     }
     PATH='/nonexistent'
     ubuntu_2604() { return 0; }"
rm -f "$fixture/sudo.runs" "$fixture/sudo.int"
run_case "at a terminal on Ubuntu 26.04 a missing cosign is installed with a notice, asking nothing" fail \
    "$cosign_sudo
     verify_signature '$fixture' '$bundle_url' 1.2.3" \
    "cosign verifies this release, and this machine lacks it. Installing it with these commands, as root:
$cosign_install_lines
Ubuntu will now ask for your password: the one you log in to this machine with.
Ctrl-C at its prompt stops here, and nothing is installed.
Error: cosign is required"
case "$output" in
    *"[y/N]"* | *"Install cosign?"*)
        printf 'FAIL: the cosign step asks a question:\n%s\n' "$output"
        failures=$((failures + 1)) ;;
esac
if [ "$(cat "$fixture/sudo.runs" 2>/dev/null)" != "-n true
apt-get update
apt-get install -y -o DPkg::Lock::Timeout=-1 cosign" ]; then
    printf 'FAIL: installing cosign, sudo ran as\n%s\n' "$(cat "$fixture/sudo.runs" 2>/dev/null)"
    failures=$((failures + 1))
fi
rm -f "$fixture/sudo.runs"
: >"$fixture/sudo.int"
run_case "Ctrl-C at sudo's prompt for cosign ends the install with nothing installed" 130 \
    "$cosign_sudo
     verify_signature '$fixture' '$bundle_url' 1.2.3
     echo went on" \
    "Interrupted; cosign was not installed, and nothing else was."
case "$output" in
    *"went on"* | *"Error:"*)
        printf 'FAIL: after Ctrl-C at sudo'"'"'s prompt for cosign the install went on:\n%s\n' "$output"
        failures=$((failures + 1)) ;;
esac
rm -f "$fixture/sudo.runs" "$fixture/sudo.int"
# Ctrl-C while apt installs, cosign then there, says it was installed.
mkdir -p "$fixture/cosign-late"
printf '#!/bin/sh\n' > "$fixture/cosign-late/cosign"
chmod +x "$fixture/cosign-late/cosign"
run_case "Ctrl-C while apt installs cosign says what is so after it" 130 \
    "sudo() {
         [ \"\$1\" = -n ] && return 1
         [ \"\$2\" = install ] || return 0
         PATH='$fixture/cosign-late'
         kill -INT \$\$
     }
     PATH='/nonexistent'
     ubuntu_2604() { return 0; }
     verify_signature '$fixture' '$bundle_url' 1.2.3" \
    "Interrupted; cosign was installed, and nothing else was."
rm -rf "$fixture/cosign-late"
# Without sudo, at a terminal on Ubuntu 26.04, nothing is said of a
# password: the refusal shows the commands.
run_case "without sudo a missing cosign is refused at once, showing the commands" fail \
    "PATH='/nonexistent'
     ubuntu_2604() { return 0; }
     verify_signature '$fixture' '$bundle_url' 1.2.3" \
    "Error: cosign is required to verify that checksums.txt is the release workflow's — refusing to install.
These commands install it, then run the install again:
$cosign_install_lines"
case "$output" in
    *"password"* | *"Installing it"*)
        printf 'FAIL: without sudo the cosign step spoke of installing it:\n%s\n' "$output"
        failures=$((failures + 1)) ;;
esac
runner=notty
printf 404 >"$fixture/status.code"
install_case "a version with no release installs nothing" fail \
    "CYFR_VERSION=9.9.9
     PATH='$status_curl:'\"\$PATH\"" \
    "Error: there is no release 9.9.9 of CYFR, so nothing was installed"
if [ -e "$bin/cyfr" ]; then
    printf 'FAIL: a version with no release installed cyfr\n'
    failures=$((failures + 1))
fi

# On a terminal, where the folder holds no CYFR, the install's last step
# is cyfr up on that terminal, asked nothing of the script's own first.
runner=tty
install_case "on a terminal it runs cyfr up" ok "" \
    "cyfr v1.2.3 installed successfully to $bin/cyfr

Setting up CYFR: cyfr up


To use cyfr in this terminal, paste this:
  $here"
if [ "$(runs cyfr)" != "internal folder-holds-cyfr
up
(a terminal)" ]; then
    printf 'FAIL: on a terminal cyfr ran as\n%s\n' "$(runs cyfr)"
    failures=$((failures + 1))
fi
script_args="--enterprise --no-pull" install_case "on a terminal cyfr up takes the script's arguments, in order" ok "" \
    "Setting up CYFR: cyfr up --enterprise --no-pull"
if [ "$(runs cyfr)" != "internal folder-holds-cyfr
up --enterprise --no-pull
(a terminal)" ]; then
    printf 'FAIL: given arguments, cyfr ran as\n%s\n' "$(runs cyfr)"
    failures=$((failures + 1))
fi
install_case "with its output in a file it runs no cyfr up and names it" ok \
    "exec >'$fixture/install.log'" ""
if [ "$(runs cyfr)" != "internal folder-holds-cyfr" ] || [ "$(tail -n 1 "$fixture/install.log")" != "  $here && cyfr up" ]; then
    printf 'FAIL: with its output in a file, cyfr ran as\n%s\nand the file ends\n%s\n' "$(runs cyfr)" "$(tail -n 2 "$fixture/install.log")"
    failures=$((failures + 1))
fi
install_case "Ctrl-C during cyfr up waits for cyfr's words, and exits as it does" 130 \
    ": >'$fixture/up.int'" \
    "Interrupted, as cyfr says it."
if [ "$(printf '%s\n' "$output" | tail -n 4)" != "Interrupted, as cyfr says it.

To use cyfr in this terminal, paste this:
  $here" ] || [ -n "$(ls -A "$fixture/tmp")" ]; then
    printf 'FAIL: after Ctrl-C during cyfr up the install printed\n%s\nand left in its temporary folder: %s\n' "$output" "$(ls -A "$fixture/tmp")"
    failures=$((failures + 1))
fi
holds=yes install_case "where a CYFR is set up it names cyfr update, to the release installed, and runs nothing" ok "" \
    "CYFR is set up on this computer. To update it to this release and start it, paste this:
  $here && cyfr update --version 1.2.3"
if [ "$(runs cyfr)" != "internal folder-holds-cyfr" ]; then
    printf 'FAIL: over a CYFR, cyfr ran as\n%s\n' "$(runs cyfr)"
    failures=$((failures + 1))
fi

# What a person installs is theirs: nothing is put where everybody on the computer
# would find it, whatever is there.
if [ -n "$(runs sudo)" ]; then
    printf 'FAIL: a cyfr in a person'"'"'s home had sudo run\n%s\n' "$(runs sudo)"
    failures=$((failures + 1))
fi
run_case "cyfr goes to ~/.local/bin on every system, whoever may write elsewhere" ok \
    "HOME='$fixture/home'
     unset CYFR_INSTALL_DIR
     [ \"\$(resolve_install_dir)\" = '$bin' ]"
# Another that the PATH finds stays as it is, and is told of: one for everybody
# that is a program, and one that an earlier install linked into somebody's home.
everybody="$fixture/everybody"
for kind in program link; do
    rm -rf "$everybody"
    mkdir -p "$everybody" "$fixture/other-home"
    printf '#!/bin/sh\n# the other\n' >"$fixture/other-home/cyfr"
    chmod +x "$fixture/other-home/cyfr"
    if [ "$kind" = link ]; then ln -s "$fixture/other-home/cyfr" "$everybody/cyfr"; else cp "$fixture/other-home/cyfr" "$everybody/cyfr"; fi
    before="$(ls -l "$everybody")"
    install_case "a cyfr that is there for everybody, a $kind, stays and is told of" ok \
        "PATH='$everybody:'\"\$PATH\"" \
        "Another cyfr is already at $everybody/cyfr. It stays as it is."
    if [ "$(ls -l "$everybody")" != "$before" ] || ! grep -q 'the other' "$everybody/cyfr" || [ -n "$(runs sudo)" ] ||
        [ "$(printf '%s\n' "$output" | tail -n 1)" != "  $here" ]; then
        printf 'FAIL: the cyfr for everybody, a %s, is changed, or the one installed is not found: %s; sudo ran as %s\n%s\n' "$kind" "$(ls -l "$everybody")" "$(runs sudo)" "$output"
        failures=$((failures + 1))
    fi
done
# Where no folder was named, a link that leads out of the person's home is not
# followed: what is there may be everybody's. One within it is their own.
for leads in cyfr folder; do
    rm -rf "$everybody"
    mkdir "$everybody"
    printf 'everybody' >"$everybody/cyfr"
    if [ "$leads" = cyfr ]; then at=/cyfr link="mkdir -p '$bin'; ln -s '$everybody/cyfr' '$bin/cyfr'"; else at="" link="mkdir -p '$fixture/home/.local'; ln -s '$everybody' '$bin'"; fi
    install_case "a default place that leads out of the home ($leads) is refused before anything is downloaded" fail "$link" \
        "Error: $bin$at leads to $everybody$at, which is not in your home folder; nothing was installed. Remove that link, or set CYFR_INSTALL_DIR to the folder you want."
    if [ "$(cat "$everybody/cyfr")" != everybody ] || [ -n "$(runs sudo)" ] || [ -n "$(runs verification)" ]; then
        printf 'FAIL: what a link out of the home leads to is touched: %s\n' "$(ls -l "$everybody")"
        failures=$((failures + 1))
    fi
done
# Nothing is made out there either, where the folder has no bin yet, or is itself
# not there.
for leads in there gone; do
    rm -rf "$everybody"
    [ "$leads" = gone ] || mkdir "$everybody"
    install_case "a ~/.local that leads out of the home ($leads) is refused before anything is made" fail "ln -s '$everybody' '$fixture/home/.local'" \
        "Error: $bin leads to $everybody, which is not in your home folder; nothing was installed. Remove that link, or set CYFR_INSTALL_DIR to the folder you want."
    if [ -n "$(ls -A "$everybody" 2>/dev/null)" ] || { [ "$leads" = gone ] && [ -e "$everybody" ]; } || [ -n "$(runs verification)" ]; then
        printf 'FAIL: something is made where a ~/.local out of the home leads to: %s\n' "$(ls -lA "$everybody")"
        failures=$((failures + 1))
    fi
done
install_case "a folder that the person named is made, also out of their home" ok "mkdir '$everybody'; ln -s '$everybody' '$fixture/home/mine'; CYFR_INSTALL_DIR='$fixture/home/mine/bin'" \
    "cyfr v1.2.3 installed successfully to $fixture/home/mine/bin/cyfr"
install_case "a link within the home is followed" ok "mkdir -p '$bin' '$fixture/home/tools'; ln -s ../../tools/cyfr '$bin/cyfr'" \
    "cyfr v1.2.3 installed successfully to $bin/cyfr"
if ! [ -L "$bin/cyfr" ] || ! [ -x "$fixture/home/tools/cyfr" ]; then
    printf 'FAIL: a link within the home is not followed\n%s\n' "$output"
    failures=$((failures + 1))
fi
rm -rf "$everybody"
# One that is found by its name needs nothing: by its folder, or by a link of the
# person's own.
rm -rf "$everybody"
mkdir "$everybody"
ln -s "$bin/cyfr" "$everybody/cyfr"
for folder in "$bin" "$everybody"; do
    install_case "a cyfr that is found by its name asks nothing (${folder##*/})" ok \
        "SHELL=/bin/bash PATH='$folder:'\"\$PATH\"" \
        "cyfr v1.2.3 installed successfully to $bin/cyfr

Setting up CYFR: cyfr up"
    case "$output" in
        *PATH* | *paste*)
            printf 'FAIL: a cyfr that is found by its name is asked about:\n%s\n' "$output"
            failures=$((failures + 1)) ;;
    esac
done

# --- a person's own shell file ---

# shell_case DESC SHELL FILE TYPED SNIPPET: an install for a person of that shell,
# who types TYPED at its question. kept is what their file had.
mark="# added by the CYFR installer"
shell_case() {
    typed="$4" install_case "$1" ok \
        "SHELL=/usr/bin/$2
         unset ZDOTDIR XDG_CONFIG_HOME
         ${kept+mkdir -p \"\$(dirname \"\$HOME/$3\")\"; printf '$kept' >\"\$HOME/$3\"}
         ${5:-:}" "${6:-}"
}
# holds FILE TEXT: FILE of the home has exactly TEXT.
holds_exactly() {
    if [ "$(cat "$fixture/home/$1" 2>/dev/null; echo .)" != "$2." ]; then
        printf 'FAIL: %s: %s has\n%s\nand not\n%s\n' "$desc" "$1" "$(cat "$fixture/home/$1" 2>&1)" "$2"
        failures=$((failures + 1))
    fi
}
fish_here='set -gx PATH "$HOME/.local/bin" $PATH'
for it in "bash .bashrc" "zsh .zshrc" "fish .config/fish/config.fish"; do
    shell="${it%% *}" file="${it#* }"
    line="$here"
    [ "$shell" != fish ] || line="$fish_here"
    for typed_yes in "
" "y
" "Yes
"; do
        kept='mine\n'
        shell_case "$shell: one question, and yes by its key, a letter or the word" "$shell" "$file" "$typed_yes" "" "To use cyfr in this terminal, paste this:
  $line"
        holds_exactly "$file" "mine
$line $mark
"
        if [ "$(printf '%s\n' "$output" | grep -c 'Add cyfr to your PATH? \[Y/n\]')" != 1 ] || ! printf '%s\n' "$output" | grep -qF "Added to ~/$file, for every new terminal." ||
            [ "$(printf '%s\n' "$output" | tail -n 1)" != "  $line" ]; then
            printf 'FAIL: %s is asked and told\n%s\n' "$shell" "$output"
            failures=$((failures + 1))
        fi
    done
    shell_case "$shell: no leaves the file as it is" "$shell" "$file" "n
" "" "  $line"
    holds_exactly "$file" "mine
"
    shell_case "$shell: no answer is no" "$shell" "$file" "" "" "  $line"
    holds_exactly "$file" "mine
"
    unset kept
    shell_case "$shell: a file that is not there is made" "$shell" "$file" "
"
    holds_exactly "$file" "$line $mark
"
    kept='no end'
    shell_case "$shell: a last line without an end keeps to itself" "$shell" "$file" "
"
    holds_exactly "$file" "no end
$line $mark
"
    # Installed again, from a terminal that is older than the line.
    kept="mine\\n$line $mark\\n"
    shell_case "$shell: a line that is there is not asked about, nor written again" "$shell" "$file" "
" "" "  $line"
    holds_exactly "$file" "mine
$line $mark
"
    case "$output" in
        *'[Y/n]'*)
            printf 'FAIL: %s is asked about a line that is there\n' "$shell"
            failures=$((failures + 1)) ;;
    esac
    runner=notty
    kept='mine\n'
    shell_case "$shell: with no terminal nothing is asked or changed, and both lines are printed" "$shell" "$file" "" "" \
        "To add cyfr to your PATH:
  echo '$line $mark' >> ~/$file

Next, at a terminal, to set up CYFR and start it, paste this:
  $line$([ "$shell" = fish ] && printf '; and ' || printf ' && ')cyfr up"
    holds_exactly "$file" "mine
"
    runner=tty
done
unset kept
# On a Mac each new terminal of bash's is a login.
for has in .profile .bash_login .bash_profile; do
    kept='mine\n'
    shell_case "on a Mac bash reads $has" bash "$has" "
" "detect_os() { echo darwin; }; detect_mac_arch() { echo arm64; }"
    holds_exactly "$has" "mine
$here $mark
"
done
unset kept
shell_case "zsh's own folder is where its file is" zsh .zshrc "
" "ZDOTDIR=\"\$HOME/z\"; mkdir -p \"\$ZDOTDIR\""
holds_exactly z/.zshrc "$here $mark
"
# What is printed goes into that very file as it is pasted, whatever it is called.
runner=notty
shell_case "a shell file whose name has more than letters is printed so that it can be pasted" zsh .zshrc "" \
    "ZDOTDIR=\"\$HOME/it's a shell config\"; mkdir -p \"\$ZDOTDIR\"" "To add cyfr to your PATH:"
runner=tty
pasted="$(printf '%s\n' "$output" | sed -n "s/^  \\(echo .* >> .*\\)/\\1/p")"
for shell in sh bash zsh fish; do
    command -v "$shell" >/dev/null 2>&1 || continue
    rm -f "$fixture/home/it's a shell config/.zshrc"
    (cd "$fixture/tmp" && HOME="$fixture/home" "$shell" -c "$pasted") || true
    desc="the printed line, pasted into $shell"
    holds_exactly "it's a shell config/.zshrc" "$here $mark
"
done
# A file that is a link stays one, and one that cannot be written is told of.
shell_case "a shell file that is a link stays one" bash .bashrc "
" "mkdir \"\$HOME/dots\"; echo mine >\"\$HOME/dots/bashrc\"; ln -s dots/bashrc \"\$HOME/.bashrc\""
[ -L "$fixture/home/.bashrc" ] || { printf 'FAIL: the link .bashrc is replaced\n'; failures=$((failures + 1)); }
holds_exactly dots/bashrc "mine
$here $mark
"
if [ "$(id -u)" != 0 ]; then
    shell_case "a file that cannot be written is told of, with the line" bash .bashrc "
" "echo mine >\"\$HOME/.bashrc\"; chmod 400 \"\$HOME/.bashrc\"" "~/.bashrc couldn't be changed. To add it yourself:
  echo '$here $mark' >> ~/.bashrc"
fi
# A folder whose name a shell would read otherwise is put into no line.
rm -rf "$fixture/home"
mkdir "$fixture/home"
run_case "a folder that no line can have as it stands" ok \
    "HOME='$fixture/home'
     SHELL=/bin/bash here=
     add_to_path \"\$HOME/it's \\\$mine\"
     [ -z \"\$here\" ]" \
    "cyfr is not on your PATH. Run it as $fixture/home/it's \$mine/cyfr."
holds_exactly .bashrc ""
# cyfr uninstall takes the line away by its end.
if ! grep -qF "\"$mark\"" "$REPO_ROOT/apps/codex/cmd/shellpath.go"; then
    printf 'FAIL: cyfr uninstall does not know "%s"\n' "$mark"
    failures=$((failures + 1))
fi
# A sudo that will ask is announced before it asks, in cyfr's own words
# (apps/codex/cmd/prerequisites.go holds each), naming Ubuntu on Ubuntu
# 26.04 alone; one that asks nothing is not announced.
ubuntu_words="Ubuntu will now ask for your password: the one you log in to this machine with."
other_words="This machine will now ask for your password: the one you log in to it with."
for words in "$ubuntu_words" "$other_words"; do
    if ! grep -qF "\"$words\"" "$REPO_ROOT/apps/codex/cmd/prerequisites.go"; then
        printf 'FAIL: cyfr no longer says "%s" before its own sudo\n' "$words"
        failures=$((failures + 1))
    fi
done
for it in "0 1 $ubuntu_words" "1 1 $other_words" "0 0 "; do
    read -r is_other asks words <<WORDS
$it
WORDS
    run_case "a sudo that asks is announced, and by the system's name on Ubuntu 26.04 (${words:-one that asks nothing})" ok \
        "PATH='$sudo_bin:/usr/bin:/bin'
         printf '$asks' >'$fixture/sudo.exit'
         ubuntu_2604() { return $is_other; }
         say_password
         printf 'said\\n'" \
        "${words:+$words
}said"
    case "$asks$output" in
        0*password*)
            printf 'FAIL: a sudo that asks nothing is announced:\n%s\n' "$output"
            failures=$((failures + 1)) ;;
    esac
done
rm -f "$fixture/sudo.exit"
runner=sh

if [ "$failures" -gt 0 ]; then
    printf '\n%s test(s) failed\n' "$failures" >&2
    exit 1
fi

printf '\nAll install.sh verification tests passed\n'

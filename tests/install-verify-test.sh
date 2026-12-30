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
        tty) output="$(script -qec "dash $fixture/case.sh" /dev/null 2>&1 </dev/null)" ;;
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
                "Error: the release listing could not be read whole: it holds more than 1000 releases"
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
        "Error: the release listing could not be read whole: page 2 holds no release"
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

# check_path says nothing when cyfr is on PATH. Off PATH, with no link to
# make, it names the whole path, and never a line to type into the shell.
run_case "a directory on PATH needs no word" ok \
    "out=\$(PATH=\"/opt/cyfr-test:\$PATH\" check_path /opt/cyfr-test)
     [ -z \"\$out\" ]"

run_case "off PATH with no link, it names the path to run" ok \
    "CYFR_INSTALL_DIR=/opt/cyfr-test
     out=\$(check_path /opt/cyfr-test) && exit 1
     printf '%s\n' \"\$out\"
     case \"\$out\" in *'export PATH'*) exit 1 ;; esac" \
    "cyfr is not on your PATH.
Run it as /opt/cyfr-test/cyfr."

# A destination that is, or links into, a cyfr inside an installed app is
# refused before anything is downloaded, on each system and by each way an
# app is installed there, and so is a file the package records name. A file
# of the person's own, or none, is installed over.
dests="$fixture/dests"
mkdir -p "$dests/CYFR.app/Contents/Resources" "$dests/Caskroom/cyfr/1.0.0" "$dests/bin" "$dests/records"
printf 'app' > "$dests/CYFR.app/Contents/Resources/cyfr"
printf 'cask' > "$dests/Caskroom/cyfr/1.0.0/cyfr"
printf 'mine' > "$dests/bin/mine"
ln -s "$dests/CYFR.app/Contents/Resources/cyfr" "$dests/bin/to-app"
ln -s "../Caskroom/cyfr/1.0.0/cyfr" "$dests/bin/to-cask"
ln -s "to-app" "$dests/bin/to-link-to-app"
ln -s "$dests/bin/mine" "$dests/bin/to-mine"
printf '#!/bin/sh\n[ "$1 $2 $3" = "--search -- %s" ]\n' "$dests/bin/owned" > "$dests/records/dpkg-query"
chmod +x "$dests/records/dpkg-query"
printf 'owned' > "$dests/bin/owned"

ln -s "$dests/CYFR.app/Contents/Resources" "$dests/to-resources"
ln -s "../CYFR.app/Contents" "$dests/bin/to-contents"
for dest in to-app to-cask to-link-to-app ../to-resources/cyfr to-contents/Resources/cyfr to-contents/Resources/absent; do
    run_case "a link into an app's cyfr ($dest) is refused" fail \
        "resolve_install_target '$dests/bin/$dest'" \
        "inside an installed app, which this script does not change; nothing was installed. Remove that app first, or set CYFR_INSTALL_DIR to another folder."
done
run_case "a package's cyfr is refused" fail \
    "PATH='$dests/records:'\"\$PATH\"
     resolve_install_target '$dests/bin/owned'" \
    "which a package of this system's installed, and this script does not change it; nothing was installed. Remove that package first, or set CYFR_INSTALL_DIR to another folder."
for dest in mine absent; do
    run_case "a destination of the person's own ($dest) can be replaced" ok \
        "PATH='$dests/records:'\"\$PATH\"
         [ \"\$(resolve_install_target '$dests/bin/$dest')\" = '$dests/bin/$dest' ]"
done
mkdir "$fixture/bin"
run_case "a relative installation directory is resolved from the working directory" ok \
    "cd '$dests'
     CDPATH='$fixture'
     export CDPATH
     [ \"\$(resolve_install_target 'bin/mine')\" = '$dests/bin/mine' ]"
ln -s loop "$dests/bin/loop"
run_case "an installation destination with a symlink loop is refused" fail \
    "resolve_install_target '$dests/bin/loop'" \
    "could not resolve the installation path"
gone="$dests/Removed.app/Contents/Resources/cyfr"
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
# notes its runs and answers sudo.exit. script_args are the script's own
# arguments.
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
    "target=\$(resolve_install_target '$dests/bin/to-mine')
     install_binary '$fake_cyfr' \"\$target\"
     [ -L '$dests/bin/to-mine' ]
     cmp '$fake_cyfr' '$dests/bin/mine'"

sudo_bin="$fixture/sudo-bin"
mkdir "$sudo_bin"
printf '#!/bin/sh\nprintf "%%s\\n" "$*" >> "%s/sudo.runs"\n[ -f "%s/sudo.int" ] && kill -INT "$PPID"\nexit "$(cat "%s/sudo.exit" 2>/dev/null || echo 0)"\n' "$fixture" "$fixture" "$fixture" >"$sudo_bin/sudo"
chmod +x "$sudo_bin/sudo"
install_case() {
    rm -rf "$fixture/home" "$fixture/tmp" "$fixture/cyfr.runs" "$fixture/sudo.runs" "$fixture/sudo.exit" "$fixture/sudo.int" "$fixture/up.int" "$fixture/verification.runs"
    mkdir "$fixture/home" "$fixture/tmp"
    printf '%s\n' "${holds:-no}" >"$fixture/holds"
    run_case "$1" "$2" "HOME='$fixture/home'
         export TMPDIR='$fixture/tmp'
         PATH='$sudo_bin:/usr/local/bin:/usr/bin:/bin'
         unset CYFR_INSTALL_DIR
         fail_check=''
         $3
         [ -n \"\${CYFR_VERSION:-}\" ] || resolve_version() { echo 1.2.3; }
         download() { :; }
         verify_signature() { echo signature >> '$fixture/verification.runs'; [ \"\$fail_check\" != signature ]; }
         verify_checksum() { echo checksum >> '$fixture/verification.runs'; [ \"\$fail_check\" != checksum ]; }
         extract() { echo extract >> '$fixture/verification.runs'; }
         resolve_install_dir() { mkdir -p \"\$HOME/.local/bin\"; echo \"\$HOME/.local/bin\"; }
         install_binary() { cp '$fake_cyfr' \"\$2\"; }
         main ${script_args:-}" "$4"
}
bin="$fixture/home/.local/bin"
runs() { cat "$fixture/$1.runs" 2>/dev/null; }

# With no terminal, under dash, the install ends on its last line, names
# cyfr up by the path it is installed at, says cyfr is off PATH, runs
# nothing of cyfr's but the question, links nothing, and exits 0.
runner=notty
install_case "with no terminal it ends naming cyfr up, and exits 0" ok "" \
    "cyfr is not on your PATH.
Run it as $bin/cyfr.

Next: at a terminal, run $bin/cyfr up to set CYFR up and start it."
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
    "Next: at a terminal, run $bin/cyfr up --enterprise --no-pull to set CYFR up and start it."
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

Linking cyfr into /usr/local/bin, which is on your PATH, with sudo:
  sudo ln -sf $bin/cyfr /usr/local/bin/cyfr
Linked /usr/local/bin/cyfr to $bin/cyfr, so cyfr is on your PATH.

Setting CYFR up: cyfr up"
if [ "$(runs cyfr)" != "internal folder-holds-cyfr
up
(a terminal)" ]; then
    printf 'FAIL: on a terminal cyfr ran as\n%s\n' "$(runs cyfr)"
    failures=$((failures + 1))
fi
script_args="--enterprise --no-pull" install_case "on a terminal cyfr up takes the script's arguments, in order" ok "" \
    "Setting CYFR up: cyfr up --enterprise --no-pull"
if [ "$(runs cyfr)" != "internal folder-holds-cyfr
up --enterprise --no-pull
(a terminal)" ]; then
    printf 'FAIL: given arguments, cyfr ran as\n%s\n' "$(runs cyfr)"
    failures=$((failures + 1))
fi
install_case "with its output in a file it runs no cyfr up and names it" ok \
    "exec >'$fixture/install.log'" ""
if [ "$(runs cyfr)" != "internal folder-holds-cyfr" ] || ! grep -q "^Next: at a terminal, run cyfr up to set CYFR up and start it.$" "$fixture/install.log"; then
    printf 'FAIL: with its output in a file, cyfr ran as\n%s\nand the file ends\n%s\n' "$(runs cyfr)" "$(tail -n 2 "$fixture/install.log")"
    failures=$((failures + 1))
fi
install_case "Ctrl-C during cyfr up waits for cyfr, whose words come last, and exits as it does" 130 \
    ": >'$fixture/up.int'" \
    "Interrupted, as cyfr says it."
if [ "$(printf '%s\n' "$output" | tail -n 1)" != "Interrupted, as cyfr says it." ] || [ -n "$(ls -A "$fixture/tmp")" ]; then
    printf 'FAIL: after Ctrl-C during cyfr up the install printed\n%s\nand left in its temporary folder: %s\n' "$output" "$(ls -A "$fixture/tmp")"
    failures=$((failures + 1))
fi
holds=yes install_case "where a CYFR is set up it names cyfr up and runs nothing" ok "" \
    "CYFR is set up on this computer: cyfr up starts it."
if [ "$(runs cyfr)" != "internal folder-holds-cyfr" ]; then
    printf 'FAIL: over a CYFR, cyfr ran as\n%s\n' "$(runs cyfr)"
    failures=$((failures + 1))
fi

# Where /usr/local/bin/cyfr already leads to the installed file, as an
# earlier install linked it, nothing is asked and cyfr goes by its name.
install_case "a link already in place is not asked for again" ok \
    "readlink() { [ \"\$1\" = /usr/local/bin/cyfr ] && echo \"\$HOME/.local/bin/cyfr\"; }" \
    "cyfr v1.2.3 installed successfully to $bin/cyfr

Setting CYFR up: cyfr up"
if [ -n "$(runs sudo)" ]; then
    printf 'FAIL: with the link in place sudo ran as\n%s\n' "$(runs sudo)"
    failures=$((failures + 1))
fi

# A refused password for the link leaves cyfr off PATH, said so, with its
# full path, and where a login puts ~/.local/bin on PATH, that a new login
# finds it; Ctrl-C at the password ends the install, saying cyfr is
# installed and where.
link_refused='printf 1 >"'"$fixture"'/sudo.exit"'
install_case "a refused link names cyfr by its full path" ok "$link_refused" \
    "cyfr is not on your PATH.
Run it as $bin/cyfr.

Setting CYFR up: $bin/cyfr up"
install_case "a refused link where a login reads ~/.local/bin says a new login finds it" ok \
    "$link_refused
     printf 'PATH=\"\$HOME/.local/bin:\$PATH\"\\n' >\"\$HOME/.profile\"" \
    "cyfr is not on your PATH.
Run it as $bin/cyfr; after you log in again, cyfr is found by its name."
# A sudo that will ask is announced before it asks, in cyfr's own words
# (apps/codex/cmd/prerequisites.go holds each), naming Ubuntu on Ubuntu
# 26.04 alone; one that asks nothing is not announced (above).
ubuntu_words="Ubuntu will now ask for your password: the one you log in to this machine with."
other_words="This machine will now ask for your password: the one you log in to it with."
for words in "$ubuntu_words" "$other_words"; do
    if ! grep -qF "\"$words\"" "$REPO_ROOT/apps/codex/cmd/prerequisites.go"; then
        printf 'FAIL: cyfr no longer says "%s" before its own sudo\n' "$words"
        failures=$((failures + 1))
    fi
done
install_case "a sudo that asks is announced first, naming Ubuntu on Ubuntu 26.04" ok \
    "$link_refused
     ubuntu_2604() { return 0; }" \
    "  sudo ln -sf $bin/cyfr /usr/local/bin/cyfr
$ubuntu_words
"
install_case "a sudo that asks is announced first, naming no system elsewhere" ok \
    "$link_refused
     ubuntu_2604() { return 1; }" \
    "  sudo ln -sf $bin/cyfr /usr/local/bin/cyfr
$other_words
"
if [ "$(runs sudo)" != "-n true
ln -sf $bin/cyfr /usr/local/bin/cyfr" ]; then
    printf 'FAIL: announcing the link'"'"'s password, sudo ran as\n%s\n' "$(runs sudo)"
    failures=$((failures + 1))
fi
script_args="--enterprise --no-pull" install_case "Ctrl-C at the link's password says cyfr is installed and where, and names the cyfr up that goes on" 130 \
    ": >'$fixture/sudo.int'
     $link_refused" \
    "Interrupted. cyfr is installed as $bin/cyfr, and is not on your PATH; nothing else was done.
Next: run $bin/cyfr up --enterprise --no-pull to set CYFR up or start it."
holds=yes install_case "Ctrl-C at the link's password where CYFR's folder holds a CYFR says nothing of setting it up" 130 \
    ": >'$fixture/sudo.int'
     $link_refused" \
    "Interrupted. cyfr is installed as $bin/cyfr, and is not on your PATH; nothing else was done.
Next: run $bin/cyfr up to set CYFR up or start it."
case "$output" in
    *"not set up"*)
        printf 'FAIL: over a CYFR, Ctrl-C at the link'"'"'s password said\n%s\n' "$output"
        failures=$((failures + 1))
        ;;
esac
if [ "$(runs cyfr)" != "" ]; then
    printf 'FAIL: after Ctrl-C at the password cyfr ran as\n%s\n' "$(runs cyfr)"
    failures=$((failures + 1))
fi
runner=sh

if [ "$failures" -gt 0 ]; then
    printf '\n%s test(s) failed\n' "$failures" >&2
    exit 1
fi

printf '\nAll install.sh verification tests passed\n'

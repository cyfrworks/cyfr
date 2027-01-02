#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
set -eu

# Install script for cyfr CLI
# Usage:
#   curl -fsSL https://raw.githubusercontent.com/cyfrworks/cyfr/main/scripts/install.sh | sh
#
# The script's arguments are cyfr up's: the cyfr up it runs at the end
# takes them, and so does the line it ends on when it runs none and no
# CYFR is set up.
#
# Environment variables:
#   CYFR_VERSION              - the exact version to install, a pre-release
#                               such as 0.6.0-alpha.1 included, with or
#                               without a leading v (default: the
#                               newest release that is not a pre-release,
#                               or while none is published the newest
#                               pre-release)
#   CYFR_INSTALL_DIR          - installation directory (default: ~/.local/bin)
#
# cyfr is installed for the person who runs this, and for nobody else on the
# computer. Where their shell does not find it by its name, they are asked once
# whether a line is added to their own shell file, and the last thing printed
# is what makes it work in the terminal that is open.
#
# The installer uses curl over HTTPS. Before extracting the archive, it
# verifies the release workflow's cosign signature for this version on
# checksums.txt and matches the archive's SHA-256 against its entry.

GITHUB_REPO="cyfrworks/cyfr"
BINARY_NAME="cyfr"

# A bare release tag follows the grammar in contracts/vectors/release_manifest.json.
RELEASE_VERSION_PATTERN='^(0|[1-9][0-9]*)[.](0|[1-9][0-9]*)[.](0|[1-9][0-9]*)(-(0|[1-9][0-9]*|[0-9]*[A-Za-z-][0-9A-Za-z-]*)([.](0|[1-9][0-9]*|[0-9]*[A-Za-z-][0-9A-Za-z-]*))*)?$'

main() {
    os="$(detect_os)"
    if [ "$os" = "darwin" ]; then
        arch="$(detect_mac_arch)"
    else
        arch="$(detect_arch)"
    fi
    if [ "$os" = "windows" ]; then
        ext="zip"
    else
        ext="tar.gz"
    fi
    extractor="$(archive_extractor "$ext")"
    version="$(resolve_version)"

    archive="cyfr_${version}_${os}_${arch}.${ext}"
    url="https://github.com/${GITHUB_REPO}/releases/download/${version}/${archive}"
    checksums_url="https://github.com/${GITHUB_REPO}/releases/download/${version}/checksums.txt"
    sig_bundle_url="${checksums_url}.sigstore.json"

    install_dir="$(resolve_install_dir)"
    binary="$BINARY_NAME"
    if [ "$os" = "windows" ]; then
        binary="${BINARY_NAME}.exe"
    fi
    install_target="$(resolve_install_target "$install_dir/$binary")"

    printf "Installing cyfr v%s, %s (%s/%s), to %s\n" "$version" "$(which_release "$version")" "$os" "$arch" "$install_dir"

    tmpdir="$(mktemp -d)"
    trap 'rm -rf "$tmpdir"' EXIT

    printf "Downloading %s...\n" "$archive"
    download "$url" "$tmpdir/$archive"

    printf "Downloading checksums...\n"
    download "$checksums_url" "$tmpdir/checksums.txt"

    verify_signature "$tmpdir" "$sig_bundle_url" "$version"
    verify_checksum "$tmpdir" "$archive"

    printf "Extracting...\n"
    extract "$tmpdir/$archive" "$tmpdir" "$ext" "$extractor"

    install_binary "$tmpdir/$binary" "$install_target"

    printf "\ncyfr v%s installed successfully to %s/%s\n" "$version" "$install_dir" "$binary"

    here=""
    if ! found_by_name "$install_dir" "$install_target"; then
        add_to_path "$(CDPATH= cd -- "$install_dir" && pwd)"
    fi

    set_up "$install_target" "$@"
}

# has_tty is whether /dev/tty opens: a terminal to ask at, though the
# script itself may come on a pipe. The open is tried in a subshell: a
# redirection that fails on a special built-in such as : ends a POSIX
# shell (dash) whatever follows it, and ends only the subshell here.
has_tty() {
    (: </dev/tty) 2>/dev/null
}

# at_a_terminal is whether a person is there to be asked, and reads what is
# printed.
at_a_terminal() {
    [ -t 1 ] && has_tty
}

# The install's last step: where CYFR's folder holds no CYFR, as cyfr
# answers, and a person is at the terminal, cyfr up runs on it and sets CYFR up;
# otherwise the last line is how they do. Over a CYFR that is set up it is cyfr
# update's, which brings it to this very release and starts it. $1 is the installed file, the rest
# cyfr up's arguments, the script's own. An interrupt (Ctrl-C) reaches cyfr up,
# which says what it left: the script waits for it, its status is the script's,
# and the exit trap still runs. What the open terminal needs to find cyfr by its
# name (add_to_path) comes last of all, whatever became of cyfr up: what cyfr
# says to run next is run by that name.
set_up() {
    installed="$1"
    shift
    up="cyfr up$(words "$@")"
    holds="$("$installed" internal folder-holds-cyfr </dev/null 2>/dev/null)" || holds=""
    if [ "$holds" = no ] && at_a_terminal; then
        printf "\nSetting up CYFR: %s\n\n" "$up"
        status=0
        trap : INT
        "$installed" up "$@" </dev/tty || status=$?
        trap - INT
        [ -z "$here" ] || printf "\nTo use cyfr in this terminal, paste this:\n  %s\n" "$here"
        return "$status"
    fi
    if [ "$holds" = yes ]; then
        up="cyfr update --version $version"
        printf "\nCYFR is set up on this computer. To update it to this release and start it"
    else
        printf "\nNext, at a terminal, to set up CYFR and start it"
    fi
    if [ -n "$here" ]; then
        printf ", paste this:\n  %s%s%s\n" "$here" "$then" "$up"
    else
        printf ":\n  %s\n" "$up"
    fi
}

# words is its arguments, each after a space, as a command line names
# them.
words() {
    for word in "$@"; do
        printf ' %s' "$word"
    done
}

# Which release $1 is, as resolve_version took it: the one CYFR_VERSION
# names, or the newest, a pre-release only while no release that is not
# one is published.
which_release() {
    if [ -n "${CYFR_VERSION:-}" ]; then
        echo "the version CYFR_VERSION names"
        return
    fi
    case "$1" in
        *-*) echo "the newest pre-release, since no release that is not a pre-release is published yet" ;;
        *) echo "the newest release" ;;
    esac
}

detect_os() {
    case "$(uname -s)" in
        Linux*)   echo "linux" ;;
        Darwin*)  echo "darwin" ;;
        MINGW*|MSYS*|CYGWIN*) echo "windows" ;;
        *)
            printf "Error: unsupported operating system: %s\n" "$(uname -s)" >&2
            exit 1
            ;;
    esac
}

detect_arch() {
    case "$(uname -m)" in
        x86_64|amd64)   echo "amd64" ;;
        aarch64|arm64)  echo "arm64" ;;
        *)
            printf "Error: unsupported architecture: %s\n" "$(uname -m)" >&2
            exit 1
            ;;
    esac
}

# A Mac is Apple silicon: CYFR builds nothing for an Intel Mac. A shell
# running under Rosetta reads x86_64 from uname on Apple silicon, so the
# processor itself is asked.
detect_mac_arch() {
    if [ "$(sysctl -in hw.optional.arm64 2>/dev/null)" = "1" ]; then
        echo "arm64"
    else
        printf "Error: CYFR runs on Apple silicon Macs, and this Mac has an Intel processor; nothing was installed.\n" >&2
        exit 1
    fi
}

resolve_version() {
    # A version named is a release's tag, which carries no v: v0.6.0 is
    # 0.6.0. One with no release is refused here, before anything is
    # downloaded: GitHub is asked for the release itself, its checksums.txt,
    # which every release carries and the install downloads first, never
    # the tag's page, which answers while a tag stands whose release is
    # deleted.
    if [ -n "${CYFR_VERSION:-}" ]; then
        named="${CYFR_VERSION#v}"
        if ! RELEASE_VERSION="$named" LC_ALL=C awk -v pattern="$RELEASE_VERSION_PATTERN" \
            'BEGIN { exit (ENVIRON["RELEASE_VERSION"] !~ pattern) }' </dev/null; then
            printf "Error: CYFR_VERSION must be a release version such as 1.2.3 or 1.2.3-rc.1; nothing was installed.\n" >&2
            exit 1
        fi
        if [ "$(http_status "https://github.com/${GITHUB_REPO}/releases/download/${named}/checksums.txt")" = 404 ]; then
            printf "Error: there is no release %s of CYFR, so nothing was installed; https://github.com/%s/releases lists them.\n" "$named" "$GITHUB_REPO" >&2
            exit 1
        fi
        echo "$named"
        return
    fi

    # List recent releases and take the one `cyfr update` takes
    # (internal/release.Latest; contracts/vectors/release_manifest.json's
    # selection): the newest release that is not a pre-release and, while
    # none is listed, the newest pre-release, by SemVer precedence, whatever
    # order or page the API lists them in. A pre-release is one GitHub marks as such
    # or whose tag carries one; drafts and tags outside the release-version
    # grammar are skipped.
    # Each release's tag_name, draft and prerelease are its own top-level
    # keys, tag_name first; a string value cannot hold an unescaped quote, so
    # no release body matches them. A release whose flags are not both read
    # is skipped. awk runs under LC_ALL=C, so its ranges and its string
    # order are ASCII's.
    # The listing is read from page 1, 100 releases a page, until a page
    # holds fewer, so a release past the first page still counts; a full
    # tenth page refuses rather than miss a release past it (as
    # release.Latest reads it).
    response=""
    page=1
    while :; do
        api_url="https://api.github.com/repos/${GITHUB_REPO}/releases?per_page=100&page=${page}"
        listed="$(release_curl -fsSL "$api_url")"
        # A shell cannot parse JSON, so a page is held to what is taken
        # from it: release tags. It is the empty list, which ends the
        # listing, or it yields at least one tag; a page with fewer than
        # 100 is the last. Anything else could hide a release, and refuses.
        # A malformed page that still carries well-formed tags is read for
        # them: the listing only chooses a version, and the release chosen
        # is verified by its signature before anything is installed.
        tags="$(printf '%s\n' "$listed" | tr -d '\n' | grep -oE '"tag_name":[[:space:]]*"[^"]*"' | wc -l | tr -d ' ')"
        if [ "$tags" -eq 0 ]; then
            [ "$(printf '%s' "$listed" | tr -d ' \t\r\n')" = "[]" ] && break
            printf "Error: the list of releases could not be read completely: page %s has no release, so the newest release cannot be known; nothing was installed. Try again, or set CYFR_VERSION to the version to install (https://github.com/%s/releases lists them)\n" "$page" "$GITHUB_REPO" >&2
            exit 1
        fi
        response="$response
$listed"
        [ "$tags" -ge 100 ] || break
        if [ "$page" -eq 10 ]; then
            printf "Error: the list of releases could not be read completely: it has more than 1000 releases, so the newest release cannot be known; nothing was installed. Set CYFR_VERSION to the version to install (https://github.com/%s/releases lists them)\n" "$GITHUB_REPO" >&2
            exit 1
        fi
        page=$((page + 1))
    done

    version="$(printf '%s\n' "$response" | tr -d '\n' |
        grep -oE '"(tag_name|draft|prerelease)":[[:space:]]*("[^"]*"|true|false)' |
        LC_ALL=C awk -v pattern="$RELEASE_VERSION_PATTERN" '
            # SemVer 2.0 precedence: -1, 0 or 1. Numeric identifiers by
            # length, then digit by digit, below alphanumeric ones, which
            # compare as strings; a shorter run of equal identifiers is lower,
            # and a version with a pre-release is lower than the one without.
            function cmp_id(a, b,    an, bn) {
                a = a ""; b = b ""
                an = a ~ /^[0-9]+$/; bn = b ~ /^[0-9]+$/
                if (an && bn && length(a) != length(b)) return length(a) < length(b) ? -1 : 1
                if (an != bn) return an ? -1 : 1
                return a < b ? -1 : (a > b ? 1 : 0)
            }
            function cmp_list(x, nx, y, ny,    i, c) {
                for (i = 1; i <= nx && i <= ny; i++)
                    if ((c = cmp_id(x[i], y[i])) != 0) return c
                return nx < ny ? -1 : (nx > ny ? 1 : 0)
            }
            function cmp(a, b,    ac, ap, bc, bp, i, x, y, nx, ny, c) {
                ac = a; ap = ""; bc = b; bp = ""
                if ((i = index(a, "-")) > 0) { ac = substr(a, 1, i - 1); ap = substr(a, i + 1) }
                if ((i = index(b, "-")) > 0) { bc = substr(b, 1, i - 1); bp = substr(b, i + 1) }
                nx = split(ac, x, "."); ny = split(bc, y, ".")
                if ((c = cmp_list(x, nx, y, ny)) != 0) return c
                if (ap == bp) return 0
                if (ap == "") return 1
                if (bp == "") return -1
                nx = split(ap, x, "."); ny = split(bp, y, ".")
                return cmp_list(x, nx, y, ny)
            }
            function flush() {
                if (tag ~ pattern &&
                    draft == "false" && (pre == "false" || pre == "true")) {
                    if (pre == "false" && index(tag, "-") == 0) {
                        if (release == "" || cmp(tag, release) > 0) release = tag
                    } else if (prerelease == "" || cmp(tag, prerelease) > 0) {
                        prerelease = tag
                    }
                }
                tag = ""; draft = ""; pre = ""
            }
            {
                key = $0; sub(/":.*/, "", key); sub(/^"/, "", key)
                value = $0; sub(/^[^:]*:[[:space:]]*/, "", value); gsub(/"/, "", value)
            }
            key == "tag_name" { flush(); tag = value }
            key == "draft" { draft = value }
            key == "prerelease" { pre = value }
            END { flush(); print (release != "" ? release : prerelease) }
        ')"

    # The sentence internal/release.ErrNoRelease begins.
    if [ -z "$version" ]; then
        printf "Error: no CYFR release is published yet (https://github.com/%s/releases lists them)\n" "$GITHUB_REPO" >&2
        exit 1
    fi

    echo "$version"
}

release_curl() {
    if ! command -v curl >/dev/null 2>&1; then
        printf "Error: curl is required to download CYFR releases over HTTPS.\n" >&2
        return 1
    fi
    curl --proto '=https' --proto-redir '=https' "$@"
}

# The HTTP status $1 answers, after its redirects, or nothing where none
# was read.
http_status() {
    release_curl -sL -o /dev/null -w '%{http_code}' "$1" 2>/dev/null || true
}

download() {
    release_curl -fsSL -o "$2" "$1"
}

verify_checksum() {
    dir="$1"
    file="$2"

    if ! expected="$(LC_ALL=C awk -v file="$file" '
        $2 == file {
            if (++matches == 1 && NF == 2 && length($1) == 64 && $1 ~ /^[[:xdigit:]]+$/)
                sum = tolower($1)
        }
        END { if (matches != 1 || sum == "") exit 1; print sum }
    ' "$dir/checksums.txt")"; then
        printf "Error: checksums.txt must contain exactly one SHA-256 entry for %s — refusing to install.\n" "$file" >&2
        exit 1
    fi

    if command -v sha256sum >/dev/null 2>&1; then
        actual="$(sha256sum <"$dir/$file")"
    elif command -v shasum >/dev/null 2>&1; then
        actual="$(shasum -a 256 <"$dir/$file")"
    else
        printf "Error: sha256sum or shasum is required for checksum verification — refusing to install.\n" >&2
        exit 1
    fi
    actual="${actual%% *}"

    if [ "$expected" != "$actual" ]; then
        printf "Error: checksum mismatch for %s\n" "$file" >&2
        printf "  expected: %s\n" "$expected" >&2
        printf "  actual:   %s\n" "$actual" >&2
        exit 1
    fi

    printf "Checksum verified.\n"
}

# The commands that install cosign on this system, as a person runs them:
# from Ubuntu 26.04's archive, or Homebrew's on macOS; none elsewhere. apt
# waits for another that holds its lock, saying whose: a new machine's own
# upgrade can hold it for many minutes.
cosign_commands() {
    if ubuntu_2604; then
        printf '  sudo apt-get update\n  sudo apt-get install -y -o DPkg::Lock::Timeout=-1 cosign\n'
    elif [ "$(uname -s 2>/dev/null)" = Darwin ]; then
        printf '  brew install cosign\n'
    fi
}

# On Ubuntu 26.04 at a terminal, installs cosign from Ubuntu's archive,
# once, asking nothing: the install needs it, and sudo's own prompt is where
# a person stops it, as at cyfr's own root steps (apps/codex/cmd/
# prerequisites.go, rootStep). Ctrl-C there ends the install with nothing
# installed; one while apt installs says whether cosign is there after it.
# Without sudo it installs nothing, and the refusal shows the commands. The
# script itself may be on a pipe, so sudo reads the terminal.
install_cosign() {
    ubuntu_2604 || return 0
    has_tty || return 0
    command -v sudo >/dev/null 2>&1 || return 0
    printf 'cosign verifies this release, and this machine lacks it. Installing it with these commands, as root:\n'
    cosign_commands
    trap 'not=" not"; command -v cosign >/dev/null 2>&1 && not=""; printf "\n\nInterrupted; cosign was%s installed, and nothing else was.\n" "$not"; exit 130' INT
    say_password 'Ctrl-C at its prompt stops here, and nothing is installed.'
    sudo apt-get update </dev/tty &&
        sudo apt-get install -y -o DPkg::Lock::Timeout=-1 cosign </dev/tty
    trap - INT
}

# Before sudo asks for a password, says whose, in cyfr's own words
# (apps/codex/cmd/prerequisites.go, unlockSudo), then $1, where given;
# nothing where sudo asks none.
say_password() {
    sudo -n true 2>/dev/null && return 0
    if ubuntu_2604; then
        printf 'Ubuntu will now ask for your password: the one you log in to this machine with.\n'
    else
        printf 'This machine will now ask for your password: the one you log in to it with.\n'
    fi
    [ -z "${1:-}" ] || printf '%s\n' "$1"
}

ubuntu_2604() {
    grep -qx 'ID=ubuntu' /etc/os-release 2>/dev/null && grep -qx 'VERSION_ID="26.04"' /etc/os-release
}

# Verify the cosign keyless signature over checksums.txt as the release
# workflow's for this version: the certificate identity is exactly
# release.yml at the version's tag, under GitHub Actions' OIDC issuer — the
# identity `cyfr up` and `cyfr update` verify (internal/release).
verify_signature() {
    dir="$1"
    bundle_url="$2"
    version="$3"

    command -v cosign >/dev/null 2>&1 || install_cosign
    cosign_lacks=" is not installed"
    if command -v cosign >/dev/null 2>&1; then
        if cosign_said="$(cosign version 2>&1)"; then
            cosign_lacks=""
        else
            cosign_lacks=", at $(command -v cosign), does not run"
            cosign_said="$(printf '%s' "$cosign_said" | tr '\n' ' ' | sed 's/ *$//' | cut -c1-300)"
            [ -z "$cosign_said" ] || cosign_lacks="$cosign_lacks ($cosign_said)"
        fi
    fi
    if [ -n "$cosign_lacks" ]; then
        if [ "$cosign_lacks" = " is not installed" ]; then
            printf "Error: cosign is required to verify that checksums.txt is the release workflow's — refusing to install.\n" >&2
            commands="$(cosign_commands)"
            case "$commands" in
                "") ;;
                *"
"*) printf "These commands install it, then run the install again:\n%s\n" "$commands" >&2 ;;
                *) printf "This command installs it, then run the install again:\n%s\n" "$commands" >&2 ;;
            esac
            printf "Install cosign (https://docs.sigstore.dev/cosign/system_config/installation/).\n" >&2
        else
            printf "Error: cosign%s, so it cannot verify that checksums.txt is the release workflow's — refusing to install.\n" "$cosign_lacks" >&2
            printf "Repair or reinstall that cosign (https://docs.sigstore.dev/cosign/system_config/installation/).\n" >&2
        fi
        exit 1
    fi

    if ! download "$bundle_url" "$dir/checksums.txt.sigstore.json"; then
        printf "Error: the signature bundle for checksums.txt could not be downloaded — refusing to install.\n" >&2
        exit 1
    fi

    # cosign keeps its trust root's cache under TUF_ROOT, by default
    # ~/.sigstore, which would outlive the install: it lives in the
    # install's temporary folder.
    if TUF_ROOT="$dir/sigstore" cosign verify-blob \
        --bundle "$dir/checksums.txt.sigstore.json" \
        --certificate-identity "https://github.com/${GITHUB_REPO}/.github/workflows/release.yml@refs/tags/${version}" \
        --certificate-oidc-issuer "https://token.actions.githubusercontent.com" \
        "$dir/checksums.txt" >/dev/null 2>&1; then
        printf "Signature verified (the release workflow of %s, cosign keyless).\n" "$version"
    else
        printf "Error: cosign signature verification FAILED for checksums.txt — refusing to install.\n" >&2
        printf "It is not signed by the release workflow of %s; the release may have been tampered with.\n" "$version" >&2
        exit 1
    fi
}

archive_extractor() {
    if [ "$1" = zip ]; then
        # Git Bash's tar is GNU tar. Windows' own tar reads the release ZIP.
        if command -v cygpath >/dev/null 2>&1 &&
            windows_dir="$(cygpath -u "${SYSTEMROOT:-${SystemRoot:-C:/Windows}}")" &&
            [ -x "$windows_dir/System32/tar.exe" ]; then
            printf '%s\n' "$windows_dir/System32/tar.exe"
            return
        fi
        printf "Error: Windows tar.exe is required to extract the release ZIP. Run the installer in Git Bash on a supported Windows installation.\n" >&2
    elif command -v tar; then
        return
    else
        printf "Error: tar is required to extract the release archive. Install tar and run the installer again.\n" >&2
    fi
    return 1
}

extract() {
    archive="$1"
    dest="$2"
    ext="$3"
    extractor="$4"

    case "$ext" in
        tar.gz) "$extractor" -xzf "$archive" -C "$dest" ;;
        zip)
            archive="$(cygpath -w "$archive")"
            dest="$(cygpath -w "$dest")"
            "$extractor" -xf "$archive" -C "$dest"
            ;;
        *)
            printf "Error: unsupported archive format: %s\n" "$ext" >&2
            exit 1
            ;;
    esac
}

# The folder is made only once the nearest one that is there is looked at: a link
# may lead out of the person's home, and then nothing is made there.
resolve_install_dir() {
    dir="${CYFR_INSTALL_DIR:-$HOME/.local/bin}"
    near="$dir"
    while [ ! -e "$near" ] && [ ! -L "$near" ]; do near="$(dirname -- "$near")"; done
    real="$(resolve_path "$near")" || exit 1
    in_home "$dir" "$real"
    mkdir -p "$dir"
    echo "$dir"
}

# The physical path $1 leads to, through at most 40 links at its leaf.
resolve_path() {
    p="$1"
    n=0
    while [ "$n" -le 40 ]; do
        if ! d="$(CDPATH= cd -P -- "$(dirname -- "$p")" 2>/dev/null && pwd)"; then
            if [ "$n" -gt 0 ]; then
                printf 'Error: %s is a link to %s, whose folder is missing or inaccessible. Remove the link or set CYFR_INSTALL_DIR to another folder.\n' "$1" "$p" >&2
                return 1
            fi
            break
        fi
        p="${d%/}/$(basename -- "$p")"
        if [ ! -L "$p" ]; then
            printf '%s\n' "$p"
            return
        fi
        t="$(readlink "$p")" || break
        case "$t" in
            /*) p="$t" ;;
            *) p="${d%/}/$t" ;;
        esac
        n=$((n + 1))
    done
    printf 'Error: could not resolve the installation path %s; nothing was installed.\n' "$1" >&2
    return 1
}

# Where the person named no folder, refuses a place $1 that leads to $2, out of
# their home: what is there may be everybody's.
in_home() {
    [ -z "${CYFR_INSTALL_DIR:-}" ] || return 0
    own="$(CDPATH= cd -P -- "$HOME" && pwd)"
    case "$2" in "$own" | "${own%/}"/*) return 0 ;; esac
    printf "Error: %s leads to %s, which is not in your home folder; nothing was installed. Remove that link, or set CYFR_INSTALL_DIR to the folder you want.\n" "$1" "$2" >&2
    exit 1
}

# The binary goes where the destination leads. Before any downloads, refuse a
# path owned by a system package, and one that leads out of the person's home.
resolve_install_target() {
    dest="$1"
    real="$(resolve_path "$dest")" || exit 1
    if command -v dpkg-query >/dev/null 2>&1 && dpkg-query --search -- "$real" >/dev/null 2>&1; then
        printf "Error: %s is %s, which a package of this system's installed, and this script does not change it; nothing was installed. Remove that package first, or set CYFR_INSTALL_DIR to another folder.\n" "$dest" "$real" >&2
        exit 1
    fi
    in_home "$dest" "$real"
    printf '%s\n' "$real"
}

install_binary() (
    src="$1"
    dest="$2"
    dest_dir="$(dirname -- "$dest")"
    name="$(basename -- "$dest")"

    elevate=
    if [ ! -w "$dest_dir" ]; then
        if ! command -v sudo >/dev/null 2>&1; then
            printf "Error: cannot write to %s and sudo is not available\n" "$dest_dir" >&2
            printf "Set CYFR_INSTALL_DIR to a writable directory and try again.\n" >&2
            exit 1
        fi
        printf "Elevated permissions required to install to %s\n" "$dest_dir"
        say_password
        elevate=sudo
    fi

    # Stage on the destination filesystem and rename the completed file.
    stage_dir="$($elevate mktemp -d -- "$dest_dir/.cyfr-install.XXXXXXXX")"
    trap '$elevate rm -rf -- "$stage_dir"' EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM
    $elevate install -m 0755 -- "$src" "$stage_dir/$name"
    $elevate mv -f -- "$stage_dir/$name" "$dest_dir/"
)

# found_by_name is whether cyfr, by its name, is the one installed in folder $1
# as file $2. Another stays as it is, and is told of.
found_by_name() {
    found="$(command -v cyfr 2>/dev/null)" || return 1
    if [ "${found%/*}" = "$1" ] || [ "$(resolve_path "$found" 2>/dev/null)" = "$2" ]; then
        return 0
    fi
    printf "\nAnother cyfr is already at %s. It stays as it is.\n" "$found"
    return 1
}

# What ends the line that is written into a person's shell file, by which it is
# found again: by this script, which writes it once, and by cyfr uninstall, which
# takes it away (apps/codex/cmd/shellpath.go).
PATH_MARK="# added by the CYFR installer"

# add_to_path has a person's own shell find what is in folder $1: in each new
# terminal by a line in their shell file, where they say yes, and in the one that
# is open by the line it sets in here, which they paste. then is what stands
# between that and the next command. With nobody to ask it changes nothing and
# prints the line for the file too.
add_to_path() {
    dir="$1" then=" && "
    case "$dir" in
        "$HOME"/*) folder="\$HOME${dir#"$HOME"}" ;;
        *) folder="$dir" ;;
    esac
    # No shell takes every name as it stands in a line.
    case "${folder#"\$HOME"}" in
        *[!A-Za-z0-9_./@+,=-]*)
            printf "\ncyfr is not on your PATH. Run it as %s/cyfr.\n" "$dir"
            return 0 ;;
    esac
    here="export PATH=\"$folder:\$PATH\""
    case "${SHELL:-}" in
        */zsh) file="${ZDOTDIR:-$HOME}/.zshrc" ;;
        */bash) file="$(bash_file)" ;;
        */fish)
            file="${XDG_CONFIG_HOME:-$HOME/.config}/fish/config.fish"
            here="set -gx PATH \"$folder\" \$PATH" then="; and " ;;
        *) return 0 ;;
    esac
    line="$here $PATH_MARK"
    grep -qsxF -- "$line" "$file" && return 0
    shown="$(pasted "$file")"
    if ! at_a_terminal; then
        printf "\nTo add cyfr to your PATH:\n  echo '%s' >> %s\n" "$line" "$shown"
        return 0
    fi
    printf "\nAdd cyfr to your PATH? [Y/n] "
    read -r answer </dev/tty || { echo; return 0; }
    case "$answer" in
        '' | [Yy] | [Yy][Ee][Ss]) ;;
        *) return 0 ;;
    esac
    if write_line "$file" "$line"; then
        printf "Added to %s, for every new terminal.\n" "$shown"
    else
        printf "%s couldn't be changed. To add it yourself:\n  echo '%s' >> %s\n" "$shown" "$line" "$shown"
    fi
}

# File $1 as it is pasted into any of these shells: short where they all take it
# so, and in quotes where it has anything else in it.
pasted() {
    path="$1"
    case "$path" in "$HOME"/*) path="~${path#"$HOME"}" ;; esac
    case "${path#"~"}" in
        *[!A-Za-z0-9_./@+,=-]*) printf "'%s'\n" "$(printf '%s\n' "$1" | sed "s/'/'\\\\''/g")" ;;
        *) printf '%s\n' "$path" ;;
    esac
}

# The file that bash reads in a new terminal: on a Mac each is a login, which
# reads the first of these that is there.
bash_file() {
    if [ "$(detect_os)" = darwin ]; then
        for name in .bash_profile .bash_login .profile; do
            [ ! -e "$HOME/$name" ] || { echo "$HOME/$name"; return; }
        done
        echo "$HOME/.bash_profile"
    else
        echo "$HOME/.bashrc"
    fi
}

# Writes line $2 at the end of file $1, and changes nothing of what is there,
# whose last line may have no end.
write_line() {
    {
        mkdir -p "$(dirname -- "$1")" && touch -- "$1" &&
            { [ -z "$(tail -c 1 -- "$1")" ] || echo >>"$1"; } &&
            printf '%s\n' "$2" >>"$1"
    } 2>/dev/null
}

main "$@"

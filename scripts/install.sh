#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
set -eu

# Install script for cyfr CLI
# Usage:
#   curl -fsSL https://raw.githubusercontent.com/cyfrworks/cyfr/main/scripts/install.sh | sh
#   curl -fsSL https://raw.githubusercontent.com/cyfrworks/cyfr/main/scripts/install.sh | sh -s -- --enterprise
#
# The script's arguments are cyfr up's: the cyfr up it runs at the end
# takes them, and so does the line it ends on when it runs none.
#
# Environment variables:
#   CYFR_VERSION              - the exact version to install, a pre-release
#                               such as 0.6.0-alpha.1 included, with or
#                               without a leading v (default: the
#                               newest release that is not a pre-release,
#                               or while none is published the newest
#                               pre-release)
#   CYFR_INSTALL_DIR          - installation directory (default: /usr/local/bin or ~/.local/bin)
#   CYFR_ALLOW_UNVERIFIED     - set to 1 to install without cosign, or without the
#                               release's signature bundle: checksums.txt's
#                               signature is then NOT verified (the checksum is)
#   CYFR_INSECURE_SKIP_VERIFY - set to 1 to skip checksum/signature verification
#                               (NOT recommended; for airgapped/bootstrap edge cases)
#
# Integrity: checksums.txt must carry the release workflow's keyless cosign
# signature for the version installed (the certificate identity exactly
# https://github.com/cyfrworks/cyfr/.github/workflows/release.yml@refs/tags/<version>,
# GitHub Actions' OIDC issuer), as `cyfr update` verifies it in process;
# without cosign or the signature the install refuses unless
# CYFR_ALLOW_UNVERIFIED=1. The archive's SHA-256 checksum is then verified
# against checksums.txt, and the install fails on any mismatch or missing
# tooling. CYFR_INSECURE_SKIP_VERIFY=1 skips both.

GITHUB_REPO="cyfrworks/cyfr"
BINARY_NAME="cyfr"

main() {
    os="$(detect_os)"
    if [ "$os" = "darwin" ]; then
        arch="$(detect_mac_arch)"
    else
        arch="$(detect_arch)"
    fi
    version="$(resolve_version)"

    if [ "$os" = "windows" ]; then
        ext="zip"
    else
        ext="tar.gz"
    fi

    archive="cyfr_${version}_${os}_${arch}.${ext}"
    url="https://github.com/${GITHUB_REPO}/releases/download/${version}/${archive}"
    checksums_url="https://github.com/${GITHUB_REPO}/releases/download/${version}/checksums.txt"
    sig_bundle_url="${checksums_url}.sigstore.json"

    install_dir="$(resolve_install_dir)"
    binary="$BINARY_NAME"
    if [ "$os" = "windows" ]; then
        binary="${BINARY_NAME}.exe"
    fi
    refuse_installers_cyfr "$install_dir/$binary"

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
    extract "$tmpdir/$archive" "$tmpdir" "$ext"

    install_binary "$tmpdir/$binary" "$install_dir/$binary"

    printf "\ncyfr v%s installed successfully to %s/%s\n" "$version" "$install_dir" "$binary"

    cyfr="cyfr"
    up_words="$(words "$@")"
    check_path "$install_dir" || cyfr="$install_dir/$binary"

    if [ "$os" = "darwin" ]; then
        homebrew_tip "$version"
    fi

    set_up "$cyfr" "$install_dir/$binary" "$@"
}

# has_tty is whether /dev/tty opens: a terminal to ask at, though the
# script itself may come on a pipe. The open is tried in a subshell: a
# redirection that fails on a special built-in such as : ends a POSIX
# shell (dash) whatever follows it, and ends only the subshell here.
has_tty() {
    (: </dev/tty) 2>/dev/null
}

# The install's last step: where CYFR's folder holds no CYFR, as cyfr
# answers, and a terminal opens that the script also writes to, cyfr up
# runs on it and sets CYFR up; otherwise the last line names cyfr up. $1
# is cyfr as the person runs it, $2 the installed file, the rest cyfr up's
# arguments, the script's own. An interrupt (Ctrl-C) reaches cyfr up, which
# says what it left: the script waits for it, so cyfr's words come last
# and its status is the script's, and the exit trap still runs.
set_up() {
    named="$1" installed="$2"
    shift 2
    holds="$("$installed" internal folder-holds-cyfr </dev/null 2>/dev/null)" || holds=""
    if [ "$holds" = yes ]; then
        printf "\nCYFR is set up on this computer: %s up starts it.\n" "$named"
    elif [ "$holds" = no ] && [ -t 1 ] && has_tty; then
        printf "\nSetting CYFR up: %s up%s\n\n" "$named" "$(words "$@")"
        status=0
        trap : INT
        "$installed" up "$@" </dev/tty || status=$?
        trap - INT
        return "$status"
    else
        printf "\nNext: at a terminal, run %s up%s to set CYFR up and start it.\n" "$named" "$(words "$@")"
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

# macOS's tip for the version $1 installed, before the next step. The
# Homebrew cask installs the latest release that is not a pre-release, so
# it is offered for a bare version alone; a pre-release (0.6.0-alpha.1, a
# version with a pre-release part) is told the cask follows the first such
# release.
homebrew_tip() {
    case "$1" in
        *-*)
            printf "\nThe Homebrew cask follows the first release that is not a pre-release; v%s is a pre-release, installed by this script alone.\n" "$1"
            ;;
        *)
            printf "\nTip: You can also install via Homebrew:\n"
            printf "  brew tap cyfrworks/cyfr && brew install --cask cyfr\n"
            ;;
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
        if [ "$(http_status "https://github.com/${GITHUB_REPO}/releases/download/${named}/checksums.txt")" = 404 ]; then
            printf "Error: there is no release %s of CYFR, so nothing was installed; https://github.com/%s/releases lists them.\n" "$named" "$GITHUB_REPO" >&2
            exit 1
        fi
        echo "$named"
        return
    fi

    # List recent releases and take the one `cyfr update` takes
    # (internal/release.Latest; tests/fixtures/release_manifest.json's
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
        if command -v curl >/dev/null 2>&1; then
            listed="$(curl -fsSL "$api_url")"
        elif command -v wget >/dev/null 2>&1; then
            listed="$(wget -qO- "$api_url")"
        else
            printf "Error: curl or wget is required\n" >&2
            exit 1
        fi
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
            printf "Error: the release listing could not be read whole: page %s holds no release, so the newest release cannot be known; nothing was installed. Try again, or set CYFR_VERSION to the version to install (https://github.com/%s/releases lists them)\n" "$page" "$GITHUB_REPO" >&2
            exit 1
        fi
        response="$response
$listed"
        [ "$tags" -ge 100 ] || break
        if [ "$page" -eq 10 ]; then
            printf "Error: the release listing could not be read whole: it holds more than 1000 releases, so the newest release cannot be known; nothing was installed. Set CYFR_VERSION to the version to install (https://github.com/%s/releases lists them)\n" "$GITHUB_REPO" >&2
            exit 1
        fi
        page=$((page + 1))
    done

    version="$(printf '%s\n' "$response" | tr -d '\n' |
        grep -oE '"(tag_name|draft|prerelease)":[[:space:]]*("[^"]*"|true|false)' |
        LC_ALL=C awk '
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
                if (tag ~ /^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)(-(0|[1-9][0-9]*|[0-9]*[A-Za-z-][0-9A-Za-z-]*)(\.(0|[1-9][0-9]*|[0-9]*[A-Za-z-][0-9A-Za-z-]*))*)?$/ &&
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

# The HTTP status $1 answers, after its redirects, or nothing where none
# was read.
http_status() {
    if command -v curl >/dev/null 2>&1; then
        curl -sL -o /dev/null -w '%{http_code}' "$1" 2>/dev/null || true
    elif command -v wget >/dev/null 2>&1; then
        wget -S --spider -q "$1" 2>&1 | awk '$1 ~ /^HTTP\// { code = $2 } END { print code }'
    fi
}

download() {
    url="$1"
    dest="$2"
    if command -v curl >/dev/null 2>&1; then
        curl -fsSL -o "$dest" "$url"
    elif command -v wget >/dev/null 2>&1; then
        wget -qO "$dest" "$url"
    else
        printf "Error: curl or wget is required\n" >&2
        exit 1
    fi
}

skip_verify() {
    [ "${CYFR_INSECURE_SKIP_VERIFY:-}" = "1" ]
}

allow_unverified() {
    [ "${CYFR_ALLOW_UNVERIFIED:-}" = "1" ]
}

verify_checksum() {
    dir="$1"
    file="$2"

    if skip_verify; then
        printf "WARNING: CYFR_INSECURE_SKIP_VERIFY=1 — checksum verification SKIPPED.\n" >&2
        printf "         The downloaded binary has NOT been verified.\n" >&2
        return
    fi

    # -F: the filename is a literal, not a regex — its dots would otherwise
    # match any character, and the version comes from user-settable input.
    expected="$(grep -F "$file" "$dir/checksums.txt" | awk '{print $1}')"
    if [ -z "$expected" ]; then
        printf "Error: no checksum found for %s in checksums.txt — refusing to install.\n" "$file" >&2
        printf "Set CYFR_INSECURE_SKIP_VERIFY=1 to bypass (NOT recommended).\n" >&2
        exit 1
    fi

    if command -v sha256sum >/dev/null 2>&1; then
        actual="$(sha256sum "$dir/$file" | awk '{print $1}')"
    elif command -v shasum >/dev/null 2>&1; then
        actual="$(shasum -a 256 "$dir/$file" | awk '{print $1}')"
    else
        printf "Error: sha256sum or shasum is required for checksum verification — refusing to install.\n" >&2
        printf "Install one of them, or set CYFR_INSECURE_SKIP_VERIFY=1 to bypass (NOT recommended).\n" >&2
        exit 1
    fi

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
# identity `cyfr up` and `cyfr update` verify (internal/release). Without
# cosign or the bundle the install refuses unless CYFR_ALLOW_UNVERIFIED=1,
# which installs on the checksum alone. A cosign on PATH that does not run
# (`cosign version` fails) is said as that, with its own words, and is
# treated as a cosign missing: only a verification cosign ran and refused
# is a failed signature.
verify_signature() {
    dir="$1"
    bundle_url="$2"
    version="$3"

    if skip_verify; then
        printf "WARNING: CYFR_INSECURE_SKIP_VERIFY=1 — signature verification SKIPPED.\n" >&2
        return
    fi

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
        if allow_unverified; then
            printf "WARNING: CYFR_ALLOW_UNVERIFIED=1 and cosign%s — checksums.txt's\n" "$cosign_lacks" >&2
            printf "         signature is NOT verified; only the archive's checksum is.\n" >&2
            return
        fi
        if [ "$cosign_lacks" = " is not installed" ]; then
            printf "Error: cosign is required to verify that checksums.txt is the release workflow's — refusing to install.\n" >&2
            commands="$(cosign_commands)"
            case "$commands" in
                "") ;;
                *"
"*) printf "These commands install it, then run the install again:\n%s\n" "$commands" >&2 ;;
                *) printf "This command installs it, then run the install again:\n%s\n" "$commands" >&2 ;;
            esac
            printf "Install cosign (https://docs.sigstore.dev/cosign/system_config/installation/), or set\n" >&2
        else
            printf "Error: cosign%s, so it cannot verify that checksums.txt is the release workflow's — refusing to install.\n" "$cosign_lacks" >&2
            printf "Repair or reinstall that cosign (https://docs.sigstore.dev/cosign/system_config/installation/), or set\n" >&2
        fi
        printf "CYFR_ALLOW_UNVERIFIED=1 to install on the checksum alone.\n" >&2
        exit 1
    fi

    if ! download "$bundle_url" "$dir/checksums.txt.sigstore.json"; then
        if allow_unverified; then
            printf "WARNING: CYFR_ALLOW_UNVERIFIED=1 and the signature bundle could not be downloaded —\n" >&2
            printf "         checksums.txt's signature is NOT verified; only the archive's checksum is.\n" >&2
            return
        fi
        printf "Error: the signature bundle for checksums.txt could not be downloaded — refusing to install.\n" >&2
        printf "Set CYFR_ALLOW_UNVERIFIED=1 to install on the checksum alone.\n" >&2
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

extract() {
    archive="$1"
    dest="$2"
    ext="$3"

    case "$ext" in
        tar.gz) tar -xzf "$archive" -C "$dest" ;;
        zip)    unzip -qo "$archive" -d "$dest" ;;
        *)
            printf "Error: unsupported archive format: %s\n" "$ext" >&2
            exit 1
            ;;
    esac
}

resolve_install_dir() {
    if [ -n "${CYFR_INSTALL_DIR:-}" ]; then
        mkdir -p "$CYFR_INSTALL_DIR"
        echo "$CYFR_INSTALL_DIR"
        return
    fi

    # Apple Silicon Homebrew prefix
    if [ -d "/opt/homebrew/bin" ] && [ -w "/opt/homebrew/bin" ]; then
        echo "/opt/homebrew/bin"
    elif [ -d "/usr/local/bin" ] && [ -w "/usr/local/bin" ]; then
        echo "/usr/local/bin"
    else
        dir="${HOME}/.local/bin"
        mkdir -p "$dir"
        echo "$dir"
    fi
}

# The path $1 leads to through every link, its folders' and its own, as
# far as 40 of them: each folder is read where it really is (cd -P), so a
# link to a folder is followed as cp follows it.
resolve_path() {
    p="$1"
    n=0
    while [ "$n" -lt 40 ]; do
        d="$(cd -P "$(dirname "$p")" 2>/dev/null && pwd)" || break
        p="$d/$(basename "$p")"
        [ -L "$p" ] || break
        t="$(readlink "$p")"
        case "$t" in
            /*) p="$t" ;;
            *) p="$d/$t" ;;
        esac
        n=$((n + 1))
    done
    echo "$p"
}

# A cyfr the CYFR app carries, Homebrew's cask installed or a package of
# the system's owns is its own installer's to replace: one at $1, or a
# link at $1 or among its folders that leads to one or into an app's
# folder, is refused before anything is downloaded,
# since copying over a link writes into what it leads to, and a cyfr
# rewritten inside an app breaks the app's signature. cyfr update brings
# each to a release through its installer.
refuse_installers_cyfr() {
    dest="$1"
    real="$(resolve_path "$dest")"
    case "$real" in
        *.app/Contents/*|*/Caskroom/*|/opt/cyfr/*|*/cyfr-desktop/resources/*)
            printf "Error: %s is the cyfr inside %s, which its own installer updates. Run 'cyfr update' to update it, or set CYFR_INSTALL_DIR to another folder.\n" "$dest" "$real" >&2
            exit 1
            ;;
    esac
    if command -v dpkg-query >/dev/null 2>&1 && dpkg-query --search -- "$real" >/dev/null 2>&1; then
        printf "Error: %s is %s, which a package of this system's installed and its package tool updates. Run 'cyfr update' to update it, or set CYFR_INSTALL_DIR to another folder.\n" "$dest" "$real" >&2
        exit 1
    fi
}

install_binary() {
    src="$1"
    dest="$2"
    dest_dir="$(dirname "$dest")"

    if [ -w "$dest_dir" ]; then
        cp "$src" "$dest"
        chmod +x "$dest"
    elif command -v sudo >/dev/null 2>&1; then
        printf "Elevated permissions required to install to %s\n" "$dest_dir"
        say_password
        sudo cp "$src" "$dest"
        sudo chmod +x "$dest"
    else
        printf "Error: cannot write to %s and sudo is not available\n" "$dest_dir" >&2
        printf "Set CYFR_INSTALL_DIR to a writable directory and try again.\n" >&2
        exit 1
    fi
}

# A script cannot change the PATH of the shell that started it, so a cyfr
# that lands outside PATH is linked into /usr/local/bin, which PATH holds
# here and now. The file stays the person's, so `cyfr update` replaces it
# without root. It fails where cyfr is left off PATH, having said so and
# named its full path; a login reads ~/.profile, which on Ubuntu puts
# ~/.local/bin on PATH where it exists.
check_path() {
    dir="$1"
    case ":${PATH}:" in
        *":${dir}:"*) return 0 ;;
    esac
    link_onto_path "$dir" && return 0
    printf "\ncyfr is not on your PATH.\n"
    if [ "$dir" = "$HOME/.local/bin" ] && grep -qs '\.local/bin' "$HOME/.profile"; then
        printf "Run it as %s/cyfr; after you log in again, cyfr is found by its name.\n" "$dir"
    else
        printf "Run it as %s/cyfr.\n" "$dir"
    fi
    return 1
}

link_onto_path() {
    [ -z "${CYFR_INSTALL_DIR:-}" ] || return 1
    [ -d /usr/local/bin ] || return 1
    case ":${PATH}:" in
        *":/usr/local/bin:"*) ;;
        *) return 1 ;;
    esac
    # A link an earlier install made already leads to the installed file.
    [ "$(readlink /usr/local/bin/cyfr 2>/dev/null)" != "$1/cyfr" ] || return 0
    command -v sudo >/dev/null 2>&1 || return 1
    has_tty || return 1
    printf "\nLinking cyfr into /usr/local/bin, which is on your PATH, with sudo:\n  sudo ln -sf %s/cyfr /usr/local/bin/cyfr\n" "$1"
    # Ctrl-C at sudo's prompt ends the install, which has installed cyfr
    # and done nothing else: the ending names the cyfr up that goes on,
    # whether CYFR's folder holds a CYFR or not.
    linking="$1/cyfr"
    trap 'printf "\n\nInterrupted. cyfr is installed as %s, and is not on your PATH; nothing else was done.\nNext: run %s up%s to set CYFR up or start it.\n" "$linking" "$linking" "$up_words"; exit 130' INT
    linked=0
    say_password
    sudo ln -sf "$1/cyfr" /usr/local/bin/cyfr </dev/tty || linked=1
    trap - INT
    [ "$linked" = 0 ] || return 1
    printf "Linked /usr/local/bin/cyfr to %s/cyfr, so cyfr is on your PATH.\n" "$1"
}

main "$@"

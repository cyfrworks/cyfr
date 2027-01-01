# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
#
# The browser harness's shell side, sourced after tests/release-boot/
# release.sh by tests/browser/run.sh, by each browser proof's scripts
# under tests/ and by the tests of the proofs' shared plumbing.
#
# A home is a cell on a `.test` hostname of its own, one or several at once,
# each reached by every browser at https://HOST through the harness's proxy
# (tests/browser/lib.mjs), whose TLS front presents a certificate the run's own
# authority issued for that name and forwards to the home's proxy listener. A
# proof of one cell runs it as the home `cyfr.test` (`browser_cell`). No name is
# resolved by DNS or /etc/hosts: the proxy routes each name itself. The
# authority is made for the run under WORK, its private key kept apart and never
# mounted, and every browser of the Playwright container trusts it: Chromium's
# full build through a managed policy, Firefox through the policies file
# Playwright's build reads, and WebKit through the system bundle it verifies
# against.
#
# Every home of a run asks one account directory, https://dir.test, which is
# the stand-in serving this tree's account pages (tests/registry-stand-in/).
# Browsers reach it by that name through the harness's proxy, and the homes over
# TLS themselves, believing the run's authority. Both are sent to one port,
# which is part of its address and so of every account's.
#
# No cookie is made here. A browser is signed in by its person, on the account's
# own page with their passkey (`browser_sign_in`, session.mjs), or its person
# signed in as that page would have (`server_fixture CELL person`). Either way
# the cookie is the one the home answered with.
#
# The experiments run in the official Playwright image, pinned by digest,
# with Playwright's library installed from tests/browser/package-lock.json
# once for each lockfile and nothing fetched at test time but that; the
# container shares this host's network and reaches every server on
# loopback, and is told of none of its interfaces (`playwright_run`).
#
# A proof that asks the server for its part mid-run does it through its
# output directory (`ask-<id>.json` written by the proof, answered
# `answer-<id>.json` here); this file holds that loop (`answer_asks`,
# `proof_await`), and lib.mjs the proof's side of it (`ask`).

# mcr.microsoft.com/playwright:v1.66.1-noble
PLAYWRIGHT_IMAGE="mcr.microsoft.com/playwright@sha256:6e51ecafc37cbc4a35e851b5610767561f89e7f0de7d2e91032b74a24f854199"
BROWSER_HOME="$ROOT/tests/browser"

# The run's authority (`browser_authority`), mounted at /authority, and the
# directory of the keys it and the stranger sign with, which nothing mounts.
BROWSER_AUTHORITY=""
BROWSER_AUTHORITY_KEYS=""
# The run's homes, unsigned names and routed names, as `name host port
# certificate` rows, where port is that of the listener the front forwards
# to, which /authority/homes.json lists.
BROWSER_HOMES=()
BROWSER_UNSIGNED=()
BROWSER_ROUTED=()
# The account directory every home of a run asks.
BROWSER_DIRECTORY=dir.test

# The cell of a proof of one cell: the home `cyfr.test` at `$1`, as
# `browser_home` makes every home, with the run's authority made first when
# the run has none.
browser_cell() {
  [ -n "$BROWSER_AUTHORITY" ] || browser_authority
  browser_home "$1" cyfr.test
}

# ---------------------------------------------------------------------------
# Homes: several cells on several hostnames at once, over HTTPS
# ---------------------------------------------------------------------------

# The run's certificate authority: its certificate, the trust each browser
# reads and every name's certificate in `$WORK/authority` (mounted at
# /authority), and its private key in `$WORK/authority-keys`, which nothing
# mounts. It lives a day and vouches for `.test` names alone (a critical
# name constraint). A second authority, the stranger, which no browser
# trusts, issues the certificates of names the run's authority did not
# sign.
browser_authority() {
  BROWSER_AUTHORITY="$WORK/authority"
  BROWSER_AUTHORITY_KEYS="$WORK/authority-keys"
  mkdir -p "$BROWSER_AUTHORITY"
  mkdir -p -m 700 "$BROWSER_AUTHORITY_KEYS"
  browser_root run "CYFR harness run authority $$" "$BROWSER_AUTHORITY/authority.pem" \
    -addext "nameConstraints=critical,permitted;DNS:test"
  browser_root stranger "CYFR harness stranger $$" "$BROWSER_AUTHORITY_KEYS/stranger.pem"

  # Chromium: the managed policy its full build reads (CACertificates, the
  # certificate's DER in base64). Firefox: the policies file Playwright's
  # build reads from PLAYWRIGHT_FIREFOX_POLICIES_JSON. WebKit: the
  # certificate itself, as its system bundle (`playwright_run`).
  local der
  der="$(openssl x509 -in "$BROWSER_AUTHORITY/authority.pem" -outform DER | base64 -w0)"
  [ -n "$der" ] || fail "the run's authority has no certificate"
  printf '{"CACertificates":["%s"]}\n' "$der" >"$BROWSER_AUTHORITY/chromium-policy.json"
  printf '{"policies":{"Certificates":{"Install":["/authority/authority.pem"]}}}\n' \
    >"$BROWSER_AUTHORITY/firefox-policies.json"
  browser_homes_file
}

# A self-signed P-256 authority named `$1` (run or stranger), `$2` its
# subject, its certificate written to `$3` and `$4...` further extensions.
browser_root() {
  local name="$1" subject="$2" out="$3"
  shift 3
  (umask 077 && openssl req -x509 -new -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes \
    -days 1 -subj "/CN=$subject" \
    -keyout "$BROWSER_AUTHORITY_KEYS/$name.key" -out "$out" \
    -addext "basicConstraints=critical,CA:TRUE,pathlen:0" \
    -addext "keyUsage=critical,keyCertSign,cRLSign" "$@" 2>/dev/null) ||
    fail "the $name authority was not made"
  chmod 644 "$out"
}

# A certificate for the name `$1`, issued by the run's authority, or by the
# stranger when `$2` is `stranger`: `$BROWSER_AUTHORITY/$1.pem`, and its
# key beside it, which the TLS front presents for that name. Issuing again
# replaces both.
browser_certificate() {
  local host="$1" issuer="${2:-run}" ca
  [ -n "$BROWSER_AUTHORITY" ] || fail "no authority: browser_authority comes first"
  case "$issuer" in
    run) ca="$BROWSER_AUTHORITY/authority.pem" ;;
    stranger) ca="$BROWSER_AUTHORITY_KEYS/stranger.pem" ;;
    *) fail "no authority named '$issuer'" ;;
  esac
  local csr="$BROWSER_AUTHORITY_KEYS/$host.csr"
  (umask 077 && openssl req -new -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes \
    -subj "/CN=$host" -keyout "$BROWSER_AUTHORITY/$host.key" -out "$csr" 2>/dev/null) ||
    fail "no key for $host"
  openssl x509 -req -in "$csr" -CA "$ca" -CAkey "$BROWSER_AUTHORITY_KEYS/$issuer.key" \
    -set_serial "0x$(openssl rand -hex 16)" -days 1 -out "$BROWSER_AUTHORITY/$host.pem" \
    -extfile <(printf '%s\n' "subjectAltName=DNS:$host" "basicConstraints=critical,CA:FALSE" \
      "keyUsage=critical,digitalSignature" "extendedKeyUsage=serverAuth") 2>/dev/null ||
    fail "the $issuer authority issued no certificate for $host"
}

# The run's directory, declared as its first home is made.
browser_directory() {
  [ -z "$SHARED_DIRECTORY" ] || return 0
  browser_certificate "$BROWSER_DIRECTORY"
  directory_shared "$BROWSER_DIRECTORY" "$BROWSER_AUTHORITY/$BROWSER_DIRECTORY.pem" "$BROWSER_AUTHORITY/$BROWSER_DIRECTORY.key"
  browser_routed directory "$BROWSER_DIRECTORY" "$DIRECTORY_PORT"
}

# A home: a new cell at `$1` (release.sh's `cell_new`) that answers at
# https://`$2` too, on listener ports picked free, with a certificate for `$2`
# from the run's authority, and asks the run's directory. Its name is the
# cell's directory name.
browser_home() {
  local cell="$1" host="$2" name
  name="$(basename "$cell")"
  [ -n "$BROWSER_AUTHORITY" ] || fail "no authority: browser_authority comes first"
  [[ "$name" =~ ^[a-z0-9][a-z0-9-]*$ ]] ||
    fail "a home's cell is named in lowercase letters, digits and dashes, not '$name'"
  [[ "$host" == *.test ]] || fail "a home's hostname is a .test name, not '$host'"
  browser_directory
  cell_new "$cell"
  cell_hostname "$cell" "$host"
  cell_directory "$cell" "$DIRECTORY_URL" "http://127.0.0.1:$DIRECTORY_PORT" "$CELL_DIRECTORY_ADDRESS" "$BROWSER_AUTHORITY/authority.pem"
  browser_certificate "$host"
  BROWSER_HOMES+=("$name $host $(cell_proxy_port "$cell") $host")
  browser_homes_file
}

# A name `$1` the run's authority did not sign, routed to the proxy
# listener of the home at `$2`: with `$3` `stranger` the front presents the
# stranger's certificate for it; with `misnamed`, the home's own
# certificate, which names the home and not `$1`. Every browser must refuse
# it.
browser_unsigned() {
  local host="$1" cell="$2" kind="$3" cert
  [[ "$host" == *.test ]] || fail "an unsigned name is a .test name, not '$host'"
  case "$kind" in
    stranger)
      browser_certificate "$host" stranger
      cert="$host"
      ;;
    misnamed) cert="$(sed -n 's/^CYFR_HOST=//p' "$cell/.env" | tail -1)" ;;
    *) fail "an unsigned name is stranger or misnamed, not '$kind'" ;;
  esac
  [ -f "$BROWSER_AUTHORITY/$cert.pem" ] || fail "$cell is not a home of this run"
  BROWSER_UNSIGNED+=("$host $host $(cell_proxy_port "$cell") $cert")
  browser_homes_file
}

# A routed name: the service `$1` that is no home, such as an account
# service a proof starts beside its cells, at the hostname `$2`, whose
# requests go to its listener on port `$3` of 127.0.0.1, with a
# certificate for `$2` from the run's authority. The proxy routes it as a
# home but asks it no readiness check (lib.mjs `startProxy`).
browser_routed() {
  local name="$1" host="$2" port="$3"
  [ -n "$BROWSER_AUTHORITY" ] || fail "no authority: browser_authority comes first"
  [[ "$host" == *.test ]] || fail "a routed name is a .test name, not '$host'"
  [[ "$port" =~ ^[0-9]+$ ]] || fail "the routed name $host has no port, but '$port'"
  browser_certificate "$host"
  BROWSER_ROUTED+=("$name $host $port $host")
  browser_homes_file
}

# /authority/homes.json: the run's homes, unsigned names and routed names,
# each with the listener its requests go to and the certificate and key
# the front presents for it (lib.mjs `readHomes`).
browser_homes_file() {
  printf '{"homes":[%s],"unsigned":[%s],"routed":[%s]}\n' \
    "$(browser_rows ${BROWSER_HOMES[@]+"${BROWSER_HOMES[@]}"})" \
    "$(browser_rows ${BROWSER_UNSIGNED[@]+"${BROWSER_UNSIGNED[@]}"})" \
    "$(browser_rows ${BROWSER_ROUTED[@]+"${BROWSER_ROUTED[@]}"})" >"$BROWSER_AUTHORITY/homes.json"
}

# The rows `$@` (`name host port certificate`) as JSON objects,
# comma-separated.
browser_rows() {
  local row name host port cert sep=""
  for row in "$@"; do
    read -r name host port cert <<<"$row"
    printf '%s{"name":"%s","host":"%s","port":%s,"cert":"/authority/%s.pem","key":"/authority/%s.key"}' \
      "$sep" "$name" "$host" "$port" "$cert" "$cert"
    sep=","
  done
}

# ---------------------------------------------------------------------------
# Who is signed in
# ---------------------------------------------------------------------------

# Signs the person of the account `$2` in at cell `$1` in a browser: by an empty
# page of the home's origin, the account's sign page of the directory and their passkey,
# which a virtual authenticator of Chromium's holds. They come in by their
# account alone, or by the door `$3`: `setup`, with the link the home's operator
# was given, or `invite`, with an invitation of the administrator whose token is
# `$4`. It answers what `server_fixture CELL person` does, whose `token` is the
# cookie the home set.
#
# Their passkey and that cookie go through the proof's output folder, which a
# run may keep, and are gone from it however this ends.
browser_sign_in() (
  cell="$1" name="$2" door="${3:-sign_in}" token="${4:-}"
  host="$(cell_value "$cell" CYFR_HOST)"
  mkdir -p "$OUT"
  trap 'rm -f "$OUT/sign-in.json" "$OUT/session.cookie"' EXIT
  (umask 077 && server_fixture "$cell" account "$name" "$door" ${token:+"$token"} >"$OUT/sign-in.json")
  [ -s "$OUT/sign-in.json" ] || fail "there is no way in for $name"
  playwright_run browser session.mjs "$host" /out/sign-in.json /out/session.cookie >&2 ||
    fail "$name was not signed in at https://$host in a browser"
  # The link was good once, and is used now.
  [ "$door" != setup ] || rm -f "$cell/setup"
  server_fixture "$cell" signed "$name" "$(cat "$OUT/session.cookie")"
)

# ---------------------------------------------------------------------------
# A proof's asks
# ---------------------------------------------------------------------------

# The proof's own container, found by the output directory only this run
# mounts: stopping the subshell that started it leaves `docker run` and its
# container behind.
stop_proof_container() {
  local ids
  ids="$(docker ps -q --filter "volume=$OUT" 2>/dev/null || true)"
  if [ -n "$ids" ]; then
    # shellcheck disable=SC2086
    docker stop -t 5 $ids >/dev/null 2>&1 || true
  fi
}

# Field `$2...` of the ask file `$1`, as release.sh's `field` prints it.
asked() {
  field "$(cat "$1")" "${@:2}"
}

# Each ask the proof has written into OUT, answered once. The proof's
# dispatch `$1` is called in this shell, never a subshell, as `$1 ASK ID`,
# so it may keep state between asks; it leaves its answer in ANSWER, and
# an empty one is answered `$2` (default: the fixture answered nothing).
# The ask is removed once its answer is made, before the answer appears:
# an ask and its answer may carry a token, and an ask whose answer the proof
# deletes once read is never answered again. The answer is written aside
# and renamed, so the proof never reads half of one.
answer_asks() {
  local dispatch="$1" empty='{"error":"the fixture answered nothing"}' ask id
  [ "$#" -lt 2 ] || empty="$2"
  for ask in "$OUT"/ask-*.json; do
    [ -e "$ask" ] || continue
    id="${ask##*/ask-}"
    id="${id%.json}"
    [[ "$id" =~ ^[0-9]+$ ]] || continue
    [ -e "$OUT/answer-$id.json" ] && continue
    ANSWER=""
    "$dispatch" "$ask" "$id"
    [ -n "$ANSWER" ] || ANSWER="$empty"
    rm -f "$ask"
    printf '%s\n' "$ANSWER" >"$OUT/answer-$id.part"
    mv "$OUT/answer-$id.part" "$OUT/answer-$id.json"
  done
}

# Answer the asks of the proof running as the background job PROOF_PID
# (`answer_asks`, with `$@`) until it ends, then wait for it: its exit
# status is left in PROOF_STATUS, and PROOF_PID is cleared, so a cleanup
# signals no process that is gone.
proof_await() {
  local errexit=0
  while kill -0 "$PROOF_PID" 2>/dev/null; do
    answer_asks "$@"
    sleep 0.2
  done
  case $- in *e*) errexit=1 ;; esac
  set +e
  wait "$PROOF_PID"
  PROOF_STATUS=$?
  [ "$errexit" = 0 ] || set -e
  PROOF_PID=""
}

# The account service's operator's part of a proof's step, for the ask `$1`
# (account.mjs `whileUnreachable`, `closeAccount`), with its answer in ANSWER:
#   directory   the run's directory answers nobody, for the mode `down`, or
#               answers again with all it held, for `none`
#   tombstone   the account `identifier` is closed for good, by the stand-in's
#               own route: cyfr.run's is an administrator's act
# It answers 1, with nothing done, for any other, which is the proof's own.
browser_account_service() {
  local op mode
  op="$(asked "$1" op)"
  case "$op" in
    directory)
      mode="$(asked "$1" mode)"
      case "$mode" in
        down) directory_shared_stop ;;
        none) directory_shared_start ;;
        *) fail "the account service has no mode '$mode'" ;;
      esac
      ANSWER="{\"mode\": \"$mode\"}"
      ;;
    tombstone)
      ANSWER="$(curl -sS -m 10 -X POST "http://127.0.0.1:$DIRECTORY_PORT/stand-in/tombstone/$(asked "$1" identifier)")" ||
        fail "the account service closed no account"
      ;;
    *) return 1 ;;
  esac
}

# ---------------------------------------------------------------------------
# The browsers
# ---------------------------------------------------------------------------

# The Playwright image, pulled first, so that a registry's passing 500 or 503
# is tried again and does not end the run in `docker run`'s own pull.
browser_image() {
  docker image inspect "$PLAYWRIGHT_IMAGE" >/dev/null 2>&1 ||
    "$ROOT/scripts/ci/retry.sh" docker pull -q "$PLAYWRIGHT_IMAGE" >/dev/null
}

# Playwright's library, installed from tests/browser/package-lock.json with
# its scripts off once for each lockfile and image, into the checkout's
# ignored build output, and the directory it is in printed. Two runs that
# start at once install it once: the install holds a lock, goes to a
# directory of its own and is renamed into place complete, and a run uses
# only a directory that is complete.
browser_node_modules() {
  local base="$ROOT/_build/browser-node-modules" key dir
  key="$(printf '%s\0%s' "$(sha256sum <"$BROWSER_HOME/package-lock.json")" "$PLAYWRIGHT_IMAGE" | sha256sum | cut -c1-64)"
  dir="$base/$key"
  browser_image || fail "the Playwright image could not be pulled"
  if [ ! -f "$dir/complete" ] && ! {
    mkdir -p "$base" &&
      (
        flock 9 || exit 1
        [ -f "$dir/complete" ] && exit 0
        rm -rf "$dir"
        staging="$(mktemp -d "$base/$key.install.XXXXXX")" || exit 1
        trap 'rm -rf "$staging"' EXIT
        cp "$BROWSER_HOME/package.json" "$BROWSER_HOME/package-lock.json" "$staging/" || exit 1
        printf '\n=== %s\n' "installing Playwright's library from tests/browser/package-lock.json (${key:0:12}), once for this lockfile" >&2
        docker run --rm ${PROOF_RUN_PREFIX:+--name "${PROOF_RUN_PREFIX}cyfr-playwright-install-$$-$(od -An -N4 -tx1 /dev/urandom | tr -d ' \n')"} \
          ${HEAVY_CHECK_CPUS:+--cpuset-cpus "$HEAVY_CHECK_CPUS"} \
          -u "$(id -u):$(id -g)" -e HOME=/tmp -e npm_config_update_notifier=false \
          -v "$staging:/install" -w /install "$PLAYWRIGHT_IMAGE" \
          npm ci --ignore-scripts --no-audit --no-fund --loglevel=error >&2 || exit 1
        [ -d "$staging/node_modules/playwright-core" ] || exit 1
        : >"$staging/complete"
        mv -T "$staging" "$dir"
      ) 9>"$base/$key.lock"
  }; then
    fail "Playwright's library was not installed from tests/browser/package-lock.json into $dir"
  fi
  printf '%s' "$dir"
}

# Run the experiment `$2` of the directory tests/`$1` in the Playwright
# image, with `$3...` as its arguments; OUT is mounted at /out. The
# experiment's directory is copied beside tests/browser, so it imports the
# harness's library as ../browser/lib.mjs and a person's client as
# ../lib/home.mjs, and the account pages are read-only where account.mjs
# finds them in the checkout. Playwright comes from /node_modules, where its
# library is mounted read-only (`browser_node_modules`), so no run changes
# it. Once the run has an
# authority, it is mounted at /authority and every browser of the
# container trusts it; WebKit then trusts it alone.
#
# A browser on the host's network would hear from the kernel of every interface
# there, and Chromium ends each connection it is making as an address comes or
# goes (ERR_NETWORK_CHANGED): as any container's does that begins or ends on the
# machine, whoever's it is. The container may open no socket to hear that by
# (seccomp.json), and Chromium goes on as one that is online. That profile stands
# in the place of Docker's own, so the container has no capability and gets none.
#
# The container shares no IPC namespace with the host. Chromium and
# Firefox keep their shared memory in /dev/shm, whose 64 MB Docker default
# is too small for them, so the container has 1 GB of its own.
playwright_run() {
  local name="$1" script="$2" modules
  shift 2
  mkdir -p "$OUT"
  modules="$(browser_node_modules)" || return 1
  local -a trust=()
  if [ -n "$BROWSER_AUTHORITY" ]; then
    trust=(
      -v "$BROWSER_AUTHORITY:/authority:ro"
      -v "$BROWSER_AUTHORITY/chromium-policy.json:/etc/opt/chrome_for_testing/policies/managed/cyfr-harness.json:ro"
      -v "$BROWSER_AUTHORITY/authority.pem:/etc/ssl/certs/ca-certificates.crt:ro"
      -e PLAYWRIGHT_FIREFOX_POLICIES_JSON=/authority/firefox-policies.json
    )
  fi
  # Named after the run under PROOF_RUN_PREFIX, so one a killed proof
  # leaves is found by that name, and placed on the processors the check
  # holds (HEAVY_CHECK_CPUS) when it is given them.
  docker run --rm ${PROOF_RUN_PREFIX:+--name "${PROOF_RUN_PREFIX}cyfr-playwright-$$-$(od -An -N4 -tx1 /dev/urandom | tr -d ' \n')"} \
    ${HEAVY_CHECK_CPUS:+--cpuset-cpus "$HEAVY_CHECK_CPUS"} \
    --network host --shm-size=1g \
    --cap-drop ALL --security-opt no-new-privileges --security-opt "seccomp=$BROWSER_HOME/seccomp.json" \
    -u "$(id -u):$(id -g)" -e HOME=/tmp \
    -v "$ROOT/tests:/tests:ro" -v "$ROOT/web/account:/tmp/web/account:ro" \
    -v "$ROOT/contracts/vectors:/tmp/contracts/vectors:ro" -v "$OUT:/out" \
    -v "$modules/node_modules:/node_modules:ro" \
    ${trust[@]+"${trust[@]}"} \
    "$PLAYWRIGHT_IMAGE" \
    sh -c 'set -e
           mkdir -p /tmp/tests
           cp -R /tests/browser /tmp/tests/browser
           rm -rf /tmp/tests/browser/node_modules
           cp -R /tests/lib /tmp/tests/lib
           [ "$0" = browser ] || cp -R "/tests/$0" "/tmp/tests/$0"
           cd "/tmp/tests/$0"
           exec node "$@"' \
    "$name" "$script" "$@"
}

#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
#
# Starts the stack as it is deployed and proves that its two programs are two
# users of this machine's kernel, neither of whom has what is the other's:
#   scripts/stack-smoke.sh [--image IMAGE] [--locus IMAGE] [--browsers]
#
# IMAGE is Dockerfile's, which is built here and removed after when
# none is given. With --locus the Locus of that image and its guard
# are started too: the home keeps one stream to it, and nothing of it reaches
# the home. That needs the AppArmor profile loaded
# (scripts/ci/apparmor-profile.sh).
# With --browsers the home is met in Chromium, Firefox and WebKit, as the
# image and the library of tests/browser have them (browsers.mjs).
#
# It takes about 75 seconds of a built image: 60 of them the teller is idle,
# which is how long it waits before it ends, and that it is there again, cold,
# is what is proved last. The stack is a copy of what scripts/stack-files lists,
# with a name, a network and ports of its own. It, its volumes, its folders,
# the image it built and each it had to fetch are removed however it ends. An
# image that was there stays.
#
# Exit 0 when all held, 1 at the first that did not, 64 on usage.
set -euo pipefail

usage="usage: $0 [--image IMAGE] [--locus IMAGE] [--browsers]"
refuse() { echo "$1" >&2; exit 64; }
image='' locus='' browsers=false
while [ "$#" -gt 0 ]; do
  if [ "$1" = --browsers ]; then browsers=true; shift; continue; fi
  [ "$#" -ge 2 ] && [ -n "$2" ] || refuse "$usage"
  case $1 in
    --image | --locus) printf -v "${1#--}" %s "$2" ;;
    *) refuse "$usage" ;;
  esac
  shift 2
done

root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)
name=${PROOF_RUN_PREFIX:-}cyfr-stack-smoke-$$
tools=busybox:1.37-musl@sha256:ab3c17bffe320906cb217e1ef8d840a2c188a4a133b53216f6f10acb6360981d
tree=$(mktemp -d "${TMPDIR:-/tmp}/$name.XXXXXX")
built='' fetched=()
# borrow IMAGE: has it here, and removed at the end when it was not.
borrow() {
  docker image inspect "$1" >/dev/null 2>&1 && return
  fetched+=("$1")
  docker pull --quiet "$1" >/dev/null
}
compose() { docker compose --project-name "$name" --project-directory "$tree" "$@"; }
cleanup() {
  status=$?
  trap - EXIT
  if [ "$status" != 0 ] && [ -e "$tree/.env" ]; then
    compose ps --all >&2 || true
    compose logs --tail 20 --no-color >&2 || true
  fi
  if [ -e "$tree/.env" ]; then
    compose --profile '*' down --volumes --remove-orphans --timeout 5 >/dev/null 2>&1 || true
  fi
  docker rm --force "$name-listens" >/dev/null 2>&1 || true
  # What the home's users made is theirs to remove, or root's.
  docker run --rm --network none --volume "$tree:/tree" "$tools" rm -rf /tree/data >/dev/null 2>&1 || true
  rm -rf "$tree"
  # One that another container has by now is refused, and stays.
  for made in $built "${fetched[@]}"; do docker image rm "$made" >/dev/null 2>&1 || true; done
  exit "$status"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

began=$EPOCHSECONDS
ok() { printf 'ok  %3ss  %s\n' "$((EPOCHSECONDS - began))" "$*"; }
fail() { echo "FAIL: $*" >&2; exit 1; }
# until WHAT SECONDS COMMAND...: waits until COMMAND holds.
until_so() {
  local what=$1 end=$((EPOCHSECONDS + $2))
  shift 2
  until "$@"; do
    [ "$EPOCHSECONDS" -lt "$end" ] || fail "never: $what"
    sleep 0.5
  done
}

borrow "$tools"
if [ -z "$image" ]; then
  built=$name image=$name
  docker build --quiet --tag "$image" --file "$root/Dockerfile" "$root" >/dev/null
  ok 'the image is built'
fi
while IFS= read -r file; do
  case $file in '' | '#'*) continue ;; esac
  mkdir -p "$tree/$(dirname "$file")"
  cp -p "$root/$file" "$tree/$file"
done <"$root/scripts/stack-files"

# --- it starts -------------------------------------------------------------

# A name whose certificate is Caddy's own authority's: no other is asked for one.
host=home.localhost
# One of 254 networks nobody else is likely on.
export CYFR_NET=172.16.$((RANDOM % 200 + 20))
"$tree/scripts/prepare-home.sh" --image "$image" --host "$host" >/dev/null
export CYFR_HTTP_PORT=127.0.0.1:0 CYFR_HTTPS_PORT=127.0.0.1:0
borrow "$(compose --profile domain config --images caddy | grep '^caddy')"
compose --profile domain up --detach --quiet-pull cyfrd teller caddy >"$tree/up.log" 2>&1 || { cat "$tree/up.log" >&2; fail 'the stack does not start'; }
container() { compose --profile '*' ps --all --quiet "$1"; }
declare -A id
for service in cyfrd teller caddy; do id[$service]=$(container "$service"); done
of() { docker inspect --format "$2" "${id[$1]}"; }

page=$tree/page
loopback() {
  docker run --rm --network "container:${id[cyfrd]}" --cap-drop ALL "$tools" wget -q -O - "http://localhost:4000/" >"$page" 2>/dev/null &&
    grep -q '/_k/[0-9a-f]*\.js' "$page"
}
until_so 'the home answers on its loopback' 30 loopback
ok 'cyfrd answers GET / on its loopback with the kernel document'

https=$(compose port caddy 443)
edge() { curl --silent --show-error --fail --insecure --max-time 5 --resolve "$host:${https##*:}:127.0.0.1" --output "$page.edge" "https://$host:${https##*:}/" 2>/dev/null; }
until_so 'the home answers through Caddy' 30 edge
cmp -s "$page" "$page.edge" || fail 'what Caddy passes on is not what the home answers'
ok 'and over HTTPS, through Caddy and its own socket'

# --- as two users ----------------------------------------------------------

declare -A user=([cyfrd]=10001 [teller]=10002)
for service in cyfrd teller; do
  status=/proc/$(of "$service" '{{.State.Pid}}')/status
  field() { sed -n "s/^$1:[[:space:]]*//p" "$status" | tr '\t' ' '; }
  uid=${user[$service]}
  [ "$(field Uid)" = "$uid $uid $uid $uid" ] || fail "$service runs as $(field Uid)"
  [ "$(field CapEff)$(field CapPrm)$(field CapBnd)" = "$(printf '0%.0s' {1..48})" ] || fail "$service holds a right"
  [ "$(field NoNewPrivs) $(field Seccomp)" = '1 2' ] || fail "$service may gain a right, or make any call"
  [ "$(of "$service" '{{.HostConfig.ReadonlyRootfs}} {{.HostConfig.Privileged}}')" = 'true false' ] || fail "$service can write its root"
done
ok 'they are users 10001 and 10002, with no right, and can gain none'
[ "$(of teller '{{.HostConfig.Memory}} {{.HostConfig.MemorySwap}}')" = '134217728 134217728' ] ||
  fail "the teller has $(of teller '{{.HostConfig.Memory}} of memory, {{.HostConfig.MemorySwap}} with swap')"
ok 'the teller has 128 MiB, and no swap'

mounts() { of "$1" '{{range .Mounts}}{{.Destination}} {{end}}' | tr ' ' '\n' | sed '/^$/d' | sort | paste -sd ' '; }
[ "$(mounts cyfrd)" = '/run/cyfr /run/cyfr-edge /run/cyfr-link /run/cyfr-locus /srv/cyfr/home' ] || fail "cyfrd has $(mounts cyfrd)"
[ "$(mounts teller)" = '/run/cyfr /run/cyfr-locus /srv/cyfr/teller' ] || fail "the teller has $(mounts teller)"

# The same users, where all three folders are: what stops them is whose they
# are. That each reads its own is the control.
as() { # UID SCRIPT
  docker run --rm --network none --user "$1:10001" --cap-drop ALL --security-opt no-new-privileges \
    --volume "$tree/data:/data" "$tools" sh -c "$2" 2>&1
}
stands=$(docker run --rm --network none --volume "$tree/data:/data:ro" "$tools" stat -c '%a %u:%g %n' /data /data/home /data/teller /data/run /data/run/teller.sock /data/locus /data/locus/homes)
[ "$stands" = "711 0:0 /data
700 10001:10001 /data/home
700 10002:10001 /data/teller
1770 0:10001 /data/run
660 10002:10001 /data/run/teller.sock
711 0:0 /data/locus
700 0:0 /data/locus/homes" ] || fail "the folders are not as they were made: $stands"
# What the home and its Locus know each other by is each its reader's alone, and
# nothing is left of how it was put there.
held=$(docker run --rm --network none --volume "$tree/data:/data:ro" "$tools" sh -c 'cd /data && stat -c "%a %u:%g %n" locus/homes/* home/home.json && ls -A locus/homes home | grep -c "\.new$"' || true)
grep -qxE '400 0:0 locus/homes/[a-z2-7]{16}\.json' <<<"$held" && [ "$(sed 1d <<<"$held")" = '400 10001:10001 home/home.json
0' ] || fail "what they know each other by is not as it was put: $held"
as 10001 'cat /data/home/home.db >/dev/null && ls /data/teller; ls /data/locus/homes; touch /data/teller/x; rm -f /data/run/teller.sock; test -S /data/run/teller.sock && echo there' >"$tree/home" || true
as 10002 'cat /data/teller/keyring.json >/dev/null && ls /data/home; cat /data/home/home.json; touch /data/home/x' >"$tree/teller" || true
[ "$(grep -c 'Permission denied' "$tree/home")" = 3 ] && grep -q 'Operation not permitted' "$tree/home" && grep -qx there "$tree/home" ||
  fail "the home's user: $(cat "$tree/home")"
[ "$(grep -c 'Permission denied' "$tree/teller")" = 3 ] && [ "$(wc -l <"$tree/teller")" = 3 ] || fail "the teller's user: $(cat "$tree/teller")"
ok "neither opens the other's folder, the home cannot take the teller's socket away, and does not list whom its Locus knows"

got=0
docker run --rm --network none --user 10001:10001 --cap-drop ALL --entrypoint /usr/local/bin/cyfr-teller --volume "$tree/data:/srv/cyfr" \
  "$image" --dir /srv/cyfr/teller --socket /run/cyfr/teller.sock --home-uid 10001 >"$tree/same" 2>&1 || got=$?
[ "$got" = 78 ] || fail "a teller that is the home's user ended with $got: $(cat "$tree/same")"
ok "a teller that is the home's own user is refused, exit 78"
docker run --rm --network none --user 10002:10001 --cap-drop ALL --read-only --entrypoint /usr/local/bin/cyfr-teller "$image" --self-test >"$tree/self" 2>&1 ||
  fail "the image's teller does not hold: $(cat "$tree/self")"
ok "the image's teller seals, narrows and opens"

# --- in three browsers -----------------------------------------------------

if $browsers; then
  playwright=$(sed -n 's/^PLAYWRIGHT_IMAGE="\(.*\)"$/\1/p' "$root/tests/browser/harness.sh")
  [ -n "$playwright" ] || fail "tests/browser/harness.sh names no Playwright image"
  borrow "$playwright"
  mkdir -p "$tree/browsers/scripts" "$tree/browsers/tests/browser"
  cp "$root/tests/browser/package.json" "$root/tests/browser/package-lock.json" "$tree/browsers/"
  cp "$root/scripts/browsers.mjs" "$tree/browsers/scripts/"
  cp "$root/tests/browser/launch.mjs" "$tree/browsers/tests/browser/"
  in_playwright() { docker run --rm --user "$(id -u):$(id -g)" --env HOME=/tmp --env npm_config_update_notifier=false --volume "$tree/browsers:/browsers" --workdir /browsers "$@"; }
  in_playwright "$playwright" npm ci --ignore-scripts --no-audit --no-fund --loglevel=error >/dev/null
  front=$(docker inspect --format "{{(index .NetworkSettings.Networks \"${name}_edge\").IPAddress}}" "${id[caddy]}")
  in_playwright --network "${name}_edge" --add-host "$host:127.0.0.1" --shm-size 1g "$playwright" \
    node scripts/browsers.mjs "$host" "$front" https://cyfr.run >"$tree/met" 2>&1 || fail "a browser does not meet the home: $(cat "$tree/met")"
  ok "$(paste -sd ',' "$tree/met" | sed 's/,/, /g')"
fi

# --- with its Locus --------------------------------------------------------

if [ -n "$locus" ]; then
  export CYFR_LOCUS_IMAGE=$locus
  compose --profile locus up --detach --wait --wait-timeout 120 locus-guard locus >"$tree/up.log" 2>&1 || { cat "$tree/up.log" >&2; fail 'Locus does not start'; }
  id[locus]=$(container locus)
  # From the space a process of Locus's is in, found by its command. Its
  # user would not do: the relay of each runner is the runtime's user too, and
  # is in the guard's space, from which nobody reaches anything.
  from_space() { # COMMAND ADDRESS
    docker run --rm --privileged --pid "container:${id[locus]}" "$tools" sh -c '
      for process in /proc/[0-9]*; do
        command=$(tr "\0" " " <"$process/cmdline" 2>/dev/null) || continue
        case ${command#/usr/local/bin/} in
          "$1 "*) exec nsenter -t "${process#/proc/}" -n wget -T 5 -S -O /dev/null "http://$2/" 2>&1 ;;
        esac
      done
      echo "no process is $1"' sh "$1" "$2" || true
  }
  # The home's one connection to it, from where it dialled. A hello that was
  # refused would have closed it, and another be there a second later.
  stream() {
    docker run --rm --network "container:${id[cyfrd]}" --cap-drop ALL "$tools" netstat -tn |
      awk -v at="$CYFR_NET." 'index($5, at) == 1 && $5 ~ /:4200$/ && $6 == "ESTABLISHED" { print $4 }'
  }
  keeps_one() { local had; had=$(stream) && [ -n "$had" ] && sleep 1 && [ "$(stream)" = "$had" ]; }
  until_so 'the home keeps a stream to its Locus' 30 keeps_one
  [ "$(stream | wc -l)" = 1 ] || fail "the home has more than one stream to its Locus: $(stream)"
  # Whoever is on their network reaches what listens beside the home, so that
  # a refusal is the guard's.
  docker run --detach --rm --name "$name-listens" --network "container:${id[cyfrd]}" "$tools" httpd -f -p 4300 >/dev/null
  reached() { # What it has nothing for it answers, and wget fails for that.
    answered=$(docker run --rm --network "${name}_locus" "$tools" wget -T 5 -S -O /dev/null "http://$CYFR_NET.2:4300/" 2>&1) || true
    grep -q 'HTTP/1.1 404' <<<"$answered"
  }
  until_so 'something listens beside the home' 10 reached
  refused() { # COMMAND ADDRESS
    answered=$(from_space "$1" "$2")
    grep -q "can't connect\|timed out" <<<"$answered" || fail "$1 reaches $2: $answered"
  }
  for address in 2 130; do
    for process in 'cyfr-locus serve' 'cyfr-locus role runtime' 'cyfr-locus role builds' 'cyfr-locus role backends'; do
      refused "$process" "$CYFR_NET.$address:4300"
    done
  done
  docker rm --force "$name-listens" >/dev/null
  ok 'the carried Locus, its three roles and its guard are healthy, the home keeps one stream to it, and nothing of it reaches the home'
fi

# --- and the teller comes back cold ---------------------------------------

first=$(of teller '{{.State.StartedAt}}')
again() { [ "$(of teller '{{.RestartCount}}')" -ge 1 ] && [ "$(of teller '{{.State.Running}} {{.State.StartedAt}}')" != "true $first" ] && [ "$(of teller '{{.State.Running}}')" = true ]; }
until_so 'the teller ended once it was idle, and was started again' 90 again
[ "$(of teller '{{.State.ExitCode}}')" = 0 ] || fail "the teller ended with $(of teller '{{.State.ExitCode}}')"
loopback || fail 'the home does not answer once its teller was started again'
ok 'the teller ended when it was idle and is there again, and the home answers'

compose stop cyfrd >/dev/null 2>&1
[ "$(of cyfrd '{{.State.ExitCode}}')" = 0 ] || fail "cyfrd closed with $(of cyfrd '{{.State.ExitCode}}')"
compose start cyfrd >/dev/null 2>&1
until_so 'the home opens again, with the teller that was started again' 30 loopback
ok 'the home closes with 0 and opens again with the cold teller'

#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
#
# One home of the machine's, the NTH: `cyfrd`, `cyfr-teller` and the carried
# Locus, each under a user of its own. Whoever asks for it comes by port 8000
# and its number, and the world it knows is at the port of the host that it is told
# of.
set -eu
nth=$1 told=/told/$1 at=/v/$1
cyfrd=10001 teller=10002 locus=10003
says() { while IFS= read -r line; do printf '%s %s: %s\n' "$nth" "$1" "$line" >/dev/console; done; }
as() { user=$1; shift; setpriv --reuid "$user" --regid "${group:-$user}" --clear-groups --no-new-privs --bounding-set=-all "$@"; }

mkdir -p "$at/home" "$at/teller" "$at/run-teller" "$at/run-home" "$at/locus/homes" "$at/locus/public"
cp "$told/policy.json" "$at/teller/policy.json"
cp "$told/description.json" "$at/run-home/description.json"
id=$(cat "$told/id")
cp "$told/known.json" "$at/locus/homes/$id.json"
chmod 0600 "$at/teller/policy.json"
chmod 0400 "$at/run-home/description.json" "$at/locus/homes/$id.json"
chown -R $locus:$locus "$at/locus" && chmod 0711 "$at/locus" && chmod 0700 "$at/locus/homes" && chmod 0755 "$at/locus/public"
chown -R $teller:$teller "$at/teller" && chmod 0700 "$at/teller"
chown -R $cyfrd:$cyfrd "$at/home" "$at/run-home" && chmod 0700 "$at/home" && chmod 0750 "$at/run-home"
chown $teller:$cyfrd "$at/run-teller" && chmod 2770 "$at/run-teller"
mkdir -p /home/cyfr /teller /run/teller /run/home /locus /run/cyfr-locus
mount --bind "$at/home" /home/cyfr
mount --bind "$at/teller" /teller
mount --bind "$at/run-teller" /run/teller
mount --bind "$at/run-home" /run/home
mount --bind "$at/locus" /locus
mount --bind "$at/locus/public" /run/cyfr-locus

# The world's names lead to an address of this home's alone, and from there to
# the host. It is a private one, which a home sends to where its operator says
# so, and not the machine's own, which it never sends to.
world=10.0.3.$((nth + 1))
ip address add "$world/32" dev lo
{ echo '127.0.0.1 localhost'; sed "s/^/$world /" "$told/names"; } >"$at/hosts"
mount --bind "$at/hosts" /etc/hosts
socat "TCP-LISTEN:443,bind=$world,fork,reuseaddr" "TCP:10.0.2.2:$(cat "$told/outside")" &
socat "TCP-LISTEN:$((8000 + nth)),fork,reuseaddr" UNIX-CONNECT:/run/home/http.sock &
# The home's folder, whole, for whoever looks for something in it.
socat "TCP-LISTEN:$((8100 + nth)),fork,reuseaddr" SYSTEM:"tar -C $at/home -cf - ." &

as $cyfrd /built/cyfrd admin setup-link --description /run/home/description.json 2>&1 | says setup
# Its standard input is its keeper's, and stays open.
sleep infinity | as $locus env -i $(cat "$told/locus") /built/role role runtime --runner /built/runner --locus /locus 2>&1 | says locus &
# It ends by itself for want of anything asked of it, and is started again, as it
# is whatever it ended by.
while :; do
  code=0
  group=$teller as $teller /built/cyfr-teller --dir /teller --socket /run/teller/teller.sock --home-uid $cyfrd --locus-identities /run/cyfr-locus/locus.json || code=$?
  echo "ended with $code"
done 2>&1 | says teller &
# A home that did nothing for 14 s gives itself up, as where the whole machine
# is put away and brought back, and whoever keeps it starts it again. What it
# writes its state to is the home's own user's, as it asks.
while :; do
  as $cyfrd sh -c '/built/cyfrd serve --description /run/home/description.json 5>&1 2>&1 | cat'
  echo "ended"
  sleep 1
done | says cyfrd

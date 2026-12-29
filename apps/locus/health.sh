#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
#
# The Locus container's health (Dockerfile.locus HEALTHCHECK): healthy when
# each of its three roles answers at its port, and never without the folder
# homes have their files in (/srv/locus/homes), which is what starts them. A
# role process listens in a space of its own, which its guard forwards the
# role's port to from the guard's island addresses alone (the guard's, reach
# `role`), so each probe asks the first of those addresses, the way cyfr
# reaches the role. None names a home or has a key of one, so a Locus that
# has no home yet is asked as any other:
#
#   runtime   the connection a home makes, under the key the homes know this
#             Locus by, but for the hello (cyfr-locus stream-check)
#   builds    the builds wire's health operation (Prima.BuilderProtocol)
#   backends  the backends wire's health operation (Prima.LocusBackends)
#
# Each wire refuses a health body at another version, so a step of a
# wire's version moves its body here (tests/imagesuite_test.py holds each to its
# wire). It names the first role that does not answer, and exits 1.
set -eu

# The first IPv4 address of this namespace's own on an island subnet: a
# local address, from the kernel's routing tables, inside the on-link
# subnet of an interface other than the loopback and the spaces' pairs.
island_address() {
  awk '
    function hex(s,    i, n) {
      n = 0
      for (i = 1; i <= length(s); i++) n = n * 16 + index("0123456789ABCDEF", toupper(substr(s, i, 1))) - 1
      return n
    }
    function le(h) { return ((hex(substr(h, 7, 2)) * 256 + hex(substr(h, 5, 2))) * 256 + hex(substr(h, 3, 2))) * 256 + hex(substr(h, 1, 2)) }
    function num(a,    p) { split(a, p, "."); return ((p[1] * 256 + p[2]) * 256 + p[3]) * 256 + p[4] }
    FILENAME == "/proc/net/route" {
      if (FNR > 1 && $1 != "lo" && $1 !~ /^sp[0-9]+$/ && $3 == "00000000" && $8 != "00000000") {
        n++; lo[n] = le($2); hi[n] = lo[n] + 4294967296 - le($8) - 1
      }
      next
    }
    /\|-- / { a = $2 }
    /\/32 host LOCAL/ {
      v = num(a)
      for (i = 1; i <= n; i++) if (lo[i] <= v && v <= hi[i]) { print a; exit }
    }
  ' /proc/net/route /proc/net/fib_trie
}

if [ ! -d /srv/locus/homes ]; then
  echo "locus: no role is started: the folder homes have their files in, /srv/locus/homes, is not there" >&2
  exit 1
fi

address="$(island_address)"
if [ -z "$address" ]; then
  echo "locus: no island address in this network namespace" >&2
  exit 1
fi

cyfr-locus stream-check "$address:4200" || exit 1

curl -fsS -o /dev/null -X POST -H 'content-type: application/json' -d '{"version":4}' \
  "http://$address:4100/locus/v1/builds/health" \
  || { echo "locus: builds does not answer at $address:4100" >&2; exit 1; }

curl -fsS -o /dev/null -X POST -H 'content-type: application/json' -d '{"version":10}' \
  "http://$address:4101/locus/v1/backends/health" \
  || { echo "locus: backends does not answer at $address:4101" >&2; exit 1; }

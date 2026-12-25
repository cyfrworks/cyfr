# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
#
# What run-hosting-bench.sh and measure-k11.sh measure in: the hosting
# stand-in and its stand-in home (hostd/, which is the build's context), and
# the Python that reads /proc. It ships nowhere. The base is the release the
# homes' programs are built on, whose C library they are linked to.
FROM golang:1.27.5-alpine@sha256:8a75a689dd0c842764e6df05ff6d8a06fd2c2824f3668352f747bef28e6b39fa AS build
WORKDIR /src
COPY . .
# Without cgo it is one static program, and sets what it hands down to every
# child on each of its own threads (main.go, harden).
RUN CGO_ENABLED=0 go build -trimpath -o /out/cyfr-hostd . \
  && CGO_ENABLED=0 go build -trimpath -o /out/fake/cyfrd ./fakehome \
  && cp /out/fake/cyfrd /out/fake/cyfr-teller

FROM ubuntu:26.04@sha256:6a06111c3b0a8600feadb270aec771dc239bf407b25625f93f44ab00e11f4d3c
RUN apt-get update && apt-get install -y --no-install-recommends python3 && rm -rf /var/lib/apt/lists/*
COPY --from=build /out/ /programs/
# Nobody, until a run says otherwise: hostd starts each home as a user of its
# own, and what reads /proc reads other users' processes, so both ask for 0.
USER 65534:65534

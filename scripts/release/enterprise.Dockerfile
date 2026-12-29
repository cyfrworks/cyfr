# syntax=docker/dockerfile:1
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
#
# A hosting machine's image: a CYFR's own, given the program that runs many of
# them, cyfr-hostd (enterprise/, Fair Source), and both licences.
#   docker build --build-arg CYFR=IMAGE [--build-arg VERSION=RELEASE] \
#     --build-context hosting=enterprise --file scripts/release/enterprise.Dockerfile .
#
# CYFR is Dockerfile's image, whose cyfrd and cyfr-teller each home is
# opened with, and `hosting` the program's folder, which no build of CYFR's
# own image holds. VERSION is the release the image is of, which
# `cyfr-hostd version` says; without it the program says it is of none.
ARG CYFR

FROM golang:1.27.5-alpine@sha256:8a75a689dd0c842764e6df05ff6d8a06fd2c2824f3668352f747bef28e6b39fa AS hostd
WORKDIR /src
COPY --from=hosting go.mod go.sum ./
RUN go mod download
COPY --from=hosting cmd/ cmd/
COPY --from=hosting internal/ internal/
ARG VERSION=""
RUN CGO_ENABLED=0 go build -mod=readonly -trimpath -ldflags "-s -w ${VERSION:+-X main.version=${VERSION}}" -o /out/cyfr-hostd ./cmd/cyfr-hostd

FROM ${CYFR}
LABEL org.opencontainers.image.licenses="Apache-2.0 AND FSL-1.1-Apache-2.0"
COPY FAIR_SOURCE.md /usr/share/doc/cyfr/
COPY --from=hostd /out/ /usr/local/bin/
# What the machine's one Locus is started by, which its operator does: a CYFR's
# own two services and what differs on a hosting machine, the profiles they are
# confined with where the first says that they are, and the name of the keeper's.
COPY docker-compose.yml /usr/local/share/cyfr/locus/
COPY --from=hosting locus.compose.yml /usr/local/share/cyfr/locus/
COPY apps/locus/keeper/seccomp/container.json apps/locus/keeper/seccomp/keeper.json /usr/local/share/cyfr/locus/apps/locus/keeper/seccomp/
COPY apps/codex/internal/apparmor/name /usr/local/share/cyfr/locus/apparmor-profile
# It runs as root, since every home has two users of its own.
USER 0:0
ENTRYPOINT ["/usr/local/bin/cyfr-hostd"]

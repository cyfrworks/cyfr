# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
#
# The Compose proof's Tailscale stand-in (main.go says what it reproduces,
# and that it certifies no Tailscale binary): BASE, the caddy service's
# image docker-compose.yml pins, with the stand-in installed as
# tailscale, containerboot and standin, and containerboot the command, as
# the tailscale/tailscale image runs it, and as its user, root: `cyfr` joins a
# tailnet in a container of the image that names no user
# (apps/codex/internal/access/join.go), and docker-compose.yml's tailscale
# service is root too, in the home's group and with every capability dropped.
# build.sh builds the program and names BASE.
ARG BASE
FROM ${BASE}
COPY --chmod=755 standin /usr/local/bin/standin
RUN ln -s standin /usr/local/bin/tailscale && ln -s standin /usr/local/bin/containerboot \
    && mkdir -p /var/lib/tailscale
USER 0:0
CMD ["/usr/local/bin/containerboot"]

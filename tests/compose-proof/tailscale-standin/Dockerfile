# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
#
# The Compose proof's Tailscale stand-in (main.go says what it reproduces,
# and that it certifies no Tailscale binary): BASE, the caddy service's
# image docker-compose.yml pins, with the stand-in installed as
# tailscale, containerboot and standin, and containerboot the command, as
# the tailscale/tailscale image runs it. A node is started as the stack starts
# one, whose user docker-compose.yml names (0:10001), and its state is that
# user's; whoever only fetches or answers is nobody. build.sh builds the
# program and names BASE.
ARG BASE
FROM ${BASE}
COPY --chmod=755 standin /usr/local/bin/standin
RUN ln -s standin /usr/local/bin/tailscale && ln -s standin /usr/local/bin/containerboot \
    && mkdir -p /var/lib/tailscale
USER 10001:10001
CMD ["/usr/local/bin/containerboot"]

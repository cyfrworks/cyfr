# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
#
# A small Linux that holds the proof's homes where a system has no containers
# (`machine.mjs`): its kernel, and all of the rest as the archive a kernel
# unpacks into memory as it starts. build.sh beside this makes both.
ARG HOMES
FROM ${HOMES} AS homes

FROM alpine:3.22@sha256:49340b346798875b5592e5d420241f2f9cfba5f47e62ebb1446a1b34734e898f AS kernel
# With the kernel, the modules it finds a network card with, in the order they go in.
RUN apk add --no-cache linux-virt \
  && mkdir /modules \
  && modprobe --show-depends --set-version "$(ls /lib/modules)" virtio_net | sed 's/^insmod //' \
    | while read -r module; do nth=$((${nth:-0} + 1)); gunzip -c "$module" >"/modules/$nth.ko"; done \
  && test -s /modules/1.ko

FROM debian:trixie-slim@sha256:faa19aad47c2bab02ff384beff2e98af8a452d6a089015a639b502e123d48979 AS root
RUN apt-get update \
  && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends cpio iproute2 kmod socat \
  && rm -rf /var/lib/apt/lists/*
COPY --from=kernel /boot/vmlinuz-virt /boot/
COPY --from=kernel /modules/ /modules/
COPY --from=homes /usr/local/bin/cyfrd /usr/local/bin/cyfr-teller /built/
COPY --from=homes /usr/share/cyfr/prism/ /prism/
COPY --from=homes /usr/share/cyfr/seed/ /seed/
COPY runner role /built/
COPY init home.sh /
RUN chmod -R a+rX /built /prism /seed && chmod 0755 /init /home.sh /built/*
RUN mkdir /out \
  && cp /boot/vmlinuz-virt /out/kernel \
  && find / -xdev \( -path /out -o -path /proc -o -path /sys -o -path /dev -o -path /boot -o -path /usr/share/doc -o -path /usr/share/locale -o -path /var/lib/dpkg -o -path /var/cache \) -prune -o -print \
    | cpio --quiet --create --format newc | gzip -1 >/out/root

# Nothing is run of it: build.sh takes the two files out.
FROM scratch
COPY --from=root /out/ /
USER 65534:65534

# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
#
# The desktop of linux.mjs: prism-platform's own machine, with its login manager,
# its keyring and what the app is run with, and what a desktop has beside those:
# the tree its programs tell assistive programs of, and what this machine's
# Chrome needs, which is laid in as the system's browser.
ARG MACHINE
FROM ${MACHINE}
USER root

RUN apt-get update \
  && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
    at-spi2-core \
    ca-certificates \
    curl \
    desktop-file-utils \
    fonts-dejavu-core \
    gir1.2-atspi-2.0 \
    grim \
    i3lock \
    imagemagick \
    libasound2t64 \
    libatomic1 \
    libcups2t64 \
    libgbm1 \
    libnss3 \
    libxcomposite1 \
    libxdamage1 \
    libxrandr2 \
    libxres1 \
    python3-gi \
    shared-mime-info \
    socat \
    sway \
    x11-utils \
    xclip \
    xdg-utils \
    xss-lock \
  && rm -rf /var/lib/apt/lists/*

COPY browser.desktop /usr/share/applications/
COPY mimeapps.list /etc/xdg/mimeapps.list
COPY sway.conf /etc/
COPY browser.sh hand.py notices.py panel.py wall.sh wayland.sh /

# As in the machine it is made of: whoever starts it says that systemd is root.
USER ada

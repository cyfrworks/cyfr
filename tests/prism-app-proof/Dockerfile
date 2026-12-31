# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
#
# The desktop of slice.sh: prism-platform's own machine, with its login manager
# and its keyring, and what a desktop has beside those: a window manager, the
# tree its programs tell assistive programs of, WebKitGTK, and what this
# machine's Chrome needs, which is laid in as the system's browser.
ARG MACHINE
FROM ${MACHINE}

RUN apt-get update \
  && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
    at-spi2-core \
    ca-certificates \
    fonts-dejavu-core \
    gir1.2-atspi-2.0 \
    imagemagick \
    libasound2t64 \
    libatomic1 \
    libcups2t64 \
    libgbm1 \
    libnss3 \
    libwebkit2gtk-4.1-0 \
    libxcomposite1 \
    libxdamage1 \
    libxrandr2 \
    libxres1 \
    openbox \
    python3-gi \
    shared-mime-info \
    socat \
    xdg-utils \
  && rm -rf /var/lib/apt/lists/*

COPY prism.desktop browser.desktop /usr/share/applications/
COPY mimeapps.list /etc/xdg/mimeapps.list
COPY browser.sh hand.py /

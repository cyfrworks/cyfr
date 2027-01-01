# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
#
# A desktop for run.sh: systemd with its login manager, polkit with a window for
# it, and GNOME's keyring with its own, all of them Ubuntu's and none a stand-in.
# Two people have an account, and `session@` seats one as a display manager does.
#
# The machine it runs on is not to sleep. So the login manager's sleep starts a
# program that waits, and run.sh lays a file over the kernel's own switch.
FROM ubuntu:26.04@sha256:a8417def3fc37c2d8cf513fe69ef871d415a45a27847779fae461c5047710edd AS desktop

RUN apt-get update \
  && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
    dbus \
    dbus-user-session \
    gnome-keyring \
    libpam-systemd \
    libsecret-tools \
    mate-polkit \
    polkitd \
    sudo \
    systemd \
    systemd-sysv \
    xdotool \
    xvfb \
  && rm -rf /var/lib/apt/lists/* \
  && useradd --create-home ada \
  && useradd --create-home eve \
  && echo 'ada:lovelace' | chpasswd \
  && echo 'ada ALL=(root) NOPASSWD: ALL' >/etc/sudoers.d/ada \
  && systemctl mask systemd-udevd systemd-resolved systemd-networkd

COPY session@.service /etc/systemd/system/session@.service
COPY sleep.conf /etc/systemd/system/systemd-suspend.service.d/sleep.conf
COPY start.sh seated.sh x11.sh /

STOPSIGNAL SIGRTMIN+3
ENTRYPOINT ["/start.sh"]

# Whoever starts it says that systemd is root (run.sh), which starts the bus,
# polkit and the login manager. What is held to them runs as ada.
USER ada

# The desktop, with what the app itself is run with.
FROM desktop AS app
USER root
RUN apt-get update \
  && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
    bubblewrap \
    libwebkit2gtk-4.1-0 \
    openbox \
    xdg-dbus-proxy \
    xterm \
  && rm -rf /var/lib/apt/lists/*
COPY sandbox.sh /sandbox.sh
USER ada

# What is built where no stage is named: the desktop alone.
FROM desktop

# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
#
# A desktop for run.sh: systemd with its login manager, polkit, which that asks
# whom it is to wait for, and GNOME's keyring with its window, all of them
# Ubuntu's own and none a stand-in. Two people have an account, and `session@`
# seats one as a display manager does.
#
# The machine it runs on is not to sleep. So the login manager's sleep starts a
# program that waits, and run.sh lays a file over the kernel's own switch.
FROM ubuntu:26.04@sha256:a8417def3fc37c2d8cf513fe69ef871d415a45a27847779fae461c5047710edd

RUN apt-get update \
  && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
    dbus \
    dbus-user-session \
    gnome-keyring \
    libpam-systemd \
    libsecret-tools \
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
COPY start.sh seated.sh /

STOPSIGNAL SIGRTMIN+3
ENTRYPOINT ["/start.sh"]

# Whoever starts it says that systemd is root (run.sh), which starts the bus,
# polkit and the login manager. What is held to them runs as ada.
USER ada

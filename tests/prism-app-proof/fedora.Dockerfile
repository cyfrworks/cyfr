# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
#
# The desktop of linux.mjs where the system installs an .rpm: what `Dockerfile`
# beside this and the one it is made of have from Ubuntu, from Fedora. Who sits
# there and how they are seated, its sleep and its screens are the same files,
# those of the folder `platform`.
FROM fedora:45@sha256:a7d72ba2745b100a3351087472e5ee7b2450af7cf331e7673007e3817612839c

# The archive's index is fetched once more at the end and stays as it is: the
# proof has no way out to another, and updates the app by dnf.
# Fedora lets sway raise its own priority, which nobody in a container may.
RUN dnf install --quiet -y --setopt=install_weak_deps=False \
    ImageMagick \
    alsa-lib \
    at-spi2-core \
    bubblewrap \
    cups-libs \
    curl \
    dbus-daemon \
    dejavu-sans-fonts \
    desktop-file-utils \
    gnome-keyring \
    gobject-introspection \
    grim \
    libXcomposite \
    libXdamage \
    libXrandr \
    libXres \
    libatomic \
    libsecret \
    mate-polkit \
    mesa-dri-drivers \
    mesa-libgbm \
    nss \
    openbox \
    polkit \
    procps-ng \
    python3-gobject \
    shared-mime-info \
    socat \
    sudo \
    sway \
    systemd \
    systemd-pam \
    util-linux \
    webkit2gtk4.1 \
    xdg-dbus-proxy \
    xdg-utils \
    xdotool \
    xev \
    xfce4-screensaver \
    xorg-x11-server-Xvfb \
    xprop \
    xterm \
    xwininfo \
  && dnf clean all \
  && echo metadata_expire=never >>/etc/dnf/dnf.conf \
  && dnf makecache --quiet \
  && setcap -r /usr/bin/sway \
  && useradd --create-home ada \
  && echo 'ada:lovelace' | chpasswd \
  && echo 'ada ALL=(root) NOPASSWD: ALL' >/etc/sudoers.d/ada \
  && systemctl mask systemd-udevd systemd-resolved systemd-networkd

COPY --from=platform session@.service /etc/systemd/system/session@.service
COPY --from=platform sleep.conf /etc/systemd/system/systemd-suspend.service.d/sleep.conf
COPY --from=platform start.sh seated.sh x11.sh /
COPY browser.desktop /usr/share/applications/
COPY mimeapps.list /etc/xdg/mimeapps.list
COPY sway.conf /etc/
COPY browser.sh hand.py notices.py panel.py wayland.sh /

STOPSIGNAL SIGRTMIN+3
ENTRYPOINT ["/start.sh"]
USER ada

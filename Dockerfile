# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
#
# One home's image: `cyfrd` and `cyfr-teller`, Prism as it is built, the seed
# as it is shipped, and `cyfr-link`, which carries the CYFR app's requests to
# a home from any network. docker-compose.yml runs it as many times
# as there are programs, each under a user of its own.
#
# The programs are static, so nothing else is in it: no shell, no package
# and no library. It is run with a read-only root. What a home writes is in
# the three folders mounted into it (scripts/prepare-home.sh makes them), and
# those here are only where they go.
#
# Dockerfile.dockerignore names all the build is given.

# The Rust release is rust-toolchain.toml's, which `workspace-check deps`
# holds this line to.
FROM rust:1.100.1-slim-trixie@sha256:ad7ede69a91f2774ba938f9beeb7971568f056854f269b7be7b27cfb4d72062e AS programs
WORKDIR /src
COPY Cargo.toml Cargo.lock ./
# The runner's manifest alone: Cargo reads each of the workspace's, and it is no
# part of a home (Dockerfile.locus).
COPY apps/locus/runner/Cargo.toml apps/locus/runner/
COPY contracts/ contracts/
COPY crates/ crates/
COPY wit/ wit/
# The target is named, so that what runs in the build itself, a macro or a
# build script, is not linked as the programs are. One that is not static
# names the loader it needs, and is refused here. The target outlives a build
# and Cargo goes by a file's date, which scripts/image.sh gives them all alike:
# what is the home's own is dated now, so that it is built from what is here.
RUN --mount=type=cache,target=/usr/local/cargo/registry \
    --mount=type=cache,target=/src/target \
    set -eu; \
    find contracts crates wit -type f -exec touch {} +; \
    triple="$(rustc -vV | sed -n 's/^host: //p')"; \
    RUSTFLAGS='-C target-feature=+crt-static' \
      cargo build --locked --release --target "$triple" -p cyfrd -p teller --bins; \
    mkdir /out; \
    for program in cyfrd cyfr-teller; do \
      cp "target/$triple/release/$program" /out/; \
      if readelf --program-headers "/out/$program" | grep INTERP; then \
        echo "$program is not static" >&2; exit 1; \
      fi; \
    done

# The link service, with the build tags the pinned tailcat ships in its
# build-tags.txt, which leave out captive-portal detection, log upload,
# client metrics and the port mapper. The Go release is apps/codex/go.mod's.
FROM golang:1.27.5-alpine@sha256:8a75a689dd0c842764e6df05ff6d8a06fd2c2824f3668352f747bef28e6b39fa AS link
WORKDIR /src
COPY apps/codex/go.mod apps/codex/go.sum ./
RUN go mod download
COPY apps/codex/cmd/cyfr-link/ cmd/cyfr-link/
COPY apps/codex/internal/link/ internal/link/
RUN set -eu; \
    tags="$(cat "$(go list -m -f '{{.Dir}}' github.com/tailscale/tailcat)/build-tags.txt")"; \
    CGO_ENABLED=0 go build -trimpath -ldflags='-s -w' -tags "$tags" -o /out/cyfr-link ./cmd/cyfr-link

FROM node:26-trixie-slim@sha256:a74d637856659a6f5bb7e8e815a0c9c0be1901711ae0d0279c1e8a53e8d0c27e AS prism
WORKDIR /src
COPY web/prism/package.json web/prism/package-lock.json ./
RUN npm ci --ignore-scripts --no-audit --no-fund
COPY web/prism/ ./
# Which release this is, the terms that a part of it is under, and what the
# faces of a crew are drawn from, where the build reads them: two folders above
# its own.
COPY Cargo.toml /
COPY LICENSES/Apache-2.0.txt /LICENSES/
COPY seed/entries/local/s/cyfr/ /seed/entries/local/s/cyfr/
RUN npm run build

# The users and their folders. The home's group is the teller's own and the
# link service's, so that the socket the one makes in the folder they share is
# the home's to open, and the one the home makes for the other is the other's.
# A volume that is new takes its folder's owner and mode from here.
FROM busybox:1.37-musl@sha256:ab3c17bffe320906cb217e1ef8d840a2c188a4a133b53216f6f10acb6360981d AS files
RUN set -eu; \
    mkdir -p /root-of/etc /root-of/run /root-of/srv /root-of/var/lib; \
    cd /root-of; \
    printf '%s\n' 'root:x:0:0::/:/none' 'cyfrd:x:10001:10001::/:/none' 'teller:x:10002:10001::/:/none' 'link:x:10003:10001::/:/none' >etc/passwd; \
    printf '%s\n' 'root:x:0:' 'cyfr-home:x:10001:' >etc/group; \
    printf '%s\n' 'hosts: files dns' >etc/nsswitch.conf; \
    install -d -m 0711 srv/cyfr; \
    install -d -m 0700 -o 10001 -g 10001 srv/cyfr/home; \
    install -d -m 0700 -o 10002 -g 10001 srv/cyfr/teller; \
    install -d -m 1770 -o 0 -g 10001 run/cyfr; \
    install -d -m 0750 -o 10001 -g 10001 run/cyfr-edge; \
    install -d -m 0750 -o 10001 -g 10001 run/cyfr-link; \
    install -d -m 0700 -o 10003 -g 10001 var/lib/cyfr-link

FROM scratch
LABEL org.opencontainers.image.source="https://github.com/cyfrworks/cyfr"
LABEL org.opencontainers.image.licenses="Apache-2.0"
COPY --from=files /root-of/ /
COPY LICENSE /usr/share/doc/cyfr/
# Where LICENSE says they are.
COPY LICENSES/ /usr/share/doc/cyfr/LICENSES/
COPY --from=programs /out/ /usr/local/bin/
COPY --from=link /out/ /usr/local/bin/
# Who vouches for the relays, which the link service alone asks: cyfrd and the
# teller have theirs in them.
COPY --from=link /etc/ssl/certs/ca-certificates.crt /etc/ssl/certs/ca-certificates.crt
COPY --from=prism /src/dist/ /usr/share/cyfr/prism/
# No home is given a tincture (seed/entries/local/t/).
COPY seed/entries/local/r/ /usr/share/cyfr/seed/entries/local/r/
COPY seed/entries/local/s/ /usr/share/cyfr/seed/entries/local/s/
COPY seed/aqua/ /usr/share/cyfr/seed/aqua/
ENV PATH=/usr/local/bin
USER 10001:10001
STOPSIGNAL SIGTERM
ENTRYPOINT ["/usr/local/bin/cyfrd"]
CMD ["serve", "--description", "/srv/cyfr/home/home.json"]

# syntax=docker/dockerfile:1.7-labs
# (parser directive above must be the first line; needed for COPY --parents)

# The release this image carries: cyfr, the ordinary one (the default), or
# cyfr_enterprise, the hosting application's. It chooses the stage the
# release is built in and the image's licence label, at the last stage;
# any other value names no stage and fails the build.
ARG CYFR_RELEASE=cyfr

# ---- The hosting application's source ----
# Empty: `.dockerignore` keeps apps/enterprise (FSL-1.1-Apache-2.0) out of
# the build context. The enterprise build passes `--build-context
# enterprise=apps/enterprise`, which takes this stage's place; without it
# the stage is empty and builder-cyfr_enterprise says the context is
# missing, where no stage would make it a pull of an image named
# enterprise.
FROM scratch AS enterprise

# ---- What both releases build on ----
FROM hexpm/elixir:1.20.5-erlang-29.1.3-debian-trixie-20261123@sha256:90396d7a201a288d2ccfc90c5f779f0487e2038bb36448b8994d3f4d64c13910 AS builder

RUN apt-get update && apt-get install -y \
    build-essential \
    curl \
    && rm -rf /var/lib/apt/lists/*

ENV MIX_ENV=prod
# Mix through 1.20 can wait forever on its own build lock the second time a
# fresh lock directory is taken, and every build step starts one fresh. One
# Mix process at a time builds here, so the lock is off.
ENV MIX_OS_CONCURRENCY_LOCK=0

WORKDIR /app

# Install hex + rebar (layer cache)
RUN mix local.hex --force && mix local.rebar --force

# Copy dependency manifests first for layer caching. The glob picks up every
# umbrella app's mix.exs (the set of apps varies by build). --parents
# preserves apps/<name>/.
# The pinned wasm-tools every reagent is validated with
# (`Prima.ReagentFeatures`), its archive checked against the pinned
# sha256 by the one installer (scripts/wasm-tools.sh).
COPY scripts/wasm-tools.sh scripts/wasm-tools.sh
COPY scripts/ci/retry.sh scripts/ci/retry.sh
RUN scripts/wasm-tools.sh install /opt/wasm-tools
# The pinned cosign a pull's signature is verified with
# (`Compendium.Cosign`, run from PATH), checked against the pinned sha256
# by its installer (scripts/cosign.sh).
COPY scripts/cosign.sh scripts/cosign.sh
RUN scripts/cosign.sh install /opt/cosign

COPY mix.exs mix.lock ./
COPY --parents apps/*/mix.exs ./

# The deps' precompiled NIFs are fetched into the cache their compiles
# read (elixir_make's) before the deps compile, which cannot download them
# itself (scripts/fetch-prebuilt-binaries.sh says why).
COPY scripts/fetch-prebuilt-binaries.sh scripts/fetch-prebuilt-binaries.sh
RUN mix deps.get --only prod && scripts/fetch-prebuilt-binaries.sh && mix deps.compile

# Copy all config files (extra release runtime configs are optional)
COPY config/ config/

# The tailwind CLI `mix assets.deploy` runs, laid down where `mix tailwind`
# looks, which cannot download it itself (scripts/fetch-prebuilt-binaries.sh
# says why).
RUN scripts/fetch-prebuilt-binaries.sh --tailwind

# Copy application source
COPY apps/ apps/

# Copy top-level guides (embedded at compile time by
# Compendium.Providers.Aqua) and the WIT definitions (embedded by Prima.WIT —
# the compile fails if the tree is missing, so an image can never ship an
# empty ABI)
COPY reagent-guide.md tincture-guide.md integration-guide.md ./
COPY wit/ wit/

# The licence notices, which cyfr_enterprise's assembly lays beside it
# (mix.exs `licence_notices/1`).
COPY LICENSE FAIR_SOURCE.md ./
COPY LICENSES/ LICENSES/

# ---- Each release: compile, build the assets, assemble ----
# The ordinary release, from the tree alone.
FROM builder AS builder-cyfr
RUN mix compile && mix assets.deploy && mix release cyfr

# The hosting application's release, with the hosting application from the
# enterprise context alone. Its bin/cyfr is a link to the release's own
# script, which resolves its link, so every `bin/cyfr` command reaches
# cyfr_enterprise.
FROM builder AS builder-cyfr_enterprise
COPY --from=enterprise / apps/enterprise/
RUN [ -f apps/enterprise/mix.exs ] || { echo "CYFR_RELEASE=cyfr_enterprise needs the hosting application: --build-context enterprise=apps/enterprise" >&2; exit 1; } \
    && mix compile && mix assets.deploy && mix release cyfr_enterprise \
    && ln -s cyfr_enterprise _build/prod/rel/cyfr_enterprise/bin/cyfr

# The release CYFR_RELEASE names. The ordinary build reaches no instruction
# that reads the enterprise stage, and must not: BuildKit keys a copy from
# an empty scratch stage and the same copy from a named context alike, so
# on a builder that built the enterprise image a copy from that stage in
# the ordinary build would take the enterprise build's cached layer, the
# hosting application's files with it.
FROM builder-${CYFR_RELEASE} AS release

# ---- The runtime ----
# Runtime libraries, locales and service user. Build toolchains are provided
# by Dockerfile.locus.
# ---- The link service, cyfr-link (apps/codex/cmd/cyfr-link): a static Go
# binary pinned to the Go release apps/codex/go.mod names, built with the
# build tags the pinned tailcat ships in its build-tags.txt, which leave out
# captive-portal detection, log upload, client metrics and the port mapper.
# Only the binary leaves this stage ----
FROM golang:1.27.5-alpine@sha256:373193bcdbf03ded14f4fce730caddd5fd877bebf719d7829c50a75589e45c8d AS link
WORKDIR /src
COPY apps/codex/go.mod apps/codex/go.sum ./
RUN go mod download
COPY apps/codex/cmd/cyfr-link/ cmd/cyfr-link/
COPY apps/codex/internal/link/ internal/link/
RUN tags="$(cat "$(go list -m -f '{{.Dir}}' github.com/tailscale/tailcat)/build-tags.txt")" \
    && CGO_ENABLED=0 go build -trimpath -ldflags="-s -w" -tags "$tags" -o /out/cyfr-link ./cmd/cyfr-link

FROM debian:trixie-slim@sha256:8aa5a7bf5a1955bddbe7d74fcdd0b91ab30e74362a8b73af672b0481b35b44a0 AS runner

# APT_REFRESH is the archive's key (scripts/apt-key.sh), which CI reads
# when its build starts: the layer is reused while the archive holds what
# it held, and built again on the archive's packages as soon as one moves,
# a published fix among them. The script, mounted for this layer alone,
# holds apt's lists to that key, so no layer is cached under a key its
# lists were not. A local build may leave it at 0, unchecked.
#
# libsctp1: the runtime's socket library opens libsctp.so.1 whenever it
# loads, in every node, `bin/cyfr rpc`'s among them, and prints a warning
# when the library is absent; no setting of the runtime stops it asking.
ARG APT_REFRESH=0
RUN --mount=type=bind,source=scripts/apt-key.sh,target=/tmp/apt-key.sh \
    bash /tmp/apt-key.sh --update "${APT_REFRESH}" && apt-get upgrade -y && apt-get install -y \
    libstdc++6 \
    openssl \
    libncurses6 \
    libsctp1 \
    ca-certificates \
    curl \
    locales \
    && rm -rf /var/lib/apt/lists/* \
    && sed -i '/en_US.UTF-8/s/^# //g' /etc/locale.gen \
    && locale-gen

# Non-root user for runtime (the entrypoint drops to it with setpriv)
RUN groupadd -r app && useradd -r -g app -d /app app

ENV LANG=en_US.UTF-8
ENV LANGUAGE=en_US:en
ENV LC_ALL=en_US.UTF-8

LABEL org.opencontainers.image.source="https://github.com/cyfrworks/cyfr"

ENV ELIXIR_ERL_OPTIONS="+fnu"

WORKDIR /app

ARG CYFR_RELEASE
COPY --from=release /app/_build/prod/rel/${CYFR_RELEASE} ./
COPY --from=builder /opt/wasm-tools/wasm-tools /usr/local/bin/wasm-tools
COPY --from=builder /opt/cosign/cosign /usr/local/bin/cosign
# The link service, which docker-compose.yml's link service runs from this
# image as app, the user cyfr runs as.
COPY --from=link /out/cyfr-link /usr/local/bin/cyfr-link

# License notices
COPY LICENSE FAIR_SOURCE.md /app/
COPY LICENSES/ /app/LICENSES/

# The seed tree (`:arca, :seed_path` via CYFR_SEED_PATH below), read in
# place — one root, two kinds of media:
#
# - seed/entries — the bundle every athanor is provisioned from. Baked
#   into the image, no first-boot copy, no bind mount: a bare image boot
#   can always mint athanors.
# - seed/aqua — the Aqua tree (the soul and its scrolls), the
#   operator-editable mount. Defaults are baked at /app/aqua-defaults and
#   docker-entrypoint.sh seeds /app/seed/aqua/ from them on first start.
#   This works whether or not the user has a host volume mount at
#   /app/seed/aqua: empty mount → entrypoint seeds it; pre-populated
#   mount → entrypoint skips.
COPY seed/entries/ /app/seed/entries/
COPY seed/aqua/ /app/aqua-defaults/
ENV CYFR_SEED_PATH=/app/seed

# Only what the runtime user writes: the release itself stays root-owned
# and read-only to `app` (RELEASE_TMP points the release's generated
# sys.config at /tmp); the entrypoint re-chowns bind-mounted data at start.
RUN mkdir -p /app/data \
    && chown app:app /app/data
# The tunnel listener's directory, which docker-compose.yml mounts a volume
# over in both the cyfr and the link service: a new volume takes this
# directory's owner and mode, so only app, the one user both run as,
# enters it and reaches the socket inside.
RUN mkdir -p /run/cyfr-link \
    && chown app:app /run/cyfr-link \
    && chmod 0700 /run/cyfr-link
# The link service's own folder, which docker-compose.yml mounts its
# link-state volume over: the file of the relay region it runs on, the
# volume taking this directory's owner and mode, app's alone.
RUN mkdir -p /var/lib/cyfr-link \
    && chown app:app /var/lib/cyfr-link \
    && chmod 0700 /var/lib/cyfr-link
ENV RELEASE_TMP=/tmp
# cosign's Sigstore trust root cache (TUF metadata, refreshed from
# Sigstore's repository), which every verification reads and writes. The
# entrypoint drops to `app` with HOME still /root, where cosign's default
# cache is unwritable, so the cache sits in the container's own scratch
# beside the release's temporary files: never in data/, which is the
# operator's, and rebuilt from the network after a container is recreated.
ENV TUF_ROOT=/tmp/sigstore

COPY docker-entrypoint.sh /app/docker-entrypoint.sh
RUN chmod +x /app/docker-entrypoint.sh

ARG CYFR_PORT=4000
ARG CYFR_HOST_API_PORT=4300
# The endpoint, and the host API the execution workers reach.
EXPOSE ${CYFR_PORT} ${CYFR_HOST_API_PORT}

# Readiness, not liveness: /api/health/ready on the loopback listener
# answers 503 until the machine is ready (the ordinary release's one CYFR
# open, the hosting release's index loaded) and every open CYFR's
# database, cache and registries are up. The probe asks the loopback
# listener at the address it binds (CYFR_BIND_ADDRESS: compose fixes
# cyfr's address on its default network, and a bare install binds
# 127.0.0.1, the default), an IPv6 one in brackets.
#
# start-period is as long as `cyfr update` waits for health (startHealth
# in apps/codex/cmd/update.go), since a first start after an update can
# rebuild the whole database before it answers. The first probe that
# passes makes the container healthy, and one that exits reads unhealthy
# between its restarts, both whatever the period: only a start that hangs
# is told later.
HEALTHCHECK --interval=10s --timeout=3s --start-period=900s --retries=3 \
    CMD addr="${CYFR_BIND_ADDRESS:-127.0.0.1}"; case "$addr" in *:*) addr="[$addr]";; esac; \
        curl -f "http://$addr:${CYFR_PORT:-4000}/api/health/ready" || exit 1

ENTRYPOINT ["/app/docker-entrypoint.sh"]
CMD ["/app/bin/cyfr", "start"]

# ---- The image, labelled by the licences of the code it carries ----
FROM runner AS final-cyfr
LABEL org.opencontainers.image.licenses="Apache-2.0"

FROM runner AS final-cyfr_enterprise
LABEL org.opencontainers.image.licenses="Apache-2.0 AND FSL-1.1-Apache-2.0"

FROM final-${CYFR_RELEASE}

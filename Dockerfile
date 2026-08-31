# Rust (Carbon) server image for Flux.
#
# A thin layer over pfeiffermax/rust-game-server: same game, same runds.sh
# contract, same app spec shape. What it changes is the modding framework -
# Carbon instead of Oxide - because Oxide cannot compile a plugin on a Flux node
# and Carbon does not have to try. See README.md.
#
# Two upstreams, pinned differently, because they version differently:
#
#   BASE    pfeiffermax/rust-game-server publishes an immutable `build-NNNNNNNN`
#           tag per Facepunch build, plus a `latest` that moves with them. We pin
#           the immutable one: a Flux app on a rolling tag has every customer's
#           container rebuilt onto a new game build without anyone deciding to.
#           .github/workflows/rebuild-on-new-release.yml bumps it.
#
#   CARBON  CarbonCommunity/Carbon publishes MOVING release tags -
#           `production_build` is republished in place. So there is no immutable
#           ref to pin; instead the version actually built is read from
#           Carbon.Linux.Release.info and recorded as a label, which is what lets
#           the workflow tell a new build from the one already published.
#
# Local build: docker build -t rust-carbon-server:local .
ARG RUST_BASE_TAG=build-24983602
ARG CARBON_TAG=production_build

# Fetched in its own stage so curl and tar never enter the runtime image.
FROM alpine:3.21 AS carbon
ARG CARBON_TAG
RUN apk add --no-cache curl tar
RUN set -eu; \
    base="https://github.com/CarbonCommunity/Carbon/releases/download/${CARBON_TAG}"; \
    curl -fsSL -o /tmp/Carbon.tar.gz "${base}/Carbon.Linux.Release.tar.gz"; \
    curl -fsSL -o /carbon.info      "${base}/Carbon.Linux.Release.info"; \
    mkdir -p /out; \
    tar -xzf /tmp/Carbon.tar.gz -C /out; \
    # The two things the runtime image needs. Failing here beats shipping an
    # image whose entrypoint discovers the tree is not what it expected.
    test -d /out/carbon; \
    test -f /out/libdoorstop.so

FROM pfeiffermax/rust-game-server:${RUST_BASE_TAG}
ARG RUST_BASE_TAG
ARG CARBON_TAG
ARG CARBON_VERSION=dev
ARG FLUX_IMAGE_VERSION=dev

USER root

# The ownership handover is event-driven: inotifywait chowns an upload on the
# create event, before Carbon's file watcher opens it. Without this the fallback
# is the periodic pass, which always loses that race by design - see
# flux_watch_owner. The base image is Debian, and this is the only package we add.
RUN apt-get update \
 && apt-get install -y --no-install-recommends inotify-tools \
 && rm -rf /var/lib/apt/lists/*

# Outside every mount on purpose: a Flux volume arrives empty and is mounted over
# /srv/rust/carbon, which would hide a runtime shipped at that path. The
# entrypoint seeds from here on first boot and refreshes the runtime on later
# ones.
COPY --from=carbon /out/carbon /opt/carbon-template
COPY --from=carbon /out/libdoorstop.so /srv/rust/libdoorstop.so
COPY --from=carbon /carbon.info /opt/carbon-template/carbon.info

COPY scripts/flux-lib.sh scripts/flux-entrypoint.sh /srv/rust/

RUN chmod 0755 /srv/rust/flux-lib.sh /srv/rust/flux-entrypoint.sh \
 && chown -R 10001:10001 /opt/carbon-template /srv/rust/libdoorstop.so

ENV FLUX_IMAGE_VERSION=${FLUX_IMAGE_VERSION} \
    FLUX_BASE_VERSION=${RUST_BASE_TAG} \
    FLUX_CARBON_VERSION=${CARBON_VERSION}

# How often uploaded plugins are handed back to the game user while the server
# runs. Carbon rewrites the .cs it loads and FluxOS writes uploads as root, so
# without this a plugin uploaded from the dashboard never loads. 0 disables the
# loop; the boot-time pass always happens.
ENV FLUX_OWNER_FIX_INTERVAL=5

# PID 1 stays root so it can do that; the game itself is dropped to 10001, which
# is the user the base image runs it as.
ENTRYPOINT ["/srv/rust/flux-entrypoint.sh"]

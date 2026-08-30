#!/bin/bash
# Shared helpers for the Flux additions to the Rust server image.
#
# Sourced by flux-entrypoint.sh (PID 1). Sourcing MUST have no side effect beyond
# defining functions and defaults: tests/test-flux.sh sources this file directly
# and drives the pure functions with table data.

# --- paths ------------------------------------------------------------------
# The image ships the Carbon runtime here, outside every mount, so an empty Flux
# volume cannot hide it. FLUX_CARBON_DIR is inside the volume, which is what the
# app spec mounts (`m:carbon:/srv/rust/carbon`) and what the dashboard's file
# browser shows the customer.
FLUX_CARBON_TEMPLATE="${FLUX_CARBON_TEMPLATE:-/opt/carbon-template}"
FLUX_CARBON_DIR="${FLUX_CARBON_DIR:-/srv/rust/carbon}"
FLUX_GAME_DIR="${FLUX_GAME_DIR:-/srv/rust}"
FLUX_GAME_BINARY="${FLUX_GAME_BINARY:-./RustDedicated}"

# The uid/gid the game runs as. The base image creates it; we only drop to it.
FLUX_GAME_UID="${FLUX_GAME_UID:-10001}"
FLUX_GAME_GID="${FLUX_GAME_GID:-10001}"

# How often the ownership of the customer-writable directories is reconciled
# while the server runs. 0 disables the loop (the boot-time pass still happens).
FLUX_OWNER_FIX_INTERVAL="${FLUX_OWNER_FIX_INTERVAL:-5}"

# Directories the customer writes into. Everything else under carbon/ is runtime
# and is replaced from the template on every boot.
FLUX_CARBON_USER_DIRS="${FLUX_CARBON_USER_DIRS:-plugins configs data lang}"

# Subdirectories of the template that ARE the runtime: refreshed on every boot so
# a Carbon upgrade in the image actually reaches a server whose volume already
# has an older copy.
FLUX_CARBON_RUNTIME_DIRS="${FLUX_CARBON_RUNTIME_DIRS:-managed tools native}"

# The file whose presence means "this volume already holds a Carbon runtime".
# tools/environment.sh is the one the entrypoint has to source to start the game,
# so if it is missing the tree is unusable however much else is there.
FLUX_CARBON_MARKER="${FLUX_CARBON_MARKER:-tools/environment.sh}"

flux_log() { echo "[flux] $*"; }

# --- carbon runtime ---------------------------------------------------------

# True when the volume has no usable Carbon runtime and must be seeded from the
# template. A Flux volume arrives empty and is mounted OVER carbon/, so the copy
# baked into the image is invisible at that path - the same way an empty mount
# hides oxide/ on the Oxide image.
flux_carbon_needs_seed() {
  local dir="${1:-$FLUX_CARBON_DIR}"
  [ ! -f "${dir}/${FLUX_CARBON_MARKER}" ]
}

# First boot: the whole template, plugins and configs included, so a new server
# starts with whatever defaults Carbon ships.
flux_carbon_seed() {
  local template="${1:-$FLUX_CARBON_TEMPLATE}" dir="${2:-$FLUX_CARBON_DIR}"
  mkdir -p "$dir" || return 1
  cp -a "${template}/." "${dir}/"
}

# Every later boot: only the runtime. Plugins, configs, data and lang are the
# customer's and are never touched - overwriting them would silently undo a
# configuration change between one restart and the next.
flux_carbon_refresh_runtime() {
  local template="${1:-$FLUX_CARBON_TEMPLATE}" dir="${2:-$FLUX_CARBON_DIR}" sub
  for sub in $FLUX_CARBON_RUNTIME_DIRS; do
    [ -d "${template}/${sub}" ] || continue
    rm -rf "${dir:?}/${sub}" && cp -a "${template}/${sub}" "${dir}/" || return 1
  done
}

# The directories the customer uploads into must exist before Carbon looks for
# them, or a first-boot upload lands in a path nothing reads.
flux_carbon_ensure_user_dirs() {
  local dir="${1:-$FLUX_CARBON_DIR}" sub
  for sub in $FLUX_CARBON_USER_DIRS; do mkdir -p "${dir}/${sub}"; done
}

# --- ownership --------------------------------------------------------------

# Carbon REWRITES the .cs files it loads: superseded copies are moved into
# backups/. Oxide only ever read them, which is why this never came up before.
# Uploads arrive owned by root because FluxOS writes them as root, so a freshly
# uploaded plugin fails with "Access to the path ... is denied" and never loads
# until something hands it back to the game user.
#
# Silent on failure by design: an unwritable file is a plugin that will not load,
# not a reason to refuse to start the server.
flux_fix_owner() {
  local uid="$1" gid="$2" dir base sub
  shift 2
  for base in "$@"; do
    for sub in $FLUX_CARBON_USER_DIRS; do
      dir="${base}/${sub}"
      [ -d "$dir" ] || continue
      find "$dir" \( ! -uid "$uid" -o ! -gid "$gid" \) -exec chown "${uid}:${gid}" {} + 2>/dev/null || true
    done
  done
}

# --- upstream runds.sh contract ---------------------------------------------

# Upstream's runds.sh expands ${VARS} inside the server arguments, which is how
# the marketplace app passes ${RCON_PASSWORD} and friends. Anything that replaces
# runds.sh has to keep doing it, or every app spec built on that image breaks.
flux_expand_args() {
  local arg
  FLUX_EXPANDED_ARGS=()
  for arg in "$@"; do
    FLUX_EXPANDED_ARGS+=("$(printf '%s' "$arg" | envsubst)")
  done
}

# Also upstream's: an env file may be pointed at by CONFIG_FILE_PATH /
# SECRET_FILE_PATH. A path that is set but missing is a misconfiguration worth
# failing on - starting with silently missing secrets is worse than not starting.
flux_source_env_file() {
  local label="$1" path="$2"
  [ -n "$path" ] || return 0
  if [ ! -f "$path" ]; then
    flux_log "${label} is set, but ${path} does not exist"
    return 1
  fi
  set -a
  # shellcheck disable=SC1090
  . "$path"
  set +a
}

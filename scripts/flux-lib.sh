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
  local uid="$1" gid="$2" base dir
  shift 2
  for base in "$@"; do
    while IFS= read -r dir; do
      find "$dir" \( ! -uid "$uid" -o ! -gid "$gid" \) -exec chown "${uid}:${gid}" {} + 2>/dev/null || true
    done < <(flux_owner_dirs "$base")
  done
}

# The customer-writable directories that actually exist under a base, one per
# line. Both the periodic pass above and the watcher below work on exactly this
# set, so they can never drift apart.
flux_owner_dirs() {
  local base="${1:-$FLUX_CARBON_DIR}" sub
  for sub in $FLUX_CARBON_USER_DIRS; do
    [ -d "${base}/${sub}" ] && printf '%s\n' "${base}/${sub}"
  done
  return 0
}

# Whether the event-driven handover can run. When it cannot, the periodic pass
# is still there and a plugin still loads - a few seconds later, and after
# Carbon has logged its exception.
flux_owner_watch_available() { command -v inotifywait >/dev/null 2>&1; }

# Hands a new file to the game user on the create event itself, instead of up to
# FLUX_OWNER_FIX_INTERVAL seconds afterwards.
#
# The periodic pass alone cannot win: measured on a node, Carbon's own file
# watcher opens an upload ~280 ms after it lands, so every single upload logged
# "Access to the path ... is denied" with a stack trace and only loaded on
# Carbon's retry seconds later. Correct in the end, alarming to read, and it put
# a red exception in front of a customer at the exact moment they uploaded.
#
# chowning on `create` is deliberately early - root is usually still writing the
# file - and that is fine: the write continues regardless of who owns it, and
# what matters is that the file is never observable as root-owned.
#
# All four events are needed, because "arrives owned by root" has four shapes:
# written in place (`create`), staged and renamed (`moved_to`), finished after
# the create event we already handled (`close_write`), and - the one that is
# easy to miss - created correctly and then chowned to root afterwards
# (`attrib`), which emits no create event at all.
#
# Watching `attrib` is what makes the guard below load-bearing rather than an
# optimisation: our own chown emits `attrib` too, so acting on it unconditionally
# would feed the watcher its own events forever.
#
# A default ACL on the directory would be the race-free version of this, but the
# inherited entry is neutered by the mask as soon as anything chmods the file it
# just wrote, which is exactly what an uploader does.
flux_watch_owner() {
  local uid="$1" gid="$2" base="${3:-$FLUX_CARBON_DIR}" path
  local dirs=()
  flux_owner_watch_available || return 1
  while IFS= read -r path; do dirs+=("$path"); done < <(flux_owner_dirs "$base")
  [ "${#dirs[@]}" -gt 0 ] || return 1
  inotifywait --monitor --recursive --quiet \
      --event create --event moved_to --event close_write --event attrib \
      --format '%w%f' "${dirs[@]}" 2>/dev/null |
    while IFS= read -r path; do
      [ -e "$path" ] || continue
      [ "$(stat -c '%u:%g' "$path" 2>/dev/null)" = "${uid}:${gid}" ] && continue
      chown -R "${uid}:${gid}" "$path" 2>/dev/null || true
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

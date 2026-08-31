#!/bin/bash
# PID 1 for the Flux Rust (Carbon) image.
#
# Keeps upstream runds.sh's contract exactly - ${VAR} expansion in the server
# arguments, CONFIG_FILE_PATH / SECRET_FILE_PATH, `./RustDedicated -batchmode
# -nographics "$@"` - and adds the three things Carbon needs on a Flux node:
#
#   1. seeding the Carbon runtime into a volume that arrives empty,
#   2. handing uploaded plugins back to the game user as they land, because
#      Carbon writes the .cs files it loads and FluxOS writes uploads as root,
#   3. forwarding SIGTERM so `docker stop` reaches the game and it saves.
#
# It runs as root for (2) and drops to the game user for the server itself: a
# process that only needs to read the map and write saves has no business being
# root, and the base image runs it as 10001.
set -u

# shellcheck source=scripts/flux-lib.sh
. /srv/rust/flux-lib.sh

game_pid=""

# `docker stop` sends SIGTERM to PID 1. Bash does not forward it to a child on
# its own, so without this the game is killed by the 10 second timeout instead of
# shutting down - which on Rust means the last save is whatever was on disk.
# shellcheck disable=SC2329  # invoked from the traps below
forward_signal() {
  local sig="$1"
  [ -n "$game_pid" ] || exit 0
  flux_log "forwarding SIG${sig} to the server (pid ${game_pid})"
  kill -"$sig" "$game_pid" 2>/dev/null || true
}
trap 'forward_signal TERM' TERM
trap 'forward_signal INT' INT

# --- carbon runtime ---------------------------------------------------------
if [ ! -d "$FLUX_CARBON_TEMPLATE" ]; then
  flux_log "FATAL: no Carbon template at ${FLUX_CARBON_TEMPLATE} - the image is broken"
  exit 1
fi

if flux_carbon_needs_seed "$FLUX_CARBON_DIR"; then
  flux_log "seeding the Carbon runtime into an empty volume at ${FLUX_CARBON_DIR}"
  flux_carbon_seed "$FLUX_CARBON_TEMPLATE" "$FLUX_CARBON_DIR" || {
    flux_log "FATAL: could not seed the Carbon runtime"; exit 1; }
else
  flux_log "refreshing the Carbon runtime (${FLUX_CARBON_RUNTIME_DIRS// /, }); plugins and configs left alone"
  flux_carbon_refresh_runtime "$FLUX_CARBON_TEMPLATE" "$FLUX_CARBON_DIR" || {
    flux_log "FATAL: could not refresh the Carbon runtime"; exit 1; }
fi
flux_carbon_ensure_user_dirs "$FLUX_CARBON_DIR"

# --- ownership --------------------------------------------------------------
# Only root can hand a root-owned upload back to the game user, and only if we
# are root. When the image is run as the game user already there is nothing to
# fix and nothing to loop over.
if [ "$(id -u)" -eq 0 ]; then
  chown -R "${FLUX_GAME_UID}:${FLUX_GAME_GID}" "$FLUX_CARBON_DIR" 2>/dev/null || true
  flux_fix_owner "$FLUX_GAME_UID" "$FLUX_GAME_GID" "$FLUX_CARBON_DIR"

  # Uploads keep arriving while the server runs, so one pass at boot is not
  # enough: a plugin uploaded from the dashboard has to become loadable without
  # a restart, which is the whole point of the watcher Carbon runs.
  #
  # That watcher is also what makes the periodic pass insufficient on its own -
  # it opens the file ~280 ms after it lands and throws before any timer can
  # have run. The inotify handover below is what the customer's log depends on;
  # the loop underneath it is the safety net for anything the events miss.
  if flux_owner_watch_available; then
    flux_watch_owner "$FLUX_GAME_UID" "$FLUX_GAME_GID" "$FLUX_CARBON_DIR" &
    flux_log "handing uploads to the game user as they land (${FLUX_CARBON_USER_DIRS// /, })"
  else
    flux_log "inotifywait is missing: uploads wait for the ${FLUX_OWNER_FIX_INTERVAL}s reconcile"
  fi

  if [ "$FLUX_OWNER_FIX_INTERVAL" -gt 0 ]; then
    (
      while true; do
        sleep "$FLUX_OWNER_FIX_INTERVAL"
        flux_fix_owner "$FLUX_GAME_UID" "$FLUX_GAME_GID" "$FLUX_CARBON_DIR"
      done
    ) &
    flux_log "reconciling upload ownership every ${FLUX_OWNER_FIX_INTERVAL}s"
  fi
else
  flux_log "not root (uid $(id -u)): skipping ownership reconcile"
fi

# --- carbon environment -----------------------------------------------------
# environment.sh is Carbon's own: it sets the doorstop variables that inject
# Carbon into the game at startup. Sourcing it is what makes this a Carbon
# server rather than a vanilla one.
if [ ! -f "${FLUX_CARBON_DIR}/${FLUX_CARBON_MARKER}" ]; then
  flux_log "FATAL: ${FLUX_CARBON_DIR}/${FLUX_CARBON_MARKER} is missing after seeding"
  exit 1
fi
# shellcheck disable=SC1090,SC1091
. "${FLUX_CARBON_DIR}/${FLUX_CARBON_MARKER}"

# --- upstream runds.sh contract ---------------------------------------------
flux_source_env_file CONFIG_FILE_PATH "${CONFIG_FILE_PATH:-}" || exit 1
flux_source_env_file SECRET_FILE_PATH "${SECRET_FILE_PATH:-}" || exit 1

flux_expand_args "$@"
set -- "${FLUX_EXPANDED_ARGS[@]+"${FLUX_EXPANDED_ARGS[@]}"}"

cd "$FLUX_GAME_DIR" || exit 1

# --- the server -------------------------------------------------------------
# Started in the background, not exec'd, so the signal handlers above stay
# installed and the exit status is ours to report.
if [ "$(id -u)" -eq 0 ]; then
  setpriv --reuid="$FLUX_GAME_UID" --regid="$FLUX_GAME_GID" --clear-groups \
    "$FLUX_GAME_BINARY" -batchmode -nographics "$@" &
else
  "$FLUX_GAME_BINARY" -batchmode -nographics "$@" &
fi
game_pid=$!
flux_log "server started as uid ${FLUX_GAME_UID} (pid ${game_pid})"

# `wait` returns early when a trap fires, so ask again until the child is gone.
status=0
while true; do
  wait "$game_pid"
  status=$?
  kill -0 "$game_pid" 2>/dev/null || break
done
flux_log "server exited with status ${status}"
exit "$status"

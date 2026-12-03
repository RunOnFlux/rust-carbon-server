#!/bin/bash
# Integration test for PID 1: seeding, ownership, argument handling and shutdown,
# run against the real image with a stub standing in for RustDedicated. Needs docker.
#
#   docker build -t rust-carbon-server:local .
#   ./tests/test-entrypoint.sh rust-carbon-server:local
#
# The stub is mounted over the game binary, so everything else - the Carbon tree
# the image ships, the entrypoint, setpriv, the base image's user - is the real
# thing. What it proves is the behaviour we added; whether Carbon then loads a
# plugin is a question for a real server.
#
# The Carbon volume is a docker volume, not a host directory: its contents end up
# owned by the game user, which a test running as an ordinary host user could
# neither write to nor clean up.

set -uo pipefail

image="${1:-rust-carbon-server:local}"
tmp="$(mktemp -d)"
name="rust-carbon-entrypoint-test-$$"
vol="rust-carbon-test-vol-$$"
chmod 0755 "${tmp}"

cleanup() {
  docker rm -f "${name}" >/dev/null 2>&1
  docker volume rm "${vol}" >/dev/null 2>&1
  rm -rf "${tmp}"
}
trap cleanup EXIT

failures=0
check() {
  local label="$1" expected="$2" actual="$3"
  if [ "${expected}" = "${actual}" ]; then
    printf '  ok   %s\n' "${label}"
  else
    printf '  FAIL %s: expected [%s], got [%s]\n' "${label}" "${expected}" "${actual}"
    failures=$((failures + 1))
  fi
}

# Runs a command in the volume as root, so the test can plant and read files the
# game user owns without needing anything on the host.
in_vol() { docker run --rm -v "${vol}:/c" alpine:3.21 sh -c "$1"; }

# A server that records what it was given and shuts down politely, so the test can
# tell a forwarded SIGTERM from a container killed by the stop timeout.
#
# It re-executes itself without LD_PRELOAD first. Carbon's environment.sh preloads
# libdoorstop.so into the game and therefore into everything the game spawns, and
# under it a shell's redirection to a file silently produces an empty file -
# harmless for Unity, which is what doorstop is for, and fatal for a shell stub
# that reports by writing files. Unsetting the variable is not enough: the library
# is already mapped into this process, so it has to start again without it.
cat > "${tmp}/RustDedicated" <<'STUB'
#!/bin/bash
if [ -n "${LD_PRELOAD:-}" ]; then unset LD_PRELOAD; exec "$0" "$@"; fi
out=/srv/rust/carbon/data
echo "STUB-ARGS: $*" > "${out}/stub-args"
id -u > "${out}/stub-uid"
trap 'echo saved > "${out}/stub-term"; exit 0' TERM
echo "stub server up as uid $(id -u)"
# Written last: the test waits on this, so everything above is already on disk.
touch "${out}/stub-ready"
while true; do sleep 1; done
STUB
chmod 0755 "${tmp}/RustDedicated"

docker volume create "${vol}" >/dev/null

wait_ready() {
  for _ in $(seq 1 40); do
    docker exec "${name}" test -f /srv/rust/carbon/data/stub-ready 2>/dev/null && return 0
    grep -qx "${name}" <<< "$(docker ps --format '{{.Names}}')" || return 1
    sleep 1
  done
  return 1
}

start_container() {
  docker rm -f "${name}" >/dev/null 2>&1
  docker run -d --name "${name}" \
    -e FLUX_OWNER_FIX_INTERVAL="${fix_interval:-2}" \
    -v "${vol}:/srv/rust/carbon" \
    -v "${tmp}/RustDedicated:/srv/rust/RustDedicated:ro" \
    "${image}" "$@" >/dev/null 2>&1
}

read_file() { docker exec "${name}" cat "/srv/rust/carbon/data/$1" 2>/dev/null; }

echo "boot with an empty volume"
# shellcheck disable=SC2016  # the literal ${VAR} is the input under test
start_container +server.hostname '${TEST_HOSTNAME}' +server.port 28015 || {
  echo "  FAIL could not start the container"; exit 1; }
if ! wait_ready; then
  echo "  FAIL the server never started; container log:"
  docker logs "${name}" 2>&1 | tail -20
  exit 1
fi

check "the Carbon runtime was seeded into the empty volume" "yes" \
  "$(docker exec "${name}" test -f /srv/rust/carbon/tools/environment.sh && echo yes || echo no)"
check "the plugins directory exists" "yes" \
  "$(docker exec "${name}" test -d /srv/rust/carbon/plugins && echo yes || echo no)"
check "the game runs as the game user, not root" "10001" "$(read_file stub-uid)"
check "the game got -batchmode -nographics and our arguments" "yes" \
  "$(grep -q -- '-batchmode -nographics +server.hostname' <<< "$(read_file stub-args)" && echo yes || echo no)"
# TEST_HOSTNAME is not set, so envsubst expands it to nothing: the point is that
# the ${...} never reaches the game as a literal.
check "a \${VAR} argument was expanded, not passed through" "no" \
  "$(grep -q 'TEST_HOSTNAME' <<< "$(read_file stub-args)" && echo yes || echo no)"

# Plants a root-owned file the way FluxOS writes a dashboard upload, then polls
# ten times a second for the handover. The deadline is what is under test: Carbon
# opens an uploaded plugin about 280 ms after it lands, so anything slower than
# that is a customer reading an UnauthorizedAccessException in their server log.
upload_as_root() {
  docker exec -u 0 "${name}" sh -c \
    "echo '// plugin' > /srv/rust/carbon/plugins/$1 && chown 0:0 /srv/rust/carbon/plugins/$1"
}
handover_owner() {
  local file="$1" deadline="$2" owner=""
  for _ in $(seq 1 "${deadline}"); do
    owner="$(docker exec "${name}" stat -c '%u' "/srv/rust/carbon/plugins/${file}" 2>/dev/null)"
    [ "${owner}" = "10001" ] && break
    sleep 0.1
  done
  printf '%s' "${owner}"
}

echo "ownership of an upload that arrives as root"
upload_as_root Uploaded.cs
check "a root-owned upload is handed back to the game user" "10001" \
  "$(handover_owner Uploaded.cs 150)"

echo "the handover is the watcher, not the timer"
# FLUX_OWNER_FIX_INTERVAL=0 disables the periodic pass entirely, so a file that
# changes hands here can only have been changed by the inotify watcher - and it
# has one second to do it, two hundred times the window Carbon leaves.
fix_interval=0 start_container +server.port 28015
if wait_ready; then
  upload_as_root Watched.cs
  check "with the reconcile loop off, an upload is still handed over within a second" "10001" \
    "$(handover_owner Watched.cs 10)"
  check "the log says the handover is event-driven" "yes" \
    "$(grep -q 'as they land' <<< "$(docker logs "${name}" 2>&1)" && echo yes || echo no)"
else
  echo "  FAIL the server never started with the reconcile loop disabled"
  failures=$((failures + 1))
fi
unset fix_interval

echo "shutdown"
docker stop -t 20 "${name}" >/dev/null 2>&1
check "SIGTERM reached the server instead of the stop timeout killing it" "saved" \
  "$(in_vol 'cat /c/data/stub-term 2>/dev/null')"
check "the container exited cleanly" "0" \
  "$(docker inspect "${name}" --format '{{.State.ExitCode}}' 2>/dev/null)"

echo "second boot with a populated volume"
in_vol 'echo customer > /c/plugins/Mine.cs; echo stale > /c/managed/Stale.dll; rm -f /c/data/stub-ready'
start_container +server.port 28015
wait_ready || { echo "  FAIL the server never started on the second boot"; docker logs "${name}" 2>&1 | tail -20; }
check "the customer's plugin survived the restart" "customer" \
  "$(docker exec "${name}" cat /srv/rust/carbon/plugins/Mine.cs 2>/dev/null)"
check "a stale runtime file was cleared by the refresh" "no" \
  "$(docker exec "${name}" test -f /srv/rust/carbon/managed/Stale.dll && echo yes || echo no)"
check "the runtime is still usable after the refresh" "yes" \
  "$(docker exec "${name}" test -f /srv/rust/carbon/tools/environment.sh && echo yes || echo no)"

if [ "${failures}" -eq 0 ]; then
  echo "all tests passed"
else
  echo "${failures} test(s) failed"
  exit 1
fi

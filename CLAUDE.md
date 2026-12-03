# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## What this is

A **Docker packaging repo** — not an application. It wraps
`pfeiffermax/rust-game-server` and swaps Oxide for Carbon, because Oxide's
out-of-process plugin compiler never starts on a Flux node (README, "Why it
exists"). Two shell scripts, a Dockerfile, two test suites.

The rule that shapes everything here: **nothing in the plugin path may spawn a
process.** That is the whole reason Carbon is here. A change that reintroduces a
subprocess into compiling or loading a plugin puts the image back where Oxide is.

## Commands

```bash
./tests/test-flux.sh                                 # pure logic, no docker, no server
docker build -t rust-carbon-server:local .
./tests/test-entrypoint.sh rust-carbon-server:local  # PID 1 + seeding + ownership + stop
docker run --rm -v "$PWD:/mnt" -w /mnt koalaman/shellcheck:v0.11.0 -x scripts/*.sh tests/*.sh
```

CI (`.github/workflows/rebuild-on-new-release.yml`) runs shellcheck and the unit
tests on every push and PR, and rebuilds daily when either upstream moves. Needs
`DOCKERHUB_USERNAME` / `DOCKERHUB_TOKEN`.

## The files

- `scripts/flux-entrypoint.sh` — PID 1. Seeds or refreshes the Carbon runtime,
  hands uploads to the game user on the inotify event and reconciles ownership
  periodically underneath it, sources Carbon's `environment.sh`, keeps upstream
  `runds.sh`'s contract (`${VAR}` expansion, `CONFIG_FILE_PATH`,
  `SECRET_FILE_PATH`), then runs the game as uid 10001 under `setpriv` and
  forwards signals to it.
- `scripts/flux-lib.sh` — shared helpers. **Sourcing it must stay side-effect
  free**: the tests source it directly.

## Things that will bite you

- **An empty Flux volume hides whatever the image ships at that path.** That is
  why the Carbon tree lives at `/opt/carbon-template`, outside every mount, and is
  copied in at boot. Moving it back under `/srv/rust/carbon` makes the image work
  perfectly in local docker and produce a vanilla server on Flux.
- **Never refresh a directory the customer writes to.** `plugins`, `configs`,
  `data` and `lang` are theirs. `flux_carbon_refresh_runtime` deletes and replaces
  what it touches, so adding one of those to `FLUX_CARBON_RUNTIME_DIRS` silently
  wipes a customer's configuration on the next restart.
- **The ownership handover is not optional, and a timer cannot do it.** Carbon
  writes the `.cs` files it loads; FluxOS writes uploads as root. Without the
  handover, an uploaded plugin loads on no server. It needs PID 1 to be root,
  which is why only the game is dropped to 10001. It also has to be event-driven:
  Carbon opens an upload ~280 ms after it lands, so the 5 s reconcile always lost
  and every upload printed an `UnauthorizedAccessException` before the plugin
  loaded on Carbon's retry. Measured, not assumed — with `inotifywait` the
  handover is ~5 ms.
- **`flux_watch_owner` watches `attrib`, so its guard is load-bearing.** A file
  can arrive correct and be chowned to root *afterwards*, which emits no `create`
  event — that shape is why `attrib` is in the list. But our own `chown` emits
  `attrib` too, so the "already owned by the game user, skip" check is what stops
  the watcher feeding on its own events forever. Do not remove it as redundant.
- **Verify a change to any of this on a real server, not the stub.** The
  entrypoint tests pass on ownership alone; only a running Carbon shows whether
  the exception is actually gone from the log, which is the thing the customer
  sees.
- **`flux_expand_args` is upstream's contract, not a nicety.** Every marketplace
  app spec built on this base passes `${RCON_PASSWORD}` and friends as literal
  arguments and expects `envsubst` to have run. Dropping it breaks every existing
  spec.
- **Do not `exec` the game.** The signal handlers and the exit status are PID 1's
  to control; `exec` gives both away and takes the SIGTERM forwarding with them.
- **Everything the game spawns inherits `LD_PRELOAD=libdoorstop.so`.** That is
  Carbon injecting itself, and it is sourced from `carbon/tools/environment.sh`
  right before the server starts. Under it, a shell's redirection to a file
  silently produces an EMPTY file - fine for Unity, which is what doorstop is
  for, and a trap for anything shell-shaped in the game's process tree. A test
  stub has to `unset LD_PRELOAD` and then `exec` itself: unsetting alone is too
  late, the library is already mapped.
- **The base tag must stay immutable.** `:latest` moves with every Facepunch
  build, and a Flux app on a rolling tag has every customer's container rebuilt
  onto a new game build without anyone deciding to.

## Open items

- **Carbon's auto-updater is the one part that still tries to spawn a process.**
  It fails in `OsEx.ExecuteProcess` on a node and, as observed, without
  consequences for anything else. It should be turned off explicitly rather than
  left to fail — the config key has not been confirmed, so nothing is written for
  it yet. Confirm it against a real server before adding it.
- **Port 28082.** The base image exposes `28082/tcp` (Rust+ companion) and our
  marketplace specs do not declare it, so every server logs `Rust+ companion
  server connectivity test failed`. Verified on a live server that this build
  actually listens on **28083**, so `+app.port` has to be pinned before the port
  is added to a spec.
- **A marketplace app and a dashboard that reads `carbon/plugins`.** The Rust
  site's plugin manager is pointed at `oxide/plugins`; a Carbon app needs it to
  follow the mount.

## Related

- `~/work/RUST-OXIDE-COMPILER-INVESTIGATION.md` — the full measurement trail
  behind "Why it exists", including everything that was eliminated.
- `~/work/palworld-server-flux` — the same shape of repo for Palworld, and where
  the pinned-base + daily-rebuild workflow comes from.

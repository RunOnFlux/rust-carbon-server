#!/bin/bash
# Unit tests for the pure parts of the Flux additions: seeding the Carbon runtime
# into an empty volume, refreshing it without touching what the customer owns,
# and the pieces of upstream's runds.sh contract we had to reimplement. No
# container and no Rust server needed.
#
#   ./tests/test-flux.sh

set -uo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
tmp="$(mktemp -d)"
trap 'rm -rf "${tmp}"' EXIT

# shellcheck source=scripts/flux-lib.sh
source "${repo_root}/scripts/flux-lib.sh"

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

# A stand-in for what the image ships at /opt/carbon-template: the runtime dirs
# plus the defaults Carbon ships for the customer-owned ones.
make_template() {
  local t="$1"
  rm -rf "${t}"
  mkdir -p "${t}/tools" "${t}/managed" "${t}/native" "${t}/plugins" "${t}/configs" "${t}/data" "${t}/lang"
  echo "export CARBON=1" > "${t}/tools/environment.sh"
  echo "v1" > "${t}/managed/Carbon.dll"
  echo "v1" > "${t}/native/libCarbonNative.so"
}

template="${tmp}/template"
make_template "${template}"

echo "flux_carbon_needs_seed"
vol="${tmp}/vol-empty"
mkdir -p "${vol}"
check "an empty volume needs seeding" "yes" \
  "$(flux_carbon_needs_seed "${vol}" && echo yes || echo no)"
mkdir -p "${vol}/tools"; echo x > "${vol}/tools/environment.sh"
check "a seeded volume does not" "no" \
  "$(flux_carbon_needs_seed "${vol}" && echo yes || echo no)"
# A tree with everything EXCEPT the file the entrypoint has to source is not a
# usable runtime, however much else is in it.
vol2="${tmp}/vol-partial"
mkdir -p "${vol2}/plugins" "${vol2}/managed"
check "a tree without environment.sh still needs seeding" "yes" \
  "$(flux_carbon_needs_seed "${vol2}" && echo yes || echo no)"

echo "flux_carbon_seed"
fresh="${tmp}/vol-fresh"
flux_carbon_seed "${template}" "${fresh}"
check "runtime copied" "export CARBON=1" "$(cat "${fresh}/tools/environment.sh")"
check "shipped plugins directory copied" "yes" "$([ -d "${fresh}/plugins" ] && echo yes || echo no)"
check "seeding a fresh volume leaves it not needing seeding" "no" \
  "$(flux_carbon_needs_seed "${fresh}" && echo yes || echo no)"

echo "flux_carbon_refresh_runtime"
# The customer's server: an older runtime, their own plugin, their own config.
used="${tmp}/vol-used"
flux_carbon_seed "${template}" "${used}"
echo "v0" > "${used}/managed/Carbon.dll"
echo "stale" > "${used}/managed/Leftover.dll"
echo "customer plugin" > "${used}/plugins/MyPlugin.cs"
echo "customer config" > "${used}/configs/MyPlugin.json"
echo "customer data" > "${used}/data/MyPlugin.json"
echo "customer lang" > "${used}/lang/en.json"
echo "v2" > "${template}/managed/Carbon.dll"
flux_carbon_refresh_runtime "${template}" "${used}"
check "runtime is replaced by the image's copy" "v2" "$(cat "${used}/managed/Carbon.dll")"
check "a file the new runtime dropped is gone" "no" \
  "$([ -f "${used}/managed/Leftover.dll" ] && echo yes || echo no)"
check "the customer's plugin survives" "customer plugin" "$(cat "${used}/plugins/MyPlugin.cs")"
check "the customer's config survives" "customer config" "$(cat "${used}/configs/MyPlugin.json")"
check "the customer's data survives" "customer data" "$(cat "${used}/data/MyPlugin.json")"
check "the customer's lang survives" "customer lang" "$(cat "${used}/lang/en.json")"
# A template with no native/ (Carbon has shipped without it) must not fail the boot.
rm -rf "${template}/native"
flux_carbon_refresh_runtime "${template}" "${used}"
check "a runtime dir absent from the template is skipped, not fatal" "0" "$?"

echo "flux_carbon_ensure_user_dirs"
bare="${tmp}/vol-bare"
mkdir -p "${bare}"
flux_carbon_ensure_user_dirs "${bare}"
for d in plugins configs data lang; do
  check "created ${d}" "yes" "$([ -d "${bare}/${d}" ] && echo yes || echo no)"
done

echo "flux_owner_dirs"
own="${tmp}/vol-own"
mkdir -p "${own}/plugins" "${own}/configs"   # data and lang deliberately absent
check "only the directories that exist are listed" "${own}/plugins ${own}/configs" \
  "$(flux_owner_dirs "${own}" | tr '\n' ' ' | sed 's/ $//')"
check "a base with none of them lists nothing, and is not an error" "" \
  "$(flux_owner_dirs "${tmp}/nope")"

echo "flux_owner_watch_available"
# The watcher degrades to the periodic pass rather than failing the boot, so what
# matters is that its absence is reported and nothing throws.
stub="${tmp}/stub-bin"
mkdir -p "${stub}"
watch_available_with_path() {
  PATH="$1" "${BASH}" -c "source '${repo_root}/scripts/flux-lib.sh'; flux_owner_watch_available; echo \$?"
}
check "a missing inotifywait is reported, not fatal" "1" "$(watch_available_with_path "${stub}")"
printf '#!/bin/sh\nexit 0\n' > "${stub}/inotifywait"
chmod 0755 "${stub}/inotifywait"
check "a present inotifywait is reported" "0" "$(watch_available_with_path "${stub}")"
# Nothing to watch has to return, not block: PID 1 backgrounds this call, and a
# watcher that hangs on an empty list would keep a process alive doing nothing.
check "watching a base with no user directories returns" "1" \
  "$(PATH="${stub}:${PATH}" "${BASH}" -c "source '${repo_root}/scripts/flux-lib.sh'; flux_watch_owner 10001 10001 '${tmp}/nope' >/dev/null 2>&1; echo \$?")"

echo "flux_expand_args"
export RCON_PASSWORD="s3cret" SERVER_HOSTNAME="Flux Rust"
# shellcheck disable=SC2016  # the literal ${VAR} is the input under test
flux_expand_args '+rcon.password' '${RCON_PASSWORD}' '+server.hostname' '${SERVER_HOSTNAME}'
check "a plain argument is untouched" "+rcon.password" "${FLUX_EXPANDED_ARGS[0]}"
check "a variable is expanded" "s3cret" "${FLUX_EXPANDED_ARGS[1]}"
check "an expansion with a space stays one argument" "Flux Rust" "${FLUX_EXPANDED_ARGS[3]}"
check "argument count is preserved" "4" "${#FLUX_EXPANDED_ARGS[@]}"
flux_expand_args
check "no arguments is not an error" "0" "${#FLUX_EXPANDED_ARGS[@]}"
# An unset variable expands to nothing rather than being left as literal ${...},
# which is what envsubst does and what upstream's runds.sh therefore does too.
unset RCON_PASSWORD
# shellcheck disable=SC2016  # the literal ${VAR} is the input under test
flux_expand_args '${RCON_PASSWORD}'
check "an unset variable expands to empty" "" "${FLUX_EXPANDED_ARGS[0]}"

echo "flux_source_env_file"
check "an unset path is not an error" "0" \
  "$(flux_source_env_file CONFIG_FILE_PATH "" >/dev/null 2>&1; echo $?)"
check "a path that is set but missing fails" "1" \
  "$(flux_source_env_file CONFIG_FILE_PATH "${tmp}/nope.env" >/dev/null 2>&1; echo $?)"
echo 'FROM_ENV_FILE=yes' > "${tmp}/ok.env"
flux_source_env_file CONFIG_FILE_PATH "${tmp}/ok.env" >/dev/null
check "an existing file is sourced and exported" "yes" "${FROM_ENV_FILE:-}"

if [ "${failures}" -eq 0 ]; then
  echo "all tests passed"
else
  echo "${failures} test(s) failed"
  exit 1
fi

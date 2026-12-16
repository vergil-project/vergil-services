#!/usr/bin/env bash
# tests/check-guest-paths.sh - no path the CLI creates inside the services VM collides with a
# stock Ubuntu 24.04 image (vergil-services#23; D1 found `mkdir: cannot create directory
# '/etc/services': Not a directory`, because /etc/services is the stock port-name file).
#
# The other checks run the CLI against a fake VM root, which is empty, so they cannot meet a
# file the real image holds. This check does: tests/data/ubuntu-24.04-stock-paths.txt lists
# what a stock image holds in the directories the CLI writes to, and every guest path the CLI
# creates, and each of its parents, is tested against it. A path fails when
#   - one of its parents is a stock non-directory (the D1 failure),
#   - it is itself a stock path (the base image owns it), or
#   - it is a directory where the image has a file, or a file where it has a directory.
# The CLI also edits some stock files in place (CHANGED below); each must exist in the image.
#
# The paths come from the CLI's own variables (lib/forgejo.sh, lib/runner.sh, lib/vm.sh) and
# from the template lima/services.yaml, and a scan of lib/, bin/ and the template fails when a
# guest path appears there that this check does not cover, so a new path cannot go untested.
# shellcheck disable=SC2016 # the scan patterns hold literal $ and braces
set -uo pipefail
# shellcheck source=/dev/null
source "$(dirname "$0")/lib/macos-stubs.sh"

t_init
t_setup_services

MANIFEST="${T_ROOT}/tests/data/ubuntu-24.04-stock-paths.txt"
TPL="${T_ROOT}/lima/services.yaml"
if [ ! -f "${MANIFEST}" ]; then
  echo "FAIL ${MANIFEST#"${T_ROOT}"/} does not exist"
  exit 1
fi

declare -A STOCK=()
while read -r type path; do
  case "${type}" in
    '' | '#'*) continue ;;
    d | f | l) STOCK["${path}"]="${type}" ;;
    *) t_fail "the stock-path manifest has a line this check cannot read: ${type} ${path}" ;;
  esac
done <"${MANIFEST}"

# guest_path_problem <d|f> <path>: print what is wrong with creating <path> on a stock image;
# print nothing when nothing is.
guest_path_problem() {
  local kind="$1" path="$2" parent="$2" type
  while [ "${parent}" != "/" ] && [ -n "${parent}" ]; do
    parent="${parent%/*}"
    [ -n "${parent}" ] || break
    type="${STOCK[${parent}]:-}"
    if [ -n "${type}" ] && [ "${type}" != "d" ]; then
      printf '%s: its parent %s is a stock image %s, not a directory\n' "${path}" "${parent}" "${type}"
      return 0
    fi
  done
  type="${STOCK[${path}]:-}"
  if [ -n "${type}" ]; then
    printf '%s: the stock image already owns it (a %s; the CLI creates a %s)\n' "${path}" "${type}" "${kind}"
  fi
}

# --- the guard itself: the old stack path must fail, and ordinary paths must not --------

t_expect_eq "$(guest_path_problem d /etc/services/forgejo | grep -c 'parent /etc/services is a stock image f')" "1" "the old stack directory, /etc/services/forgejo, is refused: its parent is the port-name file"
t_expect_eq "$(guest_path_problem d /etc/services | grep -c 'already owns it')" "1" "a directory named /etc/services is refused"
t_expect_eq "$(guest_path_problem f /etc/nftables.conf | grep -c 'already owns it')" "1" "creating a stock file, /etc/nftables.conf, is refused"
t_expect_eq "$(guest_path_problem d /etc/vergil-services/forgejo)" "" "a directory under a name no stock image holds passes"

# --- the paths the CLI creates, from the CLI's own variables -------------------------------

vars="$(bash -c "${T_LIBS}; source '${T_ROOT}/lib/forgejo.sh'; source '${T_ROOT}/lib/runner.sh'; \
  printf '%s\n' \"\${FORGEJO_STACK_DIR}\" \"\${DATA_ROOT}\" \"\${RUNNER_BIN}\" \"\${RUNNER_CONFIG_DIR}\" \"\${RUNNER_UNIT_FILE}\"" 2>&1)"
mapfile -t V <<<"${vars}"
if [ "${#V[@]}" -ne 5 ]; then
  t_fail "the CLI's guest path variables could not be read" "${vars}"
  t_summary
  exit 1
fi

# CREATED: <kind> <path> <where it comes from>. Each is made by the CLI, or by the template.
CREATED=(
  "d ${V[0]} lib/forgejo.sh FORGEJO_STACK_DIR"
  "d ${V[1]} lib/vm.sh DATA_ROOT"
  "f ${V[2]} lib/runner.sh RUNNER_BIN"
  "d ${V[3]} lib/runner.sh RUNNER_CONFIG_DIR"
  "f ${V[4]} lib/runner.sh RUNNER_UNIT_FILE"
  "f /etc/services.nft lima/services.yaml"
  "f /etc/systemd/system/services-firewall.service lima/services.yaml"
  "d /etc/systemd/system/containerd.service.d lima/services.yaml"
  "f /etc/systemd/system/containerd.service.d/10-services-firewall.conf lima/services.yaml"
  "d /var/lib/runner lima/services.yaml"
  "f /etc/hosts.services lima/services.yaml"
)
# CHANGED: stock files the template edits in place. They must be in the stock image.
CHANGED=(/etc/nftables.conf /etc/fstab /etc/hosts /etc/subuid /etc/subgid)

# REMOVED: files the template deletes after a package installs them. Nothing is created there.
REMOVED=(/etc/cni/net.d/87-podman-bridge.conflist)

covered=()
for path in "${REMOVED[@]}"; do
  if grep -qF -- "rm -f ${path}" "${TPL}"; then t_pass "${path} is removed by the template"; else t_fail "${path} is not removed by the template; the table here is stale"; fi
  covered+=("${path}")
done
for entry in "${CREATED[@]}"; do
  read -r kind path src _ <<<"${entry}"
  problem="$(guest_path_problem "${kind}" "${path}")"
  if [ -z "${problem}" ]; then t_pass "${path} (${src}) collides with nothing on a stock Ubuntu 24.04 image"; else t_fail "${path} (${src}) collides with the stock image" "${problem}"; fi
  case "${src}" in
    lima/services.yaml)
      if grep -qF -- "${path}" "${TPL}"; then t_pass "${path} is named in the template"; else t_fail "${path} is not named in the template; the table here is stale"; fi
      ;;
  esac
  covered+=("${path}")
done
# READ: runtime files of the stock image the CLI only reads (lib/migrate.sh: the upstream resolver for the
# migration's outbound window). systemd-resolved writes it at boot, so no package lists it; nothing is created.
READ=(/run/systemd/resolve/resolv.conf)
for path in "${READ[@]}"; do
  if grep -qF -- "${path}" "${T_ROOT}/lib/migrate.sh"; then t_pass "${path} is read by the CLI and created by nothing"; else t_fail "${path} is not read by lib/migrate.sh; the table here is stale"; fi
  covered+=("${path}")
done
for path in "${CHANGED[@]}"; do
  if [ "${STOCK[${path}]:-}" = "f" ]; then t_pass "${path}, which the template edits, is a stock file"; else t_fail "${path}, which the template edits, is not a stock file in the manifest"; fi
  covered+=("${path}")
done

# --- no guest path escapes the check -------------------------------------------------------

# Every absolute path under the guest's own roots in the CLI and the template must be one the
# check covers, an ancestor of one, or below one. lib/hosts.sh and lib/schedule.sh run only on
# the Mac, so they are not scanned.
uncovered=""
while IFS= read -r lit; do
  ok=0
  for c in "${covered[@]}"; do
    case "${c}/" in "${lit}/"*) ok=1 ;; esac
    case "${lit}/" in "${c}/"*) ok=1 ;; esac
  done
  [ "${ok}" = 1 ] || uncovered+="${lit} "
done < <(
  cd "${T_ROOT}" || exit 1
  scan=(bin/services lima/services.yaml)
  for f in lib/*.sh; do
    case "${f}" in lib/hosts.sh | lib/schedule.sh) ;; *) scan+=("${f}") ;; esac
  done
  grep -hoP '(?<![A-Za-z0-9._/~$}-])/(etc|srv|var|opt|home|run|usr/local)(?![A-Za-z0-9._-])(/[A-Za-z0-9._-]+)*' \
    "${scan[@]}" | sort -u
)
t_expect_eq "${uncovered}" "" "every guest path in bin/, lib/ and the template is covered by this check"

t_summary

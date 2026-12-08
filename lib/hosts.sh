#!/usr/bin/env bash
# lib/hosts.sh - the hosts and origin files, the Mac's own /etc/hosts line, and the check
# that the Mac's forge port is held by the services VM and nothing else.
# Sourced by bin/services after lib/config.sh.

FORGE_NAME="forge.home.arpa"

# hosts_line <address>: the one line that maps the forge's name. Written to services-hosts
# and into the services VM's own /etc/hosts (the template), so they never differ.
hosts_line() { printf '%s %s\n' "$1" "${FORGE_NAME}"; }

_vergil_dir() { printf '%s\n' "${HOME}/.config/vergil"; }

# _write_file <path> <mode> <content>: replace the file atomically, mode set.
_write_file() {
  local path="$1" mode="$2" content="$3" tmp
  mkdir -p "$(dirname "${path}")" || return 1
  tmp="$(mktemp "${path}.XXXXXX")" || { err "cannot create a file beside ${path}"; return 1; }
  if printf '%s\n' "${content}" >"${tmp}" && chmod "${mode}" "${tmp}" && mv "${tmp}" "${path}"; then
    return 0
  fi
  rm -f "${tmp}"
  err "cannot write ${path}"
  return 1
}

# hosts_write <address>: write ~/.config/vergil/services-hosts (mode 0644, one line,
# `<address> forge.home.arpa`) for vrg-vm to copy into an agent VM, and
# ~/.config/vergil/services-forge-origin (mode 0644, one line,
# `http://forge.home.arpa:<FORGE_PORT>/`), the forge's one origin.
hosts_write() {
  [ -n "${1:-}" ] || { err "hosts_write needs the services VM's address"; return 1; }
  _write_file "$(_vergil_dir)/services-hosts" 644 "$(hosts_line "$1")" || return 1
  _write_file "$(_vergil_dir)/services-forge-origin" 644 "http://${FORGE_NAME}:${FORGE_PORT}/" || return 1
}

# hosts_check: exit 1, naming what it found, unless the Mac's /etc/hosts maps
# forge.home.arpa to 127.0.0.1 and nothing else (the human's sessions reach the forge
# through the loopback forward, never across the shared VM network). SERVICES_ETC_HOSTS
# points the check at another file; the checks use it.
hosts_check() {
  local file="${SERVICES_ETC_HOSTS:-/etc/hosts}" found addr bad="" count=0
  [ -r "${file}" ] || { err "cannot read ${file}"; return 1; }
  found="$(awk -v name="${FORGE_NAME}" '
    { sub(/#.*/, "") }
    { for (i = 2; i <= NF; i++) if ($i == name) { print $1; break } }
  ' "${file}")" || { err "cannot parse ${file}"; return 1; }
  while IFS= read -r addr; do
    [ -n "${addr}" ] || continue
    count=$((count + 1))
    [ "${addr}" = "127.0.0.1" ] || bad="${bad} ${addr}"
  done <<<"${found}"
  if [ "${count}" -eq 0 ]; then
    err "${file} has no line for ${FORGE_NAME}; add '127.0.0.1 ${FORGE_NAME}' (it needs sudo)"
    return 1
  fi
  if [ -n "${bad}" ]; then
    err "${file} maps ${FORGE_NAME} to${bad}; it must map it to 127.0.0.1 and nothing else"
    return 1
  fi
  return 0
}

# _forward_listeners: print one `<pid> <command>` line per process listening on the forge
# port on the Mac. lsof exits 1 with no output when there is none.
_forward_listeners() {
  local out rc=0
  out="$(lsof -nP -F pc "-iTCP:${FORGE_PORT}" -sTCP:LISTEN)" || rc=$?
  if [ "${rc}" -ne 0 ] && { [ "${rc}" -ne 1 ] || [ -n "${out}" ]; }; then
    err "lsof failed (exit ${rc}) while looking for the listener on port ${FORGE_PORT}"
    return 1
  fi
  printf '%s\n' "${out}" | awk '
    /^p/ { pid = substr($0, 2) }
    /^c/ { if (!(pid in seen)) { seen[pid] = 1; print pid, substr($0, 2) } }
  '
}

# _ha_pid: the PID of the services VM's Lima host agent, read from `limactl list --json`
# (the instance's hostAgentPID). The reads in lib/ and bin/ are against Lima 2.3.1's keys:
# tests/check-lima-keys.sh holds that list and fails on a read of any other top-level key.
# Prints the PID and returns 0 only when the key is a positive integer naming a live
# process. Otherwise prints nothing on stdout, names the problem on stderr and returns 1.
_ha_pid() {
  local out pid rc=0
  out="$(limactl list --json)" || { err "limactl list failed"; return 1; }
  pid="$(printf '%s\n' "${out}" | json_select "${SERVICES_VM}" hostAgentPID)" || rc=$?
  case "${rc}" in
    0) ;;
    3) err "limactl lists no ${SERVICES_VM} instance; the ${SERVICES_VM} VM does not exist"; return 1 ;;
    *) err "cannot read the ${SERVICES_VM} instance's record from limactl list --json"; return 1 ;;
  esac
  [ -n "${pid}" ] || { err "limactl reports no hostAgentPID for the ${SERVICES_VM} instance"; return 1; }
  [[ "${pid}" =~ ^[1-9][0-9]*$ ]] || { err "limactl reports hostAgentPID '${pid}' for the ${SERVICES_VM} instance, not a positive integer"; return 1; }
  kill -0 "${pid}" 2>/dev/null || { err "hostAgentPID ${pid} of the ${SERVICES_VM} instance is not a live process; the ${SERVICES_VM} VM's host agent is not running"; return 1; }
  printf '%s\n' "${pid}"
}

# forward_check: exit 1, naming the process it found, unless exactly one process listens
# on the Mac's FORGE_PORT and it is the services VM's own Lima host agent. Only the
# services VM may hold that port: an agent VM's forwarded listener would receive the
# human's forge credentials.
forward_check() {
  local listeners count ha pid
  listeners="$(_forward_listeners)" || return 1
  if [ -z "${listeners}" ]; then
    err "no process listens on 127.0.0.1:${FORGE_PORT}; the ${SERVICES_VM} VM's forward is not up"
    return 1
  fi
  count="$(printf '%s\n' "${listeners}" | wc -l | tr -d ' ')"
  ha="$(_ha_pid)" || return 1
  if [ "${count}" -eq 1 ]; then
    read -r pid _ <<<"${listeners}"
    [ "${pid}" = "${ha}" ] && return 0
  fi
  err "another process holds the forge's port ${FORGE_PORT} on the Mac, not the ${SERVICES_VM} VM's host agent (PID ${ha}): $(printf '%s\n' "${listeners}" | awk '{ printf "%s%s (PID %s)", sep, $2, $1; sep = ", " }')"
  return 1
}

# forward_wait: wait up to FORWARD_WAIT_SECONDS (default 60) for Lima to open the forward
# once the stack listens, then run forward_check. Only an empty port is waited on; a
# process that already holds it is reported at once.
forward_wait() {
  local waited=0 limit="${FORWARD_WAIT_SECONDS:-60}" listeners
  while :; do
    listeners="$(_forward_listeners)" || return 1
    [ -n "${listeners}" ] && break
    [ "${waited}" -ge "${limit}" ] && break
    sleep 1
    waited=$((waited + 1))
  done
  forward_check
}

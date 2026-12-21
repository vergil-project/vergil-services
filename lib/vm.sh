#!/usr/bin/env bash
# lib/vm.sh - the services VM: its template, the host-wide lifecycle lock and the up,
# down, status and rebuild commands. Sourced by bin/services after lib/config.sh,
# lib/disk.sh and lib/hosts.sh.

SERVICES_ROOT="${SERVICES_ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
SNAPSHOT_MARKER=".vrg-services-snapshot"
DATA_ROOT="/srv/services"                      # the data disk's mountpoint inside the VM
APP_INI="${DATA_ROOT}/forgejo/conf/app.ini"
SHARED_IF="eth0"

# --- the lifecycle lock -----------------------------------------------------------

# A scheduled restore test that finds the lock held in this boot waits for it, so a long daily
# backup cannot cost the week's test. The daily backup can hold the lock for hours, so the wait
# is six hours by default; the weekly test must still run after it. Only these two environment
# variables change the bounds, and each is read as a whole number of seconds (0 included).
LOCK_WAIT_SECONDS_DEFAULT=21600    # six hours: how long a scheduled restore test waits for the lock
LOCK_POLL_SECONDS_DEFAULT=30       # how often that wait tries the lock again

_lock_dir() { printf '%s\n' "${SERVICES_CONFIG_DIR}/lifecycle.lock"; }

# _boot_sec: the Mac's boot time, in seconds, from `sysctl -n kern.boottime`.
_boot_sec() {
  local out sec
  out="$(sysctl -n kern.boottime)" || { err "sysctl -n kern.boottime failed"; return 1; }
  sec="$(printf '%s\n' "${out}" | sed -n 's/^{ sec = \([0-9][0-9]*\),.*/\1/p')"
  [ -n "${sec}" ] || { err "cannot read the boot time from: ${out}"; return 1; }
  printf '%s\n' "${sec}"
}

# _lock_field <field>: one field of the lock's holder record.
_lock_field() { sed -n "s/^$1=//p" "$(_lock_dir)/holder" 2>/dev/null | head -n 1; }

_lock_claim() {
  local dir boot
  dir="$(_lock_dir)"
  boot="$(_boot_sec)" || return 1
  mkdir -p "$(dirname "${dir}")" || return 1
  if ! mkdir "${dir}" 2>/dev/null; then return 2; fi
  printf 'command=%s\npid=%s\nboot=%s\n' "$1" "$$" "${boot}" >"${dir}/holder" || { rm -rf "${dir}"; return 1; }
  LIFECYCLE_LOCK_HELD=1
  trap 'lifecycle_unlock' EXIT
  trap 'exit 130' INT
  trap 'exit 143' TERM
}

# _unmarked_snapshots: the snapshot directories that hold an image but no marker, the
# ones a backup the restart interrupted leaves behind. A Finder file is never one: the glob `*/`
# does not match a dotfile, so the explicit skip is a belt-and-braces guarantee, as in
# _snapshots_newest_first.
_unmarked_snapshots() {
  local d name
  [ -d "${SERVICES_SNAPSHOT_DIR}" ] || return 0
  for d in "${SERVICES_SNAPSHOT_DIR}"/*/; do
    name="$(basename "${d%/}")"
    is_finder_file "${name}" && continue
    [ -d "${d}" ] || continue
    if [ -e "${d}datadisk" ] && [ ! -e "${d}${SNAPSHOT_MARKER}" ]; then
      printf '%s\n' "${d%/}"
    fi
  done
}

# _scheduled_skip <holder command> <holder PID>: a scheduled run that finds the lock held
# logs the skip to backup.log, where `status` shows the newest one, and exits 0.
_scheduled_skip() {
  _snapshot_dir_prepare || return 1
  _snapshot_log - "skipped: lifecycle lock held by $1 (PID $2)"
}

# _lock_wait <command> <holder command> <holder PID>: a scheduled restore test waits for the
# lock, held in this boot by the holder, polling every LOCK_POLL_SECONDS for up to
# LOCK_WAIT_SECONDS; the deadline comes from the clock, so a Mac that sleeps still ends the wait.
# It returns 0 when it takes the lock, 3 when the wait ends without it (the skip is logged, as
# _scheduled_skip logs it), and 1 when the holder is no longer running: a lock left behind is
# reported, never waited on. Nothing here starts the VM or anything else.
_lock_wait() {
  local command="$1" holder_cmd="$2" holder_pid="$3" wait_s poll_s deadline now rc cmd pid
  wait_s="${SERVICES_LOCK_WAIT_SECONDS:-${LOCK_WAIT_SECONDS_DEFAULT}}"
  poll_s="${SERVICES_LOCK_POLL_SECONDS:-${LOCK_POLL_SECONDS_DEFAULT}}"
  [[ "${wait_s}" =~ ^[0-9]+$ ]] || { err "SERVICES_LOCK_WAIT_SECONDS='${wait_s}' is not a whole number of seconds"; return 1; }
  [[ "${poll_s}" =~ ^[0-9]+$ ]] || { err "SERVICES_LOCK_POLL_SECONDS='${poll_s}' is not a whole number of seconds"; return 1; }
  _snapshot_dir_prepare || return 1
  _snapshot_log - "waiting for the lifecycle lock held by ${holder_cmd} (PID ${holder_pid}), up to ${wait_s} seconds" || return 1
  now="$(date +%s)" || { err "cannot read the time"; return 1; }
  deadline=$((now + wait_s))
  while :; do
    if [ -n "${holder_pid}" ] && ! kill -0 "${holder_pid}" 2>/dev/null; then
      err "the lifecycle lock is held by ${holder_cmd} (PID ${holder_pid}), which is no longer running, from this boot; check what it left half done, then remove $(_lock_dir) by hand"
      return 1
    fi
    now="$(date +%s)" || { err "cannot read the time"; return 1; }
    if [ "${now}" -ge "${deadline}" ]; then
      _snapshot_log - "waited ${wait_s} seconds without getting the lifecycle lock held by ${holder_cmd} (PID ${holder_pid})" || return 1
      _scheduled_skip "${holder_cmd}" "${holder_pid}" || return 1
      return 3
    fi
    sleep "${poll_s}"
    rc=0
    _lock_claim "${command}" || rc=$?
    case "${rc}" in
      0)
        _snapshot_log - "took the lifecycle lock after waiting for ${holder_cmd} (PID ${holder_pid})" || return 1
        return 0
        ;;
      2) ;;
      *) return 1 ;;
    esac
    # The holder may release the lock between the failed claim and this read: an empty PID is a
    # transient, and the loop keeps waiting on the last holder it saw.
    cmd="$(_lock_field command)"; pid="$(_lock_field pid)"
    if [ -n "${pid}" ]; then holder_cmd="${cmd}"; holder_pid="${pid}"; fi
  done
}

# lifecycle_lock <command> [<scheduled 0|1>]: take the host-wide lock for the whole run of
# <command>: an atomic mkdir of ~/.config/vergil-services/lifecycle.lock holding the holder's
# command, PID and the Mac's boot time, released on every exit path. Refuses at once, naming
# the holder, when it is held; a scheduled backup (1) instead logs the skip and returns 3, which
# the dispatcher turns into exit 0. A scheduled restore test waits for the lock first (_lock_wait). A lock recorded in an earlier boot cannot have a live
# holder: it is taken over, logged to <SERVICES_SNAPSHOT_DIR>/backup.log and printed, naming
# any snapshot directory a restart interrupted. A lock from this boot whose PID is gone is
# reported, never taken over. Only bin/services's dispatcher calls it, once.
lifecycle_lock() {
  local command="$1" scheduled="${2:-0}" dir rc=0 wait_rc holder_cmd holder_pid holder_boot boot stale msg stamp d unmarked
  dir="$(_lock_dir)"
  _lock_claim "${command}" || rc=$?
  case "${rc}" in 0) return 0 ;; 2) ;; *) return 1 ;; esac

  holder_cmd="$(_lock_field command)"
  holder_pid="$(_lock_field pid)"
  holder_boot="$(_lock_field boot)"
  if [ -z "${holder_cmd}" ] || [ -z "${holder_pid}" ] || [ -z "${holder_boot}" ]; then
    err "the lifecycle lock ${dir} exists but has no readable holder record; remove it by hand once no bin/services command is running"
    return 1
  fi
  boot="$(_boot_sec)" || return 1
  if [ "${holder_boot}" = "${boot}" ]; then
    if [ "${scheduled}" = "1" ]; then
      if [ "${command}" = "restore-test" ]; then
        # The weekly test waits for the lock; _lock_wait returns 0 only once it holds the lock.
        wait_rc=0
        _lock_wait "${command}" "${holder_cmd}" "${holder_pid}" || wait_rc=$?
        return "${wait_rc}"
      fi
      _scheduled_skip "${holder_cmd}" "${holder_pid}" || return 1
      return 3
    fi
    if kill -0 "${holder_pid}" 2>/dev/null; then
      err "the lifecycle lock is held by ${holder_cmd} (PID ${holder_pid}); wait for it to finish"
    else
      err "the lifecycle lock is held by ${holder_cmd} (PID ${holder_pid}), which is no longer running, from this boot; check what it left half done, then remove ${dir} by hand"
    fi
    return 1
  fi

  # A lock from an earlier boot: its holder died with the restart. Move it aside first
  # (an atomic rename, so two commands cannot both take it over), then claim a fresh one.
  stale="${dir}.stale.$$"
  mv "${dir}" "${stale}" 2>/dev/null || { err "another command took over the stale lifecycle lock first; run this command again"; return 1; }
  rm -rf "${stale}"
  msg="took over a lifecycle lock left by ${holder_cmd} (PID ${holder_pid}) from an earlier boot"
  stamp="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  echo "services: ${msg}" >&2
  unmarked="$(_unmarked_snapshots)"
  if [ -n "${unmarked}" ]; then
    while IFS= read -r d; do
      echo "services: ${d} holds an image but no marker (a backup the restart interrupted); remove it by hand" >&2
    done <<<"${unmarked}"
  fi
  if [ -d "${SERVICES_SNAPSHOT_DIR}" ]; then
    {
      echo "${stamp} ${msg}"
      if [ -n "${unmarked}" ]; then
        while IFS= read -r d; do echo "${stamp} unmarked snapshot directory ${d}"; done <<<"${unmarked}"
      fi
    } >>"${SERVICES_SNAPSHOT_DIR}/backup.log" || { err "cannot append to ${SERVICES_SNAPSHOT_DIR}/backup.log"; return 1; }
  else
    echo "services: ${SERVICES_SNAPSHOT_DIR} does not exist, so the takeover is not logged to backup.log" >&2
  fi
  _lock_claim "${command}" || { err "cannot take the lifecycle lock after the takeover"; return 1; }
}

# lifecycle_unlock: release the lock this process holds.
lifecycle_unlock() {
  if [ "${LIFECYCLE_LOCK_HELD:-0}" = "1" ]; then
    LIFECYCLE_LOCK_HELD=0
    rm -rf "$(_lock_dir)"
    trap - EXIT INT TERM
  fi
}

# lock_report: print the lock's state for `status`; exit 1 when it is held by a process
# that is gone.
lock_report() {
  local dir cmd pid boot now
  dir="$(_lock_dir)"
  if [ ! -d "${dir}" ]; then echo "lifecycle lock: not held"; return 0; fi
  cmd="$(_lock_field command)"; pid="$(_lock_field pid)"; boot="$(_lock_field boot)"
  now="$(_boot_sec)" || return 1
  if [ "${boot}" != "${now}" ]; then
    echo "lifecycle lock: left by ${cmd} (PID ${pid}) from an earlier boot; the next command takes it over"
  elif kill -0 "${pid}" 2>/dev/null; then
    echo "lifecycle lock: held by ${cmd} (PID ${pid})"
  else
    echo "lifecycle lock: held by ${cmd} (PID ${pid}), which is no longer running (this boot); remove ${dir} by hand after checking what it left half done"
    return 1
  fi
}

# --- the instance -----------------------------------------------------------------

# vm_status [<instance name>]: print the instance's state (Running, Stopped, ...), or nothing
# when it does not exist. The name defaults to the services VM.
vm_status() {
  local name="${1:-${SERVICES_VM}}" out rc=0 status
  out="$(limactl list --json)" || { err "limactl list failed"; return 1; }
  status="$(printf '%s\n' "${out}" | json_select "${name}" status)" || rc=$?
  case "${rc}" in 0) printf '%s\n' "${status}" ;; 3) ;; *) err "cannot read the ${name} instance's state"; return 1 ;; esac
}

# vm_address: the services VM's address on the shared network, read inside the VM.
vm_address() {
  local out py
  py="$(services_python)" || return 1
  out="$(limactl shell "${SERVICES_VM}" -- ip -j -4 addr show dev "${SHARED_IF}")" \
    || { err "cannot read the ${SHARED_IF} address inside the ${SERVICES_VM} VM"; return 1; }
  printf '%s\n' "${out}" | "${py}" -I -c '
import json, sys
try:
    data = json.load(sys.stdin)
    print(data[0]["addr_info"][0]["local"])
except (ValueError, KeyError, IndexError) as exc:
    print(f"services: cannot read the VM address from ip -j output: {exc!r}", file=sys.stderr)
    sys.exit(1)
'
}

# _render_template <disk> <throwaway 0|1>: print lima/services.yaml with its placeholders
# filled from the configuration and <disk>. The live VM keeps every block; a throwaway VM
# (the restore test, lib/restore_test.sh) drops the blocks the template marks for it:
# shared-network (the networks stanza) and forge-forward (the Forgejo rule), so it has no
# shared network and forwards nothing to the Mac. @@LIMA_SSH_SRC@@ is the source of Lima's SSH
# accept: the live VM keeps $LIMA_GW (user-v2's gateway, defined in the template), and the
# throwaway VM, on the user-mode network, takes LIMA_SSH_SRC_USERMODE. Every value was validated by
# config_load or the caller's disk name, so none holds a character sed treats specially.
_render_template() {
  local disk="$1" throwaway="$2" template="${SERVICES_ROOT}/lima/services.yaml" ssh_src
  if [ "${throwaway}" = "1" ]; then ssh_src="${LIMA_SSH_SRC_USERMODE}"; else ssh_src="\$LIMA_GW"; fi
  local -a omit=(-e '/^[[:space:]]*# @@BEGIN [a-z-]*@@$/d' -e '/^[[:space:]]*# @@END [a-z-]*@@$/d')
  [ -f "${template}" ] || { err "${template} does not exist"; return 1; }
  if [ "${throwaway}" = "1" ]; then
    omit=(
      -e '/^[[:space:]]*# @@BEGIN shared-network@@$/,/^[[:space:]]*# @@END shared-network@@$/d'
      -e '/^[[:space:]]*# @@BEGIN forge-forward@@$/,/^[[:space:]]*# @@END forge-forward@@$/d'
    )
  fi
  sed \
    "${omit[@]}" \
    -e "s/\"@@FORGE_PORT@@\"/${FORGE_PORT}/g" \
    -e "s/@@FORGE_PORT@@/${FORGE_PORT}/g" \
    -e "s/@@SERVICES_ADDRESS@@/${SERVICES_ADDRESS}/g" \
    -e "s/@@HOSTS_LINE@@/$(hosts_line "${SERVICES_ADDRESS}")/g" \
    -e "s/@@ACTIVE_DISK@@/${disk}/g" \
    -e "s|@@FORGE_INTERNAL_NET@@|${FORGE_INTERNAL_NET}|g" \
    -e "s|@@SERVICES_NETS@@|${SERVICES_NETS}|g" \
    -e "s|@@LIMA_SSH_SRC@@|${ssh_src}|g" \
    "${template}"
}

# vm_render_template: the live services VM's template, with the active disk attached.
vm_render_template() {
  local disk
  disk="$(active_disk)" || return 1
  _render_template "${disk}" 0
}

# vm_render_restore_test_template <disk>: the throwaway VM's template for the restore test,
# with <disk> (the throwaway disk) attached in place of the active one. Same rendering as
# vm_render_template: only the marked blocks differ.
vm_render_restore_test_template() {
  [ "$#" -eq 1 ] && [ -n "$1" ] || { err "vm_render_restore_test_template needs the throwaway disk's name"; return 1; }
  _render_template "$1" 1
}

# vm_recreate: delete the services instance (when it exists) and create it again from the
# rendered template with the active disk attached, never starting it. Exits 1, changing
# nothing, unless the instance is stopped or absent. It never changes a disk's contents.
vm_recreate() {
  local status disk tmp rc
  status="$(vm_status)" || return 1
  case "${status}" in
    "" | Stopped) ;;
    *) err "the ${SERVICES_VM} instance is ${status}; stop it with bin/services down first"; return 1 ;;
  esac
  disk="$(active_disk)" || return 1
  disk_exists "${disk}"; rc=$?
  case "${rc}" in 0) ;; 1) err "the data disk ${disk} does not exist; run bin/services bootstrap"; return 1 ;; *) return 1 ;; esac
  tmp="$(mktemp "${TMPDIR:-/tmp}/services-vm.XXXXXX")" || { err "cannot create a temporary template"; return 1; }
  if ! vm_render_template >"${tmp}"; then rm -f "${tmp}"; return 1; fi
  rc=0
  if [ -n "${status}" ]; then
    limactl delete "${SERVICES_VM}" || { err "limactl delete ${SERVICES_VM} failed"; rc=1; }
  fi
  if [ "${rc}" -eq 0 ]; then
    limactl create --tty=false --name "${SERVICES_VM}" "${tmp}" || { err "limactl create ${SERVICES_VM} failed"; rc=1; }
  fi
  rm -f "${tmp}"
  return "${rc}"
}

# --- the stack hooks --------------------------------------------------------------
# lib/forgejo.sh defines forgejo_stack_up and forgejo_stack_down. Where it is not sourced
# the commands say so rather than pretend.

# stack_up: start the services whose data exists. Exit 0 and prints nothing more than a
# notice when no stack is defined yet.
stack_up() {
  if declare -F forgejo_stack_up >/dev/null; then forgejo_stack_up
  else echo "no service stack is defined in this build; only the VM is up"; return 3; fi
}

# stack_down: the runner stops first, so no job is running when the stack it reports to stops.
stack_down() {
  if declare -F runner_down >/dev/null; then runner_down || return 1; fi
  if declare -F forgejo_stack_down >/dev/null; then forgejo_stack_down; fi
}

# _data_ready: exit 0 when the data disk holds forgejo/conf/app.ini, 1 when it does not.
_data_ready() {
  local rc=0
  limactl shell "${SERVICES_VM}" -- sudo test -f "${APP_INI}" || rc=$?
  case "${rc}" in 0 | 1) return "${rc}" ;; *) err "cannot look for ${APP_INI} inside the ${SERVICES_VM} VM (exit ${rc})"; return 2 ;; esac
}

# --- the commands -----------------------------------------------------------------

# cmd_up: the checks, then the VM, then the stack once its data exists.
cmd_up() {
  local disk status address rc
  # A migration window left open is closed on purpose, never forgotten across a restart (lib/migrate.sh).
  if declare -F _egress_log_open_check >/dev/null && ! _egress_log_open_check; then return 1; fi
  disk="$(active_disk)" || return 1
  disk_exists "${disk}"; rc=$?
  case "${rc}" in 0) ;; 1) err "the data disk ${disk} does not exist; run bin/services bootstrap next"; return 1 ;; *) return 1 ;; esac
  disk_check "${disk}" || return 1
  status="$(vm_status)" || return 1
  if [ -n "${status}" ]; then
    attached_check || return 1
  else
    vm_recreate || return 1
    status="Stopped"
  fi
  if [ "${status}" != "Running" ]; then
    limactl start --tty=false "${SERVICES_VM}" || { err "limactl start ${SERVICES_VM} failed"; return 1; }
  fi
  address="$(vm_address)" || return 1
  if [ "${address}" != "${SERVICES_ADDRESS}" ]; then
    err "the ${SERVICES_VM} VM's address on the shared network is ${address}, but SERVICES_ADDRESS is ${SERVICES_ADDRESS}; the forge's address must be stable, so nothing was written"
    return 1
  fi
  hosts_write "${address}" || return 1
  hosts_check || return 1
  _data_ready; rc=$?
  case "${rc}" in
    0) ;;
    1) echo "the data disk holds no ${APP_INI} yet: the VM is up and no stack is started; run bin/services bootstrap next"; return 0 ;;
    *) return 1 ;;
  esac
  stack_up; rc=$?
  case "${rc}" in
    0) ;;
    3) return 0 ;;
    *) err "the stack did not start"; return 1 ;;
  esac
  if ! forward_wait; then
    stack_down
    err "stopped the stack: the Mac's forge port ${FORGE_PORT} is not the ${SERVICES_VM} VM's"
    return 1
  fi
  # The runner registers and starts after Forgejo, on every up (lib/runner.sh).
  if declare -F runner_up >/dev/null && ! runner_up; then
    err "the runner did not start; the forge itself is up"
    return 1
  fi
  echo "the ${SERVICES_VM} VM and its stack are up; the forge is ${FORGE_NAME}:${FORGE_PORT}"
}

# cmd_down: stop the stack cleanly, so Postgres shuts down first, then the VM. A stack that
# will not stop leaves the VM running: stopping it under a running database is the unclean
# stop the data disk's recovery exists for, and not one down chooses.
cmd_down() {
  local status
  status="$(vm_status)" || return 1
  case "${status}" in
    "") echo "the ${SERVICES_VM} instance does not exist; nothing to stop" ;;
    Stopped) echo "the ${SERVICES_VM} VM is already stopped" ;;
    *)
      if [ "${status}" = "Running" ]; then
        stack_down || { err "the stack did not stop; the ${SERVICES_VM} VM is still running"; return 1; }
      fi
      limactl stop "${SERVICES_VM}" || { err "limactl stop ${SERVICES_VM} failed"; return 1; }
      ;;
  esac
}

# cmd_rebuild: recreate the VM and re-attach the active disk as it is: down, vm_recreate,
# up. It never changes a disk's contents.
cmd_rebuild() {
  cmd_down || return 1
  vm_recreate || return 1
  cmd_up
}

# _networks_check: nerdctl lists the container networks the stack uses (its own `bridge` and the
# compose project's two), and always its built-in `host` and `none`, which have no CNI config. Any
# other, such as a default bridge a package installs, lies outside the ranges the packet filter
# names. Exit 1, naming each such network.
EXPECTED_NETWORKS="bridge forgejo_forge-front forgejo_forge-internal host none"
_networks_check() {
  local networks name known bad=0
  networks="$(limactl shell "${SERVICES_VM}" -- sudo nerdctl network ls --format '{{.Name}}')" || { err "nerdctl network ls failed"; return 1; }
  while IFS= read -r name; do
    [ -n "${name}" ] || continue
    case " ${EXPECTED_NETWORKS} " in *" ${name} "*) known=1 ;; *) known=0 ;; esac
    if [ "${known}" = 0 ]; then err "unexpected network: ${name} (expected: ${EXPECTED_NETWORKS})"; bad=1; fi
  done <<<"${networks}"
  return "${bad}"
}

# _stack_status: each container network's subnet and each service container's address,
# read from nerdctl in the VM. D1 records them for V1 and V2.
_stack_status() {
  local py ids networks nets_json ctrs_json
  py="$(services_python)" || return 1
  ids="$(limactl shell "${SERVICES_VM}" -- sudo nerdctl ps -q)" || { err "nerdctl ps failed in the ${SERVICES_VM} VM"; return 1; }
  if [ -z "${ids}" ]; then echo "containers: none running"; return 0; fi
  networks="$(limactl shell "${SERVICES_VM}" -- sudo nerdctl network ls --format '{{.Name}}')" || { err "nerdctl network ls failed"; return 1; }
  # The ids and names are separate arguments, so they are left unquoted on purpose.
  # shellcheck disable=SC2086
  nets_json="$(limactl shell "${SERVICES_VM}" -- sudo nerdctl network inspect ${networks})" || { err "nerdctl network inspect failed"; return 1; }
  # shellcheck disable=SC2086
  ctrs_json="$(limactl shell "${SERVICES_VM}" -- sudo nerdctl inspect ${ids})" || { err "nerdctl inspect failed"; return 1; }
  printf '%s\n---\n%s\n' "${nets_json}" "${ctrs_json}" | "${py}" -I -c '
import json, sys

nets_text, _, ctrs_text = sys.stdin.read().partition("\n---\n")
for net in json.loads(nets_text):
    configs = (net.get("IPAM") or {}).get("Config") or []
    subnets = ", ".join(c.get("Subnet", "") for c in configs)
    print("network", net.get("Name"), "subnet", subnets)
for ctr in json.loads(ctrs_text):
    name = str(ctr.get("Name", "")).lstrip("/")
    networks = (ctr.get("NetworkSettings") or {}).get("Networks") or {}
    for net, info in networks.items():
        print("container", name, "address", info.get("IPAddress"), "on", net)
'
}

# _guest_mac: the guest's eth0 MAC, read inside the VM with `ip -j link show eth0` and validated
# as six lowercase hex pairs. The MAC in `limactl list --json` is not the guest's under user-v2,
# so it is never read (docs/operating.md).
_guest_mac() {
  local py out mac
  py="$(services_python)" || return 1
  out="$(limactl shell "${SERVICES_VM}" -- ip -j link show "${SHARED_IF}")" \
    || { err "cannot read the ${SHARED_IF} MAC inside the ${SERVICES_VM} VM"; return 1; }
  mac="$(printf '%s\n' "${out}" | "${py}" -I -c '
import json, re, sys

iface = sys.argv[1]
try:
    address = json.load(sys.stdin)[0]["address"]
except (ValueError, KeyError, IndexError, TypeError) as exc:
    print(f"services: cannot read the {iface} MAC from ip -j output: {exc!r}", file=sys.stderr)
    sys.exit(1)
if not isinstance(address, str) or not re.fullmatch(r"(?:[0-9a-f]{2}:){5}[0-9a-f]{2}", address):
    print(f"services: the {iface} MAC in ip -j output is not six lowercase hex pairs: {address!r}", file=sys.stderr)
    sys.exit(1)
print(address)
' "${SHARED_IF}")" || return 1
  printf '%s\n' "${mac}"
}

# _container_up <name>: exit 0 when the container exists and nerdctl inspect reports it running
# (State.Running true and State.Status "running"); exit 1 when it is absent or not running, which
# is a service that is down, not a tool error; exit 2 when nerdctl cannot be read or its state
# is not what it reports.
_container_up() {
  local name="$1" py names out
  py="$(services_python)" || return 2
  names="$(limactl shell "${SERVICES_VM}" -- sudo nerdctl ps -a --format '{{.Names}}')" \
    || { err "nerdctl ps -a failed in the ${SERVICES_VM} VM"; return 2; }
  grep -qxF -- "${name}" <<<"${names}" || return 1
  out="$(limactl shell "${SERVICES_VM}" -- sudo nerdctl inspect "${name}")" \
    || { err "nerdctl inspect ${name} failed in the ${SERVICES_VM} VM"; return 2; }
  printf '%s\n' "${out}" | "${py}" -I -c '
import json, sys

name = sys.argv[1]
try:
    state = json.load(sys.stdin)[0]["State"]
    running, status = state["Running"], state["Status"]
except (ValueError, KeyError, IndexError, TypeError) as exc:
    print(f"services: cannot read the state of container {name} from nerdctl inspect: {exc!r}", file=sys.stderr)
    sys.exit(2)
sys.exit(0 if running is True and status == "running" else 1)
' "${name}"
}

# _forgejo_health_verdict: read a reply of Forgejo's /api/healthz on stdin and exit 0 when it
# reports status "pass" at the top level and every database check passes, with at least one
# database check present (the live key is database:ping). Otherwise exit 1, naming on stderr what
# was seen: a reply that is not a JSON object, a top-level status other than pass, or a database
# check that is missing, empty or not passing. Shared by `status` (_forgejo_health) and the
# restore test (_rt_services_check), so both read the health reply the same way.
_forgejo_health_verdict() {
  local py
  py="$(services_python)" || return 1
  "${py}" -I -c '
import json, sys

text = sys.stdin.read()
try:
    data = json.loads(text)
except ValueError as exc:
    print(f"services: forgejo\x27s health reply is not JSON ({exc}): {text.strip()[:200]!r}", file=sys.stderr)
    sys.exit(1)
if not isinstance(data, dict):
    print(f"services: forgejo\x27s health reply is not a JSON object: {text.strip()[:200]!r}", file=sys.stderr)
    sys.exit(1)

problems = []
top = data.get("status")
if top != "pass":
    problems.append(f"services: forgejo\x27s health check does not pass: top-level status is {top!r}, not \x27pass\x27")
checks = data.get("checks")
dbpre = "services: forgejo\x27s health check does not pass the database check: "
if not isinstance(checks, dict):
    problems.append(dbpre + "the reply has no checks object")
else:
    db = sorted(str(k) for k in checks if str(k).startswith("database"))
    if not db:
        problems.append(dbpre + f"no database check in the reply (checks seen: {sorted(str(k) for k in checks)!r})")
    for key in db:
        entries = checks[key]
        if not isinstance(entries, list):
            problems.append(dbpre + f"{key} reports {entries!r}, not a list of results")
            continue
        statuses = [e.get("status") if isinstance(e, dict) else None for e in entries]
        if not statuses or any(s != "pass" for s in statuses):
            problems.append(dbpre + f"{key} reports {statuses!r}")
for problem in problems:
    print(problem, file=sys.stderr)
sys.exit(1 if problems else 0)
'
}

# _forgejo_health: exit 0 when Forgejo's health endpoint, read inside the VM, passes the verdict
# of _forgejo_health_verdict. The endpoint is /api/healthz, which needs no sign-in (the
# /api/v1 API needs one while REQUIRE_SIGNIN_VIEW is true). Exit 1, naming on stderr what was
# seen: an endpoint that cannot be read, or the verdict's reason.
_forgejo_health() {
  local body rc=0
  body="$(limactl shell "${SERVICES_VM}" -- curl -fsS "http://127.0.0.1:${FORGE_PORT}/api/healthz")" || rc=$?
  if [ "${rc}" -ne 0 ]; then
    err "forgejo's health endpoint could not be read inside the ${SERVICES_VM} VM (exit ${rc})"
    return 1
  fi
  printf '%s\n' "${body}" | _forgejo_health_verdict
}

# _runner_status: the runner unit's ActiveState, read inside the VM. Prints the line when it is
# active; otherwise names the unit and its state on stderr and exits 1.
_runner_status() {
  local state
  state="$(limactl shell "${SERVICES_VM}" -- systemctl show -p ActiveState --value "${RUNNER_UNIT}")" \
    || { err "systemctl show ${RUNNER_UNIT} failed in the ${SERVICES_VM} VM"; return 1; }
  if [ "${state}" = active ]; then echo "service runner: active (${RUNNER_UNIT})"; return 0; fi
  err "${RUNNER_UNIT} is ${state:-(no state)}, not active"
  return 1
}

# _services_status: the state lines for the running stack: Forgejo's container and database
# check, Postgres's container, the runner unit, the name and the labels the forge stores for the
# runner (only when Postgres runs, since both are read from its database) and the Mac's hosts line. A line
# is printed only for a service that is up. Every service is checked, and each one that is down
# is named on stderr; the exit status is 1 when any is down.
_services_status() {
  local bad=0 rc=0 postgres_up=0
  _container_up "${FORGEJO_CONTAINER}" || rc=$?
  case "${rc}" in
    0) if _forgejo_health; then echo "service forgejo: running, database pass"; else bad=1; fi ;;
    1) err "${FORGEJO_CONTAINER} is not running"; bad=1 ;;
    *) bad=1 ;;
  esac
  rc=0
  _container_up "${POSTGRES_CONTAINER}" || rc=$?
  case "${rc}" in
    0) echo "service postgres: running"; postgres_up=1 ;;
    1) err "${POSTGRES_CONTAINER} is not running"; bad=1 ;;
    *) bad=1 ;;
  esac
  _runner_status || bad=1
  if [ "${postgres_up}" = 1 ]; then runner_check_name || bad=1; runner_check_labels || bad=1; fi
  if hosts_check; then echo "hosts: ${FORGE_NAME} resolves to 127.0.0.1"; else bad=1; fi
  return "${bad}"
}

# cmd_status: print the VM, the data disk, the lock and, once the stack runs, the forward
# and the container networks. Takes no lock. Exit 1 when anything is wrong.
cmd_status() {
  local status problems=0 disk dir state address mac rc
  status="$(vm_status)" || return 1
  if [ -z "${status}" ]; then echo "vm: ${SERVICES_VM} does not exist"; else echo "vm: ${SERVICES_VM} ${status}"; fi
  if [ "${status}" = "Running" ]; then
    address="$(vm_address)" || problems=1
    [ -z "${address:-}" ] || echo "address: ${address} (expected ${SERVICES_ADDRESS})"
    mac="$(_guest_mac)" || problems=1
    [ -z "${mac:-}" ] || echo "guest mac: ${mac} (${SHARED_IF}, read in the VM)"
  fi

  if disk="$(active_disk)"; then
    echo "data disk: ${disk}"
    dir="$(disk_dir "${disk}")" || problems=1
    if [ -n "${dir:-}" ]; then
      echo "  directory: ${dir}"
      echo "  size: $(limactl disk list --json | json_select "${disk}" size) bytes (sparse)"
      [ ! -e "${dir}/datadisk" ] || echo "  use: $(du -k "${dir}/datadisk" | awk '{ print $1 }') KiB allocated"
      if state="$(_time_machine_state "${dir}")"; then echo "  Time Machine: [${state}]"; else problems=1; fi
      contained_check "${dir}" || problems=1
    else
      err "the data disk ${disk} does not exist; run bin/services bootstrap"
      problems=1
    fi
    if [ -n "${status}" ]; then attached_check || problems=1; fi
  else
    problems=1
  fi

  lock_report || problems=1
  if declare -F snapshot_status >/dev/null; then snapshot_status || problems=1; fi

  if [ "${status}" = "Running" ]; then
    _data_ready; rc=$?
    case "${rc}" in
      0)
        forward_check || problems=1
        _networks_check || problems=1
        forgejo_subnets_check || problems=1
        _stack_status || problems=1
        _services_status || problems=1
        ;;
      1) echo "stack: no ${APP_INI} yet; run bin/services bootstrap" ;;
      *) problems=1 ;;
    esac
  fi
  return "${problems}"
}

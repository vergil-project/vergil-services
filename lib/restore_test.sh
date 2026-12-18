#!/usr/bin/env bash
# lib/restore_test.sh - the restore test: a verified snapshot is imported into a throwaway
# Lima disk and started in a throwaway VM with no shared network and no port forwarded to the
# Mac; inside that VM the restored owners and modes, Postgres and Forgejo are checked, then
# both throwaway names are deleted and the result is recorded in the snapshot's status file.
# Forgejo is checked through its /api/healthz on the VM's own loopback, with no sign-in and no
# credential, and never through /api/v1/version: that needs sign-in while REQUIRE_SIGNIN_VIEW
# is true.
# Sourced by bin/services after lib/upgrade.sh. Runs on the Mac under Bash 5.
#
# Nothing here names the live VM or the live disk in a limactl call. Both throwaway names
# start with RESTORE_TEST_PREFIX and carry a per-run suffix. _rt_delete_disk is the one place
# that runs `limactl disk delete`: it refuses a name without the prefix, the active disk, the
# disk attached to the services instance, and a disk this run did not create.

RESTORE_TEST_PREFIX="vrg-restore-test-"    # the reserved prefix of both throwaway names
RESTORE_TEST_WAIT_SECONDS_DEFAULT=120      # how long Postgres and Forgejo's /api/healthz may take to pass
# The throwaway names this run created, recorded before each create or import, so a run that
# fails half way still cleans up what it made. Only _rt_delete_disk deletes a disk, and only
# RT_DISK_CREATED names one it may delete.
RT_VM_CREATED=""
RT_DISK_CREATED=""

# _rt_json_names <limactl JSON>: print the name of each record of a limactl listing, the
# array or one object per line form (as json_select reads it).
_rt_json_names() {
  local py
  py="$(services_python)" || return 1
  printf '%s\n' "$1" | "${py}" -I -c '
import json, sys

text = sys.stdin.read().strip()
records = []
if text:
    try:
        data = json.loads(text)
        records = data if isinstance(data, list) else [data]
    except json.JSONDecodeError:
        records = [json.loads(line) for line in text.splitlines() if line.strip()]
for record in records:
    print(record.get("name", ""))
'
}

# _rt_names_free: exit 0 when no instance and no disk carries the reserved prefix. A name
# in use is refused, named, and left as it is: the run never reuses or deletes one.
_rt_names_free() {
  local insts disks names used
  insts="$(limactl list --json)" || { err "limactl list failed"; return 1; }
  disks="$(limactl disk list --json)" || { err "limactl disk list failed"; return 1; }
  names="$(_rt_json_names "${insts}" && _rt_json_names "${disks}")" || return 1
  used="$(printf '%s\n' "${names}" | awk -v p="${RESTORE_TEST_PREFIX}" 'index($0, p) == 1 { print }')"
  if [ -n "${used}" ]; then
    err "a restore-test name is already in use: ${used//$'\n'/, }; remove it by hand, since a restore test never reuses or deletes one"
    return 1
  fi
}

# _rt_newest_verified: print the name of the newest snapshot that carries a verified line.
_rt_newest_verified() {
  local name
  while IFS= read -r name; do
    [ -n "${name}" ] || continue
    if [ -n "$(_status_get "${SERVICES_SNAPSHOT_DIR}/${name}" verified)" ]; then
      printf '%s\n' "${name}"
      return 0
    fi
  done < <(_snapshots_newest_first)
  err "no verified snapshot exists; run bin/services backup first"
  return 1
}

# _rt_forwards_check <VM>: exit 1, naming the forwards, when Lima reports any port of the
# throwaway VM forwarded to the Mac. Only the rules Lima's template ignores are allowed:
# with a forward to the Mac, the VM could answer as the forge's name there.
_rt_forwards_check() {
  local name="$1" py out forwards
  py="$(services_python)" || return 1
  out="$(limactl list --json)" || { err "limactl list failed"; return 1; }
  forwards="$(printf '%s\n' "${out}" | "${py}" -I -c '
import json, sys

name = sys.argv[1]
text = sys.stdin.read().strip()
records = []
if text:
    try:
        data = json.loads(text)
        records = data if isinstance(data, list) else [data]
    except json.JSONDecodeError:
        records = [json.loads(line) for line in text.splitlines() if line.strip()]
for record in records:
    if record.get("name") != name:
        continue
    rules = (record.get("config") or {}).get("portForwards")
    if rules is None:
        print("services: Lima lists no portForwards for " + name + "; the restore test cannot check it", file=sys.stderr)
        sys.exit(1)
    for rule in rules:
        if rule.get("ignore"):
            continue
        host = rule.get("hostPort", "?")
        guest = rule.get("guestPort", "?")
        print("host port " + str(host) + " to guest port " + str(guest))
    sys.exit(0)
print("services: Lima does not list the throwaway VM " + name, file=sys.stderr)
sys.exit(1)
' "${name}")" || return 1
  if [ -n "${forwards}" ]; then
    err "the throwaway VM ${name} forwards a host port to the Mac (${forwards//$'\n'/; }), so it could answer as ${FORGE_NAME}; its stack was not started"
    return 1
  fi
}

# _rt_put <VM> <file on the Mac> <path in the VM>: copy a file into the throwaway VM, as root.
_rt_put() {
  limactl shell "$1" -- sudo tee "$3" <"$2" >/dev/null || { err "cannot write $3 inside the throwaway VM $1"; return 1; }
}

# _rt_create_vm <VM>: create the throwaway VM from the template rendered with the throwaway
# disk attached and the shared network and the forge's forward left out. Never started here.
_rt_create_vm() {
  local name="$1" tmp
  tmp="$(mktemp "${TMPDIR:-/tmp}/services-restore-test.XXXXXX")" || { err "cannot create a temporary template"; return 1; }
  if ! vm_render_restore_test_template "${name}" >"${tmp}"; then rm -f "${tmp}"; return 1; fi
  limactl create --tty=false --name "${name}" "${tmp}" || { rm -f "${tmp}"; err "limactl create ${name} failed"; return 1; }
  rm -f "${tmp}"
}

# _rt_ownership_check <VM>: inside the throwaway VM, every path of apply_ownership's table
# has the table's owner, group and mode (Review focus 13's data, restored by the image).
_rt_ownership_check() {
  local name="$1"
  {
    echo 'set -uo pipefail'
    _vm_var root "${DATA_ROOT}"
    cat <<'VM_SCRIPT'
status=0
while IFS='|' read -r rel uid gid mode; do
  path="${root}"
  [ "${rel}" = "." ] || path="${root}/${rel}"
  if [ ! -e "${path}" ]; then echo "services: ${path} is missing from the restored disk" >&2; status=1; continue; fi
  got="$(find "${path}" -maxdepth 0 -printf '%U|%G|%m')" || { echo "services: cannot read ${path}" >&2; status=1; continue; }
  if [ "${got}" != "${uid}|${gid}|${mode}" ]; then
    echo "services: ${path} is ${got}, want ${uid}|${gid}|${mode} (uid|gid|mode)" >&2
    status=1
  fi
done <<'TABLE'
VM_SCRIPT
    _vm_ownership_table
    cat <<'VM_SCRIPT'
TABLE
exit "${status}"
VM_SCRIPT
  } | limactl shell "${name}" -- sudo bash -s || { err "the restored owners and modes under ${DATA_ROOT} do not match apply_ownership's table in ${name}"; return 1; }
}

# _rt_stack_up <VM>: copy the stack's files into the throwaway VM and start it detached. The
# compose file's shared-address publish line is left out, so Forgejo is published on the VM's
# own loopback only. The images are the pins in versions.env, as forgejo_stack_up uses them.
_rt_stack_up() {
  local name="$1" compose env_file rc=0 dir="${FORGEJO_STACK_DIR}"
  forgejo_versions_load || return 1
  compose="$(mktemp "${TMPDIR:-/tmp}/services-restore-compose.XXXXXX")" || { err "cannot create a temporary file"; return 1; }
  env_file="$(mktemp "${TMPDIR:-/tmp}/services-restore-env.XXXXXX")" || { rm -f "${compose}"; err "cannot create a temporary file"; return 1; }
  sed -e '/SERVICES_ADDRESS:?/d' "${SERVICES_ROOT}/services/forgejo/compose.yaml" >"${compose}" || rc=1
  if [ "${rc}" -eq 0 ] && grep -qF "\${SERVICES_ADDRESS" "${compose}"; then
    err "services/forgejo/compose.yaml still publishes on \${SERVICES_ADDRESS} after the restore test removed its publish line; the restore test does not know its form"
    rc=1
  fi
  if [ "${rc}" -eq 0 ]; then
    printf 'FORGEJO_IMAGE=%s\nPOSTGRES_IMAGE=%s\nFORGE_PORT=%s\nSERVICES_ADDRESS=127.0.0.1\nFORGE_INTERNAL_NET=%s\nFORGE_FRONT_NET=%s\n' \
      "${FORGEJO_IMAGE}" "${POSTGRES_IMAGE}" "${FORGE_PORT}" "${FORGE_INTERNAL_NET}" "${FORGE_FRONT_NET}" >"${env_file}" || rc=1
  fi
  if [ "${rc}" -eq 0 ]; then
    limactl shell "${name}" -- sudo mkdir -p "${dir}" || { err "cannot make ${dir} inside the throwaway VM ${name}"; rc=1; }
  fi
  if [ "${rc}" -eq 0 ]; then
    _rt_put "${name}" "${compose}" "${dir}/compose.yaml" && _rt_put "${name}" "${env_file}" "${dir}/compose.env" || rc=1
  fi
  if [ "${rc}" -eq 0 ]; then
    limactl shell "${name}" -- sudo nerdctl compose --project-name "${FORGEJO_COMPOSE_PROJECT}" \
      --file "${dir}/compose.yaml" --env-file "${dir}/compose.env" up -d \
      || { err "nerdctl compose up failed inside the throwaway VM ${name}"; rc=1; }
  fi
  if [ "${rc}" -eq 0 ]; then
    # the throwaway VM's own routes are pinned as the services VM's are (issue 119)
    forgejo_pin_routes "${name}" || { err "the default routes of Forgejo are not pinned to the forge-front gateway inside the throwaway VM ${name}"; rc=1; }
  fi
  rm -f "${compose}" "${env_file}"
  return "${rc}"
}

# _rt_services_check <VM>: inside the throwaway VM, Postgres opens Forgejo's database, polled for
# up to RESTORE_TEST_WAIT_SECONDS (120 by default), since both start after `compose up`. Then, on
# the Mac, Forgejo's /api/healthz is read on the VM's own loopback with no sign-in and no
# credential, and must pass _forgejo_health_verdict, the check `status` applies. A try that fails
# (a refused connection, a 503 while starting) is retried after 2 seconds; the last try's message
# is printed when every try fails.
_rt_services_check() {
  local name="$1" limit="${RESTORE_TEST_WAIT_SECONDS:-${RESTORE_TEST_WAIT_SECONDS_DEFAULT}}" attempts
  local errf body tries=0
  [[ "${limit}" =~ ^[0-9]+$ ]] || { err "RESTORE_TEST_WAIT_SECONDS='${limit}' is not a whole number of seconds"; return 1; }
  attempts=$((limit / 2))
  [ "${attempts}" -ge 1 ] || attempts=1
  {
    echo 'set -uo pipefail'
    _vm_var attempts "${attempts}"
    cat <<'VM_SCRIPT'
pg_opens() { nerdctl exec postgres psql -U forgejo -d forgejo -tAc 'SELECT 1' | grep -qx 1; }
wait_for() {
  local tries=0
  until "$2"; do
    tries=$((tries + 1))
    if [ "${tries}" -ge "${attempts}" ]; then echo "services: $1 did not pass after ${tries} tries" >&2; return 1; fi
    sleep 2
  done
}
wait_for "Postgres opening the forgejo database" pg_opens || exit 1
VM_SCRIPT
  } | limactl shell "${name}" -- sudo bash -s || { err "Postgres did not open the forgejo database inside the throwaway VM ${name}"; return 1; }
  errf="$(mktemp "${TMPDIR:-/tmp}/services-restore-forgejo.XXXXXX")" || { err "cannot create a temporary file"; return 1; }
  while :; do
    tries=$((tries + 1))
    : >"${errf}"
    if body="$(limactl shell "${name}" -- curl -fsS --max-time 5 "http://127.0.0.1:${FORGE_PORT}/api/healthz" 2>>"${errf}")" \
      && printf '%s\n' "${body}" | _forgejo_health_verdict 2>>"${errf}"; then
      rm -f "${errf}"
      return 0
    fi
    if [ "${tries}" -ge "${attempts}" ]; then
      cat "${errf}" >&2
      rm -f "${errf}"
      err "Forgejo's health check did not pass inside the throwaway VM ${name} after ${tries} tries"
      return 1
    fi
    sleep 2
  done
}

# _rt_run <snapshot dir> <name>: the checks, in order. Every step is made under the name the
# run chose, and each records it before the step that creates it.
_rt_run() {
  local dir="$1" name="$2"
  RT_DISK_CREATED="${name}"
  limactl disk import "${name}" "${dir}/${SNAPSHOT_IMAGE}" || { err "limactl disk import ${name} failed"; return 1; }
  cmd_exclude_disk "${name}" || return 1
  RT_VM_CREATED="${name}"
  _rt_create_vm "${name}" || return 1
  limactl start --tty=false "${name}" || { err "limactl start ${name} failed"; return 1; }
  _rt_forwards_check "${name}" || return 1
  _rt_ownership_check "${name}" || return 1
  _rt_stack_up "${name}" || return 1
  _rt_services_check "${name}" || return 1
}

# _rt_delete_disk <name>: the restore test's one `limactl disk delete` (Review focus 16). It
# deletes a disk only when the name has the reserved prefix, the disk is the one this run
# created, it is not the active disk and not the disk attached to the services instance.
_rt_delete_disk() {
  local name="$1" active="" out attached rc=0
  case "${name}" in
    "${RESTORE_TEST_PREFIX}"?*) ;;
    *) err "refusing to delete the disk '${name}': a restore-test disk name starts with ${RESTORE_TEST_PREFIX}"; return 1 ;;
  esac
  if [ -z "${RT_DISK_CREATED}" ] || [ "${name}" != "${RT_DISK_CREATED}" ]; then
    err "refusing to delete the disk '${name}': this run did not create it"
    return 1
  fi
  if [ -f "$(_active_disk_file)" ]; then active="$(active_disk)" || return 1; fi
  if [ -n "${active}" ] && [ "${name}" = "${active}" ]; then
    err "refusing to delete the active data disk ${name}"
    return 1
  fi
  out="$(limactl list --json)" || { err "limactl list failed"; return 1; }
  attached="$(printf '%s\n' "${out}" | json_select "${SERVICES_VM}" config.additionalDisks.name)" || rc=$?
  case "${rc}" in
    0 | 3) ;;
    *) err "cannot read the disks attached to the ${SERVICES_VM} instance"; return 1 ;;
  esac
  if printf '%s\n' "${attached}" | grep -qxF -- "${name}"; then
    err "refusing to delete ${name}: it is attached to the ${SERVICES_VM} instance"
    return 1
  fi
  limactl disk delete "${name}" || { err "limactl disk delete ${name} failed"; return 1; }
}

# _rt_delete_vm <VM>: stop the throwaway VM when it runs, then delete it. Nothing to do when
# it does not exist.
_rt_delete_vm() {
  local name="$1" status
  status="$(vm_status "${name}")" || return 1
  case "${status}" in
    "") return 0 ;;
    Stopped) ;;
    *) limactl stop "${name}" || { err "limactl stop ${name} failed"; return 1; } ;;
  esac
  limactl delete "${name}" || { err "limactl delete ${name} failed"; return 1; }
}

# _rt_cleanup: delete the throwaway VM and disk this run created, whatever the outcome. A
# name that is left behind is named, so the owner deletes it by hand.
_rt_cleanup() {
  local rc=0 drc=0
  if [ -n "${RT_VM_CREATED}" ]; then _rt_delete_vm "${RT_VM_CREATED}" || rc=1; fi
  if [ -n "${RT_DISK_CREATED}" ]; then
    disk_exists "${RT_DISK_CREATED}" || drc=$?
    case "${drc}" in
      0) _rt_delete_disk "${RT_DISK_CREATED}" || rc=1 ;;
      1) ;;
      *) rc=1 ;;
    esac
  fi
  if [ "${rc}" -ne 0 ]; then
    err "the throwaway VM ${RT_VM_CREATED:-none} or disk ${RT_DISK_CREATED:-none} was not deleted; delete what is left by hand: each holds a copy of a snapshot"
  fi
  return "${rc}"
}

# _rt_interrupted <exit status>: a signal stops the run, and its throwaway names are cleaned up
# before the exit.
_rt_interrupted() {
  err "the restore test was interrupted; deleting its throwaway VM and disk"
  _rt_cleanup
  exit "$1"
}

# cmd_restore_test [<snapshot>]: the restore test of the newest verified snapshot by default.
# Exits 1, creating nothing, when the snapshot fails verify or a throwaway name is in use.
# Otherwise it runs the checks in a throwaway VM and deletes both throwaway names whatever
# the outcome, recording restore-test passed or restore-test failed in the snapshot's status.
cmd_restore_test() {
  local snap="" dir run tvm rc=0 cleanup_rc=0 status_rc=0 log_rc=0
  case "$#" in
    0) ;;
    1) snap="$1" ;;
    *) err "usage: bin/services restore-test [<snapshot>]"; return 2 ;;
  esac
  if [ -z "${snap}" ]; then snap="$(_rt_newest_verified)" || return 1; fi
  cmd_verify "${snap}" || return 1
  dir="$(_snapshot_resolve "${snap}")" || return 1
  _rt_names_free || return 1

  run="$(date -u +%Y%m%d%H%M%S)-$$"
  tvm="${RESTORE_TEST_PREFIX}${run}"
  RT_VM_CREATED=""
  RT_DISK_CREATED=""
  trap '_rt_interrupted 130' INT
  trap '_rt_interrupted 143' TERM
  _rt_run "${dir}" "${tvm}" || rc=$?
  _rt_cleanup || cleanup_rc=$?
  trap - INT TERM
  RT_VM_CREATED=""
  RT_DISK_CREATED=""

  # The status file records the test's real result; a failed append to backup.log is reported
  # on its own, names the log, and never prints the pass line.
  if [ "${rc}" -eq 0 ] && [ "${cleanup_rc}" -eq 0 ]; then
    # Both writes are attempted, each failure is reported on its own, and the pass line
    # prints only when both succeed.
    if ! _status_set "${dir}" "restore-test passed" "$(_utc_iso)"; then
      status_rc=1
      err "cannot record restore-test passed in ${dir}/status"
    fi
    if ! _snapshot_log "$(basename "${dir}")" "restore-test passed"; then
      log_rc=1
      if [ "${status_rc}" -eq 0 ]; then
        err "restore test result for snapshot $(basename "${dir}") is recorded in status but could not be logged to ${SERVICES_SNAPSHOT_DIR}/backup.log"
      else
        err "the restore test result for snapshot $(basename "${dir}") could not be logged to ${SERVICES_SNAPSHOT_DIR}/backup.log either"
      fi
    fi
    if [ "${status_rc}" -ne 0 ] || [ "${log_rc}" -ne 0 ]; then
      return 1
    fi
    echo "restore test passed for snapshot $(basename "${dir}"): ${tvm} and its disk are deleted"
    return 0
  fi
  if ! _status_set "${dir}" "restore-test failed" "$(_utc_iso)"; then
    err "cannot record restore-test failed in ${dir}/status"
  fi
  if ! _snapshot_log "$(basename "${dir}")" "restore-test failed"; then
    err "the restore test failure for snapshot $(basename "${dir}") could not be logged to ${SERVICES_SNAPSHOT_DIR}/backup.log"
  fi
  err "restore test failed for snapshot $(basename "${dir}")"
  return 1
}

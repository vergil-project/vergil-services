#!/usr/bin/env bash
# tests/check-lock.sh - the host-wide lifecycle lock (plan task 2; Review focus 15 and 20).
set -uo pipefail
# shellcheck source=/dev/null
source "$(dirname "$0")/lib/macos-stubs.sh"
# shellcheck source=/dev/null
source "$(dirname "$0")/lib/forge-fake.sh"

t_init
t_setup_services
forge_fake_install

SVC="${T_ROOT}/bin/services"
LOCKDIR="${HOME}/.config/vergil-services/lifecycle.lock"
SNAPDIR="${HOME}/dev/services-snapshots"
DISKDIR="${HOME}/.lima/_disks/services-data"

sleep 300 &
LIVE_PID=$!
trap 'kill "${LIVE_PID}" 2>/dev/null; t_cleanup' EXIT
true &
DEAD_PID=$!
wait "${DEAD_PID}"

healthy() {
  : >"${T_LOG}"
  : >"${T_STATE}/disks.json"
  t_disk services-data
  echo "${DISKDIR}" >"${T_STATE}/excluded"
  t_run "source '${T_ROOT}/lib/config.sh'; source '${T_ROOT}/lib/disk.sh'; config_load && active_disk_set services-data"
  t_instances services Running services-data
}

# make_lock <pid> <boot sec> <command>
make_lock() {
  rm -rf "${LOCKDIR}"
  mkdir -p "${LOCKDIR}"
  printf 'command=%s\npid=%s\nboot=%s\n' "$3" "$1" "$2" >"${LOCKDIR}/holder"
}

# --- a lock held by a live PID (Review focus 15) ---
healthy
make_lock "${LIVE_PID}" "${T_BOOT_SEC}" backup
for cmd in up down rebuild; do
  t_run "'${SVC}' ${cmd}"
  t_expect_rc 1 "${cmd} exits 1 while another command holds the lock"
  t_expect_out "backup" "${cmd} names the holder's command"
  t_expect_out "${LIVE_PID}" "${cmd} names the holder's PID"
done
t_expect_no_log "limactl" "a refused command touches no VM"
t_run "'${SVC}' status"
t_expect_rc 0 "status takes no lock and runs while the lock is held"
t_expect_out "lifecycle lock" "status shows the lock's holder"
t_expect_no_out "expir" "status prints no agent-token expiry warning"
rm -rf "${LOCKDIR}"

# --- the forge's commands take the same lock and make no forge call while it is held ---
healthy
make_lock "${LIVE_PID}" "${T_BOOT_SEC}" backup
for cmd in "setup-accounts --org home" "update-agents-units --org home" "protect-repo --org home playground --require-check spike" "rotate-agent-token" "revoke-agent-token"; do
  : >"${T_LOG}"
  t_run "'${SVC}' ${cmd}"
  t_expect_rc 1 "${cmd%% *} exits 1 while another command holds the lock"
  t_expect_out "backup" "${cmd%% *} names the holder's command"
  t_expect_out "${LIVE_PID}" "${cmd%% *} names the holder's PID"
  t_expect_no_log "limactl" "${cmd%% *} touches no VM"
  t_expect_no_log "curl " "${cmd%% *} makes no forge API call"
  t_expect_no_log "forgejo " "${cmd%% *} runs no forgejo command"
done
rm -rf "${LOCKDIR}"

# --- released on every exit path ---
healthy
t_run "'${SVC}' down"
t_expect_rc 0 "down succeeds"
t_expect_test "the lock is released after a successful run" ! -e "${LOCKDIR}"
rm -f "${HOME}/.config/vergil-services/active-disk"
t_run "'${SVC}' up"
t_expect_rc 1 "up fails with no active disk (the forced failure)"
t_expect_test "the lock is released after a forced failure" ! -e "${LOCKDIR}"

# --- a dead holder from the current boot is reported, never taken ---
healthy
make_lock "${DEAD_PID}" "${T_BOOT_SEC}" up
t_run "'${SVC}' down"
t_expect_rc 1 "a lock whose PID is gone, from this boot, is refused"
t_expect_out "${DEAD_PID}" "the refusal names the dead PID"
t_expect_test "the lock from this boot is left in place" -d "${LOCKDIR}"
t_expect_no_log "limactl stop" "no VM is touched under a lock this run did not take"
t_run "'${SVC}' status"
t_expect_out "${DEAD_PID}" "status shows the lock whose holder is gone"
t_expect_out "no longer running" "status says the holder is no longer running"

# --- a lock from an earlier boot is taken over (Review focus 20) ---
healthy
make_lock 4242 "$((T_BOOT_SEC - 1000))" up
mkdir -p "${SNAPDIR}/20261201T030000Z" "${SNAPDIR}/20261202T030000Z"
: >"${SNAPDIR}/20261201T030000Z/datadisk"
: >"${SNAPDIR}/20261202T030000Z/datadisk"
: >"${SNAPDIR}/20261202T030000Z/.vrg-services-snapshot"
t_run "'${SVC}' down"
t_expect_rc 0 "a lock from an earlier boot is taken over"
t_expect_out "took over a lifecycle lock left by up (PID 4242) from an earlier boot" "the takeover is printed, naming the old holder"
if grep -qF "took over a lifecycle lock left by up (PID 4242) from an earlier boot" "${SNAPDIR}/backup.log"; then t_pass "the takeover is appended to backup.log"; else t_fail "the takeover is appended to backup.log" "$(cat "${SNAPDIR}/backup.log" 2>&1)"; fi
t_expect_out "20261201T030000Z" "the snapshot directory with an image and no marker is named"
t_expect_no_out "20261202T030000Z" "a marked snapshot directory is not named"
t_expect_test "the unmarked snapshot directory is left in place" -e "${SNAPDIR}/20261201T030000Z/datadisk"
t_expect_test "the lock is released after the taken-over run" ! -e "${LOCKDIR}"

# --- the lock is taken once, by the dispatcher only ---
healthy
rm -rf "${SNAPDIR}"
t_run "source '${SVC}'; N=0; lifecycle_lock() { N=\$((N + 1)); }; lifecycle_unlock() { :; }; main rebuild; echo \"lock calls: \${N}\""
t_expect_rc 0 "rebuild runs down and up to the end with lifecycle_lock stubbed"
t_expect_out "lock calls: 1" "rebuild takes the lock exactly once"
t_expect_eq "$(grep -cE '^limactl (stop|delete|create|start)' "${T_LOG}")" "4" "rebuild ran down, vm_recreate and up under that one lock"
t_run "cd '${T_ROOT}' && grep -rn 'lifecycle_lock' lib | grep -v -e 'lifecycle_lock()' -e '^[^:]*:[0-9]*:[[:space:]]*#'"
t_expect_rc 1 "no file under lib/ calls lifecycle_lock"
for cmd in up down rebuild bootstrap exclude-disk backup verify restore restore-test upgrade setup-accounts update-agents-units protect-repo rotate-agent-token revoke-agent-token; do
  t_run "source '${SVC}'; is_locked_command '${cmd}'"
  t_expect_rc 0 "the dispatcher locks ${cmd}"
done
t_run "source '${SVC}'; is_locked_command status"
t_expect_rc 1 "the dispatcher does not lock status"

t_summary

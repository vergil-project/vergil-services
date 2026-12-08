#!/usr/bin/env bash
# tests/check-disk.sh - the data disk's checks, the active disk, vm_recreate and rebuild
# (plan task 2; Review focus 3, 6, 11 and 21). limactl and tmutil are stubs.
set -uo pipefail
# shellcheck source=/dev/null
source "$(dirname "$0")/lib/macos-stubs.sh"

t_init
t_setup_services

SVC="${T_ROOT}/bin/services"
LIBS="${T_LIBS}"
DISKDIR="${HOME}/.lima/_disks/services-data"

reset_state() {
  : >"${T_LOG}"
  : >"${T_STATE}/disks.json"
  : >"${T_STATE}/excluded"
  : >"${T_STATE}/instances.json"
  rm -f "${HOME}/.config/vergil-services/active-disk"
  rm -rf "${HOME}/.config/vergil-services/lifecycle.lock" "${T_STATE}/appini"
}

# --- disk_check (Review focus 3 and 11) ---
reset_state
printf '{"name":"services-data","size":1,"dir":"%s/dev/projects/disk"}\n' "${HOME}" >"${T_STATE}/disks.json"
mkdir -p "${HOME}/dev/projects/disk"
echo "${HOME}/dev/projects/disk" >>"${T_STATE}/excluded"
t_run "${LIBS}; disk_check services-data"
t_expect_rc 1 "disk_check refuses a disk directory inside the projects directory"
t_expect_out "inside the projects directory" "disk_check names the collision"

reset_state
t_disk services-data
t_run "${LIBS}; disk_check services-data"
t_expect_rc 1 "disk_check refuses a disk whose directory Time Machine includes"
t_expect_out "bin/services exclude-disk" "the Time Machine refusal names bin/services exclude-disk"
echo "${DISKDIR}" >>"${T_STATE}/excluded"
t_run "${LIBS}; disk_check services-data"
t_expect_rc 0 "disk_check passes for an excluded directory outside every protected path"

# exclude-disk: the sticky form, no -p, then the check
reset_state
t_disk services-data
t_run "${LIBS}; active_disk_set services-data; disk_exists services-data && echo exists; disk_exists nope || echo absent"
t_expect_out "exists" "disk_exists finds a listed disk"
t_expect_out "absent" "disk_exists reports a missing disk"
t_run "'${SVC}' exclude-disk"
t_expect_rc 0 "exclude-disk on the active disk succeeds"
t_expect_log "tmutil addexclusion ${DISKDIR}" "exclude-disk calls tmutil addexclusion on the disk's directory"
t_expect_no_log "addexclusion -p" "exclude-disk never passes -p"
t_expect_log "tmutil isexcluded ${DISKDIR}" "exclude-disk checks the exclusion afterwards"
reset_state
t_disk services-data
t_disk services-data-r1
t_run "${LIBS}; active_disk_set services-data; '${SVC}' exclude-disk services-data-r1"
t_expect_log "tmutil addexclusion ${HOME}/.lima/_disks/services-data-r1" "exclude-disk <name> acts on the named disk, not the active one"
if grep -qxF "tmutil addexclusion ${DISKDIR}" "${T_LOG}"; then t_fail "exclude-disk <name> leaves the active disk alone" "$(cat "${T_LOG}")"; else t_pass "exclude-disk <name> leaves the active disk alone"; fi

# --- up refuses before it starts anything ---
reset_state
t_disk services-data
t_run "${LIBS}; active_disk_set services-data"
t_instances services Stopped services-data
t_run "'${SVC}' up"
t_expect_rc 1 "up exits 1 when disk_check fails (the disk is not excluded)"
t_expect_out "bin/services exclude-disk" "up names bin/services exclude-disk"
t_expect_no_log "limactl start" "up starts no VM when disk_check fails"
t_expect_no_log "limactl create" "up creates no VM when disk_check fails"

reset_state
t_run "'${SVC}' up"
t_expect_rc 1 "up with no active disk exits 1"
t_expect_out "bootstrap" "up with no data disk says bootstrap comes next"
t_expect_no_log "limactl start" "up starts no VM with no data disk"
t_run "${LIBS}; active_disk"
t_expect_rc 1 "active_disk exits 1 when its file does not exist"
t_expect_out "bootstrap" "active_disk names bootstrap"

reset_state
t_run "${LIBS}; active_disk_set services-data-gone"
t_run "'${SVC}' up"
t_expect_rc 1 "up exits 1 when the active disk does not exist in Lima"
t_expect_out "bootstrap" "up with an unlisted active disk says bootstrap comes next"
t_expect_no_log "limactl start" "up starts no VM when the active disk is missing"

# --- the active disk (Review focus 21) ---
reset_state
t_disk services-data
t_disk services-data-r1
echo "${HOME}/.lima/_disks/services-data" >>"${T_STATE}/excluded"
echo "${HOME}/.lima/_disks/services-data-r1" >>"${T_STATE}/excluded"
t_run "${LIBS}; active_disk_set services-data-r1"
t_expect_eq "$(stat -f %Lp "${HOME}/.config/vergil-services/active-disk")" "600" "the active-disk file is mode 0600"
t_expect_eq "$(cat "${HOME}/.config/vergil-services/active-disk")" "services-data-r1" "the active-disk file holds the disk's name on one line"
t_instances services Running services-data
t_run "'${SVC}' up"
t_expect_rc 1 "up exits 1 when the attached disk is not the active one"
t_expect_out "the services VM has services-data attached, but the active disk is services-data-r1; run bin/services rebuild" "up names both disks and bin/services rebuild"
t_expect_no_log "nerdctl" "up starts no stack on a mismatched disk"
t_expect_no_log "limactl start" "up does not start a VM on a mismatched disk"
t_run "'${SVC}' status"
t_expect_rc 1 "status exits 1 when the attached disk is not the active one"
t_expect_out "the services VM has services-data attached, but the active disk is services-data-r1; run bin/services rebuild" "status names both disks and bin/services rebuild"

# --- status prints the disk and, once the stack runs, the networks and addresses ---
reset_state
t_disk services-data
echo "${DISKDIR}" >>"${T_STATE}/excluded"
t_run "${LIBS}; active_disk_set services-data"
t_instances services Stopped services-data
t_run "'${SVC}' status"
t_expect_rc 0 "status of a stopped VM on the active disk exits 0"
t_expect_out "services-data" "status prints the data disk's name"
t_expect_out "[Excluded]" "status prints the Time Machine exclusion"
t_expect_out "Stopped" "status prints the VM's state"

# --- which files may touch the active disk ---
t_run "cd '${T_ROOT}' && grep -rn 'disk delete' lib bin | grep -v '^[^:]*:[0-9]*:[[:space:]]*#' | grep -v '^lib/restore_test.sh:'"
t_expect_rc 1 "no file in lib/ or bin/ outside the restore test's fence runs limactl disk delete (task 6b)"
t_run "cd '${T_ROOT}' && grep -rln 'active-disk' lib bin tests/lib | grep -v '^lib/disk.sh$'"
t_expect_rc 1 "no file but lib/disk.sh names the active-disk file"
t_run "cd '${T_ROOT}' && grep -rln 'active_disk_set' lib bin | grep -v -e '^lib/disk.sh$' -e '^lib/forgejo.sh$' -e '^lib/snapshot.sh$'"
t_expect_rc 1 "active_disk_set is called only from lib/disk.sh, bootstrap's lib/forgejo.sh and restore's lib/snapshot.sh"

# --- vm_recreate ---
reset_state
t_disk services-data
t_disk services-data-r1
t_run "${LIBS}; active_disk_set services-data-r1"
t_instances services Stopped services-data
t_run "${LIBS}; vm_recreate"
t_expect_rc 0 "vm_recreate on a stopped instance succeeds"
del="$(grep -n 'limactl delete' "${T_LOG}" | head -1 | cut -d: -f1)"
cre="$(grep -n 'limactl create' "${T_LOG}" | head -1 | cut -d: -f1)"
if [ -n "${del}" ] && [ -n "${cre}" ] && [ "${del}" -lt "${cre}" ]; then t_pass "vm_recreate deletes the instance, then creates it"; else t_fail "vm_recreate deletes the instance, then creates it" "$(cat "${T_LOG}")"; fi
t_expect_no_log "limactl start" "vm_recreate never starts the VM"
t_expect_no_log "disk delete" "vm_recreate never deletes a disk"
if grep -q '^ *- name: "services-data-r1"$' "${T_STATE}/created.yaml"; then t_pass "the created template names the active disk"; else t_fail "the created template names the active disk" "$(cat "${T_STATE}/created.yaml")"; fi

reset_state
t_disk services-data
t_run "${LIBS}; active_disk_set services-data"
t_instances services Running services-data
t_run "${LIBS}; vm_recreate"
t_expect_rc 1 "vm_recreate exits 1 when the instance is running"
t_expect_no_log "limactl delete" "vm_recreate deletes nothing when the instance is running"
t_expect_no_log "limactl create" "vm_recreate creates nothing when the instance is running"

reset_state
t_disk services-data
t_run "${LIBS}; active_disk_set services-data"
t_run "${LIBS}; vm_recreate"
t_expect_rc 0 "vm_recreate creates the instance when none exists"
t_expect_no_log "limactl delete" "vm_recreate deletes nothing when no instance exists"
t_expect_log "limactl create" "vm_recreate creates the instance when none exists"

# --- rebuild: down, vm_recreate, up, in that order, on the same disk ---
reset_state
t_disk services-data
echo "${DISKDIR}" >>"${T_STATE}/excluded"
t_run "${LIBS}; active_disk_set services-data"
t_instances services Running services-data
t_run "'${SVC}' rebuild"
t_expect_rc 0 "rebuild succeeds"
order="$(grep -E '^limactl (stop|delete|create|start)' "${T_LOG}" | awk '{print $2}' | tr '\n' ' ')"
t_expect_eq "${order}" "stop delete create start " "rebuild runs down, vm_recreate (delete, create) and up (start), in that order"
t_expect_no_log "disk delete" "rebuild never deletes a disk"

t_summary

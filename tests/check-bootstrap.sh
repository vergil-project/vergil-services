#!/usr/bin/env bash
# tests/check-bootstrap.sh - the first bootstrap, apply_ownership, and `up` and `down` with
# the stack (plan task 3; Review focus 2, 6, 12 and 17; GHSA-j5px-9xxr-7j24 for the
# ownership). limactl, tmutil and every VM-side tool are stubs, the VM's /srv/services and
# /etc/vergil-services a temporary directory (tests/lib/macos-stubs.sh), so what is shown here is
# the commands bootstrap runs, their order and the files they leave; the formatting, the
# mount and the containers run for the first time at D1.
# shellcheck disable=SC2016,SC2088 # single quotes keep $(...) inert; a literal ~ is what identities.toml holds
set -uo pipefail
# shellcheck source=/dev/null
source "$(dirname "$0")/lib/macos-stubs.sh"

t_init
t_setup_services

SVC="${T_ROOT}/bin/services"
LIBS="${T_LIBS}"
FORGE_LIBS="${LIBS}; source '${T_ROOT}/lib/forgejo.sh'"
DEV="/dev/disk/by-path/virtio-pci-0000:00:07.0"
ROOT="${T_VM}/srv/services"
STACK="${T_VM}/etc/vergil-services/forgejo"
SECRETS="${ROOT}/forgejo/secrets"
DISKDIR="${HOME}/.lima/_disks/services-data"
VERSIONS="${T_ROOT}/services/forgejo/versions.env"
FORGEJO_IMAGE="$(sed -n 's/^FORGEJO_IMAGE=//p' "${VERSIONS}")"

reset_state() {
  : >"${T_LOG}"
  : >"${T_STATE}/disks.json"
  : >"${T_STATE}/excluded"
  : >"${T_STATE}/instances.json"
  : >"${T_STATE}/lsof.out"
  rm -f "${T_STATE}/appini" "${T_STATE}/mounted" "${T_STATE}/blkid_rc" "${T_STATE}/nerdctl_fail"
  rm -f "${HOME}/.config/vergil-services/active-disk" "${HOME}/.config/vergil-services/config.env"
  rm -rf "${HOME}/.config/vergil-services/lifecycle.lock" "${HOME}/.lima/services"
  rm -rf "${T_VM}"
  mkdir -p "${ROOT}"
  t_vm_stock_files
}

# line_of <fixed string>: the number of the first log line that contains it.
line_of() { grep -nF -- "$1" "${T_LOG}" | head -n 1 | cut -d: -f1; }

# t_expect_before <first> <second> <description>: both are logged, the first earlier.
t_expect_before() {
  local a b
  a="$(line_of "$1")"
  b="$(line_of "$2")"
  if [ -n "${a}" ] && [ -n "${b}" ] && [ "${a}" -lt "${b}" ]; then t_pass "$3"; else t_fail "$3" "'$1' at line '${a}', '$2' at line '${b}'; log: $(cat "${T_LOG}")"; fi
}

# The record's DATA_DISK owner and mode table: path|uid|gid|mode, relative to /srv/services.
TABLE="
.|0|0|755
forgejo|1000|1000|700
forgejo/data|1000|1000|700
forgejo/conf|1000|1000|700
forgejo/conf/app.ini|1000|1000|600
forgejo/secrets|0|0|711
forgejo/secrets/secret_key|1000|1000|400
forgejo/secrets/internal_token|1000|1000|400
forgejo/secrets/jwt_secret|1000|1000|400
forgejo/secrets/db_password|999|999|400
forgejo/secrets/runner_secret|0|0|400
postgres|999|999|700
"

# expected_chown / expected_chmod: what the table says, as the stubs log it.
expected_chown() {
  local rel uid gid mode
  while IFS='|' read -r rel uid gid mode; do
    [ -n "${rel}" ] || continue
    if [ "${rel}" = "." ]; then echo "chown ${uid}:${gid} ${ROOT}"; else echo "chown ${uid}:${gid} ${ROOT}/${rel}"; fi
  done <<<"${TABLE}" | sort
}
expected_modes() {
  local rel uid gid mode
  while IFS='|' read -r rel uid gid mode; do
    [ -n "${rel}" ] || continue
    if [ "${rel}" = "." ]; then echo "${ROOT} ${mode}"; else echo "${ROOT}/${rel} ${mode}"; fi
  done <<<"${TABLE}" | sort
}
logged_chown() { grep '^chown ' "${T_LOG}" | sort; }
# logged_modes: each chmod's path and its mode as an octal number without leading zeros.
logged_modes() {
  grep '^chmod ' "${T_LOG}" | while read -r _ mode path; do printf '%s %s\n' "${path}" "$(printf '%o' "$((8#${mode}))")"; done | sort
}

secret() { cat "${SECRETS}/$1"; }
snapshot() { (cd "${ROOT}" && find . -type f -exec shasum -a 256 {} + | sort); }

# --- a first bootstrap: no disk, no active-disk file, no instance ---
reset_state
t_run "'${SVC}' bootstrap"
t_expect_rc 0 "bootstrap on a fresh host succeeds"
t_expect_eq "$(cat "${HOME}/.config/vergil-services/active-disk")" "services-data" "bootstrap records SERVICES_DATA_DISK as the active disk"
t_expect_log "limactl disk create services-data --size 256GiB --format raw" "bootstrap creates the disk at the configured size, raw"
t_expect_log "tmutil addexclusion ${DISKDIR}" "bootstrap excludes the new disk from Time Machine"
t_expect_before "limactl disk create" "tmutil addexclusion" "the disk is created before it is excluded"
t_expect_before "tmutil addexclusion" "limactl start" "the disk is excluded before the VM starts"
t_expect_before "limactl create" "limactl start" "the VM is created before it starts"
t_expect_before "limactl start" "blkid -p" "the VM starts before the disk is probed"
t_expect_before "blkid -p ${DEV}" "mkfs.ext4" "blkid -p runs before mkfs"
t_expect_log "mkfs.ext4 -q -L services-data -E assume_storage_prezeroed=1 ${DEV}" "the disk is formatted with the record's command on the by-path device"
t_expect_before "chattr +i ${ROOT}" "mount " "the empty mountpoint is made immutable before the mount"
t_expect_before "mkfs.ext4" "mount " "the disk is formatted before it is mounted"
t_expect_log "mount ${ROOT}" "the disk is mounted at /srv/services"

for d in forgejo/data forgejo/conf forgejo/secrets postgres; do
  t_expect_test "bootstrap creates ${d}" -d "${ROOT}/${d}"
done
for f in secret_key internal_token jwt_secret runner_secret db_password; do
  t_expect_test "bootstrap creates the secret ${f}" -s "${SECRETS}/${f}"
done
t_expect_eq "$(wc -c <"${SECRETS}/runner_secret" | tr -d ' ')" "40" "the runner secret file is 40 bytes: 40 hex characters, no newline"
t_expect_eq "$(wc -c <"${SECRETS}/db_password" | tr -d ' ')" "48" "the database password file is 48 bytes: 48 hex characters, no newline"
for f in secret_key internal_token jwt_secret runner_secret db_password; do
  t_expect_eq "$(tail -c 1 "${SECRETS}/${f}" | wc -l | tr -d ' ')" "0" "bootstrap writes ${f} with no trailing newline"
done
t_expect_log "openssl rand -hex 20" "the runner secret comes from openssl rand -hex 20"
t_expect_log "openssl rand -hex 24" "the database password comes from openssl rand -hex 24"
for name in SECRET_KEY INTERNAL_TOKEN JWT_SECRET; do
  t_expect_log "nerdctl run --rm ${FORGEJO_IMAGE} forgejo generate secret ${name}" "${name} comes from a one-shot nerdctl run --rm of the pinned image"
done
t_expect_no_log "nerdctl exec" "bootstrap calls no forgejo_exec: no Forgejo container runs yet"

# the secrets are never printed, never an argument, and the five differ
leak=0
for f in secret_key internal_token jwt_secret runner_secret db_password; do
  v="$(secret "${f}")"
  if [[ "${T_OUT}" == *"${v}"* ]] || grep -qF -- "${v}" "${T_LOG}"; then leak=1; fi
done
t_expect_eq "${leak}" "0" "no secret reaches bootstrap's output or any command's arguments"
t_expect_eq "$(for f in secret_key internal_token jwt_secret runner_secret db_password; do secret "${f}"; echo; done | sort -u | wc -l | tr -d ' ')" "5" "the five secrets are different"

# app.ini: the pinned keys, the port, the password from db_password (Review focus 17)
INI="${ROOT}/forgejo/conf/app.ini"
t_expect_test "bootstrap renders app.ini" -s "${INI}"
t_expect_eq "$(grep -c '@@' "${INI}")" "0" "no placeholder is left in app.ini"
for line in "DISABLE_REGISTRATION = true" "REQUIRE_SIGNIN_VIEW = true" "FORCE_PRIVATE = false" "DEFAULT_PRIVATE = public" "HTTP_PORT = 3300" \
  "ROOT_URL = http://forge.home.arpa:3300/" "DOMAIN = forge.home.arpa" "INSTALL_LOCK = true" "DB_TYPE = postgres" "WORK_PATH = /var/lib/gitea"; do
  t_expect_eq "$(grep -cxF "${line}" "${INI}")" "1" "app.ini has '${line}'"
done
t_expect_eq "$(grep -cxF "PASSWD = $(secret db_password)" "${INI}")" "1" "app.ini's database password is db_password"
t_expect_eq "$(grep -c 'MERMAID_MAX_SOURCE_CHARACTERS = ' "${INI}")" "1" "app.ini sets the Mermaid source size"
t_expect_eq "$(stat -f %Lp "${INI}")" "600" "app.ini is mode 0600"
t_expect_eq "$(grep -c 'SECRET_KEY_URI = file:/run/forgejo-secrets/secret_key' "${INI}")" "1" "app.ini reads SECRET_KEY from a file"

# the owners and modes: bootstrap calls apply_ownership, which sets exactly the record's table
t_expect_eq "$(logged_chown)" "$(expected_chown)" "bootstrap sets exactly the record's owners (apply_ownership)"
t_expect_eq "$(logged_modes)" "$(expected_modes)" "bootstrap sets exactly the record's modes (apply_ownership)"
t_expect_eq "$(grep -c -e ' -R ' -e ' -R$' "${T_LOG}")" "0" "no chown or chmod is recursive"
for f in secret_key internal_token jwt_secret runner_secret db_password; do
  t_expect_eq "$(stat -f %Lp "${SECRETS}/${f}")" "400" "${f} is mode 0400"
done

# --- apply_ownership by itself ---
: >"${T_LOG}"
t_run "${FORGE_LIBS}; apply_ownership"
t_expect_rc 0 "apply_ownership succeeds"
t_expect_eq "$(logged_chown)" "$(expected_chown)" "apply_ownership chowns exactly the paths and owners of the table"
t_expect_eq "$(logged_modes)" "$(expected_modes)" "apply_ownership chmods exactly the paths and modes of the table"
t_expect_no_log "limactl shell services -- sudo chown" "apply_ownership runs its commands as one script, never one VM call each"

# --- bootstrap again against the data it made (Review focus 2 and 12) ---
before="$(snapshot)"
echo 0 >"${T_STATE}/blkid_rc"
: >"${T_LOG}"
t_run "'${SVC}' bootstrap"
t_expect_rc 1 "a second bootstrap exits 1"
t_expect_out "the data disk services-data already carries a file system; bootstrap creates new data only" "it says the disk already carries a file system"
t_expect_no_log "mkfs" "it runs no mkfs"
t_expect_no_log "nerdctl run" "it generates nothing"
t_expect_eq "$(snapshot)" "${before}" "it changes no file"

# --- a disk that carries a file system, whatever is on it (Review focus 12) ---
reset_state
echo 0 >"${T_STATE}/blkid_rc"
t_run "'${SVC}' bootstrap"
t_expect_rc 1 "bootstrap exits 1 when blkid finds a signature"
t_expect_out "the data disk services-data already carries a file system; bootstrap creates new data only" "it names the disk and the refusal"
t_expect_log "blkid -p ${DEV}" "it probed the disk"
t_expect_no_log "mkfs" "it runs no mkfs"
t_expect_no_log "mount " "it mounts nothing"
t_expect_test "it writes no forgejo/ directory" ! -e "${ROOT}/forgejo"
t_expect_test "it writes no postgres/ directory" ! -e "${ROOT}/postgres"

reset_state
echo 1 >"${T_STATE}/blkid_rc"
t_run "'${SVC}' bootstrap"
t_expect_rc 1 "bootstrap exits 1 on any other blkid exit"
t_expect_out "blkid" "it names blkid"
t_expect_no_log "mkfs" "it formats nothing after an unexpected blkid exit"
t_expect_test "it writes nothing after an unexpected blkid exit" ! -e "${ROOT}/forgejo"

# secrets already on a blank-looking disk: refused, naming the directory, nothing generated
reset_state
mkdir -p "${SECRETS}"
echo keep >"${SECRETS}/db_password"
t_run "'${SVC}' bootstrap"
t_expect_rc 1 "bootstrap refuses when forgejo/secrets already exists"
t_expect_out "${SECRETS}" "it names the existing secrets directory"
t_expect_no_log "nerdctl run" "it generates nothing"
t_expect_eq "$(cat "${SECRETS}/db_password")" "keep" "it overwrites no secret"

# --- a failure while generating leaves no half-made secret and no app.ini ---
reset_state
: >"${T_STATE}/nerdctl_fail"
t_run "'${SVC}' bootstrap"
t_expect_rc 1 "bootstrap exits 1 when the secret generator fails"
t_expect_test "no app.ini is written" ! -e "${ROOT}/forgejo/conf/app.ini"
t_expect_eq "$(find "${ROOT}" -type f -empty 2>/dev/null | wc -l | tr -d ' ')" "0" "no empty secret file is left"
t_expect_no_log "chown" "ownership is applied only to a complete data set"

# --- the active-disk file, the configured names and sizes ---
reset_state
t_write_config "SERVICES_DATA_DISK=other-disk" "SERVICES_DATA_DISK_SIZE=64GiB"
t_run "'${SVC}' bootstrap"
t_expect_rc 0 "bootstrap with a configured disk name and size succeeds"
t_expect_log "limactl disk create other-disk --size 64GiB --format raw" "bootstrap creates the configured disk at the configured size"
t_expect_eq "$(cat "${HOME}/.config/vergil-services/active-disk")" "other-disk" "the active disk is the configured one"
t_expect_log "mkfs.ext4 -q -L other-disk" "the file system's label is the disk's name"

reset_state
t_write_config "SERVICES_DATA_DISK=a-disk-name-over-sixteen"
t_run "'${SVC}' bootstrap"
t_expect_rc 1 "bootstrap refuses a disk name too long for an ext4 label"
t_expect_out "16 characters" "it names the 16-character limit"
t_expect_no_log "limactl" "it touches no VM and no disk"

# with an active-disk file naming another disk, bootstrap acts on that disk and leaves the file
reset_state
t_disk services-data-r1
echo "${HOME}/.lima/_disks/services-data-r1" >>"${T_STATE}/excluded"
t_run "${LIBS}; active_disk_set services-data-r1"
t_run "'${SVC}' bootstrap"
t_expect_rc 0 "bootstrap on an existing active disk succeeds"
t_expect_eq "$(cat "${HOME}/.config/vergil-services/active-disk")" "services-data-r1" "the active-disk file is left as it is"
t_expect_no_log "limactl disk create" "no disk is created"
t_expect_no_log "addexclusion" "an existing disk is checked, not re-excluded"
t_expect_log "tmutil isexcluded ${HOME}/.lima/_disks/services-data-r1" "the existing disk's exclusion is checked"
t_expect_log "mkfs.ext4 -q -L services-data-r1" "the active disk is the one formatted"
if grep -q '^ *- name: "services-data-r1"$' "${T_STATE}/created.yaml"; then t_pass "the VM is created with the active disk attached"; else t_fail "the VM is created with the active disk attached" "$(cat "${T_STATE}/created.yaml")"; fi

reset_state
t_disk services-data
t_run "${LIBS}; active_disk_set services-data"
t_run "'${SVC}' bootstrap"
t_expect_rc 1 "bootstrap refuses an existing disk that Time Machine includes"
t_expect_out "bin/services exclude-disk" "it names bin/services exclude-disk"
t_expect_no_log "limactl start" "it starts no VM"
t_expect_no_log "mkfs" "it formats nothing"

reset_state
t_disk services-data
t_disk services-data-r1
echo "${DISKDIR}" >>"${T_STATE}/excluded"
echo "${HOME}/.lima/_disks/services-data-r1" >>"${T_STATE}/excluded"
t_run "${LIBS}; active_disk_set services-data-r1"
t_instances services Stopped services-data
t_run "'${SVC}' bootstrap"
t_expect_rc 1 "bootstrap refuses an instance with another disk attached"
t_expect_out "bin/services rebuild" "it names bin/services rebuild"
t_expect_no_log "mkfs" "it formats nothing"

# --- the lifecycle lock ---
reset_state
mkdir -p "${HOME}/.config/vergil-services/lifecycle.lock"
printf 'command=backup\npid=%s\nboot=%s\n' "$$" "${T_BOOT_SEC}" >"${HOME}/.config/vergil-services/lifecycle.lock/holder"
t_run "'${SVC}' bootstrap"
t_expect_rc 1 "bootstrap refuses while another command holds the lifecycle lock"
t_expect_out "backup" "it names the holder"
t_expect_no_log "limactl" "it touches nothing"
rm -rf "${HOME}/.config/vergil-services/lifecycle.lock"

# --- up after bootstrap starts the stack (Review focus 6); down stops it first ---
reset_state
t_run "'${SVC}' bootstrap"
t_expect_rc 0 "bootstrap for the up and down checks succeeds"
printf 'p%s\ncjlimactl\n' "${T_HA_PID}" >"${T_STATE}/lsof.out"
# the forge networks as nerdctl lists and inspects them once the stack has created them, on the pinned subnets
printf 'bridge\nforgejo_forge-front\nforgejo_forge-internal\nhost\nnone\n' >"${T_STATE}/networks"
echo '[{"Name":"forgejo_forge-internal","IPAM":{"Config":[{"Subnet":"10.4.1.0/24"}]}},{"Name":"forgejo_forge-front","IPAM":{"Config":[{"Subnet":"10.4.2.0/24","Gateway":"10.4.2.1"}]}}]' >"${T_STATE}/network-inspect.json"
: >"${T_LOG}"
t_run "'${SVC}' up"
t_expect_rc 0 "up after bootstrap succeeds"
t_expect_log "nerdctl compose" "up starts the stack"
t_expect_log " up -d" "the stack starts detached"
t_expect_log "sudo nerdctl network inspect forgejo_forge-internal forgejo_forge-front" "up reads the live subnets of both forge networks"
t_expect_eq "$(grep -cxF "FORGE_INTERNAL_NET=10.4.1.0/24" "${STACK}/compose.env")" "1" "compose.env carries FORGE_INTERNAL_NET"
t_expect_eq "$(grep -cxF "FORGE_FRONT_NET=10.4.2.0/24" "${STACK}/compose.env")" "1" "compose.env carries FORGE_FRONT_NET"

# up refuses, before it starts the stack, a forge network whose live subnet is not the defined one
echo '[{"Name":"forgejo_forge-internal","IPAM":{"Config":[{"Subnet":"10.4.7.0/24"}]}},{"Name":"forgejo_forge-front","IPAM":{"Config":[{"Subnet":"10.4.2.0/24","Gateway":"10.4.2.1"}]}}]' >"${T_STATE}/network-inspect.json"
: >"${T_LOG}"
t_run "'${SVC}' up"
t_expect_rc 1 "up exits 1 when the live forge-internal subnet differs from FORGE_INTERNAL_NET"
t_expect_out "10.4.7.0/24" "up names the live subnet"
t_expect_out "10.4.1.0/24" "up names the defined subnet"
t_expect_no_log " up -d" "up starts no stack on a subnet mismatch"
echo '[{"Name":"forgejo_forge-internal","IPAM":{"Config":[{"Subnet":"10.4.1.0/24"}]}},{"Name":"forgejo_forge-front","IPAM":{"Config":[{"Subnet":"10.4.2.0/24","Gateway":"10.4.2.1"}]}}]' >"${T_STATE}/network-inspect.json"
: >"${T_LOG}"
t_run "'${SVC}' up"
t_expect_rc 0 "up succeeds again once the live subnets match"
t_expect_log " up -d" "the stack starts once the subnets match"
rm -f "${T_STATE}/networks" "${T_STATE}/network-inspect.json"
t_expect_eq "$(cmp -s "${T_ROOT}/services/forgejo/compose.yaml" "${STACK}/compose.yaml" && echo same)" "same" "up puts the repository's compose.yaml in the VM"
t_expect_eq "$(grep -cxF "FORGEJO_IMAGE=${FORGEJO_IMAGE}" "${STACK}/compose.env")" "1" "compose.env carries the pinned Forgejo image"
t_expect_eq "$(grep -cxF "POSTGRES_IMAGE=$(sed -n 's/^POSTGRES_IMAGE=//p' "${VERSIONS}")" "${STACK}/compose.env")" "1" "compose.env carries the pinned Postgres image"
t_expect_eq "$(grep -cxF "FORGE_PORT=3300" "${STACK}/compose.env")" "1" "compose.env carries FORGE_PORT"
t_expect_eq "$(grep -cxF "SERVICES_ADDRESS=192.168.104.1" "${STACK}/compose.env")" "1" "compose.env carries SERVICES_ADDRESS"
t_expect_eq "$(grep -ci 'password\|secret' "${STACK}/compose.env")" "0" "compose.env carries no secret"

: >"${T_LOG}"
t_run "'${SVC}' down"
t_expect_rc 0 "down after up succeeds"
t_expect_before "nerdctl compose" "limactl stop" "down stops the stack before it stops the VM"
t_expect_log " stop" "the stack is stopped, not removed"

# up with a VM but no data: starts the VM only
reset_state
t_disk services-data
echo "${DISKDIR}" >>"${T_STATE}/excluded"
t_run "${LIBS}; active_disk_set services-data"
t_instances services Stopped services-data
t_run "'${SVC}' up"
t_expect_rc 0 "up on a disk with no app.ini succeeds"
t_expect_out "bootstrap" "it says bootstrap comes next"
t_expect_no_log "nerdctl compose" "it starts no stack"

# --- forgejo_exec ---
reset_state
: >"${T_LOG}"
t_run "${FORGE_LIBS}; forgejo_exec admin user list"
t_expect_rc 0 "forgejo_exec succeeds"
t_expect_log "nerdctl exec" "forgejo_exec runs nerdctl exec"
t_expect_log "forgejo admin user list" "it runs forgejo with the arguments it was given"

# --- app-ini-sync (issue 103): an app.ini that predates a template change ---
# secrets_snapshot: the hash of every file under forgejo/secrets, so a change to any secret shows.
secrets_snapshot() { (cd "${SECRETS}" && find . -type f -exec shasum -a 256 {} + | sort); }

# old_app_ini: rewrite the disk's app.ini as an older template left it: FORCE_PRIVATE true, no
# [markup] section, and a stale [legacy] section. The PASSWD line stays the disk's own password.
old_app_ini() {
  sed -e 's/^FORCE_PRIVATE = false$/FORCE_PRIVATE = true/' -e '/^\[markup\]$/d' -e '/^MERMAID_MAX_SOURCE_CHARACTERS = /d' "${INI}" >"${T_TMP}/old.ini"
  { cat "${T_TMP}/old.ini"; printf '\n[legacy]\nOLD_KEY = gone\n'; } >"${INI}"
}

reset_state
t_run "'${SVC}' bootstrap"
t_expect_rc 0 "bootstrap for the app-ini-sync checks succeeds"
DBPW="$(secret db_password)"
old_app_ini
SECRETS_BEFORE="$(secrets_snapshot)"
: >"${T_LOG}"
t_run "'${SVC}' app-ini-sync"
t_expect_rc 0 "app-ini-sync brings an older app.ini into line and exits 0"
t_expect_out "changed [repository] FORCE_PRIVATE: true -> false" "it reports the changed key by section and key"
t_expect_out "added [markup] MERMAID_MAX_SOURCE_CHARACTERS = 100000" "it reports the added key with its new value"
t_expect_out "removed [legacy] OLD_KEY (was gone)" "it reports the removed key with its old value"
t_expect_out "app-ini-sync: 1 added, 1 changed, 1 removed" "it ends with the summary of the three counts"
t_expect_no_out "PASSWD" "a PASSWD that is the same in both files is not reported"
# the vm-exec stub moves every /srv/services in the script it runs, the template's header comment
# included, so the expected file takes the same move; the VM itself does no such thing.
t_expect_eq "$(sed -e 's/@@FORGE_PORT@@/3300/g' -e "s/@@DB_PASSWD@@/${DBPW}/" -e "s#/srv/services#${T_VM}/srv/services#g" "${T_ROOT}/services/forgejo/app.ini.tmpl" | cmp -s - "${INI}" && echo same)" "same" "app.ini is exactly the template, FORGE_PORT and the disk's db_password filled in"
t_expect_eq "$(secrets_snapshot)" "${SECRETS_BEFORE}" "every file under forgejo/secrets is byte-for-byte unchanged"
t_expect_eq "$(stat -f %Lp "${INI}")" "600" "app.ini is still mode 0600"
t_expect_log "chown 1000:1000 ${ROOT}/forgejo/conf/app.ini.new." "the new file is handed to 1000:1000 before it replaces app.ini"
leftover=0
for tmp_ini in "${ROOT}"/forgejo/conf/app.ini.new.*; do [ -e "${tmp_ini}" ] && leftover=$((leftover + 1)); done
t_expect_eq "${leftover}" "0" "no temporary file is left beside app.ini"
leak=0
[[ "${T_OUT}" == *"${DBPW}"* ]] && leak=1
grep -qF -- "${DBPW}" "${T_LOG}" && leak=1
t_expect_eq "${leak}" "0" "the database password reaches no output and no command's arguments"
t_expect_before "sudo nerdctl restart forgejo" "/api/healthz" "the forge is restarted before its health check is read"
t_expect_out "restarted forgejo: it passes its health check" "it reports the restart and the passing health check"

# a second run: nothing differs, so nothing is written and nothing restarts
cp "${INI}" "${T_TMP}/ini.before"
: >"${T_LOG}"
t_run "'${SVC}' app-ini-sync"
t_expect_rc 0 "a second app-ini-sync succeeds"
t_expect_out "app.ini: in line with the template; no change" "a second run reports no change"
t_expect_eq "$(cmp -s "${T_TMP}/ini.before" "${INI}" && echo same)" "same" "a second run leaves app.ini as it was"
t_expect_no_log "app.ini.new" "a second run writes no temporary file"
t_expect_no_log "nerdctl restart" "a second run restarts nothing"

# a sync straight after a bootstrap finds no difference, WORK_PATH included, and restarts nothing
reset_state
t_run "'${SVC}' bootstrap"
t_expect_rc 0 "bootstrap for the sync-after-bootstrap check succeeds"
: >"${T_LOG}"
t_run "'${SVC}' app-ini-sync"
t_expect_rc 0 "app-ini-sync straight after a bootstrap succeeds"
t_expect_out "app.ini: in line with the template; no change" "a sync straight after a bootstrap reports no change"
t_expect_no_log "nerdctl restart" "a sync straight after a bootstrap restarts nothing"

# an app.ini in which the forge has written WORK_PATH back: the key sits above the first section, as
# the forge leaves it, and the disk was bootstrapped before the template carried the key. The sync
# finds no difference, rewrites nothing and restarts nothing; a second run agrees.
reset_state
t_run "'${SVC}' bootstrap"
t_expect_rc 0 "bootstrap for the forge-written WORK_PATH check succeeds"
{ printf 'WORK_PATH = /var/lib/gitea\n'; sed -e '/^WORK_PATH = /d' "${INI}"; } >"${T_TMP}/forge-written.ini"
cat "${T_TMP}/forge-written.ini" >"${INI}"
cp "${INI}" "${T_TMP}/ini.forge-written"
: >"${T_LOG}"
t_run "'${SVC}' app-ini-sync"
t_expect_rc 0 "app-ini-sync on an app.ini the forge wrote WORK_PATH into succeeds"
t_expect_out "app.ini: in line with the template; no change" "an app.ini the forge wrote WORK_PATH into reports no change"
t_expect_no_out "WORK_PATH" "no WORK_PATH line is reported"
t_expect_eq "$(cmp -s "${T_TMP}/ini.forge-written" "${INI}" && echo same)" "same" "app.ini is left as the forge wrote it"
t_expect_no_log "app.ini.new" "no temporary file is written"
t_expect_no_log "nerdctl restart" "the forge is not restarted"
t_run "'${SVC}' app-ini-sync"
t_expect_out "app.ini: in line with the template; no change" "a second run on that app.ini reports no change"
t_expect_no_log "nerdctl restart" "a second run on that app.ini restarts nothing"

# a changed PASSWD is reported with both values withheld; nothing of either value is printed
reset_state
t_run "'${SVC}' bootstrap"
t_expect_rc 0 "bootstrap for the changed-PASSWD check succeeds"
DBPW="$(secret db_password)"
sed -e 's/^PASSWD = .*/PASSWD = stale-password-text/' "${INI}" >"${T_TMP}/stale.ini"
cat "${T_TMP}/stale.ini" >"${INI}"
: >"${T_LOG}"
t_run "'${SVC}' app-ini-sync"
t_expect_rc 0 "app-ini-sync with a stale PASSWD succeeds"
t_expect_out "changed [database] PASSWD: (value withheld) -> (value withheld)" "a changed PASSWD is reported with its values withheld"
t_expect_no_out "stale-password-text" "the stale PASSWD value is not printed"
t_expect_no_out "${DBPW}" "the disk's PASSWD value is not printed"
t_expect_eq "$(grep -cxF "PASSWD = ${DBPW}" "${INI}")" "1" "the stale PASSWD is replaced by the disk's db_password"

# a forge that does not pass its health check after the restart: named, bounded and exit 1
reset_state
t_run "'${SVC}' bootstrap"
t_expect_rc 0 "bootstrap for the failing-health check succeeds"
old_app_ini
: >"${T_STATE}/healthz.fail"
t_run "source '${SVC}'; APP_INI_SYNC_HEALTH_TIMEOUT=2; APP_INI_SYNC_HEALTH_INTERVAL=1; main app-ini-sync"
t_expect_rc 1 "app-ini-sync exits 1 when the forge never passes its health check"
t_expect_out "did not pass its health check within 2 s" "it names the bound and the failed health check"
t_expect_eq "$(grep -cxF "FORCE_PRIVATE = false" "${INI}")" "1" "the rewritten app.ini is kept: the forge is what failed"
rm -f "${T_STATE}/healthz.fail"

# a forge that is down: app.ini is written, nothing is restarted, and the next up takes it
reset_state
t_run "'${SVC}' bootstrap"
t_expect_rc 0 "bootstrap for the stopped-forge check succeeds"
old_app_ini
echo '[{"State":{"Running":false,"Status":"exited"}}]' >"${T_STATE}/state-forgejo.json"
: >"${T_LOG}"
t_run "'${SVC}' app-ini-sync"
t_expect_rc 0 "app-ini-sync with the forge down succeeds"
t_expect_out "takes effect at the next bin/services up" "it says the new app.ini takes effect at the next up"
t_expect_no_log "nerdctl restart" "it restarts no container that is not running"
t_expect_eq "$(grep -cxF "FORCE_PRIVATE = false" "${INI}")" "1" "app.ini is rewritten with the forge down"
rm -f "${T_STATE}/state-forgejo.json"

# refusals: the VM not running, no app.ini, no db_password, the lock held, an argument given
reset_state
t_run "'${SVC}' bootstrap"
t_expect_rc 0 "bootstrap for the refusal checks succeeds"
t_instances services Stopped services-data
: >"${T_LOG}"
t_run "'${SVC}' app-ini-sync"
t_expect_rc 1 "app-ini-sync refuses while the VM is not running"
t_expect_out "not Running" "it names the VM's state"
t_expect_no_log "nerdctl restart" "it restarts nothing"

reset_state
t_run "'${SVC}' bootstrap"
t_expect_rc 0 "bootstrap for the no-app.ini check succeeds"
rm -f "${INI}"
t_run "'${SVC}' app-ini-sync"
t_expect_rc 1 "app-ini-sync refuses a disk with no app.ini"
t_expect_out "does not exist; run bin/services bootstrap first" "it says to run bootstrap first"
t_expect_test "it writes no app.ini" ! -e "${INI}"

reset_state
t_run "'${SVC}' bootstrap"
t_expect_rc 0 "bootstrap for the no-db_password check succeeds"
rm -f "${SECRETS}/db_password"
t_run "'${SVC}' app-ini-sync"
t_expect_rc 1 "app-ini-sync refuses a disk with no db_password"
t_expect_out "db_password does not exist" "it names the missing secret"

reset_state
mkdir -p "${HOME}/.config/vergil-services/lifecycle.lock"
printf 'command=backup\npid=%s\nboot=%s\n' "$$" "${T_BOOT_SEC}" >"${HOME}/.config/vergil-services/lifecycle.lock/holder"
t_run "'${SVC}' app-ini-sync"
t_expect_rc 1 "app-ini-sync refuses while another command holds the lifecycle lock"
t_expect_out "backup" "it names the holder"
rm -rf "${HOME}/.config/vergil-services/lifecycle.lock"

reset_state
t_run "'${SVC}' app-ini-sync extra"
t_expect_rc 2 "app-ini-sync given an argument is a usage error"
t_expect_out "takes no arguments" "it says app-ini-sync takes no arguments"

# --- the default route (issue 119): Forgejo's only default route goes via forge-front, in either order ---
# The namespaces are the nsenter stub's (tests/lib/macos-stubs.sh): Forgejo's is pid 4242, Postgres's 4243.
ROUTES="${T_STATE}/netns/4242/routes"
netns_reset() {
  rm -rf "${T_STATE}/netns" "${T_STATE}/route_del_fail" "${T_STATE}/network-inspect.json" "${T_STATE}/state-forgejo.json"
  : >"${T_LOG}"
}
# set_routes <route line>...: Forgejo's default routes, in the order the kernel lists them.
set_routes() {
  mkdir -p "${T_STATE}/netns/4242"
  printf '%s\n' "$@" >"${ROUTES}"
}

netns_reset
set_routes "default via 10.4.1.1 dev eth0" "default via 10.4.2.1 dev eth1"
t_run "${FORGE_LIBS}; forgejo_pin_routes"
t_expect_rc 0 "the pin succeeds with the internal route listed first"
t_expect_eq "$(cat "${ROUTES}")" "default via 10.4.2.1 dev eth1" "the front route is the only default route afterwards"
t_expect_log "nsenter -t 4242 -n ip -4 route del default via 10.4.1.1 dev eth0" "the internal route is deleted in Forgejo's namespace"
t_expect_out "forgejo: its only default route is via 10.4.2.1" "the pin says what it left"

netns_reset
set_routes "default via 10.4.2.1 dev eth0" "default via 10.4.1.1 dev eth1"
t_run "${FORGE_LIBS}; forgejo_pin_routes"
t_expect_rc 0 "the pin succeeds with the front route listed first, on eth0 (the devices swapped)"
t_expect_eq "$(cat "${ROUTES}")" "default via 10.4.2.1 dev eth0" "the front route on eth0 is the only default route afterwards"
t_expect_log "route del default via 10.4.1.1 dev eth1" "the internal route, on eth1, is the one deleted"

netns_reset
set_routes "default via 10.4.2.1 dev eth1"
t_run "${FORGE_LIBS}; forgejo_pin_routes"
t_expect_rc 0 "the pin succeeds again when Forgejo is already pinned"
t_expect_no_log "route del" "an already pinned Forgejo has no route deleted"

netns_reset
set_routes "default via 10.4.1.1 dev eth0"
t_run "${FORGE_LIBS}; forgejo_pin_routes"
t_expect_rc 1 "the pin fails when no default route goes via the front gateway"
t_expect_out "no default route via the forge-front gateway 10.4.2.1" "the failure names the missing front route"
t_expect_out "default via 10.4.1.1 dev eth0" "the failure names the route found"
t_expect_no_log "route del" "the pin deletes nothing when no route goes via the front gateway"
t_expect_eq "$(cat "${ROUTES}")" "default via 10.4.1.1 dev eth0" "the internal route is left as it was"

netns_reset
set_routes
: >"${ROUTES}"
t_run "${FORGE_LIBS}; forgejo_pin_routes"
t_expect_rc 1 "the pin fails when Forgejo has no default route at all"
t_expect_out "its default routes: none" "the failure says there are none"

netns_reset
set_routes "default via 10.4.1.1 dev eth0" "default via 10.4.2.1 dev eth1"
: >"${T_STATE}/route_del_fail"
t_run "${FORGE_LIBS}; forgejo_pin_routes"
t_expect_rc 1 "the pin fails loudly when a delete fails"
t_expect_out "cannot delete the default route via 10.4.1.1 dev eth0" "the failure names the route it could not delete"
t_expect_eq "$(wc -l <"${ROUTES}" | tr -d ' ')" "2" "the routes are left as they were when the delete failed"

netns_reset
set_routes "default via 10.4.1.1 dev eth0" "default via 10.4.2.1 dev eth1"
mkdir -p "${T_STATE}/netns/4243"
printf 'default via 10.4.1.1 dev eth0\n' >"${T_STATE}/netns/4243/routes"
t_run "${FORGE_LIBS}; forgejo_pin_routes"
t_expect_rc 0 "the pin succeeds alongside Postgres"
t_expect_no_log "nsenter -t 4243" "Postgres's namespace is not touched"
t_expect_eq "$(cat "${T_STATE}/netns/4243/routes")" "default via 10.4.1.1 dev eth0" "Postgres keeps its route through forge-internal"

netns_reset
set_routes "default via 10.4.1.1 dev eth0" "default via 10.4.2.1 dev eth1"
echo '[{"Name":"forgejo_forge-internal","IPAM":{"Config":[{"Subnet":"10.4.1.0/24"}]}},{"Name":"forgejo_forge-front","IPAM":{"Config":[{"Subnet":"10.4.2.0/24"}]}}]' >"${T_STATE}/network-inspect.json"
t_run "${FORGE_LIBS}; forgejo_pin_routes"
t_expect_rc 1 "the pin fails when forgejo_forge-front has no gateway"
t_expect_out "has 0 gateways, not one" "the failure names the missing gateway"
t_expect_no_log "route del" "the pin deletes nothing without the front gateway"

netns_reset
echo '[{"State":{"Running":false,"Status":"exited"}}]' >"${T_STATE}/state-forgejo.json"
t_run "${FORGE_LIBS}; forgejo_pin_routes"
t_expect_rc 1 "the pin fails when Forgejo is not running"
t_expect_out "is not running" "the failure says Forgejo is not running"

# up pins the route too: a start that lists the internal route first ends with the front route alone
reset_state
t_run "'${SVC}' bootstrap"
t_expect_rc 0 "bootstrap for the route checks succeeds"
printf 'p%s\ncjlimactl\n' "${T_HA_PID}" >"${T_STATE}/lsof.out"
netns_reset
printf 'bridge\nforgejo_forge-front\nforgejo_forge-internal\nhost\nnone\n' >"${T_STATE}/networks"
echo '[{"Name":"forgejo_forge-internal","IPAM":{"Config":[{"Subnet":"10.4.1.0/24"}]}},{"Name":"forgejo_forge-front","IPAM":{"Config":[{"Subnet":"10.4.2.0/24","Gateway":"10.4.2.1"}]}}]' >"${T_STATE}/network-inspect.json"
set_routes "default via 10.4.1.1 dev eth0" "default via 10.4.2.1 dev eth1"
t_run "'${SVC}' up"
t_expect_rc 0 "up succeeds with the internal route listed first"
t_expect_eq "$(cat "${ROUTES}")" "default via 10.4.2.1 dev eth1" "up leaves the front route the only default route"
t_expect_before "nerdctl compose" "route del default via 10.4.1.1 dev eth0" "up pins the route after it starts the stack"

# pin-routes: the same step on demand, on a running VM; an argument is a usage error; the dispatcher locks it
set_routes "default via 10.4.1.1 dev eth0" "default via 10.4.2.1 dev eth1"
: >"${T_LOG}"
t_run "'${SVC}' pin-routes"
t_expect_rc 0 "pin-routes pins the running forge's route"
t_expect_eq "$(cat "${ROUTES}")" "default via 10.4.2.1 dev eth1" "pin-routes leaves the front route the only default route"
t_run "'${SVC}' pin-routes extra"
t_expect_rc 2 "pin-routes given an argument is a usage error"
t_expect_out "takes no arguments" "it says pin-routes takes no arguments"
t_run "source '${SVC}'; is_locked_command pin-routes"
t_expect_rc 0 "the dispatcher locks pin-routes"

# app-ini-sync: the restart makes a new namespace, so its route is pinned before the health check is read
reset_state
t_run "'${SVC}' bootstrap"
t_expect_rc 0 "bootstrap for the restart route check succeeds"
old_app_ini
netns_reset
set_routes "default via 10.4.1.1 dev eth0" "default via 10.4.2.1 dev eth1"
t_run "'${SVC}' app-ini-sync"
t_expect_rc 0 "app-ini-sync succeeds when the restarted forge lists the internal route first"
t_expect_before "sudo nerdctl restart forgejo" "route del default via 10.4.1.1 dev eth0" "the forge is restarted before its route is pinned"
t_expect_before "route del default via 10.4.1.1 dev eth0" "/api/healthz" "its route is pinned before its health check is read"
t_expect_eq "$(cat "${ROUTES}")" "default via 10.4.2.1 dev eth1" "after the restart the front route is the only default route"

t_summary

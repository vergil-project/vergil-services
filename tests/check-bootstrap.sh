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
  "ROOT_URL = http://forge.home.arpa:3300/" "DOMAIN = forge.home.arpa" "INSTALL_LOCK = true" "DB_TYPE = postgres"; do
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
echo '[{"Name":"forgejo_forge-internal","IPAM":{"Config":[{"Subnet":"10.4.1.0/24"}]}},{"Name":"forgejo_forge-front","IPAM":{"Config":[{"Subnet":"10.4.2.0/24"}]}}]' >"${T_STATE}/network-inspect.json"
: >"${T_LOG}"
t_run "'${SVC}' up"
t_expect_rc 0 "up after bootstrap succeeds"
t_expect_log "nerdctl compose" "up starts the stack"
t_expect_log " up -d" "the stack starts detached"
t_expect_log "sudo nerdctl network inspect forgejo_forge-internal forgejo_forge-front" "up reads the live subnets of both forge networks"
t_expect_eq "$(grep -cxF "FORGE_INTERNAL_NET=10.4.1.0/24" "${STACK}/compose.env")" "1" "compose.env carries FORGE_INTERNAL_NET"
t_expect_eq "$(grep -cxF "FORGE_FRONT_NET=10.4.2.0/24" "${STACK}/compose.env")" "1" "compose.env carries FORGE_FRONT_NET"

# up refuses, before it starts the stack, a forge network whose live subnet is not the defined one
echo '[{"Name":"forgejo_forge-internal","IPAM":{"Config":[{"Subnet":"10.4.7.0/24"}]}},{"Name":"forgejo_forge-front","IPAM":{"Config":[{"Subnet":"10.4.2.0/24"}]}}]' >"${T_STATE}/network-inspect.json"
: >"${T_LOG}"
t_run "'${SVC}' up"
t_expect_rc 1 "up exits 1 when the live forge-internal subnet differs from FORGE_INTERNAL_NET"
t_expect_out "10.4.7.0/24" "up names the live subnet"
t_expect_out "10.4.1.0/24" "up names the defined subnet"
t_expect_no_log " up -d" "up starts no stack on a subnet mismatch"
echo '[{"Name":"forgejo_forge-internal","IPAM":{"Config":[{"Subnet":"10.4.1.0/24"}]}},{"Name":"forgejo_forge-front","IPAM":{"Config":[{"Subnet":"10.4.2.0/24"}]}}]' >"${T_STATE}/network-inspect.json"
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

t_summary

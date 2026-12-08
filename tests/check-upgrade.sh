#!/usr/bin/env bash
# tests/check-upgrade.sh - bin/services upgrade (plan task 6; Review focus 10; the security
# rule of GHSA-j9q8-j7hv-g8ch: upgrade checks each running image's digest against the pin).
# limactl, tmutil, defaults, nerdctl (in the VM), cp and du are stubs.
set -uo pipefail
# shellcheck source=/dev/null
source "$(dirname "$0")/lib/macos-stubs.sh"

REAL_CP="$(command -v cp)"
export REAL_CP

t_init
t_setup_services
t_stub_defaults

t_stub cp <<'EOF'
echo "cp $*" >>"${T_LOG}"
[ "$#" -eq 2 ] || { echo "cp stub: only the plain 'cp SRC DST' is used; got: $*" >&2; exit 64; }
"${REAL_CP}" "$1" "$2" || exit $?
if [ -e "${T_STATE}/cp_corrupt" ]; then printf 'X' | dd of="$2" bs=1 count=1 conv=notrunc 2>/dev/null; fi
EOF

SVC="${T_ROOT}/bin/services"
SNAPDIR="${HOME}/dev/services-snapshots"
DISKDIR="${HOME}/.lima/_disks/services-data"
VERSIONS="${T_ROOT}/services/forgejo/versions.env"
UP_LIBS="${T_LIBS}; source '${T_ROOT}/lib/forgejo.sh'; source '${T_ROOT}/lib/snapshot.sh'; source '${T_ROOT}/lib/upgrade.sh'"

FORGEJO_PIN="$(sed -n 's/^FORGEJO_IMAGE=//p' "${VERSIONS}")"
POSTGRES_PIN="$(sed -n 's/^POSTGRES_IMAGE=//p' "${VERSIONS}")"
FORGEJO_VERSION="$(printf '%s\n' "${FORGEJO_PIN}" | sed -n 's/^[^:]*:\([0-9][0-9.]*\)-.*/\1/p')"

# running <forgejo image> <postgres image>: what nerdctl reports for the two containers.
running() {
  printf 'c1\nc2\n' >"${T_STATE}/ps"
  printf '[{"Name":"forgejo","Image":"%s"},{"Name":"postgres","Image":"%s"}]\n' "$1" "$2" >"${T_STATE}/inspect.json"
}

# fresh: a healthy, running host with a stack whose containers run the pins.
fresh() {
  : >"${T_LOG}"
  rm -f "${T_STATE}"/cp_corrupt "${T_STATE}"/tm.plist
  rm -rf "${SNAPDIR}" "${HOME}/.config/vergil-services/lifecycle.lock" "${HOME}/.lima/_disks" "${T_VM}/etc/vergil-services"
  : >"${T_STATE}/disks.json"
  t_disk services-data
  printf 'the data disk image' >"${DISKDIR}/datadisk"
  echo "${DISKDIR}" >"${T_STATE}/excluded"
  rm -f "${HOME}/.config/vergil-services/active-disk"
  t_run "${T_LIBS}; active_disk_set services-data"
  t_instances services Running services-data
  echo 5555 >"${HOME}/.lima/services/ha.pid"
  printf 'p5555\ncjlimactl\n' >"${T_STATE}/lsof.out"
  mkdir -p "${T_VM}/etc/vergil-services/forgejo"
  : >"${T_VM}/etc/vergil-services/forgejo/compose.yaml"
  mkdir -p "${T_VM}/srv/services/forgejo/secrets"
  printf "0123456789abcdef0123456789abcdef01234567\n" >"${T_VM}/srv/services/forgejo/secrets/runner_secret"
  touch "${T_STATE}/appini"
  t_tm_plist Encrypted
  running "${FORGEJO_PIN}" "${POSTGRES_PIN}"
  echo "Forgejo version ${FORGEJO_VERSION}+gitea-1.22.0 built with go1.24 : bindata, sqlite" >"${T_STATE}/forgejo_version"
}

ln_of() { grep -nE -- "$1" "${T_LOG}" | head -n 1 | cut -d: -f1 | grep . || echo 0; }
before() {
  local a b
  a="$(ln_of "$1")"
  b="$(ln_of "$2")"
  if [ "${a}" -gt 0 ] && [ "${b}" -gt "${a}" ]; then t_pass "$3"; else t_fail "$3" "'$1' at line ${a}, '$2' at line ${b}; log: $(cat "${T_LOG}")"; fi
}
snapshots() { (cd "${SNAPDIR}" 2>/dev/null && for d in */; do [ -d "${d}" ] && echo "${d%/}"; done); }
pins_hash() { shasum -a 256 "${VERSIONS}" | cut -d ' ' -f 1; }
PINS="$(pins_hash)"

# ===== the happy path =====
fresh
t_run "'${SVC}' upgrade"
t_expect_rc 0 "upgrade of a healthy host succeeds"
SNAP="$(snapshots | head -n 1)"
t_expect_eq "$(snapshots | wc -l | tr -d ' ')" "1" "upgrade took one snapshot first"
t_expect_eq "$(grep -c '^pre-upgrade=yes$' "${SNAPDIR}/${SNAP}/manifest.txt")" "1" "...a pre-upgrade snapshot"
t_expect_eq "$(grep -c '^verified ' "${SNAPDIR}/${SNAP}/status")" "1" "...which verify passed"
before "^cp ${DISKDIR}/datadisk" "nerdctl compose .* up" "upgrade backs up before it starts anything on the pinned images"
before "limactl stop services" "limactl start" "the VM is stopped for the backup and started again by upgrade"
t_expect_eq "$(sed -n 's/^FORGEJO_IMAGE=//p' "${T_VM}/etc/vergil-services/forgejo/compose.env")" "${FORGEJO_PIN}" "upgrade starts the stack on the Forgejo image versions.env pins"
t_expect_eq "$(sed -n 's/^POSTGRES_IMAGE=//p' "${T_VM}/etc/vergil-services/forgejo/compose.env")" "${POSTGRES_PIN}" "...and the Postgres image it pins"
t_expect_log "nerdctl exec forgejo forgejo --version" "upgrade reads the running Forgejo version"
t_expect_eq "$(grep -c '^upgrade-succeeded ' "${SNAPDIR}/${SNAP}/status")" "1" "a successful upgrade is recorded in the pre-upgrade snapshot's status, which releases it to prune"
t_expect_eq "$(pins_hash)" "${PINS}" "upgrade never writes versions.env"
t_expect_out "upgraded" "upgrade says it succeeded"

# ===== a failed backup: nothing changes =====
fresh
touch "${T_STATE}/cp_corrupt"
t_run "'${SVC}' upgrade"
t_expect_rc 1 "a failed backup exits 1"
t_expect_out "backup" "...naming the backup"
t_expect_eq "$(ln_of 'nerdctl compose .* up')" "0" "...and starts no stack"
t_expect_no_log "limactl start" "...and starts no VM on the new pins"
t_expect_no_log "nerdctl exec forgejo forgejo --version" "...and reads no version"
t_expect_eq "$(pins_hash)" "${PINS}" "...and writes no versions.env"
t_expect_eq "$(grep -c '^upgrade-succeeded' "${SNAPDIR}"/*/status 2>/dev/null | tr -d '\n')" "" "...and records no upgrade"

# ===== a failed verify: nothing changes =====
fresh
t_run "${UP_LIBS}; cmd_verify() { echo 'verify stubbed to fail' >&2; return 1; }; cmd_upgrade"
t_expect_rc 1 "a failed verify exits 1"
t_expect_eq "$(ln_of 'nerdctl compose .* up')" "0" "...and starts no stack"
t_expect_no_log "limactl start" "...and starts no VM on the new pins"
t_expect_eq "$(pins_hash)" "${PINS}" "...and writes no versions.env"

# ===== the running version differs from the pin (Review focus 10) =====
fresh
echo "Forgejo version 17.0.1+gitea-1.22.0 built with go1.24" >"${T_STATE}/forgejo_version"
t_run "'${SVC}' upgrade"
t_expect_rc 1 "a running version that differs from the pin exits 1"
t_expect_out "17.0.1" "...naming the running version"
t_expect_out "${FORGEJO_VERSION}" "...and the pinned one"
SNAP="$(snapshots | head -n 1)"
t_expect_out "${SNAP}" "...and the snapshot it took"
t_expect_eq "$(grep -c '^upgrade-succeeded' "${SNAPDIR}/${SNAP}/status")" "0" "...and does not release the pre-upgrade snapshot"
fresh
echo "Forgejo version unreadable" >"${T_STATE}/forgejo_version"
t_run "'${SVC}' upgrade"
t_expect_rc 1 "a version output upgrade cannot read exits 1"

# ===== a running image's digest differs from the pin =====
fresh
OTHER="${POSTGRES_PIN%@sha256:*}@sha256:0000000000000000000000000000000000000000000000000000000000000000"
running "${FORGEJO_PIN}" "${OTHER}"
t_run "'${SVC}' upgrade"
t_expect_rc 1 "a running image whose digest differs from the pin exits 1"
t_expect_out "${POSTGRES_PIN#*@}" "...naming the pinned digest"
t_expect_out "sha256:0000000000000000000000000000000000000000000000000000000000000000" "...and the running one"
SNAP="$(snapshots | head -n 1)"
t_expect_out "${SNAP}" "...and the snapshot it took"
fresh
running "${FORGEJO_PIN%@sha256:*}" "${POSTGRES_PIN}"
t_run "'${SVC}' upgrade"
t_expect_rc 1 "a running image with no digest exits 1"
fresh
printf 'c1\n' >"${T_STATE}/ps"
printf '[{"Name":"forgejo","Image":"%s"}]\n' "${FORGEJO_PIN}" >"${T_STATE}/inspect.json"
t_run "'${SVC}' upgrade"
t_expect_rc 1 "a pinned image with no running container exits 1"
t_expect_out "postgres" "...naming the image that is not running"

# ===== the lock is taken once, through backup and up =====
fresh
t_run "source '${SVC}'; N=0; lifecycle_lock() { N=\$((N + 1)); }; lifecycle_unlock() { :; }; main upgrade; echo \"lock calls: \${N}\""
t_expect_rc 0 "upgrade, through backup and up, runs to the end with lifecycle_lock stubbed"
t_expect_out "lock calls: 1" "upgrade takes the lock exactly once"

t_summary

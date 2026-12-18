#!/usr/bin/env bash
# tests/check-snapshot.sh - backup, verify, prune, restore and the snapshot fields of status
# (plan task 6; Review focus 3, 7, 13, 14, 15, 21 and 22; the security rules of
# GHSA-8hxq-wx52-hhxq, GHSA-854j-xrg3-mc4f, GHSA-8gqw-vxmc-c2hm, GHSA-85f5-7q4p-mgp6,
# GHSA-2xwg-c8pv-mr5v and GHSA-x7mw-4r28-8hq6; #69, the sparse copy and hash, the phases of
# backup.log). limactl, tmutil, defaults, nerdctl and du are stubs; the snapshot copy and hash are
# the real lib/sparse_image.py, run through the wrapper of t_stub_sparse_helper. The VM, its disk
# and the snapshot copy are directories under a throwaway HOME.
set -uo pipefail
# shellcheck source=/dev/null
source "$(dirname "$0")/lib/macos-stubs.sh"

REAL_DU="$(command -v du)"
export REAL_DU

t_init
t_setup_services
t_stub_sparse_helper
# the forge networks nerdctl lists and inspects once the stack has created them, on the pinned subnets
printf 'bridge\nforgejo_forge-front\nforgejo_forge-internal\nhost\nnone\n' >"${T_STATE}/networks"
echo '[{"Name":"forgejo_forge-internal","IPAM":{"Config":[{"Subnet":"10.4.1.0/24"}]}},{"Name":"forgejo_forge-front","IPAM":{"Config":[{"Subnet":"10.4.2.0/24","Gateway":"10.4.2.1"}]}}]' >"${T_STATE}/network-inspect.json"
t_stub_defaults

# tmutil, as the shared stub, and each addexclusion also logs which disk the active-disk file
# names at that moment, so a check can tell the exclusion came before the switch.
t_stub tmutil <<'EOF'
echo "tmutil $*" >>"${T_LOG}"
case "${1:-}" in
  isexcluded)
    if grep -qxF -- "$2" "${T_STATE}/excluded" 2>/dev/null; then echo "[Excluded]    $2"; else echo "[Included]    $2"; fi
    ;;
  addexclusion)
    [ "$#" -eq 2 ] || { echo "tmutil stub: expected 'addexclusion <dir>'" >&2; exit 64; }
    echo "active-at-addexclusion $(cat "${HOME}/.config/vergil-services/active-disk" 2>/dev/null || echo none)" >>"${T_LOG}"
    echo "$2" >>"${T_STATE}/excluded"
    ;;
  *) echo "tmutil stub: unexpected call: $*" >&2; exit 64 ;;
esac
EOF

# du: only `du -k FILE`. State: du_src and du_copy hold the sizes, in KiB, a snapshot's copy
# (a path under services-snapshots) and the live image report.
t_stub du <<'EOF'
[ "$#" -eq 2 ] && [ "$1" = "-k" ] || { echo "du stub: only 'du -k FILE' is used; got: $*" >&2; exit 64; }
echo "du $*" >>"${T_LOG}"
case "$2" in */services-snapshots/*) f="${T_STATE}/du_copy" ;; *) f="${T_STATE}/du_src" ;; esac
if [ -f "${f}" ]; then printf '%s\t%s\n' "$(cat "${f}")" "$2"; else exec "${REAL_DU}" -k "$2"; fi
EOF

SVC="${T_ROOT}/bin/services"
SNAPDIR="${HOME}/dev/services-snapshots"
DISKDIR="${HOME}/.lima/_disks/services-data"
NEWDIR="${HOME}/.lima/_disks/services-data-r1"
ACTIVE="${HOME}/.config/vergil-services/active-disk"
SNAP_LIBS="${T_LIBS}; source '${T_ROOT}/lib/forgejo.sh'; source '${T_ROOT}/lib/snapshot.sh'"

# fresh <Running|Stopped>: a healthy host with the services VM in that state.
fresh() {
  : >"${T_LOG}"
  rm -f "${T_STATE}"/copy_corrupt "${T_STATE}"/copy_start_vm "${T_STATE}"/start_fail "${T_STATE}"/du_src "${T_STATE}"/du_copy "${T_STATE}"/tm.plist
  rm -rf "${SNAPDIR}" "${HOME}/.config/vergil-services/lifecycle.lock" "${HOME}/.config/vergil-services/config.env" "${HOME}/.lima/_disks"
  : >"${T_STATE}/disks.json"
  t_disk services-data
  printf 'the data disk image' >"${DISKDIR}/datadisk"
  echo "${DISKDIR}" >"${T_STATE}/excluded"
  rm -f "${ACTIVE}"
  t_run "${T_LIBS}; active_disk_set services-data"
  t_instances services "$1" services-data
  printf 'p%s\ncjlimactl\n' "${T_HA_PID}" >"${T_STATE}/lsof.out"
  mkdir -p "${T_VM}/etc/vergil-services/forgejo"
  : >"${T_VM}/etc/vergil-services/forgejo/compose.yaml"
  mkdir -p "${T_VM}/srv/services/forgejo/secrets"
  printf "0123456789abcdef0123456789abcdef01234567\n" >"${T_VM}/srv/services/forgejo/secrets/runner_secret"
  rm -f "${T_STATE}/appini"
  t_tm_plist Encrypted
}

# ln_of <extended regex>: the number of the first logged call that matches, 0 when none.
ln_of() { grep -nE -- "$1" "${T_LOG}" | head -n 1 | cut -d: -f1 | grep . || echo 0; }

# before <regex a> <regex b> <description>: a was logged, and before b.
before() {
  local a b
  a="$(ln_of "$1")"
  b="$(ln_of "$2")"
  if [ "${a}" -gt 0 ] && [ "${b}" -gt "${a}" ]; then t_pass "$3"; else t_fail "$3" "'$1' at line ${a}, '$2' at line ${b}; log: $(cat "${T_LOG}")"; fi
}

# src_hash: the source image's canonical sparse hash, from the helper run directly (not through the
# wrapper, so it logs nothing).
src_hash() { python3 -I "${T_ROOT}/lib/sparse_image.py" hash "${DISKDIR}/datadisk" | cut -d ' ' -f 1; }

# snapshots: the names of the directories in the snapshot directory, one per line.
snapshots() { (cd "${SNAPDIR}" 2>/dev/null && for d in */; do [ -d "${d}" ] && echo "${d%/}"; done); }

# mksnap <name> <status lines...>: a marked snapshot directory with a manifest and the given status.
mksnap() {
  local name="$1"
  shift
  mkdir -p "${SNAPDIR}/${name}"
  chmod 700 "${SNAPDIR}"
  printf 'image of %s' "${name}" >"${SNAPDIR}/${name}/datadisk"
  : >"${SNAPDIR}/${name}/.vrg-services-snapshot"
  printf 'sha256=%s\n' "$(shasum -a 256 "${SNAPDIR}/${name}/datadisk" | cut -d ' ' -f 1)" >"${SNAPDIR}/${name}/manifest.txt"
  : >"${SNAPDIR}/${name}/status"
  local line
  for line in "$@"; do printf '%s\n' "${line}" >>"${SNAPDIR}/${name}/status"; done
}

# mksnap_sparse <name> <status lines...>: as mksnap, but the manifest is in the form backup writes now.
mksnap_sparse() {
  local name="$1"
  mksnap "$@"
  printf 'sparse_sha256=%s\n' "$(python3 -I "${T_ROOT}/lib/sparse_image.py" hash "${SNAPDIR}/${name}/datadisk" | cut -d ' ' -f 1)" >"${SNAPDIR}/${name}/manifest.txt"
}

# ===== backup, the happy path, with the VM running =====
fresh Running
touch "${T_STATE}/appini"
t_run "'${SVC}' backup"
t_expect_rc 0 "backup of a running host succeeds"
SNAP="$(snapshots | head -n 1)"
t_expect_eq "$(snapshots | wc -l | tr -d ' ')" "1" "backup made one snapshot directory"
SNAP_PATH="${SNAPDIR}/${SNAP}"
t_expect_test "the snapshot holds the image" -f "${SNAP_PATH}/datadisk"
t_expect_test "the snapshot holds a manifest" -f "${SNAP_PATH}/manifest.txt"
t_expect_test "the snapshot holds the marker" -f "${SNAP_PATH}/.vrg-services-snapshot"
t_expect_eq "$(cmp "${DISKDIR}/datadisk" "${SNAP_PATH}/datadisk" && echo same)" "same" "the copy is the image"
t_expect_eq "$(stat -f %Lp "${SNAPDIR}")" "700" "the snapshot directory is mode 0700"
t_expect_eq "$(sed -n 's/^sparse_sha256=//p' "${SNAP_PATH}/manifest.txt")" "$(src_hash)" "the manifest's sparse_sha256 is the source image's canonical sparse hash"
t_expect_eq "$(grep -c '^sha256=' "${SNAP_PATH}/manifest.txt")" "0" "a new manifest holds no full-image sha256"
t_expect_eq "$(sed -n 's/^disk=//p' "${SNAP_PATH}/manifest.txt")" "services-data" "the manifest names the disk"
t_expect_eq "$(sed -n 's/^size=//p' "${SNAP_PATH}/manifest.txt")" "274877906944" "the manifest holds the disk's size"
t_expect_eq "$(sed -n 's/^forgejo_image=//p' "${SNAP_PATH}/manifest.txt")" "$(sed -n 's/^FORGEJO_IMAGE=//p' "${T_ROOT}/services/forgejo/versions.env")" "the manifest holds the Forgejo image tag and digest"
t_expect_eq "$(sed -n 's/^timestamp=//p' "${SNAP_PATH}/manifest.txt")" "${SNAP}" "the manifest holds the timestamp"
t_expect_eq "$(grep -c '^pre-upgrade' "${SNAP_PATH}/manifest.txt")" "0" "an ordinary backup is not marked pre-upgrade"
t_expect_eq "$(grep -c '^verified ' "${SNAP_PATH}/status")" "1" "backup ran verify, which recorded verified in status"
t_expect_eq "$(grep -c "${SNAP} ok" "${SNAPDIR}/backup.log")" "1" "backup appended its line to backup.log"
before "nerdctl compose .* stop" "limactl stop services" "backup stops the stack before the VM"
before "limactl stop services" "^sparse copy ${DISKDIR}/datadisk ${SNAP_PATH}/datadisk" "backup copies (and takes the source's hash) only once the VM is stopped"
before "^sparse copy ${DISKDIR}/datadisk" "limactl start" "backup copies before it restarts the VM"
before "limactl start" "^sparse hash ${SNAP_PATH}/datadisk" "backup hashes the copy after the restart"
t_expect_eq "$(grep -c '^sparse copy ' "${T_LOG}")" "1" "backup copies the image once, with the sparse copy"
t_expect_eq "$(grep -c '^sparse hash ' "${T_LOG}")" "2" "backup hashes the copy twice, the copy's hash and verify's, both after the restart"
t_expect_no_log "shasum -a 256 ${DISKDIR}/datadisk" "backup never runs a full shasum of the source"
t_expect_no_log "shasum -a 256 ${SNAP_PATH}/datadisk" "backup never runs a full shasum of the copy"
t_expect_no_out "warning" "an encrypted destination and a fresh snapshot print no warning"
t_expect_test "the VM is running again" "$(grep -c '"status":"Running"' "${T_STATE}/instances.json")" -eq 1

# ===== backup with the VM stopped restarts nothing =====
fresh Stopped
t_run "'${SVC}' backup"
t_expect_rc 0 "backup of a stopped host succeeds"
t_expect_no_log "limactl start" "backup starts nothing that was not running"
t_expect_no_log "limactl stop" "backup stops nothing that was stopped"
t_expect_no_log "nerdctl compose" "backup touches no stack of a stopped VM"
t_expect_eq "$(snapshots | wc -l | tr -d ' ')" "1" "a stopped host's backup made a snapshot"

# ===== a pre-upgrade backup =====
fresh Running
t_run "'${SVC}' backup --pre-upgrade"
t_expect_rc 0 "backup --pre-upgrade succeeds"
SNAP="$(snapshots | head -n 1)"
t_expect_eq "$(grep -c '^pre-upgrade=yes$' "${SNAPDIR}/${SNAP}/manifest.txt")" "1" "the manifest says pre-upgrade"
t_expect_no_log "limactl start" "a pre-upgrade backup leaves the VM stopped: upgrade starts it on the pinned images"
t_run "'${SVC}' backup --bogus"
t_expect_rc 2 "an unknown backup option exits 2"

# ===== the snapshot directory must stay out of every agent VM mount (Review focus 3) =====
for bad in "${HOME}/dev/projects/snaps" "${HOME}/dev/projects" "${HOME}/.claude/projects/x" "${HOME}/.claude/skills" "${HOME}/.config/snaps" "${HOME}/dev" "${HOME}"; do
  fresh Running
  t_write_config "SERVICES_SNAPSHOT_DIR=${bad}"
  t_run "'${SVC}' backup"
  t_expect_rc 1 "backup refuses SERVICES_SNAPSHOT_DIR=${bad#"${HOME}"}"
  t_expect_no_log "limactl stop" "...and stops nothing (${bad#"${HOME}"})"
  t_expect_no_log "sparse copy" "...and copies nothing (${bad#"${HOME}"})"
done
fresh Running
t_write_config "SERVICES_SNAPSHOT_DIR=~/dev/projects/snaps"
t_run "'${SVC}' backup"
t_expect_rc 1 "backup refuses a snapshot directory written with a leading ~ inside the projects directory"
fresh Running
mkdir -p "${SNAPDIR}"
chmod 755 "${SNAPDIR}"
t_run "'${SVC}' backup"
t_expect_rc 1 "backup refuses an existing snapshot directory that is not mode 0700"
t_expect_out "0700" "...and names the mode"
t_expect_no_log "limactl stop" "...and stops nothing"
fresh Running
echo "${DISKDIR}-other" >"${T_STATE}/excluded"
t_run "'${SVC}' backup"
t_expect_rc 1 "backup refuses when the data disk is not excluded from Time Machine"
t_expect_no_log "limactl stop" "...and stops nothing"

# ===== the lock (Review focus 15) =====
fresh Running
sleep 300 &
LIVE_PID=$!
mkdir -p "${HOME}/.config/vergil-services/lifecycle.lock"
printf 'command=up\npid=%s\nboot=%s\n' "${LIVE_PID}" "${T_BOOT_SEC}" >"${HOME}/.config/vergil-services/lifecycle.lock/holder"
t_run "'${SVC}' backup"
kill "${LIVE_PID}" 2>/dev/null
t_expect_rc 1 "backup with the lock held exits 1"
t_expect_out "held by up (PID ${LIVE_PID})" "...naming the holder"
t_expect_no_log "limactl stop" "...before stopping anything"
rm -rf "${HOME}/.config/vergil-services/lifecycle.lock"

# ===== the VM started during the copy (Review focus 15) =====
fresh Running
touch "${T_STATE}/copy_start_vm"
t_run "'${SVC}' backup"
t_expect_rc 1 "a backup whose VM did not stay stopped exits 1"
t_expect_out "did not stay stopped" "...and says so"
t_expect_eq "$(snapshots | wc -l | tr -d ' ')" "0" "...and deletes that snapshot"
t_expect_eq "$(grep -c 'discarded' "${SNAPDIR}/backup.log")" "1" "...and logs the discard"

# ===== the copy's hash differs from the source's (Review focus 22) =====
fresh Running
for n in 01 02 03 04 05 06 07 08 09; do mksnap "202611${n}T000000Z" "verified 2026-11-${n}T00:00:00Z"; done
touch "${T_STATE}/copy_corrupt"
t_run "'${SVC}' backup"
t_expect_rc 1 "a copy whose hash differs from the source's exits 1"
t_expect_out "$(src_hash)" "...naming the source's hash"
t_expect_out "differs" "...saying they differ"
t_expect_eq "$(snapshots | wc -l | tr -d ' ')" "9" "...deletes the new snapshot and keeps the nine earlier ones (no prune)"
before "limactl start" "^sparse hash ${SNAPDIR}/" "...and the copy is hashed after the restart"

# ===== the copy's size (spec 5.6; SNAPSHOT_COPY's size bound) =====
fresh Running
for n in 01 02 03 04 05 06 07 08 09; do mksnap "202611${n}T000000Z" "verified 2026-11-${n}T00:00:00Z"; done
echo 1000 >"${T_STATE}/du_src"
echo 66637 >"${T_STATE}/du_copy"
t_run "'${SVC}' backup"
t_expect_rc 1 "a copy over 1.10 times the source plus 64 MiB exits 1"
t_expect_out "66637" "...naming the copy's size"
t_expect_out "1000" "...and the source's"
t_expect_eq "$(snapshots | wc -l | tr -d ' ')" "9" "...deletes the new snapshot and prunes nothing"
fresh Running
echo 1000 >"${T_STATE}/du_src"
echo 66636 >"${T_STATE}/du_copy"
t_run "'${SVC}' backup"
t_expect_rc 0 "a copy exactly at the bound is kept"
t_expect_eq "$(snapshots | wc -l | tr -d ' ')" "1" "...and its snapshot stays"

# ===== a backup whose verify fails deletes nothing (Review focus 13) =====
fresh Running
for n in 01 02 03 04 05 06 07 08 09; do mksnap "202611${n}T000000Z" "verified 2026-11-${n}T00:00:00Z"; done
t_run "${SNAP_LIBS}; cmd_verify() { echo 'verify stubbed to fail' >&2; return 1; }; cmd_backup"
t_expect_rc 1 "a backup whose verify fails exits 1"
t_expect_eq "$(snapshots | wc -l | tr -d ' ')" "10" "...and deletes nothing: the nine earlier snapshots and the new one remain"

# ===== a passing verify then prune: retention (Review focus 13) =====
fresh Running
for n in 01 02 03 04 05 06 07 08 09; do mksnap "202611${n}T000000Z" "verified 2026-11-${n}T00:00:00Z"; done
t_run "'${SVC}' backup"
t_expect_rc 0 "backup with nine earlier snapshots succeeds"
t_expect_eq "$(snapshots | wc -l | tr -d ' ')" "7" "backup runs prune after verify: seven snapshots remain"

# ===== prune by itself =====
fresh Stopped
for n in 01 02 03 04 05 06 07 08 09 10; do mksnap "202610${n}T000000Z" "verified 2026-10-${n}T00:00:00Z"; done
mksnap 20261001T010000Z                                      # marked, never verified
mksnap 20260901T000000Z "verified 2026-09-01T00:00:00Z" "restore-test passed 2026-09-02T00:00:00Z"
mksnap 20260902T000000Z "verified 2026-09-02T00:00:00Z" "restore-test passed 2026-09-03T00:00:00Z"
mksnap 20260903T000000Z "verified 2026-09-03T00:00:00Z"
printf 'pre-upgrade=yes\n' >>"${SNAPDIR}/20260903T000000Z/manifest.txt"
mksnap 20260801T000000Z "verified 2026-08-01T00:00:00Z"
printf 'pre-upgrade=yes\n' >>"${SNAPDIR}/20260801T000000Z/manifest.txt"
mkdir -p "${SNAPDIR}/not-a-snapshot"
echo keep >"${SNAPDIR}/not-a-snapshot/datadisk"
mkdir -p "${SNAPDIR}/20260101T000000Z"
echo keep >"${SNAPDIR}/20260101T000000Z/datadisk"          # an image with no marker
t_run "${SNAP_LIBS}; snapshot_prune"
t_expect_rc 0 "prune succeeds"
t_expect_eq "$(snapshots | grep -c '^202610')" "7" "prune keeps the newest seven verified snapshots"
t_expect_test "prune removed the oldest of the ten" ! -e "${SNAPDIR}/20261001T000000Z"
t_expect_test "prune removed the unverified marked snapshot" ! -e "${SNAPDIR}/20261001T010000Z"
t_expect_test "prune keeps the newest restore-tested snapshot" -d "${SNAPDIR}/20260902T000000Z"
t_expect_test "prune removed an older restore-tested snapshot" ! -e "${SNAPDIR}/20260901T000000Z"
t_expect_test "prune keeps the newest pre-upgrade snapshot while no upgrade has succeeded" -d "${SNAPDIR}/20260903T000000Z"
t_expect_test "prune removed an older pre-upgrade snapshot" ! -e "${SNAPDIR}/20260801T000000Z"
t_expect_test "prune never touches a directory without the marker (an image)" -f "${SNAPDIR}/20260101T000000Z/datadisk"
t_expect_test "prune never touches a directory that is not a snapshot's name" -f "${SNAPDIR}/not-a-snapshot/datadisk"
printf 'upgrade-succeeded 2026-09-04T00:00:00Z\n' >>"${SNAPDIR}/20260903T000000Z/status"
t_run "${SNAP_LIBS}; snapshot_prune"
t_expect_test "prune releases a pre-upgrade snapshot once an upgrade has succeeded" ! -e "${SNAPDIR}/20260903T000000Z"
mkdir -p "${T_TMP}/elsewhere"
: >"${T_TMP}/elsewhere/.vrg-services-snapshot"
ln -s "${T_TMP}/elsewhere" "${SNAPDIR}/20250101T000000Z"
t_run "${SNAP_LIBS}; snapshot_prune"
t_expect_test "prune never follows a symlink out of the snapshot directory" -f "${T_TMP}/elsewhere/.vrg-services-snapshot"

# ===== verify (Review focus 14) =====
fresh Running
t_run "'${SVC}' backup"
SNAP="$(snapshots | head -n 1)"
SNAP_PATH="${SNAPDIR}/${SNAP}"
: >"${T_LOG}"
t_run "'${SVC}' verify ${SNAP}"
t_expect_rc 0 "verify passes an intact snapshot"
printf 'x' >>"${SNAP_PATH}/datadisk"
t_run "'${SVC}' verify ${SNAP}"
t_expect_rc 1 "verify exits 1 on an image that no longer matches its manifest"
t_expect_out "${SNAP}" "...naming the snapshot"
printf 'the data disk image' >"${SNAP_PATH}/datadisk"
mv "${SNAP_PATH}/manifest.txt" "${SNAP_PATH}/manifest.gone"
t_run "'${SVC}' verify ${SNAP}"
t_expect_rc 1 "verify exits 1 on a missing manifest"
t_expect_out "${SNAP}" "...naming the snapshot"
mv "${SNAP_PATH}/manifest.gone" "${SNAP_PATH}/manifest.txt"
mv "${SNAP_PATH}/.vrg-services-snapshot" "${SNAP_PATH}/marker.gone"
t_run "'${SVC}' verify ${SNAP}"
t_expect_rc 1 "verify exits 1 on a missing marker"
t_expect_out "${SNAP}" "...naming the snapshot"
mv "${SNAP_PATH}/marker.gone" "${SNAP_PATH}/.vrg-services-snapshot"
t_run "'${SVC}' verify ../${SNAP}"
t_expect_rc 1 "verify refuses a snapshot named by a path out of the snapshot directory"
t_run "'${SVC}' verify"
t_expect_rc 2 "verify with no snapshot exits 2"
t_run "'${SVC}' verify nonexistent"
t_expect_rc 1 "verify of a snapshot that does not exist exits 1"

# ===== the two manifest forms: sparse_sha256 (now) and the older sha256, each checked by its own hash (#69) =====
fresh Running
mksnap_sparse 20261201T000000Z "verified 2026-12-01T00:00:00Z"
: >"${T_LOG}"
t_run "'${SVC}' verify 20261201T000000Z"
t_expect_rc 0 "verify passes a snapshot whose manifest holds sparse_sha256"
t_expect_log "sparse hash ${SNAPDIR}/20261201T000000Z/datadisk" "...which it checks with the sparse hash"
t_expect_no_log "shasum -a 256 ${SNAPDIR}/20261201T000000Z/datadisk" "...and never with a full shasum"
printf 'Z' | dd of="${SNAPDIR}/20261201T000000Z/datadisk" bs=1 seek=5 conv=notrunc 2>/dev/null
t_run "'${SVC}' verify 20261201T000000Z"
t_expect_rc 1 "verify exits 1 on a sparse snapshot with one byte changed"
t_expect_out "the image's sparse sha256 is" "...and names the sparse hash it found"
t_expect_out "but the manifest records" "...and the manifest's"
printf 'the data disk image' >"${SNAPDIR}/20261201T000000Z/datadisk"

fresh Running
mksnap 20261202T000000Z
t_run "'${SVC}' verify 20261202T000000Z"
t_expect_rc 0 "verify passes a legacy snapshot whose manifest holds sha256"
t_expect_log "shasum -a 256 ${SNAPDIR}/20261202T000000Z/datadisk" "...which it checks with the full-image sha256 it was made with"
printf 'x' >>"${SNAPDIR}/20261202T000000Z/datadisk"
t_run "'${SVC}' verify 20261202T000000Z"
t_expect_rc 1 "verify exits 1 on a legacy snapshot whose image changed"
t_expect_out "the image's sha256 is" "...and names the full-image sha256"
fresh Running
mksnap_sparse 20261203T000000Z
printf 'sparse_sha256=%s\n' "not-a-hash" >"${SNAPDIR}/20261203T000000Z/manifest.txt"
t_run "'${SVC}' verify 20261203T000000Z"
t_expect_rc 1 "verify exits 1 on a manifest whose sparse_sha256 is not a hash"
t_expect_out "its manifest holds no sparse_sha256" "...and says so"
fresh Running
mksnap 20261204T000000Z
rm "${SNAPDIR}/20261204T000000Z/manifest.txt"
printf 'disk=services-data\n' >"${SNAPDIR}/20261204T000000Z/manifest.txt"
t_run "'${SVC}' verify 20261204T000000Z"
t_expect_rc 1 "verify exits 1 on a manifest with neither hash"
t_expect_out "its manifest holds no sha256" "...and says so"

# ===== a legacy snapshot still restores, and a new one restores too (#69) =====
fresh Stopped
mksnap 20261205T000000Z
: >"${T_LOG}"
t_run "'${SVC}' restore 20261205T000000Z services-data-legacy"
t_expect_rc 0 "restore of a legacy snapshot exits 0"
t_expect_log "limactl disk import services-data-legacy ${SNAPDIR}/20261205T000000Z/datadisk" "...and imports its image"
fresh Stopped
mksnap_sparse 20261206T000000Z
t_run "'${SVC}' restore 20261206T000000Z services-data-sparse"
t_expect_rc 0 "restore of a sparse_sha256 snapshot exits 0"

# ===== restore (Review focus 7, 21; GHSA-85f5-7q4p-mgp6) =====
fresh Running
t_run "'${SVC}' backup"
SNAP="$(snapshots | head -n 1)"
SNAP_PATH="${SNAPDIR}/${SNAP}"
before_active="$(cat "${ACTIVE}")"
: >"${T_LOG}"
t_run "'${SVC}' restore ${SNAP} services-data-r1"
t_expect_rc 1 "restore with the VM running exits 1"
t_expect_out "the services VM is running; run bin/services down first" "...naming bin/services down"
t_expect_no_log "limactl disk import" "...and imports nothing"
t_expect_no_log "limactl delete" "...and changes no instance"
t_expect_eq "$(cat "${ACTIVE}")" "${before_active}" "...and leaves the active disk alone"

t_instances services Stopped services-data
: >"${T_LOG}"
t_run "'${SVC}' restore ${SNAP} services-data"
t_expect_rc 1 "restore into an existing disk name exits 1"
t_expect_out "a data disk named services-data already exists; restore writes only into a new disk" "...naming it"
t_expect_no_log "limactl disk import" "...and imports nothing"
t_expect_no_log "tmutil addexclusion" "...and excludes nothing"
t_expect_no_log "limactl delete" "...and changes no instance"

printf 'x' >>"${SNAP_PATH}/datadisk"
: >"${T_LOG}"
t_run "'${SVC}' restore ${SNAP} services-data-r1"
t_expect_rc 1 "restore from a snapshot with a bad checksum exits 1"
t_expect_out "${SNAP}" "...naming the snapshot"
t_expect_no_log "limactl disk import" "...and creates no disk"
t_expect_test "...and no disk directory exists" ! -e "${NEWDIR}"
printf 'the data disk image' >"${SNAP_PATH}/datadisk"

t_run "'${SVC}' restore ${SNAP} 'bad name'"
t_expect_rc 1 "restore refuses a disk name that is not a plain name"
t_run "'${SVC}' restore ${SNAP}"
t_expect_rc 2 "restore with no disk name exits 2"
t_run "'${SVC}' restore nonexistent services-data-r1"
t_expect_rc 1 "restore of a snapshot that does not exist exits 1"

: >"${T_LOG}"
t_run "'${SVC}' restore ${SNAP} services-data-r1"
t_expect_rc 0 "restore into a new disk succeeds"
t_expect_log "limactl disk import services-data-r1 ${SNAP_PATH}/datadisk" "restore imports the snapshot's image under the new name"
t_expect_log "tmutil addexclusion ${NEWDIR}" "restore excludes the new disk's directory from Time Machine"
if grep -qxF "tmutil addexclusion ${DISKDIR}" "${T_LOG}"; then t_fail "restore never excludes the earlier disk's directory" "$(cat "${T_LOG}")"; else t_pass "restore never excludes the earlier disk's directory"; fi
t_expect_log "active-at-addexclusion services-data" "the new disk is excluded before the active-disk file names it"
t_expect_eq "$(cat "${ACTIVE}")" "services-data-r1" "restore records the new disk as the active disk"
t_expect_eq "$(grep -c "tmutil isexcluded ${NEWDIR}" "${T_LOG}")" "1" "restore checks the new disk's exclusion"
before "limactl disk import" "tmutil addexclusion" "the import comes before the exclusion"
before "tmutil addexclusion" "limactl delete services" "the exclusion comes before the instance is recreated"
before "limactl delete services" "limactl create" "the instance is deleted and created again"
t_expect_no_log "limactl start" "restore leaves the VM stopped"
t_expect_eq "$(sed -n 's/.*"additionalDisks":\[{"name":"\([^"]*\)".*/\1/p' "${T_STATE}/instances.json")" "services-data-r1" "the new instance has the new disk in its additionalDisks"
t_expect_eq "$(cat "${DISKDIR}/datadisk")" "the data disk image" "the earlier disk's image is unchanged"
t_expect_no_log "disk delete" "restore deletes no disk"
t_expect_no_log "disk resize" "restore changes no disk"
t_expect_test "restore writes no config.env" ! -e "${HOME}/.config/vergil-services/config.env"
t_expect_out "services-data-r1" "restore prints the new disk's name"
t_expect_out "earlier disk: services-data" "restore prints the earlier disk's name"
t_expect_out "bin/services up" "restore says bin/services up comes next"
t_expect_out "rotate-agent-token" "restore says rotate-agent-token follows every restore"
t_run "'${SVC}' status"
t_expect_no_out "run bin/services rebuild" "after a restore, status finds the attached disk is the active one"

# ===== the lock is taken once per command =====
fresh Running
t_run "source '${SVC}'; N=0; lifecycle_lock() { N=\$((N + 1)); }; lifecycle_unlock() { :; }; main backup; echo \"lock calls: \${N}\""
t_expect_rc 0 "backup, with verify and prune inside it, runs to the end with lifecycle_lock stubbed"
t_expect_out "lock calls: 1" "backup takes the lock exactly once"
t_run "source '${SVC}'; N=0; lifecycle_lock() { N=\$((N + 1)); }; lifecycle_unlock() { :; }; main verify $(snapshots | head -n 1); echo \"lock calls: \${N}\""
t_expect_out "lock calls: 1" "a standalone verify takes the lock exactly once"
SNAP="$(snapshots | head -n 1)"
t_instances services Stopped services-data
t_run "source '${SVC}'; N=0; lifecycle_lock() { N=\$((N + 1)); }; lifecycle_unlock() { :; }; main restore ${SNAP} services-data-r2; echo \"lock calls: \${N}\""
t_expect_rc 0 "restore, with verify and vm_recreate inside it, runs to the end with lifecycle_lock stubbed"
t_expect_out "lock calls: 1" "restore takes the lock exactly once"
t_run "cd '${T_ROOT}' && grep -rn 'lifecycle_lock' lib | grep -v -e 'lifecycle_lock()' -e '^[^:]*:[0-9]*:[[:space:]]*#'"
t_expect_rc 1 "no file under lib/ calls lifecycle_lock"

# ===== status: the snapshot fields and the warnings (GHSA-854j-xrg3-mc4f, GHSA-8gqw-vxmc-c2hm, GHSA-2xwg-c8pv-mr5v) =====
fresh Running
t_run "'${SVC}' status"
t_expect_out "warning: no verified snapshot exists" "status warns when there is no verified snapshot"
fresh Running
mksnap 20200101T000000Z "verified 2020-01-01T00:00:00Z"
t_run "'${SVC}' status"
t_expect_out "newest snapshot: 20200101T000000Z" "status names the newest snapshot"
t_expect_out "verified 2020-01-01T00:00:00Z" "...and when it verified"
t_expect_out "restore test: never passed" "status says no restore test has passed"
t_expect_out "warning: the newest verified snapshot is older than two days" "status warns on an old snapshot"
fresh Running
now="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
mksnap 20260101T000000Z "verified ${now}" "restore-test passed 2026-01-02T00:00:00Z"
t_run "'${SVC}' status"
t_expect_no_out "older than two days" "status does not warn on a fresh snapshot"
t_expect_out "restore test: last passed 2026-01-02T00:00:00Z (20260101T000000Z)" "status says when a restore test last passed"

# ===== status: a restore test that has not passed in eight days warns (a missed weekly test) =====
fresh Running
mksnap 20200101T000000Z "verified 2020-01-01T00:00:00Z" "restore-test passed 2020-01-02T00:00:00Z"
t_run "'${SVC}' status"
t_expect_rc 0 "status exits 0 when only a restore-test warning applies"
t_expect_out "warning: no restore test has passed in the last eight days (last passed 2020-01-02T00:00:00Z)" "status warns when the last restore test passed more than eight days ago"
t_expect_no_out "no restore test has ever passed" "...and does not say it never passed"

fresh Running
mksnap 20200101T000000Z "verified 2020-01-01T00:00:00Z"
t_run "'${SVC}' status"
t_expect_out "warning: no restore test has ever passed" "status warns when no restore test has ever passed"

fresh Running
now="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
mksnap 20260101T000000Z "verified ${now}" "restore-test passed ${now}"
t_run "'${SVC}' status"
t_expect_no_out "no restore test has" "status does not warn when a restore test passed within the last eight days"

# ===== status: restore test last failed shows only when no later pass is recorded =====
fresh Running
mksnap 20260301T000000Z "verified 2026-03-01T00:00:00Z" "restore-test failed 2026-03-02T00:00:00Z"
t_run "'${SVC}' status"
t_expect_out "restore test: last failed 2026-03-02T00:00:00Z (20260301T000000Z)" "status shows last failed when the only test failed"
t_expect_out "restore test: never passed" "...and says it never passed"

fresh Running
mksnap 20260301T000000Z "verified 2026-03-01T00:00:00Z" "restore-test failed 2026-03-02T00:00:00Z" "restore-test passed 2026-03-03T00:00:00Z"
t_run "'${SVC}' status"
t_expect_no_out "restore test: last failed" "status hides an earlier failure on the same snapshot once a later pass is recorded"
t_expect_out "restore test: last passed 2026-03-03T00:00:00Z (20260301T000000Z)" "...and shows the later pass"

fresh Running
mksnap 20260301T000000Z "verified 2026-03-01T00:00:00Z" "restore-test failed 2026-03-02T00:00:00Z"
mksnap 20260302T000000Z "verified 2026-03-02T00:00:00Z" "restore-test passed 2026-03-04T00:00:00Z"
t_run "'${SVC}' status"
t_expect_no_out "restore test: last failed" "status hides a failure on an older snapshot once a newer snapshot records a later pass"
t_expect_out "restore test: last passed 2026-03-04T00:00:00Z (20260302T000000Z)" "...and shows the newer pass"

fresh Running
mksnap 20260301T000000Z "verified 2026-03-01T00:00:00Z" "restore-test passed 2026-03-02T00:00:00Z"
mksnap 20260302T000000Z "verified 2026-03-02T00:00:00Z" "restore-test failed 2026-03-04T00:00:00Z"
t_run "'${SVC}' status"
t_expect_out "restore test: last failed 2026-03-04T00:00:00Z (20260302T000000Z)" "status shows last failed when a failure follows the last pass"

fresh Running
mksnap 20260301T000000Z "verified 2026-03-01T00:00:00Z" "restore-test failed 2026-03-05T00:00:00Z"
mksnap 20260302T000000Z "verified 2026-03-02T00:00:00Z" "restore-test failed 2026-03-02T00:00:00Z"
t_run "'${SVC}' status"
t_expect_out "restore test: last failed 2026-03-05T00:00:00Z (20260301T000000Z)" "status shows the newest failure across snapshots, not the first one found"

fresh Running
mksnap 20260301T000000Z "verified 2026-03-01T00:00:00Z" "restore-test failed not-a-time"
t_run "'${SVC}' status"
t_expect_rc 1 "status exits 1 when a restore-test failed time cannot be read"
t_expect_out "cannot read the time" "...and says so"
echo "${SNAPDIR}" >>"${T_STATE}/excluded"
t_run "'${SVC}' status"
t_expect_out "warning: the snapshot directory ${SNAPDIR} is excluded from Time Machine" "status warns when the snapshot directory is excluded"
t_tm_plist Encrypted Unencrypted
t_run "'${SVC}' status"
t_expect_out "warning: the Time Machine destination DEST-2 reports LastKnownEncryptionState Unencrypted" "status warns on a destination that is not Encrypted"
t_expect_no_out "DEST-1 reports" "...and not on the encrypted one"
rm -f "${T_STATE}/tm.plist"
t_run "'${SVC}' status"
t_expect_out "warning: cannot read the Time Machine destination's encryption state" "status warns, rather than stay silent, when macOS reports nothing"
t_expect_log "defaults export /Library/Preferences/com.apple.TimeMachine -" "the state is read without root, from the exported preferences"

fresh Running
t_tm_plist Encrypted
t_run "'${SVC}' status"
t_expect_no_out "LastKnownEncryptionState" "status prints no encryption warning for an Encrypted destination"
fresh Running
t_tm_plist Unencrypted
t_run "'${SVC}' backup"
t_expect_rc 0 "backup still runs with an unencrypted destination"
t_expect_out "warning: the Time Machine destination DEST-1 reports LastKnownEncryptionState Unencrypted" "backup warns on a destination that is not Encrypted"
fresh Running
echo "${SNAPDIR}" >>"${T_STATE}/excluded"
t_run "'${SVC}' backup"
t_expect_out "warning: the snapshot directory ${SNAPDIR} is excluded from Time Machine" "backup warns when the snapshot directory is excluded"

# ===== the sparse helper (lib/sparse_image.py) on real sparse files (#69) =====
HELPER="${T_ROOT}/lib/sparse_image.py"
SP="${T_TMP}/sparse"
mkdir -p "${SP}"
# helper_run <args...>: python3 -I runs the helper; T_OUT holds its stdout and stderr, T_RC its status.
helper_run() {
  T_OUT="$(python3 -I "${HELPER}" "$@" 2>&1)"
  T_RC=$?
}
# hash_of <file>: the helper's hash of a file, alone.
hash_of() { python3 -I "${HELPER}" hash "$1" | cut -d ' ' -f 1; }
# REF_SRC: the canonical form written out in full, reading every byte, as the spec states it. The
# helper must agree with it on files small enough to read whole.
REF_SRC='
import hashlib, sys
W = 1 << 20
data = open(sys.argv[1], "rb").read()
h = hashlib.sha256(b"size=%d\n" % len(data))
for i in range((len(data) + W - 1) // W):
    win = data[i * W : (i + 1) * W]
    if win.count(0) == len(win):
        continue
    h.update(i.to_bytes(8, "big") + len(win).to_bytes(8, "big") + win)
print(h.hexdigest())
'
# mkmixed <file> <holes|zeros>: 3 MiB + 17 bytes, 'hello' in window 0, a last partial window with
# 'tail', and window 1 either a hole or 1 MiB of zeros written as data.
mkmixed() {
  truncate -s $((3 * 1048576 + 17)) "$1"
  printf 'hello' | dd of="$1" bs=1 seek=100 conv=notrunc 2>/dev/null
  if [ "$2" = zeros ]; then dd if=/dev/zero of="$1" bs=1048576 seek=1 count=1 conv=notrunc 2>/dev/null; fi
  printf 'tail' | dd of="$1" bs=1 seek=$((3 * 1048576 + 10)) conv=notrunc 2>/dev/null
}
mkmixed "${SP}/holed" holes
mkmixed "${SP}/zeroed" zeros

helper_run hash "${SP}/holed"
t_expect_rc_helper() { if [ "${T_RC}" = "$1" ]; then t_pass "$2"; else t_fail "$2" "expected rc $1, got ${T_RC}; output: ${T_OUT}"; fi; }
t_expect_rc_helper 0 "the helper hashes a sparse file"
t_expect_eq "$(printf '%s' "${T_OUT}" | cut -d ' ' -f 1)" "$(python3 -I -c "${REF_SRC}" "${SP}/holed")" "...to the canonical form the spec states, read in full"
if [[ "${T_OUT}" =~ ^[0-9a-f]{64}\ [0-9]+$ ]]; then t_pass "the helper's output is '<64 hex> <data bytes read>'"; else t_fail "the helper's output is '<64 hex> <data bytes read>'" "${T_OUT}"; fi
t_expect_eq "$(printf '%s' "${T_OUT}" | cut -d ' ' -f 2)" "1048593" "...and it read 1 MiB of window 0 and the 17-byte last window: the holes are not read"
helper_run hash "${SP}/zeroed"
t_expect_eq "$(printf '%s' "${T_OUT}" | cut -d ' ' -f 2)" "2097169" "a window of zeros written as data is read, as data"
t_expect_eq "$(hash_of "${SP}/zeroed")" "$(hash_of "${SP}/holed")" "a hole and a run of zeros hash the same: the hash does not depend on the layout"
t_expect_test "...and the two layouts differ (the zero-filled file allocates more)" "$("${REAL_DU}" -k "${SP}/zeroed" | cut -f 1)" -gt "$("${REAL_DU}" -k "${SP}/holed" | cut -f 1)"

helper_run copy "${SP}/holed" "${SP}/copyof"
t_expect_rc_helper 0 "the helper copies a sparse file"
t_expect_eq "$(printf '%s' "${T_OUT}" | cut -d ' ' -f 1)" "$(hash_of "${SP}/holed")" "the copy's printed hash is the source's canonical hash"
t_expect_eq "$(hash_of "${SP}/copyof")" "$(hash_of "${SP}/holed")" "the copy hashes equal to its source"
t_expect_eq "$(cmp "${SP}/copyof" "${SP}/holed" && echo same)" "same" "the copy's bytes are the source's"
t_expect_eq "$(stat -f %Lp "${SP}/copyof")" "600" "the copy is made mode 0600"
t_expect_test "the copy stays sparse: it allocates no more than its source" "$("${REAL_DU}" -k "${SP}/copyof" | cut -f 1)" -le "$("${REAL_DU}" -k "${SP}/holed" | cut -f 1)"
printf 'Z' | dd of="${SP}/copyof" bs=1 seek=1048600 conv=notrunc 2>/dev/null
t_expect_test "a one-byte change inside a hole changes the hash" "$(hash_of "${SP}/copyof")" != "$(hash_of "${SP}/holed")"

truncate -s 256G "${SP}/big"
printf 'hello' | dd of="${SP}/big" bs=1 seek=100 conv=notrunc 2>/dev/null
printf 'world' | dd of="${SP}/big" bs=1 seek=$((200 * 1073741824)) conv=notrunc 2>/dev/null
SECONDS=0
helper_run hash "${SP}/big"
t_expect_rc_helper 0 "the helper hashes a 256 GiB sparse image"
t_expect_test "...in under 5 seconds, as its data is read and not its 256 GiB of holes" "${SECONDS}" -lt 5
t_expect_eq "$(printf '%s' "${T_OUT}" | cut -d ' ' -f 2)" "2097152" "...having read two 1 MiB windows of data"
SECONDS=0
helper_run copy "${SP}/big" "${SP}/bigcopy"
t_expect_rc_helper 0 "the helper copies a 256 GiB sparse image"
t_expect_test "...in under 5 seconds" "${SECONDS}" -lt 5
t_expect_eq "$(wc -c <"${SP}/bigcopy" | tr -d ' ')" "274877906944" "...to a file of the same logical size"
t_expect_test "...that allocates only its data" "$("${REAL_DU}" -k "${SP}/bigcopy" | cut -f 1)" -lt 1024
t_expect_eq "$(printf '%s' "${T_OUT}" | cut -d ' ' -f 1)" "$(hash_of "${SP}/big")" "...and whose copy hash is the source's"

printf 'keep' >"${SP}/existing"
helper_run copy "${SP}/holed" "${SP}/existing"
t_expect_rc_helper 1 "a copy onto an existing file exits 1"
t_expect_out "already exists" "...and says so"
t_expect_eq "$(cat "${SP}/existing")" "keep" "...and leaves the existing file as it was"

helper_run hash "${SP}/nonexistent"
t_expect_rc_helper 1 "a missing file exits 1"
t_expect_out "services: sparse_image:" "...naming the helper"
helper_run hash
t_expect_rc_helper 1 "the helper with no subcommand exits 1"

# A shim that removes os.SEEK_DATA, and one whose lseek fails with EINVAL: neither may fall back
# to a full read, so each must exit 1 with a message.
cat >"${SP}/noseek.py" <<PY
import os, runpy, sys
del os.SEEK_DATA
sys.argv = ["sparse_image.py", "hash", sys.argv[1]]
runpy.run_path("${HELPER}", run_name="__main__")
PY
cat >"${SP}/badseek.py" <<PY
import errno, os, runpy, sys
def broken(fd, pos, how):
    raise OSError(errno.EINVAL, "Invalid argument")
os.lseek = broken
sys.argv = ["sparse_image.py", "hash", sys.argv[1]]
runpy.run_path("${HELPER}", run_name="__main__")
PY
T_OUT="$(python3 -I "${SP}/noseek.py" "${SP}/holed" 2>&1)"
T_RC=$?
t_expect_rc_helper 1 "without os.SEEK_DATA the helper exits 1, and reads nothing"
t_expect_out "os.SEEK_DATA" "...and says why"
T_OUT="$(python3 -I "${SP}/badseek.py" "${SP}/holed" 2>&1)"
T_RC=$?
t_expect_rc_helper 1 "a lseek that fails with anything but ENXIO exits 1"
t_expect_out "lseek SEEK_DATA failed" "...and says so, rather than reading the holes"

# ===== backup.log: the phase lines, in order, and ok last (#69) =====
fresh Running
t_run "'${SVC}' backup"
t_expect_rc 0 "a backup for the phase log succeeds"
LOGLINES="$(awk '{ sub(/^[^ ]+ [^ ]+ /, ""); print }' "${SNAPDIR}/backup.log" | sed -E 's/ [0-9]+s$/ Ns/; s/read [0-9]+ bytes/read N bytes/')"
t_expect_eq "$(printf '%s\n' "${LOGLINES}" | tr '\n' '|')" "phase stop Ns|phase copy Ns|copy read N bytes of data|phase restart Ns|phase copy-hash Ns|phase verify Ns|phase prune Ns|downtime Ns|total Ns|ok|" "the backup log holds the phases in order, then downtime and total, and ok last"
t_expect_eq "$(tail -n 1 "${SNAPDIR}/backup.log" | awk '{ print $NF }')" "ok" "the ok line is the last line of a good run"
t_expect_eq "$(grep -c ' downtime [0-9]*s$' "${SNAPDIR}/backup.log")" "1" "the run logs one downtime line"
t_expect_test "...and the downtime is no more than the total" "$(sed -n 's/.* downtime \([0-9]*\)s$/\1/p' "${SNAPDIR}/backup.log")" -le "$(sed -n 's/.* total \([0-9]*\)s$/\1/p' "${SNAPDIR}/backup.log")"
t_run "'${SVC}' status"
t_expect_rc 0 "status still reads a backup.log that holds phase lines"
t_expect_no_out "downtime" "...and prints none of the phase lines"
t_expect_no_out "last backup" "a good backup's status prints no last backup line (#77)"
t_expect_no_out "did not start again" "...and no restart warning"
t_expect_eq "$(grep -c '^restart failed' "${SNAPDIR}/$(snapshots | head -n 1)/status")" "0" "a good backup's snapshot records no restart failure"

fresh Stopped
t_run "'${SVC}' backup"
t_expect_rc 0 "a backup of a stopped VM succeeds"
t_expect_eq "$(grep -c ' phase stop 0s$' "${SNAPDIR}/backup.log")" "1" "a stopped VM's stop phase is 0s"
t_expect_eq "$(grep -c ' downtime 0s$' "${SNAPDIR}/backup.log")" "1" "a stopped VM's downtime is 0s"
t_expect_eq "$(grep -c 'phase restart' "${SNAPDIR}/backup.log")" "0" "a stopped VM has no restart phase"

fresh Running
t_run "'${SVC}' backup --pre-upgrade"
t_expect_rc 0 "a pre-upgrade backup succeeds"
t_expect_eq "$(grep -c 'phase restart' "${SNAPDIR}/backup.log")" "0" "a pre-upgrade backup has no restart phase: the VM stays stopped"
t_expect_eq "$(grep -c ' downtime [0-9]*s$' "${SNAPDIR}/backup.log")" "1" "...and still logs its downtime, to the manifest"
t_expect_eq "$(tail -n 1 "${SNAPDIR}/backup.log" | awk '{ print $NF }')" "ok" "...and still ends with ok"

fresh Running
touch "${T_STATE}/copy_corrupt"
t_run "'${SVC}' backup"
t_expect_rc 1 "a backup whose copy differs fails"
t_expect_eq "$(grep -c ' phase stop ' "${SNAPDIR}/backup.log")" "1" "a failed backup logs the stop phase it completed"
t_expect_eq "$(grep -c ' phase copy ' "${SNAPDIR}/backup.log")" "1" "...the copy phase"
t_expect_eq "$(grep -c ' phase copy-hash ' "${SNAPDIR}/backup.log")" "1" "...and the copy-hash phase that found the difference"
t_expect_eq "$(grep -c 'discarded: the copy' "${SNAPDIR}/backup.log")" "1" "...then its outcome"
t_expect_eq "$(grep -c ' ok$' "${SNAPDIR}/backup.log")" "0" "...and no ok line"

fresh Running
touch "${T_STATE}/copy_start_vm"
t_run "'${SVC}' backup"
t_expect_rc 1 "a backup whose VM started during the copy fails"
t_expect_eq "$(grep -c ' phase copy ' "${SNAPDIR}/backup.log")" "1" "...and logs its copy phase"
t_expect_eq "$(grep -c 'phase restart' "${SNAPDIR}/backup.log")" "0" "...and no restart phase, since nothing restarted"

# ===== the VM did not start again after the copy (#77): the outcome is not ok, the status says so =====
fresh Running
touch "${T_STATE}/start_fail"
t_run "'${SVC}' backup"
rm -f "${T_STATE}/start_fail"
t_expect_rc 1 "a backup whose VM did not start again exits 1"
t_expect_out "the services VM did not start again; run bin/services up" "...and names the failed restart"
t_expect_out ": verified, but the VM did not restart" "...and prints that outcome for the snapshot"
t_expect_no_out ": ok" "...and prints no ok line"
t_expect_eq "$(tail -n 1 "${SNAPDIR}/backup.log" | sed -E 's/^[^ ]+ [^ ]+ //')" "verified, but the VM did not restart" "backup.log's last line is the restart outcome"
t_expect_eq "$(grep -c ' ok$' "${SNAPDIR}/backup.log")" "0" "...and no line of backup.log ends in ok"
t_expect_eq "$(grep -c ' phase restart ' "${SNAPDIR}/backup.log")" "1" "...and logs the restart phase it attempted"
SNAP="$(snapshots | head -n 1)"
t_expect_eq "$(snapshots | wc -l | tr -d ' ')" "1" "...and keeps its snapshot"
t_expect_eq "$(grep -c '^verified ' "${SNAPDIR}/${SNAP}/status")" "1" "...which is still verified"
t_expect_eq "$(grep -c '^restart failed [0-9]\{4\}-[0-9][0-9]-[0-9][0-9]T[0-9][0-9]:[0-9][0-9]:[0-9][0-9]Z$' "${SNAPDIR}/${SNAP}/status")" "1" "...and its status records restart failed with a UTC time"
t_run "'${SVC}' status"
t_expect_rc 0 "status exits 0 for a restart warning: a warning never changes the exit status"
t_expect_out "  last backup: verified, but the VM did not restart afterwards (" "status prints the last backup line"
t_expect_out "warning: the services VM did not start again after the newest backup (${SNAP}); run bin/services up if it is still down" "...and warns, naming the snapshot and the command"
rm -rf "${SNAPDIR}/backup.log"

# ===== the VM did not start again, then the verify fails (#77): the kept snapshot's status says so =====
fresh Running
touch "${T_STATE}/start_fail"
t_run "${SNAP_LIBS}; cmd_verify() { echo 'verify stubbed to fail' >&2; return 1; }; cmd_backup"
rm -f "${T_STATE}/start_fail"
t_expect_rc 1 "a backup whose VM did not start again and whose verify fails exits 1"
t_expect_eq "$(snapshots | wc -l | tr -d ' ')" "1" "...and keeps its snapshot, since a failed verify deletes nothing"
SNAP="$(snapshots | head -n 1)"
t_expect_eq "$(grep -c '^restart failed [0-9]\{4\}-[0-9][0-9]-[0-9][0-9]T[0-9][0-9]:[0-9][0-9]:[0-9][0-9]Z$' "${SNAPDIR}/${SNAP}/status")" "1" "...and its status records restart failed with a UTC time"
t_expect_eq "$(grep -c '^verified ' "${SNAPDIR}/${SNAP}/status")" "0" "...and, since it did not verify, its status has no verified line"
t_expect_eq "$(tail -n 1 "${SNAPDIR}/backup.log" | sed -E 's/^[^ ]+ [^ ]+ //')" "failed: verify (kept, nothing pruned)" "backup.log's last line is the failed: verify outcome"
t_expect_eq "$(grep -c ' ok$' "${SNAPDIR}/backup.log")" "0" "...and no line of backup.log ends in ok"
rm -rf "${SNAPDIR}/backup.log"

# ===== a prune that fails (#77): the outcome is not ok, and the final line names retention =====
fresh Running
t_run "${SNAP_LIBS}; snapshot_prune() { echo 'prune stubbed to fail' >&2; return 1; }; cmd_backup"
t_expect_rc 1 "a backup whose prune fails exits 1"
t_expect_out "retention could not delete every released snapshot" "...and names the failed prune"
t_expect_out ": verified, but retention could not delete every released snapshot" "...and prints that outcome for the snapshot"
t_expect_no_out ": ok" "...and prints no ok line"
t_expect_eq "$(tail -n 1 "${SNAPDIR}/backup.log" | sed -E 's/^[^ ]+ [^ ]+ //')" "verified, but retention could not delete every released snapshot" "backup.log's last line is the prune outcome"
t_expect_eq "$(grep -c ' ok$' "${SNAPDIR}/backup.log")" "0" "...and no line of backup.log ends in ok"
t_expect_eq "$(grep -c ' phase prune ' "${SNAPDIR}/backup.log")" "1" "...and logs the prune phase it ran"
t_expect_eq "$(grep -c '^restart failed' "${SNAPDIR}/$(snapshots | head -n 1)/status")" "0" "...and records no restart failure: the VM did start"
rm -rf "${SNAPDIR}/backup.log"

# ===== the VM did not start again and the prune fails (#77): the final line names both =====
fresh Running
touch "${T_STATE}/start_fail"
t_run "${SNAP_LIBS}; snapshot_prune() { echo 'prune stubbed to fail' >&2; return 1; }; cmd_backup"
rm -f "${T_STATE}/start_fail"
t_expect_rc 1 "a backup whose VM did not start again and whose prune fails exits 1"
t_expect_out ": verified, but the VM did not restart and retention could not delete every released snapshot" "...and prints an outcome that names both"
t_expect_no_out ": ok" "...and prints no ok line"
t_expect_eq "$(tail -n 1 "${SNAPDIR}/backup.log" | sed -E 's/^[^ ]+ [^ ]+ //')" "verified, but the VM did not restart and retention could not delete every released snapshot" "backup.log's last line names both"
t_expect_eq "$(grep -c '^restart failed [0-9]\{4\}-[0-9][0-9]-[0-9][0-9]T[0-9][0-9]:[0-9][0-9]:[0-9][0-9]Z$' "${SNAPDIR}/$(snapshots | head -n 1)/status")" "1" "...and the restart-failed record is still written"
rm -rf "${SNAPDIR}/backup.log"

# ===== the VM did not start again, then the copy's hash differs (#77): the discard says so =====
fresh Running
touch "${T_STATE}/start_fail"
touch "${T_STATE}/copy_corrupt"
t_run "'${SVC}' backup"
rm -f "${T_STATE}/start_fail" "${T_STATE}/copy_corrupt"
t_expect_rc 1 "a backup whose VM did not start again and whose copy differs exits 1"
t_expect_eq "$(tail -n 1 "${SNAPDIR}/backup.log" | sed -E 's/^[^ ]+ [^ ]+ //')" "discarded: the copy's hash differs; the VM did not restart" "backup.log's last line says the VM did not restart, though the snapshot is discarded"
t_expect_eq "$(snapshots | wc -l | tr -d ' ')" "0" "...and the discarded snapshot is gone"
rm -rf "${SNAPDIR}/backup.log"

# ===== a backup.log that cannot be written (#77): the run still restarts the VM, and exits 1 =====
fresh Running
mkdir -p "${SNAPDIR}/backup.log"
chmod 700 "${SNAPDIR}"
t_run "'${SVC}' backup"
t_expect_rc 1 "a backup whose backup.log cannot be written exits 1"
t_expect_out "cannot append to ${SNAPDIR}/backup.log" "...and names the log it cannot append to"
t_expect_out "${SNAPDIR}/backup.log could not be written, so the run" "...and says the run has no durable record"
t_expect_no_out ": ok" "...and prints no ok line"
t_expect_log "limactl start" "...and still restarts the VM: a log problem does not leave it down"
t_expect_eq "$(grep -l '^verified ' "${SNAPDIR}"/*/status 2>/dev/null | wc -l | tr -d ' ')" "1" "...and keeps the snapshot it verified"
t_expect_test "...and the running VM is running again" "$(grep -c '"status":"Running"' "${T_STATE}/instances.json")" -eq 1
rm -rf "${SNAPDIR}/backup.log"

# ===== static: what may erase =====
t_run "cd '${T_ROOT}' && grep -rn 'disk delete' lib bin | grep -v -e '^[^:]*:[0-9]*:[[:space:]]*#' | grep -v '^lib/restore_test.sh:'"
t_expect_rc 1 "no file in lib/ or bin/ outside the restore test's fence runs limactl disk delete"
t_run "cd '${T_ROOT}' && grep -rlE 'rm +-[a-zA-Z]*r' lib bin | sort | tr '\\n' ' '"
t_expect_eq "${T_OUT}" "lib/runner.sh lib/snapshot.sh lib/vm.sh " "only the lock, the runner's temporary directory and the snapshot library remove directories"
t_run "cd '${T_ROOT}' && awk '/^[a-z_]+\\(\\) *\\{/ { fn = \$1 } /rm +-[a-zA-Z]*r/ && !/^[[:space:]]*#/ { print fn }' lib/snapshot.sh | sort -u | tr '\\n' ' '"
t_expect_eq "${T_OUT}" "_snapshot_discard() " "the only rm -r of a snapshot directory is _snapshot_discard"
t_run "cd '${T_ROOT}' && awk '/^[a-z_]+\\(\\) *\\{/ { fn = \$1 } /_snapshot_discard[ \"]/ && !/_snapshot_discard\\(\\)/ && !/^[[:space:]]*#/ { print fn }' lib/*.sh bin/services | sort -u | tr '\\n' ' '"
t_expect_eq "${T_OUT}" "_backup_abort() snapshot_prune() " "only prune and the backup's discard of its own new snapshot call it"

t_summary

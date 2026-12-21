#!/usr/bin/env bash
# tests/check-finder-files.sh - the Finder files the Mac leaves beside the services host's data
# (vergil-services#129). limactl 2.3.1 reads every entry of ~/.lima/_disks and ~/.lima, so the
# limactl wrapper in lib/config.sh removes a regular .DS_Store from those two directories before
# each call, and says so on stderr; a symlink, a directory and every other entry stay. The
# snapshot listings (lib/snapshot.sh, lib/vm.sh) skip .DS_Store and ._* by name. limactl and rm
# are stubs; the snapshot listings run on a throwaway HOME.
set -uo pipefail
# shellcheck source=/dev/null
source "$(dirname "$0")/lib/macos-stubs.sh"

t_init
t_setup_services

LIBS="${T_LIBS}"
DISKS="${HOME}/.lima/_disks"
LIMA="${HOME}/.lima"
SNAP="${HOME}/dev/services-snapshots"

# reset: an empty ~/.lima with the data disk's directory, and an empty call log.
reset() {
  : >"${T_LOG}"
  rm -rf "${LIMA}" "${SNAP}"
  mkdir -p "${DISKS}"
  : >"${T_STATE}/disks.json"
}

# The limactl stub logs the state of the file when it is called, so a check can tell the
# removal came before the call. It echoes its stdin on stdout, and exits with PROBE_RC.
t_stub limactl <<'EOF'
echo "limactl $* ds=$([ -e "${HOME}/.lima/_disks/.DS_Store" ] && echo present || echo absent)" >>"${T_LOG}"
cat
exit "${PROBE_RC:-0}"
EOF

# is_finder_file: exactly .DS_Store and ._* are Finder files; nothing else is.
t_run "${LIBS}; is_finder_file .DS_Store && is_finder_file ._x && is_finder_file ._ && ! is_finder_file DS_Store && ! is_finder_file README && ! is_finder_file .DS_Store.bak && ! is_finder_file x._y && echo yes"
t_expect_rc 0 "is_finder_file runs"
t_expect_out "yes" "is_finder_file is true for .DS_Store and ._* and false for other names"

# --- the limactl wrapper: a regular .DS_Store is removed before the call ---
reset
printf 'finder' >"${DISKS}/.DS_Store"
t_run "${LIBS}; echo body | limactl disk list --json"
t_expect_rc 0 "limactl succeeds with a Finder .DS_Store in _disks"
t_expect_test "the .DS_Store in _disks is removed" ! -e "${DISKS}/.DS_Store"
t_expect_out "services: removed Finder's .DS_Store from ${DISKS} (limactl 2.3.1 reads every entry there as a disk or instance)" "the removal is named in one line on stderr"
t_expect_eq "$(grep -c 'removed Finder' <<<"${T_OUT}")" "1" "the removal is said once"
t_expect_log "limactl disk list --json ds=absent" "limactl runs after the .DS_Store is gone"
t_expect_no_log "ds=present" "limactl never sees the .DS_Store"
t_expect_out "body" "limactl reads the caller's stdin"

reset
printf 'finder' >"${LIMA}/.DS_Store"
mkdir -p "${DISKS}"
t_run "${LIBS}; limactl list --json"
t_expect_rc 0 "limactl succeeds with a Finder .DS_Store in ~/.lima"
t_expect_test "the .DS_Store in ~/.lima is removed" ! -e "${LIMA}/.DS_Store"
t_expect_out "services: removed Finder's .DS_Store from ${LIMA} (limactl 2.3.1 reads every entry there as a disk or instance)" "the ~/.lima removal is named in one line"

reset
printf 'a' >"${DISKS}/.DS_Store"
printf 'b' >"${LIMA}/.DS_Store"
t_run "${LIBS}; limactl list --json"
t_expect_test "the .DS_Store in _disks is removed with the one in ~/.lima" ! -e "${DISKS}/.DS_Store"
t_expect_test "the .DS_Store in ~/.lima is removed with the one in _disks" ! -e "${LIMA}/.DS_Store"
t_expect_eq "$(grep -c 'removed Finder' <<<"${T_OUT}")" "2" "each directory's removal is named on its own line"

# --- the wrapper leaves everything else alone ---
reset
printf 'target' >"${T_TMP}/target"
ln -s "${T_TMP}/target" "${DISKS}/.DS_Store"
t_run "${LIBS}; limactl disk list --json"
t_expect_rc 0 "limactl succeeds with a symlink named .DS_Store"
t_expect_test "a symlink named .DS_Store is kept" -L "${DISKS}/.DS_Store"
t_expect_test "the symlink's target is kept" -f "${T_TMP}/target"
t_expect_no_out "removed Finder" "a symlink named .DS_Store gets no removal line"

reset
mkdir "${DISKS}/.DS_Store"
t_run "${LIBS}; limactl disk list --json"
t_expect_rc 0 "limactl succeeds with a directory named .DS_Store"
t_expect_test "a directory named .DS_Store is kept" -d "${DISKS}/.DS_Store"
t_expect_no_out "removed Finder" "a directory named .DS_Store gets no removal line"

reset
printf 'x' >"${DISKS}/._x"
printf 'x' >"${DISKS}/README"
printf 'x' >"${LIMA}/._x"
printf 'x' >"${LIMA}/README"
t_run "${LIBS}; limactl list --json"
t_expect_rc 0 "limactl succeeds beside other files"
t_expect_test "._x and README are kept in _disks and ~/.lima" -f "${DISKS}/._x" -a -f "${DISKS}/README" -a -f "${LIMA}/._x" -a -f "${LIMA}/README"
t_expect_no_out "removed Finder" "other files get no removal line"

# --- no .DS_Store: no line, and limactl runs ---
reset
t_run "${LIBS}; limactl disk list --json"
t_expect_rc 0 "limactl succeeds with no Finder file"
t_expect_no_out "removed Finder" "no removal line when there is no .DS_Store"
t_expect_log "limactl disk list --json" "limactl is called when there is no .DS_Store"

# --- the exit status and stdin are limactl's own ---
reset
printf 'finder' >"${DISKS}/.DS_Store"
t_run "${LIBS}; export PROBE_RC=7; printf piped-input-7 | limactl list --json"
t_expect_rc 7 "the wrapper returns limactl's exit status"
t_expect_out "piped-input-7" "the wrapper passes stdin through"

# --- a failed removal is an error, and limactl does not run ---
# rm refuses a .DS_Store and runs the real rm for anything else (the test's cleanup too).
REAL_RM="$(command -v rm)"
t_stub rm <<EOF
case "\$*" in *DS_Store*) echo "rm stub: refused to remove a .DS_Store" >&2; exit 1 ;; esac
exec ${REAL_RM} "\$@"
EOF
reset
printf 'finder' >"${DISKS}/.DS_Store"
t_run "${LIBS}; limactl disk list --json"
t_expect_rc 1 "a failed removal makes the wrapper exit 1"
t_expect_out "cannot remove Finder's .DS_Store from ${DISKS}" "a failed removal is named"
t_expect_no_log "limactl disk list" "limactl does not run after a failed removal"
t_expect_test "the .DS_Store the failed removal kept is still there" -f "${DISKS}/.DS_Store"

# --- the schedule's tool check still detects a missing limactl ---
reset
t_run "${LIBS}; source '${T_ROOT}/lib/schedule.sh'; SCHEDULE_PATH=/nonexistent-tool-dir; _schedule_tool_path limactl"
t_expect_rc 1 "the schedule's tool check fails for a limactl that is not on its PATH, though limactl is a function"
t_run "${LIBS}; source '${T_ROOT}/lib/schedule.sh'; SCHEDULE_PATH='${T_STUBS}:/usr/bin:/bin'; _schedule_tool_path limactl"
t_expect_rc 0 "the schedule's tool check finds limactl on its PATH"

# --- snapshot listings skip Finder files by name ---
reset
SNAP_LIBS="${T_LIBS}; source '${T_ROOT}/lib/forgejo.sh'; source '${T_ROOT}/lib/snapshot.sh'"
mkdir -p "${SNAP}/20260101T000000Z" "${SNAP}/20260102T000000Z" "${SNAP}/._x" "${SNAP}/.DS_Store"
: >"${SNAP}/20260101T000000Z/.vrg-services-snapshot"
: >"${SNAP}/20260101T000000Z/datadisk"
: >"${SNAP}/20260102T000000Z/datadisk"
: >"${SNAP}/._x/datadisk"
: >"${SNAP}/.DS_Store/datadisk"
# dotglob makes the glob match the dotfiles, so the explicit skip is what keeps them out: the
# unmarked listing would otherwise name ._x and .DS_Store, each holding a datadisk and no marker.
t_run "${SNAP_LIBS}; shopt -s dotglob; _snapshots_newest_first"
t_expect_eq "${T_OUT}" "20260101T000000Z" "the snapshot listing names the marked snapshot and no Finder file"
t_run "${SNAP_LIBS}; shopt -s dotglob; _unmarked_snapshots | sed 's,.*/,,'"
t_expect_eq "${T_OUT}" "20260102T000000Z" "the unmarked listing names the unmarked snapshot and neither ._x nor .DS_Store"

t_summary

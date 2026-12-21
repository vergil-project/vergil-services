#!/usr/bin/env bash
# lib/snapshot.sh - snapshots of the data disk: backup, verify, retention (prune), restore
# and the snapshot fields of `status`. Sourced by bin/services after lib/forgejo.sh. Runs on
# the Mac under Bash 5, with the BSD forms of every tool.
#
# A snapshot is a directory <SERVICES_SNAPSHOT_DIR>/<UTC stamp>/ holding the disk's image
# (`datadisk`, a sparse copy made by lib/sparse_image.py, which reads and writes only the
# image's allocated extents: docs/decisions/0001-bootstrap-spike.md, SNAPSHOT_COPY, and its
# note on #69), `manifest.txt`, the marker file and `status`. Every snapshot holds the
# instance secrets, so the snapshot directory is mode 0700 and every file in it is made
# under umask 077. The commands here never take the lifecycle lock: bin/services takes it
# once, for the command the human or the schedule ran.
#
# status file, one line per fact, written only by the commands named:
#   verified <UTC time>              cmd_verify
#   restore-test passed <UTC time>   the restore test (lib/restore_test.sh)
#   restore-test failed <UTC time>   the restore test, when it did not pass
#   upgrade-succeeded <UTC time>     cmd_upgrade, on a pre-upgrade snapshot
#   restart failed <UTC time>        cmd_backup, when the VM did not start again after the copy and
#                                    the snapshot directory is kept, verified or not (the verified
#                                    line stays as it is)
#
# backup.log, one line per outcome: "<UTC time> <snapshot or -> <outcome>". A backup that runs
# logs, before its final outcome, one line per phase it completed, in order:
#   phase stop <N>s         stopping the stack and the VM (0s when the VM was not running)
#   phase copy <N>s         the sparse copy, with the source's hash
#   copy read <B> bytes of data   the data bytes the copy read from the source
#   phase restart <N>s      starting the VM and the stack (omitted when not restarted)
#   phase copy-hash <N>s    the copy's hash, after the restart
#   phase verify <N>s       cmd_verify
#   phase prune <N>s        retention
#   downtime <N>s           from the stop to the end of the restart, or to the manifest when the
#                           VM is not restarted (a pre-upgrade backup); 0s when it was not running
#   total <N>s              the whole run
# and then the final outcome, which is never "ok" unless the run was good:
#   ok                                    a good run
#   verified, but the VM did not restart  the snapshot verified but the VM did not start again
#                                         after the copy
#   verified, but retention could not delete every released snapshot
#                                         the snapshot verified, but a prune failed
#   verified, but the VM did not restart and retention could not delete every released snapshot
#                                         both of the above
# The run exits 1 in the three non-ok cases, and the snapshot's status records "restart failed"
# when the VM did not start again. A failed run logs the phases it completed and then its failure
# outcome. A failure after a failed restart that discards the snapshot (the copy's hash or size is
# wrong, or it cannot be hashed or sized) ends in its failure outcome with "; the VM did not restart"
# appended; a failure that keeps the snapshot (verify) keeps its outcome as it was, and its status
# records "restart failed". A run whose backup.log cannot be appended to still finishes (the VM is
# restarted), but exits 1 and names the missing record. A scheduled run that finds the lifecycle
# lock held adds "skipped: lifecycle lock held by <command> (PID n)".

# shellcheck disable=SC2034 # BACKUP_SNAPSHOT is read by lib/upgrade.sh, which shellcheck cannot see file by file
SNAPSHOT_KEEP=7                    # prune keeps this many verified snapshots
SNAPSHOT_SLACK_KIB=65536           # 64 MiB: the size bound's slack (SNAPSHOT_COPY)
SNAPSHOT_IMAGE="datadisk"
SNAPSHOT_SPARSE_HELPER="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/sparse_image.py"
SNAPSHOT_STAMP_RE='^[0-9]{8}T[0-9]{6}Z$'
SNAPSHOT_STALE_SECONDS=172800      # two days
RESTORE_TEST_STALE_SECONDS=$((8 * 86400))   # eight days: a weekly restore test that has not passed by then was missed
TM_PREFERENCES="/Library/Preferences/com.apple.TimeMachine"
BACKUP_SNAPSHOT=""                 # the name of the snapshot the last cmd_backup made

# warn <message>...: print a warning line on stderr; a warning never changes an exit status.
warn() { echo "services: warning: $*" >&2; }

_utc_stamp() { date -u +%Y%m%dT%H%M%SZ; }
_utc_iso() { date -u +%Y-%m-%dT%H:%M:%SZ; }

# _sha256 <file>: print the file's sha256, as macOS's `shasum -a 256` reports it.
_sha256() {
  local out hash
  out="$(shasum -a 256 "$1")" || { err "shasum -a 256 failed for $1"; return 1; }
  hash="${out%% *}"
  [[ "${hash}" =~ ^[0-9a-f]{64}$ ]] || { err "shasum printed something unexpected for $1: ${out}"; return 1; }
  printf '%s\n' "${hash}"
}

# _sparse_parse <helper output> <what>: exit 1 unless the output is "<64 hex> <number>", the
# form lib/sparse_image.py prints.
_sparse_parse() {
  [[ "$1" =~ ^[0-9a-f]{64}\ [0-9]+$ ]] || { err "sparse_image.py printed something unexpected for $2: $1"; return 1; }
}

# _sparse_hash <file>: print the file's canonical sparse hash (lib/sparse_image.py hash). It
# reads only the allocated extents, so it takes the time the data takes, not the logical size.
_sparse_hash() {
  local py out
  py="$(services_python)" || return 1
  out="$("${py}" -I "${SNAPSHOT_SPARSE_HELPER}" hash "$1")" || { err "the sparse hash of $1 failed"; return 1; }
  _sparse_parse "${out}" "$1" || return 1
  printf '%s\n' "${out%% *}"
}

# _sparse_copy <src> <dst>: copy the image sparsely into a new file (lib/sparse_image.py copy),
# and print "<64 hex> <data bytes read>": the canonical hash of what was read from the source.
_sparse_copy() {
  local py out
  py="$(services_python)" || return 1
  out="$("${py}" -I "${SNAPSHOT_SPARSE_HELPER}" copy "$1" "$2")" || { err "the sparse copy of $1 to $2 failed"; return 1; }
  _sparse_parse "${out}" "the copy of $1" || return 1
  printf '%s\n' "${out}"
}

# _du_kib <file>: print the file's allocated size in KiB (`du -k`).
_du_kib() {
  local out kib
  out="$(du -k "$1")" || { err "du -k failed for $1"; return 1; }
  kib="${out%%[[:space:]]*}"
  [[ "${kib}" =~ ^[0-9]+$ ]] || { err "du printed something unexpected for $1: ${out}"; return 1; }
  printf '%s\n' "${kib}"
}

# _iso_epoch <UTC time>: the time as seconds since the epoch.
_iso_epoch() {
  local py
  py="$(services_python)" || return 1
  "${py}" -I -c '
import datetime, sys

try:
    moment = datetime.datetime.strptime(sys.argv[1], "%Y-%m-%dT%H:%M:%SZ")
except ValueError as exc:
    print(f"services: cannot read the time {sys.argv[1]!r}: {exc}", file=sys.stderr)
    sys.exit(1)
print(int(moment.replace(tzinfo=datetime.timezone.utc).timestamp()))
' "$1"
}

# _status_get <snapshot dir> <prefix>: print what follows "<prefix> " on the last such line
# of the snapshot's status file; nothing when there is none.
_status_get() {
  [ -f "$1/status" ] || return 0
  awk -v p="$2 " 'index($0, p) == 1 { v = substr($0, length(p) + 1) } END { if (v != "") print v }' "$1/status"
}

# _status_set <snapshot dir> <prefix> <value>: record "<prefix> <value>" in the status
# file, replacing an earlier line with that prefix.
_status_set() {
  local dir="$1" prefix="$2" value="$3" tmp
  tmp="${dir}/status.tmp"
  [ -f "${dir}/status" ] || (umask 077 && : >"${dir}/status") || { err "cannot write ${dir}/status"; return 1; }
  (umask 077 && {
    awk -v p="${prefix} " 'index($0, p) != 1' "${dir}/status"
    printf '%s %s\n' "${prefix}" "${value}"
  } >"${tmp}") || { err "cannot write ${tmp}"; return 1; }
  mv "${tmp}" "${dir}/status" || { err "cannot replace ${dir}/status"; return 1; }
}

# _snapshot_log <snapshot name> <outcome>: one line to <SERVICES_SNAPSHOT_DIR>/backup.log.
_snapshot_log() {
  [ -d "${SERVICES_SNAPSHOT_DIR}" ] || return 0
  (umask 077 && printf '%s %s %s\n' "$(_utc_iso)" "$1" "$2" >>"${SERVICES_SNAPSHOT_DIR}/backup.log") \
    || { err "cannot append to ${SERVICES_SNAPSHOT_DIR}/backup.log"; return 1; }
}

# _snapshot_dir_prepare: the snapshot directory passes the containment check (Review focus
# 3) and is mode 0700; it is made, mode 0700, when it does not exist. Exit 1 otherwise,
# before anything is stopped.
_snapshot_dir_prepare() {
  local dir="${SERVICES_SNAPSHOT_DIR}" mode
  contained_check "${dir}" || return 1
  if [ ! -d "${dir}" ]; then
    (umask 077 && mkdir -p "${dir}") || { err "cannot create ${dir}"; return 1; }
  fi
  mode="$(stat -f %Lp "${dir}")" || { err "cannot read the mode of ${dir}"; return 1; }
  if [ "${mode}" != "700" ]; then
    err "${dir} is mode ${mode}, but it holds the instance secrets and must be mode 0700; run chmod 700 ${dir}"
    return 1
  fi
}

# _snapshot_resolve <snapshot>: print the absolute path of a snapshot directory. The
# argument is a plain snapshot name, or the absolute path of a direct child of the snapshot
# directory; anything else, a symlink included, is refused.
_snapshot_resolve() {
  local arg="$1" dir parent
  if [[ "${arg}" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]]; then
    dir="${SERVICES_SNAPSHOT_DIR}/${arg}"
  elif [[ "${arg}" == /* ]]; then
    parent="$(canonical_path "$(dirname "${arg}")")" || return 1
    [ "${parent}" = "${SERVICES_SNAPSHOT_DIR}" ] || { err "${arg} is not a snapshot: snapshots are directories of ${SERVICES_SNAPSHOT_DIR}"; return 1; }
    dir="${SERVICES_SNAPSHOT_DIR}/$(basename "${arg}")"
  else
    err "'${arg}' is not a snapshot name; use the name of a directory of ${SERVICES_SNAPSHOT_DIR}"
    return 1
  fi
  if [ -L "${dir}" ] || [ ! -d "${dir}" ]; then
    err "no snapshot ${arg} in ${SERVICES_SNAPSHOT_DIR}"
    return 1
  fi
  printf '%s\n' "${dir}"
}

# _snapshot_check <snapshot dir>: exit 1, naming the snapshot, unless it carries the marker
# and a manifest, and its image matches the manifest's hash. A manifest with sparse_sha256
# (every snapshot backup makes now) is checked against _sparse_hash of the image. A manifest with
# only the older sha256 (a snapshot made before the sparse copy) is checked against the full
# image's _sha256, as it was made.
_snapshot_check() {
  local dir="$1" name want got method label
  name="$(basename "${dir}")"
  [ -f "${dir}/${SNAPSHOT_MARKER}" ] || { err "snapshot ${name} failed verification: it has no ${SNAPSHOT_MARKER} marker"; return 1; }
  [ -f "${dir}/manifest.txt" ] || { err "snapshot ${name} failed verification: it has no manifest.txt"; return 1; }
  if grep -q '^sparse_sha256=' "${dir}/manifest.txt"; then
    method=sparse
    want="$(sed -n 's/^sparse_sha256=//p' "${dir}/manifest.txt")"
    [[ "${want}" =~ ^[0-9a-f]{64}$ ]] || { err "snapshot ${name} failed verification: its manifest holds no sparse_sha256"; return 1; }
  else
    method=full
    want="$(sed -n 's/^sha256=//p' "${dir}/manifest.txt")"
    [[ "${want}" =~ ^[0-9a-f]{64}$ ]] || { err "snapshot ${name} failed verification: its manifest holds no sha256"; return 1; }
  fi
  [ -f "${dir}/${SNAPSHOT_IMAGE}" ] || { err "snapshot ${name} failed verification: it has no ${SNAPSHOT_IMAGE} image"; return 1; }
  if [ "${method}" = sparse ]; then
    got="$(_sparse_hash "${dir}/${SNAPSHOT_IMAGE}")" || return 1
    label="sparse sha256"
  else
    got="$(_sha256 "${dir}/${SNAPSHOT_IMAGE}")" || return 1
    label="sha256"
  fi
  if [ "${got}" != "${want}" ]; then
    err "snapshot ${name} failed verification: the image's ${label} is ${got}, but the manifest records ${want}"
    return 1
  fi
}

# cmd_verify <snapshot>: recompute the image's hash against the manifest and, on a pass,
# record `verified <time>` in the snapshot's status file (Review focus 14).
cmd_verify() {
  local dir
  [ "$#" -eq 1 ] || { err "usage: bin/services verify <snapshot>"; return 2; }
  dir="$(_snapshot_resolve "$1")" || return 1
  _snapshot_check "${dir}" || return 1
  _status_set "${dir}" verified "$(_utc_iso)" || return 1
  echo "snapshot $(basename "${dir}") verified"
}

# --- retention --------------------------------------------------------------------

# _snapshots_newest_first: the names of the marked snapshot directories of the snapshot
# directory, newest first. A symlink is never listed, so nothing is ever followed out of
# the directory, and a directory without the marker is not a snapshot. The glob `*/` never
# matches a dotfile, so a Finder file (.DS_Store, ._*) is never a candidate anyway: the explicit
# skip below is a belt-and-braces guarantee that Finder files are never treated as snapshots.
_snapshots_newest_first() {
  local d name
  [ -d "${SERVICES_SNAPSHOT_DIR}" ] || return 0
  for d in "${SERVICES_SNAPSHOT_DIR}"/*/; do
    d="${d%/}"
    name="$(basename "${d}")"
    is_finder_file "${name}" && continue
    [ -L "${d}" ] && continue
    [ -d "${d}" ] || continue
    [[ "${name}" =~ ${SNAPSHOT_STAMP_RE} ]] || continue
    [ -f "${d}/${SNAPSHOT_MARKER}" ] || continue
    printf '%s\n' "${name}"
  done | LC_ALL=C sort -r
}

# _snapshot_discard <snapshot dir>: delete a snapshot directory that backup itself made,
# or that retention has released. One of exactly two places that remove a snapshot
# directory (snapshot_prune is the other); it refuses anything that is not a marked or
# freshly made direct child of the snapshot directory.
_snapshot_discard() {
  local dir="$1" name
  name="$(basename "${dir}")"
  if [ "$(dirname "${dir}")" != "${SERVICES_SNAPSHOT_DIR}" ] || ! [[ "${name}" =~ ${SNAPSHOT_STAMP_RE} ]] || [ -L "${dir}" ]; then
    err "refusing to delete ${dir}: it is not a snapshot directory of ${SERVICES_SNAPSHOT_DIR}"
    return 1
  fi
  rm -rf -- "${dir}" || { err "cannot delete ${dir}"; return 1; }
}

# snapshot_prune: keep the newest SNAPSHOT_KEEP verified snapshots, the newest one whose
# status records a passed restore test, and the newest pre-upgrade snapshot until an
# upgrade has succeeded; delete every other marked snapshot directory and nothing else
# (Review focus 13). Only cmd_backup calls it, after a passed verify.
snapshot_prune() {
  local name dir verified=0 tested="" pre="" keep=" " rc=0
  local names=()
  while IFS= read -r name; do [ -n "${name}" ] && names+=("${name}"); done < <(_snapshots_newest_first)
  for name in "${names[@]+"${names[@]}"}"; do
    dir="${SERVICES_SNAPSHOT_DIR}/${name}"
    if [ -n "$(_status_get "${dir}" verified)" ] && [ "${verified}" -lt "${SNAPSHOT_KEEP}" ]; then
      verified=$((verified + 1))
      keep="${keep}${name} "
    fi
    if [ -z "${tested}" ] && [ -n "$(_status_get "${dir}" "restore-test passed")" ]; then
      tested="${name}"
      keep="${keep}${name} "
    fi
    if [ -z "${pre}" ] && grep -qx 'pre-upgrade=yes' "${dir}/manifest.txt" 2>/dev/null; then
      pre="${name}"
      if [ -z "$(_status_get "${dir}" upgrade-succeeded)" ]; then keep="${keep}${name} "; fi
    fi
  done
  for name in "${names[@]+"${names[@]}"}"; do
    [[ "${keep}" == *" ${name} "* ]] && continue
    _snapshot_discard "${SERVICES_SNAPSHOT_DIR}/${name}" || rc=1
  done
  return "${rc}"
}

# --- warnings ---------------------------------------------------------------------

# _tm_encryption_warn: warn for every Time Machine destination whose LastKnownEncryptionState
# is not Encrypted. macOS reports that without root, from the preferences the exported
# plist holds; it is the last known state only, so the human's attestation in D1 stays the
# control. A state macOS will not report is a warning too, never silence.
_tm_encryption_warn() {
  local out py lines id state
  py="$(services_python)" || return 1
  if ! out="$(defaults export "${TM_PREFERENCES}" - 2>/dev/null)"; then
    warn "cannot read the Time Machine destination's encryption state; D1's attestation that the destination is encrypted is the control"
    return 0
  fi
  if ! lines="$(printf '%s' "${out}" | "${py}" -I -c '
import plistlib, sys

try:
    prefs = plistlib.loads(sys.stdin.buffer.read())
except Exception as exc:
    print(f"services: cannot parse the Time Machine preferences: {exc}", file=sys.stderr)
    sys.exit(1)
destinations = prefs.get("Destinations") or []
if not destinations:
    print("none none")
for dest in destinations:
    ident = str(dest.get("DestinationID", "unknown")).replace(" ", "_")
    state = str(dest.get("LastKnownEncryptionState", "unreported")).replace(" ", "_")
    print(ident, state)
')"; then
    warn "cannot read the Time Machine destination's encryption state; D1's attestation that the destination is encrypted is the control"
    return 0
  fi
  while read -r id state; do
    if [ "${id}" = "none" ]; then
      warn "no Time Machine destination is configured, so the snapshots have no encrypted copy off this Mac; D1's attestation is the control"
    elif [ "${state}" != "Encrypted" ]; then
      warn "the Time Machine destination ${id} reports LastKnownEncryptionState ${state}, not Encrypted; the snapshots hold the instance secrets, so D1's attestation is the control"
    fi
  done <<<"${lines}"
}

# _snapshot_dir_tm_warn: the snapshot directory must stay included in Time Machine.
_snapshot_dir_tm_warn() {
  local state
  [ -d "${SERVICES_SNAPSHOT_DIR}" ] || return 0
  state="$(_time_machine_state "${SERVICES_SNAPSHOT_DIR}")" || return 1
  if [ "${state}" = "Excluded" ]; then
    warn "the snapshot directory ${SERVICES_SNAPSHOT_DIR} is excluded from Time Machine; it must stay included, since Time Machine is where the snapshots are backed up"
  fi
}

# --- backup -----------------------------------------------------------------------

# _backup_abort <snapshot dir or empty> <outcome> <message> <restart 0|1>: the failure path
# of cmd_backup. Delete the snapshot this run made, if any, log the outcome, restart the VM
# when it was running and the caller wants it, and print the error.
_backup_abort() {
  local snap="$1" outcome="$2" message="$3" restart="$4" name
  err "${message}"
  name="${snap:+$(basename "${snap}")}"
  if [ -n "${snap}" ] && [ -d "${snap}" ]; then _snapshot_discard "${snap}"; fi
  _snapshot_log "${name:--}" "${outcome}"
  if [ "${restart}" = "1" ]; then
    cmd_up || err "the ${SERVICES_VM} VM did not start again; run bin/services up"
  fi
  return 1
}

# _phase_log <snapshot name> <phase> <start epoch>: the backup.log line "phase <phase> <N>s" for
# a phase that began at <start epoch> and has just ended, whatever its result.
_phase_log() {
  _snapshot_log "$1" "phase $2 $(($(date +%s) - $3))s"
}

# cmd_backup [--pre-upgrade]: a verified snapshot of the data disk.
#
# With the VM stopped, and only then: the stack and the VM are stopped, the image is copied
# sparsely (lib/sparse_image.py, which reads and writes only its allocated extents and yields the
# canonical hash of what it read), the VM is confirmed stopped throughout, and the manifest is
# written. The VM is then restarted if it was running (a pre-upgrade backup leaves it stopped,
# because the restart would start the images versions.env now pins before the snapshot is known
# good: cmd_upgrade starts them). With the VM up, the copy is hashed, compared with the copy's
# source hash and bounded in size, and only then verified and pruned.
#
# backup.log gets the per-phase lines described at the top of this file, so a run's downtime is
# recorded where the next live run can be checked against it.
cmd_backup() {
  local pre=0 arg disk ddir image status was_running=0 snap="" stamp size t_total t_stop t_down_end
  local copy_out copy_rc copy_bytes src_hash src_kib copy_hash copy_kib bound down_rc=0 up_rc=0 hash_rc=0
  local verify_rc prune_rc t_phase restart_failed=0 restart_note="" rc=0 log_failed=0 outcome
  for arg in "$@"; do
    case "${arg}" in
      --pre-upgrade) pre=1 ;;
      *) err "usage: bin/services backup [--pre-upgrade]"; return 2 ;;
    esac
  done
  BACKUP_SNAPSHOT=""
  t_total="$(date +%s)"
  disk="$(active_disk)" || return 1
  disk_check "${disk}" || return 1
  _snapshot_dir_prepare || return 1
  ddir="$(disk_dir "${disk}")" || return 1
  image="${ddir}/${SNAPSHOT_IMAGE}"
  [ -f "${image}" ] || { err "the data disk ${disk} has no image at ${image}"; return 1; }
  forgejo_versions_load || return 1
  _snapshot_dir_tm_warn || return 1
  _tm_encryption_warn || return 1

  status="$(vm_status)" || return 1
  case "${status}" in
    "" | Stopped) ;;
    Running) was_running=1 ;;
    *) err "the ${SERVICES_VM} instance is ${status}; wait for it, or stop it with bin/services down"; return 1 ;;
  esac
  stamp="$(_utc_stamp)"

  # The downtime runs from the stop to the end of the restart, or of the manifest when the VM is
  # not restarted. It is measured from t_stop.
  t_stop="$(date +%s)"
  if [ "${was_running}" = "1" ]; then
    cmd_down || down_rc=$?
  fi
  _phase_log "${stamp}" stop "${t_stop}" || log_failed=1
  if [ "${down_rc}" != "0" ]; then _snapshot_log "${stamp}" "failed: the stack or VM did not stop"; return 1; fi
  size="$(limactl disk list --json | json_select "${disk}" size)" || { _backup_abort "" "failed: cannot read the disk's size" "cannot read the data disk ${disk}'s size" "$((was_running && !pre))"; return 1; }

  snap="${SERVICES_SNAPSHOT_DIR}/${stamp}"
  if ! (umask 077 && mkdir "${snap}") 2>/dev/null; then
    snap=""
    _backup_abort "" "failed: ${stamp} exists" "the snapshot directory ${SERVICES_SNAPSHOT_DIR}/${stamp} already exists; wait a second and run backup again" "$((was_running && !pre))"
    return 1
  fi

  t_phase="$(date +%s)"
  copy_out="$(_sparse_copy "${image}" "${snap}/${SNAPSHOT_IMAGE}")"
  copy_rc=$?
  _phase_log "${stamp}" copy "${t_phase}" || log_failed=1
  if [ "${copy_rc}" != "0" ]; then
    _backup_abort "${snap}" "failed: the copy failed" "copying ${image} into ${snap} failed" "$((was_running && !pre))"
    return 1
  fi
  read -r src_hash copy_bytes <<<"${copy_out}"
  _snapshot_log "${stamp}" "copy read ${copy_bytes} bytes of data" || log_failed=1
  src_kib="$(_du_kib "${image}")" || { _backup_abort "${snap}" "failed: cannot size the source image" "the source image could not be sized" "$((was_running && !pre))"; return 1; }

  status="$(vm_status)" || { _backup_abort "${snap}" "failed: cannot read the VM's state" "cannot read the ${SERVICES_VM} VM's state after the copy" 0; return 1; }
  case "${status}" in
    "" | Stopped) ;;
    *) _backup_abort "${snap}" "discarded: the VM did not stay stopped" "the ${SERVICES_VM} VM did not stay stopped during the copy, so the snapshot ${stamp} was discarded" 0; return 1 ;;
  esac

  (umask 077 && {
    printf 'disk=%s\n' "${disk}"
    printf 'size=%s\n' "${size}"
    printf 'forgejo_image=%s\n' "${FORGEJO_IMAGE}"
    printf 'timestamp=%s\n' "${stamp}"
    [ "${pre}" = "1" ] && printf 'pre-upgrade=yes\n'
    printf 'sparse_sha256=%s\n' "${src_hash}"
  } >"${snap}/manifest.txt" && : >"${snap}/${SNAPSHOT_MARKER}") \
    || { _backup_abort "${snap}" "failed: cannot write the manifest" "cannot write the manifest or marker in ${snap}" "$((was_running && !pre))"; return 1; }
  t_down_end="$(date +%s)"

  if [ "${was_running}" = "1" ] && [ "${pre}" = "0" ]; then
    t_phase="$(date +%s)"
    cmd_up || up_rc=$?
    t_down_end="$(date +%s)"
    _phase_log "${stamp}" restart "${t_phase}" || log_failed=1
    if [ "${up_rc}" != "0" ]; then
      err "the ${SERVICES_VM} VM did not start again; run bin/services up"
      restart_failed=1
      restart_note="; the VM did not restart"
    fi
  fi

  # With the VM up again (or, for a pre-upgrade backup, still stopped as it was): the copy is
  # hashed independently and compared with the source's hash.
  t_phase="$(date +%s)"
  copy_hash="$(_sparse_hash "${snap}/${SNAPSHOT_IMAGE}")"
  hash_rc=$?
  _phase_log "${stamp}" copy-hash "${t_phase}" || log_failed=1
  if [ "${hash_rc}" != "0" ]; then _backup_abort "${snap}" "failed: cannot hash the copy${restart_note}" "the copy could not be hashed" 0; return 1; fi
  if [ "${copy_hash}" != "${src_hash}" ]; then
    _backup_abort "${snap}" "discarded: the copy's hash differs${restart_note}" "the copy's sparse sha256 (${copy_hash}) differs from the source image's (${src_hash}), so the snapshot ${stamp} was discarded" 0
    return 1
  fi
  copy_kib="$(_du_kib "${snap}/${SNAPSHOT_IMAGE}")" || { _backup_abort "${snap}" "failed: cannot size the copy${restart_note}" "the copy could not be sized" 0; return 1; }
  bound=$((src_kib * 110 / 100 + SNAPSHOT_SLACK_KIB))
  if [ "${copy_kib}" -gt "${bound}" ]; then
    _backup_abort "${snap}" "discarded: the copy is over the size bound${restart_note}" "the copy is ${copy_kib} KiB on disk, over the bound of ${bound} KiB (1.10 times the source's ${src_kib} KiB plus 64 MiB): it is not sparse, so the snapshot ${stamp} was discarded" 0
    return 1
  fi

  BACKUP_SNAPSHOT="${stamp}"
  t_phase="$(date +%s)"
  cmd_verify "${snap}"
  verify_rc=$?
  _phase_log "${stamp}" verify "${t_phase}" || log_failed=1
  # The VM is down: the status says so, whether or not the snapshot verified, since a failed
  # verify keeps the snapshot directory. The verified line, when there is one, stays as it is.
  if [ "${restart_failed}" = "1" ] && ! _status_set "${snap}" "restart failed" "$(_utc_iso)"; then
    err "the restart failure could not be recorded in ${snap}/status"
    rc=1
  fi
  if [ "${verify_rc}" != "0" ]; then
    _snapshot_log "${stamp}" "failed: verify (kept, nothing pruned)"
    return 1
  fi
  t_phase="$(date +%s)"
  snapshot_prune
  prune_rc=$?
  _phase_log "${stamp}" prune "${t_phase}" || log_failed=1
  if [ "${prune_rc}" != "0" ]; then err "retention could not delete every released snapshot"; rc=1; fi
  if [ "${was_running}" = "1" ]; then
    _snapshot_log "${stamp}" "downtime $((t_down_end - t_stop))s" || log_failed=1
  else
    _snapshot_log "${stamp}" "downtime 0s" || log_failed=1
  fi
  _snapshot_log "${stamp}" "total $(($(date +%s) - t_total))s" || log_failed=1
  # The snapshot verified, so the outcome says so; a failed prune or restart is named after it.
  outcome=ok
  if [ "${restart_failed}" = "1" ] && [ "${prune_rc}" != "0" ]; then
    outcome="verified, but the VM did not restart and retention could not delete every released snapshot"
  elif [ "${restart_failed}" = "1" ]; then
    outcome="verified, but the VM did not restart"
  elif [ "${prune_rc}" != "0" ]; then
    outcome="verified, but retention could not delete every released snapshot"
  fi
  _snapshot_log "${stamp}" "${outcome}" || log_failed=1
  if [ "${log_failed}" = "1" ]; then
    err "${SERVICES_SNAPSHOT_DIR}/backup.log could not be written, so the run ${stamp} has no durable record; the snapshot is ${snap}"
    return 1
  fi
  echo "snapshot ${stamp}: ${outcome}"
  [ "${restart_failed}" = "0" ] && [ "${rc}" = "0" ]
}

# --- restore ----------------------------------------------------------------------

# cmd_restore <snapshot> <new disk name>: write a snapshot into a new data disk, make that
# disk the active one and recreate the services instance with it attached, leaving the VM
# stopped. It never deletes or changes the earlier disk (Review focus 7 and 21).
cmd_restore() {
  local snapshot new dir status rc earlier="none (no active disk was recorded)"
  [ "$#" -eq 2 ] || { err "usage: bin/services restore <snapshot> <new disk name>"; return 2; }
  snapshot="$1"
  new="$2"
  [[ "${new}" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]] || { err "'${new}' is not a plain disk name (letters, digits, '.', '_', '-')"; return 1; }
  status="$(vm_status)" || return 1
  case "${status}" in
    "" | Stopped) ;;
    Running) err "the ${SERVICES_VM} VM is running; run bin/services down first"; return 1 ;;
    *) err "the ${SERVICES_VM} instance is ${status}; run bin/services down first"; return 1 ;;
  esac
  disk_exists "${new}"; rc=$?
  case "${rc}" in
    0) err "a data disk named ${new} already exists; restore writes only into a new disk"; return 1 ;;
    1) ;;
    *) return 1 ;;
  esac
  contained_check "${SERVICES_SNAPSHOT_DIR}" || return 1
  dir="$(_snapshot_resolve "${snapshot}")" || return 1
  _snapshot_check "${dir}" || return 1
  if [ -f "$(_active_disk_file)" ]; then earlier="$(active_disk)" || return 1; fi

  # An imported disk is not excluded from Time Machine, and holds the instance secrets: the
  # new disk is excluded by name, before it becomes the active disk.
  limactl disk import "${new}" "${dir}/${SNAPSHOT_IMAGE}" || { err "limactl disk import ${new} failed; nothing else was changed"; return 1; }
  cmd_exclude_disk "${new}" || { err "the new disk ${new} exists but is not excluded from Time Machine, and is not the active disk; run bin/services exclude-disk ${new}"; return 1; }
  active_disk_set "${new}" || return 1
  vm_recreate || { err "the active disk is now ${new}, but the ${SERVICES_VM} instance was not recreated; run bin/services rebuild"; return 1; }
  echo "restored snapshot $(basename "${dir}") into the new data disk ${new}; the VM is stopped"
  echo "new disk: ${new}"
  echo "earlier disk: ${earlier} (left as it was)"
  echo "run bin/services up next, then bin/services rotate-agent-token: the restored forge may not know the token on the Mac"
}

# --- status -----------------------------------------------------------------------

# snapshot_status: the newest verified snapshot's age and result, whether the VM failed to start
# again after it (`restart failed`), when a restore test last passed, and the warnings: a
# snapshot older than two days, no restore test passed within eight
# days (or ever), an excluded snapshot directory and an unencrypted Time Machine destination.
# Exit 1 only when something cannot be read.
# _last_skip: the newest backup.log line of a scheduled run that found the lock held; nothing
# when there is none.
_last_skip() {
  [ -f "${SERVICES_SNAPSHOT_DIR}/backup.log" ] || return 0
  awk 'index($0, "skipped: lifecycle lock held by ") { last = $0 } END { if (last != "") print last }' \
    "${SERVICES_SNAPSHOT_DIR}/backup.log"
}

snapshot_status() {
  local name dir verified newest="" newest_verified="" tested="" tested_at="" failed="" failed_at=""
  local pass_at fail_at pass_epoch="" pass_latest="" pass_unreadable=0 fail_epoch="" epoch now age skip problems=0 restart_at
  while IFS= read -r name; do
    [ -n "${name}" ] || continue
    dir="${SERVICES_SNAPSHOT_DIR}/${name}"
    verified="$(_status_get "${dir}" verified)"
    if [ -z "${newest}" ]; then newest="${name}"; fi
    if [ -z "${newest_verified}" ] && [ -n "${verified}" ]; then newest_verified="${name}"; fi
    if [ -z "${tested}" ] && [ -n "$(_status_get "${dir}" "restore-test passed")" ]; then
      tested="${name}"
      tested_at="$(_status_get "${dir}" "restore-test passed")"
    fi
    # The newest pass and the newest failure across all snapshots, compared as epochs.
    pass_at="$(_status_get "${dir}" "restore-test passed")"
    if [ -n "${pass_at}" ]; then
      if ! epoch="$(_iso_epoch "${pass_at}")"; then
        err "cannot read the restore-test passed time ${pass_at} in ${dir}/status"
        problems=1
        pass_unreadable=1
      elif [ -z "${pass_epoch}" ] || [ "${epoch}" -gt "${pass_epoch}" ]; then
        pass_epoch="${epoch}"
        pass_latest="${pass_at}"
      fi
    fi
    fail_at="$(_status_get "${dir}" "restore-test failed")"
    if [ -n "${fail_at}" ]; then
      if ! epoch="$(_iso_epoch "${fail_at}")"; then
        err "cannot read the restore-test failed time ${fail_at} in ${dir}/status"
        problems=1
      elif [ -z "${fail_epoch}" ] || [ "${epoch}" -gt "${fail_epoch}" ]; then
        fail_epoch="${epoch}"
        failed="${name}"
        failed_at="${fail_at}"
      fi
    fi
  done < <(_snapshots_newest_first)

  echo "snapshots: ${SERVICES_SNAPSHOT_DIR}"
  if [ -n "${newest_verified}" ]; then
    verified="$(_status_get "${SERVICES_SNAPSHOT_DIR}/${newest_verified}" verified)"
    echo "  newest snapshot: ${newest_verified} (verified ${verified})"
    restart_at="$(_status_get "${SERVICES_SNAPSHOT_DIR}/${newest_verified}" "restart failed")"
    if [ -n "${restart_at}" ]; then
      echo "  last backup: verified, but the VM did not restart afterwards (${restart_at})"
      warn "the ${SERVICES_VM} VM did not start again after the newest backup (${newest_verified}); run bin/services up if it is still down"
    fi
    if now="$(date -u +%s)" && age="$(_iso_epoch "${verified}")"; then
      if [ "$((now - age))" -gt "${SNAPSHOT_STALE_SECONDS}" ]; then
        warn "the newest verified snapshot is older than two days (verified ${verified})"
      fi
    else
      problems=1
    fi
  else
    echo "  newest snapshot: none verified${newest:+ (the newest is ${newest}, not verified)}"
    warn "no verified snapshot exists"
  fi
  if [ -n "${tested}" ]; then
    echo "  restore test: last passed ${tested_at} (${tested})"
  else
    echo "  restore test: never passed"
  fi
  # A failure is the last test only when no pass is recorded at or after it.
  if [ -n "${failed}" ] && { [ -z "${pass_epoch}" ] || [ "${fail_epoch}" -gt "${pass_epoch}" ]; }; then
    echo "  restore test: last failed ${failed_at} (${failed})"
  fi
  # A missed weekly test: no pass within the last eight days, or none ever. An unreadable pass
  # time is already reported above and makes the status exit 1, so it is not called "never".
  if [ "${pass_unreadable}" = "0" ]; then
    if ! now="$(date -u +%s)"; then
      err "cannot read the time"
      problems=1
    elif [ -z "${pass_epoch}" ]; then
      warn "no restore test has ever passed"
    elif [ "$((now - pass_epoch))" -gt "${RESTORE_TEST_STALE_SECONDS}" ]; then
      warn "no restore test has passed in the last eight days (last passed ${pass_latest})"
    fi
  fi
  skip="$(_last_skip)" || problems=1
  if [ -n "${skip}" ]; then echo "  last skipped run: ${skip}"; fi
  _snapshot_dir_tm_warn || problems=1
  _tm_encryption_warn || problems=1
  return "${problems}"
}

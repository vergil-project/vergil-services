#!/usr/bin/env bash
# lib/disk.sh - the data disk: where it is, whether it is safe, which one is live.
# Sourced by bin/services after lib/config.sh. Nothing here erases or reformats a disk.

# _active_disk_file: the one file that says which disk is live. State the CLI owns, never
# the human's configuration: written only by the first bootstrap and by restore, through
# active_disk_set below. No other file names it.
_active_disk_file() { printf '%s\n' "${SERVICES_CONFIG_DIR}/active-disk"; }

# disk_dir [<disk name>]: a data disk's directory on the Mac, as `limactl disk list
# --json` reports it; empty (and exit 0) when the disk does not exist. The name defaults
# to the active disk.
disk_dir() {
  local name out rc=0
  if [ "$#" -ge 1 ]; then name="$1"; else name="$(active_disk)" || return 1; fi
  out="$(limactl disk list --json)" || { err "limactl disk list failed"; return 1; }
  printf '%s\n' "${out}" | json_select "${name}" dir || rc=$?
  case "${rc}" in 0 | 3) return 0 ;; *) err "cannot read the disk list"; return 1 ;; esac
}

# disk_exists [<disk name>]: exit 0 when the disk exists, 1 when it does not, 2 when the
# disk list cannot be read (the reason is printed).
disk_exists() {
  local dir
  dir="$(disk_dir "$@")" || return 2
  [ -n "${dir}" ]
}

# _time_machine_state <dir>: print Excluded or Included for the directory. The sticky
# form of tmutil's exclusion is checked with `tmutil isexcluded`, which prints
# `[Excluded]` or `[Included]` first.
_time_machine_state() {
  local out state
  out="$(tmutil isexcluded "$1")" || { err "tmutil isexcluded failed for $1"; return 1; }
  read -r state _ <<<"${out}"
  case "${state}" in
    "[Excluded]") echo Excluded ;;
    "[Included]") echo Included ;;
    *) err "tmutil isexcluded printed something unexpected for $1: ${out}"; return 1 ;;
  esac
}

# disk_check [<disk name>]: exit 1 when the disk's directory is one contained_check
# refuses, and, unless Time Machine excludes the directory, with `the data disk is not
# excluded from Time Machine; run bin/services exclude-disk`. Defaults to the active disk.
disk_check() {
  local name dir state
  if [ "$#" -ge 1 ]; then name="$1"; else name="$(active_disk)" || return 1; fi
  dir="$(disk_dir "${name}")" || return 1
  [ -n "${dir}" ] || { err "the data disk ${name} does not exist; run bin/services bootstrap"; return 1; }
  contained_check "${dir}" || return 1
  state="$(_time_machine_state "${dir}")" || return 1
  if [ "${state}" != "Excluded" ]; then
    err "the data disk is not excluded from Time Machine; run bin/services exclude-disk"
    return 1
  fi
  return 0
}

# cmd_exclude_disk [<disk name>]: exclude the disk's directory from Time Machine (the
# sticky form: no -p, no root), then check it. The name defaults to the active disk, so
# restore can act on the disk it has just created.
cmd_exclude_disk() {
  local name dir
  if [ "$#" -ge 1 ]; then name="$1"; else name="$(active_disk)" || return 1; fi
  dir="$(disk_dir "${name}")" || return 1
  [ -n "${dir}" ] || { err "the data disk ${name} does not exist"; return 1; }
  contained_check "${dir}" || return 1
  tmutil addexclusion "${dir}" || { err "tmutil addexclusion failed for ${dir}"; return 1; }
  disk_check "${name}" || return 1
  echo "excluded ${dir} from Time Machine"
}

# active_disk: print the live disk's name; exit 1, saying bootstrap comes first, when
# there is none.
active_disk() {
  local file name
  file="$(_active_disk_file)"
  if [ ! -f "${file}" ]; then
    err "no active data disk is recorded; run bin/services bootstrap first"
    return 1
  fi
  name="$(head -n 1 "${file}")"
  [[ "${name}" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]] || { err "${file} does not hold a disk name"; return 1; }
  printf '%s\n' "${name}"
}

# active_disk_set <disk name>: record the live disk, one line, mode 0600. Called only by
# the first bootstrap (task 3) and by restore (task 6).
active_disk_set() {
  local file
  [[ "${1:-}" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]] || { err "active_disk_set needs a plain disk name, got '${1:-}'"; return 1; }
  file="$(_active_disk_file)"
  mkdir -p "$(dirname "${file}")" || return 1
  (umask 077 && printf '%s\n' "$1" >"${file}") || { err "cannot write ${file}"; return 1; }
  chmod 600 "${file}"
}

# attached_check: exit 1 unless the disk attached to the services instance is exactly the
# active disk. The instance must exist.
attached_check() {
  local active out attached rc=0
  active="$(active_disk)" || return 1
  out="$(limactl list --json)" || { err "limactl list failed"; return 1; }
  attached="$(printf '%s\n' "${out}" | json_select "${SERVICES_VM}" config.additionalDisks.name)" || rc=$?
  if [ "${rc}" -eq 3 ]; then err "the ${SERVICES_VM} instance does not exist"; return 1; fi
  [ "${rc}" -eq 0 ] || { err "cannot read the ${SERVICES_VM} instance's disks"; return 1; }
  if [ "${attached}" != "${active}" ]; then
    attached="${attached//$'\n'/, }"
    err "the ${SERVICES_VM} VM has ${attached:-no data disk} attached, but the active disk is ${active}; run bin/services rebuild"
    return 1
  fi
  return 0
}

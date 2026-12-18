#!/usr/bin/env bash
# lib/forgejo.sh - the Forgejo and Postgres stack: the first bootstrap, the data disk's
# owners and modes, and the stack's start and stop. Sourced by bin/services after
# lib/vm.sh. Runs on the Mac under Bash 5; everything inside the services VM runs as a
# script sent to `sudo bash -s` there, so no secret is ever an argument or output on the
# Mac.

FORGEJO_STACK_DIR="/etc/vergil-services/forgejo"      # the stack's files inside the VM
FORGEJO_COMPOSE_PROJECT="forgejo"
FORGEJO_CONTAINER="forgejo"                    # container_name in compose.yaml
POSTGRES_CONTAINER="postgres"                  # container_name in compose.yaml
# The data disk's device inside the VM: the guest has no serial or by-id name, so the by-path
# name of the first additional disk (docs/decisions/0001-bootstrap-spike.md, DATA_DISK).
DATA_DEV="/dev/disk/by-path/virtio-pci-0000:00:07.0"
DATA_LABEL_MAX=16                              # ext4 labels hold 16 characters at most

# The owner, group and mode of every path the containers read or write on the data disk,
# relative to DATA_ROOT ("." is DATA_ROOT itself): the record's DATA_DISK owner and mode
# table, which is the one place these are written. Nothing grants the group anything.
# Inside the VM, gid 1000 is the Lima login user's group and gid 999 is systemd-journal.
OWNERSHIP_TABLE=(
  ".|0|0|755"
  "forgejo|1000|1000|700"
  "forgejo/data|1000|1000|700"
  "forgejo/conf|1000|1000|700"
  "forgejo/conf/app.ini|1000|1000|600"
  "forgejo/secrets|0|0|711"
  "forgejo/secrets/secret_key|1000|1000|400"
  "forgejo/secrets/internal_token|1000|1000|400"
  "forgejo/secrets/jwt_secret|1000|1000|400"
  "forgejo/secrets/db_password|999|999|400"
  "forgejo/secrets/runner_secret|0|0|400"
  "postgres|999|999|700"
)

# --- the pins ---------------------------------------------------------------------

# forgejo_versions_load: set FORGEJO_IMAGE, POSTGRES_IMAGE, RUNNER_IMAGE and the runner's job
# images JOB_IMAGE_DEBIAN and JOB_IMAGE_NODE from services/forgejo/versions.env (KEY=VALUE lines;
# read, never sourced). Each must be <image>:<tag>@sha256:<64 hex>: a tag alone, or latest, is
# refused. It also clears RUNNER_LABELS, which lib/runner.sh builds from the job images, so labels
# built from earlier pins never outlive a reload.
forgejo_versions_load() {
  local file="${SERVICES_ROOT}/services/forgejo/versions.env" line key value
  # shellcheck disable=SC2034 # RUNNER_IMAGE, the job images and RUNNER_LABELS are read by lib/runner.sh
  FORGEJO_IMAGE="" POSTGRES_IMAGE="" RUNNER_IMAGE="" JOB_IMAGE_DEBIAN="" JOB_IMAGE_NODE="" RUNNER_LABELS=""
  [ -f "${file}" ] || { err "${file} does not exist"; return 1; }
  while IFS= read -r line || [ -n "${line}" ]; do
    case "${line}" in "" | "#"*) continue ;; esac
    [[ "${line}" =~ ^([A-Z_]+)=(.*)$ ]] || { err "${file}: not a KEY=VALUE line: ${line}"; return 1; }
    key="${BASH_REMATCH[1]}"
    value="${BASH_REMATCH[2]}"
    [[ "${value}" =~ ^[a-z0-9][a-z0-9./_-]*:[A-Za-z0-9._-]+@sha256:[0-9a-f]{64}$ ]] \
      || { err "${file}: ${key} must be <image>:<tag>@sha256:<digest>, got '${value}'"; return 1; }
    case "${key}" in
      FORGEJO_IMAGE | POSTGRES_IMAGE | RUNNER_IMAGE | JOB_IMAGE_DEBIAN | JOB_IMAGE_NODE) printf -v "${key}" '%s' "${value}" ;;
      *) err "${file}: unknown key '${key}'"; return 1 ;;
    esac
  done <"${file}"
  [ -n "${FORGEJO_IMAGE}" ] && [ -n "${POSTGRES_IMAGE}" ] && [ -n "${RUNNER_IMAGE}" ] \
    && [ -n "${JOB_IMAGE_DEBIAN}" ] && [ -n "${JOB_IMAGE_NODE}" ] \
    || { err "${file} must pin FORGEJO_IMAGE, POSTGRES_IMAGE, RUNNER_IMAGE, JOB_IMAGE_DEBIAN and JOB_IMAGE_NODE"; return 1; }
}

# --- running things inside the VM -------------------------------------------------

# _vm_script: run the script on stdin as root inside the VM.
_vm_script() { limactl shell "${SERVICES_VM}" -- sudo bash -s; }

# _vm_var <name> <value>: a shell assignment of the value, safely quoted, for a script.
_vm_var() { printf '%s=%q\n' "$1" "$2"; }

# _vm_ownership_table: the table as the lines a script reads.
_vm_ownership_table() { printf '%s\n' "${OWNERSHIP_TABLE[@]}"; }

# --- apply_ownership --------------------------------------------------------------

# apply_ownership: set, inside the VM, the owner, group and mode of every path the table
# names, and nothing below them: the services own what is inside data/ and postgres/. A
# path that is missing is an error. Called by bootstrap; the restore test checks its result.
apply_ownership() {
  {
    echo 'set -euo pipefail'
    _vm_var root "${DATA_ROOT}"
    cat <<'VM_SCRIPT'
main() {
  local rel uid gid mode path
  while IFS='|' read -r rel uid gid mode; do
    path="${root}"
    [ "${rel}" = "." ] || path="${root}/${rel}"
    [ -e "${path}" ] || { echo "services: ${path} does not exist; cannot set its owner" >&2; return 1; }
    chown "${uid}:${gid}" "${path}"
    chmod "${mode}" "${path}"
  done <<'TABLE'
VM_SCRIPT
    _vm_ownership_table
    printf '%s\n' 'TABLE' '}' 'main'
  } | _vm_script || { err "setting the owners and modes on ${DATA_ROOT} failed"; return 1; }
}

# --- bootstrap --------------------------------------------------------------------

# _render_app_ini: app.ini.tmpl with FORGE_PORT filled in. The database password is filled
# in inside the VM, from the generated db_password, and never reaches the Mac.
_render_app_ini() {
  local tmpl="${SERVICES_ROOT}/services/forgejo/app.ini.tmpl" content
  [ -f "${tmpl}" ] || { err "${tmpl} does not exist"; return 1; }
  content="$(cat "${tmpl}")" || { err "cannot read ${tmpl}"; return 1; }
  case "${content}" in *APP_INI_TEMPLATE*) err "${tmpl} holds the here-document's terminator"; return 1 ;; esac
  printf '%s\n' "${content//@@FORGE_PORT@@/${FORGE_PORT}}"
}

# _bootstrap_probe_disk <disk>: exit 0 when the data disk is blank and may be formatted. Exit
# 1, before any mkfs, when blkid finds a signature (whatever the file system holds) or fails.
_bootstrap_probe_disk() {
  local disk="$1" rc=0
  limactl shell "${SERVICES_VM}" -- sudo blkid -p "${DATA_DEV}" >/dev/null || rc=$?
  case "${rc}" in
    2) return 0 ;;
    0) err "the data disk ${disk} already carries a file system; bootstrap creates new data only"; return 1 ;;
    *) err "blkid -p ${DATA_DEV} failed inside the ${SERVICES_VM} VM (exit ${rc}); nothing was formatted"; return 1 ;;
  esac
}

# _bootstrap_format <disk>: format the blank disk and mount it at DATA_ROOT, with chattr +i
# set on the empty mountpoint first, so nothing lands on the VM's own disk while the disk
# is not mounted. Refuses a mountpoint that is mounted, holds anything, or holds secrets.
_bootstrap_format() {
  {
    echo 'set -euo pipefail'
    _vm_var root "${DATA_ROOT}"
    _vm_var dev "${DATA_DEV}"
    _vm_var label "$1"
    cat <<'VM_SCRIPT'
main() {
  if [ -e "${root}/forgejo/secrets" ]; then
    echo "services: ${root}/forgejo/secrets already exists; bootstrap generates the instance secrets once and never regenerates them" >&2
    return 1
  fi
  if mountpoint -q "${root}"; then
    echo "services: ${root} is already mounted; bootstrap formats and mounts a blank disk only" >&2
    return 1
  fi
  mkdir -p "${root}"
  if [ -n "$(ls -A "${root}")" ]; then
    echo "services: ${root} holds files on the VM's own disk; bootstrap mounts the data disk over an empty directory only" >&2
    return 1
  fi
  chattr +i "${root}"
  mkfs.ext4 -q -L "${label}" -E assume_storage_prezeroed=1 "${dev}"
  mount "${root}"
  mountpoint -q "${root}" || { echo "services: ${root} is not mounted after mkfs and mount" >&2; return 1; }
}
main
VM_SCRIPT
  } | _vm_script || { err "formatting and mounting the data disk failed"; return 1; }
}

# _bootstrap_generate: inside the VM, make forgejo/ and postgres/, generate the five
# instance secrets (never printed, never an argument) and render app.ini from the template
# with the database password from db_password. The secrets are generated first and written
# last, so a failed generation leaves nothing half made. Mode 0600, root's, until
# apply_ownership gives each file its owner.
_bootstrap_generate() {
  local app_ini
  app_ini="$(_render_app_ini)" || return 1
  {
    echo 'set -euo pipefail'
    _vm_var root "${DATA_ROOT}"
    _vm_var image "${FORGEJO_IMAGE}"
    cat <<'VM_SCRIPT'
gen() {
  local value
  value="$(nerdctl run --rm "${image}" forgejo generate secret "$1" </dev/null)" || return 1
  [ -n "${value}" ] || return 1
  printf '%s' "${value}"
}
main() {
  local secrets="${root}/forgejo/secrets" name secret_key internal_token jwt_secret runner_secret db_password template
  umask 077
  mountpoint -q "${root}" || { echo "services: ${root} is not mounted" >&2; return 1; }
  if [ -e "${secrets}" ]; then
    echo "services: ${secrets} already exists; bootstrap generates the instance secrets once and never regenerates them" >&2
    return 1
  fi
  secret_key="$(gen SECRET_KEY)" || { echo "services: generating SECRET_KEY failed" >&2; return 1; }
  internal_token="$(gen INTERNAL_TOKEN)" || { echo "services: generating INTERNAL_TOKEN failed" >&2; return 1; }
  jwt_secret="$(gen JWT_SECRET)" || { echo "services: generating JWT_SECRET failed" >&2; return 1; }
  runner_secret="$(openssl rand -hex 20)" || { echo "services: generating the runner secret failed" >&2; return 1; }
  db_password="$(openssl rand -hex 24)" || { echo "services: generating the database password failed" >&2; return 1; }
  set -o noclobber
  mkdir -p "${root}/forgejo/data" "${root}/forgejo/conf" "${secrets}" "${root}/postgres"
  # Written with no trailing newline. Every reader of a secret file strips one trailing
  # newline if present, so a file written with one (disks bootstrapped before this) still reads.
  for name in secret_key internal_token jwt_secret runner_secret db_password; do
    printf '%s' "${!name}" >"${secrets}/${name}"
  done
  template="$(cat <<'APP_INI_TEMPLATE'
VM_SCRIPT
    printf '%s\n' "${app_ini}"
    cat <<'VM_SCRIPT'
APP_INI_TEMPLATE
)"
  printf '%s\n' "${template//@@DB_PASSWD@@/${db_password}}" >"${root}/forgejo/conf/app.ini"
}
main
VM_SCRIPT
  } | _vm_script || { err "generating the instance secrets and app.ini failed"; return 1; }
}

# cmd_bootstrap: the first bootstrap of a data disk, run once per disk, under the lifecycle
# lock the dispatcher takes. Needs no stack running. In order:
#   1. records SERVICES_DATA_DISK as the active disk when none is recorded; creates and
#      excludes the active disk when it does not exist, or checks it when it does;
#   2. starts the VM, the disk attached and unmounted while it is blank;
#   3. refuses, before any mkfs, a disk that carries any file system;
#   4. formats and mounts it;
#   5. generates the instance secrets and renders app.ini, inside the VM;
#   6. sets every owner and mode (apply_ownership).
# A bootstrap that fails after step 4 leaves a formatted disk that a second bootstrap
# refuses: starting over is the manual erase the README describes.
cmd_bootstrap() {
  local disk rc status
  forgejo_versions_load || return 1

  # 1. the disk
  if [ -e "$(_active_disk_file)" ]; then disk="$(active_disk)" || return 1; else disk="${SERVICES_DATA_DISK}"; fi
  if [ "${#disk}" -gt "${DATA_LABEL_MAX}" ]; then
    err "the data disk name '${disk}' is ${#disk} characters; it is also the file system's label, which holds ${DATA_LABEL_MAX} characters at most"
    return 1
  fi
  [ -e "$(_active_disk_file)" ] || active_disk_set "${disk}" || return 1
  disk_exists "${disk}"; rc=$?
  case "${rc}" in
    0) disk_check "${disk}" || return 1 ;;
    1)
      limactl disk create "${disk}" --size "${SERVICES_DATA_DISK_SIZE}" --format raw \
        || { err "limactl disk create ${disk} failed"; return 1; }
      cmd_exclude_disk "${disk}" || return 1
      ;;
    *) return 1 ;;
  esac

  # 2. the VM
  status="$(vm_status)" || return 1
  if [ -z "${status}" ]; then
    vm_recreate || return 1
    status="Stopped"
  else
    attached_check || return 1
  fi
  if [ "${status}" != "Running" ]; then
    limactl start --tty=false "${SERVICES_VM}" || { err "limactl start ${SERVICES_VM} failed"; return 1; }
  fi

  # 3 and 4. the file system
  _bootstrap_probe_disk "${disk}" || return 1
  _bootstrap_format "${disk}" || { _bootstrap_failed "${disk}"; return 1; }

  # 5 and 6. the data
  _bootstrap_generate || { _bootstrap_failed "${disk}"; return 1; }
  apply_ownership || { _bootstrap_failed "${disk}"; return 1; }
  echo "bootstrap finished: ${disk} is formatted, mounted at ${DATA_ROOT} and holds the instance secrets; run bin/services up next"
}

_bootstrap_failed() {
  err "bootstrap failed after the data disk $1 was formatted; a second bootstrap refuses a disk that carries a file system, so starting over is the manual erase the README describes"
}

# --- app-ini-sync -----------------------------------------------------------------

# How long the forge may take to pass its health check after app-ini-sync restarts it, and the
# pause between two reads, in seconds. Plain constants: the checks shorten them after sourcing.
APP_INI_SYNC_HEALTH_TIMEOUT=120
APP_INI_SYNC_HEALTH_INTERVAL=2

# _app_ini_owner: print "uid gid mode" of forgejo/conf/app.ini as OWNERSHIP_TABLE names it.
_app_ini_owner() {
  local row rel uid gid mode
  for row in "${OWNERSHIP_TABLE[@]}"; do
    IFS='|' read -r rel uid gid mode <<<"${row}"
    if [ "${rel}" = "forgejo/conf/app.ini" ]; then
      printf '%s %s %s\n' "${uid}" "${gid}" "${mode}"
      return 0
    fi
  done
  err "OWNERSHIP_TABLE has no forgejo/conf/app.ini"
  return 1
}

# _app_ini_sync_vm <rendered app.ini>: run the sync inside the VM, as one script on stdin. The
# template arrives with @@DB_PASSWD@@ still in it; the VM fills it from db_password, which it
# reads and never prints. The script compares the disk's app.ini with the result as INI, and
# prints one line per difference (added, changed or removed; see the awk program) with each
# secret value withheld. With no difference it exits 0 and writes nothing. With one it writes
# the result beside app.ini (owner and mode from OWNERSHIP_TABLE), then renames it over app.ini,
# so the file is either the old one or the new one, and exits 3. Any other status is an error
# the script has named on its stderr.
_app_ini_sync_vm() {
  local app_ini="$1" owner uid gid mode
  owner="$(_app_ini_owner)" || return 1
  read -r uid gid mode <<<"${owner}"
  {
    echo 'set -euo pipefail'
    echo 'umask 077'
    _vm_var root "${DATA_ROOT}"
    _vm_var uid "${uid}"
    _vm_var gid "${gid}"
    _vm_var mode "${mode}"
    cat <<'VM_SCRIPT'
work="$(mktemp -d)" || { echo "services: cannot make a temporary directory inside the VM" >&2; exit 1; }
trap 'rm -f -- "${work}/template" "${work}/diff.awk" "${work}/secret-values" "${work}/rendered"; rmdir -- "${work}"' EXIT
cat >"${work}/template" <<'APP_INI_TEMPLATE'
VM_SCRIPT
    printf '%s\n' "${app_ini}"
    cat <<'VM_SCRIPT'
APP_INI_TEMPLATE
cat >"${work}/diff.awk" <<'AWK'
BEGIN {
  SEP = sprintf("%c", 31)
  while ((getline line < secrets) > 0) if (length(line) > 0) secret[line] = 1
  close(secrets)
}
function trim(s) {
  sub(/^[ \t\r]+/, "", s)
  sub(/[ \t\r]+$/, "", s)
  return s
}
function die(msg) {
  printf "services: %s, line %d: %s\n", FILENAME, FNR, msg > "/dev/stderr"
  bad = 1
  exit 1
}
function shown(sec, key, val) {
  if ((sec == "database" && key == "PASSWD") || (val in secret)) return "(value withheld)"
  return val
}
function out(id, text) {
  printf "%s%s%s%s%s\n", sect[id], SEP, name[id], SEP, text
}
FNR == 1 { section = "" }
{
  t = trim($0)
  if (t == "" || t ~ /^[;#]/) next
  if (t ~ /^\[.*\]$/) {
    section = trim(substr(t, 2, length(t) - 2))
    next
  }
  eq = index(t, "=")
  if (eq == 0) die("neither a [section] header, a key = value line nor a comment")
  key = trim(substr(t, 1, eq - 1))
  if (key == "") die("a key = value line with no key")
  id = section SEP key
  sect[id] = section
  name[id] = key
  if (FILENAME == live) {
    if (id in live_val) die("key " key " is given twice in [" section "]")
    live_val[id] = trim(substr(t, eq + 1))
  } else {
    if (id in fresh_val) die("key " key " is given twice in [" section "]")
    fresh_val[id] = trim(substr(t, eq + 1))
  }
}
END {
  if (bad) exit 1
  for (id in fresh_val) {
    if (!(id in live_val)) out(id, "added [" sect[id] "] " name[id] " = " shown(sect[id], name[id], fresh_val[id]))
    else if (live_val[id] != fresh_val[id]) out(id, "changed [" sect[id] "] " name[id] ": " shown(sect[id], name[id], live_val[id]) " -> " shown(sect[id], name[id], fresh_val[id]))
  }
  for (id in live_val) if (!(id in fresh_val)) out(id, "removed [" sect[id] "] " name[id] " (was " shown(sect[id], name[id], live_val[id]) ")")
}
AWK
read_secret() {
  local value
  value="$({ cat -- "$1" && printf x; })" || { echo "services: cannot read $1" >&2; return 1; }
  value="${value%x}"
  printf '%s' "${value%$'\n'}"
}
main() {
  local conf="${root}/forgejo/conf" secrets="${root}/forgejo/secrets" name value content db_password rendered report new
  mountpoint -q "${root}" || { echo "services: ${root} is not mounted; bootstrap mounts the data disk first" >&2; return 1; }
  [ -f "${conf}/app.ini" ] || { echo "services: ${conf}/app.ini does not exist; run bin/services bootstrap first" >&2; return 1; }
  [ -f "${secrets}/db_password" ] || { echo "services: ${secrets}/db_password does not exist; run bin/services bootstrap first" >&2; return 1; }
  db_password="$(read_secret "${secrets}/db_password")" || return 1
  [ -n "${db_password}" ] || { echo "services: ${secrets}/db_password is empty" >&2; return 1; }
  # the values the difference lines must never show: every instance secret the disk holds
  : >"${work}/secret-values"
  for name in secret_key internal_token jwt_secret runner_secret db_password; do
    [ -e "${secrets}/${name}" ] || continue
    value="$(read_secret "${secrets}/${name}")" || return 1
    [ -z "${value}" ] || printf '%s\n' "${value}" >>"${work}/secret-values"
  done
  content="$(cat "${work}/template")" || { echo "services: cannot read the template sent to the VM" >&2; return 1; }
  rendered="${content//@@DB_PASSWD@@/${db_password}}"
  case "${rendered}" in *@@*) echo "services: the rendered app.ini still holds a placeholder; the template does not match what app-ini-sync fills" >&2; return 1 ;; esac
  printf '%s\n' "${rendered}" >"${work}/rendered"
  report="$(awk -v live="${conf}/app.ini" -v fresh="${work}/rendered" -v secrets="${work}/secret-values" \
    -f "${work}/diff.awk" "${conf}/app.ini" "${work}/rendered" | LC_ALL=C sort -t $'\037' -k1,1 -k2,2 | cut -d $'\037' -f3-)" \
    || { echo "services: comparing ${conf}/app.ini with the template failed" >&2; return 1; }
  [ -n "${report}" ] || return 0
  new="$(mktemp "${conf}/app.ini.new.XXXXXX")" || { echo "services: cannot make a temporary file in ${conf}" >&2; return 1; }
  if ! { cat "${work}/rendered" >"${new}" && chown "${uid}:${gid}" "${new}" && chmod "${mode}" "${new}" && mv -f -- "${new}" "${conf}/app.ini"; }; then
    rm -f -- "${new}"
    echo "services: writing ${conf}/app.ini failed; the file is as it was" >&2
    return 1
  fi
  printf '%s\n' "${report}"
  return 3
}
main
VM_SCRIPT
  } | _vm_script
}

# _app_ini_sync_wait_healthy: poll Forgejo's health check until it passes, for at most
# APP_INI_SYNC_HEALTH_TIMEOUT seconds. The last reading is named when it never passes.
_app_ini_sync_wait_healthy() {
  local deadline last
  deadline=$((SECONDS + APP_INI_SYNC_HEALTH_TIMEOUT))
  while :; do
    if last="$(_forgejo_health 2>&1)"; then return 0; fi
    if [ "${SECONDS}" -ge "${deadline}" ]; then
      err "${FORGEJO_CONTAINER} did not pass its health check within ${APP_INI_SYNC_HEALTH_TIMEOUT} s of the restart; the last reading: ${last}"
      return 1
    fi
    sleep "${APP_INI_SYNC_HEALTH_INTERVAL}"
  done
}

# _app_ini_sync_restart: when the forge runs, restart it so it serves the new app.ini, then wait for
# its health check. When it does not run, say the new file takes effect at the next up.
_app_ini_sync_restart() {
  local rc=0
  _container_up "${FORGEJO_CONTAINER}" || rc=$?
  case "${rc}" in
    0) ;;
    1)
      echo "${FORGEJO_CONTAINER} is not running: the new app.ini takes effect at the next bin/services up"
      return 0
      ;;
    *) err "cannot tell whether ${FORGEJO_CONTAINER} runs; app.ini is rewritten and the forge is not restarted"; return 1 ;;
  esac
  limactl shell "${SERVICES_VM}" -- sudo nerdctl restart "${FORGEJO_CONTAINER}" \
    || { err "nerdctl restart ${FORGEJO_CONTAINER} failed in the ${SERVICES_VM} VM; app.ini is rewritten, and the forge serves it from its next start"; return 1; }
  # A restart makes a new network namespace, and its default routes are chosen anew (issue 119).
  forgejo_pin_routes "${SERVICES_VM}" \
    || { err "${FORGEJO_CONTAINER} was restarted, but its default routes are not pinned to the forge-front gateway"; return 1; }
  _app_ini_sync_wait_healthy || return 1
  echo "restarted ${FORGEJO_CONTAINER}: it passes its health check and serves the new app.ini"
}

# cmd_app_ini_sync: bring an existing data disk's forgejo/conf/app.ini into line with
# services/forgejo/app.ini.tmpl, after a template change that bootstrap (which writes app.ini
# once) never reaches. It keeps the database password and every instance secret, prints one
# line per key it adds, changes or removes (never a secret value), rewrites app.ini only when
# it differs, restarts the forge when it runs and then waits for its health check. Idempotent:
# a second run finds nothing to do. Runs under the lifecycle lock; takes no arguments.
cmd_app_ini_sync() {
  local status app_ini report rc=0 added changed removed
  [ "$#" -eq 0 ] || { err "app-ini-sync takes no arguments"; return 2; }
  status="$(vm_status)" || return 1
  [ "${status}" = "Running" ] || { err "the ${SERVICES_VM} VM is ${status:-absent}, not Running; start it with bin/services up, then run app-ini-sync"; return 1; }
  app_ini="$(_render_app_ini)" || return 1
  report="$(_app_ini_sync_vm "${app_ini}")" || rc=$?
  case "${rc}" in
    0) echo "app.ini: in line with the template; no change"; return 0 ;;
    3) ;;
    *) err "app-ini-sync failed inside the ${SERVICES_VM} VM (exit ${rc}); app.ini is as it was"; return 1 ;;
  esac
  added="$(grep -c '^added ' <<<"${report}")"
  changed="$(grep -c '^changed ' <<<"${report}")"
  removed="$(grep -c '^removed ' <<<"${report}")"
  printf '%s\n' "${report}"
  _app_ini_sync_restart || return 1
  echo "app-ini-sync: ${added} added, ${changed} changed, ${removed} removed; ${DATA_ROOT}/forgejo/conf/app.ini was rewritten"
}

# --- the stack --------------------------------------------------------------------

# _compose <args...>: nerdctl compose on the stack's files inside the VM.
_compose() {
  limactl shell "${SERVICES_VM}" -- sudo nerdctl compose \
    --project-name "${FORGEJO_COMPOSE_PROJECT}" \
    --file "${FORGEJO_STACK_DIR}/compose.yaml" \
    --env-file "${FORGEJO_STACK_DIR}/compose.env" "$@"
}

# _vm_put <path in the VM> <file on the Mac>: copy the file into the VM, mode 0644.
_vm_put() {
  limactl shell "${SERVICES_VM}" -- sudo tee "$1" <"$2" >/dev/null || { err "cannot write $1 inside the ${SERVICES_VM} VM"; return 1; }
}

# forgejo_subnets_check [--require]: exit 1 unless each forge network the VM holds is on the
# subnet lib/config.sh defines for it (forgejo_forge-internal on FORGE_INTERNAL_NET, forgejo_forge-front
# on FORGE_FRONT_NET), naming both values when one is not. compose.yaml pins the subnets, but
# nerdctl creates a network only when it is absent, so a network made before the pin keeps its
# old subnet. A network that does not exist is no mismatch, unless --require: after compose up
# both must exist. A failed read is an error, never a pass.
FORGE_NETWORKS=(forgejo_forge-internal forgejo_forge-front)
forgejo_subnets_check() {
  local require=0 py present net out
  local -a live=()
  case "${1:-}" in
    "") ;;
    --require) require=1 ;;
    *) err "forgejo_subnets_check takes no argument or --require, not '$1'"; return 1 ;;
  esac
  py="$(services_python)" || return 1
  present="$(limactl shell "${SERVICES_VM}" -- sudo nerdctl network ls --format '{{.Name}}')" \
    || { err "nerdctl network ls failed in the ${SERVICES_VM} VM"; return 1; }
  for net in "${FORGE_NETWORKS[@]}"; do
    if grep -qxF -- "${net}" <<<"${present}"; then
      live+=("${net}")
    elif [ "${require}" = 1 ]; then
      err "the forge network ${net} does not exist in the ${SERVICES_VM} VM after nerdctl compose up"
      return 1
    fi
  done
  [ "${#live[@]}" -gt 0 ] || return 0
  out="$(limactl shell "${SERVICES_VM}" -- sudo nerdctl network inspect "${live[@]}")" \
    || { err "nerdctl network inspect ${live[*]} failed in the ${SERVICES_VM} VM"; return 1; }
  printf '%s\n' "${out}" | "${py}" -I -c '
import json, sys

defined = {
    "forgejo_forge-internal": ("FORGE_INTERNAL_NET", sys.argv[1]),
    "forgejo_forge-front": ("FORGE_FRONT_NET", sys.argv[2]),
}
try:
    records = json.load(sys.stdin)
except ValueError as exc:
    print(f"services: cannot read nerdctl network inspect output: {exc!r}", file=sys.stderr)
    sys.exit(1)
by_name = {str(r.get("Name")): r for r in records}
bad = 0
for name in sys.argv[3:]:
    label, want = defined[name]
    net = by_name.get(name)
    if net is None:
        print(f"services: nerdctl network inspect returned no record for {name}", file=sys.stderr)
        sys.exit(1)
    configs = (net.get("IPAM") or {}).get("Config") or []
    live = [c.get("Subnet", "") for c in configs]
    if live != [want]:
        shown = ", ".join(live) or "no subnet"
        print(f"services: the forge network {name} is on {shown} in the VM, but {label} in lib/config.sh is {want}; nerdctl creates a network only when it is absent, so bin/services rebuild (docs/operating.md) must create it again on the defined subnet", file=sys.stderr)
        bad = 1
sys.exit(bad)
' "${FORGE_INTERNAL_NET}" "${FORGE_FRONT_NET}" "${live[@]}"
}

# --- the default route (issue 119) -----------------------------------------------------
# nerdctl compose ignores internal: true, so forgejo_forge-internal has a gateway too, and a container on
# both networks gets a default route through each. Which one the kernel lists first changes from one start
# of the stack to the next, and the packet filter's rule for forge-internal drops the traffic of the one
# through it. forgejo_pin_routes removes every default route that does not go via the forge-front gateway,
# so that the front network's route is the only one. The gateway and the devices are read live, since
# eth0 and eth1 swap between starts; nothing here is a fixed address or interface name.

# _forge_front_gateway <VM>: print the IPv4 gateway of forgejo_forge-front, read live from nerdctl. It fails
# when the network is absent or does not have exactly one IPv4 gateway.
_forge_front_gateway() {
  local vm="$1" out py
  py="$(services_python)" || return 1
  out="$(limactl shell "${vm}" -- sudo nerdctl network inspect forgejo_forge-front </dev/null)" \
    || { err "nerdctl network inspect forgejo_forge-front failed in the ${vm} VM"; return 1; }
  printf '%s' "${out}" | "${py}" -I -c '
import ipaddress, json, sys
name = sys.argv[1]
try:
    records = json.load(sys.stdin)
except ValueError as exc:
    sys.exit(f"services: cannot read nerdctl network inspect output: {exc!r}")
if not isinstance(records, list):
    sys.exit("services: nerdctl network inspect did not return a list")
found = [r for r in records if isinstance(r, dict) and r.get("Name") == name]
if len(found) != 1:
    sys.exit(f"services: nerdctl network inspect returned {len(found)} records for {name}, not one")
configs = (found[0].get("IPAM") or {}).get("Config") or []
gateways = [c.get("Gateway") for c in configs if isinstance(c, dict) and c.get("Gateway")]
if len(gateways) != 1:
    sys.exit(f"services: {name} has {len(gateways)} gateways, not one")
try:
    gw = ipaddress.ip_address(gateways[0])
except ValueError:
    sys.exit(f"services: the gateway {gateways[0]} of {name} is not an address")
if gw.version != 4:
    sys.exit(f"services: the gateway {gateways[0]} of {name} is not IPv4")
print(gateways[0])
' forgejo_forge-front
}

# _forge_container <VM> <name>: print "<pid> <networks>" for the container, from nerdctl inspect. The pid is 0
# when the container is not running (it has no network namespace then); the networks are the names in its
# NetworkSettings, sorted and comma-joined, and empty when it has none.
_forge_container() {
  local vm="$1" name="$2" out py
  py="$(services_python)" || return 1
  out="$(limactl shell "${vm}" -- sudo nerdctl inspect "${name}" </dev/null)" \
    || { err "nerdctl inspect ${name} failed in the ${vm} VM"; return 1; }
  printf '%s' "${out}" | "${py}" -I -c '
import json, sys
name = sys.argv[1]
try:
    data = json.load(sys.stdin)
except ValueError as exc:
    sys.exit(f"services: cannot read nerdctl inspect {name}: {exc!r}")
if not isinstance(data, list) or len(data) != 1 or not isinstance(data[0], dict):
    sys.exit(f"services: nerdctl inspect {name} did not return one container")
state = data[0].get("State") or {}
pid = state.get("Pid", 0)
if not isinstance(pid, int) or isinstance(pid, bool) or pid < 0:
    sys.exit(f"services: nerdctl inspect {name} reports no usable pid")
if state.get("Running") is not True:
    pid = 0
nets = sorted((data[0].get("NetworkSettings") or {}).get("Networks") or {})
joined = ",".join(nets)
print(f"{pid} {joined}")
' "${name}"
}

# _netns_default_routes <VM> <pid>: print the IPv4 default routes in the network namespace of the pid, one per
# line as "<gateway> <dev>". A default route this check cannot read (no gateway) is an error.
_netns_default_routes() {
  local vm="$1" pid="$2" out line
  out="$(limactl shell "${vm}" -- sudo nsenter -t "${pid}" -n ip -4 route show default </dev/null)" \
    || { err "ip route show default failed in the network namespace of pid ${pid} in the ${vm} VM"; return 1; }
  while IFS= read -r line; do
    [ -n "${line}" ] || continue
    if [[ "${line}" =~ ^default\ via\ ([0-9.]+)\ dev\ ([^[:space:]]+)([[:space:]].*)?$ ]]; then
      printf '%s %s\n' "${BASH_REMATCH[1]}" "${BASH_REMATCH[2]}"
    else
      err "cannot read the default route '${line}' in the network namespace of pid ${pid} in the ${vm} VM"
      return 1
    fi
  done <<<"${out}"
}

# _netns_addresses <VM> <pid> <dev>: print the IPv4 addresses on the device in the network namespace of the pid,
# one per line.
_netns_addresses() {
  local vm="$1" pid="$2" dev="$3" out line
  out="$(limactl shell "${vm}" -- sudo nsenter -t "${pid}" -n ip -4 addr show dev "${dev}" </dev/null)" \
    || { err "ip addr show dev ${dev} failed in the network namespace of pid ${pid} in the ${vm} VM"; return 1; }
  while IFS= read -r line; do
    if [[ "${line}" =~ ^[[:space:]]*inet[[:space:]]+([0-9.]+)/[0-9]+([[:space:]]|$) ]]; then
      printf '%s\n' "${BASH_REMATCH[1]}"
    fi
  done <<<"${out}"
}

# _routes_text <routes>: the routes as the messages name them: "default via G dev D; ...", or "none".
_routes_text() {
  awk 'NF { s = s (s == "" ? "" : "; ") "default via " $1 " dev " $2 } END { print (s == "" ? "none" : s) }' <<<"$1"
}

# _routes_via <gateway> <routes>: the number of routes in <routes> that go via the gateway.
_routes_via() {
  awk -v gw="$1" '$1 == gw { n++ } END { print n + 0 }' <<<"$2"
}

# _forge_pin_targets <VM>: print the names of the containers to pin, one per line: Forgejo, and any other
# running container that sits on forgejo_forge-internal and on another network. Postgres, on forge-internal
# alone, is not one. Fails when the Forgejo container does not exist.
_forge_pin_targets() {
  local vm="$1" names name info nets rest found=0
  names="$(limactl shell "${vm}" -- sudo nerdctl ps -a --format '{{.Names}}' </dev/null)" \
    || { err "nerdctl ps -a failed in the ${vm} VM"; return 1; }
  while IFS= read -r name; do
    [ -n "${name}" ] || continue
    if [ "${name}" = "${FORGEJO_CONTAINER}" ]; then
      found=1
      echo "${name}"
      continue
    fi
    info="$(_forge_container "${vm}" "${name}")" || return 1
    nets="${info#* }"
    rest="${nets//forgejo_forge-internal/}"
    rest="${rest//,/}"
    [ "${info%% *}" != 0 ] || continue
    [[ "${nets}" == *forgejo_forge-internal* && -n "${rest}" ]] || continue
    echo "${name}"
  done <<<"${names}"
  [ "${found}" = 1 ] || { err "there is no ${FORGEJO_CONTAINER} container in the ${vm} VM"; return 1; }
}

# _forge_pin_one <VM> <name> <front gateway>: make the container's only default route the one via the front
# gateway. It refuses, and deletes nothing, when no default route goes via the front gateway. It deletes each
# default route through another gateway, then reads the namespace again and requires exactly one default route,
# via the front gateway. Idempotent: a container already pinned is left as it is.
_forge_pin_one() {
  local vm="$1" name="$2" gw="$3" info pid routes found after rgw rdev line
  local -a dels=()
  info="$(_forge_container "${vm}" "${name}")" || return 1
  pid="${info%% *}"
  if [ "${pid}" = 0 ]; then
    err "${name} is not running in the ${vm} VM, so it has no default route to pin"
    return 1
  fi
  routes="$(_netns_default_routes "${vm}" "${pid}")" || return 1
  found="$(_routes_text "${routes}")"
  if [ "$(_routes_via "${gw}" "${routes}")" = 0 ]; then
    err "${name} has no default route via the forge-front gateway ${gw} (its default routes: ${found}); nothing was changed"
    return 1
  fi
  while IFS= read -r line; do
    [ -n "${line}" ] || continue
    read -r rgw rdev <<<"${line}"
    [ "${rgw}" = "${gw}" ] || dels+=("${rgw} ${rdev}")
  done <<<"${routes}"
  for line in "${dels[@]}"; do
    read -r rgw rdev <<<"${line}"
    limactl shell "${vm}" -- sudo nsenter -t "${pid}" -n ip -4 route del default via "${rgw}" dev "${rdev}" </dev/null \
      || { err "cannot delete the default route via ${rgw} dev ${rdev} of ${name} in the ${vm} VM (its default routes were: ${found})"; return 1; }
  done
  routes="$(_netns_default_routes "${vm}" "${pid}")" || return 1
  after="$(_routes_text "${routes}")"
  if [ "$(grep -c . <<<"${routes}")" != 1 ] || [ "$(_routes_via "${gw}" "${routes}")" != 1 ]; then
    err "${name} does not have exactly one default route, via the forge-front gateway ${gw} (its default routes now: ${after}; before the pin: ${found})"
    return 1
  fi
  echo "${name}: its only default route is via ${gw} (${after})"
}

# forgejo_pin_routes [<VM>]: pin the default route of Forgejo, and of any other container on forge-internal and
# another network, to the forge-front gateway, in the VM (default: the services VM). Run after every start of the
# stack and after every restart of Forgejo, since a start chooses the default route anew. Fails, naming what it
# found, when a container has no default route via the front gateway or does not end with exactly one.
forgejo_pin_routes() {
  local vm="${1:-${SERVICES_VM}}" gw targets name
  [ "$#" -le 1 ] || { err "forgejo_pin_routes takes one VM name, not $#"; return 2; }
  gw="$(_forge_front_gateway "${vm}")" || return 1
  targets="$(_forge_pin_targets "${vm}")" || return 1
  while IFS= read -r name; do
    [ -n "${name}" ] || continue
    _forge_pin_one "${vm}" "${name}" "${gw}" || return 1
  done <<<"${targets}"
}

# _egress_route_check <address>: refuse, before the window inserts a rule, unless the Forgejo container's only
# default route goes via the forge-front gateway and leaves from <address>, the address the window's rules match
# (an address the device of that route carries). It names the routes found and the fix when they are wrong.
_egress_route_check() {
  local addr="$1" gw info pid routes found dev addrs
  gw="$(_forge_front_gateway "${SERVICES_VM}")" || return 1
  info="$(_forge_container "${SERVICES_VM}" "${FORGEJO_CONTAINER}")" || return 1
  pid="${info%% *}"
  if [ "${pid}" = 0 ]; then
    err "${FORGEJO_CONTAINER} is not running, so its default route cannot be checked; nothing was opened"
    return 1
  fi
  routes="$(_netns_default_routes "${SERVICES_VM}" "${pid}")" || return 1
  found="$(_routes_text "${routes}")"
  if [ "$(grep -c . <<<"${routes}")" != 1 ] || [ "$(_routes_via "${gw}" "${routes}")" != 1 ]; then
    err "the ${FORGEJO_CONTAINER} container's default routes are ${found}; the window needs its one default route via the forge-front gateway ${gw}, so nothing was opened; bin/services pin-routes sets that route"
    return 1
  fi
  dev="$(awk 'NF { print $2; exit }' <<<"${routes}")"
  addrs="$(_netns_addresses "${SERVICES_VM}" "${pid}" "${dev}")" || return 1
  if ! grep -qxF -- "${addr}" <<<"${addrs}"; then
    err "the default route via ${gw} leaves from ${dev}, which carries ${addrs//$'\n'/, } and not ${addr}, the address the window's rules match; nothing was opened"
    return 1
  fi
}

# cmd_pin_routes: pin the forge's default routes now, the step `up` and every restart of Forgejo already take.
# For a running stack whose route the pin has not set, or to check that it is set. Takes no arguments.
cmd_pin_routes() {
  local status
  [ "$#" -eq 0 ] || { err "pin-routes takes no arguments"; return 2; }
  status="$(vm_status)" || return 1
  [ "${status}" = "Running" ] || { err "the ${SERVICES_VM} VM is ${status:-absent}, not Running; start it with bin/services up"; return 1; }
  forgejo_pin_routes "${SERVICES_VM}"
}

# forgejo_stack_up: copy compose.yaml and compose.env (the pinned images, FORGE_PORT, the
# services VM's address and the forge subnets; no secret) into the VM and start the stack
# detached. Refuses, before it starts anything, a forge network whose live subnet is not the
# defined one. Then pins the default routes (forgejo_pin_routes): a start chooses them anew.
forgejo_stack_up() {
  local env_file
  forgejo_versions_load || return 1
  forgejo_subnets_check || return 1
  env_file="$(mktemp "${TMPDIR:-/tmp}/services-compose.XXXXXX")" || { err "cannot create a temporary file"; return 1; }
  printf 'FORGEJO_IMAGE=%s\nPOSTGRES_IMAGE=%s\nFORGE_PORT=%s\nSERVICES_ADDRESS=%s\nFORGE_INTERNAL_NET=%s\nFORGE_FRONT_NET=%s\n' \
    "${FORGEJO_IMAGE}" "${POSTGRES_IMAGE}" "${FORGE_PORT}" "${SERVICES_ADDRESS}" \
    "${FORGE_INTERNAL_NET}" "${FORGE_FRONT_NET}" >"${env_file}"
  limactl shell "${SERVICES_VM}" -- sudo mkdir -p "${FORGEJO_STACK_DIR}" || { rm -f "${env_file}"; err "cannot make ${FORGEJO_STACK_DIR} inside the ${SERVICES_VM} VM"; return 1; }
  if ! _vm_put "${FORGEJO_STACK_DIR}/compose.yaml" "${SERVICES_ROOT}/services/forgejo/compose.yaml" \
    || ! _vm_put "${FORGEJO_STACK_DIR}/compose.env" "${env_file}"; then
    rm -f "${env_file}"
    return 1
  fi
  rm -f "${env_file}"
  _compose up -d || { err "nerdctl compose up failed"; return 1; }
  forgejo_subnets_check --require || { err "the stack is up, but its forge networks are not on the defined subnets"; return 1; }
  forgejo_pin_routes "${SERVICES_VM}" || { err "the stack is up, but its default routes are not pinned to the forge-front gateway"; return 1; }
}

# forgejo_stack_down: stop the stack cleanly (its containers stay, its data is untouched)
# so Postgres shuts down before the VM does. Nothing to do before the first `up`.
forgejo_stack_down() {
  local rc=0
  limactl shell "${SERVICES_VM}" -- sudo test -f "${FORGEJO_STACK_DIR}/compose.yaml" || rc=$?
  case "${rc}" in
    0) ;;
    1) return 0 ;;
    *) err "cannot look for ${FORGEJO_STACK_DIR}/compose.yaml inside the ${SERVICES_VM} VM (exit ${rc})"; return 1 ;;
  esac
  _compose stop || { err "nerdctl compose stop failed"; return 1; }
}

# forgejo_exec <args...>: run `forgejo <args>` inside the Forgejo container, as the user the
# image runs it as (git, uid 1000). Used by the accounts and the runner's registration.
forgejo_exec() {
  limactl shell "${SERVICES_VM}" -- sudo nerdctl exec "${FORGEJO_CONTAINER}" forgejo "$@"
}

# forgejo_db_query: run the SQL on stdin in the Postgres container, as the Forgejo database's owner.
# The output is unaligned, tuples only, fields separated by "|", one line per row. ON_ERROR_STOP makes
# an SQL error a failure. The SQL is never an argument, so it never reaches a process list.
forgejo_db_query() {
  limactl shell "${SERVICES_VM}" -- sudo nerdctl exec -i "${POSTGRES_CONTAINER}" \
    psql -U forgejo -d forgejo -v ON_ERROR_STOP=1 -tA -F '|'
}

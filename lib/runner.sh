#!/usr/bin/env bash
# lib/runner.sh - the Forgejo runner: its fixed registration from the runner secret on the
# data disk, its binary, its config and its unit, and its start and stop. Sourced by
# bin/services after lib/forgejo.sh, whose _vm_script, _vm_var, _vm_put and
# forgejo_versions_load it uses. Runs on the Mac under Bash 5; everything inside the services
# VM runs as a script sent to `sudo bash -s` there, so the secret is never an argument or
# output on the Mac (docs/decisions/0001-bootstrap-spike.md, RUNNER_RUNTIME).
#
# The runner daemon is the systemd unit forgejo-runner.service on the VM, not a container. It
# runs its jobs on the job runtime, rootless Podman under uid 2000, whose network rules are the
# `output` and `job_out` chains of the ruleset in lima/services.yaml.

RUNNER_NAME="services-runner"
# RUNNER_LABELS: the one place the runner's labels are written (the forge-side registration and the
# config's runner.labels both read it). Never a constant: runner_labels builds it from the pinned
# job images, and forgejo_versions_load clears it, so the next use builds it from the new pins.
RUNNER_LABELS=""
RUNNER_UNIT="forgejo-runner.service"
RUNNER_BIN="/usr/local/bin/forgejo-runner"
RUNNER_CONFIG_DIR="/etc/forgejo-runner"
RUNNER_UNIT_FILE="/etc/systemd/system/${RUNNER_UNIT}"
RUNNER_UUID_RE='^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'

_runner_secret_file() { printf '%s\n' "${DATA_ROOT:-/srv/services}/forgejo/secrets/runner_secret"; }
_runner_dir() { printf '%s\n' "${SERVICES_ROOT}/services/forgejo/runner"; }

# RUNNER_TRANSIENT_ERRORS: the registration errors that can clear by themselves, one ERE per
# entry, matched case-insensitively against the register command's output inside the VM. The
# runner's registration retries on these only; any other error fails at once. Each entry says
# why it is transient:
RUNNER_TRANSIENT_ERRORS=(
  'connection refused'  # the forge's listener is not up yet (it is still starting)
  'dial tcp'            # the client could not reach the forge yet (a connect error, as above)
  'i/o timeout'         # the forge did not answer in time; it may be busy starting
  'timed out'           # the same, worded by another layer
  'starting up'         # the forge reports that it is still starting
  'no such container'   # the Forgejo container is not created yet (up has not finished it)
  'is not running'      # the Forgejo container exists but has not started yet
  '\bEOF\b'             # the forge closed the connection before it answered, as it starts
)
# The exit status of the VM script when the register command fails with a transient error.
RUNNER_REGISTER_TRANSIENT_EXIT=75

# _runner_transient_re: the transient patterns as one ERE, for the VM script.
_runner_transient_re() {
  local IFS='|'
  printf '%s\n' "${RUNNER_TRANSIENT_ERRORS[*]}"
}

# runner_labels: print RUNNER_LABELS, building it first from the pinned job images when it is empty:
# `debian:docker://<JOB_IMAGE_DEBIAN>,node:docker://<JOB_IMAGE_NODE>`. The pins are loaded from
# versions.env first when they are not loaded yet; a tag alone is refused there.
runner_labels() {
  if [ -z "${RUNNER_LABELS}" ]; then
    if [ -z "${JOB_IMAGE_DEBIAN:-}" ] || [ -z "${JOB_IMAGE_NODE:-}" ]; then forgejo_versions_load || return 1; fi
    RUNNER_LABELS="debian:docker://${JOB_IMAGE_DEBIAN},node:docker://${JOB_IMAGE_NODE}"
  fi
  printf '%s\n' "${RUNNER_LABELS}"
}

# runner_label_names: the label names RUNNER_LABELS declares, comma-joined: each entry cut at its
# first ':', so `debian:docker://...` gives `debian`. The runner declares only the names when it
# starts (forgejo-runner's daemon calls Declare with Names(), the part before the first ':'), so
# the forge-side registration must store the same names, or the two writers disagree and the
# forge stops matching jobs to the runner. The full image mapping stays in the runner's config.
runner_label_names() {
  local entry name out="" entries=() labels
  labels="$(runner_labels)" || return 1
  local IFS=','
  read -r -a entries <<<"${labels}"
  for entry in "${entries[@]}"; do
    name="${entry%%:*}"
    if [ -z "${name}" ]; then err "RUNNER_LABELS '${labels}' has an entry with no name"; return 1; fi
    out="${out:+${out},}${name}"
  done
  if [ -z "${out}" ]; then err "RUNNER_LABELS '${labels}' names no label"; return 1; fi
  printf '%s\n' "${out}"
}

# runner_register: the forge side of the fixed registration. Runs
# `forgejo forgejo-cli actions register --name=... --labels=... --secret-stdin=stdin` in the
# Forgejo container, inside the VM, with the runner secret on its stdin: the secret is never in an argument and never
# reaches the Mac. The labels are the names only (runner_label_names), for the reason given there. The file's one trailing newline, if present, is stripped before the
# secret is sent (bootstrap writes none; disks bootstrapped earlier have one), and no other
# byte is trimmed. It prints the runner's UUID, the same one on every run for the same secret.
# A transient error (RUNNER_TRANSIENT_ERRORS) is retried for RUNNER_REGISTER_WAIT_SECONDS
# (default 60), one attempt a second; any other error fails at once, naming the error.
runner_register() {
  local secret labels waited=0 limit="${RUNNER_REGISTER_WAIT_SECONDS:-60}" rc=0 out uuids count
  labels="$(runner_label_names)" || return 1
  secret="$(_runner_secret_file)"
  limactl shell "${SERVICES_VM}" -- sudo test -f "${secret}" || rc=$?
  case "${rc}" in
    0) ;;
    1) err "${secret} does not exist inside the ${SERVICES_VM} VM; the runner's registration needs the secret bootstrap generates"; return 1 ;;
    *) err "cannot look for ${secret} inside the ${SERVICES_VM} VM (exit ${rc})"; return 1 ;;
  esac
  while :; do
    rc=0
    out="$({
      echo 'set -euo pipefail'
      _vm_var secret "${secret}"
      _vm_var container "${FORGEJO_CONTAINER}"
      _vm_var name "${RUNNER_NAME}"
      _vm_var labels "${labels}"
      _vm_var transient "$(_runner_transient_re)"
      _vm_var transient_exit "${RUNNER_REGISTER_TRANSIENT_EXIT}"
      cat <<'VM_SCRIPT'
# The secret, with exactly one trailing newline stripped if present. The x keeps cat's
# output from losing its newlines to command substitution; a failing cat fails the script.
value="$(cat "${secret}" && printf x)"
value="${value%x}"
value="${value%$'\n'}"
# urfave/cli v3 (the forge's CLI) gives a non-bool flag written without `=` the NEXT argument as
# its value, even one that starts with --. So `--secret-stdin --name X` sets --secret-stdin to
# "--name", and the name stays at its default, runner. Every value flag is therefore written in
# `=` form. The value of --secret-stdin is unused: only that the flag is set matters.
rc=0
out="$(printf '%s' "${value}" | nerdctl exec -i "${container}" forgejo forgejo-cli actions register --name="${name}" --labels="${labels}" --secret-stdin=stdin 2>&1)" || rc=$?
if [ "${rc}" -eq 0 ]; then
  printf '%s\n' "${out}"
  exit 0
fi
printf '%s\n' "${out}"
if grep -qiE "${transient}" <<<"${out}"; then
  exit "${transient_exit}"
fi
exit 1
VM_SCRIPT
    } | _vm_script)" || rc=$?
    [ "${rc}" -eq 0 ] && break
    if [ "${rc}" -ne "${RUNNER_REGISTER_TRANSIENT_EXIT}" ]; then
      err "the runner's registration with the forge failed at once (exit ${rc}): ${out}"
      return 1
    fi
    if [ "${waited}" -ge "${limit}" ]; then
      err "the runner's registration with the forge still failed after ${limit} seconds of transient errors (exit ${rc}): ${out}"
      return 1
    fi
    sleep 1
    waited=$((waited + 1))
  done
  uuids="$(printf '%s\n' "${out}" | grep -E "${RUNNER_UUID_RE}" | sort -u)" || true
  count="$(printf '%s' "${uuids}" | grep -c .)" || true
  if [ "${count}" != "1" ]; then
    err "the runner's registration did not print exactly one runner UUID; it printed: ${out}"
    return 1
  fi
  printf '%s\n' "${uuids}"
}

# runner_render_config <uuid>: services/forgejo/runner/config.yaml with its placeholders
# filled in from the configuration, the labels (one array element each) and the registration's UUID.
runner_render_config() {
  local uuid="$1" file content labels entry elements="" entries=()
  file="$(_runner_dir)/config.yaml"
  [[ "${uuid}" =~ ${RUNNER_UUID_RE} ]] || { err "'${uuid}' is not a runner UUID"; return 1; }
  [ -f "${file}" ] || { err "${file} does not exist"; return 1; }
  content="$(cat "${file}")" || { err "cannot read ${file}"; return 1; }
  labels="$(runner_labels)" || return 1
  case "${labels}" in
    *\"* | *\\*) err "the runner labels hold a double quote or a backslash; no YAML array can be built from them"; return 1 ;;
  esac
  IFS="," read -r -a entries <<<"${labels}"
  for entry in "${entries[@]}"; do elements="${elements:+${elements}, }\"${entry}\""; done
  content="${content//\"@@RUNNER_LABELS@@\"/${elements}}"
  content="${content//@@SERVICES_ADDRESS@@/${SERVICES_ADDRESS}}"
  content="${content//@@FORGE_PORT@@/${FORGE_PORT}}"
  content="${content//@@RUNNER_UUID@@/${uuid}}"
  printf '%s\n' "${content}"
}

# runner_install <uuid>: put the runner binary (from the pinned RUNNER_IMAGE, copied out of
# the image once per image), the config and the unit in the VM, then enable the unit and
# start it. A changed binary, config or unit restarts the runner; an unchanged one is only
# started when it is not running, so a re-run of `up` never cuts a job short.
runner_install() {
  local uuid="$1" tmp
  forgejo_versions_load || return 1
  tmp="$(mktemp -d "${TMPDIR:-/tmp}/services-runner.XXXXXX")" || { err "cannot create a temporary directory"; return 1; }
  if ! runner_render_config "${uuid}" >"${tmp}/config.yaml"; then rm -rf "${tmp}"; return 1; fi
  if ! cp "$(_runner_dir)/forgejo-runner.service" "${tmp}/unit"; then rm -rf "${tmp}"; err "cannot read the runner unit"; return 1; fi
  if ! limactl shell "${SERVICES_VM}" -- sudo mkdir -p "${RUNNER_CONFIG_DIR}" "${RUNNER_UNIT_FILE%/*}" \
    || ! _vm_put "${RUNNER_CONFIG_DIR}/config.yaml.new" "${tmp}/config.yaml" \
    || ! _vm_put "${RUNNER_UNIT_FILE}.new" "${tmp}/unit"; then
    rm -rf "${tmp}"
    err "cannot put the runner's files in the ${SERVICES_VM} VM"
    return 1
  fi
  rm -rf "${tmp}"
  {
    echo 'set -euo pipefail'
    _vm_var image "${RUNNER_IMAGE}"
    _vm_var bin "${RUNNER_BIN}"
    _vm_var dir "${RUNNER_CONFIG_DIR}"
    _vm_var unit_file "${RUNNER_UNIT_FILE}"
    _vm_var unit "${RUNNER_UNIT}"
    cat <<'VM_SCRIPT'
changed=0
install_new() {  # <new file> <file>: the new file replaces the file when they differ
  if cmp -s "$1" "$2"; then rm -f "$1"; else mv -f "$1" "$2"; changed=1; fi
}
if [ ! -x "${bin}" ] || [ "$(cat "${dir}/image" 2>/dev/null || true)" != "${image}" ]; then
  mkdir -p "${bin%/*}"
  ctr="$(nerdctl create "${image}")"
  if ! nerdctl cp "${ctr}:/bin/forgejo-runner" "${bin}.new"; then
    nerdctl rm -f "${ctr}" || echo "services: could not remove the container ${ctr}" >&2
    echo "services: copying the runner binary out of ${image} failed" >&2
    exit 1
  fi
  nerdctl rm "${ctr}"
  chmod 0755 "${bin}.new"
  mv -f "${bin}.new" "${bin}"
  printf '%s\n' "${image}" >"${dir}/image"
  changed=1
fi
install_new "${dir}/config.yaml.new" "${dir}/config.yaml"
chown root:runner "${dir}/config.yaml"
chmod 0640 "${dir}/config.yaml"
install_new "${unit_file}.new" "${unit_file}"
if [ "${changed}" = 1 ]; then
  systemctl daemon-reload
fi
systemctl enable "${unit}"
if [ "${changed}" = 1 ]; then
  systemctl restart "${unit}"
else
  systemctl start "${unit}"
fi
VM_SCRIPT
  } | _vm_script || { err "installing and starting the runner failed"; return 1; }
}

# runner_check_name: read the runner's stored name back from the forge's action_runner table, after
# the registration. It passes only when the table holds exactly one row and that row is RUNNER_NAME;
# it then prints `runner name: <RUNNER_NAME>`. Otherwise it names the expected name and what it found
# on stderr, and returns 1. A failed query is named too: nothing is taken as a default.
runner_check_name() {
  local out rc=0 count found
  out="$(printf '%s\n' 'select name from action_runner order by id;' | forgejo_db_query && printf x)" || rc=$?
  if [ "${rc}" -ne 0 ]; then
    err "cannot read the runner's stored name from the forge's action_runner table (exit ${rc}); it must be ${RUNNER_NAME}"
    return 1
  fi
  # The x keeps the output's trailing newlines, which command substitution would drop.
  out="${out%x}"
  count="$(printf '%s' "${out}" | grep -c '')" || true
  case "${count}" in
    0)
      err "the forge stores no runner: action_runner has no rows; the runner must be stored as ${RUNNER_NAME}"
      return 1 ;;
    1) found="$(printf '%s' "${out}")" ;;  # one line: command substitution drops its newline
    *)
      found="$(printf '%s' "${out}" | awk 'NR > 1 { printf ", " } { printf "%s", $0 }')"
      err "the forge stores ${count} runners (${found}); the runner must be the one row ${RUNNER_NAME}"
      return 1 ;;
  esac
  if [ "${found}" != "${RUNNER_NAME}" ]; then
    err "the forge stores the runner as '${found}', not ${RUNNER_NAME}"
    return 1
  fi
  echo "runner name: ${RUNNER_NAME}"
}

# runner_check_labels: read the runner's stored labels back from the forge's action_runner table. The
# column agent_labels holds a JSON array of label names in Go's json.Marshal form (no spaces), and the
# expected array is built from runner_label_names. It passes only when the table holds exactly one row
# and that row is exactly the expected array; it then prints `runner labels: <array>`. Otherwise it
# names the expected array and what it found on stderr, and returns 1. Zero rows, several rows and a
# failed query are each named failures: nothing is taken as a default.
runner_check_labels() {
  local names expected name out rc=0 count found
  local -a parts=()
  names="$(runner_label_names)" || return 1
  case "${names}" in
    *\"* | *\\*)
      err "the runner's label names '${names}' hold a double quote or a backslash; no JSON array can be built from them"
      return 1 ;;
  esac
  IFS=',' read -r -a parts <<<"${names}"
  expected=""
  for name in "${parts[@]}"; do expected="${expected:+${expected},}\"${name}\""; done
  expected="[${expected}]"
  out="$(printf '%s\n' 'select agent_labels from action_runner order by id;' | forgejo_db_query && printf x)" || rc=$?
  if [ "${rc}" -ne 0 ]; then
    err "cannot read the runner's stored labels from the forge's action_runner table (exit ${rc}); they must be ${expected}"
    return 1
  fi
  # The x keeps the output's trailing newlines, which command substitution would drop.
  out="${out%x}"
  count="$(printf '%s' "${out}" | grep -c '')" || true
  case "${count}" in
    0)
      err "the forge stores no runner: action_runner has no rows; the runner's labels must be ${expected}"
      return 1 ;;
    1) found="$(printf '%s' "${out}")" ;;  # one line: command substitution drops its newline
    *)
      found="$(printf '%s' "${out}" | awk 'NR > 1 { printf ", " } { printf "%s", $0 }')"
      err "the forge stores ${count} runners (labels ${found}); the runner must be the one row with labels ${expected}"
      return 1 ;;
  esac
  if [ "${found}" != "${expected}" ]; then
    err "the forge stores the runner's labels as '${found}', not ${expected}; the registration must give the runner's declared names"
    return 1
  fi
  echo "runner labels: ${expected}"
}

# runner_up: register the runner with the forge, check the name the forge stored, start it, then check
# the labels the forge stored. Run by every `up`, once the stack is up and the forge's port is the VM's
# own, so a restored disk gets the same runner. A stored name other than RUNNER_NAME stops it before the
# runner is installed; stored labels other than the runner's declared names fail it after the install.
runner_up() {
  local uuid
  forgejo_versions_load || return 1
  uuid="$(runner_register)" || return 1
  runner_check_name || return 1
  runner_install "${uuid}" || return 1
  runner_check_labels
}

# runner_down: stop the runner, so no job outlives the stack it reports to. Nothing to do
# before the first `up` has installed the unit.
runner_down() {
  local rc=0
  limactl shell "${SERVICES_VM}" -- sudo test -f "${RUNNER_UNIT_FILE}" || rc=$?
  case "${rc}" in
    0) ;;
    1) return 0 ;;
    *) err "cannot look for ${RUNNER_UNIT_FILE} inside the ${SERVICES_VM} VM (exit ${rc})"; return 1 ;;
  esac
  limactl shell "${SERVICES_VM}" -- sudo systemctl stop "${RUNNER_UNIT}" || { err "systemctl stop ${RUNNER_UNIT} failed"; return 1; }
}

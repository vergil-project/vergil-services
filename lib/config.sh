#!/usr/bin/env bash
# lib/config.sh - configuration, path canonicalisation and the containment check.
# Sourced by bin/services. Runs on the Mac under Bash 5, with the BSD forms of every tool.

# shellcheck disable=SC2034 # config_load's variables are this file's interface: the other
# libraries and bin/services read them, which shellcheck cannot see file by file.
SERVICES_CONFIG_DIR_NAME="vergil-services"
SERVICES_PYTHON_VERSION="3.15"
_SERVICES_PYTHON=""

# The forge stack's container subnets: constants, not configuration, and the one definition of
# them. compose.yaml pins each network's subnet to these (lib/forgejo.sh writes them into
# compose.env); the packet filter names the same values (lima/services.yaml, filled by
# _render_template in lib/vm.sh). SERVICES_NETS is nerdctl's pool, the packet filter's
# @svc_nets set. Change a value here and nowhere else: services_subnets_check holds them together.
FORGE_INTERNAL_NET="10.4.1.0/24"   # forgejo_forge-internal: Forgejo <-> Postgres only
FORGE_FRONT_NET="10.4.2.0/24"      # forgejo_forge-front: Forgejo's published port
SERVICES_NETS="10.4.0.0/16"        # every container network the services VM may run

# The source address the throwaway VM's firewall accepts Lima's SSH from (@@LIMA_SSH_SRC@@ in
# lima/services.yaml, filled by _render_template in lib/vm.sh). Lima's default user-mode network,
# the throwaway VM's, has subnet 192.168.5.0/24: its SSH forward reaches the guest from that
# subnet, and nothing else is on it. The live VM keeps $LIMA_GW, user-v2's gateway.
LIMA_SSH_SRC_USERMODE="192.168.5.0/24"

# The forge's two fleet accounts' logins before the rename of vergil-project/vergil-services#125:
# constants, not configuration. rename-forge-users renames each from its legacy login to the name
# config_load gives (FORGE_HUMAN_USER, FORGE_AGENT_USER). No other command reads these.
# shellcheck disable=SC2034 # read by services/forgejo/rename-accounts.sh, which shellcheck cannot see from here
FORGE_HUMAN_USER_LEGACY="pmoore"
# shellcheck disable=SC2034 # read by services/forgejo/rename-accounts.sh, which shellcheck cannot see from here
FORGE_AGENT_USER_LEGACY="agent-user"

# err <message>...: print an error line on stderr.
err() { echo "services: $*" >&2; }

# is_finder_file <name>: true for exactly .DS_Store, and for the ._* files that Finder and the
# copy tools write beside a file. Nothing else is a Finder file: an unexpected entry is never
# ignored by name here.
is_finder_file() {
  case "$1" in
    .DS_Store | ._*) return 0 ;;
    *) return 1 ;;
  esac
}

# limactl [args...]: the real limactl, after removing a Finder .DS_Store from ~/.lima/_disks and
# ~/.lima. Finder leaves one there, and limactl 2.3.1 reads every entry of both directories as a
# disk or an instance, so the stray file makes it fail ("identifier `.DS_Store` must match ...").
# For each directory, a regular file named exactly .DS_Store is removed and one line says so on
# stderr; a symlink or a directory of that name, and every other entry, is left alone. The call's
# exit status and stdin are limactl's own. Lima's upstream report is proposed in docs/operating.md.
limactl() {
  local dir
  for dir in "${HOME}/.lima/_disks" "${HOME}/.lima"; do
    if [ -f "${dir}/.DS_Store" ] && [ ! -L "${dir}/.DS_Store" ]; then
      rm -f "${dir}/.DS_Store" || { err "cannot remove Finder's .DS_Store from ${dir}; limactl 2.3.1 would read it as a disk or instance"; return 1; }
      err "removed Finder's .DS_Store from ${dir} (limactl 2.3.1 reads every entry there as a disk or instance)"
    fi
  done
  command limactl "$@"
}

# services_python: print the path of the uv-managed Python vrg-host installs. TOML and
# JSON are read with it, never parsed in Bash.
services_python() {
  if [ -z "${_SERVICES_PYTHON}" ]; then
    command -v uv >/dev/null 2>&1 || { err "uv is not on PATH; run vrg-host first, which installs it and its managed Python"; return 1; }
    local found
    found="$(uv python find --managed-python "${SERVICES_PYTHON_VERSION}")" \
      || { err "uv found no managed Python ${SERVICES_PYTHON_VERSION}; run vrg-host first"; return 1; }
    [ -x "${found}" ] || { err "uv reported ${found} as the managed Python, but it is not executable"; return 1; }
    _SERVICES_PYTHON="${found}"
  fi
  printf '%s\n' "${_SERVICES_PYTHON}"
}

# canonical_path <path>: the absolute path with symlinks resolved. A path that does not
# exist yet is resolved as far as it exists (os.path.realpath), so a data disk's
# directory can be checked before it is created. BSD readlink has no -f, so Python does it.
canonical_path() {
  local py
  py="$(services_python)" || return 1
  "${py}" -I -c 'import os, sys; print(os.path.realpath(sys.argv[1]))' "$1"
}

# _expand_tilde <value>: a leading ~ or ~/ becomes $HOME, as vergil-tooling's _expand does.
_expand_tilde() {
  case "$1" in
    "~") printf '%s\n' "${HOME}" ;;
    \~/*) printf '%s\n' "${HOME}/${1#\~/}" ;;
    *) printf '%s\n' "$1" ;;
  esac
}

# _read_projects_dir: print the canonical top-level projects_dir of identities.toml.
# Exit 1 with a message when the file is missing or malformed, when the top-level
# projects_dir is unset, or when it is not an absolute path once ~ is expanded.
_read_projects_dir() {
  local file="${HOME}/.config/vergil/identities.toml" py
  [ -f "${file}" ] || { err "${file} does not exist; the services host reads the projects directory only from its top-level projects_dir"; return 1; }
  py="$(services_python)" || return 1
  "${py}" -I -c '
import os, sys, tomllib

path = sys.argv[1]
try:
    with open(path, "rb") as handle:
        raw = tomllib.load(handle)
except (OSError, tomllib.TOMLDecodeError) as exc:
    print(f"services: cannot read {path}: {exc}", file=sys.stderr)
    sys.exit(1)

value = raw.get("projects_dir")
if not value:
    # vergil-tooling refuses the per-identity layout itself (vergil-project/vergil-tooling#5712),
    # so the services host only needs the top-level value and accepts no fallback.
    print(f"services: {path} has no top-level projects_dir; set it (the services host accepts no fallback)", file=sys.stderr)
    sys.exit(1)

expanded = os.path.expanduser(str(value))
if not os.path.isabs(expanded):
    print(f"services: projects_dir {value!r} in {path} is not an absolute path", file=sys.stderr)
    sys.exit(1)
print(os.path.realpath(expanded))
' "${file}"
}

# _config_value <key> <value>: validate and set one config.env value.
_config_set() {
  local key="$1" value="$2"
  case "${key}" in
    FORGE_ORG)
      # Removed in epic vergil-project/.github#2172 task 1a: the org is an input to each command (--org).
      err "config.env: FORGE_ORG is removed; remove the line from ${SERVICES_CONFIG_DIR}/config.env. Each command takes its org by --org"
      return 1
      ;;
    SERVICES_DATA_DISK | SERVICES_VM | FORGE_HUMAN_USER | FORGE_ADMIN_USER | FORGE_AGENT_USER | FORGE_RELEASE_TEAM | FORGE_AGENTS_TEAM)
      [[ "${value}" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]] || { err "config.env: ${key}='${value}' is not a plain name (letters, digits, '.', '_', '-')"; return 1; }
      ;;
    SERVICES_DATA_DISK_SIZE)
      [[ "${value}" =~ ^[0-9]+(GiB|TiB|GB|TB)$ ]] || { err "config.env: ${key}='${value}' is not a size such as 256GiB"; return 1; }
      ;;
    SERVICES_SNAPSHOT_DIR)
      value="$(_expand_tilde "${value}")"
      [[ "${value}" == /* ]] || { err "config.env: ${key} must be an absolute path"; return 1; }
      ;;
    FORGE_PORT)
      [[ "${value}" =~ ^[0-9]+$ ]] || { err "config.env: FORGE_PORT='${value}' is not an integer"; return 1; }
      if [ "$((10#${value}))" -lt 1024 ] || [ "$((10#${value}))" -gt 65535 ]; then
        err "config.env: FORGE_PORT=${value} is outside 1024-65535; the forge uses an unprivileged port"
        return 1
      fi
      value="$((10#${value}))"
      ;;
    SERVICES_BACKUP_TIME | SERVICES_RESTORE_TEST_TIME)
      [[ "${value}" =~ ^([01][0-9]|2[0-3]):[0-5][0-9]$ ]] || { err "config.env: ${key}='${value}' is not a time of day, HH:MM"; return 1; }
      ;;
    SERVICES_RESTORE_TEST_DAY)
      [[ "${value}" =~ ^(Sunday|Monday|Tuesday|Wednesday|Thursday|Friday|Saturday)$ ]] || { err "config.env: ${key}='${value}' is not a day name, such as Sunday"; return 1; }
      ;;
    SERVICES_ADDRESS)
      [[ "${value}" =~ ^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})$ ]] || { err "config.env: SERVICES_ADDRESS='${value}' is not an IPv4 address"; return 1; }
      local octet
      for octet in "${BASH_REMATCH[@]:1}"; do
        [ "$((10#${octet}))" -le 255 ] || { err "config.env: SERVICES_ADDRESS='${value}' has an octet above 255"; return 1; }
      done
      ;;
    *)
      err "config.env: unknown key '${key}'"
      return 1
      ;;
  esac
  printf -v "${key}" '%s' "${value}"
}

# services_subnets_check: exit 1, naming the value, unless FORGE_INTERNAL_NET and FORGE_FRONT_NET
# are IPv4 networks written with their network address, each inside SERVICES_NETS, and they do
# not overlap. Python's ipaddress reads them: a regex would accept 10.4.1.1/24. config_load runs
# it, so a bad definition stops every command.
services_subnets_check() {
  local py
  py="$(services_python)" || return 1
  "${py}" -I -c '
import ipaddress, sys

def parse(label, value):
    try:
        return ipaddress.IPv4Network(value, strict=True)
    except ValueError as exc:
        print(f"services: {label} = {value!r} is not an IPv4 network with its network address: {exc}", file=sys.stderr)
        sys.exit(1)

services = parse("SERVICES_NETS", sys.argv[1])
internal = parse("FORGE_INTERNAL_NET", sys.argv[2])
front = parse("FORGE_FRONT_NET", sys.argv[3])
for label, net in (("FORGE_INTERNAL_NET", internal), ("FORGE_FRONT_NET", front)):
    if not net.subnet_of(services):
        print(f"services: {label} = {net} is outside SERVICES_NETS = {services}; the packet filter names only SERVICES_NETS", file=sys.stderr)
        sys.exit(1)
if internal.overlaps(front):
    print(f"services: FORGE_INTERNAL_NET = {internal} and FORGE_FRONT_NET = {front} overlap; each network needs its own subnet", file=sys.stderr)
    sys.exit(1)
' "${SERVICES_NETS}" "${FORGE_INTERNAL_NET}" "${FORGE_FRONT_NET}"
}

# config_load: set the configuration from its defaults, ~/.config/vergil-services/config.env
# (KEY=VALUE lines; never sourced, so a value is never executed) and identities.toml.
# Sets SERVICES_DATA_DISK (read only by the first bootstrap), SERVICES_DATA_DISK_SIZE,
# SERVICES_SNAPSHOT_DIR, SERVICES_VM, FORGE_PORT, SERVICES_ADDRESS, the schedule's
# SERVICES_BACKUP_TIME, SERVICES_RESTORE_TEST_DAY and SERVICES_RESTORE_TEST_TIME, and the
# account and team names (FORGE_HUMAN_USER, FORGE_ADMIN_USER, FORGE_AGENT_USER,
# FORGE_RELEASE_TEAM, FORGE_AGENTS_TEAM: the only place these names are written) and
# PROJECTS_DIR (canonical). Exits non-zero, saying why, on anything it cannot accept.
config_load() {
  SERVICES_DATA_DISK="services-data"
  SERVICES_DATA_DISK_SIZE="256GiB"
  SERVICES_SNAPSHOT_DIR="${HOME}/dev/services-snapshots"
  SERVICES_VM="services"
  FORGE_HUMAN_USER="wphillipmoore"
  FORGE_ADMIN_USER="forge-admin"
  FORGE_AGENT_USER="wphillipmoore-vergil-user"
  FORGE_RELEASE_TEAM="release"
  FORGE_AGENTS_TEAM="agents"
  FORGE_PORT="3300"
  SERVICES_ADDRESS="192.168.104.1"
  SERVICES_BACKUP_TIME="03:30"           # the scheduled backup, daily (lib/schedule.sh)
  SERVICES_RESTORE_TEST_DAY="Sunday"     # the scheduled restore test, weekly, after the backup
  SERVICES_RESTORE_TEST_TIME="04:30"
  SERVICES_CONFIG_DIR="${HOME}/.config/${SERVICES_CONFIG_DIR_NAME}"

  local file="${SERVICES_CONFIG_DIR}/config.env" line key value
  if [ -f "${file}" ]; then
    while IFS= read -r line || [ -n "${line}" ]; do
      case "${line}" in "" | "#"*) continue ;; esac
      [[ "${line}" =~ ^([A-Z][A-Z0-9_]*)=(.*)$ ]] || { err "${file}: not a KEY=VALUE line: ${line}"; return 1; }
      key="${BASH_REMATCH[1]}"
      value="${BASH_REMATCH[2]}"
      case "${value}" in
        \"*\") value="${value#\"}"; value="${value%\"}" ;;
        \'*\') value="${value#\'}"; value="${value%\'}" ;;
      esac
      _config_set "${key}" "${value}" || return 1
    done <"${file}"
  fi
  [ "$((10#${FORGE_PORT}))" -ge 1024 ] || { err "FORGE_PORT=${FORGE_PORT} is outside 1024-65535"; return 1; }

  PROJECTS_DIR="$(_read_projects_dir)" || return 1
  # The default snapshot directory is canonicalised the same way its checks will see it.
  SERVICES_SNAPSHOT_DIR="$(canonical_path "${SERVICES_SNAPSHOT_DIR}")" || return 1
  services_subnets_check || return 1
  return 0
}

# contained_check <path>: exit 1, naming the path it collides with, if <path> is inside,
# equal to or an ancestor of the projects directory, ~/.claude/projects, ~/.claude/skills
# or ~/.config. Used for the data disk's directory (task 2) and the snapshot directory
# (task 6): both hold the instance secrets, so neither may be reachable from an agent VM.
contained_check() {
  [ -n "${PROJECTS_DIR:-}" ] || { err "contained_check ran before config_load"; return 1; }
  local path protected label name
  path="$(canonical_path "$1")" || return 1
  # The agent VMs' mounts are fixed by vergil-tooling's src/vergil_tooling/lib/lima.py
  # (create_vm mounts projects_dir, ~/.claude/projects writable and ~/.claude/skills);
  # ~/.config is added because it holds the App keys and the forge token. Keep this list
  # in step with that file.
  for name in projects claude-projects claude-skills config; do
    case "${name}" in
      projects) protected="${PROJECTS_DIR}"; label="the projects directory (${PROJECTS_DIR})" ;;
      claude-projects) protected="$(canonical_path "${HOME}/.claude/projects")" || return 1; label="${protected}" ;;
      claude-skills) protected="$(canonical_path "${HOME}/.claude/skills")" || return 1; label="${protected}" ;;
      config) protected="$(canonical_path "${HOME}/.config")" || return 1; label="${protected}" ;;
    esac
    local p="${path%/}/" q="${protected%/}/"
    if [ "${p}" = "${q}" ]; then
      err "${path} is equal to ${label}; the services host's data must stay out of every agent VM mount"
      return 1
    elif [[ "${p}" == "${q}"* ]]; then
      case "${name}" in
        projects) err "${path} is inside the projects directory (${PROJECTS_DIR}); the services host's data must stay out of every agent VM mount" ;;
        *) err "${path} is inside ${label}, which every agent VM mounts or may read" ;;
      esac
      return 1
    elif [[ "${q}" == "${p}"* ]]; then
      err "${path} is an ancestor of ${label}, so it would contain it"
      return 1
    fi
  done
  return 0
}

# json_select <name> <dotted.path>: read JSON on stdin (one array, or one object per
# line, as limactl prints it), find the record whose "name" is <name> and print the
# values at the dotted path, one per line, flattening lists. Exit 3 when no record has
# that name; exit 0 with no output when the record has no such value.
json_select() {
  local py
  py="$(services_python)" || return 1
  "${py}" -I -c '
import json, sys

name, path = sys.argv[1], sys.argv[2]
text = sys.stdin.read().strip()
records = []
if text:
    try:
        data = json.loads(text)
        records = data if isinstance(data, list) else [data]
    except json.JSONDecodeError:
        records = [json.loads(line) for line in text.splitlines() if line.strip()]

def walk(values, parts):
    for part in parts:
        nxt = []
        for value in values:
            for item in (value if isinstance(value, list) else [value]):
                if isinstance(item, dict) and part in item:
                    nxt.append(item[part])
        values = nxt
    return values

for record in records:
    if record.get("name") == name:
        parts = [p for p in path.split(".") if p]
        for value in walk([record], parts):
            for item in (value if isinstance(value, list) else [value]):
                print(item)
        sys.exit(0)
sys.exit(3)
' "$1" "$2"
}

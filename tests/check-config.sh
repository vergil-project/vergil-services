#!/usr/bin/env bash
# tests/check-config.sh - config_load and contained_check (plan task 2, Review focus 3).
# shellcheck disable=SC2016,SC2088 # a literal ~ is what identities.toml holds; single quotes keep $(...) inert
set -uo pipefail
# shellcheck source=/dev/null
source "$(dirname "$0")/lib/macos-stubs.sh"

t_init
t_stub_uv
mkdir -p "${HOME}/dev/projects/repo" "${HOME}/.claude/projects" "${HOME}/.claude/skills" "${HOME}/.lima/_disks/services-data"

# cc <path>: load the config, then run contained_check on the path. Exit 9 means the
# config itself failed to load, so a refusal below is never a config failure in disguise.
cc() {
  t_run "source '${T_ROOT}/lib/config.sh'; config_load || exit 9; contained_check '$1'"
}

for written in "${HOME}/dev/projects" "~/dev/projects"; do
  t_write_identities "${written}"
  label="projects_dir written '${written}'"
  cc "${HOME}/dev/projects/repo/data"
  t_expect_rc 1 "inside the projects directory is refused (${label})"
  t_expect_out "inside the projects directory" "the refusal names the projects directory (${label})"
  cc "${HOME}/dev/projects"
  t_expect_rc 1 "equal to the projects directory is refused (${label})"
  cc "${HOME}/dev"
  t_expect_rc 1 "an ancestor, ~/dev, is refused (${label})"
  cc "${HOME}"
  t_expect_rc 1 "an ancestor, ~, is refused (${label})"
  cc "/"
  t_expect_rc 1 "the root is refused (${label})"
done

t_write_identities "~/dev/projects"
cc "${HOME}/.config"
t_expect_rc 1 "~/.config itself is refused"
cc "${HOME}/.config/vergil/forge"
t_expect_rc 1 "a path inside ~/.config is refused"
t_expect_out "${HOME}/.config" "the refusal names ~/.config"
cc "${HOME}/.claude/projects"
t_expect_rc 1 "~/.claude/projects is refused"
cc "${HOME}/.claude/projects/x"
t_expect_rc 1 "a path inside ~/.claude/projects is refused"
cc "${HOME}/.claude/skills"
t_expect_rc 1 "~/.claude/skills is refused"
cc "${HOME}/.claude/skills/x"
t_expect_rc 1 "a path inside ~/.claude/skills is refused"
cc "${HOME}/.claude"
t_expect_rc 1 "~/.claude, above both, is refused"

ln -s "${HOME}/dev/projects/repo" "${HOME}/link-into-projects"
cc "${HOME}/link-into-projects/data"
t_expect_rc 1 "a path that reaches the projects directory through a symlink is refused"

cc "${HOME}/.lima/_disks/services-data"
t_expect_rc 0 "a path outside every protected path passes"
cc "${HOME}/dev/services-snapshots"
t_expect_rc 0 "a sibling of the projects directory passes"
cc "${HOME}/dev/projects-other"
t_expect_rc 0 "a name that only shares the projects directory's prefix passes"

# config_load's source of projects_dir
t_write_identities "~/dev/projects"
t_run "source '${T_ROOT}/lib/config.sh'; config_load && echo \"[\${PROJECTS_DIR}]\""
t_expect_out "[${HOME}/dev/projects]" "a projects_dir written with ~ is expanded and canonicalised"

printf 'default_identity = "user"\n\n[identities.user]\nvm_instance = "user"\n' >"${HOME}/.config/vergil/identities.toml"
t_run "source '${T_ROOT}/lib/config.sh'; config_load"
t_expect_rc 1 "config_load exits 1 when identities.toml has no top-level projects_dir"
t_expect_out "projects_dir" "the refusal names projects_dir"

printf 'default_identity = "user"\n\n[identities.user]\nvm_instance = "user"\nprojects_dir = "~/dev/projects"\n' >"${HOME}/.config/vergil/identities.toml"
t_run "source '${T_ROOT}/lib/config.sh'; config_load"
t_expect_rc 1 "config_load accepts no per-identity fallback for projects_dir"

rm -f "${HOME}/.config/vergil/identities.toml"
t_run "source '${T_ROOT}/lib/config.sh'; config_load"
t_expect_rc 1 "config_load exits 1 when identities.toml does not exist"

printf 'projects_dir = [broken\n' >"${HOME}/.config/vergil/identities.toml"
t_run "source '${T_ROOT}/lib/config.sh'; config_load"
t_expect_rc 1 "config_load exits 1 on a malformed identities.toml"

# Defaults and FORGE_PORT
t_write_identities "~/dev/projects"
t_run "source '${T_ROOT}/lib/config.sh'; config_load && echo \"\${FORGE_PORT} \${SERVICES_DATA_DISK} \${SERVICES_DATA_DISK_SIZE} \${SERVICES_VM} \${SERVICES_ADDRESS} \${SERVICES_SNAPSHOT_DIR}\""
t_expect_out "3300 services-data 256GiB services 192.168.104.1 ${HOME}/dev/services-snapshots" "every default is as the plan gives it, FORGE_PORT 3300"
t_run "source '${T_ROOT}/lib/config.sh'; config_load && echo \"[\${FORGE_ORG-unset}]\""
t_expect_out "[unset]" "FORGE_ORG is no longer set: every org is named by --org"
t_write_config "FORGE_ORG=home"
t_run "source '${T_ROOT}/lib/config.sh'; config_load"
t_expect_rc 1 "a config.env that still sets FORGE_ORG makes config_load exit 1"
t_expect_out "FORGE_ORG" "the refusal names the key FORGE_ORG"
t_expect_out "remove the line" "the refusal says to remove the line"
t_expect_no_out "unknown key" "the refusal for FORGE_ORG is not the generic unknown-key error"
rm -f "${HOME}/.config/vergil-services/config.env"

for bad in 80 0 abc 1023 65536 3300x ""; do
  t_write_config "FORGE_PORT=${bad}"
  t_run "source '${T_ROOT}/lib/config.sh'; config_load"
  t_expect_rc 1 "config_load exits 1 for FORGE_PORT='${bad}'"
done
for good in 1024 3300 65535; do
  t_write_config "FORGE_PORT=${good}"
  t_run "source '${T_ROOT}/lib/config.sh'; config_load && echo \"port=\${FORGE_PORT}\""
  t_expect_out "port=${good}" "config_load accepts FORGE_PORT=${good}"
done

t_write_config "# a comment" "" "SERVICES_DATA_DISK=services-data-x" "SERVICES_SNAPSHOT_DIR=~/snaps"
t_run "source '${T_ROOT}/lib/config.sh'; config_load && echo \"\${SERVICES_DATA_DISK} \${SERVICES_SNAPSHOT_DIR}\""
t_expect_out "services-data-x ${HOME}/snaps" "config.env values are read, comments skipped, a leading ~ expanded"

t_write_config "NOT_A_KEY=1"
t_run "source '${T_ROOT}/lib/config.sh'; config_load"
t_expect_rc 1 "an unknown key in config.env is refused, not ignored"
t_write_config 'SERVICES_VM=$(touch /tmp/pwned)'
t_run "source '${T_ROOT}/lib/config.sh'; config_load"
t_expect_rc 1 "a value that is not a plain name is refused"
t_write_config "SERVICES_ADDRESS=not-an-address"
t_run "source '${T_ROOT}/lib/config.sh'; config_load"
t_expect_rc 1 "a SERVICES_ADDRESS that is not an IPv4 address is refused"

# The account and team names: config_load's alone (plan task 4).
rm -f "${HOME}/.config/vergil-services/config.env"
t_run "source '${T_ROOT}/lib/config.sh'; config_load && echo \"\${FORGE_HUMAN_USER} \${FORGE_ADMIN_USER} \${FORGE_AGENT_USER} \${FORGE_RELEASE_TEAM} \${FORGE_AGENTS_TEAM}\""
t_expect_out "wphillipmoore forge-admin wphillipmoore-vergil-user release agents" "the account and team names default to the plan's names"
for key in FORGE_HUMAN_USER FORGE_ADMIN_USER FORGE_AGENT_USER FORGE_RELEASE_TEAM FORGE_AGENTS_TEAM; do
  t_write_config "${key}=not a name"
  t_run "source '${T_ROOT}/lib/config.sh'; config_load"
  t_expect_rc 1 "config_load refuses a ${key} that is not a plain name"
  t_write_config "${key}=\$(touch /tmp/pwned)"
  t_run "source '${T_ROOT}/lib/config.sh'; config_load"
  t_expect_rc 1 "config_load refuses a ${key} that carries a command"
done
t_write_config "FORGE_AGENT_USER=agent-reviewer" "FORGE_RELEASE_TEAM=maintainers"
t_run "source '${T_ROOT}/lib/config.sh'; config_load && echo \"\${FORGE_AGENT_USER} \${FORGE_RELEASE_TEAM}\""
t_expect_out "agent-reviewer maintainers" "configured account and team names are read"
rm -f "${HOME}/.config/vergil-services/config.env"

t_summary

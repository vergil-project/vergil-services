#!/usr/bin/env bash
# lib/schedule.sh - the per-user launchd agents of the services host: the daily backup
# (`backup --scheduled`) and the weekly restore test (`restore-test --scheduled`). Sourced by
# bin/services after lib/restore_test.sh. Runs on the Mac under Bash 5. No root: the agents
# are written to ~/Library/LaunchAgents and loaded into the user's gui domain. Both agents are
# rendered from launchd/services-backup.plist.tmpl.

SCHEDULE_INTERPRETER="/opt/homebrew/bin/bash"          # fixed: launchd never looks it up
SCHEDULE_PATH="/opt/homebrew/bin:/usr/bin:/bin:/usr/sbin:/sbin"   # fixed: launchd's PATH is the bare one
# The tools bin/services calls that launchd's PATH may not reach: install refuses, naming any
# that is not on SCHEDULE_PATH.
SCHEDULE_TOOLS=(limactl uv tmutil lsof sysctl defaults shasum launchctl)
SCHEDULE_BACKUP_LABEL="com.vergil.services-backup"
SCHEDULE_RESTORE_LABEL="com.vergil.services-restore-test"

_schedule_interpreter_present() { [ -x "${SCHEDULE_INTERPRETER}" ]; }

# _schedule_tool_path <tool>: the tool's path on SCHEDULE_PATH; exit 1 when it is not there.
# type -P, not command -v: config.sh defines a limactl function, which command -v reports whatever
# PATH holds, so only a search of PATH for the binary shows whether it is installed.
_schedule_tool_path() {
  (hash -r; PATH="${SCHEDULE_PATH}"; type -P "$1")
}

# _schedule_check: exit 1, naming every missing piece, unless the interpreter and every tool
# are on the agents' own view of the system. Nothing is loaded before this passes.
_schedule_check() {
  local tool missing=""
  _schedule_interpreter_present || missing="${missing:+${missing}, }${SCHEDULE_INTERPRETER} (the interpreter the agents start with)"
  for tool in "${SCHEDULE_TOOLS[@]}"; do
    _schedule_tool_path "${tool}" >/dev/null || missing="${missing:+${missing}, }${tool} (not on ${SCHEDULE_PATH})"
  done
  if [ -n "${missing}" ]; then
    err "the agents run under launchd's PATH (${SCHEDULE_PATH}); missing: ${missing}; install what is missing, then run bin/services schedule install again"
    return 1
  fi
}

# _schedule_safe <value>: exit 1 unless the value is a plain path, which the rendered plist
# can hold without XML escaping.
_schedule_safe() {
  [[ "$1" =~ ^[A-Za-z0-9/._+-]+$ ]] || { err "'$1' cannot be written into a launchd plist: use a plain path of letters, digits and . _ + - /"; return 1; }
}

# _schedule_hm <HH:MM>: print "<hour> <minute>" as integers.
_schedule_hm() {
  [[ "$1" =~ ^([01][0-9]|2[0-3]):([0-5][0-9])$ ]] || { err "'$1' is not a time of day, HH:MM"; return 1; }
  printf '%d %d\n' "$((10#${BASH_REMATCH[1]}))" "$((10#${BASH_REMATCH[2]}))"
}

# _schedule_weekday <name>: launchd's Weekday for a day name (Sunday is 0).
_schedule_weekday() {
  case "$1" in
    Sunday) echo 0 ;; Monday) echo 1 ;; Tuesday) echo 2 ;; Wednesday) echo 3 ;;
    Thursday) echo 4 ;; Friday) echo 5 ;; Saturday) echo 6 ;;
    *) err "SERVICES_RESTORE_TEST_DAY='$1' is not a day name"; return 1 ;;
  esac
}

# _schedule_when <backup|restore-test>: print "<hour> <minute> <weekday or empty>", the
# agent's calendar from the configuration.
_schedule_when() {
  local hm wd
  case "$1" in
    backup)
      hm="$(_schedule_hm "${SERVICES_BACKUP_TIME}")" || return 1
      printf '%s\n' "${hm}"
      ;;
    restore-test)
      hm="$(_schedule_hm "${SERVICES_RESTORE_TEST_TIME}")" || return 1
      wd="$(_schedule_weekday "${SERVICES_RESTORE_TEST_DAY}")" || return 1
      printf '%s %s\n' "${hm}" "${wd}"
      ;;
    *) err "no scheduled agent named '$1'"; return 1 ;;
  esac
}

# _schedule_render <label> <command> <hour> <minute> <weekday or empty> <log>: the plist text.
_schedule_render() {
  local label="$1" command="$2" hour="$3" minute="$4" weekday="$5" log="$6"
  local template="${SERVICES_ROOT}/launchd/services-backup.plist.tmpl" weekday_key=""
  [ -f "${template}" ] || { err "${template} does not exist"; return 1; }
  if [ -n "${weekday}" ]; then weekday_key="<key>Weekday</key><integer>${weekday}</integer>"; fi
  sed \
    -e "s|@@LABEL@@|${label}|" \
    -e "s|@@SERVICES_ROOT@@|${SERVICES_ROOT}|" \
    -e "s|@@COMMAND@@|${command}|" \
    -e "s|@@HOUR@@|${hour}|" \
    -e "s|@@MINUTE@@|${minute}|" \
    -e "s|@@WEEKDAY@@|${weekday_key}|" \
    -e "s|@@LOG@@|${log}|" \
    "${template}"
}

# _schedule_plist <label>: where the agent's plist is written.
_schedule_plist() { printf '%s\n' "${HOME}/Library/LaunchAgents/$1.plist"; }

# _schedule_label <backup|restore-test>: the agent's label.
_schedule_label() {
  case "$1" in
    backup) echo "${SCHEDULE_BACKUP_LABEL}" ;;
    restore-test) echo "${SCHEDULE_RESTORE_LABEL}" ;;
    *) err "no scheduled agent named '$1'"; return 1 ;;
  esac
}

# _schedule_text <backup|restore-test>: the agent's plist, rendered from the configuration.
_schedule_text() {
  local label when hour minute weekday log="${SERVICES_SNAPSHOT_DIR}/backup.log"
  label="$(_schedule_label "$1")" || return 1
  when="$(_schedule_when "$1")" || return 1
  read -r hour minute weekday <<<"${when}"
  _schedule_safe "${SERVICES_ROOT}" || return 1
  _schedule_safe "${log}" || return 1
  _schedule_render "${label}" "$1" "${hour}" "${minute}" "${weekday:-}" "${log}"
}

# _schedule_loaded <label>: exit 0 when launchd has the agent loaded, 1 when it does not, 2
# (printed) for any other launchctl failure.
_schedule_loaded() {
  local rc=0
  launchctl print "gui/$(id -u)/$1" >/dev/null 2>&1 || rc=$?
  case "${rc}" in
    0) return 0 ;;
    113) return 1 ;;
    *) err "launchctl print gui/$(id -u)/$1 failed (exit ${rc})"; return 2 ;;
  esac
}

# _schedule_unload <label>: unload the agent when it is loaded.
_schedule_unload() {
  local rc=0
  _schedule_loaded "$1" || rc=$?
  case "${rc}" in
    0) launchctl bootout "gui/$(id -u)/$1" || { err "launchctl bootout gui/$(id -u)/$1 failed"; return 1; } ;;
    1) ;;
    *) return 1 ;;
  esac
}

# _schedule_install <backup|restore-test>: write the agent's plist, unloading it first when it
# is loaded, and load it with launchctl bootstrap gui/<uid>.
_schedule_install() {
  local agent="$1" label plist text
  label="$(_schedule_label "${agent}")" || return 1
  text="$(_schedule_text "${agent}")" || return 1
  plist="$(_schedule_plist "${label}")"
  _schedule_unload "${label}" || return 1
  mkdir -p "$(dirname "${plist}")" || { err "cannot create $(dirname "${plist}")"; return 1; }
  _write_file "${plist}" 644 "${text}" || return 1
  launchctl bootstrap "gui/$(id -u)" "${plist}" || { err "launchctl bootstrap gui/$(id -u) ${plist} failed"; return 1; }
  echo "loaded ${label}: ${plist}"
}

# _schedule_next_run <backup|restore-test>: the next local time the agent fires, from its
# calendar, as "<date> <time> (daily|weekly)".
_schedule_next_run() {
  local when hour minute weekday py
  when="$(_schedule_when "$1")" || return 1
  read -r hour minute weekday <<<"${when}"
  py="$(services_python)" || return 1
  "${py}" -I -c '
import datetime, sys

hour, minute, weekday = int(sys.argv[1]), int(sys.argv[2]), sys.argv[3]
now = datetime.datetime.now().replace(second=0, microsecond=0)
when = now.replace(hour=hour, minute=minute)
if weekday == "":
    if when <= now:
        when += datetime.timedelta(days=1)
    cadence = "daily"
else:
    # launchd counts Sunday as 0; Python counts Monday as 0 and Sunday as 6.
    wanted = (int(weekday) - 1) % 7
    when += datetime.timedelta(days=(wanted - now.weekday()) % 7)
    if when <= now:
        when += datetime.timedelta(days=7)
    cadence = "weekly"
print(when.strftime("%Y-%m-%d %H:%M") + " (" + cadence + ")")
' "${hour}" "${minute}" "${weekday:-}"
}

# cmd_schedule install|remove|status: the per-user backup and restore-test agents.
#   install  refuses as root (id -u is 0), writing nothing; then checks the interpreter and tools
#            (refusing, loading nothing, when one is missing),
#            makes the snapshot directory, writes both plists and loads them
#   remove   unloads both agents and deletes their plists
#   status   prints whether each agent is loaded and when it next runs; exit 1 when launchctl
#            cannot say
cmd_schedule() {
  local sub="${1:-}" agent label rc problems=0 state
  case "${sub}" in
    install)
      [ "$#" -eq 1 ] || { err "usage: bin/services schedule install"; return 2; }
      [ "$(id -u)" != 0 ] || { err "schedule install must run as your own user, not root: the agents are per-user launchd agents"; return 1; }
      _schedule_check || return 1
      _snapshot_dir_prepare || return 1
      (umask 077 && : >>"${SERVICES_SNAPSHOT_DIR}/backup.log") || { err "cannot create ${SERVICES_SNAPSHOT_DIR}/backup.log"; return 1; }
      _schedule_install backup || return 1
      _schedule_install restore-test || return 1
      ;;
    remove)
      [ "$#" -eq 1 ] || { err "usage: bin/services schedule remove"; return 2; }
      for label in "${SCHEDULE_BACKUP_LABEL}" "${SCHEDULE_RESTORE_LABEL}"; do
        _schedule_unload "${label}" || return 1
        rm -f -- "$(_schedule_plist "${label}")" || { err "cannot delete $(_schedule_plist "${label}")"; return 1; }
        echo "removed ${label}"
      done
      ;;
    status)
      [ "$#" -eq 1 ] || { err "usage: bin/services schedule status"; return 2; }
      for agent in backup restore-test; do
        case "${agent}" in backup) label="${SCHEDULE_BACKUP_LABEL}" ;; *) label="${SCHEDULE_RESTORE_LABEL}" ;; esac
        rc=0
        _schedule_loaded "${label}" || rc=$?
        case "${rc}" in 0) state="loaded" ;; 1) state="not loaded" ;; *) state="unknown"; problems=1 ;; esac
        echo "${agent} agent ${label}: ${state}"
        if [ -f "$(_schedule_plist "${label}")" ]; then
          echo "  next run: $(_schedule_next_run "${agent}")" || problems=1
        else
          echo "  not installed: bin/services schedule install"
        fi
      done
      return "${problems}"
      ;;
    *)
      err "usage: bin/services schedule install|remove|status"
      return 2
      ;;
  esac
}

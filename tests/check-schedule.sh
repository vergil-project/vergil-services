#!/usr/bin/env bash
# tests/check-schedule.sh - the per-user launchd agents: the daily backup and the weekly restore
# test (plan task 6b). launchctl, limactl, uv and the other tools are stubs; the agents are
# written under a throwaway HOME, and the rendered plists are read back with plistlib.
set -uo pipefail
# shellcheck source=/dev/null
source "$(dirname "$0")/lib/macos-stubs.sh"

t_init
t_setup_services
t_stub_defaults

PY="$(command -v python3)"
# The checks run as a normal user: `id -u` is stubbed to a non-root uid, so no case depends on
# the uid the container runs as. The root case prepends its own `id` (below) that prints 0.
REAL_ID="$(command -v id)"
UID_NOW="$("${REAL_ID}" -u)"
[ "${UID_NOW}" != 0 ] || UID_NOW=501
t_stub id <<EOF
if [ "\${1:-}" = "-u" ] && [ "\$#" -eq 1 ]; then echo ${UID_NOW}; exit 0; fi
exec ${REAL_ID} "\$@"
EOF
ROOT_BIN="${T_TMP}/root-bin"
mkdir -p "${ROOT_BIN}"
cat >"${ROOT_BIN}/id" <<EOF
#!/usr/bin/env bash
if [ "\${1:-}" = "-u" ] && [ "\$#" -eq 1 ]; then echo 0; exit 0; fi
exec ${REAL_ID} "\$@"
EOF
chmod +x "${ROOT_BIN}/id"
LA="${HOME}/Library/LaunchAgents"
BACKUP="${LA}/com.vergil.services-backup.plist"
RESTORE="${LA}/com.vergil.services-restore-test.plist"
SNAPDIR="${HOME}/dev/services-snapshots"
LOADED="${T_STATE}/launchd-loaded"

# launchctl: `bootstrap gui/<uid> <plist>` loads the agent named by the plist's file name,
# `print gui/<uid>/<label>` exits 0 when it is loaded and 113 when it is not, `bootout
# gui/<uid>/<label>` unloads it (113 when it is not loaded).
t_stub launchctl <<'EOF'
echo "launchctl $*" >>"${T_LOG}"
loaded="${T_STATE}/launchd-loaded"
touch "${loaded}"
case "${1:-}" in
  bootstrap)
    [ "$#" -eq 3 ] && [ "$2" = "gui/$(id -u)" ] || { echo "launchctl stub: unexpected: $*" >&2; exit 64; }
    label="$(basename "$3" .plist)"
    if grep -qx "${label}" "${loaded}"; then echo "launchctl stub: ${label} is loaded" >&2; exit 5; fi
    echo "${label}" >>"${loaded}"
    ;;
  print | bootout)
    [ "$#" -eq 2 ] || { echo "launchctl stub: unexpected: $*" >&2; exit 64; }
    case "$2" in
      "gui/$(id -u)/"*) ;;
      *) echo "launchctl stub: unexpected target: $2" >&2; exit 64 ;;
    esac
    label="${2##*/}"
    if ! grep -qx "${label}" "${loaded}"; then exit 113; fi
    if [ "$1" = print ]; then exit 0; fi
    grep -vx "${label}" "${loaded}" >"${loaded}.new"
    mv "${loaded}.new" "${loaded}"
    ;;
  *) echo "launchctl stub: unexpected call: $*" >&2; exit 64 ;;
esac
EOF

# The driver sources bin/services and overrides the two host checks: NO_BASH makes the
# interpreter absent, NO_TOOL names a tool that is not on the fixed PATH.
DRIVER="${T_TMP}/drive.sh"
cat >"${DRIVER}" <<EOF
#!/usr/bin/env bash
source "${T_ROOT}/bin/services"
_schedule_interpreter_present() { [ -z "\${NO_BASH:-}" ]; }
_schedule_tool_path() { [ "\$1" != "\${NO_TOOL:-}" ] && command -v "\$1"; }
main "\$@"
EOF
chmod +x "${DRIVER}"

# plist <file> <python expression>: the value of the expression over the plist's contents.
plist() {
  "${PY}" -I -c '
import plistlib, sys
root = plistlib.load(open(sys.argv[1], "rb"))
print(eval(sys.argv[2], {"p": root}))
' "$1" "$2"
}

# fresh: no agent is installed or loaded, the snapshot directory exists and is 0700.
fresh() {
  : >"${T_LOG}"
  rm -rf "${LA}" "${LOADED}" "${SNAPDIR}" "${HOME}/.config/vergil-services/config.env"
  mkdir -p "${SNAPDIR}"
  chmod 700 "${SNAPDIR}"
}

# ===== install: the two agents, loaded with launchctl bootstrap gui/<uid> =====
fresh
t_run "'${DRIVER}' schedule install"
t_expect_rc 0 "schedule install succeeds with the interpreter and every tool present"
t_expect_test "the backup agent is written to the per-user LaunchAgents directory" -f "${BACKUP}"
t_expect_test "the restore-test agent is written there too" -f "${RESTORE}"
t_expect_log "launchctl bootstrap gui/${UID_NOW} ${BACKUP}" "install loads the backup agent with launchctl bootstrap gui/<uid>"
t_expect_log "launchctl bootstrap gui/${UID_NOW} ${RESTORE}" "...and the restore-test agent"
t_expect_eq "$(cat "${BACKUP}" "${RESTORE}" | grep -c '@@')" "0" "no placeholder is left in either plist"

# ===== the plists: the interpreter, the PATH, the calendar, the log, no root =====
t_expect_eq "$(plist "${BACKUP}" 'p["Label"]')" "com.vergil.services-backup" "the backup agent has its label"
t_expect_eq "$(plist "${BACKUP}" 'p["ProgramArguments"][0]')" "/opt/homebrew/bin/bash" "the backup agent starts with the fixed interpreter"
t_expect_eq "$(plist "${BACKUP}" 'p["ProgramArguments"][1]')" "${T_ROOT}/bin/services" "...then this checkout's bin/services"
t_expect_eq "$(plist "${BACKUP}" 'p["ProgramArguments"][2:]')" "['backup', '--scheduled']" "...and runs backup --scheduled"
t_expect_eq "$(plist "${BACKUP}" 'p["EnvironmentVariables"]["PATH"]')" "/opt/homebrew/bin:/usr/bin:/bin:/usr/sbin:/sbin" "the PATH is exactly the fixed one"
t_expect_eq "$(plist "${BACKUP}" 'p["StartCalendarInterval"]')" "{'Hour': 3, 'Minute': 30}" "the backup runs daily at SERVICES_BACKUP_TIME, 03:30 by default"
t_expect_eq "$(plist "${BACKUP}" '"Weekday" in p["StartCalendarInterval"]')" "False" "...with no weekday"
t_expect_eq "$(plist "${BACKUP}" 'p["StandardOutPath"]')" "${SNAPDIR}/backup.log" "its output goes to the snapshot directory's backup.log"
t_expect_eq "$(plist "${BACKUP}" 'p["StandardErrorPath"]')" "${SNAPDIR}/backup.log" "...and its errors too"
t_expect_eq "$(plist "${BACKUP}" '"UserName" in p')" "False" "the backup agent names no user: it is a per-user agent, run without root"
t_expect_eq "$(plist "${RESTORE}" 'p["Label"]')" "com.vergil.services-restore-test" "the restore-test agent has its label"
t_expect_eq "$(plist "${RESTORE}" 'p["ProgramArguments"][0]')" "/opt/homebrew/bin/bash" "the restore-test agent starts with the fixed interpreter"
t_expect_eq "$(plist "${RESTORE}" 'p["ProgramArguments"][2:]')" "['restore-test', '--scheduled']" "it runs restore-test --scheduled"
t_expect_eq "$(plist "${RESTORE}" 'p["EnvironmentVariables"]["PATH"]')" "/opt/homebrew/bin:/usr/bin:/bin:/usr/sbin:/sbin" "...with the same fixed PATH"
t_expect_eq "$(plist "${RESTORE}" 'p["StartCalendarInterval"]')" "{'Hour': 4, 'Minute': 30, 'Weekday': 0}" "it runs weekly, Sunday (launchd's 0) at 04:30, after the backup"
t_expect_eq "$(plist "${RESTORE}" 'p["StandardOutPath"]')" "${SNAPDIR}/backup.log" "its output goes to the same log"
t_expect_eq "$(plist "${RESTORE}" '"UserName" in p')" "False" "and it names no user either"
t_expect_test "the template is launchd/services-backup.plist.tmpl" -f "${T_ROOT}/launchd/services-backup.plist.tmpl"
t_expect_eq "$(grep -c '/opt/homebrew/bin/bash' "${T_ROOT}/launchd/services-backup.plist.tmpl")" "1" "the template names the interpreter once, as a constant"
t_expect_test "install makes the snapshot directory 0700" -n "$(stat -f %Lp "${SNAPDIR}" | grep -x 700)"

# ===== the configured times =====
t_write_config "SERVICES_BACKUP_TIME=05:15" "SERVICES_RESTORE_TEST_DAY=Saturday" "SERVICES_RESTORE_TEST_TIME=06:00"
t_run "'${DRIVER}' schedule install"
t_expect_rc 0 "schedule install takes the configured times"
t_expect_eq "$(plist "${BACKUP}" 'p["StartCalendarInterval"]')" "{'Hour': 5, 'Minute': 15}" "SERVICES_BACKUP_TIME reaches the backup agent"
t_expect_eq "$(plist "${RESTORE}" 'p["StartCalendarInterval"]')" "{'Hour': 6, 'Minute': 0, 'Weekday': 6}" "SERVICES_RESTORE_TEST_DAY and _TIME reach the restore-test agent (Saturday is 6)"
t_write_config "SERVICES_BACKUP_TIME=25:00"
t_run "'${DRIVER}' schedule install"
t_expect_rc 1 "a SERVICES_BACKUP_TIME that is not a time of day is refused"
rm -f "${HOME}/.config/vergil-services/config.env"

# ===== install refuses as root: the agents are per-user, so nothing is written or loaded =====
fresh
t_run "PATH='${ROOT_BIN}':\$PATH '${DRIVER}' schedule install"
t_expect_rc 1 "schedule install exits 1 when run as root (id -u is 0)"
t_expect_out "schedule install must run as your own user, not root" "...and names the reason"
t_expect_no_log "launchctl" "...and loads nothing"
t_expect_test "...and writes no backup agent" ! -e "${BACKUP}"
t_expect_test "...and writes no restore-test agent" ! -e "${RESTORE}"
t_expect_test "...and creates no LaunchAgents directory" ! -e "${LA}"
t_expect_test "...and writes no backup.log before it checks the uid" ! -e "${SNAPDIR}/backup.log"

# ===== install refuses, loading nothing, when the interpreter or a tool is missing =====
fresh
t_run "NO_BASH=1 '${DRIVER}' schedule install"
t_expect_rc 1 "schedule install exits 1 when /opt/homebrew/bin/bash is absent"
t_expect_out "/opt/homebrew/bin/bash" "...and names it"
t_expect_no_log "launchctl" "...and loads nothing"
t_expect_test "...and writes no agent" ! -e "${BACKUP}"
t_run "NO_TOOL=limactl '${DRIVER}' schedule install"
t_expect_rc 1 "schedule install exits 1 when limactl is not on the fixed PATH"
t_expect_out "limactl" "...and names it"
t_expect_no_log "launchctl" "...and loads nothing"
t_expect_test "...and writes no agent" ! -e "${BACKUP}"
t_run "NO_TOOL=uv '${DRIVER}' schedule install"
t_expect_rc 1 "schedule install exits 1 when uv is not on the fixed PATH"
t_expect_out "uv" "...and names it"

# ===== status: loaded or not, and the next runs =====
fresh
t_run "'${DRIVER}' schedule install"
: >"${T_LOG}"
t_run "'${DRIVER}' schedule status"
t_expect_rc 0 "schedule status exits 0 for an installed and loaded schedule"
t_expect_out "com.vergil.services-backup: loaded" "status says the backup agent is loaded"
t_expect_out "com.vergil.services-restore-test: loaded" "...and the restore-test agent"
t_expect_out "next run: 20" "status prints the next runs"
t_expect_log "launchctl print gui/${UID_NOW}/com.vergil.services-backup" "status asks launchctl whether the agent is loaded"
t_expect_no_log "bootout" "...and changes nothing"
t_run "'${DRIVER}' schedule remove"
t_run "'${DRIVER}' schedule status"
t_expect_out "com.vergil.services-backup: not loaded" "after remove, status says it is not loaded"

# ===== remove: unload with launchctl bootout, then delete the plists =====
fresh
t_run "'${DRIVER}' schedule install"
: >"${T_LOG}"
t_run "'${DRIVER}' schedule remove"
t_expect_rc 0 "schedule remove succeeds"
t_expect_log "launchctl bootout gui/${UID_NOW}/com.vergil.services-backup" "remove unloads the backup agent with launchctl bootout"
t_expect_log "launchctl bootout gui/${UID_NOW}/com.vergil.services-restore-test" "...and the restore-test agent"
t_expect_test "remove deletes the backup plist" ! -e "${BACKUP}"
t_expect_test "...and the restore-test plist" ! -e "${RESTORE}"
t_run "'${DRIVER}' schedule remove"
t_expect_rc 0 "schedule remove on a schedule that is not loaded succeeds"

# ===== reinstall: an agent that is already loaded is unloaded first =====
fresh
t_run "'${DRIVER}' schedule install"
t_run "'${DRIVER}' schedule install"
t_expect_rc 0 "a second schedule install replaces the loaded agents"
t_expect_log "launchctl bootout gui/${UID_NOW}/com.vergil.services-backup" "...unloading the backup agent first"

# ===== the subcommands =====
t_run "'${DRIVER}' schedule"
t_expect_rc 2 "schedule with no subcommand exits 2"
t_run "'${DRIVER}' schedule frobnicate"
t_expect_rc 2 "schedule with an unknown subcommand exits 2"

# ===== the documentation =====
t_expect_test "the README documents the schedule" -n "$(grep -F 'schedule install' "${T_ROOT}/README.md")"
t_expect_test "the README documents the restore test" -n "$(grep -F 'restore-test' "${T_ROOT}/README.md")"
t_expect_test "the README says a Mac asleep at the scheduled time runs the job at the next wake" -n "$(grep -F 'at the next wake' "${T_ROOT}/README.md")"
t_expect_test "docs/operating.md documents bin/services restore-test" -n "$(grep -F 'bin/services restore-test' "${T_ROOT}/docs/operating.md")"
t_expect_test "docs/operating.md documents bin/services schedule install" -n "$(grep -F 'bin/services schedule install' "${T_ROOT}/docs/operating.md")"
t_expect_test "docs/operating.md records the step-3 run's 35 m 43 s, before the sparse copy (#69)" -n "$(grep -F '35 m 43 s' "${T_ROOT}/docs/operating.md")"
t_expect_test "docs/operating.md records the live backup after #69 at 18 s with 16 s of downtime" -n "$(grep -F '18 s in total, with 16 s of downtime' "${T_ROOT}/docs/operating.md")"
t_expect_eq "$(grep -cE 'VM for about 280|about 280 seconds at 256 GiB' "${T_ROOT}/docs/operating.md" "${T_ROOT}/README.md" | awk -F: '{ n += $2 } END { print n + 0 }')" "0" "neither docs/operating.md nor the README still claims the 280-second downtime"
t_expect_test "docs/operating.md says the schedule is a per-user launchd agent" -n "$(grep -F 'per-user launchd agent' "${T_ROOT}/docs/operating.md")"
t_expect_test "docs/operating.md says schedule install refuses to run as root" -n "$(grep -F 'refuses to run as root' "${T_ROOT}/docs/operating.md")"
t_expect_test "the README says schedule install refuses to run as root" -n "$(grep -F 'refuses to run as root' "${T_ROOT}/README.md")"

t_summary

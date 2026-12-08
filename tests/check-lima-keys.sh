#!/usr/bin/env bash
# tests/check-lima-keys.sh - every limactl JSON key the code reads is one that Lima 2.3.1
# reports (vergil-services#26: a read of instanceDir, which Lima 2.3.1 does not report, broke
# forward_check on the Mac). The allowlists are Lima 2.3.1's keys, as observed live:
#   INSTANCE_KEYS  the top-level keys of `limactl list --json` records
#   DISK_KEYS      the top-level keys of `limactl disk list --json` records
# Nested reads below a top-level key are not checked; their shapes are stated here:
#   config.additionalDisks[].name  the data disk attached to the services VM
#                                  (lib/disk.sh, lib/restore_test.sh)
#   config.portForwards[]          each rule's hostPort, guestPort and ignore
#                                  (lib/restore_test.sh, _rt_forwards_check)
# The scanner fails on a json_select "<name>" <path> read, or a record.get("<key>") or
# record["<key>"] read, of a top-level key outside the allowlists in lib/ and bin/. It also
# fails on the old instance-directory key in lib/, bin/, tests/, docs/ (not docs/decisions/)
# and README.md. This file is not scanned. A fixture that must keep the old key carries the
# marker "lima-keys: old-shape fixture" on its line. Then the check runs the records that the
# stub helpers in tests/lib/macos-stubs.sh produce through the same allowlists, and proves
# the scanner fails on synthetic reads of the old key and of an unknown key.
set -uo pipefail
# shellcheck source=/dev/null
source "$(dirname "$0")/lib/macos-stubs.sh"

INSTANCE_KEYS="HostArch HostOS IdentityFile LimaHome additionalDisks arch config cpus dir disk driverPID hostAgentPID hostname limaVersion memory name network protected sshAddress sshConfigFile sshLocalPort status vmType"
DISK_KEYS="name size dir"

t_init
t_stub_uv
# shellcheck source=/dev/null
source "${T_ROOT}/lib/config.sh"
LK_PY="$(services_python)" || { echo "FAIL cannot find the managed Python"; exit 1; }
export LK_PY INSTANCE_KEYS DISK_KEYS

# scan_lima_keys <root>: print each problem as file:line, and exit 1 when there is one.
scan_lima_keys() {
  "${LK_PY}" -I - "$1" "${INSTANCE_KEYS}" "${DISK_KEYS}" <<'PY'
import os
import re
import sys

root = sys.argv[1]
allowed = set(sys.argv[2].split()) | set(sys.argv[3].split())
OLD_KEY = "instanceDir"
MARKER = "lima-keys: old-shape fixture"
NOT_SCANNED = ("tests/check-lima-keys.sh",)
SKIPPED_DIRS = ("docs/decisions/",)
JSON_SELECT = re.compile(r'json_select\s+"[^"]*"\s+([A-Za-z_][A-Za-z0-9_.]*)(?![A-Za-z0-9_.])')
RECORD_READ = re.compile(r'\brecord(?:\.get\(\s*"([^"]*)"|\[\s*"([^"]*)"\s*\])')
problems = []


def files_under(rel):
    path = os.path.join(root, rel)
    if os.path.isfile(path):
        return [rel]
    if not os.path.isdir(path):
        problems.append(rel + ": the scanned path does not exist")
        return []
    found = []
    for dirpath, dirnames, filenames in os.walk(path):
        dirnames.sort()
        for name in sorted(filenames):
            found.append(os.path.relpath(os.path.join(dirpath, name), root))
    return found


def top_level(path):
    return path.split(".", 1)[0]


reads = files_under("lib") + files_under("bin")
mentions = []
for rel in ("lib", "bin", "tests", "docs"):
    mentions += files_under(rel)
mentions += files_under("README.md")

for rel in sorted(set(mentions)):
    if rel in NOT_SCANNED or rel.startswith(SKIPPED_DIRS):
        continue
    with open(os.path.join(root, rel), encoding="utf-8", errors="replace") as handle:
        lines = handle.read().splitlines()
    for number, line in enumerate(lines, 1):
        where = rel + ":" + str(number)
        if OLD_KEY in line and MARKER not in line:
            problems.append(where + ": mentions the instance-directory key " + OLD_KEY + ", which Lima 2.3.1 does not report")
        if rel not in reads:
            continue
        stripped = line.strip()
        if "json_select" in line and not stripped.startswith("#") and "json_select()" not in line:
            match = JSON_SELECT.search(line)
            if match is None:
                problems.append(where + ": json_select call with a path the scanner cannot read: " + stripped)
            elif top_level(match.group(1)) not in allowed:
                problems.append(where + ": reads the limactl key " + top_level(match.group(1)) + ", which Lima 2.3.1 does not report")
        for match in RECORD_READ.finditer(line):
            key = match.group(1) if match.group(1) is not None else match.group(2)
            if key not in allowed:
                problems.append(where + ": reads the limactl key " + key + ", which Lima 2.3.1 does not report")

for problem in problems:
    print(problem)
print(str(len(problems)) + " problem(s)")
sys.exit(1 if problems else 0)
PY
}

# check_records <allowed keys> <required keys> <file>: each line of the file is one limactl
# record. Each top-level key must be allowed and each required key present.
check_records() {
  "${LK_PY}" -I - "$1" "$2" "$3" <<'PY'
import json
import sys

allowed = set(sys.argv[1].split())
required = set(sys.argv[2].split())
problems = []
count = 0
with open(sys.argv[3], encoding="utf-8") as handle:
    lines = handle.read().splitlines()
for number, line in enumerate(lines, 1):
    if not line.strip():
        continue
    count += 1
    try:
        record = json.loads(line)
    except json.JSONDecodeError as exc:
        problems.append("record " + str(number) + ": not one line of JSON: " + str(exc))
        continue
    if not isinstance(record, dict):
        problems.append("record " + str(number) + ": not a JSON object")
        continue
    for key in sorted(set(record) - allowed):
        problems.append("record " + str(number) + ": top-level key " + key + " is not one Lima 2.3.1 reports")
    for key in sorted(required - set(record)):
        problems.append("record " + str(number) + ": missing the key " + key)
if count == 0:
    problems.append(sys.argv[3] + ": no records")
for problem in problems:
    print(problem)
print(str(count) + " record(s) checked")
sys.exit(1 if problems else 0)
PY
}

# lk_run <function> <arguments>...: run the function of this check in a clean bash, as t_run
# does, so its output and status are T_OUT and T_RC for the t_expect helpers.
lk_run() {
  local fn="$1" arg args=""
  shift
  for arg in "$@"; do args+=" $(printf '%q' "${arg}")"; done
  t_run "$(declare -f "${fn}"); ${fn}${args}"
}

# --- the repository as it stands ---
lk_run scan_lima_keys "${T_ROOT}"
t_expect_rc 0 "every limactl key read in lib/ and bin/ is one Lima 2.3.1 reports, and the old key is nowhere"

# --- the scanner on synthetic trees: each bad read fails and names its line ---
make_tree() {
  local root="${T_TMP}/$1"
  mkdir -p "${root}/lib" "${root}/bin" "${root}/tests" "${root}/docs"
  : >"${root}/README.md"
  printf '%s\n' "${root}"
}

root="$(make_tree old-key)"
cat >"${root}/lib/bad.sh" <<'SH'
x="$(printf "%s" "${out}" | json_select "${SERVICES_VM}" instanceDir)"
SH
lk_run scan_lima_keys "${root}"
t_expect_rc 1 "the scanner fails on a read of the old instance-directory key"
t_expect_out "lib/bad.sh:1" "...and names the file and line"

root="$(make_tree unknown-json-key)"
cat >"${root}/bin/bad" <<'SH'
x="$(printf "%s" "${out}" | json_select "${SERVICES_VM}" bogusKey)"
SH
lk_run scan_lima_keys "${root}"
t_expect_rc 1 "the scanner fails on a json_select read of a key Lima 2.3.1 does not report"
t_expect_out "bin/bad:1" "...and names the file and line"

root="$(make_tree unknown-record-key)"
cat >"${root}/lib/py.sh" <<'SH'
print(record.get("bogusKey"))
SH
lk_run scan_lima_keys "${root}"
t_expect_rc 1 "the scanner fails on a record.get read of a key Lima 2.3.1 does not report"
t_expect_out "lib/py.sh:1" "...and names the file and line"

root="$(make_tree unreadable-path)"
cat >"${root}/lib/var.sh" <<'SH'
json_select "${SERVICES_VM}" "$path"
SH
lk_run scan_lima_keys "${root}"
t_expect_rc 1 "the scanner fails on a json_select call whose path it cannot read"
t_expect_out "lib/var.sh:1" "...and names the file and line"

root="$(make_tree allowed-keys)"
cat >"${root}/lib/ok.sh" <<'SH'
json_select "${SERVICES_VM}" config.additionalDisks.name
json_select "${name}" dir || rc=$?
print(record.get("name"), record["hostAgentPID"])
SH
lk_run scan_lima_keys "${root}"
t_expect_rc 0 "the scanner passes reads of allowed keys and the nested config shape"

# --- the records the stub helpers produce ---
t_instance_record services Running services-data '[{"guestIP":"127.0.0.1","guestPort":3300,"hostIP":"127.0.0.1","hostPort":3300},{"guestIP":"0.0.0.0","proto":"any","ignore":true}]' >"${T_TMP}/instances.jsonl"
t_instance_record services Stopped "" >>"${T_TMP}/instances.jsonl"
t_instance_record services Stopped services-data "[]" >>"${T_TMP}/instances.jsonl"
t_disk services-data
t_disk services-data-r1
lk_run check_records "${INSTANCE_KEYS}" "name status dir hostAgentPID config" "${T_TMP}/instances.jsonl"
t_expect_rc 0 "every top-level key of the stub instance records is one Lima 2.3.1 reports"
lk_run check_records "${DISK_KEYS}" "name size dir" "${T_STATE}/disks.json"
t_expect_rc 0 "every key of the stub disk records is one Lima 2.3.1 reports"

printf '%s\n' '{"name":"services","status":"Running","instanceDir":"/x","hostAgentPID":1,"config":{}}' >"${T_TMP}/old.jsonl"
lk_run check_records "${INSTANCE_KEYS}" "name status dir hostAgentPID config" "${T_TMP}/old.jsonl"
t_expect_rc 1 "the record check fails on a stub record with the old instance-directory key"
t_expect_out "instanceDir" "...and names the key"

t_summary

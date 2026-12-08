#!/usr/bin/env bash
# tests/check-validator-list.sh - the checks listed in scripts/bin/validate-custom and
# the tests/check-*.sh files are the same set (plan task 2).
set -uo pipefail
# shellcheck source=/dev/null
source "$(dirname "$0")/lib/macos-stubs.sh"

V="${T_ROOT}/scripts/bin/validate-custom"
if [ ! -f "${V}" ]; then
  echo "FAIL scripts/bin/validate-custom does not exist"
  exit 1
fi

listed="$(awk '/^# --- BEGIN checks ---$/{on=1; next} /^# --- END checks ---$/{on=0} on' "${V}" \
  | sed -n 's/^  \(check-[a-z0-9-]*\)$/\1/p' | sort)"
present="$(cd "${T_ROOT}/tests" && for f in check-*.sh; do echo "${f%.sh}"; done | sort)"

if [ "${listed}" = "${present}" ]; then
  echo "ok   the listed checks and the tests/check-*.sh files are the same set"
  exit 0
fi
echo "FAIL the listed checks and the tests/check-*.sh files differ"
echo "listed but not present:"
comm -23 <(echo "${listed}") <(echo "${present}") | sed 's/^/  /'
echo "present but not listed:"
comm -13 <(echo "${listed}") <(echo "${present}") | sed 's/^/  /'
exit 1

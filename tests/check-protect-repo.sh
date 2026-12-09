#!/usr/bin/env bash
# tests/check-protect-repo.sh - protect-repo: branch protection of develop and main, the tag
# protection of every tag, and the read-back (plan task 4, Review focus 23; the record's
# FORGE_CAPABILITIES bodies). The forge is the fake of tests/lib/forge-fake.sh.
# shellcheck disable=SC2016 # patterns match literal text
set -uo pipefail
# shellcheck source=/dev/null
source "$(dirname "$0")/lib/macos-stubs.sh"
# shellcheck source=/dev/null
source "$(dirname "$0")/lib/forge-fake.sh"

t_init
t_setup_services
forge_fake_install

S="${T_STATE}/forge"
LIBS="${T_LIBS}; source '${T_ROOT}/bin/services'; source '${T_ROOT}/tests/lib/forge-fake.sh'"
CTX="spike / check (pull_request)"

# protect <args>: run cmd_protect_repo with the arguments, on a fresh forge. The forge holds its
# forge-admin, as a setup run leaves it, so the throwaway administrator is never the last one.
protect() {
  forge_fake_admin forge-admin
  t_run "${LIBS}; cmd_protect_repo $1"
}
logged() { grep -F -- "$1" "${T_LOG}" || true; }

# --- usage: exit 2 and no forge call ---
forge_fake_reset
protect "playground"
t_expect_rc 2 "no --require-check is a usage error"
t_expect_test "no --require-check makes no forge call" -z "$(grep -E "^(curl|forgejo) " "${T_LOG}" || true)"
forge_fake_reset
protect "playground --require-check"
t_expect_rc 2 "--require-check with no value is a usage error"
forge_fake_reset
protect "playground --require-check '' "
t_expect_rc 2 "an empty check context is a usage error"
forge_fake_reset
protect "playground --bogus x --require-check '${CTX}'"
t_expect_rc 2 "an unknown flag is a usage error"
forge_fake_reset
protect "--require-check '${CTX}'"
t_expect_rc 2 "a missing repository is a usage error"
t_expect_test "the usage errors make no forge call" -z "$(grep -E "^(curl|forgejo) " "${T_LOG}" || true)"

# --- a fresh run: the record's bodies ---
forge_fake_reset
protect "playground --require-check '${CTX}'"
t_expect_rc 0 "protect-repo succeeds on a fresh repository"
main_body="$(logged 'POST /repos/home/playground/branch_protections' | grep 'main' || true)"
dev_body="$(logged 'POST /repos/home/playground/branch_protections' | grep 'develop' || true)"
t_expect_test "the main rule is created" -n "${main_body}"
t_expect_test "the develop rule is created" -n "${dev_body}"
t_expect_test "main names the release team" -n "$(grep -F '"push_whitelist_teams":["release"]' <<<"${main_body}" || true)"
t_expect_test "main's merge is the release team's" -n "$(grep -F '"merge_whitelist_teams":["release"]' <<<"${main_body}" || true)"
t_expect_test "main names no user" -n "$(grep -F '"push_whitelist_usernames":[]' <<<"${main_body}" || true)"
t_expect_test "main names no merge user" -n "$(grep -F '"merge_whitelist_usernames":[]' <<<"${main_body}" || true)"
t_expect_test "main is pushable through the whitelist" -n "$(grep -F '"enable_push":true,"enable_push_whitelist":true' <<<"${main_body}" || true)"
t_expect_test "the protection applies to admins on main" -n "$(grep -F '"apply_to_admins":true' <<<"${main_body}" || true)"
t_expect_test "main carries the status-check fields" -n "$(grep -F '"enable_status_check":true,"status_check_contexts":["spike / check (pull_request)"]' <<<"${main_body}" || true)"
t_expect_test "develop takes no direct push" -n "$(grep -F '"enable_push":false' <<<"${dev_body}" || true)"
t_expect_test "develop names no team" -z "$(grep -F 'release' <<<"${dev_body}" || true)"
t_expect_test "develop names no user" -z "$(grep -F 'pmoore' <<<"${dev_body}" || true)"
t_expect_test "develop applies to admins" -n "$(grep -F '"apply_to_admins":true' <<<"${dev_body}" || true)"
t_expect_test "develop carries the same contexts" -n "$(grep -F '"status_check_contexts":["spike / check (pull_request)"]' <<<"${dev_body}" || true)"
t_expect_eq "$(grep -o '"required_approvals":0' <<<"${main_body}${dev_body}" | wc -l | tr -d ' ')" "2" "required approvals are 0 on both branches"
t_expect_test "the tag protection covers every tag and names the release team" -n "$(logged 'POST /repos/home/playground/tag_protections' | grep -F '"name_pattern":"*"' | grep -F '"whitelist_teams":["release"]' || true)"
t_expect_test "the tag protection names no user" -n "$(logged 'POST /repos/home/playground/tag_protections' | grep -F '"whitelist_usernames":[]' || true)"
t_expect_log "curl POST /repos/home/playground/tag_protections as=vrg-setup-" "the tag protection is set through the throwaway administrator"
t_expect_eq "$(forge_fake_throwaways)" "0" "the throwaway is deleted after the run"
t_expect_log "admin user delete --username vrg-setup-" "the session ends with forgejo admin user delete"
t_expect_eq "$(grep -c 'as=forge-admin' "${T_LOG}" || true)" "0" "no call uses the admin account's token"

# --- a second run updates the rules in place ---
: >"${T_LOG}"
protect "playground --require-check '${CTX}'"
t_expect_rc 0 "a second run succeeds"
t_expect_eq "$(grep -c 'POST /repos/home/playground/branch_protections' "${T_LOG}" || true)" "0" "a second run creates no branch rule"
t_expect_eq "$(grep -c 'PATCH /repos/home/playground/branch_protections/' "${T_LOG}" || true)" "2" "a second run updates each branch rule"
t_expect_eq "$(grep -c 'POST /repos/home/playground/tag_protections' "${T_LOG}" || true)" "0" "a second run creates no tag rule"
t_expect_eq "$(grep -c 'PATCH /repos/home/playground/tag_protections/' "${T_LOG}" || true)" "1" "a second run updates the tag rule"

# --- several contexts: exactly the values given, and each one ---
forge_fake_reset
protect "playground --require-check 'first' --require-check 'second check'"
t_expect_rc 0 "two check contexts are accepted"
t_expect_test "the contexts are exactly the two values, in order" -n "$(logged 'POST /repos/home/playground/branch_protections' | grep -F '"status_check_contexts":["first","second check"]' || true)"

# --- a read-back that differs exits 1, naming the field ---
forge_fake_reset
echo 's/"enable_push":false/"enable_push":true/' >"${S}/tamper"
protect "playground --require-check '${CTX}'"
t_expect_rc 1 "a branch read-back that differs exits 1"
t_expect_out "develop" "the failure names the branch"
t_expect_out "enable_push" "the failure names the field"
rm -f "${S}/tamper"

forge_fake_reset
echo 's/"whitelist_teams":\["release"\]/"whitelist_teams":[]/' >"${S}/tamper"
protect "playground --require-check '${CTX}'"
t_expect_rc 1 "a tag read-back that differs exits 1"
t_expect_out "whitelist_teams" "the failure names the tag field"
t_expect_eq "$(forge_fake_throwaways)" "0" "the throwaway is deleted after a failed read-back"
rm -f "${S}/tamper"

t_summary

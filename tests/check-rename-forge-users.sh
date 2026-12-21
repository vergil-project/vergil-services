#!/usr/bin/env bash
# tests/check-rename-forge-users.sh - rename-forge-users (issue vergil-project/vergil-services#125, and the
# redirect handling of #127): the in-place rename of the two fleet accounts on Forgejo v17's admin rename
# route, the redirect a rename leaves on the old name (GET answers 307), the states a run reads (fresh,
# half-done, already renamed), the refusals that change nothing, the read-back, the agent's token file's
# move, and setup-accounts reading the renamed forge back. The forge is the fake of tests/lib/forge-fake.sh,
# whose rename route moves an account's state, keeps its id and leaves the redirect. Nothing is sent to a forge.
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
TOKDIR="${HOME}/.config/vergil/forge"
CFG="${HOME}/.config/vergil-services/config.env"
TOK_OLD="0123456789abcdef0123456789abcdef01234567"
TOK_NEW="fedcba9876543210fedcba9876543210fedcba98"
LIBS="${T_LIBS}; source '${T_ROOT}/bin/services'; source '${T_ROOT}/tests/lib/forge-fake.sh'"

# run_rename <arguments>: cmd_rename_forge_users with the arguments, on the current forge.
run_rename() { t_run "${LIBS}; cmd_rename_forge_users $1"; }
# dispatch <arguments>: bin/services's main, as the dispatcher runs the command (the lock, then the cleanup).
# The fake is sourced last, as check-setup-accounts does, so it replaces the real forgejo_exec.
dispatch() { t_run "${T_LIBS}; source '${T_ROOT}/bin/services'; source '${T_ROOT}/tests/lib/forge-fake.sh'; main $1"; }
count() { grep -c -- "$1" "${T_LOG}" || true; }
id_of() { sed -n 's/^id=//p' "${S}/users/$1"; }
# api_read <name>: GET /users/<name> through forge_api, as the command reads it, on the agent's token (TOK_OLD,
# which follows the agent account). Prints the status and the redirect URL, so a check reads the 307 itself.
api_read() { t_run "${LIBS}; FORGE_SESSION_TOKEN=${TOK_OLD}; forge_api --ok 200,307,404 GET /users/$1 >/dev/null; echo \"status=\${FORGE_API_STATUS} redirect=\${FORGE_API_REDIRECT}\""; }

# legacy_forge: the forge as the legacy names left it, with forge-admin (the one administrator the
# throwaway's deletion needs), pmoore (id 101) and agent-user (id 102), the agent's token on the forge,
# its limits, and the human and the agent in their teams.
legacy_forge() {
  forge_fake_reset
  forge_fake_admin forge-admin
  printf 'admin=0\nid=101\n' >"${S}/users/pmoore"
  printf 'admin=0\nid=102\n' >"${S}/users/agent-user"
  mkdir -p "${S}/tokens" "${S}/teams" "${S}/members" "${S}/limits" "${S}/org-create"
  printf 'agent-user|vergil-services-agent|201\n' >"${S}/tokens/${TOK_OLD}"
  echo 9 >"${S}/teams/home__release"
  echo 10 >"${S}/teams/home__agents"
  echo pmoore >"${S}/members/9"
  echo agent-user >"${S}/members/10"
  echo 0 >"${S}/limits/agent-user"
  echo false >"${S}/org-create/agent-user"
}
# token_file <name> <token>: write an account's token file as setup-accounts does (mode 0600, directory 0700).
token_file() {
  mkdir -p "${TOKDIR}"
  chmod 0700 "${TOKDIR}"
  (umask 077 && printf '%s' "$2" >"${TOKDIR}/$1.token")
}

# --- the dispatcher and the usage: an argument is a usage error with no forge call ---
t_run "source '${T_ROOT}/bin/services'; is_locked_command rename-forge-users"
t_expect_rc 0 "rename-forge-users is a locked command"
t_run "source '${T_ROOT}/bin/services'; usage"
t_expect_out "rename-forge-users" "the usage line names rename-forge-users"
legacy_forge
dispatch "rename-forge-users extra"
t_expect_rc 2 "an argument to rename-forge-users is a usage error"
t_expect_out "rename-forge-users takes no arguments" "the usage error says it takes no arguments"
t_expect_eq "$(grep -cE '^(curl|forgejo) ' "${T_LOG}" || true)" "0" "the usage error makes no forge call"
t_expect_eq "$(sed -n 's/^id=//p' "${S}/users/pmoore")" "101" "the usage error renames nothing"

# --- both accounts renamed in place, the ids kept ---
legacy_forge
token_file agent-user "${TOK_OLD}"
run_rename ""
t_expect_rc 0 "a legacy forge is renamed"
t_expect_out "renamed pmoore to wphillipmoore (id 101); read back" "the human rename is reported with its id, read back"
t_expect_out "renamed agent-user to wphillipmoore-vergil-user (id 102); read back" "the agent rename is reported with its id, read back"
t_expect_test "the human account is under its configured name" -e "${S}/users/wphillipmoore"
t_expect_test "the legacy human login no longer exists" ! -e "${S}/users/pmoore"
t_expect_test "the agent account is under its configured name" -e "${S}/users/wphillipmoore-vergil-user"
t_expect_test "the legacy agent login no longer exists" ! -e "${S}/users/agent-user"
t_expect_eq "$(id_of wphillipmoore)" "101" "the human account keeps its id"
t_expect_eq "$(id_of wphillipmoore-vergil-user)" "102" "the agent account keeps its id"
t_expect_log "curl POST /admin/users/pmoore/rename as=vrg-setup-" "the human rename is a POST through the throwaway administrator"
t_expect_log "curl POST /admin/users/agent-user/rename as=vrg-setup-" "the agent rename is a POST through the throwaway administrator"
t_expect_log 'body={"new_username":"wphillipmoore"}' "the human rename names the configured name in its body"
t_expect_log 'body={"new_username":"wphillipmoore-vergil-user"}' "the agent rename names the configured name in its body"
t_expect_eq "$(forge_fake_throwaways)" "0" "the throwaway administrator is deleted after the rename"

# --- the old names are redirects after the rename, as Forgejo keeps them: GET answers 307 to the new name ---
t_expect_eq "$(cat "${S}/redirects/pmoore")" "wphillipmoore" "the rename records the human's old name as a redirect to the new name"
t_expect_eq "$(cat "${S}/redirects/agent-user")" "wphillipmoore-vergil-user" "the rename records the agent's old name as a redirect to the new name"
t_expect_test "the old human name is no longer an account" ! -e "${S}/users/pmoore"

# --- tokens and memberships follow the account (the fake's state) ---
t_expect_eq "$(forge_fake_tokens wphillipmoore-vergil-user)" "1" "the agent's token follows the renamed agent account"
t_expect_eq "$(forge_fake_tokens agent-user)" "0" "no token is left under the legacy agent login"
t_expect_eq "$(cat "${S}/members/9")" "wphillipmoore" "the release team's member is the renamed human account"
t_expect_eq "$(cat "${S}/members/10")" "wphillipmoore-vergil-user" "the agents team's member is the renamed agent account"
t_expect_eq "$(cat "${S}/limits/wphillipmoore-vergil-user")" "0" "the agent's limit moves with the account"
t_expect_eq "$(cat "${S}/org-create/wphillipmoore-vergil-user")" "false" "the agent's organization right moves with the account"

# --- the agent's token file moves with the account, keeping its text and mode ---
t_expect_test "the agent token file is at its new name" -f "${TOKDIR}/wphillipmoore-vergil-user.token"
t_expect_test "the legacy token file is gone" ! -e "${TOKDIR}/agent-user.token"
t_expect_eq "$(cat "${TOKDIR}/wphillipmoore-vergil-user.token")" "${TOK_OLD}" "the token file keeps its token"
t_expect_test "the token file keeps mode 0600" -n "$(find "${TOKDIR}/wphillipmoore-vergil-user.token" -perm 600)"
t_expect_out "moved the agent token file ${TOKDIR}/agent-user.token to ${TOKDIR}/wphillipmoore-vergil-user.token" "the token move is reported"
# The old names read as redirects to the new names: the reads come after the output checks above, which they replace.
api_read pmoore
t_expect_out "status=307 redirect=http://forge.home.arpa:3000/api/v1/users/wphillipmoore" "the legacy human name reads 307 to the configured name"
api_read agent-user
t_expect_out "status=307 redirect=http://forge.home.arpa:3000/api/v1/users/wphillipmoore-vergil-user" "the legacy agent name reads 307 to the configured name"
api_read wphillipmoore
t_expect_out "status=200 redirect=" "the configured human name reads 200, with no redirect"

# --- a second run changes nothing and makes no POST ---
: >"${T_LOG}"
run_rename ""
t_expect_rc 0 "a second run is a success"
t_expect_eq "$(count 'POST /admin/users/')" "0" "the second run makes no rename POST"
t_expect_out "pmoore is already renamed to wphillipmoore; nothing changed (id 101)" "the second run reports the human pair as already renamed"
t_expect_out "agent-user is already renamed to wphillipmoore-vergil-user; nothing changed (id 102)" "the second run reports the agent pair as already renamed"
t_expect_out "nothing changed: both accounts and the agent token file are already in place" "the second run says nothing changed"
t_expect_eq "$(forge_fake_tokens wphillipmoore-vergil-user)" "1" "the second run leaves the token on the forge"

# --- a taken target is refused with nothing renamed, and the throwaway is still deleted ---
legacy_forge
token_file agent-user "${TOK_OLD}"
printf 'admin=0\nid=103\n' >"${S}/users/wphillipmoore"
: >"${T_LOG}"
dispatch "rename-forge-users"
t_expect_rc 1 "a taken target name is refused"
t_expect_out "cannot rename pmoore to wphillipmoore: the target name wphillipmoore is taken" "the refusal names both names and that the target is taken"
t_expect_test "the legacy human login is untouched" -e "${S}/users/pmoore"
t_expect_test "the legacy agent login is untouched" -e "${S}/users/agent-user"
t_expect_eq "$(count 'POST /admin/users/')" "0" "a refused rename makes no POST"
t_expect_test "the agent token file is untouched" -e "${TOKDIR}/agent-user.token"
t_expect_eq "$(forge_fake_throwaways)" "0" "the refusal leaves no throwaway administrator"
t_expect_log "admin user delete --username vrg-setup-" "the refusal deletes its throwaway administrator"

# --- when only the second pair is taken, the first is refused too: nothing changes ---
legacy_forge
printf 'admin=0\nid=104\n' >"${S}/users/wphillipmoore-vergil-user"
: >"${T_LOG}"
run_rename ""
t_expect_rc 1 "a taken agent target is refused"
t_expect_out "cannot rename agent-user to wphillipmoore-vergil-user: the target name wphillipmoore-vergil-user is taken" "the refusal names the agent pair"
t_expect_test "the human pair is not renamed when the agent pair is refused" -e "${S}/users/pmoore"
t_expect_eq "$(count 'POST /admin/users/')" "0" "no rename is posted when a pair is refused"

# --- neither account exists: an error naming both, for each pair ---
forge_fake_reset
forge_fake_admin forge-admin
: >"${T_LOG}"
run_rename ""
t_expect_rc 1 "a forge with neither legacy nor configured accounts is refused"
t_expect_out "neither pmoore nor wphillipmoore exists on the forge" "the error names the human pair"
t_expect_out "neither agent-user nor wphillipmoore-vergil-user exists on the forge" "the error names the agent pair"
t_expect_eq "$(count 'POST /admin/users/')" "0" "no rename is posted without both accounts"

# --- a rename that moves nothing fails its read-back, and the token file does not move ---
legacy_forge
token_file agent-user "${TOK_OLD}"
: >"${S}/rename-ignored"
run_rename ""
t_expect_rc 1 "a rename whose read-back finds nothing fails"
t_expect_out "after the rename, wphillipmoore does not read back" "the failure names the account that does not read back"
t_expect_test "the legacy human account is still there" -e "${S}/users/pmoore"
t_expect_test "the token file is not moved when the rename fails" -e "${TOKDIR}/agent-user.token"
rm -f "${S}/rename-ignored"

# --- a rename whose old name is still an account fails its read-back, and the token file does not move ---
legacy_forge
token_file agent-user "${TOK_OLD}"
: >"${S}/rename-keeps-old"
run_rename ""
t_expect_rc 1 "a rename that leaves the legacy name an account fails"
t_expect_out "after the rename, pmoore still reads back (id 101); the rename did not move the account" "the failure names the legacy name that still reads as an account"
t_expect_test "the token file is not moved when the legacy name still reads back" -e "${TOKDIR}/agent-user.token"
rm -f "${S}/rename-keeps-old"

# --- a rename whose old name redirects elsewhere fails its read-back ---
legacy_forge
token_file agent-user "${TOK_OLD}"
echo elsewhere >"${S}/rename-redirect-to"
run_rename ""
t_expect_rc 1 "a rename whose old name redirects elsewhere fails"
t_expect_out "after the rename, pmoore redirects to elsewhere, not to wphillipmoore" "the failure names the redirect that leads to another name"
t_expect_test "the token file is not moved when the redirect is elsewhere" -e "${TOKDIR}/agent-user.token"
rm -f "${S}/rename-redirect-to"

# --- the token file: a rerun after the renames completes the move ---
forge_fake_reset
forge_fake_admin forge-admin
printf 'admin=0\nid=101\n' >"${S}/users/wphillipmoore"
printf 'admin=0\nid=102\n' >"${S}/users/wphillipmoore-vergil-user"
mkdir -p "${S}/tokens"
printf 'wphillipmoore-vergil-user|vergil-services-agent|201\n' >"${S}/tokens/${TOK_OLD}"
token_file agent-user "${TOK_OLD}"
run_rename ""
t_expect_rc 0 "a rerun after the renames moves the token file"
t_expect_out "moved the agent token file" "the rerun reports the token move"
t_expect_test "the rerun moves the token file to its new name" -f "${TOKDIR}/wphillipmoore-vergil-user.token"
t_expect_test "the rerun leaves no legacy token file" ! -e "${TOKDIR}/agent-user.token"
t_expect_out "the legacy name is gone, so its id was not compared" "a rerun reports that the legacy name is gone, with no redirect to compare"

# --- the token file: both files present is refused, nothing moved ---
legacy_forge
token_file agent-user "${TOK_OLD}"
token_file wphillipmoore-vergil-user "${TOK_NEW}"
: >"${T_LOG}"
run_rename ""
t_expect_rc 1 "both token files are refused"
t_expect_out "both token files exist, ${TOKDIR}/agent-user.token and ${TOKDIR}/wphillipmoore-vergil-user.token" "the refusal names both token files"
t_expect_eq "$(count 'POST /admin/users/')" "0" "the token refusal renames no account"
t_expect_test "the legacy token file is untouched" -e "${TOKDIR}/agent-user.token"
t_expect_test "the new token file is untouched" -e "${TOKDIR}/wphillipmoore-vergil-user.token"

# --- the token file: neither present says so and moves nothing ---
legacy_forge
run_rename ""
t_expect_rc 0 "no token file is not a failure"
t_expect_out "no agent token file at ${TOKDIR}/agent-user.token or ${TOKDIR}/wphillipmoore-vergil-user.token; nothing moved" "the absent token file is said"

# --- the half-done state: the human renamed, the agent not (what the first live run left) ---
forge_fake_reset
forge_fake_admin forge-admin
printf 'admin=0\nid=101\n' >"${S}/users/wphillipmoore"
printf 'admin=0\nid=102\n' >"${S}/users/agent-user"
mkdir -p "${S}/redirects" "${S}/tokens" "${S}/teams" "${S}/members" "${S}/limits" "${S}/org-create"
mkdir -p "${S}/redirects"; echo wphillipmoore >"${S}/redirects/pmoore"
printf 'agent-user|vergil-services-agent|201\n' >"${S}/tokens/${TOK_OLD}"
echo 9 >"${S}/teams/home__release"
echo 10 >"${S}/teams/home__agents"
echo wphillipmoore >"${S}/members/9"
echo agent-user >"${S}/members/10"
echo 0 >"${S}/limits/agent-user"
echo false >"${S}/org-create/agent-user"
token_file agent-user "${TOK_OLD}"
: >"${T_LOG}"
run_rename ""
t_expect_rc 0 "the half-done forge is completed by a rerun"
t_expect_out "pmoore is already renamed to wphillipmoore; nothing changed (id 101); the legacy name redirects to wphillipmoore" "the human is reported as already renamed, with its redirect"
t_expect_out "renamed agent-user to wphillipmoore-vergil-user (id 102); read back" "the agent is renamed"
t_expect_out "moved the agent token file ${TOKDIR}/agent-user.token to ${TOKDIR}/wphillipmoore-vergil-user.token" "the agent's token file is moved"
t_expect_eq "$(count 'POST /admin/users/')" "1" "the half-done rerun makes exactly one rename POST"
t_expect_log "curl POST /admin/users/agent-user/rename as=vrg-setup-" "the one POST is the agent's rename"
t_expect_eq "$(id_of wphillipmoore-vergil-user)" "102" "the agent keeps its id in the half-done rerun"
t_expect_test "the agent token file is at its new name after the rerun" -f "${TOKDIR}/wphillipmoore-vergil-user.token"
t_expect_test "the legacy token file is gone after the rerun" ! -e "${TOKDIR}/agent-user.token"
api_read pmoore
t_expect_out "status=307 redirect=http://forge.home.arpa:3000/api/v1/users/wphillipmoore" "the human's legacy name still reads 307 after the rerun"
: >"${T_LOG}"
run_rename ""
t_expect_rc 0 "a second run after the completed half-done rerun is a success"
t_expect_eq "$(count 'POST /admin/users/')" "0" "the second run after the completion makes no POST"
t_expect_out "agent-user is already renamed to wphillipmoore-vergil-user; nothing changed (id 102); the legacy name redirects to wphillipmoore-vergil-user" "the second run reports the agent as already renamed, with its redirect"
t_expect_out "nothing changed: both accounts and the agent token file are already in place" "the second run after the completion says nothing changed"

# --- a full re-run on a fully renamed forge, with both redirects in place, changes nothing ---
forge_fake_reset
forge_fake_admin forge-admin
printf 'admin=0\nid=101\n' >"${S}/users/wphillipmoore"
printf 'admin=0\nid=102\n' >"${S}/users/wphillipmoore-vergil-user"
mkdir -p "${S}/redirects" "${S}/tokens"
mkdir -p "${S}/redirects"; echo wphillipmoore >"${S}/redirects/pmoore"
mkdir -p "${S}/redirects"; echo wphillipmoore-vergil-user >"${S}/redirects/agent-user"
printf 'wphillipmoore-vergil-user|vergil-services-agent|201\n' >"${S}/tokens/${TOK_OLD}"
token_file wphillipmoore-vergil-user "${TOK_OLD}"
: >"${T_LOG}"
run_rename ""
t_expect_rc 0 "a full re-run on the renamed forge is a success"
t_expect_eq "$(count 'POST /admin/users/')" "0" "the full re-run makes no rename POST"
t_expect_out "pmoore is already renamed to wphillipmoore; nothing changed (id 101); the legacy name redirects to wphillipmoore" "the full re-run reports the human as already renamed"
t_expect_out "agent-user is already renamed to wphillipmoore-vergil-user; nothing changed (id 102); the legacy name redirects to wphillipmoore-vergil-user" "the full re-run reports the agent as already renamed"
t_expect_out "nothing changed: both accounts and the agent token file are already in place" "the full re-run says nothing changed"
t_expect_test "the full re-run leaves the token file in place" -f "${TOKDIR}/wphillipmoore-vergil-user.token"
t_expect_eq "$(forge_fake_tokens wphillipmoore-vergil-user)" "1" "the full re-run leaves the agent's token on the forge"

# --- refusals: each names the names and what they read as, and changes nothing (no POST, both accounts kept) ---
# The legacy redirect leads to another name: the human's old name is not the configured name's.
forge_fake_reset
forge_fake_admin forge-admin
printf 'admin=0\nid=101\n' >"${S}/users/wphillipmoore"
mkdir -p "${S}/redirects"; echo other-name >"${S}/redirects/pmoore"
printf 'admin=0\nid=102\n' >"${S}/users/agent-user"
: >"${T_LOG}"
run_rename ""
t_expect_rc 1 "a legacy redirect to another name is refused"
t_expect_out "cannot rename pmoore to wphillipmoore: pmoore redirects to other-name, not to wphillipmoore" "the refusal names the legacy name, its redirect target and the configured name"
t_expect_eq "$(count 'POST /admin/users/')" "0" "the redirect refusal makes no POST"
t_expect_test "the agent account is untouched by the redirect refusal" -e "${S}/users/agent-user"
# The legacy name is a redirect and the configured name is absent.
forge_fake_reset
forge_fake_admin forge-admin
mkdir -p "${S}/redirects"; echo wphillipmoore >"${S}/redirects/pmoore"
printf 'admin=0\nid=102\n' >"${S}/users/agent-user"
: >"${T_LOG}"
run_rename ""
t_expect_rc 1 "a legacy redirect with the configured name absent is refused"
t_expect_out "cannot rename pmoore to wphillipmoore: pmoore is a redirect to wphillipmoore and wphillipmoore does not exist" "the refusal says what each name read as"
t_expect_eq "$(count 'POST /admin/users/')" "0" "the absent-target refusal makes no POST"
# The configured name is itself a redirect.
forge_fake_reset
forge_fake_admin forge-admin
printf 'admin=0\nid=101\n' >"${S}/users/pmoore"
mkdir -p "${S}/redirects"; echo foo >"${S}/redirects/wphillipmoore"
printf 'admin=0\nid=102\n' >"${S}/users/agent-user"
: >"${T_LOG}"
run_rename ""
t_expect_rc 1 "a configured name that is a redirect is refused"
t_expect_out "cannot rename pmoore to wphillipmoore: pmoore is an account and wphillipmoore is a redirect to foo" "the refusal names the configured name as a redirect"
t_expect_eq "$(count 'POST /admin/users/')" "0" "the configured-redirect refusal makes no POST"
t_expect_test "the legacy human account is untouched by the configured-redirect refusal" -e "${S}/users/pmoore"
# Both names are redirects.
forge_fake_reset
forge_fake_admin forge-admin
mkdir -p "${S}/redirects"; echo wphillipmoore >"${S}/redirects/pmoore"
mkdir -p "${S}/redirects"; echo x >"${S}/redirects/wphillipmoore"
printf 'admin=0\nid=102\n' >"${S}/users/agent-user"
: >"${T_LOG}"
run_rename ""
t_expect_rc 1 "two redirects are refused"
t_expect_out "cannot rename pmoore to wphillipmoore: pmoore is a redirect to wphillipmoore and wphillipmoore is a redirect to x" "the refusal names both redirects"
t_expect_eq "$(count 'POST /admin/users/')" "0" "the two-redirect refusal makes no POST"
# An unexpected status on the legacy read is an error naming the status, and nothing changes.
legacy_forge
echo "GET /users/pmoore" >"${S}/fail"
: >"${T_LOG}"
run_rename ""
t_expect_rc 1 "an unexpected status on the legacy read is refused"
t_expect_out "GET /users/pmoore returned HTTP 500; expected 200,307,404" "the error names the status and the states it accepts"
t_expect_eq "$(count 'POST /admin/users/')" "0" "the unexpected-status refusal makes no POST"
t_expect_test "the legacy human account is untouched by the unexpected-status refusal" -e "${S}/users/pmoore"
rm -f "${S}/fail"

# --- forge_api's reply parse: the body, the redirect URL and the status, each when empty or not ---
forge_fake_reset
mkdir -p "${S}/redirects" "${S}/tokens" "${S}/users"
echo wphillipmoore >"${S}/redirects/pmoore"
printf 'wphillipmoore|vergil-services-agent|201\n' >"${S}/tokens/${TOK_OLD}"
printf 'admin=0\nid=101\n' >"${S}/users/wphillipmoore"
t_run "${LIBS}; FORGE_SESSION_TOKEN=${TOK_OLD}; forge_api --ok 200,307,404 GET /users/wphillipmoore >/dev/null; echo \"s=\${FORGE_API_STATUS} r=[\${FORGE_API_REDIRECT}] b=\${FORGE_API_BODY}\""
t_expect_out 's=200 r=[] b={"id":101,"login":"wphillipmoore","prohibit_login":false}' "a 200 reply has its body and an empty redirect URL"
t_run "${LIBS}; FORGE_SESSION_TOKEN=${TOK_OLD}; forge_api --ok 200,307,404 GET /users/pmoore >/dev/null; echo \"s=\${FORGE_API_STATUS} r=[\${FORGE_API_REDIRECT}] b=\${FORGE_API_BODY}\""
t_expect_out 's=307 r=[http://forge.home.arpa:3000/api/v1/users/wphillipmoore] b={"message":"user has been redirected"}' "a 307 reply has its redirect URL and its body"
: >"${S}/rename-ignored"
t_run "${LIBS}; FORGE_SESSION_TOKEN=${TOK_OLD}; forge_api --ok 204 POST /admin/users/wphillipmoore/rename '{\"new_username\":\"zz\"}' >/dev/null; echo \"s=\${FORGE_API_STATUS} r=[\${FORGE_API_REDIRECT}] b=\${FORGE_API_BODY}\""
t_expect_out "s=204 r=[] b=" "an empty body with an empty redirect URL is parsed as empty, not shifted"
rm -f "${S}/rename-ignored"

# --- setup-accounts reads the renamed forge back: it finds both accounts, mints nothing, sends no PATCH ---
forge_fake_reset
t_write_config "FORGE_HUMAN_USER=pmoore" "FORGE_AGENT_USER=agent-user"
t_run "${LIBS}; cmd_setup_accounts --org home"
t_expect_rc 0 "setup-accounts builds the legacy forge under the legacy names"
rm -f "${CFG}"
run_rename ""
t_expect_rc 0 "the legacy forge is renamed before setup reads it back"
: >"${T_LOG}"

t_run "${LIBS}; cmd_setup_accounts --org home"
t_expect_rc 0 "setup-accounts with the configured names reads the renamed forge back"
t_expect_out "the account wphillipmoore exists" "setup finds the renamed human account"
t_expect_out "the account wphillipmoore-vergil-user exists" "setup finds the renamed agent account"
t_expect_out "the agent token in ${TOKDIR}/wphillipmoore-vergil-user.token matches the forge" "setup finds the moved token matching the forge"
t_expect_eq "$(count 'admin user create --username wphillipmoore')" "0" "setup creates no human account after the rename"
t_expect_eq "$(count 'admin user create --username wphillipmoore-vergil-user')" "0" "setup creates no agent account after the rename"
t_expect_eq "$(count 'generate-access-token -u wphillipmoore-vergil-user')" "0" "setup mints no agent token after the rename"
t_expect_eq "$(count 'POST /admin/users/')" "0" "setup sends no admin rename or create after the rename"
t_expect_eq "$(forge_fake_throwaways)" "0" "setup leaves no throwaway administrator after the rename"

t_summary

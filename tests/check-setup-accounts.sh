#!/usr/bin/env bash
# tests/check-setup-accounts.sh - setup-accounts, the one-run throwaway administrator and the
# agent token (plan task 4, Review focus 4 and 9; scope comments 7525860817 and 7527151136).
# The forge is the fake of tests/lib/forge-fake.sh: forgejo_exec and curl answer from a state
# directory, so every call the CLI makes is recorded and checked, and nothing is sent.
# shellcheck disable=SC2016,SC2088 # patterns match literal text; a literal ~ is what identities.toml holds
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
TOKFILE="${TOKDIR}/wphillipmoore-vergil-user.token"
LIBS="${T_LIBS}; source '${T_ROOT}/bin/services'; source '${T_ROOT}/tests/lib/forge-fake.sh'"
MISMATCH="the agent token does not match the forge; run bin/services rotate-agent-token"

# setup <snippet>: run the snippet with the setup's libraries loaded.
setup() { t_run "${LIBS}; $1"; }
count() { grep -c -- "$1" "${T_LOG}" || true; }
creates_for() { grep -F -- "admin user create --username $1 " "${T_LOG}" || true; }

# The checks below must never print a password or the forge's output, even on failure, so they
# are boolean: a failure names only the check, never the value.
# t_expect_lacks <description> <fixed string> <text>: the text does not hold the string.
t_expect_lacks() {
  if grep -qF -- "$2" <<<"$3"; then t_fail "$1" "the text holds a string that must not be there"; else t_pass "$1"; fi
}
# t_expect_holds <description> <fixed string> <text>: the text holds the string.
t_expect_holds() {
  if grep -qF -- "$2" <<<"$3"; then t_pass "$1"; else t_fail "$1" "the text lacks the expected message"; fi
}
# t_expect_none_in_files <description> <fixed string> <path>...: no file under the paths holds the string.
t_expect_none_in_files() {
  local desc="$1" s="$2"
  shift 2
  if grep -rqF -- "${s}" "$@"; then t_fail "${desc}" "a file holds a string that must not be there"; else t_pass "${desc}"; fi
}
# t_expect_rc_quiet <rc> <description>: the last run's rc, with no output printed on failure.
t_expect_rc_quiet() {
  if [ "${T_RC}" = "$1" ]; then t_pass "$2"; else t_fail "$2" "expected rc $1, got ${T_RC}"; fi
}

# --- a fresh forge (Review focus 4 and the account calls) ---
forge_fake_reset
setup "cmd_setup_accounts --org home"
t_expect_rc 0 "a fresh forge is set up"
t_expect_eq "$(count '^forgejo admin user create --username')" "4" "exactly the three accounts and one throwaway administrator are created"
t_expect_eq "$(grep -F 'admin user create --username ' "${T_LOG}" | grep -cv 'vrg-setup-')" "3" "three of the creates are the named accounts"
t_expect_test "the human account is created without --admin" -z "$(creates_for wphillipmoore | grep -- '--admin' || true)"
t_expect_test "the human account is created with a generated password" -n "$(creates_for wphillipmoore | grep -- '--random-password' || true)"
t_expect_test "the admin account is created with --admin" -n "$(creates_for forge-admin | grep -- ' --admin' || true)"
t_expect_test "the agent account is created without --admin" -z "$(creates_for wphillipmoore-vergil-user | grep -- '--admin' || true)"
t_expect_test "the throwaway administrator is created with --admin" -n "$(grep -F 'admin user create --username vrg-setup-' "${T_LOG}" | grep -- ' --admin' || true)"
t_expect_test "the throwaway's name carries the fixed prefix" -n "$(grep -o 'create --username vrg-setup-[a-z0-9-]*' "${T_LOG}" | head -n1)"
t_expect_test "the agent's password is discarded, never printed" -z "$(grep -F 'PW-wphillipmoore-vergil-user-' <<<"${T_OUT}" || true)"
t_expect_eq "$(grep -c 'PW-wphillipmoore-' <<<"${T_OUT}" || true)" "1" "the human's generated password is printed exactly once"
t_expect_eq "$(grep -c 'PW-forge-admin-' <<<"${T_OUT}" || true)" "1" "the admin's generated password is printed exactly once"
t_expect_test "no throwaway password reaches the output, the log or any file" -z "$(grep -rl 'PW-vrg-setup-' "${T_TMP}" || true)"

t_expect_log "curl POST /admin/users/wphillipmoore/orgs as=vrg-setup-" "the organization is created through the throwaway administrator"
t_expect_log '{"username":"home","visibility":"public"}' "the organization is created public (epic #2172 §7.4: every org is public inside the sealed instance)"
t_expect_eq "$(count 'curl POST /orgs/home/teams ')" "2" "exactly two teams are created"
t_expect_log 'body={"name":"release","permission":"write","includes_all_repositories":true,"can_create_org_repo":false,"units_map":{"repo.code":"write","repo.pulls":"write","repo.releases":"write"}}' "the release team is created with write on code, pulls and releases, and no repository creation"
t_expect_log 'body={"name":"agents","permission":"write","includes_all_repositories":true,"can_create_org_repo":false,"units_map":{"repo.actions":"write","repo.code":"write","repo.issues":"write","repo.pulls":"write"}}' "the agents team is created with write on actions, code, issues and pulls, and no repository creation"
release_id="$(cat "${S}/teams/home__release" 2>/dev/null || true)"
agents_id="$(cat "${S}/teams/home__agents" 2>/dev/null || true)"
t_expect_test "the release team exists" -n "${release_id}"
t_expect_test "the agents team exists" -n "${agents_id}"
t_expect_holds "the first run says the release team was created" "created the team release" "${T_OUT}"
t_expect_holds "the first run says the agents team was created" "created the team agents" "${T_OUT}"
release_post="$(grep -n 'body={"name":"release"' "${T_LOG}" | head -n1 | cut -d: -f1)"
agents_post="$(grep -n 'body={"name":"agents"' "${T_LOG}" | head -n1 | cut -d: -f1)"
release_get="$(grep -n "curl GET /teams/${release_id} " "${T_LOG}" | head -n1 | cut -d: -f1)"
agents_get="$(grep -n "curl GET /teams/${agents_id} " "${T_LOG}" | head -n1 | cut -d: -f1)"
t_expect_test "the release team is read back after its create" "${release_get:-0}" -gt "${release_post:-x}"
t_expect_test "the agents team is read back after its create" "${agents_get:-0}" -gt "${agents_post:-x}"
t_expect_eq "$(cat "${S}/members/${release_id}" 2>/dev/null)" "wphillipmoore" "the release team's only member is the human account"
t_expect_eq "$(cat "${S}/members/${agents_id}" 2>/dev/null)" "wphillipmoore-vergil-user" "the agents team's only member is the agent account"
t_expect_eq "$(grep -c 'PUT /teams/' "${T_LOG}" || true)" "2" "two team memberships are set"
t_expect_test "the human account holds nothing but organization ownership and the release team" -z "$(grep -E 'wphillipmoore([^-]|$)' "${T_LOG}" | grep -v -e 'admin user create' -e 'GET /users/wphillipmoore ' -e 'POST /admin/users/wphillipmoore/orgs' -e "PUT /teams/${release_id}/members/wphillipmoore" || true)"

t_expect_eq "$(grep -ciE 'curl [A-Z]+ [^ ]*(actions|permissions)' "${T_LOG}" || true)" "0" "no call sets the Actions job token's permissions"
t_expect_eq "$(count '"max_repo_creation":')" "1" "one repository limit is set, and it is the agent's"
t_expect_eq "$(count 'forgejo_db_query stdin')" "2" "the agent's limits are read back from the database before and after the PATCH"
t_expect_holds "the first run says the agent's limits read back" "the account wphillipmoore-vergil-user's limits read back: max_repo_creation 0, allow_create_organization false, is_admin false" "${T_OUT}"
t_expect_holds "the first run passes the personal-repository scope check" "passed: scope check: the agent token cannot create a personal repository" "${T_OUT}"
t_expect_holds "the first run passes the organization-home scope check" "passed: scope check: the agent token cannot create a repository in the organization home" "${T_OUT}"
t_expect_holds "the first run passes the organization limit check" "passed: limit check: the agent cannot create an organization" "${T_OUT}"
t_expect_log 'curl PATCH /admin/users/wphillipmoore-vergil-user as=vrg-setup-' "the agent's limit is set through the throwaway administrator"
t_expect_log '"max_repo_creation":0' "the agent's own repository limit is 0"
t_expect_log '"allow_create_organization":false' "the agent may not create organizations"
t_expect_log '"admin":false' "the agent is set not to be a site administrator"
t_expect_eq "$(count 'PATCH /admin/users/wphillipmoore ')" "0" "no instance-wide or human limit is set"

t_expect_eq "$(grep -c 'generate-access-token' "${T_LOG}" || true)" "2" "two tokens are minted: the throwaway's and the agent's"
t_expect_eq "$(grep -c 'generate-access-token -u vrg-setup-' "${T_LOG}" || true)" "1" "the one token for an administrator is the throwaway's"
t_expect_eq "$(grep -c 'generate-access-token -u forge-admin' "${T_LOG}" || true)" "0" "no token is minted for the admin account"
t_expect_eq "$(grep -c 'generate-access-token -u wphillipmoore ' "${T_LOG}" || true)" "0" "no token is minted for the human account"
t_expect_log "generate-access-token -u wphillipmoore-vergil-user --token-name" "the agent's token is minted for the agent account"
t_expect_log "--scopes write:repository,write:issue,read:user" "the agent's token has the narrow scopes"
t_expect_eq "$(grep -c -- '--expir' "${T_LOG}" || true)" "0" "the minting calls carry no expiry"
t_expect_eq "$(grep -c 'as=forge-admin' "${T_LOG}" || true)" "0" "no call uses the admin account's token"
t_expect_eq "$(grep -c 'as=wphillipmoore ' "${T_LOG}" || true)" "0" "no call uses the human account's token"

t_expect_log "curl POST /user/repos as=wphillipmoore-vergil-user" "the agent's repository creation is checked"
t_expect_log "curl POST /orgs/home/repos as=wphillipmoore-vergil-user" "the agent's organization repository creation is checked"
t_expect_log "curl POST /orgs as=wphillipmoore-vergil-user" "the agent's organization creation is checked"
t_expect_test "the token file exists" -f "${TOKFILE}"
t_expect_eq "$(stat -f %Lp "${TOKFILE}")" "600" "the token file is mode 0600"
t_expect_eq "$(stat -f %Lp "${TOKDIR}")" "700" "the token directory is mode 0700"
TOKEN="$(cat "${TOKFILE}")"
t_expect_test "the token file holds the minted 40-hex token" -n "$(grep -E '^[0-9a-f]{40}$' <<<"${TOKEN}" || true)"
t_expect_test "the forge knows the token file's token" -e "${S}/tokens/${TOKEN}"
t_expect_test "the agent token never reaches the log" -z "$(grep -F -- "${TOKEN}" "${T_LOG}" || true)"
t_expect_eq "$(forge_fake_throwaways)" "0" "the throwaway administrator is deleted on the way out"
t_expect_log "admin user delete --username vrg-setup-" "the throwaway is deleted by forgejo admin user delete"
admin_line="$(grep -n 'admin user create --username forge-admin ' "${T_LOG}" | head -n1 | cut -d: -f1)"
throw_line="$(grep -n 'admin user create --username vrg-setup-' "${T_LOG}" | head -n1 | cut -d: -f1)"
throw_del_line="$(grep -n 'admin user delete --username vrg-setup-' "${T_LOG}" | head -n1 | cut -d: -f1)"
t_expect_test "forge-admin is created before the throwaway" "${admin_line:-x}" -lt "${throw_line:-0}"
t_expect_test "the throwaway is deleted after forge-admin is created" "${throw_del_line:-0}" -gt "${admin_line:-x}"
t_expect_eq "$(grep '^curl' "${T_LOG}" | grep -c 'forge-admin' || true)" "0" "no API call names forge-admin, which is made by the server-side command"
t_expect_eq "$(grep -c 'admin user create --username forge-admin .*--admin' "${T_LOG}" || true)" "1" "forge-admin is created by the server-side command with --admin"

# --- a second run creates nothing and leaves the token file unchanged ---
before="$(shasum -a 256 "${TOKFILE}")"
: >"${T_LOG}"
setup "cmd_setup_accounts --org home"
t_expect_rc 0 "a second run succeeds"
t_expect_eq "$(count '^forgejo admin user create --username')" "1" "the second run creates only its throwaway administrator"
t_expect_eq "$(count 'POST /admin/users/wphillipmoore/orgs')" "0" "the second run does not create the organization again"
t_expect_eq "$(count 'POST /orgs/home/teams')" "0" "the second run creates no team"
t_expect_holds "the second run says the release team exists" "the team release exists" "${T_OUT}"
t_expect_holds "the second run says the agents team exists" "the team agents exists" "${T_OUT}"
t_expect_eq "$(count "curl GET /teams/${release_id} ")" "1" "the second run reads the release team back"
t_expect_eq "$(count "curl GET /teams/${agents_id} ")" "1" "the second run reads the agents team back"
t_expect_eq "$(count 'generate-access-token -u wphillipmoore-vergil-user')" "0" "the second run mints no agent token"
t_expect_eq "$(shasum -a 256 "${TOKFILE}")" "${before}" "the second run leaves the token file unchanged"
t_expect_test "the second run prints no password" -z "$(grep 'PW-' <<<"${T_OUT}" || true)"

# --- a rerun from the live state (the forge holds everything, the token file matches): it reuses
# the token file, mints nothing, sends no PATCH, reads the limits back and runs only the checks ---
before="$(shasum -a 256 "${TOKFILE}")"
: >"${T_LOG}"
setup "cmd_setup_accounts --org home"
t_expect_rc 0 "a rerun from the live state completes"
t_expect_eq "$(grep -F 'admin user create --username ' "${T_LOG}" | grep -cv 'vrg-setup-' || true)" "0" "the rerun creates no named account"
t_expect_eq "$(count 'PATCH /admin/users/wphillipmoore-vergil-user')" "0" "the rerun sends no PATCH for the agent's limits"
t_expect_eq "$(count 'generate-access-token')" "1" "the rerun mints no agent token (only the throwaway's)"
t_expect_eq "$(shasum -a 256 "${TOKFILE}")" "${before}" "the rerun leaves the token file unchanged"
t_expect_eq "$(count 'forgejo_db_query stdin')" "1" "the rerun reads the agent's limits back once"
t_expect_holds "the rerun says the limits already read back" "the account wphillipmoore-vergil-user already has its limits; setup sends no PATCH" "${T_OUT}"
t_expect_holds "the rerun prints the limits' read-back" "the account wphillipmoore-vergil-user's limits read back: max_repo_creation 0, allow_create_organization false, is_admin false" "${T_OUT}"
t_expect_holds "the rerun passes the personal-repository scope check" "passed: scope check: the agent token cannot create a personal repository" "${T_OUT}"
t_expect_holds "the rerun passes the organization-home scope check" "passed: scope check: the agent token cannot create a repository in the organization home" "${T_OUT}"
t_expect_holds "the rerun passes the organization limit check" "passed: limit check: the agent cannot create an organization" "${T_OUT}"
t_expect_eq "$(count 'curl POST /user/repos as=wphillipmoore-vergil-user')" "1" "the rerun probes the personal repository once"
t_expect_eq "$(count 'curl POST /orgs/home/repos as=wphillipmoore-vergil-user')" "1" "the rerun probes the organization repository once"
t_expect_eq "$(count 'curl POST /orgs as=wphillipmoore-vergil-user')" "1" "the rerun probes the organization creation once"
t_expect_eq "$(forge_fake_throwaways)" "0" "the rerun deletes its throwaway administrator"
t_expect_test "the rerun prints no password" -z "$(grep 'PW-' <<<"${T_OUT}" || true)"
t_expect_test "the rerun prints no token" -z "$(grep -F -- "$(<"${TOKFILE}")" <<<"${T_OUT}" || true)"
t_expect_test "the rerun's log holds no token" -z "$(grep -F -- "$(<"${TOKFILE}")" "${T_LOG}" || true)"

# --- the limit read-back: a PATCH the forge ignores, a row that cannot be read, a row of another shape,
# and an agent name that is not a plain name each fail, and name what they cannot read ---
forge_fake_reset
rm -rf "${HOME}/.config/vergil/forge"
touch "${S}/limit-ignored"
setup "cmd_setup_accounts --org home"
t_expect_rc 1 "a PATCH the forge ignores fails the limit read-back"
t_expect_holds "the read-back failure names max_repo_creation with the expected and read values" "max_repo_creation reads back as -1, expected 0" "${T_OUT}"
t_expect_holds "the read-back failure names allow_create_organization with the expected and read values" "allow_create_organization reads back as t, expected f" "${T_OUT}"
t_expect_test "the read-back failure names no field that reads back as set" -z "$(grep -F 'is_admin reads back' <<<"${T_OUT}" || true)"
t_expect_eq "$(count 'generate-access-token -u wphillipmoore-vergil-user')" "0" "a failed read-back mints no agent token"
t_expect_test "no token file is written after a failed read-back" ! -e "${TOKFILE}"
t_expect_eq "$(forge_fake_throwaways)" "0" "the throwaway is deleted after a failed read-back"
rm -f "${S}/limit-ignored"

forge_fake_reset
rm -rf "${HOME}/.config/vergil/forge"
touch "${S}/db-fail"
setup "cmd_setup_accounts --org home"
t_expect_rc 1 "an unreadable limit row fails the setup"
t_expect_holds "the failure names the unreadable row" "cannot read the limits of wphillipmoore-vergil-user from the forge's database" "${T_OUT}"
t_expect_eq "$(forge_fake_throwaways)" "0" "the throwaway is deleted after an unreadable row"
rm -f "${S}/db-fail"

forge_fake_reset
rm -rf "${HOME}/.config/vergil/forge"
touch "${S}/db-malformed"
setup "cmd_setup_accounts --org home"
t_expect_rc 1 "a limit row of another shape fails the setup"
t_expect_holds "the failure names the malformed row" "other than one row of max_repo_creation|allow_create_organization|is_admin" "${T_OUT}"
rm -f "${S}/db-malformed"

forge_fake_reset
forge_fake_admin forge-admin
setup "_setup_agent_limit; echo \"RC=\$?\""
t_expect_out "RC=1" "the limit read-back exits 1 when the forge holds no agent row"
t_expect_holds "the failure names the missing account" "the forge's database holds no account wphillipmoore-vergil-user" "${T_OUT}"
t_expect_eq "$(count 'PATCH')" "0" "no PATCH is sent for a missing account"

forge_fake_reset
setup "FORGE_AGENT_USER='agent user'; _setup_agent_limit; echo \"RC=\$?\""
t_expect_out "RC=1" "an agent name that is not a plain name exits 1"
t_expect_holds "the failure names the refused name" "is not a plain name; setup refuses it before any SQL" "${T_OUT}"
t_expect_eq "$(count 'forgejo_db_query')" "0" "no SQL is sent for an agent name that is not a plain name"

# --- the refusal probes: a 403 for the wrong cause fails the check that names its cause, and a 500
# (the limit's old expectation) fails the scope check; the probe never passes for the wrong reason ---
forge_fake_reset
rm -rf "${HOME}/.config/vergil/forge"
touch "${S}/limit-as-403"
setup "cmd_setup_accounts --org home"
t_expect_rc 1 "a 403 with a limit message, not the scope refusal, fails the scope check"
t_expect_holds "the failure names the personal-repository scope check" "scope check: the agent token cannot create a personal repository" "${T_OUT}"
t_expect_holds "the failure names the message it got" "user has reached maximum limit of repositories" "${T_OUT}"
t_expect_holds "the failure names the message it expected" "expected a message that starts with 'token does not have at least one of required scope(s)'" "${T_OUT}"
t_expect_eq "$(forge_fake_throwaways)" "0" "the throwaway is deleted after the wrong-cause refusal"
rm -f "${S}/limit-as-403"

forge_fake_reset
rm -rf "${HOME}/.config/vergil/forge"
printf 'POST /user/repos\n' >"${S}/fail"
setup "cmd_setup_accounts --org home"
t_expect_rc 1 "a 500 from the personal-repository probe fails the scope check"
t_expect_holds "the failure names the scope check, not a limit" "scope check: the agent token cannot create a personal repository" "${T_OUT}"
t_expect_holds "the failure names the 500" "HTTP 500; expected a 403 refusal" "${T_OUT}"
rm -f "${S}/fail"

# --- a token file the forge does not know, or none while the forge holds one (Review focus 9) ---
printf '%s' "0000000000000000000000000000000000000000" >"${TOKFILE}"
chmod 0600 "${TOKFILE}"
before="$(shasum -a 256 "${TOKFILE}")"
: >"${T_LOG}"
setup "cmd_setup_accounts --org home"
t_expect_rc 1 "a token file that does not match the forge exits 1"
t_expect_out "${MISMATCH}" "the mismatch names rotate-agent-token, exactly"
t_expect_eq "$(count 'generate-access-token -u wphillipmoore-vergil-user')" "0" "a mismatch mints nothing"
t_expect_eq "$(shasum -a 256 "${TOKFILE}")" "${before}" "a mismatch leaves the file unchanged"

rm -f "${TOKFILE}"
: >"${T_LOG}"
setup "cmd_setup_accounts --org home"
t_expect_rc 1 "no token file while the forge holds a token exits 1"
t_expect_out "${MISMATCH}" "the missing-file refusal names rotate-agent-token, exactly"
t_expect_eq "$(count 'generate-access-token -u wphillipmoore-vergil-user')" "0" "a missing file while the forge holds a token mints nothing"
t_expect_test "a missing file stays missing" ! -e "${TOKFILE}"

# --- a throwaway administrator left by an earlier run is deleted first ---
forge_fake_reset
rm -rf "${HOME}/.config/vergil/forge"
mkdir -p "${S}/users"
echo "admin=1" >"${S}/users/vrg-setup-leftover-1"
echo "admin=1" >"${S}/users/not-a-throwaway"
setup "cmd_setup_accounts --org home"
t_expect_rc 0 "setup runs over a leftover throwaway administrator"
t_expect_test "the leftover is deleted" ! -e "${S}/users/vrg-setup-leftover-1"
t_expect_test "an administrator without the prefix is left alone" -e "${S}/users/not-a-throwaway"
leftover_line="$(grep -n 'admin user delete --username vrg-setup-leftover-1' "${T_LOG}" | cut -d: -f1)"
create_line="$(grep -n 'admin user create --username vrg-setup-' "${T_LOG}" | cut -d: -f1)"
t_expect_test "the leftover's deletion comes before the new throwaway's creation" "${leftover_line:-x}" -lt "${create_line:-0}"

# --- the live forge: its only account is a leftover throwaway administrator, so a rerun must get
# past it with no manual step and end with no vrg-setup-* account ---
forge_fake_reset
rm -rf "${HOME}/.config/vergil/forge"
mkdir -p "${S}/users"
echo "admin=1" >"${S}/users/vrg-setup-61702-980918447"
setup "cmd_setup_accounts --org home"
t_expect_rc 0 "a rerun over a lone leftover administrator completes"
t_expect_holds "the run says the leftover is the last administrator and waits for forge-admin" "vrg-setup-61702-980918447 is the last administrator" "${T_OUT}"
t_expect_test "the lone leftover is deleted" ! -e "${S}/users/vrg-setup-61702-980918447"
t_expect_test "the human account exists" -e "${S}/users/wphillipmoore"
t_expect_test "forge-admin exists" -e "${S}/users/forge-admin"
t_expect_eq "$(sed -n 's/^admin=//p' "${S}/users/forge-admin")" "1" "forge-admin is an administrator"
t_expect_test "the agent account exists" -e "${S}/users/wphillipmoore-vergil-user"
t_expect_eq "$(forge_fake_throwaways)" "0" "no vrg-setup-* account remains"
leftover_line="$(grep -n 'admin user delete --username vrg-setup-61702-980918447' "${T_LOG}" | cut -d: -f1)"
admin_line="$(grep -n 'admin user create --username forge-admin ' "${T_LOG}" | cut -d: -f1)"
create_line="$(grep -n 'admin user create --username vrg-setup-' "${T_LOG}" | cut -d: -f1)"
t_expect_test "the leftover is deleted after forge-admin exists" "${leftover_line:-0}" -gt "${admin_line:-x}"
t_expect_test "the leftover is deleted before the new throwaway is created" "${leftover_line:-x}" -lt "${create_line:-0}"
t_expect_eq "$(count 'admin user create --username vrg-setup-')" "1" "the run creates only its own throwaway, once"

# --- a leftover that is the last administrator and cannot be deleted yet is kept until forge-admin
# exists; a deletion that then fails is an error, and a rerun removes it ---
forge_fake_reset
rm -rf "${HOME}/.config/vergil/forge"
mkdir -p "${S}/users"
echo "admin=1" >"${S}/users/vrg-setup-deferred-1"
touch "${S}/fail-delete"
setup "cmd_setup_accounts --org home"
t_expect_rc 1 "a failed deletion of a deferred leftover exits 1"
t_expect_holds "the deletion failure names the leftover" "cannot delete the earlier throwaway administrator vrg-setup-deferred-1" "${T_OUT}"
t_expect_holds "the deletion failure's hint says rerunning setup-accounts removes it" "rerun bin/services setup-accounts" "${T_OUT}"
t_expect_test "the failed leftover is still there" -e "${S}/users/vrg-setup-deferred-1"
rm -f "${S}/fail-delete"
: >"${T_LOG}"
setup "cmd_setup_accounts --org home"
t_expect_rc 0 "a rerun removes the deferred leftover once forge-admin exists"
t_expect_test "the rerun deletes the leftover" ! -e "${S}/users/vrg-setup-deferred-1"
t_expect_eq "$(forge_fake_throwaways)" "0" "no vrg-setup-* account remains after the rerun"

# --- the team units and the read-back. Each create is read back and compared; a team that differs
# is an error naming the team and the field. An existing team is checked, never recreated. ---
RELEASE_UNITS='{"repo.code":"write","repo.pulls":"write","repo.releases":"write"}'
AGENTS_UNITS='{"repo.actions":"write","repo.code":"write","repo.issues":"write","repo.pulls":"write"}'
# live_forge: the live forge's state after the accounts and the organization: forge-admin, the
# human and agent accounts, and the organization home, private as the earlier rule made it. No team,
# and no token file.
live_forge() {
  forge_fake_reset
  rm -rf "${HOME}/.config/vergil/forge"
  forge_fake_admin forge-admin
  echo "admin=0" >"${S}/users/wphillipmoore"
  echo "admin=0" >"${S}/users/wphillipmoore-vergil-user"
  mkdir -p "${S}/orgs"
  echo "visibility=private" >"${S}/orgs/home"
}

# the live forge's rerun: the accounts and the organization exist, so they are skipped; the teams,
# the token and the checks are made, and no password is printed.
live_forge
setup "cmd_setup_accounts --org home"
t_expect_rc 0 "the live forge's rerun completes"
t_expect_holds "the rerun finds forge-admin" "the account forge-admin exists" "${T_OUT}"
t_expect_holds "the rerun finds the human account" "the account wphillipmoore exists" "${T_OUT}"
t_expect_holds "the rerun finds the agent account" "the account wphillipmoore-vergil-user exists" "${T_OUT}"
t_expect_holds "the rerun switches the private organization to public" "changed the organization home from private to public" "${T_OUT}"
t_expect_holds "the rerun creates the release team" "created the team release" "${T_OUT}"
t_expect_holds "the rerun creates the agents team" "created the team agents" "${T_OUT}"
t_expect_holds "the rerun mints the agent token" "minted the agent token and wrote" "${T_OUT}"
t_expect_test "the rerun prints no password" -z "$(grep 'PW-' <<<"${T_OUT}" || true)"
t_expect_eq "$(count 'POST /orgs/home/teams')" "2" "the rerun creates exactly the two teams"
t_expect_eq "$(count 'POST /admin/users/wphillipmoore/orgs')" "0" "the rerun does not create the organization again"
t_expect_test "the rerun writes the token file" -f "${TOKFILE}"

# an existing release team with other units is an error, and it is not recreated
live_forge
forge_fake_team home release '{"repo.code":"write"}' false
setup "cmd_setup_accounts --org home"
t_expect_rc 1 "an existing release team with other units exits 1"
t_expect_holds "the mismatch names the release team and the units field" "the team release in home differs from what setup asks, in: units_map" "${T_OUT}"
t_expect_eq "$(count 'POST /orgs/home/teams')" "0" "an existing team with other units is not recreated"
t_expect_eq "$(count 'generate-access-token -u wphillipmoore-vergil-user')" "0" "no agent token is minted after a team differs"

# an existing agents team that may create repositories is an error, naming the field
live_forge
forge_fake_team home release "${RELEASE_UNITS}" false
forge_fake_team home agents "${AGENTS_UNITS}" true
setup "cmd_setup_accounts --org home"
t_expect_rc 1 "an existing agents team that may create repositories exits 1"
t_expect_holds "the mismatch names the agents team and the can_create_org_repo field" "the team agents in home differs from what setup asks, in: can_create_org_repo" "${T_OUT}"
t_expect_eq "$(count 'POST /orgs/home/teams')" "0" "the existing teams are not recreated"

# a read-back after a create that differs: the release team is created, then its read-back names it
forge_fake_reset
rm -rf "${HOME}/.config/vergil/forge"
echo 's/"repo.pulls":"write"/"repo.pulls":"read"/' >"${S}/team-tamper"
setup "cmd_setup_accounts --org home"
t_expect_rc 1 "a read-back after a create that differs exits 1"
t_expect_holds "the read-back names the release team and the units field" "the team release in home differs from what setup asks, in: units_map" "${T_OUT}"
t_expect_eq "$(count 'POST /orgs/home/teams')" "1" "the release team is created once before its read-back fails"
t_expect_eq "$(count 'generate-access-token -u wphillipmoore-vergil-user')" "0" "no agent token is minted after a read-back that differs"
rm -f "${S}/team-tamper"

# a read-back of an existing team whose permission differs is an error, and nothing is recreated
forge_fake_reset
rm -rf "${HOME}/.config/vergil/forge"
setup "cmd_setup_accounts --org home"
t_expect_rc 0 "a fresh forge is set up before its team read-back is tampered with"
echo 's/"permission":"write"/"permission":"read"/' >"${S}/team-tamper"
: >"${T_LOG}"
setup "cmd_setup_accounts --org home"
t_expect_rc 1 "a read-back whose permission differs exits 1"
t_expect_holds "the read-back names the release team and the permission field" "the team release in home differs from what setup asks, in: permission" "${T_OUT}"
t_expect_eq "$(count 'POST /orgs/home/teams')" "0" "a permission mismatch on an existing team creates no team"
rm -f "${S}/team-tamper"

# --- a user list the sweep cannot parse deletes nothing and creates nothing ---
for mode in bad-header bad-row; do
  forge_fake_reset
  rm -rf "${HOME}/.config/vergil/forge"
  mkdir -p "${S}/users"
  echo "admin=1" >"${S}/users/not-a-throwaway"
  echo "admin=1" >"${S}/users/vrg-setup-leftover-2"
  echo "${mode}" >"${S}/list-output"
  setup "cmd_setup_accounts --org home"
  t_expect_rc_quiet 1 "a user list with a ${mode} exits 1"
  t_expect_holds "the refusal says the list printed an unparsed line (${mode})" "forgejo admin user list printed a" "${T_OUT}"
  t_expect_test "a list with a ${mode} deletes no account" -e "${S}/users/vrg-setup-leftover-2"
  t_expect_eq "$(count 'admin user delete')" "0" "a list with a ${mode} makes no delete call"
  t_expect_eq "$(count 'admin user create')" "0" "a list with a ${mode} makes no create call"
done

# --- forge-admin already exists but is not an administrator: an error naming it ---
forge_fake_reset
rm -rf "${HOME}/.config/vergil/forge"
mkdir -p "${S}/users"
echo "admin=0" >"${S}/users/forge-admin"
setup "cmd_setup_accounts --org home"
t_expect_rc_quiet 1 "a forge-admin that is not an administrator exits 1"
t_expect_holds "the refusal names forge-admin" "forge-admin" "${T_OUT}"
t_expect_eq "$(count 'admin user create')" "0" "no account is created when forge-admin is not an administrator"
t_expect_eq "$(forge_fake_throwaways)" "0" "no throwaway administrator is made when forge-admin is not an administrator"

# --- the create output: exactly the two lines the real command prints, in order. Any other output
# is refused, naming only the line that is missing or unexpected, and nothing of the output is shown.
for mode in extra missing-second wrong-name reordered; do
  forge_fake_reset
  rm -rf "${HOME}/.config/vergil/forge"
  echo "${mode}" >"${S}/create-output"
  setup "cmd_setup_accounts --org home"
  t_expect_rc_quiet 1 "create output of the ${mode} kind is refused"
  t_expect_lacks "a refused ${mode} create prints no password" "PW-" "${T_OUT}"
  t_expect_lacks "a refused ${mode} create prints none of the created line" "has been successfully created" "${T_OUT}"
  t_expect_lacks "a refused ${mode} create prints none of the password line" "generated random password" "${T_OUT}"
  t_expect_lacks "a refused ${mode} create prints none of the unexpected output" "SECRET-EXTRA-MARKER" "${T_OUT}"
  t_expect_lacks "a refused ${mode} create prints none of the other name" "someone-else" "${T_OUT}"
  t_expect_none_in_files "a refused ${mode} create leaves no password in the log" "PW-" "${T_LOG}"
  t_expect_none_in_files "a refused ${mode} create leaves no password in any file" "PW-forge-admin-" "${T_TMP}"
  t_expect_eq "$(forge_fake_throwaways)" "0" "a refused ${mode} create opens no session"
done
forge_fake_reset
rm -rf "${HOME}/.config/vergil/forge"
echo "extra" >"${S}/create-output"
setup "cmd_setup_accounts --org home"
t_expect_holds "an extra line is named as an unexpected extra line" "printed an unexpected extra line" "${T_OUT}"
forge_fake_reset
rm -rf "${HOME}/.config/vergil/forge"
echo "missing-second" >"${S}/create-output"
setup "cmd_setup_accounts --org home"
t_expect_holds "the old single-line format is refused as a missing 'New user' line" "did not print the 'New user' line" "${T_OUT}"
forge_fake_reset
rm -rf "${HOME}/.config/vergil/forge"
echo "wrong-name" >"${S}/create-output"
setup "cmd_setup_accounts --org home"
t_expect_holds "a second line for another account is named as unexpected" "printed an unexpected second line" "${T_OUT}"
forge_fake_reset
rm -rf "${HOME}/.config/vergil/forge"
echo "reordered" >"${S}/create-output"
setup "cmd_setup_accounts --org home"
t_expect_holds "reordered lines are named" "before the generated password line" "${T_OUT}"

# --- a forced API failure midway still deletes the throwaway (Review focus 4) ---
forge_fake_reset
rm -rf "${HOME}/.config/vergil/forge"
printf 'PUT /teams/\n' >"${S}/fail"
setup "cmd_setup_accounts --org home"
t_expect_rc 1 "a failed team membership exits 1"
t_expect_out "PUT /teams/" "the failure names the call that failed"
t_expect_out "500" "the failure names the status"
t_expect_eq "$(forge_fake_throwaways)" "0" "the throwaway is gone after the failure"
t_expect_log "admin user delete --username vrg-setup-" "the throwaway is deleted by forgejo admin user delete on the failure path"
t_expect_test "no token file is written after the failure" ! -e "${TOKFILE}"
rm -f "${S}/fail"

# --- a stubbed deletion failure makes forge_api_end exit 1, naming the account ---
forge_fake_reset
forge_fake_admin forge-admin
setup "forge_api_session || exit 8; echo \"NAME=\${FORGE_SESSION_USER}\"; touch '${S}/fail-delete'; forge_api_end; rc=\$?; echo \"RC=\${rc}\"; exit \"\${rc}\""
t_expect_rc 1 "a failed deletion exits 1"
t_expect_out "cannot delete the throwaway administrator vrg-setup-" "the deletion failure names the account"
t_expect_out "RC=1" "forge_api_end returns 1 on a failed deletion"
t_expect_holds "the deletion failure's hint says rerunning setup-accounts removes the leftover" "rerun bin/services setup-accounts" "${T_OUT}"
t_expect_holds "the deletion failure's hint says the hand delete is only while another administrator exists" "while another administrator exists" "${T_OUT}"
rm -f "${S}/fail-delete"

# --- the fake forge refuses to delete its last administrator, as the real one does ---
forge_fake_reset
forge_fake_admin only-admin
setup "forgejo_exec admin user delete --username only-admin >/dev/null; echo \"RC=\$?\""
t_expect_out "RC=1" "deleting the last administrator fails"
t_expect_test "the last administrator is kept" -e "${S}/users/only-admin"

# --- a rejected limit: a repository created by the agent (201) fails the setup ---
forge_fake_reset
rm -rf "${HOME}/.config/vergil/forge"
touch "${S}/repo-allowed"
setup "cmd_setup_accounts --org home"
t_expect_rc 1 "an agent repository creation that succeeds fails the setup"
t_expect_out "201" "the failure names the status the agent got"
t_expect_eq "$(forge_fake_throwaways)" "0" "the throwaway is still deleted after that failure"

# --- the token commands (scope comment 7527151136; plan Task 4 Step 1) ---
# fresh_agent: a forge with the agent set up (one token, and its file), and an empty log.
fresh_agent() {
  forge_fake_reset
  rm -rf "${HOME}/.config/vergil/forge"
  t_run "${LIBS}; cmd_setup_accounts --org home"
  : >"${T_LOG}"
}

# --- rotate-agent-token: the old token is deleted before the new one is minted and written ---
fresh_agent
OLD="$(cat "${TOKFILE}")"
t_run "${LIBS}; cmd_rotate_agent_token"
t_expect_rc 0 "rotate-agent-token succeeds on a forge that holds the agent's token"
NEW="$(cat "${TOKFILE}")"
t_expect_test "the token file holds a different token" "${NEW}" != "${OLD}"
t_expect_test "the new token file holds a 40-hex token" -n "$(grep -E '^[0-9a-f]{40}$' <<<"${NEW}" || true)"
t_expect_test "the forge no longer knows the old token" ! -e "${S}/tokens/${OLD}"
t_expect_test "the forge knows the new token" -e "${S}/tokens/${NEW}"
t_expect_eq "$(forge_fake_tokens wphillipmoore-vergil-user)" "1" "the agent holds exactly one token after the rotation"
t_expect_eq "$(count 'curl DELETE /users/wphillipmoore-vergil-user/tokens/')" "1" "the old token is deleted once"
t_expect_test "the old token is deleted before the new one is minted" "$(grep -n 'curl DELETE' "${T_LOG}" | cut -d: -f1)" -lt "$(grep -n 'generate-access-token -u wphillipmoore-vergil-user' "${T_LOG}" | cut -d: -f1)"
t_expect_eq "$(grep -c . <<<"${T_OUT}")" "1" "the rotation prints one line"
t_expect_out "rotated the agent token" "the rotation says what it did"
t_expect_eq "$(forge_fake_throwaways)" "0" "the throwaway is deleted after the rotation"
t_expect_log "admin user delete --username vrg-setup-" "the rotation ends its session with forgejo admin user delete"
DELS="$(grep 'curl DELETE' "${T_LOG}" || true)"
t_expect_eq "$(grep -c 'auth=basic' <<<"${DELS}" || true)" "1" "the token delete is made with basic auth"
t_expect_eq "$(grep -c 'sudo=wphillipmoore-vergil-user' <<<"${DELS}" || true)" "1" "the token delete carries Sudo: wphillipmoore-vergil-user"
t_expect_eq "$(grep -c 'as=vrg-setup-' <<<"${DELS}" || true)" "1" "the token delete acts as the throwaway administrator"
t_expect_eq "$(grep -c 'Authorization' <<<"${DELS}" || true)" "0" "the token delete never sends an Authorization header, so never the session token"
t_expect_eq "$(count LEAK)" "0" "no password reaches a curl argument, a curl environment or a forgejo argument"
t_expect_test "the generated password is not in the output" -z "$(grep -F 'PW-vrg-setup-' <<<"${T_OUT}" || true)"
t_expect_test "the generated password is not in the call log" -z "$(grep -F 'PW-vrg-setup-' "${T_LOG}" || true)"
t_expect_test "the generated password is in no file under the test's directories" -z "$(grep -rl 'PW-vrg-setup-' "${T_TMP}" || true)"

# --- a token delete the forge refuses (401): exit 1, nothing minted, the file unchanged ---
fresh_agent
BEFORE="$(shasum -a 256 "${TOKFILE}")"
touch "${S}/delete-401"
t_run "${LIBS}; cmd_rotate_agent_token"
t_expect_rc 1 "a token delete the forge refuses with 401 exits 1"
t_expect_out "DELETE /users/wphillipmoore-vergil-user/tokens/" "the refusal names the token's delete"
t_expect_out "HTTP 401" "the refusal names the status"
t_expect_eq "$(count 'generate-access-token -u wphillipmoore-vergil-user')" "0" "a refused delete mints nothing"
t_expect_eq "$(shasum -a 256 "${TOKFILE}")" "${BEFORE}" "a refused delete leaves the token file unchanged"
t_expect_eq "$(forge_fake_tokens wphillipmoore-vergil-user)" "1" "the forge still holds the old token"
t_expect_eq "$(forge_fake_throwaways)" "0" "the throwaway is deleted after a refused delete"
t_expect_log "admin user delete --username vrg-setup-" "a refused delete ends its session with forgejo admin user delete"
rm -f "${S}/delete-401"

# --- a failure midway still deletes the throwaway, and no delete carries a password ---
fresh_agent
BEFORE="$(shasum -a 256 "${TOKFILE}")"
printf 'GET /users/wphillipmoore-vergil-user/tokens\n' >"${S}/fail"
t_run "${LIBS}; cmd_rotate_agent_token"
t_expect_rc 1 "a failed listing exits 1"
t_expect_out "GET /users/wphillipmoore-vergil-user/tokens returned HTTP 500" "the failure names the call and its status"
t_expect_eq "$(forge_fake_throwaways)" "0" "the throwaway is deleted after a failed listing"
t_expect_log "admin user delete --username vrg-setup-" "the throwaway is deleted by forgejo admin user delete on the failure path"
t_expect_test "no account delete carries a password" -z "$(grep 'admin user delete' "${T_LOG}" | grep -F 'PW-' || true)"
t_expect_eq "$(shasum -a 256 "${TOKFILE}")" "${BEFORE}" "a failure before the mint leaves the token file unchanged"
rm -f "${S}/fail"

# --- a failed account deletion makes the rotation exit 1, naming the account ---
fresh_agent
touch "${S}/fail-delete"
t_run "${LIBS}; cmd_rotate_agent_token"
t_expect_rc 1 "a failed account deletion makes the rotation exit 1"
t_expect_out "cannot delete the throwaway administrator vrg-setup-" "the rotation's failed deletion names the account"
rm -f "${S}/fail-delete"

# --- a rotation works with no token file, and with the forge holding no token ---
fresh_agent
rm -f "${TOKFILE}"
t_run "${LIBS}; cmd_rotate_agent_token"
t_expect_rc 0 "a rotation with no token file succeeds"
t_expect_test "the rotation writes the token file" -f "${TOKFILE}"
t_expect_eq "$(stat -f %Lp "${TOKFILE}")" "600" "the rotated token file is mode 0600"
t_expect_eq "$(forge_fake_tokens wphillipmoore-vergil-user)" "1" "the forge holds the new token"
t_expect_eq "$(count 'curl DELETE /users/wphillipmoore-vergil-user/tokens/')" "1" "the forge's old token is deleted"

fresh_agent
t_run "${LIBS}; cmd_revoke_agent_token"
: >"${T_LOG}"
t_run "${LIBS}; cmd_rotate_agent_token"
t_expect_rc 0 "a rotation with the forge holding no token succeeds"
t_expect_eq "$(count 'curl DELETE')" "0" "with no token held, the rotation deletes nothing"
t_expect_eq "$(forge_fake_tokens wphillipmoore-vergil-user)" "1" "the rotation mints the new token"

# --- revoke-agent-token: deleted by the same path, the file removed, nothing minted ---
fresh_agent
OLD="$(cat "${TOKFILE}")"
t_run "${LIBS}; cmd_revoke_agent_token"
t_expect_rc 0 "revoke-agent-token succeeds"
t_expect_test "the token file is removed" ! -e "${TOKFILE}"
t_expect_test "the forge no longer knows the token" ! -e "${S}/tokens/${OLD}"
t_expect_eq "$(forge_fake_tokens wphillipmoore-vergil-user)" "0" "the agent holds no token"
t_expect_eq "$(count 'generate-access-token -u wphillipmoore-vergil-user')" "0" "revoke mints nothing"
t_expect_eq "$(count 'curl DELETE /users/wphillipmoore-vergil-user/tokens/')" "1" "revoke deletes the token by the same path"
t_expect_log "auth=basic sudo=wphillipmoore-vergil-user" "revoke's delete is basic auth with Sudo: wphillipmoore-vergil-user"
t_expect_eq "$(grep 'curl DELETE' "${T_LOG}" | grep -c 'Authorization' || true)" "0" "revoke's delete never sends the session token"
t_expect_eq "$(grep -c . <<<"${T_OUT}")" "1" "revoke prints one line"
t_expect_out "rotate-agent-token" "revoke says the agent VMs need rotate-agent-token"
t_expect_test "revoke leaves no password in its output" -z "$(grep -F 'PW-vrg-setup-' <<<"${T_OUT}" || true)"
t_expect_eq "$(forge_fake_throwaways)" "0" "the throwaway is deleted after the revoke"
t_run "${LIBS}; cmd_revoke_agent_token"
t_expect_rc 0 "a second revoke, with nothing left to delete, succeeds"
t_expect_eq "$(count 'curl DELETE /users/wphillipmoore-vergil-user/tokens/')" "1" "a second revoke deletes nothing"

# --- a failed account deletion makes the revoke exit 1, naming the account ---
fresh_agent
touch "${S}/fail-delete"
t_run "${LIBS}; cmd_revoke_agent_token"
t_expect_rc 1 "a failed account deletion makes the revoke exit 1"
t_expect_out "cannot delete the throwaway administrator vrg-setup-" "the revoke's failed deletion names the account"
rm -f "${S}/fail-delete"

# --- the token commands take no arguments ---
t_run "${LIBS}; cmd_rotate_agent_token extra"
t_expect_rc 2 "rotate-agent-token takes no arguments"
t_run "${LIBS}; cmd_revoke_agent_token extra"
t_expect_rc 2 "revoke-agent-token takes no arguments"

# --- update-agents-units: an existing agents team's units are brought to the configured set. The
# team holds the old set (code, issues, pulls), with the release team and both members, as a live
# forge that ran setup before the actions unit was added holds it. ---
OLD_AGENTS='{"repo.code":"write","repo.issues":"write","repo.pulls":"write"}'
# live_units_forge <agents units> <agents can_create_org_repo>: the live forge with both teams and
# their members and repositories set, so the update's checks have something to hold.
live_units_forge() {
  live_forge
  forge_fake_team home release "${RELEASE_UNITS}" false
  forge_fake_team home agents "$1" "$2"
  mkdir -p "${S}/members" "${S}/repos"
  echo "wphillipmoore" >"${S}/members/$(cat "${S}/teams/home__release")"
  echo "wphillipmoore-vergil-user" >"${S}/members/$(cat "${S}/teams/home__agents")"
  printf 'home/playground\nhome/vergil\n' >"${S}/repos/$(cat "${S}/teams/home__agents")"
}

live_units_forge "${OLD_AGENTS}" false
agents_id="$(cat "${S}/teams/home__agents")"
: >"${T_LOG}"
setup "cmd_update_agents_units --org home"
t_expect_rc 0 "updating the agents team on a live forge exits 0"
t_expect_eq "$(count "curl PATCH /teams/${agents_id} ")" "1" "exactly one PATCH of the agents team is sent"
PATCH_BODY="$(grep -F "curl PATCH /teams/${agents_id} " "${T_LOG}" | sed 's/.*body=//')"
t_expect_eq "${PATCH_BODY}" "{\"name\":\"agents\",\"units_map\":${AGENTS_UNITS}}" "the PATCH body is exactly the team's name and the full new units set"
t_expect_eq "$(grep 'curl PATCH' "${T_LOG}" | grep -c -e 'permission' -e 'includes_all_repositories' -e 'can_create_org_repo' -e 'description' || true)" "0" "the PATCH names no permission, includes_all_repositories, can_create_org_repo or description"
t_expect_test "the forge stores the actions unit on the agents team" -n "$(grep -F '"repo.actions":"write"' "${S}/teams-body/${agents_id}" || true)"
t_expect_eq "$(cat "${S}/members/${agents_id}")" "wphillipmoore-vergil-user" "the agents team's members are unchanged"
t_expect_eq "$(cat "${S}/repos/${agents_id}")" "$(printf 'home/playground\nhome/vergil')" "the agents team's repositories are unchanged"
t_expect_eq "$(cat "${S}/members/$(cat "${S}/teams/home__release")")" "wphillipmoore" "the release team's members are unchanged"
t_expect_eq "$(count 'PUT /teams/')" "0" "no team membership is set"
t_expect_eq "$(count 'POST /orgs/home/teams')" "0" "no team is created"
t_expect_holds "the update says it updated the agents team, with the new units" "updated the team agents in home: it now holds write on the units repo.actions, repo.code, repo.issues, repo.pulls" "${T_OUT}"
t_expect_test "the update reads the members and the repositories before the PATCH" "$(grep -n -F "curl GET /teams/${agents_id}/members?" "${T_LOG}" | head -n1 | cut -d: -f1)" -lt "$(grep -n -F "curl PATCH /teams/${agents_id} " "${T_LOG}" | cut -d: -f1)"
t_expect_log "curl GET /teams/${agents_id}/members?limit=50&page=2" "the members are paged until an empty page"
t_expect_log "curl GET /teams/${agents_id}/repos?limit=50&page=2" "the repositories are paged until an empty page"
t_expect_test "the team is read back after the PATCH" "$(grep -n -F "curl GET /teams/${agents_id} " "${T_LOG}" | tail -n1 | cut -d: -f1)" -gt "$(grep -n -F "curl PATCH /teams/${agents_id} " "${T_LOG}" | cut -d: -f1)"
# the update creates no account but its throwaway administrator, mints no token but that one's, prints no
# password or token, writes no token file, and deletes the throwaway
t_expect_eq "$(count 'admin user create')" "1" "the update creates no account but its throwaway administrator"
t_expect_eq "$(count 'admin user create --username vrg-setup-')" "1" "the one account created is a vrg-setup- throwaway"
t_expect_eq "$(count 'generate-access-token')" "1" "the update mints one token, the throwaway's"
t_expect_eq "$(count 'generate-access-token -u vrg-setup-')" "1" "the one token minted is the throwaway's"
t_expect_lacks "the update prints no password" "PW-" "${T_OUT}"
t_expect_test "the update prints no 40-hex token" -z "$(grep -E '[0-9a-f]{40}' <<<"${T_OUT}" || true)"
t_expect_test "the update writes no token file" ! -e "${TOKFILE}"
t_expect_eq "$(forge_fake_throwaways)" "0" "the update deletes its throwaway administrator"
t_expect_log "admin user delete --username vrg-setup-" "the throwaway is deleted by forgejo admin user delete"

# a second update finds the units in place: no PATCH, and it says nothing was sent
: >"${T_LOG}"
setup "cmd_update_agents_units --org home"
t_expect_rc 0 "a second update exits 0"
t_expect_eq "$(count 'curl PATCH')" "0" "a second update sends no PATCH"
t_expect_holds "a second update says the units are held and nothing was sent" "the team agents in home already holds write on the units repo.actions, repo.code, repo.issues, repo.pulls; nothing sent" "${T_OUT}"
t_expect_eq "$(forge_fake_throwaways)" "0" "a second update deletes its throwaway administrator"

# no agents team: an error naming the team and setup-accounts; nothing is created
live_forge
forge_fake_team home release "${RELEASE_UNITS}" false
: >"${T_LOG}"
setup "cmd_update_agents_units --org home"
t_expect_rc 1 "an update with no agents team exits 1"
t_expect_holds "the refusal names the agents team and setup-accounts" "the team agents does not exist in home; run bin/services setup-accounts --org home first" "${T_OUT}"
t_expect_eq "$(count 'POST /orgs/home/teams')" "0" "an update with no agents team creates no team"
t_expect_eq "$(count 'curl PATCH')" "0" "an update with no agents team sends no PATCH"

# an agents team that may create repositories: an error naming the field; no PATCH
live_units_forge "${OLD_AGENTS}" true
: >"${T_LOG}"
setup "cmd_update_agents_units --org home"
t_expect_rc 1 "an update of a team that may create repositories exits 1"
t_expect_holds "the refusal names can_create_org_repo" "in: can_create_org_repo" "${T_OUT}"
t_expect_eq "$(count 'curl PATCH')" "0" "a team that differs in a field other than units is not patched"

# the forge answers the PATCH 200 but stores nothing: the read-back names units_map
live_units_forge "${OLD_AGENTS}" false
touch "${S}/team-patch-ignored"
: >"${T_LOG}"
setup "cmd_update_agents_units --org home"
t_expect_rc 1 "a PATCH the read-back does not confirm exits 1"
t_expect_holds "the read-back names the team and units_map" "the team agents in home differs from what update-agents-units sent, in: units_map" "${T_OUT}"
t_expect_eq "$(forge_fake_throwaways)" "0" "a failed read-back deletes the throwaway administrator"
rm -f "${S}/team-patch-ignored"

# the PATCH empties the team's members: the member check names members
live_units_forge "${OLD_AGENTS}" false
touch "${S}/team-patch-clobbers-members"
: >"${T_LOG}"
setup "cmd_update_agents_units --org home"
t_expect_rc 1 "a PATCH that changes the members exits 1"
t_expect_holds "the member check names the members of the agents team" "the members of the team agents in home changed during the update" "${T_OUT}"
rm -f "${S}/team-patch-clobbers-members"

# a 500 on the PATCH: exit 1, naming the call; the throwaway is still deleted, and no token is written
live_units_forge "${OLD_AGENTS}" false
printf 'PATCH /teams/\n' >"${S}/fail"
: >"${T_LOG}"
setup "cmd_update_agents_units --org home"
t_expect_rc 1 "a forced 500 on the PATCH exits 1"
t_expect_out "PATCH /teams/${agents_id} returned HTTP 500" "the failure names the PATCH and its status"
t_expect_eq "$(forge_fake_throwaways)" "0" "the throwaway is deleted after a failed PATCH"
t_expect_test "no token file is written after a failed PATCH" ! -e "${TOKFILE}"
rm -f "${S}/fail"

# the command takes no arguments: an extra argument is a usage error, and nothing is called
: >"${T_LOG}"
setup "main update-agents-units extra"
t_expect_rc 2 "update-agents-units with an argument exits 2"
t_expect_out "update-agents-units takes only --org <org>" "the usage error names the command and the flag"
t_expect_eq "$(count 'curl')" "0" "update-agents-units with an argument makes no forge call"

# --- any number of orgs (epic vergil-project/.github#2172 §7.4, "Any number of orgs"): --org repeats,
# each org gets its own organization, teams and agents membership, and the scope probe runs once per org ---
forge_fake_reset
rm -rf "${HOME}/.config/vergil/forge"
setup "cmd_setup_accounts --org vergil-project --org vergil-project-trial"
t_expect_rc 0 "setup creates two orgs from two --org flags"
t_expect_log '{"username":"vergil-project","visibility":"public"}' "the vergil-project org is created public"
t_expect_log '{"username":"vergil-project-trial","visibility":"public"}' "the vergil-project-trial org is created public"
t_expect_eq "$(count 'POST /orgs/vergil-project/teams')" "2" "the vergil-project org gets its release and agents teams"
t_expect_eq "$(count 'POST /orgs/vergil-project-trial/teams')" "2" "the vergil-project-trial org gets its release and agents teams"
for o in vergil-project vergil-project-trial; do
  t_expect_eq "$(cat "${S}/orgs/${o}")" "visibility=public" "${o} is public"
  t_expect_eq "$(cat "${S}/members/$(cat "${S}/teams/${o}__agents")")" "wphillipmoore-vergil-user" "the agent is the only member of the ${o} agents team"
  t_expect_eq "$(cat "${S}/members/$(cat "${S}/teams/${o}__release")")" "wphillipmoore" "the human is the only member of the ${o} release team"
  t_expect_holds "the first run passes the scope check for ${o}" "passed: scope check: the agent token cannot create a repository in the organization ${o} " "${T_OUT}"
done
t_expect_eq "$(count 'curl POST /orgs/vergil-project/repos as=wphillipmoore-vergil-user')" "1" "the scope probe runs once for vergil-project"
t_expect_eq "$(count 'curl POST /orgs/vergil-project-trial/repos as=wphillipmoore-vergil-user')" "1" "the scope probe runs once for vergil-project-trial"
t_expect_eq "$(count 'generate-access-token -u wphillipmoore-vergil-user')" "1" "one agent token serves every org"

: >"${T_LOG}"
setup "cmd_setup_accounts --org vergil-project --org vergil-project-trial"
t_expect_rc 0 "a second multi-org run succeeds"
t_expect_eq "$(count 'POST /admin/users/wphillipmoore/orgs')" "0" "the second run creates no organization"
t_expect_eq "$(count 'PATCH /orgs/')" "0" "the second run changes no organization"
t_expect_eq "$(count 'PATCH /repos/')" "0" "the second run changes no repository"
t_expect_eq "$(count 'curl POST /orgs/vergil-project-trial/repos as=wphillipmoore-vergil-user')" "1" "the second run probes the trial org once"

# no --org: exit 2 naming the flag, before any forge call; a bad or repeated --org is a usage error
for args in "" "--org" "--org 'bad name'" "--org home --org home" "--org home extra"; do
  forge_fake_reset
  rm -rf "${HOME}/.config/vergil/forge"
  setup "cmd_setup_accounts ${args}"
  t_expect_rc 2 "setup-accounts with '${args}' exits 2"
  t_expect_out "--org" "setup-accounts with '${args}' names the flag"
  t_expect_test "setup-accounts with '${args}' makes no forge call" -z "$(grep -E '^(curl|forgejo) ' "${T_LOG}" || true)"
done
forge_fake_reset
setup "cmd_update_agents_units"
t_expect_rc 2 "update-agents-units with no --org exits 2"
t_expect_out "--org" "update-agents-units with no --org names the flag"
t_expect_test "update-agents-units with no --org makes no forge call" -z "$(grep -E '^(curl|forgejo) ' "${T_LOG}" || true)"

# an existing private org is switched to public, the change is named, and it is read back; a public org
# is kept as it is, with no change named
live_forge
echo "visibility=public" >"${S}/orgs/vergil-project"
: >"${T_LOG}"
setup "cmd_setup_accounts --org home --org vergil-project"
t_expect_rc 0 "a private org is switched and a public one kept"
t_expect_holds "the switch is named on its own line" "changed the organization home from private to public" "${T_OUT}"
t_expect_no_out "changed the organization vergil-project" "the public org is not named as changed"
t_expect_holds "the public org is said to exist" "the organization vergil-project exists" "${T_OUT}"
t_expect_eq "$(cat "${S}/orgs/home")" "visibility=public" "the forge holds home public"
t_expect_log 'curl PATCH /orgs/home as=vrg-setup-' "the switch is made through the throwaway administrator"
t_expect_log 'body={"visibility":"public"}' "the switch sends visibility public"
t_expect_eq "$(count 'PATCH /orgs/vergil-project')" "0" "the public org is not patched"
patch_line="$(grep -n -F 'curl PATCH /orgs/home ' "${T_LOG}" | head -n1 | cut -d: -f1)"
read_line="$(grep -n -F 'curl GET /orgs/home ' "${T_LOG}" | tail -n1 | cut -d: -f1)"
t_expect_test "the org is read back after its switch" "${read_line:-0}" -gt "${patch_line:-x}"
: >"${T_LOG}"
setup "cmd_setup_accounts --org home --org vergil-project"
t_expect_rc 0 "a rerun after the switch succeeds"
t_expect_test "a rerun names no organization change" -z "$(grep 'changed the organization' <<<"${T_OUT}" || true)"
t_expect_eq "$(count 'PATCH /orgs/')" "0" "a rerun after the switch sends no PATCH"

# an organization the read-back does not confirm is an error; so is another visibility, which is refused
live_forge
touch "${S}/org-patch-ignored"
setup "cmd_setup_accounts --org home"
t_expect_rc 1 "an organization switch the read-back does not confirm exits 1"
t_expect_holds "the read-back names the organization and the visibility it reads back" "the organization home reads back as private, not public" "${T_OUT}"
t_expect_eq "$(count 'generate-access-token -u wphillipmoore-vergil-user')" "0" "no agent token is minted after a failed organization read-back"
t_expect_eq "$(forge_fake_throwaways)" "0" "the throwaway is deleted after a failed organization read-back"
rm -f "${S}/org-patch-ignored"

live_forge
echo "visibility=limited" >"${S}/orgs/home"
: >"${T_LOG}"
setup "cmd_setup_accounts --org home"
t_expect_rc 1 "an organization with another visibility is refused"
t_expect_holds "the refusal names the visibility" "the organization home is limited" "${T_OUT}"
t_expect_eq "$(count 'PATCH /orgs/')" "0" "no PATCH is sent for another visibility"

# a private repository in an org is switched to public: one line each, read back; a public one is not
# named, and a rerun names nothing
live_forge
mkdir -p "${S}/repo-vis/home"
echo "private=true" >"${S}/repo-vis/home/playground"
echo "private=false" >"${S}/repo-vis/home/already-public"
: >"${T_LOG}"
setup "cmd_setup_accounts --org home"
t_expect_rc 0 "a private repository is switched to public"
t_expect_holds "the switch is named on its own line" "changed the repository home/playground from private to public" "${T_OUT}"
t_expect_no_out "changed the repository home/already-public" "a public repository is not named"
t_expect_eq "$(cat "${S}/repo-vis/home/playground")" "private=false" "the forge holds the repository public"
t_expect_log 'curl PATCH /repos/home/playground as=vrg-setup-' "the repository switch is made through the throwaway administrator"
t_expect_log 'body={"private":false}' "the repository switch sends private false"
t_expect_eq "$(count 'PATCH /repos/home/already-public')" "0" "a public repository is not patched"
rp_line="$(grep -n -F 'curl PATCH /repos/home/playground ' "${T_LOG}" | head -n1 | cut -d: -f1)"
rr_line="$(grep -n -F 'curl GET /repos/home/playground ' "${T_LOG}" | tail -n1 | cut -d: -f1)"
t_expect_test "the repository is read back after its switch" "${rr_line:-0}" -gt "${rp_line:-x}"
: >"${T_LOG}"
setup "cmd_setup_accounts --org home"
t_expect_rc 0 "a rerun after the repository switch succeeds"
t_expect_test "a rerun names no repository change" -z "$(grep 'changed the repository' <<<"${T_OUT}" || true)"
t_expect_eq "$(count 'PATCH /repos/')" "0" "a rerun sends no repository PATCH"

live_forge
mkdir -p "${S}/repo-vis/home"
echo "private=true" >"${S}/repo-vis/home/playground"
touch "${S}/repo-patch-ignored"
setup "cmd_setup_accounts --org home"
t_expect_rc 1 "a repository switch the read-back does not confirm exits 1"
t_expect_holds "the read-back names the repository and the flag it reads back" "the repository home/playground reads back as private, not public" "${T_OUT}"
t_expect_eq "$(forge_fake_throwaways)" "0" "the throwaway is deleted after a failed repository read-back"
rm -f "${S}/repo-patch-ignored"

# update-agents-units --org a --org b: both orgs' agents teams are brought to the set, each read back
live_forge
for o in vergil-project vergil-project-trial; do
  forge_fake_team "${o}" release "${RELEASE_UNITS}" false
  forge_fake_team "${o}" agents "${OLD_AGENTS}" false
done
: >"${T_LOG}"
setup "cmd_update_agents_units --org vergil-project --org vergil-project-trial"
t_expect_rc 0 "update-agents-units updates the agents teams of two orgs"
for o in vergil-project vergil-project-trial; do
  id_o="$(cat "${S}/teams/${o}__agents")"
  t_expect_eq "$(count "curl PATCH /teams/${id_o} ")" "1" "one PATCH of the ${o} agents team"
  t_expect_holds "the update names the ${o} agents team" "updated the team agents in ${o}: it now holds write on the units" "${T_OUT}"
done
t_expect_eq "$(count 'PUT /teams/')" "0" "no membership is set by the two-org update"
t_expect_eq "$(count 'POST /orgs/')" "0" "the two-org update creates no organization or team"

# --- the dispatcher path: a forced API failure after the session opens still deletes the
# throwaway, and the command exits 1. bin/services runs the command, then releases the lock,
# and the release removes the EXIT trap, so the deletion has to happen in main itself. Each
# case runs main as bin/services does, on a fresh forge, with the forced failure in fail.
dispatch() { t_run "${T_LIBS}; source '${T_ROOT}/bin/services'; source '${T_ROOT}/tests/lib/forge-fake.sh'; main $1"; }
dispatch_case() { # <command> <forced failure line>
  forge_fake_reset
  forge_fake_admin forge-admin
  printf '%s\n' "$2" >"${S}/fail"
  dispatch "$1"
  rm -f "${S}/fail"
  t_expect_log "admin user create --username vrg-setup-" "$1: the throwaway is created before the failure"
  t_expect_rc 1 "$1: a forced API failure after the session opens exits 1 through the dispatcher"
  t_expect_eq "$(forge_fake_throwaways)" "0" "$1: no throwaway administrator remains in the forge after the failure"
  t_expect_log "admin user delete --username vrg-setup-" "$1: the throwaway is deleted by forgejo admin user delete through the dispatcher"
}
dispatch_case "setup-accounts --org home" "PUT /teams/"
dispatch_case "setup-accounts --org home" "POST /orgs/home/teams"
t_expect_out "POST /orgs/home/teams returned HTTP 500" "a failed team create names the call and its status"
dispatch_case "setup-accounts --org home" "GET /teams/"
t_expect_test "a failed team read-back names the call and its status" -n "$(grep -E 'GET /teams/[0-9]+ returned HTTP 500' <<<"${T_OUT}" || true)"
dispatch_case "protect-repo --org home playground --require-check spike" "POST /repos/home/playground/branch_protections"
dispatch_case "rotate-agent-token" "GET /users/wphillipmoore-vergil-user/tokens"
dispatch_case "revoke-agent-token" "GET /users/wphillipmoore-vergil-user/tokens"

t_summary

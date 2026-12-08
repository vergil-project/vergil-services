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
TOKFILE="${TOKDIR}/agent-user.token"
LIBS="${T_LIBS}; source '${T_ROOT}/bin/services'; source '${T_ROOT}/tests/lib/forge-fake.sh'"
MISMATCH="the agent token does not match the forge; run bin/services rotate-agent-token"

# setup <snippet>: run the snippet with the setup's libraries loaded.
setup() { t_run "${LIBS}; $1"; }
count() { grep -c -- "$1" "${T_LOG}" || true; }
creates_for() { grep -F -- "admin user create --username $1 " "${T_LOG}" || true; }

# --- a fresh forge (Review focus 4 and the account calls) ---
forge_fake_reset
setup "cmd_setup_accounts"
t_expect_rc 0 "a fresh forge is set up"
t_expect_eq "$(count '^forgejo admin user create --username')" "4" "exactly the three accounts and one throwaway administrator are created"
t_expect_eq "$(grep -F 'admin user create --username ' "${T_LOG}" | grep -cv 'vrg-setup-')" "3" "three of the creates are the named accounts"
t_expect_test "the human account is created without --admin" -z "$(creates_for pmoore | grep -- '--admin' || true)"
t_expect_test "the human account is created with a generated password" -n "$(creates_for pmoore | grep -- '--random-password' || true)"
t_expect_test "the admin account is created with --admin" -n "$(creates_for forge-admin | grep -- ' --admin' || true)"
t_expect_test "the agent account is created without --admin" -z "$(creates_for agent-user | grep -- '--admin' || true)"
t_expect_test "the throwaway administrator is created with --admin" -n "$(grep -F 'admin user create --username vrg-setup-' "${T_LOG}" | grep -- ' --admin' || true)"
t_expect_test "the throwaway's name carries the fixed prefix" -n "$(grep -o 'create --username vrg-setup-[a-z0-9-]*' "${T_LOG}" | head -n1)"
t_expect_test "the agent's password is discarded, never printed" -z "$(grep -F 'PW-agent-user-' <<<"${T_OUT}" || true)"
t_expect_eq "$(grep -c 'PW-pmoore-' <<<"${T_OUT}" || true)" "1" "the human's generated password is printed exactly once"
t_expect_eq "$(grep -c 'PW-forge-admin-' <<<"${T_OUT}" || true)" "1" "the admin's generated password is printed exactly once"
t_expect_test "no throwaway password reaches the output, the log or any file" -z "$(grep -rl 'PW-vrg-setup-' "${T_TMP}" || true)"

t_expect_log "curl POST /admin/users/pmoore/orgs as=vrg-setup-" "the organization is created through the throwaway administrator"
t_expect_log '{"username":"home","visibility":"private"}' "the organization is created private"
t_expect_eq "$(count 'curl POST /orgs/home/teams ')" "2" "exactly two teams are created"
t_expect_log '"permission":"write","includes_all_repositories":true' "the teams have write on every repository"
t_expect_log '"can_create_org_repo":false' "the agents team cannot create repositories"
release_id="$(cat "${S}/teams/home__release" 2>/dev/null || true)"
agents_id="$(cat "${S}/teams/home__agents" 2>/dev/null || true)"
t_expect_test "the release team exists" -n "${release_id}"
t_expect_test "the agents team exists" -n "${agents_id}"
t_expect_eq "$(cat "${S}/members/${release_id}" 2>/dev/null)" "pmoore" "the release team's only member is the human account"
t_expect_eq "$(cat "${S}/members/${agents_id}" 2>/dev/null)" "agent-user" "the agents team's only member is the agent account"
t_expect_eq "$(grep -c 'PUT /teams/' "${T_LOG}" || true)" "2" "two team memberships are set"
t_expect_test "the human account holds nothing but organization ownership and the release team" -z "$(grep -F 'pmoore' "${T_LOG}" | grep -v -e 'admin user create' -e 'GET /users/pmoore ' -e 'POST /admin/users/pmoore/orgs' -e "PUT /teams/${release_id}/members/pmoore" || true)"

t_expect_eq "$(grep -ciE 'curl [A-Z]+ [^ ]*(actions|permissions)' "${T_LOG}" || true)" "0" "no call sets the Actions job token's permissions"
t_expect_eq "$(count 'max_repo_creation')" "1" "one repository limit is set, and it is the agent's"
t_expect_log 'curl PATCH /admin/users/agent-user as=vrg-setup-' "the agent's limit is set through the throwaway administrator"
t_expect_log '"max_repo_creation":0' "the agent's own repository limit is 0"
t_expect_log '"allow_create_organization":false' "the agent may not create organizations"
t_expect_log '"admin":false' "the agent is set not to be a site administrator"
t_expect_eq "$(count 'PATCH /admin/users/pmoore')" "0" "no instance-wide or human limit is set"

t_expect_eq "$(grep -c 'generate-access-token' "${T_LOG}" || true)" "2" "two tokens are minted: the throwaway's and the agent's"
t_expect_eq "$(grep -c 'generate-access-token -u vrg-setup-' "${T_LOG}" || true)" "1" "the one token for an administrator is the throwaway's"
t_expect_eq "$(grep -c 'generate-access-token -u forge-admin' "${T_LOG}" || true)" "0" "no token is minted for the admin account"
t_expect_eq "$(grep -c 'generate-access-token -u pmoore' "${T_LOG}" || true)" "0" "no token is minted for the human account"
t_expect_log "generate-access-token -u agent-user --token-name" "the agent's token is minted for the agent account"
t_expect_log "--scopes write:repository,write:issue,read:user" "the agent's token has the narrow scopes"
t_expect_eq "$(grep -c -- '--expir' "${T_LOG}" || true)" "0" "the minting calls carry no expiry"
t_expect_eq "$(grep -c 'as=forge-admin' "${T_LOG}" || true)" "0" "no call uses the admin account's token"
t_expect_eq "$(grep -c 'as=pmoore' "${T_LOG}" || true)" "0" "no call uses the human account's token"

t_expect_log "curl POST /user/repos as=agent-user" "the agent's repository creation is checked"
t_expect_log "curl POST /orgs/home/repos as=agent-user" "the agent's organization repository creation is checked"
t_expect_log "curl POST /orgs as=agent-user" "the agent's organization creation is checked"
t_expect_test "the token file exists" -f "${TOKFILE}"
t_expect_eq "$(stat -f %Lp "${TOKFILE}")" "600" "the token file is mode 0600"
t_expect_eq "$(stat -f %Lp "${TOKDIR}")" "700" "the token directory is mode 0700"
TOKEN="$(cat "${TOKFILE}")"
t_expect_test "the token file holds the minted 40-hex token" -n "$(grep -E '^[0-9a-f]{40}$' <<<"${TOKEN}" || true)"
t_expect_test "the forge knows the token file's token" -e "${S}/tokens/${TOKEN}"
t_expect_test "the agent token never reaches the log" -z "$(grep -F -- "${TOKEN}" "${T_LOG}" || true)"
t_expect_eq "$(ls "${S}/users" 2>/dev/null | grep -c '^vrg-setup-' || true)" "0" "the throwaway administrator is deleted on the way out"
t_expect_log "admin user delete --username vrg-setup-" "the throwaway is deleted by forgejo admin user delete"

# --- a second run creates nothing and leaves the token file unchanged ---
before="$(shasum -a 256 "${TOKFILE}")"
: >"${T_LOG}"
setup "cmd_setup_accounts"
t_expect_rc 0 "a second run succeeds"
t_expect_eq "$(count '^forgejo admin user create --username')" "1" "the second run creates only its throwaway administrator"
t_expect_eq "$(count 'POST /admin/users/pmoore/orgs')" "0" "the second run does not create the organization again"
t_expect_eq "$(count 'POST /orgs/home/teams')" "0" "the second run creates no team"
t_expect_eq "$(count 'generate-access-token -u agent-user')" "0" "the second run mints no agent token"
t_expect_eq "$(shasum -a 256 "${TOKFILE}")" "${before}" "the second run leaves the token file unchanged"
t_expect_test "the second run prints no password" -z "$(grep 'PW-' <<<"${T_OUT}" || true)"

# --- a token file the forge does not know, or none while the forge holds one (Review focus 9) ---
printf '%s' "0000000000000000000000000000000000000000" >"${TOKFILE}"
chmod 0600 "${TOKFILE}"
before="$(shasum -a 256 "${TOKFILE}")"
: >"${T_LOG}"
setup "cmd_setup_accounts"
t_expect_rc 1 "a token file that does not match the forge exits 1"
t_expect_out "${MISMATCH}" "the mismatch names rotate-agent-token, exactly"
t_expect_eq "$(count 'generate-access-token -u agent-user')" "0" "a mismatch mints nothing"
t_expect_eq "$(shasum -a 256 "${TOKFILE}")" "${before}" "a mismatch leaves the file unchanged"

rm -f "${TOKFILE}"
: >"${T_LOG}"
setup "cmd_setup_accounts"
t_expect_rc 1 "no token file while the forge holds a token exits 1"
t_expect_out "${MISMATCH}" "the missing-file refusal names rotate-agent-token, exactly"
t_expect_eq "$(count 'generate-access-token -u agent-user')" "0" "a missing file while the forge holds a token mints nothing"
t_expect_test "a missing file stays missing" ! -e "${TOKFILE}"

# --- a throwaway administrator left by an earlier run is deleted first ---
forge_fake_reset
rm -rf "${HOME}/.config/vergil/forge"
mkdir -p "${S}/users"
echo "admin=1" >"${S}/users/vrg-setup-leftover-1"
echo "admin=1" >"${S}/users/not-a-throwaway"
setup "cmd_setup_accounts"
t_expect_rc 0 "setup runs over a leftover throwaway administrator"
t_expect_test "the leftover is deleted" ! -e "${S}/users/vrg-setup-leftover-1"
t_expect_test "an administrator without the prefix is left alone" -e "${S}/users/not-a-throwaway"
leftover_line="$(grep -n 'admin user delete --username vrg-setup-leftover-1' "${T_LOG}" | cut -d: -f1)"
create_line="$(grep -n 'admin user create --username vrg-setup-' "${T_LOG}" | cut -d: -f1)"
t_expect_test "the leftover's deletion comes before the new throwaway's creation" "${leftover_line:-x}" -lt "${create_line:-0}"

# --- a forced API failure midway still deletes the throwaway (Review focus 4) ---
forge_fake_reset
rm -rf "${HOME}/.config/vergil/forge"
printf 'PUT /teams/\n' >"${S}/fail"
setup "cmd_setup_accounts"
t_expect_rc 1 "a failed team membership exits 1"
t_expect_out "PUT /teams/" "the failure names the call that failed"
t_expect_out "500" "the failure names the status"
t_expect_test "the throwaway is gone after the failure" -z "$(ls "${S}/users" 2>/dev/null | grep '^vrg-setup-' || true)"
t_expect_log "admin user delete --username vrg-setup-" "the throwaway is deleted by forgejo admin user delete on the failure path"
t_expect_test "no token file is written after the failure" ! -e "${TOKFILE}"
rm -f "${S}/fail"

# --- a stubbed deletion failure makes forge_api_end exit 1, naming the account ---
forge_fake_reset
setup "forge_api_session || exit 8; echo \"NAME=\${FORGE_SESSION_USER}\"; touch '${S}/fail-delete'; forge_api_end; rc=\$?; echo \"RC=\${rc}\"; exit \"\${rc}\""
t_expect_rc 1 "a failed deletion exits 1"
t_expect_out "cannot delete the throwaway administrator vrg-setup-" "the deletion failure names the account"
t_expect_out "RC=1" "forge_api_end returns 1 on a failed deletion"

# --- a rejected limit: a repository created by the agent (201) fails the setup ---
forge_fake_reset
rm -rf "${HOME}/.config/vergil/forge"
touch "${S}/repo-allowed"
setup "cmd_setup_accounts"
t_expect_rc 1 "an agent repository creation that succeeds fails the setup"
t_expect_out "201" "the failure names the status the agent got"
t_expect_test "the throwaway is still deleted after that failure" -z "$(ls "${S}/users" 2>/dev/null | grep '^vrg-setup-' || true)"

t_summary

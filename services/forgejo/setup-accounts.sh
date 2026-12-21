#!/usr/bin/env bash
# services/forgejo/setup-accounts.sh - the forge's accounts, organization, teams, the agent's
# limits and the agent's token (plan task 4; spec §3.2 and §5.3; the record's
# FORGE_CAPABILITIES). A library: bin/services sources it, and it runs no code of its own.
# Every account and team name comes from config_load, never from a literal here; each organization is
# an input, named by --org (epic vergil-project/.github#2172 task 1a). Setup is idempotent: it creates
# nothing that exists. Every API call goes through forge_api,
# under the one throwaway administrator of the run (lib/forge_api.sh), which is deleted on every
# exit.

# The agent token: its name on the forge, its scopes (the narrowest the record's v17 offers that
# cover clone, push, pull requests, issues, merge, commit status and Actions runs), its file's
# directory under $HOME. Its file is <agent user>.token in that directory, mode 0600.
FORGE_AGENT_TOKEN_NAME="vergil-services-agent"
FORGE_AGENT_SCOPES="write:repository,write:issue,read:user"
FORGE_TOKEN_DIR_REL=".config/vergil/forge"
# The name the agent's refusal checks try to create (they must be refused; none is left behind).
FORGE_LIMIT_PROBE="vrg-limit-check"
# The start of the message of a 403 that is the token's scope refusal (routers/api/v1/permissions/
# token_requires_scopes.go:34, "token does not have at least one of required scope(s): ...").
FORGE_SCOPE_REFUSAL="token does not have at least one of required scope(s)"
# The units of each team, as Forgejo 17.0.2's units_map takes them (a team with no units is refused).
# Forgejo sets the team's permission to the lowest mode of its units, so every unit is write.
# The release team updates main (the main rule names it for push and merge), pushes tags and cuts
# releases: code, pulls and releases. Nothing else.
FORGE_RELEASE_UNITS='{"repo.code":"write","repo.pulls":"write","repo.releases":"write"}'
# The agents team writes code and workflows, opens and merges its own pull requests into develop,
# creates and comments on issues, and reads commit status through the code unit: code, issues and
# pulls. It also holds actions at write, so agents read the runs, jobs and logs of the workflows they
# change, and re-run and cancel jobs themselves. Actions at write also lets Forgejo treat the team's
# members as trusted to run workflows of fork pull requests (services/actions/trust.go,
# userCanWriteActionsOnRepo) and to approve runs. Neither the main rule nor tag protection depends on
# the actions unit: the main rule and tag protection name the release team by membership
# (IsUserInTeams), and the push and merge fallbacks check the code unit.
FORGE_AGENTS_UNITS='{"repo.actions":"write","repo.code":"write","repo.issues":"write","repo.pulls":"write"}'
# The id of the team _setup_team last set up. Set by _setup_team, read by _setup_teams.
FORGE_TEAM_ID=""
# The agent token as the run holds it, in memory: the file's, or the one minted. Empty otherwise.
FORGE_AGENT_TOKEN=""

# setup_accounts_run <org>...: the whole setup, in order. The leftover sweep comes first: it deletes the
# earlier throwaway administrators when another administrator exists, and defers the last one.
# forge-admin is then made by the server-side command, so a deferred leftover can be deleted once
# it exists. Only then is the run's own throwaway administrator opened, for the API calls. Each org
# is then set up in turn (its organization, its repositories' visibility, its teams); the agent's
# limits, token and refusal probes are the run's, probed once for each org. Any failure stops it; the
# throwaway is deleted on the way out whether it stops or ends.
setup_accounts_run() {
  local org
  forge_api_leftovers_remove || return 1
  _setup_admin_ensure || return 1
  forge_api_leftovers_delete_deferred || return 1
  forge_api_session || return 1
  _setup_users || return 1
  for org in "$@"; do
    _setup_org "${org}" || return 1
    _setup_org_repos "${org}" || return 1
    _setup_teams "${org}" || return 1
  done
  _setup_agent_limit || return 1
  _setup_agent_token || return 1
  _setup_limit_checks "$@" || return 1
  FORGE_AGENT_TOKEN=""
  forge_api_end
}

# _setup_user_report <name> <show|hide>: report a created account. The generated password is
# printed once when <show> is "show", and dropped otherwise. It is read from FORGE_CREATED_CREDENTIAL.
_setup_user_report() {
  local name="$1" show="$2"
  if [ "${show}" = show ]; then
    echo "the generated password for ${name}, shown once, is: ${FORGE_CREATED_CREDENTIAL}"
  fi
  FORGE_CREATED_CREDENTIAL=""
  echo "created the account ${name}"
}

# _setup_user_ensure <name> <show|hide> <create flags>...: create the account unless it exists.
# The generated password is printed once when <show> is "show", and dropped otherwise.
_setup_user_ensure() {
  local name="$1" show="$2"
  shift 2
  forge_api --ok 200,404 GET "/users/${name}" >/dev/null || return 1
  if [ "${FORGE_API_STATUS}" = 200 ]; then
    echo "the account ${name} exists"
    return 0
  fi
  forge_user_create "${name}" "$@" || return 1
  _setup_user_report "${name}" "${show}"
}

# _setup_admin_ensure: forge-admin, the site administrator for the web UI. It is made before any
# session, by the server-side command with --admin, which needs no token, so the account list is
# read instead of the API. An account that exists must already be an administrator; setup does not
# change it, and an error names it.
_setup_admin_ensure() {
  local rows name admin status="absent"
  rows="$(_forge_user_rows)" || return 1
  while IFS=$'\t' read -r name admin; do
    if [ "${name}" = "${FORGE_ADMIN_USER}" ]; then
      if [ "${admin}" = true ]; then status="admin"; else status="user"; fi
    fi
  done <<<"${rows}"
  case "${status}" in
    admin)
      echo "the account ${FORGE_ADMIN_USER} exists"
      return 0
      ;;
    user)
      err "the account ${FORGE_ADMIN_USER} exists and is not an administrator; setup does not change it"
      return 1
      ;;
  esac
  forge_user_create "${FORGE_ADMIN_USER}" --admin --must-change-password || return 1
  _setup_user_report "${FORGE_ADMIN_USER}" show
}

# _setup_users: the human account and the agent account, which authenticates by token alone, so its
# password is dropped. forge-admin is made by _setup_admin_ensure, before the session.
_setup_users() {
  _setup_user_ensure "${FORGE_HUMAN_USER}" show --must-change-password || return 1
  _setup_user_ensure "${FORGE_AGENT_USER}" hide --must-change-password=false || return 1
}

# _setup_org <org>: the organization, owned by the human account, public (epic vergil-project/.github#2172
# section 7.4: every org is public inside the sealed instance). A missing one is created public. An
# existing private one is switched to public, with its own line, and an existing public one is kept.
# Any other visibility is refused, naming it. A created or switched organization is read back.
_setup_org() {
  local org="$1" visibility
  forge_api --ok 200,404 GET "/orgs/${org}" >/dev/null || return 1
  if [ "${FORGE_API_STATUS}" = 404 ]; then
    forge_api --ok 201 POST "/admin/users/${FORGE_HUMAN_USER}/orgs" \
      "$(printf '{"username":%s,"visibility":"public"}' "$(_json_str "${org}")")" >/dev/null || return 1
    _setup_org_check "${org}" || return 1
    echo "created the organization ${org}"
    return 0
  fi
  visibility="$(printf '%s' "${FORGE_API_BODY}" | _forge_json_value visibility)" || return 1
  case "${visibility}" in
    public)
      echo "the organization ${org} exists"
      ;;
    private)
      forge_api --ok 200 PATCH "/orgs/${org}" '{"visibility":"public"}' >/dev/null || return 1
      _setup_org_check "${org}" || return 1
      echo "changed the organization ${org} from private to public"
      ;;
    *)
      err "the organization ${org} is ${visibility}: setup switches a private organization to public and refuses any other visibility"
      return 1
      ;;
  esac
}

# _setup_org_check <org>: read the organization back, and it must be public.
_setup_org_check() {
  local org="$1" visibility
  forge_api --ok 200 GET "/orgs/${org}" >/dev/null || return 1
  visibility="$(printf '%s' "${FORGE_API_BODY}" | _forge_json_value visibility)" || return 1
  [ "${visibility}" = public ] \
    || { err "the organization ${org} reads back as ${visibility}, not public"; return 1; }
}

# _setup_org_repo_list <org>: one line per repository of the organization, "<full name> <true|false>"
# (its private flag). It pages through GET /orgs/<org>/repos fifty at a time, until an empty page. A
# reply that is not a list, or an element with no full_name or no boolean private, is an error.
_setup_org_repo_list() {
  local org="$1" page=1 got all=""
  while :; do
    [ "${page}" -le 1000 ] || { err "the repositories of ${org} do not end after 1000 pages"; return 1; }
    got="$(forge_api --ok 200 GET "/orgs/${org}/repos?limit=50&page=${page}")" || return 1
    got="$(printf '%s' "${got}" | _forge_py '
import json, sys
data = json.load(sys.stdin)
if not isinstance(data, list):
    sys.exit("services: the forge replied with JSON that is not a list")
for item in data:
    if not isinstance(item, dict) or not isinstance(item.get("full_name"), str) or item["full_name"] == "":
        sys.exit("services: the forge replied with a repository that has no full_name")
    if not isinstance(item.get("private"), bool):
        sys.exit("services: the forge replied with a repository that has no boolean private")
    print(item["full_name"] + " " + ("true" if item["private"] else "false"))
')" || return 1
    [ -n "${got}" ] || break
    all="${all:+${all}$'\n'}${got}"
    page=$((page + 1))
  done
  [ -z "${all}" ] || printf '%s\n' "${all}"
}

# _setup_org_repos <org>: every repository of the organization that is private is switched to public,
# one line each, and read back, so no repository of the organization is private afterwards. A
# repository that is public is left alone, unnamed, and a rerun changes nothing.
_setup_org_repos() {
  local org="$1" list line name priv
  local -a lines=()
  list="$(_setup_org_repo_list "${org}")" || return 1
  [ -z "${list}" ] || mapfile -t lines <<<"${list}"
  for line in "${lines[@]}"; do
    name="${line% *}"
    priv="${line##* }"
    [ "${priv}" = true ] || continue
    forge_api --ok 200 PATCH "/repos/${name}" '{"private":false}' >/dev/null || return 1
    forge_api --ok 200 GET "/repos/${name}" >/dev/null || return 1
    priv="$(printf '%s' "${FORGE_API_BODY}" | _setup_repo_private)" || return 1
    [ "${priv}" = false ] || { err "the repository ${name} reads back as private, not public"; return 1; }
    echo "changed the repository ${name} from private to public"
  done
}

# _setup_repo_private: on stdin, a repository object; print "true" or "false" for its private flag. A
# reply with no boolean private is an error.
_setup_repo_private() {
  _forge_py '
import json, sys
data = json.load(sys.stdin)
if not isinstance(data, dict) or not isinstance(data.get("private"), bool):
    sys.exit("services: the forge replied with a repository that has no boolean private")
print("true" if data["private"] else "false")
'
}

# _setup_units_list: on stdin, a team's reply; print the names of its units, sorted, comma separated.
_setup_units_list() {
  _forge_py '
import json, sys
data = json.load(sys.stdin)
if not isinstance(data, dict) or not isinstance(data.get("units_map"), dict):
    sys.exit("services: the forge replied with a team that has no units_map")
print(", ".join(sorted(data["units_map"])))
'
}

# _setup_team <org> <team> <units JSON> <can_create_org_repo true|false>: the team's id, in FORGE_TEAM_ID.
# The team is created, with write on every repository of the organization and the given units, when
# it does not exist. Either way it is read back and compared with what setup asks. A difference is an
# error naming the team and the fields, and the team is not changed.
_setup_team() {
  local org="$1" team="$2" units="$3" can="$4" reply id expected fields list
  FORGE_TEAM_ID=""
  reply="$(forge_api --ok 200 GET "/orgs/${org}/teams")" || return 1
  id="$(printf '%s' "${reply}" | _forge_json_find name "${team}")" || return 1
  if [ -n "${id}" ]; then
    echo "the team ${team} exists in ${org}"
  else
    reply="$(forge_api --ok 201 POST "/orgs/${org}/teams" \
      "$(printf '{"name":%s,"permission":"write","includes_all_repositories":true,"can_create_org_repo":%s,"units_map":%s}' \
        "$(_json_str "${team}")" "${can}" "${units}")")" || return 1
    id="$(printf '%s' "${reply}" | _forge_json_value id)" || return 1
    echo "created the team ${team} in ${org}"
  fi
  FORGE_TEAM_ID="${id}"
  expected="$(printf '{"permission":"write","includes_all_repositories":true,"can_create_org_repo":%s,"units_map":%s}' \
    "${can}" "${units}")"
  reply="$(forge_api --ok 200 GET "/teams/${id}")" || return 1
  if ! fields="$(printf '%s' "${reply}" | _forge_json_compare "${expected}")"; then
    err "the team ${team} in ${org} differs from what setup asks, in: ${fields//$'\n'/, }"
    return 1
  fi
  list="$(printf '%s' "${reply}" | _setup_units_list)" || return 1
  echo "the team ${team} in ${org} holds write on the units ${list}"
}

# _setup_teams <org>: the team FORGE_RELEASE_TEAM names holds the human account; the team FORGE_AGENTS_TEAM
# names holds the agent account and may not create repositories. Each team is set up and read back,
# each with the units its role needs (the constants above). Each membership is set, and no other account is added.
_setup_teams() {
  local org="$1" release_id agents_id
  _setup_team "${org}" "${FORGE_RELEASE_TEAM}" "${FORGE_RELEASE_UNITS}" false || return 1
  release_id="${FORGE_TEAM_ID}"
  _setup_team "${org}" "${FORGE_AGENTS_TEAM}" "${FORGE_AGENTS_UNITS}" false || return 1
  agents_id="${FORGE_TEAM_ID}"
  forge_api --ok 204 PUT "/teams/${release_id}/members/${FORGE_HUMAN_USER}" >/dev/null || return 1
  forge_api --ok 204 PUT "/teams/${agents_id}/members/${FORGE_AGENT_USER}" >/dev/null || return 1
  echo "the teams ${FORGE_RELEASE_TEAM} and ${FORGE_AGENTS_TEAM} in ${org} hold their members"
}

# _setup_team_list <team id> <members|repos>: the team's members (their logins) or repositories (their
# full names), one per line, sorted. It pages through GET /teams/<id>/<list> fifty at a time, until an
# empty page. A reply that is not a list, or an element without the key, is an error; so is an empty
# value, and a list that never ends.
_setup_team_list() {
  local id="$1" what="$2" key page=1 got all=""
  case "${what}" in
    members) key=login ;;
    repos) key=full_name ;;
    *) err "_setup_team_list: unknown list ${what}"; return 1 ;;
  esac
  while :; do
    [ "${page}" -le 1000 ] || { err "the ${what} of team ${id} do not end after 1000 pages"; return 1; }
    got="$(forge_api --ok 200 GET "/teams/${id}/${what}?limit=50&page=${page}")" || return 1
    got="$(printf '%s' "${got}" | _forge_py '
import json, sys
data = json.load(sys.stdin)
if not isinstance(data, list):
    sys.exit("services: the forge replied with JSON that is not a list")
for item in data:
    if not isinstance(item, dict) or sys.argv[1] not in item:
        sys.exit("services: the forge replied with an element that has no " + sys.argv[1])
    if not isinstance(item[sys.argv[1]], str) or item[sys.argv[1]] == "":
        sys.exit("services: the forge replied with an empty " + sys.argv[1])
    print(item[sys.argv[1]])
' "${key}")" || return 1
    [ -n "${got}" ] || break
    all="${all:+${all}$'\n'}${got}"
    page=$((page + 1))
  done
  if [ -n "${all}" ]; then
    printf '%s\n' "${all}" | LC_ALL=C sort
  fi
}

# setup_agents_units_update <org>...: bring each org's existing agents team's units to FORGE_AGENTS_UNITS,
# the one change the owner makes on a live forge when the constant changes; setup-accounts refuses a team
# whose units differ. It creates nothing: no account, token, organization or team, and it prints no password
# or token. The run's throwaway administrator makes the calls for every org and is deleted on every exit.
# Each team must exist and must already hold write, all repositories and no repository creation, else
# nothing is sent for it. The PATCH carries the team's name and the full units_map only: PATCH /teams/{id}
# replaces the units wholesale, and no other field is sent, so the members, the repositories and
# can_create_org_repo are not touched. The team is read back, and its members and repositories must be the
# ones before. A second run finds the units in place and sends nothing.
setup_agents_units_update() {
  local org
  forge_api_session || return 1
  for org in "$@"; do
    _setup_agents_units_one "${org}" || return 1
  done
  forge_api_end
}

# _setup_agents_units_one <org>: the update of one org's agents team, as setup_agents_units_update describes.
_setup_agents_units_one() {
  local org="$1" team="${FORGE_AGENTS_TEAM}" reply id fixed expected fields list members repos after body
  fixed='{"permission":"write","includes_all_repositories":true,"can_create_org_repo":false}'
  expected="$(printf '{"permission":"write","includes_all_repositories":true,"can_create_org_repo":false,"units_map":%s}' \
    "${FORGE_AGENTS_UNITS}")"
  reply="$(forge_api --ok 200 GET "/orgs/${org}/teams")" || return 1
  id="$(printf '%s' "${reply}" | _forge_json_find name "${team}")" || return 1
  [ -n "${id}" ] || { err "the team ${team} does not exist in ${org}; run bin/services setup-accounts --org ${org} first"; return 1; }
  reply="$(forge_api --ok 200 GET "/teams/${id}")" || return 1
  if ! fields="$(printf '%s' "${reply}" | _forge_json_compare "${fixed}")"; then
    err "the team ${team} in ${org} differs from what setup asks, in: ${fields//$'\n'/, }, apart from its units; nothing was changed"
    return 1
  fi
  if printf '%s' "${reply}" | _forge_json_compare "${expected}" >/dev/null; then
    list="$(printf '%s' "${reply}" | _setup_units_list)" || return 1
    echo "the team ${team} in ${org} already holds write on the units ${list}; nothing sent"
    return 0
  fi
  members="$(_setup_team_list "${id}" members)" || return 1
  repos="$(_setup_team_list "${id}" repos)" || return 1
  body="$(printf '{"name":%s,"units_map":%s}' "$(_json_str "${team}")" "${FORGE_AGENTS_UNITS}")"
  forge_api --ok 200 PATCH "/teams/${id}" "${body}" >/dev/null || return 1
  reply="$(forge_api --ok 200 GET "/teams/${id}")" || return 1
  if ! fields="$(printf '%s' "${reply}" | _forge_json_compare "${expected}")"; then
    err "the team ${team} in ${org} differs from what update-agents-units sent, in: ${fields//$'\n'/, }; its units are not as sent"
    return 1
  fi
  after="$(_setup_team_list "${id}" members)" || return 1
  [ "${after}" = "${members}" ] \
    || { err "the members of the team ${team} in ${org} changed during the update; they must not be changed by it"; return 1; }
  after="$(_setup_team_list "${id}" repos)" || return 1
  [ "${after}" = "${repos}" ] \
    || { err "the repositories of the team ${team} in ${org} changed during the update; they must not be changed by it"; return 1; }
  list="$(printf '%s' "${reply}" | _setup_units_list)" || return 1
  echo "updated the team ${team} in ${org}: it now holds write on the units ${list}"
}

# _setup_agent_row: the agent's limits as the forge's database holds them, one line
# "<max_repo_creation>|<allow_create_organization t|f>|<is_admin t|f>". The API cannot show them: the
# user replies carry neither field (services/convert/user.go toUser; modules/structs/user.go), so the
# read-back is this query in the Postgres container, the table "user" by lower_name. The name goes
# into the SQL only when it matches ^[a-z0-9._-]+$. A missing row, or output that is not one row of
# that shape, is an error; nothing is guessed.
_setup_agent_row() {
  local name="${FORGE_AGENT_USER}" out
  [[ "${name}" =~ ^[a-z0-9._-]+$ ]] \
    || { err "the agent account name '${name}' is not a plain name; setup refuses it before any SQL"; return 1; }
  out="$(printf '%s\n' "SELECT max_repo_creation, allow_create_organization, is_admin FROM \"user\" WHERE lower_name = '${name}';" \
    | forgejo_db_query)" \
    || { err "cannot read the limits of ${name} from the forge's database"; return 1; }
  [ -n "${out}" ] || { err "the forge's database holds no account ${name}; its limits cannot be read"; return 1; }
  [[ "${out}" =~ ^-?[0-9]+\|[tf]\|[tf]$ ]] \
    || { err "the forge's database returned for ${name} other than one row of max_repo_creation|allow_create_organization|is_admin"; return 1; }
  printf '%s\n' "${out}"
}

# _setup_agent_limit: the agent's own repository limit is 0, it may not create organizations, and it
# is not a site administrator. The instance-wide limit is not set. The limits are read back from the
# database first: a row that already reads 0|f|f gets no PATCH. Otherwise the PATCH is sent and the
# row is read back. Any field that differs is an error naming it, with the expected and actual values.
_setup_agent_limit() {
  local row max allow admin mismatch="" allow_word=false admin_word=false
  row="$(_setup_agent_row)" || return 1
  if [ "${row}" = "0|f|f" ]; then
    echo "the account ${FORGE_AGENT_USER} already has its limits; setup sends no PATCH"
  else
    forge_api --ok 200 PATCH "/admin/users/${FORGE_AGENT_USER}" \
      '{"admin":false,"max_repo_creation":0,"allow_create_organization":false}' >/dev/null || return 1
    row="$(_setup_agent_row)" || return 1
  fi
  IFS='|' read -r max allow admin <<<"${row}"
  [ "${max}" = 0 ] || mismatch="${mismatch:+${mismatch}; }max_repo_creation reads back as ${max}, expected 0"
  [ "${allow}" = f ] || mismatch="${mismatch:+${mismatch}; }allow_create_organization reads back as ${allow}, expected f"
  [ "${admin}" = f ] || mismatch="${mismatch:+${mismatch}; }is_admin reads back as ${admin}, expected f"
  if [ -n "${mismatch}" ]; then
    err "the account ${FORGE_AGENT_USER}'s limits differ from what setup sets: ${mismatch}"
    return 1
  fi
  [ "${allow}" = t ] && allow_word=true
  [ "${admin}" = t ] && admin_word=true
  echo "the account ${FORGE_AGENT_USER}'s limits read back: max_repo_creation ${max}, allow_create_organization ${allow_word}, is_admin ${admin_word}"
}

# _setup_token_mismatch: the refusal for a token file the forge does not know, or no file while the
# forge holds a token. Nothing is minted or written.
_setup_token_mismatch() {
  err "the agent token does not match the forge; run bin/services rotate-agent-token"
  return 1
}

# token_file_of <user>: an account's token file, <user>.token in the token directory under $HOME. The
# rename of an account (rename-accounts.sh) names the legacy and the new file with this too.
token_file_of() {
  printf '%s/%s/%s.token\n' "${HOME}" "${FORGE_TOKEN_DIR_REL}" "$1"
}

# agent_token_file: the agent token's file, <agent user>.token in the token directory under $HOME.
agent_token_file() {
  token_file_of "${FORGE_AGENT_USER}"
}

# _agent_token_write <file> <token>: write the token with umask 077. The directory is 0700 and the
# file 0600, both set before the token is written; the file is replaced in one rename.
_agent_token_write() {
  local file="$1" token="$2" dir tmp
  dir="${file%/*}"
  tmp="${file}.new"
  (umask 077 && mkdir -p "${dir}") || { err "cannot make ${dir}"; return 1; }
  chmod 0700 "${dir}" || { err "cannot set ${dir} to mode 0700"; return 1; }
  (umask 077 && printf '%s' "${token}" >"${tmp}") || { err "cannot write ${tmp}"; return 1; }
  chmod 0600 "${tmp}" || { err "cannot set ${tmp} to mode 0600"; return 1; }
  mv -f "${tmp}" "${file}" || { err "cannot move ${tmp} to ${file}"; return 1; }
}

# agent_token_mint <file>: mint the agent's token with the narrow scopes and no expiry (v17 gives
# none), and write it to <file>. Sets FORGE_AGENT_TOKEN. A value that is not a token is refused
# before any file is written. Setup and rotate-agent-token both mint through this.
agent_token_mint() {
  local file="$1" minted
  minted="$(forgejo_exec admin user generate-access-token -u "${FORGE_AGENT_USER}" \
    --token-name "${FORGE_AGENT_TOKEN_NAME}" --scopes "${FORGE_AGENT_SCOPES}" --raw)" \
    || { err "cannot mint the agent token for ${FORGE_AGENT_USER}"; return 1; }
  [[ "${minted}" =~ ^[0-9a-f]{40}$ ]] \
    || { err "the agent token minted for ${FORGE_AGENT_USER} is not a token; no token file was written"; return 1; }
  _agent_token_write "${file}" "${minted}" || return 1
  FORGE_AGENT_TOKEN="${minted}"
}

# _setup_agent_token: the agent's token. With no file and no token on the forge, mint one (with no
# expiry: v17 has none) and write it. Otherwise the file must match the forge: a token of the
# agent's name whose last eight characters are the file's last eight. A mismatch is refused,
# naming rotate-agent-token; nothing is minted.
_setup_agent_token() {
  local file reply summary count token last8
  file="$(agent_token_file)"
  reply="$(forge_api --ok 200 GET "/users/${FORGE_AGENT_USER}/tokens")" || return 1
  if [ -e "${file}" ]; then
    [ -f "${file}" ] || { err "${file} is not a regular file"; return 1; }
    token="$(<"${file}")" || { err "cannot read ${file}"; return 1; }
    [[ "${token}" =~ ^[0-9a-f]{40}$ ]] || _setup_token_mismatch || return 1
    last8="${token: -8}"
    summary="$(printf '%s' "${reply}" | _forge_token_summary "${FORGE_AGENT_TOKEN_NAME}" "${last8}")" || return 1
    if [ "${summary##*$'\n'}" = match ]; then
      FORGE_AGENT_TOKEN="${token}"
      echo "the agent token in ${file} matches the forge"
      return 0
    fi
    _setup_token_mismatch
    return 1
  fi
  summary="$(printf '%s' "${reply}" | _forge_token_summary "${FORGE_AGENT_TOKEN_NAME}" "")" || return 1
  count="${summary%%$'\n'*}"
  if [ "${count}" != 0 ]; then
    _setup_token_mismatch
    return 1
  fi
  agent_token_mint "${file}" || return 1
  echo "minted the agent token and wrote ${file}"
}

# _setup_probe <check> <method> <path> <body> <prefix|exact> <message>: the agent, with its own token,
# makes one call that must be refused with 403, and the 403's message must be the one named: a prefix
# of it (prefix) or all of it (exact). The message names the cause, so a 403 for another reason fails.
# A 201 means the agent was allowed, and may have left a FORGE_LIMIT_PROBE behind. Any other status
# fails naming the check. The call's own error is printed by forge_api; this one names the check.
_setup_probe() {
  local check="$1" method="$2" path="$3" body="$4" mode="$5" want="$6" msg
  FORGE_API_STATUS=""
  if ! forge_api --token "${FORGE_AGENT_TOKEN}" --ok 201,403 "${method}" "${path}" "${body}" >/dev/null; then
    [ -z "${FORGE_API_STATUS}" ] \
      || err "${check} failed: ${method} ${path} returned HTTP ${FORGE_API_STATUS}; expected a 403 refusal"
    return 1
  fi
  if [ "${FORGE_API_STATUS}" = 201 ]; then
    err "${check} failed: the agent was allowed ${method} ${path} (HTTP 201); a ${FORGE_LIMIT_PROBE} may now exist and must be deleted"
    return 1
  fi
  msg="$(printf '%s' "${FORGE_API_BODY}" | _forge_json_value message)" \
    || { err "${check} failed: the 403 from ${method} ${path} has no message to name its cause"; return 1; }
  case "${mode}" in
    prefix)
      case "${msg}" in "${want}"*) return 0 ;; esac
      err "${check} failed: ${method} ${path} returned HTTP 403 with the message '${msg}'; expected a message that starts with '${want}'"
      ;;
    exact)
      [ "${msg}" = "${want}" ] && return 0
      err "${check} failed: ${method} ${path} returned HTTP 403 with the message '${msg}'; expected the message '${want}'"
      ;;
    *) err "_setup_probe: unknown mode ${mode}" ;;
  esac
  return 1
}

# _setup_limit_checks: the agent's refusals, each checked by its cause (Forgejo 17.0.2, the pinned tag).
# The repository limit itself is not checked here: the scope refusal comes first, so only the read-back
# of max_repo_creation (_setup_agent_row) proves it.
#  - POST /user/repos: the route is inside the /user group (routers/api/v1/api.go:689), whose group
#    check tokenRequiresScopes(user) runs before the route's own repository check (api.go:760-761,
#    798). A POST needs write:user (api.go:293-300); the agent token has read:user. The refusal is
#    permissions/token_requires_scopes.go:33-34. The limit is never reached: repo.Create
#    (routers/api/v1/repo/repo.go:306-314) -> CreateUserRepo (repo.go:257) ->
#    services/repository/create.go:201-205 (ErrReachLimitOfRepo, answered as 500 at repo.go:285-290)
#    would run only after the scope check, and it does not run.
#  - POST /orgs/<org>/repos, once for each org: inside the /orgs/{org} group (api.go:1282-1347), whose group check is the
#    organization scope (api.go:1347). The agent token has no organization scope, so the same scope
#    refusal. The handler's team check (repo.go:553-559, "Given user is not allowed to create
#    repository in organization.") is never reached; the team's can_create_org_repo=false is read back
#    by _setup_team (GET /teams/{id}).
#  - POST /orgs: api.go:1280 runs doerCanCreateOrganization() before the organization scope check.
#    permissions/doer_can_create_organization.go:10-14 refuses with the doer's name as the message,
#    when models/user/user.go:305-308 says the doer cannot create an organization (IsAdmin or
#    AllowCreateOrganization). The cause is allow_create_organization, read back by _setup_agent_limit.
# _setup_limit_checks <org>...: the probes run once, and the organization-repository probe once for each org.
_setup_limit_checks() {
  local probe org_probe name org
  probe="$(printf '{"name":%s}' "$(_json_str "${FORGE_LIMIT_PROBE}")")"
  org_probe="$(printf '{"username":%s}' "$(_json_str "${FORGE_LIMIT_PROBE}")")"
  name="scope check: the agent token cannot create a personal repository (POST /user/repos, 403: the token lacks write:user; the repository limit is proved by the read-back)"
  _setup_probe "${name}" POST /user/repos "${probe}" prefix "${FORGE_SCOPE_REFUSAL}" || return 1
  echo "passed: ${name}"
  for org in "$@"; do
    name="scope check: the agent token cannot create a repository in the organization ${org} (POST /orgs/${org}/repos, 403: the token lacks the organization scope; the team's can_create_org_repo=false is proved by the team read-back)"
    _setup_probe "${name}" POST "/orgs/${org}/repos" "${probe}" prefix "${FORGE_SCOPE_REFUSAL}" || return 1
    echo "passed: ${name}"
  done
  name="limit check: the agent cannot create an organization (POST /orgs, 403: allow_create_organization is false)"
  _setup_probe "${name}" POST /orgs "${org_probe}" exact "${FORGE_AGENT_USER}" || return 1
  echo "passed: ${name}"
  echo "the agent's limits and refusals hold: it creates no repository and no organization"
}

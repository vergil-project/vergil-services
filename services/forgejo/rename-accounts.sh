#!/usr/bin/env bash
# services/forgejo/rename-accounts.sh - renames the forge's two fleet accounts in place (issue
# vergil-project/vergil-services#125). A library: bin/services sources it, and it runs no code of its own.
#
# The rename is Forgejo v17's admin rename: POST /api/v1/admin/users/{username}/rename with the body
# {"new_username":"<name>"}, answered 204 (Forgejo v17.0.2: the route is in routers/api/v1/api.go, the
# admin user routes; the handler RenameUser is in routers/api/v1/admin/user.go and calls
# user_service.AdminRenameUser; the options are RenameUserOption in modules/structs/user.go). A
# user is renamed, not replaced: it keeps its ID, and with it its tokens, memberships and repositories.
# No forgejo CLI command renames a user, so the call goes through forge_api, under the run's
# throwaway administrator (cmd_rename_forge_users opens it, as cmd_rotate_agent_token does).
#
# Both pairs (legacy login -> configured name) and the agent's token file are decided before anything
# is renamed, so a refusal changes nothing. The agent's token file follows the agent account: it is
# named from the account (token_file_of), and it moves after the agent's rename, so a rerun after a
# crash between the two completes the move.

# The results of the checks, read by the steps after them. _RENAME_EXISTS and _RENAME_ID are what
# _rename_read last found; _RENAME_ACTION and _RENAME_ID are one pair's decision; the _RENAME_TOKEN_
# globals are the token file's plan; _RENAME_CHANGED is 1 once anything is renamed or moved.
# shellcheck disable=SC2034 # read by the functions below, which shellcheck does not see as a use
_RENAME_EXISTS=0
_RENAME_ID=""
_RENAME_ACTION=""
_RENAME_TOKEN_ACTION=""
_RENAME_TOKEN_OLD=""
_RENAME_TOKEN_NEW=""
_RENAME_CHANGED=0

# _rename_name_ok <name>: a name that goes into a URL path, held to the pattern the other commands take
# (config_load's and _parse_orgs's). Anything else is an error, and nothing is called.
_rename_name_ok() {
  [[ "$1" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]] \
    || { err "rename-forge-users: '$1' is not a plain account name (letters, digits, '.', '_', '-')"; return 1; }
}

# _rename_read <name>: GET /users/<name>, which answers 200 for an account and 404 for none. Sets
# _RENAME_EXISTS to 1 with _RENAME_ID the account's id, or to 0. Any other status is an error (forge_api).
_rename_read() {
  _RENAME_ID=""
  forge_api --ok 200,404 GET "/users/$1" >/dev/null || return 1
  if [ "${FORGE_API_STATUS}" = 404 ]; then
    _RENAME_EXISTS=0
    return 0
  fi
  _RENAME_ID="$(printf '%s' "${FORGE_API_BODY}" | _forge_json_value id)" || return 1
  [[ "${_RENAME_ID}" =~ ^[0-9]+$ ]] || { err "the forge replied with an id for $1 that is not a number"; return 1; }
  _RENAME_EXISTS=1
}

# _rename_check <old> <new>: decide one pair, changing nothing. The legacy login exists and the
# configured name does not: _RENAME_ACTION is rename. The configured name exists and the legacy login
# does not: the rename already happened, _RENAME_ACTION is done, and _RENAME_ID is the account's id.
# Both exist: the target name is taken, a refusal. Neither exists: an error. Each names both names.
_rename_check() {
  local old="$1" new="$2" old_exists old_id new_exists new_id
  [ "${old}" != "${new}" ] \
    || { err "the account ${old} is both the legacy login and the configured name; configure a different name (FORGE_HUMAN_USER or FORGE_AGENT_USER), or leave the default"; return 1; }
  _rename_read "${old}" || return 1
  old_exists="${_RENAME_EXISTS}"
  old_id="${_RENAME_ID}"
  _rename_read "${new}" || return 1
  new_exists="${_RENAME_EXISTS}"
  new_id="${_RENAME_ID}"
  if [ "${old_exists}" = 1 ] && [ "${new_exists}" = 0 ]; then
    _RENAME_ACTION=rename
    _RENAME_ID="${old_id}"
    return 0
  fi
  if [ "${old_exists}" = 0 ] && [ "${new_exists}" = 1 ]; then
    _RENAME_ACTION=done
    _RENAME_ID="${new_id}"
    return 0
  fi
  if [ "${old_exists}" = 1 ]; then
    err "cannot rename ${old} to ${new}: the target name ${new} is taken, since the account ${new} exists as well as ${old}; nothing was renamed"
  else
    err "neither ${old} nor ${new} exists on the forge; nothing was renamed"
  fi
  return 1
}

# _rename_token_plan <legacy agent> <new agent>: decide the agent's token file, changing nothing. Both
# files present is a refusal that names both. The legacy file moves when it alone exists; when only the
# new one exists nothing moves; when neither exists nothing moves and that is said.
_rename_token_plan() {
  local old_file new_file f
  old_file="$(token_file_of "$1")" || return 1
  new_file="$(token_file_of "$2")" || return 1
  if [ -e "${old_file}" ] && [ -e "${new_file}" ]; then
    err "both token files exist, ${old_file} and ${new_file}; nothing was renamed or moved"
    return 1
  fi
  for f in "${old_file}" "${new_file}"; do
    if [ -e "${f}" ] && [ ! -f "${f}" ]; then
      err "${f} is not a regular file; nothing was renamed or moved"
      return 1
    fi
  done
  _RENAME_TOKEN_OLD="${old_file}"
  _RENAME_TOKEN_NEW="${new_file}"
  if [ -e "${old_file}" ]; then
    _RENAME_TOKEN_ACTION=move
  elif [ -e "${new_file}" ]; then
    _RENAME_TOKEN_ACTION=in-place
  else
    _RENAME_TOKEN_ACTION=absent
  fi
}

# _rename_token_apply: carry out the token plan. The move is mv -n, which never overwrites, and it keeps
# the file's mode, since it is a rename within one directory. The result is read back: the legacy file
# gone and the new one a regular file.
_rename_token_apply() {
  case "${_RENAME_TOKEN_ACTION}" in
    move)
      mv -n -- "${_RENAME_TOKEN_OLD}" "${_RENAME_TOKEN_NEW}" \
        || { err "cannot move ${_RENAME_TOKEN_OLD} to ${_RENAME_TOKEN_NEW}"; return 1; }
      [ -f "${_RENAME_TOKEN_NEW}" ] && [ ! -e "${_RENAME_TOKEN_OLD}" ] \
        || { err "the token file did not move: ${_RENAME_TOKEN_OLD} should be gone and ${_RENAME_TOKEN_NEW} should be a file"; return 1; }
      echo "moved the agent token file ${_RENAME_TOKEN_OLD} to ${_RENAME_TOKEN_NEW}"
      _RENAME_CHANGED=1
      ;;
    in-place) echo "the agent token file is ${_RENAME_TOKEN_NEW}; nothing to move" ;;
    absent) echo "no agent token file at ${_RENAME_TOKEN_OLD} or ${_RENAME_TOKEN_NEW}; nothing moved" ;;
    *) err "rename-forge-users: no token file was planned"; return 1 ;;
  esac
}

# _rename_readback <old> <new> <id>: the read-back of a pair. The new name answers 200 with the same id
# the account had, and the old name answers 404. Any difference is an error that names it.
_rename_readback() {
  local old="$1" new="$2" id="$3"
  _rename_read "${new}" || return 1
  [ "${_RENAME_EXISTS}" = 1 ] \
    || { err "after the rename, ${new} does not read back: the forge answers 404 for it (${old} had id ${id})"; return 1; }
  [ "${_RENAME_ID}" = "${id}" ] \
    || { err "after the rename, ${new} reads back with id ${_RENAME_ID}, not the id ${id} that ${old} had"; return 1; }
  _rename_read "${old}" || return 1
  [ "${_RENAME_EXISTS}" = 0 ] \
    || { err "after the rename, ${old} still reads back (id ${_RENAME_ID}); the rename did not move the account"; return 1; }
}

# _rename_apply <old> <new> <action> <id>: carry out one pair's decision. A rename is one POST, which must
# answer 204, then the read-back. A pair already renamed changes nothing and is only read back.
_rename_apply() {
  local old="$1" new="$2" action="$3" id="$4" quoted body
  if [ "${action}" = done ]; then
    echo "${old} is already renamed to ${new}; nothing changed (id ${id})"
    _rename_readback "${old}" "${new}" "${id}" || return 1
    return 0
  fi
  quoted="$(_json_str "${new}")" || return 1
  body="$(printf '{"new_username":%s}' "${quoted}")"
  forge_api --ok 204 POST "/admin/users/${old}/rename" "${body}" >/dev/null || return 1
  _rename_readback "${old}" "${new}" "${id}" || return 1
  echo "renamed ${old} to ${new} (id ${id}); read back"
  _RENAME_CHANGED=1
}

# rename_forge_users_run: the whole rename, in order: the names are checked, then both pairs and the token
# file are decided, and only when all three are sound are the human account, the agent account and the
# agent's token file changed. Every refusal is reported before anything changes. The throwaway
# administrator's session must be open (cmd_rename_forge_users opens it).
rename_forge_users_run() {
  local rc=0 human_action human_id agent_action agent_id
  _RENAME_CHANGED=0
  _rename_name_ok "${FORGE_HUMAN_USER_LEGACY}" || rc=1
  _rename_name_ok "${FORGE_HUMAN_USER}" || rc=1
  _rename_name_ok "${FORGE_AGENT_USER_LEGACY}" || rc=1
  _rename_name_ok "${FORGE_AGENT_USER}" || rc=1
  [ "${rc}" = 0 ] || return 1
  _rename_check "${FORGE_HUMAN_USER_LEGACY}" "${FORGE_HUMAN_USER}" || rc=1
  human_action="${_RENAME_ACTION}"
  human_id="${_RENAME_ID}"
  _rename_check "${FORGE_AGENT_USER_LEGACY}" "${FORGE_AGENT_USER}" || rc=1
  agent_action="${_RENAME_ACTION}"
  agent_id="${_RENAME_ID}"
  _rename_token_plan "${FORGE_AGENT_USER_LEGACY}" "${FORGE_AGENT_USER}" || rc=1
  [ "${rc}" = 0 ] || return 1
  _rename_apply "${FORGE_HUMAN_USER_LEGACY}" "${FORGE_HUMAN_USER}" "${human_action}" "${human_id}" || return 1
  _rename_apply "${FORGE_AGENT_USER_LEGACY}" "${FORGE_AGENT_USER}" "${agent_action}" "${agent_id}" || return 1
  _rename_token_apply || return 1
  if [ "${_RENAME_CHANGED}" = 0 ]; then
    echo "nothing changed: both accounts and the agent token file are already in place"
  fi
}

# cmd_rename_forge_users: rename the forge's two accounts in place, then move the agent's token file. It
# needs the forge up, and takes no arguments: any argument is a usage error, with no call made. The
# run's throwaway administrator is deleted on every exit, by forge_api_end here or by bin/services.
cmd_rename_forge_users() {
  [ "$#" -eq 0 ] || { err "rename-forge-users takes no arguments"; return 2; }
  forge_api_session || return 1
  rename_forge_users_run || return 1
  forge_api_end || return 1
}

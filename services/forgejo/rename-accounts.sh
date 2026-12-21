#!/usr/bin/env bash
# services/forgejo/rename-accounts.sh - renames the forge's two fleet accounts in place (issue
# vergil-project/vergil-services#125, and the redirect handling of #127). A library: bin/services sources
# it, and it runs no code of its own.
#
# The rename is Forgejo v17's admin rename: POST /api/v1/admin/users/{username}/rename with the body
# {"new_username":"<name>"}, answered 204 (Forgejo v17.0.2: the route is in routers/api/v1/api.go, the
# admin user routes; the handler RenameUser is in routers/api/v1/admin/user.go and calls
# user_service.AdminRenameUser; the options are RenameUserOption in modules/structs/user.go). A
# user is renamed, not replaced: it keeps its ID, and with it its tokens, memberships and repositories.
# No forgejo CLI command renames a user, so the call goes through forge_api, under the run's
# throwaway administrator (cmd_rename_forge_users opens it, as cmd_rotate_agent_token does).
#
# The old name after a rename is a redirect, not a 404 (Forgejo v17.0.2): AdminRenameUser records it
# with models/user/redirect.go NewUserRedirect, which maps the old (lowercased) name to the user's ID.
# An API call on the old name finds no user, looks the redirect up (services/context/user.go,
# userAssignment: GetUserByName gives IsErrUserNotExist, then LookupUserRedirect), and calls
# RedirectToUser (services/context/context_response.go): the user is loaded BY ID, and the answer is
# ctx.Redirect(..., http.StatusTemporaryRedirect), a 307 whose Location is the same path under the
# user's CURRENT name. With no redirect left, the answer is 404 (userAssignment's
# ErrUserRedirectNotExist). So GET /users/<old> answers 307 to /users/<new> for a renamed account. A
# 307 carries no ID, so a pair already renamed is checked by its redirect: the Location names the account
# that has the ID the old name had, and a Location that names another account is refused. The redirect
# is never followed (forge_api runs curl without -L), so the 307 is read, never the account it leads to.
#
# Both pairs (legacy login -> configured name) and the agent's token file are decided before anything
# is renamed, so a refusal changes nothing. The agent's token file follows the agent account: it is
# named from the account (token_file_of), and it moves after the agent's rename, so a rerun after a
# crash between the two completes the move. A half-done run (the human renamed, the agent not) is
# completed by a rerun: the human is reported as already renamed, and the agent is renamed.

# The results of the checks, read by the steps after them. _RENAME_STATE, _RENAME_ID and
# _RENAME_REDIRECT_TO are what _rename_read last found. _RENAME_ACTION and _RENAME_ID are one pair's
# decision; the _RENAME_TOKEN_ globals are the token file's plan; _RENAME_CHANGED is 1 once anything is
# renamed or moved.
_RENAME_STATE=""
_RENAME_ID=""
_RENAME_REDIRECT_TO=""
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

# _rename_read <name>: GET /users/<name>, which answers 200 for an account, 307 for a name Forgejo
# redirects (a renamed user's old name) and 404 for none. Sets _RENAME_STATE to user, with _RENAME_ID the
# account's id; to redirect, with _RENAME_REDIRECT_TO the name the redirect leads to (the last path segment
# of the Location, without any query); or to absent. The redirect is read, never followed. Any other status
# is an error (forge_api), and so is a redirect that names no account.
_rename_read() {
  local name="$1" target
  _RENAME_STATE=""
  _RENAME_ID=""
  _RENAME_REDIRECT_TO=""
  forge_api --ok 200,307,404 GET "/users/${name}" >/dev/null || return 1
  case "${FORGE_API_STATUS}" in
    404)
      _RENAME_STATE=absent
      return 0
      ;;
    307)
      target="${FORGE_API_REDIRECT%%\?*}"
      target="${target##*/}"
      [[ "${target}" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]] \
        || { err "the forge redirects ${name} to '${FORGE_API_REDIRECT}', which names no account"; return 1; }
      _RENAME_STATE=redirect
      _RENAME_REDIRECT_TO="${target}"
      return 0
      ;;
  esac
  _RENAME_ID="$(printf '%s' "${FORGE_API_BODY}" | _forge_json_value id)" || return 1
  [[ "${_RENAME_ID}" =~ ^[0-9]+$ ]] || { err "the forge replied with an id for ${name} that is not a number"; return 1; }
  _RENAME_STATE=user
}

# _rename_describe <name> <state> <redirect target>: what a read found, as a refusal's message says it.
_rename_describe() {
  case "$2" in
    user) echo "$1 is an account" ;;
    redirect) echo "$1 is a redirect to $3" ;;
    *) echo "$1 does not exist" ;;
  esac
}

# _rename_check <old> <new>: decide one pair, changing nothing. The decisions, by what the legacy login
# (old) and the configured name (new) read as:
#   account, absent: rename, with _RENAME_ID the legacy account's id.
#   absent, account: already-gone. The legacy name is gone, so there is no read of it to compare the id
#     with, and the output says so; _RENAME_ID is the configured account's id.
#   redirect, account: already-redirect, but only when the redirect leads to <new>. The redirect is
#     resolved by user ID, so a Location that names <new> is the account that had the legacy name's ID:
#     this is the ID check. _RENAME_ID is the configured account's id.
#   anything else is a refusal, naming both names and what each read as, and changes nothing: both
#     accounts (the target name is taken), both absent, a redirect to another name, a configured name that
#     is a redirect, or two redirects.
_rename_check() {
  local old="$1" new="$2" old_state old_id old_target new_state new_id new_target
  [ "${old}" != "${new}" ] \
    || { err "the account ${old} is both the legacy login and the configured name; configure a different name (FORGE_HUMAN_USER or FORGE_AGENT_USER), or leave the default"; return 1; }
  _rename_read "${old}" || return 1
  old_state="${_RENAME_STATE}"
  old_id="${_RENAME_ID}"
  old_target="${_RENAME_REDIRECT_TO}"
  _rename_read "${new}" || return 1
  new_state="${_RENAME_STATE}"
  new_id="${_RENAME_ID}"
  new_target="${_RENAME_REDIRECT_TO}"
  case "${old_state}/${new_state}" in
    user/absent)
      _RENAME_ACTION=rename
      _RENAME_ID="${old_id}"
      return 0
      ;;
    absent/user)
      _RENAME_ACTION=already-gone
      _RENAME_ID="${new_id}"
      return 0
      ;;
    redirect/user)
      # The ID check: the redirect is resolved by user ID, so its Location names the account the legacy
      # name belonged to. Forgejo lowercases names, so the compare ignores case.
      if [ "${old_target,,}" = "${new,,}" ]; then
        _RENAME_ACTION=already-redirect
        _RENAME_ID="${new_id}"
        return 0
      fi
      err "cannot rename ${old} to ${new}: ${old} redirects to ${old_target}, not to ${new}, so ${old} is not the legacy login of ${new}; nothing was renamed"
      return 1
      ;;
    user/user)
      err "cannot rename ${old} to ${new}: the target name ${new} is taken, since the account ${new} exists as well as ${old}; nothing was renamed"
      return 1
      ;;
    absent/absent)
      err "neither ${old} nor ${new} exists on the forge; nothing was renamed"
      return 1
      ;;
    *)
      err "cannot rename ${old} to ${new}: $(_rename_describe "${old}" "${old_state}" "${old_target}") and $(_rename_describe "${new}" "${new_state}" "${new_target}"); nothing was renamed"
      return 1
      ;;
  esac
}

# _rename_token_plan <legacy agent> <new agent>: decide the agent's token file, changing nothing. Both
# files present is a refusal that names both. The legacy file moves when it alone exists; when only the
# new one exists nothing moves; when neither exists nothing moves and that is said. The plan is made
# whether the agent was renamed now or earlier, so a rerun after the rename completes the move.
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
# gone and the new one a regular file. A rerun with the file already moved is in-place, so nothing moves.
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

# _rename_readback <old> <new> <id>: the read-back of a pair, after its rename or when it was already
# renamed. The new name must read as an account with the id the pair had. The old name must read as
# absent (404), or as a redirect to the new name (307, the same ID's redirect). Anything else is an error
# that names it: the old name still an account, or a redirect to another name.
_rename_readback() {
  local old="$1" new="$2" id="$3"
  _rename_read "${new}" || return 1
  [ "${_RENAME_STATE}" = user ] \
    || { err "after the rename, ${new} does not read back as an account: it reads as ${_RENAME_STATE} (${old} had id ${id})"; return 1; }
  [ "${_RENAME_ID}" = "${id}" ] \
    || { err "after the rename, ${new} reads back with id ${_RENAME_ID}, not the id ${id} that ${old} had"; return 1; }
  _rename_read "${old}" || return 1
  case "${_RENAME_STATE}" in
    absent) return 0 ;;
    redirect)
      [ "${_RENAME_REDIRECT_TO,,}" = "${new,,}" ] \
        || { err "after the rename, ${old} redirects to ${_RENAME_REDIRECT_TO}, not to ${new}"; return 1; }
      return 0
      ;;
    *) err "after the rename, ${old} still reads back (id ${_RENAME_ID}); the rename did not move the account"; return 1 ;;
  esac
}

# _rename_apply <old> <new> <action> <id>: carry out one pair's decision. A rename is one POST, which must
# answer 204, then the read-back. An already renamed pair changes nothing and is only read back; the
# output says what the legacy name is now (a redirect, or gone, when its id could not be compared).
_rename_apply() {
  local old="$1" new="$2" action="$3" id="$4" quoted body note
  case "${action}" in
    already-redirect)
      echo "${old} is already renamed to ${new}; nothing changed (id ${id}); the legacy name redirects to ${new}"
      _rename_readback "${old}" "${new}" "${id}" || return 1
      return 0
      ;;
    already-gone)
      echo "${old} is already renamed to ${new}; nothing changed (id ${id}); the legacy name is gone, so its id was not compared"
      _rename_readback "${old}" "${new}" "${id}" || return 1
      return 0
      ;;
    rename) ;;
    *) err "rename-forge-users: no decision was made for ${old}"; return 1 ;;
  esac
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

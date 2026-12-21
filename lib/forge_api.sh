#!/usr/bin/env bash
# lib/forge_api.sh - the forge's API and the one-run throwaway administrator that carries
# every setup call (docs/decisions/0001-bootstrap-spike.md, FORGE_CAPABILITIES, Tokens and
# Decisions 1). Sourced by bin/services after lib/runner.sh. Runs on the Mac under Bash 5 and
# the BSD forms of every tool. The forge is reached through forgejo_exec (lib/forgejo.sh) for
# the admin CLI, and through http://forge.home.arpa:${FORGE_PORT}/api/v1 for the API.
#
# No credential reaches a command line: curl reads its request, with the Authorization header,
# from a config on its stdin (curl -K -), and the config is fed by the printf builtin. A
# password or token lives in a plain shell variable, never exported, for the run only.

# shellcheck disable=SC2034 # the session and reply globals below are read by the other libraries
# and bin/services, which shellcheck cannot see file by file.

# The fixed prefix of every throwaway administrator this CLI makes, so a run can find and
# delete the ones an earlier run left (forge_api_leftovers_remove).
FORGE_SETUP_PREFIX="vrg-setup-"
FORGE_API_EMAIL_DOMAIN="forge.home.arpa"
FORGE_API_TIMEOUT=60
# The open session: the throwaway administrator's name, token and generated password. Empty
# when no session is open. Set before the account is created, so a failure at any later step
# still deletes it.
FORGE_SESSION_USER=""
FORGE_SESSION_TOKEN=""
FORGE_SESSION_CREDENTIAL=""
# The last forge_api call's HTTP status, reply body and redirect URL (the Location the forge gave a
# redirect, empty for any other reply).
FORGE_API_STATUS=""
FORGE_API_BODY=""
FORGE_API_REDIRECT=""
# The password forge_user_create generated, for the caller to read at once.
FORGE_CREATED_CREDENTIAL=""
# The EXIT command the session displaced (lifecycle_lock's unlock), run after the deletion.
FORGE_API_PREV_EXIT=""
# The number of tokens forge_token_delete_all deleted in the last call.
FORGE_TOKENS_DELETED=0
# The earlier throwaway administrators that were the last administrator when the leftover sweep
# ran, so they wait until forge-admin exists (forge_api_leftovers_delete_deferred).
FORGE_LEFTOVERS_DEFERRED=()

# _curl_quote <value>: a value as a curl config string, in double quotes. A backslash or a
# double quote is escaped; a newline is refused, since a config line cannot carry one.
_curl_quote() {
  local v="$1"
  case "${v}" in *$'\n'*) err "a value for curl holds a newline"; return 1 ;; esac
  v="${v//\\/\\\\}"
  v="${v//\"/\\\"}"
  printf '"%s"' "${v}"
}

# _json_str <value>: a value as a JSON string. A value that needs escaping is refused, not
# escaped: the values the CLI sends are plain names and check contexts, validated before.
_json_str() {
  case "$1" in
    *$'\n'* | *$'\t'* | *\"* | *\\*) err "'$1' cannot be sent as a JSON string"; return 1 ;;
  esac
  printf '"%s"' "$1"
}

# _json_list <value>...: a JSON array of strings.
_json_list() {
  local out="" item
  for item in "$@"; do
    out="${out:+${out},}$(_json_str "${item}")" || return 1
  done
  printf '[%s]' "${out}"
}

# _forge_py <script> <args>...: run a short Python script, with the managed interpreter in
# isolated mode, on the arguments. JSON is read and compared in Python, never in Bash.
_forge_py() {
  local py
  py="$(services_python)" || return 1
  "${py}" -I -c "$@"
}

# _forge_json_find <key> <value>: on stdin, a JSON list; print the id of the first element
# whose <key> is <value>, or nothing when none is. A reply that is not a list is an error.
_forge_json_find() {
  _forge_py '
import json, sys
data = json.load(sys.stdin)
if not isinstance(data, list):
    sys.exit("services: the forge replied with JSON that is not a list")
for item in data:
    if isinstance(item, dict) and item.get(sys.argv[1]) == sys.argv[2]:
        print(item["id"])
        break
' "$1" "$2"
}

# _forge_json_value <key>: on stdin, a JSON object; print the value of <key>. A missing key is
# an error, never an empty answer.
_forge_json_value() {
  _forge_py '
import json, sys
data = json.load(sys.stdin)
value = data.get(sys.argv[1]) if isinstance(data, dict) else None
if value is None:
    sys.exit("services: the forge replied without " + sys.argv[1])
print(value)
' "$1"
}

# _forge_json_ids: on stdin, a JSON list of objects, each with an id; print each id on its own line.
# A reply that is not a list, or an element with no id, is an error.
_forge_json_ids() {
  _forge_py '
import json, sys
data = json.load(sys.stdin)
if not isinstance(data, list):
    sys.exit("services: the forge replied with JSON that is not a list")
for item in data:
    if not isinstance(item, dict) or "id" not in item:
        sys.exit("services: the forge replied with a token that has no id")
    print(item["id"])
'
}

# _forge_token_summary <name> <last eight>: on stdin, the forge's token list. Prints the number
# of tokens, then "match" when one has that name and those last eight characters, else "nomatch".
_forge_token_summary() {
  _forge_py '
import json, sys
data = json.load(sys.stdin)
if not isinstance(data, list):
    sys.exit("services: the forge replied with JSON that is not a list")
hit = any(isinstance(t, dict) and t.get("name") == sys.argv[1] and t.get("token_last_eight") == sys.argv[2] for t in data)
print(len(data))
print("match" if hit else "nomatch")
' "$1" "$2"
}

# _forge_json_compare <sent JSON>: on stdin, the reply to a read-back. Prints each field the
# sent object names whose reply differs, and exits 1 when there is one. An empty list sent
# and an absent field in the reply are the same, since the forge omits empty lists.
_forge_json_compare() {
  _forge_py '
import json, sys
sent = json.loads(sys.argv[1])
got = json.load(sys.stdin)
bad = []
for key, value in sent.items():
    found = got.get(key) if isinstance(got, dict) else None
    if value == [] and found is None:
        found = []
    if found != value:
        bad.append(key)
for key in bad:
    print(key)
sys.exit(1 if bad else 0)
' "$1"
}

# forge_api [--ok <list>] [--token <value> | --basic-sudo <user>] <METHOD> <path> [<JSON body>]: one
# call to the API. Prints the reply body on stdout and sets FORGE_API_STATUS, FORGE_API_BODY and
# FORGE_API_REDIRECT (the redirect URL, empty unless the reply is a redirect; reset on every call).
# Redirects are never followed: curl runs without -L, so a 307 comes back as its status, with its
# Location as FORGE_API_REDIRECT. The status must be in --ok (a comma list); with no --ok, any 2xx is
# accepted. Any other status returns 1, naming the method, the path and the status. --token gives the call another token (the agent's,
# for the limit checks); the default is the session's. --basic-sudo <user> makes the call as the
# session's throwaway administrator, with its generated password as basic auth and the header
# Sudo: <user>, and no token at all (the record's deletion of another user's token). Either way the
# request goes to curl on stdin, so no credential is an argument of any process.
forge_api() {
  local ok="" token="" sudo="" method path body="" cfg reply raw status redirect rest data=() auth="" quoted="" url=""
  local secret_body=0 timeout="${FORGE_API_TIMEOUT}" body_line=""
  FORGE_API_REDIRECT=""
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --ok) ok="${2:-}"; shift 2 ;;
      --secret-body) secret_body=1; shift ;;
      --timeout)
        [[ "${2:-}" =~ ^[1-9][0-9]*$ ]] || { err "forge_api: --timeout needs a number of seconds"; return 1; }
        timeout="$2"
        shift 2
        ;;
      --token) token="${2:-}"; shift 2 ;;
      --basic-sudo)
        [ -n "${2:-}" ] || { err "forge_api: --basic-sudo needs a user"; return 1; }
        sudo="$2"
        shift 2
        ;;
      *) break ;;
    esac
  done
  [ "$#" -ge 2 ] || { err "forge_api needs a method and a path"; return 1; }
  method="$1"
  path="$2"
  body="${3:-}"
  case "${method}" in
    GET | POST | PATCH | PUT | DELETE) ;;
    *) err "forge_api: unknown method '${method}'"; return 1 ;;
  esac
  case "${path}" in
    /*) ;;
    *) err "forge_api: path '${path}' does not start with /"; return 1 ;;
  esac
  if [ -n "${sudo}" ]; then
    [ -z "${token}" ] || { err "forge_api: --token and --basic-sudo cannot be given together"; return 1; }
    [ -n "${FORGE_SESSION_USER}" ] && [ -n "${FORGE_SESSION_CREDENTIAL}" ] \
      || { err "forge_api: no throwaway administrator's session is open"; return 1; }
    quoted="$(_curl_quote "${FORGE_SESSION_USER}:${FORGE_SESSION_CREDENTIAL}")" || return 1
    auth="user = ${quoted}"
    quoted="$(_curl_quote "Sudo: ${sudo}")" || return 1
    auth="${auth}"$'\n'"header = ${quoted}"
  else
    [ -n "${token}" ] || token="${FORGE_SESSION_TOKEN}"
    [ -n "${token}" ] || { err "forge_api: no token; a setup session must be open"; return 1; }
    quoted="$(_curl_quote "Authorization: token ${token}")" || return 1
    auth="header = ${quoted}"
  fi
  url="$(_curl_quote "http://forge.home.arpa:${FORGE_PORT}/api/v1${path}")" || return 1
  if [ "${secret_body}" = 1 ] && [ -n "${body}" ]; then
    # The body holds a credential: it goes to curl in its config on stdin, never as an argument.
    quoted="$(_curl_quote "${body}")" || return 1
    body_line="data-binary = ${quoted}"
  fi
  cfg="$(printf 'url = %s\nrequest = "%s"\nmax-time = "%s"\n%s\nheader = "Content-Type: application/json"\n%s' \
    "${url}" "${method}" "${timeout}" "${auth}" "${body_line}")"
  if [ -n "${body}" ] && [ "${secret_body}" = 0 ]; then data=(--data-binary "${body}"); fi
  raw="$(printf '%s\n' "${cfg}" | curl -sS -K - -w '\n%{redirect_url}\n%{http_code}' ${data[@]+"${data[@]}"})" \
    || { err "${method} ${path}: the request to the forge failed"; return 1; }
  # The write-out ends with the body, then the redirect URL line, then the status line. Either of the
  # last two may be empty (no redirect; an empty body), so both are cut off by their newline, and the
  # body is what is left. A reply with fewer than two newlines has no status line and is an error.
  [[ "${raw}" == *$'\n'*$'\n'* ]] || { err "${method} ${path}: the forge's reply had no status line"; return 1; }
  status="${raw##*$'\n'}"
  rest="${raw%$'\n'*}"
  redirect="${rest##*$'\n'}"
  reply="${rest%$'\n'*}"
  FORGE_API_STATUS="${status}"
  FORGE_API_REDIRECT="${redirect}"
  FORGE_API_BODY="${reply}"
  if [ -n "${ok}" ]; then
    case ",${ok}," in
      *",${status},"*) ;;
      *) err "${method} ${path} returned HTTP ${status}; expected ${ok}"; return 1 ;;
    esac
  else
    case "${status}" in
      2??) ;;
      *) err "${method} ${path} returned HTTP ${status}"; return 1 ;;
    esac
  fi
  printf '%s\n' "${reply}"
}

# forge_user_create <name> [<forgejo create flags>...]: create an account with a generated
# password. The output must be exactly the two lines forgejo admin user create prints with
# --random-password (Forgejo v17.0.2, cmd/admin_user_create.go), in this order: the generated
# password line, then the "New user" line that names the account. The password is read from the
# first line into FORGE_CREATED_CREDENTIAL, for the caller to print or drop; it is never printed
# here. Any other output is an error that names only the line that is missing or unexpected. The
# output itself is never shown, since it carries the password.
forge_user_create() {
  local name="$1" out line created pw_re="^generated random password is '([^']{16,})'$" n
  local -a lines=()
  shift
  FORGE_CREATED_CREDENTIAL=""
  out="$(forgejo_exec admin user create --username "${name}" --email "${name}@${FORGE_API_EMAIL_DOMAIN}" \
    --random-password --random-password-length 32 "$@")" \
    || { err "forgejo admin user create ${name} failed"; return 1; }
  while IFS= read -r line; do
    lines+=("${line}")
  done <<<"${out}"
  n="${#lines[@]}"
  created="New user '${name}' has been successfully created!"
  [ "${n}" -le 2 ] || { err "forgejo admin user create ${name} printed an unexpected extra line; no password was read"; return 1; }
  if [ "${n}" -eq 2 ] && [ "${lines[0]}" = "${created}" ] && [[ "${lines[1]}" =~ ${pw_re} ]]; then
    err "forgejo admin user create ${name} printed the 'New user' line before the generated password line; no password was read"
    return 1
  fi
  { [ "${n}" -ge 1 ] && [[ "${lines[0]}" =~ ${pw_re} ]]; } \
    || { err "forgejo admin user create ${name} did not print the generated password line; no password was read"; return 1; }
  [ "${n}" -eq 2 ] || { err "forgejo admin user create ${name} did not print the 'New user' line; no password was read"; return 1; }
  [ "${lines[1]}" = "${created}" ] \
    || { err "forgejo admin user create ${name} printed an unexpected second line, not the 'New user' line for ${name}; no password was read"; return 1; }
  FORGE_CREATED_CREDENTIAL="${BASH_REMATCH[1]}"
}

# _forge_api_arm_exit: make the session's cleanup run on every exit. The EXIT command already
# set (lifecycle_lock's unlock, in bin/services) is kept and run after the deletion; INT and TERM
# exit, so the EXIT command runs for them too.
_forge_api_arm_exit() {
  local prev
  prev="$(trap -p EXIT)"
  # A second session in the same process finds this handler armed already, and keeps the
  # command the first session displaced; the handler must never run itself.
  if [[ "${prev}" != *"'_forge_api_on_exit' EXIT" ]]; then
    FORGE_API_PREV_EXIT=""
    if [ -n "${prev}" ]; then
      prev="${prev#trap -- }"
      prev="${prev% EXIT}"
      eval "FORGE_API_PREV_EXIT=${prev}" || { err "cannot read the EXIT trap already set"; return 1; }
    fi
  fi
  trap '_forge_api_on_exit' EXIT
  trap 'exit 130' INT
  trap 'exit 143' TERM
}

# _forge_api_on_exit: delete the open session's account, then run the EXIT command it displaced.
# A failed deletion makes the exit status 1 and says which account it is.
_forge_api_on_exit() {
  local rc=$?
  forge_api_end || rc=1
  if [ -n "${FORGE_API_PREV_EXIT}" ]; then
    eval "${FORGE_API_PREV_EXIT}"
  fi
  exit "${rc}"
}

# forge_api_session: open a session with one throwaway administrator: create it with a
# generated password, mint its token (the only token a setup run mints for an administrator),
# and arm the cleanup. The token goes to FORGE_SESSION_TOKEN; the password to
# FORGE_SESSION_CREDENTIAL. Returns 1, after deleting the account, on any failure.
forge_api_session() {
  local name tok
  [ -z "${FORGE_SESSION_USER}" ] || { err "a throwaway administrator's session is already open"; return 1; }
  name="${FORGE_SETUP_PREFIX}$$-${RANDOM}${RANDOM}"
  _forge_api_arm_exit || return 1
  FORGE_SESSION_USER="${name}"
  if ! forge_user_create "${name}" --admin --must-change-password=false; then
    forge_api_end
    return 1
  fi
  FORGE_SESSION_CREDENTIAL="${FORGE_CREATED_CREDENTIAL}"
  FORGE_CREATED_CREDENTIAL=""
  tok="$(forgejo_exec admin user generate-access-token -u "${name}" --token-name "${FORGE_SETUP_PREFIX}token" --scopes all --raw)" \
    || { err "cannot mint the token of the throwaway administrator ${name}"; forge_api_end; return 1; }
  [[ "${tok}" =~ ^[0-9a-f]{40}$ ]] \
    || { err "the token minted for the throwaway administrator ${name} is not a token"; forge_api_end; return 1; }
  FORGE_SESSION_TOKEN="${tok}"
}

# forge_api_end: delete the open session's account, which removes its token. Idempotent: with no
# session open it does nothing. A failed deletion returns 1, naming the account, so the
# operator deletes it by hand; the session is closed either way.
forge_api_end() {
  local name="${FORGE_SESSION_USER}"
  [ -n "${name}" ] || return 0
  FORGE_SESSION_USER=""
  FORGE_SESSION_TOKEN=""
  FORGE_SESSION_CREDENTIAL=""
  if ! forgejo_exec admin user delete --username "${name}" >/dev/null; then
    err "cannot delete the throwaway administrator ${name}; rerun bin/services setup-accounts, which removes leftover vrg-setup-* accounts once another administrator exists, or delete ${name} by hand with forgejo admin user delete --username ${name} while another administrator exists"
    return 1
  fi
}

# _forge_user_rows: the forge's accounts, read from the admin user list's table. One line per
# account: its name, a tab, then true or false for IsAdmin. The header must be the table's own
# (ID Username Email IsActive IsAdmin 2FA) and every row must carry all six columns. Anything else
# is an error, and no account is printed. Nothing is changed here.
_forge_user_rows() {
  local table line first=1
  table="$(forgejo_exec admin user list)" \
    || { err "forgejo admin user list failed; no account was checked"; return 1; }
  while IFS= read -r line; do
    if [ "${first}" = 1 ]; then
      [[ "${line}" =~ ^ID[[:space:]]+Username[[:space:]]+Email[[:space:]]+IsActive[[:space:]]+IsAdmin[[:space:]]+2FA[[:space:]]*$ ]] \
        || { err "forgejo admin user list printed a header that is not ID, Username, Email, IsActive, IsAdmin and 2FA; no account was checked"; return 1; }
      first=0
      continue
    fi
    [ -n "${line}" ] || continue
    [[ "${line}" =~ ^[0-9]+[[:space:]]+([^[:space:]]+)[[:space:]]+[^[:space:]]+[[:space:]]+(true|false)[[:space:]]+(true|false)[[:space:]]+(true|false)[[:space:]]*$ ]] \
      || { err "forgejo admin user list printed a row that is not an ID, Username, Email, IsActive, IsAdmin and 2FA row; no account was checked"; return 1; }
    printf '%s\t%s\n' "${BASH_REMATCH[1]}" "${BASH_REMATCH[3]}"
  done <<<"${table}"
  [ "${first}" = 0 ] || { err "forgejo admin user list printed no header; no account was checked"; return 1; }
}

# forge_api_leftovers_delete <name>...: delete each named earlier throwaway administrator. A failed
# deletion is an error that names the account and the hint to take.
forge_api_leftovers_delete() {
  local name
  for name in "$@"; do
    forgejo_exec admin user delete --username "${name}" >/dev/null \
      || { err "cannot delete the earlier throwaway administrator ${name}; rerun bin/services setup-accounts, which removes leftover vrg-setup-* accounts once another administrator exists, or delete ${name} by hand with forgejo admin user delete --username ${name} while another administrator exists"; return 1; }
    echo "deleted the throwaway administrator ${name} that an earlier run left"
  done
}

# forge_api_leftovers_remove: find the throwaway administrators an earlier run left (the accounts
# named with FORGE_SETUP_PREFIX). When another administrator exists, delete them now. When none
# does, a leftover is the last administrator and the forge refuses to delete it, so it is deferred:
# its name goes to FORGE_LEFTOVERS_DEFERRED, and forge_api_leftovers_delete_deferred deletes it once
# forge-admin exists. An account list that does not parse is an error, and nothing is deleted.
forge_api_leftovers_remove() {
  local rows name admin other=0
  local -a names=()
  FORGE_LEFTOVERS_DEFERRED=()
  rows="$(_forge_user_rows)" || return 1
  while IFS=$'\t' read -r name admin; do
    [ -n "${name}" ] || continue
    case "${name}" in
      "${FORGE_SETUP_PREFIX}"*) names+=("${name}") ;;
      *)
        if [ "${admin}" = true ]; then other=1; fi
        ;;
    esac
  done <<<"${rows}"
  [ "${#names[@]}" -gt 0 ] || return 0
  if [ "${other}" = 1 ]; then
    forge_api_leftovers_delete "${names[@]}"
    return
  fi
  for name in "${names[@]}"; do
    echo "the earlier throwaway administrator ${name} is the last administrator; it is removed once ${FORGE_ADMIN_USER} exists"
  done
  FORGE_LEFTOVERS_DEFERRED=("${names[@]}")
}

# forge_api_leftovers_delete_deferred: delete the leftovers forge_api_leftovers_remove deferred. It
# runs once forge-admin, another administrator, exists. With none deferred it does nothing.
forge_api_leftovers_delete_deferred() {
  [ "${#FORGE_LEFTOVERS_DEFERRED[@]}" -gt 0 ] || return 0
  forge_api_leftovers_delete "${FORGE_LEFTOVERS_DEFERRED[@]}" || return 1
  FORGE_LEFTOVERS_DEFERRED=()
}

# forge_token_delete_all <user>: delete every token <user> holds. This is the one token-deletion
# path the token commands share, separate from forge_api_end, which deletes the throwaway account.
# The listing uses the session's token (the record's list call). Each DELETE is basic auth with the
# throwaway administrator's generated password plus Sudo: <user>, and never the session's token: the
# record shows a site admin's token is refused for a delete, even with Sudo. Each delete must answer
# 204. The list is read again afterwards and must then be empty. FORGE_TOKENS_DELETED is the count.
forge_token_delete_all() {
  local user="$1" reply ids id left
  FORGE_TOKENS_DELETED=0
  reply="$(forge_api --ok 200 GET "/users/${user}/tokens")" || return 1
  ids="$(printf '%s' "${reply}" | _forge_json_ids)" || return 1
  while IFS= read -r id; do
    [ -n "${id}" ] || continue
    forge_api --basic-sudo "${user}" --ok 204 DELETE "/users/${user}/tokens/${id}" >/dev/null || return 1
    FORGE_TOKENS_DELETED=$((FORGE_TOKENS_DELETED + 1))
  done <<<"${ids}"
  reply="$(forge_api --ok 200 GET "/users/${user}/tokens")" || return 1
  left="$(printf '%s' "${reply}" | _forge_json_ids)" || return 1
  [ -z "${left}" ] || { err "${user} still holds tokens after the deletes (ids: ${left//$'\n'/, })"; return 1; }
}

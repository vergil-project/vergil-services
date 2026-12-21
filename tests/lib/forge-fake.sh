#!/usr/bin/env bash
# tests/lib/forge-fake.sh - a fake Forgejo for the account and protection checks.
#
# forge_fake_install (after t_init) puts a curl stub on PATH. It accepts only the form the
# CLI uses, `curl -sS -K - -w '\n%{redirect_url}\n%{http_code}' [--data-binary BODY]`, reads the request
# from the config on stdin, and answers from the state directory $T_STATE/forge. Its reply is the body,
# then the redirect URL line (empty unless the reply is a redirect), then the status line; a reply with
# no redirect has an empty middle line, as curl's write-out does. The fake
# forgejo_exec, which the checks source after bin/services so it overrides the real one,
# answers the `forgejo admin user ...` calls the same way. Each call is logged to $T_LOG with
# its method, path, the user it acts as, auth=token|basic, sudo=<name>, the header NAMES and
# the body: never a token, never an Authorization value, never a password. The fake prints a
# password on `create --random-password`, and that output is for the caller only; the fake
# keeps only its SHA-256, so a basic-auth call is checked against it and no file holds it.
# A basic-auth call (`user = "<name>:<password>"` in the config) is accepted only for a site
# administrator whose password hashes to the stored value. A token with `Sudo:` is refused,
# as the record shows (401). Any password that reaches a curl argument, the curl environment
# or a forgejo argument is logged as LEAK and refused.
#
# State, under $T_STATE/forge:
#   users/<name>          the account; "admin=0" or "admin=1", "pwsha=<SHA-256>" when generated, and "id=<n>",
#                         the account's numeric id: assigned when the account is created (or, for a file a check
#                         writes by hand, on its first GET /users/<name>) and kept by a rename
#   redirects/<old>       the redirect Forgejo keeps from a renamed user's old name: the new name, as a line. A
#                         rename writes it (and removes redirects/<new>). GET /users/<old> answers 307 with
#                         Location http://forge.home.arpa:3000/api/v1/users/<new> and a small JSON body, only
#                         when users/<old> is absent: a user of that name is always answered first. Forgejo 17
#                         resolves the redirect by user ID (services/context/user.go, context_response.go).
#                         forge_fake_reset clears it with the rest of the state.
#   tokens/<token>        "<user>|<token name>|<id>", one per token
#   orgs/<name>           the organization; "visibility=<v>"
#   repo-vis/<org>/<repo> a repository of the organization; "private=<true|false>" (GET /orgs/<org>/repos
#                         lists them, GET and PATCH /repos/<org>/<repo> read and set the flag)
#   teams/<org>__<name>   the team's id
#   teams-body/<id>       the team object the forge holds: permission, includes_all_repositories,
#                         can_create_org_repo and units_map (what GET /teams/<id> answers)
#   members/<id>          one member per line (GET /teams/<id>/members answers them as {"login"})
#   repos/<id>            one repository full name per line (GET /teams/<id>/repos answers {"full_name"})
#   limits/<user>         max_repo_creation, once PATCH has set it (absent: the database default, -1)
#   org-create/<user>     allow_create_organization, "true" or "false", once PATCH has set it (absent: true)
#   bp/<repo>/<branch>    a stored branch protection body; tp/<repo>/<id>, a tag protection
#   counter               the last id handed out
# Knobs, files a check creates to force a case:
#   fail                  lines "METHOD /path-prefix"; a matching call answers 500
#   tamper                a sed expression applied to every protection GET (a read-back that differs)
#   team-tamper           a sed expression applied to every GET /teams/<id> reply (a read-back that differs)
#   team-patch-ignored    PATCH /teams/<id> answers 200 but stores nothing (a read-back that differs)
#   team-patch-clobbers-members
#                         PATCH /teams/<id> empties the team's members/<id> file (the member check fails)
#   fail-delete           every `admin user delete` fails
#   org-patch-ignored     PATCH /orgs/<org> answers 200 but stores nothing (a read-back differs)
#   repo-patch-ignored    PATCH /repos/<org>/<repo> answers 200 but stores nothing (a read-back differs)
#   repo-allowed          the three refusal probes answer 201 (the agent is allowed: a check must fail)
#   limit-ignored         PATCH /admin/users/<user> answers 200 but stores no limit (a read-back differs)
#   rename-ignored        POST /admin/users/<user>/rename answers 204 but moves nothing (a read-back differs)
#   rename-keeps-old      POST /admin/users/<user>/rename answers 204 and copies the account, so the old name still
#                         reads as a user (a read-back differs)
#   rename-redirect-to    POST /admin/users/<user>/rename leaves the old name's redirect to the name in this file
#                         (the read-back differs when that is not the new name)
#   limit-as-403          POST /user/repos answers 403 with a limit message, not the scope refusal
#   db-fail               forgejo_db_query fails (psql answers an error)
#   db-malformed          forgejo_db_query prints a line that is not a limits row
#   delete-401            every DELETE of a token answers 401 (the forge refuses the delete)
#   create-output         the output of `admin user create --random-password`: real (the default),
#                         extra, missing-second, wrong-name or reordered (see forge_fake_create_output)
#   list-output           the output of `admin user list`: real (the default), bad-header or bad-row
#
# Like the real forge, `admin user delete` refuses to delete the last administrator (exit 1).

# forge_fake_install: write the curl stub, and the directories the fake keeps.
forge_fake_install() {
  mkdir -p "${T_STATE}/forge"
  t_stub curl <<'EOF'
S="${T_STATE}/forge"
[ "${1:-}" = "-sS" ] && [ "${2:-}" = "-K" ] && [ "${3:-}" = "-" ] \
  || { echo "curl stub: the CLI must call curl -sS -K -; got: $*" >&2; exit 64; }
case "$*" in *PW-*) echo "LEAK curl argv" >>"${T_LOG}"; echo "curl stub: a password is in argv" >&2; exit 64 ;; esac
if env | grep -q 'PW-'; then echo "LEAK curl env" >>"${T_LOG}"; echo "curl stub: a password is in the environment" >&2; exit 64; fi
shift 3
body=""
while [ "$#" -gt 0 ]; do
  case "$1" in
    -w)
      [ "${2:-}" = '\n%{redirect_url}\n%{http_code}' ] || { echo "curl stub: unexpected -w $2" >&2; exit 64; }
      shift 2
      ;;
    --data-binary) body="$2"; shift 2 ;;
    *) echo "curl stub: unexpected argument $1" >&2; exit 64 ;;
  esac
done
method="" url="" token="" headers="" basic="" sudo=""
unq() { local v="$1"; v="${v//\\\"/\"}"; v="${v//\\\\/\\}"; printf '%s' "${v}"; }
while IFS= read -r line; do
  key="${line%%=*}"; key="${key% }"
  val="${line#*= \"}"; val="${val%\"}"
  case "${key}" in
    url) url="$(unq "${val}")" ;;
    request) method="$(unq "${val}")" ;;
    header)
      h="$(unq "${val}")"
      headers="${headers} ${h%%:*}"
      case "${h}" in
        "Authorization: token "*) token="${h#Authorization: token }" ;;
        "Sudo: "*) sudo="${h#Sudo: }" ;;
      esac
      ;;
    user) basic="$(unq "${val}")" ;;
    max-time) ;;
    data-binary) body="$(unq "${val}")" ;;
    *) echo "curl stub: unexpected config key ${key}" >&2; exit 64 ;;
  esac
done
path="${url#*/api/v1}"
user="" mode=token
if [ -n "${basic}" ]; then
  mode=basic
  bname="${basic%%:*}"; bpw="${basic#*:}"
  if [ -e "${S}/users/${bname}" ] && [ "$(sed -n 's/^admin=//p' "${S}/users/${bname}")" = 1 ] \
    && [ "$(printf '%s' "${bpw}" | shasum -a 256 | cut -c1-64)" = "$(sed -n 's/^pwsha=//p' "${S}/users/${bname}")" ]; then
    user="${bname}"
  fi
elif [ -n "${token}" ] && [ -e "${S}/tokens/${token}" ]; then
  user="$(cut -d'|' -f1 "${S}/tokens/${token}")"
fi
logbody="$(printf '%s' "${body}" | sed 's/"auth_token":"[^"]*"/"auth_token":"<redacted>"/')"
echo "curl ${method} ${path} as=${user:-none} auth=${mode} sudo=${sudo:-none} headers=${headers# } body=${logbody}" >>"${T_LOG}"
# respond <body> <status> [<redirect URL>]: the reply in curl's write-out shape, body, redirect line, status.
respond() { printf '%s\n%s\n%s' "$1" "${3:-}" "$2"; exit 0; }
[ -n "${user}" ] || respond '{"message":"invalid token"}' 401
[ "${mode}" = token ] && [ -n "${sudo}" ] && respond '{"message":"auth method not allowed"}' 401
if [ -e "${S}/fail" ]; then
  while IFS= read -r f; do
    [[ "${method} ${path}" == "${f}"* ]] && respond '{"message":"forced failure"}' 500
  done <"${S}/fail"
fi
next_id() {
  local n; n="$(cat "${S}/counter" 2>/dev/null || echo 0)"; n=$((n + 1))
  echo "${n}" >"${S}/counter"; echo "${n}"
}
jstr() { printf '%s' "${body}" | sed -n "s/.*\"$1\":\"\([^\"]*\)\".*/\1/p"; }
case "${method} ${path}" in
  "GET /users/"*"/tokens")
    n="${path#/users/}"; n="${n%/tokens}"; list=""
    for f in "${S}"/tokens/*; do
      [ -e "${f}" ] || continue
      [ "$(cut -d'|' -f1 "${f}")" = "${n}" ] || continue
      tok="$(basename "${f}")"
      list="${list:+${list},}{\"id\":$(cut -d'|' -f3 "${f}"),\"name\":\"$(cut -d'|' -f2 "${f}")\",\"token_last_eight\":\"${tok: -8}\"}"
    done
    respond "[${list}]" 200
    ;;
  "GET /users/"*)
    n="${path#/users/}"
    if [ -e "${S}/users/${n}" ]; then
      pl=false
      [ -e "${S}/prohibit/${n}" ] && pl=true
      uid="$(sed -n 's/^id=//p' "${S}/users/${n}")"
      if [ -z "${uid}" ]; then uid="$(next_id)"; echo "id=${uid}" >>"${S}/users/${n}"; fi
      respond "{\"id\":${uid},\"login\":\"${n}\",\"prohibit_login\":${pl}}" 200
    fi
    if [ -e "${S}/redirects/${n}" ]; then
      respond '{"message":"user has been redirected"}' 307 "http://forge.home.arpa:3000/api/v1/users/$(cat "${S}/redirects/${n}")"
    fi
    respond '{"message":"user does not exist"}' 404
    ;;
  # POST /admin/users/<old>/rename, Forgejo v17's admin rename (routers/api/v1/admin/user.go RenameUser):
  # 204 on success, 422 when new_username is missing or taken, 404 for no such user. The rename moves what
  # the account owns in this state: its file (the id, the admin flag, the password hash), its tokens, its
  # limits, its organization-creation right and its prohibit flag, and each team member line that names it.
  # The id stays with the account, as Forgejo keeps it.
  "POST /admin/users/"*"/rename")
    o="${path#/admin/users/}"; o="${o%/rename}"
    new="$(jstr new_username)"
    [ -n "${new}" ] || respond '{"message":"new_username is required"}' 422
    [ -e "${S}/users/${o}" ] || respond '{"message":"user does not exist"}' 404
    if [ -e "${S}/users/${new}" ]; then respond '{"message":"username already exists"}' 422; fi
    [ ! -e "${S}/rename-ignored" ] || respond "" 204
    if [ -e "${S}/rename-keeps-old" ]; then
      cp "${S}/users/${o}" "${S}/users/${new}"
      respond "" 204
    fi
    mv "${S}/users/${o}" "${S}/users/${new}"
    # Forgejo keeps the old name as a redirect to the account's ID (models/user/redirect.go,
    # NewUserRedirect), and the new name is a user now, so any redirect of the new name goes.
    mkdir -p "${S}/redirects"
    printf '%s\n' "$(cat "${S}/rename-redirect-to" 2>/dev/null || echo "${new}")" >"${S}/redirects/${o}"
    rm -f "${S}/redirects/${new}"
    for f in "${S}"/tokens/*; do
      [ -e "${f}" ] || continue
      if [ "$(cut -d'|' -f1 "${f}")" = "${o}" ]; then
        printf '%s|%s|%s\n' "${new}" "$(cut -d'|' -f2 "${f}")" "$(cut -d'|' -f3 "${f}")" >"${f}"
      fi
    done
    for d in limits org-create prohibit; do
      if [ -e "${S}/${d}/${o}" ]; then mv "${S}/${d}/${o}" "${S}/${d}/${new}"; fi
    done
    for f in "${S}"/members/*; do
      [ -e "${f}" ] || continue
      if grep -qxF "${o}" "${f}"; then
        sed "s/^${o}\$/${new}/" "${f}" >"${f}.tmp" && mv "${f}.tmp" "${f}"
      fi
    done
    respond "" 204
    ;;
  "POST /admin/users/"*"/orgs")
    o="$(jstr username)"
    if [ -e "${S}/orgs/${o}" ]; then respond '{"message":"exists"}' 422; fi
    mkdir -p "${S}/orgs"
    printf 'visibility=%s\n' "$(jstr visibility)" >"${S}/orgs/${o}"
    respond "{\"username\":\"${o}\",\"visibility\":\"$(jstr visibility)\"}" 201
    ;;
  "GET /orgs/"*"/teams")
    o="${path#/orgs/}"; o="${o%/teams}"; list=""
    for f in "${S}"/teams/"${o}"__*; do
      [ -e "${f}" ] || continue
      name="${f##*__}"
      list="${list:+${list},}{\"id\":$(cat "${f}"),\"name\":\"${name}\"}"
    done
    respond "[${list}]" 200
    ;;
  "POST /orgs/"*"/teams")
    # Forgejo 17.0.2 needs the team's units: without a non-empty units_map it answers 500. With
    # units_map, it sets the team's permission to the lowest mode that is not none, and ignores
    # the permission sent.
    o="${path#/orgs/}"; o="${o%/teams}"
    name="$(jstr name)"
    units="$(printf '%s' "${body}" | sed -n 's/.*"units_map":\({[^}]*}\).*/\1/p')"
    if [ -z "${units}" ] || [ "${units}" = "{}" ]; then
      respond '{"message":"getTeamUnits: units permission should not be empty"}' 500
    fi
    if [ -e "${S}/teams/${o}__${name}" ]; then respond '{"message":"exists"}' 422; fi
    can="$(printf '%s' "${body}" | sed -n 's/.*"can_create_org_repo":\([a-z]*\).*/\1/p')"
    perm=""; rank=9
    for m in $(printf '%s' "${units}" | grep -o ':"[a-z]*"' | tr -d ':"'); do
      case "${m}" in read) r=1 ;; write) r=2 ;; admin) r=3 ;; *) continue ;; esac
      if [ "${r}" -lt "${rank}" ]; then rank="${r}"; perm="${m}"; fi
    done
    mkdir -p "${S}/teams" "${S}/teams-body"
    id="$(next_id)"; echo "${id}" >"${S}/teams/${o}__${name}"
    printf '{"id":%s,"name":"%s","permission":"%s","includes_all_repositories":true,"can_create_org_repo":%s,"units_map":%s}' \
      "${id}" "${name}" "${perm:-none}" "${can:-false}" "${units}" >"${S}/teams-body/${id}"
    respond "$(cat "${S}/teams-body/${id}")" 201
    ;;
  # PATCH /teams/<id> replaces the team's units_map wholesale, as Forgejo 17.0.2 does
  # (routers/api/v1/org/team.go EditTeam, models/org_team.go UpdateTeam). Nothing else is recomputed.
  "PATCH /teams/"*)
    id="${path#/teams/}"
    [ -e "${S}/teams-body/${id}" ] || respond '{"message":"team does not exist"}' 404
    if [ -e "${S}/team-patch-clobbers-members" ]; then
      mkdir -p "${S}/members"; : >"${S}/members/${id}"
    fi
    if [ ! -e "${S}/team-patch-ignored" ]; then
      units="$(printf '%s' "${body}" | sed -n 's/.*"units_map":\({[^}]*}\).*/\1/p')"
      [ -n "${units}" ] || respond '{"message":"no units_map"}' 422
      old="$(cat "${S}/teams-body/${id}")"
      pre="${old%%\"units_map\":*}"
      printf '%s"units_map":%s}' "${pre}" "${units}" >"${S}/teams-body/${id}"
    fi
    respond "$(cat "${S}/teams-body/${id}")" 200
    ;;
  # The members and the repositories of a team, one page of each: page 1 holds every line of the
  # file, and page 2 onward is empty, as the real pages end. An absent file is an empty team.
  "GET /teams/"*"/members"*)
    rest="${path%%\?*}"; id="${rest#/teams/}"; id="${id%/members}"
    page="$(printf '%s' "${path}" | sed -n 's/.*[?&]page=\([0-9]*\).*/\1/p')"
    list=""
    if [ "${page:-1}" = 1 ] && [ -e "${S}/members/${id}" ]; then
      while IFS= read -r m; do
        [ -n "${m}" ] || continue
        list="${list:+${list},}{\"login\":\"${m}\"}"
      done <"${S}/members/${id}"
    fi
    respond "[${list}]" 200
    ;;
  "GET /teams/"*"/repos"*)
    rest="${path%%\?*}"; id="${rest#/teams/}"; id="${id%/repos}"
    page="$(printf '%s' "${path}" | sed -n 's/.*[?&]page=\([0-9]*\).*/\1/p')"
    list=""
    if [ "${page:-1}" = 1 ] && [ -e "${S}/repos/${id}" ]; then
      while IFS= read -r r; do
        [ -n "${r}" ] || continue
        list="${list:+${list},}{\"full_name\":\"${r}\"}"
      done <"${S}/repos/${id}"
    fi
    respond "[${list}]" 200
    ;;
  "GET /teams/"*)
    id="${path#/teams/}"
    if [ -e "${S}/teams-body/${id}" ]; then
      out="$(cat "${S}/teams-body/${id}")"
      [ -e "${S}/team-tamper" ] && out="$(printf '%s' "${out}" | sed -e "$(cat "${S}/team-tamper")")"
      respond "${out}" 200
    fi
    respond '{"message":"team does not exist"}' 404
    ;;
  # GET /orgs/<org>/repos: one page of the organization's repositories (page 1 holds them, page 2 onward
  # is empty, as the real pages end), from the state's repo-vis/<org>/<repo> files ("private=<bool>").
  "GET /orgs/"*"/repos"*)
    rest="${path%%\?*}"; o="${rest#/orgs/}"; o="${o%/repos}"
    page="$(printf '%s' "${path}" | sed -n 's/.*[?&]page=\([0-9]*\).*/\1/p')"
    list=""
    if [ "${page:-1}" = 1 ]; then
      for f in "${S}/repo-vis/${o}"/*; do
        [ -e "${f}" ] || continue
        list="${list:+${list},}{\"full_name\":\"${o}/$(basename "${f}")\",\"private\":$(sed -n 's/^private=//p' "${f}")}"
      done
    fi
    respond "[${list}]" 200
    ;;
  # PATCH /orgs/<org> sets the visibility the body names, unless org-patch-ignored (a read-back differs).
  "PATCH /orgs/"*)
    o="${path#/orgs/}"
    [ -e "${S}/orgs/${o}" ] || respond '{"message":"org does not exist"}' 404
    if [ ! -e "${S}/org-patch-ignored" ]; then
      printf 'visibility=%s\n' "$(printf '%s' "${body}" | sed -n 's/.*"visibility":"\([^"]*\)".*/\1/p')" >"${S}/orgs/${o}"
    fi
    respond "{\"username\":\"${o}\",$(sed 's/visibility=\(.*\)/"visibility":"\1"/' "${S}/orgs/${o}")}" 200
    ;;
  "GET /orgs/"*)
    o="${path#/orgs/}"
    if [ -e "${S}/orgs/${o}" ]; then respond "{\"username\":\"${o}\",$(cat "${S}/orgs/${o}" | sed 's/visibility=\(.*\)/"visibility":"\1"/')}" 200; fi
    respond '{"message":"org does not exist"}' 404
    ;;
  "DELETE /users/"*"/tokens/"*)
    rest="${path#/users/}"; n="${rest%%/tokens/*}"; id="${rest##*/tokens/}"
    [ -e "${S}/delete-401" ] && respond '{"message":"auth method not allowed"}' 401
    [ "${mode}" = basic ] && [ "${sudo}" = "${n}" ] || respond '{"message":"auth method not allowed"}' 401
    for f in "${S}"/tokens/*; do
      [ -e "${f}" ] || continue
      if [ "$(cut -d'|' -f1 "${f}")" = "${n}" ] && [ "$(cut -d'|' -f3 "${f}")" = "${id}" ]; then
        rm -f "${f}"
        respond "" 204
      fi
    done
    respond '{"message":"token does not exist"}' 404
    ;;
  "PUT /teams/"*"/members/"*)
    rest="${path#/teams/}"; id="${rest%%/*}"; u="${rest##*/}"
    mkdir -p "${S}/members"
    grep -qxF "${u}" "${S}/members/${id}" 2>/dev/null || echo "${u}" >>"${S}/members/${id}"
    respond "" 204
    ;;
  "PATCH /admin/users/"*)
    n="${path#/admin/users/}"
    [ -e "${S}/users/${n}" ] || respond '{"message":"no user"}' 404
    if [ ! -e "${S}/limit-ignored" ]; then
      mkdir -p "${S}/limits" "${S}/org-create"
      m="$(printf '%s' "${body}" | sed -n 's/.*"max_repo_creation":\([0-9]*\).*/\1/p')"
      [ -z "${m}" ] || echo "${m}" >"${S}/limits/${n}"
      pl="$(printf '%s' "${body}" | sed -n 's/.*"prohibit_login":\([a-z]*\).*/\1/p')"
      mkdir -p "${S}/prohibit"
      [ "${pl}" != true ] || : >"${S}/prohibit/${n}"
      [ "${pl}" != false ] || rm -f "${S}/prohibit/${n}"
      a="$(printf '%s' "${body}" | sed -n 's/.*"allow_create_organization":\([a-z]*\).*/\1/p')"
      [ -z "${a}" ] || echo "${a}" >"${S}/org-create/${n}"
    fi
    respond "{\"login\":\"${n}\"}" 200
    ;;
  # The agent's token holds read:user, write:repository and write:issue, so the real forge refuses
  # a POST to /user/repos and to /orgs/<org>/repos with the scope refusal, before any limit is read
  # (routers/api/v1/permissions/token_requires_scopes.go:34). With the limit-as-403 switch, the
  # repository route answers 403 with a limit message instead, which the scope check must refuse.
  "POST /user/repos")
    if [ -e "${S}/repo-allowed" ]; then respond '{"name":"repo"}' 201; fi
    if [ -e "${S}/limit-as-403" ]; then
      respond '{"message":"user has reached maximum limit of repositories [limit: 0]"}' 403
    fi
    respond '{"message":"token does not have at least one of required scope(s): [write:user]"}' 403
    ;;
  "POST /orgs/"*"/repos")
    if [ -e "${S}/repo-allowed" ]; then respond '{"name":"repo"}' 201; fi
    respond '{"message":"token does not have at least one of required scope(s): [write:organization]"}' 403
    ;;
  "POST /orgs")
    if [ -e "${S}/repo-allowed" ]; then respond '{"username":"org"}' 201; fi
    # Forgejo answers 403 with the doer's name as the message when the doer may not create an
    # organization (permissions/doer_can_create_organization.go:12): not an administrator and
    # allow_create_organization is false.
    if [ "$(sed -n 's/^admin=//p' "${S}/users/${user}" 2>/dev/null)" != 1 ] \
      && [ "$(cat "${S}/org-create/${user}" 2>/dev/null || echo true)" = false ]; then
      respond "{\"message\":\"${user}\"}" 403
    fi
    respond '{"username":"org"}' 201
    ;;
  # POST /repos/migrate: only migrator may run it. The repository is created (repo-vis/<org>/<repo>); the
  # token it was sent is kept in $S/migrate-token for a check to compare (the log redacts it). The task
  # row Forgejo may leave (task-after-migrate: the row's status) goes to $S/db/task as
  # "<id>|0|<status>|<owner>|<repo>". The migrate-fail switch answers 500. The migrate-timeout switch does
  # everything above and then never answers: curl gives up with 28 and nothing on stdout, as the client's
  # timeout does. The migrate-timeout-none switch gives up the same way before anything is made.
  "POST /repos/migrate")
    [ "${user}" = migrator ] || respond '{"message":"only migrator runs a migration"}' 403
    [ ! -e "${S}/migrate-fail" ] || respond '{"message":"the migration failed"}' 500
    mo="$(jstr repo_owner)"; mn="$(jstr repo_name)"
    [ ! -e "${S}/repo-vis/${mo}/${mn}" ] || respond '{"message":"repository exists"}' 409
    [ ! -e "${S}/migrate-timeout-none" ] || { echo "curl: (28) Operation timed out after 7200004 milliseconds with 0 bytes received" >&2; exit 28; }
    mkdir -p "${S}/repo-vis/${mo}" "${S}/db"
    printf 'private=false\n' >"${S}/repo-vis/${mo}/${mn}"
    printf '%s' "$(jstr auth_token)" >"${S}/migrate-token"
    if [ -e "${S}/task-after-migrate" ]; then
      printf '%s|0|%s|%s|%s\n' "$(next_id)" "$(cat "${S}/task-after-migrate")" "${mo}" "${mn}" >>"${S}/db/task"
    fi
    [ ! -e "${S}/migrate-timeout" ] || { echo "curl: (28) Operation timed out after 7200004 milliseconds with 0 bytes received" >&2; exit 28; }
    respond "{\"full_name\":\"${mo}/${mn}\"}" 201
    ;;
  "POST /repos/"*"/branch_protections")
    repo="${path#/repos/}"; repo="${repo%%/branch_protections}"; repo="${repo#*/}"
    b="$(jstr rule_name)"
    if [ -e "${S}/bp/${repo}/${b}" ]; then respond '{"message":"exists"}' 422; fi
    mkdir -p "${S}/bp/${repo}"; printf '%s' "${body}" >"${S}/bp/${repo}/${b}"
    respond "${body}" 201
    ;;
  "PATCH /repos/"*"/branch_protections/"*)
    repo="${path#/repos/}"; repo="${repo#*/}"; repo="${repo%%/branch_protections/*}"
    b="${path##*/branch_protections/}"
    [ -e "${S}/bp/${repo}/${b}" ] || respond '{"message":"no rule"}' 404
    printf '%s' "${body}" >"${S}/bp/${repo}/${b}"
    respond "${body}" 200
    ;;
  "GET /repos/"*"/branch_protections/"*)
    repo="${path#/repos/}"; repo="${repo#*/}"; repo="${repo%%/branch_protections/*}"
    b="${path##*/branch_protections/}"
    if [ -e "${S}/bp/${repo}/${b}" ]; then
      out="$(cat "${S}/bp/${repo}/${b}")"
      [ -e "${S}/tamper" ] && out="$(printf '%s' "${out}" | sed -e "$(cat "${S}/tamper")")"
      respond "${out}" 200
    fi
    respond '{"message":"no rule"}' 404
    ;;
  "GET /repos/"*"/tag_protections")
    repo="${path#/repos/}"; repo="${repo#*/}"; repo="${repo%/tag_protections}"; list=""
    for f in "${S}/tp/${repo}"/*; do
      [ -e "${f}" ] || continue
      list="${list:+${list},}$(cat "${f}")"
    done
    respond "[${list}]" 200
    ;;
  "POST /repos/"*"/tag_protections")
    repo="${path#/repos/}"; repo="${repo#*/}"; repo="${repo%/tag_protections}"
    id="$(next_id)"; mkdir -p "${S}/tp/${repo}"
    stored="{\"id\":${id},${body#\{}"
    printf '%s' "${stored}" >"${S}/tp/${repo}/${id}"
    respond "${stored}" 201
    ;;
  "PATCH /repos/"*"/tag_protections/"*)
    repo="${path#/repos/}"; repo="${repo#*/}"; repo="${repo%%/tag_protections/*}"
    id="${path##*/}"
    [ -e "${S}/tp/${repo}/${id}" ] || respond '{"message":"no tag rule"}' 404
    stored="{\"id\":${id},${body#\{}"
    printf '%s' "${stored}" >"${S}/tp/${repo}/${id}"
    respond "${stored}" 200
    ;;
  "GET /repos/"*"/tag_protections/"*)
    repo="${path#/repos/}"; repo="${repo#*/}"; repo="${repo%%/tag_protections/*}"
    id="${path##*/}"
    if [ -e "${S}/tp/${repo}/${id}" ]; then
      out="$(cat "${S}/tp/${repo}/${id}")"
      [ -e "${S}/tamper" ] && out="$(printf '%s' "${out}" | sed -e "$(cat "${S}/tamper")")"
      respond "${out}" 200
    fi
    respond '{"message":"no tag rule"}' 404
    ;;
  # GET and PATCH /repos/<org>/<repo>: the repository's private flag, from repo-vis/<org>/<repo>. A PATCH
  # stores the flag the body names, unless repo-patch-ignored (a read-back differs).
  "GET /repos/"*)
    rest="${path#/repos/}"
    if [ -e "${S}/repo-vis/${rest}" ]; then
      respond "{\"full_name\":\"${rest}\",\"private\":$(sed -n 's/^private=//p' "${S}/repo-vis/${rest}")}" 200
    fi
    respond '{"message":"repo does not exist"}' 404
    ;;
  "PATCH /repos/"*)
    rest="${path#/repos/}"
    [ -e "${S}/repo-vis/${rest}" ] || respond '{"message":"repo does not exist"}' 404
    if [ ! -e "${S}/repo-patch-ignored" ]; then
      printf 'private=%s\n' "$(printf '%s' "${body}" | sed -n 's/.*"private":\([a-z]*\).*/\1/p')" >"${S}/repo-vis/${rest}"
    fi
    respond "{\"full_name\":\"${rest}\",\"private\":$(sed -n 's/^private=//p' "${S}/repo-vis/${rest}")}" 200
    ;;
  *)
    echo "curl stub: no route for ${method} ${path}" >>"${T_LOG}"
    respond '{"message":"no route"}' 404
    ;;
esac
EOF
}

# forge_fake_admin <name>: an administrator the forge already holds, as a setup run leaves it.
forge_fake_admin() {
  mkdir -p "${T_STATE}/forge/users"
  echo "admin=1" >"${T_STATE}/forge/users/$1"
}

# forge_fake_team <org> <name> <units_map JSON> <can_create_org_repo true|false>: a team the forge
# already holds, as an earlier run left it: its id, and the stored object that GET /teams/<id>
# answers. Its permission is write, as Forgejo derives it from units_map when every unit is write.
forge_fake_team() {
  local org="$1" name="$2" units="$3" can="$4" id
  mkdir -p "${T_STATE}/forge/teams" "${T_STATE}/forge/teams-body"
  id="$(cat "${T_STATE}/forge/counter" 2>/dev/null || echo 0)"; id=$((id + 1))
  echo "${id}" >"${T_STATE}/forge/counter"
  echo "${id}" >"${T_STATE}/forge/teams/${org}__${name}"
  printf '{"id":%s,"name":"%s","permission":"write","includes_all_repositories":true,"can_create_org_repo":%s,"units_map":%s}' \
    "${id}" "${name}" "${can}" "${units}" >"${T_STATE}/forge/teams-body/${id}"
}

# forge_fake_create_output <name> <password> <mode>: the output of `admin user create
# --random-password`. The real output is two lines: the generated password line, then the
# "New user" line. The other modes are the refusals: extra, missing-second (the old single
# line), wrong-name (the second line names another account) and reordered.
forge_fake_create_output() {
  local name="$1" pw="$2" mode="$3" pwline created
  pwline="generated random password is '${pw}'"
  created="New user '${name}' has been successfully created!"
  case "${mode}" in
    real) printf '%s\n%s\n' "${pwline}" "${created}" ;;
    extra) printf '%s\n%s\n%s\n' "${pwline}" "${created}" "SECRET-EXTRA-MARKER" ;;
    missing-second) printf '%s\n' "${pwline}" ;;
    wrong-name) printf '%s\n%s\n' "${pwline}" "New user 'someone-else' has been successfully created!" ;;
    reordered) printf '%s\n%s\n' "${created}" "${pwline}" ;;
    *) echo "fake: unknown create-output ${mode}" >&2; return 64 ;;
  esac
}

# forge_fake_throwaways: the number of throwaway administrators the fake forge holds.
forge_fake_throwaways() {
  local f n=0
  for f in "${T_STATE}/forge/users"/vrg-setup-*; do
    [ -e "${f}" ] && n=$((n + 1))
  done
  echo "${n}"
}

# forge_fake_tokens <user>: the number of tokens the fake forge holds for that user.
forge_fake_tokens() {
  local f n=0
  for f in "${T_STATE}/forge/tokens"/*; do
    [ -e "${f}" ] && [ "$(cut -d'|' -f1 "${f}")" = "$1" ] && n=$((n + 1))
  done
  echo "${n}"
}

# forge_fake_reset: an empty forge, a clean log, and no token file from an earlier run.
forge_fake_reset() {
  rm -rf "${T_STATE}/forge" "${HOME}/.config/vergil/forge"
  mkdir -p "${T_STATE}/forge"
  : >"${T_LOG}"
}

# forgejo_exec: the fake of `forgejo <args>` in the Forgejo container.
forgejo_exec() {
  local S="${T_STATE}/forge" name="" user="" tname="" tok id n=0 f arg prev="" admin=0 pw
  local mode="" others=0 list_mode="" adm=""
  case "$*" in *PW-*) echo "LEAK forgejo argv" >>"${T_LOG}"; echo "fake: a password is in argv" >&2; return 64 ;; esac
  echo "forgejo $*" >>"${T_LOG}"
  case " $* " in *" --admin "*) admin=1 ;; esac
  case "$1 $2 $3" in
    "admin user create")
      for arg in "$@"; do
        [ "${prev}" = "--username" ] && name="${arg}"
        prev="${arg}"
      done
      [ -n "${name}" ] || { echo "fake: create without --username" >&2; return 64; }
      if [ -e "${S}/users/${name}" ]; then echo "user already exists" >&2; return 1; fi
      mkdir -p "${S}/users"
      uid="$(cat "${S}/counter" 2>/dev/null || echo 0)"; uid=$((uid + 1)); echo "${uid}" >"${S}/counter"
      case " $* " in
        *" --random-password "*)
          pw="PW-${name}-${RANDOM}${RANDOM}"
          printf 'admin=%s\npwsha=%s\nid=%s\n' "${admin}" "$(printf '%s' "${pw}" | shasum -a 256 | cut -c1-64)" "${uid}" >"${S}/users/${name}"
          mode=real
          [ -e "${S}/create-output" ] && mode="$(cat "${S}/create-output")"
          forge_fake_create_output "${name}" "${pw}" "${mode}" || return $?
          ;;
        *) printf 'admin=%s\nid=%s\n' "${admin}" "${uid}" >"${S}/users/${name}" ;;
      esac
      ;;
    "admin user generate-access-token")
      for arg in "$@"; do
        case "${prev}" in
          -u) user="${arg}" ;;
          --token-name) tname="${arg}" ;;
        esac
        prev="${arg}"
      done
      [ -e "${S}/users/${user}" ] || { echo "fake: no user ${user}" >&2; return 1; }
      tok="$(printf '%s-%s-%s' "${user}" "${tname}" "${RANDOM}${RANDOM}${RANDOM}" | shasum -a 256 | cut -c1-40)"
      id="$(cat "${S}/counter" 2>/dev/null || echo 0)"; id=$((id + 1)); echo "${id}" >"${S}/counter"
      mkdir -p "${S}/tokens"
      printf '%s|%s|%s\n' "${user}" "${tname}" "${id}" >"${S}/tokens/${tok}"
      echo "${tok}"
      ;;
    "admin user delete")
      for arg in "$@"; do
        [ "${prev}" = "--username" ] && name="${arg}"
        prev="${arg}"
      done
      if [ -e "${S}/fail-delete" ]; then echo "fake: delete refused" >&2; return 1; fi
      [ -e "${S}/users/${name}" ] || { echo "fake: no user ${name}" >&2; return 1; }
      if [ "$(sed -n 's/^admin=//p' "${S}/users/${name}")" = 1 ]; then
        others=0
        for f in "${S}"/users/*; do
          [ -e "${f}" ] || continue
          [ "$(basename "${f}")" = "${name}" ] && continue
          [ "$(sed -n 's/^admin=//p' "${f}")" = 1 ] && others=$((others + 1))
        done
        [ "${others}" -gt 0 ] || { echo "fake: ${name} is the last administrator and cannot be deleted" >&2; return 1; }
      fi
      rm -f "${S}/users/${name}"
      for f in "${S}"/tokens/*; do
        [ -e "${f}" ] || continue
        [ "$(cut -d'|' -f1 "${f}")" = "${name}" ] && rm -f "${f}"
      done
      return 0
      ;;
    "admin user list")
      # The real table: a header, then one row per account, columns padded with spaces.
      list_mode=real
      [ -e "${S}/list-output" ] && list_mode="$(cat "${S}/list-output")"
      if [ "${list_mode}" = bad-header ]; then
        printf '%-4s %-20s %s\n' ID Name Mail
      else
        printf '%-4s %-20s %-30s %-9s %-8s %s\n' ID Username Email IsActive IsAdmin 2FA
      fi
      for f in "${S}"/users/*; do
        [ -e "${f}" ] || continue
        n=$((n + 1))
        adm=false
        [ "$(sed -n 's/^admin=//p' "${f}")" = 1 ] && adm=true
        printf '%-4s %-20s %-30s %-9s %-8s %s\n' "${n}" "$(basename "${f}")" \
          "$(basename "${f}")@forge.home.arpa" true "${adm}" false
      done
      if [ "${list_mode}" = bad-row ]; then printf 'x  only-two\n'; fi
      return 0
      ;;
    *) echo "fake: unexpected forgejo $*" >&2; return 64 ;;
  esac
  return 0
}

# forgejo_db_query: the fake of the psql in the Postgres container. It takes no arguments and reads
# the SQL on stdin, which it logs (the statement holds no secret). It answers the one query setup
# makes, the limits of the account named in lower_name, as psql -tA prints the row: the stored
# max_repo_creation (-1 when PATCH has not set one), allow_create_organization (t unless PATCH set
# false) and is_admin (t for an administrator), each as t or f. An account the forge does not hold
# gives no row, as psql does. The db-fail and db-malformed switches make the two refusals.
forgejo_db_query() {
  local S="${T_STATE}/forge" sql name max allow adm
  [ "$#" -eq 0 ] || { echo "fake: forgejo_db_query takes no arguments" >&2; return 64; }
  sql="$(cat)"
  echo "forgejo_db_query stdin: ${sql}" >>"${T_LOG}"
  if [ -e "${S}/db-fail" ]; then echo "fake: psql: ERROR" >&2; return 1; fi
  name="$(printf '%s' "${sql}" | sed -n "s/.*lower_name = '\([^']*\)'.*/\1/p")"
  [ -n "${name}" ] || { echo "fake: no lower_name in the query" >&2; return 64; }
  [ -e "${S}/users/${name}" ] || return 0
  if [ -e "${S}/db-malformed" ]; then echo "not a limits row"; return 0; fi
  max="$(cat "${S}/limits/${name}" 2>/dev/null || echo -1)"
  allow=t
  [ "$(cat "${S}/org-create/${name}" 2>/dev/null || echo true)" = false ] && allow=f
  adm=f
  [ "$(sed -n 's/^admin=//p' "${S}/users/${name}")" = 1 ] && adm=t
  echo "${max}|${allow}|${adm}"
}

#!/usr/bin/env bash
# lib/remap.sh - remap-authors (issue vergil-project/vergil-services#123, epic vergil-project/.github#2172): the
# migrated authorship of one org's repositories is remapped from GitHub's numeric user IDs to the forge accounts
# of the fleet, as Forgejo's own external-account link does. Sourced by bin/services after lib/migrate.sh, whose
# name checks and error style it shares. Runs on the Mac under Bash 5 and the BSD forms of every tool.
#
# The decision behind the command is recorded in docs/decisions/0005-remap-authors.md.

# shellcheck disable=SC2034 # the globals below are read by bin/services and the check

# The five tables Forgejo 17's own remap updates: UpdateMigrationsByType in services/externalaccount/user.go calls
# UpdateIssuesMigrationsByType, UpdateCommentsMigrationsByType, UpdateReleasesMigrationsByType,
# UpdateReactionsMigrationsByType and UpdateReviewsMigrationsByType, and no other table. No other table is remapped
# by it. Forgejo's GithubService is 2 (modules/structs/repo.go), the original_service_type of a GitHub migration.
REMAP_TABLES=(issue comment release reaction review)
REMAP_SERVICE_GITHUB=2

# The accounts file, parsed by _remap_accounts_read: one entry per [[account]] table, in file order.
REMAP_ENTRY_LOGIN=()
REMAP_ENTRY_TYPE=()
REMAP_ENTRY_FORGE=()
REMAP_ENTRY_GHID=()
REMAP_ENTRY_KEYS=()
REMAP_ENTRY_LINE=()
# The mapped entries (both forge_login and github_id), and the logins of the unmapped ones (neither key).
REMAP_MAP_LOGIN=()
REMAP_MAP_FORGE=()
REMAP_MAP_GHID=()
REMAP_MAP_UID=()
REMAP_UNMAPPED=()

REMAP_ROWS=""
REMAP_ID=""
REMAP_ORG_ID=""

_remap_usage() {
  echo "usage: bin/services remap-authors --org <forge-org> --accounts <accounts-file>" >&2
}

# _remap_column <table>: the column Forgejo's remap sets for the table (the author's new poster, user, publisher or reviewer).
_remap_column() {
  case "$1" in
    issue | comment) echo poster_id ;;
    release) echo publisher_id ;;
    reaction) echo user_id ;;
    review) echo reviewer_id ;;
    *) err "remap-authors: no column is known for table '$1'"; return 1 ;;
  esac
}

# _remap_scope <table> <org id>: the rows of the table in the org's GitHub repositories. A table keyed by repository
# (issue, release) is scoped by repo_id; one keyed by issue (comment, reaction, review) through the issue's repository,
# as Forgejo's migratedIssueCond does (models/issues/issue.go). Only the org's own repositories are named.
_remap_scope() {
  local repos="SELECT r.id FROM repository r WHERE r.owner_id = $2 AND r.original_service_type = ${REMAP_SERVICE_GITHUB}"
  case "$1" in
    issue | release) echo "repo_id IN (${repos})" ;;
    comment | reaction | review) echo "issue_id IN (SELECT i.id FROM issue i JOIN repository r ON r.id = i.repo_id WHERE r.owner_id = $2 AND r.original_service_type = ${REMAP_SERVICE_GITHUB})" ;;
    *) err "remap-authors: no scope is known for table '$1'"; return 1 ;;
  esac
}

# _remap_query <sql>: one statement in the forge's database; its rows, one per line, in REMAP_ROWS.
_remap_query() {
  REMAP_ROWS="$(printf '%s\n' "$1" | forgejo_db_query)" || { err "the database query failed"; return 1; }
}

# _remap_one_id <what>: the one id in REMAP_ROWS, into REMAP_ID; REMAP_ID is empty when there is no row. More than one
# row, or an answer that is not a whole number, is an error, never a guess.
_remap_one_id() {
  REMAP_ID=""
  case "${REMAP_ROWS}" in
    "") return 0 ;;
    *$'\n'*) err "the database answered more than one row for $1"; return 1 ;;
  esac
  [[ "${REMAP_ROWS}" =~ ^[0-9]+$ ]] || { err "the database answered '${REMAP_ROWS}' for $1, not a whole number"; return 1; }
  REMAP_ID="${REMAP_ROWS}"
}

# _remap_accounts_read <file>: read the accounts file into the REMAP_* arrays and check it. The file is the cutover
# accounts file (TOML, [[account]] tables with login and type); remap-authors reads two more keys, forge_login and
# github_id. Any line that is not a blank, a comment, [[account]] or one of those keys is an error, naming its line
# number and never its content. An entry with both forge_login and github_id is mapped; with neither, it is unmapped
# on purpose; with one only, it is an error.
_remap_accounts_read() {
  local file="$1" line t key rest val lineno=0 cur=-1 re_key re_str re_int
  re_key='^([A-Za-z_][A-Za-z0-9_]*)[[:space:]]*=[[:space:]]*(.*)$'
  re_str='^"([^"]*)"$'
  re_int='^[0-9]+$'
  REMAP_ENTRY_LOGIN=()
  REMAP_ENTRY_TYPE=()
  REMAP_ENTRY_FORGE=()
  REMAP_ENTRY_GHID=()
  REMAP_ENTRY_KEYS=()
  REMAP_ENTRY_LINE=()
  REMAP_MAP_LOGIN=()
  REMAP_MAP_FORGE=()
  REMAP_MAP_GHID=()
  REMAP_MAP_UID=()
  REMAP_UNMAPPED=()
  { [ -f "${file}" ] && [ -r "${file}" ]; } || { err "the accounts file ${file} is not a regular file that can be read"; return 1; }
  while IFS= read -r line || [ -n "${line}" ]; do
    lineno=$((lineno + 1))
    t="${line#"${line%%[![:space:]]*}"}"
    t="${t%"${t##*[![:space:]]}"}"
    case "${t}" in
      "" | "#"*) continue ;;
      "[[account]]")
        REMAP_ENTRY_LOGIN+=("")
        REMAP_ENTRY_TYPE+=("")
        REMAP_ENTRY_FORGE+=("")
        REMAP_ENTRY_GHID+=("")
        REMAP_ENTRY_KEYS+=("")
        REMAP_ENTRY_LINE+=("${lineno}")
        cur=$((${#REMAP_ENTRY_LOGIN[@]} - 1))
        continue
        ;;
    esac
    [[ "${t}" =~ ${re_key} ]] || { err "${file}: line ${lineno} is not a [[account]] table, a key = value line, a blank or a comment"; return 1; }
    key="${BASH_REMATCH[1]}"
    rest="${BASH_REMATCH[2]}"
    [ "${cur}" -ge 0 ] || { err "${file}: line ${lineno} sets a key before the first [[account]] table"; return 1; }
    case "${key}" in
      login | type | forge_login)
        [[ "${rest}" =~ ${re_str} ]] || { err "${file}: line ${lineno}: ${key} must be a double-quoted string"; return 1; }
        val="${BASH_REMATCH[1]}"
        ;;
      github_id)
        [[ "${rest}" =~ ${re_int} ]] || { err "${file}: line ${lineno}: github_id must be a whole number, not quoted"; return 1; }
        val="${rest}"
        ;;
      *) err "${file}: line ${lineno} has a key that remap-authors does not read"; return 1 ;;
    esac
    case ",${REMAP_ENTRY_KEYS[$cur]}," in
      *",${key},"*) err "${file}: line ${lineno}: ${key} is given twice in one [[account]] table"; return 1 ;;
    esac
    REMAP_ENTRY_KEYS[cur]="${REMAP_ENTRY_KEYS[$cur]:+${REMAP_ENTRY_KEYS[$cur]},}${key}"
    case "${key}" in
      login) REMAP_ENTRY_LOGIN[cur]="${val}" ;;
      type) REMAP_ENTRY_TYPE[cur]="${val}" ;;
      forge_login) REMAP_ENTRY_FORGE[cur]="${val}" ;;
      github_id) REMAP_ENTRY_GHID[cur]="${val}" ;;
    esac
  done <"${file}"
  _remap_accounts_check "${file}"
}

# _remap_accounts_check <file>: the rules of each entry and across entries, after the file has been read.
_remap_accounts_check() {
  local file="$1" i n="${#REMAP_ENTRY_LOGIN[@]}" login lower forge ghid keys has_f has_g seen_logins="" j re_login
  re_login='^[A-Za-z0-9][][A-Za-z0-9._-]*$'
  [ "${n}" -ge 1 ] || { err "${file} has no [[account]] table"; return 1; }
  for ((i = 0; i < n; i++)); do
    login="${REMAP_ENTRY_LOGIN[i]}"
    keys=",${REMAP_ENTRY_KEYS[i]},"
    case "${keys}" in
      *",login,"*) ;;
      *) err "${file}: the [[account]] table at line ${REMAP_ENTRY_LINE[i]} has no login"; return 1 ;;
    esac
    [[ "${login}" =~ ${re_login} ]] \
      || { err "${file}: the [[account]] table at line ${REMAP_ENTRY_LINE[i]} has a login that is not a login name"; return 1; }
    lower="${login,,}"
    case "|${seen_logins}|" in
      *"|${lower}|"*) err "${file}: the login ${login} is given twice (logins are compared case-insensitively)"; return 1 ;;
    esac
    seen_logins="${seen_logins:+${seen_logins}|}${lower}"
    has_f=0
    has_g=0
    case "${keys}" in *",forge_login,"*) has_f=1 ;; esac
    case "${keys}" in *",github_id,"*) has_g=1 ;; esac
    if [ "${has_f}${has_g}" = 00 ]; then
      REMAP_UNMAPPED+=("${login}")
      continue
    fi
    if [ "${has_f}${has_g}" = 10 ]; then
      err "${file}: account ${login} has a forge_login but no github_id; give both to map it, or neither to leave it unmapped"
      return 1
    fi
    if [ "${has_f}${has_g}" = 01 ]; then
      err "${file}: account ${login} has a github_id but no forge_login; give both to map it, or neither to leave it unmapped"
      return 1
    fi
    forge="${REMAP_ENTRY_FORGE[i]}"
    ghid="${REMAP_ENTRY_GHID[i]}"
    _migrate_name_ok "${forge}" || { err "${file}: account ${login} has a forge_login that is not a forge login name"; return 1; }
    [[ "${ghid}" =~ ^[1-9][0-9]*$ ]] && [ "${#ghid}" -le 18 ] \
      || { err "${file}: account ${login} has a github_id that is not a positive whole number of at most 18 digits"; return 1; }
    for ((j = 0; j < ${#REMAP_MAP_GHID[@]}; j++)); do
      [ "${REMAP_MAP_GHID[j]}" != "${ghid}" ] \
        || { err "${file}: accounts ${REMAP_MAP_LOGIN[j]} and ${login} have the same github_id"; return 1; }
      [ "${REMAP_MAP_FORGE[j],,}" != "${forge,,}" ] \
        || { err "${file}: accounts ${REMAP_MAP_LOGIN[j]} and ${login} have the same forge_login"; return 1; }
    done
    REMAP_MAP_LOGIN+=("${login}")
    REMAP_MAP_FORGE+=("${forge}")
    REMAP_MAP_GHID+=("${ghid}")
    REMAP_MAP_UID+=("")
  done
  [ "${#REMAP_MAP_LOGIN[@]}" -ge 1 ] \
    || { err "${file} maps no account: it needs at least one [[account]] table with forge_login and github_id"; return 1; }
}

# _remap_org_id <org>: the organization's forge id into REMAP_ORG_ID. No such organization is an error, named.
_remap_org_id() {
  local org="$1"
  _remap_query "SELECT id FROM \"user\" WHERE lower_name = '${org,,}' AND type = 1;" || return 1
  _remap_one_id "the organization ${org}" || return 1
  [ -n "${REMAP_ID}" ] || { err "there is no organization named ${org} on the forge; nothing was changed"; return 1; }
  REMAP_ORG_ID="${REMAP_ID}"
}

# _remap_forge_users: each mapped account's forge user id into REMAP_MAP_UID. Every missing one is named in one error,
# before any change. remap-authors creates no account.
_remap_forge_users() {
  local i missing="" forge
  for ((i = 0; i < ${#REMAP_MAP_LOGIN[@]}; i++)); do
    forge="${REMAP_MAP_FORGE[i]}"
    _remap_query "SELECT id FROM \"user\" WHERE lower_name = '${forge,,}' AND type <> 1;" || return 1
    _remap_one_id "the forge account ${forge}" || return 1
    if [ -z "${REMAP_ID}" ]; then
      missing="${missing:+${missing}; }account ${REMAP_MAP_LOGIN[i]} has no forge user ${forge}"
    else
      REMAP_MAP_UID[i]="${REMAP_ID}"
    fi
  done
  [ -z "${missing}" ] || { err "${missing}; create each of those forge users first (remap-authors creates none); nothing was changed"; return 1; }
}

# _remap_script <org id>: the one transaction, on stdin of psql. Per table and mapped account, an UPDATE of the org's
# rows that Forgejo's own remap would change, which returns a count; then a count of the rows left with a GitHub ID
# that has no mapping, per table and ID. Forgejo's UPDATE sets the new author and clears original_author and
# original_author_id, which is what makes a second run remap nothing. Every value in the SQL is a checked name or
# a whole number (see _remap_forge_users and _remap_org_id), so nothing is injected.
_remap_script() {
  local org_id="$1" t col scope i forge uid ghid
  [[ "${org_id}" =~ ^[0-9]+$ ]] || return 1
  printf 'BEGIN;\n'
  for t in "${REMAP_TABLES[@]}"; do
    col="$(_remap_column "${t}")" || return 1
    scope="$(_remap_scope "${t}" "${org_id}")" || return 1
    for ((i = 0; i < ${#REMAP_MAP_LOGIN[@]}; i++)); do
      forge="${REMAP_MAP_FORGE[i]}"
      uid="${REMAP_MAP_UID[i]}"
      ghid="${REMAP_MAP_GHID[i]}"
      # every value that goes into the SQL is checked here, whatever checked it before
      _migrate_name_ok "${forge}" || return 1
      [[ "${uid}" =~ ^[0-9]+$ && "${ghid}" =~ ^[0-9]+$ ]] || return 1
      printf "WITH u AS (UPDATE %s SET %s = %s, original_author = '', original_author_id = 0 WHERE original_author_id = %s AND %s RETURNING 1) SELECT 'remapped|%s|%s|%s|' || count(*) FROM u;\n" \
        "${t}" "${col}" "${uid}" "${ghid}" "${scope}" "${t}" "${forge}" "${ghid}"
    done
  done
  for t in "${REMAP_TABLES[@]}"; do
    scope="$(_remap_scope "${t}" "${org_id}")" || return 1
    printf "SELECT 'left|%s|' || original_author_id || '|' || COALESCE(original_author, '') || '|' || count(*) FROM %s WHERE %s AND original_author_id <> 0 GROUP BY original_author_id, COALESCE(original_author, '') ORDER BY original_author_id;\n" \
      "${t}" "${t}" "${scope}"
  done
  printf 'COMMIT;\n'
}

# _remap_run_and_report <org> <script>: run the transaction, parse its output strictly and print the report. Any line
# that is not a remapped or left row, a BEGIN, COMMIT or a psql command count is an error; so is a missing COMMIT, a
# table and account with no remapped line, and a left row for a mapped account.
_remap_run_and_report() {
  local org="$1" script="$2" line t ghid forge k i n seen_commit=0 total=0 left_total=0
  local re_remap re_left re_tag
  local -A got=() expect=()
  local -a left_lines=()
  re_remap='^remapped[|](issue|comment|release|reaction|review)[|]([A-Za-z0-9][A-Za-z0-9._-]*)[|]([1-9][0-9]*)[|]([0-9]+)$'
  re_left='^left[|](issue|comment|release|reaction|review)[|]([0-9]+)[|]([^|]*)[|]([0-9]+)$'
  re_tag='^(UPDATE|SELECT) [0-9]+$'
  for t in "${REMAP_TABLES[@]}"; do
    for ((i = 0; i < ${#REMAP_MAP_LOGIN[@]}; i++)); do
      expect["${t}|${REMAP_MAP_FORGE[i]}|${REMAP_MAP_GHID[i]}"]=1
    done
  done
  REMAP_ROWS="$(printf '%s' "${script}" | forgejo_db_query)" \
    || { err "the remap transaction failed and was rolled back; nothing was committed"; return 1; }
  while IFS= read -r line; do
    [ -n "${line}" ] || continue
    if [[ "${line}" =~ ${re_remap} ]]; then
      t="${BASH_REMATCH[1]}"; forge="${BASH_REMATCH[2]}"; ghid="${BASH_REMATCH[3]}"; n="${BASH_REMATCH[4]}"
      k="${t}|${forge}|${ghid}"
      [ -n "${expect[${k}]:-}" ] || { err "the transaction answered a remapped row that was not asked for: ${t} ${forge} ${ghid}"; return 1; }
      [ -z "${got[${k}]:-}" ] || { err "the transaction answered two remapped rows for ${t} ${forge} ${ghid}"; return 1; }
      got["${k}"]="${n}"
    elif [[ "${line}" =~ ${re_left} ]]; then
      t="${BASH_REMATCH[1]}"; ghid="${BASH_REMATCH[2]}"
      for ((i = 0; i < ${#REMAP_MAP_GHID[@]}; i++)); do
        [ "${REMAP_MAP_GHID[i]}" != "${ghid}" ] \
          || { err "the transaction left ${t} rows of mapped github id ${ghid} after the remap"; return 1; }
      done
      left_lines+=("${line}")
    elif [ "${line}" = BEGIN ]; then
      :
    elif [ "${line}" = COMMIT ]; then
      seen_commit=$((seen_commit + 1))
    elif [[ "${line}" =~ ${re_tag} ]]; then
      :
    else
      err "the transaction answered a line that is not a remap row: ${line}"
      return 1
    fi
  done <<<"${REMAP_ROWS}"
  [ "${seen_commit}" = 1 ] || { err "the transaction did not report COMMIT; nothing was committed"; return 1; }
  for k in "${!expect[@]}"; do
    [ -n "${got[${k}]:-}" ] || { err "the transaction answered no remapped row for ${k//|/ }"; return 1; }
  done
  for t in "${REMAP_TABLES[@]}"; do
    for ((i = 0; i < ${#REMAP_MAP_LOGIN[@]}; i++)); do
      k="${t}|${REMAP_MAP_FORGE[i]}|${REMAP_MAP_GHID[i]}"
      n="${got[${k}]}"
      echo "remapped ${t} ${REMAP_MAP_FORGE[i]} (github id ${REMAP_MAP_GHID[i]}): ${n} remapped"
      total=$((total + n))
    done
  done
  for ((i = 0; i < ${#left_lines[@]}; i++)); do
    [[ "${left_lines[i]}" =~ ${re_left} ]] || { err "a left row lost its shape: ${left_lines[i]}"; return 1; }
    n="${BASH_REMATCH[4]}"
    echo "left ${BASH_REMATCH[1]} github id ${BASH_REMATCH[2]} (${BASH_REMATCH[3]}): ${n} left with no mapping"
    left_total=$((left_total + n))
  done
  for ((i = 0; i < ${#REMAP_UNMAPPED[@]}; i++)); do
    echo "unmapped ${REMAP_UNMAPPED[i]}: this entry has no mapping; its rows are left as they are"
  done
  echo "remapped ${total} rows in ${org}; ${left_total} rows left with no mapping"
}

# cmd_remap_authors --org <forge-org> --accounts <accounts-file>: remap the migrated authorship of <forge-org>'s GitHub
# repositories to the forge accounts the accounts file maps, in one transaction, and report it. Idempotent: a second
# run remaps nothing. Both flags are required, each given once; a usage error exits 2 with nothing read or called.
cmd_remap_authors() {
  local org="" accounts="" have_org=0 have_accounts=0 script
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --org | --accounts)
        [ "$#" -ge 2 ] || { _remap_usage; err "$1 needs a value"; return 2; }
        case "$1" in
          --org)
            [ "${have_org}" = 0 ] || { _remap_usage; err "--org is given once"; return 2; }
            have_org=1
            org="$2"
            ;;
          --accounts)
            [ "${have_accounts}" = 0 ] || { _remap_usage; err "--accounts is given once"; return 2; }
            have_accounts=1
            accounts="$2"
            ;;
        esac
        shift 2
        ;;
      *) _remap_usage; err "unknown argument '$1'"; return 2 ;;
    esac
  done
  [ "${have_org}" = 1 ] && [ -n "${org}" ] || { _remap_usage; err "remap-authors needs --org <forge-org>; the org is not assumed"; return 2; }
  [ "${have_accounts}" = 1 ] && [ -n "${accounts}" ] || { _remap_usage; err "remap-authors needs --accounts <accounts-file>"; return 2; }
  _migrate_name_ok "${org}" || { _remap_usage; err "'${org}' is not an organization name"; return 2; }

  _remap_accounts_read "${accounts}" || return 1
  _remap_org_id "${org}" || return 1
  _remap_forge_users || return 1
  script="$(_remap_script "${REMAP_ORG_ID}")" || { err "remap-authors could not build the transaction; nothing was changed"; return 1; }
  _remap_run_and_report "${org}" "${script}"
}

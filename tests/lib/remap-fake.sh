#!/usr/bin/env bash
# tests/lib/remap-fake.sh - the fake of the Postgres container's psql for remap-authors (issue #123). It replaces
# forgejo_db_query, logs every statement it is given (a statement holds no secret), and answers from fixtures under
# $T_STATE/remap:
#   org-<lower org>          the organization's id (type 1); absent: no such organization
#   user-<lower login>       a forge user's id (type not 1); absent: no such user
#   count-<table>-<ghid>     the rows the UPDATE for that table and GitHub ID remaps; absent: 0 (the second run)
#   left                     the left rows, printed as psql prints them, after the remapped rows
#   omit-label               present: the remapped row whose label it names is not printed (a short answer)
#   extra                    what the transaction prints after the left rows (a row nobody asked for, say)
#   unexpected               present: the transaction prints a line that is not a remap row
#   txn-fail                 present: the transaction fails before its first answer (psql exits 3)
#   no-commit                present: the transaction answers no COMMIT tag
#   db-fail                  present: every statement fails (psql exits 1)
# The transaction answers BEGIN, one remapped row per UPDATE in the script, the left rows and COMMIT, as psql would.
forgejo_db_query() {
  local R="${T_STATE}/remap" sql line label n name ghid t
  [ "$#" -eq 0 ] || { echo "fake: forgejo_db_query takes no arguments" >&2; return 64; }
  sql="$(cat)"
  echo "forgejo_db_query stdin: ${sql}" >>"${T_LOG}"
  mkdir -p "${R}"
  [ ! -e "${R}/db-fail" ] || { echo "psql: error: the stub's query failed" >&2; return 1; }
  case "${sql}" in
    BEGIN\;*)
      [ ! -e "${R}/txn-fail" ] || { echo "psql: ERROR: the stub's statement failed" >&2; return 3; }
      echo BEGIN
      while IFS= read -r line; do
        case "${line}" in
          "WITH u AS (UPDATE "*)
            t="$(printf '%s' "${line}" | sed -n 's/^WITH u AS (UPDATE \([a-z_]*\) .*/\1/p')"
            label="$(printf '%s' "${line}" | sed -n "s/.*SELECT '\(remapped|[^']*\)|' .*/\1/p")"
            ghid="${label##*|}"
            if [ -e "${R}/omit-label" ] && [ "$(cat "${R}/omit-label")" = "${label}" ]; then continue; fi
            n="$(cat "${R}/count-${t}-${ghid}" 2>/dev/null || echo 0)"
            echo "${label}|${n}"
            ;;
        esac
      done <<<"${sql}"
      if [ -e "${R}/left" ]; then cat "${R}/left"; fi
      if [ -e "${R}/extra" ]; then cat "${R}/extra"; fi
      if [ -e "${R}/unexpected" ]; then echo "a line the parser does not know"; fi
      if [ ! -e "${R}/no-commit" ]; then echo COMMIT; fi
      ;;
    *'AND type = 1;'*)
      name="$(printf '%s' "${sql}" | sed -n "s/.*lower_name = '\([^']*\)' AND type = 1;.*/\1/p")"
      if [ -e "${R}/org-${name}" ]; then cat "${R}/org-${name}"; fi
      ;;
    *'AND type <> 1;'*)
      name="$(printf '%s' "${sql}" | sed -n "s/.*lower_name = '\([^']*\)' AND type <> 1;.*/\1/p")"
      if [ -e "${R}/user-${name}" ]; then cat "${R}/user-${name}"; fi
      ;;
    *) echo "fake: an unexpected statement: ${sql}" >&2; return 64 ;;
  esac
  return 0
}

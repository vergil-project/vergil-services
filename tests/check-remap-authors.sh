#!/usr/bin/env bash
# tests/check-remap-authors.sh - remap-authors (issue vergil-project/vergil-services#123): the dispatcher, the usage,
# the accounts file's strict parser, the preflight, the one transaction's SQL and its output, and idempotence. The
# database is the fake of tests/lib/remap-fake.sh, which logs every statement and answers from fixtures. No VM, no
# database and no forge is touched.
# shellcheck disable=SC2016 # patterns match literal text
set -uo pipefail
# shellcheck source=/dev/null
source "$(dirname "$0")/lib/macos-stubs.sh"

t_init
t_setup_services

R="${T_STATE}/remap"
ORG="vergil-project-trial"
ACC="${T_TMP}/accounts"
LIBS="${T_LIBS}; source '${T_ROOT}/bin/services'; source '${T_ROOT}/tests/lib/remap-fake.sh'"
run() { t_run "${LIBS}; $1"; }

# fresh: the forge holds the organization (id 500) and two fleet accounts' forge users; no fixture is left over.
fresh() {
  rm -rf "${R}" "${ACC}"
  mkdir -p "${R}" "${ACC}"
  printf '500\n' >"${R}/org-${ORG}"
  printf '1001\n' >"${R}/user-alice-forge"
  printf '1002\n' >"${R}/user-carol-forge"
  : >"${T_LOG}"
}

# counts: the rows each UPDATE remaps in the fixture (table, GitHub ID, count); the second run has none.
counts() {
  printf '4\n' >"${R}/count-issue-111"
  printf '9\n' >"${R}/count-comment-111"
  printf '2\n' >"${R}/count-reaction-111"
  printf '1\n' >"${R}/count-review-111"
  printf '3\n' >"${R}/count-issue-333"
  printf '5\n' >"${R}/count-reaction-333"
  printf 'left|issue|444|dave-bot|7\nleft|comment|444|dave-bot|12\n' >"${R}/left"
}

# the fixture file the valid cases use: two mapped accounts and one deliberately unmapped bot (fictional values).
GOOD="${ACC}/good.toml"
good_file() {
  mkdir -p "${ACC}"
  cat >"${GOOD}" <<'EOF'
# the cutover accounts file, with fictional values
[[account]]
login = "alice"
type = "human"
forge_login = "alice-forge"
github_id = 111

[[account]]
login = "carol"
type = "human"
forge_login = "carol-forge"
github_id = 333

[[account]]
login = "dave-bot[bot]"
type = "bot"
EOF
}

# --- the dispatcher: the command is locked, and the usage names it ---
t_run "source '${T_ROOT}/bin/services'; is_locked_command remap-authors"
t_expect_rc 0 "the dispatcher locks remap-authors"
t_run "'${T_ROOT}/bin/services' no-such-command"
t_expect_out "remap-authors --org <forge-org> --accounts <file>" "the usage line names remap-authors with its flags"

# --- usage: every usage error exits 2 and calls nothing ---
fresh
good_file
counts
usage_case() {
  : >"${T_LOG}"
  run "$1"
  t_expect_rc 2 "usage: $2"
  t_expect_no_log "forgejo_db_query" "usage: $2 calls no database"
}
usage_case "cmd_remap_authors --accounts ${GOOD}" "a missing --org is refused"
usage_case "cmd_remap_authors --org ${ORG}" "a missing --accounts is refused"
usage_case "cmd_remap_authors --org ${ORG} --org other --accounts ${GOOD}" "--org given twice is refused"
usage_case "cmd_remap_authors --org ${ORG} --accounts ${GOOD} --accounts ${GOOD}" "--accounts given twice is refused"
usage_case "cmd_remap_authors --org 'bad/org' --accounts ${GOOD}" "an org name that is not a name is refused"
usage_case "cmd_remap_authors --org '' --accounts ${GOOD}" "an empty --org is refused"
usage_case "cmd_remap_authors --org ${ORG} --accounts" "--accounts with no value is refused"
usage_case "cmd_remap_authors --org ${ORG} --accounts ${GOOD} --bogus" "an unknown flag is refused"
usage_case "cmd_remap_authors --org ${ORG} --accounts ${GOOD} stray" "a stray argument is refused"

# --- the accounts file: a valid file is read; each malformed file is refused, naming its line, before any call ---
bad_file() {
  local f="${ACC}/$1"
  mkdir -p "${ACC}"
  cat >"${f}"
  : >"${T_LOG}"
  run "cmd_remap_authors --org ${ORG} --accounts ${f}"
  t_expect_rc 1 "accounts: $2 is refused"
  t_expect_out "$3" "accounts: $2 is named: $3"
  t_expect_no_log "forgejo_db_query" "accounts: $2 calls no database"
}
bad_file unknown-key "an unknown key" "line 5" <<'EOF'
[[account]]
login = "alice"
forge_login = "alice-forge"
github_id = 111
nickname = "a"
EOF
bad_file bad-line "a line that is not a key" "line 2" <<'EOF'
[[account]]
this is not a key line
EOF
bad_file key-first "a key before the first table" "line 1" <<'EOF'
login = "alice"
[[account]]
login = "alice"
EOF
bad_file dup-login "a login given twice, case-insensitively" "given twice" <<'EOF'
[[account]]
login = "alice"
forge_login = "alice-forge"
github_id = 111

[[account]]
login = "Alice"
forge_login = "alice-two"
github_id = 222
EOF
bad_file dup-ghid "a github_id shared by two mapped accounts" "same github_id" <<'EOF'
[[account]]
login = "alice"
forge_login = "alice-forge"
github_id = 111

[[account]]
login = "carol"
forge_login = "carol-forge"
github_id = 111
EOF
bad_file dup-forge "a forge_login shared by two mapped accounts" "same forge_login" <<'EOF'
[[account]]
login = "alice"
forge_login = "shared-forge"
github_id = 111

[[account]]
login = "carol"
forge_login = "Shared-Forge"
github_id = 333
EOF
bad_file forge-only "a forge_login with no github_id" "has a forge_login but no github_id" <<'EOF'
[[account]]
login = "alice"
forge_login = "alice-forge"
EOF
bad_file ghid-only "a github_id with no forge_login" "has a github_id but no forge_login" <<'EOF'
[[account]]
login = "alice"
github_id = 111
EOF
bad_file ghid-word "a github_id that is not a number" "whole number, not quoted" <<'EOF'
[[account]]
login = "alice"
forge_login = "alice-forge"
github_id = "111"
EOF
bad_file ghid-text "a github_id that is text" "github_id must be a whole number" <<'EOF'
[[account]]
login = "alice"
forge_login = "alice-forge"
github_id = abc
EOF
bad_file ghid-zero "a github_id of zero" "positive whole number" <<'EOF'
[[account]]
login = "alice"
forge_login = "alice-forge"
github_id = 0
EOF
bad_file ghid-long "a github_id of 19 digits" "at most 18 digits" <<'EOF'
[[account]]
login = "alice"
forge_login = "alice-forge"
github_id = 1234567890123456789
EOF
bad_file dup-key "a key given twice in one table" "given twice in one" <<'EOF'
[[account]]
login = "alice"
login = "alice"
forge_login = "alice-forge"
github_id = 111
EOF
bad_file no-login "a table with no login" "has no login" <<'EOF'
[[account]]
forge_login = "alice-forge"
github_id = 111
EOF
bad_file bad-forge "a forge_login that is not a forge login" "not a forge login name" <<'EOF'
[[account]]
login = "alice"
forge_login = "alice forge!"
github_id = 111
EOF
bad_file no-accounts "a file with no [[account]] table" "has no [[account]] table" <<'EOF'
# nothing here but a comment
EOF
bad_file no-mapped "a file that maps no account" "maps no account" <<'EOF'
[[account]]
login = "dave-bot[bot]"
type = "bot"
EOF
t_run "${LIBS}; cmd_remap_authors --org ${ORG} --accounts ${ACC}/no-such-file.toml"
t_expect_rc 1 "accounts: a missing file is refused"
t_expect_out "not a regular file" "accounts: a missing file is named"

# --- preflight: the organization and each mapped account's forge user, before any change ---
fresh
good_file
counts
rm -f "${R}/org-${ORG}"
run "cmd_remap_authors --org ${ORG} --accounts ${GOOD}"
t_expect_rc 1 "a missing organization is refused"
t_expect_out "no organization named ${ORG}" "the refusal names the organization"
t_expect_no_log "BEGIN;" "a missing organization runs no transaction"

fresh
good_file
counts
rm -f "${R}/user-carol-forge"
: >"${T_LOG}"
run "cmd_remap_authors --org ${ORG} --accounts ${GOOD}"
t_expect_rc 1 "an account with no forge user is refused"
t_expect_out "account carol has no forge user carol-forge" "the refusal names the account and its forge login"
t_expect_no_log "BEGIN;" "an account with no forge user runs no transaction"
t_expect_no_log "UPDATE" "an account with no forge user runs no UPDATE"

fresh
good_file
counts
rm -f "${R}/user-alice-forge" "${R}/user-carol-forge"
run "cmd_remap_authors --org ${ORG} --accounts ${GOOD}"
t_expect_rc 1 "two missing forge users are refused together"
t_expect_out "account alice has no forge user alice-forge; account carol has no forge user carol-forge" "every missing account is named in one error"
t_expect_no_log "UPDATE" "two missing forge users run no UPDATE"

# --- the run: one transaction, five tables for each mapped account, the org's rows only, and the report ---
fresh
good_file
counts
: >"${T_LOG}"
run "cmd_remap_authors --org ${ORG} --accounts ${GOOD}"
t_expect_rc 0 "a run with a valid file and a forge that holds the org succeeds"
t_expect_eq "$(grep -c 'BEGIN;' "${T_LOG}")" "1" "the transaction opens once"
t_expect_eq "$(grep -c '^COMMIT;$' "${T_LOG}")" "1" "the transaction commits once"
t_expect_eq "$(grep -c '^WITH u AS (UPDATE ' "${T_LOG}")" "10" "five tables for each of two mapped accounts is ten UPDATEs"
t_expect_eq "$(grep -c 'original_author = .., original_author_id = 0 WHERE' "${T_LOG}")" "10" "every UPDATE clears original_author and original_author_id"
t_expect_eq "$(grep -c 'original_author_id = 111 AND' "${T_LOG}")" "5" "alice's GitHub ID (111) is the key of five UPDATEs"
t_expect_eq "$(grep -c 'original_author_id = 333 AND' "${T_LOG}")" "5" "carol's GitHub ID (333) is the key of five UPDATEs"
t_expect_eq "$(grep -c 'r.owner_id = 500 AND r.original_service_type = 2' "${T_LOG}")" "15" "each statement is scoped to the org's GitHub repositories (ten UPDATEs, five left counts)"
t_expect_log "UPDATE issue SET poster_id = 1001, original_author = '', original_author_id = 0 WHERE original_author_id = 111 AND repo_id IN (SELECT r.id FROM repository r WHERE r.owner_id = 500 AND r.original_service_type = 2)" "issue: poster_id is set to alice's forge user"
t_expect_log "UPDATE comment SET poster_id = 1002, original_author = '', original_author_id = 0 WHERE original_author_id = 333 AND issue_id IN (SELECT i.id FROM issue i JOIN repository r ON r.id = i.repo_id WHERE r.owner_id = 500 AND r.original_service_type = 2)" "comment: poster_id is set to carol's forge user, through the issue's repository"
t_expect_log "UPDATE release SET publisher_id = 1001, original_author = '', original_author_id = 0 WHERE original_author_id = 111 AND repo_id IN" "release: publisher_id is set"
t_expect_log "UPDATE reaction SET user_id = 1001, original_author = '', original_author_id = 0 WHERE original_author_id = 111 AND issue_id IN" "reaction: user_id is set, through the issue"
t_expect_log "UPDATE review SET reviewer_id = 1002, original_author = '', original_author_id = 0 WHERE original_author_id = 333 AND issue_id IN" "review: reviewer_id is set, through the issue"
t_expect_eq "$(grep -c 'GROUP BY original_author_id, COALESCE(original_author' "${T_LOG}")" "5" "each table's left rows are counted, grouped by GitHub ID and name"
t_expect_eq "$(grep -c "original_author_id <> 0" "${T_LOG}")" "5" "the left count reads only rows that carry a GitHub ID"
t_expect_no_log "DELETE" "the command deletes nothing"

run "cmd_remap_authors --org ${ORG} --accounts ${GOOD}"
t_expect_out "remapped issue alice-forge (github id 111): 4 remapped" "the report: alice's issues are counted"
t_expect_out "remapped comment alice-forge (github id 111): 9 remapped" "the report: alice's comments are counted"
t_expect_out "remapped release alice-forge (github id 111): 0 remapped" "the report: a table with no rows is printed with zero"
t_expect_out "remapped reaction alice-forge (github id 111): 2 remapped" "the report: alice's reactions are counted"
t_expect_out "remapped review alice-forge (github id 111): 1 remapped" "the report: alice's reviews are counted"
t_expect_out "remapped review carol-forge (github id 333): 0 remapped" "the report: carol's zero counts are printed"
t_expect_out "remapped reaction carol-forge (github id 333): 5 remapped" "the report: carol's reactions are counted"
t_expect_out "left issue github id 444 (dave-bot): 7 left with no mapping" "the report: rows with no mapping are counted, per table and ID"
t_expect_out "left comment github id 444 (dave-bot): 12 left with no mapping" "the report: a second table's unmapped rows are counted"
t_expect_out "unmapped dave-bot[bot]: this entry has no mapping; its rows are left as they are" "the report: an unmapped entry is listed"
t_expect_out "remapped 24 rows in ${ORG}; 19 rows left with no mapping" "the report: the total of remapped and left rows"

# --- idempotence: the second run's fixture answers zeros, and the report says so ---
rm -f "${R}"/count-*
: >"${T_LOG}"
run "cmd_remap_authors --org ${ORG} --accounts ${GOOD}"
t_expect_rc 0 "a second run succeeds"
t_expect_out "remapped issue alice-forge (github id 111): 0 remapped" "a second run remaps nothing"
t_expect_out "remapped 0 rows in ${ORG}; 19 rows left with no mapping" "a second run's total is zero, and the unmapped rows are still counted"

# --- the failures the transaction can meet: each exits 1 and says so ---
fresh
good_file
counts
touch "${R}/db-fail"
run "cmd_remap_authors --org ${ORG} --accounts ${GOOD}"
t_expect_rc 1 "a failing database call exits 1"
t_expect_out "the database query failed" "a failing database call is named"

fresh
good_file
counts
touch "${R}/txn-fail"
run "cmd_remap_authors --org ${ORG} --accounts ${GOOD}"
t_expect_rc 1 "a failing transaction exits 1"
t_expect_out "rolled back; nothing was committed" "a failing transaction says it was rolled back"

fresh
good_file
counts
touch "${R}/no-commit"
run "cmd_remap_authors --org ${ORG} --accounts ${GOOD}"
t_expect_rc 1 "a transaction with no COMMIT tag exits 1"
t_expect_out "did not report COMMIT" "a missing COMMIT is named"

fresh
good_file
counts
touch "${R}/unexpected"
run "cmd_remap_authors --org ${ORG} --accounts ${GOOD}"
t_expect_rc 1 "an unexpected line from the database exits 1"
t_expect_out "not a remap row" "an unexpected line is named, not skipped"

fresh
good_file
counts
printf 'remapped|review|alice-forge|111' >"${R}/omit-label"
run "cmd_remap_authors --org ${ORG} --accounts ${GOOD}"
t_expect_rc 1 "a remapped row missing from the answer exits 1"
t_expect_out "no remapped row for review alice-forge 111" "the missing row is named"

fresh
good_file
counts
printf 'left|issue|111|alice|2\n' >"${R}/left"
run "cmd_remap_authors --org ${ORG} --accounts ${GOOD}"
t_expect_rc 1 "a left row for a mapped GitHub ID exits 1"
t_expect_out "rows of mapped github id 111 after the remap" "a left row for a mapped account is named"

fresh
good_file
counts
printf 'left|issue|444|dave|bot|7\n' >"${R}/left"
run "cmd_remap_authors --org ${ORG} --accounts ${GOOD}"
t_expect_rc 1 "a left row with a name that holds a bar exits 1"
t_expect_out "not a remap row" "a left row of the wrong field count is an error"

# --- the database's answers are read strictly: a remapped row nobody asked for is an error ---
fresh
good_file
counts
printf 'remapped|issue|zed|999|3\n' >"${R}/extra"
run "cmd_remap_authors --org ${ORG} --accounts ${GOOD}"
t_expect_rc 1 "a remapped row for an account not in the file exits 1"
t_expect_out "was not asked for" "a remapped row not asked for is named"

t_summary

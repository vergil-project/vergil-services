# 0005: Remapping the migrated authors to the fleet's forge accounts

This record states the decision behind `bin/services remap-authors` (issue
[vergil-project/vergil-services#123](https://github.com/vergil-project/vergil-services/issues/123)), for epic
[vergil-project/.github#2172](https://github.com/vergil-project/.github/issues/2172). The change adds a cutover step, C1,
and a trial step, T1 between steps 6 and 7 of the plan; the owner approved the design on 2026-12-19. Its
accounts file is shared with vergil-project/vergil-tooling#5903, which moves ghost items to the user agent.

## Context

On 2026-12-19, at step 9 of T1 ([vergil-project/vergil-services#95](https://github.com/vergil-project/vergil-services/issues/95)),
every migrated issue and pull request in `vergil-project-trial` came back from the forge API as authored by `Ghost`
(user id -1), with `original_author` empty. All 14,240 of them. The database keeps the authors: each row has
`poster_id = -1` with `original_author` and `original_author_id` set. `vergil-tooling#5905` and `#5913`, for example,
hold `wphillipmoore` with GitHub ID 3788880.

Forgejo 17's API conversion (`services/convert/issue.go`, branch `v17.0/forgejo`) does not fill `OriginalAuthor`, so
through the API the history is unattributed. The fleet's agents work through the API, and the trust layer judges
comments by author. After cutover every migrated record would read as `Ghost`: the history, the rulings and the review
records.

Forgejo already has a remedy for the same situation. When a user links an external GitHub account, Forgejo sets each
migrated row's poster from the account's GitHub ID (`original_author_id`). That is `UpdateMigrationsByType`, which
this record reads from the source on branch `v17.0/forgejo` (see the decision below).

## Decision

`remap-authors` does what Forgejo does when a user links an external account, for each mapped fleet account and for
one org at a time:

1. **Five tables**, the five Forgejo's `UpdateMigrationsByType` updates, and no other. Its calls are
   `UpdateIssuesMigrationsByType`, `UpdateCommentsMigrationsByType`, `UpdateReleasesMigrationsByType`,
   `UpdateReactionsMigrationsByType` and `UpdateReviewsMigrationsByType` (`services/externalaccount/user.go`). The
   functions are in `models/issues/issue_update.go`, `models/issues/comment.go`, `models/repo/release.go` and
   `models/issues/review.go`, and reactions and reviews are scoped by `migratedIssueCond` (`models/issues/issue.go`).
   The columns are `issue.poster_id`, `comment.poster_id`, `release.publisher_id`, `reaction.user_id` and
   `review.reviewer_id`. Review comments are rows of `comment`, so they are covered by its update.
2. **Mirrored UPDATEs.** Each UPDATE sets the author column to the forge account's ID and clears `original_author` and
   `original_author_id`, as Forgejo's own functions do. Clearing the GitHub ID is what makes a second run remap nothing.
3. **Scope.** Each UPDATE is limited to the rows of the named org's repositories whose `original_service_type` is 2
   (`GithubService`, `modules/structs/repo.go`). Forgejo's own functions are not scoped to an org, so this scope is
   added here. Rows are keyed by the repository (`issue`, `release`) or by the issue (`comment`, `reaction`, `review`).
4. **One transaction.** The preflight reads run first and change nothing. The UPDATEs and the counts of the rows left run
   in one `psql` transaction, with `ON_ERROR_STOP`, so a failure rolls all of it back.
5. **Refusals before any change.** An org that the forge does not hold is refused, and so is a mapped account with no
   forge user. Every missing account is named in one error, and `remap-authors` creates no account.

The command is `bin/services remap-authors --org <forge-org> --accounts <file>`. It lives in `lib/remap.sh`, and
`docs/operating.md` says when the owner runs it: after `migrate` and the token check, before the cutover's verify.

## The accounts file

The file is the cutover accounts file, `cutover/<org>/accounts.toml` in vergil-project/.github, which the fleet's
`vrg-cutover` reads for each account's `login` and `type`. `remap-authors` reads two more optional keys:

- `forge_login`, the account's login on the forge, a string;
- `github_id`, GitHub's numeric user ID, an unquoted positive whole number of at most 18 digits.

An entry with **both** keys is mapped. An entry with **neither** is deliberately unmapped: its rows are left as they are
and counted. An entry with **one** of them is an error that names the account. The parser is strict: a line that is
not a blank, a comment, a `[[account]]` table or one of those keys is an error that names its line number and never
prints the line's content. The logins are compared case-insensitively. Two mapped accounts may not share a `github_id`
or a `forge_login`. The file must hold at least one `[[account]]` and at least one mapped entry.

The owner fills in each `forge_login` and decides each bot. A bot the owner does not map has neither key.

## Why the GitHub ID is the key

The rows carry `original_author_id`, GitHub's numeric ID, and not a login. A login can be renamed on GitHub, and a
different account can later take the old one, so a match on the login alone could attribute a row to the wrong account.
The ID does not change, so the mapping is keyed by it, and the login is kept for the output and for the owner's record.
The logins in the file are checked for duplicates only so that the file stays unambiguous.

## Why a SQL transaction, not the API

The design assumes that the forge's API has no call that sets a migrated item's author. This change did not check
Forgejo 17's route list for one, so that assumption is judgment, not a verified fact. The database path is what
Forgejo's own link uses, and it is the one the command takes. The command reaches the database through
`forgejo_db_query`, as the forge's database owner, the same path `migrate` and `migrate-token-check` use. The
`migrator` account is an administrator that exists only to run migrations, so the command does not act through it.

## Consequences

- **`original_author` text is cleared.** An item the command remaps loses the text Forgejo kept in `original_author`,
  just as Forgejo's own remap clears it. The GitHub ID is cleared with it. The record of who wrote a migrated item is
  then the forge account the remap set, not the text.
- **Rows with no mapping stay `Ghost`.** They are left as they are and counted in the output, per table and GitHub ID.
  A row with no mapping keeps reading as `Ghost` through the API. That is intended: it is the owner's treatment of the
  account, and the output names it.
- **A rerun after another migrate.** A later `migrate` of another repository brings rows with `original_author_id`
  set. Those rows are unmapped until `remap-authors` runs again, and the next run remaps only the newly migrated rows
  that the accounts file maps. The command is safe to rerun for that reason.
- **The command is a database write, on the live forge.** It is in `LOCKED_COMMANDS`, so it runs under the lifecycle
  lock, and it refuses without a change when a preflight fails. It has no dry run; the counts it prints are the
  record of what it did.

## Live check

The live check is T1's re-run, which repeats step 9's attribution sample on `vergil-project-trial`, and C1, the
cutover's own run of the same check on the real org. Each reads a sample of the migrated items through the API, and
confirms each fleet account's items are authored by its forge account, and that a second run changes nothing. Nothing
in this change touches a live VM or database: the tests use stubbed database output, and the live run is the owner's.

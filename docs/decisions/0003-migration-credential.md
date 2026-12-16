# 0003: Where the migration's GitHub credential lands

This record answers one question for epic
[vergil-project/.github#2172](https://github.com/vergil-project/.github/issues/2172), plan task 2:
after `POST /repos/migrate` has run with a GitHub token, where does Forgejo keep that token, or an
encrypted form of it? The clean-up in `lib/migrate.sh` is written to the answer, so the answer decides
whether `migrate-token-check` can ever fail for the right reason.

## Status: the probe has not been run

The plan's step 0 is a probe on a throwaway Forgejo v17 instance, with a real GitHub token, that reads
the database during and after one migration. **It has not been run.** The task that builds the commands
ran in an agent session with no Forgejo instance to throw away and no GitHub token, and the plan allows
for this: "the clean-up is written to hold either way". So this record states the two accounts of the
forge's behaviour that the plan's reviews gave, builds a clean-up that is correct under both, and names
what the probe must read. The trial migration (plan task T1, step 4) proves the clean-up on the real
data and **completes this record**: the section "Probe results" below is filled in there, and any place
it names that the check does not examine becomes a change to `migrate-token-check` before the cutover.

## The two accounts

Neither was checked against code in the workspace. Both rest on what the reviewers know of the Gitea
source that Forgejo inherits, and they contradict each other.

- **A row is left (plan review P1.S1).** The migration is queued as a row of the `task` table
  (`CreateMigrateTask`), whose `payload_content` holds the migration's options with the credential
  encrypted under the instance `SECRET_KEY` (`auth_token_encrypted`), the plaintext fields blanked. A
  search of a database dump for the token's text never matches, and the encrypted copy sits in every
  later snapshot next to the key that decrypts it.
- **No row is left (plan review P2.S2).** The API path, `POST /repos/migrate`, runs the migration
  synchronously in the request (`migrations.MigrateRepository`); only the web interface queues a `task`
  row. Then there is nothing to delete, a check on rows passes trivially, and an encrypted copy kept
  elsewhere is invisible to a plaintext search.

## Decision

The clean-up does not depend on which account is right.

1. **After each repository's migration has finished**, `migrate` looks for that repository's migration
   rows in the `task` table (`type = 0`, the repository's owner and name). A row that is queued or running
   (status 0 or 1) stops the run, deleting nothing. A finished, stopped or failed row is deleted, and the
   delete is read back by its count. With no row, nothing is deleted and the run goes on. The statuses
   are Forgejo's `TaskStatus` values (queued 0, running 1, stopped 2, failed 3, finished 4), taken from the
   Gitea source and unverified here: the probe confirms them.
2. **`migrate-token-check` then fails** on any of these, naming each finding and never printing the token:
   - any migration row left in the `task` table, whatever its status;
   - any repository whose stored clone URL (`repository.original_url`) holds a credential, that is, a
     `://user@` part: the one other place the plaintext account puts it;
   - the token's text anywhere in the database: a `pg_dump --data-only` read in the VM, the token passed
     on the script's stdin and into the matcher through a process substitution, so it is no process's
     argument, naming the table and the first column of the row. The plan names `grep -F -c`; the check
     uses `awk`'s `index()` instead, the same fixed-string match, because the same pass must name the table
     and row. The dump's own exit status travels in its last line, so a dump that failed is never read as
     a clean one.
3. **An encrypted copy kept outside `task`** cannot be found by text. The probe decides whether one
   exists; if it does, its place becomes a further query in `migrate-token-check` and a stubbed case in
   `tests/check-migrate.sh`, before the cutover.

## What the probe reads

On a throwaway Forgejo v17 instance (as record `0001`'s spike ran), migrate one small public repository
through `POST /repos/migrate` with a fine-grained read-only token, then read the database:

- whether a `task` row exists during the migration and after it, and its `status` and `type` values;
- the row's `payload_content`: which fields hold the credential and in what form;
- the repository's `original_url` and any other column that holds the clone address;
- every other table or column the token's text, or an encrypted form of it, can be found in (a dump
  searched for the plaintext, and a diff of the dump before and after for what changed);
- whether the migration's HTTP request returns only once the migration has finished.

Revoke the probe's token when it ends.

## Probe results

Not recorded yet. Filled in by plan task T1, step 4.

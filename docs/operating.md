# Operating the services host

How the owner runs the services host day to day: restarts, backups and their retention, restore,
growing the disk, erasure and the patch routine. [README.md](../README.md) describes the commands; this
page says when to use them. Every `bin/services` command runs on the Mac, by the owner or by the host
session the owner runs within its limits.

The [architecture diagram](diagrams/services-host.svg) shows the host these procedures act on: the Mac,
the `services` VM, its stack, runner and data disk, and the boundaries between them.

## Table of Contents

- [One Mac](#one-mac)
- [Planned restarts](#planned-restarts)
- [Backups](#backups)
- [Retention](#retention)
- [Restore](#restore)
- [The restore test](#the-restore-test)
- [The schedule](#the-schedule)
- [Finder files on the Mac](#finder-files-on-the-mac)
- [What a snapshot does not carry](#what-a-snapshot-does-not-carry)
- [After a restore or a manual data reset](#after-a-restore-or-a-manual-data-reset)
- [Orgs and visibility](#orgs-and-visibility)
- [Reading the forge's state as the administrator](#reading-the-forges-state-as-the-administrator)
- [Migrating an org](#migrating-an-org)
- [Changing the agents team's units](#changing-the-agents-teams-units)
- [Renaming the forge's accounts](#renaming-the-forges-accounts)
- [Erasing the data disk](#erasing-the-data-disk)
- [Growing the disk](#growing-the-disk)
- [The patch routine](#the-patch-routine)
- [Changing the template or the packet filter](#changing-the-template-or-the-packet-filter)
- [Where the stack lives in the VM](#where-the-stack-lives-in-the-vm)

## One Mac

The services host runs only on the MacBook Pro in this epic. Moving it between the Macs, with a fence
against running on two Macs at once and a way back from a failed move, is a follow-on item
([vergil-project/.github#2060](https://github.com/vergil-project/.github/issues/2060)) that waits for
HenoclesOne's arrival. No command here moves the data disk to another Mac. The list under
[What a snapshot does not carry](#what-a-snapshot-does-not-carry) is recorded for that item.

## Planned restarts

macOS installs no updates unattended: security responses stay automatic, and every other update waits for
the owner. Before any restart, the owner runs:

```sh
bin/services down
```

and after logging back in:

```sh
bin/services up
```

An unplanned restart (a crash, a power loss) is recovered by the next `bin/services` command: it finds the
lifecycle lock left by the earlier boot, takes it over, logs that to `backup.log` and names any snapshot
directory that holds an image but no marker (a backup the restart interrupted, to remove by hand). The
owner then checks `bin/services status` and, if in doubt, runs the restore test on the newest snapshot.
Postgres recovers from an unclean stop on its own, but a flush may not reach stable storage on the Mac, so a
power loss can lose the latest committed transactions. That is the accepted risk of an unplanned restart.

The services VM's address on `user-v2` is held by `~/.lima/_networks/user-v2/leases.json`, which the
`user-v2` daemon saves when it stops cleanly, and by `up`, which exits 1 when the VM's address is not
`SERVICES_ADDRESS`. After an unclean stop of the daemon (a crash, a forced kill, or a reboot without
stopping it) the address is not guaranteed. If `up` then exits 1 on the address, start the services VM
before any agent VM (the first VM to start with no saved lease gets `.1`), and see
[The network](../README.md#the-network) in the README.

The VM's MAC on `user-v2` is the guest's `eth0` MAC. `limactl list --json`'s `config.networks[].macAddress` is not the guest's MAC under `user-v2`, and the
template's pin does not apply there, so `bin/services` does not use that value. `bin/services status` prints the guest's `eth0` MAC, read in the VM
(`guest mac: ...`): it is the MAC that `leases.json` maps to the VM's address.

When the VM runs and its data disk holds the stack, `bin/services status` also prints one state line per service: `service forgejo: running, database
pass` (the container runs, and the health endpoint's database check passes), `service postgres: running`, `service runner: active
(forgejo-runner.service)`, `runner name: services-runner` (the name the forge stores for the runner, read back from its `action_runner` table once
Postgres runs), `runner labels: ["debian","node"]` (the labels the forge stores, read back from the same table's `agent_labels` column) and `hosts: forge.home.arpa
resolves to 127.0.0.1`. A service that is down, a hosts check that fails, a stored runner name other than `services-runner`, or stored labels other than
`["debian","node"]` makes `status` exit 1 and names it on stderr (for example `services: forgejo is not running`); a service that is down gets no `running` line.

## Backups

`bin/services backup` takes a snapshot of the data disk. It stops the stack cleanly and then the VM, copies the
disk's image with `lib/sparse_image.py`, and checks that the VM stayed stopped throughout. That helper reads and
writes only the image's allocated extents, so the copy and its hash take the time the data takes, not the
256 GiB logical size, and the copy stays sparse. It returns the canonical hash of what it read from the source. The
backup then writes the manifest and starts what was running again. With the VM up, it hashes the copy with the same
canonical hash and compares it with the source's, and checks the copy's size. It then runs `verify` on the new
snapshot and, only when that passes, retention.

The VM is stopped only for the stop, the copy and the manifest. The step-3 run on 2026-12-14, before this change,
took 35 m 43 s, and the forge was down for about 19 minutes. The spike's estimate of about 280 seconds did not hold
on the live Mac. Since #69 the copy reads and writes only the allocated extents. One live backup after that change,
on 2026-12-15, took 18 s in total, with 16 s of downtime. That is one measurement, not a guarantee: each run's
`downtime` line in `backup.log` gives that run's figure, as described under the snapshot table below.

A snapshot that fails any check is deleted by the backup that made it, and the command exits 1: a VM that
did not stay stopped, a copy whose hash differs, or a copy over the size bound (1.10 times the source's
`du -k` plus 64 MiB, which a copy that filled out to the full disk size exceeds). A snapshot whose `verify`
fails is kept, so the owner can look at it, and nothing is pruned.

Each snapshot is a directory of the snapshot directory (`~/dev/services-snapshots/` by default, mode `0700`,
outside every agent VM mount):

| File | Holds |
|---|---|
| `datadisk` | The disk's image. It holds every instance secret. |
| `manifest.txt` | The disk's name and size, the Forgejo image's tag and digest, the time, `pre-upgrade` when so taken, and the source image's canonical sparse hash (`sparse_sha256`). A snapshot made before #69 holds `sha256`, the full-image hash, instead. |
| `.vrg-services-snapshot` | The marker: only a directory with it is a snapshot, and retention touches nothing else. |
| `status` | `verified <time>`, `restore-test passed <time>` and `upgrade-succeeded <time>` lines, and `restart failed <time>` when the VM did not start again after the copy of a backup whose snapshot was kept, whether it verified or not (the `verified` line stays as it is). |

`bin/services verify <snapshot>` recomputes the image's hash and compares it with the manifest: the sparse hash of
a `sparse_sha256` manifest, or the full sha256 of an older one. `restore` and the restore test refuse a snapshot
that fails it. `backup.log` in the snapshot directory gets one line for every run: the time, the snapshot and the
outcome. A backup also logs, in order, one line per phase it completed, in the form
`<UTC time> <snapshot> phase <name> <N>s`, where `<name>` is `stop`, `copy`, `restart` (when the VM is
restarted), `copy-hash`, `verify` or `prune`. The copy phase is followed by `copy read <bytes> bytes of data`.
At the end come `downtime <N>s` (from the stop to the end of the restart, or to the manifest when the VM is not
restarted, and `0s` when it was not running) and `total <N>s`. The last line is the run's outcome:

- `ok` for a good run;
- `verified, but the VM did not restart` when the snapshot verified but the VM did not start again after the copy;
- `verified, but retention could not delete every released snapshot` when the snapshot verified but a prune failed;
- `verified, but the VM did not restart and retention could not delete every released snapshot` when both happened.

The three non-`ok` outcomes print the same outcome for the snapshot, and exit 1. A run whose VM did not start
again records `restart failed <time>` in the snapshot's `status`. A failed verify keeps the snapshot and logs
`failed: verify (kept, nothing pruned)`, and its `status` still records `restart failed` when the VM did not
start again. A copy that is discarded after a failed restart logs its failure outcome with `; the VM did not
restart` appended, since the snapshot is deleted. A failed run never ends in `ok`. When `backup.log` cannot be
written, the run still restarts the VM and finishes the snapshot, but it prints an error naming the log, prints
no `ok`, and exits 1: it has no durable record. The `downtime` line is the figure for that run.

`bin/services status` shows the newest verified snapshot and its age, and when a restore test last passed.
When that snapshot's `status` holds `restart failed`, it also prints `last backup: verified, but the VM did
not restart afterwards (<time>)` and warns that the VM did not start again after the newest backup; run
`bin/services up` if the VM is still down. It warns when the newest verified snapshot is older than two days, when the snapshot directory is excluded
from Time Machine (it must stay included: that is how the snapshots are backed up) and when a Time Machine
destination's last known encryption state is not `Encrypted`. `backup` prints the last two warnings too.

## Retention

After a new snapshot verifies, `backup` keeps:

- the newest seven verified snapshots;
- the newest snapshot that passed a restore test;
- the newest snapshot taken before an upgrade (`backup --pre-upgrade`), until an upgrade has succeeded.

It deletes every other directory of the snapshot directory that carries the marker, and nothing else: a
directory it did not make is never touched. No command deletes a snapshot in any other situation, so a
snapshot the owner no longer wants is deleted by hand.

Each snapshot holds the instance secrets, which is why the set is bounded. The bound covers the copies on
the Mac only. Time Machine backs the snapshot directory up and keeps its own history of it, so a snapshot
that retention deleted can still sit in Time Machine's history. The controls for those older copies are:

- The Time Machine destination must be encrypted. The CLI can only warn, from the last known state macOS
  reports; the owner's attestation at D1 is the control.
- The bound on the snapshots, as above, which limits how many copies exist.

No command rotates the instance secrets, and this repository has no tested procedure for doing so. The secrets
are made once, on the first `bootstrap`. Changing one by hand on the data disk is not supported here, so it is not
a control for older copies. [rotate-agent-token](#after-a-restore-or-a-manual-data-reset) rotates the agent token
only, and that is the only rotation the CLI offers.

## Restore

`bin/services restore <snapshot> <new disk name>` writes a verified snapshot into a new disk and never over an
existing one. With the VM stopped (`bin/services down`) it:

1. verifies the snapshot, and refuses a disk name that already exists;
2. imports the image with `limactl disk import`;
3. excludes the new disk's directory from Time Machine (an imported disk is not excluded until it is);
4. records the new disk as the active disk, and recreates the `services` instance with it attached, leaving
   the VM stopped.

It prints the new and the earlier disk's names. The earlier disk is neither deleted nor changed. The switch
needs no edit of `config.env`. Run `bin/services up` next, then `bin/services rotate-agent-token`.

## The restore test

`bin/services restore-test` restores the newest verified snapshot (or the one named) into a throwaway VM
with no shared network and no port forwarded to the Mac. Inside it, the test checks the restored owners and
modes, that Postgres opens Forgejo's database and that Forgejo's `/api/healthz` passes on the VM's own loopback,
read as `status` reads it (with no sign-in). It then
deletes the throwaway VM and disk, whatever the outcome, and records `restore-test passed <time>` or
`restore-test failed <time>` in the snapshot's `status` file. It does not need the live VM stopped. The result is also appended to `backup.log`; a restore test whose result cannot be logged prints an error naming that log, prints no pass, and exits 1, while `status` still records the real result.

The throwaway VM's packet filter accepts Lima's SSH from the user-mode network's subnet (`192.168.5.0/24`), not from user-v2's gateway as the live VM's does; nothing else about its ruleset changes.

Run it after a backup that changed the snapshots, after a change to the stack, and by hand whenever
`status` shows that the last pass is old. A run that reports a throwaway name already in use, or one it could
not delete, leaves those names for the owner: each holds a copy of a snapshot, so delete them by hand with
Lima's own command.

## The schedule

`bin/services schedule install` loads two per-user launchd agents, which run without root, and it refuses to run as root:

- `backup --scheduled` every day at `SERVICES_BACKUP_TIME` (03:30 by default);
- `restore-test --scheduled` every week, on `SERVICES_RESTORE_TEST_DAY` (Sunday) at `SERVICES_RESTORE_TEST_TIME`
  (04:30), after the backup.

Their output goes to `backup.log` in the snapshot directory. The daily backup stops the VM for the copy, so Forgejo
is unreachable for the `downtime` the run logs each day (the step-3 run before #69 took 35 m 43 s in total, and the
forge was down for about 19 minutes; since #69, one live backup on 2026-12-15 took 18 s with 16 s of downtime, one
measurement); the weekly restore test does not stop
the live VM. A Mac that is asleep at a scheduled time runs the job at its next wake. A scheduled backup that
finds the lifecycle lock held (an `up`, `rebuild` or `upgrade` is running, say) skips at once and writes a
`skipped: lifecycle lock held by ...` line to `backup.log`; `bin/services status` shows the newest one, so
look there when a backup seems to have been missed. The weekly restore test instead waits up to six hours for
the lock, since the daily backup may hold it, and then skips and logs the same line if the lock is still held.
`bin/services status` warns when no restore test has passed in the last eight days, so a missed weekly test
is visible.

`bin/services schedule status` prints whether each agent is loaded and when it next runs.
`bin/services schedule remove` unloads both agents and deletes their plists. The plists run this checkout's
`bin/services`, so after moving the checkout run `bin/services schedule install` again.

## Finder files on the Mac

Finder can leave a `.DS_Store` in a directory it has shown. Lima 2.3.1's `limactl` reads every entry of `~/.lima/_disks/` as a disk and every entry of `~/.lima/` as an instance, so a
`.DS_Store` there made `limactl` fail with ``identifier `.DS_Store` must match ...`` (seen on `bin/services backup`).
Two rules deal with this:

- **Removal before `limactl`.** The `limactl` function in `lib/config.sh` runs before the real tool. For each of
  `~/.lima/_disks` and `~/.lima` it removes a regular file named exactly `.DS_Store`, and prints one line on stderr
  saying so (`services: removed Finder's .DS_Store from <dir> (limactl 2.3.1 reads every entry there as a disk or
  instance)`). A symlink or a directory named `.DS_Store` is left alone, and so is every other entry, such as `._*`
  and `README`. The call's exit status and stdin are `limactl`'s own. If the removal fails, the command prints an
  error and does not run `limactl`.
- **Explicit skip in the listings `bin/services` makes itself.** `is_finder_file` in `lib/config.sh` is true for
  exactly `.DS_Store` and `._*`. The snapshot listings skip those names by name. The glob they use never matches a
  dotfile, so this is a guarantee that Finder files are never taken for snapshots, not a fix for a failure seen so
  far.

Where `bin/services` lists a directory on the Mac:

- `lib/snapshot.sh` `_snapshots_newest_first` and `lib/vm.sh` `_unmarked_snapshots`, which glob
  `${SERVICES_SNAPSHOT_DIR}/*/`: both skip Finder files by name.
- `limactl disk list --json`, which reads `~/.lima/_disks/`: `lib/disk.sh`, `lib/snapshot.sh`, `lib/vm.sh`,
  `lib/restore_test.sh`. These calls go through the wrapper above.
- `limactl list --json`, which reads `~/.lima/`: `lib/disk.sh`, `lib/hosts.sh`, `lib/vm.sh`, `lib/restore_test.sh`.
  These calls go through the wrapper above.
- `lib/migrate.sh` `_egress_open_logs`, which globs `egress-*.log` in the config directory. Its pattern cannot match a
  Finder file, so nothing is skipped there.

Not on the Mac: `ls -A` in `lib/forgejo.sh` and `find` in `lib/restore_test.sh` read the services VM's own
filesystem, not the Mac.

The wrapper is a workaround for Lima 2.3.1's behaviour. An upstream Lima report, asking Lima to ignore Finder files,
is proposed and not yet filed. The removal stays until a Lima release no longer needs it.

## What a snapshot does not carry

A snapshot is the data disk, and nothing of the Mac. Moving the host, or rebuilding the Mac, needs these as
well:

- the Mac's `/etc/hosts` line, `127.0.0.1 forge.home.arpa`;
- `~/.config/vergil-services/config.env`, with its `SERVICES_ADDRESS` and `FORGE_PORT`;
- `~/.config/vergil-services/active-disk`, which names the live disk;
- the backup schedule's launchd job;
- the agent token, `~/.config/vergil/forge/wphillipmoore-vergil-user.token` (named `agent-user.token` before
  [#125](https://github.com/vergil-project/vergil-services/issues/125); see [Renaming the forge's accounts](#renaming-the-forges-accounts)).

## After a restore or a manual data reset

Run `bin/services rotate-agent-token` after every restore and after every manual data reset. A restored or
reset forge may not know the agent token the Mac holds, and the Mac's token file is not in a snapshot, so
`setup-accounts` refuses on a mismatch and names this command. Rotation deletes every token of the agent account
(`wphillipmoore-vergil-user`) first and then mints one.

## Orgs and visibility

Every organization and every repository on the forge is public inside the sealed instance; none is private.
Sign-in is still required for every view. This replaces the private-org rule of epic
[vergil-project/.github#1996](https://github.com/vergil-project/.github/issues/1996) section 5.1: the change is
epic [vergil-project/.github#2172](https://github.com/vergil-project/.github/issues/2172) section 7.4. Only the
fleet's accounts exist on the forge, so nothing beyond them is exposed. `home` stays the public scratch org for
ad-hoc repositories Vergil does not manage; nothing managed lives there.

No command assumes an org. Each takes it by `--org` and exits naming the flag when it is missing: `setup-accounts`
and `update-agents-units` take `--org` once for each org they act on, and `protect-repo` takes one `--org` for the
repository's org. To set up orgs, the owner runs:

```sh
bin/services setup-accounts --org vergil-project
```

The command creates each org public, or switches a private one to public, and gives it its `release` and `agents`
teams. It then switches every private repository of each org to public, one line each, and reads each back. A rerun
changes nothing it has already changed. An org with any other visibility is refused, naming it.

## Reading the forge's state as the administrator

A live-change task sometimes checks forge state that only an administrator can see: an org's visibility, its
teams, its private repositories, or its registered runners and their labels. The forge keeps no long-lived admin
token. Each setup run creates a throwaway site administrator and deletes it on the way out, and `forge-admin` is
for the web UI only, so no admin API call is available to a task. The standard admin-level read-back is the
forge's database instead. It runs as a host check with no credential:

```sh
printf '%s\n' "<sql>" | limactl shell services sudo nerdctl exec -i postgres psql -U forgejo -d forgejo -At
```

The SQL goes on standard input. `-At` prints unaligned rows with no header, so a check can compare the output
directly. The read is select only and changes nothing on the forge. Keep every query in this form.

Org visibility, where `0` is public and any other value is not:

```sh
printf '%s\n' "select 'org', lower_name, visibility from \"user\" where type = 1;" \
  | limactl shell services sudo nerdctl exec -i postgres psql -U forgejo -d forgejo -At
```

Teams per org:

```sh
printf '%s\n' 'select u.lower_name, t.lower_name from "user" u join team t on t.org_id = u.id where u.type = 1 order by 1, 2;' \
  | limactl shell services sudo nerdctl exec -i postgres psql -U forgejo -d forgejo -At
```

Private repositories:

```sh
printf '%s\n' 'select owner_name, lower_name from repository where is_private;' \
  | limactl shell services sudo nerdctl exec -i postgres psql -U forgejo -d forgejo -At
```

Registered runners and their labels:

```sh
printf '%s\n' 'select name, agent_labels, deleted from action_runner;' \
  | limactl shell services sudo nerdctl exec -i postgres psql -U forgejo -d forgejo -At
```

A live-change task's step names this database read when it checks forge state. It does not name an admin API call
such as `/api/v1/repos/search` or `/api/v1/admin/runners`, which the forge no longer offers an administrator
token for. The owner ruled this read the standard admin-level read-back, and it answered both checks in
[vergil-project/vergil-services#108](https://github.com/vergil-project/vergil-services/issues/108).

## Migrating an org

The procedure for moving one org's repositories from GitHub onto the forge, as epic
[vergil-project/.github#2172](https://github.com/vergil-project/.github/issues/2172) section 7.4 sets it. It is
repeated for each org: the trial's org first, then the real one. Every step is a `bin/services` command run on the
Mac by the owner; [README.md](../README.md#migrating-an-org) describes the commands.

1. **The token.** The owner makes a fine-grained GitHub token limited to the org, read-only and short-lived, and
   saves it to a file outside every repository, mode `0600`.
2. **The schedule off.** The scheduled backup and restore test assume a forge in steady state, so remove them for
   the migration:

   ```sh
   bin/services schedule remove
   ```

3. **A backup**, by hand, of the forge as it is before the migration:

   ```sh
   bin/services backup
   ```

4. **The account.** `migrator` runs every migration:

   ```sh
   bin/services migration-account create
   ```

5. **The window.** Open the outbound window and keep the log it names. `open` refuses, and inserts no rule, unless the
   forge's one default route goes via the `forgejo_forge-front` gateway and leaves from the front address (see
   [The forge's default route](#the-forges-default-route)); a refusal names the routes it found and `bin/services pin-routes`:

   ```sh
   bin/services egress open
   ```

6. **Migrate**, naming each repository, from the fixed list of the org (nothing is listed from GitHub):

   ```sh
   bin/services migrate --org <forge-org> --from <github-org> --token-file <token file> --repo <name> --repo <name>
   ```

   For each repository, `migrate` sends the import request and then follows the repository's own migration status until
   the import ends. It does not treat the client's request timeout (`MIGRATE_REQUEST_TIMEOUT`, 7200 seconds) as the end of
   the migration. Forgejo keeps importing after the client gives up. On 2026-12-18, at step 4 of T1 (the trial,
   [vergil-project/vergil-services#95](https://github.com/vergil-project/vergil-services/issues/95)), the request for
   `vergil-tooling` timed out after 7200 seconds, and `migrate` stopped before `vergil-vm`, which then had to be migrated
   by hand. Forgejo had finished the import in the background: status 0, 5,882 issues and pull requests, and 9,743
   comments. The import is paced by GitHub's REST quota for the token, 5,000 calls an hour, which is about 1,800 items an
   hour, so a large repository takes hours.

   The statuses are Forgejo's `RepositoryStatus` values, from `models/repo/repo.go` on the v17.0 branch
   ([codeberg.org/forgejo/forgejo](https://codeberg.org/forgejo/forgejo/src/branch/v17.0/forgejo/models/repo/repo.go)):
   `0` ready, `1` being migrated, `2` pending in an ownership transfer and `3` permanently broken. Each repository is
   followed as follows:

   - **Status 0** ends the migration. `migrate` prints the start, the end and the seconds, deletes the finished
     migration's row from the forge's task table, runs the token check, and only then starts the next repository.
   - **Status 1** keeps the wait going. Every `MIGRATE_POLL_INTERVAL` seconds (300 by default) it prints one progress line
     with the repository, its status, its issue, pull request and comment counts so far, and the elapsed seconds.
   - **Status 2, status 3 or any other status** fails the run, naming the repository and the status (`pending transfer`,
     `broken` or `unknown`). No later repository is started.
   - **A repository the forge does not hold** fails the run. After a request that did not end in a created repository (the
     error above says why), it means the migration never started. Otherwise the repository vanished while it was migrating.

   The wait has two bounds, and each is a positive whole number of seconds:

   - **The overall limit**, 43200 seconds (12 hours), counted from the request. Raise it for one run with
     `--max-wait <seconds>`, or set `MIGRATE_MAX_WAIT` in the environment. It fails the run when reached.
   - **The stall check**, 7200 seconds by default (`MIGRATE_STALL_WINDOW`), which is two GitHub quota windows of an
     hour each. If the issue, pull request and comment counts have not changed for that long, the run fails, naming the
     repository and its counts.

   Every bound is checked before the first request is sent. A repository that already exists on the forge is still
   refused before any repository is migrated.
7. **The window closed**, as soon as the last repository has migrated; `close` lists the destinations the migration
   reached, and `up` refuses to start the stack while a window is open:

   ```sh
   bin/services egress close
   ```

8. **The token check**, once more, on its own:

   ```sh
   bin/services migrate-token-check --token-file <token file>
   ```

9. **Remap the authors.** Through the forge's API, every migrated issue, pull request and comment reads as `Ghost`,
   although the database keeps each one's author. `remap-authors` sets the author of the org's migrated rows to the
   fleet account that the accounts file maps (the decision is in
   [docs/decisions/0005-remap-authors.md](decisions/0005-remap-authors.md)):

   ```sh
   bin/services remap-authors --org <forge-org> --accounts <accounts-file>
   ```

   On 2026-12-19, at step 9 of T1 (the trial, [vergil-project/vergil-services#95](https://github.com/vergil-project/vergil-services/issues/95)),
   all 14,240 migrated issues and pull requests of `vergil-project-trial` came back from the API as authored by `Ghost`
   (user id -1), with `original_author` empty. The database held each one's `original_author` and `original_author_id`,
   and `poster_id` was -1. Forgejo 17's API conversion does not fill in the original author, so the history was
   unattributed. The fleet's agents judge comments by author, so every migrated record would read as `Ghost` after
   cutover. This step is [vergil-project/vergil-services#123](https://github.com/vergil-project/vergil-services/issues/123).

   What it does:

   - **The rows.** It changes the five tables that Forgejo 17 remaps when a user links an external account:
     `UpdateMigrationsByType` in
     [services/externalaccount/user.go](https://codeberg.org/forgejo/forgejo/src/branch/v17.0/forgejo/services/externalaccount/user.go)
     calls five `Update...MigrationsByType` functions on branch `v17.0/forgejo`, and no other table is remapped by it.
     The five are `issue` (issues and pull requests; `poster_id`), `comment` (comments and review comments; `poster_id`),
     `release` (`publisher_id`), `reaction` (`user_id`) and `review` (`reviewer_id`). They are in
     [models/issues/issue_update.go](https://codeberg.org/forgejo/forgejo/src/branch/v17.0/forgejo/models/issues/issue_update.go),
     [models/issues/comment.go](https://codeberg.org/forgejo/forgejo/src/branch/v17.0/forgejo/models/issues/comment.go),
     [models/repo/release.go](https://codeberg.org/forgejo/forgejo/src/branch/v17.0/forgejo/models/repo/release.go) and
     [models/issues/review.go](https://codeberg.org/forgejo/forgejo/src/branch/v17.0/forgejo/models/issues/review.go).
   - **The scope.** Only rows in the named org's repositories whose original service is GitHub are changed. Each
     `UPDATE` matches one GitHub user ID, and sets the forge account's ID as the author, then clears `original_author`
     and `original_author_id`, as Forgejo's own remap does.
   - **One transaction.** Every change runs in one `BEGIN` and `COMMIT`. A failure rolls all of it back, and the command
     says so.
   - **Idempotent.** The second run finds no row with the GitHub IDs it had cleared, so it remaps 0 rows.
   - **Rows with no mapping** stay as they are and are counted. Their author still reads as `Ghost` through the API, and
     the output lists each GitHub ID and how many of its rows are left.
   - **It refuses before any change** if the org is not on the forge, or a mapped account has no forge user. It names
     each missing account and its forge login, and creates none: create each forge user first.
   - **The output** prints, for each table and mapped account, `remapped <table> <forge login> (github id <id>): <n>
     remapped`; for each table and GitHub ID with rows left, `left <table> github id <id> (<name>): <n> left with no
     mapping`; and a total, `remapped <N> rows in <org>; <M> rows left with no mapping`. It exits 1 on any failure.

   Run it after `migrate` and the token check, and before the cutover's verify. The owner runs it.

   The accounts file is the cutover accounts file (`cutover/<org>/accounts.toml` in
   [vergil-project/.github](https://github.com/vergil-project/.github)). Each `[[account]]` table carries two optional
   keys, which `remap-authors` reads, besides `login` and `type`:

   ```toml
   # the cutover accounts file; the values here are fictional
   [[account]]
   login = "example-agent"
   type = "agent"
   forge_login = "example-agent-forge"
   github_id = 1000001

   [[account]]
   login = "example-bot[bot]"
   type = "bot"
   ```

   - `forge_login` is the account's login on the forge, a string.
   - `github_id` is GitHub's numeric user ID, an unquoted whole number. It is the key: the rows carry the ID, not the
     login, so a login alone is never matched.
   - **Both** keys map the account. **Neither** leaves it deliberately unmapped, and its rows are counted. **One** is
     an error that names the account.
   - The owner fills in each `forge_login` and decides each bot: a bot the owner does not map has no keys.
   - The file is read strictly. Any other key, a line that is not a table, key or comment, or a key before the first
     table, is an error that names the line number. The logins are compared case-insensitively, and no two mapped
     accounts may share a `github_id` or a `forge_login`.

   A GitHub account's numeric ID is the `id` field of `https://api.github.com/users/<login>`. For a GitHub App, use
   the ID of its `[bot]` user.
10. **Protect and verify.** `bin/services protect-repo` for each repository, then the cutover's verify. These are
   the cutover tools' steps, not this page's.
11. **Once verify is clean:** lock the account, revoke the GitHub token on GitHub, take a backup, restore-test that
    backup by hand (it must pass), and put the schedule back:

    ```sh
    bin/services migration-account lock
    bin/services backup
    bin/services restore-test
    bin/services schedule install
    ```

If the VM restarts while the window is open, the rules are gone, and the log still reads open: run
`bin/services egress close`, which says the rules are gone and ends the window. If the VM is stopped when you close,
`close` does not read the kernel log, says so, lists no destinations and still exits 0. To migrate a repository again,
open the window again and close it afterwards. The reasons for the window's form are in
[docs/decisions/0004-migration-egress.md](decisions/0004-migration-egress.md), and where the token can land in
[docs/decisions/0003-migration-credential.md](decisions/0003-migration-credential.md).

## Changing the agents team's units

The units of the `agents` team are the constant `FORGE_AGENTS_UNITS` in `services/forgejo/setup-accounts.sh`.
`bin/services setup-accounts` creates the team with those units. On a forge that already holds the team, setup
only checks them, and it refuses a team whose units differ. So when that constant changes on a live forge, the
owner runs this once, on the Mac, after the change is on the checkout, with one `--org` for each org whose team
holds the old units:

```sh
bin/services update-agents-units --org vergil-project
```

The command brings each named org's existing team's units to the constant, through the run's throwaway
administrator, and reads each team back. It is safe to re-run: when the units already match, it sends nothing and says so. It takes
the lifecycle lock, so it does not run while another command holds it. It changes no member, no repository and
no `can_create_org_repo`, creates no account, and prints no password or token. `bin/services up` does not apply
the change; only this command does.

## Renaming the forge's accounts

The forge's two fleet accounts were created under their legacy logins: `pmoore` for the human and `agent-user` for
the agent. Their configured names are `wphillipmoore` and `wphillipmoore-vergil-user` (`FORGE_HUMAN_USER` and
`FORGE_AGENT_USER` in `config.env`; the defaults are in `lib/config.sh`). The owner runs the rename on the Mac, with
the forge up, and then reads the accounts back with setup:

```sh
bin/services rename-forge-users
bin/services setup-accounts --org vergil-project
```

**(a) The command.** `rename-forge-users` takes no arguments. Human first, then agent, it renames each legacy login to
its configured name with Forgejo v17's admin rename: `POST /api/v1/admin/users/{username}/rename` with the body
`{"new_username":"<name>"}`, answered 204 (Forgejo v17.0.2: the route is in `routers/api/v1/api.go`, the admin user
routes, and the handler `RenameUser` is in `routers/api/v1/admin/user.go`). It is a live action: the forge must be up,
and it takes the lifecycle lock and runs through a throwaway administrator, which it deletes. Each account keeps its
ID, so its sessions and personal access tokens, its team memberships and its repositories are kept.

**The old names are redirects.** After a rename, Forgejo does not answer 404 for the old name; it keeps a redirect,
and the old name answers 307 to the same path under the account's new name. The Forgejo 17.0.2 source for this is
`models/user/redirect.go` (`NewUserRedirect` records the lowercased old name against the user's ID, and
`GetUserRedirect` looks it up); `services/context/user.go`, `userAssignment` (used by the API), which looks the redirect
up when no user has the name and answers 404 when there is none; and `services/context/context_response.go`,
`RedirectToUser`, which loads the user by ID and answers `http.StatusTemporaryRedirect` with a Location under the user's
current name. So `GET /api/v1/users/pmoore` answers 307 with Location `.../api/v1/users/wphillipmoore`, and it answers 404
only once the redirect is gone. The command never follows a redirect. It reads the 307 and its Location, and since the
redirect is resolved by ID, a Location that names the configured name is the same account that had the legacy name's ID.

Before it renames anything, the command reads both names of each pair and checks the agent's token file. Each pair is
decided by what its two names read as. The legacy login is an account and the configured name is absent: the pair is renamed.
The configured name is an account and the legacy login is absent or a redirect to the configured name: the pair is already
renamed, which is reported with its ID and changes nothing. When the legacy login is absent there is no read of it, so
its ID is not compared, and the output says so. Anything else refuses the command, and names the names and what each
read as: both names accounts (the target name is taken), a legacy redirect to another name, a legacy redirect while the
configured name is absent, a configured name that is a redirect, two redirects, neither name on the forge, or a status
other than 200, 307 or 404. When either pair or the token file is refused, nothing is renamed or moved. After each rename,
the new name must read back as an account with the same ID, and the legacy name must answer 307 to the new name or 404;
otherwise the command fails, naming the difference. Last, the agent's token file moves from
`~/.config/vergil/forge/agent-user.token` to `~/.config/vergil/forge/wphillipmoore-vergil-user.token`, with its token and
its mode kept. The move runs whenever the agent is renamed or already renamed, and a file already moved is left alone.

A run that stopped halfway is completed by running the command again. The first live run stopped after the human's
rename, with the agent not renamed; a rerun reports the human as already renamed (its legacy name redirects to the
configured name), renames the agent, and moves the token file. A second full run prints that nothing changed and makes no
rename.

Run the rename before any `setup-accounts` on this forge after the names change. Setup creates an account for each
configured name it does not find, so run beforehand, it would make new accounts beside the legacy ones, and the rename
would then refuse with both names taken.

`setup-accounts --org <org>` then reads everything back. It finds both accounts under their configured names, finds the
agent's token in the moved file and checks it against the forge, and sets each team membership again, which changes
nothing. It sends no limit PATCH when the agent's limits already read back as set, and it mints no token when the file
matches. Pass each org once, as for any setup run.

**(b) What to refresh outside this repo, in order.** The rename changes the forge's logins, so these follow it:

1. The owner's `identities.toml` (`~/.config/vergil/identities.toml`). Remove the temporary `agent-user` entry from the
   `agents` trusted list, which was added for T1 on 2026-12-21. Set the forge identity's `forge_username` to
   `wphillipmoore-vergil-user` and its `forge_token_path` to `~/.config/vergil/forge/wphillipmoore-vergil-user.token`,
   the file the command moved, so do this after the command has run.
2. The agent VMs. `vrg-vm`'s `inject_forge_access` (vergil-tooling,
   `src/vergil_tooling/lib/vm_guest.py`) stores a username. It writes a git credential helper into each guest's global
   git config for the forge origin, `_set_git_helper(transport, origin, identity.forge_username)`, and the helper
   answers `username=<forge_username>`. A guest therefore keeps `pmoore` until `inject_forge_access` runs again with
   the updated `forge_username` from step 1. It runs on each VM start and each session. The guest's token
   (`~/.config/vergil/forge-token`) and its `fj` credential (`fj auth add-token -H <origin>`, which stores a token only,
   with no username) belong to the same user ID, which the rename keeps, so both stay valid. The token file on the Mac
   is the one `forge_token_path` names. No vergil-tooling change is needed for this PR. Whether `forge_username` and the
   forge login should be derived from one setting, rather than configured twice, is a follow-up the owner decides.
3. The owner's git credential for the forge on the Mac: the username stored for `http://forge.home.arpa:<FORGE_PORT>`,
   in the macOS keychain or the git credential store, changes from `pmoore` to `wphillipmoore`. The password or token
   is unchanged.
4. The accounts file's `forge_login` values, in `cutover/vergil-project/accounts.toml` of vergil-project/.github. That
   is a follow-on `.github` task and needs the owner's approval. After it, run the author remap (`remap-authors`) and
   T1 step 10 as the live check.

The forge's sessions and personal access tokens survive the rename, since the ID is the same. Repositories, teams and
memberships are kept.

## Erasing the data disk

Erasing the data disk is a manual step and never a command: the CLI has no reset or erase command for it, and the
template never lets Lima format the disk. The only `limactl disk delete` the CLI runs is the restore test's, on its
own throwaway disk. With the VM stopped, the owner runs Lima's own
command by hand (see [Starting over](../README.md#starting-over)). It destroys the disk's data and its
secrets, so take a verified snapshot first, and remember that Time Machine may hold older copies.

## Growing the disk

Growing is deliberate and run by hand, with the VM stopped. See
[Growing the data disk](../README.md#growing-the-data-disk). Take a snapshot first. The copy and its hash read only
the allocated extents, so growing the disk does not by itself lengthen the time the VM stays stopped: that time
follows the data on the disk, not its logical size. Expect the snapshot to verify at the new size.

## The patch routine

Watching for new point releases is manual in this epic; the architecture roadmap decides how to automate it
(spec section 5.7). To apply a patch release of the pinned major version:

1. A pull request bumps `services/forgejo/versions.env` to the latest point release, each image by tag and
   content digest.
2. Once it merges, the owner pulls `develop` and runs `bin/services upgrade`.

`upgrade` applies whatever `versions.env` pins, for a patch release and for a major upgrade alike. It takes a
pre-upgrade backup first and stops if the backup or its verify fails, leaving the VM stopped so nothing
starts on the new images before a good snapshot exists. It then starts the stack on the pinned images and
reads the running Forgejo version (the release name on its `forgejo --version` line) and each running container's image reference (`Config.Image`, with its tag and digest). It exits 1, naming both
values and the snapshot it took, if either differs from the pins. On success it records the upgrade in the
pre-upgrade snapshot's `status`, which releases that snapshot to retention. It changes no pin itself.

## Changing the template or the packet filter

The packet filter is written by the template's provisioning, and its unit loads it at every boot. A change to
`lima/services.yaml` reaches the running VM only when the VM is recreated:

```sh
git pull          # in this repository's main clone, on develop
bin/services rebuild
```

`rebuild` is `down`, a recreate of the VM from the rendered template, and `up`. It never changes the data
disk's contents, so Forgejo's and Postgres's data survive it, and `up` starts the stack again from the data
disk. It takes the lifecycle lock and needs the VM stopped or absent, which its own `down` ensures. Forgejo
is unavailable while it runs. A backup before it is cheap (`bin/services backup`).

### How the ruleset is loaded at boot

`services-firewall.service` (written by the template) runs `nft -f /etc/services.nft`, which replaces only
`table inet services_fw` (the file declares the table, deletes it and declares it again, in one transaction).
It is ordered before `network-pre.target` and before `containerd.service`, and containerd's drop-in adds
`After=` and `Wants=` on it and an `ExecStartPre` that fails unless the table is loaded. The unit has no stop
action, so stopping it flushes nothing.

Ubuntu's own `nftables.service` is masked: its stop runs a flush of the whole ruleset, which would remove the
rules containerd's CNI plugins install for the container networks (NAT for the published port, isolation
between the bridges) and Lima's `LIMADNS` chain, all of which are installed after the ruleset is loaded. Nothing
in the template restarts or stops it, loads Ubuntu's `/etc/nftables.conf` (which now only includes
`/etc/services.nft`) or flushes the ruleset. `tests/check-template.sh` pins all of this.

`services_fw` alone keeps the internal network (`10.4.1.0/24`) isolated, whatever CNI installs: a new
connection into it from any source outside it is dropped in `forward`, after the forge port's DNAT exception
(which the internal network's own drops precede). The other bridge pair, `bridge` and `forge-front`, carries no
boundary the spec requires and has no rule of its own in `forward`; CNI's isolation between them is defense in depth only.
In `input`, every container bridge range (`@svc_nets`, `10.4.0.0/16`) is held like the internal network: a new
connection from it to any address of the VM itself is dropped, so a listener the VM gains later is covered by default.
No container needs a VM-local service, and the forge port's DNAT is rewritten before routing, so it is forwarded, not
delivered locally. The runner's cache is disabled in `services/forgejo/runner/config.yaml` (it would start two
listeners on every interface, on ephemeral ports), and the after-restart check below fails on any TCP listener that is
not SSH, the forge port, the local resolver or containerd's own loopback port.

The forge has no egress, by decision. Forgejo runs with `OFFLINE_MODE = true`, and a service that needs outbound access
is a new decision, not a loosened rule (`docs/decisions/0001-bootstrap-spike.md`). So `forward` drops every new connection
from a container network out to the shared interface (`ip saddr @svc_nets oifname` the shared interface), and no rule
accepts one. Replies to the forge port's DNAT are established, so clients outside still reach Forgejo. The after-restart
check probes this from `forge-front` to `1.1.1.1:443`, which must time out.

### The forge networks' subnets

The stack's two container networks have fixed subnets, both defined once in `lib/config.sh`: `FORGE_INTERNAL_NET`
(`10.4.1.0/24`, `forgejo_forge-internal`, Forgejo and Postgres only), `FORGE_FRONT_NET` (`10.4.2.0/24`,
`forgejo_forge-front`, Forgejo's published port) and `SERVICES_NETS` (`10.4.0.0/16`, the pool nerdctl draws from,
which the packet filter names as `@svc_nets`). `services/forgejo/compose.yaml` pins each network to its variable,
`lib/forgejo.sh` writes both into `compose.env`, and the template takes `FORGE_INTERNAL_NET` and `SERVICES_NETS`
from the same file, so the firewall's `FORGE_INTERNAL_NET` and the network's subnet cannot disagree. `config_load`
refuses a definition whose subnets are not networks written with their network address, lie outside `SERVICES_NETS`
or overlap each other.

Pinning is the primary control, but nerdctl creates a network only when it is absent, so a network made before the
pin keeps the subnet it had. `up` therefore reads the live subnet of each forge network before it starts the stack,
and refuses to start the stack when one differs from its definition. The refusal names the live subnet and the
defined one, and nothing starts. Once the stack is up, `up` requires both networks to exist on their subnets.
`status` runs the same comparison and exits 1 on a mismatch.

After a mismatch, the network must be created again. `bin/services rebuild` does that: it recreates the VM, whose
containers and networks are on the VM's own disk, and keeps the data disk, so the Forgejo and Postgres data survive
it. Then `up` creates both networks on their defined subnets. A subnet change in `lib/config.sh` is applied the same
way: the template and the networks both change at the next rebuild, and `up` refuses the old networks until then.

The subnets are pinned; the container addresses are not. nerdctl assigns each container an address from its network's pool
in start order, and an address can change on any restart (Forgejo and Postgres have swapped their forge-internal addresses
before). Nothing may depend on a container's address. Everything connects by name, and the checks and probes read addresses
live, from `bin/services status`, or test whole subnets. No address is pinned, and no check compares an address with an earlier one.

### The forge's default route

nerdctl compose ignores `internal: true`, so `forgejo_forge-internal` has a gateway like any other network, and Forgejo,
which is on both forge networks, gets a default route through each. Which one the kernel lists first is not deterministic:
it changes from one start of the stack to the next. On 2026-12-18, at step 3 of T1 (the migration's trial,
[vergil-project/vergil-services#95](https://github.com/vergil-project/vergil-services/issues/95)), the window opened, but
Forgejo's traffic never reached it: its first default route went via `forgejo_forge-internal`, so its traffic left from its
address on that network, and the packet filter's rule for that network dropped it ahead of the window's rules, which match
the front address alone. The choice at start is therefore never relied on.

The stack pins the route. Each start of the stack and each restart of Forgejo does it: `up` (which the backup's restart
and `upgrade` also run), the restore test's throwaway VM, and `app-ini-sync` after it restarts the forge. The pin reads the
gateway of `forgejo_forge-front` from nerdctl and the device from the container's own network namespace, so nothing is a
fixed address or interface name. It deletes every default route of Forgejo that does not go via that gateway, then requires
exactly one default route, via the front gateway. A container with no default route via the front gateway, or a delete that
fails, stops the start with the routes it found, and deletes nothing when no route goes via the front gateway. Postgres, on
`forgejo_forge-internal` alone, is not touched and keeps its route; the packet filter still drops its traffic.

`bin/services pin-routes` runs the same pin on a running VM, for a stack that the pin has not reached. `egress open` checks the
route before it inserts any rule: the forge's one default route must go via the front gateway and leave from the address the
window matches. Otherwise it refuses, names the routes it found and inserts nothing; `pin-routes` then sets the route, and
`egress open` can be run again.

### Checking the services VM after a restart

After `bin/services down` then `bin/services up` (or any VM restart: the backup, a Mac reboot), the services host
session runs this on the Mac. It also runs it after a rebuild. Every line prints `ok:` or `FAIL:`, except the `==`
lines, which are headings that name the part that follows them. The parts after the ruleset check the internal
network, the other container bridges and the VM's listeners; the internal network's expected results are listed under
the next heading.

```sh
VM=services
PORT=3300   # FORGE_PORT
# every bad call also appends to FAILS, so the exit status below is 1 even when bad ran in a $(...) subshell
FAILS="$(mktemp)" || exit 1
vm() { limactl shell "${VM}" -- "$@"; }
ok() { echo "ok:   $*"; }
bad() { echo "FAIL: $*"; echo x >>"${FAILS}"; }
has() { if grep -Eq "$2" <<<"$3"; then ok "$1"; else bad "$1"; fi; }

echo "== the forge answers on its published port"
curl -fsS -o /dev/null "http://127.0.0.1:${PORT}/api/healthz" && ok "from the Mac, 127.0.0.1:${PORT}" || bad "from the Mac"
if health="$(vm curl -fsS "http://127.0.0.1:${PORT}/api/healthz")"; then
  ok "inside the VM, 127.0.0.1:${PORT}"
  has "the database reports pass" '"status": *"pass"' "${health}"
else
  bad "inside the VM, 127.0.0.1:${PORT}"
fi

echo "== the boot order, and nothing that flushes the whole ruleset"
[ "$(vm systemctl is-active services-firewall.service)" = active ] && ok "services-firewall.service is active" || bad "services-firewall.service is not active"
[ "$(vm systemctl is-enabled nftables.service 2>&1)" = masked ] && ok "nftables.service is masked" || bad "nftables.service is not masked"
has "containerd is ordered after services-firewall.service" 'services-firewall\.service' "$(vm systemctl show containerd.service -p After)"
# started_before_firewall FW: reads "NAME START" lines (START in nanoseconds since the epoch) on stdin and prints the NAME of each container that started before FW.
started_before_firewall() {
  awk -v fw="$1" '$2 + 0 < fw + 0 { print $1 }'
}
# The firewall's activation time, in nanoseconds since the epoch. An empty ActiveEnterTimestamp is not
# a time: GNU date turns an empty string into a date, so it is refused before the conversion.
fw_ns=""
fw_ts="$(vm systemctl show services-firewall.service -p ActiveEnterTimestamp --value)" && [ -n "${fw_ts}" ] \
  && fw_ns="$(vm date -d "${fw_ts}" +%s%N)"
case "${fw_ns}" in
  ''|*[!0-9]*) bad "load order: no activation time for services-firewall.service (ActiveEnterTimestamp: '${fw_ts}')" ;;
  *)
    # "NAME START" for each running container, START in nanoseconds since the epoch
    starts=""; cs_ok=yes
    if ids="$(vm sudo nerdctl ps -q)"; then
      mapfile -t idarr <<<"${ids}"
      for id in "${idarr[@]}"; do
        [ -n "${id}" ] || continue
        if name="$(vm sudo nerdctl inspect --format '{{.Name}}' "${id}")" \
          && st="$(vm sudo nerdctl inspect --format '{{.State.StartedAt}}' "${id}")" \
          && ns="$(vm date -d "${st}" +%s%N)" && [ -n "${ns}" ]; then
          starts="${starts}${name} ${ns}"$'\n'
        else
          cs_ok=no
        fi
      done
    else
      cs_ok=no
    fi
    if [ "${cs_ok}" != yes ]; then
      bad "load order: cannot read the containers' start times"
    else
      early="$(printf '%s' "${starts}" | started_before_firewall "${fw_ns}")"
      if [ -z "${early}" ]; then ok "the services table was loaded before any container started"; else bad "load order: containers started before the services table loaded: ${early//$'\n'/ }"; fi
    fi
    ;;
esac

echo "== the other tables survived: CNI's NAT and isolation chains, Lima's LIMADNS"
# nft_table FAMILY TABLE: the table's ruleset on stdout. nft prints iptables-nft's warning on stderr
# when it lists ip nat or ip filter, the tables iptables-nft manages: exactly those two lines are
# removed here. Any other stderr line, or a failed listing, is a FAIL (on stderr, not in the output).
nft_table() {
  local errf out rc=0 other grc=0
  errf="$(mktemp)" || { bad "cannot make a temporary file for nft's stderr" >&2; return 1; }
  out="$(vm sudo nft list table "$1" "$2" 2>"${errf}")" || rc=$?
  other="$(grep -Fxv -e '# Warning: table ip nat is managed by iptables-nft, do not touch!' -e '# Warning: table ip filter is managed by iptables-nft, do not touch!' "${errf}")" || grc=$?
  rm -f "${errf}"
  if [ "${grc}" -gt 1 ]; then bad "cannot read nft's stderr for table $1 $2" >&2; return 1; fi
  if [ "${rc}" -ne 0 ]; then bad "nft list table $1 $2 failed (exit ${rc}): ${other:-nothing else on stderr}" >&2; return 1; fi
  if [ -n "${other}" ]; then bad "nft list table $1 $2 printed on stderr: ${other}" >&2; return 1; fi
  printf '%s\n' "${out}"
}
nat="$(nft_table ip nat)"
filt="$(nft_table ip filter)"
for c in CNI-HOSTPORT-DNAT CNI-HOSTPORT-MASQ LIMADNS; do has "chain ${c} present" "chain ${c} " "${nat}"; done
for c in CNI-FORWARD CNI-ISOLATION-STAGE-1; do has "chain ${c} present" "chain ${c} " "${filt}"; done
has "the forge port's DNAT rule is present" "dport ${PORT}.*dnat" "${nat}"

echo "== the services ruleset, with the internal network's rules"
fwd="$(vm sudo nft list chain inet services_fw forward)"
inp="$(vm sudo nft list chain inet services_fw input)"
NEW='ct state (new,invalid|invalid,new)'
has "forward: internal to outside dropped" "ip saddr 10\.4\.1\.0/24 ip daddr != 10\.4\.1\.0/24 ${NEW} counter packets [0-9]+ bytes [0-9]+ drop" "${fwd}"
has "forward: DNAT hairpin from internal dropped" "ip saddr 10\.4\.1\.0/24 ct status dnat ${NEW} counter packets [0-9]+ bytes [0-9]+ drop" "${fwd}"
has "forward: outside into internal dropped" "ip daddr 10\.4\.1\.0/24 ip saddr != 10\.4\.1\.0/24 ${NEW} counter packets [0-9]+ bytes [0-9]+ drop" "${fwd}"
has "forward: IPv6 dropped" "meta nfproto ipv6 counter packets [0-9]+ bytes [0-9]+ drop" "${fwd}"
has "forward: the forge networks' new outbound connections dropped (the forge has no egress)" "ip saddr @svc_nets oifname \"?eth0\"? ${NEW} counter packets [0-9]+ bytes [0-9]+ drop" "${fwd}"
has "input: internal to the VM itself dropped" "ip saddr 10\.4\.1\.0/24 fib daddr type local ${NEW} counter packets [0-9]+ bytes [0-9]+ drop" "${inp}"
has "input: any container bridge to the VM itself dropped" "ip saddr @svc_nets fib daddr type local ${NEW} counter packets [0-9]+ bytes [0-9]+ drop" "${inp}"
has "input: IPv6 from a bridge dropped" 'iifname != \{ ("?lo"?, "?eth0"?|"?eth0"?, "?lo"?) \} meta nfproto ipv6 counter' "${inp}"
a="$(grep -n 'ip saddr 10\.4\.1\.0/24 fib daddr type local' <<<"${inp}" | head -1 | cut -d: -f1)"
b="$(grep -n 'ip saddr @svc_nets fib daddr type local' <<<"${inp}" | head -1 | cut -d: -f1)"
c="$(grep -n 'meta nfproto ipv6 counter' <<<"${inp}" | head -1 | cut -d: -f1)"
if [ -n "${a}" ] && [ -n "${b}" ] && [ -n "${c}" ] && [ "${a}" -lt "${b}" ] && [ "${b}" -lt "${c}" ]; then ok "input order: the internal drop, then the drop for every bridge, then the IPv6 drop"; else bad "input order (${a} ${b} ${c})"; fi
a="$(grep -n 'ip saddr 10\.4\.1\.0/24 ct status dnat' <<<"${fwd}" | head -1 | cut -d: -f1)"
b="$(grep -n 'jump forge_dnat' <<<"${fwd}" | head -1 | cut -d: -f1)"
c="$(grep -n 'ip daddr 10\.4\.1\.0/24 ip saddr !=' <<<"${fwd}" | head -1 | cut -d: -f1)"
if [ -n "${a}" ] && [ -n "${b}" ] && [ -n "${c}" ] && [ "${a}" -lt "${b}" ] && [ "${b}" -lt "${c}" ]; then ok "forward order: the internal drops, then jump forge_dnat, then the drop into the internal network"; else bad "forward order (${a} ${b} ${c})"; fi
has "output sends the job runtime's uid to job_out" 'meta skuid (2000|[a-z_][a-z0-9_-]*) jump job_out' "$(vm sudo nft list chain inet services_fw output)"
has "chain job_out is present" 'chain job_out' "$(vm sudo nft list table inet services_fw)"
last="$(grep -v '^[[:space:]]*}' <<<"${fwd}" | tail -n 1)"
has "forward ends with the default drop of new connections from the shared interface" 'iifname "?eth0"? ct state new counter packets [0-9]+ bytes [0-9]+ drop' "${last}"
nets="$(vm sudo nerdctl network ls --format '{{.Name}}' | sort | paste -sd' ' -)"
[ "${nets}" = "bridge forgejo_forge-front forgejo_forge-internal host none" ] && ok "nerdctl lists only the expected networks" || bad "nerdctl networks: ${nets}"
if vm test -e /etc/cni/net.d/87-podman-bridge.conflist; then bad "the root podman bridge config is present"; else ok "the root podman bridge config is absent"; fi

echo "== the internal network: the control, then every probe must time out (exit 124)"
# probe NET HOST PORT: a throwaway container on NET makes the connection, so its exit status is the inner one:
# 124 when the connection timed out, 1 when it was refused, 0 when it connected. Its stderr goes to err.
probe() {
  err="$(vm sudo nerdctl run --rm --network "$1" --entrypoint timeout "${PG_IMG}" 4 bash -c "exec 3<>/dev/tcp/$2/$3" 2>&1)"
  rc=$?
}
# blocked LABEL: the last probe must have timed out; any other outcome is a failure
blocked() {
  # exit 1 means refused only when bash printed "Connection refused" for the /dev/tcp connection;
  # any other exit 1 is nerdctl's own error and falls to the unexpected branch
  local refused=no
  if [ "${rc}" = 1 ] && grep -Fq 'Connection refused' <<<"${err}"; then refused=yes; fi
  case "${rc}" in
    124) ok "blocked, timed out (exit 124): $1" ;;
    0) bad "connected: $1" ;;
    *)
      if [ "${refused}" = yes ]; then
        bad "refused (exit 1), the packet got through: $1"
      else
        bad "unexpected exit ${rc} ($(tr '\n' ' ' <<<"${err}")): $1"
      fi
      ;;
  esac
}
LIMA_GW="$(vm getent ahostsv4 host.lima.internal | awk 'NR==1 {print $1}')"
PG_IMG="$(vm sudo nerdctl inspect postgres --format '{{.Config.Image}}')"
PG_IP="$(vm sudo nerdctl inspect postgres --format '{{(index .NetworkSettings.Networks "forgejo_forge-internal").IPAddress}}')"
has "the internal network is 10.4.1.0/24" '"Subnet": *"10\.4\.1\.0/24"' "$(vm sudo nerdctl network inspect forgejo_forge-internal)"
probe forgejo_forge-internal forgejo "${PORT}"
if [ "${rc}" = 0 ]; then ok "control: postgres reaches forgejo:${PORT}"; else bad "CONTROL: postgres does not reach forgejo:${PORT}, exit ${rc}"; fi
for t in 192.168.104.2:53 "${LIMA_GW}:22" 1.1.1.1:443 192.168.104.1:22 "192.168.104.1:${PORT}" 10.4.1.1:22; do
  probe forgejo_forge-internal "${t%:*}" "${t##*:}"
  blocked "internal network to ${t}"
done
# a new connection into the internal network from another bridge (forge-front) to postgres's internal address;
# the rule `ip daddr 10.4.1.0/24 ip saddr != 10.4.1.0/24` drops it with no help from CNI
probe forgejo_forge-front "${PG_IP}" 5432
blocked "forge-front to ${PG_IP}:5432"

echo "== the other container bridges: the control, then the VM itself must time out (exit 124)"
# SSH listens on every address of the VM, so without the input drop each of these would connect.
probe forgejo_forge-front forgejo "${PORT}"
if [ "${rc}" = 0 ]; then ok "control: a container on forge-front reaches forgejo:${PORT}"; else bad "CONTROL: forge-front does not reach forgejo:${PORT}, exit ${rc}"; fi
probe forgejo_forge-front 1.1.1.1 443
blocked "forge-front to the internet, 1.1.1.1:443"
for t in 10.4.2.1:22 "192.168.104.1:22"; do
  probe forgejo_forge-front "${t%:*}" "${t##*:}"
  blocked "forge-front to the VM itself, ${t}"
done
for t in 10.4.0.1:22 "192.168.104.1:22"; do
  probe bridge "${t%:*}" "${t##*:}"
  blocked "the default bridge to the VM itself, ${t}"
done
inp="$(vm sudo nft list chain inet services_fw input)"
n="$(grep 'ip saddr @svc_nets fib daddr type local' <<<"${inp}" | head -1 | grep -Eo 'counter packets [0-9]+' | grep -Eo '[0-9]+$')"
if [ "${n:-0}" -gt 0 ]; then ok "input: the drop for every bridge has ${n} packets counted"; else bad "input: the drop for every bridge has no packets counted"; fi

echo "== the VM's TCP listeners are exactly the expected ones"
# unexpected_listeners ADDR PORT: reads `ss -ltnpH` on stdin and prints every line that is not one of
# SSH on every address (22); the forge port on ADDR and on 127.0.0.1; systemd-resolved's stubs
# (127.0.0.53 and 127.0.0.54, port 53); or containerd's own port on 127.0.0.1. ss prints a link-local
# scope on an address (127.0.0.53%lo); a dotted IPv4 address with a scope is matched without it, and
# nothing else is normalised.
unexpected_listeners() {
  awk -v addr="$1" -v port="$2" '
    NF < 5 { print; next }
    {
      proc = ""
      if (match($0, /users:\(\("[^"]+"/)) proc = substr($0, RSTART + 9, RLENGTH - 10)
      i = match($4, /:[0-9]+$/)
      host = substr($4, 1, i - 1); p = substr($4, i + 1)
      if (host ~ /^[0-9.]+%[A-Za-z0-9_.-]+$/) sub(/%.*$/, "", host)
      ok = 0
      if (p == 22 && (host == "0.0.0.0" || host == "[::]") && (proc == "sshd" || proc == "systemd")) ok = 1
      if (p == port && (host == addr || host == "127.0.0.1")) ok = 1
      if (p == 53 && (host == "127.0.0.53" || host == "127.0.0.54") && proc == "systemd-resolve") ok = 1
      if (host == "127.0.0.1" && proc == "containerd") ok = 1
      if (!ok) print
    }'
}
if ss="$(vm sudo ss -ltnpH)" && [ -n "${ss}" ]; then
  extra="$(unexpected_listeners 192.168.104.1 "${PORT}" <<<"${ss}")"
  if [ -z "${extra}" ]; then ok "every TCP listener is an expected one"; else bad "unexpected listeners:"; echo "${extra}"; fi
  has "SSH listens" ':22 ' "${ss}"
else
  bad "ss -ltnpH failed or printed nothing"
fi

echo "== the drop into the internal network counted the probes, and the database still passes"
fwd="$(vm sudo nft list chain inet services_fw forward)"
n="$(grep 'ip daddr 10.4.1.0/24 ip saddr !=' <<<"${fwd}" | head -1 | grep -Eo 'counter packets [0-9]+' | grep -Eo '[0-9]+$')"
if [ "${n:-0}" -gt 0 ]; then ok "forward: the drop into the internal network has ${n} packets counted"; else bad "forward: the drop into the internal network has no packets counted"; fi
n="$(grep 'ip saddr @svc_nets oifname' <<<"${fwd}" | head -1 | grep -Eo 'counter packets [0-9]+' | grep -Eo '[0-9]+$')"
if [ "${n:-0}" -gt 0 ]; then ok "forward: the drop of the forge networks' outbound connections has ${n} packets counted"; else bad "forward: the drop of the forge networks' outbound connections has no packets counted"; fi
if health="$(vm curl -fsS "http://127.0.0.1:${PORT}/api/healthz")"; then has "after the probes, the database still reports pass" '"status": *"pass"' "${health}"; else bad "after the probes, the forge did not answer"; fi
# the exit status:
rc=0; [ -s "${FAILS}" ] && rc=1; rm -f "${FAILS}"; exit "${rc}"
```

The script exits 1 when any line printed `FAIL:`, and 0 otherwise, so a caller or a validation can read the status.
Run it as a file with bash: save it, then `bash after-restart.sh; echo "exit $?"`. Pasted into an interactive shell,
its `exit` would close that shell.

The load-order line does not compare the firewall's start with containerd's. On a rebuilt VM's first boot, Lima's
provisioning starts services-firewall.service after containerd has started. That is harmless: containerd is idle then,
and no container exists until `bin/services up` starts the stack, after `limactl start` (the provisioning) returns. On every
other boot the firewall unit is ordered before containerd by its drop-in, and the `containerd is ordered after` line checks
that. The load-order check therefore tests what matters: no running container started before the services table loaded.
It reads each container's start time and the firewall's activation time, both as wall-clock times.

Expected: every line that is not a `==` heading is `ok:`, and no line is `FAIL:`. A probe is `ok:` only when it prints
`blocked, timed out (exit 124)`, which shows the inner exit code of its container. A `FAIL:` probe line is one of
`refused (exit 1), the packet got through` (exit 1 with `Connection refused` in the container's stderr, the message
bash prints for a refused `/dev/tcp` connection, so the filter let the packet out or in), `connected` (exit 0), or
`unexpected exit N (message)` for any other code, including an exit 1 without `Connection refused` (nerdctl's own
error, such as a missing network), where the message is the container's stderr. `FAIL: CONTROL` means postgres cannot reach forgejo on the internal network. The rule checks name each
missing chain or rule, including the `CNI-` chains and `LIMADNS` that a restart used to remove. The subnet line
checks that the internal network is `10.4.1.0/24`. The bridges part has one control (`forgejo:3300` from `forge-front`) and
five probes, each of which must time out: the internet (`1.1.1.1:443` from `forge-front`, since the forge has no egress),
and four probes of the VM itself (its SSH port on the bridge gateway and on the shared address, from `forge-front` and
from the default bridge). The listeners part prints
`ok: every TCP listener is an expected one`, and otherwise names each unexpected listener's `ss` line: a `FAIL` there is a
service listening that the VM is not meant to run. No other output is expected.

The tables part lists only the two tables it checks, `ip nat` (CNI's port mapping and Lima's `LIMADNS`) and `ip filter` (CNI's forward
and isolation chains), not the whole ruleset. No `# Warning:` line is expected in the output: iptables-nft manages those two tables, so `nft`
prints a warning for each one it lists, and the script removes exactly those two lines. Any other stderr line from `nft` is a `FAIL:` line that
quotes it, and a listing that fails is a `FAIL:` line too.

Reaching another VM is not tested here: no VM is behind `192.168.104.3` on `user-v2`, since `services` is the only
VM there. V1 (vergil-project/vergil-services#8) tests that once an agent VM has joined `user-v2`.

### Checking the internal network live

This section lists the expected results of the internal-network part of the script above, and of its bridge and
listener parts, which are not repeated under their own headings. After a rebuild, the services host session runs
the whole script on the Mac, not only this part, and expects these results:

- the subnet: `ok:` for `the internal network is 10.4.1.0/24`;
- the rule shapes: the `ok:` lines for the `input` and `forward` rules under `== the services ruleset`, including
  the `ip daddr 10.4.1.0/24` drop that comes after `jump forge_dnat`;
- the control: `ok: control: postgres reaches forgejo:3300`;
- each probe, the six from the internal network, the one from forge-front to postgres, and the five of the bridges part
  (the internet from forge-front, and the VM itself from forge-front and from the default bridge): `ok: blocked, timed out (exit 124)`;
- the rule shapes also include the forward drop of new outbound connections from the forge networks
  (`ip saddr @svc_nets oifname`), which the internet probe from forge-front exercises;
- the counters: `ok:` for the forward drop into the internal network and for the forward drop of the forge networks'
  outbound connections, each with a packet count above 0, and the database still reporting `pass` after the probes;
- the bridges part: `ok: control: a container on forge-front reaches forgejo:3300`; `ok: blocked, timed out
  (exit 124)` for the internet probe from forge-front and for the four probes of the VM itself (from forge-front
  and from the default bridge, on the bridge gateway and the shared address); and `ok: input: the drop for every
  bridge has N packets counted`, with N above 0;
- the listeners part: `ok: every TCP listener is an expected one`, and `ok: SSH listens`.

The six probes from the internal network target the Lima DNS and gateway (`192.168.104.2:53`), `host.lima.internal`
on port 22, a public address (`1.1.1.1:443`), the VM itself on its shared address (ports 22 and 3300) and the
internal bridge gateway (`10.4.1.1:22`). Each must time out.

### Checking the container networks live

`bin/services status` exits 1 and names any network `nerdctl` lists besides `bridge`, `forgejo_forge-front`,
`forgejo_forge-internal`, `host` and `none`. The template removes the podman package's default root network
config, which the rootless job runtime does not use, and `forward` ends in a default drop of every new connection
arriving on the shared interface, after the forge port's DNAT exception. After a rebuild, the services host
session runs this on the Mac; it is also part of the after-restart check above. The probes from the container
bridges to the VM itself are in that script, under `== the other container bridges`, and their expected results
are listed under [Checking the internal network live](#checking-the-internal-network-live).

```sh
VM=services
vm() { limactl shell "${VM}" -- "$@"; }
vm sudo nerdctl network ls --format '{{.Name}}'                 # bridge, forgejo_forge-front, forgejo_forge-internal, host, none only
vm test -e /etc/cni/net.d/87-podman-bridge.conflist; echo "root podman config present: exit $? (1 = absent)"
vm sudo nft list chain inet services_fw forward | tail -n 3  # the last rule: iifname "eth0" ct state new counter ... drop
curl -fsS http://127.0.0.1:3300/api/healthz; echo               # the forge, from the Mac
limactl shell --workdir / "${VM}" -- sudo -u runner env XDG_RUNTIME_DIR=/run/user/2000 podman run --rm docker.io/library/alpine true; echo "job runtime: exit $?"
bin/services status; echo "status exit $?"
```

The rootless run takes `--workdir /`, because `limactl shell` starts in the human's guest home, which the runner user cannot enter, and `podman` fails there with `cannot chdir`.

Expected: five network names (`bridge`, `forgejo_forge-front`, `forgejo_forge-internal`, `host`, `none`); exit 1; the forward chain's last rule is the `eth0` default drop with its counter;
the health check prints the JSON with the database `pass`; the rootless run exits 0 (it needs the internet, which
`job_out` allows); `status` exits 0. From another VM on `user-v2`, `curl http://<services address>:3300/api/healthz`
still answers, and any other port of the VM times out.

## Where the stack lives in the VM

The stack's compose file and `compose.env` live in `/etc/vergil-services/forgejo/` inside the VM, which `up`
creates and fills on every run. The directory is outside the data disk, so a snapshot does not carry it and a
restore does not need it. It is not `/etc/services`, which Ubuntu 24.04 keeps as its port-name file.
`tests/check-guest-paths.sh` fails when any path the CLI creates in the VM, or a parent of one, is a file or a
path that the stock Ubuntu 24.04 image holds (`tests/data/ubuntu-24.04-stock-paths.txt`).

A VM that was bootstrapped before the path changed needs no `bootstrap`: the data disk is untouched, and `up`
makes the new directory.

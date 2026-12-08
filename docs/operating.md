# Operating the services host

How the owner runs the services host day to day: restarts, backups and their retention, restore,
growing the disk, erasure and the patch routine. [README.md](../README.md) describes the commands; this
page says when to use them. Every `bin/services` command runs on the Mac, by the owner or by the host
session the owner runs within its limits.

## Table of Contents

- [One Mac](#one-mac)
- [Planned restarts](#planned-restarts)
- [Backups](#backups)
- [Retention](#retention)
- [Restore](#restore)
- [The restore test](#the-restore-test)
- [The schedule](#the-schedule)
- [What a snapshot does not carry](#what-a-snapshot-does-not-carry)
- [After a restore or a manual data reset](#after-a-restore-or-a-manual-data-reset)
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

## Backups

`bin/services backup` takes a snapshot of the data disk: it stops the stack cleanly and then the VM, hashes
the disk's image, copies it with a plain `cp` (the copy stays sparse, so a snapshot occupies about what the
data uses), checks that the VM stayed stopped throughout, starts what was running again, hashes the copy and
compares it with the source's hash, and checks the copy's size. It then runs `verify` on the new snapshot
and, only when that passes, retention. The VM is stopped for about 280 seconds at 256 GiB.

A snapshot that fails any check is deleted by the backup that made it, and the command exits 1: a VM that
did not stay stopped, a copy whose hash differs, or a copy over the size bound (1.10 times the source's
`du -k` plus 64 MiB, which a copy that filled out to the full disk size exceeds). A snapshot whose `verify`
fails is kept, so the owner can look at it, and nothing is pruned.

Each snapshot is a directory of the snapshot directory (`~/dev/services-snapshots/` by default, mode `0700`,
outside every agent VM mount):

| File | Holds |
|---|---|
| `datadisk` | The disk's image. It holds every instance secret. |
| `manifest.txt` | The disk's name and size, the Forgejo image's tag and digest, the time, `pre-upgrade` when so taken, and the source image's sha256. |
| `.vrg-services-snapshot` | The marker: only a directory with it is a snapshot, and retention touches nothing else. |
| `status` | `verified <time>`, `restore-test passed <time>` and `upgrade-succeeded <time>` lines. |

`bin/services verify <snapshot>` recomputes the image's sha256 and compares it with the manifest. `restore`
and the restore test refuse a snapshot that fails it. `backup.log` in the snapshot directory gets one line
for every run: the time, the snapshot and the outcome.

`bin/services status` shows the newest verified snapshot and its age, and when a restore test last passed.
It warns when the newest verified snapshot is older than two days, when the snapshot directory is excluded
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
that retention deleted can still sit in Time Machine's history. Two controls cover that:

- The Time Machine destination must be encrypted. The CLI can only warn, from the last known state macOS
  reports; the owner's attestation at D1 is the control.
- Rotating the instance secrets is the control for older copies. No command regenerates them (they are made
  once, on the first `bootstrap`), so a rotation is a deliberate manual step on the data disk with the VM
  stopped, followed by [rotate-agent-token](#after-a-restore-or-a-manual-data-reset). Read Forgejo's
  documentation for what each secret protects before changing one.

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
modes, that Postgres opens Forgejo's database and that Forgejo answers on the VM's own loopback. It then
deletes the throwaway VM and disk, whatever the outcome, and records `restore-test passed <time>` or
`restore-test failed <time>` in the snapshot's `status` file. It does not need the live VM stopped.

Run it after a backup that changed the snapshots, after a change to the stack, and by hand whenever
`status` shows that the last pass is old. A run that reports a throwaway name already in use, or one it could
not delete, leaves those names for the owner: each holds a copy of a snapshot, so delete them by hand with
Lima's own command.

## The schedule

`bin/services schedule install` loads two per-user launchd agents, which run without root, and it refuses to run as root:

- `backup --scheduled` every day at `SERVICES_BACKUP_TIME` (03:30 by default);
- `restore-test --scheduled` every week, on `SERVICES_RESTORE_TEST_DAY` (Sunday) at `SERVICES_RESTORE_TEST_TIME`
  (04:30), after the backup.

Their output goes to `backup.log` in the snapshot directory. The daily backup stops the VM for about 280
seconds at 256 GiB, so Forgejo is unreachable for that time each day; the weekly restore test does not stop
the live VM. A Mac that is asleep at a scheduled time runs the job at its next wake. A scheduled run that
finds the lifecycle lock held (an `up`, `rebuild` or `upgrade` is running, say) skips and writes a
`skipped: lifecycle lock held by ...` line to `backup.log`; `bin/services status` shows the newest one, so
look there when a backup seems to have been missed.

`bin/services schedule status` prints whether each agent is loaded and when it next runs.
`bin/services schedule remove` unloads both agents and deletes their plists. The plists run this checkout's
`bin/services`, so after moving the checkout run `bin/services schedule install` again.

## What a snapshot does not carry

A snapshot is the data disk, and nothing of the Mac. Moving the host, or rebuilding the Mac, needs these as
well:

- the Mac's `/etc/hosts` line, `127.0.0.1 forge.home.arpa`;
- `~/.config/vergil-services/config.env`, with its `SERVICES_ADDRESS` and `FORGE_PORT`;
- `~/.config/vergil-services/active-disk`, which names the live disk;
- the backup schedule's launchd job;
- the agent token, `~/.config/vergil/forge/agent-user.token`.

## After a restore or a manual data reset

Run `bin/services rotate-agent-token` after every restore and after every manual data reset. A restored or
reset forge may not know the agent token the Mac holds, and the Mac's token file is not in a snapshot, so
`setup-accounts` refuses on a mismatch and names this command. Rotation deletes every `agent-user` token
first and then mints one.

## Erasing the data disk

Erasing the data disk is a manual step and never a command: the CLI has no reset, erase or disk-delete
command, and the template never lets Lima format the disk. With the VM stopped, the owner runs Lima's own
command by hand (see [Starting over](../README.md#starting-over)). It destroys the disk's data and its
secrets, so take a verified snapshot first, and remember that Time Machine may hold older copies.

## Growing the disk

Growing is deliberate and run by hand, with the VM stopped. See
[Growing the data disk](../README.md#growing-the-data-disk). Take a snapshot first, and expect it to
verify at the new size: hashing reads the full logical size, so the VM stays stopped longer as the disk
grows.

## The patch routine

Watching for new point releases is manual in this epic; the architecture roadmap decides how to automate it
(spec section 5.7). To apply a patch release of the pinned major version:

1. A pull request bumps `services/forgejo/versions.env` to the latest point release, each image by tag and
   content digest.
2. Once it merges, the owner pulls `develop` and runs `bin/services upgrade`.

`upgrade` applies whatever `versions.env` pins, for a patch release and for a major upgrade alike. It takes a
pre-upgrade backup first and stops if the backup or its verify fails, leaving the VM stopped so nothing
starts on the new images before a good snapshot exists. It then starts the stack on the pinned images and
reads the running Forgejo version and each running image's reference, tag and digest. It exits 1, naming both
values and the snapshot it took, if either differs from the pins. On success it records the upgrade in the
pre-upgrade snapshot's `status`, which releases that snapshot to retention. It changes no pin itself.

## Changing the template or the packet filter

The packet filter is written by the template's provisioning, which Lima runs once, when the VM is first
created. A change to `lima/services.yaml` therefore reaches the running VM only when the VM is recreated:

```sh
git pull          # in this repository's main clone, on develop
bin/services rebuild
```

`rebuild` is `down`, a recreate of the VM from the rendered template, and `up`. It never changes the data
disk's contents, so Forgejo's and Postgres's data survive it, and `up` starts the stack again from the data
disk. It takes the lifecycle lock and needs the VM stopped or absent, which its own `down` ensures. Forgejo
is unavailable while it runs. A backup before it is cheap (`bin/services backup`).

### Checking the internal network live

After a rebuild, the services host session runs this on the Mac. Postgres must reach Forgejo (the control) and
nothing else: each probe below it must time out, and Forgejo must still reach Postgres.

```sh
VM=services
vm() { limactl shell "${VM}" -- "$@"; }
probe() { vm sudo nerdctl exec postgres timeout 4 bash -c "exec 3<>/dev/tcp/$1/$2" 2>/dev/null; }
LIMA_GW="$(vm getent ahostsv4 host.lima.internal | awk 'NR==1 {print $1}')"
echo "internal subnet: $(vm sudo nerdctl network inspect forgejo_forge-internal | grep -o '"Subnet": *"[^"]*"')"
vm sudo nft list chain inet services_fw input
vm sudo nft list chain inet services_fw forward
if probe forgejo 3300; then echo "control ok: postgres reaches forgejo:3300"; else echo "CONTROL FAILED"; fi
for t in 192.168.104.2:53 "${LIMA_GW}:22" 192.168.104.3:22 1.1.1.1:443 192.168.104.1:22 192.168.104.1:3300 10.4.1.1:22; do
  if probe "${t%:*}" "${t##*:}"; then echo "FAIL, connected: ${t}"; else echo "ok, no connection (exit $?): ${t}"; fi
done
vm curl -fsS http://127.0.0.1:3300/api/healthz
vm sudo nft list chain inet services_fw input
vm sudo nft list chain inet services_fw forward
```

Expected: the subnet is `10.4.1.0/24`; the `input` chain lists the `ip saddr 10.4.1.0/24 fib daddr type local ct
state new,invalid counter drop` rule and an `iifname != { "eth0", "lo" } meta nfproto ipv6 counter drop` rule; the
`forward` chain lists the `ip saddr 10.4.1.0/24 ip daddr != 10.4.1.0/24 ct state new,invalid counter drop` rule
and a `meta nfproto ipv6 counter drop` rule; the control connects; the seven probes (the Lima gateway,
`host.lima.internal`, another `user-v2` address, a public address, and the VM itself: its shared address on ports
22 and 3300, and the internal bridge gateway `10.4.1.1` on port 22) all time out (exit 124); the health check
reports the database as `pass`; and the second listings show the packet counters of the `input` and `forward`
drop rules raised by the probes. `192.168.104.3` is the second VM on `user-v2`; use any other VM's
address if it differs. A refused connection (exit 1) is no failure of the filter but means the packet got
through.

## Where the stack lives in the VM

The stack's compose file and `compose.env` live in `/etc/vergil-services/forgejo/` inside the VM, which `up`
creates and fills on every run. The directory is outside the data disk, so a snapshot does not carry it and a
restore does not need it. It is not `/etc/services`, which Ubuntu 24.04 keeps as its port-name file.
`tests/check-guest-paths.sh` fails when any path the CLI creates in the VM, or a parent of one, is a file or a
path that the stock Ubuntu 24.04 image holds (`tests/data/ubuntu-24.04-stock-paths.txt`).

A VM that was bootstrapped before the path changed needs no `bootstrap`: the data disk is untouched, and `up`
makes the new directory.

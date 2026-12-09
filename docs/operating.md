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
boundary the spec requires and has no rule of its own; CNI's isolation between them is defense in depth only.

### Checking the services VM after a restart

After `bin/services down` then `bin/services up` (or any VM restart: the backup, a Mac reboot), the services host
session runs this on the Mac. Each line prints `ok:` or `FAIL:`; none may print `FAIL:`.

```sh
VM=services
PORT=3300   # FORGE_PORT
vm() { limactl shell "${VM}" -- "$@"; }
ok() { echo "ok:   $*"; }
bad() { echo "FAIL: $*"; }
has() { if grep -Eq "$2" <<<"$3"; then ok "$1"; else bad "$1"; fi; }

echo "== the forge answers on its published port"
curl -fsS "http://127.0.0.1:${PORT}/api/healthz" && echo && ok "from the Mac, 127.0.0.1:${PORT}" || bad "from the Mac"
vm curl -fsS "http://127.0.0.1:${PORT}/api/healthz" && echo && ok "inside the VM, 127.0.0.1:${PORT}" || bad "inside the VM"

echo "== the boot order, and nothing that flushes the whole ruleset"
[ "$(vm systemctl is-active services-firewall.service)" = active ] && ok "services-firewall.service is active" || bad "services-firewall.service is not active"
[ "$(vm systemctl is-enabled nftables.service 2>&1)" = masked ] && ok "nftables.service is masked" || bad "nftables.service is not masked"
has "containerd is ordered after services-firewall.service" 'services-firewall\.service' "$(vm systemctl show containerd.service -p After)"
fw="$(vm systemctl show services-firewall.service -p ActiveEnterTimestampMonotonic --value)"
cd="$(vm systemctl show containerd.service -p ActiveEnterTimestampMonotonic --value)"
if [ "${fw}" -gt 0 ] && [ "${fw}" -lt "${cd}" ]; then ok "the services table was loaded before containerd started"; else bad "load order: firewall ${fw}, containerd ${cd}"; fi

echo "== the other tables survived: CNI's NAT and isolation chains, Lima's LIMADNS"
rs="$(vm sudo nft list ruleset)"
for c in CNI-HOSTPORT-DNAT CNI-HOSTPORT-MASQ CNI-FORWARD CNI-ISOLATION-STAGE-1 LIMADNS; do has "chain ${c} present" "chain ${c} " "${rs}"; done
has "the forge port's DNAT rule is present" "dport ${PORT}.*dnat" "${rs}"

echo "== the services ruleset, with the internal network's rules"
fwd="$(vm sudo nft -n list chain inet services_fw forward)"
inp="$(vm sudo nft -n list chain inet services_fw input)"
NEW='ct state (new,invalid|invalid,new)'
has "forward: internal to outside dropped" "ip saddr 10\.4\.1\.0/24 ip daddr != 10\.4\.1\.0/24 ${NEW} counter packets [0-9]+ bytes [0-9]+ drop" "${fwd}"
has "forward: DNAT hairpin from internal dropped" "ip saddr 10\.4\.1\.0/24 ct status dnat ${NEW} counter packets [0-9]+ bytes [0-9]+ drop" "${fwd}"
has "forward: outside into internal dropped" "ip daddr 10\.4\.1\.0/24 ip saddr != 10\.4\.1\.0/24 ${NEW} counter packets [0-9]+ bytes [0-9]+ drop" "${fwd}"
has "forward: IPv6 dropped" "meta nfproto ipv6 counter packets [0-9]+ bytes [0-9]+ drop" "${fwd}"
has "input: internal to the VM itself dropped" "ip saddr 10\.4\.1\.0/24 fib daddr type local ${NEW} counter packets [0-9]+ bytes [0-9]+ drop" "${inp}"
has "input: IPv6 from a bridge dropped" 'iifname != \{ "?eth0"?, "?lo"? \} meta nfproto ipv6 counter' "${inp}"
a="$(grep -n 'ip saddr 10\.4\.1\.0/24 ct status dnat' <<<"${fwd}" | head -1 | cut -d: -f1)"
b="$(grep -n 'jump forge_dnat' <<<"${fwd}" | head -1 | cut -d: -f1)"
c="$(grep -n 'ip daddr 10\.4\.1\.0/24 ip saddr !=' <<<"${fwd}" | head -1 | cut -d: -f1)"
if [ -n "${a}" ] && [ -n "${b}" ] && [ -n "${c}" ] && [ "${a}" -lt "${b}" ] && [ "${b}" -lt "${c}" ]; then ok "forward order: the internal drops, then jump forge_dnat, then the drop into the internal network"; else bad "forward order (${a} ${b} ${c})"; fi
has "output sends the job runtime's uid to job_out" 'meta skuid 2000 jump job_out' "$(vm sudo nft -n list chain inet services_fw output)"
has "chain job_out is present" 'chain job_out' "$(vm sudo nft list table inet services_fw)"
last="$(grep -v '^[[:space:]]*}' <<<"${fwd}" | tail -n 1)"
has "forward ends with the default drop of new connections from the shared interface" 'iifname "?eth0"? ct state new counter packets [0-9]+ bytes [0-9]+ drop' "${last}"
nets="$(vm sudo nerdctl network ls --format '{{.Name}}' | sort | paste -sd' ' -)"
[ "${nets}" = "bridge forgejo_forge-front forgejo_forge-internal" ] && ok "nerdctl lists only the expected networks" || bad "nerdctl networks: ${nets}"
if vm test -e /etc/cni/net.d/87-podman-bridge.conflist; then bad "the root podman bridge config is present"; else ok "the root podman bridge config is absent"; fi

echo "== the internal network: the control, then every probe must time out (exit 124)"
probe() { vm sudo nerdctl exec postgres timeout 4 bash -c "exec 3<>/dev/tcp/$1/$2" 2>/dev/null; }
LIMA_GW="$(vm getent ahostsv4 host.lima.internal | awk 'NR==1 {print $1}')"
echo "internal subnet: $(vm sudo nerdctl network inspect forgejo_forge-internal | grep -o '"Subnet": *"[^"]*"')"
if probe forgejo "${PORT}"; then ok "control: postgres reaches forgejo:${PORT}"; else bad "CONTROL FAILED"; fi
for t in 192.168.104.2:53 "${LIMA_GW}:22" 192.168.104.3:22 1.1.1.1:443 192.168.104.1:22 "192.168.104.1:${PORT}" 10.4.1.1:22; do
  if probe "${t%:*}" "${t##*:}"; then bad "connected: ${t}"; else echo "ok:   no connection (exit $?): ${t}"; fi
done
# a new connection into the internal network from another bridge: a throwaway container on
# forge-front (the postgres image, already pulled) to postgres's internal address
PG_IMG="$(vm sudo nerdctl inspect postgres --format '{{.Config.Image}}')"
PG_IP="$(vm sudo nerdctl inspect postgres --format '{{(index .NetworkSettings.Networks "forgejo_forge-internal").IPAddress}}')"
vm sudo nerdctl run --rm --network forgejo_forge-front --entrypoint timeout "${PG_IMG}" 4 bash -c "exec 3<>/dev/tcp/${PG_IP}/5432" 2>/dev/null; rc=$?
if [ "${rc}" = 124 ]; then ok "forge-front to ${PG_IP}:5432 timed out (exit 124)"; else bad "forge-front to ${PG_IP}:5432 exit ${rc}"; fi
vm sudo nft -n list chain inet services_fw forward | grep 'ip daddr 10.4.1.0/24 ip saddr !='   # its counter is now above 0
vm curl -fsS "http://127.0.0.1:${PORT}/api/healthz"; echo   # the database still reports pass
```

Expected: every line `ok:`; the two health checks print the JSON with the database `pass`; the time-out probes
exit 124 (a refusal, exit 1, means the packet got through); and the last `nft` line shows the rule into the
internal network with a packet count above 0. The `CNI-` chains and `LIMADNS` are the ones a restart used to
remove, and the `FAIL:` lines name what is missing. `192.168.104.3` is the second VM on `user-v2`; use any other
VM's address if it differs.

### Checking the internal network live

The block above includes this check. After a rebuild, the services host session runs this on the Mac. Postgres must reach Forgejo (the control) and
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
# and a new connection into the internal network from another bridge (forge-front), which the
# rule `ip daddr 10.4.1.0/24 ip saddr != 10.4.1.0/24` drops with no help from CNI
PG_IMG="$(vm sudo nerdctl inspect postgres --format '{{.Config.Image}}')"
PG_IP="$(vm sudo nerdctl inspect postgres --format '{{(index .NetworkSettings.Networks "forgejo_forge-internal").IPAddress}}')"
vm sudo nerdctl run --rm --network forgejo_forge-front --entrypoint timeout "${PG_IMG}" 4 bash -c "exec 3<>/dev/tcp/${PG_IP}/5432" 2>/dev/null; echo "forge-front to ${PG_IP}:5432: exit $?"
vm curl -fsS http://127.0.0.1:3300/api/healthz
vm sudo nft list chain inet services_fw input
vm sudo nft list chain inet services_fw forward
```

Expected: the subnet is `10.4.1.0/24`; the `input` chain lists the `ip saddr 10.4.1.0/24 fib daddr type local ct
state new,invalid counter drop` rule and an `iifname != { "eth0", "lo" } meta nfproto ipv6 counter drop` rule; the
`forward` chain lists the `ip saddr 10.4.1.0/24 ip daddr != 10.4.1.0/24 ct state new,invalid counter drop` rule
and a `meta nfproto ipv6 counter drop` rule, and, after `jump forge_dnat`, the `ip daddr 10.4.1.0/24 ip saddr !=
10.4.1.0/24 ct state new,invalid counter drop` rule; the control connects; the throwaway container on `forge-front`
reaches `postgres` on its internal address with exit 124 (the new rule's counter rises); the seven probes (the Lima gateway,
`host.lima.internal`, another `user-v2` address, a public address, and the VM itself: its shared address on ports
22 and 3300, and the internal bridge gateway `10.4.1.1` on port 22) all time out (exit 124); the health check
reports the database as `pass`; and the second listings show the packet counters of the `input` and `forward`
drop rules raised by the probes. `192.168.104.3` is the second VM on `user-v2`; use any other VM's
address if it differs. A refused connection (exit 1) is no failure of the filter but means the packet got
through.

### Checking the container networks live

`bin/services status` exits 1 and names any network `nerdctl` lists besides `bridge`, `forgejo_forge-front` and
`forgejo_forge-internal`. The template removes the podman package's default root network config, which the
rootless job runtime does not use, and `forward` ends in a default drop of every new connection arriving on the
shared interface, after the forge port's DNAT exception. After a rebuild, the services host session runs this
on the Mac; it is also part of the after-restart check above.

```sh
VM=services
vm() { limactl shell "${VM}" -- "$@"; }
vm sudo nerdctl network ls --format '{{.Name}}'                 # bridge, forgejo_forge-front, forgejo_forge-internal only
vm test -e /etc/cni/net.d/87-podman-bridge.conflist; echo "root podman config present: exit $? (1 = absent)"
vm sudo nft -n list chain inet services_fw forward | tail -n 3  # the last rule: iifname "eth0" ct state new counter ... drop
curl -fsS http://127.0.0.1:3300/api/healthz; echo               # the forge, from the Mac
vm sudo -u runner env XDG_RUNTIME_DIR=/run/user/2000 podman run --rm docker.io/library/alpine true; echo "job runtime: exit $?"
bin/services status; echo "status exit $?"
```

Expected: three network names; exit 1; the forward chain's last rule is the `eth0` default drop with its counter;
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

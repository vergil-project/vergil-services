# vergil-services

Vergil's portable services host: a Lima VM, its services (Forgejo first) and the bin/services lifecycle CLI.

## Table of Contents

- [Status](#status)
- [Overview](#overview)
- [Commands](#commands)
- [The forge's one origin](#the-forges-one-origin)
- [First run](#first-run)
- [Bootstrap](#bootstrap)
- [The stack](#the-stack)
- [The runner and its job runtime](#the-runner-and-its-job-runtime)
- [The forge's accounts, protection and the agent token](#the-forges-accounts-protection-and-the-agent-token)
- [Migrating an org](#migrating-an-org)
- [Data-disk ownership](#data-disk-ownership)
- [Sign-in and visibility](#sign-in-and-visibility)
- [Mermaid diagrams](#mermaid-diagrams)
- [Accepted constraint: the local socket](#accepted-constraint-the-local-socket)
- [The active disk](#the-active-disk)
- [The data disk and Time Machine](#the-data-disk-and-time-machine)
- [Snapshots, restore and upgrade](#snapshots-restore-and-upgrade)
- [The restore test and the schedule](#the-restore-test-and-the-schedule)
- [The VM's sizes](#the-vms-sizes)
- [The network](#the-network)
- [Growing the data disk](#growing-the-data-disk)
- [Stopping the VM when it is not in use](#stopping-the-vm-when-it-is-not-in-use)
- [Tests](#tests)
- [License](#license)

## Status

Early development. The VM, its lifecycle commands, the Forgejo and Postgres stack, the first
`bootstrap`, the runner with its isolated job runtime, snapshots with their verify, retention,
restore and upgrade, the forge's accounts, protection and agent token, the restore test and the per-user backup schedule exist
([vergil-project/.github#1996](https://github.com/vergil-project/.github/issues/1996)).

## Overview

The `services` VM is a Lima VM (Ubuntu 24.04, arm64) defined in [`lima/services.yaml`](lima/services.yaml).
It mounts nothing of the Mac. All durable state lives on a dedicated Lima data disk attached to it,
so the VM is disposable: `bin/services rebuild` recreates it and re-attaches the disk as it is.
The design decisions are in [`docs/decisions/0001-bootstrap-spike.md`](docs/decisions/0001-bootstrap-spike.md).

The architecture diagram ([`docs/diagrams/services-host.svg`](docs/diagrams/services-host.svg), source
[`services-host.d2`](docs/diagrams/services-host.d2)) shows the host as built: the Mac, the `services` VM,
the forge's stack, runner and data disk, and the packet filter's boundaries.

`bin/services` runs on the Mac, by the human or by the host session the human runs within its
limits. It needs Bash 5 or newer (Homebrew's; the system Bash is 3.2 and the CLI exits 1 under it)
and the managed Python that `vrg-host` installs with `uv`.

## Commands

| Command | What it does |
|---|---|
| `bin/services bootstrap` | The first run on a data disk: creates and excludes the disk (or checks an existing one), starts the VM, formats and mounts the disk, generates the instance secrets and `app.ini` inside the VM and sets every owner and mode. It refuses a disk that carries a file system. See [Bootstrap](#bootstrap). |
| `bin/services up` | Checks the data disk, starts the VM, checks its shared-network address, writes `~/.config/vergil/services-hosts` and `services-forge-origin`, checks the Mac's `/etc/hosts`, then checks the forge networks' live subnets against their defined ones (a mismatch stops it before the stack starts, see [The network](#the-network)), then starts the stack once its data exists, checks the forge's port, then registers the runner, checks the name the forge stores for it (it must be `services-runner`, or `up` stops before the runner starts), starts the runner and checks the labels the forge stores for it (they must be `["debian","node"]`, the names the runner declares, or `up` exits 1; see [The runner and its job runtime](#the-runner-and-its-job-runtime)). With no `forgejo/conf/app.ini` on the disk it starts the VM only and says `bootstrap` comes next. |
| `bin/services down` | Stops the runner, then the stack cleanly, so Postgres shuts down first, then the VM. |
| `bin/services status` | Shows the VM, its address and the guest's `eth0` MAC (read in the VM), the data disk (name, size, use, Time Machine exclusion), the lifecycle lock, the forward and, once the stack runs, each container network's subnet and each container's address; a forge network on a subnet other than its defined one is wrong. Once the stack runs it also shows one state line each for Forgejo (running, database check `pass`), Postgres (running), the runner unit (`forgejo-runner.service` active), the runner's stored name (`runner name: services-runner`, read back from the forge's `action_runner` table once Postgres runs), the runner's stored labels (`runner labels: ["debian","node"]`, read back from the same table's `agent_labels` column) and the hosts line (`forge.home.arpa` resolves to `127.0.0.1`); a service that is down is named and makes it exit 1, and so does a stored runner name other than `services-runner` or stored labels other than `["debian","node"]`. It takes no lock and exits 1 when anything is wrong. |
| `bin/services rebuild` | `down`, recreate the VM from its template with the active disk attached, then `up`. It never changes a disk's contents. |
| `bin/services app-ini-sync` | Brings an existing data disk's `app.ini` into line with `services/forgejo/app.ini.tmpl` after a template change, keeping the database password and every instance secret, and reports each key it adds, changes or removes (never a secret value). It rewrites the file only when it differs, restarts the forge when it runs and waits for its health check. Needs the VM running and a bootstrapped disk, and takes no arguments. See [app.ini after a template change](#appini-after-a-template-change). |
| `bin/services pin-routes` | Pins Forgejo's default route to the `forgejo_forge-front` gateway now, in the running VM: deletes every default route of the forge that goes another way, then requires exactly one default route, via the front gateway. Every start of the stack and every restart of Forgejo does this already; takes no arguments. See [The forge's default route](docs/operating.md#the-forges-default-route). |
| `bin/services exclude-disk [<disk>]` | Excludes the data disk's directory from Time Machine (the active disk when none is named), then checks it. |
| `bin/services backup [--pre-upgrade]` | A verified snapshot of the stopped data disk, then retention. A failed restart, prune or log append is reported as such and exits 1, never as `ok`. See [Snapshots, restore and upgrade](#snapshots-restore-and-upgrade). |
| `bin/services verify <snapshot>` | Recomputes a snapshot's image checksum against its manifest. |
| `bin/services restore <snapshot> <new disk>` | Writes a verified snapshot into a new data disk, makes it the active disk and recreates the VM with it attached, leaving the VM stopped. It never changes the earlier disk. |
| `bin/services restore-test [<snapshot>]` | Restores the newest verified snapshot (or the one named) into a throwaway VM and checks it; deletes the throwaway VM and disk and records the result in the snapshot. A result that `backup.log` cannot take is an error naming the log: no pass is printed and it exits 1. See [The restore test and the schedule](#the-restore-test-and-the-schedule). |
| `bin/services schedule install\|remove\|status` | Installs, removes or reports the two per-user launchd agents: the daily `backup --scheduled` and the weekly `restore-test --scheduled`. See [The restore test and the schedule](#the-restore-test-and-the-schedule). |
| `bin/services upgrade` | Backs up, starts whatever `versions.env` pins, and checks the running version and image digests against the pins. |
| `bin/services setup-accounts --org <org> [--org <org>]...` | Creates the forge's accounts, then for each `--org` the public organization, its `release` and `agents` teams and the agent in `agents`, and the agent's limits and the agent's token, and checks the agent's limits. Every org is named by `--org`, with no default; at least one is required. Idempotent. See [The forge's accounts, protection and the agent token](#the-forges-accounts-protection-and-the-agent-token) and [Sign-in and visibility](#sign-in-and-visibility). |
| `bin/services update-agents-units --org <org> [--org <org>]...` | Brings each org's existing `agents` team's units to the configured set (`FORGE_AGENTS_UNITS`) through the run's throwaway administrator, then reads each team back. It never touches the team's members, repositories or `can_create_org_repo`, creates no account, prints no password or token, and is safe to re-run. `setup-accounts` still refuses a team whose units differ, and `up` does not apply it. See [Changing the agents team's units](docs/operating.md#changing-the-agents-teams-units). |
| `bin/services protect-repo --org <org> <repo> --require-check <context>...` | Protects `develop` and `main` of `<org>/<repo>`, and every tag, then reads each rule back. `--org` is required, with no default, and at least one `--require-check` is required; a missing `--org` exits 2 naming it. |
| `bin/services rename-forge-users` | Renames the forge's two accounts in place from their legacy logins (`pmoore`, `agent-user`) to the configured names (`FORGE_HUMAN_USER`, `FORGE_AGENT_USER`), keeping each account's ID, tokens, memberships and repositories, then moves the agent's token file to the new name. Takes no arguments. A taken target name, or a pair with neither name on the forge, refuses it with nothing changed. The old names are redirects (307) after a rename, and a run is read by what each name reads as: a run that stopped halfway (the human renamed, the agent not) is completed by running it again, and a second run changes nothing. See [Renaming the forge's accounts](docs/operating.md#renaming-the-forges-accounts). |
| `bin/services rotate-agent-token` | Deletes every token of the agent account (`wphillipmoore-vergil-user`) on the forge, mints a new one and writes its file. The control for a token that must stop working, and the remedy after a data reset or a restore. It also works with no token file, or with the forge holding none. |
| `bin/services revoke-agent-token` | Deletes every token of the agent account (`wphillipmoore-vergil-user`) on the forge and removes the token file, minting nothing. The response to a suspected exposure: the agent VMs then hold a token the forge refuses until `rotate-agent-token` runs. |
| `bin/services migration-account create\|lock\|status` | The admin account `migrator`, which runs the migrations and nothing else. `create` makes it from absent, re-activates it from locked (clears `prohibit_login`, mints a new token), and refuses from active, naming `lock`; its token goes to `~/.config/vergil-services/migrator-token` (mode `0600`). `lock` deletes its tokens and the file and sets `prohibit_login`. `status` prints `absent`, `active` or `locked`. See [Migrating an org](#migrating-an-org). |
| `bin/services egress open\|close\|status` | The migration's outbound window: three runtime nftables rules, inserted at the top of `services_fw forward`, that let the Forgejo container alone reach the outside on TCP 443 and DNS. `close` deletes them by handle and logs the destinations reached; a VM restart drops them. `up` refuses while a window is open. `open` refuses, and inserts nothing, unless the forge's one default route goes via the front network from its front address. See [Migrating an org](#migrating-an-org). |
| `bin/services migrate --org <forge-org> --from <github-org> --token-file <file> --repo <name>...` | Migrates exactly the repositories named (at least one `--repo`; nothing lists the GitHub org) as `migrator`, then deletes each finished migration's task row and runs `migrate-token-check`. It refuses an existing repository, a closed window and a token file that is not mode `0600`. |
| `bin/services migrate-token-check --token-file <file>` | Exits 1 if a migration row is left in Forgejo's `task` table, if the token's text is anywhere in the database, or if a repository's stored clone URL holds a credential. It never prints the token. |
| `bin/services remap-authors --org <forge-org> --accounts <file>` | Remaps the authors of the org's migrated GitHub rows (issues and pull requests, comments, releases, reactions and reviews) to the fleet's forge accounts that the accounts file maps by GitHub ID, in one transaction, and prints the counts. Rows with no mapping are left and counted. It refuses an org or a mapped forge user that is missing, before any change, and a second run remaps nothing. See [Migrating an org](#migrating-an-org). |

All six forge commands take the lifecycle lock, so none runs while another command holds it. They are described in [The forge's accounts, protection and the agent token](#the-forges-accounts-protection-and-the-agent-token). The five migration commands take it too.

An unknown command exits 2 with the usage line.

**One lifecycle at a time.** Every command that starts, stops or changes the VM or the data disk takes one
host-wide lock, `~/.config/vergil-services/lifecycle.lock`, for its whole run, and refuses at once, naming the
holder, when it is held. A lock left by a command from an earlier boot of the Mac cannot have a live
holder: the next command takes it over, logs that to `<snapshot directory>/backup.log` and names any
snapshot directory that holds an image but no marker, for the owner to remove by hand. A lock from the
current boot whose process is gone is reported by `status` and never taken over: check what the command
left half done, then remove the lock directory.

## The forge's one origin

The forge has one origin on every path: `http://forge.home.arpa:<FORGE_PORT>/`, `FORGE_PORT` being a
setting in `~/.config/vergil-services/config.env` (default `3300`, an unprivileged port no repository in
the fleet forwards). `up` writes the origin, one line, to `~/.config/vergil/services-forge-origin`.

A change of `FORGE_PORT` needs every Lima VM on the Mac rebuilt: the services VM's forward, the firewall's
accepts and every agent VM's port-forward rule carry it when the VM is created, and nothing checks a
VM's stored rule at run time.

`config.env` holds `KEY=VALUE` lines; it is read, never sourced, and an unknown key is refused. The keys:
`SERVICES_DATA_DISK` (default `services-data`; read only by the first `bootstrap`),
`SERVICES_DATA_DISK_SIZE` (`256GiB`), `SERVICES_SNAPSHOT_DIR` (`~/dev/services-snapshots`),
`SERVICES_VM` (`services`), `FORGE_HUMAN_USER` (`wphillipmoore`), `FORGE_ADMIN_USER` (`forge-admin`), `FORGE_AGENT_USER` (`wphillipmoore-vergil-user`), `FORGE_RELEASE_TEAM` (`release`), `FORGE_AGENTS_TEAM` (`agents`), `FORGE_PORT` (`3300`), `SERVICES_ADDRESS`
(`192.168.104.1`), and the schedule's `SERVICES_BACKUP_TIME` (`03:30`), `SERVICES_RESTORE_TEST_DAY`
(`Sunday`) and `SERVICES_RESTORE_TEST_TIME` (`04:30`). The projects directory is not here: it is read from the top-level `projects_dir` of
`~/.config/vergil/identities.toml` (epic
[vergil-project/.github#1976](https://github.com/vergil-project/.github/issues/1976)), and the host refuses to
run without it and accepts no per-identity fallback.

## First run

1. Add this line to the Mac's `/etc/hosts` (it needs `sudo`; the human does it):

   ```text
   127.0.0.1 forge.home.arpa
   ```

   The Mac reaches the forge only through its loopback forward, so the human's sessions never cross the
   shared VM network. `up` refuses to go on while `/etc/hosts` maps the name to anything else.

2. `bin/services bootstrap` creates, formats and fills the data disk (see [Bootstrap](#bootstrap)).
3. `bin/services up`.

## Bootstrap

`bin/services bootstrap` runs once per data disk, under the lifecycle lock, and needs no stack running.
In order, it:

1. records `SERVICES_DATA_DISK` as the active disk when none is recorded yet; then creates the active disk
   (`limactl disk create`, `SERVICES_DATA_DISK_SIZE`, raw) and excludes it from Time Machine when it does not
   exist, or checks it (containment, Time Machine) when it does;
2. starts the VM, with the disk attached and unmounted while it is blank;
3. probes the disk inside the VM with `blkid -p` on its by-path device. Exit 2 (no signature) means blank.
   Exit 0 (a signature) stops it with `the data disk <name> already carries a file system; bootstrap
   creates new data only`, before any `mkfs`; any other exit stops it with an error. The disk's name is also
   its file system's label, so a name of more than 16 characters is refused;
4. formats the disk (`mkfs.ext4`) and mounts it at `/srv/services`, with `chattr +i` set on the empty
   mountpoint first;
5. creates `forgejo/` and `postgres/` and generates the five instance secrets under
   `/srv/services/forgejo/secrets/`, inside the VM: `secret_key`, `internal_token` and `jwt_secret` from a
   one-shot `nerdctl run --rm` of the pinned Forgejo image, the runner secret from `openssl rand -hex 20`
   and the database password from `openssl rand -hex 24`. None is ever printed or an argument on the Mac.
   It renders `app.ini` from `services/forgejo/app.ini.tmpl`, with `[database] PASSWD` from `db_password`;
6. sets every owner and mode (`apply_ownership`).

The secrets are generated once and never regenerated: a second `bootstrap` finds a disk with a file system
and stops. This is why `bootstrap` never formats a disk that has a file system, whether or not it holds
data: the secrets and the Forgejo and Postgres data on it cannot be rebuilt from anything.

### app.ini after a template change

`bootstrap` writes `app.ini` once, and no other command rewrites it: `rebuild`, `up` and `restore` keep the data disk's
file as it is. A change to `services/forgejo/app.ini.tmpl` therefore reaches only a disk bootstrapped after the change.
`bin/services app-ini-sync` brings an existing disk's `app.ini` into line with the template after such a change. It
renders the template as `bootstrap` does, keeps the database password and every instance secret, and prints one line
per difference: `added [section] KEY = value`, `changed [section] KEY: old -> new` or `removed [section] KEY (was old)`.
`[database] PASSWD` and any secret value print as `(value withheld)`. It writes the file only when it differs, atomically,
owner 1000:1000 and mode 0600, then restarts the forge when it runs and waits up to 120 seconds for its health check. With
the forge down it says the new file takes effect at the next `bin/services up`. A second run reports `no change` and touches
nothing. It needs the VM running and a bootstrapped disk, runs under the lifecycle lock and takes no arguments.

### Starting over

A `bootstrap` that fails after step 4 leaves a formatted disk, which a second `bootstrap` refuses. No
command erases a data disk. Starting over is a deliberate manual step, by hand, with the VM stopped
(`bin/services down`):

```sh
limactl disk delete <disk name>
```

then remove `~/.config/vergil-services/active-disk` (or leave it, naming a disk that no longer exists, and
`bootstrap` creates it again) and run `bin/services bootstrap`. This destroys the disk's data and secrets.

## The stack

`services/forgejo/compose.yaml` runs Forgejo and Postgres on the VM's rootful containerd, with the images
pinned, each by tag and content digest, in `services/forgejo/versions.env` (the only place a version is
written). `up` copies the compose file and `compose.env` (the images, `FORGE_PORT` and `SERVICES_ADDRESS`; no
secret) to `/etc/vergil-services/forgejo/` in the VM (not `/etc/services`, the stock port-name file) and runs
`nerdctl compose up -d`.

- Postgres sits only on `forge-internal`, an internal compose network, and publishes nothing. It reads its
  password only through `POSTGRES_PASSWORD_FILE` from the `db_password` secret, and every network connection
  authenticates with it. No committed file holds a password.
- Forgejo is on `forge-internal` and on a second network that carries its one published port, `FORGE_PORT`,
  published on exactly two addresses: the VM's shared-network address and the VM's own `127.0.0.1` (for the
  Mac's forward). Nothing publishes on `0.0.0.0` or on port 80. The VM's packet filter, not these
  declarations, is the network boundary. nerdctl ignores `internal: true`, so `forge-internal` gets a gateway
  too, and which of the two default routes Forgejo gets first is not deterministic. Every start pins its only
  default route to the front network ([The forge's default route](docs/operating.md#the-forges-default-route)).
- Forgejo cannot read its database password from a file, so `bootstrap` writes it into `app.ini`
  (`[database] PASSWD`, mode `0600`, owner `1000:1000`, on the data disk).
- `app.ini` also sets `DOMAIN = forge.home.arpa`, `HTTP_PORT` and `ROOT_URL` from `FORGE_PORT`, no SSH,
  `OFFLINE_MODE`, `INSTALL_LOCK`, Actions on, registration off, and the instance secrets as `file:` URIs
  under `/run/forgejo-secrets/`.
- The Forgejo image is the `-rootless` one (uid 1000, no s6 or root inside it) on rootful containerd.
  `lib/forgejo.sh`'s `forgejo_exec` runs `forgejo` inside its container, for the accounts and the runner's
  registration.

## The runner and its job runtime

One runner, `services-runner`, runs the forge's Actions jobs. Its daemon is the systemd unit
`forgejo-runner.service` in the services VM, not a container, running as the dedicated `runner` user
(uid 2000). Jobs run on a second, separate container runtime in the same VM: rootless Podman under that user,
with its own socket and storage and no root, apart from the rootful containerd that runs Forgejo and Postgres.
The runner's version is `RUNNER_IMAGE` in `services/forgejo/versions.env`; `up` copies the binary out of that
image into `/usr/local/bin/forgejo-runner` in the VM, once per image.

**The job images.** The runner has two labels, `debian` and `node`, and each maps to a job image pinned in
`services/forgejo/versions.env`: `JOB_IMAGE_DEBIAN` (a dated `bookworm` tag) and `JOB_IMAGE_NODE` (a Node 22 LTS
`-bookworm` tag). Both follow the file's pin rule, `<image>:<tag>@sha256:<digest>`, never a tag alone: `forgejo_versions_load`
refuses either as a tag alone, and requires both. `lib/runner.sh` builds `RUNNER_LABELS` from the loaded pins
(`debian:docker://${JOB_IMAGE_DEBIAN},node:docker://${JOB_IMAGE_NODE}`), and the rendered `runner.labels` holds one array
element per label. A new job image is a new line in `versions.env`, with its tag and digest read from the registry.

**The fixed registration.** `up` runs `lib/runner.sh`'s `runner_register` every time, before it starts the
runner. Both halves come from the one `runner_secret` on the data disk, so a rebuild or a restore gets the same
runner:

- The forge side: `forgejo forgejo-cli actions register --name=services-runner --labels=debian,node --secret-stdin=stdin`,
  in the Forgejo container, with the secret file on stdin, so the secret is never in an argument and never
  reaches the Mac. It prints the runner's UUID, the same one on every run. Every value flag is written in
  `--flag=value` form, because urfave/cli gives a bare flag the next argument as its value: `--secret-stdin
  --name X` would make the name `runner`. The labels are the names only (`runner_label_names` in `lib/runner.sh`
  cuts each entry of `RUNNER_LABELS` at its first `:`): the runner declares only the names when it starts, so the
  registration stores the same names and the forge and the runner agree.
- The runner side: `/etc/forgejo-runner/config.yaml` (from `services/forgejo/runner/config.yaml`, owner
  `root:runner`, mode `0640`) names the forge's origin, the UUID and `token_url:
  file:$CREDENTIALS_DIRECTORY/token`; the unit loads the secret with `LoadCredential=`. Neither
  `create-runner-file` nor `register` is used (deprecated in runner v13.3.0), and no registration file is written.

After the registration, `up` reads the stored name back from the forge's `action_runner` table
(`select name from action_runner order by id`). It stops, before the runner is installed, unless the table
holds exactly one row and that row is `services-runner`; `status` runs the same check. Each registration
rewrites the stored name, so an `up` also corrects a runner that an earlier `up` stored under another name.

The stored name was once wrong: V1 (#8) found the forge storing the runner as `runner`, not `services-runner`. The
fix is in the registration, not the docs: #60 passes `--name=services-runner` in `--flag=value` form, and `up` and
`status` check the stored name. The name in these docs is `services-runner`, and it is unchanged.

The stored labels are read back the same way, from the `agent_labels` column (`select agent_labels from action_runner
order by id`), a JSON array of names such as `["debian","node"]`. `up` checks them after it has installed and started the
runner, and exits 1 unless the table holds exactly one row and that row is exactly the array of the names in
`RUNNER_LABELS`; `status` runs the same check and prints `runner labels: ["debian","node"]`. A stored `debian:docker://...`
form, which no `runs-on: debian` or `runs-on: node` job matches, is refused by name.

No restart is needed after the registration. The registration and the runner's own declaration now write the same
names, so the forge holds what the runner declares, and the runner's config keeps the full `name:docker://image`
mapping. A changed binary, config or unit restarts the runner; an unchanged one is only started when it is not running,
so a re-run of `up` never cuts a job short.

**What a job gets.** No privilege, no runtime socket, no volume and no service network (`privileged: false`,
`docker_host: "-"`, `valid_volumes: []`, an empty `container.network`). The one thing it can reach is the
forge, by name, at `http://forge.home.arpa:<FORGE_PORT>/`: the runner adds `forge.home.arpa` at the services
VM's address to every job, and the packet filter drops everything else the job runtime sends. The rules are
the `output` and `job_out` chains of the ruleset in `lima/services.yaml`. The job runtime's traffic is matched
by its owner (`meta skuid` 2000) in `output`, not by interface in `forward`, and `job_out`:

1. accepts replies to connections it already has;
2. includes `forge_dnat`, the one exception written once, which the `forward` chain includes too: a connection
   DNATed to Forgejo's published port (conntrack status `dnat`, original destination TCP `FORGE_PORT` on the
   shared-network address). It is the only accept toward a container subnet anywhere in the ruleset;
3. accepts DNS on port 53 to the systemd-resolved stub (127.0.0.53) and nothing else toward an address; Lima's
   resolver is not accepted, so a broken stub fails visibly;
4. drops every address of the VM itself (`fib daddr type local`), every private range, which covers the
   container subnets, the shared VM network (so a job cannot reach an agent VM), `host.lima.internal` (the
   Mac's loopback, on every port, `FORGE_PORT` included) and the LAN, and IPv6;
5. accepts the rest: the internet, for images and actions.

So a job reaches `forge.home.arpa:<FORGE_PORT>` and nothing else of the VM or the network. What a job can
reach is shown from a trial job at D1 and again at V2.

**Job DNS.** Jobs take DNS only through the systemd-resolved stub on `127.0.0.53`. PR #74 (#72) removed the
`job_out` accept to `192.168.104.2`, which was only a slow fallback. At V3 (#10), with a real workflow job on the
playground, the job's `resolv.conf` held one nameserver, `10.89.0.1`, the DNS of the job's own per-job Podman
network. With the `192.168.104.2` accept removed, everything still worked: the image pull, lookups of
`example.com` and `forge.home.arpa` in about 1 to 4 ms, and both fetches. With the `127.0.0.53` accept removed,
the image pull failed at once; with the image cached, each lookup took about 5 s, and `example.com` did not
resolve. So a real job needs the `127.0.0.53` accept, both for the runtime's image pull (uid 2000) and for the
job's own lookups.

**What a workflow must do.** These are the facts a workflow works from, as the V1 and V2 trials recorded them.

- The `debian` job image has neither `curl` nor `git`. A workflow that calls
  the forge installs them first.
- The forge requires sign-in: an unauthenticated `/api/v1/version` returns 403 (`REQUIRE_SIGNIN_VIEW`). A check
  by name from a job therefore uses the job token.
- The job token's refusals, as recorded at V2 (run 28): a `git push` to `main` and a tag push, both declined by
  the pre-receive hook; a contents write to `main`, HTTP 403; an API merge of a pull request into `main`, HTTP
  405 (`User not allowed to merge PR`); and an API tag creation, HTTP 422 (`user not allowed to create protected
  tag`).
- `agent-user` reads Actions runs, jobs and logs and re-runs jobs: the `agents` team has write on the actions
  unit since #62, and the runs list, job list and log return 200 and the re-run 204. It cannot list runners
  through the API (HTTP 403, from the live check on #62), so listing them needs a forge administrator. `up` and
  `status` need no such access: they read the stored name and labels from the `action_runner` table in Postgres,
  not through the API.

## The forge's accounts, protection and the agent token

`bin/services setup-accounts`, `update-agents-units`, `protect-repo`, `rename-forge-users`, `rotate-agent-token` and
`revoke-agent-token` call the forge through its admin CLI in the Forgejo container and through its API. This section first records the facts those
calls rest on, copied from the decision record's `FORGE_CAPABILITIES` section in
[`docs/decisions/0001-bootstrap-spike.md`](docs/decisions/0001-bootstrap-spike.md). It then describes what the
CLI does with them. Nothing here goes beyond the record. The parts the record does not test, and what the live
forge has confirmed since, are listed at the end, under "Confirmed live, and what is not". The records in this README,
and in `docs/decisions/0001-bootstrap-spike.md` and `docs/decisions/0002-actions-spike.md`, name the accounts as they
were when recorded: `pmoore` and `agent-user`, which were renamed under [#125](https://github.com/vergil-project/vergil-services/issues/125)
to `wphillipmoore` and `wphillipmoore-vergil-user`.

### The spike's facts

The spike ran Forgejo 17.0.2 (v17) on a scratch instance.

**Account names.** Every default name passed the reserved-name check: `forge-admin` (with `--admin`), `pmoore`
and `agent-user`. The record also tested `agent-reviewer` and `owner-test`, which are test names.

**The throwaway administrator.** A site administrator is made with `forgejo admin user create --admin`, given a
token with `forgejo admin user generate-access-token`, and deleted with `forgejo admin user delete --username
<name>`. The delete removes the user and its token: the token then answers 401 and the user 404.

**Setup calls.** The record ran these with one `forge-admin` token, and each succeeded:

| Call | Result |
|---|---|
| `POST /admin/users/pmoore/orgs` with `{"username":"home","visibility":"private"}` | 201 |
| `POST /orgs/home/teams` for `release` and `agents` (`permission: write`, `includes_all_repositories: true`) | 201 each |
| `PUT /teams/{id}/members/{user}` | 204 |
| `PATCH /admin/users/agent-user` with `{"max_repo_creation":0,"allow_create_organization":false,...}` | 200 |
| `POST /orgs/home/repos` | 201 |
| `POST /repos/home/playground/branch_protections` and `.../tag_protections` | 201 |
| `PATCH /repos/home/playground/branch_protections/main` | 200 |
| Reads: `/admin/users` and a user's token list | 200 |

The record's decision 1 takes the throwaway administrator to be a site administrator of the same kind as
`forge-admin`, so the setup run makes these calls with its token instead.

**The agent's own limits.** The record's trial answered `POST /user/repos` with a 500, and the forge's log said
`user has reached maximum limit of repositories [limit: 0]`. With the agent's token that call cannot reach the limit.
The token holds `read:user`, not `write:user`, so Forgejo refuses the call on its scope before any limit is read
(`routers/api/v1/api.go:689`, `760-761` and `798`; `routers/api/v1/permissions/token_requires_scopes.go:34`). The
setup therefore does not expect a 500 from that call, and it proves the limit by reading it back. Setup checks the
limits as these four checks, each printed as one line:

1. **The read-back.** `agent-user`'s `max_repo_creation` is 0, its `allow_create_organization` is false and its
   `is_admin` is false. The admin API cannot show these: its user replies carry neither limit
   (`services/convert/user.go`, `toUser`; `modules/structs/user.go`). Setup reads the `user` row by `lower_name` in
   the Postgres container, with `psql` (`forgejo_db_query`), and compares the three values. A PATCH that the read-back
   does not confirm fails, naming the field, its expected value and the value read.
2. **The scope check, `POST /user/repos` 403.** The agent token cannot create a personal repository. It lacks
   `write:user`, so the 403's message is the scope refusal. The `/user` group's scope check runs before the route's own
   (`api.go:689`, `760-761`, `798`). The repository limit is not tested by this call; check 1 proves it.
3. **The scope check, `POST /orgs/home/repos` 403.** The agent token cannot create a repository in the organization. It
   lacks the organization scope, which the `/orgs/{org}` group checks (`api.go:1282-1347`), so the scope refusal comes
   before the handler's team check (`routers/api/v1/repo/repo.go:553-559`). The team's `can_create_org_repo` is false,
   which `_setup_team` reads back from `GET /teams/{id}`.
4. **The limit check, `POST /orgs` 403.** The agent cannot create an organization. The route runs the creation
   permission before the scope check (`api.go:1280`; `routers/api/v1/permissions/doer_can_create_organization.go:10-14`;
   `models/user/user.go:305-308`), and it refuses with the doer's name as the message, so the 403's message must be
   `agent-user`. That refusal is the effect of `allow_create_organization` being false.

Each 403 is accepted only with its own message: a 403 for another reason fails the check that names it. A 201 for
any of the three calls fails the setup, and names the `vrg-limit-check` that the call may have left. The former live
check, `POST /user/repos` at its limit returns 500, cannot occur with this token's scopes, since the token lacks
`write:user`. The limit is proved by check 1 instead. The 500 that the limit returns was seen at V1 (#8), with a
short-lived token that held `write:user`; this token never reaches the limit.

**Tokens.**

- Listing another user's tokens, `GET /users/agent-user/tokens`, with `forge-admin`'s token returns 200, with no
  `Sudo` header and no password.
- Deleting another user's token, `DELETE /users/agent-user/tokens/{id}`, with `forge-admin`'s token returns 401
  `auth method not allowed`, also with `Sudo: agent-user`. With `forge-admin`'s password as basic auth plus
  `Sudo: agent-user` it returns 204, and the token then answers 401. A one-run token cannot delete itself.
- The record tests account deletion only: `forgejo admin user delete` removes the account and its token. It
  records no password-free way to delete an account's token while the account stays.
- Expiry: v17 has none. `CreateAccessTokenOption` has only `name`, `scopes` and `repositories`, and the CLI has
  no expiry flag.

**Branch protection on `main`.** The record's body is:

```json
{"rule_name":"main","enable_push":true,"enable_push_whitelist":true,"push_whitelist_teams":["release"],"enable_merge_whitelist":true,"merge_whitelist_teams":["release"],"apply_to_admins":true}
```

For auto-merge it adds `"enable_status_check":true,"status_check_contexts":["spike / check (pull_request)"]`.

| Account | Push to `main` | Merge a PR (API) |
|---|---|---|
| `pmoore` (`release`) | allowed | 200, `merged: true` |
| `owner-test` (organization owner) | refused (`Not allowed to push to protected branch main`) | 405 (`User not allowed to merge PR`) |
| `forge-admin` (site admin) | refused | 405, also with `force_merge: true` |
| `agent-user` | refused | 405 |

With `apply_to_admins: false`, `owner-test` was still refused, for both push and merge. The site admin was not
retested with that setting, so `apply_to_admins: true` is kept. Neither organization owners nor site admins bypass
the protection.

**Auto-merge through the API.** On PR #3, from `agent-user`, with the check required: `agent-user` posting
`merge` with `"merge_when_checks_succeed":true` got 405. `pmoore`'s immediate merge got 405 (`Not all required
status checks successful`). `pmoore`'s `{"Do":"merge","merge_when_checks_succeed":true}` got 201, and the forge
merged the PR itself about 20 seconds later, when `spike / check (pull_request)` turned `success`, with
`merged_by: pmoore`.

**Tag protection.** The record's body is `{"name_pattern":"*","whitelist_teams":["release"]}`:

| Account | Push a tag | API create | Move (force push) | Delete (push) | API delete |
|---|---|---|---|---|---|
| `pmoore` | allowed | n/a | n/a | n/a | n/a |
| `owner-test` | refused (`Tag ... is protected`) | 422 | refused | refused | 422 |
| `forge-admin` | refused | 422 | refused | refused | 422 |
| `agent-user` | refused | n/a | refused | refused | n/a |
| job token | refused | 422 | n/a | n/a | n/a |

None of organization owners, site admins and the job token bypasses it.

**Sign-in at V1 (the record, under the private rule that epic #2172 section 7.4 replaces).** The organization `home` was created private through the API. With
`REQUIRE_SIGNIN_VIEW=true`, `FORCE_PRIVATE=true` and a private organization, unauthenticated requests from the
agent VM (an identity with no forge account), through both `forge.home.arpa:3300` and `host.lima.internal:3300`,
and from a job, got: 403 for `/api/v1/users/pmoore`, `/api/v1/orgs/home`, `/api/v1/repos/home/playground` and
`/api/v1/repos/search`; 303 to the login page for `/home`, `/home/playground`, `/pmoore` and
`/explore/{repos,users,organizations}`; and 401 for `git-upload-pack`. No body contained `playground`, `pmoore`
or `"home"`.

**The Actions job token.**

- v17 has no setting for the job token's permissions, at instance, organization or repository level. Workflows
  have no `permissions:` key the forge reads, and the API schema has no such field.
- The v17 documentation says the token reads its repository and, on `push` runs, can write to it. A
  `pull_request` run does not have write permissions. The token is limited to its own repository and destroyed
  when the run ends.
- From a job on a push to `main`: a push to `main` was refused; a push to an unprotected branch was allowed; a
  tag push was refused (`Tag t-job is protected`); an API tag was 422; an API merge of PR #2 was 405; an API
  `merge_when_checks_succeed` was 405.

**Where v17 expresses a right more finely than GitHub's rulesets.**

- Push and merge allowlists by team or by user.
- A separate approvals allowlist (`approvals_whitelist_teams`).
- `protected_file_patterns` and `unprotected_file_patterns`.
- `push_whitelist_deploy_keys`.
- `block_on_official_review_requests`, `block_on_outdated_branch` and `require_signed_commits`.
- Tag protection by name pattern and team.
- Access tokens limited to named repositories (the `repositories` field).
- "Authorized integrations": `forgejo admin user create-authorized-integration`, with JWT claim rules, `--scope`
  and per-repository `--repo`, including Actions OIDC tokens.

**The record's decisions.** Setup tokens: each setup run creates a throwaway site administrator, mints its token
and deletes the account on the way out, which also removes the token; no long-lived admin token exists. Token
expiry: v17 has none, accepted as a v17 constraint, with rotation (`rotate-agent-token`) as the control. The Actions
job token: its permissions cannot be lowered, accepted as a v17 constraint (see above). V2 and every upgrade
re-run the check that a job cannot push to `main`, merge into it or create a tag, and stop if any of them
succeeds.

### What the CLI does with them

**Setup (`setup-accounts`).** Each run first deletes any throwaway administrator an earlier run left, when another
administrator exists. An earlier throwaway that is the last administrator waits, since the forge refuses to delete
the last administrator, and is deleted once `forge-admin` exists. Then:

- creates `FORGE_ADMIN_USER` (`forge-admin`, a site administrator for the web UI only; no call uses its token)
  first, with `forgejo admin user create --admin`, which needs no token, and deletes any deferred throwaway. An
  existing `forge-admin` that is not an administrator is an error;
- opens the run's own throwaway administrator, for the API calls only, and creates `FORGE_HUMAN_USER` (`wphillipmoore`)
  and `FORGE_AGENT_USER` (`wphillipmoore-vergil-user`). The human and admin accounts get a generated password, printed once; the
  agent's is dropped, since it authenticates by token alone;
- takes each org from its `--org` flag (at least one; none, or a bad or repeated one, exits 2 naming the flag) and,
  for each org in turn, creates the organization owned by the human account, public, or switches an existing private
  one to public (`changed the organization <org> from private to public`), reads it back, and refuses any other
  visibility. Every organization and repository is public inside the sealed instance, not private (epic
  [vergil-project/.github#2172](https://github.com/vergil-project/.github/issues/2172) section 7.4). Then every
  private repository of the organization is switched to public, one line each (`changed the repository <org>/<repo>
  from private to public`), and read back;
- creates the team `FORGE_RELEASE_TEAM` (member: the human account) and the team `FORGE_AGENTS_TEAM` (member:
  the agent), each with write on every repository of the organization. Forgejo 17.0.2 refuses a team that names no
  units, and it sets a team's permission to the lowest mode of its units, so each team names its units, all at
  write (the constants `FORGE_RELEASE_UNITS` and `FORGE_AGENTS_UNITS`):
  - `release` holds code, pulls and releases. It is the team that updates `main` (the `main` rule names it for push
    and merge), pushes tags and cuts releases, so it needs those three units and no others;
  - `agents` holds actions, code, issues and pulls. It writes code and workflows, opens and merges its own pull
    requests into `develop`, creates and comments on issues, and reads commit status through the code unit. It holds
    the actions unit so that agents can read the runs, jobs and logs of the workflows they change, and re-run and
    cancel jobs themselves. Actions at write also lets Forgejo treat the team's members as trusted to run the
    workflows of fork pull requests and to approve runs (`services/actions/trust.go`, `userCanWriteActionsOnRepo`).
    Neither the `main` rule nor tag protection depends on the actions unit: both name the release team by
    membership, and the push and merge fallbacks check the code unit.

  Neither team holds the wiki, projects, packages, external wiki or external issue tracker units, and only `agents`
  holds actions. Both teams are created without repository creation (`can_create_org_repo` is false). Each team is
  read back after its create, and then compared with what setup asks: a difference is an error naming the team and
  the field, and an existing team is checked, never recreated. Forgejo replaces a team's units wholesale: a
  `PATCH /teams/{id}` with a `units_map` deletes the team's units and inserts the ones sent
  (`routers/api/v1/org/team.go`, `models/org_team.go`), so the body carries every unit. An `agents` team made before
  the actions unit was added is brought to the set by `bin/services update-agents-units`, which sends only the
  team's name and the full units map, and leaves its members, repositories and `can_create_org_repo` alone. Setup
  itself still refuses a team whose units differ;
- sets the agent's own repository limit to 0, turns off its organization creation and makes it no site
  administrator, then reads the three back from the forge's database. A row that already reads 0, f and f is not
  patched again. The instance-wide limit is not set. Setup sets nothing for the Actions job token, which v17 does not
  configure;
- checks the agent's refusals with its own token, as the four checks above describe: `POST /user/repos` and
  `POST /orgs/home/repos` must each answer 403 with the scope refusal, and `POST /orgs` must answer 403 with the
  agent's name. Any other status or message fails the setup, and so does a 201;
- mints the agent's token, or checks the token file, as below.

Every call goes through the one throwaway administrator of the run, which is deleted on every exit.

**Protection (`protect-repo`).** Each repository gets three rules, each read back, and any field that differs
fails the command:

- `main`: pushed and merged only by the team `FORGE_RELEASE_TEAM` names, with the required checks and no approval
  count:

  ```json
  {"rule_name":"main","enable_push":true,"enable_push_whitelist":true,"push_whitelist_usernames":[],"push_whitelist_teams":["release"],"enable_merge_whitelist":true,"merge_whitelist_usernames":[],"merge_whitelist_teams":["release"],"apply_to_admins":true,"enable_status_check":true,"status_check_contexts":["..."],"required_approvals":0}
  ```

- `develop`: changes only by pull request, merged only by the team `FORGE_RELEASE_TEAM` names (the merge whitelist is
  on, naming that team alone and no user), with the same required checks. Until the merge identity exists, no agent
  account can merge into `develop` or `main`, whatever check is required. The read-back fails, naming the merge
  whitelist, when it is off on either branch or names anyone but the release team:

  ```json
  {"rule_name":"develop","enable_push":false,"enable_push_whitelist":false,"push_whitelist_usernames":[],"push_whitelist_teams":[],"enable_merge_whitelist":true,"merge_whitelist_usernames":[],"merge_whitelist_teams":["release"],"apply_to_admins":true,"enable_status_check":true,"status_check_contexts":["..."],"required_approvals":0}
  ```

- Every tag (`name_pattern` `*`), so that only the team `FORGE_RELEASE_TEAM` can create, move or delete one:

  ```json
  {"name_pattern":"*","whitelist_usernames":[],"whitelist_teams":["release"]}
  ```

The required check contexts are the `--require-check` values, exactly, and at least one is needed.

**The agent's token.** The token has these properties.

- Scopes: `write:repository,write:issue,read:user`, the narrowest of v17's scopes that the CLI judges to cover
  clone, push, pull requests, issues, merge, commit status and Actions runs. They are enough for `fj` and the
  agent's work, as confirmed below.
- Reach: the agent's reach is set by its team memberships and by having no repositories of its own. The agents
  team holds write on the actions, code, issues and pulls units of every repository of the organization, so the token
  reaches those units at write level and no others. v17 cannot narrow a token per organization or per operation. That is an accepted constraint and is not
  worked around. The record also names a `repositories` field that limits a token to named repositories. The CLI
  mints the token without it, and the record does not test that field.
- Lifetime: none, since v17 gives no expiry. Nothing in `up` or `status` warns about the token's age.
- Renewal: `rotate-agent-token` is the control. `revoke-agent-token` is the response to a suspected exposure.
- File: `~/.config/vergil/forge/wphillipmoore-vergil-user.token`, mode `0600`, in a directory `~/.config/vergil/forge` with
  mode `0700`. It is named from the agent account; `rename-forge-users` moved it from `agent-user.token`. Setup mints the
  token only when there is no file and the forge holds no token of the agent account.
  Otherwise it checks the file: the forge must hold a token of that name whose last eight characters are the
  file's last eight. A mismatch exits 1 and names `rotate-agent-token`; nothing is minted.

**Deleting the agent's tokens (`rotate-agent-token`, `revoke-agent-token`).** The record shows that deleting
another user's token needs a site administrator's password, so each command makes a throwaway administrator of its
own, and nothing else is used:

- the throwaway administrator is created with `forgejo admin user create --admin`, with a random password the CLI
  generates (`--random-password`, 32 characters) and no forced change of password;
- the password is held only in the run's memory. It is never printed, logged, written to a file, or passed on a
  command line or in the environment of another process;
- the token listing uses the throwaway administrator's token. Each token is then deleted with basic auth as the
  throwaway administrator plus `Sudo: wphillipmoore-vergil-user`, and never with the session's token. Each delete must answer
  204. The listing is read again afterwards and must be empty. Any other status exits 1, naming the token and the
  status;
- the throwaway administrator is deleted on every exit with `forgejo admin user delete`, which also removes its
  token. A failed deletion exits 1 and names the account.

`rotate-agent-token` deletes the old tokens before it writes the new file, so a failure before the write leaves the
file as it was. `revoke-agent-token` removes the file only after the forge's tokens are deleted, and mints nothing.
Both print one line saying what they did. The revoke's line says the agent VMs now hold a token the forge refuses
until `rotate-agent-token` runs.

**Confirmed live, and what is not.** The record left these as untested assumptions. The live forge has since
confirmed them (D1 is #7, V1 is #8):

- the `forgejo admin user create` flags `--random-password-length` and `--must-change-password=false`, and the
  output setup reads (parsing fixed in #36 and #43), with basic-auth calls working afterwards; the
  `forgejo admin user list` header `ID Username Email IsActive IsAdmin 2FA` (D1);
- the agent's `PATCH /admin/users/agent-user` body is accepted, and the limits read back from the `user` columns
  `max_repo_creation`, `allow_create_organization` and `is_admin` (D1, #48);
- `DELETE /users/agent-user/tokens/{id}` returns 204 with a throwaway administrator's generated password as basic
  auth plus `Sudo: agent-user`: `rotate-agent-token` deleted the token at V1, the old token went from 200 to 401
  and the new one works;
- the three refusals at V1: 403 for `POST /user/repos`, `POST /orgs/home/repos` and `POST /orgs`, each with the
  message above;
- the protection bodies, with their extra empty fields and `required_approvals: 0`, are accepted (D1 and V1
  protected the playground with them);
- the scopes `write:repository,write:issue,read:user` are enough for `fj` and the agent's work: at V1, clone, push,
  pull requests, merge through the API with `merge_when_checks_succeed`, commit status, and `fj` issue and comment
  creation; since #62, Actions runs, jobs and logs (the `agents` team holds write on the actions unit);
- at V1, agents cannot push to `main`, and a pull request merged into `develop` through the API on a green check
  with no approval.

Not yet confirmed: that a direct push to `develop` is refused. V1 did not try one, and the record tested `main`
only.

**Using `fj`.** `fj` defaults to HTTPS, and this forge serves plain HTTP. Run it with
`-H http://forge.home.arpa:<FORGE_PORT>` (3300 by default), or inside a clone that has a forge remote. The
repository-limit refusal is an HTTP 500 with an empty body. The forge's log records
`CreateRepository: user has reached maximum limit of repositories [limit: 0]`, so look for that line.

## Migrating an org

Epic [vergil-project/.github#2172](https://github.com/vergil-project/.github/issues/2172) moves an org from
GitHub onto the forge. These five commands are its mechanism, run once per org; the owner's procedure is in
[docs/operating.md](docs/operating.md#migrating-an-org).

- **The account.** `migrator` is an administrator that runs the migrations, so that content whose author has no
  forge account is attributed to it and is easy to find. Its token lives in `~/.config/vergil-services/migrator-token`,
  mode `0600`, and `lock` removes it. `migrator` is never a fleet account.
- **The window.** The forge has no route out by decision. `egress open` opens one for the migration only: three
  nftables rules, inserted ahead of the chain's drops, that match the Forgejo container's current address on
  `forgejo_forge-front` and nothing else (HTTPS to anywhere, DNS to the VM's upstream resolver, and the replies).
  The window is a runtime change, written nowhere, so any VM restart drops it. The rules and how they fit the
  offline decision are in [docs/decisions/0004-migration-egress.md](docs/decisions/0004-migration-egress.md).
- **The GitHub token.** Each org's migration uses a fine-grained, org-limited, read-only, short-lived token that
  the owner makes and passes as a file (mode `0600`) outside every repository. No command prints or logs it, and
  `migrate` sends it to the forge in curl's request on stdin. Where Forgejo keeps it after a migration, and so
  what `migrate-token-check` must look at, is the subject of
  [docs/decisions/0003-migration-credential.md](docs/decisions/0003-migration-credential.md), which the trial
  migration completes.
- **`[migrations]`.** `app.ini` limits what the migrator may fetch to GitHub's hosts
  (`ALLOWED_DOMAINS`) and refuses local networks (`ALLOW_LOCALNETWORKS = false`).
- **The authors.** The forge's API shows every migrated item as `Ghost`, though the database keeps its author.
  `remap-authors` sets the author of the org's migrated rows to the fleet account that the accounts file maps by GitHub
  ID, as Forgejo's own external-account link does. It runs after `migrate`, before the cutover's verify; the procedure is
  in [docs/operating.md](docs/operating.md#migrating-an-org), and the decision in
  [docs/decisions/0005-remap-authors.md](docs/decisions/0005-remap-authors.md).

## Data-disk ownership

Every path the containers read or write on the data disk has the owner, group and mode in the decision
record's `DATA_DISK` table, set inside the VM by `apply_ownership` (`lib/forgejo.sh`), which `bootstrap`
calls. Nothing grants the group anything, and a restore carries the owners in the image.

| Path | Owner | Mode |
|---|---|---|
| `/srv/services` | `0:0` | `0755` |
| `forgejo/`, `forgejo/data/`, `forgejo/conf/` | `1000:1000` | `0700` |
| `forgejo/conf/app.ini` | `1000:1000` | `0600` |
| `forgejo/secrets/` | `0:0` | `0711` |
| `secret_key`, `internal_token`, `jwt_secret` | `1000:1000` | `0400` |
| `db_password` | `999:999` | `0400` |
| `runner_secret` | `0:0` | `0400` |
| `postgres/` | `999:999` | `0700` |

The Mac's Apple virtiofs mount enforced none of this inside the guest, which is why the data lives on a
data disk formatted inside the VM, where a non-owner uid can neither read an owner-only file nor write into
an owner-only directory.

## Sign-in and visibility

Sign-in is required for every view. `app.ini` sets `[service] REQUIRE_SIGNIN_VIEW = true` and
`[service] DISABLE_REGISTRATION = true`, so an unauthenticated request, from any VM or any job, reads no user,
organization or repository content.

Inside the sealed instance every organization and every repository is public, not private (epic
[vergil-project/.github#2172](https://github.com/vergil-project/.github/issues/2172) section 7.4, which reverses
the private rule of #1996 section 5.1). `app.ini` sets `[repository] FORCE_PRIVATE = false` and
`[repository] DEFAULT_PRIVATE = public`, so a repository created later starts public. `setup-accounts` makes each
`--org` public (or switches it from private) and switches every private repository of it to public, reading each
back. Only the fleet's accounts exist on the forge, so this exposes nothing beyond them. The organization `home`
is the public scratch org for ad-hoc repositories Vergil does not manage; nothing managed lives there.

## Mermaid diagrams

Forgejo refuses to render a Mermaid source longer than `[markup] MERMAID_MAX_SOURCE_CHARACTERS` (default
5000 characters). The fleet's docs carry generated task graphs (epic
[vergil-project/.github#2053](https://github.com/vergil-project/.github/issues/2053)), so `app.ini` sets it to
100000. Raise it when a generated graph needs more; `-1` would disable the check and is not used.

The setting is not the whole limit. The Mermaid library has its own text-size limit, about 50000 characters, which
the forge does not raise. At V1 (host check 4), a generated source of 21705 characters rendered, and one of 87000
characters failed with `Maximum text size in diagram exceeded`. So a source over about 50000 characters will not
render on this forge, whatever `MERMAID_MAX_SOURCE_CHARACTERS` says.

## Accepted constraint: the local socket

Postgres authenticates every network connection with the `db_password` secret. The local socket inside the
Postgres container keeps the image's `trust` method, and that is an accepted constraint: only root on the
`services` VM can reach that socket (through `nerdctl exec`), and root there can already read the Postgres
data directory and `db_password`, so authenticating the socket adds no boundary and would complicate backup
and restore, whose `pg_dump` and `pg_restore` run inside the container.

## The active disk

Which data disk is live is state the CLI owns, in `~/.config/vergil-services/active-disk` (mode `0600`, one
line): the first `bootstrap` writes it from `SERVICES_DATA_DISK`, and `restore` writes it for the disk it
creates. Every other command reads the disk from it. `up` and `status` compare the disk attached to the
`services` instance with it and exit 1 on a mismatch, naming `bin/services rebuild`.

## The data disk and Time Machine

The data disk is a sparse raw Lima disk, attached to the `services` VM only with Lima's formatting off,
formatted ext4 by `bootstrap` and mounted at `/srv/services`. Its directory on the Mac holds the instance
secrets, so two rules protect it:

- It may never be inside, equal to or an ancestor of the projects directory, `~/.claude/projects`,
  `~/.claude/skills` or `~/.config`: those are what vergil-tooling's `lib/lima.py` mounts into every agent
  VM, plus `~/.config`. Every command refuses before it starts or stops anything.
- Time Machine excludes it (`tmutil addexclusion`, the sticky form, no `-p` and no root, set when the disk
  is created). `up` refuses to start the VM while it is not excluded, naming `bin/services exclude-disk`;
  `status` reports it. A copy or an imported disk is not excluded until `exclude-disk` is run on it.

No command erases the data disk or runs `limactl disk delete` on it. Erasing it is a deliberate manual step.

## Snapshots, restore and upgrade

A snapshot is a copy of the whole data disk, in a directory of `SERVICES_SNAPSHOT_DIR` (`~/dev/services-snapshots`,
mode `0700`). Only the copy needs the VM stopped. `backup` stops the stack and the VM, then copies the image with
`lib/sparse_image.py`, which reads and writes only the image's allocated extents (the holes are never read) and
reports the canonical hash of what it read from the source. It confirms the VM stayed stopped and writes the
manifest, and only then restarts what was running. With the VM up again it hashes the copy with the same
canonical hash and checks it against the source's, checks the copy's size against the bound (1.10 times the
source's `du -k` plus 64 MiB), and discards the snapshot if any check fails. It then runs `verify` and, only when
that passes, retention: the newest seven verified snapshots, the newest restore-tested one and the snapshot taken
before an upgrade (until an upgrade succeeds) are kept, and nothing else the marker file does not name is touched.

The manifest records `sparse_sha256`, the canonical hash, which is the same for a source and its copy whatever
their extents are. A snapshot made before this change records `sha256`, the full-image hash; `verify` and `restore`
still check those with it. A run appends one `phase` line per phase to `backup.log`, then `downtime` and `total`
lines, and its `ok` line last. Each line reads `<UTC time> <snapshot> phase <name> <N>s`, with `<name>` one of
`stop`, `copy`, `restart`, `copy-hash`, `verify` and `prune`. The `downtime` line is the time the VM was stopped.
The step-3 run on 2026-12-14 took 35 m 43 s before this change, and the forge was down for about 19 minutes. The
280 s the spike estimated did not hold on the live Mac. Since #69 the copy reads and writes only the allocated
extents. One live backup after that change, on 2026-12-15, took 18 s in total, with 16 s of downtime. That is one
measurement, not a guarantee: each run's `downtime` line in `backup.log` gives that run's figure.

A run that fails a check, or whose restart, prune or log append fails, exits 1 with its outcome and never prints
`ok` (#83). When `backup.log` cannot be written, the run still restarts the VM and finishes the snapshot, but it
prints an error naming the log and exits 1, since it has no durable record.

`restore` imports a verified snapshot with `limactl disk import` into a disk whose name does not exist yet,
excludes that disk from Time Machine (`tmutil addexclusion`), records it as the active disk and recreates the
instance with it attached. `upgrade` applies whatever `versions.env` pins after a pre-upgrade backup and
exits 1, naming both values and the snapshot, when the running Forgejo version or an image digest differs.

Every snapshot holds the instance secrets. Time Machine backs the snapshot directory up and keeps its own
history, so retention bounds the copies on the Mac only. The Time Machine destination must be encrypted.
`status` and `backup` read the destination's `LastKnownEncryptionState` from the Time Machine preferences,
which macOS reports without root, and warn when it is not `Encrypted`. That is the last known state only, so
the CLI can warn but cannot prove: **the human's attestation at D1 that the destination is encrypted is the
control.** `status` also warns when the newest verified snapshot is older than two days and when the snapshot
directory is excluded from Time Machine.

[docs/operating.md](docs/operating.md) covers planned restarts, retention, restore, what a snapshot does not
carry, `rotate-agent-token` after every restore, erasing and growing the disk, and the patch routine.

## The restore test and the schedule

`bin/services restore-test [<snapshot>]` proves that a snapshot restores. It takes the lifecycle lock and
restores the newest verified snapshot by default, or the one named. It runs `verify` first and refuses a
snapshot that fails it, creating nothing. Then it:

1. imports the snapshot's image with `limactl disk import` into a throwaway disk, and excludes that disk from
   Time Machine;
2. creates and starts a throwaway VM from the services template, with the shared-network stanza removed (no
   shared network) and the forwards replaced by Lima's ignore-all rule alone (no port forwarded to the Mac),
   and the throwaway disk attached in place of the data disk. Before it starts the stack, it reads Lima's
   forwards for the throwaway VM, and exits 1 after cleaning up if any host port is forwarded;
3. inside that VM, checks the owners and modes of every path `apply_ownership` sets, starts Postgres and
   Forgejo, and checks that Postgres opens Forgejo's database and that Forgejo's `/api/healthz` on the VM's own
   loopback reports pass at the top level and for the database check, read as `status` reads it. It signs in
   nowhere: `/api/v1/version` needs sign-in while `REQUIRE_SIGNIN_VIEW` is true, so the test does not use it
   (each polled for up to `RESTORE_TEST_WAIT_SECONDS`, 120 by default);
4. deletes the throwaway VM and disk, on success and on failure, and records `restore-test passed <time>` or
   `restore-test failed <time>` in the snapshot's `status` file. `status` shows the last pass, the last
   failure and the newest scheduled skip, and warns when no restore test has passed in the last eight days
   (or none ever has).

A restore test whose result cannot be appended to `backup.log` prints an error naming that log, prints no pass and
exits 1. The snapshot's `status` file still records the real result, and `status` reports it (#84).

Both throwaway names start with `vrg-restore-test-` and carry a per-run suffix. The test never names the live
VM or the live disk, and it does not stop the live VM. It exits 1, and reuses and deletes nothing, when a name
with that prefix already exists; the owner removes the leftover by hand. Its delete is the only
`limactl disk delete` the CLI runs, and it refuses any name without the prefix, the active disk, the disk
attached to the `services` instance, and any disk this run did not create.

**The schedule.** `bin/services schedule install` writes two per-user launchd agents into
`~/Library/LaunchAgents` and loads them with `launchctl bootstrap gui/<uid>`. It runs without root:

| Agent | Runs | When |
|---|---|---|
| `com.vergil.services-backup` | `bin/services backup --scheduled` | daily at `SERVICES_BACKUP_TIME` (`03:30`) |
| `com.vergil.services-restore-test` | `bin/services restore-test --scheduled` | weekly, on `SERVICES_RESTORE_TEST_DAY` (`Sunday`) at `SERVICES_RESTORE_TEST_TIME` (`04:30`), after the backup; it waits up to six hours for the lifecycle lock (see below) |

Both append their output to `<SERVICES_SNAPSHOT_DIR>/backup.log`. Each starts with `/opt/homebrew/bin/bash` and
runs with the PATH `/opt/homebrew/bin:/usr/bin:/bin:/usr/sbin:/sbin`, both fixed in the plist: launchd gives an
agent only the bare system PATH, where `bash` is macOS's 3.2, so neither is looked up. The plists run this
checkout's `bin/services`; after moving the checkout, run `schedule install` again.

`schedule install` refuses to run as root, writing nothing. It refuses, naming what is missing and loading nothing, unless `/opt/homebrew/bin/bash` exists
and every tool the CLI calls (`limactl`, `uv` and the rest) is on that PATH. It replaces agents already loaded.
`schedule remove` unloads both agents and deletes their plists. `schedule status` prints whether each agent is
loaded and when it next runs.

A scheduled backup that finds the lifecycle lock held (an `up`, `rebuild`, `upgrade` or manual `backup` in
progress) skips at once: it appends `skipped: lifecycle lock held by <command> (PID <n>)` to `backup.log` and
exits 0. The scheduled restore test instead waits for the lock, because the daily backup can hold it for
hours: it polls every 30 seconds for up to six hours (`SERVICES_LOCK_WAIT_SECONDS` and
`SERVICES_LOCK_POLL_SECONDS` override the bounds, in seconds). It takes the lock as soon as the holder releases
it and runs. If the wait ends without the lock, it logs that it waited and then skips as the backup does, and
exits 0. A scheduled restore test whose lock holder is no longer running exits 1 at once. A manual command
refuses at once, naming the holder, as before.

launchd's calendar intervals run a job that was missed while the Mac was asleep at its next wake. So a backup
that falls due while the Mac sleeps runs at the next wake, not at the scheduled time.

Each day the scheduled backup stops the VM while the disk is copied sparsely, and the copy's hash, verify and
prune run after the VM is up again (`SNAPSHOT_COPY` in [docs/decisions/0001-bootstrap-spike.md](docs/decisions/0001-bootstrap-spike.md),
with its note on #69). The step-3 run took 35 m 43 s before this change, with the forge down for about 19 minutes.
Since #69, one live backup (2026-12-15) took 18 s with 16 s of downtime: one measurement, and each run's `downtime`
line in `backup.log` gives its own.
[docs/operating.md](docs/operating.md) covers when to run these by hand.

## The VM's sizes

2 CPUs, 4 GiB of memory and a 20 GiB boot disk, stated in the template; the data disk is 256 GiB, sparse.
The sizes are the spike's proposal, inferred from its measurements, and run for the first time at D1.

## The network

The services VM and the agent VMs share Lima's `user-v2` network, with no root-installed helper and no
bridged mode. The template pins no MAC address: Lima derives the services VM's interface MAC itself
(`52:55:55` followed by a hash of the Mac's machine ID and the instance directory).

| Setting | Value |
|---|---|
| `SERVICES_ADDRESS` default | `192.168.104.1` |

The VM's MAC is the guest's `eth0` MAC. `limactl list --json`'s `config.networks[].macAddress` is not the guest's MAC
under `user-v2` (the template's pin does not apply there), so it is not used: `bin/services status` prints the guest's
`eth0` MAC, read in the VM, which is the MAC `leases.json` maps to the VM's address.

The address is held by `~/.lima/_networks/user-v2/leases.json`, which the `user-v2` daemon saves when it stops
cleanly and reloads at start, and by `up`, which exits 1 when the VM's address is not `SERVICES_ADDRESS`. After an
unclean stop of the daemon (a crash, a forced kill, or a reboot without stopping it) the address is not
guaranteed, and `up`'s check fails loudly. If the lease file is lost, the first VM to start gets `.1`, so the
services VM must start first.

Only the services VM may hold the Mac's `127.0.0.1:<FORGE_PORT>`. `up` and `status` check, with `lsof`, that
its only listener is the services VM's own Lima host agent, and exit 1 naming the process otherwise.

The VM's packet filter is the network boundary: one nftables ruleset, in the template, loaded at every boot, before
containerd, by its own `services-firewall.service`, which replaces only its own table and flushes nothing (Ubuntu's
`nftables.service` is masked, so a restart keeps CNI's and Lima's rules). On the shared interface it accepts only TCP
`FORGE_PORT` and Lima's own management path (keyed by its source address), and it forwards nothing from the
shared interface into a container subnet except a connection DNATed to Forgejo's published port. The last rule of
`forward` drops every new connection arriving on the shared interface, so a container network the ruleset does not
name is covered by default. The forge has no egress, by decision: `forward` drops every new connection from a container
network out to the shared interface (Forgejo runs with `OFFLINE_MODE = true`; see `docs/operating.md`).
`bin/services status` fails if `nerdctl` lists a network besides these five: `bridge`, `forgejo_forge-front`,
`forgejo_forge-internal`, `host` and `none`.

The forge networks' subnets come from one definition in `lib/config.sh`: `FORGE_INTERNAL_NET` (`10.4.1.0/24`),
`FORGE_FRONT_NET` (`10.4.2.0/24`) and `SERVICES_NETS` (`10.4.0.0/16`, nerdctl's pool). `compose.yaml` pins each
network to its subnet, and the template's `FORGE_INTERNAL_NET` and `@svc_nets` are rendered from the same values.
nerdctl creates a network only when it is absent, so `up` also compares each live network's subnet with its
definition and refuses to start the stack on a mismatch; `status` exits 1 on one. `docs/operating.md` says what to do.

Container addresses are dynamic. nerdctl assigns each container its address from its network's pool in start order, and
an address can change on any restart: Forgejo and Postgres have already swapped their forge-internal addresses. Nothing
may depend on an address. Everything connects by name, and the checks and probes read addresses live, from
`bin/services status`, or test whole subnets; no address is pinned anywhere, and the forge networks pin only their
subnets. The V1 and V2 trials follow the same rule: D1 handed them the subnets only, and they read container
addresses live.

Runner labels are registered as names only (`debian` and `node`, not `debian:docker://...`). The runner's config keeps the
full `name:docker://image` mapping, and `up` and `status` check the labels the forge stores. The details are in
[The runner and its job runtime](#the-runner-and-its-job-runtime).

The `forward` chain also keeps the stack's internal container network (`forgejo_forge-internal`, Forgejo and
Postgres only, `10.4.1.0/24`, defined once as `FORGE_INTERNAL_NET`) to itself: a new connection from it to any
address outside it is dropped, and no IPv6 is forwarded. The `input` chain likewise drops a new connection from
it, and from every other container bridge range (`10.4.0.0/16`), to any address of the VM itself, and IPv6 from a
bridge, so a listener added to the VM later is covered by default. The runner's cache is disabled, so the VM's
only TCP listeners are SSH, the forge port, the local resolver and containerd's loopback port; the after-restart
check in `docs/operating.md` fails on any other. A new connection into it from any source outside it is
dropped too, so the ruleset alone isolates it whatever CNI installs; the forge port's DNAT exception does not apply to a
new connection from it. `nerdctl compose` does not enforce `internal: true`,
so the ruleset does. A template change reaches the running VM only when it is recreated; see
[Changing the template or the packet filter](docs/operating.md#changing-the-template-or-the-packet-filter).

## Growing the data disk

Growing is deliberate and run by hand, with the VM stopped (`bin/services down`):

```sh
limactl disk resize <disk name> --size <N>GiB
```

then start the VM (`bin/services up`) and, inside it, grow the file system online:

```sh
limactl shell services -- sudo resize2fs /dev/disk/by-label/<disk name>
```

ext4 grows but never shrinks.

## Stopping the VM when it is not in use

The owner stops the VM with `bin/services down` when the host is not in use, to give its CPUs and memory
back to the Mac; `bin/services up` brings it back with its data.

## Tests

`vrg-container-run -- vrg-validate` runs every `tests/check-*.sh` through `scripts/bin/validate-custom`. The
checks run in a Linux container, with BSD-only stubs of `stat`, `shasum`, `readlink`, `realpath` and `sed` first on
`PATH` (`tests/lib/macos-stubs.sh`), so a GNU-only call in the CLI fails a check instead of failing on the Mac.

The gate's markdown lint covers `README.md` only, of this repository's prose. `docs/operating.md` and
`docs/decisions/` are outside its scope: the scope is set by vergil-tooling's `vrg-validate`, not by this
repository, and it is not configurable here. `vrg-validate --markdown` reports those files as skipped. They are
kept to the same wrapping and style by hand.

## License

MIT — see [LICENSE](LICENSE).

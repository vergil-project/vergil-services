# vergil-services

Vergil's portable services host: a Lima VM, its services (Forgejo first) and the bin/services lifecycle CLI.

## Table of Contents

- [Status](#status)
- [Overview](#overview)
- [Commands](#commands)
- [The forge's one origin](#the-forges-one-origin)
- [First run](#first-run)
- [The active disk](#the-active-disk)
- [The data disk and Time Machine](#the-data-disk-and-time-machine)
- [The VM's sizes](#the-vms-sizes)
- [The network](#the-network)
- [Growing the data disk](#growing-the-data-disk)
- [Stopping the VM when it is not in use](#stopping-the-vm-when-it-is-not-in-use)
- [Tests](#tests)
- [License](#license)

## Status

Early development. The VM and its lifecycle commands exist; the Forgejo stack, accounts, runner
and snapshots come in later tasks of the epic
([vergil-project/.github#1996](https://github.com/vergil-project/.github/issues/1996)).

## Overview

The `services` VM is a Lima VM (Ubuntu 24.04, arm64) defined in [`lima/services.yaml`](lima/services.yaml).
It mounts nothing of the Mac. All durable state lives on a dedicated Lima data disk attached to it,
so the VM is disposable: `bin/services rebuild` recreates it and re-attaches the disk as it is.
The design decisions are in [`docs/decisions/0001-bootstrap-spike.md`](docs/decisions/0001-bootstrap-spike.md).

`bin/services` runs on the Mac, by the human or by the host session the human runs within its
limits. It needs Bash 5 or newer (Homebrew's; the system Bash is 3.2 and the CLI exits 1 under it)
and the managed Python that `vrg-host` installs with `uv`.

## Commands

| Command | What it does |
|---|---|
| `bin/services up` | Checks the data disk, starts the VM, checks its shared-network address, writes `~/.config/vergil/services-hosts` and `services-forge-origin`, checks the Mac's `/etc/hosts`, then starts the stack once its data exists and checks the forge's port. |
| `bin/services down` | Stops the VM. |
| `bin/services status` | Shows the VM, its address, the data disk (name, size, use, Time Machine exclusion), the lifecycle lock, the forward and, once the stack runs, each container network's subnet and each container's address. It takes no lock and exits 1 when anything is wrong. |
| `bin/services rebuild` | `down`, recreate the VM from its template with the active disk attached, then `up`. It never changes a disk's contents. |
| `bin/services exclude-disk [<disk>]` | Excludes the data disk's directory from Time Machine (the active disk when none is named), then checks it. |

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
`SERVICES_VM` (`services`), `FORGE_ORG` (`home`), `FORGE_PORT` (`3300`) and `SERVICES_ADDRESS`
(`192.168.104.1`). The projects directory is not here: it is read from the top-level `projects_dir` of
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

2. `bin/services bootstrap` (a later task) creates and formats the data disk and fills it.
3. `bin/services up`.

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

## The VM's sizes

2 CPUs, 4 GiB of memory and a 20 GiB boot disk, stated in the template; the data disk is 256 GiB, sparse.
The sizes are the spike's proposal, inferred from its measurements, and run for the first time at D1.

## The network

The services VM and the agent VMs share Lima's `user-v2` network, with no root-installed helper and no
bridged mode. The services VM's MAC address is pinned in its template so its address on that network does
not depend on Lima's derivation or on which Mac runs it:

| Setting | Value |
|---|---|
| MAC address | `02:76:72:67:73:01` (locally administered, unicast) |
| `SERVICES_ADDRESS` default | `192.168.104.1` |

The address rests on the pinned MAC and on `~/.lima/_networks/user-v2/leases.json`. If that file is lost, the
first VM to start gets `.1`, so the services VM must start first. `up` exits 1 when the VM's address is not
`SERVICES_ADDRESS`. That `user-v2` accepts the pinned MAC is shown on the Mac, at D1's first start.

Only the services VM may hold the Mac's `127.0.0.1:<FORGE_PORT>`. `up` and `status` check, with `lsof`, that
its only listener is the services VM's own Lima host agent, and exit 1 naming the process otherwise.

The VM's packet filter is the network boundary: one nftables ruleset, in the template, loaded at boot by
`nftables.service` in place of Ubuntu's default file. On the shared interface it accepts only TCP
`FORGE_PORT` and Lima's own management path (keyed by its source address), and it forwards nothing from the
shared interface into a container subnet except a connection DNATed to Forgejo's published port.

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

## License

MIT — see [LICENSE](LICENSE).

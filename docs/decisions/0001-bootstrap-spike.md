# 0001: Bootstrap spike

This record answers the questions that spec section 7 of epic
[vergil-project/.github#1996](https://github.com/vergil-project/.github/issues/1996) leaves to the
builder. It is the design that tasks 2 to 8, D1, D2, V1 to V3 and U1 build on. Each decision below
ends with the exact configuration later tasks copy.

## Sources

The record is written from two comments on
[vergil-project/vergil-services#1](https://github.com/vergil-project/vergil-services/issues/1)
only. No trial was run to write it.

- **The trials**: the human's `Host trials: results` comment, round 2, run in the host session on
  2026-12-08 (comment 7522916943). It is cited below as "the trial", with the section name.
- **The rulings**: the human's `Rulings on the host trials, round 2` comment (comment 7522918650).
  It is cited below as "ruling N", for its numbered items 1 to 9, and "the sizing ruling" for its
  closing line on FOOTPRINT.

Where a decision rests on a ruling, the ruling is its authority. Where the trial reported that a
decision does not meet the spec's rules, and a ruling settles it, the section says so.

Environment of the trials: macOS 26.5.2 on arm64, Lima 2.3.1, two scratch VMs (`spike-svc`, the
services VM, and `spike-agent`, a second VM on the shared network) and one scratch data disk
(`spike-data`). Versions: nerdctl and containerd v2.4.3, Forgejo 17.0.2, Postgres 17.7, Forgejo
runner v13.3.0, Podman 4.9.3, `fj` v0.7.0, e2fsprogs 1.47.0. In the configuration below,
`services-data` stands for the scratch disk's name.

Security-sensitive findings of the trials are held by the human and are not part of this record.

## Summary

| Decision | Outcome | Authority |
|---|---|---|
| `SERVICE_RUNTIME` | Rootful containerd, `containerd: {system: true, user: false}`; Forgejo published on the shared address and on the VM's 127.0.0.1 | Trial; meets the spec |
| `NETWORK_MODE` | Lima `user-v2`, no root helper, `SERVICES_ADDRESS` default `192.168.104.1`, MAC pinned; the Mac reaches the forge only through its loopback forward | Ruling 1, ruling 8, ruling 9 |
| `RESOLUTION` | Agent VMs, services VM and job containers: `192.168.104.1 forge.home.arpa`; the Mac: `127.0.0.1 forge.home.arpa` | Trial; meets the spec |
| `RUNNER_RUNTIME` | Rootless Podman under uid 2000, separate from containerd; v13 `server.connections` registration | Trial; meets the spec |
| `FIREWALL` | One nftables ruleset, `/etc/services.nft`, loaded at boot; one `portForwards` stanza | Trial; meets the spec |
| `FORGE_CAPABILITIES` | Four gaps, each settled by a ruling | Rulings 2 to 5 |
| `FOOTPRINT` | 2 CPUs, 4 GiB, 20 GiB boot disk; data disk 256 GiB sparse | The sizing ruling |
| `DATA_DISK` | Raw Lima disk, ext4 inside the VM, mounted at `/srv/services`; Time Machine exclusion | Trial; meets the spec; ruling 7 for flush durability |
| `SNAPSHOT_COPY` | Plain `cp`; restore by `limactl disk import`; size bound by `du -k` ratio | Ruling 6 |

Note, 2026-12-08: the "MAC pinned" in the `NETWORK_MODE` row above, and the MAC pin in ruling 8, is not applied
under `user-v2`. D1's host session saw the guest's `eth0` at `52:55:55:7a:b5:cb`, Lima's derived MAC, not the
template's pinned `02:76:72:67:73:01`. The address is held by the `user-v2` lease file and by `up`'s
`SERVICES_ADDRESS` check. The template no longer pins a MAC (vergil-project/vergil-services#24).

## SERVICE_RUNTIME

**Trials** (the trial, `SERVICE_RUNTIME`):

- The template stanza `containerd: {system: true, user: false}` brought `containerd` and `buildkit`
  up active. Lima installs `nerdctl` and containerd from its nerdctl-full bundle under `/usr/local`.
  Both were v2.4.3, with security options `apparmor`, `seccomp` and `cgroupns`.
- `nerdctl compose up -d` started Forgejo and Postgres. Forgejo published `192.168.104.1:3300` and
  `127.0.0.1:3300`. Its first database connection was refused while Postgres started, and the
  retry connected.
- The pinned images were pulled and their digests recorded.
- The rootless Forgejo image runs as uid 1000:1000 (`git`). Postgres drops privileges to uid
  999:999.

**Decision.** Rootful (system) containerd runs Forgejo and Postgres. The template needs no
provisioning beyond `containerd: {system: true, user: false}`. The `-rootless` Forgejo image means
the container runs as uid 1000 with no s6 or root inside it; it still runs on rootful containerd,
so no user namespace shifts ownership on the data disk.

**meets the spec: yes.**

**Configuration later tasks copy.**

Pins for `services/forgejo/versions.env`:

```sh
FORGEJO_IMAGE=codeberg.org/forgejo/forgejo:17.0.2-rootless@sha256:39362ab93a94c0c9b8b330d2a877ddbb3f02fa8c0cba1b8d686d437b39f36a04
POSTGRES_IMAGE=docker.io/library/postgres:17.7-bookworm@sha256:86e0b703649d7a792bd9243ee28afc9d8f7c6b2b5638077c9d6882d4d472bbfd
RUNNER_IMAGE=code.forgejo.org/forgejo/runner:13.3.0@sha256:99467ac759767c1e47088d766dc452d70a64cd737b077e9a374cf97927c2f015
```

Template provisioning:

```yaml
containerd:
  system: true
  user: false
```

Forgejo's container environment: `GITEA_APP_INI=/etc/forgejo/app.ini`.

Compose mounts:

| Container | Host path (on the data disk) | Container path |
|---|---|---|
| Forgejo | `/srv/services/forgejo/data` | `/var/lib/gitea` |
| Forgejo | `/srv/services/forgejo/conf` | `/etc/forgejo` |
| Forgejo | `/srv/services/forgejo/secrets` | `/run/forgejo-secrets` (read-only) |
| Postgres | `/srv/services/postgres` | `/var/lib/postgresql/data` |
| Postgres | `/srv/services/forgejo/secrets/db_password` | `/run/secrets/db_password` (read-only) |

Postgres reads its password with `POSTGRES_PASSWORD_FILE=/run/secrets/db_password`.

`app.ini` keys used:

```ini
[server]
HTTP_PORT = 3300
ROOT_URL = http://forge.home.arpa:3300/
DISABLE_SSH = true
START_SSH_SERVER = false
OFFLINE_MODE = true

[security]
INSTALL_LOCK = true
SECRET_KEY_URI = file:/run/forgejo-secrets/secret_key
INTERNAL_TOKEN_URI = file:/run/forgejo-secrets/internal_token

[oauth2]
JWT_SECRET_URI = file:/run/forgejo-secrets/jwt_secret

[service]
DISABLE_REGISTRATION = true
REQUIRE_SIGNIN_VIEW = true

[repository]
FORCE_PRIVATE = true

[actions]
ENABLED = true
```

Forgejo cannot read the database password from a file, so the password is written into `app.ini`
(mode 0600, uid 1000, on the data disk). Instance secrets are generated inside the VM, by
`forgejo generate secret SECRET_KEY|INTERNAL_TOKEN|JWT_SECRET`, by `openssl rand -hex 24` (the
database password) and by `openssl rand -hex 20` (the runner secret), and are never printed.

## NETWORK_MODE

**Trials** (the trial, `NETWORK_MODE`):

- `vzNAT` alone: from the second VM, ping and `nc -zv 192.168.64.2 22` to the services VM failed
  (`No route to host`); from the Mac both answered. Lima's own template says the vzNAT address "is
  accessible from the host, but not from other guests". The macOS vmnet DHCP lease runs 1 hour.
  `vzNAT` alone does not give the VMs a shared network.
- `lima: shared` was not tried: `socket_vmnet` is not installed, and `limactl sudoers` refuses until
  it is.
- `user-v2` (`limactl edit <vm> --set '.networks = [{"lima":"user-v2"}]'`):
  - It replaces Lima's private management NIC: `eth0` moved from 192.168.5.0/24 to
    192.168.104.0/24, and `host.lima.internal` became 192.168.104.2.
  - The VMs reach each other: from the agent VM to the services VM at 192.168.104.1, ping, TCP 22
    and TCP 3300 all answered, and Lima's name `lima-spike-svc.internal` resolved.
  - The Mac cannot reach 192.168.104.x: ping and TCP 22 time out, and the Mac routes that subnet out
    of `en0` to the physical LAN gateway.
  - No root and no helper were needed. Lima runs `limactl usernet` as the user and keeps its state
    in `~/.lima/_networks/user-v2/`.
- Address stability:
  - Stopping both VMs (the usernet daemon exits) and starting them in reverse order kept the
    services VM on .1 and the agent VM on .3.
  - `limactl delete spike-svc` and a recreate from the same template kept the same MAC
    (`52:55:55:07:25:87`) and the same address, 192.168.104.1. A second delete and recreate gave the
    same result.
  - Leases persist in `~/.lima/_networks/user-v2/leases.json`, a user-owned file that maps each
    address to a MAC with no expiry. Lima derives the MAC from the instance.
  - The Mac reboot trial was not run (ruling 9).

**Decision.**

1. The shared network mode is `user-v2`, with no root-installed helper (the trial). No step needs a
   human-run installation on the Mac in D1 or D2 for the network.
2. The Mac reaches the forge only through its loopback port forward (`RESOLUTION`), never at the
   services VM's shared-network address. The `NETWORK_MODE` check is the loopback `curl` that
   `RESOLUTION` runs (ruling 1). This replaces the plan's wording that the Mac reach the services
   VM at that address.
3. `SERVICES_ADDRESS` defaults to `192.168.104.1`, the first address `user-v2` hands out. The
   `user-v2` network's `networks.yaml` labels it `gateway`; the real gateway is .2.
4. The `services` template pins the VM's MAC address, so its shared-network address does not depend
   on Lima's derivation or on which Mac runs it (ruling 8). The address rests on that MAC and on
   `leases.json`. If `leases.json` is lost, the first VM to start gets .1, so the services VM must
   start first after such a loss.
   Note, 2026-12-15: the pinned MAC in this item is not applied under `user-v2`, and the template no longer pins
   a MAC (vergil-services#24). See the note under the Summary table.
5. The Mac reboot trial is deferred to a planned restart, in D1 or V3 (ruling 9).
6. Whether `user-v2` counts as a path to another Mac is left to the follow-on move,
   vergil-project/.github#2060: `user-v2` is local to one Mac, and a second Mac's services would be
   reached through its NAT (the trial, open question 4).

Note, 2026-12-15: plan step 2 of vergil-services#7 (install any root-installed helper the record names) was
replaced by plan PR vergil-project/.github#2090, because the network is `user-v2` and needs no root-installed
helper. The plan's own evolution log lives in the vergil-project/.github epic, which this repository cannot edit,
so this note stands in this record.

**What the trial did not establish.**

- The pinned `macAddress:` in the `networks` entry was not run; the trial established only that the
  entry accepts one. Task 2's template check, and D1's first start, are where it is shown.
- Whether Lima's derived MAC depends on the Mac was not established. Ruling 8 removes the
  dependence by pinning.

**meets the spec: yes, as ruled.** The trial reported `unclear`: the VMs share a network, the
address is stable across a rebuild and a stop of every VM, nothing is bridged and no root is needed;
the one point not met, the Mac reaching the services VM at the address, is ruled by ruling 1.

**Configuration later tasks copy.** Both the services VM and the agent VMs take:

```yaml
networks:
- lima: user-v2
```

The services template adds the pinned MAC to its entry, for the value task 2 picks (a
locally administered unicast address, `macAddress:` in the `networks` entry). `SERVICES_ADDRESS`
default: `192.168.104.1`. The address does not depend on the Mac once the MAC is pinned (ruling 8).

Note, 2026-12-15: the pinned MAC described above is not applied under `user-v2`, and the template no longer pins a
MAC (vergil-services#24). See the note under the Summary table.

## RESOLUTION

**Trials** (the trial, `RESOLUTION`):

- **The Mac's loopback forward.** Forgejo, published with `-p 127.0.0.1:3300:3300` and
  `-p 192.168.104.1:3300:3300` on rootful containerd, answered from the Mac:
  `curl --resolve forge.home.arpa:3300:127.0.0.1 http://forge.home.arpa:3300/` returned 200. The
  Mac's `/etc/hosts` was not written, because that needs `sudo`; `--resolve` stood in for the line
  `127.0.0.1 forge.home.arpa`. The Mac's listener on `127.0.0.1:3300` was `limactl`, the
  `spike-svc` host agent, which needed no root.
- **The Mac's requests stay off the shared network.** `tcpdump -i eth0` on the services VM during
  three Mac requests captured 0 HTTP requests and 0 `forge.home.arpa` bytes. Its only traffic was
  Lima's SSH, 192.168.104.2 to 192.168.104.1:22.
- **The agent VM resolves the name.** With the `/etc/hosts` line `192.168.104.1 forge.home.arpa`,
  `getent hosts` returned 192.168.104.1 and `curl http://forge.home.arpa:3300/` returned 200. An
  unauthenticated `/api/v1/version` returned `Only signed in user is allowed to call APIs.`
- **The services VM resolves it too**, with the same hosts line.
- **Job containers resolve it**, with the runner option `--add-host=forge.home.arpa:192.168.104.1`
  (`RUNNER_RUNTIME`).
- **Lima's automatic forwarding is off.** A test listener on guest port 8088 was not forwarded to
  the Mac (`curl 127.0.0.1:8088` returned 000).
- **No repository forwards 3300.** Of the 35 `vergil.toml` files under the Mac's `projects_dir`,
  only `logical-minds-foundry/mq-resiliency-lab-for-linux` sets `port_forwards`, with ports 3000,
  3001, 9443 and 9444. None uses 3300 as a VM port or a Mac port.

**Decision.**

- The agent VMs, the services VM and job containers use `192.168.104.1 forge.home.arpa`.
- The Mac uses `127.0.0.1 forge.home.arpa`, with the services template's one forward from the Mac's
  `127.0.0.1:<FORGE_PORT>`.
- The forward's `guestIP` is `127.0.0.1`, which requires Forgejo to be published on the VM's
  `127.0.0.1` as well as on the shared address (task 3). `guestIP: 192.168.104.1` was not tried.
- The services template forwards only 3300 and ignores every other port. Lima's own SSH forward
  cannot be removed.
- The agent VMs' templates take the same ignore-all rule (tried on `spike-agent`).
- The `FORGE_PORT` default, 3300, is confirmed free across the fleet's repositories.

**meets the spec: yes.** The Mac's `/etc/hosts` line itself was simulated with `--resolve`; D1 is
where the human writes it.

**Configuration later tasks copy.**

Hosts lines:

```text
# agent VMs, the services VM, the runner's job containers (as --add-host)
192.168.104.1 forge.home.arpa
# the Mac
127.0.0.1 forge.home.arpa
```

The services template's `portForwards`:

```yaml
portForwards:
- guestIP: 127.0.0.1
  guestPort: 3300
  hostIP: 127.0.0.1
  hostPort: 3300
- guestIP: 0.0.0.0
  guestIPMustBeZero: false
  proto: any
  guestPortRange: [1, 65535]
  ignore: true
```

Fleet check: `port_forwards` entries in the `vergil.toml` files under `projects_dir` use ports 3000,
3001, 9443 and 9444 (one repository, `logical-minds-foundry/mq-resiliency-lab-for-linux`); none
uses 3300.

## RUNNER_RUNTIME

**Trials** (the trial, `RUNNER_RUNTIME`):

- **The runtime**: rootless Podman 4.9.3 under its own user, uid 2000, with `slirp4netns` as its
  rootless network. Its socket is `/run/user/2000/podman/podman.sock` (`srw-rw----`, runner). It is
  separate from rootful containerd: a different socket, different storage, and no root.
- **Registration from the fixed secret**:
  - `forgejo forgejo-cli actions register --secret-stdin --name spike-runner --labels ...`, run in
    the Forgejo container, prints the runner UUID. Run twice, it gives the same UUID and exit 0 both
    times.
  - On the runner side, v13.3.0 marks `create-runner-file` and `register` deprecated. It reads a
    `server.connections` entry instead (`url`, `uuid`, `token_url:
    file:$CREDENTIALS_DIRECTORY/token`).
  - The token is the full 40-character secret, confirmed by comparison with `create-runner-file`'s
    output. The runner logged `declared successfully` and launched its poller.
- **Isolation, from a trial job** (`runs-on: debian`, image `debian:bookworm`):
  - No runtime socket: `/var/run/docker.sock`, `/run/docker.sock`, `/run/podman/podman.sock`,
    `/run/containerd/containerd.sock` and `/run/user/2000/podman/podman.sock` are all absent.
  - Not privileged: `CapEff` and `CapBnd` are `00000000800405fb`, Podman's default set. The job is
    uid 0 in its user namespace, mapped to the runner's subuids. `/dev` holds only the default nodes.
  - No host or service mounts: the only non-pseudo mounts are the runner's own job volumes,
    `/run/act` and `/workspace/home/playground`, on the VM's boot disk in the runner's Podman
    storage.
  - Reach: `forge.home.arpa` resolves to 192.168.104.1 and `http://forge.home.arpa:3300/` answers
    200 (192.168.104.1:3300 is open through the DNAT exception). Refused or timing out:
    192.168.104.1:22, 192.168.104.3:22 (the second VM), 192.168.104.2:22, 10.4.1.2:5432,
    10.4.1.3:3300, 10.4.2.2:3300, 10.0.2.2:22 and 127.0.0.1:3300. `nmap -p- 192.168.104.2`
    (`host.lima.internal`, the Mac's loopback) found only `53/tcp` open.
  - Unauthenticated reads from a job: see `FORGE_CAPABILITIES`.

**Decision.** The jobs' runtime is rootless Podman under a dedicated `runner` user (uid 2000),
separate from the rootful containerd that runs Forgejo and Postgres. The runner registers from the
fixed `runner_secret` with `forgejo forgejo-cli actions register --secret-stdin` on the forge side
and the v13 `server.connections` entry with `token_url` on the runner side, as the trial recommends
(open question 12). Every spec 5.1 isolation rule was shown from a job. The nftables rules for the
job runtime are the `output` and `job_out` chains in `FIREWALL`.

**meets the spec: yes.**

**Configuration later tasks copy.**

Setup commands, run as root in the VM:

```sh
apt-get install -y podman slirp4netns uidmap
useradd --system --create-home --home-dir /var/lib/runner --shell /usr/sbin/nologin --uid 2000 --user-group runner
usermod --add-subuids 200000-265535 --add-subgids 200000-265535 runner
loginctl enable-linger runner
systemctl --user -M runner@ enable --now podman.socket
# runner binary from the pinned RUNNER_IMAGE: nerdctl create/cp /bin/forgejo-runner -> /usr/local/bin/forgejo-runner
nerdctl exec -i <forgejo> forgejo forgejo-cli actions register --secret-stdin --name <name> --labels "debian:docker://docker.io/library/debian:bookworm" < /srv/services/forgejo/secrets/runner_secret
```

`/etc/forgejo-runner/config.yaml` (owner `root:runner`, mode 0640):

```yaml
runner: {file: /var/lib/runner/.runner, capacity: 1, fetch_interval: 5s, labels: ["debian:docker://docker.io/library/debian:bookworm"]}
container: {network: "", privileged: false, options: "--add-host=forge.home.arpa:192.168.104.1", valid_volumes: [], docker_host: "-"}
server:
  connections:
    services:
      url: http://forge.home.arpa:3300/
      uuid: <printed by register>
      token_url: file:$CREDENTIALS_DIRECTORY/token
```

`forgejo-runner.service`:

```ini
[Unit]
After=network-online.target user@2000.service
Requires=user@2000.service
RequiresMountsFor=/srv/services

[Service]
User=runner
Group=runner
Environment=DOCKER_HOST=unix:///run/user/2000/podman/podman.sock
Environment=XDG_RUNTIME_DIR=/run/user/2000
LoadCredential=token:/srv/services/forgejo/secrets/runner_secret
ExecStart=/usr/local/bin/forgejo-runner daemon --config /etc/forgejo-runner/config.yaml
NoNewPrivileges=yes
Restart=on-failure
```

## FIREWALL

**Trials** (the trial, `FIREWALL`):

- The ruleset below was loaded with `nft -f`, alongside iptables-nft's `ip nat` and `ip filter`
  tables (which CNI uses). At boot it is loaded through `nftables.service` with `/etc/nftables.conf`
  set to `include "/etc/services.nft"`; Ubuntu's default file starts with `flush ruleset`, which
  this replaces. `nftables.service` runs before `network-pre.target`. The ruleset was not loaded
  after the forced stop of `DATA_DISK`, because the boot load was not installed yet; it was enabled
  afterwards.
  Note, 2026-12-15: the boot load is not by `nftables.service`. The template's own `services-firewall.service`
  loads the ruleset (`nft -f /etc/services.nft`, replacing only `table inet services_fw`), ordered before
  `network-pre.target` and `containerd`; Ubuntu's `nftables.service` is masked (#33). See
  [How the ruleset is loaded at boot](../operating.md#how-the-ruleset-is-loaded-at-boot).
- **Lima's management path**: SSH arrives on `eth0` from 192.168.104.2, the `user-v2` gateway, as
  `ss` shows. SSH over vsock reported "not running, using usernet forwarder". `limactl shell` kept
  working with the ruleset loaded.
- **From the second VM** (`spike-agent`):
  - `nmap -p- 192.168.104.1` found only `3300/tcp` open; the other 65,534 TCP ports are filtered,
    and 22 times out.
  - Routed connections to containers' own addresses, with `ip route replace 10.4.0.0/16 via
    192.168.104.1` on the agent, all time out: Forgejo at 10.4.1.3:3300 and 10.4.2.2:3300, Postgres
    at 10.4.1.2:5432. Nine packets were counted on the drop rule.
  - `forge.home.arpa:3300` answered 200, through the DNAT exception.
- **The Mac's loopback seen from the second VM.** A scan of `host.lima.internal` found, of the
  services VM's ports, the Forgejo forward (3300, the `spike-svc` host agent) and Lima's SSH
  forward, which the shared `user-v2` daemon holds. That SSH forward refuses a fresh key
  (`Permission denied (publickey)`), as do password and keyboard-interactive, and so does direct SSH
  to 192.168.104.1. `sshd -T` reports `passwordauthentication no`,
  `kbdinteractiveauthentication no`, `pubkeyauthentication yes` and
  `permitrootlogin without-password`.
- **From a trial job** (`RUNNER_RUNTIME`): `nmap -p- 192.168.104.2` found only `53/tcp` (DNS) open.
  The second VM's 192.168.104.3:22 is refused. The job cannot reach any other services-VM port or
  address.
- **Container subnets** come from nerdctl's pool, 10.4.0.0/16: `bridge` 10.4.0.0/24, compose
  networks 10.4.1.0/24 and 10.4.2.0/24.

**Decision.** The ruleset below is the boundary. The job runtime's traffic leaves the VM as the
`runner` user's own sockets (rootless Podman with slirp4netns), so the ruleset matches it by owner
(`meta skuid`) in `output`, not by interface in `forward`. The DNS accept to `127.0.0.53` was added
after the first job run failed: Podman's image pull could not resolve while `127.0.0.0/8` was
dropped for that uid.

**meets the spec: yes**, from the second VM and from a job.

**Not tested.** Service containers' own outbound connections under this ruleset: replies to them
come in on `eth0` into the container subnet and would be dropped. Forgejo runs with
`OFFLINE_MODE=true`. Task 2's template check and V1 are where this surfaces; a service that needs
outbound access is a new decision, not a loosened rule.

Note, 2026-12-15: the ruleset is not loaded at boot by `nftables.service`. The template's own
`services-firewall.service` loads it (`nft -f /etc/services.nft`, replacing only `table inet services_fw`), ordered
before `network-pre.target` and `containerd`. Ubuntu's `nftables.service` is masked (#33). See
[How the ruleset is loaded at boot](../operating.md#how-the-ruleset-is-loaded-at-boot).

**Configuration later tasks copy.** `/etc/services.nft`, loaded at boot by `nftables.service`
(with `/etc/nftables.conf` containing `include "/etc/services.nft"`):

```nft
define SHARED_IF = "eth0"          # user-v2, the shared VM network
define SHARED_ADDR = 192.168.104.1 # SERVICES_ADDRESS
define LIMA_GW = 192.168.104.2     # Lima's management path (SSH) source; also host.lima.internal
define FORGE_PORT = 3300
define JOB_UID = 2000              # user "runner": rootless podman jobs and the runner daemon

table inet services_fw
delete table inet services_fw

table inet services_fw {
  set svc_nets { type ipv4_addr; flags interval; elements = { 10.4.0.0/16 } }   # nerdctl subnets
  set private_nets { type ipv4_addr; flags interval;
    elements = { 0.0.0.0/8, 10.0.0.0/8, 100.64.0.0/10, 127.0.0.0/8, 169.254.0.0/16,
                 172.16.0.0/12, 192.168.0.0/16, 224.0.0.0/3 } }

  chain input {
    type filter hook input priority filter - 10; policy accept;
    iifname $SHARED_IF jump shared_in
  }
  chain shared_in {
    ct state established,related accept
    ip saddr $LIMA_GW tcp dport 22 accept           # Lima's management (limactl shell), keyed by source
    udp sport 67 udp dport 68 accept                # DHCP on the shared network
    icmpv6 type { nd-neighbor-solicit, nd-neighbor-advert, nd-router-advert } accept
    tcp dport $FORGE_PORT accept
    counter drop
  }

  chain forward {
    type filter hook forward priority filter - 10; policy accept;
    # The single exception: a connection DNATed to Forgejo's published port.
    ip daddr @svc_nets ct status dnat ct original ip daddr $SHARED_ADDR ct original proto-dst $FORGE_PORT meta l4proto tcp accept
    iifname $SHARED_IF ip daddr @svc_nets counter drop
    iifname $SHARED_IF meta nfproto ipv6 counter drop
  }

  chain output {
    type filter hook output priority filter - 10; policy accept;
    meta skuid $JOB_UID jump job_out
  }
  chain job_out {
    ct state established,related accept
    # The same single exception, for the job runtime.
    ip daddr @svc_nets ct status dnat ct original ip daddr $SHARED_ADDR ct original proto-dst $FORGE_PORT meta l4proto tcp accept
    ip daddr 127.0.0.53 meta l4proto { tcp, udp } th dport 53 accept  # systemd-resolved stub (image pulls)
    ip daddr $LIMA_GW meta l4proto { tcp, udp } th dport 53 accept   # DNS through Lima's resolver
    fib daddr type local counter drop                                # every port of the VM itself
    ip daddr @private_nets counter drop                              # services, shared network, host.lima.internal, LAN
    meta nfproto ipv6 counter drop
    accept                                                           # the internet (images, actions)
  }
}
```

The `portForwards` stanza that turns off Lima's automatic forwarding while keeping the one Forgejo
rule is in `RESOLUTION`.

## FORGE_CAPABILITIES

Forgejo 17.0.2, on a scratch instance (the trial, `FORGE_CAPABILITIES`).

### Default account names

Every default name passed the reserved-name check. `forgejo admin user create` succeeded for
`forge-admin` (`--admin`), `pmoore`, `agent-user`, `agent-reviewer` (the `agent-<role>` pattern) and
`owner-test` (a second owner, used for the bypass tests). The API created the private organization
`home` and the teams `release` and `agents`.

### Setup calls

All succeeded with one `forge-admin` token, from
`forgejo admin user generate-access-token -u forge-admin --scopes all --raw`:

| Call | Result |
|---|---|
| `POST /admin/users/pmoore/orgs {"username":"home","visibility":"private"}` | 201 |
| `POST /orgs/home/teams` for `release` and `agents` (`permission: write`, `includes_all_repositories: true`) | 201 each |
| `PUT /teams/{id}/members/{user}` | 204 |
| `PATCH /admin/users/agent-user {"max_repo_creation":0,"allow_create_organization":false,...}` | 200 |
| `POST /orgs/home/repos` | 201 |
| `POST /repos/home/playground/branch_protections` | 201 |
| `POST /repos/home/playground/tag_protections` | 201 |
| `PATCH /repos/home/playground/branch_protections/main` | 200 |
| Reads: `/admin/users`, the user's token list | 200 |

### The agent's limits

With `agent-user`'s own token:

| Attempt | Result |
|---|---|
| `POST /user/repos` | 500; the log says `user has reached maximum limit of repositories [limit: 0]` |
| `POST /orgs/home/repos` | 403, `not allowed to create repository in organization` |
| `POST /orgs` | 403 |

v17 reports the refused repository creation as a 500, not a 403. A setup or validation check treats
that 500, with the limit message in the log, as the limit working.

### Tokens

- **Listing** another user's tokens: `GET /users/agent-user/tokens` with `forge-admin`'s token
  returns 200, with no `Sudo` header and no password.
- **Deleting** another user's token: `DELETE /users/agent-user/tokens/{id}` with `forge-admin`'s
  token returns 401 `auth method not allowed`, also with `Sudo: agent-user`. With `forge-admin`'s
  password (basic auth) plus `Sudo: agent-user` it returns 204 and the token then returns 401. So
  deleting through the API needs a password, and a one-run token cannot delete itself.
- **A path with no password, tested**: a throwaway site admin made per run with
  `forgejo admin user create --admin`, with a token from `generate-access-token`.
  `forgejo admin user delete --username <it>` removes the user and its token (the token then returns
  401, the user 404).
- **Expiry**: v17 has none. `CreateAccessTokenOption` has only `name`, `scopes` and `repositories`,
  and the CLI has no expiry flag.

### Branch protection on `main`

```json
{"rule_name":"main","enable_push":true,"enable_push_whitelist":true,"push_whitelist_teams":["release"],"enable_merge_whitelist":true,"merge_whitelist_teams":["release"],"apply_to_admins":true}
```

For auto-merge, add `"enable_status_check":true,"status_check_contexts":["spike / check (pull_request)"]`.

| Account | Push to `main` | Merge a PR (API) |
|---|---|---|
| `pmoore` (`release`) | allowed | 200, `merged: true` |
| `owner-test` (organization owner) | refused (`Not allowed to push to protected branch main`) | 405 (`User not allowed to merge PR`) |
| `forge-admin` (site admin) | refused | 405, also with `force_merge: true` |
| `agent-user` | refused | 405 |

With `apply_to_admins: false`, `owner-test` was still refused, both push and merge. The site admin
was not retested with that setting, so `apply_to_admins: true` is kept. Neither organization owners
nor site admins bypass the protection.

### Tag protection

`{"name_pattern":"*","whitelist_teams":["release"]}`:

| Account | Push a tag | API create | Move (force push) | Delete (push) | API delete |
|---|---|---|---|---|---|
| `pmoore` | allowed | n/a | n/a | n/a | n/a |
| `owner-test` | refused (`Tag ... is protected`) | 422 | refused | refused | 422 |
| `forge-admin` | refused | 422 | refused | refused | 422 |
| `agent-user` | refused | n/a | refused | refused | n/a |
| job token | refused | 422 | n/a | n/a | n/a |

None of organization owners, site admins and the job token bypasses it.

### Auto-merge through the API

PR #3, from `agent-user`, with the check required:

- `agent-user` POSTing `merge` with `"merge_when_checks_succeed":true` got 405.
- `pmoore`'s immediate merge got 405 (`Not all required status checks successful`).
- `pmoore`'s `{"Do":"merge","merge_when_checks_succeed":true}` got 201. The forge merged the PR
  itself about 20 s later, when `spike / check (pull_request)` turned `success`, with
  `merged_by: pmoore`.

### Sign-in and visibility

With `REQUIRE_SIGNIN_VIEW=true`, `FORCE_PRIVATE=true` and a private organization, unauthenticated
requests from the agent VM (an identity with no forge account), through both `forge.home.arpa:3300`
and `host.lima.internal:3300`, and from a job, got:

- `/api/v1/users/pmoore`, `/api/v1/orgs/home`, `/api/v1/repos/home/playground` and
  `/api/v1/repos/search`: 403;
- `/home`, `/home/playground`, `/pmoore` and `/explore/{repos,users,organizations}`: 303 to the
  login page;
- `git-upload-pack`: 401.

No body contained `playground`, `pmoore` or `"home"`.

### The Actions job token

- v17 has no setting for the job token's permissions, at instance, organization or repository
  level. There is no `permissions:` key in workflows, and the API schema has no such field.
- The v17 documentation (`/docs/v17.0/user/actions/security/`) says the token reads its repository
  and, for `push` runs, can write to it. A `pull_request` run "does not have write permissions". It
  is limited to its own repository and destroyed when the run ends.
- From a job on a push to `main`:

  | Attempt | Result |
  |---|---|
  | push to `main` | refused (the details are held for the human) |
  | push to an unprotected branch | allowed |
  | push a tag | refused (`Tag t-job is protected`) |
  | API tag | 422 |
  | API merge of PR #2 | 405 |
  | API `merge_when_checks_succeed` | 405 |

### The runner's fixed registration

See `RUNNER_RUNTIME`: `forgejo forgejo-cli actions register --secret-stdin` (or `--secret-file`) on
the forge side, and the v13 `server.connections` entry with `token_url` on the runner side.

### `fj`

- The newest release, v0.7.0 (2026-10-16), publishes `forgejo-cli-aarch64-linux.tar.gz`. It
  publishes no checksum: no checksum asset, no digest in the release notes and no signature.
- The host session hashed the tarball itself: SHA-256
  `198987908e194704b4a350119596547bc95cd9b6518024d6d02c26f061cfce83`. That is not a value upstream
  publishes.
- Token setup: `fj auth add-token -H http://forge.home.arpa:3300` reads the token from stdin (rc 0)
  and stores it in `~/.local/share/forgejo-cli/keys.json`, mode 0600.
- `fj -H http://forge.home.arpa:3300 whoami` answered `currently signed into
  agent-user@forge.home.arpa:3300`, and `repo view home/playground` worked over plain HTTP.

### Where v17 expresses a right more finely than GitHub's rulesets

- Push and merge allowlists by team or by user.
- A separate approvals allowlist (`approvals_whitelist_teams`).
- `protected_file_patterns` and `unprotected_file_patterns`.
- `push_whitelist_deploy_keys`.
- `block_on_official_review_requests`, `block_on_outdated_branch` and `require_signed_commits`.
- Tag protection by name pattern and team.
- Access tokens limited to named repositories (the `repositories` field).
- "Authorized integrations": `forgejo admin user create-authorized-integration` takes JWT claim
  rules, `--scope` and per-repository `--repo`, including Actions OIDC tokens
  (`urn:forgejo:authorized-integrations:actions`).

### Decisions

The trial reported `meets the spec: no`, with four gaps. Each is settled by a ruling:

1. **Setup tokens** (gap: no token deletion path without a password). Each setup run creates a
   throwaway site admin with `forgejo admin user create --admin`, mints its token, and deletes the
   account with `forgejo admin user delete` at the end, which also removes the token. No password is
   needed, and no long-lived admin token exists (ruling 2). Setup calls are made with the
   throwaway admin's token, not `forge-admin`'s: every setup call in the table above succeeded with
   a site-admin token, and the throwaway account is a site admin of the same kind.
2. **Token expiry** (gap: v17 has none). Accepted as a v17 constraint, with rotation
   (`rotate-agent-token`) as the control (ruling 5).
3. **The Actions job token** (gap: its permissions cannot be lowered). Accepted as a v17 constraint:
   on `push` runs it can write to its own repository, and on `pull_request` runs it can only read.
   V2 and every upgrade re-run the check that a job cannot push to `main`, merge into it or create a
   tag, and stop if any of them succeeds (ruling 3). Branch and tag protection, merge and
   auto-merge refusals held against it in every case of the trial.
4. **`fj`** (gap: no published checksum). Pin v0.7.0 by the SHA-256 the host session computed,
   `198987908e194704b4a350119596547bc95cd9b6518024d6d02c26f061cfce83`, recorded as trust on first
   use, because upstream publishes no checksum (ruling 4).

**meets the spec: yes, as ruled.** Every other capability meets the spec. The trial's 500 for a
refused repository creation (above) is recorded as a behaviour later tasks handle.

**Configuration later tasks copy.** The setup calls, the protection bodies, the `app.ini` keys
(`SERVICE_RUNTIME`) and the `fj` commands above. The one-run setup token, with the commands the
trial used (the trial did not record their other flags, which task 4 takes from
`forgejo admin user create --help`):

```sh
nerdctl exec <forgejo> forgejo admin user create --admin --username <throwaway> ...
nerdctl exec <forgejo> forgejo admin user generate-access-token -u <throwaway> --scopes all --raw
# ... the setup calls, with that token ...
nerdctl exec <forgejo> forgejo admin user delete --username <throwaway>   # on every exit
```

Note, 2026-12-15: the forge's Mermaid source limit, `[markup] MERMAID_MAX_SOURCE_CHARACTERS`, is set to 100000 in
`app.ini` for the fleet's generated task graphs (epic vergil-project/.github#2053; the default is 5000). The
Mermaid library has its own text-size limit, about 50000 characters, which the setting does not raise. At V1 (host
check 4), a 21705-character source rendered and an 87000-character one failed with
`Maximum text size in diagram exceeded`. So a source over about 50000 characters will not render on this forge,
whatever the setting says.

## FOOTPRINT

**Trials** (the trial, `FOOTPRINT`), on the `spike-svc` VM (4 CPUs, 8 GiB) with Forgejo, Postgres
and the runner running, and one probe job running `apt` and `nmap`:

- Peak used memory was 1,069 MiB: Forgejo 158 MiB, Postgres 61 MiB, the runner daemon about 9 MiB,
  and the job container's own measure 8.6 MB.
- Load average was 1.49 on 4 CPUs while the job ran.
- Boot disk: 4.2 G used of 29 G (`/var/lib/containerd` 925 MB, `/var/lib/runner` 335 MB). It takes
  4.3 GB on the Mac.
- Data disk after the stack's first runs and 6 workflow runs: 73 MB on ext4 (Postgres 73 MB,
  Forgejo 0.9 MB), and 378 MiB allocated on the Mac after crash recovery.

**Decision.** The sizes below are the trial's proposal, which the sizing ruling takes. They are
inferred from the measurements; the smaller VM was not run.

| Setting | Value | Measured at |
|---|---|---|
| `cpus` | 2 | about 1.5 load at peak |
| `memory` | `4GiB` | 1.1 GiB used at peak, so 3.7 times headroom |
| `disk` (boot) | `20GiB` | 4.2 G used, so about 4.7 times headroom for images and job caches |

The data disk stays `SERVICES_DATA_DISK_SIZE=256GiB`, sparse: 73 MB used.

**meets the spec: yes, as ruled.** The trial reported `unclear` because the sizes were inferred, not
run at those sizes. The sizing ruling fixes them. Task 2's first start, and D1, are where the sizes
run for the first time; a failure there is a new decision.

**Configuration later tasks copy.**

```yaml
cpus: 2
memory: 4GiB
disk: 20GiB
```

## DATA_DISK

**Trials** (the trial, `DATA_DISK`):

- **Creation.** `limactl disk create spike-data --size 256GiB --format raw` made a 256 GiB image
  with 0 B allocated, in the disk's directory under `~/.lima/_disks/`, mode 0700. That is the `dir`
  that `limactl disk list --json` reports.
- **Lima does not format it.** With `additionalDisks: [{name: spike-data, format: false, mount:
  false}]`, the VM shows `vdb` at 256 G, and `blkid -p` exits 2 (no signature). After a VM delete
  and recreate, the formatted disk came back untouched: same label, ext4, data present.
- **Device name.** The guest has no serial number and no `/dev/disk/by-id`. A stable name is
  `/dev/disk/by-path/virtio-pci-0000:00:07.0`: the first additional disk, with the boot disk at
  `06.0` and cloud-init's disk at `08.0`.
- **Formatting.** `mkfs.ext4 -q -L spike-data -E assume_storage_prezeroed=1 <dev>` took 0.02 s and
  left 8.2 MB allocated on the Mac. Afterwards `blkid -p` exits 0, the case where `bootstrap`
  refuses.
- **Mounting.** `chattr +i /srv/services` is set on the empty mountpoint. While the disk is
  unmounted, `touch /srv/services/x` gives `Operation not permitted`. At boot the mount was active
  1.7 s after start, and containerd 4.4 s.
- **Owners and modes**, set inside the VM: Postgres's `initdb` left 999:999 on every file under
  `postgres/`; Forgejo created its own directories as 1000:1000; both services started on files
  made this way.
- **The uid and mode probe (GHSA-j5px-9xxr-7j24).** Setup: a root-owned 0600 file and a 0700
  directory on the disk. As uids 65534, 999 and 1000, reading the file gives `Permission denied`
  and writing into the directory gives `Permission denied`. `chown 999:999` takes effect: afterwards
  uid 999 can read the file and uid 1000 still cannot.
- **fsync.** `pg_test_fsync -s 2` on the disk, run inside the Postgres container: `open_datasync`
  15,449 ops/s (65 us/op); `fdatasync` 14,276 ops/s (70 us/op); `fsync` 11,408 ops/s (88 us/op);
  `fsync_writethrough` n/a. Postgres settings: `wal_sync_method=fdatasync`, `fsync=on`,
  `full_page_writes=on`. The guest reports `/sys/block/vdb/queue/write_cache` as `write back`.
- **Forced stop.** A row was committed first (`crash_probe`), then `limactl stop -f spike-svc` and
  `limactl start` ran. Postgres logged `not properly shut down; automatic recovery in progress`,
  `redo done`, `end-of-recovery checkpoint complete`, then `ready to accept connections`, with no
  corruption messages. Both containers came back on their own (`restart: always`). The data matched:
  10 commits on `main` before and after, and `action_task` 11 rows before and after. The committed
  row was present and Forgejo answered 200.
- **VM delete and recreate.** `limactl stop` (clean), `limactl delete spike-svc`, then
  `limactl start --name=spike-svc spike-svc.yaml`: the disk stayed (`limactl disk list` showed it
  unattached); the recreated VM got the same address; every owner and mode was identical; Postgres
  logged `Skipping initialization`; the forge kept its 10 commits, its 3 PRs (#1 and #3 merged, #2
  open), all its accounts, and `main`'s protection.
- **Containment.** The disk directory is not inside, equal to or an ancestor of the `projects_dir`,
  `~/.claude/projects`, `~/.claude/skills` or `~/.config`, so it passes. The snapshot directory
  `~/dev/services-snapshots/` passes the same check.
- **Time Machine exclusion.**
  - `tmutil addexclusion <disk dir>` (no `-p`, no `sudo`) exits 0. `tmutil isexcluded` reports
    `[Excluded]` for the directory and for `datadisk` inside it. It is the sticky form: the
    extended attribute `com.apple.metadata:com_apple_backup_excludeItem` is on the directory.
  - The exclusion was still in place after `disk resize` and the VM delete.
  - Copies are not excluded: a `cp -c` clone, a `cp` copy and a `limactl disk import` target all
    report `[Included]`. A restored disk was then excluded with `tmutil addexclusion`.
- **Time Machine destination encryption, without root.**
  `defaults read /Library/Preferences/com.apple.TimeMachine` shows
  `Destinations -> LastKnownEncryptionState = Encrypted`. That is the last known state, and the
  destination was not connected. `tmutil destinationinfo` does not report encryption.
- **Growth.** With the VM stopped, `limactl disk resize spike-data --size 300GiB` grew the disk, and
  the allocation did not change. On the next start, `resize2fs /dev/disk/by-label/spike-data` grew
  it online, from 251 G to 295 G, using 784 KiB more on the Mac.

**Decision.**

- The disk is a raw Lima disk, created with `limactl disk create`, attached to the services VM only,
  formatted ext4 inside the VM by `bootstrap` only when `blkid -p` finds no signature, and mounted
  at `/srv/services`. A non-owner uid can neither read an owner-only file nor write into an
  owner-only directory on it.
- Owners and modes of every path are those in the table below, all set inside the VM. None of them
  grants the group anything. Inside the VM, gid 1000 is the Lima login user's group and gid 999 is
  `systemd-journal`.
- Time Machine: `tmutil addexclusion <dir>` when the disk is created, and again for every disk a
  restore creates; the check is `tmutil isexcluded <dir>`, expecting `[Excluded]`.
- Time Machine destination encryption: macOS reports it without root, but only as the last known
  state, and the trial's destination was not connected. So `status` and `backup` can warn from
  `LastKnownEncryptionState` when it is not `Encrypted`, and the human's attestation in D1 stays the
  control (the plan's `DATA_DISK` entry gives this rule for the case where macOS cannot report it).
- Flush durability. The measured `fdatasync` of about 70 us suggests that a flush may not reach
  stable storage on the Mac. This is judgment, not verified. Planned stops are safe and the forced
  stop's recovery was clean, but a power loss could lose committed transactions. It is accepted as
  part of the unplanned-restart risk spec 5.6 already accepts (ruling 7).

**meets the spec: yes**, with the flush-durability point settled by ruling 7.

**Configuration later tasks copy.**

- Create: `limactl disk create services-data --size 256GiB --format raw`
- Template:

  ```yaml
  additionalDisks:
  - name: services-data
    format: false
    mount: false
  ```

- Device: `/dev/disk/by-path/virtio-pci-0000:00:07.0`
- Blank test: `blkid -p <dev>`. Exit 2 means blank (format it); exit 0 means it holds a signature
  (refuse); anything else is an error.
- Format: `mkfs.ext4 -q -L services-data -E assume_storage_prezeroed=1 <dev>`. ext4 labels are 16
  characters at most.
- Mount: `chattr +i /srv/services` on the empty mountpoint, and the fstab line:

  ```text
  LABEL=services-data /srv/services ext4 defaults,noatime,nofail,x-systemd.device-timeout=30s 0 2
  ```

  Units that need the disk take `RequiresMountsFor=/srv/services`.
- Owners and modes (uid:gid, mode), set inside the VM:

  | Path | Owner | Mode |
  |---|---|---|
  | `/srv/services` | 0:0 | 0755 |
  | `forgejo/`, `forgejo/data/`, `forgejo/conf/` | 1000:1000 | 0700 |
  | `forgejo/conf/app.ini` | 1000:1000 | 0600 |
  | `forgejo/secrets/` | 0:0 | 0711 |
  | `secret_key`, `internal_token`, `jwt_secret` | 1000:1000 | 0400 |
  | `db_password` | 999:999 | 0400 |
  | `runner_secret` | 0:0 | 0400 (read by systemd `LoadCredential=`) |
  | `postgres/` | 999:999 | 0700 |

- Time Machine exclusion: `tmutil addexclusion <dir>`; check with `tmutil isexcluded <dir>`.
- Time Machine encryption: `defaults read /Library/Preferences/com.apple.TimeMachine`, key
  `LastKnownEncryptionState` (no root; last known state only).
- Growth: `limactl disk resize services-data --size <N>GiB` with the VM stopped, then
  `resize2fs /dev/disk/by-label/services-data` (online) on the next start.

## SNAPSHOT_COPY

**Trials** (the trial, `SNAPSHOT_COPY`). The source was `spike-data` with the stopped stack's data
after 6 workflow runs: 274,877,906,944 bytes apparent and 387,072 KiB (378 MiB) allocated (`du -k`).
Results on the same APFS volume (`disk3s5`):

| Method | Time | Allocated | SHA-256 matches source | Independent of the live image |
|---|---|---|---|---|
| source hash (`openssl dgst -sha256`) | 118.4 s | n/a | n/a | n/a |
| `cp -c` (APFS clone) | 0.00 s | 387,072 KiB by `du`; blocks shared | yes | no |
| `cp` (plain) | 160.0 s | 387,072 KiB (volume grew 389 MiB) | yes | yes |
| `gzip -1` stream | 214.6 s | 1.17 GiB | not tested (restoring would allocate all 256 GiB) | yes |
| restore: `limactl disk import <new-disk> <snapshot>` | 0.01 s (a clone of the snapshot) | 387,072 KiB | yes | shares blocks with the snapshot |

Hashing the copy afterwards took about 116 s per hash. Hashing reads the full logical size, holes
included, at about 2.3 GB/s, so its time grows with the disk's size, not with the data on it.

**Decision.** The method is a plain `cp`, an independent sparse copy, into
`<snapshot dir>/<stamp>/datadisk` (ruling 6). It keeps the image sparse and makes a copy that does
not share blocks with the live image, so the snapshot is a backup in its own right, not one that
depends on Time Machine having copied it. Restore uses `limactl disk import <new-disk-name>
<snapshot>/datadisk`, followed by `tmutil addexclusion` on the new disk's directory (ruling 6).

- At 256 GiB, a plain `cp` keeps the VM stopped for about 280 s: the source hash at about 118 s plus
  the copy at about 160 s. The copy's hash can run after the VM restarts.
- The `cp -c` clone was not chosen: it would keep the VM stopped only for the source hash, about
  118 s, but its snapshot shares every block with the live image, so it is not an independent backup
  until Time Machine has copied it.
- **Size bound** every backup checks, read without root: compare the snapshot's `du -k` with the
  source's `du -k`. A good copy shows a ratio of 1.00. The bound, which the trial proposes and
  ruling 6's acceptance of the trial's recommendations carries, is a ratio of at most 1.10 plus 64
  MiB of slack; beyond it the backup is discarded. `du` cannot see clone sharing, so the bound
  applies to plain-`cp` snapshots, the method chosen here.

**meets the spec: yes**, by measurement.

**Configuration later tasks copy.**

```sh
# the VM is stopped
src_hash=$(openssl dgst -sha256 <disk dir>/datadisk)     # about 118 s at 256 GiB
cp <disk dir>/datadisk <snapshot dir>/<stamp>/datadisk   # about 160 s, stays sparse
# after the VM restarts
openssl dgst -sha256 <snapshot dir>/<stamp>/datadisk     # must match the source hash
du -k <disk dir>/datadisk <snapshot dir>/<stamp>/datadisk
# restore
limactl disk import <new-disk-name> <snapshot dir>/<stamp>/datadisk
tmutil addexclusion <new disk's directory>
```

Size bound: discard the snapshot when its `du -k` exceeds 1.10 times the source's plus 64 MiB.

**Note, 2026-12-14 (#69): this method was superseded in part.** The plain `cp` and `shasum -a 256` both read
every hole of the 256 GiB sparse image as zeros, so the VM stayed stopped for the source hash and the copy, and
the timings above did not carry to the live Mac. The live Mac's backup of 2026-12-14 took 35 m 43 s, with the
forge down for about 19 minutes, against the 280 s estimated above. The copy and both hashes now come from
`lib/sparse_image.py`, which reads and writes only the allocated extents and hashes them canonically
(layout-independent, the same strength as a full-image SHA-256). Inside the VM's stop are only the copy, with the
source's hash, and the manifest; the copy's hash, verify and prune run after the restart. The size bound, the sparse copy and the restore by
`limactl disk import` stand as recorded above. The downtime after #69 is not yet measured.

Note, 2026-12-15: the live backup after #69 took 18 s in total, with 16 s of downtime. That is one measurement, not a
guarantee; each run's `downtime` line in `backup.log` gives its own figure. The sentence above is the position at
#69 and is kept as written.

## Not established, and where each is settled

| Item | Settled in |
|---|---|
| The Mac reboot trial (the address after a restart) | A planned restart, in D1 or V3 (ruling 9) |
| The pinned `macAddress:` with `user-v2` | Task 2's template check, and D1's first start. Note, 2026-12-15: not applied under `user-v2`; the template no longer pins a MAC (vergil-services#24), see the note under the Summary table |
| Whether `user-v2` counts as a path to another Mac | The follow-on move, vergil-project/.github#2060 |
| The services VM at 2 CPUs, 4 GiB and 20 GiB | Task 2's first start, and D1 |
| Service containers' outbound connections under the ruleset | Task 2's check and V1 |
| The Forgejo forward with `guestIP: 192.168.104.1` | Not needed: `127.0.0.1` works |
| The Mac's own `/etc/hosts` line (needs `sudo`) | D1, a human-run step |

# 0004: The migration's outbound window

This record states the rules `bin/services egress open` inserts, and how they fit the decision that the
forge has no egress. It is made against
[vergil-project/vergil-services#67](https://github.com/vergil-project/vergil-services/issues/67), for epic
[vergil-project/.github#2172](https://github.com/vergil-project/.github/issues/2172), plan task 2 (spec
section 7.4, "The migration's outbound access").

## Context

The forge has no route out, by decision (`docs/decisions/0001-bootstrap-spike.md`, `FIREWALL`): in
`table inet services_fw`, chain `forward` drops every new connection from a container network to the
shared interface (`ip saddr @svc_nets oifname $SHARED_IF ct state new,invalid counter drop`), and the chain
before it drops what leaves forge-internal. A migration from GitHub needs the git hosts and the API, and
GitHub sits behind CDN ranges that an address rule cannot list, so the window is broad in destination and
narrow in source and time: opened for the migration only, closed once the last repository has migrated, and
gone with any restart of the VM. The principle the owner stated: no outbound access without a requirement,
temporary for a temporary need.

## The rules

A drop in any base chain on a hook is final, so an accept in a table or chain of its own would never match.
`egress open` therefore **inserts its rules at the top of `services_fw forward`, ahead of the drops**, with
`nft insert rule` and no position. Each rule matches **only the Forgejo container's current address on
`forgejo_forge-front`**, read live at `open` with `nerdctl inspect`, since container addresses are not
fixed. An address that is not inside `FORGE_FRONT_NET` is refused, so Postgres, which shares only
forge-internal, and every other container stay closed. No rule names a subnet, the `svc_nets` set or a
forge-internal address.

| Rule | Matches | Why |
|---|---|---|
| https | `ip saddr <container>`, out of the shared interface, `tcp dport 443`, new connections; logged | the git and API hosts |
| dns | `ip saddr <container>`, `ip daddr <upstream resolver>`, out of the shared interface, UDP and TCP port 53, new connections; logged | the container resolves names itself |
| reply | `ip daddr <container>`, `ct state established,related` | the chain's `iifname $SHARED_IF ip daddr @svc_nets` drop has no `ct state` qualifier, so replies need a rule of their own; this admits only replies to connections the container opened |

Every rule carries the comment `vrg-migration-egress`, which `close` and `status` use to find them.

**Three rules, not two.** The plan describes a pair, an outbound rule and a reply rule, with DNS part of the
outbound one. A plain nft rule cannot say "port 443 to anywhere, or port 53 to this one resolver", and a
concatenated set that could is not something this record can verify. So the outbound side is two rules, one
per destination shape, and the pair of the plan is a group of three. The step T1 3 check reads them back.

**The resolver** is the first IPv4 nameserver in `/run/systemd/resolve/resolv.conf` that is not local to the
VM. A resolver on the VM would never be reached by a `forward` rule: that traffic takes the `input` hook,
where the services drop it. `open` refuses when the VM has no such resolver.

**The interface** is read from the packet filter's own `define SHARED_IF` in `/etc/services.nft`, so the rule
leaves by the interface the drops name.

**The route.** The rules match the container's address on `forgejo_forge-front`, so they assume its traffic leaves from
that address. That holds only if the container's one default route goes via the front network. nerdctl compose ignores
`internal: true`, so `forgejo_forge-internal` has a gateway too, and the container, which is on both networks, gets a
default route through each. Which one it lists first is not deterministic: it is not the same from one start of the stack
to the next. On 2026-12-18, at step 3 of T1 ([vergil-project/vergil-services#95](https://github.com/vergil-project/vergil-services/issues/95)),
the window opened but the container's traffic, sent from its internal address, never reached it: the packet filter's drop
for `forge-internal` caught it first.

This change makes the assumption true and checks it. Every start of the stack, and every restart of Forgejo, removes the
default routes that do not go via the front gateway (`forgejo_pin_routes`, in `lib/forgejo.sh`), so the front route is the
only one; the gateway and devices are read live. `open` then requires that one route, via the front gateway, to leave from
the address the rules match, and refuses before it inserts any rule when it does not. Postgres keeps its route through
`forge-internal`, and the packet filter's drop for that network still applies to its traffic.

**Nothing is written to `lima/services.yaml`**, so a restart of the VM drops the rules. `open` records the
three handles in the window's log on the Mac, `~/.config/vergil-services/egress-<UTC stamp>.log`. `close`
deletes each rule by its handle after checking the chain still holds an inserted rule under that handle
(a handle that is gone, after a restart, is reported and not deleted blind), then checks that none of the
window's rules remain. `up` refuses while any log holds an `open` line with no `close` line, naming
`egress close`, so a window is ended on purpose and a restart never hides one.

## Destinations

Both outbound rules log each new connection (`log prefix "vrg-egress "`). `close` reads the VM's kernel log
for the window's lines and appends each distinct destination, address and protocol and port, to the
window's log. The kernel log carries addresses, not names: an SNI or a Host header is not readable there,
so none is logged. With the VM stopped, `close` does not read the log at all, since a stopped VM cannot be
asked; it says the log was not read and exits 0. The trial migration (T1) is where the list of destinations the migration actually
reaches is read, and the cutover's window may be narrowed to them where that is simple to express.

## How this fits "offline by decision" and `OFFLINE_MODE`

The decision stands: nothing in the stack is allowed out, and a service that needs outbound access is a new
decision. This record is that decision, for the migration alone, and its limits are the point: one source
address, ports 443 and 53, a window that is closed by the owner and dropped by a restart. `OFFLINE_MODE =
true` stays in `app.ini`. As far as this record knows it only turns off Forgejo's CDN and avatar fetching in
its own pages and has no effect on a migration's fetches; the trial confirms that, and nothing in the
commands relies on it. What limits the migrator itself is `[migrations] ALLOWED_DOMAINS` (GitHub's hosts)
and `ALLOW_LOCALNETWORKS = false`, which `services/forgejo/app.ini.tmpl` sets.

## Unverified here

The rule texts are checked against a stub in `tests/check-migrate.sh`, not against nft in the VM. The
`nft --echo --handle` output shape (the echoed rule line with its `# handle N`, then a trailing
`# new generation` line) was confirmed on nft 1.0.9 in the VM (issue #114), and the handle is read from the
echoed insert line. The plan's step T1 3 runs the rules on the live forge, and reads back that Postgres
still cannot reach out while the window is open.

#!/usr/bin/env bash
# tests/check-template.sh - the services VM's rendered Lima template and its packet
# filter (plan task 2; Review focus 8). The ruleset's load at boot is shown on the Mac
# at D1; this check pins what the template says.
# shellcheck disable=SC2016,SC2088 # patterns match literal $NAMES; a literal ~ is what identities.toml holds
set -uo pipefail
# shellcheck source=/dev/null
source "$(dirname "$0")/lib/macos-stubs.sh"

t_init
t_stub_uv
t_write_identities "~/dev/projects"
mkdir -p "${HOME}/dev/projects"

LIBS="source '${T_ROOT}/lib/config.sh'; source '${T_ROOT}/lib/disk.sh'; source '${T_ROOT}/lib/hosts.sh'; source '${T_ROOT}/lib/vm.sh'; config_load || exit 9"
R="${T_TMP}/rendered.yaml"

render() {
  t_run "${LIBS}; active_disk_set services-data; vm_render_template > '${R}'"
  if [ "${T_RC}" -ne 0 ]; then t_fail "the template renders" "${T_OUT}"; t_summary; exit 1; fi
}
q() { yq -r "$1" "${R}"; }
qj() { yq -o=json -I=0 "$1" "${R}"; }

render
t_pass "the template renders"
t_expect_eq "$(grep -c '@@' "${R}")" "0" "no placeholder is left in the rendered template"
t_expect_test "the template is lima/services.yaml" -f "${T_ROOT}/lima/services.yaml"
# the live render is the golden: the SSH source placeholder alters nothing live
if cmp -s "${R}" "${T_ROOT}/tests/data/live-template.golden.yaml"; then t_pass "the live services VM's rendered template matches the golden of the live template"; else t_fail "the live services VM's rendered template matches the golden of the live template" "$(diff "${T_ROOT}/tests/data/live-template.golden.yaml" "${R}" | head -n 20)"; fi
t_expect_eq "$(grep -c '^      define LIMA_GW = 192.168.104.2 ' "${R}")" "1" "the live render names user-v2's gateway as LIMA_GW"

# the throwaway render: the same define, and only the SSH source differs
TR="${T_TMP}/throwaway.yaml"
t_run "${LIBS}; active_disk_set services-data; vm_render_restore_test_template vrg-restore-test-x > '${TR}'"
t_expect_rc 0 "the throwaway template renders"
t_expect_eq "$(grep -c '@@' "${TR}")" "0" "no placeholder is left in the throwaway template"
t_expect_eq "$(grep -cF 'define LIMA_GW = 192.168.104.2 ' "${TR}")" "1" "the throwaway render keeps LIMA_GW as user-v2's gateway"
t_expect_eq "$(sed -n '/chain shared_in {/,/^ *}$/p' "${TR}" | grep -cF 'ip saddr 192.168.5.0/24 tcp dport 22 accept')" "1" "the throwaway shared_in accepts SSH from the user-mode subnet, once"
t_expect_eq "$(grep -cF 'ip saddr $LIMA_GW tcp dport 22' "${TR}")" "0" "the throwaway firewall takes no SSH from LIMA_GW"
t_expect_eq "$(grep -cF 'ip daddr $LIMA_GW meta l4proto { tcp, udp } th dport 53 accept' "${TR}")" "0" "the throwaway job_out has no DNS accept on LIMA_GW"

# FOOTPRINT
t_expect_eq "$(q .cpus)" "2" "cpus is the FOOTPRINT value"
t_expect_eq "$(q .memory)" "4GiB" "memory is the FOOTPRINT value"
t_expect_eq "$(q .disk)" "20GiB" "disk is the FOOTPRINT value"
t_expect_eq "$(q .arch)" "aarch64" "the architecture is arm64"
t_expect_eq "$(q '.images[0].location' | grep -c '24.04')" "1" "the image is Ubuntu 24.04"

# mounts, the data disk
t_expect_eq "$(q 'has("mounts")')" "true" "the template states its mounts"
t_expect_eq "$(q '.mounts | length')" "0" "its mounts: list is empty"
t_expect_eq "$(q '.additionalDisks | length')" "1" "it has one additionalDisks entry"
t_expect_eq "$(q '.additionalDisks[0].name')" "services-data" "the entry names the active disk"
t_expect_eq "$(q '.additionalDisks[0].format')" "false" "Lima's formatting is off"
t_expect_eq "$(q '.containerd.system')" "true" "containerd is the system one"
t_expect_eq "$(q '.containerd.user')" "false" "no user containerd"

# network
t_expect_eq "$(q '.networks | length')" "1" "it has one networks: entry"
t_expect_eq "$(q '.networks[0].lima')" "user-v2" "the entry is lima: user-v2"
t_expect_eq "$(q '.networks[0] | has("macAddress")')" "false" "the entry pins no MAC address; Lima derives the interface's MAC"
t_expect_eq "$(grep -ci 'mode: *bridged\|bridged:' "${R}")" "0" "no networks: entry is bridged"
t_expect_eq "$(q '[.networks[] | select(has("mode"))] | length')" "0" "no networks: entry sets a mode"

# portForwards: exactly the Forgejo rule, then the ignore-all rule; nothing on port 80
t_expect_eq "$(q '.portForwards | length')" "2" "portForwards holds exactly two rules"
t_expect_eq "$(qj '.portForwards[0]')" '{"guestIP":"127.0.0.1","guestPort":3300,"hostIP":"127.0.0.1","hostPort":3300}' "the first rule is the Forgejo rule, loopback to loopback on FORGE_PORT"
t_expect_eq "$(qj '.portForwards[1]')" '{"guestIP":"0.0.0.0","guestIPMustBeZero":false,"proto":"any","guestPortRange":[1,65535],"ignore":true}' "the second rule turns off every other automatic forward"
t_expect_eq "$(grep -cE '(guestPort|hostPort): *80$' "${R}")" "0" "no rule names port 80"

# scripts: shebangs, provisioning
t_expect_eq "$(grep -E '^ *#!' "${R}" | grep -vc '^ *#!/usr/bin/env bash$')" "0" "every embedded script starts #!/usr/bin/env bash"
yq -r '.provision[].script' "${R}" >"${T_TMP}/provision.txt"
P="${T_TMP}/provision.txt"
t_expect_eq "$(grep -cF '192.168.104.1 forge.home.arpa' "${P}")" "1" "the VM's /etc/hosts gets the services-hosts line"
t_expect_eq "$(grep -cF '/dev/disk/by-path/virtio-pci-0000:00:07.0 /srv/services ext4 defaults,noatime,nofail,x-systemd.device-timeout=30s 0 2' "${P}")" "1" "the data disk is mounted at /srv/services by its by-path device, with nofail"
t_expect_eq "$(grep -c 'chattr +i /srv/services' "${P}")" "1" "the empty mountpoint is made immutable"
t_expect_eq "$(grep -cF 'include "/etc/services.nft"' "${P}")" "1" "/etc/nftables.conf includes /etc/services.nft"

# boot: the ruleset is loaded by its own unit, which replaces only its own table, and nothing
# flushes the whole ruleset, or restarts or stops nftables.service, once containerd is up
t_expect_eq "$(grep -c 'flush ruleset' "${P}")" "0" "no flush ruleset line anywhere in the provisioning"
t_expect_eq "$(grep -cE 'systemctl +(restart|stop|reload|start|try-restart|reload-or-restart|enable|disable) .*nftables' "${P}")" "0" "nothing restarts, stops, starts or enables nftables.service"
t_expect_eq "$(grep -c '^systemctl mask nftables.service$' "${P}")" "1" "Ubuntu's nftables.service, whose stop flushes the ruleset, is masked"
t_expect_eq "$(grep -cE 'nft +(flush|delete) +ruleset|nft -f /etc/nftables.conf' "${P}")" "0" "nothing loads Ubuntu's file or flushes the ruleset by command"
t_expect_eq "$(grep -c '^systemctl enable services-firewall.service$' "${P}")" "1" "the ruleset's own unit is enabled"
t_expect_eq "$(grep -c '^systemctl start services-firewall.service$' "${P}")" "1" "the first boot loads the ruleset through its own unit, which later boots load themselves before containerd"
t_expect_eq "$(grep -cE 'systemctl +(restart|stop|try-restart|reload-or-restart) .*services-firewall' "${P}")" "0" "the provision never restarts the unit, so its load stays before containerd's start"
awk '/^cat > \/etc\/systemd\/system\/services-firewall.service <<.UNIT.$/{on=1; next} /^UNIT$/{on=0} on' "${P}" >"${T_TMP}/firewall.unit"
U="${T_TMP}/firewall.unit"
t_expect_eq "$(grep -c '^ExecStart=/usr/sbin/nft -f /etc/services.nft$' "${U}")" "1" "the unit loads /etc/services.nft with nft -f"
t_expect_eq "$(grep -c '^ExecReload=/usr/sbin/nft -f /etc/services.nft$' "${U}")" "1" "the unit's reload is the same load"
t_expect_eq "$(grep -c '^ExecStop' "${U}")" "0" "the unit has no stop action, so stopping it flushes nothing"
t_expect_eq "$(grep -c '^Type=oneshot$' "${U}")" "1" "the unit is a oneshot"
t_expect_eq "$(grep -c '^RemainAfterExit=yes$' "${U}")" "1" "the unit stays active after loading"
t_expect_eq "$(grep -c '^Before=.*containerd.service' "${U}")" "1" "the unit is ordered before containerd"
t_expect_eq "$(grep -c '^WantedBy=sysinit.target$' "${U}")" "1" "the unit is started at every boot"
awk '/^cat > \/etc\/systemd\/system\/containerd.service.d\/10-services-firewall.conf <<.UNIT.$/{on=1; next} /^UNIT$/{on=0} on' "${P}" >"${T_TMP}/containerd.dropin"
D="${T_TMP}/containerd.dropin"
t_expect_eq "$(grep -c '^After=services-firewall.service$' "${D}")" "1" "containerd starts after the ruleset's unit"
t_expect_eq "$(grep -c '^Wants=services-firewall.service$' "${D}")" "1" "containerd wants the ruleset's unit"
t_expect_eq "$(grep -c '^ExecStartPre=/usr/sbin/nft list table inet services_fw$' "${D}")" "1" "containerd does not start unless the services table is loaded"
t_expect_eq "$(cat "${D}" "${U}" | grep -ci 'nftables')" "0" "neither unit refers to nftables.service"

# the ruleset
awk '/^cat > \/etc\/services.nft <<.NFT.$/{on=1; next} /^NFT$/{on=0} on' "${P}" >"${T_TMP}/services.nft"
N="${T_TMP}/services.nft"
if [ -s "${N}" ]; then t_pass "the ruleset is written to /etc/services.nft"; else t_fail "the ruleset is written to /etc/services.nft"; fi
# chain <name>: the rules of one chain (its comments included, its `type ... policy` line not).
chain() { awk -v c="$1" '$0 ~ "^[[:space:]]*chain " c " \\{" {on=1; next} on && /^[[:space:]]*}/ {on=0} on && !/^[[:space:]]*type /' "${N}"; }

t_expect_eq "$(grep -c '^define FORGE_PORT = 3300$' "${N}")" "1" "the ruleset's FORGE_PORT is the configured port"
t_expect_eq "$(grep -c '^define SHARED_ADDR = 192.168.104.1 ' "${N}")" "1" "the ruleset's SHARED_ADDR is SERVICES_ADDRESS"
t_expect_eq "$(grep -c '^define JOB_UID = 2000 ' "${N}")" "1" "the job runtime's uid is 2000"

# the podman package's default root network config: the rootless job runtime does not use it (its
# networks are its own, under uid 2000), so the template removes it after installing the package.
t_expect_eq "$(grep -c '^rm -f /etc/cni/net.d/87-podman-bridge.conflist$' "${P}")" "1" "the template removes the root podman bridge's CNI config"
if [ "$(grep -n '^apt-get install -y podman' "${P}" | head -1 | cut -d: -f1)" -lt "$(grep -n '^rm -f /etc/cni/net.d/87-podman-bridge.conflist$' "${P}" | head -1 | cut -d: -f1)" ]; then t_pass "the config is removed after the package that installs it"; else t_fail "the config is removed after the package that installs it"; fi

# input: the shared interface ends in a drop; only the forge port and Lima's management path
t_expect_eq "$(chain input | grep -c 'iifname $SHARED_IF jump shared_in')" "1" "the input chain sends the shared interface to shared_in"
t_expect_eq "$(chain shared_in | grep -v '^[[:space:]]*#' | grep -v '^[[:space:]]*$' | tail -1 | grep -c 'drop')" "1" "the shared-interface input chain ends in a drop"
t_expect_eq "$(chain shared_in | grep 'tcp dport' | grep -vc -e 'tcp dport $FORGE_PORT accept' -e 'ip saddr $LIMA_GW tcp dport 22 accept')" "0" "TCP accepts are the forge port and Lima's management source only"
t_expect_eq "$(chain shared_in | grep -c 'tcp dport $FORGE_PORT accept')" "1" "TCP FORGE_PORT is accepted"
t_expect_eq "$(chain shared_in | grep -c 'ip saddr $LIMA_GW tcp dport 22 accept')" "1" "Lima's management source is accepted on SSH, keyed by its address"
t_expect_eq "$(chain shared_in | grep -c 'udp dport')" "1" "the one UDP accept is the DHCP reply"
t_expect_eq "$(chain shared_in | grep 'accept' | grep -vc -e 'ct state established,related' -e 'tcp dport' -e 'udp sport 67 udp dport 68' -e 'icmpv6 type')" "0" "no other accept sits in the shared-interface chain"

# input: the internal container network cannot open a connection to the VM itself either (traffic to a
# local address, the bridge gateway and the shared address included, never reaches forward). Replies to
# a connection that arrived from outside still pass, and no IPv6 from a bridge reaches the VM.
I="${T_TMP}/input.txt"
chain input | sed 's/^[[:space:]]*//; s/[[:space:]]*#.*$//' | grep -v '^$' >"${I}"
t_expect_eq "$(grep -c '^ip saddr $FORGE_INTERNAL_NET fib daddr type local ct state new,invalid counter drop$' "${I}")" "1" "input drops a new connection from the internal network to any local address"
t_expect_eq "$(grep -c 'FORGE_INTERNAL_NET' "${I}")" "1" "input names the internal subnet in that one rule only"
# Every container bridge range (@svc_nets, the whole nerdctl pool) is held the same way, so a listener
# added to the VM later is covered by default. The rule sits after the internal network's rule and
# before the IPv6 drop; the internal rule stays, and so do the shared interface's jump and its order.
t_expect_eq "$(grep -c '^ip saddr @svc_nets fib daddr type local ct state new,invalid counter drop$' "${I}")" "1" "input drops a new connection from any container bridge range to any local address"
t_expect_eq "$(grep -c '@svc_nets' "${I}")" "1" "input names the container bridge set in that one rule only"
input_line() { grep -n -- "$1" "${I}" | head -1 | cut -d: -f1; }
j="$(input_line 'iifname $SHARED_IF jump shared_in')"
r1="$(input_line '^ip saddr $FORGE_INTERNAL_NET fib daddr')"
r2="$(input_line '^ip saddr @svc_nets fib daddr')"
r3="$(input_line 'meta nfproto ipv6 counter drop')"
if [ -n "${j}" ] && [ -n "${r1}" ] && [ -n "${r2}" ] && [ -n "${r3}" ] && [ "${j}" -lt "${r1}" ] && [ "${r1}" -lt "${r2}" ] && [ "${r2}" -lt "${r3}" ]; then
  t_pass "input order: the shared interface's jump, the internal drop, the bridge drop, then the IPv6 drop"
else
  t_fail "input order: the shared interface's jump, the internal drop, the bridge drop, then the IPv6 drop" "lines ${j} ${r1} ${r2} ${r3}"
fi
t_expect_eq "$(grep -c '^iifname != { $SHARED_IF, "lo" } meta nfproto ipv6 counter drop$' "${I}")" "1" "input drops IPv6 from any bridge, the loopback and the shared interface excepted"
t_expect_eq "$(grep -c 'accept' "${I}")" "0" "the input chain accepts nothing of its own"

# forward: one exception, a DNATed connection to the forge port; nothing names the job runtime
# (the exception is the named fragment forge_dnat, which forward and job_out both include)
t_expect_eq "$(chain forward | grep -c 'jump forge_dnat')" "1" "the forward chain includes the exception fragment"
t_expect_eq "$(chain forward | grep -c 'accept')" "0" "the forward chain accepts nothing of its own"
t_expect_eq "$(chain forge_dnat | grep -c 'accept')" "1" "the fragment has exactly one accept"
t_expect_eq "$(chain forge_dnat | grep 'accept' | grep -c 'ct status dnat ct original ip daddr $SHARED_ADDR ct original proto-dst $FORGE_PORT meta l4proto tcp accept')" "1" "the one accept is conntrack dnat, original destination TCP FORGE_PORT on the shared address"
t_expect_eq "$(chain forge_dnat | grep 'accept' | grep -c 'ip daddr @svc_nets')" "1" "the one accept is the exception toward the container subnets"
t_expect_eq "$(chain forward | grep -c 'iifname $SHARED_IF ip daddr @svc_nets counter drop')" "1" "forwarding from the shared interface into the container subnets is dropped"
t_expect_eq "$(chain forward | grep -ci -e 'skuid' -e 'JOB_UID' -e 'job' -e 'podman' -e 'tap')" "0" "no forward rule names the job runtime's uid or interface"

# forward: the forge's internal container network keeps its traffic to itself. Its subnet is
# defined once; a new connection from it to any address outside it is dropped (replies to a
# connection that arrived from outside, the DNATed forge port, still pass), and no IPv6 is
# forwarded, from it or from anywhere (the stack has none).
F="${T_TMP}/forward.txt"
chain forward | sed 's/^[[:space:]]*//; s/[[:space:]]*#.*$//' | grep -v '^$' >"${F}"
t_expect_eq "$(grep -c '^define FORGE_INTERNAL_NET = 10\.4\.1\.0/24 ' "${N}")" "1" "the internal container network's subnet is defined once, as the decision record has it"
# one definition: the subnets the ruleset names are config.sh's constants, which compose.yaml pins too
t_run "${LIBS}; printf '%s %s %s\n' \"\${FORGE_INTERNAL_NET}\" \"\${FORGE_FRONT_NET}\" \"\${SERVICES_NETS}\""
read -r DEF_INTERNAL DEF_FRONT DEF_SERVICES <<<"${T_OUT}"
t_expect_eq "${DEF_INTERNAL}" "10.4.1.0/24" "config.sh defines FORGE_INTERNAL_NET as the decision record has it"
t_expect_eq "${DEF_FRONT}" "10.4.2.0/24" "config.sh defines FORGE_FRONT_NET as the decision record has it"
t_expect_eq "${DEF_SERVICES}" "10.4.0.0/16" "config.sh defines SERVICES_NETS as nerdctl's pool"
t_expect_eq "$(grep -cF "define FORGE_INTERNAL_NET = ${DEF_INTERNAL} " "${N}")" "1" "the ruleset defines FORGE_INTERNAL_NET from config.sh"
t_expect_eq "$(grep -cF "elements = { ${DEF_SERVICES} } }" "${N}")" "1" "the ruleset's svc_nets set is SERVICES_NETS from config.sh"
t_expect_eq "$(grep -cF "${DEF_FRONT}" "${N}")" "0" "the ruleset names no front-network subnet: the packet filter names the internal one only"
t_expect_eq "$(grep -c '@@' "${N}")" "0" "no placeholder is left in the ruleset"
# the consistency check: both pinned subnets are inside SERVICES_NETS, do not overlap, and are CIDRs
# with their network address; config_load runs it, so a bad definition fails at every command.
t_run "${LIBS}; services_subnets_check"
t_expect_rc 0 "the defined subnets pass the consistency check"
t_run "${LIBS}; FORGE_INTERNAL_NET=10.5.1.0/24; services_subnets_check"
t_expect_rc 1 "an internal subnet outside SERVICES_NETS is refused"
t_expect_out "10.5.1.0/24" "the refusal names the internal subnet"
t_run "${LIBS}; FORGE_FRONT_NET=10.4.1.0/24; services_subnets_check"
t_expect_rc 1 "a front subnet that overlaps the internal one is refused"
t_expect_out "overlap" "the refusal says the subnets overlap"
t_run "${LIBS}; FORGE_FRONT_NET=10.4.2.1/24; services_subnets_check"
t_expect_rc 1 "a subnet with host bits set is refused"
t_run "${LIBS}; FORGE_INTERNAL_NET=not-a-subnet; services_subnets_check"
t_expect_rc 1 "a value that is not a CIDR is refused"
t_run "${LIBS}; SERVICES_NETS=10.4.0.0/23; services_subnets_check"
t_expect_rc 1 "a SERVICES_NETS that does not hold the front subnet is refused"
t_expect_eq "$(grep -c '10\.4\.1\.0/24' "${N}")" "1" "the internal subnet is written nowhere else in the ruleset"
t_expect_eq "$(grep -c '^ip saddr $FORGE_INTERNAL_NET ip daddr != $FORGE_INTERNAL_NET ct state new,invalid counter drop$' "${F}")" "1" "forward drops a new connection from the internal network to any address outside it"
t_expect_eq "$(grep -c '^ip saddr $FORGE_INTERNAL_NET ct status dnat ct state new,invalid counter drop$' "${F}")" "1" "forward drops a new DNATed connection from the internal network (a hairpin to the shared address)"
t_expect_eq "$(grep -c '^ip daddr $FORGE_INTERNAL_NET ip saddr != $FORGE_INTERNAL_NET ct state new,invalid counter drop$' "${F}")" "1" "forward drops a new connection into the internal network from any source outside it, whatever CNI installs"
t_expect_eq "$(grep -c 'FORGE_INTERNAL_NET' "${F}")" "3" "forward names the internal subnet in those three rules only"
t_expect_eq "$(grep -c '^meta nfproto ipv6 counter drop$' "${F}")" "1" "forward drops all IPv6, whatever interface it arrives on"
t_expect_eq "$(grep -c '^iifname $SHARED_IF meta nfproto ipv6 counter drop$' "${F}")" "1" "the shared interface's own IPv6 drop is kept"
fline() { grep -nF -- "$1" "${F}" | head -n 1 | cut -d: -f1; }
if [ "$(fline 'ip saddr $FORGE_INTERNAL_NET ct status dnat')" -lt "$(fline 'jump forge_dnat')" ] && [ "$(fline 'ip daddr != $FORGE_INTERNAL_NET')" -lt "$(fline 'jump forge_dnat')" ]; then t_pass "the internal network's drops are evaluated before the DNAT exception, which would accept its hairpin to the forge port"; else t_fail "the internal network's drops are evaluated before the DNAT exception" "$(cat "${F}")"; fi
if [ "$(fline 'ip daddr $FORGE_INTERNAL_NET ip saddr !=')" -gt "$(fline 'jump forge_dnat')" ]; then t_pass "the drop into the internal network comes after the DNAT exception, which accepts the forge port first"; else t_fail "the drop into the internal network comes after the DNAT exception" "$(cat "${F}")"; fi
# forward: nothing new arrives from the shared interface by default, so a bridge that no rule names
# (a CNI network added later) is covered too. The forge port's DNAT is accepted earlier, by the fragment,
# so this drop is the last rule of the chain, after every rule above and the IPv6 drops.
t_expect_eq "$(grep -c '^iifname $SHARED_IF ct state new counter drop$' "${F}")" "1" "forward drops every new connection arriving on the shared interface, whatever the destination"
t_expect_eq "$(tail -n 1 "${F}")" 'iifname $SHARED_IF ct state new counter drop' "the default drop is the last rule of forward, after the internal drops, the DNAT exception and the IPv6 drops"
if [ "$(fline 'jump forge_dnat')" -lt "$(fline 'iifname $SHARED_IF ct state new counter drop')" ]; then t_pass "the DNAT exception is evaluated before the default drop"; else t_fail "the DNAT exception is evaluated before the default drop" "$(cat "${F}")"; fi
# forward: the forge has no egress, by decision (OFFLINE_MODE = true). A new connection from a container
# network out to the shared interface is dropped, once, after the DNAT exception and before the default
# drop; replies to the DNATed forge port are established, not new, so they are not matched.
t_expect_eq "$(grep -c '^ip saddr @svc_nets oifname $SHARED_IF ct state new,invalid counter drop$' "${F}")" "1" "forward drops every new connection from a container network out to the shared interface"
t_expect_eq "$(grep -c 'ip saddr @svc_nets oifname' "${N}")" "1" "the outbound drop is written once in the ruleset"
t_expect_eq "$(grep -c 'oifname' "${F}")" "1" "forward names an outbound interface in that one rule only"
if [ "$(fline 'jump forge_dnat')" -lt "$(fline 'ip saddr @svc_nets oifname $SHARED_IF')" ] && [ "$(fline 'ip saddr @svc_nets oifname $SHARED_IF')" -lt "$(fline 'iifname $SHARED_IF ct state new counter drop')" ]; then t_pass "the outbound drop is evaluated after the DNAT exception and before the default drop"; else t_fail "the outbound drop is evaluated after the DNAT exception and before the default drop" "$(cat "${F}")"; fi
t_expect_eq "$(grep -c 'iifname $SHARED_IF ct state new counter drop' "${N}")" "1" "the default drop is written once in the ruleset"
t_expect_eq "$( (chain forge_dnat; chain shared_in; chain job_out; chain output) | grep -c 'FORGE_INTERNAL_NET')" "0" "no other chain names the internal subnet"
t_expect_eq "$(chain output | grep -c 'meta skuid $JOB_UID jump job_out')" "1" "the output chain sends meta skuid 2000 to job_out"
t_expect_eq "$(chain job_out | grep -c 'jump forge_dnat')" "1" "job_out has the same single exception, through the fragment"
t_expect_eq "$(grep -c '^delete table inet services_fw$' "${N}")" "1" "reloading replaces the table rather than flushing the ruleset"

# every value comes from config_load: change FORGE_PORT and SERVICES_ADDRESS
t_write_config "FORGE_PORT=4400" "SERVICES_ADDRESS=192.168.104.9"
render
t_expect_eq "$(qj '.portForwards[0]')" '{"guestIP":"127.0.0.1","guestPort":4400,"hostIP":"127.0.0.1","hostPort":4400}' "FORGE_PORT reaches the forward rule"
yq -r '.provision[].script' "${R}" >"${P}"
t_expect_eq "$(grep -cF '192.168.104.9 forge.home.arpa' "${P}")" "1" "SERVICES_ADDRESS reaches the hosts line"
t_expect_eq "$(grep -c '^define FORGE_PORT = 4400$' "${P}")" "1" "FORGE_PORT reaches the ruleset"
t_write_config "FORGE_PORT=3300"

# every script in the repository starts #!/usr/bin/env bash
bad=""
for f in "${T_ROOT}"/bin/* "${T_ROOT}"/lib/*.sh "${T_ROOT}"/tests/*.sh "${T_ROOT}"/tests/lib/*.sh "${T_ROOT}"/scripts/bin/*; do
  [ -f "${f}" ] || continue
  [ "$(head -1 "${f}")" = '#!/usr/bin/env bash' ] || bad="${bad} ${f#"${T_ROOT}"/}"
done
t_expect_eq "${bad}" "" "every script starts #!/usr/bin/env bash"

t_summary

#!/usr/bin/env bash
# tests/check-migrate.sh - the migration commands (epic vergil-project/.github#2172, plan task 2): the
# migration account, the outbound window, migrate, and the token clean-up. The forge is the fake of
# tests/lib/forge-fake.sh; the database, the packet filter and the kernel log are tests/lib/migrate-fake.sh.
# shellcheck disable=SC2016 # patterns match literal text
set -uo pipefail
# shellcheck source=/dev/null
source "$(dirname "$0")/lib/macos-stubs.sh"
# shellcheck source=/dev/null
source "$(dirname "$0")/lib/forge-fake.sh"
# shellcheck source=/dev/null
source "$(dirname "$0")/lib/migrate-fake.sh"

t_init
t_setup_services
forge_fake_install
migrate_fake_install

S="${T_STATE}/forge"
CFG="${HOME}/.config/vergil-services"
MTOKEN="${CFG}/migrator-token"
GHTOKEN="${T_TMP}/gh-token"
GHSECRET="PW-github-fine-grained-0001"
LIBS="${T_LIBS}; source '${T_ROOT}/bin/services'; source '${T_ROOT}/tests/lib/forge-fake.sh'; source '${T_ROOT}/tests/lib/migrate-fake.sh'"
ORG="vergil-project-trial"

run() { t_run "${LIBS}; $1"; }
logged() { grep -F -- "$1" "${T_LOG}" || true; }
NOCALLS="^(curl|forgejo|nft|nerdctl|journalctl) "
chain() { cat "${T_STATE}/nft/chain" 2>/dev/null; }
egress_logs() { ls "${CFG}"/egress-*.log 2>/dev/null; }

# fresh: an empty forge that holds its administrator, no migrator, a closed window, a token file for GitHub.
fresh() {
  forge_fake_reset
  migrate_fake_reset
  rm -rf "${CFG}/lifecycle.lock"
  forge_fake_admin forge-admin
  migrate_fake_forge_networks 10.4.2.5 10.4.1.5
  migrate_fake_vm_files
  t_instance_record services Running "" >"${T_STATE}/instances.json"
  printf '%s' "${GHSECRET}" >"${GHTOKEN}"
  chmod 0600 "${GHTOKEN}"
  : >"${T_LOG}"
}

# --- the dispatcher: the new commands are locked, and the usage names them ---
for cmd in migration-account egress migrate migrate-token-check; do
  t_run "source '${T_ROOT}/bin/services'; is_locked_command '${cmd}'"
  t_expect_rc 0 "the dispatcher locks ${cmd}"
done
t_run "'${T_ROOT}/bin/services' no-such-command"
t_expect_out "migration-account" "the usage line names migration-account"
t_expect_out "egress" "the usage line names egress"
t_expect_out "migrate-token-check" "the usage line names migrate-token-check"

# --- app.ini: the migrator may fetch from GitHub only, and never the local network ---
AI="${T_ROOT}/services/forgejo/app.ini.tmpl"
t_expect_test "app.ini has a [migrations] section" -n "$(grep -x '\[migrations\]' "${AI}" || true)"
t_expect_test "ALLOWED_DOMAINS is exactly the plan's list" -n "$(grep -Fx 'ALLOWED_DOMAINS = github.com,api.github.com,codeload.github.com,objects.githubusercontent.com,*.githubusercontent.com' "${AI}" || true)"
t_expect_test "ALLOW_LOCALNETWORKS is false" -n "$(grep -Fx 'ALLOW_LOCALNETWORKS = false' "${AI}" || true)"

# =========================== migration-account ===========================
fresh
run "cmd_migration_account status"
t_expect_rc 0 "status succeeds on a forge with no migrator"
t_expect_eq "${T_OUT}" "absent" "status prints absent"

run "cmd_migration_account"
t_expect_rc 2 "migration-account with no action is a usage error"
run "cmd_migration_account frob"
t_expect_rc 2 "migration-account with an unknown action is a usage error"
run "cmd_migration_account status extra"
t_expect_rc 2 "migration-account takes no argument after the action"

fresh
run "cmd_migration_account create"
t_expect_rc 0 "create succeeds from absent"
t_expect_test "create makes the account an administrator" "$(sed -n 's/^admin=//p' "${S}/users/migrator")" = 1
t_expect_test "create writes the token file" -f "${MTOKEN}"
t_expect_eq "$(stat -f %Lp "${MTOKEN}")" "600" "the token file is mode 0600"
t_expect_eq "$(forge_fake_tokens migrator)" "1" "the forge holds one token for migrator"
t_expect_test "the file holds the token the forge holds" -e "${S}/tokens/$(cat "${MTOKEN}")"
t_expect_test "the account may sign in" ! -e "${S}/prohibit/migrator"
t_expect_eq "$(forge_fake_throwaways)" "0" "the throwaway administrator is deleted after create"
run "cmd_migration_account status"
t_expect_eq "${T_OUT}" "active" "status prints active after create"
t_expect_no_out "$(cat "${MTOKEN}")" "the token is not printed"

first_token="$(cat "${MTOKEN}")"
: >"${T_LOG}"
run "cmd_migration_account create"
t_expect_rc 1 "create on an active account refuses"
t_expect_out "lock" "the refusal names lock"
t_expect_eq "$(forge_fake_tokens migrator)" "1" "a refused create mints no token"
t_expect_eq "$(cat "${MTOKEN}")" "${first_token}" "a refused create leaves the token file as it was"
t_expect_eq "$(grep -c 'generate-access-token -u migrator' "${T_LOG}" || true)" "0" "a refused create asks the forge to mint nothing"

run "cmd_migration_account lock"
t_expect_rc 0 "lock succeeds on an active account"
t_expect_test "lock sets prohibit_login" -e "${S}/prohibit/migrator"
t_expect_eq "$(forge_fake_tokens migrator)" "0" "lock leaves migrator no token"
t_expect_test "lock removes the token file" ! -e "${MTOKEN}"
run "cmd_migration_account status"
t_expect_eq "${T_OUT}" "locked" "status prints locked after lock"
run "cmd_migration_account lock"
t_expect_rc 0 "lock on a locked account succeeds"
t_expect_eq "$(forge_fake_throwaways)" "0" "the throwaway administrator is deleted after lock"

: >"${T_LOG}"
run "cmd_migration_account create"
t_expect_rc 0 "create after lock succeeds"
t_expect_test "create after lock clears prohibit_login" ! -e "${S}/prohibit/migrator"
t_expect_eq "$(stat -f %Lp "${MTOKEN}")" "600" "create after lock writes a 0600 token file"
t_expect_test "create after lock mints a new token" "$(cat "${MTOKEN}")" != "${first_token}"
t_expect_eq "$(forge_fake_tokens migrator)" "1" "create after lock leaves one token"
t_expect_eq "$(grep -c 'admin user create --username migrator' "${T_LOG}" || true)" "0" "create after lock makes no new account"
run "cmd_migration_account status"
t_expect_eq "${T_OUT}" "active" "status prints active after create from locked"

fresh
run "cmd_migration_account lock"
t_expect_rc 1 "lock on an absent account refuses"

# =========================== egress ===========================
fresh
run "cmd_egress status"
t_expect_rc 0 "egress status succeeds with the window closed"
t_expect_out "closed" "egress status says closed"
: >"${T_LOG}"
run "cmd_egress"
t_expect_rc 2 "egress with no action is a usage error"
run "cmd_egress open extra"
t_expect_rc 2 "egress takes no argument after the action"
run "cmd_egress frob"
t_expect_rc 2 "egress with an unknown action is a usage error"
t_expect_test "the usage errors touch no rule" -z "$(grep -E "${NOCALLS}" "${T_LOG}" || true)"

fresh
before="$(cat <<'EOF'
9|ip saddr 10.4.1.0/24 ip daddr != 10.4.1.0/24 ct state new,invalid counter drop
10|ip saddr 10.4.0.0/16 oifname "eth0" ct state new,invalid counter drop
11|iifname "eth0" ip daddr 10.4.0.0/16 counter drop
EOF
)"
run "cmd_egress open"
t_expect_rc 0 "egress open succeeds"
rules="$(chain)"
t_expect_eq "$(printf '%s\n' "${rules}" | wc -l | tr -d ' ')" "6" "open adds exactly three rules to the three drops"
t_expect_eq "$(printf '%s\n' "${rules}" | tail -n 3)" "${before}" "the drops are untouched and still last"
ours="$(printf '%s\n' "${rules}" | head -n 3)"
t_expect_eq "$(printf '%s\n' "${ours}" | grep -c 'vrg-migration-egress')" "3" "the first three rules are open's, each tagged"
https="$(printf '%s\n' "${ours}" | grep -F 'dport 443' || true)"
dns="$(printf '%s\n' "${ours}" | grep -F 'dport 53' || true)"
reply="$(printf '%s\n' "${ours}" | grep -F 'established,related' || true)"
t_expect_test "the https rule exists" -n "${https}"
t_expect_test "the dns rule exists" -n "${dns}"
t_expect_test "the reply rule exists" -n "${reply}"
t_expect_test "the https rule matches the container's address as source" -n "$(grep -F 'ip saddr 10.4.2.5 ' <<<"${https}" || true)"
t_expect_test "the https rule is tcp 443 and new connections" -n "$(grep -F 'tcp dport 443 ct state new' <<<"${https}" || true)"
t_expect_test "the https rule leaves by the shared interface" -n "$(grep -F 'oifname "eth0"' <<<"${https}" || true)"
t_expect_test "the dns rule matches the container's address as source" -n "$(grep -F 'ip saddr 10.4.2.5 ' <<<"${dns}" || true)"
t_expect_test "the dns rule goes to the upstream resolver" -n "$(grep -F 'ip daddr 192.168.5.3 ' <<<"${dns}" || true)"
t_expect_test "the dns rule covers udp and tcp" -n "$(grep -E 'l4proto \{ ?tcp, udp ?\} th dport 53' <<<"${dns}" || true)"
t_expect_test "the reply rule matches the container's address as destination" -n "$(grep -F 'ip daddr 10.4.2.5 ct state established,related' <<<"${reply}" || true)"
t_expect_test "the reply rule names no source" -z "$(grep -F 'saddr' <<<"${reply}" || true)"
t_expect_test "no rule names a set" -z "$(grep -F '@' <<<"${ours}" || true)"
t_expect_test "no rule names a subnet" -z "$(grep -E '[0-9]/[0-9]' <<<"${ours}" || true)"
t_expect_test "no rule names a forge-internal address" -z "$(grep -F '10.4.1.' <<<"${ours}" || true)"
t_expect_test "no rule names the local resolver" -z "$(grep -F '127.' <<<"${ours}" || true)"
t_expect_eq "$(egress_logs | wc -l | tr -d ' ')" "1" "open writes one log"
log="$(egress_logs)"
t_expect_test "the log's name carries a UTC stamp" -n "$(grep -E '/egress-[0-9]{8}T[0-9]{6}Z\.log$' <<<"${log}" || true)"
t_expect_test "the log opens with an open line" -n "$(head -n 1 "${log}" | grep -E '^open ' || true)"
t_expect_test "the log keeps the three handles" -n "$(head -n 1 "${log}" | grep -E 'handles=[0-9]+,[0-9]+,[0-9]+' || true)"
run "cmd_egress status"
t_expect_rc 0 "egress status succeeds with the window open"
t_expect_out "open" "egress status says open"
t_expect_out "handle" "egress status shows the handles"
t_expect_out "10.4.2.5" "egress status shows the matches"

run "cmd_egress open"
t_expect_rc 1 "a second open is refused"
t_expect_eq "$(chain | wc -l | tr -d ' ')" "6" "a refused open adds no rule"

# up refuses while a log has an open with no close
: >"${T_LOG}"
t_run "'${T_ROOT}/bin/services' up"
t_expect_rc 1 "up refuses while the window is open"
t_expect_out "egress close" "up names egress close"
t_expect_no_log "limactl start" "a refused up starts nothing"

# migrate needs the window open: covered below. close deletes both by handle and reads the kernel log.
printf '%s\n' \
  'vrg-egress IN=br-1 OUT=eth0 SRC=10.4.2.5 DST=140.82.112.3 LEN=60 PROTO=TCP SPT=40000 DPT=443' \
  'vrg-egress IN=br-1 OUT=eth0 SRC=10.4.2.5 DST=140.82.112.3 LEN=60 PROTO=TCP SPT=40002 DPT=443' \
  'vrg-egress IN=br-1 OUT=eth0 SRC=10.4.2.5 DST=192.168.5.3 LEN=60 PROTO=UDP SPT=5353 DPT=53' >"${T_STATE}/kernel-log"
run "cmd_egress close"
t_expect_rc 0 "egress close succeeds"
t_expect_eq "$(chain)" "${before}" "close leaves the chain as it was"
t_expect_test "the log ends with a close line" -n "$(tail -n 1 "${log}" | grep -E '^close ' || true)"
t_expect_test "the log names the destination reached, once" "$(grep -c '^dest 140.82.112.3 tcp/443' "${log}")" = 1
t_expect_test "the log names the dns destination" -n "$(grep -E '^dest 192.168.5.3 udp/53' "${log}" || true)"
run "cmd_egress status"
t_expect_out "closed" "egress status says closed after close"
run "_egress_log_open_check"
t_expect_rc 0 "up's check passes once the window is closed"
run "cmd_egress close"
t_expect_rc 1 "closing a closed window is refused"

# a VM restart drops the rules; close still ends the window and says so
fresh
run "cmd_egress open"
rm -f "${T_STATE}/nft/chain"
: >"${T_LOG}"
run "cmd_egress close"
t_expect_rc 0 "close after the rules are gone succeeds"
t_expect_out "gone" "close says the rules were already gone"
t_expect_test "the log ends with a close line after a restart" -n "$(tail -n 1 "$(egress_logs)" | grep -E '^close ' || true)"

# a stopped VM (down, or a Mac reboot) holds no rules and cannot be asked: close still ends the window, and
# status says so, so that up can start the VM again
fresh
run "cmd_egress open"
t_instance_record services Stopped "" >"${T_STATE}/instances.json"
: >"${T_LOG}"
run "cmd_egress status"
t_expect_rc 0 "status succeeds with the VM stopped"
t_expect_out "egress close" "status with the VM stopped names egress close"
run "cmd_egress close"
t_expect_rc 0 "close succeeds with the VM stopped"
t_expect_out "stopped VM" "close says the rules went with the stopped VM"
t_expect_out "kernel log was not read" "close says the kernel log was not read"
t_expect_no_log "limactl shell" "close with the VM stopped reads no kernel log through limactl shell"
t_expect_no_log "nft" "close with the VM stopped runs no nft"
t_expect_test "the log ends with a close line with the VM stopped" -n "$(tail -n 1 "$(egress_logs)" | grep -E '^close ' || true)"
run "_egress_log_open_check"
t_expect_rc 0 "up's check passes once close has ended the window"

# a failed insert leaves nothing behind
fresh
run "cmd_egress open"
run "cmd_egress close"
rm -f "${CFG}"/egress-*.log
rm -rf "${T_STATE}/nft"
mkdir -p "${T_STATE}/nft"
echo 3 >"${T_STATE}/nft/fail-on-insert"
run "cmd_egress open"
t_expect_rc 1 "open fails when the third rule cannot be inserted"
t_expect_eq "$(chain | wc -l | tr -d ' ')" "3" "the rules already inserted are deleted"
t_expect_eq "$(egress_logs | wc -l | tr -d ' ')" "0" "a failed open writes no log"

# the handle is read from the echoed insert line of nft's real output: the four-line shape of nft 1.0.9 (the
# probe in issue #114, with the table and chain adapted to services_fw forward), with the rule as nft echoes it
REAL="${T_TMP}/nft-echo-real"
cat >"${REAL}" <<'EOF'
add table inet services_fw # handle 12
add chain inet services_fw forward # handle 1
insert rule inet services_fw forward ip daddr 10.4.2.5 ct state established,related counter packets 0 bytes 0 accept comment "vrg-migration-egress" # handle 2
# new generation 65 by process 5113 (nft)
EOF
sed 's/ # handle 2$//' "${REAL}" >"${REAL}.none"
{ cat "${REAL}"; echo 'insert rule inet services_fw forward ip daddr 10.4.2.5 counter accept # handle 3'; } >"${REAL}.two"
run "limactl() { cat '${REAL}'; }; _egress_insert 'ip daddr 10.4.2.5 ct state established,related counter accept comment \"vrg-migration-egress\"'"
t_expect_rc 0 "_egress_insert reads the four-line nft 1.0.9 output"
t_expect_eq "${T_OUT}" "2" "_egress_insert prints the handle of the echoed insert line"
run "limactl() { cat '${REAL}.none'; }; _egress_insert 'ip daddr 10.4.2.5 counter accept'"
t_expect_rc 1 "_egress_insert refuses output with no handle on an insert line"
t_expect_out "did not report the handle" "the refusal names the handle"
run "limactl() { cat '${REAL}.two'; }; _egress_insert 'ip daddr 10.4.2.5 counter accept'"
t_expect_rc 1 "_egress_insert refuses output with two handles"
t_expect_out "2 handles" "the refusal names the two handles"

# an insert whose echo carries no handle: the rule is in the chain, so open removes it, names the handle and
# writes no log; the same when a later insert's echo has no handle, which removes the rules before it too
fresh
mkdir -p "${T_STATE}/nft" && echo 1 >"${T_STATE}/nft/no-handle-on-insert"
run "cmd_egress open"
t_expect_rc 1 "open fails when the first insert's echo has no handle"
t_expect_out "did not report the handle" "the failure names the handle"
t_expect_eq "$(chain)" "${before}" "the rule inserted without a readable handle is removed"
t_expect_eq "$(egress_logs | wc -l | tr -d ' ')" "0" "a failed open with no handle writes no log"
run "cmd_egress status"
t_expect_out "closed" "egress status says closed after the failed open"

fresh
mkdir -p "${T_STATE}/nft" && echo 2 >"${T_STATE}/nft/no-handle-on-insert"
run "cmd_egress open"
t_expect_rc 1 "open fails when a later insert's echo has no handle"
t_expect_out "did not report the handle" "the later failure names the handle"
t_expect_eq "$(chain)" "${before}" "the rules inserted before it are removed too"
t_expect_eq "$(egress_logs | wc -l | tr -d ' ')" "0" "a later failed handle writes no log"

# an echo with two handle lines fails the same way, and the rule is removed
fresh
mkdir -p "${T_STATE}/nft" && echo 1 >"${T_STATE}/nft/two-handles-on-insert"
run "cmd_egress open"
t_expect_rc 1 "open fails when the echo reports two handles"
t_expect_out "2 handles" "the failure names the two handles"
t_expect_eq "$(chain)" "${before}" "the rule with two echoed handles is removed"
t_expect_eq "$(egress_logs | wc -l | tr -d ' ')" "0" "a failed open with two handles writes no log"

# a purge that cannot delete says what may be left and how to remove it
fresh
mkdir -p "${T_STATE}/nft" && echo 2 >"${T_STATE}/nft/no-handle-on-insert"
touch "${T_STATE}/nft/fail-on-delete"
run "cmd_egress open"
t_expect_rc 1 "open fails when the purge cannot delete its rules"
t_expect_out "may be left" "the purge failure says rules may be left"
t_expect_out "nft delete rule inet services_fw forward handle N" "the purge failure says how to delete one by hand"
t_expect_out "egress close" "the purge failure names egress close"
t_expect_test "the rule the purge could not delete is still there" -n "$(chain | grep -F 'vrg-migration-egress' || true)"
rm -f "${T_STATE}/nft/fail-on-delete"

# the address is the container's, on forge-front, read at open
fresh
migrate_fake_forge_networks 10.4.2.77 10.4.1.9
run "cmd_egress open"
t_expect_rc 0 "open follows the container's current address"
t_expect_test "the rules use the address read at open" -n "$(chain | grep -F 'ip saddr 10.4.2.77 ' || true)"
t_expect_test "no rule uses the earlier address" -z "$(chain | grep -F '10.4.2.5' || true)"
fresh
migrate_fake_forge_networks 10.4.1.5 10.4.1.5
run "cmd_egress open"
t_expect_rc 1 "open refuses an address on forge-internal"
t_expect_test "a refused open inserts nothing" ! -e "${T_STATE}/nft/chain"
fresh
printf '[{"NetworkSettings":{"Networks":{"forgejo_forge-internal":{"IPAddress":"10.4.1.5"}}}}]\n' >"${T_STATE}/state-forgejo.json"
run "cmd_egress open"
t_expect_rc 1 "open refuses a container with no forge-front address"
fresh
printf 'nameserver 127.0.0.53\n' >"${T_VM}/run/systemd/resolve/resolv.conf"
run "cmd_egress open"
t_expect_rc 1 "open refuses an upstream resolver that is local to the VM"
t_expect_test "no rule is inserted without a resolver" ! -e "${T_STATE}/nft/chain"

# a chain listing that fails is an error, never an empty chain: open refuses before any insert and writes no log
fresh
mkdir -p "${T_STATE}/nft" && echo 1 >"${T_STATE}/nft/fail-on-list"
run "cmd_egress open"
t_expect_rc 1 "open fails when the chain cannot be listed"
t_expect_out "cannot list the forward chain" "the failure names the listing"
t_expect_no_log "nft rule:" "a failed listing inserts no rule"
t_expect_eq "$(chain | wc -l | tr -d ' ')" "3" "a failed listing leaves the chain as it was"
t_expect_eq "$(egress_logs | wc -l | tr -d ' ')" "0" "a failed listing writes no log"

# an empty listing is no window rule, as before: open inserts its three rules into the empty chain
fresh
mkdir -p "${T_STATE}/nft" && : >"${T_STATE}/nft/chain"
run "cmd_egress open"
t_expect_rc 0 "open succeeds on an empty chain"
t_expect_eq "$(chain | wc -l | tr -d ' ')" "3" "open inserts its three rules into an empty chain"
t_expect_eq "$(chain | grep -c 'vrg-migration-egress')" "3" "the rules an empty chain receives are tagged"

# close's check after the delete: a chain listing that fails there is an error, and close writes no close line
fresh
run "cmd_egress open"
log="$(egress_logs)"
echo 0 >"${T_STATE}/nft/lists"
echo 2 >"${T_STATE}/nft/fail-on-list"  # the delete's listing is the first; the check after it is the second
run "cmd_egress close"
t_expect_rc 1 "close fails when the chain cannot be listed after the delete"
t_expect_out "cannot list the forward chain" "the close failure names the listing"
t_expect_test "a failed close writes no close line" -z "$(grep '^close ' "${log}" || true)"

# the container's default route: one route, via forge-front, leaving from the address the window matches (issue 119).
# Forgejo's namespace is pid 4242 (tests/lib/macos-stubs.sh); fresh() gives it the front route on eth1 and the
# front address on eth1.
ROUTES="${T_STATE}/netns/4242/routes"
fresh
set_routes() { mkdir -p "${T_STATE}/netns/4242"; printf '%s\n' "$@" >"${ROUTES}"; }
set_routes "default via 10.4.1.1 dev eth0" "default via 10.4.2.1 dev eth1"
run "cmd_egress open"
t_expect_rc 1 "open refuses when a default route goes via forge-internal"
t_expect_out "default via 10.4.1.1 dev eth0" "the refusal names the route found"
t_expect_out "bin/services pin-routes" "the refusal names the fix"
t_expect_no_log "nft rule:" "a refused open inserts no rule"
t_expect_eq "$(egress_logs | wc -l | tr -d ' ')" "0" "a refused open writes no log"

fresh
set_routes "default via 10.4.1.1 dev eth0"
run "cmd_egress open"
t_expect_rc 1 "open refuses when the only default route goes via forge-internal"
t_expect_out "default via 10.4.1.1 dev eth0" "the refusal names that route"
t_expect_no_log "nft rule:" "a refused open inserts no rule when the only route is internal"

fresh
set_routes "default via 10.4.2.1 dev eth0" "default via 10.4.1.1 dev eth1"
run "cmd_egress open"
t_expect_rc 1 "open refuses when a second default route goes via forge-internal"
t_expect_no_log "nft rule:" "a refused open inserts no rule with two default routes"

fresh
set_routes "default via 10.4.2.1 dev eth1"
printf '10.4.2.99\n' >"${T_STATE}/netns/4242/addr-eth1"
run "cmd_egress open"
t_expect_rc 1 "open refuses when the front route's device does not carry the window's address"
t_expect_out "not 10.4.2.5" "the refusal names the address the window matches"
t_expect_no_log "nft rule:" "a refused open inserts no rule on an address mismatch"

fresh
set_routes "default via 10.4.2.1 dev eth0"
rm -f "${T_STATE}/netns/4242/addr-eth1"
printf '10.4.2.5\n' >"${T_STATE}/netns/4242/addr-eth0"
run "cmd_egress open"
t_expect_rc 0 "open succeeds when the one default route goes via forge-front from the window's address"
t_expect_test "the rules are inserted once the route is checked" -n "$(chain | grep -F 'ip saddr 10.4.2.5 ' || true)"

# =========================== migrate ===========================
# ready: the migrator account, an open window, and the migration's GitHub token file
ready() {
  fresh
  run "cmd_migration_account create"
  run "cmd_egress open"
  : >"${T_LOG}"
}
migrate() { run "cmd_migrate $1"; }
ARGS="--org ${ORG} --from vergil-project --token-file '${GHTOKEN}'"

ready
migrate "${ARGS}"
t_expect_rc 2 "migrate with no --repo exits 2"
t_expect_out "--repo" "the refusal names --repo"
t_expect_test "the usage error makes no call" -z "$(grep -E "${NOCALLS}" "${T_LOG}" || true)"
migrate "--from vergil-project --token-file '${GHTOKEN}' --repo a"
t_expect_rc 2 "migrate with no --org exits 2"
t_expect_out "--org" "the refusal names --org"
migrate "--org ${ORG} --token-file '${GHTOKEN}' --repo a"
t_expect_rc 2 "migrate with no --from exits 2"
t_expect_out "--from" "the refusal names --from"
migrate "--org ${ORG} --from vergil-project --repo a"
t_expect_rc 2 "migrate with no --token-file exits 2"
t_expect_out "--token-file" "the refusal names --token-file"
migrate "${ARGS} --repo a --repo a"
t_expect_rc 2 "a repository given twice is a usage error"
migrate "${ARGS} --repo 'bad name'"
t_expect_rc 2 "a repository that is not a plain name is a usage error"
for name in '.' '..' '' 'a/b' '.a/b' '-a' '_a' 'a+b'; do
  migrate "${ARGS} --repo '${name}'"
  t_expect_rc 2 "--repo '${name}' is refused as a repository name"
done
migrate "${ARGS} --bogus x --repo a"
t_expect_rc 2 "an unknown flag is a usage error"
t_expect_test "no usage error makes a call" -z "$(grep -E "${NOCALLS}" "${T_LOG}" || true)"

# a repository name may start with a dot (.github is on the plan's fixed list): every fixed name gets past the
# argument checking, so it is never exit 2
for name in .github docs packages vergil-actions vergil-claude-plugin vergil-containers vergil-fixture-python-app \
  vergil-fixture-python-lib vergil-fixture-rust-app vergil-fixture-rust-lib vergil-fixture-ts-app \
  vergil-fixture-ts-lib vergil-python vergil-services vergil-tooling vergil-vm; do
  ready
  migrate "${ARGS} --repo '${name}'"
  t_expect_test "--repo ${name} gets past argument checking" "${T_RC}" -ne 2
  t_expect_no_out "is not a repository name" "--repo ${name} is not refused as a name"
done

ready
chmod 0644 "${GHTOKEN}"
migrate "${ARGS} --repo a"
t_expect_rc 1 "migrate refuses a token file that is mode 0644"
t_expect_out "0600" "the refusal names the mode"
t_expect_eq "$(logged 'POST /repos/migrate' | wc -l | tr -d ' ')" "0" "a 0644 token file sends nothing"
chmod 0600 "${GHTOKEN}"
migrate "${ARGS} --repo a"
t_expect_rc 0 "migrate succeeds with a 0600 token file"
t_expect_no_out "${GHSECRET}" "the token is not in the output"

ready
run "cmd_egress close"
: >"${T_LOG}"
migrate "${ARGS} --repo a"
t_expect_rc 1 "migrate refuses while the window is closed"
t_expect_out "egress open" "the refusal names egress open"
t_expect_eq "$(logged 'POST /repos/migrate' | wc -l | tr -d ' ')" "0" "a closed window sends nothing"

ready
mkdir -p "${S}/repo-vis/${ORG}"
echo 'private=false' >"${S}/repo-vis/${ORG}/b"
migrate "${ARGS} --repo a --repo b"
t_expect_rc 1 "migrate refuses a repository that exists in the org"
t_expect_out "${ORG}/b" "the refusal names it"
t_expect_eq "$(logged 'POST /repos/migrate' | wc -l | tr -d ' ')" "0" "nothing is migrated when one repository exists"

ready
rm -f "${MTOKEN}"
migrate "${ARGS} --repo a"
t_expect_rc 1 "migrate refuses with no migrator token"

# a full run: two repositories, the plan's body, as migrator, with no listing call
ready
migrate "${ARGS} --repo vergil-actions --repo packages"
t_expect_rc 0 "migrate migrates two repositories"
posts="$(logged 'POST /repos/migrate')"
t_expect_eq "$(printf '%s\n' "${posts}" | grep -c .)" "2" "migrate makes exactly two migration calls"
t_expect_test "each call is made as migrator" "$(printf '%s\n' "${posts}" | grep -c 'as=migrator')" = 2
first="$(printf '%s\n' "${posts}" | head -n 1)"
for want in '"clone_addr":"https://github.com/vergil-project/vergil-actions"' '"service":"github"' '"repo_name":"vergil-actions"' \
  "\"repo_owner\":\"${ORG}\"" '"mirror":false' '"private":false' '"issues":true' '"labels":true' '"milestones":true' \
  '"pull_requests":true' '"releases":true' '"wiki":true'; do
  t_expect_test "the request carries ${want}" -n "$(grep -F -- "${want}" <<<"${first}" || true)"
done
t_expect_test "the second call is the second repository" -n "$(printf '%s\n' "${posts}" | tail -n 1 | grep -F '"repo_name":"packages"' || true)"
t_expect_eq "$(cat "${S}/migrate-token")" "${GHSECRET}" "the forge was sent the GitHub token"
t_expect_eq "$(grep -cE 'GET /(orgs|user|users)/[^ ]*repos|GET /orgs/vergil-project ' "${T_LOG}" || true)" "0" "no call lists an org's repositories"
t_expect_out "migrated ${ORG}/vergil-actions" "the run names each repository"
t_expect_test "the run prints start and end for each repository" "$(grep -c 'start .* end .* seconds' <<<"${T_OUT}")" = 2
t_expect_out "total:" "the run prints a total"
t_expect_no_out "${GHSECRET}" "the token is not in the output"
t_expect_no_log "${GHSECRET}" "the token is not in any logged call"
t_expect_no_log "LEAK" "no secret reached an argument or the environment"
t_expect_test "the token is in no file the run wrote" -z "$(grep -rlF -- "${GHSECRET}" "${HOME}" "${T_VM}" 2>/dev/null || true)"

# the finished task row is deleted when there is one, and nothing is deleted when there is none
ready
echo 4 >"${S}/task-after-migrate"
migrate "${ARGS} --repo a"
t_expect_rc 0 "migrate succeeds when a finished task row is left"
t_expect_eq "$(cat "${S}/db/task")" "" "migrate deleted the finished task row"
t_expect_test "the delete names the row's id and finished states only" -n "$(logged 'DELETE FROM task' | grep -F 'status NOT IN (0, 1)' || true)"
ready
migrate "${ARGS} --repo a"
t_expect_rc 0 "migrate succeeds when no task row is left"
t_expect_eq "$(grep -c 'DELETE FROM task' "${T_LOG}" || true)" "0" "with no row, migrate deletes nothing"

# a running task is never deleted, and migrate stops
ready
echo 1 >"${S}/task-after-migrate"
migrate "${ARGS} --repo a --repo b"
t_expect_rc 1 "migrate stops on a migration task that is still running"
t_expect_out "running" "the stop says the task is running"
t_expect_eq "$(grep -c 'DELETE FROM task' "${T_LOG}" || true)" "0" "a running task is not deleted"
t_expect_eq "$(cat "${S}/db/task" | wc -l | tr -d ' ')" "1" "the running task's row is still there"
t_expect_eq "$(logged 'POST /repos/migrate' | wc -l | tr -d ' ')" "1" "the next repository is not started"

# a failed migration stops the run
ready
touch "${S}/migrate-fail"
migrate "${ARGS} --repo a --repo b"
t_expect_rc 1 "migrate stops on a failed migration"
t_expect_eq "$(logged 'POST /repos/migrate' | wc -l | tr -d ' ')" "1" "the repositories after a failure are not started"

# the check after the clean-up fails the run when the token is still in the database
ready
printf 'COPY public.repository (id, name, original_url) FROM stdin;\n7\ta\thttps://x:%s@github.com/o/a\n\\.\n' "${GHSECRET}" >"${S}/db/dump"
migrate "${ARGS} --repo a"
t_expect_rc 1 "migrate fails when the token is found in the database after the clean-up"
t_expect_out "public.repository" "the failure names the table"
t_expect_no_out "${GHSECRET}" "the failure does not print the token"

# --- following a migration to its end: the request may time out, and the repository's status decides ---
# the wait's sleeps advance SECONDS instead of sleeping, so a run that waits for hours takes no time
FAST='_migrate_sleep() { SECONDS=$((SECONDS + $1)); }'
POSTS() { logged 'POST /repos/migrate' | wc -l | tr -d ' '; }

# the request times out, the repository is still importing, and it reaches status 0: the run goes on to the next
ready
touch "${S}/migrate-timeout"
echo 4 >"${S}/task-after-migrate"
printf '%s\n' '1|10|2|30' '1|20|4|60' '0|30|5|90' >"${S}/db/progress-a"
run "${FAST}; cmd_migrate ${ARGS} --repo a --repo b"
t_expect_rc 0 "a request that times out is followed to status 0, and the run goes on"
t_expect_out "curl: (28)" "the request is shown to have timed out"
t_expect_out "the request did not end in a created repository (see the error above)" "the run says the request did not end in a created repository"
t_expect_out "waiting on ${ORG}/a: status 1 (being migrated), 10 issues, 2 pull requests, 30 comments, " "the first progress line has the counts"
t_expect_out "waiting on ${ORG}/a: status 1 (being migrated), 20 issues, 4 pull requests, 60 comments, " "the second progress line has the counts"
t_expect_test "each progress line has the elapsed seconds" -n "$(grep -E "waiting on ${ORG}/a: .* [0-9]+s elapsed" <<<"${T_OUT}" || true)"
t_expect_out "followed ${ORG}/a to status 0 (ready)" "the repository is followed to status 0"
t_expect_eq "$(POSTS)" "2" "the next repository is started after the first is done"
t_expect_out "migrated ${ORG}/a:" "the run names the finished repository"
t_expect_out "migrated ${ORG}/b:" "the run goes on to the next repository"
t_expect_test "each repository's task row is deleted once it is done" "$(grep -c 'deleted the finished migration task row' <<<"${T_OUT}")" = 2
t_expect_eq "$(cat "${S}/db/task")" "" "the finished task rows are deleted"
t_expect_no_out "${GHSECRET}" "the token is not in the output of a followed run"
t_expect_no_log "${GHSECRET}" "the token is not in any logged call of a followed run"

# a status that is neither ready nor being migrated fails the run, naming the repository and the status
ready
touch "${S}/migrate-timeout"
printf '%s\n' '3|10|2|30' >"${S}/db/progress-a"
run "${FAST}; cmd_migrate ${ARGS} --repo a --repo b"
t_expect_rc 1 "a repository that reaches status 3 fails the run"
t_expect_out "${ORG}/a" "the failure names the repository"
t_expect_out "status 3" "the failure names the status"
t_expect_out "broken" "the failure names the status by Forgejo's name"
t_expect_eq "$(POSTS)" "1" "the next repository is not started after status 3"

ready
touch "${S}/migrate-timeout"
printf '%s\n' '2|10|2|30' >"${S}/db/progress-a"
run "${FAST}; cmd_migrate ${ARGS} --repo a --repo b"
t_expect_rc 1 "a repository that reaches status 2 fails the run"
t_expect_out "status 2" "the failure names the status"
t_expect_out "pending transfer" "the failure names the status by Forgejo's name"
t_expect_eq "$(POSTS)" "1" "the next repository is not started after status 2"

# a repository whose counts never move is stalled: the run fails, naming it, and starts no next repository
ready
touch "${S}/migrate-timeout"
printf '%s\n' '1|10|2|30' >"${S}/db/progress-a"
run "${FAST}; cmd_migrate ${ARGS} --repo a --repo b"
t_expect_rc 1 "a stalled repository fails the run"
t_expect_out "${ORG}/a is stalled" "the failure names the stalled repository"
t_expect_out "7200 seconds" "the failure names the stall window"
t_expect_out "waiting on ${ORG}/a" "the progress lines are printed while it stalls"
t_expect_eq "$(POSTS)" "1" "the next repository is not started after a stall"

# the overall limit: counts that keep moving never reach status 0, so the wait ends at --max-wait, naming the limit
ready
printf '%s\n' '1|10|2|30' '1|11|2|31' '1|12|2|32' '1|13|2|33' '1|14|2|34' '1|15|2|35' '1|16|2|36' >"${S}/db/progress-a"
run "${FAST}; cmd_migrate ${ARGS} --repo a --max-wait 600"
t_expect_rc 1 "the overall limit fails the wait"
t_expect_out "did not finish within 600 seconds" "the failure names the limit"
t_expect_out "--max-wait or MIGRATE_MAX_WAIT" "the failure says how to raise the limit"
t_expect_out "${ORG}/a" "the failure names the repository"
t_expect_eq "$(POSTS)" "1" "the limit stops the run before the next repository"

ready
printf '%s\n' '1|10|2|30' '1|11|2|31' '1|12|2|32' '1|13|2|33' '1|14|2|34' '1|15|2|35' '1|16|2|36' >"${S}/db/progress-a"
run "MIGRATE_MAX_WAIT=600; ${FAST}; cmd_migrate ${ARGS} --repo a"
t_expect_rc 1 "MIGRATE_MAX_WAIT sets the same limit"
t_expect_out "did not finish within 600 seconds" "the failure names the environment's limit"

# the request times out before the forge makes the repository: the forge has no such repository, so nothing starts
ready
touch "${S}/migrate-timeout-none"
run "${FAST}; cmd_migrate ${ARGS} --repo a --repo b"
t_expect_rc 1 "a timeout with no repository on the forge fails the run"
t_expect_out "the forge has no repository ${ORG}/a, so the migration did not start" "the failure says the migration did not start"
t_expect_eq "$(POSTS)" "1" "the next repository is not started"

# the bounds are positive whole numbers, checked before anything is sent
for bad in 0 abc -5; do
  ready
  migrate "${ARGS} --repo a --max-wait ${bad}"
  t_expect_rc 2 "--max-wait ${bad} is a usage error"
  t_expect_eq "$(POSTS)" "0" "--max-wait ${bad} sends nothing"
done
ready
migrate "${ARGS} --repo a --max-wait 5 --max-wait 6"
t_expect_rc 2 "--max-wait given twice is a usage error"
t_expect_out "given once" "the refusal says it is given once"
ready
migrate "${ARGS} --repo a --max-wait"
t_expect_rc 2 "--max-wait with no value is a usage error"
ready
run "MIGRATE_POLL_INTERVAL=0; cmd_migrate ${ARGS} --repo a"
t_expect_rc 2 "a MIGRATE_POLL_INTERVAL of 0 is a usage error"
t_expect_out "MIGRATE_POLL_INTERVAL" "the refusal names the variable"
t_expect_eq "$(POSTS)" "0" "a bad poll interval sends nothing"
ready
run "MIGRATE_MAX_WAIT=soon; cmd_migrate ${ARGS} --repo a"
t_expect_rc 2 "a MIGRATE_MAX_WAIT that is not a number is a usage error"
t_expect_eq "$(POSTS)" "0" "a bad maximum wait sends nothing"

# =========================== migrate-token-check ===========================
CHECK="cmd_migrate_token_check --token-file '${GHTOKEN}'"
fresh
run "${CHECK}"
t_expect_rc 0 "token check passes on a clean database"
t_expect_no_log "LEAK" "the check puts no secret in an argument or the environment"

run "cmd_migrate_token_check"
t_expect_rc 2 "token check without --token-file exits 2"
t_expect_out "--token-file" "the refusal names the flag"
chmod 0644 "${GHTOKEN}"
run "${CHECK}"
t_expect_rc 1 "token check refuses a token file that is mode 0644"
chmod 0600 "${GHTOKEN}"

printf '12|0|4|%s|a\n' "${ORG}" >"${S}/db/task"
run "${CHECK}"
t_expect_rc 1 "token check fails while a migration task row is left"
t_expect_out "task" "the failure names the task table"
t_expect_out "12" "the failure names the row"
: >"${S}/db/task"

printf 'COPY public.task (id, doer_id, payload_content) FROM stdin;\n3\t1\t{"auth_token_encrypted":"x"}\n\\.\nCOPY public.repository (id, name, note) FROM stdin;\n7\tb\tkept %s here\n\\.\n' "${GHSECRET}" >"${S}/db/dump"
run "${CHECK}"
t_expect_rc 1 "token check fails when the token's text is in the database"
t_expect_out "public.repository" "the failure names the table"
t_expect_out "7" "the failure names the row"
t_expect_no_out "${GHSECRET}" "the failure does not print the token"
t_expect_no_log "${GHSECRET}" "no call carries the token"
t_expect_test "the dump is read by pg_dump in the postgres container" -n "$(grep -F 'pg_dump' "${T_LOG}" || true)"
rm -f "${S}/db/dump"

echo '7|ten' >"${S}/db/repo-url-cred"
run "${CHECK}"
t_expect_rc 1 "token check fails when a repository's stored clone URL holds a credential"
t_expect_out "repository" "the failure names the repository"
rm -f "${S}/db/repo-url-cred"

touch "${S}/db/dump-fail"
run "${CHECK}"
t_expect_rc 1 "token check fails when the dump cannot be read, never passing"
rm -f "${S}/db/dump-fail"
run "${CHECK}"
t_expect_rc 0 "token check passes again once the database is clean"

t_summary

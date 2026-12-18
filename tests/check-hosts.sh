#!/usr/bin/env bash
# tests/check-hosts.sh - the hosts and origin files, the Mac's /etc/hosts check, the
# address check, forward_check and what `up` does with them (plan task 2; Review focus
# 1, 6 and 19). limactl, lsof and nerdctl are stubs.
# shellcheck disable=SC2016,SC2088 # a literal ~ is what identities.toml holds; single quotes keep $(...) inert
set -uo pipefail
# shellcheck source=/dev/null
source "$(dirname "$0")/lib/macos-stubs.sh"

t_init
t_setup_services

SVC="${T_ROOT}/bin/services"
LIBS="${T_LIBS}"
ETC="${T_ETC_HOSTS}"
DISKDIR="${HOME}/.lima/_disks/services-data"
OUT_HOSTS="${HOME}/.config/vergil/services-hosts"
OUT_ORIGIN="${HOME}/.config/vergil/services-forge-origin"

# --- hosts_write ---
t_run "${LIBS}; hosts_write 192.0.2.10"
t_expect_rc 0 "hosts_write succeeds"
t_expect_eq "$(cat "${OUT_HOSTS}")" "192.0.2.10 forge.home.arpa" "services-hosts is exactly one line, address and name"
t_expect_eq "$(wc -l <"${OUT_HOSTS}" | tr -d ' ')" "1" "services-hosts has one line"
t_expect_eq "$(cat "${OUT_ORIGIN}")" "http://forge.home.arpa:3300/" "services-forge-origin is the forge's one origin"
t_expect_eq "$(stat -f %Lp "${OUT_HOSTS}")" "644" "services-hosts is mode 0644"
t_expect_eq "$(stat -f %Lp "${OUT_ORIGIN}")" "644" "services-forge-origin is mode 0644"
t_write_config "FORGE_PORT=4400"
t_run "${LIBS}; hosts_write 192.0.2.10"
t_expect_eq "$(cat "${OUT_ORIGIN}")" "http://forge.home.arpa:4400/" "the origin carries a configured FORGE_PORT"
t_write_config "FORGE_PORT=3300"

# --- hosts_check: the Mac maps the name to 127.0.0.1 and nothing else (Review focus 1) ---
printf '127.0.0.1 localhost\n192.0.2.11 forge.home.arpa\n' >"${ETC}"
t_run "${LIBS}; hosts_check"
t_expect_rc 1 "hosts_check refuses a name mapped to another address"
t_expect_out "192.0.2.11" "hosts_check names what it found"
printf '127.0.0.1 localhost\n127.0.0.1 forge.home.arpa\n' >"${ETC}"
t_run "${LIBS}; hosts_check"
t_expect_rc 0 "hosts_check passes when the name maps to 127.0.0.1"
printf '127.0.0.1 localhost forge.home.arpa\n' >"${ETC}"
t_run "${LIBS}; hosts_check"
t_expect_rc 0 "hosts_check passes when the name is an alias on a 127.0.0.1 line"
printf '127.0.0.1 forge.home.arpa\n192.0.2.11 forge.home.arpa\n' >"${ETC}"
t_run "${LIBS}; hosts_check"
t_expect_rc 1 "hosts_check refuses a second mapping of the name"
printf '127.0.0.1 localhost\n' >"${ETC}"
t_run "${LIBS}; hosts_check"
t_expect_rc 1 "hosts_check refuses an /etc/hosts with no line for the name"
t_expect_out "127.0.0.1 forge.home.arpa" "the refusal says which line to add"
printf '# 192.0.2.11 forge.home.arpa\n127.0.0.1 forge.home.arpa # the forge\n' >"${ETC}"
t_run "${LIBS}; hosts_check"
t_expect_rc 0 "hosts_check ignores comments"
printf '127.0.0.1 forge.home.arpa\n' >"${ETC}"

# --- forward_check (Review focus 19) ---
t_instances services Running services-data
printf 'p%s\ncjlimactl\n' "${T_HA_PID}" >"${T_STATE}/lsof.out"
t_run "${LIBS}; forward_check"
t_expect_rc 0 "forward_check passes when the one listener is the VM's host agent"
printf 'p%s\ncjlimactl\np%s\ncjlimactl\n' "${T_HA_PID}" "${T_HA_PID}" >"${T_STATE}/lsof.out"
t_run "${LIBS}; forward_check"
t_expect_rc 0 "forward_check counts a process once, whatever its number of sockets"
printf "p7777\ncnode\n" >"${T_STATE}/lsof.out"
t_run "${LIBS}; forward_check"
t_expect_rc 1 "forward_check exits 1 when the listener is another process"
t_expect_out "node" "forward_check names the process"
t_expect_out "7777" "forward_check names its PID"
printf 'p%s\ncjlimactl\np7777\ncnode\n' "${T_HA_PID}" >"${T_STATE}/lsof.out"
t_run "${LIBS}; forward_check"
t_expect_rc 1 "forward_check exits 1 when there are two listeners"
: >"${T_STATE}/lsof.out"
t_run "${LIBS}; forward_check"
t_expect_rc 1 "forward_check exits 1 when there is no listener"

# --- _ha_pid: the host agent's PID from hostAgentPID; loud failures otherwise ---
printf 'p%s\ncjlimactl\n' "${T_HA_PID}" >"${T_STATE}/lsof.out"
t_instances services Running services-data
t_run "${LIBS}; _ha_pid"
t_expect_rc 0 "_ha_pid succeeds with a live hostAgentPID"
t_expect_eq "${T_OUT}" "${T_HA_PID}" "_ha_pid prints the hostAgentPID"
sleep 0 &
DEAD_PID=$!
wait "${DEAD_PID}"
cases=(
  "hostAgentPID missing|printf '{\"name\":\"services\",\"status\":\"Running\",\"dir\":\"%s/.lima/services\",\"config\":{\"additionalDisks\":[]}}\\n' \"\${HOME}\" >\"\${T_STATE}/instances.json\"|reports no hostAgentPID"
  "hostAgentPID zero|t_instance_record services Running services-data '' 0 >\"\${T_STATE}/instances.json\"|not a positive integer"
  "hostAgentPID not an integer|t_instance_record services Running services-data '' '\"abc\"' >\"\${T_STATE}/instances.json\"|not a positive integer"
  "hostAgentPID a fraction|t_instance_record services Running services-data '' 1.5 >\"\${T_STATE}/instances.json\"|not a positive integer"
  "hostAgentPID of a dead process|t_instance_record services Running services-data '' ${DEAD_PID} >\"\${T_STATE}/instances.json\"|not a live process"
  "no such instance|t_instance_record other Running '' >\"\${T_STATE}/instances.json\"|lists no services instance"
  "the old instanceDir shape only|printf '{\"name\":\"services\",\"status\":\"Running\",\"instanceDir\":\"%s/.lima/services\",\"config\":{\"additionalDisks\":[]}}\\n' \"\${HOME}\" >\"\${T_STATE}/instances.json\"; printf '%s\\n' \"\${T_HA_PID}\" >\"\${HOME}/.lima/services/ha.pid\" # lima-keys: old-shape fixture|reports no hostAgentPID"
)
for entry in "${cases[@]}"; do
  IFS='|' read -r label setup want <<<"${entry}"
  eval "${setup}"
  t_run "${LIBS}; _ha_pid 2>/dev/null"
  t_expect_rc 1 "_ha_pid exits 1 when ${label}"
  t_expect_eq "${T_OUT}" "" "_ha_pid prints nothing on stdout when ${label}"
  t_run "${LIBS}; _ha_pid"
  t_expect_out "${want}" "_ha_pid names the problem when ${label}"
  t_run "${LIBS}; forward_check"
  t_expect_rc 1 "forward_check exits 1 when ${label}"
done
t_instances services Running services-data
printf 'p%s\ncjlimactl\n' "${T_HA_PID}" >"${T_STATE}/lsof.out"

# --- up (Review focus 1, 6 and 19) ---
reset_up() {
  : >"${T_LOG}"
  : >"${T_STATE}/disks.json"
  t_disk services-data
  echo "${DISKDIR}" >"${T_STATE}/excluded"
  rm -rf "${HOME}/.config/vergil-services/lifecycle.lock" "${OUT_HOSTS}" "${OUT_ORIGIN}" "${T_STATE}/appini"
  t_run "${LIBS}; active_disk_set services-data"
  t_instances services Stopped services-data
  printf 'p%s\ncjlimactl\n' "${T_HA_PID}" >"${T_STATE}/lsof.out"
  echo 192.168.104.1 >"${T_STATE}/vm_address"
  printf '127.0.0.1 forge.home.arpa\n' >"${ETC}"
  t_write_config "FORGE_PORT=3300"
}

reset_up
echo 192.0.2.12 >"${T_STATE}/vm_address"
t_write_config "SERVICES_ADDRESS=192.0.2.10"
t_run "'${SVC}' up"
t_expect_rc 1 "up exits 1 when the VM's address is not SERVICES_ADDRESS"
t_expect_out "192.0.2.12" "up names the address the VM has"
t_expect_out "192.0.2.10" "up names the address it expected"
t_expect_test "up writes no services-hosts on an address mismatch" ! -e "${OUT_HOSTS}"

reset_up
printf '127.0.0.1 localhost\n192.0.2.11 forge.home.arpa\n' >"${ETC}"
t_run "'${SVC}' up"
t_expect_rc 1 "up exits 1 when the Mac's /etc/hosts maps the name elsewhere"
t_expect_out "192.0.2.11" "up names the wrong mapping"

reset_up
t_run "'${SVC}' up"
t_expect_rc 0 "up on a data disk with no app.ini starts the VM and succeeds"
t_expect_log "limactl start" "up starts the VM"
t_expect_out "bootstrap" "up says bootstrap comes next"
t_expect_eq "$(cat "${OUT_HOSTS}")" "192.168.104.1 forge.home.arpa" "up writes services-hosts with the VM's address"
t_expect_eq "$(cat "${OUT_ORIGIN}")" "http://forge.home.arpa:3300/" "up writes the forge's origin"
t_run "source '${SVC}'; forgejo_stack_up() { echo STACK-UP; }; forgejo_stack_down() { echo STACK-DOWN; }; runner_up() { echo RUNNER-UP; }; runner_down() { :; }; main up"
t_expect_no_out "STACK-UP" "up starts no stack while the data disk holds no app.ini"

reset_up
touch "${T_STATE}/appini"
t_run "source '${SVC}'; forgejo_stack_up() { echo STACK-UP; }; forgejo_stack_down() { echo STACK-DOWN; }; runner_up() { echo RUNNER-UP; }; runner_down() { :; }; main up"
t_expect_rc 0 "up with data and the right listener succeeds"
t_expect_out "STACK-UP" "up starts the stack once the data exists"
t_expect_no_out "STACK-DOWN" "up leaves the stack running when the forge's port is the VM's own"

reset_up
touch "${T_STATE}/appini"
printf "p7777\ncnode\n" >"${T_STATE}/lsof.out"
t_run "source '${SVC}'; forgejo_stack_up() { echo STACK-UP; }; forgejo_stack_down() { echo STACK-DOWN; }; runner_up() { echo RUNNER-UP; }; runner_down() { :; }; main up"
t_expect_rc 1 "up exits 1 when a foreign process holds the forge's port"
t_expect_out "another process holds the forge's port" "up says another process holds the forge's port"
t_expect_out "node" "up names the process"
t_expect_out "STACK-DOWN" "up stops the stack it started"

# --- status: the subnets and container addresses D1 records for V1 and V2 ---
reset_up
touch "${T_STATE}/appini"
t_instances services Running services-data
echo abc123 >"${T_STATE}/ps"
echo '[{"Name":"forgejo_forge-internal","IPAM":{"Config":[{"Subnet":"10.4.1.0/24"}]}},{"Name":"forgejo_forge-front","IPAM":{"Config":[{"Subnet":"10.4.2.0/24","Gateway":"10.4.2.1"}]}}]' >"${T_STATE}/network-inspect.json"
echo '[{"Name":"/forgejo","NetworkSettings":{"Networks":{"forge-internal":{"IPAddress":"10.4.1.3"}}}}]' >"${T_STATE}/inspect.json"
t_run "'${SVC}' status"
t_expect_rc 0 "status of a running VM with its stack exits 0"
t_expect_out "network forgejo_forge-internal subnet 10.4.1.0/24" "status prints each container network's subnet"
t_expect_out "container forgejo address 10.4.1.3 on forge-internal" "status prints each service container's address"
printf 'bridge\nforgejo_forge-front\nforgejo_forge-internal\nhost\nnone\n' >"${T_STATE}/networks"
t_run "'${SVC}' status"
t_expect_rc 0 "status accepts exactly the expected networks, host and none included"
printf 'bridge\nforgejo_forge-front\nforgejo_forge-internal\nhost\nnone\npodman\n' >"${T_STATE}/networks"
t_run "'${SVC}' status"
t_expect_rc 1 "status exits 1 when nerdctl lists a network that is not expected"
t_expect_out "unexpected network: podman" "status names the unexpected network"
printf 'bridge\nforgejo_forge-front\nforgejo_forge-internal\nhost\nnone\nbridge0\n' >"${T_STATE}/networks"
t_run "'${SVC}' status"
t_expect_rc 1 "status exits 1 for a lone extra network when host and none are present"
t_expect_out "unexpected network: bridge0" "status names the lone extra network"
# a live forge network on a subnet other than the defined one: status exits 1 and names both values
echo '[{"Name":"forgejo_forge-internal","IPAM":{"Config":[{"Subnet":"10.4.9.0/24"}]}},{"Name":"forgejo_forge-front","IPAM":{"Config":[{"Subnet":"10.4.2.0/24","Gateway":"10.4.2.1"}]}}]' >"${T_STATE}/network-inspect.json"
printf 'bridge\nforgejo_forge-front\nforgejo_forge-internal\nhost\nnone\n' >"${T_STATE}/networks"
t_run "'${SVC}' status"
t_expect_rc 1 "status exits 1 when the live forge-internal subnet is not FORGE_INTERNAL_NET"
t_expect_out "10.4.9.0/24" "status names the live subnet"
t_expect_out "10.4.1.0/24" "status names the defined subnet"
echo '[{"Name":"forgejo_forge-internal","IPAM":{"Config":[{"Subnet":"10.4.1.0/24"}]}},{"Name":"forgejo_forge-front","IPAM":{"Config":[{"Subnet":"10.4.2.0/24","Gateway":"10.4.2.1"}]}}]' >"${T_STATE}/network-inspect.json"
rm -f "${T_STATE}/networks"
printf "p7777\ncnode\n" >"${T_STATE}/lsof.out"
t_run "'${SVC}' status"
t_expect_rc 1 "status exits 1 when a foreign process holds the forge's port"
t_expect_out "another process holds the forge's port" "status names the foreign listener"

# --- status: the service states and the guest's MAC (#51) ---
# status_healthy: the stack up and every state it reads healthy: both containers running, the
# health endpoint passing, the runner active, the hosts line right, the guest MAC known.
status_healthy() {
  reset_up
  touch "${T_STATE}/appini"
  t_instances services Running services-data
  echo abc123 >"${T_STATE}/ps"
  echo '[{"Name":"forgejo_forge-internal","IPAM":{"Config":[{"Subnet":"10.4.1.0/24"}]}},{"Name":"forgejo_forge-front","IPAM":{"Config":[{"Subnet":"10.4.2.0/24","Gateway":"10.4.2.1"}]}}]' >"${T_STATE}/network-inspect.json"
  echo '[{"Name":"/forgejo","NetworkSettings":{"Networks":{"forge-internal":{"IPAddress":"10.4.1.3"}}}}]' >"${T_STATE}/inspect.json"
  rm -f "${T_STATE}/networks" "${T_STATE}/containers" "${T_STATE}"/state-*.json "${T_STATE}/healthz.json" \
    "${T_STATE}/healthz.fail" "${T_STATE}/runner_state" "${T_STATE}/ip_fail" \
    "${T_STATE}/runner_name" "${T_STATE}/runner_rows" "${T_STATE}/psql_fail" \
    "${T_STATE}/runner_labels" "${T_STATE}/runner_label_rows"
  echo 52:55:55:a1:b2:c3 >"${T_STATE}/guest_mac"
}
status_healthy
t_run "'${SVC}' status"
t_expect_rc 0 "status of a healthy stack exits 0"
t_expect_out "service forgejo: running, database pass" "status prints forgejo running with the database check passing"
t_expect_out "service postgres: running" "status prints postgres running"
t_expect_out "service runner: active (forgejo-runner.service)" "status prints the runner active"
t_expect_out "hosts: forge.home.arpa resolves to 127.0.0.1" "status prints the hosts check passing"
t_expect_out "guest mac: 52:55:55:a1:b2:c3 (eth0, read in the VM)" "status prints the guest's eth0 MAC read in the VM"
t_expect_out "runner name: services-runner" "status prints the runner name the forge stores"
t_expect_out 'runner labels: ["debian","node"]' "status prints the runner labels the forge stores"
t_expect_no_out "is not running" "a healthy stack names no service as down"
t_expect_no_out "is not active" "a healthy stack names no runner as inactive"
t_expect_no_out "not JSON" "a healthy stack reads the health endpoint"

status_healthy
echo runner >"${T_STATE}/runner_rows"
t_run "'${SVC}' status"
t_expect_rc 1 "status exits 1 when the forge stores the runner under another name"
t_expect_out "services-runner" "status names the runner name it expects"
t_expect_out "stores the runner as 'runner'" "status names the name the forge stores"
t_expect_no_out "runner name: services-runner" "status prints no runner name line for a wrong stored name"

status_healthy
echo '["debian:docker://docker.io/library/debian:bookworm"]' >"${T_STATE}/runner_label_rows"
t_run "'${SVC}' status"
t_expect_rc 1 "status exits 1 when the forge stores the runner's labels as the image form"
t_expect_out 'not ["debian","node"]' "status names the labels it expects"
t_expect_out "debian:docker://docker.io/library/debian:bookworm" "status names the labels the forge stores"
t_expect_no_out 'runner labels: ["debian","node"]' "status prints no runner labels line for wrong stored labels"

status_healthy
echo '[{"State":{"Running":false,"Status":"exited"}}]' >"${T_STATE}/state-forgejo.json"
t_run "'${SVC}' status"
t_expect_rc 1 "status exits 1 when forgejo's container is not running"
t_expect_out "services: forgejo is not running" "status names forgejo when its container is not running"
t_expect_no_out "service forgejo: running" "status prints no running line for a forgejo that is down"
t_expect_no_out "services: postgres" "status names only the down service, not postgres"
t_expect_no_out "services: forgejo-runner" "status names only the down service, not the runner"

status_healthy
echo '[{"State":{"Running":false,"Status":"exited"}}]' >"${T_STATE}/state-postgres.json"
t_run "'${SVC}' status"
t_expect_rc 1 "status exits 1 when postgres's container is not running"
t_expect_out "services: postgres is not running" "status names postgres when its container is not running"
t_expect_no_out "service postgres: running" "status prints no running line for a postgres that is down"
t_expect_no_out "services: forgejo" "status names only the down service, not forgejo"

status_healthy
echo forgejo >"${T_STATE}/containers"
t_run "'${SVC}' status"
t_expect_rc 1 "status exits 1 when postgres has no container at all"
t_expect_out "services: postgres is not running" "a missing postgres container is named as down, not as a tool error"

status_healthy
echo 'inactive' >"${T_STATE}/runner_state"
t_run "'${SVC}' status"
t_expect_rc 1 "status exits 1 when the runner unit is not active"
t_expect_out "services: forgejo-runner.service is inactive, not active" "status names the runner unit and its state"
t_expect_no_out "service runner: active" "status prints no active line for a runner that is down"

status_healthy
echo '{"status":"pass","checks":{"database:ping":[{"status":"fail"}]}}' >"${T_STATE}/healthz.json"
t_run "'${SVC}' status"
t_expect_rc 1 "status exits 1 when the database check does not pass"
t_expect_out "services: forgejo's health check does not pass the database check" "status says the database check does not pass"
t_expect_out "database:ping" "status names the database check"
t_expect_no_out "service forgejo: running" "status prints no running line for a database check that fails"

status_healthy
echo '{"status":"fail","checks":{"database:ping":[{"status":"pass"}]}}' >"${T_STATE}/healthz.json"
t_run "'${SVC}' status"
t_expect_rc 1 "status exits 1 when the top-level health status is not pass"
t_expect_out "top-level status is 'fail'" "status names the top-level status it saw"

status_healthy
echo '{"status":"pass","checks":{"cache:ping":[{"status":"pass"}]}}' >"${T_STATE}/healthz.json"
t_run "'${SVC}' status"
t_expect_rc 1 "status exits 1 when the health reply has no database check"
t_expect_out "no database check in the reply" "status says the database check is missing"
t_expect_out "cache:ping" "status shows the checks it did see"

status_healthy
echo '{"status":"pass","checks":{"database:ping":[]}}' >"${T_STATE}/healthz.json"
t_run "'${SVC}' status"
t_expect_rc 1 "status exits 1 when the database check lists no entry"
t_expect_out "database:ping" "status names the empty database check"

status_healthy
echo 'the forge is starting' >"${T_STATE}/healthz.json"
t_run "'${SVC}' status"
t_expect_rc 1 "status exits 1 when the health reply is not JSON"
t_expect_out "not JSON" "status says the health reply is not JSON"
t_expect_out "the forge is starting" "status shows what the health reply said"

status_healthy
touch "${T_STATE}/healthz.fail"
t_run "'${SVC}' status"
t_expect_rc 1 "status exits 1 when the health endpoint cannot be read"
t_expect_out "forgejo's health endpoint could not be read" "status says the health endpoint could not be read"

status_healthy
echo '127.0.0.1 localhost
192.0.2.11 forge.home.arpa' >"${ETC}"
t_run "'${SVC}' status"
t_expect_rc 1 "status exits 1 when the hosts check fails"
t_expect_out "maps forge.home.arpa to 192.0.2.11" "status reports the hosts check's own error"
t_expect_no_out "hosts: forge.home.arpa resolves" "status prints no hosts line when the hosts check fails"

status_healthy
echo 'not-a-mac' >"${T_STATE}/guest_mac"
t_run "'${SVC}' status"
t_expect_rc 1 "status exits 1 when the guest's MAC is malformed"
t_expect_out "not six lowercase hex pairs" "status names the malformed MAC"
echo 52:55:55:A1:B2:C3 >"${T_STATE}/guest_mac"
t_run "'${SVC}' status"
t_expect_rc 1 "status exits 1 when the guest's MAC is not lowercase"
t_expect_out "52:55:55:A1:B2:C3" "status shows the MAC it read"
touch "${T_STATE}/ip_fail"
t_run "'${SVC}' status"
t_expect_rc 1 "status exits 1 when the guest's MAC cannot be read"
t_expect_out "cannot read the eth0 MAC" "status says the MAC could not be read"

status_healthy
rm -f "${T_STATE}/appini"
t_run "'${SVC}' status"
t_expect_no_out "service forgejo:" "status prints no service state before the data disk is bootstrapped"
t_expect_out "stack: no /srv/services/forgejo/conf/app.ini yet" "status says the stack is not yet set up"

status_healthy
t_instances services Stopped services-data
t_run "'${SVC}' status"
t_expect_no_out "guest mac:" "status prints no guest MAC while the VM is stopped"

t_summary

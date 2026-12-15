#!/usr/bin/env bash
# tests/check-runner.sh - the runner, its isolated job runtime and its fixed registration
# (plan task 5; docs/decisions/0001-bootstrap-spike.md RUNNER_RUNTIME and FIREWALL; the
# security rules of GHSA-xjpj-wqx8-m4m9, GHSA-rf29-6fxw-2vcc, GHSA-vpc8-2x9p-gwx4,
# GHSA-gpp8-p7c7-8hhc, GHSA-3wpr-jf3x-ch42, GHSA-9ggj-pwjm-rjpg and GHSA-43j4-75gf-c6pp).
# Static, with the VM's tools stubbed: it reads the committed files and the commands the
# CLI sends into the VM. What a job can and cannot reach is shown on the Mac at D1 and V2.
# shellcheck disable=SC2016,SC2088 # patterns match literal $NAMES; a literal ~ is what identities.toml holds
set -uo pipefail
# shellcheck source=/dev/null
source "$(dirname "$0")/lib/macos-stubs.sh"

t_init
t_setup_services

RD="${T_ROOT}/services/forgejo/runner"
CFG="${RD}/config.yaml"
UNIT="${RD}/forgejo-runner.service"
LIB="${T_ROOT}/lib/runner.sh"
TPL="${T_ROOT}/lima/services.yaml"
for f in "${CFG}" "${UNIT}" "${LIB}"; do
  if [ ! -f "${f}" ]; then
    echo "FAIL ${f#"${T_ROOT}"/} does not exist"
    exit 1
  fi
done

SVC="${T_ROOT}/bin/services"
RUNNER_LIBS="${T_LIBS}; source '${T_ROOT}/lib/forgejo.sh'; source '${T_ROOT}/lib/runner.sh'"
VM="${T_VM}"
PIN_DEBIAN="$(sed -n 's/^JOB_IMAGE_DEBIAN=//p' "${T_ROOT}/services/forgejo/versions.env")"
PIN_NODE="$(sed -n 's/^JOB_IMAGE_NODE=//p' "${T_ROOT}/services/forgejo/versions.env")"
SECRET_FILE="${VM}/srv/services/forgejo/secrets/runner_secret"
SECRET="0123456789abcdef0123456789abcdef01234567"
UUID_RE='^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'
mkdir -p "$(dirname "${SECRET_FILE}")"
printf '%s\n' "${SECRET}" >"${SECRET_FILE}"

# --- config.yaml: the record's RUNNER_RUNTIME config ---
q() { yq -r "$1" "${CFG}"; }
t_expect_eq "$(q '.container.privileged')" "false" "jobs are not privileged"
t_expect_eq "$(q '.container.docker_host')" "-" "no runtime socket is mounted into a job (docker_host is -)"
t_expect_eq "$(q '.container.valid_volumes | length')" "0" "valid_volumes is empty"
t_expect_eq "$(q '.container.network')" "" "container.network is empty: jobs use the job runtime's own network, not forge-internal"
t_expect_eq "$(q '.runner.capacity')" "1" "one job at a time"
t_expect_eq "$(q '.runner | has("file")')" "false" "the config has no registration file: the UUID comes from server.connections, the token from LoadCredential"
t_expect_eq "$(grep -c '/\.runner' "${CFG}")" "0" "the config names no .runner path"
t_expect_eq "$(grep -cE '\.sock|/run/|/var/run' "${CFG}")" "0" "config.yaml names no socket path"
t_expect_eq "$(grep -cE 'create-runner-file|^[[:space:]]*register' "${CFG}")" "0" "config.yaml calls neither create-runner-file nor register"
t_expect_eq "$(q '.container.options')" "--add-host=forge.home.arpa:@@SERVICES_ADDRESS@@" "container.options adds the forge's name at the services address"
t_expect_eq "$(q '.server.connections | length')" "1" "server.connections has one entry"
t_expect_eq "$(q '.server.connections.services.token_url')" 'file:$CREDENTIALS_DIRECTORY/token' "the token is read from the unit's credential, never written to the file"
t_expect_eq "$(q '.server.connections.services.url')" "http://forge.home.arpa:@@FORGE_PORT@@/" "the connection's url is the forge's origin"
t_expect_eq "$(q '.server.connections.services.uuid')" "@@RUNNER_UUID@@" "the connection's uuid is filled from the registration"
t_expect_eq "$(q '.runner.labels[0]')" "@@RUNNER_LABELS@@" "the labels are filled from the one place that names them"
t_expect_eq "$(grep -ciE 'secret|password|token:' "${CFG}")" "0" "config.yaml carries no secret"
# The runner's built-in cache server and its cache proxy both listen on every interface, on ephemeral
# ports, and both start only when cache.enabled is true (its default). Nothing uses them, and a job
# cannot reach them from job_out; disabling the cache removes both listeners.
t_expect_eq "$(q '.cache.enabled')" "false" "the runner's cache is disabled, so neither of its listeners starts"
t_expect_eq "$(q '.cache | keys | length')" "1" "the cache section holds only enabled: no port or host option to re-open a listener"

# --- the rendered config: every value comes from the configuration ---
UUID_IN="11111111-2222-3333-4444-555555555555"
t_run "${RUNNER_LIBS}; runner_render_config ${UUID_IN}"
t_expect_rc 0 "the config renders"
RENDERED="${T_OUT}"
t_expect_eq "$(printf '%s\n' "${RENDERED}" | grep -c '@@')" "0" "no placeholder is left in the rendered config"
t_expect_eq "$(printf '%s\n' "${RENDERED}" | yq -r '.server.connections.services.url')" "http://forge.home.arpa:3300/" "the url is the forge's origin"
t_expect_eq "$(printf '%s\n' "${RENDERED}" | yq -r '.server.connections.services.uuid')" "${UUID_IN}" "the uuid is the one the registration printed"
t_expect_eq "$(printf '%s\n' "${RENDERED}" | yq -r '.container.options')" "--add-host=forge.home.arpa:192.168.104.1" "container.options carries the services-hosts address"
t_write_config "FORGE_PORT=4400" "SERVICES_ADDRESS=192.168.104.9"
t_run "${RUNNER_LIBS}; runner_render_config ${UUID_IN}"
t_expect_eq "$(printf '%s\n' "${T_OUT}" | yq -r '.server.connections.services.url')" "http://forge.home.arpa:4400/" "FORGE_PORT reaches the url"
t_expect_eq "$(printf '%s\n' "${T_OUT}" | yq -r '.container.options')" "--add-host=forge.home.arpa:192.168.104.9" "SERVICES_ADDRESS reaches container.options"
t_write_config "FORGE_PORT=3300"
t_run "${RUNNER_LIBS}; runner_render_config not-a-uuid"
t_expect_rc 1 "a value that is not a UUID is refused"

# --- the job images: pinned by digest, loaded from versions.env, the labels built from the pins ---
t_expect_eq "$(printf '%s\n' "${PIN_DEBIAN}" | grep -cE '^docker\.io/library/debian:bookworm-[0-9]{8}@sha256:[0-9a-f]{64}$')" "1" "JOB_IMAGE_DEBIAN is a dated bookworm tag with its digest"
t_expect_eq "$(printf '%s\n' "${PIN_NODE}" | grep -cE '^docker\.io/library/node:22\.[0-9]+\.[0-9]+-bookworm@sha256:[0-9a-f]{64}$')" "1" "JOB_IMAGE_NODE is a Node 22 bookworm tag with its digest"
t_run "${RUNNER_LIBS}; forgejo_versions_load && printf '%s\n%s\n' \"\${JOB_IMAGE_DEBIAN}\" \"\${JOB_IMAGE_NODE}\""
t_expect_rc 0 "forgejo_versions_load accepts and sets JOB_IMAGE_DEBIAN and JOB_IMAGE_NODE"
t_expect_eq "${T_OUT}" "${PIN_DEBIAN}"$'\n'"${PIN_NODE}" "forgejo_versions_load sets both job images from versions.env"
mkdir -p "${T_TMP}/pins/services/forgejo"
mkpins() {  # <sed expression>: a versions.env copy altered by the expression, in a stand-in SERVICES_ROOT
  sed "$1" "${T_ROOT}/services/forgejo/versions.env" >"${T_TMP}/pins/services/forgejo/versions.env"
}
pins_run() { t_run "${RUNNER_LIBS}; SERVICES_ROOT='${T_TMP}/pins' forgejo_versions_load"; }
mkpins 's/^\(JOB_IMAGE_DEBIAN=.*\)@sha256:[0-9a-f]*$/\1/'
pins_run
t_expect_rc 1 "a JOB_IMAGE_DEBIAN that is a tag alone is refused"
t_expect_out "JOB_IMAGE_DEBIAN must be <image>:<tag>@sha256:<digest>" "the refusal names the key and the pin rule"
mkpins 's/^\(JOB_IMAGE_NODE=.*\)@sha256:[0-9a-f]*$/\1/'
pins_run
t_expect_rc 1 "a JOB_IMAGE_NODE that is a tag alone is refused"
t_expect_out "JOB_IMAGE_NODE must be <image>:<tag>@sha256:<digest>" "the refusal names the key and the pin rule"
mkpins '/^JOB_IMAGE_NODE=/d'
pins_run
t_expect_rc 1 "a versions.env without JOB_IMAGE_NODE is refused"
t_expect_out "JOB_IMAGE_NODE" "the refusal names the missing pin"
mkpins '/^JOB_IMAGE_DEBIAN=/d'
pins_run
t_expect_rc 1 "a versions.env without JOB_IMAGE_DEBIAN is refused"
t_expect_out "JOB_IMAGE_DEBIAN" "the refusal names the missing pin"
mkpins '$a\
OTHER_IMAGE=docker.io/library/debian:bookworm@sha256:0000000000000000000000000000000000000000000000000000000000000000'
pins_run
t_expect_rc 1 "an unknown key is still refused"
t_expect_out "unknown key 'OTHER_IMAGE'" "the refusal names the unknown key"
t_run "${RUNNER_LIBS}; forgejo_versions_load && runner_label_names"
t_expect_eq "${T_OUT}" "debian,node" "runner_label_names, run after the pins are loaded, yields debian,node"
t_run "${RUNNER_LIBS}; forgejo_versions_load && runner_render_config ${UUID_IN} | yq -r '.runner.labels | length'"
t_expect_eq "${T_OUT}" "2" "the rendered runner.labels is a two-element array"
t_expect_eq "$(grep -c 'library/debian' "${LIB}")" "0" "lib/runner.sh names no job image: versions.env is the one place"

# --- the unit ---
t_expect_eq "$(grep -c '^User=runner$' "${UNIT}")" "1" "the unit runs as runner"
t_expect_eq "$(grep -c '^Group=runner$' "${UNIT}")" "1" "the unit runs as group runner"
t_expect_eq "$(grep -c '^Environment=DOCKER_HOST=unix:///run/user/2000/podman/podman.sock$' "${UNIT}")" "1" "DOCKER_HOST is the job runtime's socket"
t_expect_eq "$(grep -c '^LoadCredential=token:/srv/services/forgejo/secrets/runner_secret$' "${UNIT}")" "1" "the secret is loaded with LoadCredential="
t_expect_eq "$(grep -c '^RequiresMountsFor=/srv/services$' "${UNIT}")" "1" "the unit requires the data disk's mount"
t_expect_eq "$(grep -c '/srv/services' "${UNIT}")" "2" "the unit names /srv/services only in RequiresMountsFor and LoadCredential"
t_expect_eq "$(grep -cE '^(BindPaths|BindReadOnlyPaths|ReadWritePaths|ReadOnlyPaths|InaccessiblePaths)=' "${UNIT}")" "0" "the unit mounts nothing"
t_expect_eq "$(grep -c '^ExecStart=/usr/local/bin/forgejo-runner daemon --config /etc/forgejo-runner/config.yaml$' "${UNIT}")" "1" "the unit starts the daemon on the config"
t_expect_eq "$(grep -c '^NoNewPrivileges=yes$' "${UNIT}")" "1" "the unit sets NoNewPrivileges"
t_expect_eq "$(grep -cE 'create-runner-file|forgejo-runner register' "${UNIT}")" "0" "the unit does not register the runner"
UID_IN_UNIT="$(grep -oE '2000' "${UNIT}" | sort -u)"
t_expect_eq "${UID_IN_UNIT}" "2000" "the unit's runtime paths use uid 2000"
t_expect_eq "$(grep -v '^#' "${UNIT}" | grep -oE '[0-9]{4,}' | grep -vc '^2000$')" "0" "the unit names no other uid"

# --- the template: the job runtime's provisioning, from the record's setup commands ---
yq -r '.provision[].script' "${TPL}" >"${T_TMP}/provision.txt"
P="${T_TMP}/provision.txt"
t_expect_eq "$(grep -c 'apt-get install -y podman slirp4netns uidmap' "${P}")" "1" "the job runtime's packages are installed"
t_expect_eq "$(grep -c -- '--uid 2000 --user-group runner' "${P}")" "1" "the runner user has uid 2000"
t_expect_eq "$(grep -c 'usermod --add-subuids 200000-265535 --add-subgids 200000-265535 runner' "${P}")" "1" "the runner user has its subuid and subgid range"
t_expect_eq "$(grep -c 'loginctl enable-linger runner' "${P}")" "1" "lingering is on for the runner user"
t_expect_eq "$(grep -c 'systemctl --user -M runner@ enable --now podman.socket' "${P}")" "1" "the job runtime's own socket is enabled"
t_expect_eq "$(grep -cE 'usermod .*(docker|sudo|wheel|lxd|adm|disk)|adduser .*runner|--groups|-G ' "${P}")" "0" "the runner user joins no other group"
t_expect_eq "$(grep -c 'nologin' "${P}")" "1" "the runner user has no login shell"

# --- the ruleset: the DNAT exception is written once; job_out reaches the forge by name only ---
awk '/^cat > \/etc\/services.nft <<.NFT.$/{on=1; next} /^NFT$/{on=0} on' "${P}" >"${T_TMP}/services.nft"
N="${T_TMP}/services.nft"
if [ -s "${N}" ]; then t_pass "the ruleset is in the template"; else t_fail "the ruleset is in the template"; fi
chain() { awk -v c="$1" '$0 ~ "^[[:space:]]*chain " c " \\{" {on=1; next} on && /^[[:space:]]*}/ {on=0} on && !/^[[:space:]]*type /' "${N}"; }
rules() { chain "$1" | grep -v '^[[:space:]]*#' | grep -v '^[[:space:]]*$'; }
EXC='ip daddr @svc_nets ct status dnat ct original ip daddr $SHARED_ADDR ct original proto-dst $FORGE_PORT meta l4proto tcp accept'

t_expect_eq "$(grep -F 'ct status dnat' "${N}" | grep -c 'accept')" "1" "the DNAT exception (the one accept on a DNATed connection) is written once in the ruleset"
t_expect_eq "$(rules forge_dnat | wc -l | tr -d ' ')" "1" "the named fragment forge_dnat holds one rule"
t_expect_eq "$(rules forge_dnat | sed 's/^[[:space:]]*//')" "${EXC}" "the fragment is the single DNAT exception: conntrack dnat, original destination TCP FORGE_PORT on the shared address"
t_expect_eq "$(rules forward | grep -c '^[[:space:]]*jump forge_dnat$')" "1" "the forward chain includes the fragment"
t_expect_eq "$(rules job_out | grep -c '^[[:space:]]*jump forge_dnat$')" "1" "job_out includes the fragment"
t_expect_eq "$(rules forward | grep -c 'accept')" "0" "the forward chain accepts nothing of its own"
t_expect_eq "$(grep -v '^[[:space:]]*#' "${N}" | grep 'daddr @svc_nets' | grep -c 'accept')" "1" "the fragment holds the only accept toward a container subnet"
t_expect_eq "$(rules forward | grep -c 'iifname $SHARED_IF ip daddr @svc_nets counter drop')" "1" "the forward chain still drops the shared interface's traffic into the container subnets"
t_expect_eq "$(rules forward | grep -c 'ip saddr @svc_nets oifname $SHARED_IF ct state new,invalid counter drop')" "1" "the forward chain drops new connections from the container networks out to the shared interface: the forge has no egress"

# no forward rule names the job runtime; the output chain matches it by owner
t_expect_eq "$(rules forward | grep -ci -e 'skuid' -e 'JOB_UID' -e 'job' -e 'podman' -e 'tap' -e 'runner')" "0" "no forward rule names the job runtime's uid or interface"
t_expect_eq "$(rules output | grep -c 'meta skuid $JOB_UID jump job_out')" "1" "the output chain sends meta skuid 2000 to job_out"
t_expect_eq "$(grep -c '^define JOB_UID = 2000 ' "${N}")" "1" "JOB_UID is the unit's uid"
t_expect_eq "$(grep -c 'skuid' "${N}")" "1" "one rule matches by owner"

# job_out: the fragment, then the DNS accept, then the drops, then the internet
J="${T_TMP}/job_out.txt"
rules job_out | sed 's/^[[:space:]]*//; s/[[:space:]]*#.*$//' >"${J}"
lineof() { grep -nF -- "$1" "${J}" | head -n 1 | cut -d: -f1; }
t_expect_eq "$(grep -c 'accept' "${J}")" "3" "job_out has three accepts of its own: replies, the DNS stub and the internet (the exception is the fragment's)"
t_expect_eq "$(grep 'daddr' "${J}" | grep 'accept' | grep -vc 'dport 53')" "0" "every accept toward an address is DNS on port 53: no accept toward a private range, the forge port included"
t_expect_eq "$(grep 'accept' "${J}" | grep -c '127.0.0.53 .*th dport 53 accept')" "1" "the stub resolver is accepted on port 53 only"
t_expect_eq "$(grep 'accept' "${J}" | grep -c 'th dport 53 accept')" "1" "job_out has exactly one port-53 accept, to the stub on 127.0.0.53"
t_expect_eq "$(grep -c 'LIMA_GW' "${J}")" "0" "no job_out rule names \$LIMA_GW: job DNS has one path, the stub"
t_expect_eq "$(grep -c 'dport $FORGE_PORT\|proto-dst $FORGE_PORT' "${J}")" "0" "job_out carries the forge port only through the fragment"
t_expect_eq "$(grep -c '^fib daddr type local counter drop$' "${J}")" "1" "job_out drops every address of the VM itself"
t_expect_eq "$(grep -c '^ip daddr @private_nets counter drop$' "${J}")" "1" "job_out drops every private range"
t_expect_eq "$(tail -n 1 "${J}")" "accept" "job_out ends in the internet accept"
if [ "$(lineof 'jump forge_dnat')" -lt "$(lineof 'fib daddr type local')" ] \
  && [ "$(lineof 'fib daddr type local')" -lt "$(lineof 'ip daddr @private_nets counter drop')" ] \
  && [ "$(lineof 'ip daddr @private_nets counter drop')" -lt "$(grep -n '^accept$' "${J}" | tail -n 1 | cut -d: -f1)" ]; then
  t_pass "the exception comes before the drops, and the drops before the internet accept"
else
  t_fail "the exception comes before the drops, and the drops before the internet accept" "$(cat "${J}")"
fi
if [ "$(lineof 'jump forge_dnat')" -lt "$(lineof 'ip daddr 127.0.0.53')" ]; then t_pass "the DNS accept comes after the fragment and before the drops"; else t_fail "the DNS accept comes after the fragment and before the drops"; fi
t_expect_eq "$(grep -c '127.0.0.0/8' "${N}")" "1" "the private ranges include the loopback range"
t_expect_eq "$(grep -c '192.168.0.0/16' "${N}")" "1" "the private ranges include the shared network and host.lima.internal"
t_expect_eq "$(grep -c '@@SERVICES_NETS@@' "${N}")" "1" "the container subnets are named once, by the placeholder config.sh's SERVICES_NETS fills (check-template.sh checks the rendered value)"
t_expect_eq "$(grep -c '^meta nfproto ipv6 counter drop$' "${J}")" "1" "job_out drops IPv6"

# --- runner_register: the forge-side registration, the secret on stdin and never in argv ---
: >"${T_LOG}"
t_run "${RUNNER_LIBS}; runner_register"
t_expect_rc 0 "runner_register succeeds"
if [[ "${T_OUT}" =~ ${UUID_RE} ]]; then t_pass "runner_register prints the runner's UUID"; else t_fail "runner_register prints the runner's UUID" "${T_OUT}"; fi
FIRST="${T_OUT}"
t_expect_log "nerdctl exec -i forgejo forgejo forgejo-cli actions register --name=services-runner --labels=debian,node --secret-stdin=stdin" "the registration is the fixed command: value flags in = form, the fixed name and the label names only"
t_expect_no_log "--labels=debian:docker://" "the registration never gets the image form of the label: the runner declares names only"
t_expect_eq "$(cat "${T_STATE}/runner_name" 2>/dev/null)" "services-runner" "the forge stores the runner under RUNNER_NAME after the registration"
t_expect_eq "$(cat "${T_STATE}/runner_labels" 2>/dev/null)" "debian,node" "the forge stores the runner's labels as the declared names"
t_run "${RUNNER_LIBS}; runner_render_config ${FIRST}"
t_expect_rc 0 "runner_render_config renders the config"
t_expect_eq "$(printf '%s\n' "${T_OUT}" | yq -r '.runner.labels[0]')" "debian:docker://${PIN_DEBIAN}" "the rendered config maps debian to the pinned JOB_IMAGE_DEBIAN"
t_expect_eq "$(printf '%s\n' "${T_OUT}" | yq -r '.runner.labels[1]')" "node:docker://${PIN_NODE}" "the rendered config maps node to the pinned JOB_IMAGE_NODE"
t_run "${RUNNER_LIBS}; runner_label_names"
t_expect_eq "${T_OUT}" "debian,node" "runner_label_names prints the declared names, cut at the first colon"
t_run "${RUNNER_LIBS}; RUNNER_LABELS='debian:docker://a,alpine:host' runner_label_names"
t_expect_eq "${T_OUT}" "debian,alpine" "runner_label_names comma-joins the names of several labels"
# The cause of the mismatch: with --secret-stdin before --name, the parser takes --name as the value
# of --secret-stdin, so the name stays at its default. The stub models that parser; this run shows
# the old argument order stores the runner as runner.
rm -f "${T_STATE}/runner_name"
t_run "printf '%s' '${SECRET}' | '${T_STATE}/vmbin/nerdctl' exec -i forgejo forgejo forgejo-cli actions register --secret-stdin --name services-runner --labels debian:docker://docker.io/library/debian:bookworm"
t_expect_rc 0 "the old argument order still registers: the parser takes the next argument as the flag's value"
t_expect_eq "$(cat "${T_STATE}/runner_name" 2>/dev/null)" "runner" "the old order stores the runner as runner: --name is read as the value of --secret-stdin"
rm -f "${T_STATE}/runner_name"
t_expect_log "nerdctl register stdin-bytes=" "the secret arrives on the command's stdin"
t_expect_no_log "register stdin-bytes=0" "the stdin is not empty"
t_expect_no_log "${SECRET}" "the secret is in no command line"
t_expect_no_log "--secret " "no --secret argument is used"
t_expect_no_log "--secret-file" "no --secret-file argument is used"
t_expect_no_out "${SECRET}" "the secret is not printed"
t_run "${RUNNER_LIBS}; runner_register"
t_expect_eq "${T_OUT}" "${FIRST}" "a second registration gives the same UUID"
# the secret file's trailing newline: one is stripped, nothing else is trimmed. The forge's stub
# takes exactly 40 bytes, so a registration that gets 40 has stripped exactly the right bytes.
: >"${T_LOG}"
t_run "${RUNNER_LIBS}; runner_register"
t_expect_rc 0 "a 41-byte secret file with a trailing newline registers"
t_expect_log "nerdctl register stdin-bytes=40" "the one trailing newline is stripped: the forge gets 40 bytes"
printf '%s' "${SECRET}" >"${SECRET_FILE}"
: >"${T_LOG}"
t_run "${RUNNER_LIBS}; runner_register"
t_expect_rc 0 "a 40-byte secret file without a trailing newline registers"
t_expect_log "nerdctl register stdin-bytes=40" "the forge gets the 40 bytes of a file with no newline"
t_expect_eq "${T_OUT}" "${FIRST}" "the file's newline does not change the UUID"
printf '%s\n\n' "${SECRET}" >"${SECRET_FILE}"
: >"${T_LOG}"
t_run "${RUNNER_LIBS}; RUNNER_REGISTER_WAIT_SECONDS=30 runner_register"
t_expect_rc 1 "a file with two trailing newlines is refused: only one is stripped"
t_expect_out "exactly 40 characters long, not 41" "the refusal names the forge's complaint"
t_expect_out "registration" "the refusal names the registration"
t_expect_eq "$(grep -c 'nerdctl register stdin-bytes=' "${T_LOG}")" "1" "a refused secret is not retried"
printf '%s\n' "${SECRET}" >"${SECRET_FILE}"

# a registration error that cannot clear by itself fails at once, naming the error, and is not retried
touch "${T_STATE}/register_fail"
: >"${T_LOG}"
t_run "${RUNNER_LIBS}; RUNNER_REGISTER_WAIT_SECONDS=30 runner_register"
t_expect_rc 1 "a non-transient registration error is an error"
t_expect_out "registration" "the error names the registration"
t_expect_out "the forge refused the runner's registration: unknown label" "the error names the forge's error"
t_expect_eq "$(grep -c 'nerdctl register stdin-bytes=' "${T_LOG}")" "1" "a non-transient error is not retried: one call, no wait"
rm -f "${T_STATE}/register_fail"

# a transient registration error is retried until the wait runs out, then fails naming the error
touch "${T_STATE}/register_transient"
: >"${T_LOG}"
t_run "${RUNNER_LIBS}; RUNNER_REGISTER_WAIT_SECONDS=2 runner_register"
t_expect_rc 1 "a transient registration error that does not clear is an error"
t_expect_out "registration" "the transient error names the registration"
t_expect_out "connection refused" "the transient error names the forge's error"
t_expect_test "a transient registration error is retried" "$(grep -c 'nerdctl register stdin-bytes=' "${T_LOG}")" -gt 1
rm -f "${T_STATE}/register_transient"

rm -f "${SECRET_FILE}"
t_run "${RUNNER_LIBS}; RUNNER_REGISTER_WAIT_SECONDS=0 runner_register"
t_expect_rc 1 "a missing runner secret is an error"
printf '%s\n' "${SECRET}" >"${SECRET_FILE}"

# --- runner_check_name: the stored name, read back from the forge's action_runner table ---
rm -f "${T_STATE}/runner_name" "${T_STATE}/runner_rows" "${T_STATE}/psql_fail"
: >"${T_LOG}"
t_run "${RUNNER_LIBS}; runner_check_name"
t_expect_rc 0 "runner_check_name passes when the forge stores services-runner"
t_expect_out "runner name: services-runner" "runner_check_name prints the name it checked"
t_expect_log "nerdctl psql stdin: select name from action_runner order by id;" "runner_check_name reads the action_runner table"
printf 'runner\n' >"${T_STATE}/runner_rows"
t_run "${RUNNER_LIBS}; runner_check_name"
t_expect_rc 1 "runner_check_name fails when the forge stores the runner as runner"
t_expect_out "stores the runner as 'runner', not services-runner" "the failure names the name found and the expected name"
: >"${T_STATE}/runner_rows"
t_run "${RUNNER_LIBS}; runner_check_name"
t_expect_rc 1 "runner_check_name fails when the table has no rows"
t_expect_out "action_runner has no rows" "the failure says the table has no rows"
t_expect_out "services-runner" "the no-rows failure names the expected name"
printf 'services-runner\nrunner\n' >"${T_STATE}/runner_rows"
t_run "${RUNNER_LIBS}; runner_check_name"
t_expect_rc 1 "runner_check_name fails when the table has two rows"
t_expect_out "stores 2 runners (services-runner, runner)" "the failure names both rows"
printf 'services-runner\n\n' >"${T_STATE}/runner_rows"
t_run "${RUNNER_LIBS}; runner_check_name"
t_expect_rc 1 "a blank second row is a second row, not an empty result"
rm -f "${T_STATE}/runner_rows"
touch "${T_STATE}/psql_fail"
t_run "${RUNNER_LIBS}; runner_check_name"
t_expect_rc 1 "runner_check_name fails when the query fails"
t_expect_out "cannot read the runner's stored name" "the failure says the query could not be read"
rm -f "${T_STATE}/psql_fail"

# --- runner_check_labels: the stored labels, read back from the forge's action_runner table ---
rm -f "${T_STATE}/runner_name" "${T_STATE}/runner_rows" "${T_STATE}/runner_label_rows" "${T_STATE}/psql_fail"
: >"${T_LOG}"
t_run "${RUNNER_LIBS}; runner_register"
t_expect_rc 0 "runner_register registers the runner for the labels check"
: >"${T_LOG}"
t_run "${RUNNER_LIBS}; runner_check_labels"
t_expect_rc 0 "runner_check_labels passes when the forge stores [\"debian\"]"
t_expect_out 'runner labels: ["debian","node"]' "runner_check_labels prints the labels it checked"
t_expect_log "nerdctl psql stdin: select agent_labels from action_runner order by id;" "runner_check_labels reads the agent_labels column of action_runner"
printf '%s\n' '["debian:docker://docker.io/library/debian:bookworm"]' >"${T_STATE}/runner_label_rows"
t_run "${RUNNER_LIBS}; runner_check_labels"
t_expect_rc 1 "runner_check_labels fails when the forge stores the image form (the 2026-12-11 fault)"
t_expect_out 'not ["debian","node"]' "the failure names the expected labels"
t_expect_out 'debian:docker://docker.io/library/debian:bookworm' "the failure names the labels the forge stores"
: >"${T_STATE}/runner_label_rows"
t_run "${RUNNER_LIBS}; runner_check_labels"
t_expect_rc 1 "runner_check_labels fails when the table has no rows"
t_expect_out "action_runner has no rows" "the failure says the table has no rows"
t_expect_out 'labels must be ["debian","node"]' "the no-rows failure names the expected labels"
printf '%s\n%s\n' '["debian","node"]' '["alpine"]' >"${T_STATE}/runner_label_rows"
t_run "${RUNNER_LIBS}; runner_check_labels"
t_expect_rc 1 "runner_check_labels fails when the table has two rows"
t_expect_out 'stores 2 runners (labels ["debian","node"], ["alpine"])' "the failure names both rows"
printf '%s\n\n' '["debian","node"]' >"${T_STATE}/runner_label_rows"
t_run "${RUNNER_LIBS}; runner_check_labels"
t_expect_rc 1 "a blank second labels row is a second row, not an empty result"
rm -f "${T_STATE}/runner_label_rows"
touch "${T_STATE}/psql_fail"
t_run "${RUNNER_LIBS}; runner_check_labels"
t_expect_rc 1 "runner_check_labels fails when the labels query fails"
t_expect_out "cannot read the runner's stored labels" "the failure says the labels could not be read"
rm -f "${T_STATE}/psql_fail"
t_run "${RUNNER_LIBS}; RUNNER_LABELS='bad\"name:docker://x' runner_check_labels"
t_expect_rc 1 "a label name with a double quote is refused loudly"
t_expect_out "no JSON array can be built" "the refusal says no JSON array can be built"
t_run "${RUNNER_LIBS}; RUNNER_LABELS='bad\\name:docker://x' runner_check_labels"
t_expect_rc 1 "a label name with a backslash is refused loudly"
t_expect_out "no JSON array can be built" "the backslash refusal says no JSON array can be built"

# --- runner_up: the binary, the config, the unit, the service ---
rm -rf "${VM:?}/etc/forgejo-runner" "${VM:?}/etc/systemd" "${VM:?}/usr"
: >"${T_LOG}"
t_run "${RUNNER_LIBS}; runner_up"
t_expect_rc 0 "runner_up succeeds"
RCONF="${VM}/etc/forgejo-runner/config.yaml"
RUNIT="${VM}/etc/systemd/system/forgejo-runner.service"
t_expect_test "the config is installed" -f "${RCONF}"
t_expect_test "the unit is installed" -f "${RUNIT}"
t_expect_test "the runner binary is installed" -x "${VM}/usr/local/bin/forgejo-runner"
t_expect_eq "$(yq -r '.server.connections.services.uuid' "${RCONF}")" "${FIRST}" "the installed config carries the registered UUID"
t_expect_eq "$(grep -c "${SECRET}" "${RCONF}")" "0" "the installed config carries no secret"
t_expect_eq "$(yq -r '.runner.labels[0]' "${RCONF}")" "debian:docker://${PIN_DEBIAN}" "the installed config keeps the full name:docker://image mapping, the digest included"
t_expect_eq "$(yq -r '.runner.labels[1]' "${RCONF}")" "node:docker://${PIN_NODE}" "the installed config maps node to its pinned image"
t_expect_eq "$(cmp -s "${UNIT}" "${RUNIT}" && echo same)" "same" "the installed unit is the committed unit"
t_expect_log "chown root:runner ${VM}/etc/forgejo-runner/config.yaml" "the config is owned root:runner"
t_expect_log "chmod 0640 ${VM}/etc/forgejo-runner/config.yaml" "the config is mode 0640"
t_expect_log "nerdctl create $(sed -n 's/^RUNNER_IMAGE=//p' "${T_ROOT}/services/forgejo/versions.env")" "the binary comes from the pinned RUNNER_IMAGE"
t_expect_log "systemctl daemon-reload" "systemd reads the unit"
t_expect_log "systemctl enable forgejo-runner.service" "the unit is enabled"
t_expect_log "systemctl restart forgejo-runner.service" "a changed unit, config or binary restarts the runner"
t_expect_before_log() {
  local a b
  a="$(grep -nF -- "$1" "${T_LOG}" | head -n 1 | cut -d: -f1)"
  b="$(grep -nF -- "$2" "${T_LOG}" | head -n 1 | cut -d: -f1)"
  if [ -n "${a}" ] && [ -n "${b}" ] && [ "${a}" -lt "${b}" ]; then t_pass "$3"; else t_fail "$3" "'$1' at '${a}', '$2' at '${b}'; log: $(cat "${T_LOG}")"; fi
}
t_expect_before_log "actions register --name=services-runner" "systemctl restart forgejo-runner.service" "the registration comes before the runner starts"
: >"${T_LOG}"
t_run "${RUNNER_LIBS}; runner_up"
t_expect_rc 0 "a second runner_up succeeds"
t_expect_no_log "nerdctl create" "an installed binary of the same image is not copied again"
t_expect_no_log "systemctl restart" "an unchanged runner is not restarted under a job"
t_expect_log "systemctl start forgejo-runner.service" "an unchanged runner is started if it is not running"
t_expect_log "actions register --name=services-runner" "every runner_up registers"
# a stored name other than RUNNER_NAME stops runner_up before the runner is installed or started
printf 'runner\n' >"${T_STATE}/runner_rows"
: >"${T_LOG}"
t_run "${RUNNER_LIBS}; runner_up"
t_expect_rc 1 "runner_up fails when the forge stores the runner under another name"
t_expect_out "stores the runner as 'runner', not services-runner" "runner_up names the expected and the found name"
t_expect_no_log "systemctl" "runner_up starts nothing when the stored name is wrong"
t_expect_no_log "nerdctl create" "runner_up copies no binary when the stored name is wrong"
rm -f "${T_STATE}/runner_rows"
t_run "${RUNNER_LIBS}; runner_up"
t_expect_rc 0 "runner_up passes once the forge stores services-runner"
t_expect_out 'runner labels: ["debian","node"]' "runner_up prints the labels the forge stores"
# stored labels other than the declared names fail runner_up after the install, naming both
printf '%s\n' '["debian:docker://docker.io/library/debian:bookworm"]' >"${T_STATE}/runner_label_rows"
t_run "${RUNNER_LIBS}; runner_up"
t_expect_rc 1 "runner_up fails when the forge stores the image form of the labels"
t_expect_out 'not ["debian","node"]' "runner_up names the expected labels"
t_expect_out 'debian:docker://docker.io/library/debian:bookworm' "runner_up names the labels the forge stores"
rm -f "${T_STATE}/runner_label_rows"
t_run "${RUNNER_LIBS}; runner_up"
t_expect_rc 0 "runner_up passes once the forge stores the declared names"

# --- runner_down ---
: >"${T_LOG}"
t_run "${RUNNER_LIBS}; runner_down"
t_expect_rc 0 "runner_down succeeds"
t_expect_log "systemctl stop forgejo-runner.service" "runner_down stops the runner"
rm -f "${RUNIT}"
: >"${T_LOG}"
t_run "${RUNNER_LIBS}; runner_down"
t_expect_rc 0 "runner_down succeeds before the first runner_up"
t_expect_no_log "systemctl stop" "it stops nothing when no unit is installed"

# --- up registers and starts the runner after Forgejo, every time; down stops it first ---
DISKDIR="${HOME}/.lima/_disks/services-data"
reset_up() {
  : >"${T_LOG}"
  : >"${T_STATE}/disks.json"
  t_disk services-data
  echo "${DISKDIR}" >"${T_STATE}/excluded"
  rm -rf "${HOME}/.config/vergil-services/lifecycle.lock" "${HOME}/.config/vergil/services-hosts" "${T_STATE}/appini"
  t_run "${T_LIBS}; active_disk_set services-data"
  t_instances services Stopped services-data
  printf 'p%s\ncjlimactl\n' "${T_HA_PID}" >"${T_STATE}/lsof.out"
  echo 192.168.104.1 >"${T_STATE}/vm_address"
  printf '127.0.0.1 forge.home.arpa\n' >"${T_ETC_HOSTS}"
  t_write_config "FORGE_PORT=3300"
  touch "${T_STATE}/appini"
}
HOOKS="forgejo_stack_up() { echo STACK-UP; }; forgejo_stack_down() { echo STACK-DOWN; }; runner_up() { echo RUNNER-UP; }; runner_down() { echo RUNNER-DOWN; }"
reset_up
t_run "source '${SVC}'; ${HOOKS}; main up"
t_expect_rc 0 "up with the stack and the runner succeeds"
if [[ "${T_OUT}" == *STACK-UP*RUNNER-UP* ]]; then t_pass "up starts the runner after Forgejo"; else t_fail "up starts the runner after Forgejo" "${T_OUT}"; fi
reset_up
t_run "source '${SVC}'; ${HOOKS}; main up; main up"
t_expect_eq "$(printf '%s\n' "${T_OUT}" | grep -c RUNNER-UP)" "2" "every up registers and starts the runner"
reset_up
t_instances services Stopped services-data
t_run "source '${SVC}'; ${HOOKS}; runner_up() { echo RUNNER-UP; return 1; }; main up"
t_expect_rc 1 "up exits 1 when the runner does not start"
t_expect_out "runner" "up names the runner in its error"
reset_up
rm -f "${T_STATE}/appini"
t_run "source '${SVC}'; ${HOOKS}; main up"
t_expect_no_out "RUNNER-UP" "up starts no runner while the data disk holds no app.ini"
reset_up
printf "p7777\ncnode\n" >"${T_STATE}/lsof.out"
t_run "source '${SVC}'; ${HOOKS}; main up"
t_expect_rc 1 "up exits 1 when a foreign process holds the forge's port"
t_expect_no_out "RUNNER-UP" "up starts no runner when the forge's port is not the VM's"
reset_up
t_instances services Running services-data
t_run "source '${SVC}'; ${HOOKS}; main down"
t_expect_rc 0 "down succeeds"
if [[ "${T_OUT}" == *RUNNER-DOWN*STACK-DOWN* ]]; then t_pass "down stops the runner before the stack"; else t_fail "down stops the runner before the stack" "${T_OUT}"; fi

# --- the library and the README ---
for fn in runner_register runner_render_config runner_install runner_label_names runner_check_name runner_check_labels runner_up runner_down; do
  t_run "source '${LIB}'; declare -F ${fn}"
  t_expect_rc 0 "lib/runner.sh defines ${fn}"
done
t_expect_eq "$(grep -c '^source .*/lib/runner.sh"$' "${T_ROOT}/bin/services")" "1" "bin/services sources lib/runner.sh"
t_expect_eq "$(grep -cE 'create-runner-file|runner register|forgejo-runner register' "${LIB}")" "0" "lib/runner.sh uses neither create-runner-file nor register"

# --- every secret reader and writer: no writer ends a secret file in a newline; the one reader
# of a secret file in this repo strips one trailing newline before the forge gets it ---
FORGEJO_LIB="${T_ROOT}/lib/forgejo.sh"
t_expect_eq "$(cat "${LIB}" "${FORGEJO_LIB}" | grep -cE 'printf .%s\\n.*>.*secrets')" "0" "no writer in lib/ ends a secret file with a newline"
t_expect_eq "$(grep -cF "%\$'\\n'}" "${LIB}")" "1" "runner_register's script strips one trailing newline from the secret"
t_expect_eq "$(grep -cF 'printf '"'"'%s'"'"' "${value}" | nerdctl' "${LIB}")" "1" "the secret goes to the register command with printf, no newline added"
README="${T_ROOT}/README.md"
for needle in "forgejo-runner.service" "services-runner" "--secret-stdin=stdin" "action_runner" "agent_labels" "RUNNER_IMAGE" "JOB_IMAGE_DEBIAN" "JOB_IMAGE_NODE" "job_out" "rootless Podman" "host.lima.internal"; do
  if grep -qF -- "${needle}" "${README}"; then t_pass "the README documents '${needle}'"; else t_fail "the README documents '${needle}'"; fi
done
t_expect_eq "$(grep -cF -- '--secret-stdin --name' "${README}")" "0" "the README shows no register command with a value flag left bare"
t_expect_eq "$(grep -c 'var/lib/runner' "${README}")" "0" "the README names no /var/lib/runner registration file"

t_summary

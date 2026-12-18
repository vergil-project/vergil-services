#!/usr/bin/env bash
# tests/check-restore-test.sh - the restore test and the scheduled runs' skip (plan task 6b;
# Review focus 14, 15 and 16). limactl, nerdctl, curl, find and the other VM-side tools are
# stubs: the throwaway VM and disk are records in the stub's state, and the VM's filesystem
# is the directory $T_VM, as for the other checks.
set -uo pipefail
# shellcheck source=/dev/null
source "$(dirname "$0")/lib/macos-stubs.sh"
# shellcheck source=/dev/null
source "$(dirname "$0")/../lib/forgejo.sh"

t_init
t_setup_services
export RESTORE_TEST_WAIT_SECONDS=0

SVC="${T_ROOT}/bin/services"
SNAPDIR="${HOME}/dev/services-snapshots"
DISKDIR="${HOME}/.lima/_disks/services-data"
LOCKDIR="${HOME}/.config/vergil-services/lifecycle.lock"
ACTIVE="${HOME}/.config/vergil-services/active-disk"
RECS="${T_STATE}/instances.json"
DISKS="${T_STATE}/disks.json"
SNAP="20260101T000000Z"

# limactl: the records in instances.json, the disks in disks.json. A throwaway VM is
# created from the rendered template it is given (kept as created-<name>.yaml). With
# report_forward present, a created VM reports a host port forward on the forge's port.
t_stub limactl <<'EOF'
echo "limactl $*" >>"${T_LOG}"
recs="${T_STATE}/instances.json"
last=""
for a in "$@"; do last="$a"; done
case "${1:-}" in
  list)
    [ "$*" = "list --json" ] || { echo "limactl stub: unexpected: $*" >&2; exit 64; }
    cat "${recs}" 2>/dev/null
    ;;
  create)
    # limactl create --tty=false --name <name> <template>
    [ "$#" -eq 5 ] && [ "$2" = "--tty=false" ] && [ "$3" = "--name" ] \
      || { echo "limactl stub: unexpected: $*" >&2; exit 64; }
    name="$4"
    file="$5"
    if grep -q "\"name\":\"${name}\"" "${recs}" 2>/dev/null; then echo "limactl stub: ${name} exists" >&2; exit 1; fi
    cp "${file}" "${T_STATE}/created-${name}.yaml"
    disk="$(yq -r '.additionalDisks[0].name' "${file}")"
    if [ -e "${T_STATE}/report_forward" ]; then
      rules='[{"guestIP":"127.0.0.1","guestPort":3300,"hostIP":"127.0.0.1","hostPort":3300},{"guestIP":"0.0.0.0","proto":"any","ignore":true}]'
    else
      rules="$(yq -o=json -I=0 '.portForwards' "${file}")"
    fi
    t_instance_record "${name}" Stopped "${disk}" "${rules}" >>"${recs}"
    ;;
  start | stop)
    grep -q "\"name\":\"${last}\"" "${recs}" 2>/dev/null || { echo "limactl stub: no instance ${last}" >&2; exit 1; }
    if [ "$1" = start ]; then to=Running; else to=Stopped; fi
    sed "/\"name\":\"${last}\"/s/\"status\":\"[A-Za-z]*\"/\"status\":\"${to}\"/" "${recs}" >"${recs}.new" \
      && mv "${recs}.new" "${recs}"
    ;;
  delete)
    grep -q "\"name\":\"${last}\"" "${recs}" 2>/dev/null || { echo "limactl stub: no instance ${last}" >&2; exit 1; }
    grep -v "\"name\":\"${last}\"" "${recs}" >"${recs}.new"
    mv "${recs}.new" "${recs}"
    ;;
  shell)
    # limactl shell <vm> -- sudo <command>: the VM's own commands run locally (vm-exec)
    shift 2
    [ "${1:-}" = "--" ] && shift
    case "$*" in
      "sudo "*) shift; exec vm-exec "$@" ;;
      "curl "*) exec vm-exec "$@" ;;
      *) echo "limactl stub: unexpected shell call: $*" >&2; exit 64 ;;
    esac
    ;;
  disk)
    case "${2:-}" in
      list) cat "${T_STATE}/disks.json" ;;
      import)
        # limactl disk import <name> <image>
        [ "$#" -eq 4 ] && [ ! -e "${HOME}/.lima/_disks/$3" ] || { echo "limactl stub: unexpected or existing: $*" >&2; exit 64; }
        mkdir -p "${HOME}/.lima/_disks/$3"
        cp "$4" "${HOME}/.lima/_disks/$3/datadisk"
        printf '{"name":"%s","size":274877906944,"dir":"%s/.lima/_disks/%s"}\n' "$3" "${HOME}" "$3" >>"${T_STATE}/disks.json"
        ;;
      delete)
        # limactl disk delete <name>
        [ "$#" -eq 3 ] && grep -q "\"name\":\"$3\"" "${T_STATE}/disks.json" \
          || { echo "limactl stub: no disk $3" >&2; exit 1; }
        rm -rf "${HOME}/.lima/_disks/$3"
        grep -v "\"name\":\"$3\"" "${T_STATE}/disks.json" >"${T_STATE}/disks.new"
        mv "${T_STATE}/disks.new" "${T_STATE}/disks.json"
        ;;
      *) echo "limactl stub: unexpected: $*" >&2; exit 64 ;;
    esac
    ;;
  *) echo "limactl stub: unexpected call: $*" >&2; exit 64 ;;
esac
EOF

# The VM-side tools (on PATH inside vm-exec, ahead of the shared stubs).
t_vm_stub nerdctl <<'EOF'
echo "nerdctl $*" >>"${T_LOG}"
case "${1:-}" in
  compose) [ ! -e "${T_STATE}/compose_fail" ] ;;
  exec)
    # nerdctl exec postgres psql -U forgejo -d forgejo -tAc 'SELECT 1'
    [ "${2:-}" = postgres ] || { echo "nerdctl stub: unexpected exec: $*" >&2; exit 64; }
    [ ! -e "${T_STATE}/pg_fail" ] || exit 1
    echo 1
    ;;
  # the route pin (issue 119): the front network's gateway, the containers, and Forgejo's namespace (pid 4242,
  # its front route alone, as tests/lib/macos-stubs.sh gives it) and Postgres's (pid 4243, internal alone)
  network) echo '[{"Name":"forgejo_forge-front","IPAM":{"Config":[{"Subnet":"10.4.2.0/24","Gateway":"10.4.2.1"}]}}]' ;;
  ps) printf 'forgejo\npostgres\n' ;;
  inspect)
    case "${!#}" in
      forgejo) echo '[{"State":{"Running":true,"Status":"running","Pid":4242},"NetworkSettings":{"Networks":{"forgejo_forge-front":{"IPAddress":"10.4.2.2"},"forgejo_forge-internal":{"IPAddress":"10.4.1.2"}}}}]' ;;
      postgres) echo '[{"State":{"Running":true,"Status":"running","Pid":4243},"NetworkSettings":{"Networks":{"forgejo_forge-internal":{"IPAddress":"10.4.1.3"}}}}]' ;;
      *) echo "nerdctl stub: unexpected inspect: $*" >&2; exit 64 ;;
    esac
    ;;
  *) echo "nerdctl stub: unexpected: $*" >&2; exit 64 ;;
esac
EOF
# curl: the forge's /api/healthz answers with healthz.json, or the passing reply; /api/v1/version
# answers 403, as it does with REQUIRE_SIGNIN_VIEW true, so a regression to that URL fails.
t_vm_stub curl <<'EOF'
echo "curl $*" >>"${T_LOG}"
[ ! -e "${T_STATE}/curl_fail" ] || { echo "curl stub: connection refused" >&2; exit 7; }
case "$*" in
  *"http://127.0.0.1:3300/api/healthz"*)
    if [ -e "${T_STATE}/healthz.json" ]; then cat "${T_STATE}/healthz.json"; else echo '{"status":"pass","checks":{"database:ping":[{"status":"pass"}]}}'; fi ;;
  *"http://127.0.0.1:3300/api/v1/version"*) echo "curl: (22) The requested URL returned error: 403" >&2; exit 22 ;;
  *) echo "curl stub: unexpected: $*" >&2; exit 64 ;;
esac
EOF
# find -maxdepth 0 -printf '%U|%G|%m' PATH: the owners and modes recorded in $T_STATE/owners
# (path TAB owner|group|mode), keyed by the path inside the VM.
t_vm_stub find <<'EOF'
echo "find $*" >>"${T_LOG}"
[ "$4" = -printf ] && [ "$5" = '%U|%G|%m' ] || { echo "find stub: unexpected: $*" >&2; exit 64; }
key="${1#"${T_VM}"}"
line="$(awk -F'\t' -v k="${key}" '$1 == k { print $2 }' "${T_STATE}/owners" 2>/dev/null)"
[ -n "${line}" ] || { echo "find stub: no owners recorded for ${key}" >&2; exit 1; }
echo "${line}"
EOF

# owners_ok: every path of apply_ownership's table exists in the VM with its owner and mode.
owners_ok() {
  local rel uid gid mode path
  : >"${T_STATE}/owners"
  while IFS='|' read -r rel uid gid mode; do
    path="/srv/services"
    [ "${rel}" = "." ] || path="/srv/services/${rel}"
    printf '%s\t%s|%s|%s\n' "${path}" "${uid}" "${gid}" "${mode}" >>"${T_STATE}/owners"
    mkdir -p "${T_VM}${path}"
  done < <(_vm_ownership_table)
}

# mksnap <stamp> [status line...]: a snapshot whose manifest holds its image's checksum.
mksnap() {
  local stamp="$1" dir line
  shift
  dir="${SNAPDIR}/${stamp}"
  mkdir -p "${dir}"
  chmod 700 "${dir}"
  printf 'image of %s\n' "${stamp}" >"${dir}/datadisk"
  printf 'disk=services-data\nsha256=%s\n' "$(shasum -a 256 "${dir}/datadisk" | cut -c1-64)" >"${dir}/manifest.txt"
  : >"${dir}/.vrg-services-snapshot"
  : >"${dir}/status"
  for line in "$@"; do printf '%s\n' "${line}" >>"${dir}/status"; done
  : >"${T_LOG}"
}

# fresh: a healthy host. The live VM is stopped with the live disk attached and active, the
# disk is excluded, the VM's owners and modes are right, and no snapshot exists yet.
fresh() {
  : >"${T_LOG}"
  rm -rf "${SNAPDIR}" "${LOCKDIR}" "${HOME}/.lima/_disks" "${T_VM:?}/srv" "${T_VM:?}/etc/vergil-services"
  rm -f "${ACTIVE}" "${T_STATE}"/report_forward "${T_STATE}"/curl_fail "${T_STATE}"/pg_fail \
    "${T_STATE}"/compose_fail "${T_STATE}/excluded" "${T_STATE}/healthz.json" "${HOME}/.config/vergil-services/config.env"
  : >"${DISKS}"
  t_disk services-data
  printf 'the data disk image' >"${DISKDIR}/datadisk"
  echo "${DISKDIR}" >"${T_STATE}/excluded"
  t_run "${T_LIBS}; active_disk_set services-data"
  t_instances services Stopped services-data
  mkdir -p "${SNAPDIR}"
  chmod 700 "${SNAPDIR}"
  owners_ok
}

# rt [args]: bin/services restore-test with the arguments, in a clean bash.
rt() { t_run "'${SVC}' restore-test $*"; }

# throwaway <log>: the throwaway VM's name, the first one the run's log names.
throwaway() { grep -o 'vrg-restore-test-[0-9-]*' "${T_LOG}" | head -n 1; }

# ===== Review focus 14: a snapshot that fails verify is refused, and nothing is created =====
fresh
mksnap "${SNAP}" "verified 2026-01-01T00:00:00Z"
printf 'tampered' >"${SNAPDIR}/${SNAP}/datadisk"
rt "${SNAP}"
t_expect_rc 1 "restore-test refuses a snapshot whose checksum does not match (Review focus 14)"
t_expect_out "snapshot ${SNAP} failed verification" "...and names the snapshot"
t_expect_no_log "limactl" "...and calls no limactl"
t_expect_eq "$(grep -c 'restore-test' "${SNAPDIR}/${SNAP}/status")" "0" "...and records nothing in the snapshot's status"
t_expect_eq "$(find "${HOME}/.lima/_disks" -maxdepth 1 -name 'vrg-restore-test-*' | wc -l | tr -d ' ')" "0" "...and creates no throwaway disk"

# ===== the default: the newest verified snapshot =====
fresh
mksnap 20260101T000000Z "verified 2026-01-01T00:00:00Z"
mksnap 20260102T000000Z
rt
t_expect_rc 0 "restore-test with no snapshot passes on the newest verified one"
t_expect_log "limactl disk import $(throwaway) ${SNAPDIR}/20260101T000000Z/datadisk" "...which it imports"
t_expect_no_log "20260102T000000Z" "...and never touches the newer, unverified snapshot"

fresh
rt
t_expect_rc 1 "restore-test with no snapshot and no verified one exits 1"
t_expect_out "no verified snapshot exists" "...and says so"

rt "${SNAP}" extra
t_expect_rc 2 "restore-test takes at most one snapshot"

# ===== a throwaway name in use is refused, and nothing is reused or deleted =====
fresh
mksnap "${SNAP}" "verified 2026-01-01T00:00:00Z"
t_instance_record vrg-restore-test-old Stopped "" "[]" >>"${RECS}"
rt "${SNAP}"
t_expect_rc 1 "restore-test exits 1 when a throwaway VM name is in use"
t_expect_out "vrg-restore-test-old" "...and names it"
t_expect_no_log "limactl disk import" "...and imports nothing"
t_expect_no_log "limactl delete" "...and deletes nothing"
fresh
mksnap "${SNAP}" "verified 2026-01-01T00:00:00Z"
t_disk vrg-restore-test-old
rt "${SNAP}"
t_expect_rc 1 "restore-test exits 1 when a throwaway disk name is in use"
t_expect_out "vrg-restore-test-old" "...and names it"
t_expect_no_log "limactl disk import" "...and imports nothing over it"
t_expect_no_log "limactl disk delete" "...and deletes nothing"

# ===== the throwaway template: no shared network, no port forward to the Mac (Review focus 16) =====
fresh
R="${T_TMP}/throwaway.yaml"
L="${T_TMP}/live.yaml"
t_run "${T_LIBS}; active_disk_set services-data; vm_render_restore_test_template vrg-restore-test-x > '${R}' && vm_render_template > '${L}'"
t_expect_rc 0 "the throwaway template renders from the services template"
t_expect_eq "$(yq -r '.networks' "${R}")" "null" "the throwaway template has no shared-network stanza"
t_expect_eq "$(grep -c 'lima: "user-v2"' "${R}")" "0" "...and names no user-v2 network"
t_expect_eq "$(grep -c 'macAddress' "${R}")" "0" "...and pins no MAC address"
t_expect_eq "$(yq -r '[.portForwards[] | select(has("guestPort"))] | length' "${R}")" "0" "its portForwards hold no forge rule"
t_expect_eq "$(yq -o=json -I=0 '.portForwards' "${R}")" '[{"guestIP":"0.0.0.0","guestIPMustBeZero":false,"proto":"any","guestPortRange":[1,65535],"ignore":true}]' "its portForwards are the ignore-all rule alone"
t_expect_eq "$(yq -r '.additionalDisks[0].name' "${R}")" "vrg-restore-test-x" "its one data disk is the throwaway disk"
t_expect_eq "$(grep -c '@@' "${R}")" "0" "no placeholder is left in it"
t_expect_eq "$(yq -r '.networks | length' "${L}")" "1" "the live template still has its shared-network stanza"
t_expect_eq "$(yq -r '.portForwards | length' "${L}")" "2" "...and its two forwards"
t_expect_eq "$(yq -r '.additionalDisks[0].name' "${L}")" "services-data" "...and the active disk"
# Lima's SSH source: the throwaway VM is on the user-mode network, so its firewall takes SSH from that subnet;
# the define keeps user-v2's gateway in both renders; job DNS has no path through it
t_expect_eq "$(grep -cF 'define LIMA_GW = 192.168.104.2 ' "${R}")" "1" "the throwaway template keeps LIMA_GW as user-v2's gateway, unchanged"
t_expect_eq "$(sed -n '/chain shared_in {/,/^ *}$/p' "${R}" | grep -cF 'ip saddr 192.168.5.0/24 tcp dport 22 accept')" "1" "the throwaway shared_in accepts SSH from the user-mode subnet, once"
t_expect_eq "$(grep -cF "ip saddr \$LIMA_GW tcp dport 22" "${R}")" "0" "the throwaway firewall takes no SSH from LIMA_GW"
t_expect_eq "$(grep -cF "ip daddr \$LIMA_GW meta l4proto { tcp, udp } th dport 53 accept" "${R}")" "0" "the throwaway job_out has no DNS accept on LIMA_GW"
t_expect_eq "$(grep -cF 'define LIMA_GW = 192.168.104.2 ' "${L}")" "1" "the live template still defines LIMA_GW as user-v2's gateway"
t_expect_eq "$(grep -cF "ip saddr \$LIMA_GW tcp dport 22 accept" "${L}")" "1" "the live template still accepts SSH from LIMA_GW"

# ===== a passing run: both throwaway names deleted, the result recorded (Review focus 16) =====
fresh
mksnap "${SNAP}" "verified 2026-01-01T00:00:00Z"
rt "${SNAP}"
TVM="$(throwaway)"
t_expect_rc 0 "restore-test passes on a restored image with the owners, Postgres and Forgejo right"
t_expect_test "the run named a throwaway VM with the reserved prefix" -n "${TVM}"
t_expect_log "limactl create --tty=false --name ${TVM}" "it creates the throwaway VM"
t_expect_log "limactl start --tty=false ${TVM}" "it starts the throwaway VM"
t_expect_log "limactl disk import ${TVM} ${SNAPDIR}/${SNAP}/datadisk" "it imports the snapshot's image into a throwaway disk"
t_expect_log "limactl shell ${TVM} -- sudo bash -s" "it checks inside the throwaway VM"
t_expect_log "nerdctl compose --project-name forgejo" "it starts the stack inside the throwaway VM"
t_expect_log "limactl shell ${TVM} -- sudo nsenter -t 4242 -n ip -4 route show default" "it pins Forgejo's default route inside the throwaway VM (issue 119)"
t_expect_eq "$(grep -cF "\${SERVICES_ADDRESS" "${T_VM}/etc/vergil-services/forgejo/compose.yaml")" "0" "the throwaway stack's compose file publishes no shared address"
t_expect_eq "$(grep -cF "\"127.0.0.1:\${FORGE_PORT" "${T_VM}/etc/vergil-services/forgejo/compose.yaml")" "1" "...and publishes Forgejo on the VM's loopback only"
t_expect_eq "$(yq -r '.networks' "${T_STATE}/created-${TVM}.yaml")" "null" "the VM it created has no shared network"
t_expect_log "limactl delete ${TVM}" "it deletes the throwaway VM"
t_expect_log "limactl disk delete ${TVM}" "it deletes the throwaway disk"
t_expect_eq "$(grep -c 'limactl disk delete' "${T_LOG}")" "1" "it deletes the throwaway disk once, and no other disk"
t_expect_eq "$(grep -c "\"name\":\"${TVM}\"" "${RECS}")" "0" "the throwaway VM is gone from Lima's list"
t_expect_test "the throwaway disk is gone" ! -e "${HOME}/.lima/_disks/${TVM}"
t_expect_eq "$(grep -cE '^limactl .*( |^)(services|services-data)( |$)' "${T_LOG}")" "0" "no limactl call names the live VM or the live disk"
t_expect_out "restore test passed" "the run reports that it passed"
t_expect_eq "$(grep -c '^restore-test passed ' "${SNAPDIR}/${SNAP}/status")" "1" "the snapshot's status records restore-test passed <time>"
t_expect_eq "$(grep -c '^restore-test failed' "${SNAPDIR}/${SNAP}/status")" "0" "...and no failure"

# ===== Review focus 16: a host port forward on the throwaway VM stops the run before any stack =====
fresh
mksnap "${SNAP}" "verified 2026-01-01T00:00:00Z"
touch "${T_STATE}/report_forward"
rt "${SNAP}"
TVM="$(throwaway)"
t_expect_rc 1 "a host port forward on the throwaway VM makes restore-test exit 1 (Review focus 16)"
t_expect_out "forwards a host port to the Mac" "...and says why"
t_expect_no_log "nerdctl" "...and starts no stack"
t_expect_no_log "limactl shell" "...and runs nothing inside the VM"
t_expect_log "limactl delete ${TVM}" "...and deletes the throwaway VM"
t_expect_log "limactl disk delete ${TVM}" "...and the throwaway disk"
t_expect_eq "$(grep -c '^restore-test failed ' "${SNAPDIR}/${SNAP}/status")" "1" "...and records restore-test failed"
t_expect_eq "$(grep -c '^restore-test passed' "${SNAPDIR}/${SNAP}/status")" "0" "...and no pass"

# ===== a forced failure in the Forgejo check, and in the Postgres check, deletes both and records it =====
fresh
mksnap "${SNAP}" "verified 2026-01-01T00:00:00Z"
touch "${T_STATE}/curl_fail"
rt "${SNAP}"
TVM="$(throwaway)"
t_expect_rc 1 "a failed Forgejo check makes restore-test exit 1"
t_expect_out "curl stub: connection refused" "...and prints the last try's message"
t_expect_out "did not pass inside the throwaway VM" "...and says the Forgejo check did not pass"
t_expect_log "limactl delete ${TVM}" "...and deletes the throwaway VM"
t_expect_log "limactl disk delete ${TVM}" "...and the throwaway disk"
t_expect_test "...the throwaway disk directory is gone" ! -e "${HOME}/.lima/_disks/${TVM}"
t_expect_eq "$(grep -c '^restore-test failed ' "${SNAPDIR}/${SNAP}/status")" "1" "...and records restore-test failed"
t_expect_eq "$(grep -c '^restore-test passed' "${SNAPDIR}/${SNAP}/status")" "0" "...and no pass"
fresh
mksnap "${SNAP}" "verified 2026-01-01T00:00:00Z"
touch "${T_STATE}/pg_fail"
rt "${SNAP}"
TVM="$(throwaway)"
t_expect_rc 1 "a failed Postgres check makes restore-test exit 1"
t_expect_log "limactl disk delete ${TVM}" "...and deletes the throwaway disk"
t_expect_eq "$(grep -c '^restore-test failed ' "${SNAPDIR}/${SNAP}/status")" "1" "...and records restore-test failed"

# ===== Forgejo is read on /api/healthz with no credential, and must pass the status verdict =====
fresh
mksnap "${SNAP}" "verified 2026-01-01T00:00:00Z"
rt "${SNAP}"
TVM="$(throwaway)"
t_expect_rc 0 "restore-test passes when /api/healthz reports pass and the database check passes"
t_expect_log "limactl shell ${TVM} -- curl -fsS --max-time 5 http://127.0.0.1:3300/api/healthz" "it reads /api/healthz on the VM's own loopback"
t_expect_eq "$(grep -c 'api/v1/version' "${T_LOG}")" "0" "...and never calls /api/v1/version, which needs sign-in"
t_expect_eq "$(grep -cE -- '-u |--user|-H |--header|Authorization' "${T_LOG}")" "0" "...and passes no credential to curl"

fresh
mksnap "${SNAP}" "verified 2026-01-01T00:00:00Z"
echo '{"status":"fail","checks":{"database:ping":[{"status":"pass"}]}}' >"${T_STATE}/healthz.json"
rt "${SNAP}"
TVM="$(throwaway)"
t_expect_rc 1 "restore-test exits 1 when the top-level health status is not pass"
t_expect_out "top-level status is 'fail'" "...and names the top-level status it saw"
t_expect_log "limactl disk delete ${TVM}" "...and still deletes the throwaway disk"
t_expect_eq "$(grep -c '^restore-test failed ' "${SNAPDIR}/${SNAP}/status")" "1" "...and records restore-test failed"

fresh
mksnap "${SNAP}" "verified 2026-01-01T00:00:00Z"
echo '{"status":"pass","checks":{"cache:ping":[{"status":"pass"}]}}' >"${T_STATE}/healthz.json"
rt "${SNAP}"
t_expect_rc 1 "restore-test exits 1 when the health reply has no database check"
t_expect_out "no database check in the reply" "...and says so"
t_expect_eq "$(grep -c '^restore-test failed ' "${SNAPDIR}/${SNAP}/status")" "1" "...and records restore-test failed"

fresh
mksnap "${SNAP}" "verified 2026-01-01T00:00:00Z"
echo '{"status":"pass","checks":{"database:ping":[]}}' >"${T_STATE}/healthz.json"
rt "${SNAP}"
t_expect_rc 1 "restore-test exits 1 when the database check lists no entry"
t_expect_out "database:ping reports []" "...and names the empty database check"

fresh
mksnap "${SNAP}" "verified 2026-01-01T00:00:00Z"
echo '{"status":"pass","checks":{"database:ping":[{"status":"fail"}]}}' >"${T_STATE}/healthz.json"
rt "${SNAP}"
t_expect_rc 1 "restore-test exits 1 when the database check does not pass"
t_expect_out "does not pass the database check" "...and says so"
t_expect_eq "$(grep -c '^restore-test failed ' "${SNAPDIR}/${SNAP}/status")" "1" "...and records restore-test failed"

fresh
mksnap "${SNAP}" "verified 2026-01-01T00:00:00Z"
echo 'the forge is starting' >"${T_STATE}/healthz.json"
rt "${SNAP}"
t_expect_rc 1 "restore-test exits 1 when the health reply is not JSON"
t_expect_out "not JSON" "...and says the reply is not JSON"
t_expect_out "the forge is starting" "...and shows what the reply said"
t_expect_out "did not pass inside the throwaway VM" "...and says the Forgejo check did not pass"
t_expect_out "after 1 tries" "...and says how many tries it made"

# ===== the restored owners and modes are checked against apply_ownership's table =====
fresh
mksnap "${SNAP}" "verified 2026-01-01T00:00:00Z"
awk -F'\t' 'BEGIN { OFS = "\t" } $1 == "/srv/services/postgres" { $2 = "0|0|700" } { print }' "${T_STATE}/owners" >"${T_STATE}/owners.new"
mv "${T_STATE}/owners.new" "${T_STATE}/owners"
rt "${SNAP}"
t_expect_rc 1 "a restored path whose owner differs from the table makes restore-test exit 1"
t_expect_out "srv/services/postgres is 0|0|700" "...and names the path and what it found"
t_expect_eq "$(grep -c '^restore-test failed ' "${SNAPDIR}/${SNAP}/status")" "1" "...and records restore-test failed"

# ===== the run takes the lifecycle lock once, through the dispatcher =====
fresh
mksnap "${SNAP}" "verified 2026-01-01T00:00:00Z"
t_run "source '${SVC}'; N=0; lifecycle_lock() { N=\$((N + 1)); }; lifecycle_unlock() { :; }; main restore-test ${SNAP}; echo \"lock calls: \${N}\""
t_expect_out "lock calls: 1" "restore-test takes the lifecycle lock exactly once"

# ===== the fenced delete (Review focus 16; plan 6b): it refuses everything but one disk =====
fresh
t_run "source '${SVC}'; config_load; RT_DISK_CREATED=vrg-restore-test-f1; _rt_delete_disk services-data"
t_expect_rc 1 "the fence refuses a name without the reserved prefix"
t_expect_out "starts with vrg-restore-test-" "...and says why"
t_expect_no_log "disk delete" "...and deletes nothing"
: >"${T_LOG}"
t_run "source '${SVC}'; config_load; RT_DISK_CREATED=vrg-restore-test-f2; _rt_delete_disk vrg-restore-test-other"
t_expect_rc 1 "the fence refuses a disk this run did not create"
t_expect_out "this run did not create it" "...and says why"
t_expect_no_log "disk delete" "...and deletes nothing"
: >"${T_LOG}"
echo services-data >"${ACTIVE}"
t_run "source '${SVC}'; config_load; RT_DISK_CREATED=services-data; _rt_delete_disk services-data"
t_expect_rc 1 "the fence refuses the active disk, even when it has the prefix"
: >"${T_LOG}"
echo vrg-restore-test-f3 >"${ACTIVE}"
t_disk vrg-restore-test-f3
t_run "source '${SVC}'; config_load; RT_DISK_CREATED=vrg-restore-test-f3; _rt_delete_disk vrg-restore-test-f3"
t_expect_rc 1 "the fence refuses the active disk, named by the active-disk file"
t_expect_out "active data disk" "...and says why"
t_expect_no_log "disk delete" "...and deletes nothing"
: >"${T_LOG}"
echo services-data >"${ACTIVE}"
t_instances services Stopped vrg-restore-test-f4
t_disk vrg-restore-test-f4
t_run "source '${SVC}'; config_load; RT_DISK_CREATED=vrg-restore-test-f4; _rt_delete_disk vrg-restore-test-f4"
t_expect_rc 1 "the fence refuses the disk attached to the services instance"
t_expect_out "attached to the services instance" "...and says why"
t_expect_no_log "disk delete" "...and deletes nothing"
: >"${T_LOG}"
t_instances services Stopped services-data
t_disk vrg-restore-test-f5
t_run "source '${SVC}'; config_load; RT_DISK_CREATED=vrg-restore-test-f5; _rt_delete_disk vrg-restore-test-f5"
t_expect_rc 0 "the fence deletes a disk this run created, prefixed, neither active nor attached"
t_expect_log "limactl disk delete vrg-restore-test-f5" "...and deletes it"
t_expect_test "...its directory is gone" ! -e "${HOME}/.lima/_disks/vrg-restore-test-f5"

# ===== Review focus 15: with the lock held, a scheduled run skips, logs it and exits 0 =====
sleep 300 &
LIVE_PID=$!
trap 'kill "${LIVE_PID}" 2>/dev/null; t_cleanup' EXIT
make_lock() {
  rm -rf "${LOCKDIR}"
  mkdir -p "${LOCKDIR}"
  printf 'command=%s\npid=%s\nboot=%s\n' "$1" "$2" "${T_BOOT_SEC}" >"${LOCKDIR}/holder"
}
fresh
mksnap "${SNAP}" "verified 2026-01-01T00:00:00Z"
make_lock up "${LIVE_PID}"
# The weekly test waits 2 seconds (polling every second) before it skips; the backup skips at once.
for cmd in "restore-test --scheduled" "backup --scheduled"; do
  : >"${T_LOG}"
  t_run "SERVICES_LOCK_WAIT_SECONDS=2 SERVICES_LOCK_POLL_SECONDS=1 '${SVC}' ${cmd}"
  t_expect_rc 0 "${cmd} exits 0 while the lock is held (Review focus 15)"
  t_expect_no_log "limactl" "${cmd} touches no VM or disk"
done
t_expect_eq "$(grep -c 'skipped: lifecycle lock held by up' "${SNAPDIR}/backup.log")" "2" "each scheduled run logs its skip to backup.log"
t_expect_eq "$(grep -c "skipped: lifecycle lock held by up (PID ${LIVE_PID})\$" "${SNAPDIR}/backup.log")" "2" "the log names the holder and its PID"
t_expect_eq "$(grep -c 'waiting for the lifecycle lock held by up' "${SNAPDIR}/backup.log")" "1" "only the scheduled restore test waits for the lock"
t_expect_eq "$(grep -c 'waited 2 seconds without getting the lifecycle lock' "${SNAPDIR}/backup.log")" "1" "the restore test logs that its wait ended without the lock"
t_run "'${SVC}' status"
t_expect_out "skipped: lifecycle lock held by up" "status shows the newest skip"
# A manual restore-test is refused at once, so a 600-second wait bound would show up as a wait line.
t_run "SERVICES_LOCK_WAIT_SECONDS=600 SERVICES_LOCK_POLL_SECONDS=1 '${SVC}' restore-test ${SNAP}"
t_expect_rc 1 "a manual restore-test refuses while the lock is held"
t_expect_out "held by up" "...and names the holder"
t_expect_no_out "waiting for" "...and does not wait for the lock"
t_expect_eq "$(grep -c 'skipped:' "${SNAPDIR}/backup.log")" "2" "a manual refusal logs no skip"
t_expect_eq "$(grep -c 'waiting for' "${SNAPDIR}/backup.log")" "1" "a manual refusal logs no wait"
rm -rf "${LOCKDIR}"

# ===== the weekly test waits for a backup's lock and takes it once released (the lost week) =====
fresh
mksnap "${SNAP}" "verified 2026-01-01T00:00:00Z"
make_lock backup "${LIVE_PID}"
: >"${T_LOG}"
# The backup releases the lock after about two seconds; the wait bound is ten, so the test takes it.
( sleep 2; rm -rf "${LOCKDIR}" ) &
RELEASE_PID=$!
t_run "SERVICES_LOCK_WAIT_SECONDS=10 SERVICES_LOCK_POLL_SECONDS=1 '${SVC}' restore-test --scheduled ${SNAP}"
wait "${RELEASE_PID}"
t_expect_rc 0 "a scheduled restore test waits for a lock that is released in time, and passes"
t_expect_eq "$(grep -c '^restore-test passed ' "${SNAPDIR}/${SNAP}/status")" "1" "...and records restore-test passed"
t_expect_eq "$(grep -c 'took the lifecycle lock after waiting for backup' "${SNAPDIR}/backup.log")" "1" "...and logs that it took the lock after waiting"
t_expect_eq "$(grep -c 'skipped:' "${SNAPDIR}/backup.log")" "0" "...and logs no skip"
t_expect_test "...and releases the lock when it finishes" ! -d "${LOCKDIR}"

# ===== a lock whose holder is gone from this boot is an error at once, not a wait =====
fresh
mksnap "${SNAP}" "verified 2026-01-01T00:00:00Z"
sleep 0 &
DEAD_PID=$!
wait "${DEAD_PID}"
make_lock up "${DEAD_PID}"
: >"${T_LOG}"
t_run "SERVICES_LOCK_WAIT_SECONDS=600 SERVICES_LOCK_POLL_SECONDS=1 '${SVC}' restore-test --scheduled ${SNAP}"
t_expect_rc 1 "a scheduled restore test exits 1 when the lock's holder is no longer running"
t_expect_out "held by up (PID ${DEAD_PID}), which is no longer running" "...and names the holder"
t_expect_no_out "without getting" "...and does not wait out the bound"
t_expect_no_log "limactl" "...and touches no VM or disk"
t_expect_eq "$(grep -c 'skipped:' "${SNAPDIR}/backup.log")" "0" "...and logs no skip"
rm -rf "${LOCKDIR}"

# ===== a scheduled restore test whose backup.log cannot be written stops at its first wait line (#77) =====
fresh
mksnap "${SNAP}" "verified 2026-01-01T00:00:00Z"
chmod 700 "${SNAPDIR}"
mkdir "${SNAPDIR}/backup.log"
make_lock up "${LIVE_PID}"
SECONDS=0
t_run "SERVICES_LOCK_WAIT_SECONDS=600 SERVICES_LOCK_POLL_SECONDS=1 '${SVC}' restore-test --scheduled ${SNAP}"
t_expect_rc 1 "a scheduled restore test exits 1 when backup.log cannot be written"
t_expect_out "cannot append to ${SNAPDIR}/backup.log" "...and names the log"
t_expect_test "...and does not wait out the 600-second bound for a wait line it could not write" "${SECONDS}" -lt 60
t_expect_no_log "limactl" "...and touches no VM or disk"
t_expect_test "...and leaves the lock held by the other command as it was" -d "${LOCKDIR}"
rm -rf "${SNAPDIR}/backup.log" "${LOCKDIR}"

# ===== a restore test whose result cannot be logged to backup.log exits 1, names the log, and never passes (#82) =====
fresh
mksnap "${SNAP}" "verified 2026-01-01T00:00:00Z"
mkdir "${SNAPDIR}/backup.log"
rt "${SNAP}"
TVM="$(throwaway)"
t_expect_rc 1 "a passing restore test whose backup.log cannot be written exits 1 (#82)"
t_expect_out "${SNAPDIR}/backup.log" "...and names the log"
t_expect_no_out "restore test passed" "...and prints no restore test passed line"
t_expect_log "limactl delete ${TVM}" "...and deletes the throwaway VM"
t_expect_log "limactl disk delete ${TVM}" "...and deletes the throwaway disk"
t_expect_test "...the throwaway disk directory is gone" ! -e "${HOME}/.lima/_disks/${TVM}"
t_expect_eq "$(grep -c "\"name\":\"${TVM}\"" "${RECS}")" "0" "...and the throwaway VM is gone from Lima's list"
t_expect_eq "$(grep -c '^restore-test passed ' "${SNAPDIR}/${SNAP}/status")" "1" "...and the status still records restore-test passed once"

fresh
mksnap "${SNAP}" "verified 2026-01-01T00:00:00Z"
touch "${T_STATE}/report_forward"
mkdir "${SNAPDIR}/backup.log"
rt "${SNAP}"
TVM="$(throwaway)"
t_expect_rc 1 "a failing restore test whose backup.log cannot be written exits 1 (#82)"
t_expect_out "${SNAPDIR}/backup.log" "...and names the log"
t_expect_out "restore test failed for snapshot ${SNAP}" "...and still prints restore test failed"
t_expect_no_out "cannot record restore-test failed" "...and does not blame the status file"
t_expect_no_out "restore test passed" "...and prints no pass"
t_expect_log "limactl delete ${TVM}" "...and deletes the throwaway VM"
t_expect_log "limactl disk delete ${TVM}" "...and deletes the throwaway disk"
t_expect_test "...the throwaway disk directory is gone" ! -e "${HOME}/.lima/_disks/${TVM}"
t_expect_eq "$(grep -c '^restore-test failed ' "${SNAPDIR}/${SNAP}/status")" "1" "...and the status still records restore-test failed"

# A status file that cannot be written is not simple to stage with the stubs: cmd_verify writes
# the same file before the run, so that refusal comes first. The status-failure message is covered by code review only.

# ===== the scheduled flag is for the two scheduled commands only =====
t_run "'${SVC}' up --scheduled"
t_expect_rc 2 "--scheduled is refused on any other command"

# ===== the static fence: one limactl disk delete, in lib/restore_test.sh =====
t_run "cd '${T_ROOT}' && grep -rln 'disk delete' lib bin | sort | tr '\\n' ' '"
t_expect_eq "${T_OUT}" "lib/restore_test.sh " "only lib/restore_test.sh runs limactl disk delete"
t_run "cd '${T_ROOT}' && awk '/^[a-z_]+\\(\\) *\\{/ { fn = \$1 } /disk delete/ && !/^[[:space:]]*#/ { print fn }' lib/restore_test.sh | sort -u | tr '\\n' ' '"
t_expect_eq "${T_OUT}" "_rt_delete_disk() " "the delete sits in the fenced function"

t_summary

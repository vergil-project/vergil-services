#!/usr/bin/env bash
# tests/lib/macos-stubs.sh - shared setup for the repository's checks.
#
# The CLI runs only on the Mac, but every check runs in a Linux container, so macOS
# behaviour is first exercised at D1. This file closes that gap two ways:
#
#   1. BSD-only stubs of the tools whose GNU and BSD forms differ (stat, shasum,
#      readlink, realpath, sed). Each accepts only the form macOS has and fails any
#      other, so a GNU-only call in the CLI fails a check instead of failing at D1.
#   2. A throwaway HOME, and stubs of the tools the CLI drives on the Mac (limactl,
#      tmutil, lsof, sysctl, uv, nerdctl), each logging its calls to $T_LOG.
#
#   3. The services VM's own filesystem and commands: `limactl shell <vm> -- sudo <command>`
#      and `sudo bash -s` run the command, or the script on stdin, locally, with every
#      /srv/services and /etc/vergil-services path moved under $T_VM, and the VM-side tools
#      (blkid, mkfs.ext4, mount, mountpoint, chattr, chown, chmod, nerdctl) stubbed first
#      on PATH, each logging its calls to $T_LOG (vm-exec, installed by t_init).
#
# Source it from a check: `source "$(dirname "$0")/lib/macos-stubs.sh"`, then call
# t_init. Tasks 3 and 6 reuse it.

T_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
T_FAILS=0
T_COUNT=0
T_OUT=""
T_RC=0

# t_init: a fresh HOME under a temp directory, the stubs first on PATH.
t_init() {
  T_TMP="$(mktemp -d)"
  trap 't_cleanup' EXIT
  export T_ROOT
  export HOME="${T_TMP}/home"
  export T_STUBS="${T_TMP}/bin"
  export T_LOG="${T_TMP}/calls.log"
  export T_STATE="${T_TMP}/state"
  export T_VM="${T_TMP}/vm"
  # The host agent PID every instance record reports: this check's own process, which is
  # live for as long as the check runs (a live hostAgentPID is what _ha_pid requires).
  export T_HA_PID=$$
  mkdir -p "${HOME}/.config" "${T_STUBS}" "${T_STATE}" "${T_VM}/srv/services" "${T_VM}/etc"
  : >"${T_LOG}"
  t_install_bsd_stubs
  t_install_vm_stubs
  t_vm_stock_files
  export PATH="${T_STUBS}:${PATH}"
}

# t_vm_stock_files: what a stock Ubuntu 24.04 guest holds that the CLI must not meet. /etc/services is
# the port-name file, so a directory made there fails as it did at D1 (vergil-services#23).
t_vm_stock_files() {
  mkdir -p "${T_VM}/etc"
  printf "ssh 22/tcp\n" >"${T_VM}/etc/services"
}

t_cleanup() { rm -rf "${T_TMP:-/nonexistent-never-set}"; }

# t_stub <name>: write the script on stdin as an executable stub.
t_stub() {
  { echo '#!/usr/bin/env bash'; cat; } >"${T_STUBS}/$1"
  chmod +x "${T_STUBS}/$1"
}

t_install_bsd_stubs() {
  local real
  # BSD stat: `stat -f FORMAT FILE`. GNU forms (-c, --format, --printf) fail.
  real="$(command -v stat)"
  t_stub stat <<EOF
if [ "\${1:-}" = "-f" ] && [ "\$#" -eq 3 ]; then
  case "\$2" in
    %Lp) exec ${real} -c %a -- "\$3" ;;
    %u) exec ${real} -c %u -- "\$3" ;;
  esac
fi
echo "stat stub: only the BSD forms 'stat -f %Lp FILE' and 'stat -f %u FILE' exist on macOS; got: \$*" >&2
exit 64
EOF
  # BSD shasum: `shasum -a 256`.
  real="$(command -v shasum)"
  t_stub shasum <<EOF
if [ "\${1:-}" = "-a" ] && [ "\${2:-}" = "256" ]; then
  echo "shasum \$*" >>"\${T_LOG:-/dev/null}"
  exec ${real} "\$@"
fi
echo "shasum stub: only 'shasum -a 256' is used on macOS; got: \$*" >&2
exit 64
EOF
  # macOS has no sha256sum, md5sum or GNU readlink -f / realpath on the supported
  # releases; canonicalisation goes through Python.
  for name in sha256sum md5sum realpath; do
    t_stub "${name}" <<EOF
echo "${name} stub: not available on macOS; use the BSD form" >&2
exit 64
EOF
  done
  real="$(command -v readlink)"
  t_stub readlink <<EOF
for a in "\$@"; do
  case "\$a" in
    -f|-e|-m|--*) echo "readlink stub: BSD readlink has no \$a" >&2; exit 64 ;;
  esac
done
exec ${real} "\$@"
EOF
  # BSD sed: `-i` takes a separate suffix argument, and -r does not exist.
  real="$(command -v sed)"
  t_stub sed <<EOF
for a in "\$@"; do
  case "\$a" in
    -r|-i|-i?*|--*) echo "sed stub: GNU-only form '\$a'; BSD sed needs -E and no in-place edit here" >&2; exit 64 ;;
  esac
done
exec ${real} "\$@"
EOF
}

# t_vm_stub <name>: write the script on stdin as a stub of a command inside the services VM.
t_vm_stub() {
  mkdir -p "${T_STATE}/vmbin"
  { echo '#!/usr/bin/env bash'; cat; } >"${T_STATE}/vmbin/$1"
  chmod +x "${T_STATE}/vmbin/$1"
}

# t_install_vm_stubs: `vm-exec`, which the limactl stub runs for `limactl shell <vm> --
# sudo <command>`, and the VM-side tools it puts first on PATH. State, under $T_STATE:
#   blkid_rc       the exit status of `blkid -p <dev>` (default 2: no signature)
#   mounted        present once /srv/services is mounted
#   nerdctl_fail   present: `nerdctl run` exits 1
#   register_fail  present: the runner's forge-side registration (`nerdctl exec ... register`) exits 1
#                  with a non-transient error
#   register_transient  present: the registration exits 1 with a transient error (connection refused)
#   runner_name    the name the last successful registration stored (its --name, default runner);
#                  the forge's psql query prints it, or services-runner when the file is absent
#   runner_labels  the --labels value the last successful registration stored, verbatim (`[]` when
#                  the registration gave no --labels); the forge's agent_labels query prints it as a
#                  JSON array of the comma-separated values, or ["debian","node"] when the file is absent
#   runner_rows    present: the forge's psql query prints this file verbatim instead (empty: no rows)
#   runner_label_rows  present: the forge's agent_labels query prints this file verbatim instead
#   psql_fail      present: the forge's psql query exits 1
# chown only logs (the container's user may not own what the VM's table names); chmod logs
# and applies, so a check can read the modes back with `stat -f %Lp`.
t_install_vm_stubs() {
  local real_openssl
  t_stub vm-exec <<'EOF'
remap() {
  case "$1" in
    /srv/services* | /etc/services | /etc/services.nft | /run/systemd/resolve/* | /etc/vergil-services* | /etc/forgejo-runner* | /etc/systemd/system* | /usr/local/bin/forgejo-runner*) printf '%s\n' "${T_VM}$1" ;;
    *) printf '%s\n' "$1" ;;
  esac
}
args=()
for a in "$@"; do args+=("$(remap "$a")"); done
export PATH="${T_STATE}/vmbin:${PATH}"
if [ "${args[0]}" = "bash" ] && [ "${args[1]:-}" = "-s" ]; then
  sed -e "s#/srv/services#${T_VM}/srv/services#g" -e "s#/etc/vergil-services#${T_VM}/etc/vergil-services#g" \
    -e "s#/etc/forgejo-runner#${T_VM}/etc/forgejo-runner#g" -e "s#/etc/systemd/system#${T_VM}/etc/systemd/system#g" \
    -e "s#/usr/local/bin/forgejo-runner#${T_VM}/usr/local/bin/forgejo-runner#g" | "${args[@]}"
else
  "${args[@]}"
fi
EOF
  t_vm_stub blkid <<'EOF'
echo "blkid $*" >>"${T_LOG}"
[ "${1:-}" = "-p" ] && [ "$#" -eq 2 ] || { echo "blkid stub: unexpected call: $*" >&2; exit 64; }
exit "$(cat "${T_STATE}/blkid_rc" 2>/dev/null || echo 2)"
EOF
  t_vm_stub mkfs.ext4 <<'EOF'
echo "mkfs.ext4 $*" >>"${T_LOG}"
EOF
  t_vm_stub mount <<'EOF'
echo "mount $*" >>"${T_LOG}"
: >"${T_STATE}/mounted"
EOF
  t_vm_stub mountpoint <<'EOF'
[ "${1:-}" = "-q" ] && [ "$#" -eq 2 ] || { echo "mountpoint stub: unexpected call: $*" >&2; exit 64; }
[ -e "${T_STATE}/mounted" ]
EOF
  t_vm_stub chattr <<'EOF'
echo "chattr $*" >>"${T_LOG}"
EOF
  t_vm_stub chown <<'EOF'
echo "chown $*" >>"${T_LOG}"
EOF
  real_openssl="$(command -v openssl)"
  t_vm_stub openssl <<EOF
echo "openssl \$*" >>"\${T_LOG}"
exec ${real_openssl} "\$@"
EOF
  t_vm_stub chmod <<EOF
echo "chmod \$*" >>"\${T_LOG}"
exec $(command -v chmod) "\$@"
EOF
  t_vm_stub nerdctl <<'EOF'
echo "nerdctl $*" >>"${T_LOG}"
case "${1:-}" in
  run)
    [ "${2:-}" = "--rm" ] && [ "${4:-}" = "forgejo" ] && [ "${5:-}" = "generate" ] && [ "${6:-}" = "secret" ] \
      || { echo "nerdctl stub: unexpected run: $*" >&2; exit 64; }
    [ ! -e "${T_STATE}/nerdctl_fail" ] || { echo "nerdctl stub: run failed" >&2; exit 1; }
    printf 'secret-%s-%s' "$7" "${RANDOM}${RANDOM}" | shasum -a 256 | cut -c1-64
    ;;
  exec)
    # The forge-side registration: the secret arrives on stdin, never in argv; the UUID it
    # prints is a function of the secret, so the same secret gives the same UUID. Like the
    # real CLI, it takes exactly 40 bytes: any other length is refused, a trailing newline too.
    # The arguments after `register` are parsed the way urfave/cli v3 parses them (parseFlags in
    # command_parse.go, the forge's CLI): --flag=value sets a flag; --secret-stdin, --name,
    # --labels, --scope, --version, --secret and --secret-file without `=` take the NEXT token as
    # their value, even one that starts with --; --keep-labels and --ephemeral are booleans; any
    # other bare token is an ignored positional. The name defaults to runner. The secret is read
    # from stdin only when --secret-stdin is set. A successful registration stores its name in
    # ${T_STATE}/runner_name, as the forge's action_runner row takes it.
    case " $* " in
      *" forgejo-cli actions register "*)
        reg=()
        seen=0
        for a in "$@"; do
          if [ "${seen}" = 1 ]; then reg+=("$a"); elif [ "$a" = register ]; then seen=1; fi
        done
        name=runner
        labels="[]"
        secret_stdin=0
        i=0
        while [ "${i}" -lt "${#reg[@]}" ]; do
          tok="${reg[i]}"
          i=$((i + 1))
          case "${tok}" in
            --*=*) flag="${tok%%=*}"; val="${tok#*=}" ;;
            --secret-stdin | --name | --labels | --scope | --version | --secret | --secret-file)
              [ "${i}" -lt "${#reg[@]}" ] || { echo "Error: flag needs an argument: ${tok}" >&2; exit 1; }
              flag="${tok}"; val="${reg[i]}"; i=$((i + 1)) ;;
            *) continue ;;  # the booleans (--keep-labels, --ephemeral) and ignored positionals
          esac
          case "${flag}" in
            --secret-stdin) secret_stdin=1 ;;
            --name) name="${val}" ;;
            --labels) labels="${val}" ;;
          esac
        done
        if [ "${secret_stdin}" = 1 ]; then
          secret="$(cat; printf x)"
          secret="${secret%x}"
        else
          secret=""
        fi
        bytes="$(printf '%s' "${secret}" | wc -c | tr -d ' ')"
        echo "nerdctl register stdin-bytes=${bytes}" >>"${T_LOG}"
        [ "${bytes}" = 40 ] || { echo "Error: the secret must be exactly 40 characters long, not ${bytes}" >&2; exit 1; }
        [ ! -e "${T_STATE}/register_transient" ] || { echo "Error: Post \"https://forge.home.arpa/api/v1/runner\": dial tcp 127.0.0.1:3300: connect: connection refused" >&2; exit 1; }
        [ ! -e "${T_STATE}/register_fail" ] || { echo "Error: the forge refused the runner's registration: unknown label" >&2; exit 1; }
        hash="$(printf '%s' "${secret}" | shasum -a 256 | cut -c1-32)"
        printf '%s\n' "${name}" >"${T_STATE}/runner_name"
        printf '%s\n' "${labels}" >"${T_STATE}/runner_labels"
        printf '%s-%s-%s-%s-%s\n' "${hash:0:8}" "${hash:8:4}" "${hash:12:4}" "${hash:16:4}" "${hash:20:12}"
        ;;
      *" psql "*)
        # the forge's database query (forgejo_db_query): the SQL arrives on stdin and is logged.
        # The name query answers the stored runner names, one per line, as the action_runner table
        # has them; the agent_labels query answers the stored labels as a JSON array (Go's json.Marshal
        # form). The two are told apart by the SQL text.
        sql="$(cat)"
        echo "nerdctl psql stdin: ${sql}" >>"${T_LOG}"
        [ ! -e "${T_STATE}/psql_fail" ] || { echo "psql: error: the stub's query failed" >&2; exit 1; }
        case "${sql}" in
          *agent_labels*)
            if [ -e "${T_STATE}/runner_label_rows" ]; then cat "${T_STATE}/runner_label_rows"
            elif [ -e "${T_STATE}/runner_labels" ]; then
              stored="$(cat "${T_STATE}/runner_labels")"
              if [ "${stored}" = "[]" ]; then echo "[]"
              else
                json=""
                IFS=',' read -r -a labels <<<"${stored}"
                for l in "${labels[@]}"; do json="${json:+${json},}\"${l}\""; done
                echo "[${json}]"
              fi
            else echo '["debian","node"]'; fi
            ;;
          *)
            if [ -e "${T_STATE}/runner_rows" ]; then cat "${T_STATE}/runner_rows"
            elif [ -e "${T_STATE}/runner_name" ]; then cat "${T_STATE}/runner_name"
            else echo services-runner; fi
            ;;
        esac
        ;;
    esac
    ;;
  compose) ;;
  create) echo "ctr-runner-binary" ;;
  cp)
    [ "${2:-}" = "ctr-runner-binary:/bin/forgejo-runner" ] || { echo "nerdctl stub: unexpected cp: $*" >&2; exit 64; }
    echo "forgejo-runner binary" >"$3"
    ;;
  rm) ;;
  restart) ;;
  *) echo "nerdctl stub: unexpected call: $*" >&2; exit 64 ;;
esac
EOF
  t_vm_stub systemctl <<'EOF'
echo "systemctl $*" >>"${T_LOG}"
case "${1:-}" in
  cat) [ -e "${T_VM}/etc/systemd/system/forgejo-runner.service" ] ;;
esac
EOF
  # nsenter -t <pid> -n ip -4 {route show default | route del default via <gw> dev <dev> | addr show dev <dev>}:
  # the network namespace of a container (issue 119). Its routes are $T_STATE/netns/<pid>/routes, one
  # "default via <gw> dev <dev>" per line; absent, Forgejo's (pid 4242) namespace holds the front route alone
  # (via 10.4.2.1 on eth1) and Postgres's (pid 4243) the internal one alone (via 10.4.1.1 on eth0). The addresses
  # of a device are $T_STATE/netns/<pid>/addr-<dev>, one IPv4 address, or none when absent. route_del_fail:
  # every route del fails.
  t_vm_stub nsenter <<'EOF'
echo "nsenter $*" >>"${T_LOG}"
if [ "${1:-}" != "-t" ] || [ "${3:-}" != "-n" ] || [ "${4:-}" != "ip" ] || [ "${5:-}" != "-4" ]; then
  echo "nsenter stub: unexpected call: $*" >&2
  exit 64
fi
pid="$2"
ns="${T_STATE}/netns/${pid}"
routes="${ns}/routes"
shift 5
current() {
  if [ -e "${routes}" ]; then cat "${routes}"
  elif [ "${pid}" = 4243 ]; then echo "default via 10.4.1.1 dev eth0"
  else echo "default via 10.4.2.1 dev eth1"; fi
}
case "$*" in
  "route show default") current ;;
  "route del default via "*" dev "*)
    [ "$#" -eq 7 ] || { echo "nsenter stub: unexpected route del: $*" >&2; exit 64; }
    [ ! -e "${T_STATE}/route_del_fail" ] || { echo "RTNETLINK answers: Operation not permitted" >&2; exit 2; }
    if ! current | grep -qxF -- "default via $5 dev $7"; then echo "RTNETLINK answers: No such process" >&2; exit 2; fi
    mkdir -p "${ns}"
    current | grep -vxF -- "default via $5 dev $7" >"${routes}.new" || true
    mv "${routes}.new" "${routes}"
    ;;
  "addr show dev "*)
    [ "$#" -eq 4 ] || { echo "nsenter stub: unexpected addr show: $*" >&2; exit 64; }
    if [ -e "${ns}/addr-$4" ]; then printf '    inet %s/24 brd 10.4.2.255 scope global %s\n' "$(cat "${ns}/addr-$4")" "$4"; fi
    ;;
  *) echo "nsenter stub: unexpected call: $*" >&2; exit 64 ;;
esac
EOF
}

# t_stub_uv: `uv python find --managed-python 3.15` prints the container's python3;
# any other form fails.
t_stub_uv() {
  local py
  py="$(command -v python3)"
  t_stub uv <<EOF
echo "uv \$*" >>"\${T_LOG}"
if [ "\$*" = "python find --managed-python 3.15" ]; then
  echo "${py}"
  exit 0
fi
echo "uv stub: unexpected call: \$*" >&2
exit 64
EOF
}

# t_stub_sparse_helper: `uv python find` prints a wrapper around the container's python3, which
# runs every call as python3 does. A call of lib/sparse_image.py is logged as "sparse <subcommand>
# <args>" before it runs. After a successful `copy`, the wrapper applies the test's hooks to the
# copy, the test-only stand-in for a copy that goes wrong or a VM that starts during the copy:
#   copy_corrupt   the copy's first byte is altered, so its hash differs from the source's
#   copy_start_vm  the VM is recorded as running while the copy has just finished
# It is the only test seam: no production code reads an environment variable to pick a program.
t_stub_sparse_helper() {
  export T_REAL_PY
  T_REAL_PY="$(command -v python3)"
  t_stub python-wrap <<'EOF'
helper=0
case "${2:-}" in */sparse_image.py) helper=1 ;; esac
if [ "${helper}" = 1 ]; then echo "sparse ${3:-} ${4:-} ${5:-}" >>"${T_LOG}"; fi
"${T_REAL_PY}" "$@"
rc=$?
if [ "${helper}" = 1 ] && [ "${rc}" = 0 ] && [ "${3:-}" = copy ]; then
  if [ -e "${T_STATE}/copy_corrupt" ]; then printf 'X' | dd of="$5" bs=1 count=1 conv=notrunc 2>/dev/null; fi
  if [ -e "${T_STATE}/copy_start_vm" ]; then
    sed 's/"status":"Stopped"/"status":"Running"/' "${T_STATE}/instances.json" >"${T_STATE}/instances.new"
    mv "${T_STATE}/instances.new" "${T_STATE}/instances.json"
  fi
fi
exit "${rc}"
EOF
  t_stub uv <<'EOF'
echo "uv $*" >>"${T_LOG}"
if [ "$*" = "python find --managed-python 3.15" ]; then
  echo "${T_STUBS}/python-wrap"
  exit 0
fi
echo "uv stub: unexpected call: $*" >&2
exit 64
EOF
}

# t_stub_sysctl: `sysctl -n kern.boottime` prints a boot time of $T_BOOT_SEC.
t_stub_sysctl() {
  export T_BOOT_SEC="${T_BOOT_SEC:-1700000000}"
  t_stub sysctl <<'EOF'
if [ "$*" = "-n kern.boottime" ]; then
  echo "{ sec = ${T_BOOT_SEC}, usec = 123456 } Tue Nov 14 22:13:20 2023"
  exit 0
fi
echo "sysctl stub: unexpected call: $*" >&2
exit 64
EOF
}

# t_stub_tmutil: logs each call. `isexcluded <dir>` reports [Excluded] when the file
# $T_STATE/excluded holds the directory, [Included] otherwise; `addexclusion <dir>`
# records it.
t_stub_tmutil() {
  t_stub tmutil <<'EOF'
echo "tmutil $*" >>"${T_LOG}"
case "${1:-}" in
  isexcluded)
    if grep -qxF -- "$2" "${T_STATE}/excluded" 2>/dev/null; then
      echo "[Excluded]    $2"
    else
      echo "[Included]    $2"
    fi
    ;;
  addexclusion)
    if [ "$#" -ne 2 ]; then echo "tmutil stub: expected 'addexclusion <dir>'" >&2; exit 64; fi
    echo "$2" >>"${T_STATE}/excluded"
    ;;
  *) echo "tmutil stub: unexpected call: $*" >&2; exit 64 ;;
esac
EOF
}

# t_stub_limactl: logs each call. State, all under $T_STATE:
#   instances.json  what `limactl list --json` prints (one JSON object per line)
#   disks.json      what `limactl disk list --json` prints
#   vm_address      the address the VM reports on its shared interface
#   appini          present when the data disk holds forgejo/conf/app.ini
#   start_fail      present when `limactl start` exits 1 without starting the VM
# `limactl create` copies the template it is given to $T_STATE/created.yaml.
t_stub_limactl() {
  t_stub limactl <<'EOF'
echo "limactl $*" >>"${T_LOG}"
case "${1:-}" in
  list)
    [ "$*" = "list --json" ] || { echo "limactl stub: unexpected: $*" >&2; exit 64; }
    cat "${T_STATE}/instances.json" 2>/dev/null
    ;;
  disk)
    case "${2:-}" in
      list) cat "${T_STATE}/disks.json" 2>/dev/null ;;
      create)
        # limactl disk create <name> --size <size> --format raw
        if [ "$#" -ne 7 ] || [ "$4" != "--size" ] || [ "$6" != "--format" ] || [ "$7" != "raw" ]; then
          echo "limactl stub: unexpected: $*" >&2
          exit 64
        fi
        printf '{"name":"%s","size":1,"dir":"%s/.lima/_disks/%s"}\n' "$3" "${HOME}" "$3" >>"${T_STATE}/disks.json"
        mkdir -p "${HOME}/.lima/_disks/$3"
        : >"${HOME}/.lima/_disks/$3/datadisk"
        ;;
      import)
        # limactl disk import <name> <image>: a new disk made from the image, as a copy.
        if [ "$#" -ne 4 ] || [ -e "${HOME}/.lima/_disks/$3" ]; then
          echo "limactl stub: unexpected or existing: $*" >&2
          exit 64
        fi
        mkdir -p "${HOME}/.lima/_disks/$3"
        cp "$4" "${HOME}/.lima/_disks/$3/datadisk"
        printf '{"name":"%s","size":274877906944,"dir":"%s/.lima/_disks/%s"}\n' "$3" "${HOME}" "$3" >>"${T_STATE}/disks.json"
        ;;
      *) echo "limactl stub: unexpected: $*" >&2; exit 64 ;;
    esac
    ;;
  start)
    [ ! -e "${T_STATE}/start_fail" ] || { echo "limactl stub: start failed" >&2; exit 1; }
    sed 's/"status":"Stopped"/"status":"Running"/' "${T_STATE}/instances.json" >"${T_STATE}/instances.new"
    mv "${T_STATE}/instances.new" "${T_STATE}/instances.json"
    ;;
  stop)
    sed 's/"status":"Running"/"status":"Stopped"/' "${T_STATE}/instances.json" >"${T_STATE}/instances.new"
    mv "${T_STATE}/instances.new" "${T_STATE}/instances.json"
    ;;
  delete) : >"${T_STATE}/instances.json" ;;
  create)
    for last in "$@"; do :; done
    cp "${last}" "${T_STATE}/created.yaml"
    disk="$(grep -m1 '^ *- name:' "${last}" | sed 's/.*"\(.*\)".*/\1/')"
    t_instance_record services Stopped "${disk}" >"${T_STATE}/instances.json"
    ;;
  shell)
    shift 2   # shell <vm>
    [ "${1:-}" = "--" ] && shift
    # a stopped VM has no guest to run commands in: limactl shell fails, as the real one does
    if [ -e "${T_STATE}/instances.json" ] && grep -q '"status":"Stopped"' "${T_STATE}/instances.json"; then
      echo "limactl: instance is not running" >&2
      exit 1
    fi
    case "$*" in
      "ip -j -4 addr show dev eth0")
        echo "[{\"ifname\":\"eth0\",\"addr_info\":[{\"family\":\"inet\",\"local\":\"$(cat "${T_STATE}/vm_address")\"}]}]"
        ;;
      "sudo test -f /srv/services/forgejo/conf/app.ini")
        [ -e "${T_STATE}/appini" ] || [ -e "${T_VM}/srv/services/forgejo/conf/app.ini" ]
        ;;
      "sudo nerdctl ps -q") cat "${T_STATE}/ps" 2>/dev/null; exit 0 ;;
      # the service states `status` reads: the containers listed (default both), each one's
      # inspect state (default running; state-<name>.json overrides it), the health endpoint
      # (healthz.json, or healthz.fail for a failed request), the runner unit's ActiveState,
      # and the guest's eth0 MAC (guest_mac; ip_fail makes the read fail)
      "sudo nerdctl ps -a --format {{.Names}}") if [ -e "${T_STATE}/containers" ]; then cat "${T_STATE}/containers"; else printf 'forgejo\npostgres\n'; fi ;;
      "sudo nerdctl inspect forgejo" | "sudo nerdctl inspect postgres")
        name="${!#}"
        # the defaults: Forgejo on both forge networks, its namespace the pid 4242 (nsenter below); Postgres on
        # forge-internal alone, pid 4243 (issue 119: the route pin changes Forgejo's routes and never Postgres's)
        if [ -e "${T_STATE}/state-${name}.json" ]; then cat "${T_STATE}/state-${name}.json"
        elif [ "${name}" = forgejo ]; then echo '[{"State":{"Running":true,"Status":"running","Pid":4242},"NetworkSettings":{"Networks":{"forgejo_forge-front":{"IPAddress":"10.4.2.2"},"forgejo_forge-internal":{"IPAddress":"10.4.1.2"}}}}]'
        else echo '[{"State":{"Running":true,"Status":"running","Pid":4243},"NetworkSettings":{"Networks":{"forgejo_forge-internal":{"IPAddress":"10.4.1.3"}}}}]'; fi ;;
      "curl -fsS http://127.0.0.1:"*"/api/healthz")
        if [ -e "${T_STATE}/healthz.fail" ]; then echo "curl: (22) The requested URL returned error: 503" >&2; exit 22; fi
        if [ -e "${T_STATE}/healthz.json" ]; then cat "${T_STATE}/healthz.json"; else echo '{"status":"pass","checks":{"database:ping":[{"status":"pass"}]}}'; fi ;;
      "systemctl show -p ActiveState --value forgejo-runner.service") cat "${T_STATE}/runner_state" 2>/dev/null || echo active ;;
      "ip -j link show eth0")
        if [ -e "${T_STATE}/ip_fail" ]; then echo "ip: cannot read eth0" >&2; exit 1; fi
        echo "[{\"ifindex\":2,\"ifname\":\"eth0\",\"address\":\"$(cat "${T_STATE}/guest_mac" 2>/dev/null || echo 52:55:55:a1:b2:c3)\"}]" ;;
      "sudo nerdctl network ls --format {{.Name}}") if [ -e "${T_STATE}/networks" ]; then cat "${T_STATE}/networks"; else printf 'bridge\nhost\nnone\n'; fi ;;
      # the forge networks as nerdctl inspects them; without a network-inspect.json, the front network on its
      # defined subnet with its gateway (the route pin reads that gateway, issue 119)
      "sudo nerdctl network inspect "*)
        if [ -e "${T_STATE}/network-inspect.json" ]; then cat "${T_STATE}/network-inspect.json"
        else echo '[{"Name":"forgejo_forge-front","IPAM":{"Config":[{"Subnet":"10.4.2.0/24","Gateway":"10.4.2.1"}]}}]'; fi ;;
      "sudo nerdctl inspect "*) cat "${T_STATE}/inspect.json" ;;
      "sudo nerdctl exec forgejo forgejo --version") cat "${T_STATE}/forgejo_version" ;;
      "sudo "*)
        # the services VM's own commands (t_install_vm_stubs)
        shift   # sudo
        exec vm-exec "$@"
        ;;
      *) echo "limactl stub: unexpected shell call: $*" >&2; exit 64 ;;
    esac
    ;;
  *) echo "limactl stub: unexpected call: $*" >&2; exit 64 ;;
esac
EOF
}

# t_stub_defaults: `defaults export /Library/Preferences/com.apple.TimeMachine -` prints the
# XML plist in $T_STATE/tm.plist, and exits 1 when that file is absent (no preferences
# readable); any other form fails.
t_stub_defaults() {
  t_stub defaults <<'EOF'
echo "defaults $*" >>"${T_LOG}"
if [ "$*" = "export /Library/Preferences/com.apple.TimeMachine -" ]; then
  [ -f "${T_STATE}/tm.plist" ] || { echo "defaults stub: no Time Machine preferences" >&2; exit 1; }
  cat "${T_STATE}/tm.plist"
  exit 0
fi
echo "defaults stub: unexpected call: $*" >&2
exit 64
EOF
}

# t_tm_plist <state>...: write a Time Machine preferences plist with one destination per
# argument, each with that LastKnownEncryptionState.
t_tm_plist() {
  local state n=0
  {
    echo '<?xml version="1.0" encoding="UTF-8"?>'
    echo '<plist version="1.0"><dict><key>Destinations</key><array>'
    for state in "$@"; do
      n=$((n + 1))
      printf '<dict><key>DestinationID</key><string>DEST-%s</string><key>LastKnownEncryptionState</key><string>%s</string></dict>' "${n}" "${state}"
    done
    echo '</array></dict></plist>'
  } >"${T_STATE}/tm.plist"
}

# t_stub_lsof: prints $T_STATE/lsof.out (the -F p output) and exits 1 when it is empty.
t_stub_lsof() {
  t_stub lsof <<'EOF'
echo "lsof $*" >>"${T_LOG}"
[ "$*" = "-nP -F pc -iTCP:${T_FORGE_PORT:-3300} -sTCP:LISTEN" ] || { echo "lsof stub: unexpected call: $*" >&2; exit 64; }
if [ -s "${T_STATE}/lsof.out" ]; then cat "${T_STATE}/lsof.out"; else exit 1; fi
EOF
}

# t_write_identities <projects_dir as written in the file>
t_write_identities() {
  mkdir -p "${HOME}/.config/vergil"
  printf 'default_identity = "user"\nprojects_dir = "%s"\n\n[identities.user]\nvm_instance = "user"\n' "$1" \
    >"${HOME}/.config/vergil/identities.toml"
}

# t_write_config <KEY=VALUE>...
t_write_config() {
  mkdir -p "${HOME}/.config/vergil-services"
  printf '%s\n' "$@" >"${HOME}/.config/vergil-services/config.env"
}

# t_instance_record <name> <status> <disk> [portForwards JSON] [hostAgentPID]: print one
# `limactl list --json` record, on one line, under the top-level keys Lima 2.3.1 reports:
# name, status, arch, cpus, vmType, dir, hostAgentPID, sshLocalPort and config. config
# holds additionalDisks (none when <disk> is empty) and, when given, portForwards.
# hostAgentPID defaults to T_HA_PID. Exported, so a stub script can call it too.
t_instance_record() {
  local name="$1" status="$2" disk="$3" forwards="${4:-}" pid="${5:-${T_HA_PID}}"
  local disks="[]" extra=""
  [ -n "${disk}" ] && disks="[{\"name\":\"${disk}\"}]"
  [ -n "${forwards}" ] && extra=",\"portForwards\":${forwards}"
  printf '{"name":"%s","status":"%s","arch":"aarch64","cpus":4,"vmType":"vz","dir":"%s/.lima/%s","hostAgentPID":%s,"sshLocalPort":60022,"config":{"additionalDisks":%s%s}}\n' \
    "${name}" "${status}" "${HOME}" "${name}" "${pid}" "${disks}" "${extra}"
}
export -f t_instance_record

# t_instances <name> <status> <disk>: one running or stopped instance with a disk.
t_instances() {
  t_instance_record "$1" "$2" "$3" >"${T_STATE}/instances.json"
  mkdir -p "${HOME}/.lima/$1"
}

# t_disk <name>: register a data disk, its directory outside every protected path.
t_disk() {
  printf '{"name":"%s","size":274877906944,"dir":"%s/.lima/_disks/%s"}\n' "$1" "${HOME}" "$1" \
    >>"${T_STATE}/disks.json"
  mkdir -p "${HOME}/.lima/_disks/$1"
  : >"${HOME}/.lima/_disks/$1/datadisk"
}

# t_setup_services: the setup the lifecycle checks share: every stub, an identities.toml
# whose projects_dir is written with a leading ~, a fake Mac /etc/hosts that maps the forge
# to 127.0.0.1 (T_ETC_HOSTS, which SERVICES_ETC_HOSTS points the CLI at), the address the
# VM reports, and T_LIBS, the snippet that sources the libraries and loads the config.
t_setup_services() {
  t_stub_uv
  t_stub_sysctl
  t_stub_tmutil
  t_stub_limactl
  t_stub_lsof
  # shellcheck disable=SC2088 # a literal ~ is what identities.toml holds
  t_write_identities "~/dev/projects"
  mkdir -p "${HOME}/dev/projects"
  T_ETC_HOSTS="${T_TMP}/etc-hosts"
  printf '127.0.0.1 localhost\n127.0.0.1 forge.home.arpa\n' >"${T_ETC_HOSTS}"
  export SERVICES_ETC_HOSTS="${T_ETC_HOSTS}"
  echo 192.168.104.1 >"${T_STATE}/vm_address"
  export T_LIBS="source '${T_ROOT}/lib/config.sh'; source '${T_ROOT}/lib/disk.sh'; source '${T_ROOT}/lib/hosts.sh'; source '${T_ROOT}/lib/vm.sh'; config_load || exit 9"
}

# t_run <bash snippet>: run it in a clean bash with the stubs on PATH; sets T_OUT, T_RC.
t_run() {
  T_OUT="$(bash -c "$1" 2>&1)"
  T_RC=$?
}

t_pass() { T_COUNT=$((T_COUNT + 1)); echo "ok   $1"; }
t_fail() {
  T_COUNT=$((T_COUNT + 1))
  T_FAILS=$((T_FAILS + 1))
  echo "FAIL $1"
  [ -n "${2:-}" ] && printf '     %s\n' "${2//$'\n'/$'\n     '}"
}

# t_expect_rc <expected rc> <description>: checks T_RC from the last t_run.
t_expect_rc() {
  if [ "${T_RC}" = "$1" ]; then t_pass "$2"; else t_fail "$2" "expected rc $1, got ${T_RC}; output: ${T_OUT}"; fi
}

# t_expect_out <fixed string> <description>: the last t_run's output contains it.
t_expect_out() {
  if [[ "${T_OUT}" == *"$1"* ]]; then t_pass "$2"; else t_fail "$2" "output lacks '$1'; output: ${T_OUT}"; fi
}

t_expect_no_out() {
  if [[ "${T_OUT}" != *"$1"* ]]; then t_pass "$2"; else t_fail "$2" "output has '$1'; output: ${T_OUT}"; fi
}

# t_expect_log <fixed string> <description>: a stub saw a call containing it.
t_expect_log() {
  if grep -qF -- "$1" "${T_LOG}"; then t_pass "$2"; else t_fail "$2" "no logged call contains '$1'; log: $(cat "${T_LOG}")"; fi
}

t_expect_no_log() {
  if ! grep -qF -- "$1" "${T_LOG}"; then t_pass "$2"; else t_fail "$2" "a logged call contains '$1'; log: $(cat "${T_LOG}")"; fi
}

# t_expect_test <description> <test(1) arguments>: for example `! -e FILE`.
t_expect_test() {
  local desc="$1"
  shift
  if [ "$@" ]; then t_pass "${desc}"; else t_fail "${desc}" "[ $* ] is false"; fi
}

t_expect_eq() {
  if [ "$1" = "$2" ]; then t_pass "$3"; else t_fail "$3" "expected '$2', got '$1'"; fi
}

# t_summary: print the totals; the check's exit status.
t_summary() {
  echo "${T_COUNT} checks, ${T_FAILS} failed"
  [ "${T_FAILS}" -eq 0 ]
}

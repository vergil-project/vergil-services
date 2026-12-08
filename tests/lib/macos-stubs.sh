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
  mkdir -p "${HOME}/.config" "${T_STUBS}" "${T_STATE}"
  : >"${T_LOG}"
  t_install_bsd_stubs
  export PATH="${T_STUBS}:${PATH}"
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
      *) echo "limactl stub: unexpected: $*" >&2; exit 64 ;;
    esac
    ;;
  start)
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
    printf '{"name":"services","status":"Stopped","instanceDir":"%s/.lima/services","config":{"additionalDisks":[{"name":"%s"}]}}\n' \
      "${HOME}" "${disk}" >"${T_STATE}/instances.json"
    ;;
  shell)
    shift 2   # shell <vm>
    [ "${1:-}" = "--" ] && shift
    case "$*" in
      "ip -j -4 addr show dev eth0")
        echo "[{\"ifname\":\"eth0\",\"addr_info\":[{\"family\":\"inet\",\"local\":\"$(cat "${T_STATE}/vm_address")\"}]}]"
        ;;
      "sudo test -f /srv/services/forgejo/conf/app.ini")
        [ -e "${T_STATE}/appini" ]
        ;;
      "sudo nerdctl ps -q") cat "${T_STATE}/ps" 2>/dev/null; exit 0 ;;
      "sudo nerdctl network ls --format {{.Name}}") echo bridge ;;
      "sudo nerdctl network inspect "*) cat "${T_STATE}/network-inspect.json" ;;
      "sudo nerdctl inspect "*) cat "${T_STATE}/inspect.json" ;;
      *) echo "limactl stub: unexpected shell call: $*" >&2; exit 64 ;;
    esac
    ;;
  *) echo "limactl stub: unexpected call: $*" >&2; exit 64 ;;
esac
EOF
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

# t_instances <name> <status> <disk>: one running or stopped instance with a disk.
t_instances() {
  printf '{"name":"%s","status":"%s","instanceDir":"%s/.lima/%s","config":{"additionalDisks":[{"name":"%s"}]}}\n' \
    "$1" "$2" "${HOME}" "$1" "$3" >"${T_STATE}/instances.json"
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

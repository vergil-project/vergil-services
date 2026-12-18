#!/usr/bin/env bash
# tests/check-operating-docs.sh - the live checks in docs/operating.md (issue #37). Their ```sh
# blocks run on the Mac against the services VM, so this check extracts them and pins what they
# must say: no `nft -n` (it prints numbers, not the names the patterns expect), no `nerdctl exec`
# (its exit status is 1 whatever the probe's inner code; database reads through `psql -U forgejo` are exempt, as they are not probes), no address of a VM that is not there,
# every block parses, and the checking section probes from a `nerdctl run --rm` container.
set -uo pipefail
# shellcheck source=/dev/null
source "$(dirname "$0")/lib/macos-stubs.sh"

t_init

DOC="${T_ROOT}/docs/operating.md"
BLOCKS="${T_TMP}/sh-blocks"
ALL="${T_TMP}/all-blocks.sh"
SECTION="${T_TMP}/checking-section.md"
mkdir -p "${BLOCKS}"

# Each ```sh block becomes its own file; a block that is empty still gets a file, so it is checked.
awk -v dir="${BLOCKS}" '
  /^```sh$/ && !inblock { n++; f = sprintf("%s/block-%03d.sh", dir, n); printf "" > f; inblock = 1; next }
  /^```/ && inblock { inblock = 0; next }
  inblock { print >> f }
' "${DOC}"

shopt -s nullglob
files=("${BLOCKS}"/block-*.sh)
shopt -u nullglob
t_expect_test "docs/operating.md has sh blocks to check" "${#files[@]}" -gt 0

: >"${ALL}"
for f in "${files[@]}"; do cat "${f}" >>"${ALL}"; done

# t_expect_grep <match|none> <description> <file> <grep arguments...>: the pattern is in the file
# (match) or is not (none). A grep error fails the check, whatever it wanted.
t_expect_grep() {
  local want="$1" desc="$2" file="$3"
  shift 3
  local hits rc
  hits="$(grep "$@" "${file}")"
  rc=$?
  case "${rc}" in
    0) if [ "${want}" = match ]; then t_pass "${desc}"; else t_fail "${desc}" "a line matches: ${hits}"; fi ;;
    1) if [ "${want}" = none ]; then t_pass "${desc}"; else t_fail "${desc}" "no line matches in ${file}"; fi ;;
    *) t_fail "${desc}" "grep failed with status ${rc}" ;;
  esac
}

# (a) nft prints names only without -n: no nft invocation in a block takes an -n or -nn flag
t_expect_grep none "no sh block runs nft with -n or -nn (it prints numbers, not names)" "${ALL}" \
  -E '(^|[^[:alnum:]_.-])nft( [^|;&]*)? -[[:alpha:]]*n( |$)'
# (b) the probe's exit status must come from a container run, not from nerdctl exec
# Database reads through psql are exempt: they are data reads, not probes, so no exit status is taken.
NO_DB="${T_TMP}/no-db-reads.sh"
grep -v -F 'psql -U forgejo' "${ALL}" > "${NO_DB}"
rc=$?
if [[ ${rc} -gt 1 ]]; then
  echo "grep failed filtering database reads (exit ${rc})" >&2
  exit 1
fi
t_expect_grep none "no sh block but a database read runs nerdctl exec (its status hides the probe's inner exit code)" "${NO_DB}" \
  -F 'nerdctl exec'
t_expect_grep match "the database read-back block runs psql -U forgejo -d forgejo -At" "${ALL}" \
  -F 'psql -U forgejo -d forgejo -At'
# (c) no VM is behind 192.168.104.3 on user-v2; V1 tests reaching another VM
t_expect_grep none "no sh block probes 192.168.104.3 (no VM is behind it)" "${ALL}" \
  -F '192.168.104.3'
# (d) every block is valid bash
for f in "${files[@]}"; do
  t_run "bash -n '${f}'"
  t_expect_rc 0 "$(basename "${f}") parses with bash -n"
done
# (e) the checking section probes from throwaway containers
awk '/^### Checking the services VM after a restart$/ { on = 1; next } /^##+ / { on = 0 } on' "${DOC}" >"${SECTION}"
t_expect_grep match "the checking section probes from a nerdctl run --rm container" "${SECTION}" \
  -F 'nerdctl run --rm'
# (f) the blocked classifier reads the probe's stderr for "Connection refused": exit 1 is a refusal only with it
t_expect_grep match "the blocked classifier tests its stderr for Connection refused" "${SECTION}" \
  -F "grep -Fq 'Connection refused' <<<\"\${err}\""
# (g) the IPv6 input rule's pattern, taken from the doc, accepts the interface set in either order,
# because nft prints the set in the order the rule was written, and rejects another interface
ipv6="$(awk -F"'" '/input: IPv6 from a bridge dropped/ { print $2 }' "${ALL}")"
if [ -n "${ipv6}" ]; then t_pass "the IPv6 input rule's pattern is read from the doc"; else t_fail "the IPv6 input rule's pattern is read from the doc" "no pattern found"; fi
for set in '{ "lo", "eth0" }' '{ "eth0", "lo" }'; do
  if grep -Eq "${ipv6}" <<<"iifname != ${set} meta nfproto ipv6 counter drop"; then
    t_pass "the IPv6 input pattern matches iifname != ${set}"
  else
    t_fail "the IPv6 input pattern matches iifname != ${set}" "pattern: ${ipv6}"
  fi
done
if grep -Eq "${ipv6}" <<<'iifname != { "lo", "eth1" } meta nfproto ipv6 counter drop'; then
  t_fail "the IPv6 input pattern rejects an interface other than lo and eth0" "pattern: ${ipv6}"
else
  t_pass "the IPv6 input pattern rejects an interface other than lo and eth0"
fi
# (g2) the rootless job runtime runs through limactl shell --workdir /: limactl shell starts in the
# human's guest home, which the runner user cannot enter, so podman fails there with cannot chdir.
# No other sh block runs sudo -u through the plain vm function, which starts in that home.
NETS="${T_TMP}/networks-section.md"
awk '/^### Checking the container networks live$/ { on = 1; next } /^##+ / { on = 0 } on' "${DOC}" >"${NETS}"
t_expect_grep match "the rootless job runtime runs through limactl shell --workdir /" "${NETS}" \
  -F "limactl shell --workdir / \"\${VM}\" -- sudo -u runner env XDG_RUNTIME_DIR=/run/user/2000 podman run --rm docker.io/library/alpine true; echo \"job runtime: exit \$?\""
t_expect_grep none "no sh block runs sudo -u through the plain vm function" "${ALL}" \
  -E '(^|[;&|] *)vm .*sudo -u'
# (h) the after-restart check and the live network list both name the five expected networks
t_expect_grep match "the after-restart check expects the five networks, host and none included" "${ALL}" \
  -F "\"\${nets}\" = \"bridge forgejo_forge-front forgejo_forge-internal host none\""
t_expect_grep match "the live network check says it expects five network names" "${DOC}" \
  -F "Expected: five network names (\`bridge\`, \`forgejo_forge-front\`, \`forgejo_forge-internal\`, \`host\`, \`none\`)"
t_expect_grep none "the live network check no longer says three network names" "${DOC}" \
  -F 'three network names'

# (i) the listener check: the after-restart script's unexpected_listeners function, taken from the doc,
# is run on `ss -ltnpH` fixtures. The expected listeners pass; any other is named; a missing process
# name does not pass; and a doc with no listener check fails here.
FN="${T_TMP}/unexpected-listeners.sh"
awk '/^unexpected_listeners\(\) \{$/ { on = 1 } on { print } on && /^\}$/ { exit }' "${ALL}" >"${FN}"
if [ -s "${FN}" ]; then t_pass "the after-restart script defines unexpected_listeners"; else t_fail "the after-restart script defines unexpected_listeners" "no function found"; fi
EXPECTED_SS='LISTEN 0 128 0.0.0.0:22 0.0.0.0:* users:(("sshd",pid=1,fd=3))
LISTEN 0 128 [::]:22 [::]:* users:(("sshd",pid=1,fd=4))
LISTEN 0 4096 192.168.104.1:3300 0.0.0.0:* users:(("nerdctl",pid=2,fd=5))
LISTEN 0 4096 127.0.0.1:3300 0.0.0.0:* users:(("nerdctl",pid=2,fd=6))
LISTEN 0 4096 127.0.0.53:53 0.0.0.0:* users:(("systemd-resolve",pid=3,fd=15))
LISTEN 0 4096 127.0.0.54:53 0.0.0.0:* users:(("systemd-resolve",pid=3,fd=17))
LISTEN 0 4096 127.0.0.1:41517 0.0.0.0:* users:(("containerd",pid=4,fd=9))'
run_listeners() { printf '%s\n' "$1" | bash -c "source '${FN}'; unexpected_listeners 192.168.104.1 3300"; }
t_expect_eq "$(run_listeners "${EXPECTED_SS}")" "" "the expected listeners are all accepted"
RUNNER_SS='LISTEN 0 4096 *:45013 *:* users:(("forgejo-runner",pid=5,fd=7))'
t_expect_eq "$(run_listeners "${EXPECTED_SS}
${RUNNER_SS}")" "${RUNNER_SS}" "a runner listener on every interface is named"
PROXY_SS='LISTEN 0 4096 0.0.0.0:45015 0.0.0.0:* users:(("forgejo-runner",pid=5,fd=8))'
t_expect_eq "$(run_listeners "${PROXY_SS}")" "${PROXY_SS}" "the second runner port is named"
LOOP_SS='LISTEN 0 4096 127.0.0.1:9000 0.0.0.0:* users:(("python3",pid=6,fd=3))'
t_expect_eq "$(run_listeners "${LOOP_SS}")" "${LOOP_SS}" "a loopback listener that is not containerd is named"
WIDE_SS='LISTEN 0 4096 0.0.0.0:3300 0.0.0.0:* users:(("nerdctl",pid=2,fd=5))'
t_expect_eq "$(run_listeners "${WIDE_SS}")" "${WIDE_SS}" "the forge port on every address is named"
NOPROC_SS='LISTEN 0 128 0.0.0.0:22 0.0.0.0:*'
t_expect_eq "$(run_listeners "${NOPROC_SS}")" "${NOPROC_SS}" "a listener whose process is not shown is named"
OTHER22_SS='LISTEN 0 128 192.168.104.1:22 0.0.0.0:* users:(("sshd",pid=1,fd=3))'
t_expect_eq "$(run_listeners "${OTHER22_SS}")" "${OTHER22_SS}" "SSH on one address only is named: it must be on every address"
# ss prints a link-local scope on an address (127.0.0.53%lo): the scope is dropped before the match,
# so the stub listeners pass; the port and the process still decide, and the other cases are named
t_expect_eq "$(run_listeners 'LISTEN 0 4096 127.0.0.53%lo:53 0.0.0.0:* users:(("systemd-resolve",pid=3,fd=15))')" "" "the resolver stub 127.0.0.53%lo:53 is accepted"
t_expect_eq "$(run_listeners 'LISTEN 0 4096 127.0.0.54%lo:53 0.0.0.0:* users:(("systemd-resolve",pid=3,fd=17))')" "" "the resolver stub 127.0.0.54%lo:53 is accepted"
SCOPE_80_SS='LISTEN 0 4096 127.0.0.53%lo:80 0.0.0.0:* users:(("systemd-resolve",pid=3,fd=15))'
t_expect_eq "$(run_listeners "${SCOPE_80_SS}")" "${SCOPE_80_SS}" "a scoped stub address on another port is named"
SCOPE_PY_SS='LISTEN 0 4096 127.0.0.53%lo:53 0.0.0.0:* users:(("python3",pid=6,fd=3))'
t_expect_eq "$(run_listeners "${SCOPE_PY_SS}")" "${SCOPE_PY_SS}" "a scoped resolver address held by another process is named"
SCOPE_LOOP_SS='LISTEN 0 4096 127.0.0.1%lo:9000 0.0.0.0:* users:(("python3",pid=6,fd=3))'
t_expect_eq "$(run_listeners "${SCOPE_LOOP_SS}")" "${SCOPE_LOOP_SS}" "a scoped loopback listener that is not containerd is named"
SCOPE_FORGE_SS='LISTEN 0 4096 0.0.0.0%lo:3300 0.0.0.0:* users:(("nerdctl",pid=2,fd=5))'
t_expect_eq "$(run_listeners "${SCOPE_FORGE_SS}")" "${SCOPE_FORGE_SS}" "the forge port on every address, with a scope, is named"
# (j) the live check probes the bridges' drop, with its control, and checks the rule's counter
t_expect_grep match "the live check has the input rule for every container bridge" "${ALL}" \
  -F 'input: any container bridge to the VM itself dropped'
t_expect_grep match "the live check probes the VM itself from forge-front" "${ALL}" \
  -F 'probe forgejo_forge-front'
t_expect_grep match "the live check probes the VM itself from the default bridge" "${ALL}" \
  -F 'probe bridge'
t_expect_grep match "the live check lists the VM's TCP listeners with their processes" "${ALL}" \
  -F 'ss -ltnpH'

# (k) the nft warnings: no sh block lists the whole ruleset. The after-restart script lists the
# tables it checks; nft_table, taken from the doc, removes exactly the two warning lines that
# iptables-nft prints for ip nat and ip filter, and fails on any other stderr line or a failed listing.
t_expect_grep none "no sh block lists the whole ruleset with nft list ruleset" "${ALL}" \
  -F 'nft list ruleset'
t_expect_grep match "the expected output names no nft warning line" "${DOC}" \
  -F "No \`# Warning:\` line is expected"
NFT_FN="${T_TMP}/nft-table.sh"
awk '/^nft_table\(\) \{$/ { on = 1 } on { print } on && /^\}$/ { exit }' "${ALL}" >"${NFT_FN}"
if [ -s "${NFT_FN}" ]; then t_pass "the after-restart script defines nft_table"; else t_fail "the after-restart script defines nft_table" "no function found"; fi
# nft_case <stderr fixture, printf %b> <vm exit status>: runs nft_table with a vm stub that prints a
# table on stdout, the fixture on stderr and exits with the status; prints the output of that run.
nft_case() {
  local errf="${T_TMP}/nft-stderr" case_sh="${T_TMP}/nft-case.sh"
  printf '%b' "$1" >"${errf}"
  {
    echo 'bad() { echo "FAIL: $*" >&2; }'
    echo "vm() { echo 'table ip nat {'; echo '}'; cat '${errf}' >&2; return $2; }"
    cat "${NFT_FN}"
    echo 'nft_table ip nat; echo "status $?"'
  } >"${case_sh}"
  bash "${case_sh}" 2>&1
}
# nft_check pass|fail <description> <stderr fixture> <vm exit status>: pass means no FAIL line and
# status 0; fail means a FAIL line and status 1.
nft_check() {
  local out
  out="$(nft_case "$3" "$4")"
  if [ "$1" = pass ]; then
    if grep -q '^FAIL' <<<"${out}" || ! grep -qx 'status 0' <<<"${out}"; then t_fail "$2" "${out}"; else t_pass "$2"; fi
  else
    if grep -q '^FAIL' <<<"${out}" && grep -qx 'status 1' <<<"${out}"; then t_pass "$2"; else t_fail "$2" "${out}"; fi
  fi
}
W_NAT='# Warning: table ip nat is managed by iptables-nft, do not touch!'
W_FILTER='# Warning: table ip filter is managed by iptables-nft, do not touch!'
nft_check pass "a listing with the two known iptables-nft warnings passes" "${W_NAT}\n${W_FILTER}\n" 0
nft_check pass "a listing with no stderr passes" "" 0
nft_check pass "a listing with only the ip filter warning passes" "${W_FILTER}\n" 0
nft_check fail "a listing with another stderr line fails" "${W_NAT}\nError: something else\n" 0
nft_check fail "a warning with words added to the known line fails (the match is the whole line)" "${W_NAT} (again)\n" 0
nft_check fail "a warning for another table fails" "# Warning: table ip6 nat is managed by iptables-nft, do not touch!\n" 0
nft_check fail "a failed listing fails, with no stderr" "" 1
nft_check fail "a failed listing fails, with an error" "${W_NAT}\nError: No such file or directory\n" 1

# (l) the forge has no egress, by decision: the after-restart check probes the internet from forge-front by
# address, and that probe must time out. No block resolves a name for the internet, and no block expects a
# connection from the forge out to the internet.
t_expect_grep none "no sh block resolves a name for the internet probe (the forge has no egress)" "${ALL}" \
  -F 'one.one.one.one'
t_expect_grep match "the internet probe from forge-front is by address and must time out" "${ALL}" \
  -F 'probe forgejo_forge-front 1.1.1.1 443'
t_expect_grep match "the internet probe from forge-front is a blocked probe" "${ALL}" \
  -F 'blocked "forge-front to the internet, 1.1.1.1:443"'
t_expect_grep match "the after-restart check expects the forward drop of the forge networks' outbound connections" "${ALL}" \
  -F 'ip saddr @svc_nets oifname'
t_expect_grep match "the networks section says the forge has no egress, by decision" "${DOC}" \
  -F 'The forge has no egress, by decision.'
t_expect_grep none "the after-restart check expects no control that the forge reaches the internet" "${ALL}" \
  -F 'reaches the internet"'

# (m) the load order: the after-restart script compares wall-clock times, not the monotonic ones
# that false-failed on a rebuilt VM's first boot. started_before_firewall, taken from the doc, prints
# the name of each container whose start (nanoseconds since the epoch) is before the firewall's.
t_expect_grep none "the load-order check no longer compares monotonic start times" "${ALL}" \
  -F 'ActiveEnterTimestampMonotonic'
SBF="${T_TMP}/started-before-firewall.sh"
awk '/^started_before_firewall\(\) \{$/ { on = 1 } on { print } on && /^\}$/ { exit }' "${ALL}" >"${SBF}"
if [ -s "${SBF}" ]; then t_pass "the after-restart script defines started_before_firewall"; else t_fail "the after-restart script defines started_before_firewall" "no function found"; fi
# run_started LINES FW: the "NAME START" lines (printf %b) on stdin of started_before_firewall FW
run_started() { printf '%b' "$1" | bash -c "source '${SBF}'; started_before_firewall '$2'"; }
FW=1797242400000000000
BEFORE=1797242300000000000
AFTER_FW=1797242500000000000
t_expect_eq "$(run_started "" "${FW}")" "" "no input prints nothing (no container runs)"
t_expect_eq "$(run_started "web ${AFTER_FW}\n" "${FW}")" "" "a container that started after the firewall prints nothing"
t_expect_eq "$(run_started "forgejo ${BEFORE}\n" "${FW}")" "forgejo" "a container that started before the firewall is named"
t_expect_eq "$(run_started "web ${AFTER_FW}\nforgejo ${BEFORE}\n" "${FW}")" "forgejo" "only the container that started before the firewall is named"
t_expect_eq "$(run_started "a ${BEFORE}\nb ${AFTER_FW}\nc ${BEFORE}\n" "${FW}")" "$(printf 'a\nc')" "each container that started before the firewall is named"
t_expect_eq "$(run_started "forgejo ${FW}\n" "${FW}")" "" "a container that started at the same time as the firewall is not before it"
t_expect_eq "$(run_started "small 900\nbig 1100\n" "1000")" "small" "the comparison is numeric, not textual (900 is before 1000, 1100 is not)"

# (n) the exit status: the after-restart block's FAILS line, bad() and the tail from `# the exit status:`
# run in a small script. No FAIL line gives 0; a bad call at top level or inside a $(...) subshell gives 1.
AFTER_SH="${T_TMP}/after-restart.sh"
awk '/^```sh$/ { on = 1; next } /^```/ { on = 0 } on' "${SECTION}" >"${AFTER_SH}"
t_expect_grep match "the after-restart block marks its exit status" "${AFTER_SH}" -Fx '# the exit status:'
FAILS_LINE="$(grep -E '^FAILS=' "${AFTER_SH}")"
BAD_LINE="$(grep -E '^bad\(\) \{' "${AFTER_SH}")"
TAIL="$(awk '/^# the exit status:$/ { on = 1 } on' "${AFTER_SH}")"
if [ -n "${FAILS_LINE}" ] && [ -n "${BAD_LINE}" ] && [ -n "${TAIL}" ]; then t_pass "the after-restart block has the FAILS file, bad and the exit status"; else t_fail "the after-restart block has the FAILS file, bad and the exit status" "FAILS: ${FAILS_LINE} bad: ${BAD_LINE}"; fi
# exit_case BODY: runs the extracted lines with BODY between bad and the tail, through t_run
exit_case() {
  local script="${T_TMP}/exit-case.sh"
  { echo "${FAILS_LINE}"; echo "${BAD_LINE}"; echo "$1"; echo "${TAIL}"; } >"${script}"
  t_run "bash '${script}'"
}
exit_case 'echo ran'
t_expect_rc 0 "with no bad call, the script exits 0"
exit_case 'bad boom'
t_expect_rc 1 "with a bad call at top level, the script exits 1"
t_expect_out "FAIL: boom" "the top-level bad call still prints its FAIL line"
exit_case "x=\"\$(bad boom)\""
t_expect_rc 1 "with a bad call inside a \$(...) subshell, the script exits 1"
exit_case 'bad boom >&2'
t_expect_rc 1 "with a bad call on stderr (as nft_table makes it), the script exits 1"
t_expect_out "FAIL: boom" "the stderr bad call still prints its FAIL line"
# the doc says so, and says how to run the script
t_expect_grep match "the doc says the script exits 1 when any line printed FAIL" "${DOC}" \
  -F "The script exits 1 when any line printed \`FAIL:\`, and 0 otherwise"
t_expect_grep match "the doc says to run the script as a file with bash" "${DOC}" \
  -F 'Run it as a file with bash'

# (o) the default route at start is not deterministic, and the docs say so with their source: T1 on 2026-12-18
# (issue 119); the pin runs at every start, and the decision record says what the window assumes
DECISION="${T_ROOT}/docs/decisions/0004-migration-egress.md"
t_expect_grep match "the networks section says the default route at start is not deterministic" "${DOC}" \
  -F 'Which one the kernel lists first is not deterministic'
t_expect_grep match "the networks section cites T1 on 2026-12-18 for the default route" "${DOC}" \
  -F 'On 2026-12-18, at step 3 of T1'
t_expect_grep match "the networks section says every start of the stack pins the default route" "${DOC}" \
  -F 'Each start of the stack and each restart of Forgejo does it'
t_expect_grep match "the decision record says the default route at start is not deterministic" "${DECISION}" \
  -F 'Which one it lists first is not deterministic'
t_expect_grep match "the decision record says the window assumes the traffic leaves from the front address" "${DECISION}" \
  -F 'so they assume its traffic leaves from'
t_expect_grep match "the decision record cites T1 on 2026-12-18" "${DECISION}" \
  -F 'On 2026-12-18, at step 3 of T1'

t_summary

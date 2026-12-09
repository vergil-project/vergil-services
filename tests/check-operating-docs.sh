#!/usr/bin/env bash
# tests/check-operating-docs.sh - the live checks in docs/operating.md (issue #37). Their ```sh
# blocks run on the Mac against the services VM, so this check extracts them and pins what they
# must say: no `nft -n` (it prints numbers, not the names the patterns expect), no `nerdctl exec`
# (its exit status is 1 whatever the probe's inner code), no address of a VM that is not there,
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
t_expect_grep none "no sh block runs nerdctl exec (its status hides the probe's inner exit code)" "${ALL}" \
  -F 'nerdctl exec'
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

t_summary

#!/usr/bin/env bash
# lib/migrate.sh - the commands that move a GitHub org onto the forge (epic vergil-project/.github#2172,
# plan task 2; spec sections 3.1, 7.4 and 7.5): the migration account, the outbound window, migrate, and
# the clean-up of the migration's GitHub credential. Sourced by bin/services after lib/forge_api.sh and
# services/forgejo/setup-accounts.sh. Runs on the Mac under Bash 5 and the BSD forms of every tool.
#
# The decisions behind the commands are recorded in docs/decisions/0003-migration-credential.md (where
# Forgejo keeps the GitHub token) and docs/decisions/0004-migration-egress.md (the outbound rules).
#
# Nothing here prints, logs or writes the migration's GitHub token. It is read from a file (mode 0600), sent
# to the forge inside curl's config on stdin, and given to the VM's checks inside a script on stdin.

# shellcheck disable=SC2034 # the constants and result globals below are read by bin/services and the checks

# The migration account: an admin account that runs the migrations and nothing else, so what does not map to
# a fleet account is easy to find. Its token is minted to a file outside every repository.
FORGE_MIGRATOR_USER="migrator"
FORGE_MIGRATOR_TOKEN_NAME="vrg-migrator"
MIGRATOR_STATE=""

# The outbound window. Every rule open inserts carries this comment, which is how close and status find them
# in the chain, and every rule that opens a connection logs it under the prefix the kernel log is read for.
MIGRATE_EGRESS_TAG="vrg-migration-egress"
MIGRATE_EGRESS_LOG_PREFIX="vrg-egress "
MIGRATE_EGRESS_TABLE="inet services_fw"
MIGRATE_EGRESS_CHAIN="forward"
MIGRATE_EGRESS_RULES=3
# The container's network the window is opened for: the one its published port and its route out are on
# (forgejo_forge-front in lib/forgejo.sh's FORGE_NETWORKS), never the one it shares with Postgres.
MIGRATE_EGRESS_NETWORK="forgejo_forge-front"
EGRESS_ADDRESS=""
EGRESS_RESOLVER=""
EGRESS_IF=""
EGRESS_HANDLES=""

# POST /repos/migrate answers only when the import is done, so the client's timeout is not the end of a migration:
# after the request, _migrate_follow reads the repository's own status until it ends. MIGRATE_REQUEST_TIMEOUT is the
# seconds the client waits for that answer (7200 by default). MIGRATE_MAX_WAIT is the seconds one repository may take
# overall, counted from its POST (12 hours, so a legitimate import is never cut off; --max-wait overrides it).
# MIGRATE_STALL_WINDOW is the seconds the issue, PR and comment counts may stand still before the wait fails: two GitHub
# quota windows of 3600 seconds each. MIGRATE_POLL_INTERVAL is the seconds between polls, and so between progress lines.
# Each is read from the environment and must be a positive whole number when migrate starts.
MIGRATE_REQUEST_TIMEOUT="${MIGRATE_REQUEST_TIMEOUT:-7200}"
MIGRATE_MAX_WAIT="${MIGRATE_MAX_WAIT:-43200}"
MIGRATE_STALL_WINDOW="${MIGRATE_STALL_WINDOW:-7200}"
MIGRATE_POLL_INTERVAL="${MIGRATE_POLL_INTERVAL:-300}"

# Forgejo's repository status (RepositoryStatus in models/repo/repo.go, the constants by iota from 0, on the v17.0
# branch: https://codeberg.org/forgejo/forgejo/src/branch/v17.0/forgejo/models/repo/repo.go). 0 is a normal repository
# (RepositoryReady), 1 a repository that is migrating (RepositoryBeingMigrated), 2 one pending in an ownership
# transfer (RepositoryPendingTransfer), and 3 one in a permanently broken state (RepositoryBroken).
MIGRATE_STATUS_READY=0
MIGRATE_STATUS_BEING_MIGRATED=1
MIGRATE_STATUS_PENDING_TRANSFER=2
MIGRATE_STATUS_BROKEN=3

# Forgejo's task table: type 0 is a repository migration; status 0 is queued and 1 is running, and every
# other status is over (docs/decisions/0003-migration-credential.md).
MIGRATE_TASK_TYPE=0
MIGRATE_TASK_UNFINISHED="0, 1"

migrator_token_file() { printf '%s/migrator-token\n' "${SERVICES_CONFIG_DIR}"; }

# _migrate_name_ok <value>: a plain org or account name.
_migrate_name_ok() { [[ "$1" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]]; }

# _migrate_repo_name_ok <value>: a repository name. Unlike an org name it may start with a dot (.github is on the
# plan's fixed list), but it is never '.' or '..', and it holds nothing outside [A-Za-z0-9._-].
_migrate_repo_name_ok() {
  [[ "$1" =~ ^[A-Za-z0-9.][A-Za-z0-9._-]*$ ]] || return 1
  [ "$1" != "." ] && [ "$1" != ".." ]
}

# _migrate_secret_file_read <flag> <file> <variable>: read a token from a file into the named variable. The file
# must be a regular file in mode 0600 holding one non-empty line of token characters. Anything else is refused,
# naming the file and never its contents.
MIGRATE_SECRET=""
_migrate_secret_file_read() {
  local flag="$1" file="$2" var="$3" mode value
  [ -f "${file}" ] || { err "${flag} ${file} is not a regular file"; return 1; }
  mode="$(stat -f %Lp "${file}")" || { err "cannot read the mode of ${file}"; return 1; }
  [ "${mode}" = 600 ] || { err "${file} is mode ${mode}; the token file must be mode 0600"; return 1; }
  value="$(<"${file}")" || { err "cannot read ${file}"; return 1; }
  [[ "${value}" =~ ^[A-Za-z0-9_.-]+$ ]] \
    || { err "${file} does not hold one token (one line of letters, digits, '.', '_' and '-')"; return 1; }
  printf -v "${var}" '%s' "${value}"
}

# --- the migration account ----------------------------------------------------------

# _migrator_state: read the account's state into MIGRATOR_STATE: absent (no such account), active, or locked
# (prohibit_login is set). The session's administrator reads it.
_migrator_state() {
  local value
  forge_api --ok 200,404 GET "/users/${FORGE_MIGRATOR_USER}" >/dev/null || return 1
  if [ "${FORGE_API_STATUS}" = 404 ]; then
    MIGRATOR_STATE=absent
    return 0
  fi
  value="$(printf '%s' "${FORGE_API_BODY}" | _forge_json_value prohibit_login)" || return 1
  case "${value}" in
    False) MIGRATOR_STATE=active ;;
    True) MIGRATOR_STATE=locked ;;
    *) err "the forge reported prohibit_login '${value}' for ${FORGE_MIGRATOR_USER}, not true or false"; return 1 ;;
  esac
}

# _migrator_mint: mint the account's token and write it to its file (mode 0600). A value that is not a token
# is refused before any file is written.
_migrator_mint() {
  local file minted
  file="$(migrator_token_file)"
  minted="$(forgejo_exec admin user generate-access-token -u "${FORGE_MIGRATOR_USER}" \
    --token-name "${FORGE_MIGRATOR_TOKEN_NAME}" --scopes all --raw)" \
    || { err "cannot mint the token for ${FORGE_MIGRATOR_USER}"; return 1; }
  [[ "${minted}" =~ ^[0-9a-f]{40}$ ]] \
    || { err "the token minted for ${FORGE_MIGRATOR_USER} is not a token; no token file was written"; return 1; }
  _agent_token_write "${file}" "${minted}" || return 1
}

# _migrator_create: the account follows a fixed state machine. From absent it makes the account; from locked
# it re-activates the same account (clears prohibit_login), so what the trial attributed to it is never
# orphaned; from active it refuses, so a token is never minted twice. Either way the token is minted to the
# file, and the account is read back as active.
_migrator_create() {
  local file
  file="$(migrator_token_file)"
  _migrator_state || return 1
  case "${MIGRATOR_STATE}" in
    active)
      err "${FORGE_MIGRATOR_USER} is active and holds its token; run bin/services migration-account lock before creating it again"
      return 1
      ;;
    absent)
      forge_user_create "${FORGE_MIGRATOR_USER}" --admin --must-change-password=false || return 1
      FORGE_CREATED_CREDENTIAL=""
      ;;
    locked)
      forge_api --ok 200 PATCH "/admin/users/${FORGE_MIGRATOR_USER}" '{"prohibit_login":false}' >/dev/null || return 1
      ;;
  esac
  _migrator_mint || return 1
  _migrator_state || return 1
  [ "${MIGRATOR_STATE}" = active ] \
    || { err "${FORGE_MIGRATOR_USER} reads back as ${MIGRATOR_STATE}, not active"; return 1; }
  echo "${FORGE_MIGRATOR_USER} is active; its token is in ${file} (mode 0600)"
}

# _migrator_lock: delete every token the account holds and its file, then set prohibit_login, then read it
# back as locked. The tokens go first, since a locked account cannot be sudoed for the delete. A rerun on a
# locked account changes nothing.
_migrator_lock() {
  local file
  file="$(migrator_token_file)"
  _migrator_state || return 1
  [ "${MIGRATOR_STATE}" != absent ] || { err "${FORGE_MIGRATOR_USER} does not exist; there is nothing to lock"; return 1; }
  forge_token_delete_all "${FORGE_MIGRATOR_USER}" || return 1
  rm -f -- "${file}" || { err "cannot remove ${file}"; return 1; }
  forge_api --ok 200 PATCH "/admin/users/${FORGE_MIGRATOR_USER}" '{"prohibit_login":true}' >/dev/null || return 1
  _migrator_state || return 1
  [ "${MIGRATOR_STATE}" = locked ] \
    || { err "${FORGE_MIGRATOR_USER} reads back as ${MIGRATOR_STATE}, not locked"; return 1; }
  echo "${FORGE_MIGRATOR_USER} is locked: prohibit_login is set, ${FORGE_TOKENS_DELETED} token(s) deleted and ${file} removed"
}

_migrator_status() {
  _migrator_state || return 1
  echo "${MIGRATOR_STATE}"
}

# cmd_migration_account create|lock|status: the migration account, under one throwaway administrator's
# session that is deleted on every exit.
cmd_migration_account() {
  local action="${1:-}"
  case "${action}" in
    create | lock | status) ;;
    "") err "migration-account needs an action: create, lock or status"; return 2 ;;
    *) err "migration-account: unknown action '${action}'; use create, lock or status"; return 2 ;;
  esac
  [ "$#" -eq 1 ] || { err "migration-account ${action} takes no argument"; return 2; }
  forge_api_session || return 1
  "_migrator_${action}" || { forge_api_end; return 1; }
  forge_api_end
}

# --- the outbound window ------------------------------------------------------------

_egress_log_dir() { printf '%s\n' "${SERVICES_CONFIG_DIR}"; }

# _egress_open_logs: the logs that hold an open with no close, one path per line.
_egress_open_logs() {
  local f opens closes
  for f in "$(_egress_log_dir)"/egress-*.log; do
    [ -f "${f}" ] || continue
    opens="$(grep -c '^open ' "${f}")"
    closes="$(grep -c '^close ' "${f}")"
    [ "${opens}" -gt "${closes}" ] && printf '%s\n' "${f}"
  done
  return 0
}

# _egress_log_open_check: refuse, naming the log and egress close, while any log has an open with no close.
# `up` runs it first: a window left open is a hole the owner closes on purpose, never one a restart hides.
_egress_log_open_check() {
  local open
  open="$(_egress_open_logs)"
  [ -z "${open}" ] && return 0
  err "the outbound window in ${open%%$'\n'*} was opened and never closed; run bin/services egress close"
  return 1
}

# _egress_chain_rules: the rules of the forward chain that open inserted, one per line, as nft prints them
# with their handles ("<rule> # handle <n>"). A failed listing is an error, never an empty answer.
_egress_chain_rules() {
  local out
  # shellcheck disable=SC2086 # the table is two words: family and name
  out="$(limactl shell "${SERVICES_VM}" -- sudo nft -a list chain ${MIGRATE_EGRESS_TABLE} ${MIGRATE_EGRESS_CHAIN})" \
    || { err "cannot list the ${MIGRATE_EGRESS_CHAIN} chain of ${MIGRATE_EGRESS_TABLE} inside the ${SERVICES_VM} VM"; return 1; }
  printf '%s\n' "${out}" | grep -F "comment \"${MIGRATE_EGRESS_TAG}\"" || true
}

# _egress_forge_address: the Forgejo container's address on its front network, read live (container addresses
# are not fixed). Only an address inside FORGE_FRONT_NET is accepted: never forge-internal, which Postgres is on.
_egress_forge_address() {
  local out
  out="$(limactl shell "${SERVICES_VM}" -- sudo nerdctl inspect "${FORGEJO_CONTAINER}")" \
    || { err "cannot inspect the ${FORGEJO_CONTAINER} container inside the ${SERVICES_VM} VM"; return 1; }
  printf '%s' "${out}" | _forge_py '
import ipaddress, json, sys
data = json.load(sys.stdin)
try:
    addr = data[0]["NetworkSettings"]["Networks"][sys.argv[1]]["IPAddress"]
except (KeyError, IndexError, TypeError):
    sys.exit("services: the " + sys.argv[3] + " container has no address on the network " + sys.argv[1])
try:
    ip = ipaddress.ip_address(addr)
except ValueError:
    sys.exit("services: the " + sys.argv[3] + " container has no address on the network " + sys.argv[1])
if ip.version != 4 or ip not in ipaddress.ip_network(sys.argv[2]):
    sys.exit("services: the address " + addr + " of the " + sys.argv[3] + " container is not inside " + sys.argv[2])
print(addr)
' "${MIGRATE_EGRESS_NETWORK}" "${FORGE_FRONT_NET}" "${FORGEJO_CONTAINER}"
}

# _egress_resolver: the VM's upstream resolver, the first IPv4 nameserver in systemd-resolved's own file that is
# not local to the VM. The container's DNS traffic is forwarded, so a resolver on the VM would never be reached
# by a forward rule, and the services drop what reaches the VM's input hook.
_egress_resolver() {
  local out line
  out="$(limactl shell "${SERVICES_VM}" -- sudo cat /run/systemd/resolve/resolv.conf)" \
    || { err "cannot read the VM's upstream resolvers (/run/systemd/resolve/resolv.conf)"; return 1; }
  while IFS= read -r line; do
    if [[ "${line}" =~ ^nameserver[[:space:]]+([0-9]+\.[0-9]+\.[0-9]+\.[0-9]+)[[:space:]]*$ ]]; then
      case "${BASH_REMATCH[1]}" in
        127.* | 0.*) continue ;;
      esac
      printf '%s\n' "${BASH_REMATCH[1]}"
      return 0
    fi
  done <<<"${out}"
  err "the VM has no upstream IPv4 resolver that is not local to it; the window needs one for DNS"
  return 1
}

# _egress_shared_if: the shared interface, as the packet filter defines it.
_egress_shared_if() {
  local out
  out="$(limactl shell "${SERVICES_VM}" -- sudo cat /etc/services.nft)" \
    || { err "cannot read /etc/services.nft inside the ${SERVICES_VM} VM"; return 1; }
  if [[ "${out}" =~ (^|$'\n')define[[:space:]]+SHARED_IF[[:space:]]*=[[:space:]]*\"([A-Za-z0-9._-]+)\" ]]; then
    printf '%s\n' "${BASH_REMATCH[2]}"
    return 0
  fi
  err "/etc/services.nft does not define SHARED_IF"
  return 1
}

# _egress_insert <rule>: insert one rule at the top of the forward chain, ahead of its drops, and print its
# handle. A drop in any base chain on the hook is final, so a rule anywhere else would never match. nft echoes
# the rule it inserted as "insert rule ... # handle <n>", then prints a "# new generation" line; the handle is
# read from the echoed insert line only, and it must be the one such line. Confirmed on nft 1.0.9 (issue #114).
_egress_insert() {
  local out line handle="" n=0
  out="$(printf 'insert rule %s %s %s\n' "${MIGRATE_EGRESS_TABLE}" "${MIGRATE_EGRESS_CHAIN}" "$1" \
    | limactl shell "${SERVICES_VM}" -- sudo nft --echo --handle -f -)" \
    || { err "nft refused the rule: $1"; return 1; }
  while IFS= read -r line; do
    case "${line}" in
      "insert rule "*) ;;
      *) continue ;;
    esac
    if [[ "${line}" =~ \#[[:space:]]handle[[:space:]]([0-9]+)[[:space:]]*$ ]]; then
      handle="${BASH_REMATCH[1]}"
      n=$((n + 1))
    fi
  done <<<"${out}"
  case "${n}" in
    0) err "nft did not report the handle of the rule it inserted: $1"; return 1 ;;
    1) ;;
    *) err "nft reported ${n} handles for the rule it inserted, not one: $1"; return 1 ;;
  esac
  printf '%s\n' "${handle}"
}

# _egress_purge: delete every rule of the forward chain that carries the window's tag, by its handle. Open
# verifies the chain holds no window rule before it inserts any, so a tagged rule is one of ours; this finds
# the rules an insert made whose handle could not be read. A purge that cannot finish says what may be left.
_egress_purge() {
  local rules line handles="" h
  local -a hs=()
  rules="$(_egress_chain_rules)" \
    || { _egress_purge_left "unknown (the chain could not be listed)"; return 1; }
  while IFS= read -r line; do
    if [[ "${line}" =~ \#[[:space:]]handle[[:space:]]([0-9]+)[[:space:]]*$ ]]; then
      hs+=("${BASH_REMATCH[1]}")
    fi
  done <<<"${rules}"
  [ "${#hs[@]}" -gt 0 ] || return 0
  for h in "${hs[@]}"; do handles="${handles:+${handles}, }${h}"; done
  _egress_delete "${hs[@]}" || { _egress_purge_left "${handles}"; return 1; }
}

# _egress_purge_left <handles>: the error for a purge that could not finish: the tagged rules that may be left,
# and how to remove them.
_egress_purge_left() {
  err "the outbound window's rules may be left in ${MIGRATE_EGRESS_TABLE} ${MIGRATE_EGRESS_CHAIN} (tagged ${MIGRATE_EGRESS_TAG}, handle(s) $1); remove each one with nft delete rule ${MIGRATE_EGRESS_TABLE} ${MIGRATE_EGRESS_CHAIN} handle N, or bin/services egress close if a log shows the window open; bin/services egress status lists them"
}

# _egress_delete <handle>...: delete each rule by its handle, after checking the chain still holds an
# open rule under that handle. A handle that is not there (the VM restarted, or it was deleted by hand) is
# reported, never deleted blind, since handles are reused by nothing but are not ours once the rules are gone.
# Sets EGRESS_GONE to the handles that were already absent.
EGRESS_GONE=""
_egress_delete() {
  local rules handle
  EGRESS_GONE=""
  rules="$(_egress_chain_rules)" || return 1
  for handle in "$@"; do
    if printf '%s\n' "${rules}" | grep -Eq "# handle ${handle}\$"; then
      # shellcheck disable=SC2086 # the table is two words: family and name
      limactl shell "${SERVICES_VM}" -- sudo nft delete rule ${MIGRATE_EGRESS_TABLE} ${MIGRATE_EGRESS_CHAIN} handle "${handle}" \
        || { err "cannot delete the rule with handle ${handle}"; return 1; }
    else
      EGRESS_GONE="${EGRESS_GONE:+${EGRESS_GONE},}${handle}"
    fi
  done
}

# _egress_open: open the window. Two kinds of rule, three rules in all, each inserted at the top of
# services_fw forward and matching only the Forgejo container's current address on its front network:
#   https  the container's new connections to any address on TCP 443 out of the shared interface;
#   dns    its new connections to the VM's upstream resolver on UDP and TCP 53 (a resolver named in the rule);
#   reply  traffic to the container that belongs to a connection it opened (ct state established,related).
# Never a subnet, a set or a forge-internal address, so Postgres and every other container stay closed. The
# rules are runtime state only: nothing is written to lima/services.yaml, so a VM restart drops them. The
# handles and what was opened are kept in the window's log on the Mac, which close reads.
_egress_open() {
  local open addr resolver shared_if rules h_reply h_dns h_https stamp log
  open="$(_egress_open_logs)"
  [ -z "${open}" ] || { err "an outbound window is already open (${open%%$'\n'*}); run bin/services egress close first"; return 1; }
  addr="$(_egress_forge_address)" || return 1
  # The window matches the address; the container must send its traffic from it (issue 119). Checked before any insert.
  _egress_route_check "${addr}" || return 1
  resolver="$(_egress_resolver)" || return 1
  shared_if="$(_egress_shared_if)" || return 1
  rules="$(_egress_chain_rules)" || return 1
  [ -z "${rules}" ] || { err "the chain already holds rules of an outbound window; run bin/services egress close first"; return 1; }
  # A failed insert may have inserted its rule without a readable handle, so every failure below purges the
  # chain's tagged rules rather than deleting the handles it has.
  h_reply="$(_egress_insert "ip daddr ${addr} ct state established,related counter accept comment \"${MIGRATE_EGRESS_TAG}\"")" \
    || { _egress_purge; return 1; }
  h_dns="$(_egress_insert "ip saddr ${addr} ip daddr ${resolver} oifname \"${shared_if}\" meta l4proto { tcp, udp } th dport 53 ct state new log prefix \"${MIGRATE_EGRESS_LOG_PREFIX}\" counter accept comment \"${MIGRATE_EGRESS_TAG}\"")" \
    || { _egress_purge; return 1; }
  h_https="$(_egress_insert "ip saddr ${addr} oifname \"${shared_if}\" tcp dport 443 ct state new log prefix \"${MIGRATE_EGRESS_LOG_PREFIX}\" counter accept comment \"${MIGRATE_EGRESS_TAG}\"")" \
    || { _egress_purge; return 1; }
  stamp="$(date -u +%Y%m%dT%H%M%SZ)"
  log="$(_egress_log_dir)/egress-${stamp}.log"
  if ! (umask 077 && printf 'open %s address=%s resolver=%s if=%s handles=%s,%s,%s\n' \
    "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "${addr}" "${resolver}" "${shared_if}" "${h_reply}" "${h_dns}" "${h_https}" >"${log}"); then
    _egress_purge || return 1
    err "cannot write ${log}; the rules were removed again"
    return 1
  fi
  echo "the outbound window is open for ${addr}: TCP 443 and DNS to ${resolver} (rule handles ${h_reply}, ${h_dns}, ${h_https}); log ${log}"
  echo "close it with bin/services egress close once the last repository has migrated"
}

# _egress_destinations <since>: the destinations the window's rules logged since <since>, one per line as
# "dest <address> <proto>/<port>", each once. The kernel log carries the address and port of each new
# connection, not a name: an SNI or a Host header is not readable there, so none is logged.
_egress_destinations() {
  local out
  out="$(limactl shell "${SERVICES_VM}" -- sudo journalctl -k --no-pager -o cat --utc --since "$1")" \
    || { err "cannot read the VM's kernel log for the window's destinations"; return 1; }
  printf '%s\n' "${out}" | _forge_py '
import re, sys
seen = []
for line in sys.stdin:
    if not line.startswith(sys.argv[1]):
        continue
    fields = dict(re.findall(r"([A-Z]+)=(\S*)", line))
    if "DST" not in fields or "PROTO" not in fields or "DPT" not in fields:
        continue
    item = "dest %s %s/%s" % (fields["DST"], fields["PROTO"].lower(), fields["DPT"])
    if item not in seen:
        seen.append(item)
for item in seen:
    print(item)
' "${MIGRATE_EGRESS_LOG_PREFIX}"
}

# _egress_close: delete the window's rules by their handles, then end the log with the destinations the
# window logged. The rules go first, and the close line is written whatever the log read does, so a failed
# read never leaves the window marked open. A rule that is already gone (a VM restart drops them all) is said so.
# With the VM not running, nothing is deleted and the kernel log is not read: close exits 0 and says so.
_egress_close() {
  local log first opened handles dests="" rc=0 closed_at since vmstate kernel_read=1 rules
  local -a hs=()
  log="$(_egress_open_logs | head -n 1)"
  [ -n "${log}" ] || { err "no outbound window is open; nothing to close"; return 1; }
  first="$(grep -m1 '^open ' "${log}")"
  [[ "${first}" =~ ^open[[:space:]]([^[:space:]]+)[[:space:]] ]] || { err "${log} has no open line"; return 1; }
  opened="${BASH_REMATCH[1]}"
  [[ "${first}" =~ handles=([0-9,]+) ]] || { err "${log} has no rule handles"; return 1; }
  handles="${BASH_REMATCH[1]}"
  IFS=',' read -r -a hs <<<"${handles}"
  vmstate="$(vm_status)" || return 1
  if [ "${vmstate}" = "Running" ]; then
    _egress_delete "${hs[@]}" || return 1
    if [ -n "${EGRESS_GONE}" ]; then
      echo "the rule(s) with handle ${EGRESS_GONE} are gone already (a VM restart drops them)"
    fi
    rules="$(_egress_chain_rules)" || return 1
    [ -z "${rules}" ] || { err "the chain still holds a rule of the window after the delete; look at 'bin/services egress status'"; return 1; }
    since="${opened%Z}"
    dests="$(_egress_destinations "${since/T/ } UTC")" || rc=1
  else
    # The rules live in the VM's kernel, so a VM that is not running holds none: nothing to delete, and nothing
    # can be listed. The kernel log is not read either, since it cannot be asked of a stopped VM. Close still
    # ends the window, which is what lets up start the VM again.
    EGRESS_GONE="${handles}"
    kernel_read=0
    echo "the ${SERVICES_VM} VM is ${vmstate:-absent}, so the rule(s) with handle ${handles} are gone already (a stopped VM drops them)"
    echo "the kernel log was not read, because the ${SERVICES_VM} VM is ${vmstate:-absent}"
  fi
  closed_at="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  {
    if [ -n "${dests}" ]; then printf '%s\n' "${dests}"; fi
    printf 'close %s deleted=%s gone=%s\n' "${closed_at}" "${handles}" "${EGRESS_GONE:-none}"
  } >>"${log}" || { err "cannot append to ${log}; the rules are deleted but the window still reads as open"; return 1; }
  echo "the outbound window is closed; ${log} lists its destinations:"
  if [ -n "${dests}" ]; then
    printf '%s\n' "${dests}"
  elif [ "${kernel_read}" = 1 ]; then
    echo "(none logged)"
  else
    echo "(not read: the kernel log was not read)"
  fi
  return "${rc}"
}

# _egress_status: whether the window is open, its log and its rules with their handles and matches. A log that
# says open while the chain holds no rule, or the reverse, is named: both are states for the owner to resolve.
_egress_status() {
  local open rules vmstate
  open="$(_egress_open_logs | head -n 1)"
  vmstate="$(vm_status)" || return 1
  if [ "${vmstate}" != "Running" ] && [ -n "${open}" ]; then
    echo "egress: the log ${open} says open, but the ${SERVICES_VM} VM is ${vmstate:-absent} and holds no rules; bin/services egress close ends the window"
    return 0
  fi
  rules="$(_egress_chain_rules)" || return 1
  if [ -z "${open}" ] && [ -z "${rules}" ]; then
    echo "egress closed"
    return 0
  fi
  if [ -z "${open}" ]; then
    echo "egress: the chain holds rules of a window that no log shows open:"
    printf '%s\n' "${rules}"
    err "delete them by hand: nft delete rule ${MIGRATE_EGRESS_TABLE} ${MIGRATE_EGRESS_CHAIN} handle <handle>"
    return 1
  fi
  echo "egress open (log ${open})"
  if [ -n "${rules}" ]; then
    printf '%s\n' "${rules}"
  else
    echo "the log says open but the chain holds none of the rules (a VM restart drops them); bin/services egress close ends the window"
  fi
}

# _egress_is_open: success when a log says open and the chain holds all of the window's rules.
_egress_is_open() {
  local rules
  [ -n "$(_egress_open_logs)" ] || return 1
  rules="$(_egress_chain_rules)" || return 1
  [ "$(printf '%s\n' "${rules}" | grep -c "handle")" -eq "${MIGRATE_EGRESS_RULES}" ]
}

# cmd_egress open|close|status: the migration's outbound window.
cmd_egress() {
  local action="${1:-}"
  case "${action}" in
    open | close | status) ;;
    "") err "egress needs an action: open, close or status"; return 2 ;;
    *) err "egress: unknown action '${action}'; use open, close or status"; return 2 ;;
  esac
  [ "$#" -eq 1 ] || { err "egress ${action} takes no argument"; return 2; }
  "_egress_${action}"
}

# --- migrate ------------------------------------------------------------------------

_migrate_usage() {
  echo "usage: bin/services migrate --org <forge-org> --from <github-org> --token-file <file> --repo <name> [--repo <name>]... [--max-wait <seconds>]" >&2
}

# _migrate_db <sql>: run one statement in the forge's database; its rows, one per line, in MIGRATE_ROWS.
MIGRATE_ROWS=""
_migrate_db() {
  MIGRATE_ROWS="$(printf '%s\n' "$1" | forgejo_db_query)" || { err "the database query failed: $1"; return 1; }
}

# _migrate_posint_ok <value>: a positive whole number of seconds, with no sign and no leading zero.
_migrate_posint_ok() { [[ "$1" =~ ^[1-9][0-9]*$ ]]; }

# _migrate_status_name <status>: Forgejo's name for a repository status (see MIGRATE_STATUS_READY above).
_migrate_status_name() {
  case "$1" in
    "${MIGRATE_STATUS_READY}") echo "ready" ;;
    "${MIGRATE_STATUS_BEING_MIGRATED}") echo "being migrated" ;;
    "${MIGRATE_STATUS_PENDING_TRANSFER}") echo "pending transfer" ;;
    "${MIGRATE_STATUS_BROKEN}") echo "broken" ;;
    *) echo "unknown" ;;
  esac
}

# _migrate_sleep <seconds>: wait between polls. A function so a test can advance SECONDS instead of sleeping.
_migrate_sleep() { sleep "$1"; }

# _migrate_progress <org> <repo>: the repository's row in one statement: its id, its status and the counts of its
# issues, pull requests and comments. MIGRATE_PROGRESS_FOUND is 1 with P_STATUS, P_ISSUES, P_PRS and P_COMMENTS set,
# or 0 when the forge holds no such repository. A row that is not five whole numbers is an error, never zeros.
MIGRATE_PROGRESS_FOUND=0
P_ID="" P_STATUS="" P_ISSUES="" P_PRS="" P_COMMENTS=""
_migrate_progress() {
  local org="${1,,}" repo="${2,,}" row
  MIGRATE_PROGRESS_FOUND=0
  _migrate_db "SELECT r.id, r.status, (SELECT count(*) FROM issue i WHERE i.repo_id = r.id AND NOT i.is_pull), (SELECT count(*) FROM issue i WHERE i.repo_id = r.id AND i.is_pull), (SELECT count(*) FROM comment c JOIN issue i ON i.id = c.issue_id WHERE i.repo_id = r.id) FROM repository r JOIN \"user\" o ON o.id = r.owner_id WHERE o.lower_name = '${org}' AND r.lower_name = '${repo}';" \
    || return 1
  [ -n "${MIGRATE_ROWS}" ] || return 0
  [ "$(printf '%s\n' "${MIGRATE_ROWS}" | grep -c .)" -eq 1 ] \
    || { err "the progress of ${1}/${2} answered more than one row"; return 1; }
  row="${MIGRATE_ROWS}"
  [[ "${row}" =~ ^([0-9]+)[|]([0-9]+)[|]([0-9]+)[|]([0-9]+)[|]([0-9]+)$ ]] \
    || { err "the progress of ${1}/${2} answered a row that is not five whole numbers: ${row}"; return 1; }
  P_ID="${BASH_REMATCH[1]}"
  P_STATUS="${BASH_REMATCH[2]}"
  P_ISSUES="${BASH_REMATCH[3]}"
  P_PRS="${BASH_REMATCH[4]}"
  P_COMMENTS="${BASH_REMATCH[5]}"
  MIGRATE_PROGRESS_FOUND=1
}

# _migrate_follow <org> <repo> <start> <post rc>: follow a repository's migration to its end. The POST may have
# answered (rc 0) or ended without one (rc not 0: the client gave up, and the forge may still be importing). Either
# way the repository's own status decides: 0 is done; 1 is still being migrated, and the wait is bounded by
# MIGRATE_MAX_WAIT overall and by MIGRATE_STALL_WINDOW without a change in its counts; any other status is a failure,
# and so is a repository the forge does not hold. <start> is the SECONDS value at the POST.
_migrate_follow() {
  local org="$1" repo="$2" start="$3" post_rc="$4" elapsed last_change=0 seen="" triple name
  while :; do
    _migrate_progress "${org}" "${repo}" || return 1
    if [ "${MIGRATE_PROGRESS_FOUND}" != 1 ]; then
      if [ "${post_rc}" = 0 ]; then
        err "${org}/${repo} vanished from the forge while it was migrating; it has no repository now"
      else
        err "the forge has no repository ${org}/${repo}, so the migration did not start: the request failed and no repository was made"
      fi
      return 1
    fi
    elapsed=$((SECONDS - start))
    case "${P_STATUS}" in
      "${MIGRATE_STATUS_READY}")
        echo "followed ${org}/${repo} to status ${P_STATUS} (ready) after ${elapsed} seconds"
        return 0
        ;;
      "${MIGRATE_STATUS_BEING_MIGRATED}") ;;
      *)
        name="$(_migrate_status_name "${P_STATUS}")"
        err "the migration of ${org}/${repo} ended at status ${P_STATUS} (${name}), not ready (status ${MIGRATE_STATUS_READY}); nothing after it was started"
        return 1
        ;;
    esac
    triple="${P_ISSUES}, ${P_PRS}, ${P_COMMENTS}"
    if [ "${triple}" != "${seen}" ]; then
      seen="${triple}"
      last_change="${SECONDS}"
    fi
    echo "waiting on ${org}/${repo}: status ${P_STATUS} (being migrated), ${P_ISSUES} issues, ${P_PRS} pull requests, ${P_COMMENTS} comments, ${elapsed}s elapsed"
    if [ $((SECONDS - last_change)) -ge "${MIGRATE_STALL_WINDOW}" ]; then
      err "the migration of ${org}/${repo} is stalled: its counts (${triple}) have not changed for ${MIGRATE_STALL_WINDOW} seconds, two GitHub quota windows; nothing after it was started"
      return 1
    fi
    if [ "${elapsed}" -ge "${MIGRATE_MAX_WAIT}" ]; then
      err "the migration of ${org}/${repo} did not finish within ${MIGRATE_MAX_WAIT} seconds (the overall limit; raise it with --max-wait or MIGRATE_MAX_WAIT); nothing after it was started"
      return 1
    fi
    _migrate_sleep "${MIGRATE_POLL_INTERVAL}"
  done
}

# _migrate_task_cleanup <forge org> <repo>: after a repository's migration has finished, delete its migration
# task row if Forgejo left one, whatever form it stored the credential in. It stops, deleting nothing, on a
# row that is queued or running. With no row it deletes nothing and succeeds.
_migrate_task_cleanup() {
  local org="${1,,}" repo="${2,,}" id status ids="" running="" count=0 deleted tag
  _migrate_db "SELECT t.id, t.status FROM task t JOIN repository r ON r.id = t.repo_id JOIN \"user\" o ON o.id = r.owner_id WHERE t.type = ${MIGRATE_TASK_TYPE} AND o.lower_name = '${org}' AND r.lower_name = '${repo}' ORDER BY t.id;" \
    || return 1
  while IFS='|' read -r id status; do
    [ -n "${id}" ] || continue
    [[ "${id}" =~ ^[0-9]+$ && "${status}" =~ ^[0-9]+$ ]] || { err "the task table answered a row that is not an id and a status: ${id}|${status}"; return 1; }
    case ", ${MIGRATE_TASK_UNFINISHED}," in
      *", ${status},"*) running="${running:+${running}, }${id}" ;;
    esac
    ids="${ids:+${ids}, }${id}"
    count=$((count + 1))
  done <<<"${MIGRATE_ROWS}"
  [ "${count}" -gt 0 ] || { echo "no migration task row is left for ${2}"; return 0; }
  [ -z "${running}" ] || { err "the migration task of ${1}/${2} is still running or queued (task ${running}); nothing was deleted"; return 1; }
  _migrate_db "DELETE FROM task WHERE type = ${MIGRATE_TASK_TYPE} AND status NOT IN (${MIGRATE_TASK_UNFINISHED}) AND id IN (${ids}) RETURNING id;" || return 1
  deleted=0
  while IFS= read -r tag; do
    [ -n "${tag}" ] || continue
    if [[ "${tag}" =~ ^DELETE[[:space:]]([0-9]+)$ ]]; then
      [ "${BASH_REMATCH[1]}" = "${count}" ] || { err "deleted ${BASH_REMATCH[1]} task row(s) for ${1}/${2}, expected ${count}"; return 1; }
      deleted=1
    elif ! [[ "${tag}" =~ ^[0-9]+$ ]]; then
      err "the delete of the task row(s) answered '${tag}'"
      return 1
    fi
  done <<<"${MIGRATE_ROWS}"
  [ "${deleted}" = 1 ] || { err "the delete of the task row(s) of ${1}/${2} did not report a count"; return 1; }
  echo "deleted the finished migration task row (task ${ids}) of ${1}/${2}"
}

# _migrate_token_check_run <token file>: the checks of migrate-token-check, after the token is read. Every
# failure is named and counted; the result is the count. It prints no part of the token.
_migrate_token_check_run() {
  local bad=0 id status repo name out line kind table row rc_line count
  # (1) no migration row is left in the task table, in whatever form it holds a credential
  _migrate_db "SELECT t.id, t.status, COALESCE(r.name, '') FROM task t LEFT JOIN repository r ON r.id = t.repo_id WHERE t.type = ${MIGRATE_TASK_TYPE} ORDER BY t.id;" || return 1
  while IFS='|' read -r id status repo; do
    [ -n "${id}" ] || continue
    err "a migration task row is left in the task table: task ${id} (repository '${repo}', status ${status})"
    bad=$((bad + 1))
  done <<<"${MIGRATE_ROWS}"
  # (2) the places docs/decisions/0003-migration-credential.md names as able to hold the credential
  _migrate_db "SELECT id, name FROM repository WHERE original_url ~ '://[^/@]*@' ORDER BY id;" || return 1
  while IFS='|' read -r id name; do
    [ -n "${id}" ] || continue
    err "the stored clone URL of repository ${id} ('${name}') holds a credential"
    bad=$((bad + 1))
  done <<<"${MIGRATE_ROWS}"
  # (3) the token's text is nowhere in the database: a data-only dump read in the VM, the token given to the
  # script on its stdin and to awk through a process substitution, so it is no process's argument. The
  # dump's own exit status travels in its last line, so a failed dump is never read as a clean one.
  out="$({
    _vm_var token "${MIGRATE_SECRET}"
    _vm_var pg "${POSTGRES_CONTAINER}"
    cat <<'VM_SCRIPT'
set -uo pipefail
{ nerdctl exec "${pg}" pg_dump -U forgejo -d forgejo --data-only </dev/null; printf '@@vrg-dump-end rc=%s@@\n' "$?"; } \
  | LC_ALL=C awk '
      FNR == NR { tok = $0; next }
      { last = $0 }
      /^COPY / { tbl = $2; intable = 1; next }
      intable && /^\\\.$/ { intable = 0; next }
      tok != "" && index($0, tok) > 0 {
        split($0, f, "\t")
        print "hit\t" (intable ? tbl : "outside a table") "\t" (intable ? f[1] : NR)
      }
      END {
        if (last ~ /^@@vrg-dump-end rc=[0-9]+@@$/) { sub(/^@@vrg-dump-end rc=/, "", last); sub(/@@$/, "", last); print "end\t" last }
        else print "end\tmissing"
      }' <(printf '%s\n' "${token}") -
VM_SCRIPT
  } | _vm_script)" || { err "cannot read the database dump inside the ${SERVICES_VM} VM"; return 1; }
  rc_line=""
  while IFS=$'\t' read -r kind table row; do
    case "${kind}" in
      hit)
        err "the migration token's text is in the database: table ${table}, row ${row}"
        bad=$((bad + 1))
        ;;
      end) rc_line="${table}" ;;
      "") ;;
      *) err "the dump check answered an unexpected line"; return 1 ;;
    esac
  done <<<"${out}"
  [ "${rc_line}" = 0 ] || { err "pg_dump did not finish cleanly (status ${rc_line:-unknown}); the database was not checked"; return 1; }
  count="${bad}"
  MIGRATE_CHECK_FAILURES="${count}"
}

MIGRATE_CHECK_FAILURES=0

# cmd_migrate_token_check --token-file <file>: exit 1 if a migration row is left in the task table, if the
# token's text is anywhere in Forgejo's database, or if any place the decision record names holds a credential.
cmd_migrate_token_check() {
  local file=""
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --token-file)
        [ "$#" -ge 2 ] || { err "migrate-token-check: --token-file needs a file"; return 2; }
        [ -z "${file}" ] || { err "migrate-token-check: --token-file is given once"; return 2; }
        file="$2"
        shift 2
        ;;
      *) err "migrate-token-check takes only --token-file <file>, and not '$1'"; return 2 ;;
    esac
  done
  [ -n "${file}" ] || { err "migrate-token-check needs --token-file <file>"; return 2; }
  _migrate_secret_file_read --token-file "${file}" MIGRATE_SECRET || return 1
  _migrate_check_and_report
}

# _migrate_check_and_report: run the checks with MIGRATE_SECRET set; exit status 1 on any failure.
_migrate_check_and_report() {
  MIGRATE_CHECK_FAILURES=0
  _migrate_token_check_run || return 1
  if [ "${MIGRATE_CHECK_FAILURES}" -gt 0 ]; then
    err "the migration's credential is not cleared (${MIGRATE_CHECK_FAILURES} finding(s) above)"
    return 1
  fi
  echo "the migration token check passed: no migration task row is left and the token is nowhere in the database"
}

# _migrate_one <forge org> <from org> <repo> <migrator token> <start>: POST /repos/migrate as the migration account,
# with the GitHub token in the request body, which goes to curl on its stdin and never to a command line. The POST
# answers only when the import is done, and the client gives up after MIGRATE_REQUEST_TIMEOUT, so an answer that
# fails is not the end of the migration: the repository's status is followed from <start> (the SECONDS value at the
# POST) until it ends. forge_api has printed the request's error already.
_migrate_one() {
  local org="$1" from="$2" repo="$3" body post_rc=0
  body="$(printf '{"clone_addr":"https://github.com/%s/%s","service":"github","auth_token":"%s","repo_name":"%s","repo_owner":"%s","mirror":false,"private":false,"issues":true,"labels":true,"milestones":true,"pull_requests":true,"releases":true,"wiki":true}' \
    "${from}" "${repo}" "${MIGRATE_SECRET}" "${repo}" "${org}")" || return 1
  forge_api --token "$4" --secret-body --timeout "${MIGRATE_REQUEST_TIMEOUT}" --ok 201 POST /repos/migrate "${body}" >/dev/null \
    || post_rc=$?
  if [ "${post_rc}" != 0 ]; then
    echo "the request did not end in a created repository (see the error above); following the migration status of ${org}/${repo} until it ends"
  fi
  _migrate_follow "${org}" "${repo}" "$5" "${post_rc}"
}

# cmd_migrate --org <forge-org> --from <github-org> --token-file <file> --repo <name> [--repo <name>]... [--max-wait <seconds>]:
# migrate the repositories named, and exactly those, from <github-org> on GitHub into <forge-org>, as the migration
# account. --max-wait overrides MIGRATE_MAX_WAIT for this run.
cmd_migrate() {
  local org="" from="" tokenfile="" max_wait="" repo mtoken t0 t1 total0 n=0 secs seen name
  local -a repos=()
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --org | --from | --token-file | --repo | --max-wait)
        [ "$#" -ge 2 ] || { _migrate_usage; err "$1 needs a value"; return 2; }
        case "$1" in
          --org) [ -z "${org}" ] || { _migrate_usage; err "--org is given once"; return 2; }; org="$2" ;;
          --from) [ -z "${from}" ] || { _migrate_usage; err "--from is given once"; return 2; }; from="$2" ;;
          --token-file) [ -z "${tokenfile}" ] || { _migrate_usage; err "--token-file is given once"; return 2; }; tokenfile="$2" ;;
          --max-wait)
            [ -z "${max_wait}" ] || { _migrate_usage; err "--max-wait is given once"; return 2; }
            _migrate_posint_ok "$2" || { _migrate_usage; err "--max-wait takes a positive whole number of seconds, not '$2'"; return 2; }
            max_wait="$2"
            ;;
          --repo)
            _migrate_repo_name_ok "$2" || { _migrate_usage; err "'$2' is not a repository name (the first character a letter, digit or '.'; then letters, digits, '.', '_' or '-'; never '.' or '..')"; return 2; }
            for seen in ${repos[@]+"${repos[@]}"}; do
              [ "${seen}" != "$2" ] || { _migrate_usage; err "--repo ${2} is given twice"; return 2; }
            done
            repos+=("$2")
            ;;
        esac
        shift 2
        ;;
      *) _migrate_usage; err "unknown argument '$1'"; return 2 ;;
    esac
  done
  [ -n "${org}" ] || { _migrate_usage; err "migrate needs --org <forge-org>; the org is not assumed"; return 2; }
  [ -n "${from}" ] || { _migrate_usage; err "migrate needs --from <github-org>"; return 2; }
  [ -n "${tokenfile}" ] || { _migrate_usage; err "migrate needs --token-file <file>"; return 2; }
  [ "${#repos[@]}" -ge 1 ] || { _migrate_usage; err "migrate needs --repo <name>, at least once; the repositories are named, never listed from the org"; return 2; }
  _migrate_name_ok "${org}" || { _migrate_usage; err "'${org}' is not an organization name"; return 2; }
  _migrate_name_ok "${from}" || { _migrate_usage; err "'${from}' is not an organization name"; return 2; }
  # The wait's bounds are positive whole numbers: --max-wait overrides MIGRATE_MAX_WAIT, and each of the four is
  # checked here, before anything is read or sent.
  if [ -n "${max_wait}" ]; then MIGRATE_MAX_WAIT="${max_wait}"; fi
  for name in MIGRATE_REQUEST_TIMEOUT MIGRATE_MAX_WAIT MIGRATE_STALL_WINDOW MIGRATE_POLL_INTERVAL; do
    _migrate_posint_ok "${!name}" \
      || { _migrate_usage; err "${name} must be a positive whole number of seconds, not '${!name}'"; return 2; }
  done

  _migrate_secret_file_read --token-file "${tokenfile}" MIGRATE_SECRET || return 1
  _egress_is_open || { err "the outbound window is closed; run bin/services egress open first"; return 1; }
  _migrate_secret_file_read "the migration account's token file" "$(migrator_token_file)" mtoken || return 1
  [[ "${mtoken}" =~ ^[0-9a-f]{40}$ ]] || { err "$(migrator_token_file) does not hold a forge token; run bin/services migration-account create"; return 1; }

  # Every repository is checked before the first is migrated.
  for repo in "${repos[@]}"; do
    forge_api --token "${mtoken}" --ok 200,404 GET "/repos/${org}/${repo}" >/dev/null || return 1
    [ "${FORGE_API_STATUS}" = 404 ] || { err "${org}/${repo} already exists on the forge; nothing was migrated"; return 1; }
  done

  total0="${SECONDS}"
  for repo in "${repos[@]}"; do
    t0="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    secs="${SECONDS}"
    echo "migrating ${from}/${repo} into ${org}/${repo}"
    _migrate_one "${org}" "${from}" "${repo}" "${mtoken}" "${secs}" \
      || { err "the migration of ${repo} failed; nothing after it was started; check bin/services egress status and migrate-token-check"; return 1; }
    t1="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    echo "migrated ${org}/${repo}: start ${t0} end ${t1}, $((SECONDS - secs)) seconds"
    _migrate_task_cleanup "${org}" "${repo}" || return 1
    _migrate_check_and_report || return 1
    n=$((n + 1))
  done
  echo "total: ${n} repositories, $((SECONDS - total0)) seconds"
}

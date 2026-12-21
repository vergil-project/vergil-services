#!/usr/bin/env bash
# tests/lib/migrate-fake.sh - the fakes the migration commands' check adds to tests/lib/forge-fake.sh:
# the forge's task table and a pg_dump of its database (forgejo_db_query, the nerdctl stub), and the
# VM's packet filter and kernel log (the nft and journalctl stubs). Source it after forge-fake.sh, so
# forgejo_db_query here replaces the one there.
#
# State, under $T_STATE:
#   forge/db/task            one row per line, "<id>|0|<status>|<owner>|<repo>" (type 0 is a migration)
#   forge/db/repo-url-cred   one line per repository whose stored clone URL holds a credential, "<id>|<name>"
#   forge/db/dump            what pg_dump --data-only prints
#   forge/db/dump-fail       present: pg_dump exits 1
#   forge/db/progress-<repo> a sequence of "<status>|<issues>|<prs>|<comments>" lines, the progress query's answers for
#                            that repository (lower case) in turn: each query pops the first line, and the last stays.
#                            Absent: a repository in forge/repo-vis/<org>/<repo> is ready (0|0|0|0), and one that is not
#                            there has no row.
#   nft/chain                the services_fw forward chain, one rule per line, "<handle>|<rule text>",
#                            first rule first; created with the three drops of lima/services.yaml
#   nft/fail-on-insert       a number: the insert with that ordinal (from 1) fails
#   nft/no-handle-on-insert  a number: the insert with that ordinal succeeds, but its echo has no handle line
#   nft/two-handles-on-insert a number: the insert with that ordinal succeeds, and its echo has two handle lines
#   nft/fail-on-delete       present: every `delete rule` fails
#   nft/fail-on-list         a number: the chain listing with that ordinal (from 1) fails
#   kernel-log               what `journalctl -k` prints
#   kernel-log-fail          present: journalctl exits 1

# forgejo_db_query: the fake of the psql in the Postgres container. It reads the SQL on stdin, logs it
# (a statement holds no secret) and answers the four statements the migration commands make, told apart
# by their text: every migration row with its repository's name, one repository's rows, the delete of
# finished rows, and the repositories whose stored clone URL holds a credential.
forgejo_db_query() {
  local S="${T_STATE}/forge/db" sql id type status owner repo ids keep n=0 org name del line
  [ "$#" -eq 0 ] || { echo "fake: forgejo_db_query takes no arguments" >&2; return 64; }
  sql="$(cat)"
  echo "forgejo_db_query stdin: ${sql}" >>"${T_LOG}"
  mkdir -p "${S}"
  [ -e "${S}/task" ] || : >"${S}/task"
  case "${sql}" in
    *"DELETE FROM task"*)
      ids="$(printf '%s' "${sql}" | sed -n 's/.*id IN (\([0-9, ]*\)).*/\1/p' | tr -d ' ')"
      : >"${S}/task.new"
      del=""
      while IFS='|' read -r id type status owner repo; do
        [ -n "${id}" ] || continue
        case ",${ids}," in
          *",${id},"*)
            if [ "${type}" = 0 ] && [ "${status}" != 0 ] && [ "${status}" != 1 ]; then
              del="${del}${id}"$'\n'
              n=$((n + 1))
              continue
            fi
            ;;
        esac
        printf '%s|%s|%s|%s|%s\n' "${id}" "${type}" "${status}" "${owner}" "${repo}" >>"${S}/task.new"
      done <"${S}/task"
      mv "${S}/task.new" "${S}/task"
      printf '%s' "${del}"
      echo "DELETE ${n}"
      ;;
    *'FROM repository r JOIN "user"'*)
      # the progress query: one repository's status and counts, as "<id>|<status>|<issues>|<prs>|<comments>"
      name="$(printf '%s' "${sql}" | sed -n "s/.*r.lower_name = '\([^']*\)'.*/\1/p")"
      if [ -e "${S}/progress-${name}" ]; then
        printf '1|%s\n' "$(head -n 1 "${S}/progress-${name}")"
        if [ "$(wc -l <"${S}/progress-${name}" | tr -d ' ')" -gt 1 ]; then
          tail -n +2 "${S}/progress-${name}" >"${S}/progress-${name}.new"
          mv "${S}/progress-${name}.new" "${S}/progress-${name}"
        fi
      elif compgen -G "${T_STATE}/forge/repo-vis/*/${name}" >/dev/null; then
        echo "1|0|0|0|0"
      fi
      ;;
    *"JOIN repository r ON"*"o.lower_name = '"*)
      org="$(printf '%s' "${sql}" | sed -n "s/.*o.lower_name = '\([^']*\)'.*/\1/p")"
      name="$(printf '%s' "${sql}" | sed -n "s/.*r.lower_name = '\([^']*\)'.*/\1/p")"
      while IFS='|' read -r id type status owner repo; do
        [ -n "${id}" ] || continue
        [ "${type}" = 0 ] || continue
        line="${owner,,}/${repo,,}"
        [ "${line}" = "${org}/${name}" ] && echo "${id}|${status}"
      done <"${S}/task"
      ;;
    *"LEFT JOIN repository"*)
      while IFS='|' read -r id type status owner repo; do
        [ -n "${id}" ] || continue
        [ "${type}" = 0 ] || continue
        echo "${id}|${status}|${repo}"
      done <"${S}/task"
      ;;
    *"original_url"*)
      keep="${S}/repo-url-cred"
      if [ -e "${keep}" ]; then cat "${keep}"; fi
      ;;
    *) echo "fake: an unexpected statement: ${sql}" >&2; return 64 ;;
  esac
  return 0
}

# migrate_fake_install: the VM-side stubs (after t_init and t_setup_services, which install the generic
# ones this replaces): nerdctl (pg_dump only; any other call is refused), nft (the services_fw forward
# chain) and journalctl (the kernel log). A password-like marker (PW-) in any argument is logged as LEAK
# and refused, as the forge fake does for curl.
migrate_fake_install() {
  t_vm_stub nerdctl <<'EOF'
echo "nerdctl $*" >>"${T_LOG}"
case "$*" in *PW-*) echo "LEAK nerdctl argv" >>"${T_LOG}"; echo "nerdctl stub: a secret is in argv" >&2; exit 64 ;; esac
case "${1:-}" in
  exec)
    case " $* " in
      *" pg_dump "*)
        [ ! -e "${T_STATE}/forge/db/dump-fail" ] || { echo "pg_dump: error: the stub's dump failed" >&2; exit 1; }
        if [ -e "${T_STATE}/forge/db/dump" ]; then cat "${T_STATE}/forge/db/dump"; fi
        ;;
      *) echo "nerdctl stub: unexpected exec: $*" >&2; exit 64 ;;
    esac
    ;;
  *) echo "nerdctl stub: unexpected call: $*" >&2; exit 64 ;;
esac
EOF
  t_vm_stub nft <<'EOF'
S="${T_STATE}/nft"
chain="${S}/chain"
mkdir -p "${S}"
if [ ! -e "${chain}" ]; then
  {
    echo '9|ip saddr 10.4.1.0/24 ip daddr != 10.4.1.0/24 ct state new,invalid counter drop'
    echo '10|ip saddr 10.4.0.0/16 oifname "eth0" ct state new,invalid counter drop'
    echo '11|iifname "eth0" ip daddr 10.4.0.0/16 counter drop'
  } >"${chain}"
fi
echo "nft $*" >>"${T_LOG}"
case "$*" in
  "-a list chain inet services_fw forward")
    lists="$(cat "${S}/lists" 2>/dev/null || echo 0)"
    lists=$((lists + 1))
    echo "${lists}" >"${S}/lists"
    if [ -e "${S}/fail-on-list" ] && [ "${lists}" = "$(cat "${S}/fail-on-list")" ]; then
      echo "Error: Could not process rule: the stub's chain listing failed" >&2
      exit 1
    fi
    printf 'table inet services_fw {\n\tchain forward {\n\t\ttype filter hook forward priority filter - 10; policy accept;\n'
    while IFS='|' read -r h r; do
      [ -n "${h}" ] || continue
      printf '\t\t%s # handle %s\n' "${r}" "${h}"
    done <"${chain}"
    printf '\t}\n}\n'
    ;;
  "--echo --handle -f -")
    while IFS= read -r line; do
      [ -n "${line}" ] || continue
      case "${line}" in
        "insert rule inet services_fw forward "*) ;;
        *) echo "nft stub: unexpected rule input: ${line}" >&2; exit 64 ;;
      esac
      echo "nft rule: ${line}" >>"${T_LOG}"
      ord="$(cat "${S}/inserts" 2>/dev/null || echo 0)"
      ord=$((ord + 1))
      echo "${ord}" >"${S}/inserts"
      if [ -e "${S}/fail-on-insert" ] && [ "${ord}" = "$(cat "${S}/fail-on-insert")" ]; then
        echo "Error: Could not process rule: the stub's insert failed" >&2
        exit 1
      fi
      h="$(cat "${S}/handle" 2>/dev/null || echo 100)"
      h=$((h + 1))
      echo "${h}" >"${S}/handle"
      # as nft lists a rule, a counter shows its packets and bytes
      rule="$(printf '%s' "${line#insert rule inet services_fw forward }" | sed 's/ counter / counter packets 0 bytes 0 /')"
      { printf '%s|%s\n' "${h}" "${rule}"; cat "${chain}"; } >"${chain}.new"
      mv "${chain}.new" "${chain}"
      echoed="insert rule inet services_fw forward ${rule}"
      if [ -e "${S}/no-handle-on-insert" ] && [ "${ord}" = "$(cat "${S}/no-handle-on-insert")" ]; then
        echo "${echoed}"
      elif [ -e "${S}/two-handles-on-insert" ] && [ "${ord}" = "$(cat "${S}/two-handles-on-insert")" ]; then
        echo "${echoed} # handle ${h}"
        echo "${echoed} # handle ${h}"
      else
        echo "${echoed} # handle ${h}"
      fi
    done
    echo "# new generation 65 by process 5113 (nft)"
    ;;
  "delete rule inet services_fw forward handle "*)
    [ ! -e "${S}/fail-on-delete" ] || { echo "Error: Could not process rule: the stub's delete failed" >&2; exit 1; }
    h="${!#}"
    grep -q "^${h}|" "${chain}" || { echo "Error: Could not process rule: No such file or directory" >&2; exit 1; }
    grep -v "^${h}|" "${chain}" >"${chain}.new"
    mv "${chain}.new" "${chain}"
    ;;
  *) echo "nft stub: unexpected call: $*" >&2; exit 64 ;;
esac
EOF
  t_vm_stub journalctl <<'EOF'
echo "journalctl $*" >>"${T_LOG}"
[ ! -e "${T_STATE}/kernel-log-fail" ] || { echo "journalctl: cannot read the journal" >&2; exit 1; }
if [ -e "${T_STATE}/kernel-log" ]; then cat "${T_STATE}/kernel-log"; fi
EOF
}

# migrate_fake_forge_networks <front address> <internal address>: the Forgejo container's inspect record,
# which `limactl shell ... sudo nerdctl inspect forgejo` prints (state-forgejo.json), with its namespace (pid
# 4242) holding the front address on eth1, the device of its front default route (issue 119: the window's
# route check reads it). Its routes are the pin's: the front route alone, unless a test writes netns/4242/routes.
migrate_fake_forge_networks() {
  printf '[{"State":{"Running":true,"Status":"running","Pid":4242},"NetworkSettings":{"Networks":{"forgejo_forge-internal":{"IPAddress":"%s"},"forgejo_forge-front":{"IPAddress":"%s"}}}}]\n' \
    "$2" "$1" >"${T_STATE}/state-forgejo.json"
  mkdir -p "${T_STATE}/netns/4242"
  printf '%s\n' "$1" >"${T_STATE}/netns/4242/addr-eth1"
}

# migrate_fake_vm_files: the VM's resolver file and its packet filter's definition of the shared interface.
migrate_fake_vm_files() {
  mkdir -p "${T_VM}/run/systemd/resolve" "${T_VM}/etc"
  printf '# This is /run/systemd/resolve/resolv.conf\nnameserver 192.168.5.3\nsearch .\n' >"${T_VM}/run/systemd/resolve/resolv.conf"
  printf 'define SHARED_IF = "eth0"          # user-v2, the shared VM network\n' >"${T_VM}/etc/services.nft"
}

# migrate_fake_reset: no nft rules added, no egress log, no migrator token file, no database rows, no dump.
migrate_fake_reset() {
  rm -rf "${T_STATE}/nft" "${T_STATE}/kernel-log" "${T_STATE}/kernel-log-fail" "${HOME}/.config/vergil-services"/egress-*.log \
    "${HOME}/.config/vergil-services/migrator-token" "${T_STATE}/netns"
  mkdir -p "${T_STATE}/forge/db"
}

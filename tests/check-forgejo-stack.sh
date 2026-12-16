#!/usr/bin/env bash
# tests/check-forgejo-stack.sh - the committed stack: its pins, its network, its mounts,
# its secrets and its app.ini (plan task 3; Review focus 12 and 17, the security rules of
# GHSA-397w-phmh-m6xx, GHSA-jpc6-h44q-8wfc, GHSA-j9q8-j7hv-g8ch and GHSA-v72c-wffj-45mx).
# shellcheck disable=SC2016 # the compose file's ${...} interpolations are compared literally
# Static: it reads the committed files and runs nothing. What the running stack does is
# shown on the Mac at D1.
set -uo pipefail
# shellcheck source=/dev/null
source "$(dirname "$0")/lib/macos-stubs.sh"

SF="${T_ROOT}/services/forgejo"
V="${SF}/versions.env"
C="${SF}/compose.yaml"
A="${SF}/app.ini.tmpl"
for f in "${V}" "${C}" "${A}" "${T_ROOT}/lib/forgejo.sh"; do
  if [ ! -f "${f}" ]; then
    echo "FAIL ${f#"${T_ROOT}"/} does not exist"
    exit 1
  fi
done

q() { yq -r "$1" "${C}"; }

# --- versions.env: full tags with digests, never latest (GHSA-j9q8-j7hv-g8ch) ---
images="$(grep -E '^[A-Z_]+_IMAGE(_[A-Z]+)?=' "${V}")"
t_expect_eq "$(printf '%s\n' "${images}" | wc -l | tr -d ' ')" "5" "versions.env pins five images"
t_expect_eq "$(grep -vcE '^(#.*|[A-Z_]+=[^[:space:]]+)$' "${V}")" "0" "versions.env holds only comments and KEY=VALUE lines"
t_expect_eq "$(grep -cE '^FORGEJO_IMAGE=[^@]*:17\.[0-9]+\.[0-9]+-rootless@sha256:[0-9a-f]{64}$' "${V}")" "1" "FORGEJO_IMAGE is a v17 -rootless tag with its digest"
t_expect_eq "$(grep -cE '^POSTGRES_IMAGE=[^@]*:[0-9][^@:]*@sha256:[0-9a-f]{64}$' "${V}")" "1" "POSTGRES_IMAGE is a tag with its digest"
t_expect_eq "$(grep -cE '^RUNNER_IMAGE=[^@]*:[0-9][^@:]*@sha256:[0-9a-f]{64}$' "${V}")" "1" "RUNNER_IMAGE is a tag with its digest"
t_expect_eq "$(printf '%s\n' "${images}" | grep -cvE '@sha256:[0-9a-f]{64}$')" "0" "every image carries a digest"
t_expect_eq "$(grep -v '^#' "${V}" | grep -ci 'latest')" "0" "no image is latest"

# --- the images are named in versions.env only ---
t_run "cd '${T_ROOT}' && grep -rnE '(forgejo/forgejo|library/postgres|forgejo/runner):' lib bin lima services/forgejo/compose.yaml services/forgejo/app.ini.tmpl"
t_expect_rc 1 "no image name is written outside versions.env"

# --- the network (GHSA-grmp-35fx-rv8m) ---
t_expect_eq "$(q '.services | keys | sort | join(",")')" "forgejo,postgres" "the stack is Forgejo and Postgres"
t_expect_eq "$(q '.services.postgres.networks | join(",")')" "forge-internal" "Postgres is attached only to forge-internal"
t_expect_eq "$(q '.networks.forge-internal.internal')" "true" "forge-internal is internal"
t_expect_eq "$(q '.services.postgres | has("ports")')" "false" "Postgres publishes no port"
t_expect_eq "$(q '.services.postgres | has("network_mode")')" "false" "Postgres sets no network mode"
t_expect_eq "$(q '.services.forgejo | has("network_mode")')" "false" "Forgejo sets no network mode"
t_expect_eq "$(grep -v '^ *#' "${C}" | grep -c '0\.0\.0\.0')" "0" "no service publishes a port on 0.0.0.0"
t_expect_eq "$(q '.services.forgejo.ports | length')" "2" "Forgejo publishes two ports"
t_expect_eq "$(q '.services.forgejo.ports[0]')" '${SERVICES_ADDRESS:?SERVICES_ADDRESS is set by lib/forgejo.sh}:${FORGE_PORT:?FORGE_PORT is set by lib/forgejo.sh}:${FORGE_PORT}' "the first is FORGE_PORT on the shared-network address"
t_expect_eq "$(q '.services.forgejo.ports[1]')" '127.0.0.1:${FORGE_PORT}:${FORGE_PORT}' "the second is FORGE_PORT on the VM's own 127.0.0.1"
t_expect_eq "$(grep -cE '(^|[^0-9])80([^0-9]|$)' <(q '.services[].ports[]?'))" "0" "nothing publishes port 80"
t_expect_eq "$(q '[.services[].ports[]? | select(test("^[0-9]+:"))] | length')" "0" "no published port omits its address"

# --- mounts: nothing outside /srv/services (the record's compose table) ---
t_expect_eq "$(q '[.services[].volumes[]? | split(":")[0] | select(test("^/srv/services/") | not)] | length')" "0" "no service mounts a path outside /srv/services"
t_expect_eq "$(q '[.services[].volumes[]? | select(test("^/") | not)] | length')" "0" "every mount is a host path, none a named volume"
t_expect_eq "$(q '.services.forgejo.volumes | join(",")')" "/srv/services/forgejo/data:/var/lib/gitea,/srv/services/forgejo/conf:/etc/forgejo,/srv/services/forgejo/secrets:/run/forgejo-secrets:ro" "Forgejo's mounts are the record's table"
t_expect_eq "$(q '.services.postgres.volumes | join(",")')" "/srv/services/postgres:/var/lib/postgresql/data,/srv/services/forgejo/secrets/db_password:/run/secrets/db_password:ro" "Postgres's mounts are the record's table"
t_expect_eq "$(q '.services.forgejo.environment.GITEA_APP_INI')" "/etc/forgejo/app.ini" "Forgejo reads /etc/forgejo/app.ini"
t_expect_eq "$(q '.services[].privileged // false' | grep -c true)" "0" "no service is privileged"

# --- the subnets: pinned, from the variables lib/forgejo.sh writes from lib/config.sh (#30) ---
# nerdctl hands out subnets in creation order, so each network pins its own; the firewall's
# FORGE_INTERNAL_NET and the pinned value come from the one definition, checked in check-template.sh.
t_expect_eq "$(q '.networks | keys | sort | join(",")')" "forge-front,forge-internal" "the stack defines exactly forge-front and forge-internal"
t_expect_eq "$(q '.networks.forge-internal.ipam.config[0].subnet')" '${FORGE_INTERNAL_NET:?FORGE_INTERNAL_NET is set by lib/forgejo.sh}' "forge-internal pins its subnet to FORGE_INTERNAL_NET"
t_expect_eq "$(q '.networks.forge-front.ipam.config[0].subnet')" '${FORGE_FRONT_NET:?FORGE_FRONT_NET is set by lib/forgejo.sh}' "forge-front pins its subnet to FORGE_FRONT_NET"
t_expect_eq "$(q '[.networks[] | .ipam.config | length] | join(",")')" "1,1" "each network pins exactly one subnet"
t_expect_eq "$(grep -cE '10\.4\.[0-9]+\.[0-9]+' "${C}")" "0" "compose.yaml holds no literal subnet"

# --- Postgres: the password only from db_password, no trust (GHSA-397w-phmh-m6xx, GHSA-jpc6-h44q-8wfc) ---
t_expect_eq "$(q '.services.postgres.environment.POSTGRES_PASSWORD_FILE')" "/run/secrets/db_password" "Postgres reads its password through POSTGRES_PASSWORD_FILE from db_password"
t_expect_eq "$(q '.services.postgres.environment | keys | map(select(test("PASSWORD$"))) | length')" "0" "Postgres has no POSTGRES_PASSWORD value"
t_run "cd '${T_ROOT}' && grep -rnE 'POSTGRES_HOST_AUTH_METHOD|POSTGRES_INITDB_ARGS|--auth|^[[:space:]]*host[[:space:]].*[[:space:]]trust' lib bin lima services"
t_expect_rc 1 "no committed file sets POSTGRES_HOST_AUTH_METHOD or a trust method for host connections"
# A password value appears only as a placeholder or as the _FILE path.
t_run "cd '${T_ROOT}' && grep -rnE '(PASSWD|PASSWORD)[A-Z_]*[[:space:]]*[:=]' lib bin lima services | grep -vE 'PASSWD = @@DB_PASSWD@@|POSTGRES_PASSWORD_FILE:'"
t_expect_rc 1 "no committed file sets a password"

# --- app.ini.tmpl: the pinned keys (Review focus 17; GHSA-v72c-wffj-45mx; the record's SERVICE_RUNTIME) ---
ini() { awk -v sec="[$1]" -v key="$2" '
  /^\[/ { cur = $0 }
  cur == sec && $1 == key && $2 == "=" { sub(/^[^=]*= */, ""); print; exit }
' "${A}"; }
t_expect_eq "$(awk '/^\[/ { exit } /^WORK_PATH = / { print; exit }' "${A}")" "WORK_PATH = /var/lib/gitea" "the top-level WORK_PATH is the data mount, above the first section (the key the forge writes back when it is absent)"
t_expect_eq "$(ini server DOMAIN)" "forge.home.arpa" "[server] DOMAIN is forge.home.arpa"
t_expect_eq "$(ini server HTTP_PORT)" "@@FORGE_PORT@@" "[server] HTTP_PORT is FORGE_PORT"
t_expect_eq "$(ini server ROOT_URL)" "http://forge.home.arpa:@@FORGE_PORT@@/" "[server] ROOT_URL carries FORGE_PORT"
t_expect_eq "$(ini server DISABLE_SSH)" "true" "[server] DISABLE_SSH is true"
t_expect_eq "$(ini server START_SSH_SERVER)" "false" "[server] START_SSH_SERVER is false"
t_expect_eq "$(ini server OFFLINE_MODE)" "true" "[server] OFFLINE_MODE is true"
t_expect_eq "$(ini service DISABLE_REGISTRATION)" "true" "[service] DISABLE_REGISTRATION is true"
t_expect_eq "$(ini service REQUIRE_SIGNIN_VIEW)" "true" "[service] REQUIRE_SIGNIN_VIEW is true"
t_expect_eq "$(ini repository FORCE_PRIVATE)" "false" "[repository] FORCE_PRIVATE is false: every repository is public inside the sealed instance (epic #2172 §7.4)"
t_expect_eq "$(ini repository DEFAULT_PRIVATE)" "public" "[repository] DEFAULT_PRIVATE is public: a repository created later starts public"
t_expect_eq "$(ini database DB_TYPE)" "postgres" "[database] DB_TYPE is postgres"
t_expect_eq "$(ini database PASSWD)" "@@DB_PASSWD@@" "[database] PASSWD is the placeholder bootstrap fills from db_password"
t_expect_eq "$(ini security INSTALL_LOCK)" "true" "[security] INSTALL_LOCK is true"
t_expect_eq "$(ini security SECRET_KEY_URI)" "file:/run/forgejo-secrets/secret_key" "[security] SECRET_KEY_URI is a file: URI"
t_expect_eq "$(ini security INTERNAL_TOKEN_URI)" "file:/run/forgejo-secrets/internal_token" "[security] INTERNAL_TOKEN_URI is a file: URI"
t_expect_eq "$(ini oauth2 JWT_SECRET_URI)" "file:/run/forgejo-secrets/jwt_secret" "[oauth2] JWT_SECRET_URI is a file: URI"
t_expect_eq "$(ini actions ENABLED)" "true" "[actions] ENABLED is true"
t_expect_eq "$(grep -o '@@[A-Z_]*@@' "${A}" | sort -u | tr '\n' ' ')" "@@DB_PASSWD@@ @@FORGE_PORT@@ " "the template's only placeholders are FORGE_PORT and DB_PASSWD"
t_expect_eq "$(grep -cE '^(SECRET_KEY|INTERNAL_TOKEN|JWT_SECRET) *=' "${A}")" "0" "no secret is written into the template"

# --- the Mermaid source size (the human's scope change on the task, epic 2053 spec 7.7) ---
mermaid="$(ini markup MERMAID_MAX_SOURCE_CHARACTERS)"
if [[ "${mermaid}" =~ ^[0-9]+$ ]] && [ "${mermaid}" -gt 5000 ]; then
  t_pass "[markup] MERMAID_MAX_SOURCE_CHARACTERS is raised above Forgejo's default of 5000"
else
  t_fail "[markup] MERMAID_MAX_SOURCE_CHARACTERS is raised above Forgejo's default of 5000" "got '${mermaid}'"
fi

# --- the library: its functions ---
for fn in apply_ownership cmd_bootstrap forgejo_exec forgejo_stack_up forgejo_stack_down; do
  t_run "source '${T_ROOT}/lib/forgejo.sh'; declare -F ${fn}"
  t_expect_rc 0 "lib/forgejo.sh defines ${fn}"
done

# --- the README documents the task ---
README="${T_ROOT}/README.md"
for needle in "bin/services bootstrap" "already carries a file system" "limactl disk delete" \
  "REQUIRE_SIGNIN_VIEW" "DEFAULT_PRIVATE" "local socket" "MERMAID_MAX_SOURCE_CHARACTERS" "1000:1000"; do
  if grep -qF -- "${needle}" "${README}"; then t_pass "the README documents '${needle}'"; else t_fail "the README documents '${needle}'"; fi
done

t_summary

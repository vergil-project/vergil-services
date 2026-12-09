#!/usr/bin/env bash
# lib/upgrade.sh - bin/services upgrade: apply whatever services/forgejo/versions.env now
# pins, after a pre-upgrade backup, and check that what runs is what is pinned. Sourced by
# bin/services after lib/snapshot.sh. It changes no pin: a pull request bumps versions.env,
# and the owner runs `bin/services upgrade` once it has merged (docs/operating.md).

# _pinned_forgejo_version: the version in FORGEJO_IMAGE's tag (17.0.2 from
# ...:17.0.2-rootless@sha256:...).
_pinned_forgejo_version() {
  local tag="${FORGEJO_IMAGE%@*}"
  tag="${tag##*:}"
  printf '%s\n' "${tag%%-*}"
}

# _running_forgejo_version: the version `forgejo --version` reports inside the container. The
# pinned binary prints, on its first line, urfave/cli's `<Name> version <Version>` with Forgejo's
# version and build details, for example:
#   forgejo version 17.0.2+gitea-1.22.0 (release name 17.0.2) built with go1.24 : bindata, sqlite ...
# The version is the release name (X.Y.Z, digits only), not the gitea build string. Any other
# first line, including the capital-F `Forgejo version` of older builds, fails loudly.
_running_forgejo_version() {
  local out first version
  out="$(forgejo_exec --version)" || { err "forgejo --version failed inside the ${FORGEJO_CONTAINER} container"; return 1; }
  first="$(printf '%s\n' "${out}" | head -n 1)"
  version="$(printf '%s\n' "${first}" | sed -n 's/^forgejo version [^ ][^ ]* (release name \([0-9][0-9]*\.[0-9][0-9]*\.[0-9][0-9]*\)).*/\1/p')"
  [ -n "${version}" ] || { err "cannot read a version from forgejo --version: ${out}"; return 1; }
  printf '%s\n' "${version}"
}

# _running_images: the image reference each running container was created from, one per
# line, from `nerdctl inspect` on every running container. That is Config.Image, the full
# reference with its digest; the top-level Image of nerdctl inspect is only the content digest.
_running_images() {
  local ids py inspect
  py="$(services_python)" || return 1
  ids="$(limactl shell "${SERVICES_VM}" -- sudo nerdctl ps -q)" || { err "nerdctl ps failed in the ${SERVICES_VM} VM"; return 1; }
  [ -n "${ids}" ] || return 0
  # The ids are separate arguments, so they are left unquoted on purpose.
  # shellcheck disable=SC2086
  inspect="$(limactl shell "${SERVICES_VM}" -- sudo nerdctl inspect ${ids})" || { err "nerdctl inspect failed in the ${SERVICES_VM} VM"; return 1; }
  printf '%s\n' "${inspect}" | "${py}" -I -c '
import json, sys

try:
    containers = json.load(sys.stdin)
except ValueError as exc:
    print(f"services: cannot read the nerdctl inspect output: {exc}", file=sys.stderr)
    sys.exit(1)
for ctr in containers:
    config = ctr.get("Config") if isinstance(ctr, dict) else None
    image = config.get("Image") if isinstance(config, dict) else None
    if not isinstance(image, str) or not image:
        print("services: a running container reports no Config.Image reference", file=sys.stderr)
        sys.exit(1)
    print(image)
'
}

# _upgrade_check <snapshot name>: exit 1, naming both values and the snapshot taken first,
# unless the running Forgejo version and each running image reference (Config.Image: its tag and
# content digest, matched in full) are what versions.env pins. A pinned image with no running container is a mismatch too.
_upgrade_check() {
  local snapshot="$1" want got images pin repo image found
  want="$(_pinned_forgejo_version)"
  got="$(_running_forgejo_version)" || return 1
  if [ "${got}" != "${want}" ]; then
    err "the running Forgejo version is ${got}, but versions.env pins ${want}; the pre-upgrade snapshot is ${snapshot}"
    return 1
  fi
  images="$(_running_images)" || return 1
  for pin in "${FORGEJO_IMAGE}" "${POSTGRES_IMAGE}"; do
    repo="${pin%%[:@]*}"
    found=0
    while IFS= read -r image; do
      [ -n "${image}" ] || continue
      [ "${image%%[:@]*}" = "${repo}" ] || continue
      found=1
      if [ "${image}" != "${pin}" ]; then
        err "the running image ${image} differs from the pinned ${pin} (a different tag or content digest); the pre-upgrade snapshot is ${snapshot}"
        return 1
      fi
    done <<<"${images}"
    if [ "${found}" = "0" ]; then
      err "no running container uses ${repo}, but versions.env pins ${pin}; the pre-upgrade snapshot is ${snapshot}"
      return 1
    fi
  done
}

# cmd_upgrade: back up first, start the stack on the pinned images, then check the running
# version and image digests against the pins (Review focus 10). It runs under the one lock
# the dispatcher took: cmd_backup and cmd_up take none.
cmd_upgrade() {
  local snapshot
  [ "$#" -eq 0 ] || { err "usage: bin/services upgrade"; return 2; }
  forgejo_versions_load || return 1
  if ! cmd_backup --pre-upgrade; then
    err "the pre-upgrade backup or its verify failed, so nothing was upgraded; the ${SERVICES_VM} VM was left stopped if it was running, so that nothing starts on the pinned images before a good snapshot exists"
    return 1
  fi
  snapshot="${BACKUP_SNAPSHOT}"
  [ -n "${snapshot}" ] || { err "the pre-upgrade backup named no snapshot"; return 1; }
  cmd_up || { err "bin/services up failed on the pinned images; the pre-upgrade snapshot is ${snapshot}"; return 1; }
  _upgrade_check "${snapshot}" || return 1
  _status_set "${SERVICES_SNAPSHOT_DIR}/${snapshot}" upgrade-succeeded "$(_utc_iso)" || return 1
  echo "upgraded to the pinned images (Forgejo $(_pinned_forgejo_version)); the pre-upgrade snapshot ${snapshot} is released to retention"
}

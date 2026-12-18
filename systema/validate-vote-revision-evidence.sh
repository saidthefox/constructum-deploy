#!/usr/bin/env bash
# Validate the host-side judgment-revision evidence selected by one release tier.
# This command reads metadata and hashes only; it never changes the evidence,
# configuration, containers, database, or canonical record.
set -Eeuo pipefail
umask 077

refuse() {
  printf 'BLOCKED: %s\n' "$*" >&2
  return 1
}

reject_symlink_components() {
  local input=${1:?path is required} current= component
  local -a components=()
  [[ "$input" == /* ]] || refuse "path must be absolute: $input" || return
  IFS=/ read -r -a components <<<"${input#/}"
  for component in "${components[@]}"; do
    [[ -n "$component" && "$component" != . && "$component" != .. ]] \
      || refuse "path contains an unsafe component: $input" || return
    current="$current/$component"
    [[ ! -L "$current" ]] || refuse "path component is a symlink: $current" || return
  done
}

env_value() {
  local file=${1:?environment file is required} key=${2:?key is required}
  awk -v key="$key" '
    index($0, key "=") == 1 { count++; value = substr($0, length(key) + 2) }
    END {
      if (count != 1) exit 65
      print value
    }
  ' "$file" || refuse "environment must define $key exactly once"
}

structural=0
if [[ ${1:-} == --structural ]]; then
  structural=1
  shift
fi

if ((structural == 1)); then
  (($# == 3)) || {
    echo >&2 "usage: $0 --structural production|staging SYSTEMA.env EVIDENCE.json"
    exit 64
  }
else
  (($# == 2)) || {
    echo >&2 "usage: $0 production|staging /etc/systema/compose/releases/RELEASE.env"
    exit 64
  }
fi

tier=$1
env_file=$2
case "$tier" in
  production)
    digest_key=SYSTEMA_PROD_VOTE_REVISION_EVIDENCE_DIGEST
    file_sha_key=SYSTEMA_PROD_VOTE_REVISION_EVIDENCE_FILE_SHA256
    ;;
  staging)
    digest_key=SYSTEMA_STAGING_VOTE_REVISION_EVIDENCE_DIGEST
    file_sha_key=SYSTEMA_STAGING_VOTE_REVISION_EVIDENCE_FILE_SHA256
    ;;
  *)
    refuse "tier must be exactly production or staging"
    exit 64
    ;;
esac

[[ -f "$env_file" && -r "$env_file" && ! -L "$env_file" ]] \
  || refuse "environment must be a readable regular file, not a symlink: $env_file"
evidence_digest=$(env_value "$env_file" "$digest_key") || exit 65
file_sha=$(env_value "$env_file" "$file_sha_key") || exit 65
[[ "$evidence_digest" =~ ^[0-9a-f]{64}$ ]] \
  || refuse "$digest_key must be lowercase SHA-256"
[[ "$file_sha" =~ ^[0-9a-f]{64}$ ]] \
  || refuse "$file_sha_key must be lowercase SHA-256"

if ((structural == 1)); then
  evidence_file=$3
else
  env_mode=$(stat -c '%a' -- "$env_file") || exit 66
  env_owner=$(stat -c '%u:%g' -- "$env_file") || exit 66
  [[ "$env_mode" == 600 && "$env_owner" == 0:0 ]] \
    || refuse "release environment must be mode 0600 and owned by root:root"
  evidence_file="/etc/systema/evidence/$tier/$file_sha/vote-revision-repair.json"
fi

reject_symlink_components "$evidence_file" || exit 77
resolved=$(realpath -e -- "$evidence_file" 2>/dev/null) \
  || refuse "evidence file is absent: $evidence_file"
[[ "$resolved" == "$evidence_file" && -f "$evidence_file" && ! -L "$evidence_file" ]] \
  || refuse "evidence must be an absolute canonical regular file, not a symlink"

size=$(stat -c '%s' -- "$evidence_file") || exit 66
((size > 0 && size <= 134217728)) \
  || refuse "evidence is empty or exceeds the 128 MiB review limit"
mode=$(stat -c '%a' -- "$evidence_file") || exit 66
[[ "$mode" == 440 ]] || refuse "evidence must have exact mode 0440"
links=$(stat -c '%h' -- "$evidence_file") || exit 66
[[ "$links" == 1 ]] || refuse "evidence must not have additional hard links"

if ((structural == 0)); then
  for ancestor in /etc /etc/systema; do
    [[ -d "$ancestor" && ! -L "$ancestor" ]] \
      || refuse "required configuration ancestor is missing or linked: $ancestor"
    [[ $(stat -c '%u:%g' -- "$ancestor") == 0:0 ]] \
      || refuse "configuration ancestor is not owned by root:root: $ancestor"
    ancestor_mode=$(stat -c '%a' -- "$ancestor") || exit 66
    (((8#$ancestor_mode & 022) == 0)) \
      || refuse "configuration ancestor is group/world writable: $ancestor"
  done
  for private_dir in /etc/systema/evidence "/etc/systema/evidence/$tier" \
    "/etc/systema/evidence/$tier/$file_sha"; do
    [[ -d "$private_dir" && ! -L "$private_dir" ]] \
      || refuse "private evidence directory is missing or linked: $private_dir"
    [[ $(stat -c '%u:%g %a' -- "$private_dir") == "0:0 700" ]] \
      || refuse "private evidence directory must be root:root mode 0700: $private_dir"
  done
  [[ $(stat -c '%u:%g' -- "$evidence_file") == 0:1000 ]] \
    || refuse "evidence must be owned by numeric root:1000 for the app runtime"
fi

actual_sha=$(sha256sum -- "$evidence_file" | awk '{print $1}')
[[ "$actual_sha" == "$file_sha" ]] \
  || refuse "evidence bytes do not match $file_sha_key"

jq -se --arg digest "$evidence_digest" '
  length == 1 and (.[0] |
    type == "object" and
    (keys | sort) == (["schema", "capturedAt", "binding", "evidenceDigest"] | sort) and
    .schema == "systema.vote-revision-repair-evidence.v1" and
    (.capturedAt | type == "string" and
      test("^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}\\.[0-9]{3}Z$")) and
    (.binding | type == "object") and
    .evidenceDigest == $digest)
' "$evidence_file" >/dev/null \
  || refuse "evidence JSON shape or semantic digest selector is invalid"

jq -cn --arg environment "$tier" --arg hostPath "$evidence_file" \
  --arg evidenceDigest "$evidence_digest" --arg fileSha256 "$actual_sha" '{
    schema: "systema.vote-revision-runtime-selection.v1",
    environment: $environment,
    hostPath: $hostPath,
    containerPath: "/run/secrets/systema-vote-revision-evidence.json",
    evidenceDigest: $evidenceDigest,
    fileSha256: $fileSha256,
    owner: "0:1000",
    mode: "0440"
  }'

#!/usr/bin/env bash
# Validate and run the closed production Compose projection. This path does not
# read, synthesize, or require staging configuration.
set -Eeuo pipefail
umask 077

refuse() {
  printf 'BLOCKED: %s\n' "$*" >&2
  return 1
}

reject_symlink_components() {
  local input=${1:?path is required} absolute current= component
  local -a components=()
  absolute=$(realpath -m -- "$input") || refuse "cannot normalize path: $input" || return
  IFS=/ read -r -a components <<<"${absolute#/}"
  for component in "${components[@]}"; do
    [[ -n "$component" ]] || continue
    current="$current/$component"
    [[ ! -L "$current" ]] || refuse "path component is a symlink: $current" || return
  done
}

(($# >= 2)) || {
  echo >&2 "usage: $0 PRODUCTION.env COMPOSE-COMMAND [ARG ...]"
  exit 64
}

env_file=$1
shift
package_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
[[ -f "$package_dir/.env.production.example" && \
   -r "$package_dir/.env.production.example" && \
   ! -L "$package_dir/.env.production.example" ]] \
  || refuse "packaged production environment template is missing or linked" || exit 66
for argument in "$@"; do
  case "$argument" in
    --profile|--profile=*|-f|-f?*|--file|--file=*|--env-file|--env-file=*|--project-directory|--project-directory=*|-p|-p?*|--project-name|--project-name=*)
      refuse "profile, file, environment, and project overrides are not accepted" || exit
      ;;
    systema-postgres-test|systema-postgres-test=*|systema-migrate-test|systema-migrate-test=*|systema-chain-test|systema-chain-test=*|systema-app-test|systema-app-test=*|systema-mcp-test|systema-mcp-test=*|systema-window-test|systema-window-test=*)
      refuse "staging services are not accepted by the production runner" || exit
      ;;
  esac
done

reject_symlink_components "$env_file" || exit 1
[[ -f "$env_file" && -r "$env_file" && ! -L "$env_file" ]] \
  || refuse "environment input must be a readable regular file, not a symlink: $env_file" || exit 1

for selector in DOCKER_HOST DOCKER_CONTEXT; do
  if [[ -n ${!selector:-} ]]; then
    refuse "$selector must be unset; the production runner uses the local default Docker context" || exit 1
  fi
done

scratch=$(mktemp -d) || {
  refuse "cannot create production validation workspace" || exit 1
}
rendered="$scratch/compose.json"
env_snapshot="$scratch/production.env"
cleanup() { rm -rf -- "$scratch"; }
trap cleanup EXIT INT TERM HUP
python3 - "$env_file" "$env_snapshot" <<'PY'
import os
import stat
import sys

source, destination = sys.argv[1:]
try:
    descriptor = os.open(source, os.O_RDONLY | os.O_CLOEXEC | os.O_NOFOLLOW)
except OSError:
    raise SystemExit("environment input could not be opened without following a link")
try:
    metadata = os.fstat(descriptor)
    if not stat.S_ISREG(metadata.st_mode):
        raise SystemExit("environment input is not a regular file")
    if metadata.st_mode & 0o077:
        raise SystemExit("environment input must not be group/world accessible")
    if metadata.st_size <= 0 or metadata.st_size > 1024 * 1024:
        raise SystemExit("environment input is empty or exceeds 1 MiB")
    output = os.open(destination, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
    with os.fdopen(output, "wb", closefd=True) as handle:
        remaining = 1024 * 1024 + 1
        while remaining:
            chunk = os.read(descriptor, min(65536, remaining))
            if not chunk:
                break
            handle.write(chunk)
            remaining -= len(chunk)
        if remaining == 0 and os.read(descriptor, 1):
            raise SystemExit("environment input exceeds 1 MiB")
finally:
    os.close(descriptor)
PY

# Compose gives the calling process environment precedence over --env-file.
# Start the Docker CLI with a closed environment so ambient SYSTEMA_*,
# COMPOSE_*, and unrelated shell variables cannot replace reviewed values.
docker_environment=(env -i "PATH=$PATH")
if [[ -n ${HOME:-} ]]; then
  docker_environment+=("HOME=$HOME")
fi
if [[ -n ${DOCKER_CONFIG:-} ]]; then
  docker_environment+=("DOCKER_CONFIG=$DOCKER_CONFIG")
fi
docker_command=("${docker_environment[@]}" docker --context default)

malformed=$(awk '
  /^[[:space:]]*($|#)/ { next }
  !/^[A-Za-z_][A-Za-z0-9_]*=/ { print NR }
' "$env_snapshot")
[[ -z "$malformed" ]] || {
  echo >&2 "environment file contains malformed assignments on line(s):"
  printf '%s\n' "$malformed" >&2
  exit 65
}
duplicates=$(awk -F= '
  /^[[:space:]]*($|#)/ { next }
  { count[$1]++ }
  END { for (key in count) if (count[key] > 1) print key }
' "$env_snapshot" | LC_ALL=C sort)
[[ -z "$duplicates" ]] || {
  echo >&2 "environment file defines variables more than once:"
  printf '%s\n' "$duplicates" >&2
  exit 65
}
awk -F= '
  /^[[:space:]]*($|#)/ { next }
  { print $1 }
' "$env_snapshot" | LC_ALL=C sort >"$scratch/actual-environment-keys"
awk -F= '
  /^[[:space:]]*($|#)/ { next }
  { print $1 }
' "$package_dir/.env.production.example" | LC_ALL=C sort \
  >"$scratch/required-environment-keys"
cmp -s -- "$scratch/required-environment-keys" "$scratch/actual-environment-keys" || {
  refuse "production environment key roster differs from the closed template" || exit 65
}
if grep -Eq '^[A-Za-z_][A-Za-z0-9_]*=.*(REPLACE_|example\.invalid|sha256:0{64}$|0x0{40}$)' "$env_snapshot"; then
  refuse "production environment still contains example or placeholder values" || exit 78
fi

compose_file="$package_dir/compose.production.yml"

for required in "$compose_file" "$package_dir/.env.production.example" "$package_dir/LICENSE" \
  "$package_dir/postgres-image/Dockerfile" \
  "$package_dir/postgres-init/10-runtime-role.sh" "$package_dir/.dockerignore"; do
  [[ -f "$required" && -r "$required" && ! -L "$required" ]] \
    || refuse "packaged production input is missing or linked: ${required#"$package_dir/"}" || exit 66
done
license_sha256=9252247221026434396bea78806a1fcd06ce66df2845028c393fec0caa1395da
[[ $(sha256sum -- "$package_dir/LICENSE" | awk '{print $1}') == "$license_sha256" ]] \
  || refuse "production package MIT license differs from the release contract" || exit 66
python3 - "$compose_file" <<'PY'
import re
import sys

with open(sys.argv[1], "r", encoding="utf-8") as handle:
    source = handle.read()
match = re.search(
    r"(?ms)^  systema-mcp:\s*$\n(.*?)(?=^  [A-Za-z0-9_.-]+:\s*$|^networks:\s*$)",
    source,
)
if match is None:
    raise SystemExit("missing service mapping in source: systema-mcp")
count = len(re.findall(r"(?m)^    depends_on:\s*$", match.group(1)))
if count != 1:
    raise SystemExit(f"systema-mcp must contain exactly one depends_on mapping; found {count}")
PY

grep -Fq 'FROM ${POSTGRES_BASE_IMAGE}' "$package_dir/postgres-image/Dockerfile"
grep -Fq 'postgres-init/10-runtime-role.sh' "$package_dir/postgres-image/Dockerfile"
grep -Fq '/usr/share/licenses/systema-ops/LICENSE' "$package_dir/postgres-image/Dockerfile"
grep -Eq '^USER[[:space:]]+70:70$' "$package_dir/postgres-image/Dockerfile"
grep -Fq 'CREATE ROLE systema_backup LOGIN' "$package_dir/postgres-init/10-runtime-role.sh"
grep -Fq 'CREATE ROLE systema_diagnostics LOGIN' "$package_dir/postgres-init/10-runtime-role.sh"
grep -Fq 'ALTER ROLE systema_backup SET default_transaction_read_only = on' \
  "$package_dir/postgres-init/10-runtime-role.sh"
grep -Fq 'GRANT SELECT ON ALL TABLES IN SCHEMA public TO systema_backup' \
  "$package_dir/postgres-init/10-runtime-role.sh"
grep -Fq 'ALTER ROLE systema_diagnostics SET default_transaction_read_only = on' \
  "$package_dir/postgres-init/10-runtime-role.sh"
grep -Fq 'GRANT CONNECT ON DATABASE :"database_name" TO systema_diagnostics' \
  "$package_dir/postgres-init/10-runtime-role.sh"
if grep -Fq 'GRANT SELECT ON ALL TABLES IN SCHEMA public TO systema_diagnostics' \
    "$package_dir/postgres-init/10-runtime-role.sh"; then
  refuse "diagnostics role must not receive table-wide access" || exit 65
fi
grep -Fq 'ALTER DEFAULT PRIVILEGES FOR ROLE systema_migrator IN SCHEMA public' \
  "$package_dir/postgres-init/10-runtime-role.sh"
[[ $(grep -Fc 'NOBYPASSRLS' "$package_dir/postgres-init/10-runtime-role.sh") -eq 4 ]]
expected_ignore=$'**\n!postgres-image/\n!postgres-image/Dockerfile\n!postgres-init/\n!postgres-init/10-runtime-role.sh\n!LICENSE'
[[ $(<"$package_dir/.dockerignore") == "$expected_ignore" ]] \
  || refuse "PostgreSQL build context allowlist differs from the release contract" || exit 65

if "${docker_command[@]}" compose --env-file /dev/null --profile production \
    -f "$compose_file" config --quiet >/dev/null 2>&1; then
  refuse "production Compose unexpectedly accepted an empty environment" || exit 1
fi
"${docker_command[@]}" compose --env-file "$env_snapshot" --profile production \
  -f "$compose_file" config --format json >"$rendered"

jq -e '
  def digest_image: (.image | type == "string" and test("@sha256:[0-9a-fA-F]{64}$"));
  def locked_down:
    .read_only == true and
    .user != null and .user != "0" and .user != "0:0" and
    (.cap_drop | index("ALL") != null) and
    (.security_opt | index("no-new-privileges:true") != null) and
    (.pids_limit | type == "number" and . > 0) and
    (.mem_limit | tonumber > 0) and
    (.cpus | type == "number" and . > 0) and
    (.privileged != true);
  def network_keys($service): ($service.networks | keys | sort);
  def volume_targets($service): ([$service.volumes[]?.target] | sort);
  def has_env($service; $key): (($service.environment // {}) | has($key));
  def bind_for($service; $target):
    [$service.volumes[]? | select(.type == "bind" and .target == $target)];
  def postgres_loopback_port($service):
    ($service.ports | length == 1) and
    ($service.ports[0].host_ip == "127.0.0.1") and
    ($service.ports[0].target == 5432) and
    ($service.ports[0].protocol == "tcp") and
    ($service.ports[0].published | test("^[1-9][0-9]{0,4}$")) and
    (($service.ports[0].published | tonumber) <= 65535);
  [
    "systema-postgres", "systema-migrate", "systema-chain", "systema-app",
    "systema-mcp", "systema-window"
  ] as $services |
  ["systema-postgres"] as $postgres |
  ["systema-app"] as $apps |
  [
    "NUDGE_KEY", "GALLERY_KEY", "HOUSE_LINK_OVERRIDE_KEY",
    "CHAINKEY_MASTER_KEY", "JWT_SECRET", "WORLD_RP_SIGNING_KEY",
    "WORLD_SESSION_SECRET"
  ] as $app_authorities |
  . as $root |
  (bind_for($root.services["systema-window"]; "/log-public")[0].source) as $public_root |
  (bind_for($root.services["systema-window"]; "/witness-public")[0].source) as $witness_root |
  (bind_for($root.services["systema-postgres"]; "/var/lib/postgresql/data")[0].source |
    sub("/data/production/postgres$"; "")) as $state_root |
  (bind_for($root.services["systema-app"]; "/shadow")[0].source) as $record_root |
  (bind_for($root.services["systema-app"]; "/laws")[0].source) as $lawbook_root |
  (bind_for($root.services["systema-chain"]; "/archive")[0].source) as $chain_archive_root |
  (bind_for($root.services["systema-app"]; "/run/secrets/systema-forge-lifecycle")[0].source) as $lifecycle_root |
  ($root.services["systema-app"].environment.SYSTEMA_VOTE_REVISION_EVIDENCE_FILE_SHA256) as $revision_sha |
  (bind_for($root.services["systema-app"]; "/run/secrets/systema-vote-revision-evidence.json")) as $revision_binds |
  (.name == "systema-constructum") and
  ((.services | keys | sort) == ($services | sort)) and
  all($services[]; $root.services[.] | digest_image) and
  all($services[]; ($root.services[.] | has("build") | not)) and
  all($services[]; $root.services[.] | locked_down) and
  all($services[]; $root.services[.].logging.driver == "local") and
  all($services[]; $root.services[.].logging.options["max-size"] == "10m") and
  all($services[]; $root.services[.].logging.options["max-file"] == "5") and
  (.services["systema-postgres"].user == "70:70") and
  all($services[]; . as $name |
    ($postgres | index($name)) != null or $root.services[$name].user == "1000:1000") and
  all($services[]; $root.services[.].environment.SYSTEMA_ENVIRONMENT == "production") and
  all($services[]; $root.services[.].profiles == ["production"]) and
  (.services["systema-window"].environment.PUBLIC_INDEXABLE == "0") and
  (network_keys(.services["systema-postgres"]) == ["systema-prod-data"]) and
  (network_keys(.services["systema-migrate"]) == ["systema-prod-data"]) and
  (network_keys(.services["systema-chain"]) == ["systema-prod-backend"]) and
  (network_keys(.services["systema-mcp"]) == ["systema-prod-backend"]) and
  (network_keys(.services["systema-app"]) == ["systema-prod-backend", "systema-prod-data", "systema-prod-edge"]) and
  (network_keys(.services["systema-window"]) == ["systema-prod-backend", "systema-prod-edge"]) and
  (.networks | keys | sort) == ["systema-prod-backend", "systema-prod-data", "systema-prod-edge"] and
  .networks["systema-prod-data"].internal == true and
  .networks["systema-prod-backend"].internal == true and
  (.services["systema-postgres"].environment.POSTGRES_USER == "systema_admin") and
  (.services["systema-postgres"].environment.SYSTEMA_DB_BACKUP_PASSWORD | length > 0) and
  (.services["systema-postgres"].environment.SYSTEMA_DB_DIAGNOSTICS_PASSWORD | length > 0) and
  (.services["systema-postgres"].entrypoint | join(" ") |
    contains("/docker-entrypoint-initdb.d/10-runtime-role.sh")) and
  (bind_for(.services["systema-postgres"]; "/docker-entrypoint-initdb.d") | length == 0) and
  (bind_for(.services["systema-postgres"]; "/var/lib/postgresql/data") | length == 1) and
  (.services["systema-app"].environment.DATABASE_URL | test("^postgres(ql)?://systema:")) and
  (.services["systema-migrate"].environment.DATABASE_URL | test("^postgres(ql)?://systema_migrator:")) and
  (.services["systema-app"].environment.DATABASE_URL != .services["systema-migrate"].environment.DATABASE_URL) and
  (.services["systema-app"].environment.DATABASE_URL ==
    ("postgresql://systema:" + (.services["systema-postgres"].environment.SYSTEMA_DB_RUNTIME_PASSWORD | @uri) +
      "@systema-postgres:5432/systema?schema=public")) and
  (.services["systema-migrate"].environment.DATABASE_URL ==
    ("postgresql://systema_migrator:" + (.services["systema-postgres"].environment.SYSTEMA_DB_MIGRATOR_PASSWORD | @uri) +
      "@systema-postgres:5432/systema?schema=public")) and
  (.services["systema-app"].image == .services["systema-migrate"].image) and
  all($services[]; has_env($root.services[.]; "ADMIN_SEED_PASSWORD") | not) and
  all($services[]; . as $service |
    (($apps | index($service)) != null) or all($app_authorities[]; has_env($root.services[$service]; .) | not)) and
  all($services[]; . as $service |
    (($apps | index($service)) != null) or
      ((has_env($root.services[$service]; "SYSTEMA_VOTE_REVISION_EVIDENCE_FILE") | not) and
       (has_env($root.services[$service]; "SYSTEMA_VOTE_REVISION_EVIDENCE_DIGEST") | not) and
       (has_env($root.services[$service]; "SYSTEMA_VOTE_REVISION_EVIDENCE_FILE_SHA256") | not))) and
  all($services[]; . as $service |
    (($postgres | index($service)) != null) or
      ((has_env($root.services[$service]; "POSTGRES_PASSWORD") | not) and
       (has_env($root.services[$service]; "SYSTEMA_DB_BACKUP_PASSWORD") | not) and
       (has_env($root.services[$service]; "SYSTEMA_DB_DIAGNOSTICS_PASSWORD") | not))) and
  (.services["systema-app"].environment.BEDROCK_MANIFEST_PATH == "records/systema-bedrock-provenance-v1.json") and
  (.services["systema-app"].environment.LAWS_PATH == "/laws/LAWS.md") and
  (.services["systema-app"].environment.STANCE_PATH == "/laws/SYSTEMA-CONSTRUCTUM-ORIENTATION.md") and
  (.services["systema-app"].environment.SYSTEMA_VOTE_REVISION_EVIDENCE_FILE ==
    "/run/secrets/systema-vote-revision-evidence.json") and
  (.services["systema-app"].environment.SYSTEMA_VOTE_REVISION_EVIDENCE_DIGEST |
    test("^[0-9a-f]{64}$")) and
  ($revision_sha | test("^[0-9a-f]{64}$")) and
  (.services["systema-app"].environment.CHAINKEY_ALLOW_PLAINTEXT == "0") and
  (.services["systema-app"].environment.WALLET_AUTH_ANY == "0") and
  (.services["systema-app"].environment.WORLD_WALLET_AUTH_ORIGIN ==
    .services["systema-window"].environment.PUBLIC_ORIGIN) and
  (.services["systema-app"].environment.PROVIDER_TURN_MCP_URL ==
    (.services["systema-window"].environment.PUBLIC_ORIGIN + "/mcp")) and
  (.services["systema-app"].environment.CHAIN_URL == "http://systema-chain:4000") and
  (.services["systema-mcp"].environment.SYSTEMA_APP == "http://systema-app:3000") and
  (.services["systema-mcp"].environment.MCP_ALLOWED_ORIGINS ==
    .services["systema-window"].environment.PUBLIC_ORIGIN) and
  (.services["systema-window"].environment.SYSTEMA_APP == "http://systema-app:3000") and
  (.services["systema-window"].environment.SYSTEMA_CHAIN == "http://systema-chain:4000") and
  (.services["systema-window"].environment.MCP_UPSTREAM == "http://systema-mcp:3021") and
  (.services["systema-chain"].environment.APP_PUBLIC_URL ==
    .services["systema-window"].environment.PUBLIC_ORIGIN) and
  all(.services | to_entries[];
    (((.value.environment // {}) | has("MINT_HUMANS_OPEN")) | not) and
    (((.value.environment // {}) | has("FLEET_BIND_KEY")) | not) and
    (((.value.environment // {}) | has("WORLD_ACTION")) | not)) and
  (.services["systema-app"].environment.EVE_AUTH_SHARED_SECRET == "" and
    .services["systema-app"].environment.EVE_ALLOWED_CHARACTER_IDS == "" or
   .services["systema-app"].environment.EVE_AUTH_SHARED_SECRET != "" and
    .services["systema-app"].environment.EVE_ALLOWED_CHARACTER_IDS != "") and
  (has_env(.services["systema-app"]; "LINEAGES_STAGING") | not) and
  (.services["systema-app"].environment.LINEAGES_DOOR == "1") and
  (.services["systema-app"].environment.TEST_HUMAN_MODE == "0") and
  (has_env(.services["systema-app"]; "TEST_HUMAN_KEY") | not) and
  (.services["systema-app"].environment.API_CORS_OPEN == "0") and
  (.services["systema-app"].environment.FORGE_OPEN == "1") and
  (has_env(.services["systema-window"]; "AGENT_DOOR") | not) and
  (.services["systema-window"].environment.HUMAN_SEAL_DOOR == "1") and
  (.services["systema-window"].environment.FORGE_DOOR == "1") and
  (has_env(.services["systema-window"]; "BRAIN_UPSTREAM") | not) and
  (has_env(.services["systema-app"]; "CHAIN_WRITE_TOKEN") | not) and
  (has_env(.services["systema-chain"]; "CHAIN_WRITE_TOKEN") | not) and
  (has_env(.services["systema-chain"]; "CHAIN_WRITE_TOKENS") | not) and
  (.services["systema-chain"].environment.CHAIN_MODE == "archive") and
  (.services["systema-chain"].environment.CHAIN_SEALED == "1") and
  (bind_for(.services["systema-chain"]; "/archive") | length == 1 and .[0].read_only == true) and
  ($chain_archive_root == "/var/lib/systema/chain/archive") and
  ((.services["systema-mcp"].depends_on | keys) == ["systema-app"]) and
  ((.services["systema-app"].depends_on | keys | sort) == ["systema-chain", "systema-migrate"]) and
  (.services["systema-app"].depends_on["systema-migrate"].condition == "service_completed_successfully") and
  (.services["systema-migrate"].command | join(" ") | contains("prisma migrate deploy")) and
  ((.services["systema-app"].command | join(" ") | contains("migrate")) | not) and
  (.services["systema-app"].command[0:2] == ["/bin/sh", "-ceu"]) and
  (.services["systema-app"].command[2] | contains("configuredVoteRevisionEvidence() === null")) and
  (.services["systema-app"].command[2] | contains("SYSTEMA_VOTE_REVISION_EVIDENCE_FILE_SHA256")) and
  (.services["systema-app"].command[2] | contains("exec node node_modules/next/dist/bin/next start")) and
  ([.services | to_entries[] | select(.value.ports != null) | .key] | sort) ==
    (["systema-postgres", "systema-window"] | sort) and
  postgres_loopback_port(.services["systema-postgres"]) and
  (.services["systema-window"].ports | length == 1) and
  (.services["systema-window"].ports[0].host_ip as $host_ip |
    ["127.0.0.1", "::1"] | index($host_ip) != null) and
  (volume_targets(.services["systema-window"]) == ["/log-public", "/messages", "/witness-public"]) and
  (bind_for(.services["systema-window"]; "/log-public") | length == 1 and .[0].read_only == true) and
  (bind_for(.services["systema-window"]; "/witness-public") | length == 1 and .[0].read_only == true) and
  (bind_for(.services["systema-app"]; "/shadow") | length == 1 and .[0].read_only != true) and
  (bind_for(.services["systema-app"]; "/laws") | length == 1 and .[0].read_only == true) and
  ($revision_binds | length == 1 and .[0].read_only == true and
    .[0].bind.create_host_path == false and
    .[0].source == ("/etc/systema/evidence/production/" + $revision_sha +
      "/vote-revision-repair.json")) and
  (.services["systema-window"].environment.LOG_PUBLIC_DIR == "/log-public/prod") and
  (.services["systema-window"].environment.WITNESS_PUBLIC_DIR == "/witness-public/prod") and
  ($public_root == "/var/lib/systema/public") and
  ($witness_root == "/var/lib/systema/witness") and
  ($state_root == "/var/lib/systema/containers") and
  ($record_root == "/var/lib/systema/records/prod") and
  ($lawbook_root | test("^/opt/systema/lawbooks/[0-9a-f]{64}$")) and
  ($lifecycle_root == "/etc/systema/credentials/production/forge-lifecycle") and
  (bind_for(.services["systema-app"]; "/run/secrets/systema-forge-lifecycle") |
    length == 1 and .[0].read_only == true) and
  ([
    .services["systema-postgres"].environment.POSTGRES_PASSWORD,
    .services["systema-postgres"].environment.SYSTEMA_DB_MIGRATOR_PASSWORD,
    .services["systema-postgres"].environment.SYSTEMA_DB_RUNTIME_PASSWORD,
    .services["systema-postgres"].environment.SYSTEMA_DB_BACKUP_PASSWORD,
    .services["systema-postgres"].environment.SYSTEMA_DB_DIAGNOSTICS_PASSWORD,
    .services["systema-app"].environment.JWT_SECRET,
    .services["systema-app"].environment.NUDGE_KEY,
    .services["systema-app"].environment.GALLERY_KEY,
    .services["systema-app"].environment.HOUSE_LINK_OVERRIDE_KEY,
    .services["systema-app"].environment.CHAINKEY_MASTER_KEY,
    .services["systema-app"].environment.WORLD_RP_SIGNING_KEY,
    .services["systema-app"].environment.WORLD_SESSION_SECRET,
    .services["systema-app"].environment.EVE_AUTH_SHARED_SECRET
  ] | length == (unique | length)) and
  (.services["systema-app"].environment.CHAINKEY_MASTER_KEY | test("^[0-9a-fA-F]{64}$")) and
  all([
    .services["systema-postgres"].environment.POSTGRES_PASSWORD,
    .services["systema-postgres"].environment.SYSTEMA_DB_MIGRATOR_PASSWORD,
    .services["systema-postgres"].environment.SYSTEMA_DB_RUNTIME_PASSWORD,
    .services["systema-postgres"].environment.SYSTEMA_DB_BACKUP_PASSWORD,
    .services["systema-postgres"].environment.SYSTEMA_DB_DIAGNOSTICS_PASSWORD,
    .services["systema-app"].environment.JWT_SECRET,
    .services["systema-app"].environment.NUDGE_KEY,
    .services["systema-app"].environment.GALLERY_KEY,
    .services["systema-app"].environment.HOUSE_LINK_OVERRIDE_KEY,
    .services["systema-app"].environment.WORLD_RP_SIGNING_KEY,
    .services["systema-app"].environment.WORLD_SESSION_SECRET
  ][]; type == "string" and length >= 32) and
  (.services["systema-app"].environment.EVE_AUTH_SHARED_SECRET == "" or
    (.services["systema-app"].environment.EVE_AUTH_SHARED_SECRET | length >= 32)) and
  (.services["systema-app"].environment.FORGE_RPC_URL | test("^https://[^@[:space:]]+$")) and
  (.services["systema-window"].environment.PUBLIC_ORIGIN |
    test("^https://[^/@[:space:]]+(?::[0-9]{1,5})?$"))
' "$rendered" >/dev/null || {
  refuse "production Compose contract is unsafe or incomplete" || exit 1
}

"${docker_command[@]}" compose --env-file "$env_snapshot" --profile production \
  -f "$compose_file" "$@"

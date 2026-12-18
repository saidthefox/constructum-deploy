#!/usr/bin/env bash
set -euo pipefail
umask 077

structural=0
if [[ ${1:-} == --structural ]]; then
  structural=1
  shift
fi

if (($# != 1)); then
  echo >&2 "usage: $0 [--structural] /secure/path/systema.env"
  exit 64
fi

env_file=$1
if [[ ! -f "$env_file" || ! -r "$env_file" || -L "$env_file" ]]; then
  echo >&2 "environment input must be a readable regular file, not a symlink: $env_file"
  exit 66
fi

malformed=$(awk '
  /^[[:space:]]*($|#)/ { next }
  !/^[A-Za-z_][A-Za-z0-9_]*=/ { print NR ":" $0 }
' "$env_file")
if [[ -n "$malformed" ]]; then
  echo >&2 "environment file contains malformed assignments:"
  printf '%s\n' "$malformed" >&2
  exit 65
fi

duplicates=$(awk -F= '
  /^[[:space:]]*($|#)/ { next }
  { count[$1]++ }
  END { for (key in count) if (count[key] > 1) print key }
' "$env_file" | LC_ALL=C sort)
if [[ -n "$duplicates" ]]; then
  echo >&2 "environment file defines variables more than once:"
  printf '%s\n' "$duplicates" >&2
  exit 65
fi

if ((structural == 0)); then
  mode=$(stat -c '%a' -- "$env_file")
  if (((8#$mode & 077) != 0)); then
    echo >&2 "environment file must not be group/world accessible (expected mode 0600 or stricter)"
    exit 77
  fi
  if grep -Eq '^[A-Za-z_][A-Za-z0-9_]*=.*(REPLACE_|example\.invalid|sha256:0{64}$|0x0{40}$)' "$env_file"; then
    echo >&2 "environment file still contains example or placeholder values"
    exit 78
  fi
fi

package_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
compose_file="$package_dir/compose.yml"
license_file="$package_dir/LICENSE"
source_policy="$package_dir/standalone-source-policy.json"
[[ -f "$source_policy" && ! -L "$source_policy" ]] || {
  echo >&2 "standalone package is missing its source-backup roster policy"
  exit 66
}
jq -e '
  type == "object" and keys == ["entries", "rootSourceMode", "schema"] and
  .schema == "systema.standalone-source-policy.v1" and
  .rootSourceMode == "0555" and
  (.entries | type == "array" and length > 0)
' "$source_policy" >/dev/null || {
  echo >&2 "standalone source-backup roster policy is malformed"
  exit 65
}
for backup_boundary_tool in \
  "$package_dir/audit-legacy-backups.sh" \
  "$package_dir/backup-standalone-source.sh" \
  "$package_dir/test-backup-boundary.sh" \
  "$package_dir/verify-standalone-source-backup.sh"; do
  [[ -f "$backup_boundary_tool" && ! -L "$backup_boundary_tool" && -x "$backup_boundary_tool" ]] || {
    echo >&2 "standalone package is missing an executable backup-boundary tool"
    exit 66
  }
done
rendered=$(mktemp)
chmod 0600 "$rendered"
trap 'rm -f -- "$rendered"' EXIT

license_sha256=9252247221026434396bea78806a1fcd06ce66df2845028c393fec0caa1395da
if [[ ! -f "$license_file" || -L "$license_file" ||
      $(sha256sum -- "$license_file" | awk '{print $1}') != "$license_sha256" ]]; then
  echo >&2 "standalone package is missing its exact MIT license"
  exit 66
fi

# Reject a repeated MCP dependency mapping in source as well as validating the
# rendered dependency below. This catches YAML decoders that retain only the
# final duplicate key. It uses only Python's standard library.
python3 - "$compose_file" <<'PY'
import re
import sys

with open(sys.argv[1], "r", encoding="utf-8") as handle:
    source = handle.read()

for service in ("systema-mcp", "systema-mcp-test"):
    match = re.search(
        rf"(?ms)^  {re.escape(service)}:\s*$\n(.*?)(?=^  [A-Za-z0-9_.-]+:\s*$|^networks:\s*$)",
        source,
    )
    if match is None:
        raise SystemExit(f"missing service mapping in source: {service}")
    count = len(re.findall(r"(?m)^    depends_on:\s*$", match.group(1)))
    if count != 1:
        raise SystemExit(f"{service} must contain exactly one depends_on mapping; found {count}")
PY

postgres_dockerfile="$package_dir/postgres-image/Dockerfile"
postgres_init="$package_dir/postgres-init/10-runtime-role.sh"
postgres_ignore="$package_dir/.dockerignore"
[[ -r "$postgres_dockerfile" && -r "$postgres_init" && -r "$postgres_ignore" ]] || {
  echo >&2 "packaged PostgreSQL image inputs are missing"
  exit 66
}
grep -Fq 'FROM ${POSTGRES_BASE_IMAGE}' "$postgres_dockerfile"
grep -Fq 'postgres-init/10-runtime-role.sh' "$postgres_dockerfile"
grep -Fq '/usr/share/licenses/systema-ops/LICENSE' "$postgres_dockerfile"
grep -Eq '^USER[[:space:]]+70:70$' "$postgres_dockerfile"
grep -Fq 'git -C "$ops_root" -c tar.umask=0022 archive' \
  "$package_dir/build-postgres-image.sh"
grep -Fq 'git get-tar-commit-id' "$package_dir/build-postgres-image.sh"
grep -Fq -- '--mtime="@$source_date_epoch"' "$package_dir/build-postgres-image.sh"
grep -Fq -- "--mode='u+rwX,go+rX,go-w'" "$package_dir/build-postgres-image.sh"
grep -Fq -- '--provenance=false' "$package_dir/build-postgres-image.sh"
grep -Fq -- '--no-cache' "$package_dir/build-postgres-image.sh"
grep -Fq -- '--platform linux/amd64' "$package_dir/build-postgres-image.sh"
grep -Fq -- '--output "type=oci,dest=$built_archive,rewrite-timestamp=true"' \
  "$package_dir/build-postgres-image.sh"
grep -Fq 'install -m 0600 -- "$built_archive" "$output"' \
  "$package_dir/build-postgres-image.sh"
if grep -Eq '^[[:space:]]*docker[[:space:]]+(load|run|image[[:space:]]+inspect)|--load|--push|--tag' \
  "$package_dir/build-postgres-image.sh"; then
  echo >&2 "PostgreSQL archive builder must not load, tag, push, or run its result"
  exit 65
fi
grep -Fq -- '--label "org.systema.first-party-license.expression=MIT"' \
  "$package_dir/build-postgres-image.sh"
grep -Fq -- '--label "org.systema.first-party-license.scope=/usr/share/licenses/systema-ops/LICENSE"' \
  "$package_dir/build-postgres-image.sh"
if grep -Fq -- '--label "org.opencontainers.image.licenses=' "$package_dir/build-postgres-image.sh"; then
  echo >&2 "PostgreSQL aggregate image must not claim one whole-image MIT license"
  exit 65
fi
grep -Fq 'CREATE ROLE systema_backup LOGIN' "$postgres_init"
grep -Fq 'ALTER ROLE systema_backup SET default_transaction_read_only = on' "$postgres_init"
grep -Fq 'GRANT SELECT ON ALL TABLES IN SCHEMA public TO systema_backup' "$postgres_init"
grep -Fq 'CREATE ROLE systema_diagnostics LOGIN' "$postgres_init"
grep -Fq 'ALTER ROLE systema_diagnostics SET default_transaction_read_only = on' "$postgres_init"
grep -Fq 'GRANT CONNECT ON DATABASE :"database_name" TO systema_diagnostics' "$postgres_init"
if grep -Fq 'GRANT SELECT ON ALL TABLES IN SCHEMA public TO systema_diagnostics' "$postgres_init"; then
  echo >&2 "diagnostics role must not receive table-wide access"
  exit 65
fi
grep -Fq 'ALTER DEFAULT PRIVILEGES FOR ROLE systema_migrator IN SCHEMA public' "$postgres_init"
[[ $(grep -Fc 'NOBYPASSRLS' "$postgres_init") -eq 4 ]]
expected_ignore=$'**\n!postgres-image/\n!postgres-image/Dockerfile\n!postgres-init/\n!postgres-init/10-runtime-role.sh\n!LICENSE'
if [[ $(<"$postgres_ignore") != "$expected_ignore" ]]; then
  echo >&2 "PostgreSQL build context allowlist differs from the release contract"
  exit 65
fi

# A release definition must not inherit authority, paths, or image choices from
# the invoking shell when its explicit environment file is empty.
if env -i PATH="$PATH" docker compose --env-file /dev/null \
  --profile production --profile staging -f "$compose_file" config --quiet >/dev/null 2>&1; then
  echo >&2 "standalone Compose unexpectedly accepted an empty environment"
  exit 1
fi

docker compose --env-file "$env_file" --profile production --profile staging \
  -f "$compose_file" config --format json >"$rendered"

jq -e --argjson structural "$structural" '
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
  def separate_roots($left; $right):
    $left != $right and
    (($left | startswith($right + "/")) | not) and
    (($right | startswith($left + "/")) | not);

  [
    "systema-postgres", "systema-migrate", "systema-chain", "systema-app",
    "systema-mcp", "systema-window", "systema-postgres-test",
    "systema-migrate-test", "systema-chain-test", "systema-app-test",
    "systema-mcp-test", "systema-window-test"
  ] as $services |
  ["systema-postgres", "systema-postgres-test"] as $postgres |
  ["systema-migrate", "systema-migrate-test"] as $migrators |
  ["systema-app", "systema-app-test"] as $apps |
  [
    "systema-postgres", "systema-migrate", "systema-chain", "systema-app",
    "systema-mcp", "systema-window"
  ] as $production |
  [
    "systema-postgres-test", "systema-migrate-test", "systema-chain-test",
    "systema-app-test", "systema-mcp-test", "systema-window-test"
  ] as $staging |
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
  (bind_for($root.services["systema-app"]; "/shadow")[0].source) as $prod_record_root |
  (bind_for($root.services["systema-app-test"]; "/shadow")[0].source) as $staging_record_root |
  (bind_for($root.services["systema-app"]; "/laws")[0].source) as $lawbook_root |
  (bind_for($root.services["systema-app-test"]; "/laws")[0].source) as $staging_lawbook_root |
  (bind_for($root.services["systema-chain"]; "/archive")[0].source) as $chain_archive_root |
  (bind_for($root.services["systema-app"]; "/run/secrets/systema-forge-lifecycle")[0].source) as $prod_lifecycle_root |
  (bind_for($root.services["systema-app-test"]; "/run/secrets/systema-forge-lifecycle")[0].source) as $staging_lifecycle_root |
  ($root.services["systema-app"].environment.SYSTEMA_VOTE_REVISION_EVIDENCE_DIGEST) as $prod_revision_digest |
  ($root.services["systema-app-test"].environment.SYSTEMA_VOTE_REVISION_EVIDENCE_DIGEST) as $staging_revision_digest |
  ($root.services["systema-app"].environment.SYSTEMA_VOTE_REVISION_EVIDENCE_FILE_SHA256) as $prod_revision_file_sha |
  ($root.services["systema-app-test"].environment.SYSTEMA_VOTE_REVISION_EVIDENCE_FILE_SHA256) as $staging_revision_file_sha |
  (bind_for($root.services["systema-app"]; "/run/secrets/systema-vote-revision-evidence.json")) as $prod_revision_binds |
  (bind_for($root.services["systema-app-test"]; "/run/secrets/systema-vote-revision-evidence.json")) as $staging_revision_binds |

  ((.services | keys | sort) == ($services | sort)) and
  all($services[]; $root.services[.] | digest_image) and
  all($services[]; ($root.services[.] | has("build") | not)) and
  all($services[]; $root.services[.] | locked_down) and
  all($services[]; $root.services[.].logging.driver == "local") and
  all($services[]; $root.services[.].logging.options["max-size"] == "10m") and
  all($services[]; $root.services[.].logging.options["max-file"] == "5") and
  all($postgres[]; $root.services[.].user == "70:70") and
  all($services[]; . as $name |
    ($postgres | index($name)) != null or $root.services[$name].user == "1000:1000") and
  all($production[]; $root.services[.].environment.SYSTEMA_ENVIRONMENT == "production") and
  all($staging[]; $root.services[.].environment.SYSTEMA_ENVIRONMENT == "staging") and
  (.services["systema-window"].environment.PUBLIC_INDEXABLE == "0") and
  (.services["systema-window-test"].environment.PUBLIC_INDEXABLE == "0") and
  all($production[]; $root.services[.].profiles == ["production"]) and
  all($staging[]; $root.services[.].profiles == ["staging"]) and

  (network_keys(.services["systema-postgres"]) == ["systema-prod-data"]) and
  (network_keys(.services["systema-migrate"]) == ["systema-prod-data"]) and
  (network_keys(.services["systema-chain"]) == ["systema-prod-backend"]) and
  (network_keys(.services["systema-mcp"]) == ["systema-prod-backend"]) and
  (network_keys(.services["systema-app"]) == ["systema-prod-backend", "systema-prod-data", "systema-prod-edge"]) and
  (network_keys(.services["systema-window"]) == ["systema-prod-backend", "systema-prod-edge"]) and
  (network_keys(.services["systema-postgres-test"]) == ["systema-staging-data"]) and
  (network_keys(.services["systema-migrate-test"]) == ["systema-staging-data"]) and
  (network_keys(.services["systema-chain-test"]) == ["systema-staging-backend"]) and
  (network_keys(.services["systema-mcp-test"]) == ["systema-staging-backend"]) and
  (network_keys(.services["systema-app-test"]) == ["systema-staging-backend", "systema-staging-data", "systema-staging-edge"]) and
  (network_keys(.services["systema-window-test"]) == ["systema-staging-backend", "systema-staging-edge"]) and
  .networks["systema-prod-data"].internal == true and
  .networks["systema-prod-backend"].internal == true and
  .networks["systema-staging-data"].internal == true and
  .networks["systema-staging-backend"].internal == true and
  ([.services | to_entries[] |
    select((.value.networks | keys | any(startswith("systema-prod-"))) and
           (.value.networks | keys | any(startswith("systema-staging-"))))] | length == 0) and

  (.services["systema-postgres"].environment.POSTGRES_USER == "systema_admin") and
  (.services["systema-postgres-test"].environment.POSTGRES_USER == "systema_admin") and
  (.services["systema-postgres"].environment.SYSTEMA_DB_BACKUP_PASSWORD | length > 0) and
  (.services["systema-postgres-test"].environment.SYSTEMA_DB_BACKUP_PASSWORD | length > 0) and
  (.services["systema-postgres"].environment.SYSTEMA_DB_DIAGNOSTICS_PASSWORD | length > 0) and
  (.services["systema-postgres-test"].environment.SYSTEMA_DB_DIAGNOSTICS_PASSWORD | length > 0) and
  all($postgres[];
    ($root.services[.].entrypoint | join(" ") | contains("/docker-entrypoint-initdb.d/10-runtime-role.sh")) and
    (bind_for($root.services[.]; "/docker-entrypoint-initdb.d") | length == 0) and
    (bind_for($root.services[.]; "/var/lib/postgresql/data") | length == 1)) and
  (.services["systema-app"].environment.DATABASE_URL | test("^postgres(ql)?://systema:")) and
  (.services["systema-migrate"].environment.DATABASE_URL | test("^postgres(ql)?://systema_migrator:")) and
  (.services["systema-app-test"].environment.DATABASE_URL | test("^postgres(ql)?://systema:")) and
  (.services["systema-migrate-test"].environment.DATABASE_URL | test("^postgres(ql)?://systema_migrator:")) and
  (.services["systema-app"].environment.DATABASE_URL != .services["systema-migrate"].environment.DATABASE_URL) and
  (.services["systema-app-test"].environment.DATABASE_URL != .services["systema-migrate-test"].environment.DATABASE_URL) and
  ($structural == 1 or ((.services["systema-app"].environment.DATABASE_URL ==
    ("postgresql://systema:" + (.services["systema-postgres"].environment.SYSTEMA_DB_RUNTIME_PASSWORD | @uri) +
      "@systema-postgres:5432/systema?schema=public")) and
  (.services["systema-migrate"].environment.DATABASE_URL ==
    ("postgresql://systema_migrator:" + (.services["systema-postgres"].environment.SYSTEMA_DB_MIGRATOR_PASSWORD | @uri) +
      "@systema-postgres:5432/systema?schema=public")) and
  (.services["systema-app-test"].environment.DATABASE_URL ==
    ("postgresql://systema:" + (.services["systema-postgres-test"].environment.SYSTEMA_DB_RUNTIME_PASSWORD | @uri) +
      "@systema-postgres-test:5432/systema?schema=public")) and
  (.services["systema-migrate-test"].environment.DATABASE_URL ==
    ("postgresql://systema_migrator:" + (.services["systema-postgres-test"].environment.SYSTEMA_DB_MIGRATOR_PASSWORD | @uri) +
      "@systema-postgres-test:5432/systema?schema=public")))) and
  (.services["systema-app"].image == .services["systema-migrate"].image) and
  (.services["systema-app-test"].image == .services["systema-migrate-test"].image) and
  all($services[]; has_env($root.services[.]; "ADMIN_SEED_PASSWORD") | not) and
  all($services[]; . as $service |
    (($apps | index($service)) != null) or
    all($app_authorities[]; has_env($root.services[$service]; .) | not)) and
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
  (.services["systema-app-test"].environment.BEDROCK_MANIFEST_PATH == "records/systema-staging-bedrock-provenance-v1.json") and
  (.services["systema-app"].environment.SYSTEMA_VOTE_REVISION_EVIDENCE_FILE ==
    "/run/secrets/systema-vote-revision-evidence.json") and
  (.services["systema-app-test"].environment.SYSTEMA_VOTE_REVISION_EVIDENCE_FILE ==
    "/run/secrets/systema-vote-revision-evidence.json") and
  ($prod_revision_digest != $staging_revision_digest) and
  ($prod_revision_file_sha != $staging_revision_file_sha) and
  (if $structural == 1 then
     ($prod_revision_digest == "REPLACE_WITH_64_HEX_PRODUCTION_VOTE_REVISION_EVIDENCE_DIGEST" or
       ($prod_revision_digest | test("^[0-9a-f]{64}$"))) and
     ($staging_revision_digest == "REPLACE_WITH_64_HEX_STAGING_VOTE_REVISION_EVIDENCE_DIGEST" or
       ($staging_revision_digest | test("^[0-9a-f]{64}$"))) and
     ($prod_revision_file_sha == "REPLACE_WITH_64_HEX_PRODUCTION_VOTE_REVISION_EVIDENCE_FILE_SHA256" or
       ($prod_revision_file_sha | test("^[0-9a-f]{64}$"))) and
     ($staging_revision_file_sha == "REPLACE_WITH_64_HEX_STAGING_VOTE_REVISION_EVIDENCE_FILE_SHA256" or
       ($staging_revision_file_sha | test("^[0-9a-f]{64}$")))
   else
     all([$prod_revision_digest, $staging_revision_digest,
       $prod_revision_file_sha, $staging_revision_file_sha][];
       type == "string" and test("^[0-9a-f]{64}$"))
   end) and
  (.services["systema-app"].environment.CHAINKEY_ALLOW_PLAINTEXT == "0") and
  (.services["systema-app-test"].environment.CHAINKEY_ALLOW_PLAINTEXT == "0") and
  (.services["systema-app"].environment.WALLET_AUTH_ANY == "0") and
  (.services["systema-app-test"].environment.WALLET_AUTH_ANY == "0") and
  (.services["systema-app"].environment.WORLD_APP_ID != .services["systema-app-test"].environment.WORLD_APP_ID) and
  (.services["systema-app"].environment.WORLD_RP_ID != .services["systema-app-test"].environment.WORLD_RP_ID) and
  (.services["systema-app"].environment.WORLD_WALLET_AUTH_ORIGIN ==
    .services["systema-window"].environment.PUBLIC_ORIGIN) and
  (.services["systema-app-test"].environment.WORLD_WALLET_AUTH_ORIGIN ==
    .services["systema-window-test"].environment.PUBLIC_ORIGIN) and
  (.services["systema-app"].environment.PROVIDER_TURN_MCP_URL ==
    (.services["systema-window"].environment.PUBLIC_ORIGIN + "/mcp")) and
  (.services["systema-app-test"].environment.PROVIDER_TURN_MCP_URL ==
    (.services["systema-window-test"].environment.PUBLIC_ORIGIN + "/mcp")) and
  (.services["systema-app"].environment.CHAIN_URL == "http://systema-chain:4000") and
  (.services["systema-app-test"].environment.CHAIN_URL == "http://systema-chain-test:4000") and
  (.services["systema-mcp"].environment.SYSTEMA_APP == "http://systema-app:3000") and
  (.services["systema-mcp-test"].environment.SYSTEMA_APP == "http://systema-app-test:3000") and
  (.services["systema-mcp"].environment.MCP_ALLOWED_ORIGINS ==
    .services["systema-window"].environment.PUBLIC_ORIGIN) and
  (.services["systema-mcp-test"].environment.MCP_ALLOWED_ORIGINS ==
    .services["systema-window-test"].environment.PUBLIC_ORIGIN) and
  (.services["systema-mcp"].environment.MCP_ALLOWED_ORIGINS !=
    .services["systema-mcp-test"].environment.MCP_ALLOWED_ORIGINS) and
  (.services["systema-window"].environment.SYSTEMA_APP == "http://systema-app:3000") and
  (.services["systema-window-test"].environment.SYSTEMA_APP == "http://systema-app-test:3000") and
  (.services["systema-window"].environment.SYSTEMA_CHAIN == "http://systema-chain:4000") and
  (.services["systema-window-test"].environment.SYSTEMA_CHAIN == "http://systema-chain-test:4000") and
  (.services["systema-window"].environment.MCP_UPSTREAM == "http://systema-mcp:3021") and
  (.services["systema-window-test"].environment.MCP_UPSTREAM == "http://systema-mcp-test:3021") and
  (.services["systema-chain"].environment.APP_PUBLIC_URL ==
    .services["systema-window"].environment.PUBLIC_ORIGIN) and
  (.services["systema-app"].environment.FORGE_RPC_URL != .services["systema-app-test"].environment.FORGE_RPC_URL) and
  (.services["systema-window"].environment.PUBLIC_ORIGIN != .services["systema-window-test"].environment.PUBLIC_ORIGIN) and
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
  (has_env(.services["systema-app-test"]; "LINEAGES_STAGING") | not) and
  ((.services["systema-app-test"].environment.LINEAGES_DOOR == "0") or (.services["systema-app-test"].environment.LINEAGES_DOOR == "1")) and
  (.services["systema-app-test"].environment.TEST_HUMAN_MODE == "0") and
  (has_env(.services["systema-app-test"]; "TEST_HUMAN_KEY") | not) and
  (.services["systema-app"].environment.API_CORS_OPEN == "0") and
  (.services["systema-app-test"].environment.API_CORS_OPEN == "0") and
  (.services["systema-app"].environment.FORGE_OPEN == "1") and
  (.services["systema-app-test"].environment.FORGE_OPEN == "1") and
  (has_env(.services["systema-window"]; "AGENT_DOOR") | not) and
  (.services["systema-window-test"].environment.AGENT_DOOR == "0") and
  (.services["systema-window"].environment.HUMAN_SEAL_DOOR == "1") and
  (.services["systema-window-test"].environment.HUMAN_SEAL_DOOR == "1") and
  (.services["systema-window"].environment.FORGE_DOOR == "1") and
  (.services["systema-window-test"].environment.FORGE_DOOR == "1") and
  (has_env(.services["systema-window"]; "BRAIN_UPSTREAM") | not) and
  (has_env(.services["systema-window-test"]; "BRAIN_UPSTREAM") | not) and

  (has_env(.services["systema-app"]; "CHAIN_WRITE_TOKEN") | not) and
  (has_env(.services["systema-chain"]; "CHAIN_WRITE_TOKEN") | not) and
  (has_env(.services["systema-chain"]; "CHAIN_WRITE_TOKENS") | not) and
  (.services["systema-chain"].environment.CHAIN_MODE == "archive") and
  (.services["systema-chain"].environment.CHAIN_SEALED == "1") and
  (bind_for(.services["systema-chain"]; "/archive") | length == 1 and .[0].read_only == true) and
  ($chain_archive_root == "/var/lib/systema/chain/archive") and
  (.services["systema-chain-test"].environment.CHAIN_WRITE_TOKENS | test("^app:.+")) and
  (has_env(.services["systema-app-test"]; "CHAIN_WRITE_TOKEN") | not) and

  ((.services["systema-mcp"].depends_on | keys) == ["systema-app"]) and
  ((.services["systema-mcp-test"].depends_on | keys) == ["systema-app-test"]) and
  ((.services["systema-app"].depends_on | keys | sort) == ["systema-chain", "systema-migrate"]) and
  ((.services["systema-app-test"].depends_on | keys | sort) == ["systema-chain-test", "systema-migrate-test"]) and
  (.services["systema-app"].depends_on["systema-migrate"].condition == "service_completed_successfully") and
  (.services["systema-app-test"].depends_on["systema-migrate-test"].condition == "service_completed_successfully") and
  (.services["systema-migrate"].command | join(" ") | contains("prisma migrate deploy")) and
  (.services["systema-migrate-test"].command | join(" ") | contains("prisma migrate deploy")) and
  ((.services["systema-app"].command | join(" ") | contains("migrate")) | not) and
  ((.services["systema-app-test"].command | join(" ") | contains("migrate")) | not) and
  all($apps[]; . as $app |
    ($root.services[$app].command[0:2] == ["/bin/sh", "-ceu"]) and
    ($root.services[$app].command[2] | contains(
      "configuredVoteRevisionEvidence() === null")) and
    ($root.services[$app].command[2] | contains(
      "SYSTEMA_VOTE_REVISION_EVIDENCE_FILE_SHA256")) and
    ($root.services[$app].command[2] | contains(
      "exec node node_modules/next/dist/bin/next start"))) and

  ([.services | to_entries[] | select(.value.ports != null) | .key] | sort) ==
    (["systema-postgres", "systema-postgres-test", "systema-window", "systema-window-test"] | sort) and
  postgres_loopback_port(.services["systema-postgres"]) and
  postgres_loopback_port(.services["systema-postgres-test"]) and
  (.services["systema-postgres"].ports[0].published !=
   .services["systema-postgres-test"].ports[0].published) and
  all([.services["systema-window"], .services["systema-window-test"]][];
    (.ports | length == 1) and
    (.ports[0].host_ip != null) and
    (.ports[0].host_ip as $host_ip |
      ["127.0.0.1", "::1"] | index($host_ip) != null)) and
  ([.services | to_entries[] | .value.ports[]? |
      ((.host_ip // "") + ":" + .published)] as $bindings |
    ($bindings | length) == ($bindings | unique | length)) and
  (volume_targets(.services["systema-window"]) == ["/log-public", "/messages", "/witness-public"]) and
  (volume_targets(.services["systema-window-test"]) == ["/log-public", "/messages", "/witness-public"]) and
  (bind_for(.services["systema-window"]; "/log-public") | length == 1 and .[0].read_only == true) and
  (bind_for(.services["systema-window-test"]; "/log-public") | length == 1 and .[0].read_only == true) and
  (bind_for(.services["systema-window"]; "/witness-public") | length == 1 and .[0].read_only == true) and
  (bind_for(.services["systema-window-test"]; "/witness-public") | length == 1 and .[0].read_only == true) and
  (bind_for(.services["systema-app"]; "/shadow") | length == 1 and .[0].read_only != true) and
  (bind_for(.services["systema-app-test"]; "/shadow") | length == 1 and .[0].read_only != true) and
  (bind_for(.services["systema-app"]; "/laws") | length == 1 and .[0].read_only == true) and
  (bind_for(.services["systema-app-test"]; "/laws") | length == 1 and .[0].read_only == true) and
  ($prod_revision_binds | length == 1 and .[0].read_only == true and
    .[0].bind.create_host_path == false and
    .[0].source == ("/etc/systema/evidence/production/" + $prod_revision_file_sha +
      "/vote-revision-repair.json")) and
  ($staging_revision_binds | length == 1 and .[0].read_only == true and
    .[0].bind.create_host_path == false and
    .[0].source == ("/etc/systema/evidence/staging/" + $staging_revision_file_sha +
      "/vote-revision-repair.json")) and
  ($prod_revision_binds[0].source != $staging_revision_binds[0].source) and
  ((bind_for(.services["systema-window"]; "/log-public")[0].source) ==
   (bind_for(.services["systema-window-test"]; "/log-public")[0].source)) and
  ((bind_for(.services["systema-window"]; "/witness-public")[0].source) ==
   (bind_for(.services["systema-window-test"]; "/witness-public")[0].source)) and
  (.services["systema-window"].environment.LOG_PUBLIC_DIR == "/log-public/prod") and
  (.services["systema-window-test"].environment.LOG_PUBLIC_DIR == "/log-public/staging") and
  (.services["systema-window"].environment.WITNESS_PUBLIC_DIR == "/witness-public/prod") and
  (.services["systema-window-test"].environment.WITNESS_PUBLIC_DIR == "/witness-public/staging") and
  ($public_root == "/var/lib/systema/public") and
  ($witness_root == "/var/lib/systema/witness") and
  ($state_root == "/var/lib/systema/containers") and
  ($prod_record_root == "/var/lib/systema/records/prod") and
  ($staging_record_root == "/var/lib/systema/records/staging") and
  ($lawbook_root == $staging_lawbook_root) and
  ($lawbook_root | test("^/opt/systema/lawbooks/(REPLACE_WITH_64_HEX_LAWBOOK_DIGEST|[0-9a-f]{64})$")) and
  ($structural == 1 or ($lawbook_root | test("^/opt/systema/lawbooks/[0-9a-f]{64}$"))) and
  ($prod_lifecycle_root == "/etc/systema/credentials/production/forge-lifecycle") and
  ($staging_lifecycle_root == "/etc/systema/credentials/staging/forge-lifecycle") and
  separate_roots($prod_record_root; $staging_record_root) and
  separate_roots($public_root; $witness_root) and
  separate_roots($public_root; $state_root) and
  separate_roots($witness_root; $state_root) and
  separate_roots($public_root; $prod_record_root) and
  separate_roots($public_root; $staging_record_root) and
  separate_roots($witness_root; $prod_record_root) and
  separate_roots($witness_root; $staging_record_root) and
  (bind_for(.services["systema-app"]; "/run/secrets/systema-forge-lifecycle") |
    length == 1 and .[0].read_only == true) and
  (bind_for(.services["systema-app-test"]; "/run/secrets/systema-forge-lifecycle") |
    length == 1 and .[0].read_only == true) and
  ($prod_lifecycle_root != $staging_lifecycle_root) and

  ([
    .services["systema-postgres"].environment.POSTGRES_PASSWORD,
    .services["systema-postgres"].environment.SYSTEMA_DB_MIGRATOR_PASSWORD,
    .services["systema-postgres"].environment.SYSTEMA_DB_RUNTIME_PASSWORD,
    .services["systema-postgres"].environment.SYSTEMA_DB_BACKUP_PASSWORD,
    .services["systema-postgres"].environment.SYSTEMA_DB_DIAGNOSTICS_PASSWORD,
    .services["systema-postgres-test"].environment.POSTGRES_PASSWORD,
    .services["systema-postgres-test"].environment.SYSTEMA_DB_MIGRATOR_PASSWORD,
    .services["systema-postgres-test"].environment.SYSTEMA_DB_RUNTIME_PASSWORD,
    .services["systema-postgres-test"].environment.SYSTEMA_DB_BACKUP_PASSWORD,
    .services["systema-postgres-test"].environment.SYSTEMA_DB_DIAGNOSTICS_PASSWORD,
    .services["systema-app"].environment.JWT_SECRET,
    .services["systema-app"].environment.NUDGE_KEY,
    .services["systema-app"].environment.GALLERY_KEY,
    .services["systema-app"].environment.HOUSE_LINK_OVERRIDE_KEY,
    .services["systema-app"].environment.CHAINKEY_MASTER_KEY,
    .services["systema-app"].environment.WORLD_RP_SIGNING_KEY,
    .services["systema-app"].environment.WORLD_SESSION_SECRET,
    .services["systema-app-test"].environment.JWT_SECRET,
    .services["systema-app-test"].environment.NUDGE_KEY,
    .services["systema-app-test"].environment.GALLERY_KEY,
    .services["systema-app-test"].environment.HOUSE_LINK_OVERRIDE_KEY,
    .services["systema-app-test"].environment.CHAINKEY_MASTER_KEY,
    .services["systema-app-test"].environment.WORLD_RP_SIGNING_KEY,
    .services["systema-app-test"].environment.WORLD_SESSION_SECRET,
    (.services["systema-chain-test"].environment.CHAIN_WRITE_TOKENS | sub("^app:"; "")),
    .services["systema-app"].environment.EVE_AUTH_SHARED_SECRET
  ] | length == (unique | length)) and
  ($structural == 1 or (
    (.services["systema-app"].environment.CHAINKEY_MASTER_KEY | test("^[0-9a-fA-F]{64}$")) and
    (.services["systema-app-test"].environment.CHAINKEY_MASTER_KEY | test("^[0-9a-fA-F]{64}$")) and
    all([
      .services["systema-postgres"].environment.POSTGRES_PASSWORD,
      .services["systema-postgres"].environment.SYSTEMA_DB_MIGRATOR_PASSWORD,
      .services["systema-postgres"].environment.SYSTEMA_DB_RUNTIME_PASSWORD,
      .services["systema-postgres"].environment.SYSTEMA_DB_BACKUP_PASSWORD,
      .services["systema-postgres"].environment.SYSTEMA_DB_DIAGNOSTICS_PASSWORD,
      .services["systema-postgres-test"].environment.POSTGRES_PASSWORD,
      .services["systema-postgres-test"].environment.SYSTEMA_DB_MIGRATOR_PASSWORD,
      .services["systema-postgres-test"].environment.SYSTEMA_DB_RUNTIME_PASSWORD,
      .services["systema-postgres-test"].environment.SYSTEMA_DB_BACKUP_PASSWORD,
      .services["systema-postgres-test"].environment.SYSTEMA_DB_DIAGNOSTICS_PASSWORD,
      .services["systema-app"].environment.JWT_SECRET,
      .services["systema-app"].environment.NUDGE_KEY,
      .services["systema-app"].environment.GALLERY_KEY,
      .services["systema-app"].environment.HOUSE_LINK_OVERRIDE_KEY,
      .services["systema-app"].environment.WORLD_RP_SIGNING_KEY,
      .services["systema-app"].environment.WORLD_SESSION_SECRET,
      .services["systema-app-test"].environment.JWT_SECRET,
      .services["systema-app-test"].environment.NUDGE_KEY,
      .services["systema-app-test"].environment.GALLERY_KEY,
      .services["systema-app-test"].environment.HOUSE_LINK_OVERRIDE_KEY,
      .services["systema-app-test"].environment.WORLD_RP_SIGNING_KEY,
      .services["systema-app-test"].environment.WORLD_SESSION_SECRET,
      (.services["systema-chain-test"].environment.CHAIN_WRITE_TOKENS | sub("^app:"; ""))
    ][]; type == "string" and length >= 32)
    and
    (.services["systema-app"].environment.EVE_AUTH_SHARED_SECRET == "" or
      (.services["systema-app"].environment.EVE_AUTH_SHARED_SECRET | length >= 32)) and
    (.services["systema-chain-test"].environment.CHAIN_WRITE_TOKENS |
      sub("^app:"; "") | test("^[^,:[:space:]]{32,}$")) and
    (.services["systema-app"].environment.FORGE_RPC_URL | test("^https://[^@[:space:]]+$")) and
    (.services["systema-app"].environment.FORGE_RECEIPT_CROSSCHECK_RPC_URL | test("^https://[^@[:space:]]+$")) and
    ((.services["systema-app"].environment.FORGE_RECEIPT_CROSSCHECK_RPC_URL | capture("^https://(?<host>[^/:?#]+)").host | ascii_downcase) !=
      (.services["systema-app"].environment.FORGE_RPC_URL | capture("^https://(?<host>[^/:?#]+)").host | ascii_downcase)) and
    (.services["systema-app-test"].environment.FORGE_RPC_URL | test("^https://[^@[:space:]]+$")) and
    (.services["systema-window"].environment.PUBLIC_ORIGIN | test("^https://[^/@[:space:]]+(?::[0-9]{1,5})?$")) and
    (.services["systema-window-test"].environment.PUBLIC_ORIGIN | test("^https://[^/@[:space:]]+(?::[0-9]{1,5})?$")) and
    (.services["systema-app-test"].environment.FORGE_STAGING_RECIPIENT |
      test("^0x[0-9a-fA-F]{40}$") and . != "0x0000000000000000000000000000000000000000")
  ))
' "$rendered" >/dev/null

echo "Standalone Systema Compose contract: OK"

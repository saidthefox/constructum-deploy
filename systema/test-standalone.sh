#!/usr/bin/env bash
set -euo pipefail

package_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
validator="$package_dir/validate-standalone.sh"
revision_validator="$package_dir/validate-vote-revision-evidence.sh"
backup_boundary_test="$package_dir/test-backup-boundary.sh"
example="$package_dir/.env.example"
postgres_builder="$package_dir/build-postgres-image.sh"
package_ignore="$package_dir/.gitignore"
license_file="$package_dir/LICENSE"
source_policy="$package_dir/standalone-source-policy.json"
test_root=$(mktemp -d)
trap 'rm -rf -- "$test_root"' EXIT

license_sha256=9252247221026434396bea78806a1fcd06ce66df2845028c393fec0caa1395da
[[ -f "$license_file" && ! -L "$license_file" ]]
[[ -x "$backup_boundary_test" ]]
[[ -f "$source_policy" && ! -L "$source_policy" ]]
[[ $(sha256sum -- "$license_file" | awk '{print $1}') == "$license_sha256" ]]
grep -Fq '[MIT License](LICENSE)' "$package_dir/README.md"
grep -Fq 'repository-root Compose overlay and sibling homelab services are private' \
  "$package_dir/README.md"

# The advertised package test must remain extractable: it may not reach into
# the private parent repository for its mixed-workload Compose file or env.
private_validator_name='validate-'"compose.sh"
parent_env_reference='..'"/.env.example"
parent_package_reference='$package_dir'"/.."
for forbidden_reference in \
  "$private_validator_name" "$parent_env_reference" "$parent_package_reference"; do
  if grep -Fq "$forbidden_reference" "$package_dir/test-standalone.sh"; then
    echo >&2 "standalone package test reaches into private repository state: $forbidden_reference"
    exit 1
  fi
done

for private_pattern in \
  '.env' '.env.*' '*.pem' '*.key' '*.p12' '*.pfx' 'keys/' 'secrets/' \
  'backups/' '*.log' '*.bak' '*.backup' '*.dump' '*.db' '*.sqlite'; do
  if ! grep -Fxq "$private_pattern" "$package_ignore"; then
    echo >&2 "standalone package ignore policy is missing: $private_pattern"
    exit 1
  fi
done
grep -Fxq '!.env.example' "$package_ignore"
grep -Fxq '!.env.production.example' "$package_ignore"

"$backup_boundary_test" >/dev/null

token() {
  printf 'systema-standalone-test:%s' "$1" | sha256sum | cut -d' ' -f1
}

write_valid_env() {
  local destination=$1 line key value digest
  while IFS= read -r line || [[ -n "$line" ]]; do
    if [[ -z "$line" || "$line" == \#* ]]; then
      printf '%s\n' "$line"
      continue
    fi
    key=${line%%=*}
    value=${line#*=}
    digest=$(token "$key")
    case "$key" in
      *_IMAGE)
        value="registry.local/systema/release@sha256:$digest"
        ;;
      SYSTEMA_PROD_PUBLIC_ORIGIN)
        value=https://prod.systema.test
        ;;
      SYSTEMA_STAGING_PUBLIC_ORIGIN)
        value=https://staging.systema.test
        ;;
      SYSTEMA_WITNESS_HOST)
        value=witness.systema.test
        ;;
      SYSTEMA_PROD_FORGE_RPC_URL)
        value=https://mainnet-rpc.systema.test
        ;;
      SYSTEMA_PROD_FORGE_CROSSCHECK_RPC_URL)
        value=https://mainnet-rpc-2.systema.test
        ;;
      SYSTEMA_STAGING_FORGE_RPC_URL)
        value=https://staging-rpc.systema.test
        ;;
      SYSTEMA_STAGING_FORGE_RECIPIENT)
        value="0x${digest:0:40}"
        ;;
      SYSTEMA_PROD_MIGRATOR_DATABASE_URL)
        value="postgresql://systema_migrator:$(token SYSTEMA_PROD_DB_MIGRATOR_PASSWORD)@systema-postgres:5432/systema?schema=public"
        ;;
      SYSTEMA_PROD_DATABASE_URL)
        value="postgresql://systema:$(token SYSTEMA_PROD_DB_RUNTIME_PASSWORD)@systema-postgres:5432/systema?schema=public"
        ;;
      SYSTEMA_STAGING_MIGRATOR_DATABASE_URL)
        value="postgresql://systema_migrator:$(token SYSTEMA_STAGING_DB_MIGRATOR_PASSWORD)@systema-postgres-test:5432/systema?schema=public"
        ;;
      SYSTEMA_STAGING_DATABASE_URL)
        value="postgresql://systema:$(token SYSTEMA_STAGING_DB_RUNTIME_PASSWORD)@systema-postgres-test:5432/systema?schema=public"
        ;;
      SYSTEMA_LAWBOOK_DIR)
        value="/opt/systema/lawbooks/$digest"
        ;;
      *_WORLD_APP_ID)
        value="app_${digest:0:32}"
        ;;
      *_WORLD_RP_ID)
        value="rp_${digest:0:32}"
        ;;
      *)
        if [[ "$value" == *REPLACE_* ]]; then value=$digest; fi
        ;;
    esac
    printf '%s=%s\n' "$key" "$value"
  done <"$example" >"$destination"
  chmod 0600 "$destination"
}

expect_failure() {
  local description=$1
  shift
  if "$@" >/dev/null 2>&1; then
    echo >&2 "expected rejection: $description"
    exit 1
  fi
}

valid_env="$test_root/valid.env"
write_valid_env "$valid_env"

grep -Fxq 'docker buildx build \' "$postgres_builder"
grep -Fxq '  --provenance=false \' "$postgres_builder"
grep -Fxq '  --pull \' "$postgres_builder"
grep -Fxq '  --no-cache \' "$postgres_builder"
grep -Fxq '  --platform linux/amd64 \' "$postgres_builder" || {
  echo >&2 "PostgreSQL image build must disable provenance/cache and select one platform"
  exit 1
}
grep -Fq -- '--build-arg "SOURCE_DATE_EPOCH=$source_date_epoch"' "$postgres_builder"
grep -Fq -- 'rewrite-timestamp=true' "$postgres_builder"
grep -Fq 'git -C "$ops_root" -c tar.umask=0022 archive' "$postgres_builder"
grep -Fq 'git get-tar-commit-id' "$postgres_builder"
grep -Fq -- '--mtime="@$source_date_epoch"' "$postgres_builder"
grep -Fq -- "--mode='u+rwX,go+rX,go-w'" "$postgres_builder"
grep -Fq -- '--output "type=oci,dest=$built_archive,rewrite-timestamp=true"' \
  "$postgres_builder"
grep -Fq -- '--file postgres-image/Dockerfile' "$postgres_builder"
grep -Fq -- '- < "$context_tar"' "$postgres_builder"
grep -Fq 'install -m 0600 -- "$built_archive" "$output"' "$postgres_builder"
grep -Fq 'the output must be outside the Docker ops source worktree' "$postgres_builder"
grep -Fq 'OCI index must contain exactly one runnable manifest' "$postgres_builder"
grep -Fq 'first-party regular-file roster is not closed' "$postgres_builder"
if grep -Eq '^[[:space:]]*docker[[:space:]]+(load|run|image[[:space:]]+inspect)|--load|--push|--tag' \
  "$postgres_builder"; then
  echo >&2 "PostgreSQL archive builder must not load, tag, push, or run its result"
  exit 1
fi
grep -Fq -- '--label "org.opencontainers.image.revision=$ops_revision"' \
  "$postgres_builder" || {
  echo >&2 "PostgreSQL image build must bind the clean Docker ops revision"
  exit 1
}
grep -Fq -- '--label "org.systema.first-party-license.expression=MIT"' \
  "$postgres_builder" || {
  echo >&2 "PostgreSQL image must identify the standalone first-party license"
  exit 1
}
grep -Fq -- '--label "org.systema.first-party-license.scope=/usr/share/licenses/systema-ops/LICENSE"' \
  "$postgres_builder" || {
  echo >&2 "PostgreSQL image must identify the exact first-party license path"
  exit 1
}
if grep -Fq -- '--label "org.opencontainers.image.licenses=' "$postgres_builder"; then
  echo >&2 "PostgreSQL aggregate image must not claim one whole-image MIT license"
  exit 1
fi

# Reproduce the builder's metadata boundary without a Docker daemon. Both
# fixtures have the same Git objects but deliberately conflicting checkout
# mtimes and tar.umask configuration. Ignored credential/database-shaped debris
# must not enter the exported context, while real dirt and in-tree output fail.
context_fixture_root="$test_root/postgres-context-fixtures"
mkdir "$context_fixture_root"
create_context_fixture() {
  local destination=$1 configured_tar_umask=$2
  mkdir -p "$destination/systema"
  install -m 0755 -- "$postgres_builder" "$destination/systema/build-postgres-image.sh"
  printf '%s\n' 'ignored.local' '*.env' '*.db' >"$destination/systema/.gitignore"
  printf '%s\n' 'same exact Git-object bytes' >"$destination/systema/payload.txt"
  git -C "$destination" init --quiet
  git -C "$destination" add --all
  GIT_AUTHOR_DATE=2026-01-02T03:04:05Z \
  GIT_COMMITTER_DATE=2026-01-02T03:04:05Z \
    git -C "$destination" \
      -c user.name='Systema PostgreSQL release test' \
      -c user.email='postgres-release-test@invalid.example' \
      -c commit.gpgsign=false \
      -c core.hooksPath=/dev/null \
      commit --quiet --message=fixture
  git -C "$destination" config tar.umask "$configured_tar_umask"
}

fresh_context_repo="$context_fixture_root/fresh"
aged_context_repo="$context_fixture_root/aged"
create_context_fixture "$fresh_context_repo" 0000
create_context_fixture "$aged_context_repo" 0077
[[ $(git -C "$fresh_context_repo" rev-parse HEAD) == \
   $(git -C "$aged_context_repo" rev-parse HEAD) ]]
touch -d '2001-02-03T04:05:06Z' \
  "$aged_context_repo/systema/build-postgres-image.sh" \
  "$aged_context_repo/systema/payload.txt"
printf '%s\n' 'ignored credential debris' >"$aged_context_repo/systema/release.env"
printf '%s\n' 'ignored database debris' >"$aged_context_repo/systema/history.db"
printf '%s\n' 'ignored local debris' >"$aged_context_repo/systema/ignored.local"
[[ -z $(git -C "$aged_context_repo" status --porcelain=v1 --untracked-files=all) ]]

fake_docker_bin="$context_fixture_root/no-docker"
mkdir "$fake_docker_bin"
printf '%s\n' '#!/usr/bin/env bash' 'exit 99' >"$fake_docker_bin/docker"
chmod 0755 "$fake_docker_bin/docker"
fresh_context="$context_fixture_root/fresh-context.tar"
aged_context="$context_fixture_root/aged-context.tar"
PATH="$fake_docker_bin:$PATH" \
  "$fresh_context_repo/systema/build-postgres-image.sh" \
    --export-context "$fresh_context" >"$context_fixture_root/fresh.stdout"
PATH="$fake_docker_bin:$PATH" \
  "$aged_context_repo/systema/build-postgres-image.sh" \
    --export-context "$aged_context" >"$context_fixture_root/aged.stdout"
cmp --silent "$fresh_context" "$aged_context"
[[ $(stat -c '%a' -- "$fresh_context") == 600 ]]
[[ $(stat -c '%a' -- "$aged_context") == 600 ]]
expected_context_roster=$'.gitignore\nbuild-postgres-image.sh\npayload.txt'
[[ $(tar -tf "$fresh_context") == "$expected_context_roster" ]]
[[ $(tar -xOf "$fresh_context" payload.txt) == 'same exact Git-object bytes' ]]
if tar -tf "$aged_context" | grep -Eq 'ignored|release\.env|history\.db'; then
  echo >&2 "ignored debris entered the normalized PostgreSQL build context"
  exit 1
fi

inside_context="$aged_context_repo/systema/context.tar"
expect_failure "PostgreSQL context output inside the source repository" \
  "$aged_context_repo/systema/build-postgres-image.sh" \
    --export-context "$inside_context"
[[ ! -e "$inside_context" ]]
printf '%s\n' 'dirty tracked bytes' >>"$aged_context_repo/systema/payload.txt"
dirty_context="$context_fixture_root/dirty-context.tar"
expect_failure "dirty PostgreSQL image source tree" \
  "$aged_context_repo/systema/build-postgres-image.sh" \
    --export-context "$dirty_context"
[[ ! -e "$dirty_context" ]]

grep -Fq '/usr/share/licenses/systema-ops/LICENSE' \
  "$package_dir/postgres-image/Dockerfile" || {
  echo >&2 "PostgreSQL image must retain the standalone package license"
  exit 1
}
grep -Fq 'chmod 0755 /usr/share/licenses /usr/share/licenses/systema-ops' \
  "$package_dir/postgres-image/Dockerfile" || {
  echo >&2 "PostgreSQL image must keep the packaged license path traversable by uid 70"
  exit 1
}
if grep -Eq '^[[:space:]]*build:' "$package_dir/compose.yml"; then
  echo >&2 "standalone component images must remain externally built immutable inputs"
  exit 1
fi

"$validator" --structural "$example" >/dev/null
"$validator" "$valid_env" >/dev/null

revision_evidence="$test_root/vote-revision-repair.json"
revision_digest=$(token production-vote-revision-evidence)
jq -n --arg digest "$revision_digest" '{
  schema: "systema.vote-revision-repair-evidence.v1",
  capturedAt: "2026-09-14T00:00:00.000Z",
  binding: {release: {id: "structural-test-only"}},
  evidenceDigest: $digest
}' >"$revision_evidence"
chmod 0440 "$revision_evidence"
revision_file_sha=$(sha256sum "$revision_evidence" | cut -d' ' -f1)
revision_env="$test_root/revision.env"
cp "$valid_env" "$revision_env"
sed -i -E \
  "s|^SYSTEMA_PROD_VOTE_REVISION_EVIDENCE_DIGEST=.*$|SYSTEMA_PROD_VOTE_REVISION_EVIDENCE_DIGEST=$revision_digest|; s|^SYSTEMA_PROD_VOTE_REVISION_EVIDENCE_FILE_SHA256=.*$|SYSTEMA_PROD_VOTE_REVISION_EVIDENCE_FILE_SHA256=$revision_file_sha|" \
  "$revision_env"
"$revision_validator" --structural production "$revision_env" "$revision_evidence" \
  | jq -e --arg digest "$revision_digest" --arg sha "$revision_file_sha" '
      .schema == "systema.vote-revision-runtime-selection.v1" and
      .environment == "production" and
      .evidenceDigest == $digest and .fileSha256 == $sha and
      .containerPath == "/run/secrets/systema-vote-revision-evidence.json" and
      .owner == "0:1000" and .mode == "0440"
    ' >/dev/null

missing_revision_env="$test_root/missing-revision.env"
grep -v '^SYSTEMA_PROD_VOTE_REVISION_EVIDENCE_DIGEST=' "$valid_env" >"$missing_revision_env"
chmod 0600 "$missing_revision_env"
expect_failure "missing judgment evidence selector" "$validator" "$missing_revision_env"

uppercase_revision_env="$test_root/uppercase-revision.env"
cp "$valid_env" "$uppercase_revision_env"
uppercase_revision=$(token uppercase-revision | tr '[:lower:]' '[:upper:]')
sed -i -E \
  "s|^SYSTEMA_PROD_VOTE_REVISION_EVIDENCE_DIGEST=.*$|SYSTEMA_PROD_VOTE_REVISION_EVIDENCE_DIGEST=$uppercase_revision|" \
  "$uppercase_revision_env"
expect_failure "uppercase judgment evidence digest" "$validator" "$uppercase_revision_env"

reused_revision_env="$test_root/reused-revision.env"
cp "$valid_env" "$reused_revision_env"
prod_revision=$(awk -F= '$1 == "SYSTEMA_PROD_VOTE_REVISION_EVIDENCE_DIGEST" { print $2 }' "$reused_revision_env")
sed -i -E \
  "s|^SYSTEMA_STAGING_VOTE_REVISION_EVIDENCE_DIGEST=.*$|SYSTEMA_STAGING_VOTE_REVISION_EVIDENCE_DIGEST=$prod_revision|" \
  "$reused_revision_env"
expect_failure "production judgment evidence reused by staging" "$validator" "$reused_revision_env"

reused_revision_file_env="$test_root/reused-revision-file.env"
cp "$valid_env" "$reused_revision_file_env"
prod_revision_file=$(awk -F= '$1 == "SYSTEMA_PROD_VOTE_REVISION_EVIDENCE_FILE_SHA256" { print $2 }' "$reused_revision_file_env")
sed -i -E \
  "s|^SYSTEMA_STAGING_VOTE_REVISION_EVIDENCE_FILE_SHA256=.*$|SYSTEMA_STAGING_VOTE_REVISION_EVIDENCE_FILE_SHA256=$prod_revision_file|" \
  "$reused_revision_file_env"
expect_failure "production judgment evidence bytes reused by staging" \
  "$validator" "$reused_revision_file_env"

wrong_revision_sha_env="$test_root/wrong-revision-sha.env"
cp "$revision_env" "$wrong_revision_sha_env"
sed -i -E \
  "s|^SYSTEMA_PROD_VOTE_REVISION_EVIDENCE_FILE_SHA256=.*$|SYSTEMA_PROD_VOTE_REVISION_EVIDENCE_FILE_SHA256=$(token wrong-revision-bytes)|" \
  "$wrong_revision_sha_env"
expect_failure "judgment evidence byte mismatch" "$revision_validator" --structural \
  production "$wrong_revision_sha_env" "$revision_evidence"

wrong_revision_digest_env="$test_root/wrong-revision-digest.env"
cp "$revision_env" "$wrong_revision_digest_env"
sed -i -E \
  "s|^SYSTEMA_PROD_VOTE_REVISION_EVIDENCE_DIGEST=.*$|SYSTEMA_PROD_VOTE_REVISION_EVIDENCE_DIGEST=$(token wrong-revision-semantic-digest)|" \
  "$wrong_revision_digest_env"
expect_failure "judgment evidence semantic selector mismatch" "$revision_validator" --structural \
  production "$wrong_revision_digest_env" "$revision_evidence"

writable_revision="$test_root/writable-revision.json"
cp "$revision_evidence" "$writable_revision"
chmod 0640 "$writable_revision"
expect_failure "writable judgment evidence" "$revision_validator" --structural \
  production "$revision_env" "$writable_revision"

linked_revision="$test_root/linked-revision.json"
ln -s "$revision_evidence" "$linked_revision"
expect_failure "symlinked judgment evidence" "$revision_validator" --structural \
  production "$revision_env" "$linked_revision"

extra_revision="$test_root/extra-revision.json"
jq '.unexpected = true' "$revision_evidence" >"$extra_revision"
chmod 0440 "$extra_revision"
extra_revision_env="$test_root/extra-revision.env"
cp "$revision_env" "$extra_revision_env"
sed -i -E \
  "s|^SYSTEMA_PROD_VOTE_REVISION_EVIDENCE_FILE_SHA256=.*$|SYSTEMA_PROD_VOTE_REVISION_EVIDENCE_FILE_SHA256=$(sha256sum "$extra_revision" | cut -d' ' -f1)|" \
  "$extra_revision_env"
expect_failure "judgment evidence with operator-added fields" "$revision_validator" --structural \
  production "$extra_revision_env" "$extra_revision"

empty_env="$test_root/empty.env"
: >"$empty_env"
chmod 0600 "$empty_env"
expect_failure "empty configuration" "$validator" "$empty_env"

placeholder_env="$test_root/placeholder.env"
cp "$example" "$placeholder_env"
chmod 0600 "$placeholder_env"
expect_failure "placeholder configuration in release mode" "$validator" "$placeholder_env"

open_env="$test_root/open.env"
cp "$valid_env" "$open_env"
chmod 0644 "$open_env"
expect_failure "group/world-readable credentials" "$validator" "$open_env"

duplicate_env="$test_root/duplicate.env"
cp "$valid_env" "$duplicate_env"
printf '%s\n' 'SYSTEMA_PROD_NUDGE_KEY=another-value' >>"$duplicate_env"
expect_failure "duplicate environment assignment" "$validator" "$duplicate_env"

mutable_env="$test_root/mutable.env"
cp "$valid_env" "$mutable_env"
sed -i -E '0,/@sha256:[0-9a-f]{64}/s//:latest/' "$mutable_env"
expect_failure "mutable image reference" "$validator" "$mutable_env"

reused_env="$test_root/reused.env"
cp "$valid_env" "$reused_env"
reused_value=$(awk -F= '$1 == "SYSTEMA_PROD_NUDGE_KEY" { print $2 }' "$reused_env")
sed -i -E "s|^SYSTEMA_PROD_GALLERY_KEY=.*$|SYSTEMA_PROD_GALLERY_KEY=$reused_value|" "$reused_env"
expect_failure "reused authority capability" "$validator" "$reused_env"

reused_chain_env="$test_root/reused-chain.env"
cp "$valid_env" "$reused_chain_env"
sed -i -E "s|^SYSTEMA_STAGING_CHAIN_APP_TOKEN=.*$|SYSTEMA_STAGING_CHAIN_APP_TOKEN=$reused_value|" "$reused_chain_env"
expect_failure "staging chain token reused as an app capability" "$validator" "$reused_chain_env"

reused_backup_env="$test_root/reused-backup.env"
cp "$valid_env" "$reused_backup_env"
runtime_password=$(awk -F= '$1 == "SYSTEMA_PROD_DB_RUNTIME_PASSWORD" { print $2 }' "$reused_backup_env")
sed -i -E "s|^SYSTEMA_PROD_DB_BACKUP_PASSWORD=.*$|SYSTEMA_PROD_DB_BACKUP_PASSWORD=$runtime_password|" "$reused_backup_env"
expect_failure "backup and runtime database capabilities reused" "$validator" "$reused_backup_env"

reused_diagnostics_env="$test_root/reused-diagnostics.env"
cp "$valid_env" "$reused_diagnostics_env"
sed -i -E "s|^SYSTEMA_PROD_DB_DIAGNOSTICS_PASSWORD=.*$|SYSTEMA_PROD_DB_DIAGNOSTICS_PASSWORD=$runtime_password|" "$reused_diagnostics_env"
expect_failure "diagnostics and runtime database capabilities reused" "$validator" "$reused_diagnostics_env"

missing_backup_env="$test_root/missing-backup.env"
grep -v '^SYSTEMA_PROD_DB_BACKUP_PASSWORD=' "$valid_env" >"$missing_backup_env"
chmod 0600 "$missing_backup_env"
expect_failure "missing dedicated backup database capability" "$validator" "$missing_backup_env"

missing_diagnostics_env="$test_root/missing-diagnostics.env"
grep -v '^SYSTEMA_PROD_DB_DIAGNOSTICS_PASSWORD=' "$valid_env" >"$missing_diagnostics_env"
chmod 0600 "$missing_diagnostics_env"
expect_failure "missing dedicated diagnostics database capability" "$validator" "$missing_diagnostics_env"

wrong_runtime_url_env="$test_root/wrong-runtime-url.env"
cp "$valid_env" "$wrong_runtime_url_env"
staging_runtime_password=$(awk -F= '$1 == "SYSTEMA_STAGING_DB_RUNTIME_PASSWORD" { print $2 }' "$wrong_runtime_url_env")
sed -i -E "s|^SYSTEMA_PROD_DATABASE_URL=.*$|SYSTEMA_PROD_DATABASE_URL=postgresql://systema:$staging_runtime_password@systema-postgres:5432/systema?schema=public|" "$wrong_runtime_url_env"
expect_failure "declared runtime capability differs from DATABASE_URL" "$validator" "$wrong_runtime_url_env"

shared_pg_port_env="$test_root/shared-postgres-port.env"
cp "$valid_env" "$shared_pg_port_env"
prod_pg_port=$(awk -F= '$1 == "SYSTEMA_PROD_POSTGRES_HOST_PORT" { print $2 }' "$shared_pg_port_env")
sed -i -E "s|^SYSTEMA_STAGING_POSTGRES_HOST_PORT=.*$|SYSTEMA_STAGING_POSTGRES_HOST_PORT=$prod_pg_port|" "$shared_pg_port_env"
expect_failure "production and staging PostgreSQL host ports reused" "$validator" "$shared_pg_port_env"

shared_window_bind_env="$test_root/shared-window-bind.env"
cp "$valid_env" "$shared_window_bind_env"
prod_window_bind=$(awk -F= '$1 == "SYSTEMA_PROD_WINDOW_BIND" { print $2 }' "$shared_window_bind_env")
sed -i -E "s|^SYSTEMA_STAGING_WINDOW_BIND=.*$|SYSTEMA_STAGING_WINDOW_BIND=$prod_window_bind|" "$shared_window_bind_env"
expect_failure "production and staging Window listeners reused" "$validator" "$shared_window_bind_env"

shared_root_env="$test_root/shared-root.env"
cp "$valid_env" "$shared_root_env"
state_root=$(awk -F= '$1 == "SYSTEMA_STATE_ROOT" { print $2 }' "$shared_root_env")
sed -i -E "s|^SYSTEMA_PUBLIC_ROOT=.*$|SYSTEMA_PUBLIC_ROOT=$state_root|" "$shared_root_env"
expect_failure "public publication root overlapping private state" "$validator" "$shared_root_env"

alternate_record_env="$test_root/alternate-record-root.env"
cp "$valid_env" "$alternate_record_env"
sed -i -E 's|^SYSTEMA_PROD_RECORD_ROOT=.*$|SYSTEMA_PROD_RECORD_ROOT=/var/lib/systema/containers/data/production/record|' "$alternate_record_env"
expect_failure "Compose-only production record path" "$validator" "$alternate_record_env"

legacy_state_env="$test_root/legacy-state-root.env"
cp "$valid_env" "$legacy_state_env"
sed -i -E 's|^SYSTEMA_STATE_ROOT=.*$|SYSTEMA_STATE_ROOT=/srv/systema|' "$legacy_state_env"
expect_failure "legacy mutable /srv state root" "$validator" "$legacy_state_env"

mutable_lawbook_env="$test_root/mutable-lawbook.env"
cp "$valid_env" "$mutable_lawbook_env"
sed -i -E 's|^SYSTEMA_LAWBOOK_DIR=.*$|SYSTEMA_LAWBOOK_DIR=/opt/systema/lawbooks/current|' "$mutable_lawbook_env"
expect_failure "mutable lawbook selector" "$validator" "$mutable_lawbook_env"

legacy_lawbook_env="$test_root/legacy-lawbook.env"
cp "$valid_env" "$legacy_lawbook_env"
sed -i -E 's|^SYSTEMA_LAWBOOK_DIR=.*$|SYSTEMA_LAWBOOK_DIR=/srv/systema/lawbook|' "$legacy_lawbook_env"
expect_failure "lawbook in mutable development storage" "$validator" "$legacy_lawbook_env"

wrong_archive_env="$test_root/wrong-chain-archive.env"
cp "$valid_env" "$wrong_archive_env"
sed -i -E 's|^SYSTEMA_PROD_CHAIN_ARCHIVE_DIR=.*$|SYSTEMA_PROD_CHAIN_ARCHIVE_DIR=/var/lib/systema/containers/archive/coin-chain|' "$wrong_archive_env"
expect_failure "noncanonical production chain archive" "$validator" "$wrong_archive_env"

stateful_authority_env="$test_root/stateful-authority.env"
cp "$valid_env" "$stateful_authority_env"
sed -i -E 's|^SYSTEMA_PROD_LIFECYCLE_DIR=.*$|SYSTEMA_PROD_LIFECYCLE_DIR=/var/lib/systema/containers/secrets/production/forge-lifecycle|' "$stateful_authority_env"
expect_failure "authority capability stored with mutable application state" "$validator" "$stateful_authority_env"

shared_rpc_env="$test_root/shared-rpc.env"
cp "$valid_env" "$shared_rpc_env"
prod_rpc=$(awk -F= '$1 == "SYSTEMA_PROD_FORGE_RPC_URL" { print $2 }' "$shared_rpc_env")
sed -i -E "s|^SYSTEMA_STAGING_FORGE_RPC_URL=.*$|SYSTEMA_STAGING_FORGE_RPC_URL=$prod_rpc|" "$shared_rpc_env"
expect_failure "production RPC reused by staging" "$validator" "$shared_rpc_env"

same_receipt_host_env="$test_root/same-receipt-host.env"
cp "$valid_env" "$same_receipt_host_env"
sed -i -E "s|^SYSTEMA_PROD_FORGE_CROSSCHECK_RPC_URL=.*$|SYSTEMA_PROD_FORGE_CROSSCHECK_RPC_URL=$prod_rpc/another-path|" "$same_receipt_host_env"
expect_failure "receipt cross-check on the primary RPC's host" "$validator" "$same_receipt_host_env"

public_bind_env="$test_root/public-bind.env"
cp "$valid_env" "$public_bind_env"
sed -i -E 's|^SYSTEMA_PROD_WINDOW_BIND=.*$|SYSTEMA_PROD_WINDOW_BIND=0.0.0.0:3011|' "$public_bind_env"
expect_failure "Window bypassing the trusted loopback ingress" "$validator" "$public_bind_env"

half_eve_env="$test_root/half-eve.env"
cp "$valid_env" "$half_eve_env"
sed -i -E "s|^SYSTEMA_PROD_EVE_AUTH_SHARED_SECRET=.*$|SYSTEMA_PROD_EVE_AUTH_SHARED_SECRET=$(token eve-secret)|" "$half_eve_env"
expect_failure "partially configured optional EVE integration" "$validator" "$half_eve_env"

make_mutant() {
  local name=$1 destination="$test_root/$1"
  mkdir "$destination"
  cp -a "$package_dir/." "$destination/"
  printf '%s' "$destination"
}

mutant=$(make_mutant test-human)
sed -i 's/TEST_HUMAN_MODE: "0"/TEST_HUMAN_MODE: "1"/' "$mutant/compose.yml"
expect_failure "simulated humans in public staging" "$mutant/validate-standalone.sh" "$valid_env"

mutant=$(make_mutant missing-license)
rm -- "$mutant/LICENSE"
expect_failure "standalone package without its MIT license" \
  "$mutant/validate-standalone.sh" "$valid_env"

mutant=$(make_mutant changed-license)
printf '\nchanged\n' >>"$mutant/LICENSE"
expect_failure "standalone package with altered MIT license" \
  "$mutant/validate-standalone.sh" "$valid_env"

mutant=$(make_mutant prod-lineage)
sed -i '/SYSTEMA_ISS: systema$/a\      LINEAGES_STAGING: "1"' "$mutant/compose.yml"
expect_failure "production deprecated Lineage door alias" "$mutant/validate-standalone.sh" "$valid_env"

mutant=$(make_mutant staging-lineage)
sed -i '/SYSTEMA_ISS: systema-test$/a\      LINEAGES_STAGING: "1"' "$mutant/compose.yml"
expect_failure "staging deprecated Lineage door alias" "$mutant/validate-standalone.sh" "$valid_env"

mutant=$(make_mutant prod-lineage-door-closed)
sed -i '0,/LINEAGES_DOOR: "1"/s//LINEAGES_DOOR: "0"/' "$mutant/compose.yml"
expect_failure "production Lineage door closed" "$mutant/validate-standalone.sh" "$valid_env"

mutant=$(make_mutant broad-production-indexing)
sed -i '0,/PUBLIC_INDEXABLE: "0"/s//PUBLIC_INDEXABLE: "1"/' "$mutant/compose.yml"
expect_failure "arbitrary production hosts made indexable" "$mutant/validate-standalone.sh" "$valid_env"

mutant=$(make_mutant obsolete-human-switch)
sed -i '/TEST_HUMAN_MODE: "0"/a\      MINT_HUMANS_OPEN: "1"' "$mutant/compose.yml"
expect_failure "deployment-only human seating switch" "$mutant/validate-standalone.sh" "$valid_env"

mutant=$(make_mutant retired-fleet-capability)
sed -i '/SYSTEMA_ISS: systema$/a\      FLEET_BIND_KEY: retired' "$mutant/compose.yml"
expect_failure "retired fleet-binding capability" "$mutant/validate-standalone.sh" "$valid_env"

mutant=$(make_mutant retired-world-action)
sed -i '/WORLD_APP_ID:/a\      WORLD_ACTION: nudge' "$mutant/compose.yml"
expect_failure "retired action-scoped World configuration" "$mutant/validate-standalone.sh" "$valid_env"

mutant=$(make_mutant cross-origin-provider-turn)
sed -i '0,/^      PROVIDER_TURN_MCP_URL:/s|^      PROVIDER_TURN_MCP_URL:.*$|      PROVIDER_TURN_MCP_URL: "https://wrong-origin.systema.test/mcp"|' "$mutant/compose.yml"
expect_failure "provider turn sent outside its public origin" "$mutant/validate-standalone.sh" "$valid_env"

mutant=$(make_mutant cross-origin-mcp)
sed -i '0,/^      MCP_ALLOWED_ORIGINS:/s|^      MCP_ALLOWED_ORIGINS:.*$|      MCP_ALLOWED_ORIGINS: "https://wrong-origin.systema.test"|' "$mutant/compose.yml"
expect_failure "MCP adapter accepting a foreign production origin" "$mutant/validate-standalone.sh" "$valid_env"

mutant=$(make_mutant cross-tier-upstream)
sed -i 's|http://systema-app:3000|http://systema-app-test:3000|g' "$mutant/compose.yml"
expect_failure "production component pointed at a staging upstream" "$mutant/validate-standalone.sh" "$valid_env"

mutant=$(make_mutant closed-public-forge)
sed -i '0,/FORGE_DOOR: "1"/s//FORGE_DOOR: "0"/' "$mutant/compose.yml"
expect_failure "Window hiding the canonically open Forge" "$mutant/validate-standalone.sh" "$valid_env"

mutant=$(make_mutant closed-runtime-forge)
sed -i '0,/FORGE_OPEN: "1"/s//FORGE_OPEN: "0"/' "$mutant/compose.yml"
expect_failure "application parity configured against the open Forge" "$mutant/validate-standalone.sh" "$valid_env"

mutant=$(make_mutant release-brain-proxy)
sed -i '/PUBLIC_INDEXABLE: "0"/a\      BRAIN_UPSTREAM: http://brain:1234' "$mutant/compose.yml"
expect_failure "local inference proxy on a public release tier" "$mutant/validate-standalone.sh" "$valid_env"

mutant=$(make_mutant admin-seed)
sed -i '/SYSTEMA_ISS: systema$/a\      ADMIN_SEED_PASSWORD: unsafe' "$mutant/compose.yml"
expect_failure "admin seed password in a long-running app" "$mutant/validate-standalone.sh" "$valid_env"

mutant=$(make_mutant mutable-postgres-init)
sed -i '/data\/production\/postgres:\/var\/lib\/postgresql\/data/a\      - ./postgres-init:/docker-entrypoint-initdb.d:ro' "$mutant/compose.yml"
expect_failure "mutable host PostgreSQL init mount" "$mutant/validate-standalone.sh" "$valid_env"

mutant=$(make_mutant public-postgres)
sed -i '0,/127\.0\.0\.1:\${SYSTEMA_PROD_POSTGRES_HOST_PORT/s//0.0.0.0:${SYSTEMA_PROD_POSTGRES_HOST_PORT/' "$mutant/compose.yml"
expect_failure "PostgreSQL exposed beyond host loopback" "$mutant/validate-standalone.sh" "$valid_env"

mutant=$(make_mutant writable-backup-role)
sed -i '/ALTER ROLE systema_backup SET default_transaction_read_only = on/d' "$mutant/postgres-init/10-runtime-role.sh"
expect_failure "backup role without read-only session default" "$mutant/validate-standalone.sh" "$valid_env"

mutant=$(make_mutant writable-diagnostics-role)
sed -i '/ALTER ROLE systema_diagnostics SET default_transaction_read_only = on/d' "$mutant/postgres-init/10-runtime-role.sh"
expect_failure "diagnostics role without read-only session default" "$mutant/validate-standalone.sh" "$valid_env"

mutant=$(make_mutant broad-diagnostics-role)
sed -i '/GRANT USAGE ON SCHEMA public TO systema_diagnostics;/a GRANT SELECT ON ALL TABLES IN SCHEMA public TO systema_diagnostics;' "$mutant/postgres-init/10-runtime-role.sh"
expect_failure "diagnostics role with table-wide secret access" "$mutant/validate-standalone.sh" "$valid_env"

mutant=$(make_mutant bypass-rls-role)
sed -i '0,/NOBYPASSRLS;/s///' "$mutant/postgres-init/10-runtime-role.sh"
expect_failure "application database role allowed to bypass row security" "$mutant/validate-standalone.sh" "$valid_env"

mutant=$(make_mutant duplicate-mcp-dependency)
python3 - "$mutant/compose.yml" <<'PY'
import sys
path = sys.argv[1]
with open(path, "r", encoding="utf-8") as handle:
    source = handle.read()
old = """    depends_on:
      systema-app:
        condition: service_healthy
    networks: [systema-prod-backend]
"""
new = """    depends_on:
      systema-app:
        condition: service_healthy
    depends_on:
      systema-app:
        condition: service_healthy
    networks: [systema-prod-backend]
"""
if source.count(old) != 1:
    raise SystemExit("test fixture could not locate production MCP dependency")
with open(path, "w", encoding="utf-8") as handle:
    handle.write(source.replace(old, new, 1))
PY
expect_failure "duplicate MCP depends_on mapping" "$mutant/validate-standalone.sh" "$valid_env"

mutant=$(make_mutant cross-tier-revision-evidence)
sed -i '0,/\/etc\/systema\/evidence\/production/s//\/etc\/systema\/evidence\/staging/' \
  "$mutant/compose.yml"
expect_failure "production app mounting staging judgment evidence" \
  "$mutant/validate-standalone.sh" "$valid_env"

mutant=$(make_mutant writable-revision-bind)
sed -i '0,/create_host_path: false/s//create_host_path: true/' "$mutant/compose.yml"
expect_failure "judgment evidence bind that creates or mutates a host path" \
  "$mutant/validate-standalone.sh" "$valid_env"

mutant=$(make_mutant read-write-revision-bind)
python3 - "$mutant/compose.yml" <<'PY'
import sys

path = sys.argv[1]
with open(path, "r", encoding="utf-8") as handle:
    source = handle.read()
old = """        target: /run/secrets/systema-vote-revision-evidence.json
        read_only: true
        bind:
"""
new = """        target: /run/secrets/systema-vote-revision-evidence.json
        read_only: false
        bind:
"""
if source.count(old) != 2:
    raise SystemExit("test fixture could not locate both judgment evidence binds")
with open(path, "w", encoding="utf-8") as handle:
    handle.write(source.replace(old, new, 1))
PY
expect_failure "writable judgment evidence container bind" \
  "$mutant/validate-standalone.sh" "$valid_env"

mutant=$(make_mutant broad-revision-bind)
sed -i '0,/source: "\/etc\/systema\/evidence\/production\//s|source:.*|source: "/etc/systema/evidence/production"|' \
  "$mutant/compose.yml"
expect_failure "parent judgment evidence directory mounted into the app" \
  "$mutant/validate-standalone.sh" "$valid_env"

mutant=$(make_mutant wrong-revision-target)
sed -i '0,/target: \/run\/secrets\/systema-vote-revision-evidence.json/s||target: /tmp/vote-revision-evidence.json|' \
  "$mutant/compose.yml"
expect_failure "judgment evidence mounted at an unapproved container path" \
  "$mutant/validate-standalone.sh" "$valid_env"

mutant=$(make_mutant skipped-revision-preflight)
sed -i '0,/configuredVoteRevisionEvidence() === null/s//false/' "$mutant/compose.yml"
expect_failure "application startup skipping semantic judgment evidence validation" \
  "$mutant/validate-standalone.sh" "$valid_env"

mutant=$(make_mutant leaked-revision-evidence)
sed -i '/SYSTEMA_ENVIRONMENT: production/a\      SYSTEMA_VOTE_REVISION_EVIDENCE_DIGEST: leaked' \
  "$mutant/compose.yml"
expect_failure "judgment evidence selector leaked outside the application" \
  "$mutant/validate-standalone.sh" "$valid_env"

mutant=$(make_mutant missing-packaged-init)
sed -i 's|postgres-init/10-runtime-role.sh|postgres-init/missing.sh|' "$mutant/postgres-image/Dockerfile"
expect_failure "PostgreSQL image without packaged role bootstrap" "$mutant/validate-standalone.sh" "$valid_env"

echo "Standalone Systema Compose tests: OK"

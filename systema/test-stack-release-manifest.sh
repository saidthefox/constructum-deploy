#!/usr/bin/env bash
set -Eeuo pipefail

package_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
repo_dir=$(cd -- "$package_dir/.." && pwd)
validator="$package_dir/validate-stack-release-manifest.sh"
generator="$package_dir/generate-stack-release-manifest.sh"
production_template="$package_dir/stack-release-manifest.example.json"
both_template="$package_dir/stack-release-manifest.both.example.json"
template=$both_template
test_root=$(mktemp -d)
trap 'rm -rf -- "$test_root"' EXIT
real_docker=$(command -v docker)

token() {
  printf 'systema-stack-manifest-test:%s' "$1" | sha256sum | cut -d' ' -f1
}

expect_failure() {
  local description=$1
  shift
  if "$@" >/dev/null 2>&1; then
    echo >&2 "expected rejection: $description"
    exit 1
  fi
}

commit_repo() {
  local root=$1
  git -C "$root" init -q
  git -C "$root" config user.name systema-test
  git -C "$root" config user.email systema-test@invalid
  git -C "$root" add -A
  git -C "$root" commit -qm candidate
}

make_component_repo() {
  local name=$1 root="$test_root/$1"
  mkdir -p "$root"
  printf '%s\n' "$name candidate bytes" >"$root/component.txt"
  commit_repo "$root"
}

make_distribution() {
  local root=$1
  (
    cd "$root"
    find -P . -xdev -type f ! -path ./FILES.sha256 -printf '%P\0' |
      LC_ALL=C sort -z | xargs -0r sha256sum >FILES.sha256
  )
}

verifier_recipe='sha256 over UTF-8 lines sorted by path bytes: path + NUL + four-digit octal mode + NUL + (sha256(content) or the declared sentinel for SOURCES.json and FILES.sha256) + LF'

make_verifier_distribution() {
  local root=$1 candidate=$2 work outputs next digest_input path mode digest count inner lock artifacts
  work=$(mktemp -d "$test_root/verifier-provenance.XXXXXX")
  outputs="$work/outputs.json"
  next="$work/next.json"
  digest_input="$work/digest-input"
  rm -f -- "$root/FILES.sha256" "$root/SOURCES.json"
  find -P "$root" -xdev -type f -exec chmod 0644 {} +
  printf '{}\n' >"$outputs"
  while IFS= read -r -d '' path; do
    mode=$(stat -c '%a' -- "$root/$path")
    mode="0$mode"
    digest=$(sha256sum -- "$root/$path" | awk '{print $1}')
    jq --arg path "$path" --arg mode "$mode" --arg digest "$digest" \
      '. + {($path): {mode: $mode, sha256: $digest}}' "$outputs" >"$next"
    mv -- "$next" "$outputs"
  done < <(cd "$root" && find -P . -xdev -type f -printf '%P\0' | LC_ALL=C sort -z)
  jq '. + {
    "FILES.sha256": {mode:"0644", sha256:null},
    "SOURCES.json": {mode:"0644", sha256:null}
  } | to_entries | sort_by(.key) | from_entries' "$outputs" >"$next"
  mv -- "$next" "$outputs"
  : >"$digest_input"
  while IFS= read -r path; do
    mode=$(jq -er --arg path "$path" '.[$path].mode' "$outputs")
    case "$path" in
      FILES.sha256) digest=MANIFEST ;;
      SOURCES.json) digest=SELF ;;
      *) digest=$(jq -er --arg path "$path" '.[$path].sha256' "$outputs") ;;
    esac
    printf '%s\0%s\0%s\n' "$path" "$mode" "$digest" >>"$digest_input"
  done < <(jq -r 'keys[]' "$outputs")
  inner=$(sha256sum -- "$digest_input" | awk '{print $1}')
  lock=$(sha256sum -- "$root/package-lock.json" | awk '{print $1}')
  count=$(jq 'length' "$outputs")
  artifacts=$(jq '.artifacts | length' "$root/rulesets/index.json")
  jq -n \
    --arg generator "$(sha256sum "$constructum_root/tools/build-verify-pkg.ts" | cut -d' ' -f1)" \
    --arg candidate "$candidate" \
    --arg lock "$lock" \
    --argjson count "$count" \
    --arg recipe "$verifier_recipe" \
    --arg inner "$inner" \
    --argjson artifacts "$artifacts" \
    --slurpfile outputs "$outputs" '{
      schema: "systema.verify-package-sources.v3",
      generatedBy: "tools/build-verify-pkg.ts",
      generatorSha256: $generator,
      codeHash: $candidate,
      packageLockSha256: $lock,
      generatedFileCount: $count,
      digestRecipe: $recipe,
      distributionDigest: $inner,
      retainedRulesets: {artifacts: $artifacts, unrecoverable: []},
      sentinels: {"FILES.sha256":"MANIFEST", "SOURCES.json":"SELF"},
      outputs: $outputs[0]
    }' >"$root/SOURCES.json"
  chmod 0644 "$root/SOURCES.json"
  make_distribution "$root"
  chmod 0644 "$root/FILES.sha256"
  rm -rf -- "$work"
}

make_constructum_release() {
  local source=$1 destination=$2 commit tree epoch
  mkdir -p "$destination"
  commit=$(git -C "$source" rev-parse HEAD)
  tree=$(git -C "$source" rev-parse 'HEAD^{tree}')
  epoch=$(git -C "$source" show -s --format=%ct HEAD)
  git -C "$source" archive --format=tar HEAD | tar -x -C "$destination"
  jq -n --arg commit "$commit" --arg tree "$tree" \
    --arg lock "$(sha256sum "$destination/package-lock.json" | cut -d' ' -f1)" \
    --argjson epoch "$epoch" '{
      schema:"systema.release.v2", gitCommit:$commit, gitTree:$tree,
      packageLockSha256:$lock, sourceDateEpoch:$epoch
    }' >"$destination/RELEASE.json"
  (
    cd "$destination"
    sha256sum -- component.txt package-lock.json rulesets/index.json
  ) >"$destination/RELEASE.runtime.sha256"
  (
    cd "$destination"
    find -P component.txt package-lock.json rulesets -type f -print0 |
      LC_ALL=C sort -z | xargs -0r sha256sum --
  ) >"$destination/RELEASE.image-source.sha256"
  (
    cd "$destination"
    find -P . -xdev -type f ! -path './RELEASE.sha256' ! -path './.release-id' \
      -printf '%P\0' | LC_ALL=C sort -z | xargs -0r sha256sum --
  ) >"$destination/RELEASE.sha256"
  sha256sum "$destination/RELEASE.sha256" | cut -d' ' -f1 \
    >"$destination/.release-id"
  find -P "$destination" -xdev -type d -exec chmod 0755 {} +
  find -P "$destination" -xdev -type f -exec chmod 0644 {} +
}

active_ruleset=$(token active-ruleset)
candidate_ruleset=$(token candidate-ruleset)
staging_ruleset=$(token staging-ruleset)
constructum_root="$test_root/constructum"
mkdir -p "$constructum_root/rulesets/$active_ruleset" \
  "$constructum_root/rulesets/$candidate_ruleset" \
  "$constructum_root/rulesets/$staging_ruleset" "$constructum_root/tools"
printf '%s\n' 'constructum candidate bytes' >"$constructum_root/component.txt"
printf '%s\n' '{"lockfileVersion":3}' >"$constructum_root/package-lock.json"
printf '%s\n' 'fixture verifier generator bytes' >"$constructum_root/tools/build-verify-pkg.ts"
printf '{"rulesetHash":"%s"}\n' "$active_ruleset" \
  >"$constructum_root/rulesets/$active_ruleset/manifest.json"
printf '{"rulesetHash":"%s"}\n' "$candidate_ruleset" \
  >"$constructum_root/rulesets/$candidate_ruleset/manifest.json"
printf '{"rulesetHash":"%s"}\n' "$staging_ruleset" \
  >"$constructum_root/rulesets/$staging_ruleset/manifest.json"
jq -n --arg active "$active_ruleset" --arg candidate "$candidate_ruleset" \
  --arg staging "$staging_ruleset" '{
  format: 1,
  artifacts: [
    {rulesetHash: $active, path: ("rulesets/" + $active), status: "retained"},
    {rulesetHash: $candidate, path: ("rulesets/" + $candidate), status: "candidate"},
    {rulesetHash: $staging, path: ("rulesets/" + $staging), status: "retained"}
  ]
}' >"$constructum_root/rulesets/index.json"
commit_repo "$constructum_root"
constructum_release="$test_root/constructum-release"
make_constructum_release "$constructum_root" "$constructum_release"
constructum_release_id=$(<"$constructum_release/.release-id")
constructum_image_source=$(sha256sum "$constructum_release/RELEASE.image-source.sha256" | cut -d' ' -f1)

make_component_repo window
make_component_repo mcp
make_component_repo chain
window_root="$test_root/window"
mcp_root="$test_root/mcp"
chain_root="$test_root/chain"

lawbook_root="$test_root/lawbook"
mkdir -p "$lawbook_root"
printf '%s\n' 'production law candidate' >"$lawbook_root/LAWS.md"
printf '%s\n' 'staging law candidate' >"$lawbook_root/LAWS-staging.md"
printf '%s\n' 'orientation candidate' >"$lawbook_root/SYSTEMA-CONSTRUCTUM-ORIENTATION.md"
make_distribution "$lawbook_root"
lawbook_digest=$(sha256sum "$lawbook_root/FILES.sha256" | cut -d' ' -f1)

verifier_root="$test_root/verifier"
mkdir -p "$verifier_root/rulesets/$active_ruleset" \
  "$verifier_root/rulesets/$candidate_ruleset" "$verifier_root/rulesets/$staging_ruleset"
printf '%s\n' 'verifier candidate bytes' >"$verifier_root/verify.ts"
printf '%s\n' '{"lockfileVersion":3}' >"$verifier_root/package-lock.json"
printf '{"rulesetHash":"%s"}\n' "$active_ruleset" \
  >"$verifier_root/rulesets/$active_ruleset/manifest.json"
printf '{"rulesetHash":"%s"}\n' "$candidate_ruleset" \
  >"$verifier_root/rulesets/$candidate_ruleset/manifest.json"
printf '{"rulesetHash":"%s"}\n' "$staging_ruleset" \
  >"$verifier_root/rulesets/$staging_ruleset/manifest.json"
cp "$constructum_root/rulesets/index.json" "$verifier_root/rulesets/index.json"
make_verifier_distribution "$verifier_root" "$candidate_ruleset"
verifier_digest=$(sha256sum "$verifier_root/FILES.sha256" | cut -d' ' -f1)

production_evidence="$test_root/production-ruleset-evidence.json"
staging_evidence="$test_root/staging-ruleset-evidence.json"
make_ruleset_evidence() {
  local destination=$1 environment=$2 active=$3 source=$4 first_policy=$5 head_seq=$6
  local genesis head state fallback=$active_ruleset
  [[ "$environment" == production ]] || fallback=$staging_ruleset
  genesis=$(token "$environment-genesis")
  head=$(token "$environment-head-$head_seq")
  state=$(token "$environment-state-$head_seq")
  jq -n \
    --arg environment "$environment" \
    --arg verifier "$verifier_digest" \
    --arg candidate "$candidate_ruleset" \
    --arg genesis "$genesis" \
    --arg head "$head" \
    --arg state "$state" \
    --arg fallback "$fallback" \
    --arg active "$active" \
    --arg source "$source" \
    --argjson firstPolicy "$first_policy" \
    --argjson headSeq "$head_seq" '{
      schema: "systema.ruleset-authorization-evidence.v1",
      generatedBy: "tools/systema-verify.ts",
      environment: $environment,
      verifier: {
        distributionManifestSha256: $verifier,
        packagedCandidateSha256: $candidate
      },
      recordCut: {
        genesisHash: $genesis,
        head: {seq: $headSeq, hash: $head},
        stateHashV: 2,
        stateHash: $state
      },
      rulesetAuthorization: {
        profile: "systema.protocol-v2-ruleset-authorization.v1",
        legacyFallback: $fallback,
        legacyUnboundDecisions: 2,
        firstPolicySeq: $firstPolicy,
        active: {rulesetHash: $active, source: $source}
      },
      verification: {verdict: "VERIFIED", eventCount: ($headSeq + 1)}
    }' >"$destination"
}

# Deliberately contradict the old label convention: production is authorized
# by a recorded dial to the packaged candidate while staging still follows its
# legacy fallback. Authorization comes from each record, not its tier name.
make_ruleset_evidence "$production_evidence" production "$candidate_ruleset" \
  recorded-dial 4 8
make_ruleset_evidence "$staging_evidence" staging "$staging_ruleset" \
  legacy-fallback null 5

# Commit an isolated copy of the current candidate so the normal validator can
# prove its ops commit and bytes even while the source worktree is pre-commit.
ops_root="$test_root/ops"
mkdir -p "$ops_root"
cp -a "$repo_dir/." "$ops_root/"
rm -rf -- "$ops_root/.git"
commit_repo "$ops_root"
ops_commit=$(git -C "$ops_root" rev-parse HEAD)

write_valid_env() {
  local destination=$1 source=${2:-$package_dir/.env.example}
  local line key value digest image_name
  while IFS= read -r line || [[ -n "$line" ]]; do
    if [[ -z "$line" || "$line" == \#* ]]; then
      printf '%s\n' "$line"
      continue
    fi
    key=${line%%=*}
    value=${line#*=}
    digest=$(token "$key")
    case "$key" in
      *_POSTGRES_IMAGE) image_name=postgres; value="registry.local/systema/$image_name@sha256:$digest" ;;
      *_APP_IMAGE) image_name=constructum; value="registry.local/systema/$image_name@sha256:$digest" ;;
      *_WINDOW_IMAGE) image_name=window; value="registry.local/systema/$image_name@sha256:$digest" ;;
      *_MCP_IMAGE) image_name=mcp; value="registry.local/systema/$image_name@sha256:$digest" ;;
      *_CHAIN_IMAGE) image_name=chain; value="registry.local/systema/$image_name@sha256:$digest" ;;
      SYSTEMA_LAWBOOK_DIR) value="/opt/systema/lawbooks/$lawbook_digest" ;;
      SYSTEMA_PROD_PUBLIC_ORIGIN) value=https://prod.systema.test ;;
      SYSTEMA_STAGING_PUBLIC_ORIGIN) value=https://staging.systema.test ;;
      SYSTEMA_WITNESS_HOST) value=witness.systema.test ;;
      SYSTEMA_PROD_FORGE_RPC_URL) value=https://mainnet-rpc.systema.test ;;
      SYSTEMA_PROD_FORGE_CROSSCHECK_RPC_URL) value=https://mainnet-rpc-2.systema.test ;;
      SYSTEMA_STAGING_FORGE_RPC_URL) value=https://staging-rpc.systema.test ;;
      SYSTEMA_STAGING_FORGE_RECIPIENT) value="0x${digest:0:40}" ;;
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
      *_WORLD_APP_ID) value="app_${digest:0:32}" ;;
      *_WORLD_RP_ID) value="rp_${digest:0:32}" ;;
      *) if [[ "$value" == *REPLACE_* ]]; then value=$digest; fi ;;
    esac
    printf '%s=%s\n' "$key" "$value"
  done <"$source" >"$destination"
  chmod 0600 "$destination"
}

env_file="$test_root/systema.env"
write_valid_env "$env_file"

env_value() {
  local key=$1
  awk -F= -v key="$key" '$1 == key { print substr($0, index($0, "=") + 1) }' "$env_file"
}

production_constructum_image=$(env_value SYSTEMA_PROD_APP_IMAGE)
staging_constructum_image=$(env_value SYSTEMA_STAGING_APP_IMAGE)
production_postgres_image=$(env_value SYSTEMA_PROD_POSTGRES_IMAGE)
staging_postgres_image=$(env_value SYSTEMA_STAGING_POSTGRES_IMAGE)
production_window_image=$(env_value SYSTEMA_PROD_WINDOW_IMAGE)
staging_window_image=$(env_value SYSTEMA_STAGING_WINDOW_IMAGE)
production_mcp_image=$(env_value SYSTEMA_PROD_MCP_IMAGE)
staging_mcp_image=$(env_value SYSTEMA_STAGING_MCP_IMAGE)
production_chain_image=$(env_value SYSTEMA_PROD_CHAIN_IMAGE)
staging_chain_image=$(env_value SYSTEMA_STAGING_CHAIN_IMAGE)
image_inspections="$test_root/image-inspections.json"
jq -n \
  --arg constructumProd "$production_constructum_image" \
  --arg constructumStaging "$staging_constructum_image" \
  --arg postgresProd "$production_postgres_image" \
  --arg postgresStaging "$staging_postgres_image" \
  --arg windowProd "$production_window_image" \
  --arg windowStaging "$staging_window_image" \
  --arg mcpProd "$production_mcp_image" \
  --arg mcpStaging "$staging_mcp_image" \
  --arg chainProd "$production_chain_image" \
  --arg chainStaging "$staging_chain_image" \
  --arg releaseId "$constructum_release_id" \
  --arg imageSource "$constructum_image_source" \
  --arg constructumRevision "$(git -C "$constructum_root" rev-parse HEAD)" \
  --arg postgresRevision "$ops_commit" \
  --arg postgresInit "$(sha256sum "$ops_root/systema/postgres-init/10-runtime-role.sh" | cut -d' ' -f1)" \
  --arg windowRevision "$(git -C "$window_root" rev-parse HEAD)" \
  --arg mcpRevision "$(git -C "$mcp_root" rev-parse HEAD)" \
  --arg chainRevision "$(git -C "$chain_root" rev-parse HEAD)" '
  def inspected($reference; $revision; $labels): {
    Id: $reference,
    RepoDigests: [$reference],
    Config: {Labels: ({
      "org.opencontainers.image.revision": $revision,
      "org.systema.first-party-license.expression": "MIT"
    } + $labels)}
  };
  {
    ($constructumProd): inspected($constructumProd; $constructumRevision; {
      "org.systema.release.id": $releaseId,
      "org.systema.image-source-manifest": $imageSource,
      "org.systema.first-party-license.scope": "/app/LICENSE",
      "org.systema.third-party-compliance.path": "/app/THIRD_PARTY_COMPLIANCE"
    }),
    ($constructumStaging): inspected($constructumStaging; $constructumRevision; {
      "org.systema.release.id": $releaseId,
      "org.systema.image-source-manifest": $imageSource,
      "org.systema.first-party-license.scope": "/app/LICENSE",
      "org.systema.third-party-compliance.path": "/app/THIRD_PARTY_COMPLIANCE"
    }),
    ($postgresProd): inspected($postgresProd; $postgresRevision; {
      "org.systema.postgres-init.sha256": $postgresInit,
      "org.systema.first-party-license.expression": "MIT",
      "org.systema.first-party-license.scope": "/usr/share/licenses/systema-ops/LICENSE"
    }),
    ($postgresStaging): inspected($postgresStaging; $postgresRevision; {
      "org.systema.postgres-init.sha256": $postgresInit,
      "org.systema.first-party-license.expression": "MIT",
      "org.systema.first-party-license.scope": "/usr/share/licenses/systema-ops/LICENSE"
    }),
    ($windowProd): inspected($windowProd; $windowRevision; {"org.systema.first-party-license.scope": "/app/LICENSE"}),
    ($windowStaging): inspected($windowStaging; $windowRevision; {"org.systema.first-party-license.scope": "/app/LICENSE"}),
    ($mcpProd): inspected($mcpProd; $mcpRevision; {"org.systema.first-party-license.scope": "/app/LICENSE"}),
    ($mcpStaging): inspected($mcpStaging; $mcpRevision; {"org.systema.first-party-license.scope": "/app/LICENSE"}),
    ($chainProd): inspected($chainProd; $chainRevision; {"org.systema.first-party-license.scope": "/app/LICENSE"}),
    ($chainStaging): inspected($chainStaging; $chainRevision; {"org.systema.first-party-license.scope": "/app/LICENSE"})
  }
' >"$image_inspections"
fake_bin="$test_root/bin"
mkdir -p "$fake_bin"
printf '%s\n' "$real_docker" >"$fake_bin/real-docker"
printf '%s\n' "$image_inspections" >"$fake_bin/image-inspections-path"
cat >"$fake_bin/docker" <<'EOF'
#!/usr/bin/env bash
set -Eeuo pipefail
script_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
real_docker=$(<"$script_dir/real-docker")
image_inspections=$(<"$script_dir/image-inspections-path")
call_log="$script_dir/docker-calls.log"
original=("$@")
if [[ -f "$call_log" ]]; then
  printf '%q ' "$@" >>"$call_log"
  printf '\n' >>"$call_log"
fi
if [[ ${1:-} == --context && ${2:-} == default ]]; then
  shift 2
fi
if [[ ${1:-} == image && ${2:-} == inspect ]]; then
  (($# == 4)) && [[ $3 == -- ]] || exit 64
  jq -ce --arg reference "$4" '
    [.[$reference] | select(. != null)] | select(length == 1)
  ' "$image_inspections"
  exit
fi
exec "$real_docker" "${original[@]}"
EOF
chmod 0755 "$fake_bin/docker"
export PATH="$fake_bin:$PATH"

populated_template="$test_root/populated-template.json"
valid_manifest="$test_root/stack-release.json"
jq \
  --arg constructumCommit "$(git -C "$constructum_root" rev-parse HEAD)" \
  --arg windowCommit "$(git -C "$window_root" rev-parse HEAD)" \
  --arg mcpCommit "$(git -C "$mcp_root" rev-parse HEAD)" \
  --arg chainCommit "$(git -C "$chain_root" rev-parse HEAD)" \
  --arg postgresProd "$(env_value SYSTEMA_PROD_POSTGRES_IMAGE)" \
  --arg postgresStaging "$(env_value SYSTEMA_STAGING_POSTGRES_IMAGE)" \
  --arg constructumProd "$(env_value SYSTEMA_PROD_APP_IMAGE)" \
  --arg constructumStaging "$(env_value SYSTEMA_STAGING_APP_IMAGE)" \
  --arg windowProd "$(env_value SYSTEMA_PROD_WINDOW_IMAGE)" \
  --arg windowStaging "$(env_value SYSTEMA_STAGING_WINDOW_IMAGE)" \
  --arg mcpProd "$(env_value SYSTEMA_PROD_MCP_IMAGE)" \
  --arg mcpStaging "$(env_value SYSTEMA_STAGING_MCP_IMAGE)" \
  --arg chainProd "$(env_value SYSTEMA_PROD_CHAIN_IMAGE)" \
  --arg chainStaging "$(env_value SYSTEMA_STAGING_CHAIN_IMAGE)" \
  --arg lawbook "$lawbook_digest" \
  --arg verifier "$verifier_digest" \
  --arg candidate "$candidate_ruleset" \
  --arg opsCommit "$ops_commit" \
  --arg productionCompose "$(sha256sum "$ops_root/systema/compose.production.yml" | cut -d' ' -f1)" \
  --arg productionEnvironment "$(sha256sum "$ops_root/systema/.env.production.example" | cut -d' ' -f1)" \
  --arg productionComposeRunner "$(sha256sum "$ops_root/systema/run-production-compose.sh" | cut -d' ' -f1)" \
  --arg compose "$(sha256sum "$ops_root/systema/compose.yml" | cut -d' ' -f1)" \
  --arg environment "$(sha256sum "$ops_root/systema/.env.example" | cut -d' ' -f1)" \
  --arg standaloneValidator "$(sha256sum "$ops_root/systema/validate-standalone.sh" | cut -d' ' -f1)" \
  --arg manifestSchema "$(sha256sum "$ops_root/systema/stack-release-manifest.schema.json" | cut -d' ' -f1)" \
  --arg manifestValidator "$(sha256sum "$ops_root/systema/validate-stack-release-manifest.sh" | cut -d' ' -f1)" \
  --arg manifestGenerator "$(sha256sum "$ops_root/systema/generate-stack-release-manifest.sh" | cut -d' ' -f1)" \
  --arg migration "$(sha256sum "$ops_root/systema/HOST-PATH-MIGRATION.md" | cut -d' ' -f1)" \
  --arg prodOrigin "$(env_value SYSTEMA_PROD_PUBLIC_ORIGIN)" \
  --arg stagingOrigin "$(env_value SYSTEMA_STAGING_PUBLIC_ORIGIN)" '
  def image($reference):
    ($reference | capture("^(?<repository>.+)@(?<digest>sha256:[0-9a-f]{64})$"));
  .components.constructum.gitCommit = $constructumCommit |
  .components.postgres.gitCommit = $opsCommit |
  .components.window.gitCommit = $windowCommit |
  .components.mcp.gitCommit = $mcpCommit |
  .components.chain.gitCommit = $chainCommit |
  .components.constructum.images.production = image($constructumProd) |
  .components.constructum.images.staging = image($constructumStaging) |
  .components.postgres.images.production = image($postgresProd) |
  .components.postgres.images.staging = image($postgresStaging) |
  .components.window.images.production = image($windowProd) |
  .components.window.images.staging = image($windowStaging) |
  .components.mcp.images.production = image($mcpProd) |
  .components.mcp.images.staging = image($mcpStaging) |
  .components.chain.images.production = image($chainProd) |
  .components.chain.images.staging = image($chainStaging) |
  .lawbook.filesManifestSha256 = $lawbook |
  .lawbook.installPath = ("/opt/systema/lawbooks/" + $lawbook) |
  .verifier.distributionManifestSha256 = $verifier |
  .verifier.installPath = ("/opt/systema/verifiers/" + $verifier) |
  .rulesets.packagedCandidateSha256 = $candidate |
  .ops.gitCommit = $opsCommit |
  .ops.fileHashes.productionComposeSha256 = $productionCompose |
  .ops.fileHashes.productionEnvironmentTemplateSha256 = $productionEnvironment |
  .ops.fileHashes.productionComposeRunnerSha256 = $productionComposeRunner |
  .ops.fileHashes.composeSha256 = $compose |
  .ops.fileHashes.environmentTemplateSha256 = $environment |
  .ops.fileHashes.standaloneValidatorSha256 = $standaloneValidator |
  .ops.fileHashes.manifestSchemaSha256 = $manifestSchema |
  .ops.fileHashes.manifestValidatorSha256 = $manifestValidator |
  .ops.fileHashes.manifestGeneratorSha256 = $manifestGenerator |
  .ops.fileHashes.hostPathMigrationSha256 = $migration |
  .tiers.production.publicOrigin = $prodOrigin |
  .tiers.staging.publicOrigin = $stagingOrigin
' "$template" >"$populated_template"
bash "$generator" --tier both "$populated_template" "$constructum_release" "$production_evidence" \
  "$staging_evidence" >"$valid_manifest"

production_populated_template="$test_root/production-populated-template.json"
production_manifest="$test_root/production-stack-release.json"
jq '
  .scope = "production" |
  del(.components.constructum.images.staging) |
  del(.components.postgres.images.staging) |
  del(.components.window.images.staging) |
  del(.components.mcp.images.staging) |
  del(.components.chain.images.staging) |
  del(.tiers.staging) |
  del(.ops.fileHashes.composeSha256) |
  del(.ops.fileHashes.environmentTemplateSha256) |
  del(.ops.fileHashes.standaloneValidatorSha256)
' "$populated_template" >"$production_populated_template"
bash "$generator" --tier production "$production_populated_template" \
  "$constructum_release" "$production_evidence" >"$production_manifest"

production_env="$test_root/production.env"
write_valid_env "$production_env" "$package_dir/.env.production.example"
if grep -Fq 'SYSTEMA_STAGING_' "$production_env"; then
  echo >&2 "production template contains a staging assignment"
  exit 1
fi

run_validator() {
  local release_manifest=$1 release_env=$2 constructum_source=$3
  shift 3
  bash "$validator" --tier both "$release_manifest" "$release_env" "$constructum_source" \
    "$constructum_release" "$@" "$production_evidence" "$staging_evidence" "$ops_root"
}

run_production_validator() {
  local release_manifest=$1 release_env=$2 constructum_source=$3
  shift 3
  bash "$validator" --tier production "$release_manifest" "$release_env" \
    "$constructum_source" "$constructum_release" "$@" "$production_evidence" "$ops_root"
}

verifier_mutation_number=0
expect_verifier_failure() {
  local description=$1 expected_message=$2 distribution=$3 digest manifest output
  verifier_mutation_number=$((verifier_mutation_number + 1))
  digest=$(sha256sum "$distribution/FILES.sha256" | cut -d' ' -f1)
  manifest="$test_root/verifier-mutation-$verifier_mutation_number.json"
  jq --arg digest "$digest" '
    .verifier.distributionManifestSha256 = $digest |
    .verifier.installPath = ("/opt/systema/verifiers/" + $digest)
  ' "$valid_manifest" >"$manifest"
  if output=$(run_validator "$manifest" "$env_file" "$constructum_root" "$window_root" \
      "$mcp_root" "$chain_root" "$lawbook_root" "$distribution" 2>&1); then
    echo >&2 "expected rejection: $description"
    exit 1
  fi
  grep -F -- "$expected_message" <<<"$output" >/dev/null || {
    echo >&2 "wrong rejection for $description; expected '$expected_message', got: $output"
    exit 1
  }
}

clone_verifier() {
  local name=$1 destination="$test_root/verifier-$1"
  cp -a -- "$verifier_root" "$destination"
  printf '%s\n' "$destination"
}

jq -e . "$package_dir/stack-release-manifest.schema.json" >/dev/null
bash "$validator" --structural "$template" >/dev/null
bash "$validator" --structural "$production_template" >/dev/null
bash "$validator" --structural "$valid_manifest" >/dev/null
bash "$validator" --structural "$production_manifest" >/dev/null
jq -e --arg releaseId "$constructum_release_id" \
  --arg imageSource "$constructum_image_source" \
  --arg revision "$(git -C "$constructum_root" rev-parse HEAD)" '
  .components.constructum.gitCommit == $revision and
  .components.constructum.release == {
    releaseId: $releaseId,
    imageSourceManifestSha256: $imageSource
  }
' "$valid_manifest" >/dev/null
run_validator "$valid_manifest" "$env_file" "$constructum_root" "$window_root" \
  "$mcp_root" "$chain_root" "$lawbook_root" "$verifier_root" >/dev/null
jq -e --arg productionLegacy "$active_ruleset" --arg candidate "$candidate_ruleset" \
  --arg stagingOnly "$staging_ruleset" '
  .schema == "systema.stack-release.v2" and
  .scope == "production" and
  (.tiers | has("staging") | not) and
  all(.components[]; .images | has("staging") | not) and
  .rulesets.requiredRetainedSha256 == ([$productionLegacy, $candidate] | sort) and
  (.rulesets.requiredRetainedSha256 | index($stagingOnly) == null)
' "$production_manifest" >/dev/null

docker_call_log="$fake_bin/docker-calls.log"
: >"$docker_call_log"
run_production_validator "$production_manifest" "$production_env" "$constructum_root" \
  "$window_root" "$mcp_root" "$chain_root" "$lawbook_root" "$verifier_root" >/dev/null
for reference in "$production_constructum_image" "$production_postgres_image" \
    "$production_window_image" "$production_mcp_image" "$production_chain_image"; do
  grep -F -- "image inspect -- $reference" "$docker_call_log" >/dev/null || {
    echo >&2 "production validation did not inspect production image: $reference"
    exit 1
  }
done
for reference in "$staging_constructum_image" "$staging_postgres_image" \
    "$staging_window_image" "$staging_mcp_image" "$staging_chain_image"; do
  if grep -F -- "image inspect -- $reference" "$docker_call_log" >/dev/null; then
    echo >&2 "production validation inspected a staging image: $reference"
    exit 1
  fi
done

dual_production_render="$test_root/dual-production-compose.json"
closed_production_render="$test_root/closed-production-compose.json"
docker compose --env-file "$env_file" --profile production \
  -f "$ops_root/systema/compose.yml" config --format json >"$dual_production_render"
bash "$ops_root/systema/run-production-compose.sh" "$production_env" \
  config --format json >"$closed_production_render"
jq -S . "$dual_production_render" >"$dual_production_render.sorted"
jq -S . "$closed_production_render" >"$closed_production_render.sorted"
cmp -s -- "$dual_production_render.sorted" "$closed_production_render.sorted" || {
  echo >&2 "closed production Compose projection differs from the dual-tier production model"
  diff -u -- "$dual_production_render.sorted" "$closed_production_render.sorted" >&2 || true
  exit 1
}
ambient_production_render="$test_root/ambient-production-compose.json"
SYSTEMA_PROD_PUBLIC_ORIGIN=https://ambient-override.systema.test \
COMPOSE_PROJECT_NAME=ambient-override \
  bash "$ops_root/systema/run-production-compose.sh" "$production_env" \
    config --format json >"$ambient_production_render"
jq -S . "$ambient_production_render" >"$ambient_production_render.sorted"
cmp -s -- "$closed_production_render.sorted" "$ambient_production_render.sorted" || {
  echo >&2 "ambient Compose or production values overrode the reviewed environment"
  exit 1
}
if grep -Fq 'SYSTEMA_STAGING_' "$ops_root/systema/compose.production.yml" \
    "$ops_root/systema/.env.production.example"; then
  echo >&2 "production-only packaged inputs contain staging interpolation"
  exit 1
fi

production_lawbook_root="$test_root/production-lawbook"
mkdir -p "$production_lawbook_root"
cp "$lawbook_root/LAWS.md" "$lawbook_root/SYSTEMA-CONSTRUCTUM-ORIENTATION.md" \
  "$production_lawbook_root/"
make_distribution "$production_lawbook_root"
production_lawbook_digest=$(sha256sum "$production_lawbook_root/FILES.sha256" | cut -d' ' -f1)
production_without_staging_law="$test_root/production-without-staging-law.json"
jq --arg digest "$production_lawbook_digest" '
  .lawbook.filesManifestSha256 = $digest |
  .lawbook.installPath = ("/opt/systema/lawbooks/" + $digest)
' "$production_manifest" >"$production_without_staging_law"
production_without_staging_law_env="$test_root/production-without-staging-law.env"
sed -E "s|^SYSTEMA_LAWBOOK_DIR=.*$|SYSTEMA_LAWBOOK_DIR=/opt/systema/lawbooks/$production_lawbook_digest|" \
  "$production_env" >"$production_without_staging_law_env"
chmod 0600 "$production_without_staging_law_env"
run_production_validator "$production_without_staging_law" \
  "$production_without_staging_law_env" "$constructum_root" "$window_root" "$mcp_root" \
  "$chain_root" "$production_lawbook_root" "$verifier_root" >/dev/null

expect_failure "production runner profile override" \
  bash "$ops_root/systema/run-production-compose.sh" "$production_env" \
  config --profile staging
expect_failure "production runner explicit staging service" \
  bash "$ops_root/systema/run-production-compose.sh" "$production_env" \
  config systema-app-test
expect_failure "production runner given a dual-tier environment" \
  bash "$ops_root/systema/run-production-compose.sh" "$env_file" config --quiet
expect_failure "production runner given an ambient Docker host" \
  env DOCKER_HOST=tcp://attacker.invalid:2375 \
    bash "$ops_root/systema/run-production-compose.sh" "$production_env" config --quiet

planted_secret="SYSTEMA_PLANTED_SECRET_$(token malformed-environment-secret)"
malformed_production_env="$test_root/malformed-production.env"
{
  printf ' SYSTEMA_PROD_JWT_SECRET=%s\n' "$planted_secret"
  grep -v '^SYSTEMA_PROD_JWT_SECRET=' "$production_env"
} >"$malformed_production_env"
chmod 0600 "$malformed_production_env"
if malformed_output=$(bash "$ops_root/systema/run-production-compose.sh" \
    "$malformed_production_env" config --quiet 2>&1); then
  echo >&2 "production runner accepted a malformed secret assignment"
  exit 1
fi
if grep -Fq -- "$planted_secret" <<<"$malformed_output"; then
  echo >&2 "production runner disclosed a malformed secret assignment"
  exit 1
fi

control_secret="SYSTEMA_CONTROL_SECRET_$(token compose-control-secret)"
controlled_production_env="$test_root/controlled-production.env"
cp -- "$production_env" "$controlled_production_env"
printf 'COMPOSE_PROJECT_NAME=%s\n' "$control_secret" >>"$controlled_production_env"
chmod 0600 "$controlled_production_env"
if controlled_output=$(bash "$ops_root/systema/run-production-compose.sh" \
    "$controlled_production_env" config --quiet 2>&1); then
  echo >&2 "production runner accepted an environment-level Compose control"
  exit 1
fi
if grep -Fq -- "$control_secret" <<<"$controlled_output"; then
  echo >&2 "production runner disclosed an environment-level Compose control value"
  exit 1
fi

missing_key_production_env="$test_root/missing-key-production.env"
grep -v '^SYSTEMA_PROD_WORLD_SESSION_SECRET=' "$production_env" \
  >"$missing_key_production_env"
chmod 0600 "$missing_key_production_env"
expect_failure "production environment missing a closed-roster key" \
  bash "$ops_root/systema/run-production-compose.sh" "$missing_key_production_env" config --quiet

expect_failure "production manifest validated as both" bash "$validator" --tier both \
  "$production_manifest" "$production_env" "$constructum_root" "$constructum_release" \
  "$window_root" "$mcp_root" "$chain_root" "$lawbook_root" "$verifier_root" \
  "$production_evidence" "$staging_evidence" "$ops_root"
expect_failure "both manifest validated as production" bash "$validator" --tier production \
  "$valid_manifest" "$production_env" "$constructum_root" "$constructum_release" \
  "$window_root" "$mcp_root" "$chain_root" "$lawbook_root" "$verifier_root" \
  "$production_evidence" "$ops_root"

mutant="$test_root/production-with-one-staging-image.json"
jq '.components.window.images.staging = .components.window.images.production' \
  "$production_manifest" >"$mutant"
expect_failure "partial staging image in production scope" bash "$validator" --structural "$mutant"

mutant="$test_root/both-with-one-missing-staging-image.json"
jq 'del(.components.window.images.staging)' "$valid_manifest" >"$mutant"
expect_failure "partial staging image in both scope" bash "$validator" --structural "$mutant"

mutant="$test_root/production-with-staging-tier.json"
jq --slurpfile both "$valid_manifest" '.tiers.staging = $both[0].tiers.staging' \
  "$production_manifest" >"$mutant"
expect_failure "staging tier supplied in production scope" bash "$validator" --structural "$mutant"

mutant="$test_root/both-without-staging-tier.json"
jq 'del(.tiers.staging)' "$valid_manifest" >"$mutant"
expect_failure "staging tier absent in both scope" bash "$validator" --structural "$mutant"

mutant="$test_root/production-with-dual-ops-input.json"
jq --slurpfile both "$valid_manifest" \
  '.ops.fileHashes.composeSha256 = $both[0].ops.fileHashes.composeSha256' \
  "$production_manifest" >"$mutant"
expect_failure "dual-tier ops input supplied in production scope" \
  bash "$validator" --structural "$mutant"

mutant="$test_root/both-without-dual-ops-input.json"
jq 'del(.ops.fileHashes.standaloneValidatorSha256)' "$valid_manifest" >"$mutant"
expect_failure "dual-tier ops input absent in both scope" \
  bash "$validator" --structural "$mutant"

expect_failure "production generator given staging evidence" bash "$generator" \
  --tier production "$production_populated_template" "$constructum_release" \
  "$production_evidence" "$staging_evidence"
expect_failure "both generator missing staging evidence" bash "$generator" \
  --tier both "$populated_template" "$constructum_release" "$production_evidence"

verifier_mutant=$(clone_verifier missing-lf)
truncate -s -1 "$verifier_mutant/FILES.sha256"
expect_verifier_failure "verifier manifest without final LF" \
  "verifier FILES.sha256 must end with LF" "$verifier_mutant"

verifier_mutant=$(clone_verifier unsorted)
tac "$verifier_mutant/FILES.sha256" >"$verifier_mutant/FILES.sha256.next"
mv -- "$verifier_mutant/FILES.sha256.next" "$verifier_mutant/FILES.sha256"
expect_verifier_failure "unsorted verifier manifest" \
  "verifier FILES.sha256 paths are not byte-sorted and unique" "$verifier_mutant"

verifier_mutant=$(clone_verifier duplicate)
{
  head -n 1 "$verifier_mutant/FILES.sha256"
  cat "$verifier_mutant/FILES.sha256"
} >"$verifier_mutant/FILES.sha256.next"
mv -- "$verifier_mutant/FILES.sha256.next" "$verifier_mutant/FILES.sha256"
expect_verifier_failure "duplicate verifier manifest path" \
  "verifier FILES.sha256 repeats" "$verifier_mutant"

verifier_mutant=$(clone_verifier self-listed)
{
  printf '%s  FILES.sha256\n' "$(token verifier-self-entry)"
  cat "$verifier_mutant/FILES.sha256"
} >"$verifier_mutant/FILES.sha256.next"
mv -- "$verifier_mutant/FILES.sha256.next" "$verifier_mutant/FILES.sha256"
expect_verifier_failure "self-listed verifier manifest" \
  "verifier FILES.sha256 contains an unsafe path: FILES.sha256" "$verifier_mutant"

verifier_mutant=$(clone_verifier unlisted-file)
printf '%s\n' unlisted >"$verifier_mutant/unlisted.txt"
expect_verifier_failure "non-exhaustive verifier manifest" \
  "verifier FILES.sha256 is not an exhaustive file inventory" "$verifier_mutant"

verifier_mutant=$(clone_verifier byte-drift)
printf '%s\n' tampered >>"$verifier_mutant/verify.ts"
expect_verifier_failure "verifier output byte drift" \
  "verifier distribution bytes do not match FILES.sha256" "$verifier_mutant"

verifier_mutant=$(clone_verifier mode-drift)
chmod 0600 "$verifier_mutant/verify.ts"
expect_verifier_failure "verifier output mode drift" \
  "verifier output mode differs from provenance: verify.ts" "$verifier_mutant"

verifier_mutant=$(clone_verifier provenance-hash)
jq --arg wrong "$(token wrong-output-hash)" \
  '.outputs["verify.ts"].sha256 = $wrong' "$verifier_mutant/SOURCES.json" \
  >"$verifier_mutant/SOURCES.json.next"
mv -- "$verifier_mutant/SOURCES.json.next" "$verifier_mutant/SOURCES.json"
chmod 0644 "$verifier_mutant/SOURCES.json"
make_distribution "$verifier_mutant"
chmod 0644 "$verifier_mutant/FILES.sha256"
expect_verifier_failure "false verifier output provenance" \
  "verifier output bytes differ from provenance: verify.ts" "$verifier_mutant"

verifier_mutant=$(clone_verifier provenance-roster)
jq --arg ghost "$(token ghost-output)" '
  .outputs["ghost.ts"] = {mode:"0644", sha256:$ghost} |
  .generatedFileCount += 1
' "$verifier_mutant/SOURCES.json" >"$verifier_mutant/SOURCES.json.next"
mv -- "$verifier_mutant/SOURCES.json.next" "$verifier_mutant/SOURCES.json"
chmod 0644 "$verifier_mutant/SOURCES.json"
make_distribution "$verifier_mutant"
chmod 0644 "$verifier_mutant/FILES.sha256"
expect_verifier_failure "non-exhaustive verifier provenance roster" \
  "verifier provenance output roster is not exhaustive" "$verifier_mutant"

verifier_mutant=$(clone_verifier legacy-provenance)
jq '.schema = "systema.verify-package-sources.v2"' "$verifier_mutant/SOURCES.json" \
  >"$verifier_mutant/SOURCES.json.next"
mv -- "$verifier_mutant/SOURCES.json.next" "$verifier_mutant/SOURCES.json"
chmod 0644 "$verifier_mutant/SOURCES.json"
make_distribution "$verifier_mutant"
chmod 0644 "$verifier_mutant/FILES.sha256"
expect_verifier_failure "legacy verifier provenance schema" \
  "verifier provenance is not the closed generated v3 candidate schema" "$verifier_mutant"

verifier_mutant=$(clone_verifier inner-digest)
jq --arg wrong "$(token wrong-inner-distribution)" '.distributionDigest = $wrong' \
  "$verifier_mutant/SOURCES.json" >"$verifier_mutant/SOURCES.json.next"
mv -- "$verifier_mutant/SOURCES.json.next" "$verifier_mutant/SOURCES.json"
chmod 0644 "$verifier_mutant/SOURCES.json"
make_distribution "$verifier_mutant"
chmod 0644 "$verifier_mutant/FILES.sha256"
expect_verifier_failure "false verifier inner distribution digest" \
  "verifier provenance distribution digest does not reproduce" "$verifier_mutant"

verifier_mutant=$(clone_verifier wrong-generator)
jq --arg wrong "$(token wrong-verifier-generator)" '.generatorSha256 = $wrong' \
  "$verifier_mutant/SOURCES.json" >"$verifier_mutant/SOURCES.json.next"
mv -- "$verifier_mutant/SOURCES.json.next" "$verifier_mutant/SOURCES.json"
chmod 0644 "$verifier_mutant/SOURCES.json"
make_distribution "$verifier_mutant"
chmod 0644 "$verifier_mutant/FILES.sha256"
expect_verifier_failure "verifier provenance names a different generator" \
  "verifier provenance is not the closed generated v3 candidate schema" "$verifier_mutant"

expect_failure "all-zero example used as release evidence" run_validator \
  "$template" "$env_file" "$constructum_root" "$window_root" "$mcp_root" \
  "$chain_root" "$lawbook_root" "$verifier_root"

mutant="$test_root/missing-constructum-release.json"
jq 'del(.components.constructum.release)' "$valid_manifest" >"$mutant"
expect_failure "missing Constructum sealed-release identity" \
  bash "$validator" --structural "$mutant"

mutant="$test_root/different-constructum-release-id.json"
jq --arg wrong "$(token wrong-release-id)" \
  '.components.constructum.release.releaseId = $wrong' "$valid_manifest" >"$mutant"
expect_failure "manifest release id differs from verified sealed release" run_validator \
  "$mutant" "$env_file" "$constructum_root" "$window_root" "$mcp_root" \
  "$chain_root" "$lawbook_root" "$verifier_root"

mutant="$test_root/different-image-source-id.json"
jq --arg wrong "$(token wrong-image-source-id)" \
  '.components.constructum.release.imageSourceManifestSha256 = $wrong' \
  "$valid_manifest" >"$mutant"
expect_failure "manifest image-source id differs from verified sealed release" run_validator \
  "$mutant" "$env_file" "$constructum_root" "$window_root" "$mcp_root" \
  "$chain_root" "$lawbook_root" "$verifier_root"

tampered_release="$test_root/tampered-constructum-release"
cp -a "$constructum_release" "$tampered_release"
printf '%s\n' tampered >>"$tampered_release/component.txt"
expect_failure "generator refuses a tampered sealed Constructum release" \
  bash "$generator" --tier both "$populated_template" "$tampered_release" \
  "$production_evidence" "$staging_evidence"

unreadable_release="$test_root/unnormalized-constructum-release"
cp -a "$constructum_release" "$unreadable_release"
chmod 0600 "$unreadable_release/component.txt"
expect_failure "generator refuses old owner-only sealed-release modes" \
  bash "$generator" --tier both "$populated_template" "$unreadable_release" \
  "$production_evidence" "$staging_evidence"

divergent_release="$test_root/self-consistent-divergent-release"
cp -a "$constructum_release" "$divergent_release"
printf '%s\n' 'self-consistent but not committed' >"$divergent_release/component.txt"
(
  cd "$divergent_release"
  sha256sum -- component.txt package-lock.json rulesets/index.json \
    >RELEASE.runtime.sha256
  find -P component.txt package-lock.json rulesets -type f -print0 |
    LC_ALL=C sort -z | xargs -0r sha256sum -- >RELEASE.image-source.sha256
  find -P . -xdev -type f ! -path './RELEASE.sha256' ! -path './.release-id' \
    -printf '%P\0' | LC_ALL=C sort -z | xargs -0r sha256sum -- >RELEASE.sha256
  sha256sum RELEASE.sha256 | cut -d' ' -f1 >.release-id
)
divergent_manifest="$test_root/self-consistent-divergent-manifest.json"
bash "$generator" --tier both "$populated_template" "$divergent_release" \
  "$production_evidence" "$staging_evidence" >"$divergent_manifest"
expect_failure "self-consistent release bytes differ from the claimed source commit" \
  bash "$validator" --tier both "$divergent_manifest" "$env_file" "$constructum_root" \
  "$divergent_release" "$window_root" "$mcp_root" "$chain_root" "$lawbook_root" \
  "$verifier_root" "$production_evidence" "$staging_evidence" "$ops_root"

inspection_backup="$test_root/image-inspections.original.json"
cp "$image_inspections" "$inspection_backup"
inspection_mutant="$test_root/image-inspections.mutant.json"

jq --arg reference "$production_constructum_image" \
  --arg wrong "$staging_constructum_image" \
  '.[$reference].RepoDigests = [$wrong]' "$inspection_backup" >"$inspection_mutant"
mv "$inspection_mutant" "$image_inspections"
expect_failure "image inspection lacks the exact repository digest" run_validator \
  "$valid_manifest" "$env_file" "$constructum_root" "$window_root" "$mcp_root" \
  "$chain_root" "$lawbook_root" "$verifier_root"

jq --arg reference "$production_constructum_image" --arg wrong "$(token wrong-revision)" \
  '.[$reference].Config.Labels["org.opencontainers.image.revision"] = $wrong[0:40]' \
  "$inspection_backup" >"$inspection_mutant"
mv "$inspection_mutant" "$image_inspections"
expect_failure "immutable image revision label differs from Constructum commit" run_validator \
  "$valid_manifest" "$env_file" "$constructum_root" "$window_root" "$mcp_root" \
  "$chain_root" "$lawbook_root" "$verifier_root"

jq --arg reference "$production_constructum_image" --arg wrong "$(token wrong-image-release)" \
  '.[$reference].Config.Labels["org.systema.release.id"] = $wrong' \
  "$inspection_backup" >"$inspection_mutant"
mv "$inspection_mutant" "$image_inspections"
expect_failure "immutable image release label differs from sealed release" run_validator \
  "$valid_manifest" "$env_file" "$constructum_root" "$window_root" "$mcp_root" \
  "$chain_root" "$lawbook_root" "$verifier_root"

jq --arg reference "$staging_constructum_image" --arg wrong "$(token wrong-image-source)" \
  '.[$reference].Config.Labels["org.systema.image-source-manifest"] = $wrong' \
  "$inspection_backup" >"$inspection_mutant"
mv "$inspection_mutant" "$image_inspections"
expect_failure "immutable image source label differs from sealed release" run_validator \
  "$valid_manifest" "$env_file" "$constructum_root" "$window_root" "$mcp_root" \
  "$chain_root" "$lawbook_root" "$verifier_root"

jq --arg reference "$production_window_image" --arg wrong "$(token wrong-window-revision)" \
  '.[$reference].Config.Labels["org.opencontainers.image.revision"] = $wrong[0:40]' \
  "$inspection_backup" >"$inspection_mutant"
mv "$inspection_mutant" "$image_inspections"
expect_failure "Window image revision differs from its source commit" run_validator \
  "$valid_manifest" "$env_file" "$constructum_root" "$window_root" "$mcp_root" \
  "$chain_root" "$lawbook_root" "$verifier_root"

jq --arg reference "$production_window_image" \
  'del(.[$reference].Config.Labels["org.systema.first-party-license.expression"])' \
  "$inspection_backup" >"$inspection_mutant"
mv "$inspection_mutant" "$image_inspections"
expect_failure "component image omits its scoped first-party license expression" run_validator \
  "$valid_manifest" "$env_file" "$constructum_root" "$window_root" "$mcp_root" \
  "$chain_root" "$lawbook_root" "$verifier_root"

jq --arg reference "$staging_chain_image" \
  '.[$reference].Config.Labels["org.opencontainers.image.licenses"] = "MIT"' \
  "$inspection_backup" >"$inspection_mutant"
mv "$inspection_mutant" "$image_inspections"
expect_failure "aggregate component image makes a whole-image MIT claim" run_validator \
  "$valid_manifest" "$env_file" "$constructum_root" "$window_root" "$mcp_root" \
  "$chain_root" "$lawbook_root" "$verifier_root"

jq --arg reference "$production_constructum_image" \
  'del(.[$reference].Config.Labels["org.systema.third-party-compliance.path"])' \
  "$inspection_backup" >"$inspection_mutant"
mv "$inspection_mutant" "$image_inspections"
expect_failure "Constructum image omits its third-party compliance path" run_validator \
  "$valid_manifest" "$env_file" "$constructum_root" "$window_root" "$mcp_root" \
  "$chain_root" "$lawbook_root" "$verifier_root"

jq --arg reference "$production_postgres_image" --arg wrong "$(token wrong-postgres-init)" \
  '.[$reference].Config.Labels["org.systema.postgres-init.sha256"] = $wrong' \
  "$inspection_backup" >"$inspection_mutant"
mv "$inspection_mutant" "$image_inspections"
expect_failure "PostgreSQL image initializer differs from the ops commit" run_validator \
  "$valid_manifest" "$env_file" "$constructum_root" "$window_root" "$mcp_root" \
  "$chain_root" "$lawbook_root" "$verifier_root"

jq --arg reference "$production_postgres_image" \
  'del(.[$reference].Config.Labels["org.systema.first-party-license.scope"])' \
  "$inspection_backup" >"$inspection_mutant"
mv "$inspection_mutant" "$image_inspections"
expect_failure "PostgreSQL image omits its scoped first-party license label" run_validator \
  "$valid_manifest" "$env_file" "$constructum_root" "$window_root" "$mcp_root" \
  "$chain_root" "$lawbook_root" "$verifier_root"

jq --arg reference "$production_postgres_image" \
  '.[$reference].Config.Labels["org.opencontainers.image.licenses"] = "MIT"' \
  "$inspection_backup" >"$inspection_mutant"
mv "$inspection_mutant" "$image_inspections"
expect_failure "PostgreSQL aggregate image makes a whole-image MIT claim" run_validator \
  "$valid_manifest" "$env_file" "$constructum_root" "$window_root" "$mcp_root" \
  "$chain_root" "$lawbook_root" "$verifier_root"

jq --arg reference "$staging_chain_image" 'del(.[$reference])' \
  "$inspection_backup" >"$inspection_mutant"
mv "$inspection_mutant" "$image_inspections"
expect_failure "Chain image digest is absent from the local engine" run_validator \
  "$valid_manifest" "$env_file" "$constructum_root" "$window_root" "$mcp_root" \
  "$chain_root" "$lawbook_root" "$verifier_root"
cp "$inspection_backup" "$image_inspections"

mv "$verifier_root/rulesets/$candidate_ruleset/manifest.json" \
  "$verifier_root/rulesets/$candidate_ruleset/manifest.missing"
make_verifier_distribution "$verifier_root" "$candidate_ruleset"
missing_candidate_digest=$(sha256sum "$verifier_root/FILES.sha256" | cut -d' ' -f1)
mutant="$test_root/verifier-missing-candidate.json"
jq --arg digest "$missing_candidate_digest" '
  .verifier.distributionManifestSha256 = $digest |
  .verifier.installPath = ("/opt/systema/verifiers/" + $digest)
' "$valid_manifest" >"$mutant"
expect_failure "verifier missing the selected candidate ruleset" run_validator \
  "$mutant" "$env_file" "$constructum_root" "$window_root" "$mcp_root" \
  "$chain_root" "$lawbook_root" "$verifier_root"
mv "$verifier_root/rulesets/$candidate_ruleset/manifest.missing" \
  "$verifier_root/rulesets/$candidate_ruleset/manifest.json"
make_verifier_distribution "$verifier_root" "$candidate_ruleset"

mutant="$test_root/mutable-image.json"
jq '.components.window.images.production.repository = "registry.local/systema/window:latest"' \
  "$valid_manifest" >"$mutant"
expect_failure "tag-qualified mutable image" bash "$validator" --structural "$mutant"

mutant="$test_root/malformed-image-digest.json"
jq '.components.mcp.images.staging.digest = "sha256:abcd"' "$valid_manifest" >"$mutant"
expect_failure "malformed image digest" bash "$validator" --structural "$mutant"

mutant="$test_root/missing-component.json"
jq 'del(.components.mcp)' "$valid_manifest" >"$mutant"
expect_failure "missing MCP identity" bash "$validator" --structural "$mutant"

mutant="$test_root/missing-postgres-component.json"
jq 'del(.components.postgres)' "$valid_manifest" >"$mutant"
expect_failure "missing PostgreSQL image identity" bash "$validator" --structural "$mutant"

mutant="$test_root/postgres-wrong-ops-commit.json"
jq --arg wrong "$(token wrong-postgres-ops-commit)" \
  '.components.postgres.gitCommit = $wrong[0:40]' "$valid_manifest" >"$mutant"
expect_failure "PostgreSQL source differs from ops commit" \
  bash "$validator" --structural "$mutant"

mutant="$test_root/malformed-commit.json"
jq '.components.chain.gitCommit = "abcdef"' "$valid_manifest" >"$mutant"
expect_failure "malformed component commit" bash "$validator" --structural "$mutant"

mutant="$test_root/mutable-verifier.json"
jq '.verifier.installPath = "/opt/systema/verifiers/current"' "$valid_manifest" >"$mutant"
expect_failure "mutable verifier selector" bash "$validator" --structural "$mutant"

mutant="$test_root/development-lawbook.json"
jq '.lawbook.installPath = "/srv/workspaces/shared/lawbook"' "$valid_manifest" >"$mutant"
expect_failure "development lawbook path" bash "$validator" --structural "$mutant"

mutant="$test_root/mixed-tier.json"
jq '.tiers.production.environment = "staging"' "$valid_manifest" >"$mutant"
expect_failure "production/staging identity mix" bash "$validator" --structural "$mutant"

mutant="$test_root/swapped-image.json"
jq '.components.window.images.production = .components.window.images.staging' \
  "$valid_manifest" >"$mutant"
expect_failure "production image replaced by staging identity" run_validator \
  "$mutant" "$env_file" "$constructum_root" "$window_root" "$mcp_root" \
  "$chain_root" "$lawbook_root" "$verifier_root"

mutant="$test_root/wrong-ops-bytes.json"
jq --arg wrong "$(token wrong-ops-compose)" '.ops.fileHashes.composeSha256 = $wrong' \
  "$valid_manifest" >"$mutant"
expect_failure "ops topology hash mismatch" run_validator \
  "$mutant" "$env_file" "$constructum_root" "$window_root" "$mcp_root" \
  "$chain_root" "$lawbook_root" "$verifier_root"

mutant="$test_root/wrong-production-compose-bytes.json"
jq --arg wrong "$(token wrong-production-compose)" \
  '.ops.fileHashes.productionComposeSha256 = $wrong' \
  "$production_manifest" >"$mutant"
expect_failure "production Compose hash mismatch" run_production_validator \
  "$mutant" "$production_env" "$constructum_root" "$window_root" "$mcp_root" \
  "$chain_root" "$lawbook_root" "$verifier_root"

mutant="$test_root/missing-ruleset.json"
jq --arg missing "$(token missing-ruleset)" '
  .tiers.staging.rulesetAuthorization.legacyFallbackSha256 = $missing |
  .tiers.staging.rulesetAuthorization.nextCommand.rulesetSha256 = $missing |
  .rulesets.requiredRetainedSha256 =
    ([.rulesets.requiredRetainedSha256[], $missing] | unique | sort)
' \
  "$valid_manifest" >"$mutant"
expect_failure "record-authorized ruleset absent from Constructum" run_validator \
  "$mutant" "$env_file" "$constructum_root" "$window_root" "$mcp_root" \
  "$chain_root" "$lawbook_root" "$verifier_root"

mutant="$test_root/old-tier-label.json"
jq '.tiers.production.ruleset = "active"' "$valid_manifest" >"$mutant"
expect_failure "legacy tier label substituted for record authorization" \
  bash "$validator" --structural "$mutant"

mutant="$test_root/changed-next-command.json"
jq '
  .tiers.production.rulesetAuthorization.nextCommand.rulesetSha256 =
    .tiers.production.rulesetAuthorization.legacyFallbackSha256 |
  .rulesets.requiredRetainedSha256 =
    ([.rulesets.packagedCandidateSha256,
      .tiers.production.rulesetAuthorization.legacyFallbackSha256,
      .tiers.production.rulesetAuthorization.nextCommand.rulesetSha256,
      .tiers.staging.rulesetAuthorization.legacyFallbackSha256,
      .tiers.staging.rulesetAuthorization.nextCommand.rulesetSha256] |
      unique | sort)
' "$valid_manifest" >"$mutant"
expect_failure "manifest selector differs from content-bound evidence" run_validator \
  "$mutant" "$env_file" "$constructum_root" "$window_root" "$mcp_root" \
  "$chain_root" "$lawbook_root" "$verifier_root"

mutant="$test_root/legacy-source-with-recorded-policy.json"
jq '.tiers.production.rulesetAuthorization.nextCommand.source = "legacy-fallback"' \
  "$valid_manifest" >"$mutant"
expect_failure "legacy fallback source with a recorded policy cut" \
  bash "$validator" --structural "$mutant"

mutant_evidence="$test_root/mutated-production-evidence.json"
jq '.recordCut.head.hash = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"' \
  "$production_evidence" >"$mutant_evidence"
expect_failure "evidence bytes differ from their manifest commitment" \
  bash "$validator" --tier both "$valid_manifest" "$env_file" "$constructum_root" \
  "$constructum_release" "$window_root" "$mcp_root" "$chain_root" "$lawbook_root" "$verifier_root" \
  "$mutant_evidence" "$staging_evidence" "$ops_root"

mutant_evidence_digest=$(sha256sum "$mutant_evidence" | cut -d' ' -f1)
mutant="$test_root/mutated-cut-and-commitment.json"
jq --arg digest "$mutant_evidence_digest" \
  '.tiers.production.rulesetAuthorization.evidenceSha256 = $digest' \
  "$valid_manifest" >"$mutant"
expect_failure "committed evidence cut differs from declared folded record cut" \
  bash "$validator" --tier both "$mutant" "$env_file" "$constructum_root" "$constructum_release" \
  "$window_root" "$mcp_root" "$chain_root" "$lawbook_root" "$verifier_root" \
  "$mutant_evidence" "$staging_evidence" "$ops_root"

extra_evidence="$test_root/extra-field-evidence.json"
jq '.operatorAssertion = true' "$production_evidence" >"$extra_evidence"
extra_evidence_digest=$(sha256sum "$extra_evidence" | cut -d' ' -f1)
mutant="$test_root/extra-evidence-field.json"
jq --arg digest "$extra_evidence_digest" \
  '.tiers.production.rulesetAuthorization.evidenceSha256 = $digest' \
  "$valid_manifest" >"$mutant"
expect_failure "unrecognized verifier evidence field" \
  bash "$validator" --tier both "$mutant" "$env_file" "$constructum_root" "$constructum_release" \
  "$window_root" "$mcp_root" "$chain_root" "$lawbook_root" "$verifier_root" \
  "$extra_evidence" "$staging_evidence" "$ops_root"

malformed_evidence="$test_root/malformed-policy-source-evidence.json"
jq '
  .rulesetAuthorization.active.source = "legacy-fallback" |
  .rulesetAuthorization.firstPolicySeq = null
' "$production_evidence" >"$malformed_evidence"
expect_failure "generator refuses a fallback source with the wrong ruleset" \
  bash "$generator" --tier both "$populated_template" "$constructum_release" "$malformed_evidence" \
  "$staging_evidence"

multi_evidence="$test_root/multiple-evidence-documents.json"
cp "$production_evidence" "$multi_evidence"
printf '\n' >>"$multi_evidence"
printf '%s\n' '{}' >>"$multi_evidence"
expect_failure "generator refuses multiple JSON evidence documents" \
  bash "$generator" --tier both "$populated_template" "$constructum_release" "$multi_evidence" \
  "$staging_evidence"

printf '%s\n' dirty >"$window_root/untracked"
expect_failure "dirty component source" run_validator \
  "$valid_manifest" "$env_file" "$constructum_root" "$window_root" "$mcp_root" \
  "$chain_root" "$lawbook_root" "$verifier_root"
rm -f -- "$window_root/untracked"

printf '%s\n' tampered >>"$verifier_root/verify.ts"
expect_failure "verifier bytes differ from FILES manifest" run_validator \
  "$valid_manifest" "$env_file" "$constructum_root" "$window_root" "$mcp_root" \
  "$chain_root" "$lawbook_root" "$verifier_root"

echo "Systema stack release manifest tests: OK"

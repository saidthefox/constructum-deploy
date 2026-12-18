#!/usr/bin/env bash
# Validate a cross-stack candidate from local, immutable inputs. This command
# never pulls, pushes, signs, deploys, changes a selector, or starts a service.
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

resolve_directory() {
  local input=${1:?directory is required} resolved
  reject_symlink_components "$input" || return
  resolved=$(realpath -e -- "$input") || refuse "directory is missing: $input" || return
  [[ -d "$resolved" && ! -L "$resolved" ]] \
    || refuse "path is not a real directory: $input" || return
  printf '%s\n' "$resolved"
}

release_manifest_digest() {
  local root=${1:?release root is required} path=${2:?manifest path is required} target
  if [[ -L "$root/$path" ]]; then
    target=$(readlink -- "$root/$path") || return 1
    printf '%s\0%s' 'systema.release.symlink.v1' "$target" | sha256sum | awk '{print $1}'
  elif [[ -f "$root/$path" ]]; then
    sha256sum -- "$root/$path" | awk '{print $1}'
  else
    return 1
  fi
}

verify_release_manifest() (
  local root=${1:?release root is required}
  local manifest_name=${2:?manifest name is required}
  local exhaustive=${3:-0}
  local manifest="$root/$manifest_name" line path marker expected actual target link_text
  local workspace listed inventory unsupported
  local -A seen=()

  [[ -f "$manifest" && ! -L "$manifest" ]] \
    || refuse "Constructum release manifest is missing or linked: $manifest_name" || return
  workspace=$(mktemp -d) || refuse "cannot create release-verification workspace" || return
  trap 'rm -rf -- "$workspace"' EXIT
  listed="$workspace/listed"
  : >"$listed"

  while IFS= read -r line || [[ -n "$line" ]]; do
    [[ "$line" =~ ^[0-9a-f]{64}\ [\ \*].+ ]] \
      || refuse "Constructum release has a malformed $manifest_name entry" || return
    expected=${line:0:64}
    marker=${line:65:1}
    path=${line:66}
    case "$path" in
      /*|.|..|./*|../*|*/../*|*/..|"$manifest_name")
        refuse "Constructum release has an unsafe $manifest_name path: $path"
        return
        ;;
    esac
    [[ "$path" != *$'\r'* && "$path" != *$'\n'* && "$path" != *'\\'* ]] \
      || refuse "Constructum release has an unsupported $manifest_name filename" || return
    [[ -z "${seen[$path]+x}" ]] \
      || refuse "Constructum release repeats a $manifest_name path: $path" || return
    seen[$path]=1
    target=$(realpath -e -- "$root/$path") \
      || refuse "Constructum release manifest path is missing: $path" || return
    [[ "$target" == "$root/"* ]] \
      || refuse "Constructum release manifest path escapes its root: $path" || return
    if [[ "$marker" == '*' ]]; then
      [[ -L "$root/$path" ]] \
        || refuse "Constructum release expected a symbolic link: $path" || return
      link_text=$(readlink -- "$root/$path") \
        || refuse "Constructum release has an unreadable symbolic link: $path" || return
      [[ "$link_text" != /* && "$link_text" != *$'\r'* &&
         "$link_text" != *$'\n'* && "$link_text" != *'\\'* ]] \
        || refuse "Constructum release has a non-portable symbolic link: $path" || return
    else
      [[ -f "$root/$path" && ! -L "$root/$path" ]] \
        || refuse "Constructum release expected a regular file: $path" || return
    fi
    actual=$(release_manifest_digest "$root" "$path") \
      || refuse "cannot hash Constructum release path: $path" || return
    [[ "$actual" == "$expected" ]] \
      || refuse "Constructum release bytes differ from $manifest_name: $path" || return
    printf '%s\n' "$path" >>"$listed"
  done <"$manifest"
  ((${#seen[@]} > 0)) \
    || refuse "Constructum release manifest is empty: $manifest_name" || return

  if ((exhaustive == 1)); then
    unsupported=$(find -P "$root" -xdev ! -type d ! -type f ! -type l -print -quit)
    [[ -z "$unsupported" ]] \
      || refuse "Constructum release contains a special file: $unsupported" || return
    inventory="$workspace/inventory"
    (
      cd "$root"
      find -P . -xdev \( -type f -o -type l \) \
        ! -path './RELEASE.sha256' ! -path './.release-id' -printf '%P\n' | LC_ALL=C sort
    ) >"$inventory"
    LC_ALL=C sort "$listed" -o "$listed"
    cmp -s -- "$inventory" "$listed" \
      || refuse "Constructum RELEASE.sha256 is not an exhaustive inventory" || return
  fi
)

verify_constructum_release() (
  local input=${1:?Constructum release is required} root id_file release_id full_id
  local metadata runtime_manifest image_manifest image_source_sha package_lock_sha declared_lock git_commit git_tree
  local entry mode
  local -a runtime_bindings=() image_bindings=()
  root=$(resolve_directory "$input") || return
  while IFS= read -r -d '' entry; do
    mode=$(stat -c '%a' -- "$entry") \
      || refuse "cannot inspect Constructum release mode: $entry" || return
    if [[ -d "$entry" ]]; then
      [[ "$mode" == 755 || "$mode" == 555 ]] \
        || refuse "Constructum release directory lacks normalized read/traverse mode: $entry" || return
    elif [[ -x "$entry" ]]; then
      [[ "$mode" == 755 || "$mode" == 555 ]] \
        || refuse "Constructum release executable lacks normalized read/execute mode: $entry" || return
    else
      [[ "$mode" == 644 || "$mode" == 444 ]] \
        || refuse "Constructum release file lacks normalized read mode: $entry" || return
    fi
  done < <(find -P "$root" -xdev \( -type d -o -type f \) -print0)
  metadata="$root/RELEASE.json"
  runtime_manifest="$root/RELEASE.runtime.sha256"
  image_manifest="$root/RELEASE.image-source.sha256"
  id_file="$root/.release-id"
  for required in "$metadata" "$runtime_manifest" "$image_manifest" \
    "$root/RELEASE.sha256" "$id_file" "$root/package-lock.json"; do
    [[ -f "$required" && ! -L "$required" ]] \
      || refuse "Constructum release evidence is missing or linked: ${required#"$root/"}" || return
  done

  verify_release_manifest "$root" RELEASE.sha256 1 || return
  [[ $(wc -l <"$id_file") -eq 1 ]] \
    || refuse "Constructum release id must contain exactly one line" || return
  IFS= read -r release_id <"$id_file" || true
  full_id=$(sha256sum -- "$root/RELEASE.sha256" | awk '{print $1}')
  [[ "$release_id" =~ ^[0-9a-f]{64}$ && "$release_id" == "$full_id" ]] \
    || refuse "Constructum release id does not bind its exhaustive manifest" || return

  jq -se '
    length == 1 and (.[0] |
      (keys | sort) == (["schema", "gitCommit", "gitTree", "packageLockSha256", "sourceDateEpoch"] | sort) and
      .schema == "systema.release.v2" and
      (.gitCommit | type == "string" and test("^[0-9a-f]{40}$")) and
      (.gitTree | type == "string" and test("^[0-9a-f]{40}$")) and
      (.packageLockSha256 | type == "string" and test("^[0-9a-f]{64}$")) and
      (.sourceDateEpoch | type == "number" and floor == . and . >= 0 and . <= 9007199254740991))
  ' "$metadata" >/dev/null \
    || refuse "Constructum RELEASE.json is malformed or not release v2" || return
  declared_lock=$(jq -er '.packageLockSha256' "$metadata")
  package_lock_sha=$(sha256sum -- "$root/package-lock.json" | awk '{print $1}')
  [[ "$declared_lock" == "$package_lock_sha" ]] \
    || refuse "Constructum release provenance does not bind package-lock.json" || return

  mapfile -t runtime_bindings < <(awk '
    substr($0,65,2) == "  " && substr($0,67) == "RELEASE.runtime.sha256" {
      print substr($0,1,64)
    }' "$root/RELEASE.sha256")
  mapfile -t image_bindings < <(awk '
    substr($0,65,2) == "  " && substr($0,67) == "RELEASE.image-source.sha256" {
      print substr($0,1,64)
    }' "$root/RELEASE.sha256")
  ((${#runtime_bindings[@]} == 1 && ${#image_bindings[@]} == 1)) \
    || refuse "Constructum full manifest does not uniquely bind its subordinate manifests" || return
  [[ "$(sha256sum -- "$runtime_manifest" | awk '{print $1}')" == "${runtime_bindings[0]}" ]] \
    || refuse "Constructum runtime manifest is not bound by the release id" || return
  image_source_sha=$(sha256sum -- "$image_manifest" | awk '{print $1}')
  [[ "$image_source_sha" == "${image_bindings[0]}" ]] \
    || refuse "Constructum image-source manifest is not bound by the release id" || return
  verify_release_manifest "$root" RELEASE.runtime.sha256 || return
  verify_release_manifest "$root" RELEASE.image-source.sha256 || return

  git_commit=$(jq -er '.gitCommit' "$metadata")
  git_tree=$(jq -er '.gitTree' "$metadata")
  jq -cn --arg releaseId "$release_id" \
    --arg imageSourceManifestSha256 "$image_source_sha" --arg gitCommit "$git_commit" \
    --arg gitTree "$git_tree" \
    '{schema:"systema.constructum-sealed-release.v1", releaseId:$releaseId,
      imageSourceManifestSha256:$imageSourceManifestSha256, gitCommit:$gitCommit,
      gitTree:$gitTree}'
)

verify_constructum_release_source() (
  local source=${1:?Constructum source is required}
  local release=${2:?Constructum release is required}
  local identity=${3:?Constructum release identity is required}
  local commit tree declared_commit declared_tree tracked relative
  local -A source_paths=()
  commit=$(git -C "$source" rev-parse --verify HEAD) || return
  tree=$(git -C "$source" rev-parse --verify 'HEAD^{tree}') || return
  declared_commit=$(jq -er '.gitCommit' "$identity") || return
  declared_tree=$(jq -er '.gitTree' "$identity") || return
  [[ "$declared_commit" == "$commit" && "$declared_tree" == "$tree" ]] \
    || refuse "Constructum sealed-release provenance differs from the clean source commit" || return

  while IFS= read -r -d '' tracked; do
    source_paths["$tracked"]=1
    if [[ -L "$source/$tracked" ]]; then
      [[ -L "$release/$tracked" &&
         "$(readlink -- "$source/$tracked")" == "$(readlink -- "$release/$tracked")" ]] \
        || refuse "Constructum sealed release differs from committed source: $tracked" || return
    elif [[ -f "$source/$tracked" && -f "$release/$tracked" && ! -L "$release/$tracked" ]] &&
         cmp -s -- "$source/$tracked" "$release/$tracked"; then
      :
    else
      refuse "Constructum sealed release differs from committed source: $tracked"
      return
    fi
  done < <(git -C "$source" ls-files -z)
  ((${#source_paths[@]} > 0)) \
    || refuse "Constructum source commit has no tracked release inputs" || return

  while IFS= read -r -d '' tracked; do
    relative=${tracked#"$release/"}
    case "$relative" in
      RELEASE.json|RELEASE.runtime.sha256|RELEASE.image-source.sha256|RELEASE.sha256|.release-id)
        continue
        ;;
    esac
    [[ -n "${source_paths[$relative]+x}" ]] \
      || refuse "Constructum sealed release contains source outside its claimed commit: $relative" || return
  done < <(find -P "$release" -xdev \
    \( -path "$release/.next" -o -path "$release/node_modules" \) -prune -o \
    \( -type f -o -type l \) -print0)
)

if [[ ${1:-} == --constructum-release ]]; then
  (($# == 2)) || {
    echo >&2 "usage: $0 --constructum-release SEALED-CONSTRUCTUM-RELEASE"
    exit 64
  }
  verify_constructum_release "$2"
  exit
fi

structural=0
if [[ ${1:-} == --structural ]]; then
  structural=1
  shift
fi

validation_scope=
if ((structural == 1)); then
  (($# == 1)) || {
    echo >&2 "usage: $0 --structural STACK-RELEASE.json"
    exit 64
  }
else
  [[ ${1:-} == --tier ]] || {
    echo >&2 "usage: $0 --tier production|both STACK-RELEASE.json SYSTEMA.env CONSTRUCTUM_ROOT SEALED-CONSTRUCTUM-RELEASE WINDOW_ROOT MCP_ROOT CHAIN_ROOT LAWBOOK_DISTRIBUTION VERIFIER_DISTRIBUTION PRODUCTION-RULESET-EVIDENCE.json [STAGING-RULESET-EVIDENCE.json] OPS_ROOT"
    exit 64
  }
  shift
  validation_scope=${1:-}
  shift || true
  case "$validation_scope" in
    production)
      (($# == 11)) || {
        echo >&2 "usage: $0 --tier production STACK-RELEASE.json SYSTEMA.env CONSTRUCTUM_ROOT SEALED-CONSTRUCTUM-RELEASE WINDOW_ROOT MCP_ROOT CHAIN_ROOT LAWBOOK_DISTRIBUTION VERIFIER_DISTRIBUTION PRODUCTION-RULESET-EVIDENCE.json OPS_ROOT"
        exit 64
      }
      ;;
    both)
      (($# == 12)) || {
        echo >&2 "usage: $0 --tier both STACK-RELEASE.json SYSTEMA.env CONSTRUCTUM_ROOT SEALED-CONSTRUCTUM-RELEASE WINDOW_ROOT MCP_ROOT CHAIN_ROOT LAWBOOK_DISTRIBUTION VERIFIER_DISTRIBUTION PRODUCTION-RULESET-EVIDENCE.json STAGING-RULESET-EVIDENCE.json OPS_ROOT"
        exit 64
      }
      ;;
    *)
      echo >&2 "tier must be exactly production or both"
      exit 64
      ;;
  esac
fi

manifest=$1
[[ -f "$manifest" && -r "$manifest" && ! -L "$manifest" ]] || {
  echo >&2 "release manifest must be a readable regular file, not a symlink: $manifest"
  exit 66
}

package_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
schema_file="$package_dir/stack-release-manifest.schema.json"
[[ -f "$schema_file" && -r "$schema_file" && ! -L "$schema_file" ]] || {
  echo >&2 "stack release schema is missing or is a symlink"
  exit 66
}
jq -se 'length == 1' "$schema_file" >/dev/null || {
  echo >&2 "stack release schema is not valid JSON"
  exit 65
}

# Keep a jq-native mirror of the shipped JSON Schema so validation does not
# depend on an ambient package manager or a network-fetched schema resolver.
jq -se 'length == 1' "$manifest" >/dev/null || {
  echo >&2 "stack release manifest must contain exactly one JSON document"
  exit 65
}
jq -e '
  def exact_keys($wanted): (keys | sort) == ($wanted | sort);
  def sha256: type == "string" and test("^[0-9a-f]{64}$");
  def git_commit: type == "string" and test("^[0-9a-f]{40}$");
  def safe_nonnegative_integer:
    type == "number" and floor == . and . >= 0 and . <= 9007199254740991;
  def safe_positive_integer: safe_nonnegative_integer and . >= 1;
  def repository:
    type == "string" and
    test("^[a-z0-9]+([._-][a-z0-9]+)*(:[0-9]{1,5})?(/[a-z0-9]+([._-][a-z0-9]+)*)+$");
  def image:
    exact_keys(["repository", "digest"]) and
    (.repository | repository) and
    (.digest | type == "string" and test("^sha256:[0-9a-f]{64}$"));
  def component:
    exact_keys(["gitCommit", "images"]) and
    (.gitCommit | git_commit) and
    (.images | (exact_keys(["production"]) or exact_keys(["production", "staging"]))) and
    (.images.production | image) and
    ((.images | has("staging") | not) or (.images.staging | image));
  def constructum_component:
    exact_keys(["gitCommit", "release", "images"]) and
    (.gitCommit | git_commit) and
    (.release | exact_keys(["releaseId", "imageSourceManifestSha256"])) and
    (.release.releaseId | sha256) and
    (.release.imageSourceManifestSha256 | sha256) and
    (.images | (exact_keys(["production"]) or exact_keys(["production", "staging"]))) and
    (.images.production | image) and
    ((.images | has("staging") | not) or (.images.staging | image));
  def https_origin:
    type == "string" and test("^https://[^/@[:space:]]+$");
  def record_cut:
    exact_keys(["genesisHash", "head", "stateHashV", "stateHash"]) and
    (.genesisHash | sha256) and
    (.head | exact_keys(["seq", "hash"])) and
    (.head.seq | safe_nonnegative_integer) and
    (.head.hash | sha256) and
    .stateHashV == 2 and
    (.stateHash | sha256);
  def ruleset_authorization:
    exact_keys([
      "evidenceSha256", "recordCut", "profile", "legacyFallbackSha256",
      "legacyUnboundDecisions", "firstPolicySeq", "nextCommand"
    ]) and
    (.evidenceSha256 | sha256) and
    (.recordCut | record_cut) and
    .profile == "systema.protocol-v2-ruleset-authorization.v1" and
    (.legacyFallbackSha256 | sha256) and
    (.legacyUnboundDecisions | safe_nonnegative_integer) and
    .legacyUnboundDecisions <= (.recordCut.head.seq + 1) and
    (.nextCommand | exact_keys(["rulesetSha256", "source"])) and
    (.nextCommand.rulesetSha256 | sha256) and
    (.nextCommand.source == "legacy-fallback" or
      .nextCommand.source == "recorded-dial") and
    (if .nextCommand.source == "legacy-fallback" then
       .firstPolicySeq == null and
       .nextCommand.rulesetSha256 == .legacyFallbackSha256
     else
       (.firstPolicySeq | safe_positive_integer) and
       .firstPolicySeq <= .recordCut.head.seq
     end);

  . as $root |
  exact_keys(["schema", "scope", "components", "verifier", "lawbook", "rulesets", "ops", "tiers"]) and
  (.schema == "systema.stack-release.v2") and
  (.scope == "production" or .scope == "both") and
  (.components | exact_keys(["constructum", "postgres", "window", "mcp", "chain"])) and
  ($root.components.constructum | constructum_component) and
  all(["postgres", "window", "mcp", "chain"][]; $root.components[.] | component) and

  (.verifier | exact_keys(["distributionManifestSha256", "installPath"])) and
  (.verifier.distributionManifestSha256 | sha256) and
  (.verifier.installPath ==
    ("/opt/systema/verifiers/" + .verifier.distributionManifestSha256)) and
  (.lawbook | exact_keys(["filesManifestSha256", "installPath"])) and
  (.lawbook.filesManifestSha256 | sha256) and
  (.lawbook.installPath ==
    ("/opt/systema/lawbooks/" + .lawbook.filesManifestSha256)) and
  (.rulesets | exact_keys(["packagedCandidateSha256", "requiredRetainedSha256"])) and
  (.rulesets.packagedCandidateSha256 | sha256) and
  (.rulesets.requiredRetainedSha256 | type == "array") and
  (.rulesets.requiredRetainedSha256 | length >= 1 and length <= 128) and
  all(.rulesets.requiredRetainedSha256[]; sha256) and
  (.rulesets.requiredRetainedSha256 ==
    (.rulesets.requiredRetainedSha256 | sort | unique)) and

  (.ops | exact_keys(["gitCommit", "topology", "fileHashes"])) and
  (.ops.gitCommit | git_commit) and
  (.components.postgres.gitCommit == .ops.gitCommit) and
  (.ops.topology | exact_keys([
    "contract", "releaseRoot", "lawbookRoot", "verifierRoot", "stateRoot",
    "recoveryRoot", "configurationRoot"
  ])) and
  (.ops.topology == {
    contract: "systema.host-paths.v2",
    releaseRoot: "/opt/systema/releases",
    lawbookRoot: "/opt/systema/lawbooks",
    verifierRoot: "/opt/systema/verifiers",
    stateRoot: "/var/lib/systema",
    recoveryRoot: "/var/backups/systema/recovery",
    configurationRoot: "/etc/systema"
  }) and
  all(.ops.fileHashes[]; sha256) and

  (.tiers.production | exact_keys([
    "environment", "profile", "issuer", "publicOrigin", "recordRoot",
    "publicSelector", "witnessSelector", "rulesetAuthorization"
  ])) and
  (.tiers.production.environment == "production") and
  (.tiers.production.profile == "production") and
  (.tiers.production.issuer == "systema") and
  (.tiers.production.publicOrigin | https_origin) and
  (.tiers.production.recordRoot == "/var/lib/systema/records/prod") and
  (.tiers.production.publicSelector == "/var/lib/systema/public/prod") and
  (.tiers.production.witnessSelector == "/var/lib/systema/witness/prod") and
  (.tiers.production.rulesetAuthorization | ruleset_authorization) and
  (if .scope == "production" then
     (.ops.fileHashes | exact_keys([
       "productionComposeSha256", "productionEnvironmentTemplateSha256",
       "productionComposeRunnerSha256", "manifestSchemaSha256",
       "manifestValidatorSha256", "manifestGeneratorSha256",
       "hostPathMigrationSha256"
     ])) and
     (.tiers | exact_keys(["production"])) and
     all(.components[]; .images | exact_keys(["production"])) and
     (.rulesets.requiredRetainedSha256 == ([
       .rulesets.packagedCandidateSha256,
       .tiers.production.rulesetAuthorization.legacyFallbackSha256,
       .tiers.production.rulesetAuthorization.nextCommand.rulesetSha256
     ] | unique | sort))
   else
     (.ops.fileHashes | exact_keys([
       "productionComposeSha256", "productionEnvironmentTemplateSha256",
       "productionComposeRunnerSha256", "composeSha256",
       "environmentTemplateSha256", "standaloneValidatorSha256",
       "manifestSchemaSha256", "manifestValidatorSha256",
       "manifestGeneratorSha256", "hostPathMigrationSha256"
     ])) and
     (.tiers | exact_keys(["production", "staging"])) and
     (.tiers.staging | exact_keys([
       "environment", "profile", "issuer", "publicOrigin", "recordRoot",
       "publicSelector", "witnessSelector", "rulesetAuthorization"
     ])) and
     (.tiers.staging.environment == "staging") and
     (.tiers.staging.profile == "staging") and
     (.tiers.staging.issuer == "systema-test") and
     (.tiers.staging.publicOrigin | https_origin) and
     (.tiers.staging.recordRoot == "/var/lib/systema/records/staging") and
     (.tiers.staging.publicSelector == "/var/lib/systema/public/staging") and
     (.tiers.staging.witnessSelector == "/var/lib/systema/witness/staging") and
     (.tiers.staging.rulesetAuthorization | ruleset_authorization) and
     all(.components[]; .images | exact_keys(["production", "staging"])) and
     all(.components[]; .images.staging | image) and
     (.tiers.production.publicOrigin != .tiers.staging.publicOrigin) and
     (.rulesets.requiredRetainedSha256 == ([
       .rulesets.packagedCandidateSha256,
       .tiers.production.rulesetAuthorization.legacyFallbackSha256,
       .tiers.production.rulesetAuthorization.nextCommand.rulesetSha256,
       .tiers.staging.rulesetAuthorization.legacyFallbackSha256,
       .tiers.staging.rulesetAuthorization.nextCommand.rulesetSha256
     ] | unique | sort))
   end)
' "$manifest" >/dev/null || {
  echo >&2 "stack release manifest violates the v2 schema, scope, or fixed topology"
  exit 65
}

if ((structural == 1)); then
  echo "Systema stack release manifest structure: OK"
  exit 0
fi

manifest_scope=$(jq -er '.scope' "$manifest")
[[ "$manifest_scope" == "$validation_scope" ]] || {
  echo >&2 "requested --tier $validation_scope differs from manifest scope $manifest_scope"
  exit 65
}

if jq -e '[.. | strings | select(
    contains("REPLACE_") or contains("example.invalid") or
    test("(^|[^0-9a-f])0{40}([^0-9a-f]|$)") or
    test("(^|[^0-9a-f])0{64}([^0-9a-f]|$)"))] | length > 0' \
    "$manifest" >/dev/null; then
  echo >&2 "stack release manifest still contains example or zero identities"
  exit 78
fi

env_file=$2
declare -A component_roots=(
  [constructum]="$3"
  [window]="$5"
  [mcp]="$6"
  [chain]="$7"
)
constructum_release_input=$4
lawbook_distribution=$8
verifier_distribution=$9
production_ruleset_evidence=${10}
if [[ "$validation_scope" == production ]]; then
  staging_ruleset_evidence=
  ops_root_input=${11}
else
  staging_ruleset_evidence=${11}
  ops_root_input=${12}
fi

verify_git_candidate() {
  local label=${1:?label is required} root=${2:?root is required} expected=${3:?commit is required}
  git -C "$root" rev-parse --is-inside-work-tree >/dev/null 2>&1 \
    || refuse "$label candidate is not a Git worktree" || return
  local head status top_level
  top_level=$(git -C "$root" rev-parse --show-toplevel) \
    || refuse "$label candidate has no worktree root" || return
  top_level=$(realpath -e -- "$top_level") \
    || refuse "$label worktree root is unreadable" || return
  [[ "$root" == "$top_level" ]] \
    || refuse "$label input must be the exact Git worktree root" || return
  head=$(git -C "$root" rev-parse --verify HEAD) \
    || refuse "$label candidate has no HEAD commit" || return
  [[ "$head" == "$expected" ]] \
    || refuse "$label HEAD $head differs from manifest commit $expected" || return
  status=$(git -C "$root" status --porcelain --untracked-files=all) \
    || refuse "cannot inspect $label worktree" || return
  [[ -z "$status" ]] || refuse "$label candidate worktree is dirty" || return
}

scratch=$(mktemp -d)
trap 'rm -rf -- "$scratch"' EXIT

verify_distribution() {
  local label=${1:?label is required} input=${2:?distribution is required} expected=${3:?digest is required}
  local root manifest line path target unsupported actual listed paths manifest_digest
  root=$(resolve_directory "$input") || return
  manifest="$root/FILES.sha256"
  [[ -f "$manifest" && ! -L "$manifest" ]] \
    || refuse "$label FILES.sha256 is missing or is a symlink" || return
  [[ "$(tail -c 1 -- "$manifest" | od -An -t u1 | tr -d '[:space:]')" == 10 ]] \
    || refuse "$label FILES.sha256 must end with LF" || return
  manifest_digest=$(sha256sum "$manifest" | awk '{print $1}')
  [[ "$manifest_digest" == "$expected" ]] \
    || refuse "$label FILES.sha256 digest differs from the stack manifest" || return
  [[ -z "$(find -P "$root" -xdev -type l -print -quit)" ]] \
    || refuse "$label distribution contains a symlink" || return
  unsupported=$(find -P "$root" -xdev ! -type d ! -type f -print -quit)
  [[ -z "$unsupported" ]] \
    || refuse "$label distribution contains a special file: $unsupported" || return

  declare -A seen=()
  paths="$scratch/$label.paths"
  : >"$paths"
  while IFS= read -r line || [[ -n "$line" ]]; do
    [[ "$line" =~ ^[0-9a-f]{64}\ \ .+ ]] \
      || refuse "$label FILES.sha256 contains a malformed entry" || return
    path=${line:66}
    case "$path" in
      /*|.|..|./*|../*|*/../*|*/..|FILES.sha256)
        refuse "$label FILES.sha256 contains an unsafe path: $path"
        return
        ;;
    esac
    [[ "$path" != *$'\r'* && "$path" != *$'\n'* && "$path" != *'\\'* ]] \
      || refuse "$label FILES.sha256 contains an unsupported filename" || return
    [[ -z "${seen[$path]+x}" ]] \
      || refuse "$label FILES.sha256 repeats $path" || return
    seen[$path]=1
    printf '%s\n' "$path" >>"$paths"
    target=$(realpath -e -- "$root/$path") \
      || refuse "$label manifest path is missing: $path" || return
    [[ "$target" == "$root"/* ]] \
      || refuse "$label manifest path escapes its distribution: $path" || return
  done <"$manifest"
  ((${#seen[@]} > 0)) || refuse "$label distribution manifest is empty" || return
  LC_ALL=C sort -c -u "$paths" >/dev/null 2>&1 \
    || refuse "$label FILES.sha256 paths are not byte-sorted and unique" || return
  (cd "$root" && sha256sum --quiet --strict -c FILES.sha256) \
    || refuse "$label distribution bytes do not match FILES.sha256" || return

  actual="$scratch/$label.actual"
  listed="$scratch/$label.listed"
  (cd "$root" && find -P . -xdev -type f ! -path ./FILES.sha256 -printf '%P\n' | LC_ALL=C sort) >"$actual"
  while IFS= read -r line || [[ -n "$line" ]]; do printf '%s\n' "${line:66}"; done \
    <"$manifest" | LC_ALL=C sort >"$listed"
  cmp -s -- "$actual" "$listed" \
    || refuse "$label FILES.sha256 is not an exhaustive file inventory" || return
}

verify_verifier_provenance() {
  local root=${1:?verifier root is required} candidate=${2:?candidate digest is required}
  local generator=${3:?sealed generator digest is required}
  local provenance="$root/SOURCES.json" actual_paths declared_paths digest_input
  local path expected_mode actual_mode expected_hash actual_hash sentinel
  [[ -f "$provenance" && ! -L "$provenance" ]] \
    || refuse "verifier distribution is missing its generated provenance" || return

  jq -e --arg candidate "$candidate" --arg generator "$generator" '
    def exact_keys($wanted): (keys | sort) == ($wanted | sort);
    def sha256: type == "string" and test("^[0-9a-f]{64}$");
    def mode: type == "string" and test("^0[0-7]{3}$");
    def safe_path:
      type == "string" and test("^[A-Za-z0-9._/-]+$") and
      (split("/") | length > 0 and all(. != "" and . != "." and . != ".."));
    . as $document |
    exact_keys([
      "schema", "generatedBy", "generatorSha256", "codeHash", "packageLockSha256",
      "generatedFileCount", "digestRecipe", "distributionDigest", "retainedRulesets",
      "sentinels", "outputs"
    ]) and
    .schema == "systema.verify-package-sources.v3" and
    .generatedBy == "tools/build-verify-pkg.ts" and
    .generatorSha256 == $generator and
    .codeHash == $candidate and
    (.packageLockSha256 | sha256) and
    (.generatedFileCount | type == "number" and floor == . and . >= 1 and . <= 9007199254740991) and
    .digestRecipe == "sha256 over UTF-8 lines sorted by path bytes: path + NUL + four-digit octal mode + NUL + (sha256(content) or the declared sentinel for SOURCES.json and FILES.sha256) + LF" and
    (.distributionDigest | sha256) and
    (.retainedRulesets | exact_keys(["artifacts", "unrecoverable"]) and
      (.artifacts | type == "number" and floor == . and . >= 0 and . <= 9007199254740991) and
      (.unrecoverable | type == "array")) and
    .sentinels == {"FILES.sha256":"MANIFEST", "SOURCES.json":"SELF"} and
    (.outputs |
      (type == "object") and (length == $document.generatedFileCount) and
      has("FILES.sha256") and has("SOURCES.json") and has("package-lock.json") and has("verify.ts") and
      (to_entries | all(
        (.key | safe_path) and
        (.value | exact_keys(["mode", "sha256"]) and (.mode | mode)) and
        ((if .key == "bin/systema-verify" then "0755" else "0644" end) as $expected_mode |
          .value.mode == $expected_mode) and
        (if (.key == "FILES.sha256" or .key == "SOURCES.json")
         then .value.sha256 == null else (.value.sha256 | sha256) end)
      )))
  ' "$provenance" >/dev/null \
    || refuse "verifier provenance is not the closed generated v3 candidate schema" || return

  actual_paths="$scratch/verifier.provenance.actual"
  declared_paths="$scratch/verifier.provenance.declared"
  (cd "$root" && find -P . -xdev -type f -printf '%P\n' | LC_ALL=C sort) >"$actual_paths"
  jq -r '.outputs | keys[]' "$provenance" >"$declared_paths"
  cmp -s -- "$actual_paths" "$declared_paths" \
    || refuse "verifier provenance output roster is not exhaustive" || return

  digest_input="$scratch/verifier.provenance.digest-input"
  : >"$digest_input"
  while IFS= read -r path; do
    expected_mode=$(jq -er --arg path "$path" '.outputs[$path].mode' "$provenance") \
      || refuse "verifier provenance has no mode for $path" || return
    actual_mode=$(stat -c '%a' -- "$root/$path") \
      || refuse "cannot inspect verifier output mode for $path" || return
    actual_mode=$(printf '0%s' "$actual_mode")
    [[ "$actual_mode" == "$expected_mode" ]] \
      || refuse "verifier output mode differs from provenance: $path" || return
    case "$path" in
      FILES.sha256) sentinel=MANIFEST ;;
      SOURCES.json) sentinel=SELF ;;
      *)
        expected_hash=$(jq -er --arg path "$path" '.outputs[$path].sha256' "$provenance") \
          || refuse "verifier provenance has no digest for $path" || return
        actual_hash=$(sha256sum -- "$root/$path" | awk '{print $1}') \
          || refuse "cannot hash verifier output $path" || return
        [[ "$actual_hash" == "$expected_hash" ]] \
          || refuse "verifier output bytes differ from provenance: $path" || return
        sentinel=$actual_hash
        ;;
    esac
    printf '%s\0%s\0%s\n' "$path" "$actual_mode" "$sentinel" >>"$digest_input"
  done <"$declared_paths"
  actual_hash=$(sha256sum -- "$digest_input" | awk '{print $1}')
  expected_hash=$(jq -er '.distributionDigest' "$provenance")
  [[ "$actual_hash" == "$expected_hash" ]] \
    || refuse "verifier provenance distribution digest does not reproduce" || return
  actual_hash=$(sha256sum -- "$root/package-lock.json" | awk '{print $1}')
  expected_hash=$(jq -er '.packageLockSha256' "$provenance")
  [[ "$actual_hash" == "$expected_hash" ]] \
    || refuse "verifier package lock differs from provenance" || return
}

ops_root=$(resolve_directory "$ops_root_input") || exit 1

ops_commit=$(jq -er '.ops.gitCommit' "$manifest")
verify_git_candidate ops "$ops_root" "$ops_commit"

declare -A ops_files=(
  [productionComposeSha256]=systema/compose.production.yml
  [productionEnvironmentTemplateSha256]=systema/.env.production.example
  [productionComposeRunnerSha256]=systema/run-production-compose.sh
  [manifestSchemaSha256]=systema/stack-release-manifest.schema.json
  [manifestValidatorSha256]=systema/validate-stack-release-manifest.sh
  [manifestGeneratorSha256]=systema/generate-stack-release-manifest.sh
  [hostPathMigrationSha256]=systema/HOST-PATH-MIGRATION.md
)
if [[ "$validation_scope" == both ]]; then
  ops_files[composeSha256]=systema/compose.yml
  ops_files[environmentTemplateSha256]=systema/.env.example
  ops_files[standaloneValidatorSha256]=systema/validate-standalone.sh
fi
for field in "${!ops_files[@]}"; do
  relative=${ops_files[$field]}
  candidate="$ops_root/$relative"
  [[ -f "$candidate" && ! -L "$candidate" ]] \
    || refuse "ops topology input is missing or is a symlink: $relative"
  declared=$(jq -er --arg field "$field" '.ops.fileHashes[$field]' "$manifest")
  actual=$(sha256sum "$candidate" | awk '{print $1}')
  [[ "$actual" == "$declared" ]] \
    || refuse "ops topology input differs from manifest: $relative"
  committed=$(git -C "$ops_root" show "$ops_commit:$relative" | sha256sum | awk '{print $1}')
  [[ "$committed" == "$declared" ]] \
    || refuse "ops commit does not contain the declared bytes: $relative"
done
self_schema_hash=$(sha256sum "$schema_file" | awk '{print $1}')
self_validator_hash=$(sha256sum "${BASH_SOURCE[0]}" | awk '{print $1}')
[[ "$self_schema_hash" == "$(jq -er '.ops.fileHashes.manifestSchemaSha256' "$manifest")" ]] \
  || refuse "invoked schema bytes differ from the manifest-bound ops schema"
[[ "$self_validator_hash" == "$(jq -er '.ops.fileHashes.manifestValidatorSha256' "$manifest")" ]] \
  || refuse "invoked validator bytes differ from the manifest-bound ops validator"

declare -A resolved_components=()
for component in constructum window mcp chain; do
  resolved_components[$component]=$(resolve_directory "${component_roots[$component]}") || exit 1
  component_commit=$(jq -er --arg component "$component" '.components[$component].gitCommit' "$manifest")
  verify_git_candidate "$component" "${resolved_components[$component]}" "$component_commit"
done
[[ "${resolved_components[constructum]}" != "${resolved_components[window]}" &&
   "${resolved_components[constructum]}" != "${resolved_components[mcp]}" &&
   "${resolved_components[constructum]}" != "${resolved_components[chain]}" &&
   "${resolved_components[window]}" != "${resolved_components[mcp]}" &&
   "${resolved_components[window]}" != "${resolved_components[chain]}" &&
   "${resolved_components[mcp]}" != "${resolved_components[chain]}" ]] \
  || refuse "component identities resolve to the same source worktree"
for component in constructum window mcp chain; do
  [[ "${resolved_components[$component]}" != "$ops_root" ]] \
    || refuse "$component and ops resolve to the same source worktree"
done

constructum_root=${resolved_components[constructum]}
constructum_release=$(resolve_directory "$constructum_release_input") || exit 1
[[ "$constructum_release" != "$constructum_root" && "$constructum_release" != "$ops_root" ]] \
  || refuse "sealed Constructum release must differ from source and ops worktrees"
constructum_release_identity="$scratch/constructum-sealed-release.json"
verify_constructum_release "$constructum_release" >"$constructum_release_identity" \
  || refuse "sealed Constructum release verification failed"
verify_constructum_release_source "$constructum_root" "$constructum_release" \
  "$constructum_release_identity"
jq -e --slurpfile identity "$constructum_release_identity" '
  $identity[0] as $identity |
  .components.constructum.gitCommit == $identity.gitCommit and
  .components.constructum.release == {
    releaseId: $identity.releaseId,
    imageSourceManifestSha256: $identity.imageSourceManifestSha256
  }
' "$manifest" >/dev/null \
  || refuse "Constructum release identity differs from the independently verified sealed release"

mapfile -t required_rulesets < <(jq -er '.rulesets.requiredRetainedSha256[]' "$manifest")
for ruleset_hash in "${required_rulesets[@]}"; do
  ruleset_root="$constructum_root/rulesets/$ruleset_hash"
  [[ -d "$ruleset_root" && ! -L "$ruleset_root" &&
     -f "$ruleset_root/manifest.json" && ! -L "$ruleset_root/manifest.json" ]] \
    || refuse "required retained ruleset $ruleset_hash is absent from the Constructum candidate"
  jq -e --arg hash "$ruleset_hash" '.rulesetHash == $hash' "$ruleset_root/manifest.json" >/dev/null \
    || refuse "required retained ruleset $ruleset_hash has the wrong artifact identity"
  jq -e --arg hash "$ruleset_hash" --arg path "rulesets/$ruleset_hash" '
    [.artifacts[]? | select(.rulesetHash == $hash and .path == $path)] | length == 1
  ' "$constructum_root/rulesets/index.json" >/dev/null \
    || refuse "required retained ruleset $ruleset_hash is not uniquely indexed by the Constructum candidate"
done

lawbook_digest=$(jq -er '.lawbook.filesManifestSha256' "$manifest")
verifier_digest=$(jq -er '.verifier.distributionManifestSha256' "$manifest")
verify_distribution lawbook "$lawbook_distribution" "$lawbook_digest"
required_law_files=(LAWS.md SYSTEMA-CONSTRUCTUM-ORIENTATION.md)
[[ "$validation_scope" == production ]] || required_law_files+=(LAWS-staging.md)
for required_law_file in "${required_law_files[@]}"; do
  [[ -f "$(realpath -e -- "$lawbook_distribution")/$required_law_file" ]] \
    || refuse "lawbook distribution is missing $required_law_file"
done
verify_distribution verifier "$verifier_distribution" "$verifier_digest"
verifier_root=$(resolve_directory "$verifier_distribution") || exit 1
[[ -f "$verifier_root/SOURCES.json" && ! -L "$verifier_root/SOURCES.json" &&
   -f "$verifier_root/rulesets/index.json" && ! -L "$verifier_root/rulesets/index.json" ]] \
  || refuse "verifier distribution is missing its generated provenance or ruleset index"
candidate_hash=$(jq -er '.rulesets.packagedCandidateSha256' "$manifest")
[[ -f "$constructum_release/tools/build-verify-pkg.ts" &&
   ! -L "$constructum_release/tools/build-verify-pkg.ts" ]] \
  || refuse "sealed Constructum release is missing its verifier generator"
verifier_generator_hash=$(sha256sum -- "$constructum_release/tools/build-verify-pkg.ts" | awk '{print $1}')
verify_verifier_provenance "$verifier_root" "$candidate_hash" "$verifier_generator_hash"
for ruleset_hash in "${required_rulesets[@]}"; do
  ruleset_root="$verifier_root/rulesets/$ruleset_hash"
  [[ -d "$ruleset_root" && ! -L "$ruleset_root" &&
     -f "$ruleset_root/manifest.json" && ! -L "$ruleset_root/manifest.json" ]] \
    || refuse "required retained ruleset $ruleset_hash is absent from the verifier distribution"
  jq -e --arg hash "$ruleset_hash" '.rulesetHash == $hash' "$ruleset_root/manifest.json" >/dev/null \
    || refuse "required retained ruleset $ruleset_hash has the wrong identity in the verifier distribution"
  jq -e --arg hash "$ruleset_hash" --arg path "rulesets/$ruleset_hash" '
    [.artifacts[]? | select(.rulesetHash == $hash and .path == $path)] | length == 1
  ' "$verifier_root/rulesets/index.json" >/dev/null \
    || refuse "required retained ruleset $ruleset_hash is not uniquely indexed by the verifier distribution"
done

verify_ruleset_authorization_evidence() {
  local tier=${1:?tier is required} input=${2:?evidence path is required}
  local copied="$scratch/$tier.ruleset-authorization-evidence.json" expected actual size
  reject_symlink_components "$input" || return
  [[ -f "$input" && -r "$input" && ! -L "$input" ]] \
    || refuse "$tier ruleset evidence must be a readable regular file, not a symlink" || return
  size=$(stat -c '%s' -- "$input") \
    || refuse "cannot size $tier ruleset evidence" || return
  ((size > 0 && size <= 1048576)) \
    || refuse "$tier ruleset evidence is empty or exceeds 1 MiB" || return
  cp --reflink=auto -- "$input" "$copied"
  jq -se 'length == 1' "$copied" >/dev/null \
    || refuse "$tier ruleset evidence must contain exactly one JSON document" || return
  expected=$(jq -er --arg tier "$tier" \
    '.tiers[$tier].rulesetAuthorization.evidenceSha256' "$manifest")
  actual=$(sha256sum -- "$copied" | awk '{print $1}')
  [[ "$actual" == "$expected" ]] \
    || refuse "$tier ruleset evidence bytes differ from the release manifest" || return

  jq -e \
    --slurpfile release "$manifest" \
    --arg tier "$tier" \
    --arg verifierDigest "$verifier_digest" \
    --arg candidate "$candidate_hash" '
    def exact_keys($wanted): (keys | sort) == ($wanted | sort);
    def sha256: type == "string" and test("^[0-9a-f]{64}$");
    def safe_nonnegative_integer:
      type == "number" and floor == . and . >= 0 and . <= 9007199254740991;
    def safe_positive_integer: safe_nonnegative_integer and . >= 1;
    $release[0] as $manifest |
    $manifest.tiers[$tier].rulesetAuthorization as $declared |
    exact_keys([
      "schema", "generatedBy", "environment", "verifier", "recordCut",
      "rulesetAuthorization", "verification"
    ]) and
    .schema == "systema.ruleset-authorization-evidence.v1" and
    .generatedBy == "tools/systema-verify.ts" and
    .environment == $tier and
    (.verifier | exact_keys([
      "distributionManifestSha256", "packagedCandidateSha256"
    ])) and
    .verifier.distributionManifestSha256 == $verifierDigest and
    .verifier.packagedCandidateSha256 == $candidate and
    (.recordCut | exact_keys(["genesisHash", "head", "stateHashV", "stateHash"])) and
    (.recordCut.genesisHash | sha256) and
    (.recordCut.head | exact_keys(["seq", "hash"])) and
    (.recordCut.head.seq | safe_nonnegative_integer) and
    (.recordCut.head.hash | sha256) and
    .recordCut.stateHashV == 2 and
    (.recordCut.stateHash | sha256) and
    (.rulesetAuthorization | exact_keys([
      "profile", "legacyFallback", "legacyUnboundDecisions",
      "firstPolicySeq", "active"
    ])) and
    .rulesetAuthorization.profile ==
      "systema.protocol-v2-ruleset-authorization.v1" and
    (.rulesetAuthorization.legacyFallback | sha256) and
    (.rulesetAuthorization.legacyUnboundDecisions | safe_nonnegative_integer) and
    (.rulesetAuthorization.active | exact_keys(["rulesetHash", "source"])) and
    (.rulesetAuthorization.active.rulesetHash | sha256) and
    (.rulesetAuthorization.active.source == "legacy-fallback" or
      .rulesetAuthorization.active.source == "recorded-dial") and
    (if .rulesetAuthorization.active.source == "legacy-fallback" then
       .rulesetAuthorization.firstPolicySeq == null and
       .rulesetAuthorization.active.rulesetHash ==
         .rulesetAuthorization.legacyFallback
     else
       (.rulesetAuthorization.firstPolicySeq | safe_positive_integer) and
       .rulesetAuthorization.firstPolicySeq <= .recordCut.head.seq
     end) and
    (.verification | exact_keys(["verdict", "eventCount"])) and
    .verification.verdict == "VERIFIED" and
    (.verification.eventCount | safe_positive_integer) and
    .verification.eventCount == (.recordCut.head.seq + 1) and
    .rulesetAuthorization.legacyUnboundDecisions <= .verification.eventCount and
    .recordCut == $declared.recordCut and
    ({
      evidenceSha256: $declared.evidenceSha256,
      recordCut: .recordCut,
      profile: .rulesetAuthorization.profile,
      legacyFallbackSha256: .rulesetAuthorization.legacyFallback,
      legacyUnboundDecisions: .rulesetAuthorization.legacyUnboundDecisions,
      firstPolicySeq: .rulesetAuthorization.firstPolicySeq,
      nextCommand: {
        rulesetSha256: .rulesetAuthorization.active.rulesetHash,
        source: .rulesetAuthorization.active.source
      }
    } == $declared)
  ' "$copied" >/dev/null \
    || refuse "$tier ruleset evidence is malformed or differs from its declared folded record cut and authorization" || return
}

verify_ruleset_authorization_evidence production "$production_ruleset_evidence"
if [[ "$validation_scope" == both ]]; then
  verify_ruleset_authorization_evidence staging "$staging_ruleset_evidence"
fi

verify_component_image() {
  local component=${1:?component is required} tier=${2:?tier is required}
  local repository digest reference inspected size release_id image_source init_hash
  repository=$(jq -er --arg component "$component" --arg tier "$tier" \
    '.components[$component].images[$tier].repository' "$manifest")
  digest=$(jq -er --arg component "$component" --arg tier "$tier" \
    '.components[$component].images[$tier].digest' "$manifest")
  reference="$repository@$digest"
  inspected="$scratch/$component-$tier-image-inspect.json"
  env -u DOCKER_HOST -u DOCKER_CONTEXT docker --context default \
    image inspect -- "$reference" >"$inspected" \
    || refuse "cannot inspect the locally present exact $component $tier image: $reference" || return
  size=$(stat -c '%s' -- "$inspected") \
    || refuse "cannot size $component $tier image inspection" || return
  ((size > 0 && size <= 4194304)) \
    || refuse "$component $tier image inspection is empty or exceeds 4 MiB" || return
  release_id=$(jq -r '.components.constructum.release.releaseId' "$manifest")
  image_source=$(jq -r '.components.constructum.release.imageSourceManifestSha256' "$manifest")
  init_hash=$(sha256sum "$ops_root/systema/postgres-init/10-runtime-role.sh" | awk '{print $1}')
  jq -se \
    --arg component "$component" \
    --arg reference "$reference" \
    --arg revision "$(jq -er --arg component "$component" '.components[$component].gitCommit' "$manifest")" \
    --arg releaseId "$release_id" \
    --arg imageSource "$image_source" \
    --arg initHash "$init_hash" '
    length == 1 and (.[0] |
      type == "array" and length == 1 and (.[0] |
        (.RepoDigests | type == "array") and
        ([.RepoDigests[] | select(. == $reference)] | length == 1) and
        (.Config | type == "object") and
        (.Config.Labels | type == "object") and
        .Config.Labels["org.opencontainers.image.revision"] == $revision and
        .Config.Labels["org.systema.first-party-license.expression"] == "MIT" and
        (.Config.Labels | has("org.opencontainers.image.licenses") | not) and
        (if $component == "constructum" then
           .Config.Labels["org.systema.release.id"] == $releaseId and
           .Config.Labels["org.systema.image-source-manifest"] == $imageSource and
           .Config.Labels["org.systema.first-party-license.scope"] == "/app/LICENSE" and
           .Config.Labels["org.systema.third-party-compliance.path"] == "/app/THIRD_PARTY_COMPLIANCE"
         elif $component == "postgres" then
           .Config.Labels["org.systema.postgres-init.sha256"] == $initHash and
           .Config.Labels["org.systema.first-party-license.scope"] == "/usr/share/licenses/systema-ops/LICENSE"
         else .Config.Labels["org.systema.first-party-license.scope"] == "/app/LICENSE"
         end)))
  ' "$inspected" >/dev/null \
    || refuse "$component $tier image digest does not carry the exact source labels" || return
}

for component in constructum postgres window mcp chain; do
  verify_component_image "$component" production
  if [[ "$validation_scope" == both ]]; then
    verify_component_image "$component" staging
  fi
done

rendered="$scratch/compose.json"
validation_env=$env_file
if [[ "$validation_scope" == production ]]; then
  "$ops_root/systema/run-production-compose.sh" "$env_file" \
    config --format json >"$rendered"
  jq -e --slurpfile release "$manifest" '
    def image_ref: .repository + "@" + .digest;
    def bind_source($service; $target):
      [$service.volumes[]? | select(.type == "bind" and .target == $target)][0].source;
    $release[0] as $m |
    (.services | keys | sort) == ([
      "systema-postgres", "systema-migrate", "systema-chain", "systema-app",
      "systema-mcp", "systema-window"
    ] | sort) and
    (.services["systema-postgres"].image == ($m.components.postgres.images.production | image_ref)) and
    (.services["systema-app"].image == ($m.components.constructum.images.production | image_ref)) and
    (.services["systema-window"].image == ($m.components.window.images.production | image_ref)) and
    (.services["systema-mcp"].image == ($m.components.mcp.images.production | image_ref)) and
    (.services["systema-chain"].image == ($m.components.chain.images.production | image_ref)) and
    (.services["systema-app"].environment.SYSTEMA_ISS == $m.tiers.production.issuer) and
    (.services["systema-window"].environment.PUBLIC_ORIGIN == $m.tiers.production.publicOrigin) and
    (bind_source(.services["systema-app"]; "/shadow") == $m.tiers.production.recordRoot) and
    (bind_source(.services["systema-app"]; "/laws") == $m.lawbook.installPath)
  ' "$rendered" >/dev/null || {
    echo >&2 "rendered production identity differs from the stack release manifest"
    exit 1
  }
else
  "$ops_root/systema/validate-standalone.sh" "$validation_env" >/dev/null
  docker compose --env-file "$validation_env" --profile production --profile staging \
    -f "$ops_root/systema/compose.yml" config --format json >"$rendered"
  jq -e --slurpfile release "$manifest" '
    def image_ref: .repository + "@" + .digest;
    def bind_source($service; $target):
      [$service.volumes[]? | select(.type == "bind" and .target == $target)][0].source;
    $release[0] as $m |
    (.services | keys | sort) == ([
      "systema-postgres", "systema-migrate", "systema-chain", "systema-app",
      "systema-mcp", "systema-window", "systema-postgres-test",
      "systema-migrate-test", "systema-chain-test", "systema-app-test",
      "systema-mcp-test", "systema-window-test"
    ] | sort) and
    (.services["systema-postgres"].image == ($m.components.postgres.images.production | image_ref)) and
    (.services["systema-postgres-test"].image == ($m.components.postgres.images.staging | image_ref)) and
    (.services["systema-app"].image == ($m.components.constructum.images.production | image_ref)) and
    (.services["systema-app-test"].image == ($m.components.constructum.images.staging | image_ref)) and
    (.services["systema-window"].image == ($m.components.window.images.production | image_ref)) and
    (.services["systema-window-test"].image == ($m.components.window.images.staging | image_ref)) and
    (.services["systema-mcp"].image == ($m.components.mcp.images.production | image_ref)) and
    (.services["systema-mcp-test"].image == ($m.components.mcp.images.staging | image_ref)) and
    (.services["systema-chain"].image == ($m.components.chain.images.production | image_ref)) and
    (.services["systema-chain-test"].image == ($m.components.chain.images.staging | image_ref)) and
    (.services["systema-app"].environment.SYSTEMA_ISS == $m.tiers.production.issuer) and
    (.services["systema-app-test"].environment.SYSTEMA_ISS == $m.tiers.staging.issuer) and
    (.services["systema-window"].environment.PUBLIC_ORIGIN == $m.tiers.production.publicOrigin) and
    (.services["systema-window-test"].environment.PUBLIC_ORIGIN == $m.tiers.staging.publicOrigin) and
    (bind_source(.services["systema-app"]; "/shadow") == $m.tiers.production.recordRoot) and
    (bind_source(.services["systema-app-test"]; "/shadow") == $m.tiers.staging.recordRoot) and
    (bind_source(.services["systema-app"]; "/laws") == $m.lawbook.installPath) and
    (bind_source(.services["systema-app-test"]; "/laws") == $m.lawbook.installPath)
  ' "$rendered" >/dev/null || {
    echo >&2 "rendered production/staging identities differ from the stack release manifest"
    exit 1
  }
fi

echo "Systema local $validation_scope stack release candidate: OK"

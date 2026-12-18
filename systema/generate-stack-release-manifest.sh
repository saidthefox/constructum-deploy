#!/usr/bin/env bash
# Bind an exhaustively verified sealed Constructum release and verifier-produced,
# content-addressed tier evidence into a populated stack-release template. The
# completed manifest is written to stdout.
set -Eeuo pipefail
umask 077

[[ ${1:-} == --tier ]] || {
  echo >&2 "usage: $0 --tier production|both POPULATED-TEMPLATE.json SEALED-CONSTRUCTUM-RELEASE PRODUCTION-EVIDENCE.json [STAGING-EVIDENCE.json]"
  exit 64
}
shift
tier_scope=${1:-}
shift || true
case "$tier_scope" in
  production)
    (($# == 3)) || {
      echo >&2 "usage: $0 --tier production POPULATED-TEMPLATE.json SEALED-CONSTRUCTUM-RELEASE PRODUCTION-EVIDENCE.json"
      exit 64
    }
    ;;
  both)
    (($# == 4)) || {
      echo >&2 "usage: $0 --tier both POPULATED-TEMPLATE.json SEALED-CONSTRUCTUM-RELEASE PRODUCTION-EVIDENCE.json STAGING-EVIDENCE.json"
      exit 64
    }
    ;;
  *)
    echo >&2 "tier must be exactly production or both"
    exit 64
    ;;
esac

template=$1
constructum_release=$2
production_evidence=$3
staging_evidence=${4:-}

inputs=("$template" "$production_evidence")
[[ "$tier_scope" == production ]] || inputs+=("$staging_evidence")
for input in "${inputs[@]}"; do
  [[ -f "$input" && -r "$input" && ! -L "$input" ]] || {
    echo >&2 "input must be a readable regular file, not a symlink: $input"
    exit 66
  }
  size=$(stat -c '%s' -- "$input") || exit 66
  ((size > 0 && size <= 1048576)) || {
    echo >&2 "input is empty or exceeds 1 MiB: $input"
    exit 65
  }
  jq -se 'length == 1' "$input" >/dev/null || {
    echo >&2 "input must contain exactly one JSON document: $input"
    exit 65
  }
done

[[ -d "$constructum_release" && ! -L "$constructum_release" ]] || {
  echo >&2 "sealed Constructum release must be a real directory"
  exit 66
}
package_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
release_identity=$(mktemp)
generated_manifest=$(mktemp)
cleanup() { rm -f -- "$release_identity" "$generated_manifest"; }
trap cleanup EXIT INT TERM HUP
jq -e --arg scope "$tier_scope" '
  .schema == "systema.stack-release.v2" and
  .scope == $scope and
  (.components | type == "object") and
  (if $scope == "production" then
     (.tiers | keys | sort) == ["production"] and
     all(.components[]; (.images | keys | sort) == ["production"])
   else
     (.tiers | keys | sort) == ["production", "staging"] and
     all(.components[]; (.images | keys | sort) == ["production", "staging"])
   end)
' "$template" >/dev/null || {
  echo >&2 "template schema or tier shape differs from --tier $tier_scope"
  exit 65
}
bash "$package_dir/validate-stack-release-manifest.sh" \
  --constructum-release "$constructum_release" >"$release_identity" || {
  echo >&2 "sealed Constructum release failed independent verification"
  exit 65
}

evidence_shape='
  def exact_keys($wanted): (keys | sort) == ($wanted | sort);
  def sha256: type == "string" and test("^[0-9a-f]{64}$");
  def safe_nonnegative_integer:
    type == "number" and floor == . and . >= 0 and . <= 9007199254740991;
  def safe_positive_integer: safe_nonnegative_integer and . >= 1;
  exact_keys([
    "schema", "generatedBy", "environment", "verifier", "recordCut",
    "rulesetAuthorization", "verification"
  ]) and
  .schema == "systema.ruleset-authorization-evidence.v1" and
  .generatedBy == "tools/systema-verify.ts" and
  (.environment == "production" or .environment == "staging") and
  (.verifier | exact_keys([
    "distributionManifestSha256", "packagedCandidateSha256"
  ])) and
  (.verifier.distributionManifestSha256 | sha256) and
  (.verifier.packagedCandidateSha256 | sha256) and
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
  .rulesetAuthorization.legacyUnboundDecisions <= .verification.eventCount and
  (.verification | exact_keys(["verdict", "eventCount"])) and
  .verification.verdict == "VERIFIED" and
  (.verification.eventCount | safe_positive_integer) and
  .verification.eventCount == (.recordCut.head.seq + 1)
'

evidence_tiers=(production)
[[ "$tier_scope" == production ]] || evidence_tiers+=(staging)
for tier in "${evidence_tiers[@]}"; do
  evidence=$production_evidence
  [[ "$tier" == production ]] || evidence=$staging_evidence
  jq -se --arg tier "$tier" \
    'length == 1 and (.[0] | ('"$evidence_shape"') and .environment == $tier)' \
    "$evidence" >/dev/null || {
    echo >&2 "$tier ruleset evidence is malformed, unverified, or internally inconsistent"
    exit 65
  }
done

production_sha=$(sha256sum -- "$production_evidence" | awk '{print $1}')
if [[ "$tier_scope" == production ]]; then
  jq -e \
    --slurpfile constructumRelease "$release_identity" \
    --slurpfile production "$production_evidence" \
    --arg productionSha "$production_sha" '
  def authorization($evidence; $sha):
    {
      evidenceSha256: $sha,
      recordCut: $evidence.recordCut,
      profile: $evidence.rulesetAuthorization.profile,
      legacyFallbackSha256: $evidence.rulesetAuthorization.legacyFallback,
      legacyUnboundDecisions: $evidence.rulesetAuthorization.legacyUnboundDecisions,
      firstPolicySeq: $evidence.rulesetAuthorization.firstPolicySeq,
      nextCommand: {
        rulesetSha256: $evidence.rulesetAuthorization.active.rulesetHash,
        source: $evidence.rulesetAuthorization.active.source
      }
    };
  . as $template |
  $constructumRelease[0] as $constructumRelease |
  $production[0] as $production |
  select(
    $constructumRelease.schema == "systema.constructum-sealed-release.v1" and
    $production.verifier.distributionManifestSha256 ==
      $template.verifier.distributionManifestSha256 and
    $production.verifier.packagedCandidateSha256 ==
      $template.rulesets.packagedCandidateSha256
  ) |
  .components.constructum.gitCommit = $constructumRelease.gitCommit |
  .components.constructum.release = {
    releaseId: $constructumRelease.releaseId,
    imageSourceManifestSha256: $constructumRelease.imageSourceManifestSha256
  } |
  .tiers.production.rulesetAuthorization =
    authorization($production; $productionSha) |
  .rulesets.requiredRetainedSha256 = ([
    .rulesets.packagedCandidateSha256,
    $production.rulesetAuthorization.legacyFallback,
    $production.rulesetAuthorization.active.rulesetHash
  ] | unique | sort)
  ' "$template" >"$generated_manifest" || {
    echo >&2 "production evidence verifier/candidate bindings differ from the populated template"
    exit 65
  }
else
  staging_sha=$(sha256sum -- "$staging_evidence" | awk '{print $1}')
  jq -e \
    --slurpfile constructumRelease "$release_identity" \
    --slurpfile production "$production_evidence" \
    --slurpfile staging "$staging_evidence" \
    --arg productionSha "$production_sha" \
    --arg stagingSha "$staging_sha" '
    def authorization($evidence; $sha):
      {
        evidenceSha256: $sha,
        recordCut: $evidence.recordCut,
        profile: $evidence.rulesetAuthorization.profile,
        legacyFallbackSha256: $evidence.rulesetAuthorization.legacyFallback,
        legacyUnboundDecisions: $evidence.rulesetAuthorization.legacyUnboundDecisions,
        firstPolicySeq: $evidence.rulesetAuthorization.firstPolicySeq,
        nextCommand: {
          rulesetSha256: $evidence.rulesetAuthorization.active.rulesetHash,
          source: $evidence.rulesetAuthorization.active.source
        }
      };
    . as $template |
    $constructumRelease[0] as $constructumRelease |
    $production[0] as $production |
    $staging[0] as $staging |
    select(
      $constructumRelease.schema == "systema.constructum-sealed-release.v1" and
      $production.verifier.distributionManifestSha256 ==
        $template.verifier.distributionManifestSha256 and
      $staging.verifier.distributionManifestSha256 ==
        $template.verifier.distributionManifestSha256 and
      $production.verifier.packagedCandidateSha256 ==
        $template.rulesets.packagedCandidateSha256 and
      $staging.verifier.packagedCandidateSha256 ==
        $template.rulesets.packagedCandidateSha256
    ) |
    .components.constructum.gitCommit = $constructumRelease.gitCommit |
    .components.constructum.release = {
      releaseId: $constructumRelease.releaseId,
      imageSourceManifestSha256: $constructumRelease.imageSourceManifestSha256
    } |
    .tiers.production.rulesetAuthorization = authorization($production; $productionSha) |
    .tiers.staging.rulesetAuthorization = authorization($staging; $stagingSha) |
    .rulesets.requiredRetainedSha256 = ([
      .rulesets.packagedCandidateSha256,
      $production.rulesetAuthorization.legacyFallback,
      $production.rulesetAuthorization.active.rulesetHash,
      $staging.rulesetAuthorization.legacyFallback,
      $staging.rulesetAuthorization.active.rulesetHash
    ] | unique | sort)
  ' "$template" >"$generated_manifest" || {
    echo >&2 "tier evidence verifier/candidate bindings differ from the populated template"
    exit 65
  }
fi

bash "$package_dir/validate-stack-release-manifest.sh" \
  --structural "$generated_manifest" >/dev/null || {
  echo >&2 "generated release manifest violates the release-manifest schema"
  exit 65
}
cat -- "$generated_manifest"

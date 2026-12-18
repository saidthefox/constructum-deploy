# Systema Constructum standalone release

`compose.production.yml` is the closed production-only release definition.
`compose.yml` is the Systema-only dual-tier definition for an intentionally
supplied production plus public-staging release. Both contain only PostgreSQL,
migration, Constructum, chain, MCP, and Window services and never build
application images or mount application source. Images are explicit,
digest-qualified release inputs; building, publishing, promoting, deploying,
and restarting remain separate operator actions.

> **Read this first (2026-12-14).** This document is the package's contract and its validators'
> manual, written on 2026-09-14. It is not a description of how the homelab's production stack
> runs today:
>
> - There is no staging realm (retired 2026-09-14). `compose.yml`, `.env.example` and every
>   `both` path are kept for a rebuilt realm.
> - The homelab's production stack is started from the private overlay in the private Docker
>   repository, which also publishes the app on loopback and on the LAN agent door (port
>   3009) for the host's operations jobs. The runner described below is the release-validation
>   contract and the path for a standalone install.
> - This package moved out of the Docker repository on 2026-09-25. Where the text says "this
>   Docker operations repository" or `docker-ops`, read `constructum-deploy`.
> - The legacy-backup audit, the existing-role migration and the host-path migration were
>   one-time parts of the September 2026 rollout, kept here for a rebuild.
> - Releases are installed from sealed releases by the keeper's root install scripts; the
>   application repository's `tools/ops/README.md` describes that boundary.

The homelab's private deployment overlay (`docker-compose.yml` at the root of the Docker
repository) is not part of this package, and this repository's root does not hold it. `validate-standalone.sh` checks only this directory
and is the release-facing contract; `test-standalone.sh` can be run from an
extracted copy without access to any parent repository. Operators retaining the
private overlay may explicitly run `./test-systema-private-overlay.sh` from the Docker
repository's root, where that check stayed. That compatibility check is outside the public-package
contract.

## License and package boundary

The software contained in this `systema/` standalone package is available under the
[MIT License](LICENSE). Keep that license file with source archives and derivative distributions,
including the packaged PostgreSQL image. This grant is intentionally scoped to this directory: the
repository-root Compose overlay and sibling homelab services are private deployment material, are
not part of the standalone distribution, and receive no license from `systema/LICENSE`.

Third-party container images and dependencies remain subject to their own licenses. Component-scoped
`org.systema.first-party-license.*` labels describe this package's grant and exact in-image license
path. The standard whole-image `org.opencontainers.image.licenses` annotation is deliberately absent:
the aggregate image also contains PostgreSQL, Alpine, and their separately licensed dependencies.

`validate-stack-release-manifest.sh` binds that contract to the rest of one
candidate stack. It reads every already-present component image from the local
Docker engine by its exact repository digest; it does not contact registries,
pull images, change selectors, or start services.

## Backup boundary and legacy preflight

Do not archive the private repository root, the private Docker repository, or a live deployment
tree as a release source backup. Those trees can contain runtime `.env` files,
credentials, databases, and unrelated private services. From an immutable
installed operations release, `backup-standalone-source.sh` archives only this
standalone `systema/` package. `standalone-source-policy.json` is the one exact,
byte-sorted path/type/source-mode/archive-mode roster enforced independently by
both creator and verifier. The creator requires a canonical, disjoint,
caller-owned
output directory with exact mode `0700`; sets `umask 077`; rejects linked,
special, hard-linked, non-portable, incorrectly owned or moded, missing, and
unlisted source entries; creates the archive from a closed package roster and
NUL-delimited inventory; compares the source before and after; validates the
gzip plus every tar member's name, type, normalized metadata, size, and SHA-256
against that inventory; writes and verifies mode-`0600` staged files, locks the
completed files/directories to `0400`/`0500`, fsyncs the staged generation, and
atomically renames it into place.

For a root-owned production archive root, create it deliberately and invoke
the exact immutable release leaf, never a mutable checkout or `current` link:

```sh
sudo install -d -o root -g root -m 0700 /var/backups/systema/source
sudo /opt/systema/releases/ops/<ops-git-commit>/systema/backup-standalone-source.sh \
  /var/backups/systema/source
sudo /opt/systema/releases/ops/<ops-git-commit>/systema/verify-standalone-source-backup.sh \
  --expected-digest <digest-recorded-outside-this-backup-root> \
  /var/backups/systema/source/<reported-generation>
```

This archive intentionally contains no runtime configuration, credentials,
canonical records, databases, or recovery data. It is not a system recovery
set. The path/roster policy cannot detect a secret value hidden inside an
otherwise valid source file; clean-commit review and secret scanning remain
release inputs. Application-state recovery remains the separate realm-scoped Constructum
operations job: that job must run from its immutable release, use its dedicated
read-only database capability, checksum and atomically promote a complete
generation, and keep the production office-key bundle only as a separately
encrypted envelope.

The reported generation digest must be copied to an independently protected
release record or external attestation before it is later used with
`--expected-digest`. Internal checksums prove consistency, not independent
authenticity: a custodian able to rewrite the backup and its local identity can
rewrite every value stored beside it.

Before migrating a host that ever ran a broad legacy backup job, run the
read-only bounded audit from the exact release leaf. It checks the known
historical Systema backup directories and filename patterns for unsafe owners,
modes, links, empty artifacts, and every retired whole-tree archive. For a
contained archive only, it also checks bounded tar metadata for malformed or
unsafe member types and secret-like member names. Parsing is deferred while the
path, owner, exact mode, link count, or size is unsafe, so first contain and
quiesce the legacy job and then rerun the audit. It never extracts an archive
and reports only aggregate reason codes, not member names or contents:

```sh
sudo /opt/systema/releases/ops/<ops-git-commit>/systema/audit-legacy-backups.sh
```

Any finding is a release blocker. The tool changes nothing, and its exact-path
scope is not proof that no other cron job, timer, archive root, remote copy, or
snapshot exists. Every matching retired whole-tree `docker-*.tar.gz` blocks
even when its member names evade the secret-like heuristic. Follow the
containment and rotation procedure in
[HOST-PATH-MIGRATION.md](HOST-PATH-MIGRATION.md), inventory every scheduler and
destination separately, and preserve the audit result in a mode-`0600` private
incident/release dossier if evidence retention is required.

## Validate before deployment

Requirements are `/bin/bash` with privileged mode support, Python 3, Git, GNU
coreutils/findutils/tar, gzip, `jq`, and Docker
Compose v2. For production, copy `.env.production.example` to an exact,
root-owned release file such as
`/etc/systema/compose/releases/<release-id>.env`, replace every placeholder,
and restrict it to mode `0600`. For a dual-tier release, start from
`.env.example` and replace every placeholder. Invoke that exact file; do not
select configuration through a mutable `current` symlink.

Production has a first-class runner because Compose interpolates inactive
profiles before selecting one. The runner reads the closed production Compose
projection and production-only environment, validates that complete topology,
and passes only the production profile to Compose. It rejects staging
assignments and accepts no profile, file, environment, project, or
staging-service override. Ambient Compose and Systema variables are removed,
ambient Docker host/context selectors are rejected, and the command uses the
local default Docker context plus the fixed `systema-constructum` project name:

```sh
./systema/run-production-compose.sh \
  /etc/systema/compose/releases/<release-id>.env config --quiet
./systema/validate-vote-revision-evidence.sh \
  production /etc/systema/compose/releases/<release-id>.env \
  > /var/backups/systema/recovery/<cut-id>/production-vote-revision-runtime-selection.json
./systema/test-standalone.sh
```

For an intentionally rebuilt dual-tier release, use a complete environment and
run `validate-standalone.sh` plus the evidence preflight for each supplied tier.

Run the evidence preflight separately for the tier being rendered or started;
use `production` only in the approved production window. Its JSON output
contains paths and digests, never judgment prose. The evidence file must already
have been installed by the stopped-cut procedure below. Redirect the report to
the private recovery dossier, never a public or canonical tree.

The deliberately unusable example can be checked without weakening normal
deployment validation:

```sh
./systema/validate-standalone.sh --structural ./systema/.env.example
```

The validator fails closed on an empty environment, malformed or duplicate
assignments, recognizable placeholders, mutable images, reused capabilities,
unsafe public-staging switches, cross-tier networks, missing resource/security
controls, non-loopback or colliding PostgreSQL backup ports, ambiguous MCP
dependencies, an MCP browser-origin policy that differs from its tier's exact
Window origin, a host-mounted PostgreSQL initializer, or missing, reused,
malformed, cross-tier, broad, writable, or implicitly created judgment-evidence
bindings. The separate host preflight rejects absent or linked evidence,
unexpected ownership/modes, a byte-hash mismatch, and a mismatched semantic
digest selector.
It snapshots the mode-0600 environment once and renders secrets only into a
private temporary directory, deleting both temporary files on exit. Docker
still stores container environment values in its engine metadata;
the Docker host and its administrators are therefore inside the custodial trust
boundary. Moving app configuration to file-backed secrets requires application
support and must not be claimed by this package today.

Render an intentionally supplied staging tier only from a complete dual-tier
environment. Render production through the production runner, including for the
real `pull` and `up` commands after approval:

```sh
docker compose --env-file /etc/systema/compose/releases/<release-id>.env \
  --profile staging -f systema/compose.yml config --quiet

./systema/run-production-compose.sh \
  /etc/systema/compose/releases/<release-id>.env config --quiet
```

The commands above only render configuration. A real `pull` or `up` is an
explicit deployment action and should follow verified production backup and a
recorded digest promotion. A disposable rebuilt staging rehearsal may be added,
but old staging is not production release authority. Immediately before any
`up`, rerun the scope-appropriate Compose runner/validator and
`validate-vote-revision-evidence.sh` from the exact manifest-bound ops release.

## Cross-stack release manifest

No individual repository commit proves which complete stack was reviewed.
`stack-release-manifest.schema.json` therefore defines one closed, version-2
release envelope. `stack-release-manifest.example.json` is the deliberately
unusable production template; `stack-release-manifest.both.example.json` is the
equally unusable dual-tier template. `scope: "production"` explicitly means no
staging fields or artifacts were supplied. `scope: "both"` requires the whole
staging configuration and rejects every partial form. A completed manifest
binds:

- exact clean Git commits for Constructum, Window, MCP, chain, and this Docker
  operations repository;
- the production Compose projection, production environment template, and
  production runner in every scope; a `both` envelope additionally binds the
  dual-tier Compose file, environment template, and standalone validator;
- the independently checked, exhaustive Constructum sealed-release ID and the
  exact `RELEASE.image-source.sha256` digest bound by that release;
- repository-plus-`sha256` image identities for Constructum, PostgreSQL,
  Window, MCP, and chain in every supplied tier, with every image inspected at
  its exact reference for the matching source-revision and scoped first-party MIT labels, while
  rejecting the misleading whole-image MIT annotation; Constructum also
  binds its sealed release and image-source labels, while PostgreSQL binds the
  packaged initializer hash and Docker ops revision;
- the exact `FILES.sha256` digest and future install leaf for the standalone
  verifier and lawbook distributions; the verifier manifest is first-class output of its
  generator, while the lawbook manifest is built from its reviewed closed file roster;
- the packaged final-candidate ruleset and the exact retained ruleset artifacts
  needed by the candidate;
- for each supplied tier, the verifier-folded record genesis/head/state cut and the
  record-authorized next-command ruleset, including whether authority came
  from the historical fallback or a recorded dial;
- the production issuer, origin, record, publication, and witness identity, and
  the corresponding staging identity only when scope is `both`;
  and
- hashes of the scope-appropriate release validators, manifest generator,
  schema, and host-path migration contract, plus the fixed `/opt`, `/var/lib`,
  `/var/backups`, and `/etc` topology. The exact clean ops commit also binds the
  judgment-evidence host preflight.

Copy the example to a protected candidate directory. Populate it only from a
clean local checkout, the digest-qualified output of the reviewed image build,
the complete sealed Constructum release used by that build, and locally present
lawbook/verifier distributions. Before validation, explicitly pull or otherwise
retain every supplied component `repository@sha256:...` identity in the local
Docker engine; the validator will not fetch it. Obtain a production
`systema.ruleset-authorization-evidence.v1` document from the bound standalone
verifier at the exact record cut being released. Obtain staging evidence only
for scope `both`. Do not infer a
ruleset from the environment name: production and staging can independently be
on a legacy fallback or a recorded dial, and the packaged candidate need not be
authorized for the next command. Do not infer a commit from a tag or enter a
digest that has not been retained in build evidence.

The standalone verifier must be generated once with the Constructum
`tools/build-verify-pkg.ts` source. Its closed `systema.verify-package-sources.v3`
provenance inventories every generated path and expected mode. The only null output hashes are
the declared `SELF` edge for `SOURCES.json` and `MANIFEST` edge for `FILES.sha256`:
`FILES.sha256` hashes `SOURCES.json` and every other output, excludes itself, and its exact SHA-256
is the external distribution identity. Do not make a second generic `FILES.sha256` after
generation; that result is not a generated verifier distribution and validation rejects it.
The leaf intentionally contains no `node_modules`. Operational replay uses the selected sealed
Constructum release's `tools/ops/run-installed-verifier.sh`: it revalidates both immutable inputs
and runs `<verifier-leaf>/verify.ts` with the sealed release's TSX runtime. It must not run the
release copy of `tools/systema-verify.ts` while merely reporting the leaf's digest.

The evidence document is a closed JSON object. It identifies the verifier
distribution and packaged candidate, names the environment, commits the record
genesis plus exact event head and version-2 folded state hash, carries the
verifier's `rulesetAuthorization` result unchanged (`legacyFallback`,
`firstPolicySeq`, and prospective `active` selector), and records a `VERIFIED`
event count. The validator rejects operator-added assertions and internally
inconsistent fallback/dial claims.

After populating the image and other non-ruleset fields plus
`rulesets.packagedCandidateSha256`, bind the sealed release and the
scope-appropriate evidence. The generator independently checks the sealed release's
exhaustive manifest, derives its commit/release/image-source identities, copies
the exact folded cuts and authorization results, computes a sorted closed list
of candidate/fallback/next-command rulesets named by the envelope, and commits
the exact supplied ruleset-evidence bytes by SHA-256. It writes only to stdout.
The production form neither accepts nor opens a staging evidence path:

```sh
bash ./systema/generate-stack-release-manifest.sh \
  --tier production \
  /secure/candidate/populated-template.json \
  /secure/candidate/sealed-constructum-release \
  /secure/candidate/production-ruleset-evidence.json \
  > /secure/candidate/stack-release.json

bash ./systema/generate-stack-release-manifest.sh \
  --tier both \
  /secure/candidate/populated-both-template.json \
  /secure/candidate/sealed-constructum-release \
  /secure/candidate/production-ruleset-evidence.json \
  /secure/candidate/staging-ruleset-evidence.json \
  > /secure/candidate/stack-release-both.json
```

The template remains structurally testable while its zeros and example
registry make normal validation fail closed:

```sh
bash ./systema/validate-stack-release-manifest.sh \
  --structural ./systema/stack-release-manifest.example.json
```

Normal candidate validation deliberately requires every local input in its
declared scope. The production form has no staging evidence argument, does not
inspect a staging image, and renders production through the bound production
runner. The final argument is the clean Docker operations checkout whose HEAD
and topology bytes the manifest names:

```sh
bash ./systema/validate-stack-release-manifest.sh \
  --tier production \
  /secure/candidate/stack-release.json \
  /secure/candidate/production.env \
  /path/to/clean/constructum \
  /secure/candidate/sealed-constructum-release \
  /path/to/clean/constructum-window \
  /path/to/clean/constructum-mcp \
  /path/to/clean/constructum-chain \
  /path/to/lawbook-distribution \
  /path/to/verifier-distribution \
  /secure/candidate/production-ruleset-evidence.json \
  /path/to/clean/docker-ops

bash ./systema/validate-stack-release-manifest.sh \
  --tier both \
  /secure/candidate/stack-release-both.json \
  /secure/candidate/systema-both.env \
  /path/to/clean/constructum \
  /secure/candidate/sealed-constructum-release \
  /path/to/clean/constructum-window \
  /path/to/clean/constructum-mcp \
  /path/to/clean/constructum-chain \
  /path/to/lawbook-distribution \
  /path/to/verifier-distribution \
  /secure/candidate/production-ruleset-evidence.json \
  /secure/candidate/staging-ruleset-evidence.json \
  /path/to/clean/docker-ops
bash ./systema/test-stack-release-manifest.sh
```

Production requires only `LAWS.md` and
`SYSTEMA-CONSTRUCTUM-ORIENTATION.md`; its Compose projection selects exactly
those runtime paths. A reviewed content-addressed lawbook distribution may also
retain `LAWS-staging.md` as inert historical/test documentation, but production
does not interpret or select it. The tests also validate a production lawbook
distribution in which that file is absent.

The validator rejects extra or missing fields, dirty or commit-mismatched
repositories, tags or malformed digests, mutable install paths, incomplete or
modified sealed-release/distribution manifests, a sealed release whose commit
or image-source identity differs from the envelope, sealed source bytes that do
not exactly reproduce the claimed clean commit, owner-only or otherwise
unnormalized release modes that an installed unprivileged runtime could not
read, absent/unindexed rulesets, a verifier whose v3 generated provenance is not exhaustive,
whose bytes or modes disagree with that provenance, which does not name the packaged candidate,
or which does not carry every required retained
ruleset, altered or cross-tier authorization evidence, a scope mismatch or
partial staging envelope, inconsistent
fallback/dial claims, ops byte drift,
Compose/environment image drift, production/staging identity swaps, a missing
local component digest, and any exact-digest image whose immutable source,
release, image-source, or PostgreSQL-initializer label differs from the
independently checked input. It snapshots release configuration and renders
Compose only inside a private temporary workspace, then removes that workspace
on exit.

This proves that the named local bytes agree, that the locally retained exact
component image digests carry the expected immutable labels, and that the
release manifest faithfully transcribes the bound verifier result. The Docker
daemon and its local content store are therefore inside this validation trust
boundary. Labels bind an image's claim to the independently checked release;
they are not a signed build attestation. This validation does not itself rerun
the record, prove that a registry currently serves the inspected digest, prove
the build execution that produced it, or prove that a remote signature is
valid. Preserve the evidence documents beside the manifest, rerun the bound
verifier as an independent promotion gate, and keep build attestation/SBOM and
registry-signature verification as additional gates. Successful manifest
validation is not permission to install, select, sign, restart, or deploy
anything.

Every change to release preparation or image construction invalidates earlier
release IDs and application-image evidence even when the Git revision label is
familiar. Generate this envelope only from the final, runnable sealed release
and the exact post-change image digests intended for promotion; never carry an
older build's IDs forward.

The stack manifest binds the Compose wiring and environment-template keys by
explicit file hash and binds the host preflight through the exact clean ops
commit. It deliberately does not embed the private, database- and
record-cut-specific judgment repair artifact. The private promotion dossier
must bind, per supplied tier, the stack-manifest SHA-256 and Constructum release ID,
semantic evidence digest, exact evidence-file SHA-256, database instance,
record prefix/head, repair and restore receipts, host/container paths, and
observed numeric owner/mode. The exact release environment repeats the semantic
and file digests. Treat changing either value as a new reviewed selection, not
an in-place configuration edit.

## Immutable PostgreSQL initialization

The ordinary PostgreSQL image does not contain Systema's five-role bootstrap.
Build a dedicated image from `postgres-image/Dockerfile`, using an already
reviewed `postgres:16-alpine` base selected by digest and a digest-pinned Dockerfile frontend. The build helper requires
a clean Docker ops checkout and rejects a tag-only base. It resolves an exact
`HEAD` commit and exports that commit's `systema/` Git objects with fixed archive modes and commit
timestamps before invoking BuildKit. Checkout mtimes, ignored files, and local `tar.umask`
configuration therefore cannot affect the build. A deny-by-default `.dockerignore` limits the
effective Docker context to the Dockerfile, initializer, and license.

Create two new artifacts outside the source repository and compare them before promotion:

```sh
revision="$(git rev-parse --verify 'HEAD^{commit}')"
artifact_dir="/var/tmp/systema-postgres-artifacts-$revision"
test ! -e "$artifact_dir"
install -d -m 0700 "$artifact_dir"
base='postgres:16-alpine@sha256:<reviewed-base-digest>'
./systema/build-postgres-image.sh \
  "$base" "$artifact_dir/systema-postgres-a.oci.tar"
./systema/build-postgres-image.sh \
  "$base" "$artifact_dir/systema-postgres-b.oci.tar"
cmp "$artifact_dir/systema-postgres-a.oci.tar" \
  "$artifact_dir/systema-postgres-b.oci.tar"
sha256sum "$artifact_dir"/*.oci.tar
```

Each invocation selects `linux/amd64`, uses the supplied immutable base digest, pulls that exact
base, disables BuildKit's default provenance index, rebuilds without cache, passes the commit time
as `SOURCE_DATE_EPOCH`, and uses `rewrite-timestamp=true`. It creates a new mode-`0600`,
single-platform OCI archive, refuses an existing or in-repository output, and never loads, tags,
pushes, runs, starts, restarts, selects, or deploys the result. For a regression audit that must not
invoke Docker, run `./systema/build-postgres-image.sh --export-context OUTPUT.tar`; it emits the
same normalized Git-object context consumed by the build.

The helper checks the retained archive without loading it: every OCI descriptor and layer digest,
the single Linux/amd64 manifest, commit timestamp, runtime user, revision and scoped-license labels,
initializer digest, exact first-party layer roster, file bytes/modes/owners, and absence of
credential-bearing environment keys or credential/database-shaped first-party files. It prints the
manifest, config, normalized-context, initializer, license, and whole-archive digests for release
evidence. Produce provenance and an SBOM separately and bind them to that manifest digest; adding
an attestation would create a different top-level OCI identity.

After those offline checks, use a separately reviewed, explicit publication step, resolve the
registry digest, and place only `registry/name@sha256:<digest>` in the two PostgreSQL image
variables. Building this archive is not permission to publish or deploy it. The
standalone package does not build Constructum, Window, MCP, or chain images;
their release pipelines must likewise disable nondeterministic default
provenance when claiming a reproducible platform digest, or retain and bind the
attestation index as a distinct artifact rather than confusing its digest with
the runnable platform image. The Compose services test that the packaged
initializer exists before invoking the
official entrypoint. They do not bind `postgres-init/` from a mutable checkout.
The validator also rejects such a bind. The image carries scoped
`org.systema.first-party-license.expression=MIT` and
`org.systema.first-party-license.scope=/usr/share/licenses/systema-ops/LICENSE` labels and keeps that
exact license readable at the named path; all are checked in the OCI archive after the build. The whole-image OCI
license annotation is absent because it would misdescribe the third-party base. The Dockerfile sets
uid/gid `70:70`, matching the Alpine base selected by this contract; changing base family or uid is
a new packaging decision and requires corresponding tests and documentation.

On an empty data directory, the packaged initializer creates:

- `systema_admin`, the maintenance-only bootstrap account;
- `systema_migrator`, owner of the database/schema and migration objects;
- `systema`, the DML-only long-running application role;
- `systema_backup`, a read-only dump role with database connect, schema usage,
  and current/default table and sequence select privileges; and
- `systema_diagnostics`, a separately credentialed read-only role with database connect and
  schema usage only at bootstrap. The application migration grants it SELECT on the exact public
  columns consumed by the live projection-parity runner; it cannot read API/session/private-key
  columns and receives no default privilege on future tables.

Only PostgreSQL receives the admin password. One-shot migrate services receive
the owner URL, and app services receive the runtime URL. No service receives
`ADMIN_SEED_PASSWORD`. The app image must itself have a runtime-only default
command; inspect that image configuration during release attestation because
Compose cannot make an implicitly migrating image safe outside this project.

For an existing database, rehearse `postgres-existing-role-migration.sql` on a
restored copy before selecting this release. That migration is intentionally not
mounted or run automatically. It reads the generic process variables
`POSTGRES_DB`, `SYSTEMA_DB_ADMIN_PASSWORD`,
`SYSTEMA_DB_MIGRATOR_PASSWORD`, `SYSTEMA_DB_RUNTIME_PASSWORD`, and
`SYSTEMA_DB_BACKUP_PASSWORD`, and `SYSTEMA_DB_DIAGNOSTICS_PASSWORD`; explicitly
map those to one tier's external release values in the short-lived operator
shell, connect as the legacy `systema` cluster superuser, and clear them
afterward. The migration proves that this is the pinned OID-10 bootstrap role, transfers every
supported public-schema object to `systema_migrator`, renames the unavoidable bootstrap
superuser to the passwordless, `NOLOGIN` `systema_legacy_bootstrap`, and creates a fresh DML-only
`systema` role. It refuses active legacy client sessions, unexpected user schemas, object kinds,
or non-system extensions. Never source the whole release environment into a general shell. The
seed process is not reconstruction and must not be run against canonical history.

Exercise that exact upgrade—including enum, table, sequence, routine, default-grant, and negative
capability checks—against a disposable locally cached base image with:

```sh
SYSTEMA_POSTGRES_TEST_BASE_IMAGE='postgres:16-alpine@sha256:<reviewed-base-digest>' \
  ./systema/test-postgres-existing-role-migration.sh
```

The test uses `--pull=never` and destroys only its own uniquely named container and volume.

## Filesystem contract

The release uses standard, root-owned ancestors so no application deployment
ever needs ownership of `/srv`, `/opt`, `/var`, or `/etc`:

| Class | Exact root | Contract |
| --- | --- | --- |
| immutable release definitions | `/opt/systema/releases/{constructum,ops,stack}/<content-id>` | namespace each artifact class; root-owned and read-only after verification; invoke the exact leaf |
| immutable law | `/opt/systema/lawbooks/<manifest-sha256>` | root-owned, no symlinks; exact digest leaf is bound read-only |
| mutable container-private data | `/var/lib/systema/containers` | only the individual service leaves are writable |
| canonical records | `/var/lib/systema/records/{prod,staging}` | shared with the publisher, replayer, backup, and watchdog under the record-reader contract |
| public generations | `/var/lib/systema/{public,witness}` | external publishers write generations; Window receives read-only parents |
| sealed chain input | `/var/lib/systema/chain/archive` | production receives this archive read-only |
| checkpoint success marker | `/var/lib/systema/containers/status/production/checkpoint/last-success.json` | overview receives this non-secret, controller-written file read-only; never mount the signer ledger |
| judgment-revision evidence | `/etc/systema/evidence/{production,staging}/<file-sha256>/vote-revision-repair.json` | private stopped-cut evidence; content-addressed host leaf, one exact tier file bound read-only |
| authority/configuration | `/etc/systema` | root-owned; narrowly readable files and exact release environment files |
| recovery evidence | `/var/backups/systema/recovery` | backup-only, never mounted into an application container |

`SYSTEMA_LAWBOOK_DIR` must be exactly
`/opt/systema/lawbooks/<64-lowercase-hex-digest>`. The digest is SHA-256 of a
byte-sorted `FILES.sha256` manifest that covers every regular lawbook file other
than the manifest itself. The directory contains that manifest plus the exact
`LAWS.md` and `SYSTEMA-CONSTRUCTUM-ORIENTATION.md` selected by the release.
Scope `both` also requires `LAWS-staging.md`; production scope neither requires
nor interprets it. A name such as `current`, a checkout path, or any
compatibility symlink is rejected as mutable authority.

Node services run as `1000:1000`; PostgreSQL runs as `70:70`. Beneath
`/var/lib/systema/containers`, pre-create the production and staging PostgreSQL
leaves as `0700 70:70`; create each messages leaf and the staging `coin-chain`
and `melt-requests` leaves as `0750 1000:1000`. The staging melt-status leaf is
readable by uid 1000 but writable only by the external Forge controller.

The two lifecycle directories are deliberately outside mutable application
state at `/etc/systema/credentials/{production,staging}/forge-lifecycle`. Each
contains only the tier-specific receipt-admission `token`; the directory is
root-owned with the minimum read/traverse ACL required by container uid 1000,
and the token is read-only in the container. Tier isolation also relies on each
container receiving only its own bind. Never reuse the token as an app, signer,
or operator credential.

The retained judgment-revision evidence is also outside mutable application
state. The original repair artifact remains mode `0600` in its private recovery
dossier. Install a byte-identical runtime copy at
`/etc/systema/evidence/<tier>/<file-sha256>/vote-revision-repair.json`: the
`evidence`, tier, and digest directories are `0700 root:root`, and the file is
exactly `0440 root:1000` with one link. Root-only host ancestors prevent the
host's numeric gid 1000 from browsing private evidence; the app can read only
the one file Docker binds directly into its container. Never mount an evidence
parent directory, reuse one tier's file or digest in the other tier, overwrite
an existing digest leaf, or make the prose world-readable.

Compose forwards the application's exact
`SYSTEMA_VOTE_REVISION_EVIDENCE_FILE` and
`SYSTEMA_VOTE_REVISION_EVIDENCE_DIGEST` settings and an operations-only raw-file
digest. The app's startup command is a fail-closed wrapper: it verifies the
exact file bytes, invokes the application's full evidence and applicability
validator, and only then `exec`s Next. `bind.create_host_path: false` also makes
an absent host file a startup error rather than an empty Docker-created
directory. This is intentionally part of both normal app services—not a repair
sidecar—because those processes build the public judgment/history views.

Canonical records live exactly at `/var/lib/systema/records/prod` and
`/var/lib/systema/records/staging`. For a container-only start they can begin as
`0750 1000:1000`. Before enabling host operations, use the Constructum installer
to establish its `systema-record-readers` group, set directories to `2750` and
files to `0640`, and verify inheritance. Do not introduce an alternate
Compose-only record path or a world-readable shortcut.

`SYSTEMA_PROD_CHAIN_ARCHIVE_DIR` is exactly
`/var/lib/systema/chain/archive`. The production chain copies its verified
`chain.db` and optional `chain.db-wal` from that read-only archive into a bounded
tmpfs, starts sealed, and receives no chain write token. Staging alone receives
one scoped app-writer token and a persistent chain directory.

An existing host must follow [HOST-PATH-MIGRATION.md](HOST-PATH-MIGRATION.md).
That procedure inventories first, rejects symlinked ancestors and leaves, makes
final copies and hashes under a stopped-writer cut, and retains the old trees.
Do not `mv` or delete canonical data as part of a path migration.

Publication paths deliberately mount the parent, not a current generation
directory:

| Host | Container | Selected path |
| --- | --- | --- |
| `$SYSTEMA_PUBLIC_ROOT` | `/log-public` | prod `/log-public/prod`; staging `/log-public/staging` |
| `$SYSTEMA_WITNESS_ROOT` | `/witness-public` | prod `/witness-public/prod`; staging `/witness-public/staging` |

The publisher may atomically replace `$SYSTEMA_PUBLIC_ROOT/prod` or `staging`
with a symlink to a complete generation under the same mounted parent; Window
sees the new link without retaining the old directory inode. Use the same model
for witness publication. Both parent paths and selected public files must be
traversable/readable by uid 1000, while remaining non-writable in Window through
read-only binds. Never place keys, lifecycle tokens, scratch data, or private
receipts beneath either public root.

## Environment and authority isolation

Every service has `SYSTEMA_ENVIRONMENT` fixed to exactly `production` or
`staging`. App provenance is explicit through `BEDROCK_MANIFEST_PATH`. Production
sets `LINEAGES_DOOR=1`, keeping the court's Lineage door open as the keeper chose
(Law 38c, ratified 2026-09-15); staging may set it to `0` or `1`. The deprecated alias
`LINEAGES_STAGING` is refused in release configuration. The instance door is not
authority by itself: the canonical `LINEAGES_OPEN` dial and the court key still
gate every charter and admission. Public staging fixes `TEST_HUMAN_MODE=0` and receives no
`TEST_HUMAN_KEY`. Simulated humans are a staging-only test-fixture capability.
This package intentionally ships no fixture override, so it cannot be enabled
by filling in an environment value.

Nudge, gallery, and house-link override use three distinct keys in each tier. Database admin,
migration, runtime, backup, and live-diagnostic access likewise use
five distinct credentials. The validator rejects any reuse among these database credentials,
session credentials, chain-key wrapping keys, and the staging chain writer. It
also rejects production/staging reuse. Keep verifier, relayer, blockchain signer,
and publication credentials outside every long-running app container.

Production and staging use separate internal database and backend networks, plus one
non-internal edge network per tier, joined only by the app and Window, for ingress and for the
app's outbound calls (the two Forge RPC providers).
Only each app joins its database network. Window, MCP, and chain cannot reach
PostgreSQL directly, and no container bridges tiers. In this package, Window and PostgreSQL are
the only services with host ports (the homelab overlay adds the app's, as the note at the top says).
`SYSTEMA_PROD_FORGE_RPC_URL` and `SYSTEMA_PROD_FORGE_CROSSCHECK_RPC_URL` (a second provider on a
different host) are both required by `compose.production.yml`; the production runner checks only
that they are set, and the app admits a Forge receipt only when both providers return the same finalized facts. Every PostgreSQL port is explicit, unique by
tier, and IPv4-loopback-only so the immutable host backup job can connect with
the dedicated `systema_backup` credential and the immutable parity job can connect with the
column-limited `systema_diagnostics` credential, both without a root-equivalent container socket.
Window is also loopback-only for an externally managed TLS and
abuse-protection ingress. Never publish a PostgreSQL host port on a LAN address.

## Cache and rate-limit boundary

There is intentionally no Redis service in this definition. Current Window and
MCP releases implement bounded in-process caches and rate-limit maps and have no
Redis adapter. Adding an unused Redis container would create a false claim of
shared or durable enforcement. Consequently this contract assumes one Window
and one MCP replica per tier: limits reset on restart and are not coordinated
across replicas. Horizontal scaling requires first implementing and testing a
fail-closed shared backend, then adding a digest-pinned, authenticated, internal,
resource-limited Redis service as a separately reviewed change.

Window accepts `CF-Connecting-IP` as its caller identity. The external ingress
must remove any client-supplied copy and set that header only from an authenticated
proxy hop (or remove it entirely when no such proxy is present). A direct caller
that can choose this header can evade the per-IP bucket, so the loopback bind and
trusted ingress-header policy are part of the rate-limit boundary, not optional
deployment polish.

## Deliberate exclusions

Ingress, Forge authority automation, verifier, publisher, application-state
backup/restore, the legacy overview, and the fleet operator dashboard are not
application-stack containers in this standalone file. The source-only archive
helper and read-only legacy audit above confer no runtime or recovery authority.
The excluded services have different authority and network boundaries and must
be deployed from their own immutable operational releases.
The external verifier must likewise be installed at
`/opt/systema/verifiers/<distribution-digest>` and its exact leaf recorded in
operational configuration. The digest is SHA-256 of the generator-owned `FILES.sha256`, not the
inner `SOURCES.json.distributionDigest`; the installed root and every descendant directory/file
must be root-owned and non-writable by group/other. A mutable verifier checkout or `current`
symlink is not a release input.
In particular, this package does not inherit the root overlay's cross-tier
overview bridge or host-SSH fleet capability. A successful standalone validation
certifies only the rendered structural contract and supplied configuration; it
does not prove image provenance, host permissions, database contents, backups,
or live health. Those remain release rehearsal evidence.

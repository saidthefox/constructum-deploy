# Systema host-path migration

This is an operator-controlled migration from historical `/srv`-based paths to
the release filesystem contract. It is not a deploy script. Nothing here
authorizes stopping production, changing the selected environment, rotating a
credential, restarting a service, or deleting old data. Obtain explicit
approval for each production cut and record the operator, UTC window, artifact
digests, record heads, database migration set, and rollback owner.

The governing rules are:

- copy, verify, and then select; never directly move or delete canonical data;
- stop every writer before the final copy and hash comparison;
- reject a symlink in any source, destination, or privileged path component;
- keep `/opt`, `/var/lib`, `/var/backups`, and `/etc` root-owned, granting access
  only on the narrow service leaves;
- address releases, lawbooks, and verifier distributions by exact immutable
  leaves, never by `current` or a compatibility symlink; and
- retain the old trees read-only through the recorded rollback/retention window.

## 0. Contain legacy backup exposure

Do this before treating any historical backup as release or rollback evidence.
The retired host-wide backup pattern archived the private Docker tree as one
plaintext tarball. A private tree can contain runtime environments and other
capabilities, so restrictive permissions applied later do not undo prior
disclosure. A successfully readable archive is not thereby a valid Systema
recovery set, and a source-only archive must never include those capabilities.

Run the bounded read-only preflight from the exact immutable operations release:

```sh
/opt/systema/releases/ops/<ops-git-commit>/systema/audit-legacy-backups.sh
```

It checks only the known historical roots and filename patterns beneath
`/srv/scratch/backups` and `/srv/backups`. It follows no symlink, extracts
nothing, and emits aggregate reason codes rather than archive member names or
contents. A nonzero result blocks migration. Absence of a finding is not a
global search: separately inventory root and user crontabs, system and user
timers, backup software, filesystem/cloud snapshots, removable media, and local
and remote destinations.

Containment changes require an approved incident window. In that window:

1. Disable and mask every identified legacy scheduler before changing its
   destination. Confirm no process is writing an archive. Do not edit or invoke
   the historical `/srv/scripts` implementation as a release tool.
2. Record artifact names, sizes, UTC times, numeric owners, modes, destination
   identities, and only the aggregate audit result in a private mode-`0600`
   dossier. Do not extract an old archive, print a member roster into a shared
   terminal, or copy secret values into the dossier.
3. Restrict each retained legacy backup root to `0700 root:root` and each
   retained regular artifact to `0600 root:root`, after rejecting symlinks and
   special files one component at a time. This is immediate containment, not
   remediation and not proof of confidentiality.
4. With every legacy writer still stopped, rerun the read-only audit. Only this
   contained pass attempts the bounded member-metadata scan; a deferred scan is
   still a blocker. The descriptor identity is checked before and after parsing,
   but this is not a substitute for quiescing writers.
5. Treat every capability that could have been present in a broad source
   archive as disclosed. Identify all accounts and systems that could read each
   local or remote copy, then rotate or revoke affected database passwords,
   session/JWT secrets, World credentials, Forge/RPC authorities, chain and
   nudge keys, host/SSH keys, registry credentials, webhook tokens, and any
   unrelated service capabilities through their owning systems. Never publish
   reusable secret hashes as evidence.
6. Build and restore-rehearse new realm-scoped Systema recovery generations
   through the immutable Constructum operations release. Keep credentials out
   of general source archives; the required production office-key recovery
   material remains a separately encrypted bundle whose decryption capability
   is stored elsewhere.
7. Retain, quarantine, or securely destroy old generations only under the
   explicit incident, legal, and recovery-retention decision. Deletion is not
   implied by this migration guide.

For an operations-source copy, use `backup-standalone-source.sh` from the exact
immutable release as documented in `README.md`. It refuses mutable or
unlisted input (including runtime and secret-like paths) and writes a
checksum-bound, mode-private generation by same-directory atomic rename. It is
not a substitute for the application-state recovery set.

## 1. Inventory and approval

Do this read-only before scheduling downtime. Derive actual sources from the
currently selected Compose environment and rendered configuration; the old
defaults below are clues, not authority:

```bash
set -euo pipefail
umask 077
docker compose --env-file /path/to/current.env \
  -f /path/to/current/compose.yml config --format json |
  jq -r '.services | to_entries[] | .key as $service | .value.volumes[]? |
    select(.type == "bind") |
    [$service, .source, .target, (.read_only // false)] | @tsv' \
  > /secure/audit/systema-bind-mounts.tsv
```

Inventory at least the PostgreSQL data directories, canonical record roots,
staging chain database, production chain archive, messages, melt request/status
paths, publication parents, witness parent, lawbook, lifecycle capability
directories, the private checkpoint ledger and separate public checkpoint success marker, and fleet files. Record filesystem/device capacity,
numeric owner/mode, ACLs, mount type, symlinks, record head/hash, chain verify
result, database migration status, public generation IDs, and the current image
digests. Include any selected judgment-revision evidence path, semantic digest,
raw file SHA-256, numeric owner/mode, repair receipt, and restore receipt, but do
not print its retained judgment prose or other secret contents.

Historical examples include `/srv/systema`, `/srv/systema-shadow/prod`,
`/srv/systema-shadow/staging`, `/srv/systema-public`, `/srv/systema-witness`, and
a lawbook checkout. If rendered configuration differs, stop and amend the
mapping explicitly; do not guess.

Before any production work, prove a current backup and restore it into an
isolated staging host. Run PostgreSQL consistency checks, SQLite integrity and
chain verification, canonical replay/parity (including ingots), and public
generation validation against that restore. A backup that has not completed
this restore rehearsal is not a rollback artifact.

## 2. Preflight privileged paths

Every command that will create or change a privileged leaf must first check all
existing components without following symlinks. Use an explicit list like this,
expanded with the exact content-addressed release, lawbook, and verifier leaves:

```sh
set -eu
for systema_path in \
  /opt /opt/systema /opt/systema/releases /opt/systema/lawbooks /opt/systema/verifiers \
  /var /var/lib /var/lib/systema /var/lib/systema/containers \
  /var/lib/systema/records /var/lib/systema/public /var/lib/systema/witness \
  /var/lib/systema/chain /var/backups /var/backups/systema \
  /var/backups/systema/recovery /etc /etc/systema \
  /etc/systema/compose /etc/systema/compose/releases /etc/systema/credentials \
  /etc/systema/evidence /etc/systema/evidence/production \
  /etc/systema/evidence/staging
do
  if test -L "$systema_path"; then
    echo "refusing symlinked path component: $systema_path" >&2
    exit 1
  fi
done
```

Also inspect `namei -l` output for each exact source and destination. A missing
component may be created after this check; a symlink is a blocker requiring an
explicit redesign. Never compensate with `chown -R /srv` or by replacing an old
path with a link to the new one.

Create standard ancestors one component at a time as root, mode `0755` and
owner `root:root`. Create `/etc/systema/credentials` and
`/var/backups/systema/recovery` as `0700 root:root` until dedicated service
accounts/groups are installed. Then create only the exact leaves needed by the
release with the owners and modes in `README.md` and the Constructum operations
runbook. Re-run the symlink preflight immediately before each privileged
creation; the check and mutation belong in the same stopped maintenance window.

## 3. Build immutable inputs without selecting them

Install the reviewed Docker release definition at
`/opt/systema/releases/ops/<ops-git-commit>/systema` and make it root-owned and
non-writable. Verify its source commit, file manifest, image references, and
signatures/attestations before it is used.

Lawbooks and verifier distributions share the same external identity rule but not the same build
procedure. Reject special files and symlinks. For a lawbook, copy only the reviewed closed roster
outside the source, write a byte-sorted `FILES.sha256` covering every regular file, and verify it.
For a verifier, run the reviewed Constructum `tools/build-verify-pkg.ts` once into an empty build
directory. That generator emits `SOURCES.json` schema v3 and the canonical byte-sorted,
self-excluding `FILES.sha256`; do not replace it with a generic manifest. Run the generator again
with `--check`, run `sha256sum --check --strict FILES.sha256`, and compare the manifest roster with
all regular files other than `FILES.sha256`. Compute the lowercase SHA-256 of each distribution's
manifest and copy the unchanged tree into the corresponding new exact leaf. The leaf names are:

```text
/opt/systema/lawbooks/<sha256-of-FILES.sha256>
/opt/systema/verifiers/<sha256-of-FILES.sha256>
```

Both manifests exclude `FILES.sha256` itself. Verifier v3 provenance uses explicit `SELF` and
`MANIFEST` sentinels to break its two cyclic hash edges; the manifest hashes `SOURCES.json`, and
SHA-256 of the manifest closes the external identity. Verify that a production lawbook leaf
contains `LAWS.md` and `SYSTEMA-CONSTRUCTUM-ORIENTATION.md`; scope `both` also
requires `LAWS-staging.md`. Make completed leaves root-owned and
non-writable at every directory and file. Record both manifest digests in the release evidence and put the
exact lawbook leaf in the Compose environment. Put the exact verifier leaf in
the operations configuration. The verifier leaf contains no `node_modules`; after selection,
execute its `verify.ts` only through the sealed Constructum release's
`run-installed-verifier.sh`, which supplies the release-bound TSX runtime from outside the leaf.
Do not create an alias or select either leaf yet.
When the source is a mutable live checkout, make this copy and hash only during
the stopped cut in the next section. A separately built immutable artifact may
be installed earlier, but it still cannot be selected before its production
evidence and the scope-appropriate rehearsal pass.

## 4. Seed destinations, then take a stopped cut

An optional initial `rsync -aHAX --numeric-ids` may reduce downtime for large
mutable trees, but it is not verification and must not be used alone for a live
PostgreSQL data directory. Create a fresh recovery set beneath
`/var/backups/systema/recovery/<cut-id>` containing a database dump made with the
dedicated read-only backup role, record and chain snapshots, immutable artifact
manifests, the rendered Compose topology with secrets redacted, and checksums.

At the approved cut:

1. Remove public write ingress and pause every application, Forge, publisher,
   projector, chain writer, nudge, backup, watchdog, and legacy cron/timer that
   can write or derive from the affected state.
2. Confirm no canonical record file, PostgreSQL client, staging chain database,
   message directory, publication selector, or Forge request/status file is
   changing. Record the final canonical head and database migration set.
3. Stop both Compose tiers. Confirm there is no running container holding an
   affected bind. A merely unhealthy or disconnected writer is not stopped.
4. Repeat the symlink and capacity preflight. Make a final
   `rsync -aHAX --numeric-ids` from each exact source into its fresh destination.
   Use trailing slashes deliberately and never `--delete`.
5. From inside each source and destination, generate a byte-sorted SHA-256 list
   of all regular files with relative names, reject any symlink or special file,
   and compare the two lists byte-for-byte. Separately compare directory lists,
   numeric owners, modes, ACLs, and extended attributes. Store the evidence in
   the recovery set, not in a canonical or public tree.
6. Run `pg_checksums --check` when the cluster supports it and use the normal
   PostgreSQL tooling for the pinned major version. Run `PRAGMA integrity_check`
   on copied SQLite databases and the chain's own sealed verification. Never
   copy a live `PGDATA` or SQLite WAL pair as if it were a consistent backup.

Publication and witness trees are caches, not authority. Prefer regenerating
new complete generations from the verified canonical record into
`/var/lib/systema/public` and `/var/lib/systema/witness`; validate them before an
atomic same-parent selector change. Do not blindly promote an old cache merely
because its files copied successfully.

Copy lifecycle tokens separately into the two exact `/etc/systema/credentials`
leaves without printing them. Verify only ownership, mode, byte length, and a
root-only silent comparison; record pass/fail, not the value or a reusable hash.
Production and staging tokens must differ. If any credential has appeared in a
transcript, log, repository, image layer, or shared environment, rotate it
through its owning system before deployment; copying an exposed value to `/etc`
does not repair the exposure.

### Install judgment-revision runtime evidence

If this release includes the reviewed judgment-revision repair, retain its
original evidence JSON unchanged at mode `0600` inside the private recovery
set. After the database repair has been applied and independently checked at
the same stopped record/database cut, install a separate byte-identical runtime
copy. Do not edit or `chmod` the original. For each supplied tier, have two reviewers
substitute the exact source and tier below, then run this only inside the
approved stopped maintenance window:

```sh
set -euo pipefail
umask 077
tier=production
source_evidence=/var/backups/systema/recovery/<cut-id>/private/vote-revision-repair.json
evidence_digest=$(jq -er '.evidenceDigest | select(test("^[0-9a-f]{64}$"))' \
  "$source_evidence")
file_sha=$(sha256sum -- "$source_evidence" | awk '{print $1}')
evidence_parent=/etc/systema/evidence
tier_parent="$evidence_parent/$tier"
destination_dir="$tier_parent/$file_sha"
destination="$destination_dir/vote-revision-repair.json"

test "$tier" = production || test "$tier" = staging
test -f "$source_evidence" && test ! -L "$source_evidence"
test "$(stat -c '%a' -- "$source_evidence")" = 600
for systema_path in /etc /etc/systema "$evidence_parent" "$tier_parent" \
  "$destination_dir" "$destination"; do
  test ! -L "$systema_path"
done
for existing_private_dir in "$evidence_parent" "$tier_parent"; do
  if test -e "$existing_private_dir"; then
    test -d "$existing_private_dir"
    test "$(stat -c '%u:%g %a' -- "$existing_private_dir")" = '0:0 700'
  fi
done
test ! -e "$destination_dir"
install -d -o root -g root -m 0700 "$evidence_parent" "$tier_parent"
install -d -o root -g root -m 0700 "$destination_dir"
install -o root -g 1000 -m 0440 -- "$source_evidence" "$destination"
test "$(sha256sum -- "$destination" | awk '{print $1}')" = "$file_sha"
test "$(jq -er '.evidenceDigest' "$destination")" = "$evidence_digest"
test "$(stat -c '%u:%g %a %h' -- "$destination")" = '0:1000 440 1'
```

The digest leaf is the raw file SHA-256, not the evidence's semantic digest;
record both. Put the semantic value in the tier's
`SYSTEMA_*_VOTE_REVISION_EVIDENCE_DIGEST` setting and the raw value in
`SYSTEMA_*_VOTE_REVISION_EVIDENCE_FILE_SHA256`. Never overwrite a populated
digest leaf. The root-only host directories deliberately prevent the ordinary
host gid 1000 from traversing the evidence tree; Docker exposes only the exact
`0440 root:1000` file to the matching `1000:1000` app container. Repeat the
symlink/ownership checks immediately before selection, because the application
can reject a symlink visible inside the container but cannot discover that the
Docker host resolved a symlinked source component first.

## 5. Validate the selected release scope

Create a new mode-`0600`, root-owned environment at
`/etc/systema/compose/releases/<release-id>.env`. It must name the exact
production lawbook digest, image digests, and canonical paths from
`.env.production.example`. This production template contains no staging
assignments. Run, from the exact immutable release leaf:

```sh
/opt/systema/releases/ops/<ops-git-commit>/systema/run-production-compose.sh \
  /etc/systema/compose/releases/<release-id>.env config --quiet
/opt/systema/releases/ops/<ops-git-commit>/systema/validate-vote-revision-evidence.sh \
  production /etc/systema/compose/releases/<release-id>.env \
  > /var/backups/systema/recovery/<cut-id>/production-vote-revision-runtime-selection.json
```

These commands are read-only. Before any start, validate the completed
`systema.stack-release.v2` production manifest
against all four clean application component worktrees and the clean Docker ops
checkout, the exhaustive sealed Constructum release, all five exact locally
retained production image digests and their source labels, both local
distributions, the production-only release
environment, and the clean Docker operations commit as documented in
`README.md`. The production validator has no staging evidence argument and the
production runner rejects rather than consumes staging assignments. Preserve
the validated manifest with the release evidence; do not replace it in place
after review.

A rebuilt disposable staging rehearsal remains useful but is not production
release authority. If it is included in the same envelope, change the manifest
scope to `both`, supply the complete staging image/configuration/evidence set,
run `validate-standalone.sh`, and validate both tiers. A partial staging set is
invalid. Capture the same image, bind, record, projection, publication,
verification, backup, restore, and alert evidence for every supplied tier. A
skipped check or stale generation fails that tier's gate.

## 6. Production selection and rollback boundary

Production selection requires explicit approval after the production evidence
is reviewed. Re-enter a stopped-writer cut, refresh and compare the final
copies, run any rehearsed one-shot database migration with the migrator
capability, rerun the manifest-bound production validation, and render the
production profile through `run-production-compose.sh`. Confirm every bind is the exact `/opt`,
`/var/lib`, or `/etc` path in the contract and every image is the promoted
digest. Start the data tier, one-shot migrator, sealed chain, app, MCP, and
Window in dependency order. Keep public ingress closed until health, canonical
head, cursor, replay/parity, chain, publication, and alert-delivery gates pass.

Rollback is safe only while no component has made a canonical write under the
new selection and no irreversible migration has run. In that case stop the new
stack and explicitly invoke the retained old configuration and paths; do not
change a symlink. Once any new canonical write or irreversible migration occurs,
never copy the old record back, truncate history, or restore an older database
over it. Close ingress and writers, preserve every supplied evidence set, and fix forward
or obtain a governance/incident decision.

After a successful observation window, keep historical `/srv` sources mounted
read-only until the recorded retention decision. Removal is a later,
independently approved destructive action with a verified recovery set; it is
not part of this migration.

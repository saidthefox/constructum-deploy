#!/bin/bash -p
set -Eeuo pipefail
umask 077

package_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
backup_tool="$package_dir/backup-standalone-source.sh"
audit_tool="$package_dir/audit-legacy-backups.sh"
verify_tool="$package_dir/verify-standalone-source-backup.sh"
test_root=$(mktemp -d)
cleanup() {
  chmod -R u+w -- "$test_root" 2>/dev/null || true
  rm -rf -- "$test_root"
}
trap cleanup EXIT

[[ -x "$backup_tool" && -x "$audit_tool" && -x "$verify_tool" ]]

expect_failure() {
  local description=$1
  shift
  if "$@" >/dev/null 2>&1; then
    echo >&2 "expected rejection: $description"
    exit 1
  fi
}

# The source archiver runs only from a non-mutable copy of this exact package.
immutable_package="$test_root/immutable/systema"
mkdir -p -- "$(dirname -- "$immutable_package")"
cp -a -- "$package_dir" "$immutable_package"
chmod -R a-w -- "$immutable_package"
verify_tool="$immutable_package/verify-standalone-source-backup.sh"
output_root="$test_root/source-backups"
mkdir -m 0700 -- "$output_root"
"$immutable_package/backup-standalone-source.sh" "$output_root" >/dev/null

mapfile -t generations < <(find "$output_root" -mindepth 1 -maxdepth 1 -type d -printf '%p\n')
[[ ${#generations[@]} -eq 1 ]]
generation=${generations[0]}
[[ $(stat -c '%a' -- "$generation") == 500 ]]
expected_files=$'BACKUP.json\nSHA256SUMS\nSOURCE-MANIFEST.json\nstandalone-source.tar.gz'
actual_files=$(find "$generation" -mindepth 1 -maxdepth 1 -type f -printf '%f\n' | LC_ALL=C sort)
[[ "$actual_files" == "$expected_files" ]]
while IFS= read -r generated_file; do
  [[ $(stat -c '%a' -- "$generation/$generated_file") == 400 ]]
done <<<"$actual_files"
(
  cd "$generation"
  sha256sum --check --strict SHA256SUMS >/dev/null
)
gzip -t -- "$generation/standalone-source.tar.gz"
generation_digest=${generation##*-}
"$verify_tool" --expected-digest "$generation_digest" "$generation" >/dev/null
jq -e '
  .schema == "systema.standalone-source-backup.v1" and
  .scope == "standalone-systema-package" and
  .pathPolicy == "systema.standalone-source-policy.v1" and
  (.archiveSha256 | test("^[0-9a-f]{64}$")) and
  (.sourceManifestSha256 | test("^[0-9a-f]{64}$"))
' "$generation/BACKUP.json" >/dev/null
tar -tzf "$generation/standalone-source.tar.gz" | grep -Fx './.env.example' >/dev/null
tar -tzf "$generation/standalone-source.tar.gz" | grep -Fx './.env.production.example' >/dev/null
if tar -tzf "$generation/standalone-source.tar.gz" | grep -Ex '(^|.*/)\.env$' >/dev/null; then
  echo >&2 "source backup included a runtime environment file"
  exit 1
fi

# Ambient Python/tool search paths, GNU tar options, and exported shell
# functions cannot alter a root-invoked backup or verifier.
shadow_modules="$test_root/shadow-modules"
shadow_bin="$test_root/shadow-bin"
mkdir -p "$shadow_modules" "$shadow_bin"
printf 'raise RuntimeError("ambient Python module loaded")\n' >"$shadow_modules/pathlib.py"
for hostile_tool in bash python3 tar gzip sha256sum; do
  printf '#!/bin/sh\nexit 99\n' >"$shadow_bin/$hostile_tool"
  chmod 0755 "$shadow_bin/$hostile_tool"
done
isolated_output="$test_root/isolated-output"
mkdir -m 0700 "$isolated_output"
(
  tar() { return 99; }
  python3() { return 95; }
  gzip() { return 94; }
  builtin() { return 98; }
  cd() { return 97; }
  pwd() { return 96; }
  export -f tar python3 gzip builtin cd pwd
  PATH="$shadow_bin:$PATH" PYTHONPATH="$shadow_modules" \
    TAR_OPTIONS=--definitely-invalid GZIP=--definitely-invalid \
    "$immutable_package/backup-standalone-source.sh" "$isolated_output" >/dev/null
)
isolated_generation=$(find "$isolated_output" -mindepth 1 -maxdepth 1 -type d -print -quit)
(
  builtin() { return 98; }
  python3() { return 95; }
  cd() { return 97; }
  pwd() { return 96; }
  export -f builtin python3 cd pwd
  PATH="$shadow_bin:$PATH" PYTHONPATH="$shadow_modules" \
    "$verify_tool" --expected-digest "${isolated_generation##*-}" \
    "$isolated_generation" >/dev/null
)
[[ $(sha256sum "$generation/standalone-source.tar.gz" | awk '{print $1}') == \
   $(sha256sum "$isolated_generation/standalone-source.tar.gz" | awk '{print $1}') ]]

expect_failure "final verification without an externally supplied digest" \
  "$verify_tool" "$generation"
expect_failure "final verification against the wrong external digest" \
  "$verify_tool" --expected-digest "$(printf '0%.0s' {1..64})" "$generation"
wrong_name="$test_root/systema-source-19700101T000000Z-$generation_digest"
cp -a -- "$generation" "$wrong_name"
expect_failure "final generation basename not bound to descriptor time" \
  "$verify_tool" --expected-digest "$generation_digest" "$wrong_name"

phase_generation="$test_root/phase-generation"
cp -a -- "$generation" "$phase_generation"
expect_failure "final modes passed to staged verification" \
  "$verify_tool" --staged "$phase_generation"
chmod 0700 "$phase_generation"
chmod 0600 "$phase_generation"/*
expect_failure "staged modes passed to final verification" \
  "$verify_tool" --expected-digest "$generation_digest" "$phase_generation"

hardlinked_generation="$test_root/hardlinked-generation"
cp -a -- "$generation" "$hardlinked_generation"
chmod 0700 "$hardlinked_generation"
chmod 0600 "$hardlinked_generation"/*
ln "$hardlinked_generation/BACKUP.json" "$test_root/backup-hardlink"
expect_failure "hard-linked staged generation metadata" \
  "$verify_tool" --staged "$hardlinked_generation"

# Even a self-consistent outer checksum cannot bless archive bytes that differ
# from the retained source inventory.
tampered_generation="$test_root/tampered-generation"
cp -a -- "$generation" "$tampered_generation"
chmod 0700 "$tampered_generation"
chmod 0600 "$tampered_generation"/*
SYSTEMA_TEST_ARCHIVE="$tampered_generation/standalone-source.tar.gz" python3 - <<'PY'
import io
import os
import tarfile

archive_path = os.environ["SYSTEMA_TEST_ARCHIVE"]
replacement = archive_path + ".next"
changed = False
with tarfile.open(archive_path, "r:gz") as source, tarfile.open(replacement, "w:gz") as target:
    for member in source:
        if member.isfile():
            extracted = source.extractfile(member)
            if extracted is None:
                raise SystemExit("test fixture could not read regular member")
            data = extracted.read()
            if member.name == "./README.md":
                if not data:
                    raise SystemExit("test fixture README is empty")
                data = (b"X" if data[:1] != b"X" else b"Y") + data[1:]
                changed = True
            member.size = len(data)
            target.addfile(member, io.BytesIO(data))
        else:
            target.addfile(member)
if not changed:
    raise SystemExit("test fixture did not locate README member")
os.chmod(replacement, 0o600)
os.replace(replacement, archive_path)
PY
tampered_archive_sha=$(sha256sum "$tampered_generation/standalone-source.tar.gz" | awk '{print $1}')
jq --arg sha "$tampered_archive_sha" '.archiveSha256 = $sha' \
  "$tampered_generation/BACKUP.json" >"$tampered_generation/BACKUP.json.next"
chmod 0600 "$tampered_generation/BACKUP.json.next"
mv -T -- "$tampered_generation/BACKUP.json.next" "$tampered_generation/BACKUP.json"
(
  cd "$tampered_generation"
  sha256sum -- BACKUP.json SOURCE-MANIFEST.json standalone-source.tar.gz >SHA256SUMS
  chmod 0600 SHA256SUMS
)
expect_failure "archive member bytes differ from retained source inventory" \
  "$verify_tool" --staged "$tampered_generation"

# A custodian who coherently rewrites every internal checksum still cannot
# expand the release-bound source policy to include a runtime environment.
secret_generation="$test_root/self-consistent-secret-generation"
cp -a -- "$generation" "$secret_generation"
chmod 0700 "$secret_generation"
chmod 0600 "$secret_generation"/*
SYSTEMA_TEST_GENERATION="$secret_generation" python3 - <<'PY'
import hashlib
import io
import json
import os
import pathlib
import tarfile

root = pathlib.Path(os.environ["SYSTEMA_TEST_GENERATION"])
secret = b"fixture-only\n"
manifest_path = root / "SOURCE-MANIFEST.json"
manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
manifest["files"].append({
    "path": ".env",
    "sha256": hashlib.sha256(secret).hexdigest(),
    "bytes": len(secret),
    "mode": "0444",
})
manifest["files"].sort(key=lambda entry: entry["path"].encode("utf-8"))
manifest_path.write_text(json.dumps(manifest, sort_keys=True, separators=(",", ":")) + "\n", encoding="utf-8")

archive_path = root / "standalone-source.tar.gz"
replacement = archive_path.with_suffix(".next")
with tarfile.open(archive_path, "r:gz") as source, tarfile.open(replacement, "w:gz") as target:
    for member in source:
        if member.isfile():
            extracted = source.extractfile(member)
            if extracted is None:
                raise SystemExit("test fixture could not read regular member")
            target.addfile(member, io.BytesIO(extracted.read()))
        else:
            target.addfile(member)
    member = tarfile.TarInfo("./.env")
    member.size = len(secret)
    member.mode = 0o644
    member.uid = 0
    member.gid = 0
    member.mtime = 0
    target.addfile(member, io.BytesIO(secret))
os.chmod(replacement, 0o600)
os.replace(replacement, archive_path)
PY
secret_archive_sha=$(sha256sum "$secret_generation/standalone-source.tar.gz" | awk '{print $1}')
secret_manifest_sha=$(sha256sum "$secret_generation/SOURCE-MANIFEST.json" | awk '{print $1}')
jq --arg archive "$secret_archive_sha" --arg manifest "$secret_manifest_sha" \
  '.archiveSha256 = $archive | .sourceManifestSha256 = $manifest' \
  "$secret_generation/BACKUP.json" >"$secret_generation/BACKUP.json.next"
chmod 0600 "$secret_generation/BACKUP.json.next"
mv -T -- "$secret_generation/BACKUP.json.next" "$secret_generation/BACKUP.json"
(
  cd "$secret_generation"
  sha256sum -- BACKUP.json SOURCE-MANIFEST.json standalone-source.tar.gz >SHA256SUMS
  chmod 0600 SHA256SUMS
)
expect_failure "self-consistent runtime environment outside exact release policy" \
  "$verify_tool" --staged "$secret_generation"

# Removing an expected release file and coherently rewriting all local
# manifests is likewise rejected by equality with the independent roster.
incomplete_generation="$test_root/self-consistent-incomplete-generation"
cp -a -- "$generation" "$incomplete_generation"
chmod 0700 "$incomplete_generation"
chmod 0600 "$incomplete_generation"/*
SYSTEMA_TEST_GENERATION="$incomplete_generation" python3 - <<'PY'
import io
import json
import os
import pathlib
import tarfile

root = pathlib.Path(os.environ["SYSTEMA_TEST_GENERATION"])
manifest_path = root / "SOURCE-MANIFEST.json"
manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
manifest["files"] = [entry for entry in manifest["files"] if entry["path"] != "README.md"]
manifest_path.write_text(json.dumps(manifest, sort_keys=True, separators=(",", ":")) + "\n", encoding="utf-8")

archive_path = root / "standalone-source.tar.gz"
replacement = archive_path.with_suffix(".next")
removed = False
with tarfile.open(archive_path, "r:gz") as source, tarfile.open(replacement, "w:gz") as target:
    for member in source:
        if member.name == "./README.md":
            removed = True
            continue
        if member.isfile():
            extracted = source.extractfile(member)
            if extracted is None:
                raise SystemExit("test fixture could not read regular member")
            target.addfile(member, io.BytesIO(extracted.read()))
        else:
            target.addfile(member)
if not removed:
    raise SystemExit("test fixture did not locate README member")
os.chmod(replacement, 0o600)
os.replace(replacement, archive_path)
PY
incomplete_archive_sha=$(sha256sum "$incomplete_generation/standalone-source.tar.gz" | awk '{print $1}')
incomplete_manifest_sha=$(sha256sum "$incomplete_generation/SOURCE-MANIFEST.json" | awk '{print $1}')
jq --arg archive "$incomplete_archive_sha" --arg manifest "$incomplete_manifest_sha" \
  '.archiveSha256 = $archive | .sourceManifestSha256 = $manifest' \
  "$incomplete_generation/BACKUP.json" >"$incomplete_generation/BACKUP.json.next"
chmod 0600 "$incomplete_generation/BACKUP.json.next"
mv -T -- "$incomplete_generation/BACKUP.json.next" "$incomplete_generation/BACKUP.json"
(
  cd "$incomplete_generation"
  sha256sum -- BACKUP.json SOURCE-MANIFEST.json standalone-source.tar.gz >SHA256SUMS
  chmod 0600 SHA256SUMS
)
expect_failure "self-consistent generation missing a required release file" \
  "$verify_tool" --staged "$incomplete_generation"

unsafe_output="$test_root/unsafe-output"
mkdir -m 0750 -- "$unsafe_output"
expect_failure "non-private output root" \
  "$immutable_package/backup-standalone-source.sh" "$unsafe_output"

mutable_package="$test_root/mutable-systema"
cp -a -- "$immutable_package" "$mutable_package"
chmod g+w -- "$mutable_package/README.md"
expect_failure "group-writable source input" \
  "$mutable_package/backup-standalone-source.sh" "$output_root"

secret_package="$test_root/secret-systema"
cp -a -- "$immutable_package" "$secret_package"
chmod u+w "$secret_package"
printf 'fixture-only\n' >"$secret_package/.env"
chmod 0400 "$secret_package/.env"
chmod u-w "$secret_package"
expect_failure "runtime environment in source input" \
  "$secret_package/backup-standalone-source.sh" "$output_root"

linked_package="$test_root/linked-systema"
cp -a -- "$immutable_package" "$linked_package"
chmod u+w "$linked_package"
ln -s README.md "$linked_package/linked-readme"
chmod u-w "$linked_package"
expect_failure "symbolic link in source input" \
  "$linked_package/backup-standalone-source.sh" "$output_root"

unlisted_package="$test_root/unlisted-systema"
cp -a -- "$immutable_package" "$unlisted_package"
chmod u+w "$unlisted_package"
printf 'not in the release roster\n' >"$unlisted_package/extra.txt"
chmod 0400 "$unlisted_package/extra.txt"
chmod u-w "$unlisted_package"
expect_failure "unlisted path in closed source package" \
  "$unlisted_package/backup-standalone-source.sh" "$output_root"

missing_package="$test_root/missing-systema"
cp -a -- "$immutable_package" "$missing_package"
chmod u+w "$missing_package"
rm -- "$missing_package/audit-legacy-backups.sh"
chmod u-w "$missing_package"
expect_failure "missing path in exact source package" \
  "$missing_package/backup-standalone-source.sh" "$output_root"

linked_parent="$test_root/linked-parent"
ln -s immutable "$linked_parent"
expect_failure "symbolic-link alias to source package" \
  "$linked_parent/systema/backup-standalone-source.sh" "$output_root"

# Build a private fixture matching the exact historical path/pattern contract.
audit_root="$test_root/audit-root"
mkdir -p -- \
  "$audit_root/srv/scratch/backups/daily" \
  "$audit_root/srv/scratch/backups/weekly" \
  "$audit_root/srv/backups/systema-log" \
  "$audit_root/srv/backups/systema" \
  "$audit_root/srv/backups/systema-chain"
chmod 0700 -- \
  "$audit_root/srv/scratch/backups" \
  "$audit_root/srv/scratch/backups/daily" \
  "$audit_root/srv/scratch/backups/weekly" \
  "$audit_root/srv/backups" \
  "$audit_root/srv/backups/systema-log" \
  "$audit_root/srv/backups/systema" \
  "$audit_root/srv/backups/systema-chain"
payload="$test_root/general-payload"
mkdir -p -- "$payload/docker"
printf 'fixture source\n' >"$payload/docker/README.md"
printf 'fixture log\n' >"$audit_root/srv/backups/systema-log/prod_2026-09-14.tar.gz"
printf 'fixture database\n' >"$audit_root/srv/backups/systema/systema_2026-09-14.sql.gz"
printf 'fixture chain\n' >"$audit_root/srv/backups/systema-chain/chain_2026-09-14.db"
chmod 0600 -- \
  "$audit_root/srv/backups/systema-log/prod_2026-09-14.tar.gz" \
  "$audit_root/srv/backups/systema/systema_2026-09-14.sql.gz" \
  "$audit_root/srv/backups/systema-chain/chain_2026-09-14.db"

before_audit=$(find -P "$audit_root" -printf '%P\0%y\0%m\0%u\0%g\0%s\0' | sha256sum | awk '{print $1}')
"$audit_tool" --root "$audit_root" >/dev/null
(
  cd "$shadow_modules"
  builtin() { return 98; }
  python3() { return 95; }
  export -f builtin python3
  PATH="$shadow_bin:$PATH" PYTHONPATH="$shadow_modules" \
    "$audit_tool" --root "$audit_root" >/dev/null
)
"$audit_tool" --json --root "$audit_root" | jq -e '
  .schema == "systema.legacy-backup-audit.v1" and .status == "ok" and
  .checked.artifacts == 3 and .checked.generalArchives == 0 and
  .findings == {}
' >/dev/null
after_audit=$(find -P "$audit_root" -printf '%P\0%y\0%m\0%u\0%g\0%s\0' | sha256sum | awk '{print $1}')
[[ "$before_audit" == "$after_audit" ]]

chmod 0755 "$audit_root/srv/backups/systema"
expect_failure "group/world-accessible backup directory" "$audit_tool" --root "$audit_root"
chmod 0700 "$audit_root/srv/backups/systema"

chmod 0644 "$audit_root/srv/backups/systema-chain/chain_2026-09-14.db"
expect_failure "group/world-readable dedicated backup" "$audit_tool" --root "$audit_root"
chmod 0600 "$audit_root/srv/backups/systema-chain/chain_2026-09-14.db"

chmod 0700 "$audit_root/srv/backups/systema-chain/chain_2026-09-14.db"
expect_failure "executable dedicated backup artifact" "$audit_tool" --root "$audit_root"
chmod 0600 "$audit_root/srv/backups/systema-chain/chain_2026-09-14.db"

ln "$audit_root/srv/backups/systema-chain/chain_2026-09-14.db" "$test_root/chain-hardlink"
expect_failure "hard-linked dedicated backup artifact" "$audit_tool" --root "$audit_root"
rm -- "$test_root/chain-hardlink"

tar -C "$payload" -czf "$audit_root/srv/scratch/backups/daily/docker-safe.tar.gz" docker
chmod 0600 "$audit_root/srv/scratch/backups/daily/docker-safe.tar.gz"
audit_output="$test_root/audit-output"
if "$audit_tool" --root "$audit_root" >"$audit_output" 2>&1; then
  echo >&2 "expected rejection: retired broad archive, regardless of member names"
  exit 1
fi
grep -Fq 'retired_general_archive_present' "$audit_output"
if grep -Fq 'general_archive_contains_excluded_material' "$audit_output"; then
  echo >&2 "safe-name fixture unexpectedly matched the excluded-material heuristic"
  exit 1
fi
rm -- "$audit_root/srv/scratch/backups/daily/docker-safe.tar.gz"

# Member parsing is deferred, rather than attempted on hostile or still-live
# containment. A malformed archive therefore cannot consume the parser until
# the containing path and artifact have their exact safe modes.
printf 'not a tar archive\n' >"$audit_root/srv/scratch/backups/daily/docker-deferred.tar.gz"
chmod 0755 "$audit_root/srv/scratch/backups/daily"
set +e
deferred_json=$("$audit_tool" --json --root "$audit_root")
deferred_rc=$?
set -e
[[ $deferred_rc -ne 0 ]]
jq -e '
  .status == "blocked" and
  .checked.generalArchives == 0 and
  .findings.retired_general_archive_present == 1 and
  .findings.general_archive_member_scan_deferred == 1 and
  (.findings | has("invalid_general_archive") | not)
' <<<"$deferred_json" >/dev/null
chmod 0700 "$audit_root/srv/scratch/backups/daily"
rm -- "$audit_root/srv/scratch/backups/daily/docker-deferred.tar.gz"

printf 'fixture-only\n' >"$payload/docker/.env"
tar -C "$payload" -czf "$audit_root/srv/scratch/backups/weekly/docker-exposed.tar.gz" docker
chmod 0600 "$audit_root/srv/scratch/backups/weekly/docker-exposed.tar.gz"
if "$audit_tool" --root "$audit_root" >"$audit_output" 2>&1; then
  echo >&2 "expected rejection: general archive containing excluded material"
  exit 1
fi
grep -Fq 'general_archive_contains_excluded_material' "$audit_output"
if grep -Fq '.env' "$audit_output"; then
  echo >&2 "legacy audit disclosed an archive member name"
  exit 1
fi
rm -- "$audit_root/srv/scratch/backups/weekly/docker-exposed.tar.gz"

printf 'not a tar archive\n' >"$audit_root/srv/scratch/backups/weekly/docker-broken.tar.gz"
chmod 0600 "$audit_root/srv/scratch/backups/weekly/docker-broken.tar.gz"
expect_failure "invalid general archive" "$audit_tool" --root "$audit_root"

echo "Standalone source-backup and legacy-backup audit contract: OK"

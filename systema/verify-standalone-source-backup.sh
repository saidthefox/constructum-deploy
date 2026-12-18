#!/bin/bash -p
# Verify one private generation created by backup-standalone-source.sh without extracting it.
set -Eeuo pipefail
umask 077
export PATH=/usr/bin:/bin
export LC_ALL=C
unset CDPATH ENV BASH_ENV PYTHONHOME PYTHONPATH PYTHONSTARTUP PYTHONINSPECT \
  TAR_OPTIONS TAPE RSH GZIP POSIXLY_CORRECT
builtin unset -f python3 2>/dev/null || true

usage() {
  echo >&2 "usage: $0 --staged /private/incoming-generation"
  echo >&2 "   or: $0 --expected-digest SHA256 /private/final-generation"
  exit 64
}

staged=0
expected_digest=
if (($# == 2)) && [[ $1 == --staged ]]; then
  staged=1
  generation=$2
elif (($# == 3)) && [[ $1 == --expected-digest ]]; then
  expected_digest=$2
  generation=$3
else
  usage
fi
if [[ -z "$generation" ]]; then
  usage
fi
if [[ "$generation" != /* ]]; then
  echo >&2 "BLOCKED: source-backup generation path must be absolute"
  exit 64
fi
[[ -z "$expected_digest" || "$expected_digest" =~ ^[0-9a-f]{64}$ ]] \
  || { echo >&2 "BLOCKED: expected source-backup digest must be one lowercase SHA-256"; exit 64; }

package_dir_logical=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -L)
package_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
[[ "$package_dir_logical" == "$package_dir" ]] \
  || { echo >&2 "BLOCKED: source-backup verifier path contains a symbolic-link alias"; exit 1; }
policy_file="$package_dir/standalone-source-policy.json"

SYSTEMA_SOURCE_BACKUP_GENERATION=$generation SYSTEMA_SOURCE_BACKUP_STAGED=$staged \
  SYSTEMA_SOURCE_BACKUP_EXPECTED_DIGEST=$expected_digest SYSTEMA_SOURCE_POLICY=$policy_file \
  python3 -I - <<'PY'
import hashlib
import json
import os
import pathlib
import re
import stat
import sys
import tarfile

generation_input = pathlib.Path(os.environ["SYSTEMA_SOURCE_BACKUP_GENERATION"])
staged = os.environ["SYSTEMA_SOURCE_BACKUP_STAGED"] == "1"
externally_expected_digest = os.environ["SYSTEMA_SOURCE_BACKUP_EXPECTED_DIGEST"]
policy_path = pathlib.Path(os.environ["SYSTEMA_SOURCE_POLICY"])
fixed_files = {"BACKUP.json", "SHA256SUMS", "SOURCE-MANIFEST.json", "standalone-source.tar.gz"}
hashed_files = {"BACKUP.json", "SOURCE-MANIFEST.json", "standalone-source.tar.gz"}
hex_digest = re.compile(r"^[0-9a-f]{64}$")


def reject(message):
    print(f"BLOCKED: {message}", file=sys.stderr)
    raise SystemExit(1)


def reject_policy():
    reject("standalone source policy is missing, malformed, unsafe, or inconsistent")


portable_component = re.compile(r"^[A-Za-z0-9._-]+$")
try:
    policy_metadata = policy_path.lstat()
    if (
        not stat.S_ISREG(policy_metadata.st_mode)
        or stat.S_IMODE(policy_metadata.st_mode) != 0o444
        or policy_metadata.st_nlink != 1
        or policy_metadata.st_uid != os.geteuid()
        or policy_metadata.st_gid != os.getegid()
        or policy_metadata.st_size > 64 * 1024
    ):
        reject_policy()
    policy_descriptor = os.open(policy_path, os.O_RDONLY | os.O_NOFOLLOW)
    policy_bytes = b""
    try:
        opened_policy = os.fstat(policy_descriptor)
        if (
            opened_policy.st_dev,
            opened_policy.st_ino,
            opened_policy.st_size,
            opened_policy.st_mtime_ns,
            opened_policy.st_ctime_ns,
            opened_policy.st_nlink,
            opened_policy.st_uid,
            opened_policy.st_gid,
            stat.S_IMODE(opened_policy.st_mode),
        ) != (
            policy_metadata.st_dev,
            policy_metadata.st_ino,
            policy_metadata.st_size,
            policy_metadata.st_mtime_ns,
            policy_metadata.st_ctime_ns,
            policy_metadata.st_nlink,
            policy_metadata.st_uid,
            policy_metadata.st_gid,
            stat.S_IMODE(policy_metadata.st_mode),
        ):
            reject_policy()
        while True:
            chunk = os.read(policy_descriptor, 64 * 1024)
            if not chunk:
                break
            policy_bytes += chunk
            if len(policy_bytes) > 64 * 1024:
                reject_policy()
        final_policy = os.fstat(policy_descriptor)
        if (
            final_policy.st_dev,
            final_policy.st_ino,
            final_policy.st_size,
            final_policy.st_mtime_ns,
            final_policy.st_ctime_ns,
            final_policy.st_nlink,
        ) != (
            policy_metadata.st_dev,
            policy_metadata.st_ino,
            policy_metadata.st_size,
            policy_metadata.st_mtime_ns,
            policy_metadata.st_ctime_ns,
            policy_metadata.st_nlink,
        ):
            reject_policy()
    finally:
        os.close(policy_descriptor)
    policy = json.loads(policy_bytes.decode("utf-8"))
except (OSError, UnicodeError, json.JSONDecodeError):
    reject_policy()
if (
    not isinstance(policy, dict)
    or set(policy) != {"schema", "rootSourceMode", "entries"}
    or policy.get("schema") != "systema.standalone-source-policy.v1"
    or policy.get("rootSourceMode") != "0555"
    or not isinstance(policy.get("entries"), list)
):
    reject_policy()
policy_entries = {}
ordered_policy_paths = []
for item in policy["entries"]:
    if not isinstance(item, dict) or set(item) != {
        "path", "type", "sourceMode", "archiveMode"
    }:
        reject_policy()
    relative = item.get("path")
    item_type = item.get("type")
    source_mode = item.get("sourceMode")
    archive_mode = item.get("archiveMode")
    if (
        not isinstance(relative, str)
        or not relative
        or relative.startswith("/")
        or ".." in pathlib.PurePosixPath(relative).parts
        or not all(portable_component.fullmatch(part) for part in pathlib.PurePosixPath(relative).parts)
        or relative in policy_entries
        or item_type not in ("file", "directory")
        or source_mode not in ("0444", "0555")
        or archive_mode not in ("0644", "0755")
        or (item_type == "directory" and (source_mode, archive_mode) != ("0555", "0755"))
        or (item_type == "file" and (source_mode, archive_mode) not in (("0444", "0644"), ("0555", "0755")))
    ):
        reject_policy()
    policy_entries[relative] = (item_type, int(source_mode, 8), int(archive_mode, 8))
    ordered_policy_paths.append(relative)
if ordered_policy_paths != sorted(ordered_policy_paths, key=lambda value: value.encode("utf-8")):
    reject_policy()
for relative in policy_entries:
    parent = pathlib.PurePosixPath(relative).parent
    while parent != pathlib.PurePosixPath("."):
        if policy_entries.get(parent.as_posix(), (None,))[0] != "directory":
            reject_policy()
        parent = parent.parent
policy_files = {
    path: values for path, values in policy_entries.items() if values[0] == "file"
}
policy_directories = {
    path: values for path, values in policy_entries.items() if values[0] == "directory"
}
if "standalone-source-policy.json" not in policy_files:
    reject_policy()
policy_sha256 = hashlib.sha256(policy_bytes).hexdigest()


def hash_file(path, maximum=None):
    metadata = path.lstat()
    if not stat.S_ISREG(metadata.st_mode) or stat.S_ISLNK(metadata.st_mode):
        reject("source-backup generation contains a link or special file")
    if metadata.st_uid != os.geteuid() or metadata.st_gid != os.getegid():
        reject("source-backup generation ownership differs from the verifier account")
    expected_mode = 0o600 if staged else 0o400
    if stat.S_IMODE(metadata.st_mode) != expected_mode or metadata.st_nlink != 1:
        reject("source-backup generation file mode or link count differs from its phase")
    if maximum is not None and metadata.st_size > maximum:
        reject("source-backup generation metadata or archive exceeds its bound")
    descriptor = os.open(path, os.O_RDONLY | os.O_NOFOLLOW)
    digest = hashlib.sha256()
    total = 0
    try:
        opened = os.fstat(descriptor)
        if (
            opened.st_dev,
            opened.st_ino,
            opened.st_size,
            opened.st_mtime_ns,
            opened.st_ctime_ns,
            opened.st_nlink,
            opened.st_uid,
            opened.st_gid,
            stat.S_IMODE(opened.st_mode),
        ) != (
            metadata.st_dev,
            metadata.st_ino,
            metadata.st_size,
            metadata.st_mtime_ns,
            metadata.st_ctime_ns,
            metadata.st_nlink,
            metadata.st_uid,
            metadata.st_gid,
            stat.S_IMODE(metadata.st_mode),
        ):
            reject("source-backup generation changed during verification")
        while True:
            chunk = os.read(descriptor, 1024 * 1024)
            if not chunk:
                break
            digest.update(chunk)
            total += len(chunk)
        final = os.fstat(descriptor)
    finally:
        os.close(descriptor)
    if total != metadata.st_size or (
        final.st_dev,
        final.st_ino,
        final.st_size,
        final.st_mtime_ns,
        final.st_ctime_ns,
        final.st_nlink,
        final.st_uid,
        final.st_gid,
        stat.S_IMODE(final.st_mode),
    ) != (
        metadata.st_dev,
        metadata.st_ino,
        metadata.st_size,
        metadata.st_mtime_ns,
        metadata.st_ctime_ns,
        metadata.st_nlink,
        metadata.st_uid,
        metadata.st_gid,
        stat.S_IMODE(metadata.st_mode),
    ):
        reject("source-backup generation changed during verification")
    return digest.hexdigest(), final


try:
    generation = generation_input.resolve(strict=True)
except OSError:
    reject("source-backup generation does not exist")
if generation != generation_input or generation.is_symlink() or not generation.is_dir():
    reject("source-backup generation must be one canonical real directory")
for current in (pathlib.Path(generation.anchor),) + tuple(generation.parents)[::-1] + (generation,):
    if current == pathlib.Path(generation.anchor):
        continue
    try:
        metadata = current.lstat()
    except OSError:
        reject("source-backup generation path cannot be inspected")
    if stat.S_ISLNK(metadata.st_mode):
        reject("source-backup generation contains a symbolic-link path component")
    if os.geteuid() == 0 and (
        metadata.st_uid != 0 or metadata.st_gid != 0 or metadata.st_mode & 0o022
    ):
        reject("source-backup generation has an unsafe privileged path component")
generation_metadata = generation.lstat()
if generation_metadata.st_uid != os.geteuid() or generation_metadata.st_gid != os.getegid():
    reject("source-backup generation directory ownership differs from the verifier account")
expected_directory_mode = 0o700 if staged else 0o500
if stat.S_IMODE(generation_metadata.st_mode) != expected_directory_mode or generation_metadata.st_nlink != 2:
    reject("source-backup generation directory mode differs from its verification phase")

try:
    entries = list(generation.iterdir())
except OSError:
    reject("source-backup generation cannot be enumerated")
if {entry.name for entry in entries} != fixed_files or len(entries) != len(fixed_files):
    reject("source-backup generation does not contain its exact closed file roster")

digests = {}
file_metadata = {}
for name in sorted(fixed_files):
    limit = 128 * 1024 * 1024 if name == "standalone-source.tar.gz" else 8 * 1024 * 1024
    digests[name], file_metadata[name] = hash_file(generation / name, limit)

try:
    checksum_lines = (generation / "SHA256SUMS").read_text(encoding="ascii").splitlines()
except (OSError, UnicodeError):
    reject("source-backup checksum manifest is unreadable")
listed = {}
for line in checksum_lines:
    match = re.fullmatch(r"([0-9a-f]{64})  ([A-Za-z0-9.-]+)", line)
    if match is None or match.group(2) not in hashed_files or match.group(2) in listed:
        reject("source-backup checksum manifest is malformed or not closed")
    listed[match.group(2)] = match.group(1)
if set(listed) != hashed_files or any(listed[name] != digests[name] for name in hashed_files):
    reject("source-backup checksum manifest does not match generation bytes")

try:
    backup = json.loads((generation / "BACKUP.json").read_text(encoding="utf-8"))
    source_manifest = json.loads((generation / "SOURCE-MANIFEST.json").read_text(encoding="utf-8"))
except (OSError, UnicodeError, json.JSONDecodeError):
    reject("source-backup metadata is not valid JSON")
if not isinstance(backup, dict) or set(backup) != {
    "schema", "createdAt", "scope", "pathPolicy", "archiveSha256", "sourceManifestSha256"
}:
    reject("source-backup descriptor is not a closed document")
if (
    backup.get("schema") != "systema.standalone-source-backup.v1"
    or backup.get("scope") != "standalone-systema-package"
    or backup.get("pathPolicy") != "systema.standalone-source-policy.v1"
    or not re.fullmatch(r"[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z", backup.get("createdAt", ""))
    or backup.get("archiveSha256") != digests["standalone-source.tar.gz"]
    or backup.get("sourceManifestSha256") != digests["SOURCE-MANIFEST.json"]
):
    reject("source-backup descriptor does not match generation bytes or policy")
generation_digest = digests["SHA256SUMS"]
if externally_expected_digest and externally_expected_digest != generation_digest:
    reject("source-backup digest differs from the externally recorded expectation")
if not staged:
    generation_match = re.fullmatch(
        r"systema-source-([0-9]{8}T[0-9]{6}Z)-([0-9a-f]{64})", generation.name
    )
    compact_created_at = backup["createdAt"].replace("-", "").replace(":", "")
    if (
        generation_match is None
        or generation_match.group(1) != compact_created_at
        or generation_match.group(2) != generation_digest
    ):
        reject("final source-backup name is not bound to its timestamp and checksum digest")
if not isinstance(source_manifest, dict) or set(source_manifest) != {"schema", "policy", "files"} or (
    source_manifest.get("schema") != "systema.standalone-source-inventory.v1"
    or source_manifest.get("policy") != "systema.standalone-source-policy.v1"
    or not isinstance(source_manifest.get("files"), list)
):
    reject("source inventory is not a closed supported document")

expected_files = {}
ordered_paths = []
declared_total = 0
for entry in source_manifest["files"]:
    if not isinstance(entry, dict) or set(entry) != {"path", "sha256", "bytes", "mode"}:
        reject("source inventory contains a malformed file entry")
    path = entry.get("path")
    digest = entry.get("sha256")
    size = entry.get("bytes")
    mode = entry.get("mode")
    if (
        not isinstance(path, str)
        or not path
        or path.startswith("/")
        or ".." in pathlib.PurePosixPath(path).parts
        or not all(re.fullmatch(r"[A-Za-z0-9._-]+", part) for part in pathlib.PurePosixPath(path).parts)
        or path in expected_files
        or not isinstance(digest, str)
        or hex_digest.fullmatch(digest) is None
        or not isinstance(size, int)
        or isinstance(size, bool)
        or size < 0
        or not isinstance(mode, str)
        or re.fullmatch(r"0[0-7]{3}", mode) is None
    ):
        reject("source inventory contains an unsafe or duplicate file entry")
    parsed_mode = int(mode, 8)
    policy_entry = policy_files.get(path)
    if policy_entry is None or parsed_mode != policy_entry[1]:
        reject("source inventory differs from the exact release roster or source mode policy")
    expected_files[path] = (digest, size, parsed_mode)
    ordered_paths.append(path)
    declared_total += size
if ordered_paths != sorted(ordered_paths, key=lambda value: value.encode("utf-8")):
    reject("source inventory is not byte-sorted")
if set(expected_files) != set(policy_files) or declared_total > 64 * 1024 * 1024:
    reject("source inventory is incomplete or exceeds the bounded package policy")
if expected_files["standalone-source-policy.json"][0] != policy_sha256:
    reject("source inventory is bound to a different standalone source policy")

archive_path = generation / "standalone-source.tar.gz"
archive_descriptor = os.open(archive_path, os.O_RDONLY | os.O_NOFOLLOW)
archive_expected = file_metadata["standalone-source.tar.gz"]
seen_files = set()
seen_directories = set()
member_count = 0
try:
    with os.fdopen(archive_descriptor, "rb") as archive_handle:
        opened = os.fstat(archive_handle.fileno())
        if (
            opened.st_dev,
            opened.st_ino,
            opened.st_size,
            opened.st_mtime_ns,
            opened.st_ctime_ns,
            opened.st_nlink,
        ) != (
            archive_expected.st_dev,
            archive_expected.st_ino,
            archive_expected.st_size,
            archive_expected.st_mtime_ns,
            archive_expected.st_ctime_ns,
            archive_expected.st_nlink,
        ):
            reject("source archive changed between checksum and member verification")
        with tarfile.open(fileobj=archive_handle, mode="r:gz") as archive:
            for member in archive:
                member_count += 1
                if member_count > 100 or not member.name.startswith("./"):
                    reject("source archive exceeds its closed member policy")
                relative = member.name[2:]
                pure = pathlib.PurePosixPath(relative)
                if (
                    not relative
                    or ".." in pure.parts
                    or member.uid != 0
                    or member.gid != 0
                    or member.mtime != 0
                    or member.pax_headers
                ):
                    reject("source archive contains unsafe or non-reproducible metadata")
                if member.isdir():
                    directory_policy = policy_directories.get(relative)
                    if (
                        relative in seen_directories
                        or directory_policy is None
                        or member.size != 0
                        or stat.S_IMODE(member.mode) != directory_policy[2]
                    ):
                        reject("source archive contains duplicate or unsafe directory metadata")
                    seen_directories.add(relative)
                    continue
                if not member.isfile() or relative in seen_files or relative not in expected_files:
                    reject("source archive contains an unexpected, duplicate, linked, or special member")
                expected_digest, expected_size, _ = expected_files[relative]
                expected_mode = policy_files[relative][2]
                if member.size != expected_size or stat.S_IMODE(member.mode) != expected_mode:
                    reject("source archive member size or normalized mode differs from its inventory")
                extracted = archive.extractfile(member)
                if extracted is None:
                    reject("source archive regular member cannot be read")
                digest = hashlib.sha256()
                total = 0
                while True:
                    chunk = extracted.read(1024 * 1024)
                    if not chunk:
                        break
                    digest.update(chunk)
                    total += len(chunk)
                if total != expected_size or digest.hexdigest() != expected_digest:
                    reject("source archive member bytes differ from the source inventory")
                seen_files.add(relative)
        final = os.fstat(archive_handle.fileno())
        if (
            final.st_dev,
            final.st_ino,
            final.st_size,
            final.st_mtime_ns,
            final.st_ctime_ns,
            final.st_nlink,
        ) != (
            archive_expected.st_dev,
            archive_expected.st_ino,
            archive_expected.st_size,
            archive_expected.st_mtime_ns,
            archive_expected.st_ctime_ns,
            archive_expected.st_nlink,
        ):
            reject("source archive changed during member verification")
except (OSError, tarfile.TarError, ValueError):
    reject("source archive is malformed")
if seen_files != set(policy_files):
    reject("source archive file roster differs from the source inventory")
if seen_directories != set(policy_directories):
    reject("source archive directory roster differs from the source inventory")

print(f"Standalone source backup verification: OK digest={generation_digest}")
PY

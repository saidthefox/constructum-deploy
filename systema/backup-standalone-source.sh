#!/bin/bash -p
# Create a private, checksum-bound archive of this standalone package only.
# Runtime configuration and secret-like paths are outside this closed source-backup boundary.
set -Eeuo pipefail
umask 077
export PATH=/usr/bin:/bin
export LC_ALL=C
unset CDPATH ENV BASH_ENV PYTHONHOME PYTHONPATH PYTHONSTARTUP PYTHONINSPECT \
  TAR_OPTIONS TAPE RSH GZIP POSIXLY_CORRECT
builtin unset -f python3 tar gzip sha256sum mktemp date mv chmod rm cmp awk find dirname 2>/dev/null || true

if (($# != 1)); then
  echo >&2 "usage: $0 /private/existing/output-root"
  exit 64
fi

[[ ! -L "${BASH_SOURCE[0]}" ]] \
  || { echo >&2 "BLOCKED: source-backup program must not be invoked through a symbolic link"; exit 1; }
package_dir_logical=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -L)
package_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
[[ "$package_dir_logical" == "$package_dir" ]] \
  || { echo >&2 "BLOCKED: source-backup package path contains a symbolic-link alias"; exit 1; }
output_root=$1
backup_verifier="$package_dir/verify-standalone-source-backup.sh"
[[ -x "$backup_verifier" && ! -L "$backup_verifier" ]] \
  || { echo >&2 "BLOCKED: source-backup verifier is absent, linked, or not executable"; exit 1; }
[[ "$output_root" == /* ]] \
  || { echo >&2 "BLOCKED: output root must be absolute"; exit 64; }

SYSTEMA_SOURCE_PACKAGE=$package_dir SYSTEMA_SOURCE_BACKUP_ROOT=$output_root python3 -I - <<'PY'
import os
import pathlib
import stat
import sys

source = pathlib.Path(os.environ["SYSTEMA_SOURCE_PACKAGE"])
output = pathlib.Path(os.environ["SYSTEMA_SOURCE_BACKUP_ROOT"])


def reject(message):
    print(f"BLOCKED: {message}", file=sys.stderr)
    raise SystemExit(1)


try:
    source_resolved = source.resolve(strict=True)
    output_resolved = output.resolve(strict=True)
except OSError:
    reject("source package and output root must already exist")
if source_resolved != source or output_resolved != output:
    reject("source package and output root must use canonical paths without aliases")
for path, label in ((source, "source package"), (output, "output root")):
    current = pathlib.Path(path.anchor)
    for component in path.parts[1:]:
        current = current / component
        metadata = current.lstat()
        if stat.S_ISLNK(metadata.st_mode):
            reject(f"{label} contains a symbolic-link component")
        if os.geteuid() == 0 and (
            metadata.st_uid != 0 or metadata.st_gid != 0 or metadata.st_mode & 0o022
        ):
            reject(f"{label} has a non-root-owned or writable privileged path component")
if not source.is_dir() or source.is_symlink():
    reject("source package must be a real directory")
if source.lstat().st_uid != os.geteuid() or source.lstat().st_gid != os.getegid():
    reject("source package must be owned by the invoking account and group")
if source.lstat().st_mode & 0o222:
    reject("source package must be an immutable non-writable directory")
if not output.is_dir() or output.is_symlink():
    reject("output root must be a real directory")
output_metadata = output.lstat()
if output_metadata.st_uid != os.geteuid():
    reject("output root must be owned by the invoking account")
if stat.S_IMODE(output_metadata.st_mode) != 0o700:
    reject("output root must have exact mode 0700")
if source == output or source in output.parents or output in source.parents:
    reject("source package and output root must be disjoint trees")
for sentinel in ("LICENSE", "compose.production.yml", "validate-standalone.sh"):
    candidate = source / sentinel
    if not candidate.is_file() or candidate.is_symlink():
        reject("source package is missing a required standalone-release sentinel")
PY

work=$(mktemp -d "$output_root/.incoming.XXXXXXXX")
chmod 0700 "$work"
cleanup() {
  rc=$?
  if [[ -n ${work:-} && -e ${work:-} ]]; then
    chmod -R u+w -- "$work" 2>/dev/null || true
    rm -rf -- "$work"
  fi
  trap - EXIT
  exit "$rc"
}
trap cleanup EXIT

include_list=$work/.include-list
source_manifest=$work/SOURCE-MANIFEST.json

write_source_inventory() {
  local list_path=$1 manifest_path=$2
  SYSTEMA_SOURCE_PACKAGE=$package_dir SYSTEMA_SOURCE_INCLUDE_LIST=$list_path \
    SYSTEMA_SOURCE_MANIFEST=$manifest_path python3 -I - <<'PY'
import hashlib
import json
import os
import pathlib
import re
import stat
import sys

source = pathlib.Path(os.environ["SYSTEMA_SOURCE_PACKAGE"])
include_path = pathlib.Path(os.environ["SYSTEMA_SOURCE_INCLUDE_LIST"])
manifest_path = pathlib.Path(os.environ["SYSTEMA_SOURCE_MANIFEST"])
portable = re.compile(r"^[A-Za-z0-9._-]+$")


def reject_policy():
    print("BLOCKED: standalone source policy is missing, malformed, unsafe, or inconsistent", file=sys.stderr)
    raise SystemExit(1)


def reject_source(message):
    print(f"BLOCKED: {message}", file=sys.stderr)
    raise SystemExit(1)


policy_path = source / "standalone-source-policy.json"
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
    descriptor = os.open(policy_path, os.O_RDONLY | os.O_NOFOLLOW)
    try:
        opened_policy = os.fstat(descriptor)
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
        policy_bytes = b""
        while True:
            chunk = os.read(descriptor, 64 * 1024)
            if not chunk:
                break
            policy_bytes += chunk
            if len(policy_bytes) > 64 * 1024:
                reject_policy()
        policy = json.loads(policy_bytes.decode("utf-8"))
        final_policy = os.fstat(descriptor)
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
        os.close(descriptor)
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
if stat.S_IMODE(source.lstat().st_mode) != int(policy["rootSourceMode"], 8):
    reject_policy()

expected = {}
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
        or not all(portable.fullmatch(part) for part in pathlib.PurePosixPath(relative).parts)
        or relative in expected
        or item_type not in ("file", "directory")
        or source_mode not in ("0444", "0555")
        or archive_mode not in ("0644", "0755")
        or (item_type == "directory" and (source_mode, archive_mode) != ("0555", "0755"))
        or (item_type == "file" and (source_mode, archive_mode) not in (("0444", "0644"), ("0555", "0755")))
    ):
        reject_policy()
    expected[relative] = (item_type, int(source_mode, 8), int(archive_mode, 8))
    ordered_policy_paths.append(relative)
if ordered_policy_paths != sorted(ordered_policy_paths, key=lambda value: value.encode("utf-8")):
    reject_policy()
for relative, (item_type, _, _) in expected.items():
    parent = pathlib.PurePosixPath(relative).parent
    while parent != pathlib.PurePosixPath("."):
        if expected.get(parent.as_posix(), (None,))[0] != "directory":
            reject_policy()
        parent = parent.parent


entries = []
unsafe = {
    "linked_or_special": 0,
    "nonportable_name": 0,
    "hardlinked_file": 0,
    "unexpected_path": 0,
    "unexpected_owner": 0,
    "incorrect_mode": 0,
    "missing_path": 0,
}
seen_paths = set()
for directory, directory_names, file_names in os.walk(source, topdown=True, followlinks=False):
    directory_names.sort()
    file_names.sort()
    directory_path = pathlib.Path(directory)
    for name in list(directory_names) + list(file_names):
        path = directory_path / name
        relative = path.relative_to(source)
        try:
            metadata = path.lstat()
        except OSError:
            unsafe["linked_or_special"] += 1
            continue
        is_directory = stat.S_ISDIR(metadata.st_mode)
        is_file = stat.S_ISREG(metadata.st_mode)
        if stat.S_ISLNK(metadata.st_mode) or not (is_directory or is_file):
            unsafe["linked_or_special"] += 1
            if name in directory_names:
                directory_names.remove(name)
            continue
        if not all(part not in ("", ".", "..") and portable.fullmatch(part) for part in relative.parts):
            unsafe["nonportable_name"] += 1
            if name in directory_names:
                directory_names.remove(name)
            continue
        relative_text = relative.as_posix()
        expected_entry = expected.get(relative_text)
        actual_type = "directory" if is_directory else "file"
        if expected_entry is None or expected_entry[0] != actual_type:
            unsafe["unexpected_path"] += 1
            if name in directory_names:
                directory_names.remove(name)
            continue
        if is_file and metadata.st_nlink != 1:
            unsafe["hardlinked_file"] += 1
            continue
        if stat.S_IMODE(metadata.st_mode) != expected_entry[1]:
            unsafe["incorrect_mode"] += 1
            if name in directory_names:
                directory_names.remove(name)
            continue
        if metadata.st_uid != os.geteuid() or metadata.st_gid != os.getegid():
            unsafe["unexpected_owner"] += 1
            continue
        seen_paths.add(relative_text)
        entries.append((relative_text, metadata, is_directory))

unsafe["missing_path"] = len(set(expected) - seen_paths)

if any(unsafe.values()):
    summary = ", ".join(f"{key}={value}" for key, value in sorted(unsafe.items()) if value)
    print(f"BLOCKED: standalone source contains material outside the closed backup policy ({summary})", file=sys.stderr)
    raise SystemExit(1)

entries.sort(key=lambda entry: entry[0].encode("utf-8"))
files = []
declared_total = 0
with include_path.open("wb") as include:
    for relative, metadata, is_directory in entries:
        include.write(("./" + relative).encode("utf-8") + b"\0")
        if is_directory:
            continue
        path = source / relative
        descriptor = os.open(path, os.O_RDONLY | os.O_NOFOLLOW)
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
                reject_source("standalone source changed while its inventory was read")
            digest = hashlib.sha256()
            total = 0
            while True:
                chunk = os.read(descriptor, 1024 * 1024)
                if not chunk:
                    break
                digest.update(chunk)
                total += len(chunk)
                if total > 64 * 1024 * 1024:
                    reject_source("standalone source package exceeds its bounded size policy")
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
            reject_source("standalone source changed while its inventory was read")
        declared_total += total
        if declared_total > 64 * 1024 * 1024:
            reject_source("standalone source package exceeds its bounded size policy")
        files.append({
            "path": relative,
            "sha256": digest.hexdigest(),
            "bytes": metadata.st_size,
            "mode": format(stat.S_IMODE(metadata.st_mode), "04o"),
        })

manifest = {
    "schema": "systema.standalone-source-inventory.v1",
    "policy": "systema.standalone-source-policy.v1",
    "files": files,
}
with manifest_path.open("w", encoding="utf-8", newline="\n") as handle:
    json.dump(manifest, handle, sort_keys=True, separators=(",", ":"))
    handle.write("\n")
PY
  chmod 0600 "$list_path" "$manifest_path"
}

write_source_inventory "$include_list" "$source_manifest"
archive=$work/standalone-source.tar.gz
tar --create --file=- --directory="$package_dir" --null --verbatim-files-from \
  --no-recursion --files-from="$include_list" --sort=name --mtime='@0' \
  --owner=0 --group=0 --numeric-owner --pax-option=delete=atime,delete=ctime \
  --mode='u+rwX,go+rX,go-w' | gzip -n -9 >"$archive"
chmod 0600 "$archive"
gzip -t -- "$archive"

post_list=$work/.post-include-list
post_manifest=$work/.post-source-manifest.json
write_source_inventory "$post_list" "$post_manifest"
cmp -s -- "$include_list" "$post_list" && cmp -s -- "$source_manifest" "$post_manifest" \
  || { echo >&2 "BLOCKED: standalone source changed while its backup was being created"; exit 1; }

rm -f -- "$include_list" "$post_list" "$post_manifest"
archive_sha=$(sha256sum -- "$archive" | awk '{print $1}')
manifest_sha=$(sha256sum -- "$source_manifest" | awk '{print $1}')
created_at=$(date -u +%Y-%m-%dT%H:%M:%SZ)
SYSTEMA_BACKUP_CREATED_AT=$created_at SYSTEMA_BACKUP_ARCHIVE_SHA=$archive_sha \
  SYSTEMA_BACKUP_MANIFEST_SHA=$manifest_sha python3 -I - "$work/BACKUP.json" <<'PY'
import json
import os
import sys

document = {
    "schema": "systema.standalone-source-backup.v1",
    "createdAt": os.environ["SYSTEMA_BACKUP_CREATED_AT"],
    "scope": "standalone-systema-package",
    "pathPolicy": "systema.standalone-source-policy.v1",
    "archiveSha256": os.environ["SYSTEMA_BACKUP_ARCHIVE_SHA"],
    "sourceManifestSha256": os.environ["SYSTEMA_BACKUP_MANIFEST_SHA"],
}
with open(sys.argv[1], "w", encoding="utf-8", newline="\n") as handle:
    json.dump(document, handle, sort_keys=True, separators=(",", ":"))
    handle.write("\n")
PY
chmod 0600 "$work/BACKUP.json"
(
  cd "$work"
  sha256sum -- BACKUP.json SOURCE-MANIFEST.json standalone-source.tar.gz >SHA256SUMS
  chmod 0600 SHA256SUMS
  sha256sum --check --strict SHA256SUMS >/dev/null
)
"$backup_verifier" --staged "$work" >/dev/null

generation_digest=$(sha256sum -- "$work/SHA256SUMS" | awk '{print $1}')
generation="systema-source-${created_at//[-:]/}-$generation_digest"
final="$output_root/$generation"
[[ ! -e "$final" && ! -L "$final" ]] \
  || { echo >&2 "BLOCKED: source-backup generation already exists"; exit 1; }

SYSTEMA_FSYNC_ROOT=$work python3 -I - <<'PY'
import os
import pathlib

root = pathlib.Path(os.environ["SYSTEMA_FSYNC_ROOT"])
for path in sorted(root.iterdir(), key=lambda value: value.name):
    if path.name.startswith(".") or path.is_symlink() or not path.is_file():
        raise SystemExit("staged backup contains an unexpected entry")
    descriptor = os.open(path, os.O_RDONLY | os.O_NOFOLLOW)
    try:
        os.fsync(descriptor)
    finally:
        os.close(descriptor)
descriptor = os.open(root, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
try:
    os.fsync(descriptor)
finally:
    os.close(descriptor)
PY

find "$work" -mindepth 1 -maxdepth 1 -type f -exec chmod 0400 -- {} +
chmod 0500 "$work"
SYSTEMA_FSYNC_ROOT=$work python3 -I - <<'PY'
import os
import pathlib

root = pathlib.Path(os.environ["SYSTEMA_FSYNC_ROOT"])
for path in sorted(root.iterdir(), key=lambda value: value.name):
    descriptor = os.open(path, os.O_RDONLY | os.O_NOFOLLOW)
    try:
        os.fsync(descriptor)
    finally:
        os.close(descriptor)
descriptor = os.open(root, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
try:
    os.fsync(descriptor)
finally:
    os.close(descriptor)
PY

mv -T -- "$work" "$final"
work=
"$backup_verifier" --expected-digest "$generation_digest" "$final" >/dev/null
SYSTEMA_FSYNC_ROOT=$output_root python3 -I - <<'PY'
import os

descriptor = os.open(os.environ["SYSTEMA_FSYNC_ROOT"], os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
try:
    os.fsync(descriptor)
finally:
    os.close(descriptor)
PY
printf 'Standalone source backup: OK generation=%s digest=%s\n' "$generation" "$generation_digest"

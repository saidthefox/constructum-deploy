#!/bin/bash -p
# Read-only preflight for backup artifacts made by the retired host-wide backup jobs.
# It deliberately reports only aggregate reason codes: archive member names and contents stay private.
set -Eeuo pipefail
umask 077
export PATH=/usr/bin:/bin
export LC_ALL=C
unset CDPATH ENV BASH_ENV PYTHONHOME PYTHONPATH PYTHONSTARTUP PYTHONINSPECT \
  TAR_OPTIONS TAPE RSH GZIP POSIXLY_CORRECT
builtin unset -f python3 2>/dev/null || true

json=0
audit_root=/
while (($#)); do
  case "$1" in
    --json)
      json=1
      shift
      ;;
    --root)
      (($# >= 2)) || { echo >&2 "usage: $0 [--json] [--root /absolute/audit-root]"; exit 64; }
      audit_root=$2
      shift 2
      ;;
    *)
      echo >&2 "usage: $0 [--json] [--root /absolute/audit-root]"
      exit 64
      ;;
  esac
done

[[ "$audit_root" == /* ]] \
  || { echo >&2 "BLOCKED: audit root must be absolute"; exit 64; }

SYSTEMA_LEGACY_AUDIT_ROOT=$audit_root SYSTEMA_LEGACY_AUDIT_JSON=$json python3 -I - <<'PY'
import fnmatch
import json
import os
import pathlib
import stat
import sys
import tarfile
from collections import Counter


root_input = pathlib.Path(os.environ["SYSTEMA_LEGACY_AUDIT_ROOT"])
json_output = os.environ["SYSTEMA_LEGACY_AUDIT_JSON"] == "1"


def blocked(message, code=64):
    print(f"BLOCKED: {message}", file=sys.stderr)
    raise SystemExit(code)


try:
    root = root_input.resolve(strict=True)
except OSError:
    blocked("audit root does not exist or cannot be resolved")
if root != root_input:
    blocked("audit root must be one canonical path without symbolic-link aliases")
if not root.is_dir() or root.is_symlink():
    blocked("audit root must be a real directory")

# A real-host audit expects root ownership. A fixture-root audit expects the
# invoking uid so the exact checks remain executable without privileged tests.
expected_uid = 0 if root == pathlib.Path("/") else os.geteuid()
expected_gid = 0 if root == pathlib.Path("/") else os.getegid()
reasons = Counter()
checked_directories = 0
checked_artifacts = 0
checked_general_archives = 0
directory_cache = {}
directory_safety = {}
unsafe_parent_components = set()


def components_without_links(relative):
    current = root
    safe = True
    for component in pathlib.PurePosixPath(relative).parts:
        if component in ("", ".", ".."):
            reasons["unsafe_path_component"] += 1
            return None, False
        current = current / component
        try:
            metadata = current.lstat()
        except FileNotFoundError:
            return None, False
        except OSError:
            reasons["unreadable_path_metadata"] += 1
            return None, False
        if stat.S_ISLNK(metadata.st_mode):
            reasons["symlinked_path_component"] += 1
            return None, False
        if current != root / relative and not stat.S_ISDIR(metadata.st_mode):
            reasons["non_directory_path_component"] += 1
            return None, False
        if (
            metadata.st_uid != expected_uid
            or metadata.st_gid != expected_gid
            or metadata.st_mode & 0o022
        ):
            safe = False
            unsafe_parent_components.add(str(current.relative_to(root)))
    return current, safe


def check_directory(relative):
    global checked_directories
    if relative in directory_cache:
        return directory_cache[relative]
    path, component_safe = components_without_links(relative)
    if path is None or not path.exists():
        directory_cache[relative] = None
        directory_safety[relative] = False
        return None
    checked_directories += 1
    metadata = path.lstat()
    if not stat.S_ISDIR(metadata.st_mode):
        reasons["backup_path_is_not_directory"] += 1
        directory_cache[relative] = None
        directory_safety[relative] = False
        return None
    if metadata.st_uid != expected_uid:
        reasons["unexpected_directory_owner"] += 1
    if metadata.st_gid != expected_gid:
        reasons["unexpected_directory_group"] += 1
    if stat.S_IMODE(metadata.st_mode) != 0o700:
        reasons["unsafe_directory_permissions"] += 1
    directory_safety[relative] = (
        component_safe
        and metadata.st_uid == expected_uid
        and metadata.st_gid == expected_gid
        and stat.S_IMODE(metadata.st_mode) == 0o700
    )
    directory_cache[relative] = path
    return path


def secret_like_member(name):
    if "\x00" in name or name.startswith("/"):
        return True
    pure = pathlib.PurePosixPath(name)
    parts = [part.lower() for part in pure.parts if part not in ("", ".")]
    if any(part == ".." for part in parts):
        return True
    if any(part in {"secrets", "credentials", "keys", ".ssh", ".gnupg"} for part in parts[:-1]):
        return True
    if not parts:
        return False
    base = parts[-1]
    if base == ".env" or (base.startswith(".env.") and not base.endswith(".example")):
        return True
    if base in {".pgpass", ".npmrc", "id_rsa", "id_ed25519", "credentials.json"}:
        return True
    return base.endswith((".pem", ".key", ".p12", ".pfx"))


def inspect_general_archive(path, expected):
    global checked_general_archives
    checked_general_archives += 1
    secret_like = False
    unsafe_type = False
    declared_bytes = 0
    try:
        descriptor = os.open(path, os.O_RDONLY | os.O_NOFOLLOW)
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
            expected.st_dev,
            expected.st_ino,
            expected.st_size,
            expected.st_mtime_ns,
            expected.st_ctime_ns,
            expected.st_nlink,
            expected.st_uid,
            expected.st_gid,
            stat.S_IMODE(expected.st_mode),
        ):
            os.close(descriptor)
            reasons["artifact_changed_during_audit"] += 1
            return
        with os.fdopen(descriptor, "rb") as handle:
            with tarfile.open(fileobj=handle, mode="r:gz") as archive:
                member_count = 0
                for member in archive:
                    member_count += 1
                    declared_bytes += max(member.size, 0)
                    pax_bytes = sum(len(str(key)) + len(str(value)) for key, value in member.pax_headers.items())
                    if (
                        member_count > 100_000
                        or declared_bytes > 16 * 1024 * 1024 * 1024
                        or len(member.name) > 4096
                        or pax_bytes > 64 * 1024
                    ):
                        raise tarfile.ReadError("archive metadata exceeds the bounded audit policy")
                    secret_like = secret_like or secret_like_member(member.name)
                    unsafe_type = unsafe_type or not (member.isfile() or member.isdir())
                final = os.fstat(handle.fileno())
                if (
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
                    expected.st_dev,
                    expected.st_ino,
                    expected.st_size,
                    expected.st_mtime_ns,
                    expected.st_ctime_ns,
                    expected.st_nlink,
                    expected.st_uid,
                    expected.st_gid,
                    stat.S_IMODE(expected.st_mode),
                ):
                    reasons["artifact_changed_during_audit"] += 1
                    return
    except (OSError, tarfile.TarError, ValueError):
        reasons["invalid_general_archive"] += 1
        return
    if secret_like:
        reasons["general_archive_contains_excluded_material"] += 1
    if unsafe_type:
        reasons["general_archive_contains_unsafe_member_type"] += 1


def check_artifact(path, *, inspect_archive, directory_relative):
    global checked_artifacts
    checked_artifacts += 1
    try:
        metadata = path.lstat()
    except OSError:
        reasons["unreadable_artifact_metadata"] += 1
        return
    if not stat.S_ISREG(metadata.st_mode) or stat.S_ISLNK(metadata.st_mode):
        reasons["backup_artifact_is_not_regular_file"] += 1
        return
    if metadata.st_nlink != 1:
        reasons["hardlinked_backup_artifact"] += 1
    if metadata.st_uid != expected_uid:
        reasons["unexpected_artifact_owner"] += 1
    if metadata.st_gid != expected_gid:
        reasons["unexpected_artifact_group"] += 1
    if stat.S_IMODE(metadata.st_mode) not in (0o400, 0o600):
        reasons["unsafe_artifact_permissions"] += 1
    if metadata.st_size == 0:
        reasons["empty_backup_artifact"] += 1
    if inspect_archive:
        # The name itself identifies the retired broad plaintext job and is
        # always a blocker. Member parsing is optional evidence gathering and
        # is deferred until containment removes attacker/writer races.
        reasons["retired_general_archive_present"] += 1
        parse_safe = (
            directory_safety.get(directory_relative, False)
            and metadata.st_uid == expected_uid
            and metadata.st_gid == expected_gid
            and stat.S_IMODE(metadata.st_mode) in (0o400, 0o600)
            and metadata.st_nlink == 1
            and 0 < metadata.st_size <= 4 * 1024 * 1024 * 1024
        )
        if parse_safe:
            inspect_general_archive(path, metadata)
        else:
            reasons["general_archive_member_scan_deferred"] += 1


def matching_files(directory_relative, pattern):
    directory = check_directory(directory_relative)
    if directory is None:
        return []
    try:
        return sorted(
            entry for entry in directory.iterdir()
            if fnmatch.fnmatchcase(entry.name, pattern)
        )
    except OSError:
        reasons["unreadable_backup_directory"] += 1
        return []


# Check common parents as well as exact leaves: a mode-0600 file is still
# exposed to deletion or replacement when its containing directory is writable.
for directory_relative in (
    "srv/scratch/backups",
    "srv/scratch/backups/daily",
    "srv/scratch/backups/weekly",
    "srv/backups",
    "srv/backups/systema-log",
    "srv/backups/systema",
    "srv/backups/systema-chain",
):
    check_directory(directory_relative)

artifact_specs = (
    ("srv/scratch/backups/daily", "docker-*.tar.gz", True),
    ("srv/scratch/backups/weekly", "docker-*.tar.gz", True),
    ("srv/backups/systema-log", "prod_*.tar.gz", False),
    ("srv/backups/systema", "systema_*.sql.gz", False),
    ("srv/backups/systema-chain", "chain_*.db", False),
)
seen = set()
for directory_relative, pattern, inspect_archive in artifact_specs:
    for artifact in matching_files(directory_relative, pattern):
        try:
            metadata = artifact.lstat()
            identity = (metadata.st_dev, metadata.st_ino)
        except OSError:
            identity = (-1, hash(str(artifact)))
        if identity in seen:
            continue
        seen.add(identity)
        check_artifact(
            artifact,
            inspect_archive=inspect_archive,
            directory_relative=directory_relative,
        )

if unsafe_parent_components:
    reasons["unsafe_parent_path_ownership_or_permissions"] = len(unsafe_parent_components)

result = {
    "schema": "systema.legacy-backup-audit.v1",
    "status": "blocked" if reasons else "ok",
    "checked": {
        "directories": checked_directories,
        "artifacts": checked_artifacts,
        "generalArchives": checked_general_archives,
    },
    "findings": dict(sorted(reasons.items())),
}
if json_output:
    print(json.dumps(result, sort_keys=True, separators=(",", ":")))
elif reasons:
    print(
        "BLOCKED: legacy backup preflight found unsafe backup state; no files were changed",
        file=sys.stderr,
    )
    for reason, count in sorted(reasons.items()):
        print(f"  {reason}: {count}", file=sys.stderr)
else:
    print(
        "Legacy backup exposure preflight: OK "
        f"({checked_directories} directories, {checked_artifacts} artifacts, "
        f"{checked_general_archives} general archives checked; no files changed)"
    )
raise SystemExit(1 if reasons else 0)
PY

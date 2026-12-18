#!/usr/bin/env bash
set -Eeuo pipefail

usage() {
  cat >&2 <<'EOF'
Usage:
  build-postgres-image.sh postgres-base@sha256:<digest> OUTPUT.oci.tar
  build-postgres-image.sh --export-context OUTPUT.tar

Build a normalized Linux/amd64 OCI archive from the systema/ subtree of the
exact clean HEAD commit. The audit-only --export-context form writes the same
normalized Git-object context without invoking Docker.
EOF
}

die() {
  printf 'PostgreSQL image build refused: %s\n' "$*" >&2
  exit 1
}

mode=build
if (($# == 2)) && [[ $1 == --export-context ]]; then
  mode=export-context
  output_input=$2
elif (($# == 2)); then
  base_image=$1
  output_input=$2
else
  usage
  exit 64
fi

if [[ $mode == build ]] &&
   [[ ! $base_image =~ ^[^[:space:]]+@sha256:[0-9a-fA-F]{64}$ ]]; then
  echo >&2 "PostgreSQL base image must be selected by an OCI sha256 digest"
  exit 65
fi

package_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
ops_root=$(git -C "$package_dir" rev-parse --show-toplevel 2>/dev/null) ||
  die "the builder is not inside the reviewed Docker ops Git worktree"
ops_root=$(cd -- "$ops_root" && pwd -P)
[[ $package_dir == "$ops_root/systema" ]] ||
  die "the builder is not in the systema/ subtree of the Git worktree"

[[ -z $(git -C "$ops_root" status --porcelain=v1 --untracked-files=all) ]] ||
  die "the Docker ops source worktree is not clean"

ops_revision=$(git -C "$ops_root" rev-parse --verify 'HEAD^{commit}') ||
  die "HEAD is not a commit"
[[ $ops_revision =~ ^[0-9a-f]{40}$ ]] ||
  die "HEAD did not resolve to a full SHA-1 commit ID"
source_tree=$(git -C "$ops_root" rev-parse --verify "$ops_revision^{tree}") ||
  die "cannot resolve the Docker ops source tree"
package_tree=$(git -C "$ops_root" rev-parse --verify "$ops_revision:systema") ||
  die "cannot resolve the systema/ source tree"
source_date_epoch=$(git -C "$ops_root" show -s --format=%ct "$ops_revision") ||
  die "cannot read the Docker ops commit timestamp"
[[ $source_date_epoch =~ ^[0-9]+$ ]] ||
  die "the Docker ops commit timestamp is malformed"

output_parent=$(dirname -- "$output_input")
output_name=$(basename -- "$output_input")
[[ $output_name != . && $output_name != .. && -n $output_name ]] ||
  die "the output filename is invalid"
[[ -d $output_parent ]] || die "the output directory does not exist: $output_parent"
output_parent=$(cd -- "$output_parent" && pwd -P)
output="$output_parent/$output_name"
[[ ! -e $output && ! -L $output ]] || die "the output already exists: $output"
case "$output" in
  "$ops_root" | "$ops_root"/*)
    die "the output must be outside the Docker ops source worktree"
    ;;
esac

umask 077
temp_root=$(mktemp -d /tmp/systema-postgres-release.XXXXXX)
case "$temp_root" in
  /tmp/systema-postgres-release.*) ;;
  *) die "mktemp returned an unexpected path" ;;
esac
cleanup() {
  if [[ -n ${temp_root:-} && -d $temp_root ]]; then
    case "$temp_root" in
      /tmp/systema-postgres-release.*) rm -rf -- "$temp_root" ;;
      *) printf 'refusing to remove unexpected temporary path: %s\n' "$temp_root" >&2 ;;
    esac
  fi
}
trap cleanup EXIT

# Export the commit first (rather than archiving the bare subtree object, whose
# timestamp Git may set to wall-clock time), verify its embedded revision, then
# strip only the systema/ prefix and re-tar the exact roster canonically.
source_archive="$temp_root/source.tar"
git -C "$ops_root" -c tar.umask=0022 archive \
  --format=tar \
  --output="$source_archive" \
  "$ops_revision" \
  systema
embedded_revision=$(git get-tar-commit-id < "$source_archive")
[[ $embedded_revision == "$ops_revision" ]] ||
  die "the Git-object export does not identify the selected commit"

context_dir="$temp_root/context"
mkdir -m 0700 "$context_dir"
tar --extract --file="$source_archive" --directory="$context_dir" \
  --strip-components=1 --same-permissions --no-same-owner
context_roster="$temp_root/context-roster"
find "$context_dir" -mindepth 1 -printf '%P\0' | LC_ALL=C sort -z > "$context_roster"
context_tar="$temp_root/context.tar"
tar --create --format=ustar --file="$context_tar" --directory="$context_dir" \
  --no-recursion \
  --mtime="@$source_date_epoch" --owner=0 --group=0 --numeric-owner \
  --mode='u+rwX,go+rX,go-w' --null --files-from="$context_roster"
context_sha256=$(sha256sum "$context_tar" | awk '{print $1}')

if [[ $mode == export-context ]]; then
  [[ ! -e $output && ! -L $output ]] || die "the output appeared during export: $output"
  install -m 0600 -- "$context_tar" "$output"
  [[ $(stat -c '%a' -- "$output") == 600 ]] || die "the retained context mode changed"
  [[ $(sha256sum "$output" | awk '{print $1}') == "$context_sha256" ]] ||
    die "the retained context digest changed"
  printf 'revision=%s\nsourceTree=%s\npackageTree=%s\nsourceDateEpoch=%s\nnormalizedContextSHA256=%s\noutput=%s\n' \
    "$ops_revision" "$source_tree" "$package_tree" "$source_date_epoch" \
    "$context_sha256" "$output"
  exit 0
fi

init_hash=$(git -C "$ops_root" show \
  "$ops_revision:systema/postgres-init/10-runtime-role.sh" | sha256sum | awk '{print $1}')
license_hash=$(git -C "$ops_root" show \
  "$ops_revision:systema/LICENSE" | sha256sum | awk '{print $1}')

# BuildKit's default provenance creates a second attestation/index identity.
# Keep this artifact to one runnable platform manifest; provenance and SBOMs
# are separate evidence bound to the retained OCI manifest digest.
built_archive="$temp_root/image.oci.tar"
docker buildx build \
  --provenance=false \
  --pull \
  --no-cache \
  --platform linux/amd64 \
  --build-arg "POSTGRES_BASE_IMAGE=$base_image" \
  --build-arg "SOURCE_DATE_EPOCH=$source_date_epoch" \
  --label "org.opencontainers.image.revision=$ops_revision" \
  --label "org.systema.first-party-license.expression=MIT" \
  --label "org.systema.first-party-license.scope=/usr/share/licenses/systema-ops/LICENSE" \
  --label "org.systema.postgres-init.sha256=$init_hash" \
  --output "type=oci,dest=$built_archive,rewrite-timestamp=true" \
  --file postgres-image/Dockerfile \
  - < "$context_tar"

# Inspect the OCI descriptor chain and the three first-party filesystem layers
# directly. This intentionally does not load, tag, or run the image.
inspection=$(python3 - "$built_archive" "$ops_revision" "$source_date_epoch" \
  "$init_hash" "$license_hash" <<'PY'
import datetime
import gzip
import hashlib
import io
import json
import posixpath
import re
import sys
import tarfile

archive_path, revision, epoch_text, init_hash, license_hash = sys.argv[1:]
epoch = int(epoch_text)


def refuse(message):
    raise SystemExit(f"PostgreSQL OCI inspection refused: {message}")


def sha256(data):
    return hashlib.sha256(data).hexdigest()


def clean_name(name):
    while name.startswith("./"):
        name = name[2:]
    clean = posixpath.normpath(name)
    if not name or name.startswith("/") or clean in ("", ".", "..") or clean.startswith("../"):
        refuse(f"unsafe archive member path: {name!r}")
    return clean


with tarfile.open(archive_path, mode="r:*") as outer:
    outer_files = {}
    seen = set()
    for member in outer.getmembers():
        name = clean_name(member.name)
        if name in seen:
            refuse(f"duplicate outer archive member: {name}")
        seen.add(name)
        if member.isdir():
            continue
        if not member.isfile():
            refuse(f"non-regular outer archive member: {name}")
        handle = outer.extractfile(member)
        if handle is None:
            refuse(f"cannot read outer archive member: {name}")
        outer_files[name] = handle.read()

required = {"oci-layout", "index.json"}
if not required.issubset(outer_files):
    refuse("archive is missing oci-layout or index.json")
try:
    layout = json.loads(outer_files["oci-layout"])
    index = json.loads(outer_files["index.json"])
except (UnicodeDecodeError, json.JSONDecodeError) as error:
    refuse(f"invalid OCI metadata JSON: {error}")
if layout != {"imageLayoutVersion": "1.0.0"}:
    refuse("unexpected OCI layout version")

blob_pattern = re.compile(r"blobs/sha256/([0-9a-f]{64})")
blob_names = set()
for name, data in outer_files.items():
    match = blob_pattern.fullmatch(name)
    if match:
        if sha256(data) != match.group(1):
            refuse(f"blob digest does not match its filename: {name}")
        blob_names.add(name)
    elif name not in required:
        refuse(f"unexpected outer archive file: {name}")


def descriptor_bytes(descriptor, expected_media_type=None):
    if not isinstance(descriptor, dict):
        refuse("OCI descriptor is not an object")
    digest = descriptor.get("digest")
    if not isinstance(digest, str) or not re.fullmatch(r"sha256:[0-9a-f]{64}", digest):
        refuse("OCI descriptor has a malformed digest")
    name = "blobs/sha256/" + digest.removeprefix("sha256:")
    data = outer_files.get(name)
    if data is None:
        refuse(f"OCI descriptor blob is missing: {digest}")
    if descriptor.get("size") != len(data):
        refuse(f"OCI descriptor size is wrong: {digest}")
    if expected_media_type is not None and descriptor.get("mediaType") != expected_media_type:
        refuse(f"OCI descriptor media type is wrong: {digest}")
    return data


if index.get("schemaVersion") != 2 or index.get("mediaType") != "application/vnd.oci.image.index.v1+json":
    refuse("unexpected OCI index schema")
manifests = index.get("manifests")
if not isinstance(manifests, list) or len(manifests) != 1:
    refuse("OCI index must contain exactly one runnable manifest")
manifest_descriptor = manifests[0]
if manifest_descriptor.get("platform") != {"architecture": "amd64", "os": "linux"}:
    refuse("OCI index is not exactly Linux/amd64")
manifest_bytes = descriptor_bytes(
    manifest_descriptor, "application/vnd.oci.image.manifest.v1+json"
)
try:
    manifest = json.loads(manifest_bytes)
except (UnicodeDecodeError, json.JSONDecodeError) as error:
    refuse(f"invalid OCI manifest JSON: {error}")
if manifest.get("schemaVersion") != 2 or manifest.get("mediaType") != "application/vnd.oci.image.manifest.v1+json":
    refuse("unexpected OCI image manifest schema")

config_descriptor = manifest.get("config")
config_bytes = descriptor_bytes(
    config_descriptor, "application/vnd.oci.image.config.v1+json"
)
try:
    image = json.loads(config_bytes)
except (UnicodeDecodeError, json.JSONDecodeError) as error:
    refuse(f"invalid OCI image config JSON: {error}")
if image.get("architecture") != "amd64" or image.get("os") != "linux":
    refuse("image config is not Linux/amd64")

config = image.get("config")
if not isinstance(config, dict) or config.get("User") != "70:70":
    refuse("image config does not select runtime user 70:70")
labels = config.get("Labels")
if not isinstance(labels, dict):
    refuse("image config has no labels")
expected_labels = {
    "org.opencontainers.image.revision": revision,
    "org.systema.first-party-license.expression": "MIT",
    "org.systema.first-party-license.scope": "/usr/share/licenses/systema-ops/LICENSE",
    "org.systema.postgres-init.sha256": init_hash,
}
for key, value in expected_labels.items():
    if labels.get(key) != value:
        refuse(f"image config label is wrong: {key}")
if "org.opencontainers.image.licenses" in labels:
    refuse("image config has an overbroad whole-image license label")

for assignment in config.get("Env") or []:
    key = assignment.split("=", 1)[0].upper()
    if re.search(r"(?:PASSWORD|SECRET|TOKEN|DATABASE_URL|PRIVATE_KEY|CREDENTIAL)", key):
        refuse(f"image config contains a credential-bearing environment key: {key}")


def at_epoch(value):
    if not isinstance(value, str):
        return False
    try:
        parsed = datetime.datetime.fromisoformat(value.replace("Z", "+00:00"))
    except ValueError:
        return False
    return int(parsed.timestamp()) == epoch


if not at_epoch(image.get("created")):
    refuse("image creation timestamp is not the Docker ops commit time")

layers = manifest.get("layers")
if not isinstance(layers, list) or len(layers) < 3:
    refuse("image manifest has too few filesystem layers")
layer_bytes = []
reachable = {
    "blobs/sha256/" + manifest_descriptor["digest"].removeprefix("sha256:"),
    "blobs/sha256/" + config_descriptor["digest"].removeprefix("sha256:"),
}
for descriptor in layers:
    media_type = descriptor.get("mediaType")
    if media_type not in (
        "application/vnd.oci.image.layer.v1.tar+gzip",
        "application/vnd.oci.image.layer.v1.tar",
    ):
        refuse(f"unsupported OCI layer media type: {media_type}")
    data = descriptor_bytes(descriptor)
    layer_bytes.append(data)
    reachable.add("blobs/sha256/" + descriptor["digest"].removeprefix("sha256:"))
if blob_names != reachable:
    refuse("OCI archive contains missing or unreferenced blobs")

diff_ids = (image.get("rootfs") or {}).get("diff_ids")
if not isinstance(diff_ids, list) or len(diff_ids) != len(layers):
    refuse("image config rootfs does not match the manifest layers")
for descriptor, data, diff_id in zip(layers, layer_bytes, diff_ids):
    if descriptor["mediaType"].endswith("+gzip"):
        stream = gzip.GzipFile(fileobj=io.BytesIO(data))
    else:
        stream = io.BytesIO(data)
    digest = hashlib.sha256()
    while True:
        chunk = stream.read(1024 * 1024)
        if not chunk:
            break
        digest.update(chunk)
    if diff_id != "sha256:" + digest.hexdigest():
        refuse("an image layer does not match its config diff_id")

history = image.get("history")
if not isinstance(history, list) or len(history) < 4:
    refuse("image history is incomplete")
tail = history[-4:]
commands = [entry.get("created_by", "") for entry in tail]
needles = [
    "COPY --chown=70:70 --chmod=0555 postgres-init/10-runtime-role.sh",
    "mkdir -p /usr/share/licenses/systema-ops",
    "COPY --chown=70:70 --chmod=0444 LICENSE",
    "USER 70:70",
]
if any(needle not in command for needle, command in zip(needles, commands)):
    refuse("image history does not end with the reviewed PostgreSQL packaging steps")
if [bool(entry.get("empty_layer")) for entry in tail] != [False, False, False, True]:
    refuse("image history layer shape differs from the reviewed packaging steps")
if not all(at_epoch(entry.get("created")) for entry in tail):
    refuse("first-party image history timestamps are not the Docker ops commit time")

expected_rosters = [
    {
        "docker-entrypoint-initdb.d",
        "docker-entrypoint-initdb.d/10-runtime-role.sh",
    },
    {
        "usr",
        "usr/share",
        "usr/share/licenses",
        "usr/share/licenses/systema-ops",
    },
    {
        "usr",
        "usr/share",
        "usr/share/licenses",
        "usr/share/licenses/systema-ops",
        "usr/share/licenses/systema-ops/LICENSE",
    },
]
introduced_files = {}
for number, (data, expected) in enumerate(zip(layer_bytes[-3:], expected_rosters), start=1):
    with tarfile.open(fileobj=io.BytesIO(data), mode="r:*") as layer:
        members = layer.getmembers()
        names = [clean_name(member.name) for member in members]
        if len(names) != len(set(names)):
            refuse(f"first-party layer {number} contains duplicate paths")
        if set(names) != expected:
            refuse(f"first-party layer {number} has an unexpected source roster")
        for member, name in zip(members, names):
            if member.isfile():
                handle = layer.extractfile(member)
                if handle is None:
                    refuse(f"cannot read first-party image file: {name}")
                introduced_files[name] = (handle.read(), member)
            elif not member.isdir():
                refuse(f"first-party layer contains a link or special file: {name}")

expected_files = {
    "docker-entrypoint-initdb.d/10-runtime-role.sh": (init_hash, 0o555),
    "usr/share/licenses/systema-ops/LICENSE": (license_hash, 0o444),
}
if set(introduced_files) != set(expected_files):
    refuse("first-party regular-file roster is not closed")
for name, (expected_hash, expected_mode) in expected_files.items():
    data, member = introduced_files[name]
    if sha256(data) != expected_hash:
        refuse(f"first-party image file differs from its exact Git blob: {name}")
    if member.mode != expected_mode or member.uid != 70 or member.gid != 70:
        refuse(f"first-party image file metadata is wrong: {name}")
    if member.mtime != epoch:
        refuse(f"first-party image file timestamp is not normalized: {name}")

for name in introduced_files:
    lower = name.lower()
    if lower.endswith((".env", ".pem", ".key", ".p12", ".pfx", ".db", ".sqlite", ".dump", ".backup")):
        refuse(f"credential or database-shaped file entered the image: {name}")

print("manifestDigest=" + manifest_descriptor["digest"])
print("configDigest=" + config_descriptor["digest"])
print("platform=linux/amd64")
print("firstPartySourceRoster=docker-entrypoint-initdb.d/10-runtime-role.sh,usr/share/licenses/systema-ops/LICENSE")
PY
)
printf '%s\n' "$inspection"

archive_sha256=$(sha256sum "$built_archive" | awk '{print $1}')
[[ ! -e $output && ! -L $output ]] || die "the output appeared during the build: $output"
install -m 0600 -- "$built_archive" "$output"
[[ $(stat -c '%a' -- "$output") == 600 ]] || die "the retained OCI archive mode changed"
[[ $(sha256sum "$output" | awk '{print $1}') == "$archive_sha256" ]] ||
  die "the retained OCI archive digest changed"
printf 'revision=%s\nsourceTree=%s\npackageTree=%s\nsourceDateEpoch=%s\nnormalizedContextSHA256=%s\ninitializerSHA256=%s\nlicenseSHA256=%s\noutput=%s\narchiveSHA256=%s\n' \
  "$ops_revision" "$source_tree" "$package_tree" "$source_date_epoch" \
  "$context_sha256" "$init_hash" "$license_hash" "$output" "$archive_sha256"

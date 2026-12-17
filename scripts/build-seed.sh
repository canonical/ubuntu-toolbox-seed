#!/usr/bin/env bash
# Build localhost/ubuntu-toolbox:26.04 and export it as an uncompressed OCI
# layout payload plus checksum/build/package metadata.
set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd -- "$SCRIPT_DIR/.." && pwd)"

readonly IMAGE_REF="localhost/ubuntu-toolbox:26.04"
readonly BASE_REF="docker.io/library/ubuntu:26.04@sha256:065aa8626841f16057b78b027b464cd59c4fac36c204c72dcbf48d66f5fa8a96"
readonly UBUNTU_SNAPSHOT="20261106T000000Z"
# 2026-11-06T00:00:00Z, matching the pinned snapshot/base image.
readonly SOURCE_DATE_EPOCH=1793923200
readonly ARCH="amd64"

cache_dir="${XDG_CACHE_HOME:-$HOME/.cache}/ubuntu-toolbox-seed"
output_dir="$REPO_ROOT/seed"
use_build_cache=1

die() {
    printf 'build-seed.sh: %s\n' "$*" >&2
    exit 1
}

usage() {
    cat <<EOF
Usage: $0 [--cache-dir DIR] [--output-dir DIR] [--no-cache]

Build $IMAGE_REF and write an uncompressed OCI image layout and metadata:
  DIR/oci/                  OCI image layout (uncompressed .tar layer blob)
  DIR/manifest.json         image/tag/digest/build/package metadata
  DIR/manifest.txt          same metadata, plain text
  DIR/package-manifest.txt  exact installed package=version list
  DIR/packages.lock         input package pins
  DIR/SHA256SUMS            SHA-256 checksums of files under DIR

Options:
  --cache-dir DIR   Podman build cache (default: \$XDG_CACHE_HOME/ubuntu-toolbox-seed)
  --output-dir DIR  Output directory (default: <repo>/seed)
  --no-cache        Do not use the podman build layer cache.
EOF
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --cache-dir)
            [ "$#" -ge 2 ] || die "--cache-dir needs a value"
            cache_dir="$2"
            shift 2
            ;;
        --output-dir)
            [ "$#" -ge 2 ] || die "--output-dir needs a value"
            output_dir="$2"
            shift 2
            ;;
        --no-cache)
            use_build_cache=0
            shift
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            die "unknown argument: $1 (try --help)"
            ;;
    esac
done

if [ -n "${FAKEROOTKEY:-}" ] ||
    printf '%s\n' "${LD_PRELOAD:-}" | grep -q 'libfakeroot'; then
    die "refusing to run under fakeroot; run this script without fakeroot"
fi

[ "$(uname -m)" = "x86_64" ] || die "only amd64 is built and validated by this script"
umask 022
for tool in podman jq tar od dd grep sha256sum find sort awk stat; do
    command -v "$tool" >/dev/null 2>&1 || die "required tool not found: $tool"
done
[ -r /etc/ssl/certs/ca-certificates.crt ] ||
    die "host CA bundle /etc/ssl/certs/ca-certificates.crt is required for the snapshot HTTPS mirror"

for path in "$cache_dir" "$output_dir"; do
    case "$path" in
        *\"*|*$'\n'*) die "unsupported character in path: $path" ;;
    esac
done
mkdir -p "$cache_dir" "$output_dir"
cache_dir="$(cd -- "$cache_dir" && pwd -P)"
output_dir="$(cd -- "$output_dir" && pwd -P)"
# Avoid letting a setgid scratch/cache parent leak mode 2755 into the store.
chmod g-s "$cache_dir" "$output_dir" 2>/dev/null || true

build_store="$cache_dir/podman-build-store"
build_runroot="$cache_dir/podman-build-runroot"
cfg_dir="$cache_dir/config"
mkdir -p "$build_store" "$build_runroot" "$cfg_dir"
chmod g-s "$build_store" "$build_runroot" 2>/dev/null || true

# Native rootless overlayfs; no force_mask, override_stat xattrs,
# mount_program or additionalimagestores. The resulting OCI layer is a
# normal uncompressed tar with original ownership/modes in the tar headers.
cat > "$cfg_dir/storage.conf" <<EOF
[storage]
driver = "overlay"
graphroot = "$build_store"
runroot = "$build_runroot"

[storage.options.overlay]
skip_mount_home = "true"
EOF
cat > "$cfg_dir/containers.conf" <<EOF
[containers]
keyring = false

[engine]
cgroup_manager = "cgroupfs"
events_logger = "file"
lock_type = "file"
EOF

export CONTAINERS_STORAGE_CONF="$cfg_dir/storage.conf"
export CONTAINERS_CONF="$cfg_dir/containers.conf"
unset CONTAINERS_GRAPHROOT CONTAINERS_RUNROOT CONTAINERS_STORAGE_DRIVER || true
podman_cmd=(podman --cgroup-manager=cgroupfs)

if ! "${podman_cmd[@]}" image exists "$BASE_REF" >/dev/null 2>&1; then
    printf '==> pulling pinned base image %s\n' "$BASE_REF"
    "${podman_cmd[@]}" pull --platform "linux/$ARCH" "$BASE_REF" ||
        die "failed to pull base image $BASE_REF"
fi

build_flags=(
    build
    --pull=never
    --network=host
    --format=oci
    --timestamp "$SOURCE_DATE_EPOCH"
    --squash-all
    --build-arg "UBUNTU_SNAPSHOT=$UBUNTU_SNAPSHOT"
    -v /etc/ssl/certs/ca-certificates.crt:/run/host-ca.crt:ro
    -t "$IMAGE_REF"
)
if [ "$use_build_cache" -eq 0 ]; then
    build_flags+=(--no-cache)
fi
printf '==> building %s\n' "$IMAGE_REF"
"${podman_cmd[@]}" "${build_flags[@]}" "$REPO_ROOT/image"

printf '==> exporting uncompressed OCI layout\n'
rm -rf -- "$output_dir/oci"
"${podman_cmd[@]}" save --format=oci-dir --uncompressed \
    -o "$output_dir/oci" "$IMAGE_REF"
# Normalize directory/file modes in the payload (the layer blob keeps the
# original container modes in its tar headers).
find "$output_dir/oci" -type d -exec chmod 0755 {} +
find "$output_dir/oci" -type f -exec chmod 0644 {} +
"$SCRIPT_DIR/verify-seed.sh" "$output_dir"

oci="$output_dir/oci"
manifest_blob="$oci/blobs/sha256/$(jq -r '.manifests[0].digest | sub("^sha256:";"")' "$oci/index.json")"
config_digest="$(jq -r '.config.digest' "$manifest_blob")"
layer_digest="$(jq -r '.layers[0].digest' "$manifest_blob")"
layer_size="$(jq -r '.layers[0].size' "$manifest_blob")"
layer_media_type="$(jq -r '.layers[0].mediaType' "$manifest_blob")"
manifest_digest="sha256:$(jq -r '.manifests[0].digest | sub("^sha256:";"")' "$oci/index.json")"
layer_blob="$oci/blobs/sha256/${layer_digest#sha256:}"

# Extract the exact installed package list from the built image layer diff.
diff_dir="$build_store/overlay/${layer_digest#sha256:}/diff"
[ -f "$diff_dir/.containersetupdone" ] || die "cannot locate built image layer diff"
[ -f "$diff_dir/var/lib/dpkg/status" ] || die "missing dpkg status in image layer"
awk '
    /^Package: / { pkg = $2 }
    /^Version: / { ver = $2 }
    /^Status: / { status = $0 }
    /^$/ {
        if (pkg != "" && status == "Status: install ok installed")
            printf "%s=%s\n", pkg, ver
        pkg = ""; ver = ""; status = ""
    }
    END {
        if (pkg != "" && status == "Status: install ok installed")
            printf "%s=%s\n", pkg, ver
    }
' "$diff_dir/var/lib/dpkg/status" | LC_ALL=C sort > "$output_dir/package-manifest.txt"
package_count="$(wc -l < "$output_dir/package-manifest.txt" | tr -d ' ')"
cp "$REPO_ROOT/image/packages.lock" "$output_dir/packages.lock"

jq -n \
    --arg image "$IMAGE_REF" \
    --arg oci_dir "oci" \
    --arg oci_ref "$IMAGE_REF" \
    --arg image_id "${config_digest#sha256:}" \
    --arg config_digest "$config_digest" \
    --arg layer_digest "$layer_digest" \
    --arg layer_blob "oci/blobs/sha256/${layer_digest#sha256:}" \
    --arg layer_media_type "$layer_media_type" \
    --argjson layer_size "$layer_size" \
    --arg layer_sha256 "$(sha256sum "$layer_blob" | awk '{print $1}')" \
    --arg manifest_digest "$manifest_digest" \
    --arg index_sha256 "$(sha256sum "$oci/index.json" | awk '{print $1}')" \
    --arg base_image "$BASE_REF" \
    --arg ubuntu_snapshot "$UBUNTU_SNAPSHOT" \
    --argjson source_date_epoch "$SOURCE_DATE_EPOCH" \
    --arg arch "$ARCH" \
    --argjson package_count "$package_count" \
    '{
        image: $image,
        oci_dir: $oci_dir,
        tag_mapping: {
            index_annotation: "org.opencontainers.image.ref.name",
            oci_ref: $oci_ref
        },
        image_id: $image_id,
        config_digest: $config_digest,
        manifest_digest: $manifest_digest,
        layer_digest: $layer_digest,
        layer_blob: $layer_blob,
        layer_media_type: $layer_media_type,
        layer_size: $layer_size,
        layer_sha256: $layer_sha256,
        index_sha256: $index_sha256,
        compressed: false,
        base_image: $base_image,
        ubuntu_snapshot: $ubuntu_snapshot,
        source_date_epoch: $source_date_epoch,
        arch: $arch,
        package_count: $package_count,
        import_command: ("podman pull oci:<seed>/" + $oci_dir + ":" + $oci_ref)
    }' > "$output_dir/manifest.json"

cat > "$output_dir/manifest.txt" <<EOF
image=$IMAGE_REF
oci_dir=oci
oci_ref=$IMAGE_REF
image_id=${config_digest#sha256:}
config_digest=$config_digest
manifest_digest=$manifest_digest
layer_digest=$layer_digest
layer_blob=oci/blobs/sha256/${layer_digest#sha256:}
layer_media_type=$layer_media_type
layer_size=$layer_size
layer_sha256=$(sha256sum "$layer_blob" | awk '{print $1}')
index_sha256=$(sha256sum "$oci/index.json" | awk '{print $1}')
compressed=false
base_image=$BASE_REF
ubuntu_snapshot=$UBUNTU_SNAPSHOT
source_date_epoch=$SOURCE_DATE_EPOCH
arch=$ARCH
package_count=$package_count
import_command=podman pull oci:<seed>/oci:$IMAGE_REF
EOF

(
    cd -- "$output_dir"
    find oci -type f -print0 | LC_ALL=C sort -z | xargs -0 sha256sum
    printf '%s\n' manifest.json manifest.txt package-manifest.txt packages.lock |
        LC_ALL=C sort | xargs sha256sum
) > "$output_dir/SHA256SUMS"

printf '==> seed payload ready at %s\n' "$output_dir"
printf '    image: %s\n' "$IMAGE_REF"
printf '    image_id: %s\n' "${config_digest#sha256:}"
printf '    layer: %s (%s bytes, %s)\n' "$layer_digest" "$layer_size" "$layer_media_type"
printf '    packages: %s\n' "$package_count"

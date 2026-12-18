#!/usr/bin/env bash
# Verify the structure, checksums, tag mapping and uncompressed payload of a
# generated seed directory.
set -euo pipefail

seed_dir="${1:-}"
[ -n "$seed_dir" ] || {
    echo "usage: $0 <seed-dir>" >&2
    exit 2
}
image_ref="localhost/ubuntu-toolbox:26.04"
die() {
    printf 'verify-seed.sh: %s\n' "$*" >&2
    exit 1
}
for tool in jq tar od dd grep sha256sum; do
    command -v "$tool" >/dev/null 2>&1 || die "required tool not found: $tool"
done
oci="$seed_dir/oci"
[ -f "$oci/oci-layout" ] || die "missing $oci/oci-layout"
[ -f "$oci/index.json" ] || die "missing $oci/index.json"
[ -d "$oci/blobs/sha256" ] || die "missing $oci/blobs/sha256"

layout_version="$(jq -r '.imageLayoutVersion // empty' "$oci/oci-layout")"
[ "$layout_version" = "1.0.0" ] || die "unexpected oci-layout version: $layout_version"

manifest_count="$(jq '.manifests | length' "$oci/index.json")"
[ "$manifest_count" = "1" ] ||
    die "expected one manifest in index.json, got $manifest_count"
index_ref="$(jq -r '.manifests[0].annotations["org.opencontainers.image.ref.name"] // empty' \
    "$oci/index.json")"
[ "$index_ref" = "$image_ref" ] ||
    die "index tag annotation is '$index_ref', expected '$image_ref'"
manifest_digest="$(jq -r '.manifests[0].digest' "$oci/index.json")"
manifest_size="$(jq -r '.manifests[0].size' "$oci/index.json")"
manifest_blob="$oci/blobs/sha256/${manifest_digest#sha256:}"
[ -f "$manifest_blob" ] || die "missing manifest blob for $manifest_digest"
[ "$(stat -c %s "$manifest_blob")" = "$manifest_size" ] ||
    die "manifest blob size mismatch"
[ "$(sha256sum "$manifest_blob" | awk '{print $1}')" = "${manifest_digest#sha256:}" ] ||
    die "manifest blob digest mismatch"

[ "$(jq -r '.schemaVersion' "$manifest_blob")" = "2" ] || die "bad manifest schema"
[ "$(jq -r '.mediaType' "$manifest_blob")" = \
    "application/vnd.oci.image.manifest.v1+json" ] ||
    die "unexpected manifest mediaType"

config_digest="$(jq -r '.config.digest' "$manifest_blob")"
config_blob="$oci/blobs/sha256/${config_digest#sha256:}"
[ -f "$config_blob" ] || die "missing config blob for $config_digest"
[ "$(sha256sum "$config_blob" | awk '{print $1}')" = "${config_digest#sha256:}" ] ||
    die "config blob digest mismatch"
[ "$(jq -r '.architecture' "$config_blob")" = "amd64" ] || die "config arch != amd64"
[ "$(jq -r '.os' "$config_blob")" = "linux" ] || die "config os != linux"
jq -e '.config.Env | index("LANG=en_US.UTF-8") != null' "$config_blob" >/dev/null ||
    die "config missing LANG=en_US.UTF-8"

layer_count="$(jq '.layers | length' "$manifest_blob")"
[ "$layer_count" = "1" ] || die "expected one squashed layer, got $layer_count"
layer_media_type="$(jq -r '.layers[0].mediaType' "$manifest_blob")"
[ "$layer_media_type" = "application/vnd.oci.image.layer.v1.tar" ] ||
    die "layer mediaType is not uncompressed OCI tar: $layer_media_type"
layer_digest="$(jq -r '.layers[0].digest' "$manifest_blob")"
layer_size="$(jq -r '.layers[0].size' "$manifest_blob")"
layer_blob="$oci/blobs/sha256/${layer_digest#sha256:}"
[ -f "$layer_blob" ] || die "missing layer blob for $layer_digest"
[ "$(stat -c %s "$layer_blob")" = "$layer_size" ] || die "layer blob size mismatch"
[ "$(sha256sum "$layer_blob" | awk '{print $1}')" = "${layer_digest#sha256:}" ] ||
    die "layer blob digest mismatch"
[ "$(jq -r '.rootfs.diff_ids[0]' "$config_blob")" = "$layer_digest" ] ||
    die "config rootfs diff_id does not match uncompressed layer digest"

# Reject gzip/zstd/xz/bzip2/zlib magic even if the mediaType were miscopied.
head_hex="$(head -c 6 "$layer_blob" | od -An -v -tx1 | tr -d ' \n')"
case "$head_hex" in
    1f8b*) die "layer blob is gzip-compressed" ;;
    28b52ffd*) die "layer blob is zstd-compressed" ;;
    fd377a585a00*) die "layer blob is xz-compressed" ;;
    425a68*) die "layer blob is bzip2-compressed" ;;
    789c*|7801*|78da*) die "layer blob is zlib-compressed" ;;
esac
# POSIX tar header magic lives at offset 257.
tar_magic="$(dd if="$layer_blob" bs=1 skip=257 count=5 2>/dev/null)"
[ "$tar_magic" = "ustar" ] || die "layer blob is not a ustar/POSIX tar"
tar_listing="$(tar -tf "$layer_blob")" || die "layer blob fails tar listing"
if LC_ALL=C grep -Eq '(^|/)home/ubuntu(/|$)' <<< "$tar_listing"; then
    die "layer blob contains stale /home/ubuntu home directory"
fi
LC_ALL=C grep -Eq '(^|/)home/?$' <<< "$tar_listing" ||
    die "layer blob missing /home directory"

# New containers explain that snapd is unsupported instead of silently
# pulling in a snap-transition stub from APT.
for path in usr/local/bin/snap usr/local/bin/apt usr/local/bin/apt-get \
    usr/local/libexec/toolbox-apt-guard \
    usr/local/libexec/toolbox-apt-preflight \
    etc/apt/apt.conf.d/00toolbox-no-snap \
    etc/apt/preferences.d/00toolbox-no-snap; do
    LC_ALL=C grep -qx "$path" <<< "$tar_listing" ||
        die "layer blob missing $path"
done
layer_mode() {
    tar -tvf "$layer_blob" "$1" | awk 'NR == 1 { print $1 }'
}
[ "$(layer_mode usr/local/bin/snap)" = "-rwxr-xr-x" ] ||
    die "snap explainer is not mode 0755"
[ "$(layer_mode usr/local/libexec/toolbox-apt-guard)" = "-rwxr-xr-x" ] ||
    die "APT snapd guard is not mode 0755"
for path in usr/local/bin/apt usr/local/bin/apt-get \
    usr/local/libexec/toolbox-apt-preflight; do
    [ "$(layer_mode "$path")" = "-rwxr-xr-x" ] ||
        die "APT preflight file $path is not mode 0755"
done
[ "$(layer_mode etc/apt/apt.conf.d/00toolbox-no-snap)" = "-rw-r--r--" ] ||
    die "APT snapd guard config is not mode 0644"
[ "$(layer_mode etc/apt/preferences.d/00toolbox-no-snap)" = "-rw-r--r--" ] ||
    die "APT snapd pin is not mode 0644"
snap_explainer="$(tar -xOf "$layer_blob" usr/local/bin/snap)" ||
    die "cannot extract snap explainer"
grep -Fq 'Snap is not available in this terminal environment.' <<< "$snap_explainer" ||
    die "snap explainer missing explanation"
grep -Fq 'open Ubuntu Core Shell (Ctrl+Alt+Shift+T)' <<< "$snap_explainer" ||
    die "snap explainer missing Ubuntu Core Shell direction"
grep -Fq 'Ubuntu Core Desktop.' <<< "$snap_explainer" ||
    die "snap explainer missing Ubuntu Core Desktop name"
grep -qx 'exit 1' <<< "$snap_explainer" ||
    die "snap explainer must fail"
apt_guard="$(tar -xOf "$layer_blob" usr/local/libexec/toolbox-apt-guard)" ||
    die "cannot extract APT snapd guard"
grep -Fq 'APT_HOOK_INFO_FD' <<< "$apt_guard" ||
    die "APT snapd guard does not read APT hook input"
grep -Fq 'Installing snapd is not supported' <<< "$apt_guard" ||
    die "APT snapd guard missing explanation"
apt_guard_conf="$(tar -xOf "$layer_blob" etc/apt/apt.conf.d/00toolbox-no-snap)" ||
    die "cannot extract APT snapd guard config"
grep -Fq '/usr/local/libexec/toolbox-apt-guard' <<< "$apt_guard_conf" ||
    die "APT snapd guard config does not reference the hook"
grep -Fq '::Version "2"' <<< "$apt_guard_conf" ||
    die "APT snapd guard config does not select protocol version 2"
apt_preflight="$(tar -xOf "$layer_blob" usr/local/libexec/toolbox-apt-preflight)" ||
    die "cannot extract APT preflight helper"
grep -Fq -- '--simulate' <<< "$apt_preflight" ||
    die "APT preflight helper does not simulate transactions"
grep -Fq 'Package lists have not been downloaded yet.' <<< "$apt_preflight" ||
    die "APT preflight helper missing empty-lists message"
grep -Fq 'The requested packages require snapd' <<< "$apt_preflight" ||
    die "APT preflight helper missing snapd message"
grep -Fq 'Applications such as Chromium, Firefox, Thunderbird, and fwupd' \
    <<< "$apt_preflight" ||
    die "APT preflight helper missing non-exhaustive app examples"
grep -Fq 'open Ubuntu Core Shell (Ctrl+Alt+Shift+T)' <<< "$apt_preflight" ||
    die "APT preflight helper missing Ubuntu Core Shell direction"
grep -Fq 'Ubuntu Core Desktop.' <<< "$apt_preflight" ||
    die "APT preflight helper missing Ubuntu Core Desktop name"
grep -Fq 'open Ubuntu Core Shell (Ctrl+Alt+Shift+T)' <<< "$apt_guard" ||
    die "APT snapd guard missing Ubuntu Core Shell direction"
grep -Fq 'Ubuntu Core Desktop.' <<< "$apt_guard" ||
    die "APT snapd guard missing Ubuntu Core Desktop name"
apt_wrapper="$(tar -xOf "$layer_blob" usr/local/bin/apt)" ||
    die "cannot extract apt wrapper"
grep -Fq '/usr/local/libexec/toolbox-apt-preflight /usr/bin/apt ' <<< "$apt_wrapper" ||
    die "apt wrapper does not dispatch to the real apt binary"
apt_get_wrapper="$(tar -xOf "$layer_blob" usr/local/bin/apt-get)" ||
    die "cannot extract apt-get wrapper"
grep -Fq '/usr/local/libexec/toolbox-apt-preflight /usr/bin/apt-get ' <<< "$apt_get_wrapper" ||
    die "apt-get wrapper does not dispatch to the real apt-get binary"
apt_pin="$(tar -xOf "$layer_blob" etc/apt/preferences.d/00toolbox-no-snap)" ||
    die "cannot extract APT snapd pin"
grep -qx 'Package: snapd' <<< "$apt_pin" ||
    die "APT snapd pin does not target snapd"
grep -qx 'Pin: version \*' <<< "$apt_pin" ||
    die "APT snapd pin does not match all versions"
grep -qx 'Pin-Priority: -1' <<< "$apt_pin" ||
    die "APT snapd pin does not block installs"
if LC_ALL=C grep -Eq '^snapd=' "$seed_dir/package-manifest.txt" 2>/dev/null; then
    die "package manifest unexpectedly includes snapd"
fi
if LC_ALL=C grep -aq 'user.containers.override_stat' "$layer_blob"; then
    die "layer blob contains user.containers.override_stat xattrs"
fi

# Verify every blob filename matches its SHA-256 content.
while IFS= read -r blob; do
    hash="$(basename "$blob")"
    [ "${#hash}" = 64 ] || die "unexpected blob filename: $blob"
    [ "$(sha256sum "$blob" | awk '{print $1}')" = "$hash" ] ||
        die "blob hash mismatch: $blob"
done < <(find "$oci/blobs/sha256" -type f | LC_ALL=C sort)

printf 'payload ok: ref=%s manifest=%s config=%s layer=%s size=%s mediaType=%s\n' \
    "$image_ref" "$manifest_digest" "$config_digest" "$layer_digest" \
    "$layer_size" "$layer_media_type"

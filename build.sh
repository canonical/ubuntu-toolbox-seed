#!/usr/bin/env bash
# Build the uncompressed OCI payload and pack the ubuntu-toolbox-seed snap.
# This is the per-component build recipe for build-snap.sh integration.
set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
cache_dir="${XDG_CACHE_HOME:-$HOME/.cache}/ubuntu-toolbox-seed"
output_dir=""
snap_only=0

die() {
    printf 'build.sh: %s\n' "$*" >&2
    exit 1
}

usage() {
    cat <<EOF
Usage: $0 [--cache-dir DIR] [--output-dir DIR] [--snap-only]

Build the uncompressed OCI seed payload into ./seed, pack
ubuntu-toolbox-seed_<version>_amd64.snap with snapcraft, and optionally
copy the payload and snap to --output-dir.

Options:
  --cache-dir DIR   OCI build cache (default: \$XDG_CACHE_HOME/ubuntu-toolbox-seed)
  --output-dir DIR  Copy seed/ payload and .snap artifact here after build
  --snap-only       Reuse existing ./seed payload and only run snapcraft pack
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
        --snap-only)
            snap_only=1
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

cd -- "$SCRIPT_DIR"
if [ "$snap_only" -eq 0 ]; then
    rm -rf -- "$SCRIPT_DIR/seed"
    "$SCRIPT_DIR/scripts/build-seed.sh" \
        --cache-dir "$cache_dir" --output-dir "$SCRIPT_DIR/seed"
fi
[ -f "$SCRIPT_DIR/seed/oci/index.json" ] ||
    die "missing ./seed payload; run without --snap-only first"

rm -f -- "$SCRIPT_DIR"/ubuntu-toolbox-seed_*.snap
env -u no_proxy -u NO_PROXY snapcraft pack

snap_file="$(find "$SCRIPT_DIR" -maxdepth 1 -name 'ubuntu-toolbox-seed_*.snap' \
    -printf '%T@ %p\n' | sort -n | tail -n 1 | cut -d' ' -f2-)"
[ -n "$snap_file" ] || die "snapcraft pack produced no ubuntu-toolbox-seed .snap"

if [ -n "$output_dir" ]; then
    mkdir -p "$output_dir"
    output_dir="$(cd -- "$output_dir" && pwd -P)"
    rm -rf -- "$output_dir/seed"
    cp -a -- "$SCRIPT_DIR/seed" "$output_dir/seed"
    cp -f -- "$snap_file" "$output_dir/"
    (
        cd -- "$output_dir"
        sha256sum "$(basename "$snap_file")" > "$(basename "$snap_file").sha256"
    )
    printf '==> copied payload and %s to %s\n' "$(basename "$snap_file")" "$output_dir"
fi
printf '==> built %s\n' "$snap_file"

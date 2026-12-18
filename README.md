# ubuntu-toolbox-seed

Read-only content snap carrying the offline `localhost/ubuntu-toolbox:26.04`
image as an **uncompressed OCI image layout**. The distrobox snap imports the
image into the user's writable native-overlay containers/storage graphroot;
there is no shared root-owned containers/storage directory,
`additionalimagestores`, `force_mask`, `override_stat` xattr or
`fuse-overlayfs` dependency.

## Repository layout

- `image/Containerfile`, `image/packages.lock` — minimal CLI-only Ubuntu 26.04
  image recipe (official base digest + pinned snapshot + 7 pinned packages).
- `image/rootfs/` — files copied into the image: the `snap` explainer, the APT
  pre-install hook that refuses `snapd`, and its APT configuration.
- `scripts/build-seed.sh` — builds the image with rootless Podman native
  overlayfs, exports the uncompressed OCI layout, writes checksums and
  metadata, and verifies the payload.
- `scripts/verify-seed.sh` — validates layout, checksums, tag mapping,
  uncompressed tar media type/magic, absence of `override_stat` xattrs, and
  that `/home` exists without the stale base-image `/home/ubuntu`.
- `build.sh` — builds `./seed`, packs the snap with `snapcraft pack`, and can
  copy the payload and `.snap` to `--output-dir`.
- `snapcraft.yaml` — `base: bare`, `build-base: core26`, zero apps, content
  slot `ubuntu-toolbox-seed` with `read: [$SNAP/seed]`.

## Build

Host requirements: rootless `podman`, `jq`, host CA bundle at
`/etc/ssl/certs/ca-certificates.crt`, network access to Docker Hub and
`snapshot.ubuntu.com`, and `snapcraft` (LXD provider) for the snap. Do not run
under fakeroot. Native rootless overlayfs is used; `fuse-overlayfs` is not
needed.

```sh
./build.sh --cache-dir ~/.cache/ubuntu-toolbox-seed \
  --output-dir /path/to/artifacts
```

`./build.sh` builds `./seed` with `scripts/build-seed.sh --output-dir seed`,
runs `snapcraft pack`, and copies `seed/` and
`ubuntu-toolbox-seed_26.04+20261106_amd64.snap` plus its `.sha256` to
`--output-dir`. `--snap-only` repacks an existing `./seed` payload.

For `build-snap.sh` integration, use a component recipe that runs `./build.sh`
(analogous to `build_kf6_core26`) rather than plain `snapcraft pack`, because
the unpacked `seed/` payload is generated and not committed. `snapcraft pack`
by itself requires `./seed` to exist and fails clearly otherwise.

Build cache: the dedicated Podman build store lives under `--cache-dir`, so
the pinned base image and build layers are reused. A clean rebuild in a fresh
cache directory produces byte-identical `seed/` contents (image ID, layer
blob, config, manifest, index and metadata all identical). The `.snap`
container itself includes a SquashFS creation timestamp, so its file checksum
varies per pack even though its payload is deterministic.

### Pinned inputs and image contents

- Base: `docker.io/library/ubuntu:26.04@sha256:065aa8626841f16057b78b027b464cd59c4fac36c204c72dcbf48d66f5fa8a96`
- Snapshot: `20261106T000000Z`; `SOURCE_DATE_EPOCH=1793923200`
- Added packages (`image/packages.lock`):
  `ca-certificates=20260816ubuntu0.26.04.2`,
  `libapparmor1=5.0.2-0ubuntu1~26.04.1`,
  `locales=2.43-2ubuntu2.4`, `openssl=3.5.5-1ubuntu3.7`,
  `sudo-common=1.2ubuntu`, `sudo=1.9.17p2-1ubuntu3.2`,
  `tzdata=2026e-0ubuntu0.26.04.1`.

94 packages total (exact installed list in `seed/package-manifest.txt`).
The image pre-generates `en_US.UTF-8`, sets `ENV LANG=en_US.UTF-8`, and bakes
`/.containersetupdone` so `distrobox-init` skips its first-create apt setup
for offline first container creation. Optional distrobox tools and docs are
omitted; users install them with `apt-get update && apt-get install`. The
stock base image's `/home/ubuntu` directory (for its default UID 1000 user)
is removed; `/home` and the `ubuntu` passwd/group entries remain.

`snapd` is not installed in the seed and cannot run in this rootless
container. Ubuntu's Chromium, Thunderbird, and Firefox packages are
snap-transition stubs that `Pre-Depends: snapd`, so two guards are baked into
the image instead:

- `/etc/apt/apt.conf.d/00toolbox-no-snap` installs an APT
  `DPkg::Pre-Install-Pkgs` hook (`/usr/local/libexec/toolbox-apt-guard`) that
  aborts any transaction installing or upgrading `snapd`, with a message
  pointing to App Center for desktop applications and Console for host snap
  commands. Direct `dpkg -i` bypasses the APT hook.
- `/usr/local/bin/snap` is a small executable explainer for direct `snap`
  invocations. It exits with an error and never runs snapd. It shadows
  `/usr/bin/snap` via the standard `PATH` and `sudo` `secure_path`.

These are user guidance, not a security boundary: the container root can
remove them. Existing containers retain their old rootfs and guards until
recreated from a refreshed seed image.

Reference image: `image_id=e1de3b0fa8d8786f6828a51dfc9d2de0dff0f63ca4af9352182081689a9719fd`,
layer blob `72fd17e6741e956af96dec7046c01f17088257b0b7633d63eaaa3146992fd07d`.

## Seed payload format

`seed/` contains:

- `oci/` — OCI image layout:
  - `oci-layout`: `{"imageLayoutVersion":"1.0.0"}`
  - `index.json`: one manifest descriptor whose
    `annotations["org.opencontainers.image.ref.name"]` is
    `localhost/ubuntu-toolbox:26.04` (the tag mapping)
  - `blobs/sha256/…`: OCI manifest JSON, OCI config JSON, and one **uncompressed
    POSIX tar** layer blob
- `manifest.json`, `manifest.txt` — image/tag/digests, layer size/media type,
  SHA-256 values, base/snapshot/epoch, package count, import command
- `package-manifest.txt` — exact 94 `package=version` entries
- `packages.lock` — input package pins
- `SHA256SUMS` — SHA-256 checksums for every file in `oci/` and the metadata
  files

Reference payload sizes: uncompressed payload tree 132,597,880 bytes
(132,592,128-byte layer tar + JSON metadata); OCI layer media type
`application/vnd.oci.image.layer.v1.tar`; layer blob magic is a POSIX tar
header (`ustar` at offset 257), not gzip/zstd/xz/bzip2; `rootfs.diff_ids[0]`
matches the layer digest. There is no `user.containers.override_stat` xattr in
the layer (`verify-seed.sh` asserts this) and no file xattrs are needed.

The layer is deterministic: sorted tar entries, fixed `SOURCE_DATE_EPOCH`
mtimes, no volatile cache files (`/var/cache/ldconfig/aux-cache` removed), and
fixed image metadata. CVEs/package updates only change affected tar members
while keeping the rest of the uncompressed layout stable.

## Snap

`snapcraft.yaml` builds `ubuntu-toolbox-seed` with `base: bare` +
`build-base: core26`, no apps/daemons, `confinement: strict`, and one slot:

```yaml
slots:
  ubuntu-toolbox-seed:
    interface: content
    content: ubuntu-toolbox-seed
    read:
      - $SNAP/seed
```

The distrobox snap's matching plug (`content: ubuntu-toolbox-seed`,
`target: $SNAP/seed`) mounts the payload read-only at its `$SNAP/seed`.

Reference snap:

- file `ubuntu-toolbox-seed_26.04+20261106_amd64.snap`, 38,924,288 bytes
- SHA-256 `a4c8cc9141390e2252456483be4af9f649f14f1d2a2fdd99484c4a13722446c4`
- SquashFS 4:0, compression **xz**, block size 131072, xattrs not stored (none
  are needed), inodes 18
- payload files are copied uncompressed under `squashfs-root/seed/`; no
  pre-compressed inner blobs

Snapcraft lint prints non-fatal metadata warnings (title/contact/license/
issues/source-code/website missing).

## Consumer import and storage

Use native rootless overlayfs storage, with no `mount_program`, `force_mask`
or `additionalimagestores`:

```ini
[storage]
driver = "overlay"
graphroot = "/home/user/.local/share/containers/storage"
runroot = "/run/user/1000/containers"

[storage.options.overlay]
skip_mount_home = "true"
```

In the snap, graphroot/runroot live under the snap user common/runtime dirs.
`containers/policy.json` must allow local transports; the default minimal
policy is sufficient:

```json
{"default":[{"type":"insecureAcceptAnything"}]}
```

Import command (the exact tag is required because Podman 5.7's local OCI
transport does not derive the tag from the index annotation for import):

```sh
podman pull oci:$SNAP/seed/oci:localhost/ubuntu-toolbox:26.04
```

Tested results with Podman 5.7.0 (rootless, native overlay, network namespace
with only loopback):

- `podman pull oci:$SNAP/seed/oci` (without `:ref`) succeeds but produces an
  untagged `<none>:<none>` image; `oci:<dir>:localhost/ubuntu-toolbox:26.04`
  succeeds and tags the image correctly. No archive/`podman load` fallback is
  needed.
- Import into an empty writable user graphroot measured ~0.47-0.49 s on the
  host and ~0.59 s in a disposable LXC as uid 1000 (timings include podman
  startup; both offline). Import is a full local copy of the ~133 MB layer,
  not a mount/reference to the seed.
- Result: `localhost/ubuntu-toolbox:26.04`, image ID
  `e1de3b…`, GraphDriver `overlay`, `rootless=true`, `Native Overlay Diff:true`,
  `Supports shifting:false`, no `fuse-overlayfs` process.
- Container checks: `/usr/bin/sudo.ws` and `/usr/bin/passwd` `4755:0:0`,
  `/etc/shadow` `640:0:42`, `/etc/sudoers` `440:0:0`, `/bin/true`,
  `LANG=en_US.UTF-8`, `locale -a` reports `en_US.utf8`, `locale charmap` is
  `UTF-8`, `apt-get install -y sudo` works offline ("already newest"),
  `/home/ubuntu` is absent while `/home` exists, non-root writes in `/tmp`
  are `664:1000:1000`, and setuid `sudo -n id` returns uid 0 after NOPASSWD
  setup.
- Offline apt `_apt` sandbox/chown check with a local `file:` repository and a
  dummy package: package installs successfully; apt creates
  `/var/cache/apt/archives/partial` and `/var/lib/apt/lists/partial` owned
  `_apt` uid 42, mode 0700, while parent dirs stay root-owned.
- Snap guards in the built image: `command -v snap` resolves to
  `/usr/local/bin/snap` both directly and through `sudo`, and
  `snap install thunderbird` exits 1 with the App Center/Console message.
  `apt-get install -y hello` succeeds; `apt-get install -y thunderbird` and
  `apt-get install -y snapd` exit 100 with the guard message before dpkg runs,
  and `snapd` is not installed.
- Seed removal/refresh safety: after import, removing the seed payload does
  not affect existing images or containers (a persistent container and new
  containers both started successfully after the seed directory was deleted);
  the image layer is fully present under the user graphroot and there are no
  symlinks back to the seed. A future seed snap refresh is therefore safe to
  mount/replace; reimport only when the wrapper wants to update the
  `localhost/ubuntu-toolbox:26.04` tag. Existing containers keep their old
  rootfs (including `/home/ubuntu` from older seeds) until recreated, and new
  containers pick up the refreshed image only after reimport; normal `podman`
  cleanup/GC applies.

## Remaining checks (R3/V3)

- Strict-snap test: content slot mounted at `$SNAP/seed` in distrobox and
  `toolboxd`, policy.json lookup via the snap wrapper, and rootless native
  overlay import/run under `rootless-container` confinement.
- arm64 payload/two-arch snap build (recipe is amd64-only today).
- Snapd-level content plug/slot connection and snap install test on a booted
  image; consistency with the gadget auto-connection for
  `ubuntu-toolbox-seed`.

# ubuntu-vfu-doorbell

`rocm-xio`'s **vfu-doorbell** servers — a ringee that waits to be rung and a
ringer that rings it, behind one binary chosen with `--role` — built into the
same libvfio-user image they run in, so a vfio-user stack pulls this instead of
building the binary on a host.

## Overview

This is not a device server like the other three in this repository.
`ubuntu-rocm-ernic` serves a NIC, `ubuntu-rocm-rocjitsu` a GPU and
`ubuntu-spdk-libvfio-user` an NVMe controller; this serves nothing. It exists
to exercise one emulated device writing the registers of another, so that a stack
can tell a broken doorbell path from a broken device.

The source is [`ROCm/rocm-xio`](https://github.com/ROCm/rocm-xio) on
`feat/vfu-doorbell`, by Brian Kocoloski.

## Why it is also on ghcr

rocm-xio publishes this container itself, from
`.github/workflows/vfu-doorbell-image.yml`, to
`ghcr.io/rocm/rocm-xio-vfu-doorbell` — tagged with the commit and with the
branch name. That image is not redundant with this one, and neither is a
mirror of the other. This one is built here whatever rocm-xio does with its
own:

| | ghcr.io/rocm/rocm-xio-vfu-doorbell | this image |
| --- | --- | --- |
| Pin | branch head, moving | a commit in [`images.yml`](../images.yml) |
| Base image | the `sbates-fork` libvfio-user image, by a literal tag inside its Dockerfile | the default `ubuntu-libvfio-user`: upstream libvfio-user |
| Ringer modes | `mmio` and `sgl` | `sgl` only |
| Tag | commit SHA, and the branch | `xio.<sha>-vfu.<sha>`, plus this repo's release and source fingerprint |
| Rebuilds when | `tools/vfu-doorbell/**` changes | its pins *or* this repo's Dockerfile change |

Treat ghcr as upstream's own build and this as the one a qemu-tool xio stack
pins, for the same reason every other pin here is a commit: a stack that pins a
branch tag cannot say what it ran.

## Ringer modes: `sgl` only

The ringer has two ways to deliver a write, and this image has one of them.

- `mmio`, vfu-ring's default, calls `vfu_mmio_write()`. That function exists
  only in the [sbates130272 fork](https://github.com/sbates130272/libvfio-user)
  of libvfio-user, which this repository stopped building on 2026-12-08.
- `sgl` uses `vfu_addr_to_sgl()` and `vfu_sgl_write()`, both upstream API. It
  reaches an address that is in the ringer's DMA table.

This image layers on the default `ubuntu-libvfio-user`, which is upstream, so
`tools/vfu-doorbell/CMakeLists.txt` runs `check_symbol_exists()`, prints

```text
libvfio-user has no vfu_mmio_write: the ringer's mmio write path is disabled, use sgl
```

and compiles `mmio` out. Two things follow for anyone using it:

- **Ask for the mode by name:** `--ringer vfu-doorbell,sgl`. The default,
  `mmio`, fails against this image.
- **Pair it with a QEMU that announces the peer's BARs.** A peer device's
  registers are only in the ringer's DMA table if QEMU put them there, which is
  what `x-peer-mmio=on` does on `ubuntu-qemu-libvfio-user@peer-mmio`. Against
  stock QEMU the write has nowhere to land.

The Dockerfile greps for that CMake message and fails the build if it is
*absent*: a base that does have `vfu_mmio_write()` would produce a different
image from the one described here. Asserting on the message and not on the base
image's name is deliberate, since a name says nothing about what is inside it.
`vfu-doorbell-build.json` records `"ringer_modes": ["sgl"]`.

Until 2026-12-08 this image was built on the fork and had both modes. Tags from
then, `xio.<sha>-vfu.d22632a` and earlier, remain on Docker Hub.

## What is installed

- `/opt/vfu/vfu-doorbell` — the path rocm-xio's own image uses and its
  documentation names, symlinked to `/usr/local/bin/vfu-doorbell`.
- Provenance at `/usr/local/share/rocm-xio-commit.txt` and
  `/usr/local/share/vfu-doorbell-build.json`.

`vfu-ring`, the guest-side tool, is deliberately **not** here: it is built in
the guest against the guest's kernel headers.

The build is two-stage, both stages on the same base, so the published image
carries the binary and the library it was linked against but not the rocm-xio
checkout or the CMake build tree.

## Usage

```bash
# the ringee, waiting on a socket a client will connect to
docker run --rm -v /run/vfu:/run/vfu \
  docker.io/sbates130272/batesste-ci-images-ubuntu-vfu-doorbell:latest \
  vfu-doorbell --role ringee --socket /run/vfu/ringee.sock
```

```bash
# what the image was built from
docker run --rm \
  docker.io/sbates130272/batesste-ci-images-ubuntu-vfu-doorbell:latest
```

There is no `ENTRYPOINT`: the image holds two servers behind one binary and a
stack decides the role and the socket path, so naming one of them here would
only hide that.

## Build-time checks

Three, all of which fail the image build rather than a deployment:

1. CMake reported no `vfu_mmio_write()`, so this is the `sgl`-only build — see
   above.
2. `vfu-doorbell --help` prints `--role`, so the binary starts in the image it
   ships in, which a successful link does not prove.
3. `ldd` reports no missing shared library.

Checks 2 and 3 are the ones rocm-xio's own workflow runs, kept deliberately
identical so the two images fail the same way.

## Pins

`rocm_xio_repo`, `rocm_xio_branch` and `rocm_xio_commit` in
[`images.yml`](../images.yml). libvfio-user is whatever the default
`ubuntu-libvfio-user` base carries, the shared `libvfio_user_commit`.

`version-scrub.sh` does not move `rocm_xio_commit`. The branch is a feature
branch under active development, and which doorbell work the xio stack is
pinned to is a decision rather than a routine bump.

## Tags

`xio.<rocm-xio sha>-vfu.<libvfio-user sha>`, both abbreviated — for the reason
`ubuntu-rocm-ernic` carries both: this links against libvfio-user, so two
builds differing only in that would otherwise collide on one tag. The published
tag is prefixed with the release and a fingerprint of this repo's source.

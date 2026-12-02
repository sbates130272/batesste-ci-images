# ubuntu-vfu-doorbell

`rocm-xio`'s **vfu-doorbell** servers — a ringee that waits to be rung and a
ringer that rings it, behind one binary chosen with `--role` — built into the
same libvfio-user image they run in, so a vfio-user stack pulls this instead of
building the binary on a host.

## Overview

This is not a device server like the other three in this repository.
`ubuntu-rocm-ernic` serves a NIC, `ubuntu-rocm-rocjitsu` a GPU and
`ubuntu-spdk-libvfio-user` an NVMe controller; this serves nothing. It exists
to exercise the host-doorbell paths themselves, so that a stack can tell a
broken doorbell from a broken device.

The source is [`ROCm/rocm-xio`](https://github.com/ROCm/rocm-xio) on
`feat/vfu-doorbell`, by Brian Kocoloski.

## Why it is also on ghcr

rocm-xio publishes this container itself, from
`.github/workflows/vfu-doorbell-image.yml`, to
`ghcr.io/rocm/rocm-xio-vfu-doorbell` — tagged with the commit and with the
branch name. That image is not redundant with this one, and neither is a
mirror of the other:

| | ghcr.io/rocm/rocm-xio-vfu-doorbell | this image |
| --- | --- | --- |
| Pin | branch head, moving | a commit in [`images.yml`](../images.yml) |
| Base image | a literal tag inside its Dockerfile | `ubuntu-libvfio-user@sbates-fork`, resolved by this repo |
| Tag | commit SHA, and the branch | `xio.<sha>-vfu.<sha>`, plus this repo's release and source fingerprint |
| Rebuilds when | `tools/vfu-doorbell/**` changes | its pins *or* this repo's Dockerfile change |

Treat ghcr as upstream's own build and this as the one a qemu-tool xio stack
pins, for the same reason every other pin here is a commit: a stack that pins a
branch tag cannot say what it ran.

## Why the libvfio-user fork

It layers on `ubuntu-libvfio-user@sbates-fork`, and that is load-bearing. The
ringer's default write path calls `vfu_mmio_write()`, which exists only in the
[sbates130272 fork](https://github.com/sbates130272/libvfio-user). Against
upstream libvfio-user, `tools/vfu-doorbell/CMakeLists.txt` does not fail — it
runs `check_symbol_exists()`, prints

```
libvfio-user has no vfu_mmio_write: the ringer's mmio write path is disabled, use sgl
```

and compiles the path out, leaving only `--ringer vfu-doorbell,sgl` working.
A quietly worse binary is harder to notice than a missing one, so the Dockerfile
greps for that message and fails the build on it. Asserting on the message and
not on the base image's name is deliberate: a name says nothing about what is
inside it.

That makes this image the **second consumer of `vfu_mmio_write()`**, after
rocjitsu's `device_write()` Path 4 — worth knowing before anyone retires that
commit from the fork.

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

1. CMake found `vfu_mmio_write()` — see above.
2. `vfu-doorbell --help` prints `--role`, so the binary starts in the image it
   ships in, which a successful link does not prove.
3. `ldd` reports no missing shared library.

Checks 2 and 3 are the ones rocm-xio's own workflow runs, kept deliberately
identical so the two images fail the same way.

## Pins

`rocm_xio_repo`, `rocm_xio_branch` and `rocm_xio_commit` in
[`images.yml`](../images.yml), plus `libvfio_user_repo`/`libvfio_user_commit`,
which **must equal** `ubuntu-libvfio-user@sbates-fork`. All six images carrying
that fork pin have to agree — they exist to be built against the same
libvfio-user as the QEMU that talks to them — and `scripts/version-scrub.sh`
warns when one drifts.

`version-scrub.sh` does not move `rocm_xio_commit`. The branch is a feature
branch under active development, and which doorbell work the xio stack is
pinned to is a decision rather than a routine bump.

## Tags

`xio.<rocm-xio sha>-vfu.<libvfio-user sha>`, both abbreviated — for the reason
`ubuntu-rocm-ernic` carries both: this links against libvfio-user, so two
builds differing only in that would otherwise collide on one tag. The published
tag is prefixed with the release and a fingerprint of this repo's source.

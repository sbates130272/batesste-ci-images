# ubuntu-libvfio-user

Ubuntu with [libvfio-user](https://gitlab.com/qemu-project/libvfio-user) built
and installed from source.

## Overview

`libvfio-user` implements the vfio-user protocol, which lets a device be
emulated by a process outside the VMM and attached to a guest over a Unix
socket. More than one image in this collection links against it, so it is built
once here and shared rather than rebuilt per image.

Two images layer on this one:

- [`ubuntu-qemu-libvfio-user`](../ubuntu-qemu-libvfio-user/) — QEMU built with
  vfio-user client support, the side that *consumes* a device
- [`ubuntu-rocm-ernic`](../ubuntu-rocm-ernic/) — an RDMA NIC device server, the
  side that *provides* one

Sharing the layer also means both see the same pin. The commit is part of both
images' tags, so two builds that differ only in the libvfio-user pin cannot
collide.

## Base image

- [`ubuntu-base`](../ubuntu-base/)

## What is installed

- `libvfio-user` built with meson/ninja `--buildtype=release` and installed
  under `/usr/local`, so downstream images find it at the prefix they build
  against
- its build dependencies: `meson`, `libglib2.0-dev`, `libjson-c-dev`,
  `libcmocka-dev`

`--buildtype=release` is passed explicitly because upstream's `meson.build`
defaults to `buildtype=debug`. Without it this image shipped an `-O0` build of
the library that QEMU, `rocm-ernic` and every vfio-user stack downstream link
against. Note that assertions are **not** compiled out: meson's `b_ndebug`
defaults to false, so this is `-O3` with the checks still live.

The resolved commit is recorded in the image at
`/usr/local/share/libvfio-user-commit.txt`, which is also the container's
default command:

```bash
docker run --rm \
  docker.io/sbates130272/batesste-ci-images-ubuntu-libvfio-user:latest
```

## Usage

To build against it:

```dockerfile
ARG BASE_IMAGE=docker.io/sbates130272/batesste-ci-images-ubuntu-libvfio-user:latest
FROM ${BASE_IMAGE}
```

## Pin

The commit is pinned in [`images.yml`](../images.yml) as
`libvfio_user_commit`, under `defaults.vars` because more than one image needs
it. `scripts/version-scrub.sh` advances it, and the README badge that
advertises it is generated from the same value.

`libvfio_user_repo` sits beside it, so a variant can point the build at a
different tree without touching the Dockerfile.

## Variants

None. This image is upstream libvfio-user from `qemu-project`, at the pinned
commit.

There was an `sbates-fork` variant, built from the `sbates130272` fork's
`host-doorbell-fd-rebase` branch, which added `VFIO_USER_HOST_DOORBELL_FD`
(opcode 19), `vfu_setup_host_doorbell_cb()` and `vfu_mmio_write()`. It was
removed on 2026-12-08, along with the server and QEMU variants built against
it: a server now reaches a peer device's registers with upstream's own
`vfu_addr_to_sgl()` and `vfu_sgl_write()`, against a QEMU that announces the
peer's BARs (`ubuntu-qemu-libvfio-user@peer-mmio`). Its published tags remain on
Docker Hub; nothing builds new ones.

## Tags

The tag variant is the abbreviated commit, for example `vfu.8039244`. See the
repository [README](../README.md) for the full tag scheme.

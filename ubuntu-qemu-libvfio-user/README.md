# ubuntu-qemu-libvfio-user

The QEMU builder/runner toolchain: QEMU built with vfio-user and slirp, the
`qemu-tool` CLI, `ansible-core`, `uv`, the Docker CLI, `oras` and `zstd`.

## Overview

This is the image CI jobs run *in* when they need to boot a VM. It carries
everything required to build, provision and run a guest, but no guest of its
own -- `/output` ships empty. The one guest, `rocm-golden`, is baked and
published by [qemu-minimal](https://github.com/sbates130272/qemu-minimal),
whose lanes run in this image, and is supplied at run time.

Keeping the toolchain and the guest apart means a guest change does not
rebuild the multi-GB QEMU layer, and a QEMU bump does not invalidate the
guest.

## Base image

- [`ubuntu-libvfio-user`](../ubuntu-libvfio-user/)

## What is installed

- **QEMU** under `/opt/qemu`, built `--target-list=x86_64-softmmu
  --enable-slirp`, and on `PATH`
- **`qemu-tool`** in its own venv at `/opt/qemu-tool`, symlinked into
  `/usr/local/bin`. Guest builds and boots go through its `gen-vm` and `run-vm`
  subcommands; the standalone bash scripts of those names are obsolete and
  nothing may call them.
- **`ansible-core`**, installed with pipx into `/usr/local/bin` so both
  `ansible-playbook` and `ansible-galaxy` are on `PATH` for
  `qemu-tool --ansible-playbook`
- **The Docker CLI** -- `docker-ce-cli`, `docker-buildx-plugin` and
  `docker-compose-plugin`, 149 MB -- so a job running *inside* this image can
  drive the host's daemon over a bind-mounted `/var/run/docker.sock`: `docker
  pull` for the images it needs, and `docker compose up` via `qemu-tool
  compose`. Taken from Docker's own repository rather than Ubuntu's
  `docker.io`, which would pull the engine in too.

  It was removed on 2026-10-29 and restored the next day. The removal checked
  that nothing *in this repository* used it, which was correct and beside the
  point: the consumers are other repositories that run this image as a GitHub
  Actions container, and they broke on `docker: not found` as soon as
  `qemu11.1.3-vfu.5b9c722` shipped. Treat the CLI as part of this image's
  published contract.
- **`oras` and `zstd`**, pinned by version and SHA256, for pulling published
  guest artifacts without installing them on the critical path of every job
- **`uv` and `uvx`** in `/usr/local/bin`, pinned by version and SHA256
  (`uv_version` in [images.yml](../images.yml), also the `…uv.version` label),
  so a consumer job does not download an unpinned one at run time. The image
  sets `UV_PYTHON_DOWNLOADS=never` and `UV_PYTHON_PREFERENCE=only-system`, so
  it uses the image's own Python and fetches none, and `UV_TOOL_DIR=/opt/uv-tools`
  with `UV_TOOL_BIN_DIR=/usr/local/bin`, so `uv tool install` lands on `PATH`.
  It runs as an unprivileged user with no home directory; the build asserts
  that. qemu-minimal's workflows, from 4.0.0, install qemu-tool in this image
  with `uv tool install` and count on both variables, so like the Docker CLI
  they are part of this image's published contract. `pipx` is still installed
  alongside it.
- **`pip3`** (`python3-pip`), so a consumer job does not have to `apt-get
  install` it itself. Installed `--no-install-recommends`, which is
  load-bearing: pip recommends `python3-dev`, which drags in `libexpat1-dev`
  and forces a system expat upgrade -- a fetch that has been 404ing against one
  of the `security.ubuntu.com` mirrors. Nothing in this image compiles a wheel.
- `cloud-image-utils`, `qemu-utils`, `openssh-client`, `jq`

The `qemu-minimal` checkout `qemu-tool` was installed from is deleted after
install. A consumer that wants its `ansible/` tree clones its own, `git clone`
refuses a non-empty target, and `entrypoint.sh` accepts a guest mounted at
`/build/qemu-minimal/images`.

## Usage

Fetch a guest and boot it. The disk is a bare OCI artifact, so no container
runtime is needed to pull one:

```bash
REPO=ghcr.io/sbates130272/qemu-tool-qcow-images
mkdir vm && cd vm
oras pull "$REPO:rocm-golden-latest" && zstd -d --long=27 --rm ./*.qcow2.zst
# vm-info.json and the SSH keypair ride in a referrer, not in the artifact:
oras pull "$REPO@$(oras discover --format json "$REPO:rocm-golden-latest" \
    | jq -r '.referrers[0].digest')" && chmod 600 id_rsa
docker run -v "$PWD:/output" ...   # rw: QEMU opens the disk rw
```

The mount must be read-write. `entrypoint.sh` also accepts a guest under
`/build/qemu-minimal/images`.

### Defaults

`USERNAME=batesste`, `QEMU_PATH=/opt/qemu/bin/`, `SSH_PORT=2222`, `VCPUS=2`,
`VMEM=4096`. Override them in the environment.

## Variants

| Variant | Repository suffix | What differs |
| --- | --- | --- |
| *(default)* | *(none)* | Upstream QEMU at the pinned tag |
| `peer-mmio` | `-peer-mmio` | Built from a pinned commit of the `sbates130272` fork: the release tag plus the `x-peer-mmio` series |

`x-peer-mmio=on` on a `vfio-user-pci` device makes QEMU announce the memory
BARs of the *other* PCI devices in the guest to that device's server, so one
emulated device can write the registers of another, a doorbell for instance. The
BARs are announced without a file descriptor: the server reaches them with
`DMA_READ` and `DMA_WRITE` messages, which QEMU performs as MMIO on the target.
It is off by default and applies to the one device it is set on.

Two limits, both found by qemu-minimal's xio lane on the `20261209.gf1eefd7`
images:

- A device's *own* BARs are never announced to it, so a server cannot store
  to its own registers this way. rocjitsu ringing its own SDMA doorbell is the
  case that hangs; see
  [qemu-minimal#278](https://github.com/sbates130272/qemu-minimal/issues/278).
- QEMU's NVMe device has shadow doorbells on by default and then ignores a
  store to BAR0, so a doorbell rung by a peer does nothing. The fleet that
  passes sets `-global nvme.dbcs=off`, `-global nvme.ioeventfd=off` and
  `-global vfio-user-pci.x-no-posted-writes=on`.

The fork branch is rebased as the series is reworked, so the variant pins a
SHA rather than the branch. Bumping it means editing `qemu_commit` in
[images.yml](../images.yml); the branch it came from is recorded in
`qemu_branch` and in the `…qemu.branch` label.

There was an `sbates-fork` variant as well, carrying the host-doorbell fd
client, the `pci-mmio-bridge` device and the NVMe `vram-dev` options. It was
removed on 2026-12-08. Its published tags remain on Docker Hub; nothing builds
new ones.

## Tags

The tag variant combines the QEMU version and the libvfio-user commit, for
example `qemu11.1.1-vfu.8039244`. A fork build names the commit instead of a
version, for example `qemu.7794baa-vfu.8039244` -- note that this names the
pinned QEMU commit, so pinning the fork to a new SHA changes the tag.

The fully specified tag prefixes the date and this repo's commit,
`20260916.g0d300a2-qemu11.1.1-vfu.8039244`, and is the one to pin. See the
repository [README](../README.md) for the full tag scheme.

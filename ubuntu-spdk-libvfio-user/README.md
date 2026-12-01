# ubuntu-spdk-libvfio-user

[SPDK](https://spdk.io) built from source and configured to serve a **PCIe
NVMe controller** over vfio-user, with both LBA and Key Value namespaces.

## Overview

SPDK emulates an NVMe controller in a process outside the VMM and offers it to
a guest over a vfio-user socket. It is the device *provider*;
[`ubuntu-qemu-libvfio-user`](../ubuntu-qemu-libvfio-user/) is the consumer.

### It is PCIe NVMe, not NVMe-oF

Worth stating plainly, because the machinery says otherwise. The binary is
`nvmf_tgt`, the RPCs are `nvmf_create_subsystem` and `nvmf_subsystem_add_ns`,
and everything is addressed by NQN -- all of which belong to SPDK's NVMe-oF
*target framework*. SPDK implemented vfio-user as one more transport under
that framework so it could reuse subsystems, namespaces and controllers.

None of it reaches the guest. `lib/nvmf/vfio_user.c` calls
`vfu_pci_init(..., VFU_PCI_TYPE_EXPRESS, ...)`, sets class `01:08:02` (mass
storage / NVM / NVMe programming interface) and maps the NVMe doorbells into
BAR0 at offset `0x1000`. The guest enumerates an ordinary PCIe endpoint and
binds its ordinary `nvme` PCI driver. There is no discovery controller, no
transport address, and nothing to `nvme connect` to.

Those are the same three lines [`pci-vendor-amd.patch`](pci-vendor-amd.patch)
edits, which is the clearest proof of what this is: a vendor ID, a device ID
and a PCI class code are properties of a PCI function, not of a fabric.

The distinction matters in a mixed stack. qemu-minimal's `xio` flavour runs
[`ubuntu-rocm-ernic`](../ubuntu-rocm-ernic/) serving **real NVMe-oF** over its
RDMA NIC *and* this image serving a **PCIe NVMe** function, behind one guest.
Calling both "NVMe-oF" makes that stack impossible to reason about.

It completes the set of device servers in this repo:
[`ubuntu-rocm-ernic`](../ubuntu-rocm-ernic/) serves an RDMA NIC,
[`ubuntu-rocm-rocjitsu`](../ubuntu-rocm-rocjitsu/) serves a GPU, and this serves
storage.

## Base image

- [`ubuntu-base`](../ubuntu-base/) — **not** `ubuntu-libvfio-user`.

SPDK's vfio-user target only builds against libvfio-user's own `spdk` branch,
which SPDK carries as a submodule. This repo's shared `libvfio_user_commit`
tracks the qemu-project tree that QEMU and `rocm-ernic` link against, so
pinning both from `images.yml` would mean a bump to one breaking the other.
SPDK therefore uses its submodule. That SHA is only known once the clone
happens, so it cannot be an `images.yml` pin or a label; it is recorded inside
the image at `/usr/local/share/libvfio-user-commit.txt` and in
`/usr/local/share/spdk-build.json` instead. For the same reason the tag is
`spdk.<sha>` alone rather than the two-pin form `rocm-ernic` uses.

## Upstream, and what the fork left behind

The default build is [`spdk/spdk`](https://github.com/spdk/spdk) on `master`.
It was [`mmgaggle/spdk`](https://github.com/mmgaggle/spdk) on `rados-nkv` for
as long as upstream had the NVMe Key Value command set on the *initiator* only
(`include/spdk/nvme_kv.h`) and nothing that could serve a KV namespace to a
guest. The NVIDIA target-side series changed that:

| Upstream | What it gives |
| --- | --- |
| `module/bdev/kvmalloc` | the KV bdev, memory backed, serving Store/Retrieve/Delete/Exist/List from an RB tree |
| `lib/nvmf/subsystem.c` | takes `CSI_KV` off the bdev, so a plain `nvmf_subsystem_add_ns` makes a KV namespace |
| `lib/nvmf/ctrlr.c` | KV IOCS identify, and every KV opcode routed through passthru |

Three things did not come with it, and this image carries the consequences:

- **The RPC names moved.** `kvdev_mem_create` is `bdev_kvmalloc_create` and
  `nvmf_subsystem_add_kv_ns` is plain `nvmf_subsystem_add_ns`. `entrypoint.sh`
  speaks the upstream spelling.
- **There is no KV host.** Upstream's only KV test,
  `test/nvmf/target/kv.sh`, connects the *kernel* nvme driver over TCP and
  reads identify pages — it issues no KV Store and cannot run over vfio-user.
  So `kv-host.c` is vendored here: the fork's initiator, trimmed to the
  upstream command set.
- **KV Exec and the rados KV backend are gone.** Both were vendor extensions of
  the fork's `kvdev` layer. `kv:mem` is the only KV namespace this image serves.

One caveat worth stating plainly: **nothing upstream tests KV over
vfio-user.** `lib/nvmf/vfio_user.c` contains no KV code and carries the command
set only through the generic passthru path, gated on
`transport->opts.disable_command_passthru`. The build-time `--kv-check` below is
the only standing proof of this combination anywhere;
[ROCm/rocm-xio PR #183](https://github.com/ROCm/rocm-xio/pull/183) proved the
path on the fork.

It is also not merely untested: it was broken, and
[`vfio-user-kv-length.patch`](vfio-user-kv-length.patch) is what this image
carries to fix it. TCP and RDMA take a command's transfer length from the SGL
in the capsule; vfio-user has no capsule and derives it in
`get_nvmf_io_req_length()`, which knows only Dataset Management, Copy and block
I/O. A KV command fell through to `nlb * block_size`, and since CDW12 is not an
NLB field in a KV command and `kvmalloc` reports a block size of 1, every KV
command mapped exactly one byte — a KV Store that returned SUCCESS having
stored one byte of the value. The patch reads the length from CDW10, where the
Key Value command set puts it, bounded by the transport's `max_io_size`. **It
belongs upstream**; send it to SPDK and retire it when it lands.

## What is installed

- SPDK at `/opt/spdk`, built
  `--with-vfio-user --with-rdma --without-nvme-cuse --max-lcores=512
  --target-arch=corei7`. The target binary is symlinked to
  `/usr/local/bin/nvmf_tgt` and the RPC client to `/usr/local/bin/rpc.py`.
- Provenance at `/usr/local/share/spdk-commit.txt`,
  `/usr/local/share/libvfio-user-commit.txt` and
  `/usr/local/share/spdk-build.json`.

`--without-nvme-cuse`: the CUSE character devices need `/dev/fuse` and a
privileged container, and nothing here drives an NVMe controller from the host
side.

`--with-rdma`: builds the RDMA transport in, so `nvmf_tgt` can serve an RDMA
initiator rather than TCP and vfio-user only. Enabled, not exercised — the
entrypoint creates a `VFIOUSER` transport and nothing in this repo's CI stands
up a verbs device, so an RDMA caller brings their own `SPDK_JSON_CONFIG`.

`--target-arch=corei7`: SPDK's `configure` defaults to `native`, which compiles
both SPDK and its bundled DPDK for whatever CPU did the build. The resulting
image runs only on a host at least as capable as the builder, and fails with
`Illegal instruction` rather than a legible error when it is not — including
across a shared layer cache, where the machine that compiled SPDK and the
machine that runs it need not be the same. `corei7` is what DPDK's own
`generic` resolves to on x86, so the floor is the vendor's baseline rather than
a number chosen here.

**No Ceph, deliberately.** The image builds without `--with-rbd`, so
`CONFIG_RBD` is off and ~1 GB of Ceph daemons stays out of the image. Under the
fork that cost a KV backend; upstream it costs nothing, because `kvmalloc` is
memory backed, built unconditionally and has no Ceph path at all. The
Ceph-backed KV reproduction case lives in rocm-xio PR #183.

A build-time probe starts the target, creates one memory-backed LBA namespace,
one file-backed LBA namespace and one KV namespace, asserts the vfio-user socket
appears and asserts the target reports those namespaces at the NSIDs it was
asked for — so an upstream whose RPC names have moved, or whose namespace add
silently no-ops, fails the image build rather than a deployment. That is not
hypothetical: leaving the fork moved both RPC names this image calls.

## Usage

The default command serves a controller and blocks:

```bash
docker run --rm \
  -v /tmp/vfio-sockets:/tmp/vfio-sockets \
  docker.io/sbates130272/batesste-ci-images-ubuntu-spdk-libvfio-user:latest
```

That yields one 512 MiB memory-backed LBA namespace and one memory-backed KV
namespace on `/tmp/vfio-sockets/nvme/cntrl`. Anything else is
`NVME_NAMESPACES`:

```bash
docker run --rm \
  -v /tmp/vfio-sockets:/tmp/vfio-sockets \
  -v /srv/nvme:/data \
  -e NVME_NAMESPACES='lba:malloc:256M,lba:aio:/data/ns2.img,kv:mem' \
  docker.io/sbates130272/batesste-ci-images-ubuntu-spdk-libvfio-user:latest
```

A KV namespace alone, for a consumer that wants no block device in the way:

```bash
docker run --rm \
  -v /tmp/vfio-sockets:/tmp/vfio-sockets \
  -e NVME_NAMESPACES='kv:mem' \
  docker.io/sbates130272/batesste-ci-images-ubuntu-spdk-libvfio-user:latest
```

Any argument other than `--probe` or `--kv-check` is run instead of the target,
so the image doubles as its own client:

```bash
docker exec <container> rpc.py nvmf_get_subsystems
docker exec <container> rpc.py bdev_get_iostat --names KvMem0
```

`nvmf_get_subsystems` does not say which command set a namespace carries: it
reports `nsid`, `bdev_name`, `name` and `uuid` and nothing else. (The fork
emitted a `kvdev_name` key; upstream has no equivalent.) Join `bdev_name`
against `bdev_get_bdevs` instead — a KV namespace is one whose bdev has
`"product_name": "KVMalloc disk"`, which is the discriminator the probe uses.

### Checking a configuration without serving it

`--probe` configures the target, asserts the socket appeared and asserts the
target reports the namespaces at the NSIDs asked for, then tears down. It is
what the image build runs, and it works just as well as a check for a
namespace list you are about to deploy:

```bash
docker run --rm \
  -e NVME_NAMESPACES='kv:mem,lba:malloc:1G' \
  docker.io/sbates130272/batesste-ci-images-ubuntu-spdk-libvfio-user:latest \
  --probe
```

Exit 0 means the target really built what was requested, rather than that the
RPC calls returned success.

### Checking the KV data path

Every check above is target-side: they say what the target was configured with,
not whether a host can drive it. `kv-smoke` closes that gap. It attaches over
the same vfio-user socket a guest would use, finds the first namespace whose
command set identifier is KV, and round-trips a key through Store, Retrieve,
Exist, Delete and List, then asserts KV Exec is refused for an op-ID no
allowlist names:

```bash
docker exec <container> kv-smoke
```

The work is done by `kv-host`, built from `kv-host.c` in this directory and
installed on `PATH`. It is the fork's `test/nvmf/kv/kv_host.c` trimmed to the
command set upstream serves, carrying the `--no-huge` and core-mask handling a
container needs (upstream test apps take no EAL arguments, so it reads
`KV_HOST_NO_HUGE`, `KV_HOST_MEM_SIZE` and `KV_HOST_CPUMASK` instead). It is
vendored because upstream SPDK ships no KV host at all — see
[Upstream, and what the fork left behind](#upstream-and-what-the-fork-left-behind).

Two things to know before running it. **libvfio-user serves one client at a
time**, so it cannot attach to a socket a guest already holds — stop the guest
first. And it **writes its own keys into the KV namespace it finds**
(`kvkey01`, `alpha`, `bravo`, `charlie`, `delta`), so it is a smoke test, not a
read-only inspection.

`--kv-check` is `--probe` plus this round trip in one run, for a configuration
you are about to deploy rather than one already serving. It is what the image
build runs, and it fails rather than passes if `NVME_NAMESPACES` names no KV
namespace:

```bash
docker run --rm \
  -e NVME_NAMESPACES='kv:mem' \
  docker.io/sbates130272/batesste-ci-images-ubuntu-spdk-libvfio-user:latest \
  --kv-check
```

This is the first thing to run when a guest reports that KV I/O fails, because
it splits the question in two. If `kv-smoke` passes, the target, the KV bdev and
the KV command set are all working and the fault is above the socket — most
often the wrong NSID (see below), the wrong controller, or a guest that never
enumerated the namespace. If it fails, the fault is at or below the socket and
the output names the phase that broke.

### Namespace grammar

`NVME_NAMESPACES` is a comma-separated list of `kind:backing[:args]`. All of
them land in one subsystem, so a single controller can present both command
sets — `lib/nvmf/subsystem.c` takes the command set of each namespace from its bdev,
and `lib/nvmf/ctrlr.c` routes the KV ones through passthru.

| Spec | Backing | Notes |
| --- | --- | --- |
| `lba:malloc:<size>[:<blocklen>]` | memory | size as `512M` / `2G`; block size defaults to 4096 |
| `lba:aio:<path>[:<blocklen>]` | file | created sparsely at `SPDK_AIO_DEFAULT_SIZE` (1G) if absent |
| `kv:mem[:<max_value_size>[:<max_key_size>]]` | memory | both in bytes; `max_key_size` may not exceed 16 |

**The second `kv:mem` field changed meaning with the move upstream.** It used
to be `max_num_keys`, which the fork's `kvdev` took. `kvmalloc` has no key count
limit — its KV Identify page reports `mnks=0`, "no maximum indicated" — and the
limit it does enforce is the key *size*, so that is what the field sets now
(`bdev_kvmalloc_create --max-key-size`). A config passing the old meaning will
either be rejected (anything above 16) or quietly set a key length limit.

**There is no file-backed KV namespace.** `kvmalloc` is upstream's only KV bdev
and it is memory backed; the fork's Ceph-backed `kvdev_rados` went with the
fork. So "memory and files" is available on the LBA side and memory-only on the
KV side; `kv:` with any other backing fails with a message saying so.

### Namespace IDs

Namespaces get NSID 1, 2, 3… in `NVME_NAMESPACES` order, assigned explicitly
rather than left to the target's first-free search. The mapping is logged at
startup (`nsid map: 1=lba,2=lba,3=kv`) and the build-time probe asserts the
target built the one it was asked for.

Addressing the right NSID is the host's problem and it is not a safe one to get
wrong: KV Store and Retrieve are opcodes 0x01 and 0x02, the same numbers as
block Write and Read. A KV command sent to an LBA namespace is not rejected —
it executes as a block write, with the key dwords interpreted as LBA fields.
With the default `NVME_NAMESPACES` the KV namespace is NSID **2**, not 1.

A Linux guest will not hand you the answer either: it enumerates no block
device for a KV namespace, so `/dev/nvmeXnY` exists only for the LBA ones and
KV traffic has to go through a passthrough ioctl naming the NSID itself. A
completion carrying status `0x0b` (Invalid Namespace or Format) means that NSID
is not present on the controller the command reached — the KV command set's own
failures are `0x85`–`0x89` (invalid value size, invalid key size, key does not
exist, …). So `0x0b` is a question about which namespace and which controller,
not about KV; `kv-smoke` above settles whether the target side works at all.

### Value size

**A KV value must be 131072 bytes (128 KiB) or smaller.** `lib/nvmf/vfio_user.c`
rejects any Store, Retrieve or List whose length exceeds the transport's
`max_io_size`, and the vfio-user default is
`NVMF_VFIO_USER_DEFAULT_MAX_IO_SIZE` = `(NVMF_REQ_MAX_BUFFERS - 1) << 12` =
32 × 4096. A larger value fails with SC 0x06, Internal Device Error.

Raising it is not available: `nvmf_create_transport -i` would lift the length
check, but `nvme_cmd_map_prps` refuses more than `NVMF_REQ_MAX_BUFFERS` (33)
iovecs, so a PRP command cannot describe more than ~32 pages of payload however
the transport is configured. The `max_value_len` argument to `kv:mem` therefore
only lowers the ceiling — raising it above 128 KiB advertises a capacity the
transport will not carry. Clients that default to a larger value size (rocm-xio's
`--value-size` follows `--data-buffer-size`, 1 MiB) must be told a smaller one.

### Environment

| Var | Default | Meaning |
| --- | --- | --- |
| `NVME_NAMESPACES` | `lba:malloc:512M,kv:mem` | see above |
| `NQN` | `nqn.2019-07.io.spdk:cnode1` | subsystem NQN |
| `VFIO_USER_SOCKET_DIR` | `/tmp/vfio-sockets/nvme` | socket is `<dir>/cntrl` |
| `SPDK_SERIAL` | `SPDKVFU01` | controller serial |
| `SPDK_CPUMASK` | `0x1` | `nvmf_tgt -m` |
| `SPDK_HUGE` | `auto` | `auto`, `on` or `off`; anything else is a startup error |
| `SPDK_MEM_SIZE` | `1024` | `-s`, in MiB, when hugepages are off |
| `SPDK_AIO_DEFAULT_SIZE` | `1G` | size of an `lba:aio` file created on demand |
| `SPDK_QUEUE_DEPTH` | `1024` | `nvmf_create_transport -q` |
| `SPDK_MAX_QPAIRS` | `16` | `nvmf_create_transport -m` |
| `SPDK_JSON_CONFIG` | unset | an SPDK JSON config naming the transports, bdevs, subsystems and listeners itself |

`SPDK_JSON_CONFIG` skips the RPC generation above and execs
`nvmf_tgt --json <file>`, for a caller who wants full SPDK expressiveness.
`SPDK_HUGE`, `SPDK_MEM_SIZE` and `SPDK_CPUMASK` still apply: those become DPDK
EAL arguments, which an SPDK JSON config has no way to express, so a JSON run on
a host without hugepages would otherwise fail at EAL init.

One gotcha if the config came from `rpc.py save_config`: SPDK writes
`"adrfam": "unknown"` into a `VFIOUSER` listener and then rejects its own output
on load with `Invalid adrfam: unknown`. Delete that key from the
`nvmf_subsystem_add_listener` entry and the config loads.

### Hugepages

SPDK normally allocates from hugepages, which a container does not get unless
it is privileged or `/dev/hugepages` is mounted with pages already reserved.
`SPDK_HUGE=auto` detects this and falls back to `--no-huge -s $SPDK_MEM_SIZE`,
which is what makes a plain `docker run` work. The device still reaches guest
RAM either way: that memory arrives as an mmap-able descriptor over the
vfio-user socket, not from SPDK's own pool.

To use real hugepages instead:

```bash
docker run --rm --privileged \
  -v /dev/hugepages:/dev/hugepages \
  -v /tmp/vfio-sockets:/tmp/vfio-sockets \
  -e SPDK_HUGE=on \
  docker.io/sbates130272/batesste-ci-images-ubuntu-spdk-libvfio-user:latest
```

## Lifetime and cleanup

**The container's lifetime is the controller's lifetime.** A guest attached to
a server that exits sees a surprise device removal, so stop the guest first.

**Prefer `docker stop` to `docker kill`.** The entrypoint traps TERM and INT,
waits for `nvmf_tgt` to shut down and removes the socket; a `SIGKILL` bypasses
all of that and leaves a stale socket in the shared mount, which the next
listener refuses to bind and the next QEMU gets `ECONNREFUSED` from. Startup
removes a leftover socket, so the recovery is to start again -- or
`rm -f /tmp/vfio-sockets/nvme/cntrl` by hand.

**KV contents do not survive a restart.** `kvmalloc` is memory backed and
there is no durable alternative in this image; see the note on `--with-rbd`
above. An `lba:aio` namespace is the only backing here that outlives the
container.

## Attaching a guest

`ubuntu-qemu-libvfio-user`'s entrypoint takes a `VFIO_USER_SOCKET` and sets up
the `memory-backend-memfd,share=on` the device needs to reach guest RAM, so no
change to that image is required. That substitution is the reason to go through
the entrypoint rather than hand-rolling the QEMU line: without the shared
backend the device sees no guest memory and every DMA fails. It also waits up
to 30s for the socket, so the two containers can start in either order.

`VFIO_USER_SOCKET` is `amd64` only -- QEMU there is built
`--target-list=x86_64-softmmu`, and the entrypoint rejects any other arch
rather than starting a guest with no device.

The QEMU image carries no guest of its own. Pull the published `rocm-golden`
guest first, where `VM_NAME` matches its `vm-info.json` (`rocm-golden`), since
the entrypoint looks for `/output/${VM_NAME}.qcow2`:

```bash
REPO=docker.io/sbates130272/qemu-tool-rocm-golden
mkdir -p vm
oras pull "$REPO:latest" -o vm && zstd -d --long=27 --rm vm/*.qcow2.zst
oras pull "$REPO@$(oras discover --format json "$REPO:latest" \
  | jq -r '.referrers[0].digest')" -o vm && chmod 600 vm/id_rsa
```

```bash
docker run --rm \
  -v /tmp/vfio-sockets:/tmp/vfio-sockets \
  -v "$PWD/vm:/output" \
  -e VM_NAME=rocm-golden -e USERNAME=ubuntu \
  -e VFIO_USER_SOCKET=/tmp/vfio-sockets/nvme/cntrl \
  -p 2222:2222 \
  docker.io/sbates130272/batesste-ci-images-ubuntu-qemu-libvfio-user:latest
```

In the guest, `lspci` shows the controller as `1022:0001`, "Advanced Micro
Devices, Inc. [AMD] Device 0001" -- see
[What the guest sees it as](#what-the-guest-sees-it-as) below. `nvme list`
shows an "SPDK bdev Controller" and
`nvme list-ns --csi` distinguishes the LBA and KV namespaces. Exercising the KV
command set needs a KV-aware client -- `nvme-cli` does not speak it -- and that
client has to be told a value size at or under the 128 KiB ceiling above.

That entrypoint takes one socket, so this and a rocjitsu GPU cannot currently
be attached to the same guest through it.

### What the guest sees it as

The controller identifies as **AMD**, `1022:0001`, and this image patches SPDK
to make that so. Stock SPDK presents `4e58:0001` -- Nutanix -- and also writes
Nutanix into the Identify Controller `VID`/`SSVID` and IEEE OUI fields, so an
unpatched build is visibly Nutanix in both `lspci` and `nvme id-ctrl`.

That is not a statement about NVMe. `SPDK_PCI_VID_NUTANIX` is hardcoded in
`lib/nvmf/vfio_user.c` because libvfio-user is a Nutanix project, and SPDK's
vfio-user transport used its own vendor ID rather than squat on a real NVMe
vendor's. There is no RPC or `configure` option to change it, which is why this
is `pci-vendor-amd.patch` rather than an entrypoint argument.

Every other device this repository serves over vfio-user models an AMD part --
`rocm-ernic` a NIC, `rocm-rocjitsu` a GPU, `rocm-sdxi` a data mover -- and in a
mixed stack such as qemu-minimal's `xio` flavour, which runs several of these
behind one guest, this was the only device claiming a different vendor with
nothing to explain it.

Why the relabel is safe, rather than merely cosmetic risk:

| | |
| --- | --- |
| Driver binding | The guest's `nvme` driver binds on PCI class code (`01:08:02`), which is unchanged. |
| Kernel quirks | `drivers/nvme/host/pci.c` has no quirk entry for `0x1022`, so nothing in the guest changes behaviour. The Nutanix ID has none either, so this neither gains nor loses one. |
| ID collision | `1022:0001` is unassigned — AMD's device-ID space in `pci.ids` starts at `0x1100` — so it names no real AMD part. |
| IEEE OUI | Moves with the vendor ID, or the identify data would contradict itself: `50:6B:8D` (Nutanix) becomes `74:27:2C`, AMD's MA-L assignment. |

The device ID stays `0x0001`, which is SPDK's own value and means nothing.
Changing it too would invent an AMD part number that does not exist.

Read it back off the image rather than trusting this page:

```bash
docker run --rm --entrypoint cat <image> /usr/local/share/spdk-build.json \
  | jq '{pci_vendor, pci_vendor_id, pci_device_id, local_patches}'
```

### Compose

[`compose/docker-compose.yml`](../compose/docker-compose.yml) wires QEMU to
rocjitsu and rocm-ernic over a named `vfio-sockets` volume and has no service
for this image. To use this server there, add one:

```yaml
  spdk-nvme:
    image: batesste-ci-images-ubuntu-spdk-libvfio-user:latest
    volumes:
      - vfio-sockets:/tmp/vfio-sockets
    environment:
      NVME_NAMESPACES: "kv:mem,lba:malloc:1G"
```

then point the `qemu` service at `/tmp/vfio-sockets/nvme/cntrl` and add
`spdk-nvme` to its `depends_on`. Per the one-socket limit above, that replaces
the rocjitsu attachment rather than joining it.

## Pins

`spdk_repo`, `spdk_branch` and `spdk_commit` in [`images.yml`](../images.yml).
libvfio-user is not pinned here — it comes from SPDK's submodule, as above.

## Variants

| Variant | Repository suffix | What differs |
| --- | --- | --- |
| *(default)* | *(none)* | libvfio-user from SPDK's own submodule, at whatever `spdk_commit` pins |
| `sbates-fork` | `-sbates-fork` | The submodule checked out at the `sbates130272` fork's `feat/host-doorbell-fd` instead |

This is the one place the decoupling described at the top of this file is
set aside, and only when asked for: `libvfio_user_override_repo` and
`libvfio_user_override_commit` are empty by default, and the Dockerfile
re-checks-out the submodule only when both are set. They are deliberately
*not* the shared `libvfio_user_repo`/`libvfio_user_commit`, which always hold a
real upstream SHA and would therefore override the submodule on every build.

It is a forward move on the submodule's own tree rather than a cross-tree swap:
the submodule is plain `nutanix/libvfio-user`, pinned at `37491ed9` on upstream
SPDK master, and the fork branch is 8 commits further along the same master (and
0 behind it), plus the doorbell series. That is still a different libvfio-user
than SPDK pins, so this variant is allowed to fail on its own without taking the
default with it. Re-check that "8 ahead, 0 behind" whenever `spdk_commit` moves
far, because the submodule moves with it.

This used to need a patch as well, and no longer does. `vfu_setup_device_dma()`
gained a `max_regions` parameter that SPDK's two call sites —
`lib/nvmf/vfio_user.c` (the vfio-user NVMe target this image exists for) and
`lib/vfu_tgt/tgt_endpoint.c` (the virtio target) — did not pass, so the variant
carried `vfu-max-dma-regions.patch` to supply it. Upstream passes it itself now
(`NVMF_VFIO_USER_MAX_DMA_REGIONS` and `VFU_TGT_MAX_DMA_REGIONS`, both 64), so
the patch is gone; raising the limit is an edit to those defines. The other
signatures that changed over the same range, `vfu_sgl_read()` and
`vfu_sgl_write()`, SPDK does not call — it uses
`vfu_addr_to_sgl`/`vfu_sgl_get`/`vfu_sgl_put`, which are unchanged.

With the override, SPDK's vfio-user target can call `vfu_setup_host_doorbell_cb()` and
ring a host MMIO doorbell with one `eventfd_write()` rather than sending a
`REGION_WRITE` per doorbell — a change in SPDK's target, which this variant
only makes possible.

`/usr/local/share/spdk-build.json` records which tree was used:
`libvfio_user_source` is `spdk-submodule` on the default and the fork's repo
URL on the variant.

## Tags

The tag variant is the abbreviated SPDK commit, for example `spdk.ba68c8a`.
The `sbates-fork` variant appends the libvfio-user commit —
`spdk.ba68c8a-vfu.3719c3a` — because the submodule SHA is not knowable until
build time, so the default tag cannot name it and the two would otherwise
collide. See the repository [README](../README.md) for the full tag scheme.

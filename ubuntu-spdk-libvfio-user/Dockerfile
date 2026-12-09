# SPDK's NVMe-oF target speaking vfio-user: an NVMe controller emulated outside
# the VMM and offered to a guest over a Unix socket, the storage counterpart to
# ubuntu-rocm-ernic's NIC and ubuntu-rocm-rocjitsu's GPU.
#
# This one does NOT layer on ubuntu-libvfio-user. SPDK's vfio-user target only
# builds against libvfio-user's own spdk branch, which is what the SPDK
# submodule carries; this repo's shared libvfio_user_commit tracks the
# qemu-project tree that QEMU and rocm-ernic want. Pairing them would break on
# the next bump of either, so SPDK uses its submodule and the resolved SHA is
# recorded below for provenance instead of being pinned from images.yml.
#
# LIBVFIO_USER_REPO/COMMIT below are the one deliberate exception, and empty
# unless asked for. Nothing asks today: the -sbates-fork variant that set them,
# to move the submodule onto the host-doorbell-fd branch, was removed on
# 2026-12-08. The hook stays, off by default so the decoupling the paragraph
# above describes holds.
ARG BASE_IMAGE=docker.io/sbates130272/batesste-ci-images-ubuntu-base:latest
# hadolint ignore=DL3006
FROM ${BASE_IMAGE}

ENV DEBIAN_FRONTEND=noninteractive

# SPDK's build deps beyond the base image, plus the Python modules scripts/rpc.py
# imports at run time. scripts/pkgdep.sh below fills in whatever else the pinned
# tree wants; this list is what the build is known to need, so a pkgdep.sh that
# changes upstream cannot silently drop a requirement.
#
# python3-yaml is a *build* dependency, not a run-time one, and a recent
# addition: upstream now generates include/spdk_internal/rpc_autogen.h with
# scripts/genrpc.py as the first step of `make`, and that imports yaml. Without
# it the build stops at "ModuleNotFoundError: No module named 'yaml'" before a
# single object is compiled -- which is how the move to spdk/spdk first failed
# here, because pkgdep.sh does not supply it either.
#
# Deliberately absent: librados-dev/librbd-dev. Without them configure leaves
# CONFIG_RBD off and no Ceph enters the image. That used to cost something --
# the fork's kvdev layer had a rados KV backend -- and now costs nothing:
# upstream's KV bdev is module/bdev/kvmalloc, which is memory backed, built
# unconditionally and has no Ceph path at all. See README.md.
#
# libibverbs-dev/librdmacm-dev are what --with-rdma needs to find verbs. The
# image is single stage, so they also leave the libibverbs/librdmacm runtime
# libraries in place for nvmf_tgt to link against; no separate runtime install.
#
# liburing-dev is what --with-ublk needs: SPDK's ublk library drives the
# kernel's ublk control device through io_uring, and configure refuses the
# flag without the headers. pkgdep.sh does not install it unless asked.
RUN --mount=type=cache,target=/var/cache/apt,sharing=locked \
    --mount=type=cache,target=/var/lib/apt/lists,sharing=locked \
    apt-get update && \
    apt-get install -y --no-install-recommends \
    libaio-dev \
    libcmocka-dev \
    libcunit1-dev \
    libfuse3-dev \
    libibverbs-dev \
    libjson-c-dev \
    libncurses-dev \
    libnuma-dev \
    librdmacm-dev \
    libssl-dev \
    liburing-dev \
    meson \
    python3 \
    python3-configshell-fb \
    python3-jinja2 \
    python3-pyelftools \
    python3-tabulate \
    python3-yaml \
    uuid-dev

# Upstream SPDK. This image built mmgaggle/spdk@rados-nkv until the NVIDIA
# target-side KV series landed on spdk/spdk master: module/bdev/kvmalloc serves
# the command set from an in-memory RB tree, lib/nvmf/subsystem.c takes CSI_KV
# off the bdev so a plain nvmf_subsystem_add_ns makes a KV namespace, and
# lib/nvmf/ctrlr.c routes every KV opcode through passthru. See images.yml.
ARG SPDK_REPO=https://github.com/spdk/spdk.git
ARG SPDK_BRANCH=master
ARG SPDK_COMMIT

# The pin(s) above carry no default on purpose -- images.yml is the only place
# a pin is written. See "Why the Dockerfiles have no pin defaults" in the
# README. An undefaulted ARG is empty rather than an error, so this asserts.
RUN : "${SPDK_COMMIT:?set from images.yml by ci-images-tool.py; pass --build-arg SPDK_COMMIT=... for a bare docker build}"

# Optional, and empty by default: check the libvfio-user submodule out at a ref
# of its own instead of the one SPDK pins. Unused since the -sbates-fork
# variant was removed; see images.yml.
#
# Both or neither: a commit with no repo would be fetched from whatever the
# submodule points at, which is a different build than the one asked for.
ARG LIBVFIO_USER_REPO=
ARG LIBVFIO_USER_COMMIT=
ARG CACHE_BUST=

RUN echo "Cache bust: ${CACHE_BUST:-none}" > /tmp/spdk_cache_bust.txt

ENV SPDK_DIR=/opt/spdk

# --init and not --init --recursive: SPDK's direct submodules (dpdk, intel-ipsec-mb,
# isa-l, isa-l-crypto, libvfio-user, ocf) are all the build needs, and recursing
# into dpdk's own drags in trees nothing here compiles.
RUN git clone --branch "${SPDK_BRANCH}" "${SPDK_REPO}" "${SPDK_DIR}" && \
    git -C "${SPDK_DIR}" checkout "${SPDK_COMMIT}" && \
    git -C "${SPDK_DIR}" submodule update --init && \
    git -C "${SPDK_DIR}" rev-parse HEAD > /build/spdk-commit.txt && \
    if [ -n "${LIBVFIO_USER_REPO}" ] && [ -n "${LIBVFIO_USER_COMMIT}" ]; then \
        git -C "${SPDK_DIR}/libvfio-user" \
            fetch --depth=1 "${LIBVFIO_USER_REPO}" "${LIBVFIO_USER_COMMIT}" && \
        git -C "${SPDK_DIR}/libvfio-user" checkout --detach FETCH_HEAD && \
        echo "${LIBVFIO_USER_REPO}" > /build/libvfio-user-source.txt; \
    else \
        echo spdk-submodule > /build/libvfio-user-source.txt; \
    fi && \
    git -C "${SPDK_DIR}/libvfio-user" rev-parse HEAD \
        > /build/libvfio-user-commit.txt

# pkgdep.sh is upstream's own dependency list and is allowed to fail: it tries
# to install packages that do not exist on every release, and the explicit list
# above is what the build actually depends on. A genuinely missing dependency
# surfaces as a compile error in the next step, which is the legible failure.
# hadolint ignore=DL3003
RUN --mount=type=cache,target=/var/cache/apt,sharing=locked \
    --mount=type=cache,target=/var/lib/apt/lists,sharing=locked \
    cd "${SPDK_DIR}" && ./scripts/pkgdep.sh || true

# --without-nvme-cuse: the CUSE character devices need /dev/fuse and a
# privileged container, and nothing here drives an NVMe controller from the
# host side. --with-vfio-user is the whole point of the image.
#
# --with-rdma builds the RDMA transport in, so nvmf_tgt can serve an RDMA
# initiator rather than TCP and vfio-user only. It is enabled here, not
# exercised: the entrypoint creates a VFIOUSER transport and nothing in this
# repo's CI stands up a verbs device, so a caller wanting RDMA brings their own
# SPDK_JSON_CONFIG with an RDMA transport in it.
#
# --max-lcores raises DPDK's compile-time RTE_MAX_LCORE from its default of
# 128. That default is a ceiling on the lcore *id* DPDK will accept, and SPDK
# derives lcore ids from the CPU ids in its -m cpumask, so on a machine with
# more than 128 CPUs every core above 127 is unnameable:
#
#   EAL: lcore 148 >= RTE_MAX_LCORE (128), cannot use.
#   EAL: No valid lcores in core list
#
# Slurm hands a job whatever cores are free, and on these 384-core nodes a
# 32-core allocation lands entirely above 127 most of the time -- job 68347369
# drew 148-179 and the build died in nine seconds. There is no way to work
# around it at run time: DPDK's --lcores can map a low lcore id onto a high
# CPU, but SPDK always emits -l from its own cpumask and DPDK rejects the two
# together ("argument --lcores should not occur multiple times"). So the
# ceiling has to be raised where DPDK is built.
#
# 512 rather than 384: it covers these nodes with headroom and is a power of
# two, and the cost is a handful of per-lcore arrays sized by this constant,
# not per-core memory. Nothing here runs more than one reactor.
#
# --target-arch: configure defaults to `native`, which puts -march=native into
# SPDK's own CFLAGS and -Dcpu_instruction_set=native into DPDK's meson. That
# bakes the *builder's* CPU into the binary, so the image only runs on a host
# at least as capable -- and a layer cache shared between two machines turns
# that into a SIGILL at startup rather than a build error. corei7 is the value
# DPDK's own `generic` resolves to on x86 (dpdk/config/meson.build), so it is
# the vendor's baseline rather than a number picked here; `generic` itself
# cannot be used because gcc rejects it as a -march.
#
# PATH rather than CC="ccache gcc": SPDK's makefiles re-exec the compiler by
# name, so a recorded "ccache gcc" is not preserved the way QEMU's configure
# preserves it.
# There used to be a vfu-max-dma-regions.patch here, applied only under the
# libvfio-user override. It reconciled SPDK with a libvfio-user whose
# vfu_setup_device_dma() had grown a max_regions parameter, at SPDK's two call
# sites -- lib/nvmf/vfio_user.c and lib/vfu_tgt/tgt_endpoint.c. Upstream passes
# that argument itself now (NVMF_VFIO_USER_MAX_DMA_REGIONS and
# VFU_TGT_MAX_DMA_REGIONS, both 64), so the patch would no longer apply and
# there is nothing left for it to fix: raising the limit is now an edit to
# those two defines upstream, not a local patch.

# Present the served controller as an AMD device rather than a Nutanix one.
# Unconditional, unlike the patch above: it is a property of the image, not of
# a variant.
#
# SPDK hardcodes SPDK_PCI_VID_NUTANIX (0x4e58, ASCII "NX") in three places in
# lib/nvmf/vfio_user.c -- the PCI config header and the Identify Controller
# VID/SSVID -- with no RPC or configure knob to move it, so a source patch is
# the only lever. The reason it is Nutanix at all is that libvfio-user is a
# Nutanix project, not anything about NVMe. Every other device this repository
# serves over vfio-user models an AMD part, and in a mixed stack this one was
# the only guest-visible device claiming a different vendor. See the patch
# header for why it is safe (class-code binding, no kernel quirk on 0x1022,
# 1022:0001 unassigned) and for the IEEE OUI that has to move with it.
#
# The two greps after the apply are not redundant with it. `git apply` proves
# the three known sites moved; it says nothing about a *fourth* one a future
# spdk_commit might add, which would leave a controller advertising AMD in its
# PCI header and Nutanix somewhere else. Asserting the whole file is clean is
# the only form of this check that keeps working as the fork moves.
COPY ubuntu-spdk-libvfio-user/pci-vendor-amd.patch /build/pci-vendor-amd.patch

# Teach the vfio-user transport how long a KV command's data transfer is.
# Upstream's KV support is complete for TCP and RDMA, which take the length
# from the capsule's SGL, and incomplete for vfio-user, which derives it from
# the command in get_nvmf_io_req_length() and knows only block I/O there. A KV
# command therefore mapped one byte of host memory, and KV Store returned
# SUCCESS having stored one byte of the value. See the patch header; this is
# the fix the fork carried, and it belongs upstream.
#
# Unconditional, like the vendor patch above: without it this image's whole
# reason for existing -- a KV namespace a guest can actually use over
# vfio-user -- does not work.
COPY ubuntu-spdk-libvfio-user/vfio-user-kv-length.patch \
     /build/vfio-user-kv-length.patch

# Stop the vfio-user controller advertising multipath. Upstream sets CMIC's
# multi-port and multi-controller bits and every namespace's shared bit
# unconditionally, which is right for fabrics and untrue of one PCI function
# behind one socket. Linux then attaches the disk through a native-multipath
# head with no PCI parent, and amdgpu's AIS code, which walks from the block
# device to the PCI device, fails hipFile's direct GPU-to-NVMe path with "No
# such device". See the patch header.
#
# Unconditional, like the two above, and scoped to the vfio-user transport
# inside the patch, so the RDMA and TCP targets this image also builds are
# untouched. Nothing here greps for it: kv-host reads the bits back over the
# socket in the probe at the end of this file, which is the form of the check
# that still means something after spdk_commit moves.
COPY ubuntu-spdk-libvfio-user/vfio-user-no-multipath.patch \
     /build/vfio-user-no-multipath.patch

# hadolint ignore=DL3003
RUN --mount=type=cache,target=/root/.cache/ccache,sharing=locked \
    cd "${SPDK_DIR}" && \
    git apply /build/pci-vendor-amd.patch && \
    ! grep -q SPDK_PCI_VID_NUTANIX lib/nvmf/vfio_user.c && \
    test "$(grep -c SPDK_PCI_VID_AMD lib/nvmf/vfio_user.c)" = 3 && \
    git apply /build/vfio-user-kv-length.patch && \
    git apply /build/vfio-user-no-multipath.patch && \
    printf '"pci-vendor-amd.patch", "vfio-user-kv-length.patch", "vfio-user-no-multipath.patch"' \
        > /build/local-patches.txt && \
    PATH=/usr/lib/ccache:${PATH} ./configure \
        --with-vfio-user \
        --with-rdma \
        --with-ublk \
        --without-nvme-cuse \
        --max-lcores=512 \
        --target-arch=corei7 && \
    PATH=/usr/lib/ccache:${PATH} make -j"$(nproc)" && \
    test -x "${SPDK_DIR}/build/bin/nvmf_tgt"

# ublk is here for a consumer, not for this image: nothing below starts a ublk
# server, and nvmf_tgt's behaviour as the fleet's vfio-user NVMe target is
# unchanged. rocm-xio's xio-spdk-tgt is an out-of-tree SPDK application that
# links SPDK's ublk module so the NVMe drive it owns stays visible as a
# /dev/ublkbN block device. It copies /opt/spdk into its guest and links there,
# which is why this stays a build tree and not an install prefix, and why the
# image has to be on the same Ubuntu release as that guest.
#
# The pkg-config modules are the ones rocm-xio links, checked the way it finds
# them -- with PKG_CONFIG_PATH at the tree's own pkgconfig directory and
# nothing else. A module that only resolves with DPDK's directory added would
# pass a looser check here and fail there.
RUN set -eu; \
    grep -qx 'CONFIG_UBLK?=y' "${SPDK_DIR}/mk/config.mk"; \
    test -f "${SPDK_DIR}/build/lib/pkgconfig/spdk_event_ublk.pc"; \
    for mod in spdk_event spdk_event_bdev spdk_event_ublk spdk_bdev_nvme \
               spdk_bdev_malloc spdk_env_dpdk spdk_syslibs; do \
        PKG_CONFIG_PATH="${SPDK_DIR}/build/lib/pkgconfig" \
            pkg-config --exists --print-errors "${mod}"; \
    done

# The KV initiator: attach over vfio-user and drive a Store/Retrieve/Exist/
# Delete/List round trip. Building it is what lets a KV fault be split into
# "below the socket" and "above the socket" without standing up a guest; see
# kv-smoke.sh.
#
# Vendored into this repo rather than taken from the SPDK tree, because
# upstream has no KV host: its one KV test (test/nvmf/target/kv.sh) drives the
# *kernel* nvme driver over TCP and only reads identify pages, so it issues no
# KV Store and could not run over vfio-user at all. kv-host.c is the fork's
# test/nvmf/kv/kv_host.c trimmed to the upstream command set -- see its header
# for what was dropped and why. kv-host-no-huge.patch is gone with it: the EAL
# overrides it carried are in the vendored source.
#
# Installed under examples/ and named kv_host.c because mk/nvme.libtest.mk
# takes its C_SRCS from $(APP) and mk/spdk.app.mk puts anything under examples/
# into build/examples/. Using SPDK's own app makefiles rather than a
# hand-written pkg-config line keeps the link flags correct across configure
# options this image may grow.
COPY ubuntu-spdk-libvfio-user/kv-host.c /build/kv-host.c
COPY ubuntu-spdk-libvfio-user/kv-host.mk /build/kv-host.mk
# hadolint ignore=DL3003
RUN --mount=type=cache,target=/root/.cache/ccache,sharing=locked \
    cd "${SPDK_DIR}" && \
    mkdir -p examples/nvme/kv_host && \
    cp /build/kv-host.c examples/nvme/kv_host/kv_host.c && \
    cp /build/kv-host.mk examples/nvme/kv_host/Makefile && \
    PATH=/usr/lib/ccache:${PATH} make -C examples/nvme/kv_host && \
    test -x "${SPDK_DIR}/build/examples/kv_host"

# No `make install`: SPDK installs its libraries and headers but not nvmf_tgt,
# and the RPC scripts expect to sit inside the tree. Symlink what callers need
# onto PATH and leave the tree where it is.
RUN ln -sf "${SPDK_DIR}/build/bin/nvmf_tgt" /usr/local/bin/nvmf_tgt && \
    ln -sf "${SPDK_DIR}/scripts/rpc.py" /usr/local/bin/rpc.py && \
    ln -sf "${SPDK_DIR}/build/examples/kv_host" /usr/local/bin/kv-host && \
    cp /build/spdk-commit.txt /usr/local/share/spdk-commit.txt && \
    cp /build/libvfio-user-commit.txt \
        /usr/local/share/libvfio-user-commit.txt && \
    printf '{\n\
  "spdk_repo": "%s",\n\
  "spdk_branch": "%s",\n\
  "spdk_commit": "%s",\n\
  "libvfio_user_commit": "%s",\n\
  "libvfio_user_source": "%s",\n\
  "local_patches": [%s],\n\
  "configure_flags": ["--with-vfio-user", "--with-rdma", "--with-ublk",\n\
                      "--without-nvme-cuse", "--max-lcores=512",\n\
                      "--target-arch=corei7"],\n\
  "pci_vendor_id": "0x1022",\n\
  "pci_device_id": "0x0001",\n\
  "pci_vendor": "amd",\n\
  "rbd_enabled": false,\n\
  "rdma_enabled": true,\n\
  "ublk_enabled": true,\n\
  "vfio_user_multipath": false,\n\
  "kv_bdev": "kvmalloc",\n\
  "kv_backends": ["mem"],\n\
  "kv_host": "vendored",\n\
  "kv_smoke": "kv-smoke"\n\
}\n' \
        "${SPDK_REPO}" \
        "${SPDK_BRANCH}" \
        "$(cat /build/spdk-commit.txt)" \
        "$(cat /build/libvfio-user-commit.txt)" \
        "$(cat /build/libvfio-user-source.txt)" \
        "$(cat /build/local-patches.txt)" \
        > /usr/local/share/spdk-build.json

ENV NVME_NAMESPACES="lba:malloc:512M,kv:mem" \
    NQN=nqn.2019-07.io.spdk:cnode1 \
    VFIO_USER_SOCKET_DIR=/tmp/vfio-sockets/nvme \
    SPDK_SERIAL=SPDKVFU01 \
    SPDK_CPUMASK=0x1 \
    SPDK_HUGE=auto \
    SPDK_MEM_SIZE=1024

COPY ubuntu-spdk-libvfio-user/entrypoint.sh /build/entrypoint.sh
# Straight onto PATH rather than into /build: this one is meant to be reached
# with `docker exec <container> kv-smoke` against a target already running.
COPY ubuntu-spdk-libvfio-user/kv-smoke.sh /usr/local/bin/kv-smoke
RUN chmod +x /build/entrypoint.sh /usr/local/bin/kv-smoke

# rpc.py finds its spdk package relative to __file__, which resolves to
# /usr/local/bin through the symlink above -- so `docker exec <c> rpc.py ...`
# dies on ModuleNotFoundError without this. The entrypoint invokes the real
# path and is unaffected either way.
ENV PATH=/usr/local/bin:${PATH} \
    PYTHONPATH=/opt/spdk/python

# Prove the target actually serves a controller, rather than just that it
# linked: a transport, a subsystem, one memory-backed LBA namespace, one
# file-backed LBA namespace and one KV namespace, then assert the vfio-user
# socket exists. This is the same "fail at build time, not deploy time" stance
# the rocjitsu image takes, and it is the step that catches an upstream whose
# RPC names have moved under us -- which is no longer hypothetical: leaving the
# fork renamed kvdev_mem_create to bdev_kvmalloc_create and folded
# nvmf_subsystem_add_kv_ns into plain nvmf_subsystem_add_ns.
#
# --kv-check and not --probe: the configuration checks above are all
# target-side, so they would pass on a build whose KV namespace no host can
# reach. This attaches kv-host over the socket and round-trips a key, which is
# the only assertion here that covers the command set end to end.
#
# No hugepages exist inside a BuildKit step, so this exercises the --no-huge
# fallback path specifically; SPDK_HUGE=auto would pick it anyway. The rpc.py
# --help first is not redundant with the entrypoint's own RPC calls: it is the
# only thing that exercises the symlinked spelling callers use.
#
# SPDK_CPUMASK names a CPU this build actually has, rather than taking the
# entrypoint's 0x1 default. DPDK pins its reactor to the core it is given and
# fails startup outright if that core is not in the process's affinity mask --
# "EAL: Cannot set affinity", then "Failed to initialize DPDK" -- so the
# default only works where CPU 0 happens to be available. A workstation and a
# GitHub runner both have it; a Slurm allocation generally does not, and this
# check was the one step of the whole repo that could not build on a compute
# node. The bracketed form is SPDK's core-list syntax, which avoids computing
# a shifted hex mask in sh for a CPU id that can exceed 63 on these machines.
#
# It has to be a CPU DPDK can *name*, as well as one we are allowed to run on,
# and those are two different constraints. DPDK's lcore ids are bounded by the
# compile-time RTE_MAX_LCORE, 128 in the DPDK that SPDK vendors, so a core id
# at or above that is rejected before affinity is ever considered:
#
#   EAL: lcore 148 >= RTE_MAX_LCORE (128), cannot use.
#   EAL: No valid lcores in core list
#   ... *ERROR*: Failed to initialize DPDK
#
# Taking the first entry of Cpus_allowed_list walked straight into that on a
# 256-core Slurm node that allocated cores 148-179 (job 68347369). It is a
# coin toss which half of such a machine a job lands on, and it cannot happen
# on a GitHub runner at all -- few cores, all low-numbered -- so CI is
# structurally unable to catch it and the failure only ever appears on the big
# nodes, intermittently.
#
# So: walk every range in the list and take the first core *below* the limit,
# rather than the first core. The limit is read from the DPDK that was
# actually built, not restated here, so a rebuild with a larger RTE_MAX_LCORE
# widens this automatically.
#
# An allocation entirely at or above the limit fails the build with its own
# message. That is deliberate: the alternative is skipping the smoke check,
# and this is the only assertion anywhere that covers the KV command set end
# to end, so a silent skip would be strictly worse than a loud stop.
# hadolint ignore=DL3001
RUN set -eux; \
    rpc.py --help > /dev/null; \
    max_lcore="$(awk '/^#define RTE_MAX_LCORE[[:space:]]/ {print $3}' \
        /opt/spdk/dpdk/build/include/rte_build_config.h 2>/dev/null || true)"; \
    : "${max_lcore:=128}"; \
    allowed="$(awk '/Cpus_allowed_list/ {print $2}' /proc/self/status)"; \
    cpu="$(awk -v max="${max_lcore}" -v list="${allowed}" 'BEGIN { \
        n = split(list, items, ","); \
        for (i = 1; i <= n; i++) { \
            if (split(items[i], r, "-") == 2) { lo = r[1] + 0 } \
            else { lo = items[i] + 0 } \
            if (lo < max) { print lo; exit } \
        } \
    }')"; \
    if [ -z "${cpu}" ]; then \
        echo "no CPU below RTE_MAX_LCORE (${max_lcore}) in this allocation:" \
             "Cpus_allowed_list=${allowed}. DPDK cannot name any core this" \
             "build is allowed to run on; rerun where some core id is" \
             "< ${max_lcore}." >&2; \
        exit 1; \
    fi; \
    echo "smoke check using CPU ${cpu} (RTE_MAX_LCORE=${max_lcore}, allowed=${allowed})"; \
    NVME_NAMESPACES='lba:malloc:64M,lba:aio:/tmp/probe-ns.img,kv:mem' \
    VFIO_USER_SOCKET_DIR=/tmp/probe-sockets \
    SPDK_HUGE=off \
    SPDK_MEM_SIZE=512 \
    SPDK_CPUMASK="[${cpu}]" \
    /build/entrypoint.sh --kv-check; \
    rm -rf /tmp/probe-ns.img /tmp/probe-sockets

ENTRYPOINT ["/build/entrypoint.sh"]

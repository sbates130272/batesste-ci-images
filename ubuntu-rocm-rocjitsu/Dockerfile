ARG BASE_IMAGE=docker.io/sbates130272/batesste-ci-images-ubuntu-base:latest

# Two stages. The compiler is the ROCm SDK's amdclang++, and the SDK is 4.2 GB
# installed, none of which the server links: ROCM_PATH only feeds rocjitsu's
# test and device-kernel targets, and BUILD_TESTING is OFF here. So the SDK
# lives in this stage and the image is assembled from /usr/local in the next.
# hadolint ignore=DL3006
FROM ${BASE_IMAGE} AS build

ENV DEBIAN_FRONTEND=noninteractive

RUN --mount=type=cache,target=/var/cache/apt,sharing=locked \
    --mount=type=cache,target=/var/lib/apt/lists,sharing=locked \
    apt-get update && \
    apt-get install -y --no-install-recommends \
    libdrm-dev \
    python3 \
    python3-venv

# amdclang++ from the ROCm SDK wheels, because that is the only compiler
# upstream builds the vfio-user server with: the `release` and `tsan` lanes of
# .github/workflows/rocjitsu-corpus-tests.yml turn ROCJITSU_ENABLE_VFIO on and
# both use it, and the one GCC lane leaves VFIO off. rocjitsu hardcodes
# -Werror, so building this path with gcc-14 -- which this image did until
# 2026-12-08 -- meant owning every GCC-only diagnostic in code upstream never
# compiles that way: -Werror=free-nonheap-object in the fuzz targets, then
# -Werror=unused-result on a (void)::read in vfio_device_host.cpp, which had to
# be carried as a local patch.
#
# The version is upstream's ROCM_SDK_VERSION from that workflow at the pinned
# rocjitsu commit. images.yml holds it and a RUN below asserts the two agree,
# so a rocjitsu bump that moves upstream's SDK fails here and names it.
#
# Differences from upstream's install step, both deliberate. `rocm[devel]`
# rather than `rocm[devel,libraries]`: the libraries extra is the device
# runtime, gigabytes of it, and a host compiler needs none. And pip in a venv
# rather than uv: the index serves everything the sdist needs, so there is no
# second tool to fetch and pin.
#
# No stock clang, gcc-14 or libclang-rt-dev any more. amdclang++ selects the
# base image's own GCC 15 installation for libstdc++ and the crt objects, and
# that is also where the libstdc++.a behind -static-libstdc++ comes from.
#
# Installed before the source ARGs so a pin bump does not re-download it.
ARG ROCJITSU_ROCM_SDK_VERSION
ARG ROCM_SDK_INDEX_URL=https://rocm.nightlies.amd.com/whl-multi-arch/
RUN : "${ROCJITSU_ROCM_SDK_VERSION:?set from images.yml by ci-images-tool.py; pass --build-arg ROCJITSU_ROCM_SDK_VERSION=... for a bare docker build}"
RUN python3 -m venv /opt/rocm-sdk && \
    /opt/rocm-sdk/bin/pip install --no-cache-dir --pre \
        --index-url "${ROCM_SDK_INDEX_URL}" \
        "rocm[devel]==${ROCJITSU_ROCM_SDK_VERSION}" && \
    ln -s "$(/opt/rocm-sdk/bin/rocm-sdk path --root)" /opt/rocm-sdk/root && \
    /opt/rocm-sdk/root/lib/llvm/bin/amdclang++ --version \
        > /opt/rocm-sdk/compiler-version-full.txt && \
    sed -n 1p /opt/rocm-sdk/compiler-version-full.txt \
        > /opt/rocm-sdk/compiler-version.txt && \
    test -s /opt/rocm-sdk/compiler-version.txt && \
    cat /opt/rocm-sdk/compiler-version.txt
ENV ROCM_PATH=/opt/rocm-sdk/root

ARG ROCJITSU_REPO=https://github.com/ROCm/rocm-systems.git
ARG ROCJITSU_BRANCH=develop
# The head of the branch. The review branch this used to track
# (users/agutierr/gfx1250-vfio-compute-6) was squashed onto develop as
# bdc4aea25 "harden PCI and VFIO compute transport" and d5927b503 "qualify the
# QEMU VFIO compute workflow", and then deleted, so the old pin is not an
# ancestor of anything that still exists.
ARG ROCJITSU_COMMIT

# The pin(s) above carry no default on purpose -- images.yml is the only place
# a pin is written. See "Why the Dockerfiles have no pin defaults" in the
# README. An undefaulted ARG is empty rather than an error, so this asserts.
RUN : "${ROCJITSU_COMMIT:?set from images.yml by ci-images-tool.py; pass --build-arg ROCJITSU_COMMIT=... for a bare docker build}"
# Which config the vfio-user probe below and the default CMD serve. A build
# variant pinned to a different upstream ref can point at a renamed or newly
# added profile from images.yml without editing this file.
ARG ROCJITSU_CONFIG=gfx1250_mi455x.json
# Compile-time log groups; see rj_log.cmake. Nothing gates these at runtime, so
# a group named here prints for every event it covers.
ARG ROCJITSU_LOG_GROUPS=OFF
# Large BAR. Upstream ships the served config at 256 MiB -- the small-BAR
# ceiling -- and that is a config field, not a flag, so the only way to ship a
# large-BAR device is to rewrite it before the image is sealed. `max` is the
# largest power of two within the modelled device's own memory, which is what
# rocjitsu's two startup warnings bound it to.
#
# Defaults to `keep` -- upstream's value, untouched -- because the guest side
# cannot place a 256 GiB BAR yet: behind qemu-tool's pcie-root-port, with no
# raised phys-bits and no pci-hole64-size, the guest fails to assign BAR0 and
# BAR2 both and is left with no VRAM window at all. Opt in only where QEMU is
# driven by hand. See the README.
ARG ROCJITSU_VRAM_APERTURE_BYTES=keep

# Optional, and empty by default: build against a libvfio-user of our choosing
# instead of the one emulation/rocjitsu/cmake/rj_libvfio_user.cmake pins
# (nutanix/libvfio-user at 5b9c722). Nothing sets it today: it was what the
# -sbates-fork variant used to build against the host-doorbell libvfio-user
# fork, and that variant was removed on 2026-12-08. The hook and its assert
# stay; later comments that speak of "the variant" describe a build that sets
# these. See images.yml.
#
# Both or neither: a commit with no repo has nothing to fetch it from, and a
# repo with no commit would track a force-pushed branch.
#
# The upstream tree is still built unmodified -- this goes in through
# FETCHCONTENT_SOURCE_DIR_LIBVFIO-USER below, CMake's own escape hatch, rather
# than by patching the cmake that declares the pin.
#
# rj_libvfio_user.cmake used to `git apply` a one-hunk fix of its own into
# whatever tree FetchContent handed it
# (patches/libvfio-user/0001-preserve-small-64-bit-bar-upper-address.patch,
# which stops a sub-4GiB 64-bit BAR having its upper address masked to zero),
# and FATAL_ERRORed if it neither applied nor reverse-applied -- so the tree
# named here had to stay close enough to v0.8 for it to land. That constraint
# is gone as of the pinned rocjitsu commit: upstream took the fix as #885,
# moved its declared pin from v0.8 (37491ed) to 5b9c722, and deleted the patch
# and the apply machinery with it. There is nothing left to land, on either
# path.
#
# /build/libvfio-user is still `git init`ed below rather than fetched as a
# tarball. Not for the patch any more -- for the fetch: a bare SHA can only be
# asked for over the git protocol, and the override is always a SHA.
ARG LIBVFIO_USER_REPO=
ARG LIBVFIO_USER_COMMIT=

WORKDIR /build

# The libvfio-user fetch is folded into this RUN rather than given one of its
# own: a new layer here would invalidate every layer below it on the default
# path too, where these ARGs are empty and nothing is fetched.
RUN git init /build/rocm-systems && \
    git -C /build/rocm-systems remote add origin "${ROCJITSU_REPO}" && \
    git -C /build/rocm-systems fetch --depth 1 origin "${ROCJITSU_COMMIT}" && \
    git -C /build/rocm-systems checkout FETCH_HEAD && \
    git -C /build/rocm-systems rev-parse HEAD \
        > /build/rocjitsu-commit.txt && \
    if [ -n "${LIBVFIO_USER_REPO}" ] && [ -n "${LIBVFIO_USER_COMMIT}" ]; then \
        git init /build/libvfio-user && \
        git -C /build/libvfio-user \
            fetch --depth 1 "${LIBVFIO_USER_REPO}" "${LIBVFIO_USER_COMMIT}" && \
        git -C /build/libvfio-user checkout FETCH_HEAD && \
        git -C /build/libvfio-user rev-parse HEAD \
            > /build/libvfio-user-commit.txt && \
        echo "${LIBVFIO_USER_REPO}" > /build/libvfio-user-source.txt; \
    else \
        echo rocjitsu-cmake > /build/libvfio-user-source.txt; \
    fi

# The SDK that supplied the compiler has to be the one upstream builds this
# commit with. Read out of the checked-out workflow rather than trusted from
# images.yml, so the two cannot drift apart across a rocjitsu bump.
RUN set -eu; \
    wf=/build/rocm-systems/.github/workflows/rocjitsu-corpus-tests.yml; \
    want="$(sed -n -E '/^[[:space:]]*ROCM_SDK_VERSION:/{s/^[[:space:]]*ROCM_SDK_VERSION:[[:space:]]*([^[:space:]]+).*/\1/p;q}' \
        "${wf}")"; \
    test -n "${want}"; \
    if [ "${want}" != "${ROCJITSU_ROCM_SDK_VERSION}" ]; then \
        echo "ERROR: ${ROCJITSU_COMMIT} is built upstream with ROCm SDK" \
             "${want}, but images.yml pins ${ROCJITSU_ROCM_SDK_VERSION}." \
             "Move rocjitsu_rocm_sdk_version with the rocjitsu pin." >&2; \
        exit 1; \
    fi

# Local patches against ROCJITSU_COMMIT, applied in filename order. There are
# none today and the tree is built unmodified: the one patch this carried made
# a (void)::read acceptable to GCC, and amdclang++ accepts the cast as written.
# patches/ holds only a README so the COPY below has something to copy.
#
# The mechanism stays because it costs nothing empty and re-adding a patch then
# needs no edit here or in the metadata below. Each patch is applied if it is
# needed, skipped if the pinned tree already has it, and fails the build if
# neither -- ROCJITSU_COMMIT is a var, and a variant can pin a branch that
# already carries a fix. Carrying any patch freezes rocjitsu_commit in
# scripts/version-scrub.sh.
#
# No --3way, deliberately. The clone above is `fetch --depth 1`, so the object
# store has no preimage blob to merge against.
#
# Keep the series short. A patch that survives more than a couple of pin bumps
# belongs upstream, not here.
COPY ubuntu-rocm-rocjitsu/patches/ /build/patches/
RUN set -eu; \
    git -C /build/rocm-systems config user.email ci-images@invalid; \
    git -C /build/rocm-systems config user.name "ci-images build"; \
    : > /build/rocjitsu-patch-list.txt; \
    : > /build/rocjitsu-skipped-list.txt; \
    for patch in /build/patches/*.patch; do \
        [ -e "${patch}" ] || continue; \
        name="$(basename "${patch}")"; \
        if git -C /build/rocm-systems apply --check "${patch}" 2>/dev/null; then \
            echo "applying ${name}"; \
            git -C /build/rocm-systems apply --verbose "${patch}"; \
            echo "${name}" >> /build/rocjitsu-patch-list.txt; \
        elif git -C /build/rocm-systems apply --reverse --check "${patch}" \
                 2>/dev/null; then \
            echo "skipping ${name}: already present at ${ROCJITSU_COMMIT}"; \
            echo "${name}" >> /build/rocjitsu-skipped-list.txt; \
        else \
            echo "ERROR: ${name} neither applies to nor is already present" \
                 "in ${ROCJITSU_COMMIT}. Rebase it, or drop it if upstream" \
                 "has reworked the code it touches." >&2; \
            exit 1; \
        fi; \
    done; \
    git -C /build/rocm-systems diff --stat HEAD \
        > /build/rocjitsu-local-patches.txt; \
    cat /build/rocjitsu-local-patches.txt

# _Static_assert is a C11 keyword with no C++ spelling, and libvfio-user v0.8's
# pci_caps/{common,msix}.h use it; rocjitsu includes those from C++ in
# lib/rocjitsu/src/rocjitsu/vmm/vfu/vfio_device_host.cpp, so the VFIO build did
# not compile without this define. It was load-bearing for the default build
# and inert for the -sbates-fork variant: upstream 803924 added
# include/compiler.h and replaced those assertions with VFU_STATIC_ASSERT,
# which already spells itself static_assert under __cplusplus.
#
# It is inert on *both* paths now, and kept rather than dropped. 803924 is an
# ancestor of 5b9c722, which is what upstream's cmake declares at the pinned
# rocjitsu commit, so neither header says _Static_assert any more. What makes
# it worth keeping anyway is that this is the one flag whose necessity is
# decided by a tree this repo does not pin: the default build takes whatever
# rj_libvfio_user.cmake names, and that moved from v0.8 to 5b9c722 under us in
# this very bump. It reaches only CMAKE_CXX_FLAGS, never the C compile of
# lib/*.c, so it cannot collide with glibc's own static_assert macro, and a
# define nothing expands costs nothing. Drop it when the default stops
# fetching its libvfio-user from a pin somebody else moves.
#
# The two -Wno-error flags are upstream's own, passed by its workflow to every
# clang lane: amdclang++ is newer than the warning set rocjitsu was written
# against, and under the hardcoded -Werror an unknown -W option or an anonymous
# struct in a third-party header would otherwise fail the build.
#
# The compiler is named by absolute path under ROCM_PATH, as upstream does, so
# nothing depends on the SDK's venv being on PATH. ccache wraps it unchanged.
#
# -static-libstdc++ still holds under clang: the libstdc++ it links is the base
# image's GCC 15 one, whose static archive ships in libstdc++-15-dev. The
# runtime stage runs the server, so a binary that needed a shared library the
# SDK supplied would fail the probe there rather than in a consumer.
#
# FETCHCONTENT_SOURCE_DIR_LIBVFIO-USER is CMake's documented per-dependency
# override: FetchContent upper-cases the declared name (`libvfio-user`) and
# consults this variable before downloading, so a non-empty value makes it use
# that tree and fetch nothing. The hyphen is legal in a CMake variable name.
# Empty is exactly equivalent to not passing the flag, which is what keeps the
# default path byte-identical to what it was before this hook existed.
RUN --mount=type=cache,target=/root/.cache/ccache,sharing=locked \
    cmake \
    -B /build/rocm-systems/build \
    -G Ninja \
    -S /build/rocm-systems/emulation/rocjitsu \
    "-DCMAKE_C_COMPILER=${ROCM_PATH}/lib/llvm/bin/amdclang" \
    "-DCMAKE_CXX_COMPILER=${ROCM_PATH}/lib/llvm/bin/amdclang++" \
    -DCMAKE_C_COMPILER_LAUNCHER=ccache \
    -DCMAKE_CXX_COMPILER_LAUNCHER=ccache \
    -DCMAKE_BUILD_TYPE=Release \
    -DCMAKE_CXX_SCAN_FOR_MODULES=OFF \
    "-DCMAKE_CXX_FLAGS=-D_Static_assert=static_assert -Wno-error=unknown-warning-option -Wno-error=nested-anon-types" \
    "-DCMAKE_SHARED_LINKER_FLAGS=-static-libstdc++" \
    "-DCMAKE_EXE_LINKER_FLAGS=-static-libstdc++" \
    -DCMAKE_INSTALL_PREFIX=/usr/local \
    -DFETCHCONTENT_BASE_DIR=/tmp/deps \
    "-DFETCHCONTENT_SOURCE_DIR_LIBVFIO-USER=${LIBVFIO_USER_COMMIT:+/build/libvfio-user}" \
    -DROCJITSU_ENABLE_VFIO=ON \
    "-DRJ_LOG_GROUPS=${ROCJITSU_LOG_GROUPS}" \
    -DBUILD_TESTING=OFF && \
    cmake --build /build/rocm-systems/build \
          --parallel "$(nproc)" && \
    cmake --install /build/rocm-systems/build && \
    ldconfig

# Prove the override actually took, because every way it can fail is silent: an
# ignored variable, a misspelled name or a stale cache would all fall back to
# downloading v0.8 and produce a perfectly green build of the wrong library.
# Asserted against the CMakeCache -- what cmake resolved -- rather than against
# the flag we passed.
#
# `test ! -e` says FetchContent created no -src for THIS dependency; /tmp/deps
# itself exists either way, because json-c, googletest and flatbuffers land
# there too. The grep for the new symbol is the positive half: it is what the
# variant exists for, and it is absent from v0.8.
RUN set -eu; \
    if [ -n "${LIBVFIO_USER_COMMIT}" ]; then \
        grep -q 'FETCHCONTENT_SOURCE_DIR_LIBVFIO-USER:.*=/build/libvfio-user' \
            /build/rocm-systems/build/CMakeCache.txt; \
        test ! -e /tmp/deps/libvfio-user-src; \
        grep -q 'vfu_setup_host_doorbell_cb' \
            /build/libvfio-user/include/libvfio-user.h; \
        grep -q 'VFIO_USER_HOST_DOORBELL_FD' \
            /build/libvfio-user/include/vfio-user.h; \
    else \
        test -d /tmp/deps/libvfio-user-src; \
    fi

# rj-ip-discovery generates the ip_discovery.bin that amdgpu.discovery=2 reads
# instead of polling BAR registers; without it the driver stalls in
# gfx_v12_1_hw_init. run-vfio-guest.py is upstream's harness for booting a
# prepared guest against the vfio-user socket.
#
# Upstream builds rj-ip-discovery (CMakeLists.txt add_subdirectory) but ships
# no install() rule for it -- only rocjitsu_bin and rj_pretranslate -- so it
# has to come out of the build tree by hand. Located rather than hardcoded so
# a rearranged build layout fails here instead of silently shipping nothing.
RUN set -eux; \
    rj_ip_discovery=$(find /build/rocm-systems/build \
        -type f -name rj-ip-discovery -perm -u+x -print -quit); \
    test -n "${rj_ip_discovery}"; \
    install -m 0755 "${rj_ip_discovery}" /usr/local/bin/rj-ip-discovery; \
    install -m 0755 \
        /build/rocm-systems/emulation/rocjitsu/scripts/run-vfio-guest.py \
        /usr/local/bin/run-vfio-guest.py

# vfio_guest_firmware.py covers what the guest's own driver release does not.
# amdgpu parses GFX/SDMA/MES firmware headers during early init even in
# emulation mode, and develop's qemu-vfio.md hands that step to the operator:
# "use the firmware files from the same public driver release as the guest's
# amdgpu.ko". From amdgpu 31.60 that release exists -- amdgpu-dkms-firmware
# ships real gc_12_1_0 mec/mec_1/rlc/rlc_1/uni_mes and sdma_7_1_0, and
# amdgpu-dkms depends on it, so the guest gets them without being asked. Two
# files it does not ship are still opened: gc_12_1_0_imu.bin, which is
# AMDGPU_UCODE_REQUIRED under the amdgpu.fw_load_type=0 that doc prescribes,
# and ip_discovery.bin, which comes from rj-ip-discovery. That gap is the
# default output; --set full still emits the whole stub set for a guest on a
# release older than 31.60.
#
# The fixture builders are upstream's, vendored at 730bc62 rather than fetched.
# The file was deleted upstream, so fetching it means fetching from a commit on
# a branch that has already been deleted once and can be pruned at any time.
# Nothing upstream will restore it: develop has no executable firmware handling
# anywhere, so this is ours to own.
COPY ubuntu-rocm-rocjitsu/vfio-guest-firmware.py \
     /usr/local/bin/vfio_guest_firmware.py
RUN chmod 0755 /usr/local/bin/vfio_guest_firmware.py

# Acceptance test for the dynamic-scratch path, shipped beside the server
# because that is what a consumer has in hand when a dispatch never retires. It
# is a guest-side artefact -- there is no hipcc here and no GPU to run it on --
# so it is only staged: copy it into the guest and build it there. It was
# written against the local patch that first made this path work and is kept
# now that upstream carries its own: on a server that does not ask the runtime
# for scratch it hangs forever with no error, which is the whole reason it
# exists.
COPY ubuntu-rocm-rocjitsu/rocjitsu-scratch-repro.hip \
     /usr/local/share/rocjitsu/rocjitsu-scratch-repro.hip

# Upstream's install(DIRECTORY configs/) already placed the configs.
ENV ROCJITSU_CONFIG_DIR=/usr/local/share/rocjitsu/configs
ENV ROCJITSU_SOCKET_DIR=/run/rocjitsu
ENV ROCJITSU_CONFIG_PATH=${ROCJITSU_CONFIG_DIR}/${ROCJITSU_CONFIG}

# Give the served device a large BAR, by rewriting the only thing that decides
# it. The helper ships rather than being inlined because the same rewrite is
# what an operator needs to try a different window against a running stack, and
# because it is where the power-of-two and <= local_mem_size rules are stated
# once -- rocjitsu only warns about both and serves anyway, so a bad value
# reaches a guest as a BAR that silently does not map rather than as a failure.
#
# Only the config this image serves is touched, whichever ROCJITSU_CONFIG
# names -- the window is computed from that profile's own memory rather than
# from a constant, so repointing the var needs no edit here. The other profiles
# are deliberately left alone: gfx1250_mi455x.json is the only one upstream
# gives a vm.gpu.pci block at all, and the only one that can be served over
# vfio-user. Every other gfx target warns "has no IP discovery profile ... a
# guest driver would find nothing to attach to", and gfx1250_mi455x_kmd_4gpu
# -- the one other 120500 profile -- exits 1 unmodified, because it describes
# four GPUs and this transport presents one function. A BAR on any of them
# would size a window no guest can reach.
#
# Asserted after the fact, against the file, because every failure mode here is
# quiet: a renamed key would leave a JSON document that still parses, still
# serves, and still has a 256 MiB BAR.
#
# The readback tolerates an absent pci block, which is the common case now that
# the default is `keep`: gfx1250_mi455x.json is the only profile upstream gives
# one, so repointing ROCJITSU_CONFIG anywhere else leaves nothing to read and 0
# is what the schema means by it -- an implementation-chosen window of at most
# 256 MiB.
COPY ubuntu-rocm-rocjitsu/rocjitsu-vram-aperture.py \
     /usr/local/bin/rocjitsu_vram_aperture.py
RUN set -eu; \
    chmod 0755 /usr/local/bin/rocjitsu_vram_aperture.py; \
    python3 /usr/local/bin/rocjitsu_vram_aperture.py \
        --config "${ROCJITSU_CONFIG_PATH}" \
        --bytes "${ROCJITSU_VRAM_APERTURE_BYTES}"; \
    aperture=$(python3 -c \
        'import json,sys;print(json.load(open(sys.argv[1]))["vm"]["gpu"].get("pci",{}).get("vram_aperture_bytes",0))' \
        "${ROCJITSU_CONFIG_PATH}"); \
    if [ "${ROCJITSU_VRAM_APERTURE_BYTES}" = max ]; then \
        mem=$(python3 -c \
            'import json,sys;print(json.load(open(sys.argv[1]))["vm"]["gpu"]["device"]["local_mem_size"])' \
            "${ROCJITSU_CONFIG_PATH}"); \
        test "${aperture}" -le "${mem}"; \
        test "$((aperture * 2))" -gt "${mem}"; \
    fi; \
    echo "${aperture}" > /usr/local/share/rocjitsu-vram-aperture.txt

# The dependency tags are read out of the cmake that pins them rather than
# restated here, so a bump upstream cannot leave this metadata lying about what
# the vfio-user transport was built against.
#
# read_pin walks the whole FetchContent_Declare block and takes its GIT_TAG,
# rather than assuming the tag is on the line after the repository URL. The
# naive version printed the first word of whatever followed, so a comment
# between GIT_REPOSITORY and GIT_TAG -- which the doorbell branch adds -- made
# it emit "Rebased" and sail past the `test -n` below. Order-independent and
# comment-proof, and still empty for a dependency that is not there, which is
# what that test is for.
#
# That awk reads the *recipe*, not what was fetched, so on its own it would
# report v0.8 for a -sbates-fork build that actually linked the fork -- a green
# build whose own provenance lies. So it now names both: libvfio_user_upstream_tag
# is what the tree declares, libvfio_user_tag is what was really built, and
# libvfio_user_source says which of the two supplied it.
#
# local_patches reports what was applied here, patches_already_present what the
# pinned tree already carried, and patches.diffstat is generated from what git
# actually changed. Consumers read these to tell a patched build from an
# unpatched one at runtime -- which is exactly the confusion that once made a
# consumer pin a hand-built image -- so adding a patch must need no edit in the
# places that report them.
#
# The two lists together, not either alone, say what the tree contains: an
# empty local_patches on the -sbates-fork variant means its branch already had
# the fix, not that the image is unpatched in the sense a consumer cares about.
# patches.diffstat is empty in that case for the same reason.
#
# Read local_patches as "*this repo's* patches". It is not a claim about every
# byte compiled here: since 1fb2065f3, rocjitsu's own cmake patches
# libvfio-user during configure (see the note above). That patch is upstream's,
# applied by upstream's build, and so is no more a local patch than the GIT_TAG
# beside it.
RUN set -eu; \
    cmake_pins=/build/rocm-systems/emulation/rocjitsu/cmake/rj_libvfio_user.cmake; \
    read_pin() { awk -v url="$1" '/FetchContent_Declare\(/{inblk=1;tag="";hit=0;next} inblk{ if(index($0,url)) hit=1; if($1=="GIT_TAG") tag=$2; if($0 ~ /^[[:space:]]*\)/){ if(hit && tag!=""){print tag; exit} inblk=0 } }' "$2"; }; \
    libvfio_user_tag="$(read_pin libvfio-user.git "${cmake_pins}")"; \
    json_c_tag="$(read_pin json-c.git "${cmake_pins}")"; \
    test -n "${libvfio_user_tag}"; \
    test -n "${json_c_tag}"; \
    libvfio_user_upstream_tag="${libvfio_user_tag}"; \
    if [ -s /build/libvfio-user-commit.txt ]; then \
        libvfio_user_tag="$(cat /build/libvfio-user-commit.txt)"; \
    fi; \
    cp /build/rocjitsu-commit.txt /usr/local/share/rocjitsu-commit.txt; \
    mkdir -p /usr/local/share/rocjitsu; \
    cp /build/rocjitsu-local-patches.txt \
        /usr/local/share/rocjitsu/patches.diffstat; \
    patches_json="$(awk '{printf "%s\"%s\"", (NR>1 ? ", " : ""), $0}' \
        /build/rocjitsu-patch-list.txt)"; \
    skipped_json="$(awk '{printf "%s\"%s\"", (NR>1 ? ", " : ""), $0}' \
        /build/rocjitsu-skipped-list.txt)"; \
    printf '{\n\
  "rocjitsu_repo": "%s",\n\
  "rocjitsu_branch": "%s",\n\
  "rocjitsu_commit": "%s",\n\
  "local_patches": [%s],\n\
  "patches_already_present": [%s],\n\
  "patches_diffstat": "/usr/local/share/rocjitsu/patches.diffstat",\n\
  "libvfio_user_source": "%s",\n\
  "libvfio_user_upstream_tag": "%s",\n\
  "libvfio_user_tag": "%s",\n\
  "json_c_tag": "%s",\n\
  "compiler": "%s",\n\
  "rocm_sdk_version": "%s",\n\
  "vfio_enabled": true,\n\
  "vram_aperture_bytes": %s,\n\
  "log_groups": "%s",\n\
  "guest_tools": ["rj-ip-discovery", "run-vfio-guest.py", "vfio_guest_firmware.py"],\n\
  "firmware_sets": ["gap", "full"],\n\
  "firmware_min_amdgpu_release": "31.60",\n\
  "config_dir": "%s"\n\
}\n' \
        "${ROCJITSU_REPO}" \
        "${ROCJITSU_BRANCH}" \
        "$(cat /build/rocjitsu-commit.txt)" \
        "${patches_json}" \
        "${skipped_json}" \
        "$(cat /build/libvfio-user-source.txt)" \
        "${libvfio_user_upstream_tag}" \
        "${libvfio_user_tag}" \
        "${json_c_tag}" \
        "$(cat /opt/rocm-sdk/compiler-version.txt)" \
        "${ROCJITSU_ROCM_SDK_VERSION}" \
        "$(cat /usr/local/share/rocjitsu-vram-aperture.txt)" \
        "${ROCJITSU_LOG_GROUPS}" \
        "${ROCJITSU_CONFIG_DIR}" \
        > /usr/local/share/rocjitsu-build.json; \
    cat /usr/local/share/rocjitsu-build.json

# Three upstream behaviours are the difference between an image that serves a
# device and one a guest can boot and run kernels on. They replaced the local
# series this image used to carry. Assert them here, where the failure names
# what is missing, rather than as "Timeout waiting for VM flush ACK!" or a
# dispatch that never retires.
#
# Grepping source is crude, but these are behaviours with no runtime probe
# short of booting a guest, and each marker is the identifier the behaviour is
# implemented under rather than incidental text.
#
# This used to assert the spelling of two eventfd call sites as well. That was
# a GCC concern -- whether a discarded ::read/::write result was acknowledged
# in a form GCC accepts -- and it left with the compiler.
RUN set -eux; \
    src=/build/rocm-systems/emulation/rocjitsu; \
    vm=${src}/lib/rocjitsu/src/rocjitsu/vm/amdgpu; \
    cat /usr/local/share/rocjitsu/patches.diffstat; \
    grep -q 'kPageTableRootFlags' "${vm}/gpu_vm.cpp"; \
    grep -q 'RoutesAddressesOutsideTheGartApertureToVram' \
        "${src}/tests/pci/gpu_pci_device_test.cpp"; \
    grep -q 'request_dynamic_scratch' "${vm}/command_processor.cpp"

# The image proper. Same base as the build stage, so /usr/local can be taken
# whole: everything the build installed is there, and nothing else is.
#
# The probes below run here rather than in the build stage on purpose. This is
# the filesystem a consumer gets, with no SDK in it, so a server or tool that
# had picked up a runtime dependency on the SDK fails here and not in a guest.
# hadolint ignore=DL3006
FROM ${BASE_IMAGE}

ENV DEBIAN_FRONTEND=noninteractive

RUN --mount=type=cache,target=/var/cache/apt,sharing=locked \
    --mount=type=cache,target=/var/lib/apt/lists,sharing=locked \
    apt-get update && \
    apt-get install -y --no-install-recommends \
    python3

COPY --from=build /usr/local/ /usr/local/

ARG ROCJITSU_CONFIG=gfx1250_mi455x.json
ENV ROCJITSU_CONFIG_DIR=/usr/local/share/rocjitsu/configs
ENV ROCJITSU_SOCKET_DIR=/run/rocjitsu
ENV ROCJITSU_CONFIG_PATH=${ROCJITSU_CONFIG_DIR}/${ROCJITSU_CONFIG}

RUN ldconfig && mkdir -p "${ROCJITSU_SOCKET_DIR}"

# Prove the vfio-user front end reaches a usable device, not just that it linked.
# Only gfx_target_version 120500 has an IP discovery profile upstream
# (kGfx1250TargetVersion in vm/amdgpu/pci/gpu_pci_device_spec.cpp); any other
# config leaves the device unusable and rocjitsu exits 1.
# The verdict has to be latched inside the loop: libvfio-user unlinks the socket
# on teardown, so re-testing it after the shutdown would always fail.
#
# The log is also the only place the BAR window is adjudicated. rocjitsu
# accepts an aperture larger than the modelled memory, or one that is not a
# power of two, and serves anyway -- it says so once, as a warning, and that
# warning is the whole signal. So anything matching 'aperture' here fails the
# build; at a good value rocjitsu says nothing about it at all.
# hadolint ignore=DL3001
RUN rocjitsu --config "${ROCJITSU_CONFIG_PATH}" \
             --vfio-socket /tmp/probe.sock > /tmp/probe.log 2>&1 & \
    probe_pid=$!; \
    served=0; \
    i=0; \
    while [ "$i" -lt 150 ]; do \
        if [ -S /tmp/probe.sock ] && grep -q 'vfu: serving' /tmp/probe.log; then \
            served=1; \
            break; \
        fi; \
        if ! kill -0 "$probe_pid" 2>/dev/null; then \
            break; \
        fi; \
        i=$((i + 1)); \
        sleep 0.1; \
    done; \
    kill -TERM "$probe_pid" 2>/dev/null; \
    wait "$probe_pid"; \
    cat /tmp/probe.log; \
    if [ "$served" -ne 1 ]; then \
        echo "rocjitsu did not serve a vfio-user device" >&2; \
        exit 1; \
    fi; \
    if grep -q aperture /tmp/probe.log; then \
        echo "rocjitsu rejected the VRAM aperture; see the warning above" >&2; \
        exit 1; \
    fi; \
    rm -f /tmp/probe.log

# rj-ip-discovery is useless if it cannot produce its artefact, and a guest
# that gets an empty ip_discovery.bin hangs in hw_init rather than failing
# cleanly -- so prove it runs here, where the failure is legible.
# gfx1250 is asserted by name: it is the generation the served config models,
# and a rename upstream should break the build, not the guest.
# run-vfio-guest.py needs a kernel and initramfs it cannot have at build time,
# so --help is as far as it can be exercised -- enough to catch a Python the
# base image cannot import it under.
#
# The firmware generator is exercised the same way, in both sets. Each output
# is asserted against its own manifest rather than a list repeated here: a
# guest missing any one of these files fails in amdgpu's early init with a
# firmware load error, and the point of the manifest is that adding a file
# needs no edit in the places that check for it.
#
# What is asserted by name is what the manifest cannot state. gc_12_1_0_imu.bin
# has to be in the default set, because it is the one file no driver release
# ships and the whole reason the default set exists; the packaged names have to
# be absent from it, because writing a sentinel stub over real microcode is
# strictly worse than not writing it. The aliases have to carry their source's
# bytes. And a config this generator has no firmware for has to be refused
# rather than served gfx1250 stubs under a different GPU's name.
#
# --generation is the path the ernic-rocjitsu guest build takes, where no
# rocjitsu config exists to read. It has to produce the same bytes the config
# path does and be refused on the same unsupported generations: nothing
# downstream of it can tell the two apart.
RUN set -eux; \
    rj-ip-discovery gfx1250 /tmp/ip_discovery.bin; \
    test -s /tmp/ip_discovery.bin; \
    run-vfio-guest.py --help > /dev/null; \
    for fwset in gap full; do \
        out=/tmp/fw-${fwset}; \
        python3 /usr/local/bin/vfio_guest_firmware.py --set "${fwset}" --output "${out}"; \
        listed=$(python3 -c \
            'import json,sys;print("\n".join(json.load(open(sys.argv[1]))["files"]))' \
            "${out}/manifest.json"); \
        for fw in ${listed}; do test -s "${out}/${fw}"; done; \
        test "$(ls "${out}" | grep -v '^manifest\.json$' | sort)" \
           = "$(printf '%s\n' ${listed} | sort)"; \
        test -s "${out}/gc_12_1_0_imu.bin"; \
        test -s "${out}/ip_discovery.bin"; \
    done; \
    test ! -e /tmp/fw-gap/gc_12_1_0_uni_mes.bin; \
    test ! -e /tmp/fw-gap/sdma_7_1_0.bin; \
    cmp /tmp/fw-full/gc_12_1_0_mes.bin /tmp/fw-full/gc_12_1_0_uni_mes.bin; \
    cmp /tmp/fw-full/gc_12_1_0_mes1.bin /tmp/fw-full/gc_12_1_0_uni_mes.bin; \
    cmp /tmp/fw-full/gc_12_1_0_mec_1.bin /tmp/fw-full/gc_12_1_0_mec.bin; \
    cmp /tmp/fw-full/gc_12_1_0_rlc.bin /tmp/fw-full/gc_12_1_0_rlc_1.bin; \
    ! python3 /usr/local/bin/vfio_guest_firmware.py \
        --config gfx950_mi355x.json --output /tmp/fw-unsupported; \
    test ! -e /tmp/fw-unsupported; \
    python3 /usr/local/bin/vfio_guest_firmware.py \
        --generation gfx1250 --no-ip-discovery --output /tmp/fw-gen; \
    cmp /tmp/fw-gen/gc_12_1_0_imu.bin /tmp/fw-gap/gc_12_1_0_imu.bin; \
    cmp /tmp/fw-gen/gc_12_1_0_mes.bin /tmp/fw-gap/gc_12_1_0_mes.bin; \
    cmp /tmp/fw-gen/gc_12_1_0_mes1.bin /tmp/fw-gap/gc_12_1_0_mes1.bin; \
    test ! -e /tmp/fw-gen/ip_discovery.bin; \
    test "$(python3 -c \
        'import json,sys;print(json.load(open(sys.argv[1]))["gfx_target_version"])' \
        /tmp/fw-gen/manifest.json)" = "$(python3 -c \
        'import json,sys;print(json.load(open(sys.argv[1]))["gfx_target_version"])' \
        /tmp/fw-gap/manifest.json)"; \
    ! python3 /usr/local/bin/vfio_guest_firmware.py \
        --generation gfx950 --no-ip-discovery --output /tmp/fw-unsupported-gen; \
    test ! -e /tmp/fw-unsupported-gen; \
    rm -rf /tmp/ip_discovery.bin /tmp/fw-gap /tmp/fw-full /tmp/fw-gen

ENV PATH=/usr/local/bin:${PATH}

# sh -c so ROCJITSU_CONFIG_PATH expands; exec so rocjitsu still ends up as PID 1
# and libvfio-user gets the SIGTERM that unlinks its socket on teardown.
CMD ["sh", "-c", \
     "exec rocjitsu --config \"${ROCJITSU_CONFIG_PATH}\" \
      --vfio-socket \"${ROCJITSU_SOCKET_DIR}/rocjitsu.sock\""]

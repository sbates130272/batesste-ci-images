# Brian Kocoloski's vfu-doorbell servers from rocm-xio, ready to run: the
# ringee and the ringer, built into the same libvfio-user image they run in, so
# a vfio-user stack pulls this instead of building the binary on the host.
#
# This is the Docker Hub half of a container that already exists: rocm-xio's
# own .github/workflows/vfu-doorbell-image.yml publishes it to
# ghcr.io/rocm/rocm-xio-vfu-doorbell, tagged by commit and by branch. The two
# differ in more than the registry -- that one tracks a branch head and names
# the base image by a literal tag inside its Dockerfile, while this one pins a
# commit in images.yml, carries the libvfio-user pin in its own tag, and is
# fingerprinted against this repo's source like every other image here. Treat
# ghcr as upstream's build and this as the one the qemu-tool xio stack pins.
#
# It layers on the default ubuntu-libvfio-user, which is upstream libvfio-user,
# and that decides which of the ringer's two write paths the image has. The
# ringer's `mmio` mode calls vfu_mmio_write(), which exists only in the
# sbates130272 fork this repo stopped building on 2026-12-08; rocm-xio's
# CMakeLists compiles that mode out when the symbol is missing. What is left is
# `sgl` mode -- vfu_addr_to_sgl() + vfu_sgl_write(), both upstream API -- which
# reaches an address that is in the ringer's DMA table. A peer device's BAR is
# in that table when QEMU announces it, which is what x-peer-mmio on the
# peer-mmio QEMU image does. So this image pairs with that QEMU, and a ring has
# to ask for the mode by name: `--ringer vfu-doorbell,sgl`. `mmio` is still
# vfu-ring's default and will fail against this image.
#
# The configure step below asserts that this is the build it got, in both
# directions, and vfu-doorbell-build.json records it.
ARG BASE_IMAGE=docker.io/sbates130272/batesste-ci-images-ubuntu-libvfio-user:latest
# hadolint ignore=DL3006
FROM ${BASE_IMAGE} AS build

ENV DEBIAN_FRONTEND=noninteractive

ARG ROCM_XIO_REPO=https://github.com/ROCm/rocm-xio.git
ARG ROCM_XIO_BRANCH=feat/vfu-doorbell
ARG ROCM_XIO_COMMIT

# The pin carries no default on purpose -- images.yml is the only place a pin
# is written. See "Why the Dockerfiles have no pin defaults" in the README. An
# undefaulted ARG is empty rather than an error, so this asserts.
RUN : "${ROCM_XIO_COMMIT:?set from images.yml by ci-images-tool.py; pass --build-arg ROCM_XIO_COMMIT=... for a bare docker build}"

ARG CACHE_BUST=
RUN echo "Cache bust: ${CACHE_BUST:-none}" > /tmp/vfu_doorbell_cache_bust.txt

# The whole repository, not a sparse checkout of tools/vfu-doorbell: the
# CMakeLists reaches up to kernel/vfu-dma for the ioctl header vfu-ring shares
# with the kernel module, so a checkout of the tool alone does not configure.
RUN git clone --branch "${ROCM_XIO_BRANCH}" "${ROCM_XIO_REPO}" /src && \
    git -C /src checkout "${ROCM_XIO_COMMIT}" && \
    git -C /src rev-parse HEAD > /build-rev.txt

# Only the server target. vfu-ring is the guest-side tool: it is built in the
# guest, against the guest's kernel headers, and has no business in this image.
#
# The grep is the point of this step as much as the build is. CMake's
# check_symbol_exists() for vfu_mmio_write is a *message*, not an error, so
# which write paths the binary has is decided silently by what the base image
# happens to contain. This image is meant to be the upstream-libvfio-user
# build, with `sgl` mode only, so the message has to be there: a base that does
# have vfu_mmio_write() is a different image from the one the tag, the README
# and vfu-doorbell-build.json describe. It cannot be replaced by asserting the
# base image's name, which says nothing about what is in it.
#
# Redirected to a file and cat'd back rather than piped through `tee`: a pipe
# reports the *last* stage's status, so a cmake that failed to configure at all
# would be masked by tee succeeding. (The build would still fail at the next
# step, just further from the cause.)
RUN cmake -S /src/tools/vfu-doorbell -B /build-vfu \
        -DCMAKE_BUILD_TYPE=Release \
        -DCMAKE_C_FLAGS=-fno-omit-frame-pointer \
        > /tmp/cmake-configure.log 2>&1 || \
        { cat /tmp/cmake-configure.log >&2; exit 1; }; \
    cat /tmp/cmake-configure.log; \
    if ! grep -q "no vfu_mmio_write" /tmp/cmake-configure.log; then \
        echo "ERROR: the base image's libvfio-user has vfu_mmio_write(), so" \
             "this is not upstream libvfio-user and the ringer was built with" \
             "an mmio mode this image does not advertise. Build on the default" \
             "ubuntu-libvfio-user." >&2; \
        exit 1; \
    fi && \
    cmake --build /build-vfu --target vfu-doorbell -j"$(nproc)" && \
    test -x /build-vfu/vfu-doorbell

# hadolint ignore=DL3006
FROM ${BASE_IMAGE}

ARG ROCM_XIO_REPO=https://github.com/ROCm/rocm-xio.git
ARG ROCM_XIO_BRANCH=feat/vfu-doorbell
ARG ROCM_XIO_COMMIT

COPY --from=build /build-vfu/vfu-doorbell /opt/vfu/vfu-doorbell
COPY --from=build /build-rev.txt /usr/local/share/rocm-xio-commit.txt

# /opt/vfu is the path rocm-xio's own image uses and the one its documentation
# names, so it is kept; the symlink is so a caller can say `vfu-doorbell`
# without knowing that.
RUN ln -sf /opt/vfu/vfu-doorbell /usr/local/bin/vfu-doorbell && \
    printf '{\n\
  "rocm_xio_repo": "%s",\n\
  "rocm_xio_branch": "%s",\n\
  "rocm_xio_commit": "%s",\n\
  "libvfio_user_commit": "%s",\n\
  "mmio_write_path": false,\n\
  "ringer_modes": ["sgl"],\n\
  "binary": "/opt/vfu/vfu-doorbell"\n\
}\n' \
        "${ROCM_XIO_REPO}" \
        "${ROCM_XIO_BRANCH}" \
        "$(cat /usr/local/share/rocm-xio-commit.txt)" \
        "$(cat /usr/local/share/libvfio-user-commit.txt)" \
        > /usr/local/share/vfu-doorbell-build.json

# The two checks rocm-xio's own workflow runs, for the same reason it runs
# them: a binary that linked at build time can still fail to start in the image
# it ships in, and `ldd` naming a missing library is how that shows up before a
# stack discovers it.
RUN vfu-doorbell --help 2>&1 | grep -q -- '--role' || \
        { echo "ERROR: vfu-doorbell did not print its usage" >&2; exit 1; } && \
    if ldd /opt/vfu/vfu-doorbell | grep -q "not found"; then \
        echo "ERROR: a shared library is missing from the image" >&2; \
        ldd /opt/vfu/vfu-doorbell >&2; \
        exit 1; \
    fi

# No ENTRYPOINT: this image holds two servers behind one binary, chosen with
# --role, and a stack runs it with a socket path it decides. Overriding the
# base image's CMD would only hide that.
CMD ["cat", "/usr/local/share/vfu-doorbell-build.json"]

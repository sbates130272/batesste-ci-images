# syntax=docker/dockerfile:1-labs
#
# The QEMU builder/runner toolchain: QEMU with libvfio-user and slirp, the
# qemu-tool CLI, ansible-core, the Docker CLI and oras.  It carries no guest
# image -- qemu-minimal bakes and publishes the rocm-golden guest, in this
# image -- so /output ships empty and a guest is supplied at run time.  The
# guest is published as a bare OCI artifact, so no container runtime is needed
# to fetch it:
#
#   REPO=ghcr.io/sbates130272/qemu-tool-qcow-images
#   mkdir vm && cd vm
#   oras pull "$REPO:rocm-golden-latest" && zstd -d --long=27 --rm ./*.qcow2.zst
#   # vm-info.json and the SSH keypair ride in a referrer, not in the artifact:
#   oras pull "$REPO@$(oras discover --format json "$REPO:rocm-golden-latest" \
#       | jq -r '.referrers[0].digest')" && chmod 600 id_rsa
#   docker run -v "$PWD:/output" ...   # rw: QEMU opens the disk rw
#
# entrypoint.sh also accepts a guest under /build/qemu-minimal/images.

# libvfio-user is already built and installed under /usr/local by the base
# image, which pins the same SHA this image used to build for itself.
ARG BASE_IMAGE=docker.io/sbates130272/batesste-ci-images-ubuntu-libvfio-user:latest
# hadolint ignore=DL3006
FROM ${BASE_IMAGE} AS base

# Avoid interactive prompts during package installation
ENV DEBIAN_FRONTEND=noninteractive

# Install build dependencies for QEMU beyond those in the base image
RUN --mount=type=cache,target=/var/cache/apt,sharing=locked \
    --mount=type=cache,target=/var/lib/apt/lists,sharing=locked \
    apt-get update && \
    apt-get install -y --no-install-recommends \
    jq \
    python3 \
    python3-venv \
    libpixman-1-dev \
    libslirp-dev

# Accept QEMU tags or commit SHAs
ARG QEMU_REPO=https://gitlab.com/qemu-project/qemu.git
ARG QEMU_COMMIT

# The pin(s) above carry no default on purpose -- images.yml is the only place
# a pin is written. See "Why the Dockerfiles have no pin defaults" in the
# README. An undefaulted ARG is empty rather than an error, so this asserts.
RUN : "${QEMU_COMMIT:?set from images.yml by ci-images-tool.py; pass --build-arg QEMU_COMMIT=... for a bare docker build}"

# The qemu-minimal checkout the qemu-tool CLI is installed from.
ARG QEMU_MINIMAL_REPO=
ARG QEMU_MINIMAL_COMMIT=
ARG CACHE_BUST=

WORKDIR /build

# Clone QEMU: shallow clone for tags, treeless for SHAs
RUN if echo "${QEMU_COMMIT}" | \
        grep -qE '^[0-9a-f]{7,40}$'; then \
        git clone --filter=blob:none \
            "${QEMU_REPO}" \
            /build/qemu && \
        cd /build/qemu && \
        git checkout "${QEMU_COMMIT}"; \
    else \
        git clone --depth 1 \
            --branch "${QEMU_COMMIT}" \
            "${QEMU_REPO}" \
            /build/qemu; \
    fi && \
    cd /build/qemu && \
    git rev-parse HEAD > /build/qemu-commit.txt

# Build QEMU with slirp networking support
WORKDIR /build/qemu
# --cc/--cxx rather than PATH=/usr/lib/ccache: QEMU's configure records the
# compiler it was handed into the generated ninja files, and a bare "gcc" there
# resolves without ccache when the build re-execs.
RUN --mount=type=cache,target=/root/.cache/ccache,sharing=locked \
    ./configure --target-list=x86_64-softmmu \
                --enable-slirp \
                --cc="ccache gcc" \
                --cxx="ccache g++" \
                --prefix=/opt/qemu && \
    make -j"$(nproc)" && \
    make install && \
    rm -rf /build/qemu

# Install cloud-init utilities for VM creation
RUN --mount=type=cache,target=/var/cache/apt,sharing=locked \
    --mount=type=cache,target=/var/lib/apt/lists,sharing=locked \
    apt-get update && \
    apt-get install -y --no-install-recommends \
    cloud-image-utils \
    qemu-utils \
    wget \
    openssh-client

# Docker CLI (no daemon): jobs running *inside* this image drive the host's
# daemon over a bind-mounted /var/run/docker.sock -- `docker pull` for the CI
# images they need, and `docker compose up` via `qemu-tool compose` to bring up
# the vfio-user stacks. Ubuntu's docker.io package would pull in the engine, so
# take the CLI-only packages from Docker's own repository instead.
# apt reads an ASCII-armoured key directly from a .asc, so there is no need to
# pull gnupg in just to dearmor it.
#
# This block was removed in c7ebf98 and restored here. The removal measured the
# cost correctly -- 149 MB of a 1.5 GB image -- and checked the right things,
# but checked them all in *this* repository: `qemu-tool compose` is invoked
# nowhere here, every buildx call in .github/workflows runs on the runner
# rather than in this image, and nothing here bind-mounts the socket. All true,
# and all irrelevant to how the image is actually used, because the consumers
# are in other repositories. They use it as a GitHub Actions *container*, where
# the lanes pull images and run compose stacks from inside it, and they broke
# on `docker: not found` the moment qemu11.1.3-vfu.5b9c722 shipped.
#
# So the 149 MB stays. A published image's contract is what its consumers run,
# not what this repository happens to exercise, and that cannot be established
# by grepping this tree -- which is the whole lesson of the removal.
RUN --mount=type=cache,target=/var/cache/apt,sharing=locked \
    --mount=type=cache,target=/var/lib/apt/lists,sharing=locked \
    . /etc/os-release && \
    install -m 0755 -d /etc/apt/keyrings && \
    curl -fsSL -o /etc/apt/keyrings/docker.asc \
        https://download.docker.com/linux/ubuntu/gpg && \
    chmod a+r /etc/apt/keyrings/docker.asc && \
    printf 'Types: deb\nURIs: https://download.docker.com/linux/ubuntu\nSuites: %s\nComponents: stable\nArchitectures: amd64\nSigned-By: /etc/apt/keyrings/docker.asc\n' \
        "${VERSION_CODENAME}" > /etc/apt/sources.list.d/docker.sources && \
    apt-get update && \
    apt-get install -y --no-install-recommends \
        docker-ce-cli \
        docker-buildx-plugin \
        docker-compose-plugin && \
    docker --version && \
    docker compose version

# oras and zstd: guest disks are published as bare OCI artifacts, and this is
# the image that consumes them.  Without these a consuming CI job installs both
# on every run, on the critical path, before it can fetch a guest.
#
# zstd comes from the archive; oras does not ship in Ubuntu, so take the
# upstream static binary.  amd64 only, matching the rest of this image, and the
# checksum is pinned alongside the version -- bump both together.
ARG ORAS_VERSION=1.3.4
ARG ORAS_SHA256=f27adb935022d94df8dc77719c322dda592c78a0d57a6f7dcdd8d900b248c454
RUN --mount=type=cache,target=/var/cache/apt,sharing=locked \
    --mount=type=cache,target=/var/lib/apt/lists,sharing=locked \
    apt-get update && \
    apt-get install -y --no-install-recommends zstd && \
    curl -fsSL -o /tmp/oras.tar.gz \
        "https://github.com/oras-project/oras/releases/download/v${ORAS_VERSION}/oras_${ORAS_VERSION}_linux_amd64.tar.gz" && \
    echo "${ORAS_SHA256}  /tmp/oras.tar.gz" | sha256sum -c - && \
    tar -xzf /tmp/oras.tar.gz -C /usr/local/bin oras && \
    rm -f /tmp/oras.tar.gz && \
    oras version && \
    zstd --version

# Python packaging tooling. setuptools is no longer implicit on 3.12, and pipx
# installs CLI tools without hand-rolling a venv for each one.
# pipx defaults to ~/.local/bin, which is not on PATH here, so point it at
# /usr/local/bin instead: "pipx install <tool>" then just works, at build
# time and at run time.
# python3-pip is here because pipx does not depend on it and the venv's pip is
# not on PATH as pip3, so every qemu-minimal VM job was doing its own apt-get
# update and install to get it.  --no-install-recommends is load-bearing rather
# than tidying: python3-pip recommends python3-dev, which drags in
# libexpat1-dev and so forces a system expat upgrade -- the fetch that has been
# 404ing against one of the security.ubuntu.com mirrors.  Nothing here compiles
# a wheel, so none of that is wanted.
ENV PIPX_HOME=/opt/pipx \
    PIPX_BIN_DIR=/usr/local/bin \
    PIPX_MAN_DIR=/usr/local/share/man
RUN --mount=type=cache,target=/var/cache/apt,sharing=locked \
    --mount=type=cache,target=/var/lib/apt/lists,sharing=locked \
    apt-get update -qq && \
    apt-get install -y -qq --no-install-recommends \
    pipx \
    python3-pip \
    python3-setuptools && \
    pip3 --version

# Ansible provisions guest images beyond what cloud-init can express (source
# builds, git checkouts, systemd units).  qemu-tool's --ansible-playbook needs
# both ansible-playbook and ansible-galaxy on PATH; PIPX_BIN_DIR above puts
# them there.  qemu-minimal's lanes run their guest bakes in this image.
#
# Nothing in *this* repository runs ansible. It is here for consumers, the
# same way the Docker CLI below is, so the version that matters is the one
# qemu-minimal's playbooks want rather than whatever is newest. qemu-minimal
# pins no version; the only version-sensitive note in its
# ansible/requirements.yml is that a deprecated top-level-fact fallback "stops
# working at ansible-core 2.24", and it already moved off that in
# ansible-dotfiles 3.3.1. So 2.22 is clear, and 2.24 is the next thing to
# check rather than a number to chase.
#
# 2.22.0 requires a Python 3.13+ control node, so this bump is only possible
# on 26.04 -- it could not have been installed on noble's 3.12. That is the
# dependency between this and the base move, and it is the whole reason the
# two land together.
ARG ANSIBLE_CORE_VERSION=2.22.0
RUN pipx install "ansible-core==${ANSIBLE_CORE_VERSION}" && \
    ansible-playbook --version && \
    ansible-galaxy --version

# uv and uvx, for qemu-minimal, whose workflows run in this image and, from
# 4.0.0, install qemu-tool in it with `uv tool install`. It is here so a job
# does not fetch it with `curl | sh` or `pip install uv` at run time, which is
# an unpinned download on every job. Those workflows count on the binary and on
# UV_TOOL_DIR and UV_TOOL_BIN_DIR below: all three are part of what this image
# publishes, as the Docker CLI is.
#
# The upstream static binaries, pinned by version and checksum in images.yml
# the way oras is pinned above -- bump both together. They go in
# /usr/local/bin, 0755, because a job starts as root and then runs commands as
# uid 1000 through setpriv, and that uid has no passwd entry and no home here.
#
# The environment makes uv use this image's Python and nothing else: it would
# otherwise download a managed interpreter the first time a tool wanted a
# version the image does not have, which is the same unpinned job-time fetch
# by another route. UV_TOOL_DIR and UV_TOOL_BIN_DIR are to uv what PIPX_HOME
# and PIPX_BIN_DIR above are to pipx, so `uv tool install <tool>` lands on
# PATH without a job having to say where.
#
# pipx stays, and ansible stays on it: qemu-minimal removes its uses first.
ARG UV_VERSION
ARG UV_SHA256
RUN : "${UV_VERSION:?set from images.yml by ci-images-tool.py; pass --build-arg UV_VERSION=... for a bare docker build}" \
      "${UV_SHA256:?set from images.yml by ci-images-tool.py; pass --build-arg UV_SHA256=... for a bare docker build}"
ENV UV_PYTHON_DOWNLOADS=never \
    UV_PYTHON_PREFERENCE=only-system \
    UV_TOOL_DIR=/opt/uv-tools \
    UV_TOOL_BIN_DIR=/usr/local/bin
RUN curl -fsSL -o /tmp/uv.tar.gz \
        "https://github.com/astral-sh/uv/releases/download/${UV_VERSION}/uv-x86_64-unknown-linux-gnu.tar.gz" && \
    echo "${UV_SHA256}  /tmp/uv.tar.gz" | sha256sum -c - && \
    tar -xzf /tmp/uv.tar.gz -C /usr/local/bin --strip-components=1 \
        uv-x86_64-unknown-linux-gnu/uv uv-x86_64-unknown-linux-gnu/uvx && \
    chown root:root /usr/local/bin/uv /usr/local/bin/uvx && \
    chmod 0755 /usr/local/bin/uv /usr/local/bin/uvx && \
    rm -f /tmp/uv.tar.gz && \
    test "$(uv --version | cut -d' ' -f2)" = "${UV_VERSION}" && \
    uvx --version

# What qemu-minimal asked to be true, asserted here so a uv bump that changes
# any of it fails the build rather than a lane. The interpreter uv finds has to
# be the image's own, with none downloaded; and uv has to start as the uid the
# jobs drop to, which has no home, so HOME is unset for that half on purpose.
RUN set -eu; \
    uv python list --only-installed > /tmp/uv-pythons.txt; \
    cat /tmp/uv-pythons.txt; \
    grep -q '/usr/bin/python3' /tmp/uv-pythons.txt; \
    if grep -q '/uv/python/' /tmp/uv-pythons.txt; then \
        echo "ERROR: uv lists a managed Python it downloaded" >&2; exit 1; \
    fi; \
    env -u HOME setpriv --reuid 1000 --regid 1000 --clear-groups uv --version; \
    rm -f /tmp/uv-pythons.txt

# The mount point a guest payload is supplied at.  Empty in the image: nothing
# here generates one, and entrypoint.sh errors clearly when nothing is mounted.
RUN mkdir -p /output

# Clone qemu-minimal if repo is provided (separate
# layer so it caches independently of the QEMU build)
WORKDIR /build
RUN set -eux; \
    if [ -z "${QEMU_MINIMAL_REPO}" ]; then \
        echo "QEMU_MINIMAL_REPO not set, skipping"; \
    else \
        git clone "${QEMU_MINIMAL_REPO}" \
            /build/qemu-minimal && \
        cd /build/qemu-minimal && \
        if [ -n "${QEMU_MINIMAL_COMMIT}" ]; then \
            git checkout \
                "${QEMU_MINIMAL_COMMIT}"; \
        fi && \
        git rev-parse HEAD \
            > /build/qemu-minimal-commit.txt; \
    fi

# Install the qemu-tool CLI from the qemu-minimal
# checkout.  Guest builds and boots go through its
# "gen-vm" and "run-vm" subcommands; the standalone
# bash scripts of those names are obsolete and are
# being removed upstream, so nothing may call them.
#
# The checkout is deleted afterwards.  A consumer that wants the ansible/
# tree, which the wheel does not carry, clones its own, and `git clone` refuses
# a non-empty target.  It also frees /build/qemu-minimal/images for the runtime
# guest mount entrypoint.sh accepts.
RUN set -eux; \
    if [ -d /build/qemu-minimal/qemu ]; then \
        python3 -m venv /opt/qemu-tool; \
        /opt/qemu-tool/bin/pip install --no-cache-dir \
            /build/qemu-minimal/qemu; \
        ln -sf /opt/qemu-tool/bin/qemu-tool \
            /usr/local/bin/qemu-tool; \
        qemu-tool --version; \
    fi; \
    rm -rf /build/qemu-minimal

FROM base AS final

# Copy scripts
COPY ubuntu-qemu-libvfio-user/entrypoint.sh /build/entrypoint.sh
RUN chmod +x /build/entrypoint.sh

# Set default environment variables
ENV USERNAME=batesste
ENV QEMU_PATH=/opt/qemu/bin/
ENV PATH=/opt/qemu/bin:${PATH}
ENV SSH_PORT=2222
ENV VCPUS=2
ENV VMEM=4096

# Disable unattended-upgrades to prevent apt lock conflicts.
# Must run after all other apt-get install steps so nothing
# pulls the package back in as a dependency.
RUN --mount=type=cache,target=/var/cache/apt,sharing=locked \
    --mount=type=cache,target=/var/lib/apt/lists,sharing=locked \
    apt-get update && \
    apt-get remove -y --purge \
      unattended-upgrades || true && \
    echo 'APT::Periodic::Update-Package-Lists "0";' \
      > /etc/apt/apt.conf.d/20auto-upgrades && \
    echo 'APT::Periodic::Download-Upgradeable-Packages "0";' \
      >> /etc/apt/apt.conf.d/20auto-upgrades && \
    echo 'APT::Periodic::AutocleanInterval "0";' \
      >> /etc/apt/apt.conf.d/20auto-upgrades && \
    echo 'APT::Periodic::Unattended-Upgrade "0";' \
      >> /etc/apt/apt.conf.d/20auto-upgrades

ENTRYPOINT ["/build/entrypoint.sh"]

#!/usr/bin/env bash
# Checks upstream versions of pinned dependencies and updates images.yml, the
# matching Dockerfile ARG fallbacks and the README's generated shields. Exits 0
# with no changes if everything is already current; exits 0 with modified files
# if updates were applied.
# Intended to be called by .github/workflows/batesste-ci-images-version-scrub.yml
# and locally.
#
# images.yml is the single source of truth for pins, so the current value is
# read back through the tool rather than grepped out of Python constants. The
# Dockerfile ARG defaults are only the standalone-`docker build` fallback, but
# they are kept in step so the two never disagree.
#
# Variant pins are deliberately excluded: a variant exists precisely to sit at
# a ref of its own, so bumping it to branch HEAD would defeat it.
#
# Requirements: curl, jq, python3 (for the tool)

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TOOL="$REPO_ROOT/ci-images-tool.py"
IMAGES_YML="$REPO_ROOT/images.yml"

changed=0

# Read a pin the way every other consumer does, with the environment ignored:
# a stray .env must not make the scrub think the checked-in pin is something
# it is not, and then rewrite the wrong literal.
current_pin() {
    local target="$1" var="$2"
    "$TOOL" config "$target" --get "$var" --env-file /dev/null
}

# GitHub's API, with auth only when we actually have a token. An empty
# `Authorization: Bearer` header is rejected outright (401), so the header has
# to be absent rather than empty when GITHUB_TOKEN is unset -- the anonymous
# rate limit is ample for the handful of calls below. Note that a classic PAT
# is worse than none for the ROCm org, which 403s them; CI's Actions token is
# an App token and is fine.
gh_curl() {
    if [[ -n "${GITHUB_TOKEN:-}" ]]; then
        curl -fsSL -H "Authorization: Bearer ${GITHUB_TOKEN}" "$@"
    else
        curl -fsSL "$@"
    fi
}

# Abort if a fetched value is empty or null — better to skip than corrupt.
check_nonempty() {
    local val="$1" label="$2"
    if [[ -z "$val" || "$val" == "null" ]]; then
        echo "  WARNING: could not fetch $label (got: '$val'), skipping."
        return 1
    fi
    return 0
}

# Replace a literal in images.yml everywhere *except* inside a `variants:`
# block. Image keys sit at two spaces and their fields at four, so a variants
# block runs from its own line until the next line indented four spaces or
# less.
replace_in_yaml() {
    local old="$1" new="$2"
    if ! grep -qF "$old" "$IMAGES_YML"; then
        echo "  WARNING: images.yml does not contain $old" \
             "— it is pinned to something else and is no longer tracked."
        return
    fi
    local tmp
    tmp="$(mktemp)"
    awk -v old="$old" -v new="$new" '
        /^    variants:[[:space:]]*$/ { in_variants = 1; print; next }
        in_variants && /^[[:space:]]*$/ { print; next }
        in_variants && !/^     / { in_variants = 0 }
        {
            if (!in_variants) gsub(old, new)
            print
        }
    ' "$IMAGES_YML" > "$tmp"
    if cmp -s "$tmp" "$IMAGES_YML"; then
        rm -f "$tmp"
        echo "  WARNING: $old appears only inside a variants: block" \
             "— leaving it pinned."
        return
    fi
    mv "$tmp" "$IMAGES_YML"
    echo "  updated images.yml: $old -> $new"
    changed=1
}

# Rewrite a specific `key: "value"` var in images.yml. The commit pins above go
# through replace_in_yaml, which is safe because a 40-char SHA cannot collide
# with anything else in the file; a short version string like "10.0" very much
# can, so target it by key instead of replacing the literal everywhere.
replace_yaml_var() {
    local key="$1" new="$2" old="$3"
    local tmp
    tmp="$(mktemp)"
    awk -v key="$key" -v new="$new" '
        /^    variants:[[:space:]]*$/ { in_variants = 1; print; next }
        in_variants && /^[[:space:]]*$/ { print; next }
        in_variants && !/^     / { in_variants = 0 }
        !in_variants && !done && $0 ~ "^( +)" key ": " {
            match($0, /^ +/)
            printf "%s%s: \"%s\"\n", substr($0, 1, RLENGTH), key, new
            done = 1
            next
        }
        { print }
    ' "$IMAGES_YML" > "$tmp"
    if cmp -s "$tmp" "$IMAGES_YML"; then
        rm -f "$tmp"
        echo "  WARNING: could not rewrite $key in images.yml — leaving it alone."
        return
    fi
    mv "$tmp" "$IMAGES_YML"
    echo "  updated images.yml: $key $old -> $new"
    changed=1
}

# A literal string in a file that is not images.yml.
#
# There used to be a replace_arg_default() beside this, and a dozen calls to
# both, keeping every Dockerfile `ARG NAME=<pin>` default in step with
# images.yml. The Dockerfiles carry no pin defaults any more -- see "Why the
# Dockerfiles have no pin defaults" in the README -- so there is nothing left
# to keep in step and both the helper and its callers are gone. What remains
# is this, for the one case that is a literal rather than a pin: the
# cuda-keyring .deb filename, which appears inside a RUN.
replace_in_files() {
    local old="$1"
    local new="$2"
    shift 2
    for f in "$@"; do
        if grep -qF "$old" "$f"; then
            sed -i "s|${old}|${new}|g" "$f"
            echo "  updated $(basename "$f"): $old -> $new"
            changed=1
        else
            # A listed file that lacks the current value has drifted off the
            # scrub: the literal replace will never match it again. Silence
            # here is how ernic's Dockerfile and env.example went stale.
            echo "  WARNING: $(basename "$f") does not contain $old" \
                 "— it is pinned to something else and is no longer tracked."
        fi
    done
}

echo "==> Fetching latest QEMU release tag..."
# Use the tags API sorted by version; releases API can return empty for QEMU.
QEMU_LATEST=$(curl -fsSL \
    "https://gitlab.com/api/v4/projects/qemu-project%2Fqemu/repository/tags?per_page=20&order_by=version&sort=desc" \
    | jq -r '[.[] | select(.name | test("^v[0-9]+\\.[0-9]+\\.[0-9]+$"))] | .[0].name')
QEMU_CURRENT=$(current_pin ubuntu-qemu-libvfio-user qemu_commit)
echo "    current: $QEMU_CURRENT  latest: $QEMU_LATEST"
if check_nonempty "$QEMU_LATEST" "QEMU tag" && [[ "$QEMU_CURRENT" != "$QEMU_LATEST" ]]; then
    replace_in_yaml "$QEMU_CURRENT" "$QEMU_LATEST"
fi

echo "==> Fetching latest libvfio-user HEAD..."
LIBVFIO_LATEST=$(curl -fsSL \
    "https://gitlab.com/api/v4/projects/qemu-project%2Flibvfio-user/repository/commits/master" \
    | jq -r '.id')
LIBVFIO_CURRENT=$(current_pin ubuntu-libvfio-user libvfio_user_commit)
echo "    current: $LIBVFIO_CURRENT  latest: $LIBVFIO_LATEST"
if check_nonempty "$LIBVFIO_LATEST" "libvfio-user HEAD" && [[ "$LIBVFIO_CURRENT" != "$LIBVFIO_LATEST" ]]; then
    replace_in_yaml "$LIBVFIO_CURRENT" "$LIBVFIO_LATEST"
    # ubuntu-libvfio-user is the only Dockerfile here that clones libvfio-user,
    # so it is the only one with an ARG to keep in step. This named the ernic
    # and qemu Dockerfiles instead -- both consume the built base image and
    # have never had the ARG -- so the scrub warned on every bump that two
    # files it could not have updated had drifted, while the one file that
    # really had drifted went unmentioned and sat at 323f4cb for months.
fi

echo "==> Fetching latest qemu-minimal HEAD..."
# This pin only selects the qemu-tool CLI installed in
# ubuntu-qemu-libvfio-user. It used to move the guest half of the ernic and
# SDXI drivers as well, because this repo ran qemu-minimal's playbooks to build
# its own guests. It builds none now: the guest is whatever guest_qcow2 names,
# and qemu-minimal's tests/test_playbook_pins.py holds that guest's driver pins
# to the server images published from here.
QEMU_MINIMAL_LATEST=$(gh_curl \
    "https://api.github.com/repos/sbates130272/qemu-minimal/commits/main" \
    | jq -r '.sha')
QEMU_MINIMAL_CURRENT=$(current_pin ubuntu-qemu-libvfio-user qemu_minimal_commit)
echo "    current: $QEMU_MINIMAL_CURRENT  latest: $QEMU_MINIMAL_LATEST"
if check_nonempty "$QEMU_MINIMAL_LATEST" "qemu-minimal HEAD" \
    && [[ "$QEMU_MINIMAL_CURRENT" != "$QEMU_MINIMAL_LATEST" ]]; then
    replace_in_yaml "$QEMU_MINIMAL_CURRENT" "$QEMU_MINIMAL_LATEST"
fi

echo "==> Fetching latest ROCM_ERNIC HEAD..."
# The branch comes from the pin. HEAD is the default branch, followed and
# rewritten as it always was. Any other branch is a personal one carrying work
# that is not upstream yet, so it is reported and left alone: rewriting it
# would take a force-pushed tip nobody has looked at, and comparing the pin
# with the default branch instead -- which is what this did before the pin
# could name a branch -- would move it backwards, off the fix it is there for.
#
# `|| true` for the reason the rocjitsu fetch has it: a deleted branch answers
# 422 and would otherwise end the scrub here.
ERNIC_BRANCH=$(current_pin ubuntu-rocm-ernic rocm_ernic_branch)
ERNIC_LATEST=$(gh_curl \
    "https://api.github.com/repos/ROCm/rocm-ernic/commits/${ERNIC_BRANCH}" \
    | jq -r '.sha' || true)
ERNIC_CURRENT=$(current_pin ubuntu-rocm-ernic rocm_ernic_commit)
echo "    current: $ERNIC_CURRENT  latest: $ERNIC_LATEST  (branch: $ERNIC_BRANCH)"
if check_nonempty "$ERNIC_LATEST" "ROCM_ERNIC HEAD" && [[ "$ERNIC_CURRENT" != "$ERNIC_LATEST" ]]; then
    if [[ "$ERNIC_BRANCH" == "HEAD" ]]; then
        replace_in_yaml "$ERNIC_CURRENT" "$ERNIC_LATEST"
    else
        echo "    note: ${ERNIC_BRANCH} has moved to ${ERNIC_LATEST:0:7}." \
             "Pinned deliberately -- bump it by hand."
    fi
fi

echo "==> Fetching latest ROCJITSU HEAD..."
# Track whichever branch the default target is pinned to rather than
# hardcoding it here.
ROCJITSU_BRANCH=$(current_pin ubuntu-rocm-rocjitsu rocjitsu_branch)
# `|| true` because this pin has named a deleted branch before and will again:
# the gfx1250 work was reviewed on users/agutierr/gfx1250-vfio-compute-6, which
# was squashed onto develop and then deleted. GitHub answers 422 for a ref it
# does not have, curl -f turns that into exit 22, and under `set -euo pipefail`
# that killed the whole scrub here -- SPDK, UCX, NIXL, abseil, grpc and
# libfabric below all went unscrubbed, with nothing said about why. Swallowing
# it leaves check_nonempty to warn and skip, which is the intended behaviour.
ROCJITSU_LATEST=$(gh_curl \
    "https://api.github.com/repos/ROCm/rocm-systems/commits/${ROCJITSU_BRANCH}" \
    | jq -r '.sha' || true)
ROCJITSU_CURRENT=$(current_pin ubuntu-rocm-rocjitsu rocjitsu_commit)
echo "    current: $ROCJITSU_CURRENT  latest: $ROCJITSU_LATEST  (branch: $ROCJITSU_BRANCH)"
# The pin is frozen while local patches are carried. patches/ is empty today --
# the series it held landed upstream -- so this branch is dormant and the scrub
# tracks the branch head. It is kept because the condition it guards is a
# property of how the Dockerfile applies patches, not of any one series: a
# series is applied with `git apply --3way` against exactly this commit, so an
# automatic bump would not produce a newer image, it would produce a red build,
# on every reviewer round-trip of the upstream stack. Re-adding patches/
# re-freezes the pin with no change here.
# The -d test is load-bearing: find exits non-zero on a missing directory, and
# under `set -euo pipefail` that would kill the scrub right here -- silently,
# since find's message is discarded -- leaving every pin below unscrubbed.
if [[ -d "$REPO_ROOT/ubuntu-rocm-rocjitsu/patches" ]]; then
    ROCJITSU_PATCHES=$(find "$REPO_ROOT/ubuntu-rocm-rocjitsu/patches" \
        -maxdepth 1 -name '*.patch' | wc -l)
else
    ROCJITSU_PATCHES=0
fi
# Reported, never rewritten -- as with the therock lines below.
#
# This used to take develop's head on every run. develop moves several times a
# day, so the pin moved six times in the life of a single branch, and each
# move re-fingerprinted this image and everything layered on it. Worse, it was
# an unreviewed roll of the dice every time: the Dockerfile asserts three
# upstream behaviours the vfio-user compute path needs, and that upstream's
# ROCM_SDK_VERSION still matches rocjitsu_rocm_sdk_version, and neither runs
# until the image is rebuilt. Moving rocjitsu is a decision, so it is made by a
# person.
#
# The patches/ case still reports differently, because then the pin is not
# merely deliberate but load-bearing: a series is applied with `git apply
# --3way` against exactly this commit.
if [[ "$ROCJITSU_PATCHES" -gt 0 ]]; then
    echo "    pinned: $ROCJITSU_PATCHES local patches carried, not bumping"
    if [[ "$ROCJITSU_CURRENT" != "$ROCJITSU_LATEST" ]]; then
        echo "    note: branch has moved to $ROCJITSU_LATEST -- rebase" \
             "ubuntu-rocm-rocjitsu/patches/ onto it to take the bump"
    fi
elif check_nonempty "$ROCJITSU_LATEST" "ROCJITSU HEAD" \
    && [[ "$ROCJITSU_CURRENT" != "$ROCJITSU_LATEST" ]]; then
    echo "    note: ${ROCJITSU_BRANCH} has moved to ${ROCJITSU_LATEST:0:7}." \
         "Pinned deliberately -- bump it by hand, and rebuild" \
         "ubuntu-rocm-rocjitsu so the Dockerfile's vfio and ROCm SDK" \
         "asserts run."
fi

echo "==> Fetching latest SDXI HEAD..."
# Reported, never rewritten, for a reason the rocjitsu block above does not
# have: this pin names a *personal* branch (users/stebates/emulation-sdxi),
# which is rebased and force-pushed as the series is reworked. A rewrite to
# "branch head" would therefore not be a bump, it would be a jump onto a tree
# nobody has looked at, and the pin it replaced would often not be an ancestor
# of it -- the same hazard that stranded the qemu fork variant.
#
# `|| true` for the same reason the rocjitsu fetch has it: a deleted or renamed
# branch answers 422, curl -f makes that exit 22, and under `set -euo pipefail`
# that would kill the scrub here and leave every pin below unscrubbed.
SDXI_BRANCH=$(current_pin ubuntu-rocm-sdxi sdxi_branch)
SDXI_LATEST=$(gh_curl \
    "https://api.github.com/repos/ROCm/rocm-systems/commits/${SDXI_BRANCH}" \
    | jq -r '.sha' || true)
SDXI_CURRENT=$(current_pin ubuntu-rocm-sdxi sdxi_commit)
echo "    current: $SDXI_CURRENT  latest: $SDXI_LATEST  (branch: $SDXI_BRANCH)"
if check_nonempty "$SDXI_LATEST" "SDXI HEAD" \
    && [[ "$SDXI_CURRENT" != "$SDXI_LATEST" ]]; then
    echo "    note: ${SDXI_BRANCH} has moved to ${SDXI_LATEST:0:7}." \
         "Pinned deliberately -- bump it by hand, and move sdxi_source_pin" \
         "in qemu-minimal's vm-rocm-golden.yml with it."
fi

echo "==> Fetching latest SPDK HEAD..."
# SPDK tracks spdk/spdk@master. It tracked mmgaggle/spdk@rados-nkv until the
# NVIDIA target-side KV series landed upstream; reading both the repo and the
# branch from the pin rather than hardcoding them is what made that retarget an
# images.yml edit and not a change here, and it is why this still works if the
# pin ever has to move to a release tag or back onto a fork.
SPDK_REPO_URL=$(current_pin ubuntu-spdk-libvfio-user spdk_repo)
SPDK_SLUG=${SPDK_REPO_URL#https://github.com/}
SPDK_SLUG=${SPDK_SLUG%.git}
SPDK_BRANCH=$(current_pin ubuntu-spdk-libvfio-user spdk_branch)
SPDK_LATEST=$(gh_curl \
    "https://api.github.com/repos/${SPDK_SLUG}/commits/${SPDK_BRANCH}" \
    | jq -r '.sha')
SPDK_CURRENT=$(current_pin ubuntu-spdk-libvfio-user spdk_commit)
echo "    current: $SPDK_CURRENT  latest: $SPDK_LATEST  (${SPDK_SLUG}@${SPDK_BRANCH})"
if check_nonempty "$SPDK_LATEST" "SPDK HEAD" \
    && [[ "$SPDK_CURRENT" != "$SPDK_LATEST" ]]; then
    replace_in_yaml "$SPDK_CURRENT" "$SPDK_LATEST"
fi

echo "==> Fetching latest fio release..."
# Releases, not master.
#
# This tracked master HEAD because the libhipfile engine landed there
# (67256d4e) and was in no tag for months, so a release build had no such
# ioengine. fio-3.43 ships it, so the reason is gone and the pin stops taking
# unreleased churn -- the engine source is the same blob in the tag as on
# master. releases/latest already excludes drafts and pre-releases.
#
# The tag is resolved to its commit: that is what the Dockerfile fetches, what
# the image tag abbreviates with |short, and what the badge links. fio_branch
# records which tag the commit was cut at, so a reader does not have to map a
# SHA back to a release by hand.
FIO_TAG=$(gh_curl \
    "https://api.github.com/repos/axboe/fio/releases/latest" \
    | jq -r '.tag_name')
FIO_TAG_CURRENT=$(current_pin ubuntu-cuda-rocm-fio fio_branch)
FIO_LATEST=""
if check_nonempty "$FIO_TAG" "fio release tag"; then
    FIO_LATEST=$(gh_curl \
        "https://api.github.com/repos/axboe/fio/commits/${FIO_TAG}" \
        | jq -r '.sha')
fi
FIO_CURRENT=$(current_pin ubuntu-cuda-rocm-fio fio_commit)
echo "    current: ${FIO_CURRENT:0:7} (${FIO_TAG_CURRENT:-no tag recorded})" \
     " latest: ${FIO_LATEST:0:7} (${FIO_TAG})"
if check_nonempty "$FIO_LATEST" "fio release commit" \
    && [[ "$FIO_CURRENT" != "$FIO_LATEST" ]]; then
    replace_in_yaml "$FIO_CURRENT" "$FIO_LATEST"
    # An `if` rather than `[[ ... ]] &&`: as the last statement in this block
    # a false test would be the block's exit status, and `set -e` would end
    # the scrub here with every pin below unscrubbed.
    if [[ "$FIO_TAG_CURRENT" != "$FIO_TAG" ]]; then
        replace_yaml_var fio_branch "$FIO_TAG" "$FIO_TAG_CURRENT"
    fi
fi

echo "==> Fetching latest NIXL release tag..."
# NIXL tracks tagged releases, not master: releases/latest already excludes
# drafts and pre-releases, so an -rc never lands here. A version string can
# collide with anything else in the file, so rewrite it by key.
NIXL_LATEST=$(gh_curl \
    "https://api.github.com/repos/ai-dynamo/nixl/releases/latest" \
    | jq -r '.tag_name')
NIXL_CURRENT=$(current_pin ubuntu-rocm-nixl nixl_tag)
echo "    current: $NIXL_CURRENT  latest: $NIXL_LATEST"
if check_nonempty "$NIXL_LATEST" "NIXL release tag" \
    && [[ "$NIXL_CURRENT" != "$NIXL_LATEST" ]]; then
    replace_yaml_var nixl_tag "$NIXL_LATEST" "$NIXL_CURRENT"
    NIXL_PINNED="$NIXL_LATEST"
else
    NIXL_PINNED="$NIXL_CURRENT"
fi

echo "==> Fetching latest UCX HEAD..."
# Track whichever branch the image is pinned to rather than hardcoding it here,
# the same way the rocjitsu pin works. That branch is v1.23.x, the release line
# upstream NIXL builds against, so the scrub keeps this matching NIXL rather
# than walking it onto master.
UCX_BRANCH=$(current_pin ubuntu-rocm-nixl ucx_branch)
UCX_LATEST=$(gh_curl \
    "https://api.github.com/repos/openucx/ucx/commits/${UCX_BRANCH}" \
    | jq -r '.sha')
UCX_CURRENT=$(current_pin ubuntu-rocm-nixl ucx_commit)
echo "    current: $UCX_CURRENT  latest: $UCX_LATEST  (branch: $UCX_BRANCH)"
if check_nonempty "$UCX_LATEST" "UCX HEAD" && [[ "$UCX_CURRENT" != "$UCX_LATEST" ]]; then
    replace_in_yaml "$UCX_CURRENT" "$UCX_LATEST"
fi

echo "==> Fetching latest etcd-cpp-apiv3 HEAD..."
ETCD_LATEST=$(gh_curl \
    "https://api.github.com/repos/etcd-cpp-apiv3/etcd-cpp-apiv3/commits/HEAD" \
    | jq -r '.sha')
ETCD_CURRENT=$(current_pin ubuntu-rocm-nixl etcd_commit)
echo "    current: $ETCD_CURRENT  latest: $ETCD_LATEST"
if check_nonempty "$ETCD_LATEST" "etcd-cpp-apiv3 HEAD" \
    && [[ "$ETCD_CURRENT" != "$ETCD_LATEST" ]]; then
    replace_in_yaml "$ETCD_CURRENT" "$ETCD_LATEST"
fi

# Abseil, gRPC and libfabric exist in this image only to satisfy NIXL, and
# images.yml says they match what upstream NIXL builds against. Their upstreams'
# own latest releases are therefore the wrong target -- bumping gRPC to its
# newest tag would walk away from the version NIXL is tested with. Read them out
# of NIXL's own .ci/dockerfiles/Dockerfile.rocm instead.
#
# Preferably at the tag we pin, but that file lives only on main today -- it is
# not in the v1.4.1 tree -- so fall back to main rather than warning every run.
# The fallback can read pins newer than the release we build, which is the
# lesser evil: it is still NIXL's own choice of dependency, and the build fails
# loudly if the combination does not work.
echo "==> Reading NIXL's dependency pins at ${NIXL_PINNED}..."
NIXL_DOCKERFILE=$(gh_curl \
    "https://raw.githubusercontent.com/ai-dynamo/nixl/${NIXL_PINNED}/.ci/dockerfiles/Dockerfile.rocm" \
    2>/dev/null || true)
if [[ -z "$NIXL_DOCKERFILE" ]]; then
    echo "    no Dockerfile.rocm at ${NIXL_PINNED}, falling back to main"
    NIXL_DOCKERFILE=$(gh_curl \
        "https://raw.githubusercontent.com/ai-dynamo/nixl/main/.ci/dockerfiles/Dockerfile.rocm" \
        2>/dev/null || true)
fi

# Pull an `ARG NAME=value` default out of that Dockerfile.
nixl_arg() {
    printf '%s\n' "$NIXL_DOCKERFILE" \
        | sed -n -E "s/^ARG $1=([^ ]+).*/\1/p" | head -1
}

# Upstream writes ABSL_TAG as a branch (lts_2025_08_14) that keeps moving as the
# LTS line takes patches. images.yml deliberately stores the release tag at that
# branch's head instead, which is the same tree and actually immutable, so
# resolve branch -> tag here rather than copying the branch name across.
absl_branch_to_tag() {
    local branch="$1" head tags
    head=$(gh_curl "https://api.github.com/repos/abseil/abseil-cpp/commits/${branch}" \
        | jq -r '.sha')
    [[ -z "$head" || "$head" == "null" ]] && return 1
    tags=$(gh_curl "https://api.github.com/repos/abseil/abseil-cpp/tags?per_page=100" \
        | jq -r --arg sha "$head" '.[] | select(.commit.sha == $sha) | .name')
    [[ -z "$tags" ]] && return 1
    printf '%s\n' "$tags" | sort -V | tail -1
}

if [[ -z "$NIXL_DOCKERFILE" ]]; then
    echo "  WARNING: could not fetch NIXL's Dockerfile.rocm at ${NIXL_PINNED}" \
         "— leaving abseil, gRPC and libfabric alone."
else
    ABSL_UPSTREAM=$(nixl_arg ABSL_TAG)
    if [[ "$ABSL_UPSTREAM" == lts_* ]]; then
        ABSL_UPSTREAM=$(absl_branch_to_tag "$ABSL_UPSTREAM" || true)
    fi
    ABSL_CURRENT=$(current_pin ubuntu-rocm-nixl absl_tag)
    echo "    abseil      current: $ABSL_CURRENT  nixl wants: $ABSL_UPSTREAM"
    if check_nonempty "$ABSL_UPSTREAM" "abseil tag from NIXL" \
        && [[ "$ABSL_CURRENT" != "$ABSL_UPSTREAM" ]]; then
        replace_yaml_var absl_tag "$ABSL_UPSTREAM" "$ABSL_CURRENT"
    fi

    GRPC_UPSTREAM=$(nixl_arg GRPC_TAG)
    GRPC_CURRENT=$(current_pin ubuntu-rocm-nixl grpc_tag)
    echo "    gRPC        current: $GRPC_CURRENT  nixl wants: $GRPC_UPSTREAM"
    if check_nonempty "$GRPC_UPSTREAM" "gRPC tag from NIXL" \
        && [[ "$GRPC_CURRENT" != "$GRPC_UPSTREAM" ]]; then
        replace_yaml_var grpc_tag "$GRPC_UPSTREAM" "$GRPC_CURRENT"
    fi

    LIBFABRIC_UPSTREAM=$(nixl_arg LIBFABRIC_VERSION)
    [[ -z "$LIBFABRIC_UPSTREAM" ]] && LIBFABRIC_UPSTREAM=$(nixl_arg LIBFABRIC_TAG)
    LIBFABRIC_CURRENT=$(current_pin ubuntu-rocm-nixl libfabric_tag)
    echo "    libfabric   current: $LIBFABRIC_CURRENT  nixl wants: $LIBFABRIC_UPSTREAM"
    if check_nonempty "$LIBFABRIC_UPSTREAM" "libfabric tag from NIXL" \
        && [[ "$LIBFABRIC_CURRENT" != "$LIBFABRIC_UPSTREAM" ]]; then
        replace_yaml_var libfabric_tag "$LIBFABRIC_UPSTREAM" "$LIBFABRIC_CURRENT"
    fi
fi

# The ubuntuXXYY segment in this URL and the two below has to match the
# release ubuntu-base is FROM. The Dockerfiles derive theirs from the running
# image's own VERSION_ID; this script has no image to ask, so it is written
# out. Three literals to move on the next release bump -- grep ubuntu26 here.
echo "==> Fetching latest cuda-keyring deb..."
KEYRING_PAGE=$(curl -fsSL \
    "https://developer.download.nvidia.com/compute/cuda/repos/ubuntu2604/x86_64/")
KEYRING_LATEST=$(echo "$KEYRING_PAGE" \
    | grep -oP 'cuda-keyring_[0-9.]+-[0-9]+_all\.deb' \
    | sort -V | tail -1)
KEYRING_CURRENT=$(grep -oP 'cuda-keyring_[0-9.]+-[0-9]+_all\.deb' \
    "$REPO_ROOT/ubuntu-cuda-rocm/Dockerfile" | head -1)
echo "    current: $KEYRING_CURRENT  latest: $KEYRING_LATEST"
if check_nonempty "$KEYRING_LATEST" "cuda-keyring deb" && [[ "$KEYRING_CURRENT" != "$KEYRING_LATEST" ]]; then
    replace_in_files "$KEYRING_CURRENT" "$KEYRING_LATEST" \
        "$REPO_ROOT/ubuntu-cuda-rocm/Dockerfile"
fi

echo "==> Fetching latest CUDA toolkit version..."
# Same query the in-image cuda-latest helper makes, kept here so the scrub does
# not need a built image to run.
CUDA_LATEST=$(curl -fsSL \
    "https://developer.download.nvidia.com/compute/cuda/repos/ubuntu2604/x86_64/Packages" \
    | awk '/^Package: cuda-toolkit-[0-9]+-[0-9]+$/{print $2}' \
    | sed 's/^cuda-toolkit-//' | sort -V | tail -1)
CUDA_CURRENT=$(current_pin ubuntu-cuda-rocm cuda_version)
echo "    current: $CUDA_CURRENT  latest: $CUDA_LATEST"
if check_nonempty "$CUDA_LATEST" "CUDA toolkit version" \
    && [[ "$CUDA_CURRENT" != "$CUDA_LATEST" ]]; then
    replace_yaml_var cuda_version "$CUDA_LATEST" "$CUDA_CURRENT"
fi

echo "==> Checking the therock component lines the pins name..."
# Deliberately a check and not a bump.
#
# rocm_version used to be descriptive: the therock apt
# source is versionless, the Dockerfiles installed bare package names, and this
# block read the amdrocm metapackage version back out of the index to keep the
# label honest.
#
# They are selective now. therock serves several component lines out of that
# one "stable" suite, and /opt/rocm is a Debian alternatives symlink resolving
# to exactly one of them, so a bare package name follows whichever line is
# newest and can install outside the root everything else reads through. That
# is how a 10.1 hipFile landed under core-10.1 on a 10.0 image and failed the
# fio build with the headers present but unreachable. The pins are appended to
# the package names now, which makes them real.
#
# So: warn, do not rewrite. An auto-bump here would move the whole ROCm stack
# unreviewed, which is the failure this replaced -- and it would also fight the
# checked-in value every run. The metapackage is reported alongside because it
# is a different question: it names the line therock calls default, which is
# not necessarily the newest one published.
rocm_line_report() {
    local label="$1" index="$2" pinned="$3"
    local pkgs newest meta
    pkgs=$(curl -fsSL "$index" || true)
    if [[ -z "$pkgs" ]]; then
        echo "  WARNING: could not fetch the $label package index, skipping."
        return
    fi
    # Every core metapackage is amdrocm-core<line>-gfx<arch>; the line is what
    # /opt/rocm can resolve to, so that is what the pin has to name.
    # Here-strings rather than pipes throughout. Under `set -o pipefail` a
    # reader that exits early -- grep -q on its first match, awk on its first
    # Version: -- SIGPIPEs the writer and the pipeline reports 141, so a
    # *successful* match reads as a failure. That is not theoretical: it made
    # this function warn that the line it had just found was missing.
    newest=$(sed -n -E 's/^Package: amdrocm-core([0-9]+\.[0-9]+)-gfx.*/\1/p' \
        <<< "$pkgs" | sort -V | tail -1)
    meta=$(awk '/^Package: amdrocm$/{f=1} f&&/^Version:/{print $2; exit}' \
        <<< "$pkgs" | cut -d- -f1 | cut -d. -f1,2)
    echo "    $label: pinned $pinned, newest line ${newest:-unknown}," \
         "amdrocm meta ${meta:-unknown}"
    if [[ -n "$newest" ]] \
        && ! grep -q "^Package: amdrocm-core${pinned}-gfx" <<< "$pkgs"; then
        echo "  WARNING: $label pins ROCm $pinned, which this index no longer" \
             "publishes a core line for. The build will fail at the root" \
             "assertion. Move it deliberately."
    elif [[ -n "$newest" && "$newest" != "$pinned" ]]; then
        echo "  note: $label could move to $newest -- a deliberate bump," \
             "not an automatic one."
    fi
}

ROCM_STREAM_CURRENT=$(current_pin ubuntu-cuda-rocm rocm_stream)
if [[ "$ROCM_STREAM_CURRENT" == "therock" ]]; then
    rocm_line_report "ubuntu-cuda-rocm" \
        "https://stable.repo.amd.com/rocm/core/packages/ubuntu2604/dists/stable/main/binary-amd64/Packages" \
        "$(current_pin ubuntu-cuda-rocm rocm_version)"
else
    echo "    stream is '$ROCM_STREAM_CURRENT', not therock — rocm_version selects a repo URL, skipping."
fi

echo "==> Checking the pinned guest qcow2..."
# Reported, never rewritten. The guest is built and published by qemu-minimal,
# against server images it pins by tag, so a newer guest is only safe to take
# once the images it was qualified against are the ones released from here.
GUEST_QCOW2=$(current_pin ubuntu-qemu-libvfio-user guest_qcow2)
# The pin may name the GHCR mirror of the repository qemu-minimal publishes to
# on Docker Hub; the repository has the same name on both. Two questions, asked
# of different registries. "Is the pinned tag there" is asked of the one the
# pin names, because that is what the compose test pulls. "Is there a newer
# guest" is asked of Docker Hub, because that is where one appears first.
GUEST_REGISTRY=docker.io
GUEST_REPO=${GUEST_QCOW2#docker.io/}
if [[ "$GUEST_QCOW2" == ghcr.io/* ]]; then
    GUEST_REGISTRY=ghcr.io
    GUEST_REPO=${GUEST_QCOW2#ghcr.io/}
fi
GUEST_TAG=${GUEST_REPO##*:}
GUEST_REPO=${GUEST_REPO%:*}
echo "    current: $GUEST_QCOW2"

# The HTTP status $1 answers for tag $3 of repository $2, with no credentials.
# Docker Hub is asked through its web API, which costs no pull. GHCR has no
# such API, so it is asked for the manifest's headers under an anonymous token.
guest_tag_status() {
    local registry=$1 repo=$2 tag=$3 token
    if [[ "$registry" == ghcr.io ]]; then
        token=$(curl -fsS --max-time 30 \
            "https://ghcr.io/token?service=ghcr.io&scope=repository:${repo}:pull" \
            2>/dev/null | jq -r '.token // empty') || token=""
        curl -sS --max-time 30 -o /dev/null -w '%{http_code}' -I \
            -H "Authorization: Bearer ${token}" \
            -H 'Accept: application/vnd.oci.image.manifest.v1+json' \
            -H 'Accept: application/vnd.oci.image.index.v1+json' \
            -H 'Accept: application/vnd.docker.distribution.manifest.v2+json' \
            "https://ghcr.io/v2/${repo}/manifests/${tag}" 2>/dev/null
    else
        curl -sS --max-time 30 -o /dev/null -w '%{http_code}' \
            "https://hub.docker.com/v2/repositories/${repo}/tags/${tag}" \
            2>/dev/null
    fi
}

# On the status code, not curl's exit status: a timeout or a rate limit is not
# a missing tag, and reporting it as one sends someone off to repin a guest
# that is there.
GUEST_HTTP=$(guest_tag_status "$GUEST_REGISTRY" "$GUEST_REPO" "$GUEST_TAG") \
    || GUEST_HTTP=000
case "$GUEST_HTTP" in
    200) ;;
    404)
        echo "  WARNING: guest_qcow2 names ${GUEST_REPO}:${GUEST_TAG}, which" \
             "${GUEST_REGISTRY} does not serve. The compose smoke test cannot" \
             "pull it."
        # The one way this happens with nothing wrong: the guest is newer than
        # the last run of the Registry Mirror workflow.
        if [[ "$GUEST_REGISTRY" == ghcr.io ]]; then
            HUB_HTTP=$(guest_tag_status docker.io "$GUEST_REPO" "$GUEST_TAG") \
                || HUB_HTTP=000
            if [[ "$HUB_HTTP" == 200 ]]; then
                echo "    Docker Hub has it, so the mirror is behind:" \
                     "gh workflow run batesste-ci-images-registry-mirror.yml"
            fi
        fi
        ;;
    *)
        echo "    note: could not check ${GUEST_REPO}:${GUEST_TAG} on" \
             "${GUEST_REGISTRY} (HTTP ${GUEST_HTTP}); not a statement about" \
             "the tag."
        ;;
esac
# The repository holds more than one image, each under tags that begin with
# its name (rocm-golden-<date>.g<sha7>, rocm-golden-dma-buf-<date>.g<sha7>), so
# "newest" means newest of the image the pin names. Anchoring on the name plus
# the dated shape is what keeps rocm-golden from being offered a
# rocm-golden-dma-buf tag, which starts with the same letters.
GUEST_IMAGE=""
if [[ "$GUEST_TAG" =~ ^(.+-)[0-9]{8}\.g[0-9a-f]{7}$ ]]; then
    GUEST_IMAGE=${BASH_REMATCH[1]}
fi
GUEST_NEWEST=$(curl -fsS --max-time 30 \
    "https://hub.docker.com/v2/repositories/${GUEST_REPO}/tags?page_size=100" 2>/dev/null \
    | jq -r --arg image "$GUEST_IMAGE" \
        '[.results[] | select(.name | test("^" + $image + "[0-9]{8}\\.g[0-9a-f]{7}$"))]
         | sort_by(.last_updated) | last | .name // empty' \
    || true)
if [[ -n "$GUEST_NEWEST" && "$GUEST_NEWEST" != "$GUEST_TAG" ]]; then
    echo "    note: ${GUEST_REPO} has published ${GUEST_NEWEST} on Docker Hub." \
         "Take it by hand, after checking which server images it was" \
         "qualified against."
fi

if [[ "$changed" -eq 0 ]]; then
    echo "==> All versions are current, no changes needed."
else
    echo "==> Version scrub complete. Files modified."
fi

# images.yml drives every build, so a scrub that produced an unparseable or
# inconsistent file must fail here rather than in the release run.
#
# The README's shields are generated from those same pins, so regenerate them
# in the same commit: otherwise the scrub's own PR would fail the badge check
# it is supposed to satisfy.
if [[ "$changed" -ne 0 ]]; then
    "$TOOL" validate
    "$TOOL" badges --write
fi

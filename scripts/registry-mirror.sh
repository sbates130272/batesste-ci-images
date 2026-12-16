#!/usr/bin/env bash
set -euo pipefail

# Mirror Docker Hub repositories to GHCR, by digest.
#
#   registry-mirror.sh [--dry-run] --namespace NS --since YYYY-MM-DD REPO...
#
# For each REPO, every tag Docker Hub has pushed on or after --since is
# compared with what ghcr.io/NS/REPO serves under the same tag. Where the
# digests differ, or GHCR has no such tag, the manifest and everything it
# references is copied with `oras cp`. The copy is byte for byte, so a digest
# pinned against one registry is the same digest on the other.
#
# Docker Hub is the source and is never written to. GHCR is only added to: a
# tag removed from Docker Hub, by `ci-images-tool.py prune` for one, stays on
# GHCR until something removes it there.
#
# --since is a floor, not a window. Without one the first run would copy every
# build either registry has ever held, and each build of the CUDA images is
# 14 GB of layers that nothing still pulls.
#
# Comparing needs no credentials while both sides are public: the Docker Hub
# listing comes from its web API, which costs no pull, and GHCR is asked for a
# descriptor. Copying uses whatever `docker login` left in the Docker config,
# which is where oras looks too.

usage() {
    echo "usage: $(basename "$0") [--dry-run] --namespace NS --since YYYY-MM-DD REPO..."
}

dry_run=0
namespace=""
since=""
while [[ $# -gt 0 ]]; do
    case "$1" in
        --dry-run) dry_run=1; shift ;;
        --namespace) namespace=${2:-}; shift 2 ;;
        --since) since=${2:-}; shift 2 ;;
        -h|--help) usage; exit 0 ;;
        --) shift; break ;;
        -*) echo "ERROR: unknown option $1" >&2; usage >&2; exit 2 ;;
        *) break ;;
    esac
done
if [[ -z "$namespace" || $# -eq 0 ]] \
    || ! [[ "$since" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}$ ]]; then
    usage >&2
    exit 2
fi
for tool in curl jq oras; do
    command -v "$tool" > /dev/null || { echo "ERROR: $tool is not on PATH" >&2; exit 2; }
done

# "digest<TAB>tag" for every tag of $1 pushed on or after $since.
#
# On the status code, not curl's exit status alone: a listing that failed is
# not an empty repository, and treating it as one would report "in sync" for
# a repository nobody looked at.
hub_tags() {
    local repo=$1 url page code
    url="https://hub.docker.com/v2/repositories/${namespace}/${repo}/tags?page_size=100"
    page=$(mktemp)
    while [[ -n "$url" ]]; do
        code=$(curl -sS --max-time 60 -o "$page" -w '%{http_code}' "$url") || code=000
        if [[ "$code" != 200 ]]; then
            rm -f "$page"
            echo "    Docker Hub answered HTTP ${code} for ${repo}" >&2
            return 1
        fi
        jq -r --arg since "$since" '
            .results[]
            | select(.digest != null)
            | select((.tag_last_pushed // .last_updated // "") >= $since)
            | "\(.digest)\t\(.name)"' "$page"
        url=$(jq -r '.next // empty' "$page")
    done
    rm -f "$page"
}

# The digest GHCR serves for $1:$2, or nothing. A tag GHCR does not have and
# a request that failed both come back empty, and both mean "copy it": the
# copy is idempotent, so the cost of a wrong guess is one manifest PUT.
ghcr_digest() {
    oras manifest fetch --descriptor "ghcr.io/${namespace}/$1:$2" 2> /dev/null \
        | jq -r '.digest // empty' || true
}

# Three attempts. GHCR can answer "not found" for a manifest it accepted a
# moment ago, which fails the tagging that follows a push; by the second
# attempt everything is there and only the tags are left to do.
copy() {
    local repo=$1 digest=$2 tags=$3 attempt
    for attempt in 1 2 3; do
        if oras cp -r "docker.io/${namespace}/${repo}@${digest}" \
            "ghcr.io/${namespace}/${repo}:${tags}"; then
            return 0
        fi
        echo "    attempt ${attempt} of 3 failed" >&2
        sleep $((attempt * 20))
    done
    return 1
}

# Each tag of $3 resolves to $2 on GHCR. Retried for the same lag as above.
verify() {
    local repo=$1 digest=$2 tags=$3 tag attempt bad
    for attempt in 1 2 3; do
        bad=""
        for tag in ${tags//,/ }; do
            [[ "$(ghcr_digest "$repo" "$tag")" == "$digest" ]] || bad+=" $tag"
        done
        [[ -z "$bad" ]] && return 0
        sleep $((attempt * 10))
    done
    echo "    GHCR does not serve ${digest} for:${bad}" >&2
    return 1
}

total_same=0
total_pending=0
total_copied=0
failures=()
rows=()

sync_repo() {
    local repo=$1 listing digest tag tags same=0 pending=0 copied=0 failed=0
    local -A want=()
    local -a digests=()

    echo "==> ${namespace}/${repo}"
    if ! listing=$(hub_tags "$repo"); then
        failures+=("${repo}: could not list its Docker Hub tags")
        rows+=("| \`${repo}\` | - | - | listing failed |")
        return 0
    fi
    while IFS=$'\t' read -r digest tag; do
        [[ -n "$tag" ]] || continue
        if [[ "$(ghcr_digest "$repo" "$tag")" == "$digest" ]]; then
            same=$((same + 1))
        else
            want[$digest]+="${want[$digest]:+,}${tag}"
            pending=$((pending + 1))
        fi
    done <<< "$listing"
    echo "    in sync: ${same} tag(s) since ${since}"

    if [[ ${#want[@]} -gt 0 ]]; then
        mapfile -t digests < <(printf '%s\n' "${!want[@]}" | sort)
    fi
    for digest in "${digests[@]}"; do
        tags=${want[$digest]}
        if [[ "$dry_run" -eq 1 ]]; then
            echo "    would copy ${digest:7:12} -> ${tags}"
            continue
        fi
        echo "    copying ${digest:7:12} -> ${tags}"
        if copy "$repo" "$digest" "$tags" && verify "$repo" "$digest" "$tags"; then
            copied=$((copied + $(tr ',' '\n' <<< "$tags" | wc -l)))
        else
            failed=1
            failures+=("${repo}: ${digest:7:12} -> ${tags}")
        fi
    done

    total_same=$((total_same + same))
    total_pending=$((total_pending + pending))
    total_copied=$((total_copied + copied))
    rows+=("| \`${repo}\` | ${same} | ${pending} | $(
        if [[ "$failed" -eq 1 ]]; then echo "copy failed"
        elif [[ "$pending" -eq 0 ]]; then echo "nothing to do"
        elif [[ "$dry_run" -eq 1 ]]; then echo "would copy"
        else echo "copied ${copied}"
        fi) |")
}

for repo in "$@"; do
    sync_repo "$repo"
done

echo
if [[ "$dry_run" -eq 1 ]]; then
    echo "${total_same} tag(s) in sync, ${total_pending} to copy."
else
    echo "${total_same} tag(s) were in sync, ${total_copied} of ${total_pending} copied."
fi

# For the workflow: whether there is anything to log in and copy for.
if [[ -n "${GITHUB_OUTPUT:-}" ]]; then
    echo "pending=${total_pending}" >> "$GITHUB_OUTPUT"
fi
if [[ -n "${GITHUB_STEP_SUMMARY:-}" ]]; then
    {
        echo "### Docker Hub to GHCR, tags pushed since ${since}"
        echo
        echo "| Repository | In sync | Differ | Result |"
        echo "| --- | --- | --- | --- |"
        printf '%s\n' "${rows[@]}"
    } >> "$GITHUB_STEP_SUMMARY"
fi

if [[ ${#failures[@]} -gt 0 ]]; then
    echo "ERROR: ${#failures[@]} failure(s):" >&2
    printf '  %s\n' "${failures[@]}" >&2
    exit 1
fi

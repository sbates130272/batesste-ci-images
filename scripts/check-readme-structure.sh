#!/usr/bin/env bash
set -euo pipefail

readme="README.md"
fail=0

# Docker Hub truncates an overview at 25000 bytes, and ci-images-tool.py
# describe refuses to push one that is over rather than publishing a document
# cut mid-sentence. That refusal is a line of output in a command nobody runs
# on a schedule, so an image whose README grew past the limit silently keeps
# the overview it had -- which is how ubuntu-spdk-libvfio-user came to be
# advertising the fork on Docker Hub for a while after it had moved upstream.
# Cheaper to fail here, where the edit is.
overview_limit=25000

# Every directory containing a Dockerfile must appear in the README
# Project Structure section. Run from the repo root.
while IFS= read -r dockerfile; do
    dir=$(dirname "$dockerfile" | sed 's|^\./||')
    if ! grep -qF "${dir}/" "$readme"; then
        echo "ERROR: '${dir}/' has a Dockerfile but is missing from ${readme} Project Structure"
        fail=1
    fi
    # ci-images-tool.py describe pushes this file as the image's Docker Hub
    # overview, so a missing one is a blank page on the registry, not just a
    # gap in the repo.
    if [ ! -f "${dir}/README.md" ]; then
        echo "ERROR: '${dir}/' has a Dockerfile but no ${dir}/README.md"
        fail=1
    else
        size=$(wc -c < "${dir}/README.md")
        if [ "$size" -gt "$overview_limit" ]; then
            echo "ERROR: ${dir}/README.md is $((size - overview_limit)) bytes over" \
                 "Docker Hub's ${overview_limit}-byte overview limit" \
                 "(${size}); describe will skip it and the page will keep its" \
                 "current overview"
            fail=1
        fi
    fi
done < <(find . -maxdepth 2 -name "Dockerfile" -type f | sort)

if [ "$fail" -eq 0 ]; then
    echo "OK: all image directories are documented in ${readme}, have their own" \
         "README.md, and fit Docker Hub's ${overview_limit}-byte overview limit"
fi
exit "$fail"

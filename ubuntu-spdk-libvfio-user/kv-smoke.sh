#!/bin/bash
#
# kv-smoke.sh
#
# Drive a KV Store / Retrieve / Exist / Delete / List round trip against a
# running target over vfio-user, from inside the container, with no guest and
# no QEMU in the way.
#
# This is the answer to "the guest says KV I/O fails" -- it splits the question
# in two. If this passes, the target, the KV bdev and the KV command set are all
# fine and the fault is above the socket: the wrong NSID (KV Store is opcode
# 0x01, the same number as block Write, so a KV command sent to an LBA
# namespace is executed as a block write rather than rejected -- see README.md),
# the wrong controller, or a guest that never enumerated the namespace. If it
# fails, the fault is at or below the socket and the output names the phase.
#
# Usage:
#   kv-smoke [socket-dir]     defaults to ${VFIO_USER_SOCKET_DIR}
#
# The work is done by kv-host, the initiator this image vendors and builds --
# upstream SPDK ships no KV host, and its only KV test drives the kernel nvme
# driver over TCP. See kv-host.c.
#

set -euo pipefail

SOCKET_DIR=${1:-${VFIO_USER_SOCKET_DIR:-/tmp/vfio-sockets/nvme}}
KV_HOST=${KV_HOST:-/usr/local/bin/kv-host}
KV_SMOKE_MEM_SIZE=${KV_SMOKE_MEM_SIZE:-256}

log() { echo "[kv-smoke] $*" >&2; }
die() { echo "[kv-smoke] ERROR: $*" >&2; exit 1; }

[ -x "${KV_HOST}" ] || die "kv-host not found at ${KV_HOST}"
[ -S "${SOCKET_DIR}/cntrl" ] || die "no vfio-user socket at ${SOCKET_DIR}/cntrl -- is the target running?"

# Same fallback the entrypoint makes for the target: a container gets no
# hugepages unless it is privileged or /dev/hugepages is mounted with pages
# reserved, and kv-host takes no EAL arguments of its own -- it reads these
# variables instead (see apply_env_opts() in kv-host.c).
nr=0
[ -r /proc/sys/vm/nr_hugepages ] && nr=$(cat /proc/sys/vm/nr_hugepages)
if [ -d /dev/hugepages ] && [ -w /dev/hugepages ] && [ "${nr}" -gt 0 ]; then
    log "hugepages: ${nr} available, using them"
else
    log "hugepages: none available, falling back to --no-huge -s ${KV_SMOKE_MEM_SIZE}"
    export KV_HOST_NO_HUGE=1
    export KV_HOST_MEM_SIZE="${KV_SMOKE_MEM_SIZE}"
fi

# kv_host's default core mask is 0x1, and CPU 0 is not necessarily ours: under
# a constrained cpuset -- a Slurm allocation, a container with --cpuset-cpus --
# DPDK fails startup with "Cannot set affinity" rather than picking a CPU it
# has. Name the first CPU this process is actually allowed on. Inherited from
# the caller if it set one, so SPDK_CPUMASK and this can be kept in step.
if [ -z "${KV_HOST_CPUMASK:-}" ]; then
    cpu=$(awk '/Cpus_allowed_list/ {split($2, r, ","); split(r[1], c, "-"); print c[1]}' \
        /proc/self/status)
    if [ -n "${cpu}" ]; then
        log "cpumask: [${cpu}] (first allowed CPU)"
        export KV_HOST_CPUMASK="[${cpu}]"
    fi
fi

# Both of these are worth saying out loud rather than leaving to be discovered:
# libvfio-user serves one client at a time, so this cannot be run against a
# socket a guest already holds, and the round trip leaves its own keys behind
# in whichever KV namespace it found.
log "attaching to ${SOCKET_DIR}/cntrl (no guest may be attached to it)"
log "this writes test keys into the first KV namespace it finds"

# No second argument any more: it used to select a KV Exec allowlist phase, and
# KV Exec was a vendor opcode of the fork's kvdev layer that upstream does not
# have.
"${KV_HOST}" "${SOCKET_DIR}"

log "PASS: KV round trip completed over ${SOCKET_DIR}/cntrl"

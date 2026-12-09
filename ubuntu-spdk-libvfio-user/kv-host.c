/*   SPDX-License-Identifier: BSD-3-Clause
 *   Copyright (C) 2026 IBM Corporation. All rights reserved.
 *   Copyright (c) 2026 batesste-ci-images contributors.
 */

/*
 * A KV initiator for the end-to-end vfio-user round trip, built into this image
 * as `kv-host` and driven by kv-smoke.sh.
 *
 * Provenance: this is mmgaggle/spdk@rados-nkv's test/nvmf/kv/kv_host.c, trimmed
 * to the command set upstream SPDK serves and carrying the EAL overrides that
 * used to live in kv-host-no-huge.patch. It is vendored rather than built out
 * of the SPDK tree because upstream has no KV host of its own: its only KV test
 * (test/nvmf/target/kv.sh) connects the *kernel* nvme driver over TCP and reads
 * identify data, so it never issues a KV Store and could not run over
 * vfio-user. Keeping the fork's initiator keeps the assertions that were
 * actually proved against a working stack (ROCm/rocm-xio PR #183).
 *
 * Dropped from the fork's version, because the APIs exist only there:
 *
 *   - KV Exec (spdk_nvme_kv_exec) and its allowlist phases. This was a vendor
 *     opcode of the fork's kvdev layer; upstream has no Exec, so the
 *     [reject|allow|rados-exec] argument is gone with it.
 *   - The TTL store (spdk_nvme_kv_store_ext) and the vendor vs_cap capability
 *     bit it asserted. Upstream's kvmalloc bdev stores no TTL.
 *
 * Everything else is unchanged in substance: Store, Retrieve, Exist, Delete and
 * List all have byte-identical prototypes upstream, and the List return format
 * kvmalloc writes (4-byte count, then {2-byte key length, key, pad to a 4-byte
 * boundary}) is the one this parses.
 *
 * Usage: kv-host <vfio-user-socket-dir>
 *
 * Environment (none of it expressible in argv, which upstream's test apps take
 * no EAL arguments on):
 *   KV_HOST_NO_HUGE    non-empty: run without hugepages
 *   KV_HOST_MEM_SIZE   MiB to use when KV_HOST_NO_HUGE is set (default 256)
 *   KV_HOST_CPUMASK    SPDK core mask or [list]; default 0x1 is not always ours
 */

#include "spdk/stdinc.h"
#include "spdk/env.h"
#include "spdk/log.h"
#include "spdk/nvme.h"
#include "spdk/nvme_kv.h"
#include "spdk/string.h"

static const char g_key[] = "kvkey01";
static const char g_value[] = "the quick brown fox jumps over the lazy dog";

/* Extra keys stored to exercise the KV List command. g_key above is also
 * expected to come back from List. */
static const char *const g_list_keys[] = {
	"alpha", "bravo", "charlie", "delta",
};
#define NUM_LIST_KEYS (sizeof(g_list_keys) / sizeof(g_list_keys[0]))

struct kv_ctx {
	struct spdk_nvme_ctrlr	*ctrlr;
	struct spdk_nvme_ns	*ns;
	struct spdk_nvme_qpair	*qpair;
	volatile bool		done;
	volatile bool		failed;
	/* Status code (sct/sc) of the most recently completed command. */
	volatile uint8_t	last_sct;
	volatile uint8_t	last_sc;
	/* cdw0 of the most recently completed command: the value length for
	 * Retrieve and Exist. */
	volatile uint32_t	last_cdw0;
};

static bool
probe_cb(void *cb_ctx, const struct spdk_nvme_transport_id *trid,
	 struct spdk_nvme_ctrlr_opts *opts)
{
	return true;
}

static void
attach_cb(void *cb_ctx, const struct spdk_nvme_transport_id *trid,
	  struct spdk_nvme_ctrlr *ctrlr, const struct spdk_nvme_ctrlr_opts *opts)
{
	struct kv_ctx *ctx = cb_ctx;

	ctx->ctrlr = ctrlr;
}

static void
io_complete(void *arg, const struct spdk_nvme_cpl *cpl)
{
	struct kv_ctx *ctx = arg;

	ctx->last_sct = cpl->status.sct;
	ctx->last_sc = cpl->status.sc;
	ctx->last_cdw0 = cpl->cdw0;

	if (spdk_nvme_cpl_is_error(cpl)) {
		fprintf(stderr, "KV command failed: sct=%d sc=%d\n",
			cpl->status.sct, cpl->status.sc);
		ctx->failed = true;
	} else {
		fprintf(stderr, "KV command completed: cdw0=%u\n", cpl->cdw0);
	}
	ctx->done = true;
}

static int
wait_for_completion(struct kv_ctx *ctx)
{
	while (!ctx->done) {
		spdk_nvme_qpair_process_completions(ctx->qpair, 0);
	}
	return ctx->failed ? -1 : 0;
}

/*
 * Submit a no-data KV command (Delete or Exist) and wait for it, returning the
 * NVMe status code (sc) the device reported. sct is asserted to be GENERIC.
 *
 * The status is the point of these two rather than success/failure: a Delete or
 * an Exist against an absent key is a *successful* command reporting 87h, and
 * the round trip below checks for exactly that.
 */
static int
run_no_data(struct kv_ctx *ctx, int (*submit)(struct spdk_nvme_ns *,
		struct spdk_nvme_qpair *, const void *, uint8_t,
		spdk_nvme_cmd_cb, void *), const char *what)
{
	int rc;

	ctx->done = false;
	ctx->failed = false;
	rc = submit(ctx->ns, ctx->qpair, g_key, strlen(g_key), io_complete, ctx);
	if (rc != 0) {
		fprintf(stderr, "%s submit failed: %d\n", what, rc);
		return -1;
	}
	while (!ctx->done) {
		spdk_nvme_qpair_process_completions(ctx->qpair, 0);
	}
	if (ctx->last_sct != SPDK_NVME_SCT_GENERIC) {
		fprintf(stderr, "%s: unexpected sct=%u\n", what, ctx->last_sct);
		return -1;
	}
	return ctx->last_sc;
}

/* Submit a KV Store of `value_len` bytes from `buf` under `key`, and wait. */
static int
store_key(struct kv_ctx *ctx, const char *key, const void *buf, uint32_t value_len)
{
	int rc;

	ctx->done = false;
	ctx->failed = false;
	rc = spdk_nvme_kv_store(ctx->ns, ctx->qpair, key, (uint8_t)strlen(key),
				buf, value_len, io_complete, ctx, 0);
	if (rc != 0) {
		fprintf(stderr, "spdk_nvme_kv_store('%s') submit failed: %d\n", key, rc);
		return -1;
	}
	return wait_for_completion(ctx);
}

/* Read the EAL overrides this image needs out of the environment. With none of
 * them set the binary behaves exactly as an in-tree SPDK test app would. */
static void
apply_env_opts(struct spdk_env_opts *opts)
{
	const char *cpumask = getenv("KV_HOST_CPUMASK");

	/* A plain container has no hugepages unless it is privileged or
	 * /dev/hugepages is mounted with pages already reserved -- the same case
	 * entrypoint.sh's --no-huge fallback exists for. Without this the host
	 * dies at DPDK init before it ever reaches the vfio-user socket. */
	if (getenv("KV_HOST_NO_HUGE") != NULL) {
		const char *mem_size = getenv("KV_HOST_MEM_SIZE");
		int mem_mib = mem_size != NULL ? spdk_strtol(mem_size, 10) : -1;

		opts->no_huge = true;
		opts->mem_size = mem_mib > 0 ? mem_mib : 256;
	}

	/* SPDK's default core mask is 0x1, and CPU 0 is not ours to use under a
	 * constrained cpuset -- DPDK then fails startup with "Cannot set
	 * affinity" rather than falling back to a CPU it has. That is every
	 * Slurm allocation not given core 0. */
	if (cpumask != NULL) {
		opts->core_mask = cpumask;
	}
}

int
main(int argc, char **argv)
{
	struct spdk_env_opts opts;
	struct spdk_nvme_transport_id trid = {};
	struct kv_ctx ctx = {};
	const struct spdk_nvme_kv_ns_data *kv_ns_data;
	uint32_t nsid;
	char *store_buf = NULL;
	char *retrieve_buf = NULL;
	uint8_t *list_buf = NULL;
	const uint32_t buf_len = 256;
	uint32_t i;
	int rc = 1;
	int sc;

	if (argc < 2) {
		fprintf(stderr, "Usage: %s <vfio-user-socket-dir>\n", argv[0]);
		return 1;
	}

	opts.opts_size = sizeof(opts);
	spdk_env_opts_init(&opts);
	opts.name = "kv_host";
	apply_env_opts(&opts);
	if (spdk_env_init(&opts) < 0) {
		fprintf(stderr, "Unable to initialize SPDK env\n");
		return 1;
	}

	trid.trtype = SPDK_NVME_TRANSPORT_VFIOUSER;
	snprintf(trid.traddr, sizeof(trid.traddr), "%s", argv[1]);

	if (spdk_nvme_probe(&trid, &ctx, probe_cb, attach_cb, NULL) != 0 || ctx.ctrlr == NULL) {
		fprintf(stderr, "spdk_nvme_probe() failed for '%s'\n", trid.traddr);
		goto out;
	}

	/* This controller must not claim to be multipath. Upstream SPDK sets
	 * CMIC's multi-port and multi-controller bits and every namespace's
	 * shared bit unconditionally; vfio-user-no-multipath.patch clears them for
	 * the vfio-user transport, and this is the check that it did, read back
	 * over the socket a guest uses. With them set, Linux attaches the disk
	 * through a native-multipath head, which has no PCI device behind it. */
	{
		const struct spdk_nvme_ctrlr_data *cdata = spdk_nvme_ctrlr_get_data(ctx.ctrlr);

		fprintf(stderr, "Identify Controller: cmic mports=%u mctrs=%u\n",
			cdata->cmic.mports, cdata->cmic.mctrs);
		if (cdata->cmic.mports || cdata->cmic.mctrs) {
			fprintf(stderr, "FAIL: the controller advertises multipath\n");
			goto detach;
		}
		for (nsid = spdk_nvme_ctrlr_get_first_active_ns(ctx.ctrlr); nsid != 0;
		     nsid = spdk_nvme_ctrlr_get_next_active_ns(ctx.ctrlr, nsid)) {
			struct spdk_nvme_ns *ns = spdk_nvme_ctrlr_get_ns(ctx.ctrlr, nsid);
			const struct spdk_nvme_ns_data *nsdata = ns ? spdk_nvme_ns_get_data(ns) : NULL;

			if (nsdata == NULL) {
				continue;
			}
			fprintf(stderr, "Identify Namespace %u: nmic shrns=%u\n",
				nsid, nsdata->nmic.shrns);
			if (nsdata->nmic.shrns) {
				fprintf(stderr, "FAIL: namespace %u is advertised as shared\n", nsid);
				goto detach;
			}
		}
	}

	/* Find the first KV namespace. Picking it by CSI and not by NSID is what
	 * makes this safe to run against a mixed controller: KV Store and
	 * Retrieve are opcodes 01h and 02h, the same numbers as block Write and
	 * Read, so a KV command aimed at an LBA namespace is not rejected -- it
	 * executes as a block write with the key dwords read as LBA fields. */
	for (nsid = spdk_nvme_ctrlr_get_first_active_ns(ctx.ctrlr); nsid != 0;
	     nsid = spdk_nvme_ctrlr_get_next_active_ns(ctx.ctrlr, nsid)) {
		struct spdk_nvme_ns *ns = spdk_nvme_ctrlr_get_ns(ctx.ctrlr, nsid);

		if (ns && spdk_nvme_ns_get_csi(ns) == SPDK_NVME_CSI_KV) {
			ctx.ns = ns;
			break;
		}
	}

	if (ctx.ns == NULL) {
		fprintf(stderr, "No KV namespace found on controller\n");
		goto detach;
	}

	fprintf(stderr, "Found KV namespace nsid=%u\n", spdk_nvme_ns_get_id(ctx.ns));

	/* The KV Identify Namespace page (CNS 05h, CSI 01h), which the target
	 * answers through the passthru path. Reaching it at all proves the KV
	 * command set is wired end to end before any data command runs. */
	kv_ns_data = spdk_nvme_kv_ns_get_data(ctx.ns);
	if (kv_ns_data == NULL) {
		fprintf(stderr, "Failed to get KV namespace data\n");
		goto detach;
	}
	fprintf(stderr, "KV format[0]: kvkml=%u kvvml=%u mnks=%u\n",
		kv_ns_data->kvf[0].kvkml, kv_ns_data->kvf[0].kvvml, kv_ns_data->kvf[0].mnks);

	if (kv_ns_data->kvf[0].kvkml < strlen(g_key) ||
	    kv_ns_data->kvf[0].kvvml < sizeof(g_value)) {
		fprintf(stderr, "KV namespace limits are too small for this test: "
			"need kvkml >= %zu, kvvml >= %zu\n",
			strlen(g_key), sizeof(g_value));
		goto detach;
	}

	ctx.qpair = spdk_nvme_ctrlr_alloc_io_qpair(ctx.ctrlr, NULL, 0);
	if (ctx.qpair == NULL) {
		fprintf(stderr, "Failed to allocate IO qpair\n");
		goto detach;
	}

	/* I/O data buffers must live in DMA-registered memory for vfio-user. */
	store_buf = spdk_dma_zmalloc(buf_len, 0, NULL);
	retrieve_buf = spdk_dma_zmalloc(buf_len, 0, NULL);
	list_buf = spdk_dma_zmalloc(buf_len, 0, NULL);
	if (store_buf == NULL || retrieve_buf == NULL || list_buf == NULL) {
		fprintf(stderr, "Failed to allocate DMA buffers\n");
		rc = 1;
		goto free_qpair;
	}

	memcpy(store_buf, g_value, sizeof(g_value));
	if (store_key(&ctx, g_key, store_buf, sizeof(g_value)) != 0) {
		fprintf(stderr, "KV Store failed\n");
		rc = 1;
		goto free_qpair;
	}
	fprintf(stderr, "KV Store OK (key='%s', %zu value bytes)\n",
		g_key, sizeof(g_value));

	ctx.done = false;
	ctx.failed = false;
	rc = spdk_nvme_kv_retrieve(ctx.ns, ctx.qpair, g_key, strlen(g_key),
				   retrieve_buf, buf_len, io_complete, &ctx, 0);
	if (rc != 0 || wait_for_completion(&ctx) != 0) {
		fprintf(stderr, "KV Retrieve failed\n");
		rc = 1;
		goto free_qpair;
	}
	/* cdw0 carries the stored value length, which is how a host learns it
	 * asked with a large enough buffer. */
	if (ctx.last_cdw0 != sizeof(g_value)) {
		fprintf(stderr, "KV Retrieve length MISMATCH: cdw0=%u, expected %zu\n",
			ctx.last_cdw0, sizeof(g_value));
		rc = 1;
		goto free_qpair;
	}
	if (memcmp(retrieve_buf, g_value, sizeof(g_value)) != 0) {
		fprintf(stderr, "KV Retrieve MISMATCH:\n  got: '%s'\n  exp: '%s'\n",
			retrieve_buf, g_value);
		rc = 1;
		goto free_qpair;
	}
	fprintf(stderr, "KV Retrieve OK: %u bytes round-tripped\n", ctx.last_cdw0);

	sc = run_no_data(&ctx, spdk_nvme_kv_exist, "KV Exist (present)");
	if (sc != SPDK_NVME_SC_SUCCESS) {
		fprintf(stderr, "FAIL: Exist on present key returned sc=0x%02x, expected 0x00\n", sc);
		rc = 1;
		goto free_qpair;
	}
	fprintf(stderr, "KV Exist (present) OK: sc=0x00 (SUCCESS)\n");

	sc = run_no_data(&ctx, spdk_nvme_kv_delete, "KV Delete");
	if (sc != SPDK_NVME_SC_SUCCESS) {
		fprintf(stderr, "FAIL: Delete of present key returned sc=0x%02x, expected 0x00\n", sc);
		rc = 1;
		goto free_qpair;
	}
	fprintf(stderr, "KV Delete OK: sc=0x00 (SUCCESS)\n");

	sc = run_no_data(&ctx, spdk_nvme_kv_exist, "KV Exist (absent)");
	if (sc != SPDK_NVME_SC_KV_KEY_DOES_NOT_EXIST) {
		fprintf(stderr, "FAIL: Exist on absent key returned sc=0x%02x, expected 0x87\n", sc);
		rc = 1;
		goto free_qpair;
	}
	fprintf(stderr, "KV Exist (absent) OK: sc=0x87 (KEY_DOES_NOT_EXIST)\n");

	/* A Delete of the now-absent key must also report 87h. */
	sc = run_no_data(&ctx, spdk_nvme_kv_delete, "KV Delete (absent)");
	if (sc != SPDK_NVME_SC_KV_KEY_DOES_NOT_EXIST) {
		fprintf(stderr, "FAIL: Delete of absent key returned sc=0x%02x, expected 0x87\n", sc);
		rc = 1;
		goto free_qpair;
	}
	fprintf(stderr, "KV Delete (absent) OK: sc=0x87 (KEY_DOES_NOT_EXIST)\n");

	fprintf(stderr, "PASS: KV Store/Retrieve/Exist/Delete sequence succeeded\n");

	/* The Delete above removed g_key; the List check expects it back, so
	 * re-store it before storing the rest. */
	memcpy(store_buf, g_value, sizeof(g_value));
	if (store_key(&ctx, g_key, store_buf, sizeof(g_value)) != 0) {
		fprintf(stderr, "KV re-store of g_key before List failed\n");
		rc = 1;
		goto free_qpair;
	}

	for (i = 0; i < NUM_LIST_KEYS; i++) {
		memset(store_buf, 0, buf_len);
		store_buf[0] = 'x';
		if (store_key(&ctx, g_list_keys[i], store_buf, 1) != 0) {
			fprintf(stderr, "KV Store of list key '%s' failed\n", g_list_keys[i]);
			rc = 1;
			goto free_qpair;
		}
	}
	fprintf(stderr, "Stored %u additional keys for List\n", (unsigned)NUM_LIST_KEYS);

	/* List from the beginning (NULL start key). */
	memset(list_buf, 0, buf_len);
	ctx.done = false;
	ctx.failed = false;
	rc = spdk_nvme_kv_list(ctx.ns, ctx.qpair, NULL, 0, list_buf, buf_len,
			       io_complete, &ctx);
	if (rc != 0 || wait_for_completion(&ctx) != 0) {
		fprintf(stderr, "KV List failed\n");
		rc = 1;
		goto free_qpair;
	}

	/* Parse the return data structure: 4-byte NRK, then per key
	 * { 2-byte KL, key bytes, pad to 4-byte boundary }. Verify every key we
	 * expect (g_key + the list keys) is present. */
	{
		uint32_t nrk, off = 4, found = 0, expected = NUM_LIST_KEYS + 1;
		const char *all_keys[NUM_LIST_KEYS + 1];
		uint8_t all_lens[NUM_LIST_KEYS + 1];
		bool seen[NUM_LIST_KEYS + 1] = { false };
		uint32_t j;

		/* Every key is stored with strlen, i.e. without its NUL, so List
		 * reports them at strlen length. */
		all_keys[0] = g_key;
		all_lens[0] = (uint8_t)strlen(g_key);
		for (j = 0; j < NUM_LIST_KEYS; j++) {
			all_keys[j + 1] = g_list_keys[j];
			all_lens[j + 1] = (uint8_t)strlen(g_list_keys[j]);
		}

		memcpy(&nrk, list_buf, sizeof(nrk));
		fprintf(stderr, "KV List returned NRK=%u\n", nrk);

		for (i = 0; i < nrk && off + 2 <= buf_len; i++) {
			uint16_t kl;

			memcpy(&kl, list_buf + off, sizeof(kl));
			off += sizeof(kl);
			if (off + kl > buf_len) {
				break;
			}
			for (j = 0; j < expected; j++) {
				if (!seen[j] && all_lens[j] == kl &&
				    memcmp(list_buf + off, all_keys[j], kl) == 0) {
					seen[j] = true;
					found++;
					break;
				}
			}
			/* Advance past the key and pad to the 4-byte boundary. */
			off += kl;
			off = (off + 3) & ~3u;
		}

		if (nrk != expected || found != expected) {
			fprintf(stderr, "KV List MISMATCH: nrk=%u found=%u expected=%u\n",
				nrk, found, expected);
			rc = 1;
			goto free_qpair;
		}
		fprintf(stderr, "KV List OK; all %u keys returned\n", expected);
	}

	fprintf(stderr, "PASS: KV Store/Retrieve/Exist/Delete/List round-trip succeeded\n");
	rc = 0;

free_qpair:
	spdk_dma_free(store_buf);
	spdk_dma_free(retrieve_buf);
	spdk_dma_free(list_buf);
	spdk_nvme_ctrlr_free_io_qpair(ctx.qpair);
detach:
	spdk_nvme_detach(ctx.ctrlr);
out:
	spdk_env_fini();
	return rc;
}

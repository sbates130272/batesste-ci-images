#  SPDX-License-Identifier: BSD-3-Clause
#  Copyright (c) 2026 batesste-ci-images contributors.
#
# Dropped into ${SPDK_DIR}/examples/nvme/kv_host/Makefile beside kv-host.c, so
# that mk/nvme.libtest.mk links the vendored KV host the same way SPDK links
# its own example apps -- rather than this image guessing at pkg-config lines
# and whole-archive flags that change with SPDK's configure options.
#
# examples/ and not test/: mk/spdk.app.mk puts anything under examples/ into
# build/examples/, which is a path SPDK keeps stable, and `make` of the tree
# does not descend into a directory it does not know about either way.
#
# C_SRCS in mk/nvme.libtest.mk is $(APP).c, so the source has to be installed
# as kv_host.c even though this repo spells the file kv-host.c.

SPDK_ROOT_DIR := $(abspath $(CURDIR)/../../..)

APP = kv_host

include $(SPDK_ROOT_DIR)/mk/nvme.libtest.mk

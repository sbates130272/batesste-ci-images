# Local rocjitsu patches

Empty. The tree is built unmodified.

`*.patch` files placed here are applied to `rocjitsu_commit` in filename order
by the [Dockerfile](../Dockerfile), reported in `rocjitsu-build.json`, and
freeze the pin in `scripts/version-scrub.sh`. This file exists so the
directory does: the Dockerfile copies it.

The last patch carried,
`0001-check-eventfd-read-write-returns.patch`, made a `(void)::read` in
`vfio_device_host.cpp` acceptable to GCC under `-Werror`. It retired on
2026-12-08 when the build moved to `amdclang++`, which accepts the cast as
written. `git log -- ubuntu-rocm-rocjitsu/patches/` has it.

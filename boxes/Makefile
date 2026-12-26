.DEFAULT_GOAL := help
TMPDIR := $(CURDIR)/.work/tmp
# The tests start tmux, whose socket paths may have about 100 bytes. A checkout inside an environment is too deep.
TEST_TMPDIR := $(HOME)/.s/boxes
BUILDLIB := sh bootstrap/buildlib-tasks
export TMPDIR

.PHONY: help setup check lint test test-ci clean image image-lock image-qualify worker worker-lock worker-qualify bundle

help:
	@printf '%s\n' \
	  'make setup         install the pinned toolchain into .tools/bin' \
	  'make check         everything lint and test do' \
	  'make lint          type-check the XSH code' \
	  'make test          type-check and run the offline tests' \
	  'make test-ci       run make test without a network but loopback, on a Linux CI runner' \
	  'make clean         remove the toolchain links; make setup restores them' \
	  'make image         build the control host image from its package lock, on Linux with KVM' \
	  'make bundle        pack only boxes, for a host that already runs' \
	  'make image-qualify boot the newest image in QEMU and check it over IPv6-only internet' \
	  'make image-lock    resolve the packages of the image again and rewrite the lock' \
	  'make worker        build the disk of a leased machine from its package lock, on Linux with KVM or a Mac' \
	  'make worker-qualify start the newest one in QEMU and watch it work and end' \
	  'make worker-lock   resolve the packages of that disk again and rewrite its lock'

$(TMPDIR) $(TEST_TMPDIR):
	@mkdir -p "$@"

setup: | $(TMPDIR)
	@$(BUILDLIB) tools/setup.xsh

check lint test: TMPDIR := $(TEST_TMPDIR)
check lint test image image-lock image-qualify worker worker-lock worker-qualify bundle: | $(TMPDIR) $(TEST_TMPDIR)
	@$(BUILDLIB) tools/tasks.xsh run $@

# Hosted runners let only root create a network namespace. Their sudo-rs cannot keep the whole
# environment, so keep the variables that locate the runtime make setup cached. A new namespace has its loopback down,
# and the tests of receipts talk to a server on it.
test-ci:
	@sudo --preserve-env=RUNNER_TEMP,XDG_CACHE_HOME unshare --net -- sh -c 'ip link set lo up && exec "$$@"' sh sudo --preserve-env=RUNNER_TEMP,XDG_CACHE_HOME --user "$$(id -un)" $(MAKE) test

clean:
	@rm -rf .tools

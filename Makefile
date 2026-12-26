TMPDIR := $(CURDIR)/.work/tmp
XSHT := sh bootstrap/pinned xsht
IAC_SIBLINGS ?= $(HOME)/repos
export TMPDIR

.PHONY: deploy-units check-prereqs check xsh-check models test inventory observe accept-observe status accept-ledger artifacts accept-artifacts engine accept-engine render accept-scope discover-drill accept-life coverage accept-inventory delegation accept-delegation close accept-close cloud-compare

check-prereqs:
	@sh bootstrap/pinned xsh tools/prereqs.xsh --

check: check-prereqs xsh-check
	sh bin/iac validate

xsh-check:
	mkdir -p "$(TMPDIR)"
	$(XSHT) check bin/iac.xsh lib tests/xsh tests/models tests/delegation tests/drills tools/*.xsh
	mkdir -p .work/tmp
	TMPDIR="$(CURDIR)/.work/tmp" $(XSHT) test tests/xsh/

models:
	mkdir -p "$(TMPDIR)"
	$(XSHT) test --timeout 10m tests/models/

test: check

inventory:
	sh bin/iac inventory

observe:
	mkdir -p "$(CURDIR)/.work/obs"
	sh bin/iac observe --out "$(CURDIR)/.work/obs"

accept-observe:
	mkdir -p "$(CURDIR)/.work/obs"
	sh bin/iac observe --out "$(CURDIR)/.work/obs"
	sh bin/iac observe --check --out "$(CURDIR)/.work/obs"

status:
	sh bin/iac status

artifacts:
	sh bin/iac artifacts

accept-artifacts:
	sh bin/iac artifacts --verify

engine:
	mkdir -p "$(TMPDIR)"
	TMPDIR="$(TMPDIR)" $(XSHT) test test-plan.xsh
	TMPDIR="$(TMPDIR)" $(XSHT) test test-lock.xsh

accept-engine: engine

render:
	sh bin/iac render --scope "$(SCOPE)"

accept-scope:
	sh bin/iac accept --scope "$(SCOPE)"

accept-life:
	mkdir -p "$(CURDIR)/.work"
	sh bootstrap/pinned xsh tests/drills/life_native.xsh

discover-drill:
	sh bootstrap/pinned xsh tools/discover.xsh -- --drill

accept-ledger:
	mkdir -p "$(CURDIR)/.work/obs"
	sh bin/iac observe --out "$(CURDIR)/.work/obs"
	sh bin/iac status --check --obs "$(CURDIR)/.work/obs"

coverage:
	mkdir -p "$(TMPDIR)"
	TMPDIR="$(TMPDIR)" $(XSHT) test test-coverage.xsh

accept-inventory: accept-ledger coverage

delegation:
	mkdir -p "$(TMPDIR)"
	cd tests/delegation && IAC_REQUIRE_SIBLINGS=1 IAC_SIBLINGS="$(IAC_SIBLINGS)" TMPDIR="$(TMPDIR)" sh "$(CURDIR)/bootstrap/pinned" xsht test

accept-delegation: check-prereqs delegation

close:
	mkdir -p "$(TMPDIR)"
	IAC_SIBLINGS="$(IAC_SIBLINGS)" sh bootstrap/pinned xsh tools/close.xsh --

accept-close: close

cloud-compare:
	mkdir -p "$(TMPDIR)"
	sh bootstrap/pinned xsh tools/cloud_compare.xsh --

deploy-units:
	@test -n '$(TARGET)' || { echo 'usage: make deploy-units TARGET=WORKLOAD:ENVIRONMENT' >&2; exit 2; }
	sh tools/deploy-units.sh '$(TARGET)'

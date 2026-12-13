PYTHON ?= python3
PY := PYTHONDONTWRITEBYTECODE=1 $(PYTHON)
TMPDIR := $(CURDIR)/.work/tmp
XSHT := sh bootstrap/pinned xsht
IAC_SIBLINGS ?= $(HOME)/repos
export TMPDIR

.PHONY: deploy-units check-prereqs check xsh-check parity test inventory observe accept-observe status accept-ledger artifacts accept-artifacts engine accept-engine render accept-scope discover-drill accept-life coverage accept-inventory delegation accept-delegation close accept-close version

version:
	printf 'REVISION = "%s"\n' "$$(git rev-parse --short=12 HEAD 2>/dev/null || echo unknown)" > tools/iac/_version.py

check-prereqs:
	@PYTHON="$(PYTHON)" sh bootstrap/pinned xsh tools/prereqs.xsh --

check: version check-prereqs xsh-check
	mkdir -p "$(TMPDIR)"
	IAC_SIBLINGS="$(IAC_SIBLINGS)" $(PY) -m unittest discover -s tests -t . -v
	$(PY) -m tools.iac validate

parity:
	sh tests/parity.sh
	sh tests/workflow-parity.sh

xsh-check:
	mkdir -p "$(TMPDIR)"
	$(XSHT) check bin/iac.xsh lib tests/xsh tests/delegation tests/drills tools/*.xsh
	mkdir -p .work/tmp
	TMPDIR="$(CURDIR)/.work/tmp" $(XSHT) test

test: check

inventory:
	sh bin/iac inventory

observe: version
	mkdir -p "$(CURDIR)/.work/obs"
	sh bin/iac observe --out "$(CURDIR)/.work/obs"

accept-observe: version
	mkdir -p "$(CURDIR)/.work/obs"
	sh bin/iac observe --out "$(CURDIR)/.work/obs"
	sh bin/iac observe --check --out "$(CURDIR)/.work/obs"

status:
	sh bin/iac status

artifacts:
	sh bin/iac artifacts

accept-artifacts: version
	sh bin/iac artifacts --verify

engine:
	mkdir -p "$(TMPDIR)"
	TMPDIR="$(TMPDIR)" $(XSHT) test test-plan.xsh
	TMPDIR="$(TMPDIR)" $(XSHT) test test-lock.xsh

accept-engine: version engine

render:
	sh bin/iac render --scope "$(SCOPE)"

accept-scope: version
	sh bin/iac accept --scope "$(SCOPE)"

accept-life: version
	mkdir -p "$(CURDIR)/.work"
	PYTHON="$(PYTHON)" sh bootstrap/pinned xsh tests/drills/life_native.xsh

discover-drill: version
	sh bootstrap/pinned xsh tools/discover.xsh -- --drill

accept-ledger: version
	mkdir -p "$(CURDIR)/.work/obs"
	sh bin/iac observe --out "$(CURDIR)/.work/obs"
	sh bin/iac status --check --obs "$(CURDIR)/.work/obs"

coverage:
	mkdir -p "$(TMPDIR)"
	TMPDIR="$(TMPDIR)" $(XSHT) test test-coverage.xsh

accept-inventory: version accept-ledger coverage

delegation:
	mkdir -p "$(TMPDIR)"
	cd tests/delegation && IAC_REQUIRE_SIBLINGS=1 IAC_SIBLINGS="$(IAC_SIBLINGS)" TMPDIR="$(TMPDIR)" sh "$(CURDIR)/bootstrap/pinned" xsht test

accept-delegation: version check-prereqs delegation

close:
	mkdir -p "$(TMPDIR)"
	IAC_SIBLINGS="$(IAC_SIBLINGS)" sh bootstrap/pinned xsh tools/close.xsh --

accept-close: version close

deploy-units:
	@test -n '$(TARGET)' || { echo 'usage: make deploy-units TARGET=WORKLOAD:ENVIRONMENT' >&2; exit 2; }
	sh tools/deploy-units.sh '$(TARGET)'

.PHONY: clean
clean:
	@for parent in ./tools ./tools/iac; do \
	  if test -L "$$parent"; then \
	    printf 'make clean: %s must be a local directory\n' "$$parent" >&2; exit 1; \
	  fi; \
	done
	@for artifact in ./tools/iac/_version.py; do \
	  if test -L "$$artifact" || { test -e "$$artifact" && ! test -f "$$artifact"; }; then \
	    printf 'make clean: %s must be a local build output\n' "$$artifact" >&2; exit 1; \
	  fi; \
	done
	rm -rf -- ./tools/iac/_version.py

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
	@command -v "$(PYTHON)" >/dev/null 2>&1 || { printf 'check-prereqs: %s is not on PATH; Python 3.12 or newer is required\n' "$(PYTHON)" >&2; exit 1; }
	@$(PY) -m tools.iac.prereqs

check: version check-prereqs xsh-check
	mkdir -p "$(TMPDIR)"
	IAC_SIBLINGS="$(IAC_SIBLINGS)" $(PY) -m unittest discover -s tests -t . -v
	$(PY) -m tools.iac validate

parity:
	sh tests/parity.sh

xsh-check:
	mkdir -p "$(TMPDIR)"
	$(XSHT) check bin/iac.xsh lib tests/xsh tests/drills
	mkdir -p .work/tmp
	TMPDIR="$(CURDIR)/.work/tmp" $(XSHT) test

test: check

inventory:
	$(PY) -m tools.iac inventory

observe: version
	mkdir -p "$(CURDIR)/.work/obs"
	$(PY) -m tools.iac observe --out "$(CURDIR)/.work/obs"

accept-observe: version
	mkdir -p "$(CURDIR)/.work/obs"
	$(PY) -m tools.iac observe --out "$(CURDIR)/.work/obs"
	$(PY) -m tools.iac observe --check --out "$(CURDIR)/.work/obs"

status:
	$(PY) -m tools.iac status

artifacts:
	$(PY) -m tools.iac artifacts

accept-artifacts: version
	$(PY) -m tools.iac artifacts --verify

engine:
	$(PY) -m unittest tests.test_plan tests.test_lock -v

accept-engine: version engine

render:
	$(PY) -m tools.iac render --scope $(SCOPE)

accept-scope: version
	$(PY) -m tools.iac accept --scope $(SCOPE)

accept-life: version
	mkdir -p "$(CURDIR)/.work"
	PYTHON="$(PYTHON)" sh bootstrap/pinned xsh tests/drills/life_native.xsh

discover-drill: version
	$(PY) -m tools.iac.adapters.discover --drill

accept-ledger: version
	mkdir -p "$(CURDIR)/.work/obs"
	$(PY) -m tools.iac observe --out "$(CURDIR)/.work/obs"
	$(PY) -m tools.iac status --check --obs "$(CURDIR)/.work/obs"

coverage:
	$(PY) -m unittest tests.test_coverage -v

accept-inventory: version accept-ledger coverage

delegation:
	mkdir -p "$(TMPDIR)"
	IAC_REQUIRE_SIBLINGS=1 IAC_SIBLINGS="$(IAC_SIBLINGS)" $(PY) -m unittest tests.test_delegation -v

accept-delegation: version check-prereqs delegation

close:
	mkdir -p "$(TMPDIR)"
	IAC_SIBLINGS="$(IAC_SIBLINGS)" $(PY) -m tools.iac.close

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

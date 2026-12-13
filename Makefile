PYTHON ?= python3
PY := PYTHONDONTWRITEBYTECODE=1 $(PYTHON)
TMPDIR := $(CURDIR)/.work/tmp
IAC_SIBLINGS ?= $(HOME)/repos
export TMPDIR

.PHONY: check-prereqs check test inventory observe accept-observe status accept-ledger artifacts accept-artifacts engine accept-engine render accept-scope discover-drill accept-life coverage accept-inventory drill accept-drill recovery accept-recovery delegation accept-delegation cutover accept-cutover close accept-close version

version:
	printf 'REVISION = "%s"\n' "$$(git rev-parse --short=12 HEAD 2>/dev/null || echo unknown)" > tools/iac/_version.py

check-prereqs:
	@command -v "$(PYTHON)" >/dev/null 2>&1 || { printf 'check-prereqs: %s is not on PATH; Python 3.12 or newer is required\n' "$(PYTHON)" >&2; exit 1; }
	@$(PY) -m tools.iac.prereqs

check: version check-prereqs
	mkdir -p "$(TMPDIR)"
	IAC_SIBLINGS="$(IAC_SIBLINGS)" $(PY) -m unittest discover -s tests -t . -v
	$(PY) -m tools.iac validate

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
	$(PY) -m tests.drills.life_native

discover-drill: version
	$(PY) -m tools.iac.adapters.discover --drill

accept-ledger: version
	mkdir -p "$(CURDIR)/.work/obs"
	$(PY) -m tools.iac observe --out "$(CURDIR)/.work/obs"
	$(PY) -m tools.iac status --check --obs "$(CURDIR)/.work/obs"

coverage:
	$(PY) -m unittest tests.test_coverage -v

accept-inventory: version accept-ledger coverage

drill:
	mkdir -p "$(TMPDIR)"
	$(PY) -m unittest discover -s tests/drills -t . -v

accept-drill: version drill
	mkdir -p "$(CURDIR)/.work/drill"
	$(PY) -m tools.iac recover --work "$(CURDIR)/.work/drill"

recovery:
	mkdir -p "$(TMPDIR)"
	$(PY) -m unittest discover -s tests/drills -t . -v
	mkdir -p "$(CURDIR)/.work/drill"
	$(PY) -m tools.iac recover --work "$(CURDIR)/.work/drill" --require-real

accept-recovery: version recovery

delegation:
	mkdir -p "$(TMPDIR)"
	IAC_REQUIRE_SIBLINGS=1 IAC_SIBLINGS="$(IAC_SIBLINGS)" $(PY) -m unittest tests.test_delegation -v

accept-delegation: version check-prereqs delegation

cutover:
	mkdir -p "$(TMPDIR)"
	$(PY) -m tools.iac.cutover --scope $(SCOPE)

accept-cutover: version cutover

close:
	mkdir -p "$(TMPDIR)"
	IAC_SIBLINGS="$(IAC_SIBLINGS)" $(PY) -m tools.iac.close

accept-close: version close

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

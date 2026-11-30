PYTHON ?= python3
PY := PYTHONDONTWRITEBYTECODE=1 $(PYTHON)
TMPDIR := $(CURDIR)/.work/tmp
IAC_SIBLINGS ?= $(HOME)/repos
PYTHON_MIN := 3.12
JAQ_MIN := 3.0.0
JAQ_PIN := 3.2.0
export TMPDIR

.PHONY: check-prereqs check inventory observe accept-observe status accept-ledger artifacts accept-artifacts engine accept-engine render accept-scope discover-drill coverage accept-inventory drill accept-drill recovery accept-recovery delegation accept-delegation cutover accept-cutover close accept-close version

version:
	printf 'REVISION = "%s"\n' "$$(git rev-parse --short=12 HEAD 2>/dev/null || echo unknown)" > tools/iac/_version.py

check-prereqs:
	@set -eu; \
	if ! command -v "$(PYTHON)" >/dev/null 2>&1; then \
		printf 'check-prereqs: %s is not on PATH; Python %s or newer is required\n' "$(PYTHON)" "$(PYTHON_MIN)" >&2; \
		exit 1; \
	fi; \
	python_version=$$("$(PYTHON)" --version 2>&1 | sed -n 's/^Python //p'); \
	if ! awk -v have="$$python_version" -v need="$(PYTHON_MIN)" 'BEGIN { if (split(have, h, ".") < 2 || split(need, n, ".") < 2) exit 1; exit !((h[1] + 0 > n[1] + 0) || (h[1] + 0 == n[1] + 0 && h[2] + 0 >= n[2] + 0)) }'; then \
		printf 'check-prereqs: %s is %s; Python %s or newer is required\n' "$(PYTHON)" "$${python_version:-unknown}" "$(PYTHON_MIN)" >&2; \
		exit 1; \
	fi; \
	if ! command -v jaq >/dev/null 2>&1; then \
		printf 'check-prereqs: jaq is not on PATH; jaq %s or newer is required (pinned %s)\n' "$(JAQ_MIN)" "$(JAQ_PIN)" >&2; \
		exit 1; \
	fi; \
	jaq_version=$$(jaq --version | sed -n 's/^jaq //p'); \
	if [ -z "$$jaq_version" ] || ! awk -v have="$$jaq_version" -v need="$(JAQ_MIN)" 'BEGIN { if (split(have, h, ".") < 3 || split(need, n, ".") < 3) exit 1; for (i = 1; i <= 3; i++) { if (h[i] + 0 > n[i] + 0) exit 0; if (h[i] + 0 < n[i] + 0) exit 1 } exit 0 }'; then \
		printf 'check-prereqs: jaq %s is not supported; jaq %s or newer is required (pinned %s)\n' "$${jaq_version:-unknown}" "$(JAQ_MIN)" "$(JAQ_PIN)" >&2; \
		exit 1; \
	fi; \
	printf 'check-prereqs: %s %s, jaq %s\n' "$(PYTHON)" "$$python_version" "$$jaq_version"

check: version check-prereqs
	mkdir -p "$(TMPDIR)"
	IAC_SIBLINGS="$(IAC_SIBLINGS)" $(PY) -m unittest discover -s tests -t . -v
	$(PY) -m tools.iac validate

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

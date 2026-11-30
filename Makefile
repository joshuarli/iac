PYTHON ?= python3
PY := PYTHONDONTWRITEBYTECODE=1 $(PYTHON)
TMPDIR := $(CURDIR)/.work/tmp
export TMPDIR

.PHONY: check inventory observe accept-observe version

version:
	printf 'REVISION = "%s"\n' "$$(git rev-parse --short=12 HEAD 2>/dev/null || echo unknown)" > tools/iac/_version.py

check: version
	mkdir -p "$(TMPDIR)"
	$(PY) -m unittest discover -s tests -t . -v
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

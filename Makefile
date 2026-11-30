PYTHON ?= python3
PY := PYTHONDONTWRITEBYTECODE=1 $(PYTHON)
TMPDIR := $(CURDIR)/.work/tmp
export TMPDIR

.PHONY: check inventory version

version:
	printf 'REVISION = "%s"\n' "$$(git rev-parse --short=12 HEAD 2>/dev/null || echo unknown)" > tools/iac/_version.py

check: version
	mkdir -p "$(TMPDIR)"
	$(PY) -m unittest discover -s tests -t . -v
	$(PY) -m tools.iac validate

inventory:
	$(PY) -m tools.iac inventory

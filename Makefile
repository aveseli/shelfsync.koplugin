LUAJIT ?= luajit
PYTHON ?= python3

.PHONY: test

test:
	@set -e; for module in shelfsync.koplugin/*.lua; do $(LUAJIT) -b "$$module" /dev/null; done
	@set -e; for spec in spec/*_spec.lua; do echo "== $$spec"; $(LUAJIT) "$$spec"; done
	$(PYTHON) -m py_compile archive_existing.py

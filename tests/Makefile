# SPDX-License-Identifier: GPL-3.0-or-later
# Test runner targets for ecef.
# Usage:
#   make -C tests test        # run Tier-1 hermetic E2E suites
#   make -C tests tier1       # same as test
#   make -C tests tier2       # run Tier-2 stress suites
#   make -C tests all         # run Tier-1 + Tier-2
#   make -C tests bench       # run ecef vs Chrome benchmark

PYTHON ?= python3

.PHONY: test tier1 tier2 all bench

test: tier1

tier1:
	$(PYTHON) run-suite.py --tier 1

tier2:
	$(PYTHON) run-suite.py --tier 2

all:
	$(PYTHON) run-suite.py --tier all

bench:
	$(PYTHON) ../bench/bench.py

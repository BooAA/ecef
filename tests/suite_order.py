#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""Shared suite scheduling order helper for ecef test runners."""

from __future__ import annotations


def suite_schedule_group(suite: str) -> int:
    """Return scheduling group order for parallel test runs.

    1 = headless EWM pwayl suites, 2 = X11 / general suites,
    3 = EXWM and EWM PGTK suites.
    """
    if suite.endswith("-pwayl") or suite.endswith("@ewm-pwayl"):
        return 1
    if "@exwm" in suite or suite.startswith("exwm-") or suite == "fullscreen-exwm":
        return 3
    if suite.startswith("ewm-") or suite == "hidden-resources-ewm" or suite.endswith("@ewm-pgtk"):
        return 3
    return 2

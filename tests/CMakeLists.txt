# SPDX-License-Identifier: GPL-3.0-or-later
# CTest integration for ecef E2E suites (include via add_subdirectory(tests)).

find_package(Python3 COMPONENTS Interpreter REQUIRED)

add_test(
    NAME ecef-e2e-tier1
    COMMAND ${Python3_EXECUTABLE} ${CMAKE_CURRENT_SOURCE_DIR}/run-suite.py --tier 1
    WORKING_DIRECTORY ${CMAKE_CURRENT_SOURCE_DIR}
)
set_tests_properties(ecef-e2e-tier1 PROPERTIES
    TIMEOUT 600
    LABELS "e2e;tier1"
)

add_test(
    NAME ecef-e2e-tier2
    COMMAND ${Python3_EXECUTABLE} ${CMAKE_CURRENT_SOURCE_DIR}/run-suite.py --tier 2
    WORKING_DIRECTORY ${CMAKE_CURRENT_SOURCE_DIR}
)
set_tests_properties(ecef-e2e-tier2 PROPERTIES
    TIMEOUT 600
    LABELS "e2e;tier2"
)

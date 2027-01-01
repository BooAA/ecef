# SPDX-License-Identifier: GPL-3.0-or-later
cmake_minimum_required(VERSION 3.22)
project(ecef LANGUAGES C CXX)

if(NOT CMAKE_BUILD_TYPE AND NOT CMAKE_CONFIGURATION_TYPES)
    set(CMAKE_BUILD_TYPE "Release" CACHE STRING
        "Build type (Debug, Release, RelWithDebInfo, MinSizeRel)" FORCE)
    set_property(CACHE CMAKE_BUILD_TYPE PROPERTY STRINGS
        "Debug" "Release" "RelWithDebInfo" "MinSizeRel")
endif()

function(_ecef_pick_newest_cef _out_var _glob_pattern)
    file(GLOB _candidates "${_glob_pattern}" ${ARGN})
    set(_tagged "")
    foreach(_cand IN LISTS _candidates)
        set(_ts "")
        get_filename_component(_parent "${_cand}" DIRECTORY)
        if(EXISTS "${_parent}/BUILD-MANIFEST")
            file(READ "${_parent}/BUILD-MANIFEST" _manifest)
            if(_manifest MATCHES "build_date_utc:[ \t]*([0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]T[0-9][0-9]:[0-9][0-9]:[0-9][0-9]Z)")
                set(_ts "${CMAKE_MATCH_1}")
            endif()
        endif()
        if("${_ts}" STREQUAL "" AND EXISTS "${_cand}/Release/libcef.so")
            file(TIMESTAMP "${_cand}/Release/libcef.so" _ts "%Y-%m-%dT%H:%M:%SZ" UTC)
        endif()
        if("${_ts}" STREQUAL "")
            file(TIMESTAMP "${_cand}" _ts "%Y-%m-%dT%H:%M:%SZ" UTC)
        endif()
        list(APPEND _tagged "${_ts}|${_cand}")
    endforeach()
    if(_tagged)
        list(SORT _tagged)
        list(GET _tagged -1 _best)
        string(REGEX REPLACE "^[^|]*\\|" "" _best_path "${_best}")
        set(${_out_var} "${_best_path}" PARENT_SCOPE)
    else()
        set(${_out_var} "" PARENT_SCOPE)
    endif()
endfunction()

option(ECEF_ALLOW_STOCK_CEF "Allow unpatched / stock CEF without matching BUILD-MANIFEST" OFF)

# Version string embedded in ecef-host --version and HELLO_REPLY.
if(NOT DEFINED ECEF_VERSION OR "${ECEF_VERSION}" STREQUAL "")
    set(_ecef_el_ver "1.6.0")
    # WHY `ecef-version' and not the `Version:' header: the header changes
    # only in the release commit that pins the native bundle (ADR-024).
    if(EXISTS "${CMAKE_CURRENT_SOURCE_DIR}/lisp/ecef.el")
        file(STRINGS "${CMAKE_CURRENT_SOURCE_DIR}/lisp/ecef.el" _ecef_el_ver_line
             REGEX "^\\(defconst ecef-version \"[^\"]+\"" LIMIT_COUNT 1)
        if(_ecef_el_ver_line MATCHES "\"([^\"]+)\"")
            set(_ecef_el_ver "${CMAKE_MATCH_1}")
        endif()
    endif()
    set(ECEF_VERSION "${_ecef_el_ver}" CACHE STRING "ecef version string")
endif()
set(ECEF_CEF_BUILD_ID "unknown")
set(ECEF_PATCH_SET "unknown")

# Locate CEF binary distribution (configurable via -DCEF_ROOT=... or env CEF_ROOT).
# If a cached CEF_ROOT no longer exists on disk, unset it and re-pick automatically.
if(DEFINED CEF_ROOT AND NOT "${CEF_ROOT}" STREQUAL "" AND NOT EXISTS "${CEF_ROOT}/cmake/FindCEF.cmake")
    message(STATUS "Cached CEF_ROOT '${CEF_ROOT}' no longer exists (missing cmake/FindCEF.cmake); re-picking")
    unset(CEF_ROOT CACHE)
    unset(CEF_ROOT)
endif()

if(NOT DEFINED CEF_ROOT OR "${CEF_ROOT}" STREQUAL "")
    if(DEFINED ENV{CEF_ROOT} AND NOT "$ENV{CEF_ROOT}" STREQUAL "")
        set(CEF_ROOT "$ENV{CEF_ROOT}" CACHE PATH "Path to CEF binary distribution" FORCE)
    else()
        _ecef_pick_newest_cef(_ecef_default_selfbuilt
            "${CMAKE_CURRENT_SOURCE_DIR}/../deps/cef/selfbuilt/*/cef_binary_*_linux64"
            "${CMAKE_CURRENT_SOURCE_DIR}/../ecef-deps/selfbuilt/*/cef_binary_*_linux64"
        )
        _ecef_pick_newest_cef(_ecef_default_prebuilt
            "${CMAKE_CURRENT_SOURCE_DIR}/../deps/cef/prebuilt/*/cef_binary_*_linux64"
            "${CMAKE_CURRENT_SOURCE_DIR}/../ecef-deps/prebuilt/*/cef_binary_*_linux64"
        )
        if(_ecef_default_selfbuilt)
            set(CEF_ROOT "${_ecef_default_selfbuilt}" CACHE PATH "Path to CEF binary distribution" FORCE)
        elseif(_ecef_default_prebuilt)
            set(CEF_ROOT "${_ecef_default_prebuilt}" CACHE PATH "Path to CEF binary distribution" FORCE)
        else()
            set(CEF_ROOT "" CACHE PATH "Path to CEF binary distribution" FORCE)
        endif()
    endif()
endif()

# Enforce release CEF parity via ${CEF_ROOT}/../BUILD-MANIFEST unless ECEF_ALLOW_STOCK_CEF=ON.
if(CEF_ROOT)
    file(GLOB _ecef_patch_files "${CMAKE_CURRENT_SOURCE_DIR}/scripts/patches/*.patch")
    if(_ecef_patch_files)
        list(SORT _ecef_patch_files COMPARE STRING)
        set(_ecef_patch_hashes "")
        foreach(_p IN LISTS _ecef_patch_files)
            file(SHA256 "${_p}" _h)
            string(APPEND _ecef_patch_hashes "${_h}\n")
        endforeach()
        string(SHA256 _ecef_patch_set_full "${_ecef_patch_hashes}")
        string(SUBSTRING "${_ecef_patch_set_full}" 0 16 _ecef_expected_patch_sha)
    else()
        set(_ecef_expected_patch_sha "none")
    endif()

    get_filename_component(_ecef_cef_root_abs "${CEF_ROOT}" ABSOLUTE)
    get_filename_component(_ecef_cef_parent "${_ecef_cef_root_abs}" DIRECTORY)
    set(_ecef_cef_manifest "${_ecef_cef_parent}/BUILD-MANIFEST")
    set(_ecef_cef_errors "")
    set(_ecef_cef_build_id "unknown")
    set(_ecef_manifest_patch_sha "")

    if(NOT EXISTS "${_ecef_cef_manifest}")
        list(APPEND _ecef_cef_errors "missing BUILD-MANIFEST at ${_ecef_cef_manifest}")
    else()
        file(READ "${_ecef_cef_manifest}" _ecef_manifest_txt)
        if(_ecef_manifest_txt MATCHES "build_id:[ \t]*([^\r\n]+)")
            set(_ecef_cef_build_id "${CMAKE_MATCH_1}")
        endif()

        if(_ecef_manifest_txt MATCHES "patch_set_sha256_16:[ \t]*([0-9a-fA-F]+|none)")
            set(_ecef_manifest_patch_sha "${CMAKE_MATCH_1}")
            if(NOT "${_ecef_manifest_patch_sha}" STREQUAL "${_ecef_expected_patch_sha}")
                list(APPEND _ecef_cef_errors
                    "patch_set_sha256_16 mismatch: CEF has '${_ecef_manifest_patch_sha}', scripts/patches/ requires '${_ecef_expected_patch_sha}'")
            endif()
        else()
            list(APPEND _ecef_cef_errors "BUILD-MANIFEST missing patch_set_sha256_16")
        endif()

        if(NOT _ecef_manifest_txt MATCHES "(^|\n)[ \t]*proprietary_codecs=true[ \t]*(\r?\n|$)")
            list(APPEND _ecef_cef_errors "BUILD-MANIFEST missing proprietary_codecs=true")
        endif()
        if(NOT _ecef_manifest_txt MATCHES "(^|\n)[ \t]*ffmpeg_branding=\"Chrome\"[ \t]*(\r?\n|$)")
            list(APPEND _ecef_cef_errors "BUILD-MANIFEST missing ffmpeg_branding=\"Chrome\"")
        endif()
    endif()

    set(ECEF_CEF_BUILD_ID "${_ecef_cef_build_id}")
    if(NOT "${_ecef_manifest_patch_sha}" STREQUAL "")
        set(ECEF_PATCH_SET "${_ecef_manifest_patch_sha}")
    elseif(ECEF_ALLOW_STOCK_CEF)
        set(ECEF_PATCH_SET "unpatched")
    else()
        set(ECEF_PATCH_SET "${_ecef_expected_patch_sha}")
    endif()

    if(_ecef_cef_errors)
        string(JOIN "\n  - " _ecef_err_msg ${_ecef_cef_errors})
        if(ECEF_ALLOW_STOCK_CEF)
            message(WARNING
                "CEF parity check bypassed (-DECEF_ALLOW_STOCK_CEF=ON) for ${CEF_ROOT}:\n"
                "  - ${_ecef_err_msg}")
        else()
            message(FATAL_ERROR
                "CEF distribution at '${CEF_ROOT}' does not match release build parity:\n"
                "  - ${_ecef_err_msg}\n"
                "Run 'make cef' to build matching CEF, point CEF_ROOT at a matching\n"
                "self-built distribution, or pass -DECEF_ALLOW_STOCK_CEF=ON to override.")
        endif()
    else()
        message(STATUS "CEF build_id: ${_ecef_cef_build_id} (patch_set=${_ecef_expected_patch_sha}, codecs=Chrome)")
    endif()
endif()

enable_testing()

add_subdirectory(module)
add_subdirectory(host)

# Prefer pinned test-emacs notk build or sibling development Emacs build, else Emacs on PATH.
find_program(EMACS_EXECUTABLE NAMES emacs
    HINTS
        "$ENV{ECEF_EWM_EMACS_DIR}/notk/bin"
        "$ENV{HOME}/.cache/ecef-test-emacs/notk/bin"
        "${CMAKE_CURRENT_SOURCE_DIR}/../build-notk/src"
    DOC "Emacs binary used to run hermetic tests")

if(EMACS_EXECUTABLE)
    add_test(
        NAME ecef-lisp-tests
        COMMAND "${EMACS_EXECUTABLE}" --batch -Q
                -l "${CMAKE_CURRENT_SOURCE_DIR}/lisp/test/test-ecef.el"
                -l "${CMAKE_CURRENT_SOURCE_DIR}/lisp/test/test-ecef-ewm.el"
                -f ert-run-tests-batch-and-exit
    )
    foreach(_suite hints-click permissions popups info-security hwdecode downloads media audio parity pwayl scroll close settings widevine polish native player)
        if(EXISTS "${CMAKE_CURRENT_SOURCE_DIR}/lisp/test/test-ecef-${_suite}.el")
            add_test(
                NAME "ecef-lisp-${_suite}-tests"
                COMMAND "${EMACS_EXECUTABLE}" --batch -Q
                        -l "${CMAKE_CURRENT_SOURCE_DIR}/lisp/test/test-ecef-${_suite}.el"
                        -f ert-run-tests-batch-and-exit
            )
        endif()
    endforeach()
    add_test(
        NAME ecef-doc-sync-test
        COMMAND "${EMACS_EXECUTABLE}" --batch -Q
                -l "${CMAKE_CURRENT_SOURCE_DIR}/tests/doc-sync-test.el"
                -f ert-run-tests-batch-and-exit
    )
endif()

add_test(
    NAME ecef-gpu-x-test
    COMMAND python3 "${CMAKE_CURRENT_SOURCE_DIR}/tests/gpu-x-test.py"
)
add_test(
    NAME ecef-release-gate-test
    COMMAND python3 "${CMAKE_CURRENT_SOURCE_DIR}/tests/release-gate-test.py"
)
add_test(
    NAME ecef-fetch-widevine-test
    COMMAND python3 "${CMAKE_CURRENT_SOURCE_DIR}/tests/fetch-widevine-test.py"
)
add_test(
    NAME ecef-doc-dev-test
    COMMAND python3 "${CMAKE_CURRENT_SOURCE_DIR}/tests/doc-dev-test.py"
)
add_test(
    NAME ecef-crash-hang-test
    COMMAND python3 "${CMAKE_CURRENT_SOURCE_DIR}/tests/crash-hang-test.py"
)
add_test(
    NAME ecef-wpt-smoke-test
    COMMAND python3 "${CMAKE_CURRENT_SOURCE_DIR}/tests/wpt-smoke/run-wpt-smoke.py" --self-test
)
add_test(
    NAME ecef-ceftests-test
    COMMAND python3 "${CMAKE_CURRENT_SOURCE_DIR}/tests/ceftests-test.py"
)
add_test(
    NAME ecef-dist-smoke-test
    COMMAND python3 "${CMAKE_CURRENT_SOURCE_DIR}/tests/test_dist_smoke.py" --self-test
)
add_test(
    NAME ecef-native-install-test
    COMMAND python3 "${CMAKE_CURRENT_SOURCE_DIR}/tests/test_native_install.py" --self-test
)
add_test(
    NAME ecef-fuzz-replay-test
    COMMAND python3 "${CMAKE_CURRENT_SOURCE_DIR}/tests/fuzz-test.py"
)
add_test(
    NAME ecef-remote-shard-test
    COMMAND python3 "${CMAKE_CURRENT_SOURCE_DIR}/tests/remote_shard_test.py"
)
add_test(
    NAME ecef-pinned-emacs-test
    COMMAND python3 "${CMAKE_CURRENT_SOURCE_DIR}/tests/pinned_emacs_test.py"
)
add_test(
    NAME ecef-test-impact-test
    COMMAND python3 "${CMAKE_CURRENT_SOURCE_DIR}/tests/test_impact_test.py"
)
add_test(
    NAME ecef-version-consistency-test
    COMMAND python3 "${CMAKE_CURRENT_SOURCE_DIR}/tests/version-consistency-test.py"
)
add_test(
    NAME ecef-ua-client-hints-test
    COMMAND python3 "${CMAKE_CURRENT_SOURCE_DIR}/tests/ua_client_hints_test.py" --self-test
)
add_test(
    NAME ecef-bench-isolation-test
    COMMAND python3 "${CMAKE_CURRENT_SOURCE_DIR}/tests/bench_chrome_isolation_test.py"
)
add_test(
    NAME ecef-harness-isolation-test
    COMMAND python3 "${CMAKE_CURRENT_SOURCE_DIR}/tests/test_harness_isolation.py"
)

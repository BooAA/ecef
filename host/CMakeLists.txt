# SPDX-License-Identifier: GPL-3.0-or-later
cmake_minimum_required(VERSION 3.22)
project(ecef-host CXX)

set(CMAKE_CXX_STANDARD 20)
set(CMAKE_CXX_STANDARD_REQUIRED ON)
set(CMAKE_CXX_EXTENSIONS OFF)

if(NOT DEFINED CEF_ROOT OR "${CEF_ROOT}" STREQUAL "")
    message(FATAL_ERROR "CEF_ROOT is not set; pass -DCEF_ROOT=/path/to/cef_binary_*")
endif()
if(NOT EXISTS "${CEF_ROOT}/cmake/FindCEF.cmake")
    message(FATAL_ERROR "CEF_ROOT (${CEF_ROOT}) does not contain cmake/FindCEF.cmake")
endif()

list(APPEND CMAKE_MODULE_PATH "${CEF_ROOT}/cmake")
find_package(CEF REQUIRED)
find_package(Threads REQUIRED)
find_package(X11 REQUIRED)

# Build libcef_dll_wrapper from CEF_ROOT
add_subdirectory("${CEF_LIBCEF_DLL_WRAPPER_PATH}" libcef_dll_wrapper)

# Logical target for libcef.so (always prefer Release when Debug is not extracted)
if(EXISTS "${CEF_LIB_DEBUG}")
    ADD_LOGICAL_TARGET("libcef_lib" "${CEF_LIB_DEBUG}" "${CEF_LIB_RELEASE}")
else()
    ADD_LOGICAL_TARGET("libcef_lib" "${CEF_LIB_RELEASE}" "${CEF_LIB_RELEASE}")
endif()

# ecef-host (browser process)
add_executable(ecef-host
    main.cpp
    host.cpp
    view.cpp
    media_sniffer.cpp
    hls_parser.cpp
    media_downloader.cpp
    diag.cpp
    vaapi_runtime_state.cpp
    ipc.cpp
    keys.cpp
    x11_embed.cpp
    xcb_filter.cpp
    wayland_clipboard.cpp
)
target_include_directories(ecef-host PRIVATE
    "${CMAKE_CURRENT_SOURCE_DIR}"
    "${CMAKE_CURRENT_SOURCE_DIR}/../protocol"
)
target_include_directories(ecef-host SYSTEM PRIVATE
    "${CEF_INCLUDE_PATH}"
)
if(NOT DEFINED ECEF_VERSION OR "${ECEF_VERSION}" STREQUAL "")
    set(ECEF_VERSION "1.3.0")
endif()
if(NOT DEFINED ECEF_CEF_BUILD_ID OR "${ECEF_CEF_BUILD_ID}" STREQUAL "")
    set(ECEF_CEF_BUILD_ID "unknown")
endif()
if(NOT DEFINED ECEF_PATCH_SET OR "${ECEF_PATCH_SET}" STREQUAL "")
    set(ECEF_PATCH_SET "unknown")
endif()
target_compile_definitions(ecef-host PRIVATE
    ECEF_VERSION_STR="${ECEF_VERSION}"
    ECEF_CEF_BUILD_ID="${ECEF_CEF_BUILD_ID}"
    ECEF_PATCH_SET="${ECEF_PATCH_SET}"
)
target_compile_options(ecef-host PRIVATE -Wall -Wextra)
add_dependencies(ecef-host libcef_dll_wrapper)
target_link_libraries(ecef-host PRIVATE
    libcef_lib
    libcef_dll_wrapper
    ${CEF_STANDARD_LIBS}
    X11::X11
    X11-xcb
    Threads::Threads
    ${CMAKE_DL_LIBS}
)
set_target_properties(ecef-host PROPERTIES
    INSTALL_RPATH "$ORIGIN"
    BUILD_WITH_INSTALL_RPATH TRUE
    ENABLE_EXPORTS ON
)

# ecef-helper (renderer / GPU / utility subprocess)
add_executable(ecef-helper
    helper_main.cpp
)
target_include_directories(ecef-helper SYSTEM PRIVATE
    "${CEF_INCLUDE_PATH}"
)
target_compile_options(ecef-helper PRIVATE -Wall -Wextra)
add_dependencies(ecef-helper libcef_dll_wrapper)
target_link_libraries(ecef-helper PRIVATE
    libcef_lib
    libcef_dll_wrapper
    ${CEF_STANDARD_LIBS}
    Threads::Threads
)
set_target_properties(ecef-helper PROPERTIES
    INSTALL_RPATH "$ORIGIN"
    BUILD_WITH_INSTALL_RPATH TRUE
)

# Symlink CEF runtime files next to ecef-host / ecef-helper so $ORIGIN works
# without copying 1.5 GB of libcef.so on every dev build.
set(_cef_bin_dir "${CEF_ROOT}/Release")
set(_cef_res_dir "${CEF_ROOT}/Resources")
set(_cef_runtime_files
    "${_cef_bin_dir}/libcef.so"
    "${_cef_bin_dir}/v8_context_snapshot.bin"
    "${_cef_bin_dir}/libvk_swiftshader.so"
    "${_cef_bin_dir}/libvulkan.so.1"
    "${_cef_bin_dir}/vk_swiftshader_icd.json"
    "${_cef_bin_dir}/chrome-sandbox"
    "${_cef_res_dir}/chrome_100_percent.pak"
    "${_cef_res_dir}/chrome_200_percent.pak"
    "${_cef_res_dir}/icudtl.dat"
    "${_cef_res_dir}/resources.pak"
    "${_cef_res_dir}/locales"
)
foreach(_f ${_cef_runtime_files})
    if(EXISTS "${_f}")
        get_filename_component(_name "${_f}" NAME)
        add_custom_command(TARGET ecef-host POST_BUILD
            COMMAND "${CMAKE_COMMAND}" -E create_symlink "${_f}" "${CMAKE_CURRENT_BINARY_DIR}/${_name}"
        )
    endif()
endforeach()

# C++ unit tests (-UNDEBUG ensures assert() can never compile out in Release)
add_executable(ecef-chromium-flags-test test/test_chromium_flags.cpp)
target_include_directories(ecef-chromium-flags-test PRIVATE "${CMAKE_CURRENT_SOURCE_DIR}")
target_compile_options(ecef-chromium-flags-test PRIVATE -Wall -Wextra -Werror -UNDEBUG)
add_test(NAME ecef-chromium-flags-test COMMAND ecef-chromium-flags-test)

add_executable(ecef-keys-test test/test_keys.cpp keys.cpp)
target_include_directories(ecef-keys-test PRIVATE "${CMAKE_CURRENT_SOURCE_DIR}")
target_include_directories(ecef-keys-test SYSTEM PRIVATE "${CEF_INCLUDE_PATH}")
target_compile_options(ecef-keys-test PRIVATE -Wall -Wextra -Werror -UNDEBUG)
add_test(NAME ecef-keys-test COMMAND ecef-keys-test)

add_executable(ecef-wayland-wire-test test/test_wayland_wire.cpp wayland_clipboard.cpp)
target_include_directories(ecef-wayland-wire-test PRIVATE "${CMAKE_CURRENT_SOURCE_DIR}")
target_compile_options(ecef-wayland-wire-test PRIVATE -Wall -Wextra -Werror -UNDEBUG)
add_test(NAME ecef-wayland-wire-test COMMAND ecef-wayland-wire-test)

add_executable(ecef-widevine-test test/test_widevine.cpp)
target_include_directories(ecef-widevine-test PRIVATE "${CMAKE_CURRENT_SOURCE_DIR}")
target_compile_options(ecef-widevine-test PRIVATE -Wall -Wextra -Werror -UNDEBUG)
add_test(NAME ecef-widevine-test COMMAND ecef-widevine-test)

add_executable(ecef-desktop-portal-test test/test_desktop_portal.cpp)
target_include_directories(ecef-desktop-portal-test PRIVATE "${CMAKE_CURRENT_SOURCE_DIR}")
target_compile_options(ecef-desktop-portal-test PRIVATE -Wall -Wextra -Werror -UNDEBUG)
target_link_libraries(ecef-desktop-portal-test PRIVATE ${CMAKE_DL_LIBS})
add_test(NAME ecef-desktop-portal-test COMMAND ecef-desktop-portal-test)

add_executable(ecef-diag-test test/test_diag.cpp vaapi_runtime_state.cpp)
target_include_directories(ecef-diag-test PRIVATE "${CMAKE_CURRENT_SOURCE_DIR}")
target_compile_options(ecef-diag-test PRIVATE -Wall -Wextra -Werror -UNDEBUG)
add_test(NAME ecef-diag-test COMMAND ecef-diag-test)

add_executable(ecef-media-test test/test_media.cpp media_sniffer.cpp hls_parser.cpp)
target_include_directories(ecef-media-test PRIVATE "${CMAKE_CURRENT_SOURCE_DIR}")
target_compile_options(ecef-media-test PRIVATE -Wall -Wextra -Werror -UNDEBUG)
target_link_libraries(ecef-media-test PRIVATE Threads::Threads)
add_test(NAME ecef-media-test COMMAND ecef-media-test)

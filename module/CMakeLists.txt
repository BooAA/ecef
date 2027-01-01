cmake_minimum_required(VERSION 3.16)
project(ecef-module C)

set(CMAKE_C_STANDARD 11)
set(CMAKE_C_STANDARD_REQUIRED ON)
set(CMAKE_C_EXTENSIONS OFF)

# Locate emacs-module.h (override with -DEMACS_INCLUDE_DIR=...)
find_path(EMACS_INCLUDE_DIR emacs-module.h
    HINTS
        "$ENV{ECEF_EWM_EMACS_DIR}/notk/include"
        "$ENV{HOME}/.cache/ecef-test-emacs/notk/include"
        "${CMAKE_CURRENT_SOURCE_DIR}/../../build-notk/src"
        "${CMAKE_CURRENT_SOURCE_DIR}/../../emacs/src"
        /usr/include
)
if(NOT EMACS_INCLUDE_DIR)
    message(FATAL_ERROR "Could not find emacs-module.h; pass -DEMACS_INCLUDE_DIR=...")
endif()

find_package(Threads REQUIRED)

add_library(ecef-module MODULE ecef-module.c)
set_target_properties(ecef-module PROPERTIES
    PREFIX ""
    OUTPUT_NAME "ecef-module"
    C_VISIBILITY_PRESET hidden
)
target_include_directories(ecef-module PRIVATE
    "${EMACS_INCLUDE_DIR}"
    "${CMAKE_CURRENT_SOURCE_DIR}/../protocol"
)
target_compile_options(ecef-module PRIVATE -Wall -Wextra -Werror)
target_link_libraries(ecef-module PRIVATE Threads::Threads ${CMAKE_DL_LIBS})

# Hermetic test dummy host
add_executable(dummy-host test/dummy-host.c)
target_include_directories(dummy-host PRIVATE
    "${CMAKE_CURRENT_SOURCE_DIR}/../protocol"
)
target_compile_options(dummy-host PRIVATE -Wall -Wextra -Werror)

enable_testing()
# Prefer the pinned test-emacs notk build or a sibling development Emacs
# build, else Emacs on PATH (same order as the top-level CMakeLists.txt).
find_program(EMACS_EXECUTABLE NAMES emacs
    HINTS
        "$ENV{ECEF_EWM_EMACS_DIR}/notk/bin"
        "$ENV{HOME}/.cache/ecef-test-emacs/notk/bin"
        "${CMAKE_CURRENT_SOURCE_DIR}/../../build-notk/src"
    DOC "Emacs binary used to run hermetic tests")
add_test(
    NAME ecef-module-tests
    COMMAND "${EMACS_EXECUTABLE}" --batch -Q
            --eval "(setq ecef-test-module-path \"$<TARGET_FILE:ecef-module>\")"
            --eval "(setq ecef-test-host-path \"$<TARGET_FILE:dummy-host>\")"
            -l "${CMAKE_CURRENT_SOURCE_DIR}/test/test-ecef-module.el"
)
add_test(
    NAME ecef-module-coalesce-tests
    COMMAND "${EMACS_EXECUTABLE}" --batch -Q
            --eval "(setq ecef-test-module-path \"$<TARGET_FILE:ecef-module>\")"
            --eval "(setq ecef-test-host-path \"$<TARGET_FILE:dummy-host>\")"
            -l "${CMAKE_CURRENT_SOURCE_DIR}/test/test-ecef-module-coalesce.el"
)

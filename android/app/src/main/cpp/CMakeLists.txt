cmake_minimum_required(VERSION 3.22.1)
project("zakoflu_native")

# ──────────────────────────────────────────────────────────────
# libFLAC 1.5.0 (vendored, BSD-3-Clause) — static library
#
# Used for single-file multithreaded FLAC encoding. The encoder is built with
# ENABLE_MULTITHREADING so FLAC__stream_encoder_set_num_threads() is effective.
# ──────────────────────────────────────────────────────────────
set(BUILD_CXXLIBS OFF CACHE BOOL "" FORCE)
set(BUILD_PROGRAMS OFF CACHE BOOL "" FORCE)
set(BUILD_EXAMPLES OFF CACHE BOOL "" FORCE)
set(BUILD_TESTING OFF CACHE BOOL "" FORCE)
set(BUILD_DOCS OFF CACHE BOOL "" FORCE)
set(BUILD_UTILS OFF CACHE BOOL "" FORCE)
set(WITH_OGG OFF CACHE BOOL "" FORCE)
set(INSTALL_MANPAGES OFF CACHE BOOL "" FORCE)
set(INSTALL_PKGCONFIG_MODULES OFF CACHE BOOL "" FORCE)
set(INSTALL_CMAKE_CONFIG_MODULE OFF CACHE BOOL "" FORCE)
set(WITH_FORTIFY_SOURCE OFF CACHE BOOL "" FORCE)
set(WITH_STACK_PROTECTOR OFF CACHE BOOL "" FORCE)
set(ENABLE_MULTITHREADING ON CACHE BOOL "" FORCE)
set(BUILD_SHARED_LIBS OFF CACHE BOOL "" FORCE)

add_subdirectory(third_party/flac EXCLUDE_FROM_ALL)

# ──────────────────────────────────────────────────────────────
# FLAC encoder (JNI bridge) — shared library
# ──────────────────────────────────────────────────────────────
add_library(flac_encoder SHARED
    flac_encoder.cpp
)

target_include_directories(flac_encoder PRIVATE
    ${CMAKE_CURRENT_SOURCE_DIR}
    ${CMAKE_CURRENT_SOURCE_DIR}/third_party/flac/include
)

target_link_libraries(flac_encoder
    FLAC
    log
    android
)

target_compile_options(flac_encoder PRIVATE
    -Wall
    -Wextra
    -Wno-unused-parameter
    -O2
    -pthread
)

set_target_properties(flac_encoder PROPERTIES
    CXX_STANDARD 17
    CXX_STANDARD_REQUIRED ON
)

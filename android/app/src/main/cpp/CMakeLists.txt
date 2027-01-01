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

# ──────────────────────────────────────────────────────────────
# libusb 1.0.30 (vendored, LGPL-2.1+) — static library
#
# Used by the Android USB DAC exclusive output path (UAC1/UAC2 isochronous
# transfers, asynchronous feedback, ring buffer).
# ──────────────────────────────────────────────────────────────
set(LIBUSB_DIR ${CMAKE_CURRENT_SOURCE_DIR}/../jni/libusb)

add_library(usb1 STATIC
    ${LIBUSB_DIR}/libusb/core.c
    ${LIBUSB_DIR}/libusb/descriptor.c
    ${LIBUSB_DIR}/libusb/hotplug.c
    ${LIBUSB_DIR}/libusb/io.c
    ${LIBUSB_DIR}/libusb/strerror.c
    ${LIBUSB_DIR}/libusb/sync.c
    ${LIBUSB_DIR}/libusb/os/linux_usbfs.c
    ${LIBUSB_DIR}/libusb/os/linux_netlink.c
    ${LIBUSB_DIR}/libusb/os/events_posix.c
    ${LIBUSB_DIR}/libusb/os/threads_posix.c
)

target_include_directories(usb1 PUBLIC
    ${LIBUSB_DIR}/android
    ${LIBUSB_DIR}/libusb
    ${LIBUSB_DIR}/libusb/os
)

target_compile_definitions(usb1 PRIVATE
    HAVE_CONFIG_H
    PLATFORM_POSIX
    _GNU_SOURCE
)

target_compile_options(usb1 PRIVATE
    -fvisibility=hidden
    -pthread
    -w
)

target_link_libraries(usb1 log)

# ──────────────────────────────────────────────────────────────
# USB DAC driver (JNI bridge) — shared library
# ──────────────────────────────────────────────────────────────
add_library(usb_dac_driver SHARED
    usb_dac_driver.cpp
)

target_include_directories(usb_dac_driver PRIVATE
    ${CMAKE_CURRENT_SOURCE_DIR}
    ${LIBUSB_DIR}/android
    ${LIBUSB_DIR}/libusb
    ${LIBUSB_DIR}/libusb/os
)

target_link_libraries(usb_dac_driver
    usb1
    log
    android
)

target_compile_options(usb_dac_driver PRIVATE
    -Wall
    -Wextra
    -Wno-unused-parameter
    -O2
    -pthread
)

set_target_properties(usb_dac_driver PROPERTIES
    CXX_STANDARD 17
    CXX_STANDARD_REQUIRED ON
)

cmake_minimum_required(VERSION 3.22.1)
project("zakoflu_usb_dac")

# ──────────────────────────────────────────────────────────────
# libusb 1.0.30 (vendored, LGPL-2.1+) — static library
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

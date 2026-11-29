cmake_minimum_required(VERSION 3.15)
project(rdpsnd-check C OBJC)

# An offline check, not a client (adr/0026, the offline lane that L1's review pointed to):
# rdpsnd-check.c loads the built-in rdpsnd channel of a FreeRDP install prefix with the argument
# vector the App's On mode passes (Scripts/test-rdpsnd.sh reads it from App/CRBridge/CRSession.mm),
# lets the prefix's own `mac` backend answer FormatSupported, replaces that backend's Open / Play /
# SetVolume / Close with recorders (so nothing ever reaches an audio device), and feeds server PDUs
# made by FreeRDP's own server-side rdpsnd encoder, whose vendored source files are compiled in.
# rdpsnd-av-probe.m is a separate, silent AVFoundation probe of the node graph rdpsnd_mac.m builds
# (run in a child process of the same binary). Scripts/test-rdpsnd.sh is the one caller, run on the
# maintainer's Mac and not in CI (adr/0026 A-8). Not part of the Xcode project. The pkg-config and rpath steps are
# Tools/cliprdr-check/CMakeLists.txt's, for the same reason: the wrapper passes the prefix's
# PHYSICAL path, so the rpath, the build directory and the binary's loaded-from-prefix guard all
# name the one config-hash directory being judged.

set(CMAKE_C_STANDARD 11)
set(CMAKE_C_STANDARD_REQUIRED ON)

if(NOT CMAKE_BUILD_TYPE)
  set(CMAKE_BUILD_TYPE RelWithDebInfo)
endif()

if(NOT DEFINED FREERDP_PREFIX)
  message(FATAL_ERROR
    "FREERDP_PREFIX is not set. Pass -DFREERDP_PREFIX=<path to a FreeRDP install prefix>; "
    "Scripts/test-rdpsnd.sh sets this automatically.")
endif()
if(NOT EXISTS "${FREERDP_PREFIX}/lib/pkgconfig")
  message(FATAL_ERROR
    "${FREERDP_PREFIX}/lib/pkgconfig does not exist -- did Scripts/build-freerdp.sh "
    "run and install successfully for this prefix?")
endif()

get_filename_component(RC_REPO_ROOT "${CMAKE_CURRENT_SOURCE_DIR}/../.." ABSOLUTE)
if(NOT DEFINED FREERDP_SOURCE)
  set(FREERDP_SOURCE "${RC_REPO_ROOT}/ThirdParty/FreeRDP")
endif()
set(RC_RDPSND_SOURCE "${FREERDP_SOURCE}/channels/rdpsnd")
if(NOT EXISTS "${RC_RDPSND_SOURCE}/server/rdpsnd_main.c" OR NOT EXISTS "${RC_RDPSND_SOURCE}/common/rdpsnd_common.c")
  message(FATAL_ERROR
    "${RC_RDPSND_SOURCE} does not hold the vendored rdpsnd sources -- is the ThirdParty/FreeRDP "
    "submodule checked out?")
endif()

# Captured before pkg_check_modules(FREERDP ...) defines its own FREERDP_PREFIX from the .pc file.
set(RC_FREERDP_PREFIX "${FREERDP_PREFIX}")
set(ENV{PKG_CONFIG_PATH} "${RC_FREERDP_PREFIX}/lib/pkgconfig")

find_package(PkgConfig REQUIRED)
pkg_check_modules(FREERDP REQUIRED freerdp3)
pkg_check_modules(FREERDP_CLIENT REQUIRED freerdp-client3)
pkg_check_modules(WINPR REQUIRED winpr3)

set(RC_UPSTREAM_SOURCES
  "${RC_RDPSND_SOURCE}/server/rdpsnd_main.c"
  "${RC_RDPSND_SOURCE}/common/rdpsnd_common.c"
)

add_executable(rdpsnd-check
  rdpsnd-check.c
  rdpsnd-av-probe.m
  ${RC_UPSTREAM_SOURCES}
)

target_include_directories(rdpsnd-check PRIVATE
  "${RC_RDPSND_SOURCE}/common"
  ${FREERDP_CLIENT_INCLUDE_DIRS}
  ${FREERDP_INCLUDE_DIRS}
  ${WINPR_INCLUDE_DIRS}
)

target_compile_options(rdpsnd-check PRIVATE
  ${FREERDP_CLIENT_CFLAGS_OTHER}
  ${FREERDP_CFLAGS_OTHER}
  ${WINPR_CFLAGS_OTHER}
)
# Warnings are this repository's business for its own files, not for the two upstream files.
set_source_files_properties(rdpsnd-check.c PROPERTIES COMPILE_OPTIONS "-Wall;-Wextra")
set_source_files_properties(rdpsnd-av-probe.m PROPERTIES COMPILE_OPTIONS "-Wall;-Wextra;-fobjc-arc;-Wno-deprecated-declarations")
set_source_files_properties(${RC_UPSTREAM_SOURCES} PROPERTIES COMPILE_OPTIONS "-w")

target_link_directories(rdpsnd-check PRIVATE
  ${FREERDP_CLIENT_LIBRARY_DIRS}
  ${FREERDP_LIBRARY_DIRS}
  ${WINPR_LIBRARY_DIRS}
)

target_link_libraries(rdpsnd-check PRIVATE
  ${FREERDP_CLIENT_LIBRARIES}
  ${FREERDP_LIBRARIES}
  ${WINPR_LIBRARIES}
  "-framework AVFoundation"
  "-framework CoreAudio"
  "-framework Foundation"
)

# rpath: rail-handshake-check's derivation and guard, unchanged (see that file).
get_filename_component(RC_BUILD_ROOT "${RC_FREERDP_PREFIX}/../../.." ABSOLUTE)
set(RC_FFMPEG_LIB_DIR "${RC_BUILD_ROOT}/deps/ffmpeg-prefix/lib")
set(RC_RPATH "${RC_FREERDP_PREFIX}/lib")
if(IS_DIRECTORY "${RC_BUILD_ROOT}/freerdp" AND IS_DIRECTORY "${RC_FFMPEG_LIB_DIR}")
  list(APPEND RC_RPATH "${RC_FFMPEG_LIB_DIR}")
else()
  message(STATUS
    "rdpsnd-check: ${RC_BUILD_ROOT} does not look like this repo's build root with an ffmpeg "
    "prefix at deps/ffmpeg-prefix/lib, so nothing was added to the rpath for it.")
endif()

set_target_properties(rdpsnd-check PROPERTIES
  INSTALL_RPATH "${RC_RPATH}"
  BUILD_WITH_INSTALL_RPATH TRUE
  RUNTIME_OUTPUT_DIRECTORY "${CMAKE_BINARY_DIR}"
)

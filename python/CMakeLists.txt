cmake_minimum_required(VERSION 4.4)
project(zicomm_python LANGUAGES C)

find_package(Python 3.15 REQUIRED COMPONENTS Interpreter Development.Module)
find_package(Threads REQUIRED)
find_program(ZIG_EXECUTABLE NAMES zig)
if(NOT ZIG_EXECUTABLE)
    message(FATAL_ERROR "Install Zig 0.16.0 and add it to PATH before building Zicomm from source.")
endif()
execute_process(
    COMMAND "${ZIG_EXECUTABLE}" version
    RESULT_VARIABLE zig_result OUTPUT_VARIABLE zig_version
    OUTPUT_STRIP_TRAILING_WHITESPACE
)
if(NOT zig_result EQUAL 0 OR NOT zig_version STREQUAL "0.16.0")
    message(FATAL_ERROR "Zicomm source builds require Zig 0.16.0 on PATH (found '${zig_version}' at ${ZIG_EXECUTABLE}).")
endif()

if(CMAKE_CROSSCOMPILING)
    message(FATAL_ERROR "Build the Zicomm wheel with a native C and Python toolchain.")
endif()

set(zig_target)
if(APPLE)
    if(NOT CMAKE_SYSTEM_PROCESSOR STREQUAL "arm64" OR
       (CMAKE_OSX_ARCHITECTURES AND NOT CMAKE_OSX_ARCHITECTURES STREQUAL "arm64"))
        message(FATAL_ERROR "Build the macOS Zicomm wheel with a native arm64 toolchain.")
    endif()
    set(deployment "${CMAKE_OSX_DEPLOYMENT_TARGET}")
    if(NOT deployment)
        set(deployment 11.0)
    endif()
    list(APPEND zig_target "-Dtarget=aarch64-macos.${deployment}")
elseif(NOT CMAKE_SYSTEM_NAME STREQUAL "Linux")
    message(FATAL_ERROR "Zicomm Python builds support Linux and macOS arm64.")
endif()

set(zicomm_source "${CMAKE_CURRENT_SOURCE_DIR}/..")
set(zicomm_prefix "${CMAKE_CURRENT_BINARY_DIR}/zicomm")
set(zicomm_archive "${zicomm_prefix}/lib/libzicomm.a")
file(GLOB_RECURSE zig_sources CONFIGURE_DEPENDS "${zicomm_source}/src/*")
add_custom_command(
    OUTPUT "${zicomm_archive}" "${zicomm_prefix}/include/zicomm/zicomm.h"
    COMMAND "${ZIG_EXECUTABLE}" build native-static
            -Doptimize=ReleaseFast -Dcpu=baseline -Dstrip=true ${zig_target}
            "-Dnative=false" "-Dtls=false" "-Dhttp2=false" "-Dwebsocket=false"
            --prefix "${zicomm_prefix}"
            --cache-dir "${CMAKE_CURRENT_BINARY_DIR}/zig-cache"
    WORKING_DIRECTORY "${zicomm_source}"
    DEPENDS ${zig_sources} "${zicomm_source}/build.zig"
            "${zicomm_source}/build.zig.zon" "${zicomm_source}/include/zicomm/zicomm.h"
    COMMENT "Building the Zicomm core with Zig ${zig_version}"
    VERBATIM
)
add_custom_target(zicomm_core DEPENDS "${zicomm_archive}" "${zicomm_prefix}/include/zicomm/zicomm.h")

Python_add_library(_native MODULE native/module.c)
add_dependencies(_native zicomm_core)
target_compile_features(_native PRIVATE c_std_11)
target_compile_definitions(_native PRIVATE Py_TARGET_ABI3T=0x030f0000)
target_include_directories(_native PRIVATE "${zicomm_prefix}/include")
target_link_libraries(_native PRIVATE "${zicomm_archive}" Threads::Threads)
set_target_properties(_native PROPERTIES C_VISIBILITY_PRESET hidden SUFFIX ".abi3t.so")
if(APPLE)
    target_compile_options(_native PRIVATE "-mmacosx-version-min=${deployment}")
    target_link_options(_native PRIVATE "-mmacosx-version-min=${deployment}" "LINKER:-exported_symbol,_PyModExport__native")
else()
    target_link_options(_native PRIVATE "LINKER:--exclude-libs,ALL")
endif()

option(ZICOMM_TEST_HOOKS "Include private ABI qualification hook" OFF)
if(ZICOMM_TEST_HOOKS)
    target_sources(_native PRIVATE native/probe.c)
    target_compile_definitions(_native PRIVATE ZICOMM_TEST_HOOKS)
endif()

install(TARGETS _native LIBRARY DESTINATION zicomm)

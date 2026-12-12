# Builds the smoke test against an extracted hermes-sdk-windows-<cpu>.zip, the way a host
# such as Minion consumes the SDK.
cmake_minimum_required(VERSION 3.21)
project(hermes_smoke LANGUAGES CXX)

set(HERMES_SDK "" CACHE PATH "Directory of an extracted hermes-sdk-windows-<cpu>.zip")

if(NOT EXISTS "${HERMES_SDK}/include/hermes/hermes.h")
    message(FATAL_ERROR "HERMES_SDK (${HERMES_SDK}) is not an extracted Minion Hermes SDK")
endif()

set(CMAKE_CXX_STANDARD 20)
set(CMAKE_CXX_STANDARD_REQUIRED ON)
# std types cross the DLL boundary, so the host uses the same release DLL runtime as hermesvm.
set(CMAKE_MSVC_RUNTIME_LIBRARY MultiThreadedDLL)

add_library(hermesvm SHARED IMPORTED)
set_target_properties(hermesvm PROPERTIES
    IMPORTED_LOCATION "${HERMES_SDK}/bin/hermesvm.dll"
    IMPORTED_IMPLIB "${HERMES_SDK}/lib/hermesvm.lib"
    INTERFACE_INCLUDE_DIRECTORIES "${HERMES_SDK}/include"
    INTERFACE_COMPILE_DEFINITIONS "HERMES_EXPORT=__declspec(dllimport)")

# The host compiles JSI itself; hermesvm.dll does not export it.
add_executable(hermes_smoke smoke.cpp "${HERMES_SDK}/include/jsi/jsi.cpp")
target_link_libraries(hermes_smoke PRIVATE hermesvm)
# C4251/C4275: Hermes' exported classes derive from and hold JSI types the host compiles.
target_compile_options(hermes_smoke PRIVATE /W3 /EHsc /utf-8 /wd4251 /wd4275)
add_custom_command(TARGET hermes_smoke POST_BUILD
    COMMAND "${CMAKE_COMMAND}" -E copy_if_different "$<TARGET_FILE:hermesvm>" "$<TARGET_FILE_DIR:hermes_smoke>")

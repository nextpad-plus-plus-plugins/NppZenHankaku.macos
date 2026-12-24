cmake_minimum_required(VERSION 3.20)
project(NppZenHankaku VERSION 1.0.0 LANGUAGES CXX OBJCXX)

set(CMAKE_CXX_STANDARD 17)
set(CMAKE_OBJCXX_STANDARD 17)
set(CMAKE_CXX_VISIBILITY_PRESET hidden)
set(CMAKE_OSX_DEPLOYMENT_TARGET "11.0")
set(CMAKE_OSX_ARCHITECTURES "arm64;x86_64")
if(NOT CMAKE_BUILD_TYPE)
    set(CMAKE_BUILD_TYPE Release CACHE STRING "" FORCE)
endif()

# Host plugin interface + Scintilla (read-only; NO host changes)
set(NPP_MACOS_DIR      "${CMAKE_SOURCE_DIR}/../../notepad-plus-plus-macos")
set(NPP_PLUGIN_INCLUDE "${NPP_MACOS_DIR}/src")
set(SCINTILLA_INCLUDE  "${NPP_MACOS_DIR}/scintilla/include")

add_library(NppZenHankaku SHARED src/NppZenHankaku.mm src/converter.cpp)
target_include_directories(NppZenHankaku PRIVATE ${NPP_PLUGIN_INCLUDE} ${SCINTILLA_INCLUDE} src)
target_link_libraries(NppZenHankaku PRIVATE "-framework Cocoa")
target_compile_options(NppZenHankaku PRIVATE
    -Wall -Wno-unused-parameter -fvisibility=hidden
    $<$<COMPILE_LANGUAGE:OBJCXX>:-fobjc-arc>)
set_target_properties(NppZenHankaku PROPERTIES PREFIX "" SUFFIX ".dylib")
target_link_options(NppZenHankaku PRIVATE "-Wl,-current_version,${PROJECT_VERSION}")

# Upstream converter unit tests, runnable via ctest.
enable_testing()
add_executable(converter_test tests/converter_test.cpp src/converter.cpp)
target_include_directories(converter_test PRIVATE src)
add_test(NAME converter_test COMMAND converter_test)

# Install: dylib + toolbar icon PNGs (light/dark pairs probed by the host).
set(PLUGIN_INSTALL_DIR "$ENV{HOME}/Library/Application Support/Nextpad++/plugins/NppZenHankaku")
install(TARGETS NppZenHankaku DESTINATION "${PLUGIN_INSTALL_DIR}")
install(FILES res/han.png res/han_dark.png res/zen.png res/zen_dark.png
        DESTINATION "${PLUGIN_INSTALL_DIR}")

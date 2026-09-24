cmake_minimum_required(VERSION 3.20)
project(hyprwssync LANGUAGES CXX)

set(CMAKE_CXX_STANDARD 23)
set(CMAKE_CXX_STANDARD_REQUIRED ON)
set(CMAKE_CXX_EXTENSIONS OFF)
set(CMAKE_POSITION_INDEPENDENT_CODE ON)

find_package(PkgConfig REQUIRED)
pkg_check_modules(HYPRLAND REQUIRED IMPORTED_TARGET hyprland)

add_library(hyprwssync SHARED src/plugin.cpp)
target_compile_options(hyprwssync PRIVATE -Wall -Wextra -Wpedantic -fPIC)
target_link_libraries(hyprwssync PRIVATE PkgConfig::HYPRLAND)
set_target_properties(hyprwssync PROPERTIES PREFIX "lib" OUTPUT_NAME "hyprwssync")

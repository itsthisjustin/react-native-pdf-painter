cmake_minimum_required(VERSION 3.13)
project(pdfannotation_strokerefiner CXX)

set(CMAKE_CXX_STANDARD 17)
set(CMAKE_CXX_STANDARD_REQUIRED ON)

# The geometry is shared with iOS: one source of truth, plain C++ under an
# Objective-C++ extension, compiled here as C++.
set(REFINER_DIR ${CMAKE_CURRENT_SOURCE_DIR}/../ios)
set(REFINER_SRC ${REFINER_DIR}/StrokeRefiner.mm)
set_source_files_properties(${REFINER_SRC} PROPERTIES LANGUAGE CXX COMPILE_FLAGS "-x c++")

add_library(strokerefiner SHARED
    src/main/cpp/StrokeRefinerJni.cpp
    ${REFINER_SRC})
target_include_directories(strokerefiner PRIVATE ${REFINER_DIR})
target_compile_options(strokerefiner PRIVATE -O2 -fvisibility=hidden)
target_link_options(strokerefiner PRIVATE "-Wl,-z,max-page-size=16384")

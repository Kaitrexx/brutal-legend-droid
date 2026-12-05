cmake_minimum_required(VERSION 3.22.1)
project("blroid")

add_library(native-lib SHARED
    native-lib.cpp
    gpu_surface.cpp
)

find_library(log-lib log)
find_library(android-lib android)
find_library(egl-lib EGL)
find_library(gles3-lib GLESv3)

target_link_libraries(native-lib
    ${log-lib}
    ${android-lib}
    ${egl-lib}
    ${gles3-lib}
    dl
)

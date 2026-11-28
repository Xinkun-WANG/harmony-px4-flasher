cmake_minimum_required(VERSION 3.16)
project(px4_usb LANGUAGES CXX)

find_package(Threads REQUIRED)
add_library(px4_usb SHARED usb_napi.cpp usb_session.cpp)
target_compile_features(px4_usb PRIVATE cxx_std_17)
target_compile_options(px4_usb PRIVATE -Wall -Wextra)
target_link_libraries(px4_usb PRIVATE libace_napi.z.so Threads::Threads)

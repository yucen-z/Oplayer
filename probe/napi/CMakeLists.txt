cmake_minimum_required(VERSION 3.5.0)
project(hego)

set(CMAKE_CXX_STANDARD 17)

# 只链接 NAPI 运行时；libhegoprobe.so 靠 dlopen 加载，不走链接期绑定
add_library(hego SHARED napi_init.cpp)

target_link_libraries(hego PUBLIC libace_napi.z.so)

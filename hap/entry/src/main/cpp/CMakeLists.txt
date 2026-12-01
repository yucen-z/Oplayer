cmake_minimum_required(VERSION 3.5.0)
project(hego)

set(CMAKE_CXX_STANDARD 17)
set(CMAKE_CXX_STANDARD_REQUIRED ON)

# ① OpenList 的 NAPI 桥（dlopen libopenlist.so + 异步工作队列 + stderr 黑匣子）
add_library(hego SHARED napi_init.cpp)
target_compile_options(hego PRIVATE -Wall -Wextra)
target_link_libraries(hego PRIVATE libace_napi.z.so)

# ② 自写 mpv 桥：原生 vo=gpu-next 直出 XComponent 窗口 + 软件渲染降级
add_library(mpvbridge SHARED mpv_bridge.cpp)
target_compile_options(mpvbridge PRIVATE -Wall -Wextra)
target_include_directories(mpvbridge PRIVATE ${CMAKE_CURRENT_SOURCE_DIR})
target_link_libraries(mpvbridge PRIVATE
    libace_napi.z.so
    libace_ndk.z.so
    libhilog_ndk.z.so
    native_window
    ${CMAKE_CURRENT_SOURCE_DIR}/../../../libs/${OHOS_ARCH}/libmpv.so
)

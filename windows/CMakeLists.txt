# Project-level configuration.
cmake_minimum_required(VERSION 3.14)
project(LingPartner LANGUAGES CXX)

# The name of the executable created for the application. Change this to change
# the on-disk name of your application.
set(BINARY_NAME "LingPartner")

# Explicitly opt in to modern CMake behaviors to avoid warnings with recent
# versions of CMake.
cmake_policy(VERSION 3.14...3.25)

# Define build configuration option.
get_property(IS_MULTICONFIG GLOBAL PROPERTY GENERATOR_IS_MULTI_CONFIG)
if(IS_MULTICONFIG)
  set(CMAKE_CONFIGURATION_TYPES "Debug;Profile;Release"
    CACHE STRING "" FORCE)
else()
  if(NOT CMAKE_BUILD_TYPE AND NOT CMAKE_CONFIGURATION_TYPES)
    set(CMAKE_BUILD_TYPE "Debug" CACHE
      STRING "Flutter build mode" FORCE)
    set_property(CACHE CMAKE_BUILD_TYPE PROPERTY STRINGS
      "Debug" "Profile" "Release")
  endif()
endif()
# Define settings for the Profile build mode.
set(CMAKE_EXE_LINKER_FLAGS_PROFILE "${CMAKE_EXE_LINKER_FLAGS_RELEASE}")
set(CMAKE_SHARED_LINKER_FLAGS_PROFILE "${CMAKE_SHARED_LINKER_FLAGS_RELEASE}")
set(CMAKE_C_FLAGS_PROFILE "${CMAKE_C_FLAGS_RELEASE}")
set(CMAKE_CXX_FLAGS_PROFILE "${CMAKE_CXX_FLAGS_RELEASE}")

# Use Unicode for all projects.
add_definitions(-DUNICODE -D_UNICODE)

# Compilation settings that should be applied to most targets.
#
# Be cautious about adding new options here, as plugins use this function by
# default. In most cases, you should add new options to specific targets instead
# of modifying this function.
function(APPLY_STANDARD_SETTINGS TARGET)
  target_compile_features(${TARGET} PUBLIC cxx_std_17)
  target_compile_options(${TARGET} PRIVATE /W4 /WX /wd"4100")
  target_compile_options(${TARGET} PRIVATE /EHsc)
  target_compile_definitions(${TARGET} PRIVATE "_HAS_EXCEPTIONS=0")
  target_compile_definitions(${TARGET} PRIVATE "$<$<CONFIG:Debug>:_DEBUG>")
endfunction()

# Flutter library and tool build rules.
set(FLUTTER_MANAGED_DIR "${CMAKE_CURRENT_SOURCE_DIR}/flutter")
add_subdirectory(${FLUTTER_MANAGED_DIR})

# Application build; see runner/CMakeLists.txt.
add_subdirectory("runner")

# The background engine registers WebRTC explicitly, without UI plugins.
# Build in a private staging directory: the upstream build extracts files
# inside the plugin, which must never overwrite the shared Flutter cache.
set(RTC_SRC "${FLUTTER_MANAGED_DIR}/ephemeral/.plugin_symlinks/flutter_webrtc")
set(RTC_STAGE "${CMAKE_BINARY_DIR}/rtc/m150.7871.09")
set(RTC_FILE "libwebrtc-win-x64-release.zip")
set(RTC_CACHE "${CMAKE_CURRENT_SOURCE_DIR}/../build/windows/rtc-deps")
set(RTC_SHA "b297072c3e38a4d16d4a5bbb32292ced6ef32d9917381549cde98d1d05c7de24")
file(READ "${RTC_SRC}/third_party/libwebrtc_version.ini" RTC_MANIFEST)
if(NOT RTC_MANIFEST MATCHES "binary_version[ ]*=[ ]*m150[.]7871[.]09")
  message(FATAL_ERROR "Update the pinned Windows WebRTC version and release checksum together.")
endif()
if(NOT EXISTS "${RTC_CACHE}/${RTC_FILE}")
  file(MAKE_DIRECTORY "${RTC_CACHE}")
  file(DOWNLOAD
    "https://github.com/webrtc-sdk/webrtc-build/releases/download/m150.7871.09/${RTC_FILE}"
    "${RTC_CACHE}/${RTC_FILE}.part"
    EXPECTED_HASH "SHA256=${RTC_SHA}" TLS_VERIFY ON TIMEOUT 120)
  file(RENAME "${RTC_CACHE}/${RTC_FILE}.part" "${RTC_CACHE}/${RTC_FILE}")
endif()
file(SHA256 "${RTC_CACHE}/${RTC_FILE}" RTC_LOCAL_SHA)
if(NOT RTC_LOCAL_SHA STREQUAL RTC_SHA)
  message(FATAL_ERROR "Unexpected Windows WebRTC archive checksum")
endif()
file(COPY "${RTC_SRC}/windows" "${RTC_SRC}/common" DESTINATION "${RTC_STAGE}")
file(COPY "${RTC_SRC}/third_party/svpng" "${RTC_SRC}/third_party/CMakeLists.txt"
     "${RTC_SRC}/third_party/libwebrtc_version.ini" DESTINATION "${RTC_STAGE}/third_party")
configure_file("${RTC_CACHE}/${RTC_FILE}" "${RTC_STAGE}/third_party/downloads/${RTC_FILE}" COPYONLY)
add_subdirectory("${RTC_STAGE}/windows" "${CMAKE_BINARY_DIR}/plugins/flutter_webrtc")
target_compile_options(flutter_webrtc_plugin PRIVATE /utf-8)
target_link_libraries(${BINARY_NAME} PRIVATE flutter_webrtc_plugin)

# === Installation ===
# Support files are copied into place next to the executable, so that it can
# run in place. This is done instead of making a separate bundle (as on Linux)
# so that building and running from within Visual Studio will work.
set(BUILD_BUNDLE_DIR "$<TARGET_FILE_DIR:${BINARY_NAME}>")
# Make the "install" step default, as it's required to run.
set(CMAKE_VS_INCLUDE_INSTALL_TO_DEFAULT_BUILD 1)
if(CMAKE_INSTALL_PREFIX_INITIALIZED_TO_DEFAULT)
  set(CMAKE_INSTALL_PREFIX "${BUILD_BUNDLE_DIR}" CACHE PATH "..." FORCE)
endif()

set(INSTALL_BUNDLE_DATA_DIR "${CMAKE_INSTALL_PREFIX}/data")
set(INSTALL_BUNDLE_LIB_DIR "${CMAKE_INSTALL_PREFIX}")

install(TARGETS ${BINARY_NAME} RUNTIME DESTINATION "${CMAKE_INSTALL_PREFIX}"
  COMPONENT Runtime)

install(FILES "${FLUTTER_ICU_DATA_FILE}" DESTINATION "${INSTALL_BUNDLE_DATA_DIR}"
  COMPONENT Runtime)

install(FILES "${FLUTTER_LIBRARY}" DESTINATION "${INSTALL_BUNDLE_LIB_DIR}"
  COMPONENT Runtime)

# Fully re-copy the assets directory on each build to avoid having stale files
# from a previous install.
set(FLUTTER_ASSET_DIR_NAME "flutter_assets")
install(CODE "
  file(REMOVE_RECURSE \"${INSTALL_BUNDLE_DATA_DIR}/${FLUTTER_ASSET_DIR_NAME}\")
  " COMPONENT Runtime)
install(DIRECTORY "${PROJECT_BUILD_DIR}/${FLUTTER_ASSET_DIR_NAME}"
  DESTINATION "${INSTALL_BUNDLE_DATA_DIR}" COMPONENT Runtime)

# Install the AOT library on non-Debug builds only.
install(FILES "${AOT_LIBRARY}" DESTINATION "${INSTALL_BUNDLE_DATA_DIR}"
  CONFIGURATIONS Profile;Release
  COMPONENT Runtime)

# 通知插件的 Dart 注册在引擎启动时即加载 DLL，缺库会让窗口进程直接退出。
install(TARGETS flutter_webrtc_plugin RUNTIME DESTINATION "${INSTALL_BUNDLE_LIB_DIR}" COMPONENT Runtime)
install(FILES ${flutter_webrtc_bundled_libraries} DESTINATION "${INSTALL_BUNDLE_LIB_DIR}" COMPONENT Runtime)
set(FLN_PLUGIN_DIR "${FLUTTER_MANAGED_DIR}/ephemeral/.plugin_symlinks/flutter_local_notifications_windows/windows")
if(EXISTS "${FLN_PLUGIN_DIR}/CMakeLists.txt")
  add_subdirectory("${FLN_PLUGIN_DIR}" "${CMAKE_BINARY_DIR}/plugins/flutter_local_notifications_windows")
  target_link_libraries(${BINARY_NAME} PRIVATE flutter_local_notifications_windows)
  install(TARGETS flutter_local_notifications_windows
    RUNTIME DESTINATION "${INSTALL_BUNDLE_LIB_DIR}" COMPONENT Runtime)
endif()

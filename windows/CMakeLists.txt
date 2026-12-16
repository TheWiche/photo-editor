# Project-level configuration.
cmake_minimum_required(VERSION 3.14)
project(estudio_foto LANGUAGES CXX)

# The name of the executable created for the application. Change this to change
# the on-disk name of your application.
set(BINARY_NAME "estudio_foto")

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


# Generated plugin build rules, which manage building the plugins and adding
# them to the application.
include(flutter/generated_plugins.cmake)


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

if(PLUGIN_BUNDLED_LIBRARIES)
  install(FILES "${PLUGIN_BUNDLED_LIBRARIES}"
    DESTINATION "${INSTALL_BUNDLE_LIB_DIR}"
    COMPONENT Runtime)
endif()

# === ONNX Runtime (background removal) ===
# The Rust engine loads onnxruntime.dll at runtime (ort "load-dynamic") from the exe directory.
# Use the DirectML build plus a matching DirectML.dll: System32 has older copies of both.
# Packages are downloaded once per build directory and verified by SHA-256.
set(ORT_DML_VERSION "1.24.4")
set(ORT_DML_SHA256 "57e9f11b73437bef7a309496135d4c1f96b1a8e9ddba60013fa27bfc1d788681")
set(DIRECTML_VERSION "1.15.4")
set(DIRECTML_SHA256 "4e7cb7ddce8cf837a7a75dc029209b520ca0101470fcdf275c1f49736a3615b9")
set(ORT_DEPS_DIR "${CMAKE_BINARY_DIR}/onnxruntime")

function(fetch_nuget_files id version sha256 out_subdir)
  set(dest "${ORT_DEPS_DIR}/${out_subdir}")
  if(EXISTS "${dest}/.complete")
    return()
  endif()
  string(TOLOWER "${id}" id_lower)
  set(pkg "${ORT_DEPS_DIR}/${id_lower}.${version}.nupkg")
  message(STATUS "Downloading ${id} ${version}")
  file(DOWNLOAD
    "https://api.nuget.org/v3-flatcontainer/${id_lower}/${version}/${id_lower}.${version}.nupkg"
    "${pkg}" EXPECTED_HASH SHA256=${sha256} TLS_VERIFY ON STATUS status)
  list(GET status 0 code)
  if(NOT code EQUAL 0)
    file(REMOVE "${pkg}")
    message(FATAL_ERROR "Download of ${id} ${version} failed: ${status}")
  endif()
  file(ARCHIVE_EXTRACT INPUT "${pkg}" DESTINATION "${dest}" PATTERNS ${ARGN})
  file(REMOVE "${pkg}")
  file(WRITE "${dest}/.complete" "${version}")
endfunction()

fetch_nuget_files(Microsoft.ML.OnnxRuntime.DirectML ${ORT_DML_VERSION} ${ORT_DML_SHA256}
  "ort-${ORT_DML_VERSION}"
  "runtimes/win-x64/native/onnxruntime.dll"
  "runtimes/win-x64/native/onnxruntime_providers_shared.dll"
  "LICENSE" "ThirdPartyNotices.txt")
fetch_nuget_files(Microsoft.AI.DirectML ${DIRECTML_VERSION} ${DIRECTML_SHA256}
  "directml-${DIRECTML_VERSION}"
  "bin/x64-win/DirectML.dll" "LICENSE.txt")

install(FILES
  "${ORT_DEPS_DIR}/ort-${ORT_DML_VERSION}/runtimes/win-x64/native/onnxruntime.dll"
  "${ORT_DEPS_DIR}/ort-${ORT_DML_VERSION}/runtimes/win-x64/native/onnxruntime_providers_shared.dll"
  "${ORT_DEPS_DIR}/directml-${DIRECTML_VERSION}/bin/x64-win/DirectML.dll"
  DESTINATION "${INSTALL_BUNDLE_LIB_DIR}"
  COMPONENT Runtime)

# Licence of the Noto Sans font embedded in the Rust engine (OFL-1.1 requires shipping it).
install(FILES "${CMAKE_CURRENT_SOURCE_DIR}/../rust/assets/fonts/OFL.txt"
  DESTINATION "${INSTALL_BUNDLE_DATA_DIR}/licenses" RENAME "NotoSans-OFL.txt"
  COMPONENT Runtime)

# Copy the native assets provided by the build.dart from all packages.
set(NATIVE_ASSETS_DIR "${PROJECT_BUILD_DIR}native_assets/windows/")
install(DIRECTORY "${NATIVE_ASSETS_DIR}"
   DESTINATION "${INSTALL_BUNDLE_LIB_DIR}"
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

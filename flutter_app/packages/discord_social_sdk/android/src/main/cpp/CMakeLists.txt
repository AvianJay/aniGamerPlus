cmake_minimum_required(VERSION 3.22.1)
project(agp_discord_bridge LANGUAGES CXX)

# discordpp.h requires C++20 since Social SDK 1.9.
set(CMAKE_CXX_STANDARD 20)
set(CMAKE_CXX_STANDARD_REQUIRED ON)
set(CMAKE_CXX_EXTENSIONS OFF)

set(AGP_SHARED_DIR "${CMAKE_CURRENT_SOURCE_DIR}/../../../../src")

# Exported by the prefab module inside the official discord_partner_sdk.aar.
find_package(discord_partner_sdk REQUIRED CONFIG)

add_library(agp_discord_bridge SHARED
  agp_discord_jni.cpp
  "${AGP_SHARED_DIR}/agp_discord_core.cpp")

target_include_directories(agp_discord_bridge PRIVATE "${AGP_SHARED_DIR}")
target_compile_options(agp_discord_bridge PRIVATE -Wall -fvisibility=hidden)
target_link_libraries(agp_discord_bridge PRIVATE discord_partner_sdk::discord_partner_sdk)
# Google Play requires 16 KB page alignment for native libraries.
target_link_options(agp_discord_bridge PRIVATE "-Wl,-z,max-page-size=16384")

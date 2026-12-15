# The runner and the packager, for a system image: linux-app-host, which
# runs an app's libapp.so, and linux-app, which installs and packages apps
# (Documentation/Plan.md, Packager.md). Package.swift's targets of the same
# names. The libraries they're made of are static, linked into the two
# programs; only the programs install.
#
# Needs, installed in the Swift resource directory as a system image has
# its Swift libraries: AppRuntime's host runtime (APPRUNTIME_BUILD_HOST)
# with its macro plugins where the compiler finds them, Cacao, PureSwift's
# WebKit, DBus, CoreModel, CoreModel-SQLite, SQLite, swift-freetype,
# swift-harfbuzz, FontConfig, swift-crypto and swift-argument-parser.
#
#     cmake -B build -G Ninja -DCMAKE_BUILD_TYPE=Release
#     cmake --build build && cmake --install build

cmake_minimum_required(VERSION 3.26)

if(POLICY CMP0157)
    cmake_policy(SET CMP0157 NEW)
endif()

project(LinuxAppRuntime
    LANGUAGES C Swift)

include(GNUInstallDirs)

set(CMAKE_C_STANDARD 11)
set(CMAKE_POSITION_INDEPENDENT_CODE ON)
set(CMAKE_Swift_MODULE_DIRECTORY ${CMAKE_BINARY_DIR}/swift)

# What the runner's process supplies that libc may not.
add_library(CLinuxHost STATIC
    Sources/CLinuxHost/arc4random.c
    Sources/CLinuxHost/process.c)
target_include_directories(CLinuxHost PUBLIC
    ${CMAKE_CURRENT_SOURCE_DIR}/Sources/CLinuxHost/include)

# Adds one of the static libraries, from every Swift file in Sources/<name>,
# in Swift 5 mode as Package.swift has the host's targets, or SWIFT_VERSION.
#   linuxapp_add_library(<name> [SWIFT_VERSION <n>] [DEPENDS <library>...])
function(linuxapp_add_library name)
    cmake_parse_arguments(PARSE_ARGV 1 ARG "" "SWIFT_VERSION" "DEPENDS")
    if(NOT ARG_SWIFT_VERSION)
        set(ARG_SWIFT_VERSION 5)
    endif()
    file(GLOB_RECURSE sources CONFIGURE_DEPENDS
        "${CMAKE_CURRENT_SOURCE_DIR}/Sources/${name}/*.swift")
    add_library(${name} STATIC ${sources})
    set_target_properties(${name} PROPERTIES
        Swift_MODULE_NAME ${name}
        INTERFACE_INCLUDE_DIRECTORIES ${CMAKE_Swift_MODULE_DIRECTORY})
    target_compile_options(${name} PRIVATE
        "SHELL:-swift-version ${ARG_SWIFT_VERSION}"
        "SHELL:-package-name LinuxAppRuntime")
    target_link_libraries(${name} PUBLIC ${ARG_DEPENDS})
endfunction()

# In dependency order, each with Package.swift's dependencies.
linuxapp_add_library(LinuxHost
    DEPENDS CRuntime RuntimeCore RuntimeNative DynamicRuntime RuntimeABI RuntimeHost DynamicFiles Crypto)
linuxapp_add_library(LinuxDBus
    DEPENDS LinuxHost DBus)
linuxapp_add_library(LinuxGraphics
    DEPENDS LinuxHost DynamicGraphics DynamicRuntime RuntimeABI)
linuxapp_add_library(LinuxWebKit
    DEPENDS LinuxHost DynamicWebKit DynamicRuntime RuntimeABI WPEWebKit)
linuxapp_add_library(LinuxMedia
    DEPENDS LinuxHost DynamicMedia DynamicRuntime RuntimeMedia RuntimeHost RuntimeCore RuntimeNative)
linuxapp_add_library(LinuxUI
    DEPENDS LinuxHost LinuxGraphics LinuxWebKit LinuxMedia DynamicUI DynamicRuntime RuntimeNative
        SwiftUI Combine Cacao CacaoWebKit)
linuxapp_add_library(LinuxBluetooth
    DEPENDS LinuxHost LinuxDBus DynamicBluetooth RuntimeNative DBus)
linuxapp_add_library(LinuxCoreModel
    DEPENDS LinuxHost DynamicCoreModel RuntimeCoreModel DynamicFiles DynamicRuntime RuntimeABI RuntimeHost
        CoreModelSQLite SQLite)
linuxapp_add_library(LinuxDevice
    DEPENDS LinuxHost LinuxDBus DynamicDevice DynamicRuntime DBus SensorProxy PowerProfiles)
linuxapp_add_library(LinuxDocuments
    DEPENDS LinuxHost LinuxDBus DynamicDocuments RuntimeDocuments DynamicFiles DynamicRuntime RuntimeHost DBus)
linuxapp_add_library(LinuxLocation
    DEPENDS LinuxHost LinuxDBus DynamicLocation DynamicRuntime DBus GeoClue2 SensorProxy)
linuxapp_add_library(LinuxMotion
    DEPENDS LinuxHost DynamicMotion DynamicRuntime RuntimeHost)
linuxapp_add_library(LinuxNFC
    DEPENDS LinuxHost LinuxDBus DynamicNFC DynamicRuntime RuntimeNative DBus Neard)
linuxapp_add_library(LinuxAudio
    DEPENDS LinuxHost DynamicAudio DynamicRuntime RuntimeAudio RuntimeHost RuntimeCore RuntimeNative)
linuxapp_add_library(LinuxFonts
    DEPENDS LinuxHost DynamicFonts RuntimeFonts DynamicRuntime RuntimeHost FreeTypeSwift HarfBuzzSwift FontConfig)
linuxapp_add_library(LinuxHostApp
    DEPENDS LinuxHost LinuxUI LinuxBluetooth LinuxGraphics LinuxWebKit LinuxCoreModel LinuxDevice LinuxLocation
        LinuxDocuments LinuxMotion LinuxNFC LinuxMedia LinuxAudio LinuxFonts CLinuxHost CRuntime
        RuntimeFormatting RuntimeNetworking DynamicGraphics CacaoSDL)
linuxapp_add_library(LinuxPackager
    SWIFT_VERSION 6
    DEPENDS LinuxHost LinuxBluetooth LinuxGraphics LinuxWebKit LinuxCoreModel LinuxDevice LinuxLocation
        LinuxDocuments LinuxMotion LinuxNFC LinuxMedia LinuxAudio LinuxFonts RuntimeFormatting RuntimeNetworking
        DynamicUI Crypto)

# linux-app-host, the runner. It exports what an app's libapp.so binds to.
add_executable(linux-app-host
    Sources/LinuxAppHost/main.swift)
set_target_properties(linux-app-host PROPERTIES
    Swift_MODULE_NAME LinuxAppHost)
target_compile_options(linux-app-host PRIVATE
    "SHELL:-swift-version 5"
    "SHELL:-package-name LinuxAppRuntime")
target_link_options(linux-app-host PRIVATE
    "SHELL:-Xlinker --dynamic-list=${CMAKE_CURRENT_SOURCE_DIR}/Sources/LinuxAppHost/exports.list")
target_link_libraries(linux-app-host PRIVATE LinuxHostApp)

# linux-app, which installs, packages and checks apps.
add_executable(linux-app
    Sources/LinuxAppTool/LinuxApp.swift)
set_target_properties(linux-app PROPERTIES
    Swift_MODULE_NAME LinuxAppTool)
target_compile_options(linux-app PRIVATE
    "SHELL:-swift-version 6"
    "SHELL:-package-name LinuxAppRuntime"
    -parse-as-library)
target_link_libraries(linux-app PRIVATE LinuxPackager ArgumentParser)

install(TARGETS linux-app-host linux-app
    RUNTIME DESTINATION ${CMAKE_INSTALL_BINDIR})

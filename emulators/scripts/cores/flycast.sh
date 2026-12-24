#!/usr/bin/env bash
# Flycast libretro core (Dreamcast, Naomi, Atomiswave) with its Vulkan and GLES renderers.
# Built for API 24, not 21: core/network/net_platform.h calls getifaddrs behind
# __builtin_available(android 24), and NDK r27c's <ifaddrs.h> only declares it
# for __ANDROID_API__ >= 24 (ANDROID_WEAK_API_DEFS does not help with that header).
# The console runs Android 11 (API 30), so this costs nothing.
# USE_OPENMP=OFF like upstream's own libretro Android CI job (.gitlab-ci.yml).
set -euo pipefail
src=$(cd "$1" && pwd)
out=$(realpath -m "$2")
: "${NDK:?}" "${JOBS:=4}"
b=$src/.build-android
flags='-march=armv8-a -mtune=cortex-a35 -mno-outline-atomics'
# The fork's CMake links with shell/libretro/link.T (global: retro_*; local: *) since the upstream merge.
# FLYCAST_A35*: the app's Cortex-A35 JIT (register-held cycle counter, the fight JIT paths) and the Mali
# paths, as in the Flycast app. No PGO: the app's profile comes from NDK 28's clang, these cores use r27c.
# AICA_DEFERRED: the sound chip on a core of its own, core option "Sound Chip on Its Own Core" (Auto).
cmake -S "$src" -B "$b" -DCMAKE_BUILD_TYPE=Release \
	-DCMAKE_TOOLCHAIN_FILE="$NDK/build/cmake/android.toolchain.cmake" \
	-DANDROID_PLATFORM=android-24 -DANDROID_ABI=arm64-v8a -DANDROID_STL=c++_static \
	-DCMAKE_C_FLAGS="$flags" -DCMAKE_CXX_FLAGS="$flags" \
	-DLIBRETRO=ON -DUSE_VULKAN=ON -DUSE_OPENMP=OFF \
	-DFLYCAST_A35=ON -DFLYCAST_A35_FIGHT_JIT=ON -DFLYCAST_A35_REGISTER_CYCLES=ON -DFLYCAST_A35_MALI=ON \
	-DFLYCAST_A35_AICA_DEFERRED=ON
cmake --build "$b" --target flycast_libretro -j "$JOBS"
so=$(find "$b" -maxdepth 2 -name 'flycast_libretro*.so' | head -n1)
[ -n "$so" ]
cp "$so" "$out"

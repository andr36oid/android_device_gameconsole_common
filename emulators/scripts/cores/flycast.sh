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
# v2.7 exports every symbol, bundled glslang included. Upstream later added
# shell/libretro/link.T (global: retro_*; local: *) for that; do the same here.
mkdir -p "$b"
printf '{\n   global: retro_*;\n   local: *;\n};\n' >"$b/link.T"
cmake -S "$src" -B "$b" -DCMAKE_BUILD_TYPE=Release \
	-DCMAKE_SHARED_LINKER_FLAGS="-Wl,--version-script,$b/link.T" \
	-DCMAKE_TOOLCHAIN_FILE="$NDK/build/cmake/android.toolchain.cmake" \
	-DANDROID_PLATFORM=android-24 -DANDROID_ABI=arm64-v8a -DANDROID_STL=c++_static \
	-DCMAKE_C_FLAGS="$flags" -DCMAKE_CXX_FLAGS="$flags" \
	-DLIBRETRO=ON -DUSE_VULKAN=ON -DUSE_OPENMP=OFF
cmake --build "$b" --target flycast_libretro -j "$JOBS"
so=$(find "$b" -maxdepth 2 -name 'flycast_libretro*.so' | head -n1)
[ -n "$so" ]
cp "$so" "$out"

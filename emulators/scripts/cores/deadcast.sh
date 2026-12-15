#!/usr/bin/env bash
# Deadcast libretro core, experimental (Dreamcast, Naomi, Atomiswave): tyrannotorus's Deadcast (Flycast
# master 1b63c8a36 with his speed changes) with Flycast's libretro front end put back, branch andr36oid of
# our fork. Vulkan only (Deadcast has no GLES renderer), the ARM64 dynarec. Ships next to the normal
# Flycast core: library "Deadcast (experimental)", file deadcast_libretro_android.so, options deadcast_*.
# Built like flycast.sh: API 24 (core/network/net_platform.h's getifaddrs), A35 flags, USE_OPENMP off.
# Needs the host's glslangValidator: Deadcast compiles its shaders to SPIR-V at build time
# (core/rend/vulkan/CMakeLists.txt). Needs the submodules asio, libchdr, tinygettext and Vulkan-Headers;
# freetype and ui (Deadcast's own menu) are not used by this build.
# The CMake build already links with shell/libretro/link.T (global: retro_*; local: *).
set -euo pipefail
src=$(cd "$1" && pwd)
out=$(realpath -m "$2")
: "${NDK:?}" "${JOBS:=4}"
command -v glslangValidator >/dev/null || { echo "deadcast: glslangValidator not found (glslang-tools)" >&2; exit 1; }
for dep in asio libchdr tinygettext Vulkan-Headers; do
	[ -n "$(ls -A "$src/core/deps/$dep" 2>/dev/null)" ] || { echo "deadcast: core/deps/$dep is empty" >&2; exit 1; }
done
b=$src/.build-android
flags='-march=armv8-a -mtune=cortex-a35 -mno-outline-atomics'
cmake -S "$src" -B "$b" -DCMAKE_BUILD_TYPE=Release \
	-DCMAKE_TOOLCHAIN_FILE="$NDK/build/cmake/android.toolchain.cmake" \
	-DANDROID_PLATFORM=android-24 -DANDROID_ABI=arm64-v8a -DANDROID_STL=c++_static \
	-DCMAKE_C_FLAGS="$flags" -DCMAKE_CXX_FLAGS="$flags" \
	-DLIBRETRO=ON -DUSE_OPENMP=OFF
cmake --build "$b" --target deadcast_libretro -j "$JOBS"
so=$b/deadcast_libretro_android.so
[ -f "$so" ]
cp "$so" "$out"

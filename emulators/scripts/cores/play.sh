#!/usr/bin/env bash
# Play! (PS2) libretro core from jpd002/Play-, for the RK3326 (Cortex-A35), the way its own
# build_retro/android_build.sh does it. Ships hidden like Dolphin: Yasaburo leaves the PS2
# system out until its switch in Settings is on, and it is never named in release notes.
set -euo pipefail
src=$(cd "$1" && pwd)
out=$(realpath -m "$2")
: "${NDK:?}" "${JOBS:=4}"
b=$src/.build-android
here=$(cd "$(dirname "$0")" && pwd)
# The PS2 thread attaches to a JavaVM a libretro core never gets (crash at the first frame); skip it
patch --batch --forward --no-backup-if-mismatch -d "$src" -p1 -i "$here/play-no-javavm.patch" >/dev/null || true
grep -q "a libretro core gets no JavaVM" "$src/deps/Framework/src/android/JavaVM.cpp"
flags='-march=armv8-a -mtune=cortex-a35 -mno-outline-atomics -O3'
cmake -S "$src" -B "$b" -G Ninja -DCMAKE_BUILD_TYPE=Release -DBUILD_LIBRETRO_CORE=yes -DBUILD_PLAY=off -DBUILD_TESTS=off \
	-DCMAKE_TOOLCHAIN_FILE="$NDK/build/cmake/android.toolchain.cmake" \
	-DANDROID_PLATFORM=android-26 -DANDROID_NATIVE_API_LEVEL=26 -DANDROID_ABI=arm64-v8a -DANDROID_STL=c++_static \
	-DCMAKE_C_FLAGS="$flags" -DCMAKE_CXX_FLAGS="$flags"
cmake --build "$b" --target play_libretro -j "$JOBS"
so=$(find "$b" -name 'play_libretro*.so' | head -n1)
[ -n "$so" ]
"$NDK/toolchains/llvm/prebuilt/linux-x86_64/bin/llvm-strip" --strip-all -o "$out" "$so"

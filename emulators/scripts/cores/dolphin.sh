#!/usr/bin/env bash
# Dolphin (GameCube) libretro core from libretro/dolphin, for the RK3326 (Cortex-A35).
# Ships hidden: Yasaburo leaves the GameCube system out until its switch in Settings is on, and it
# is never named in release notes (gameplay runs at about a fifth of full speed on this chip).
# API 26 like upstream's own Android libretro job (.github/workflows/build-android-libretro.yml).
set -euo pipefail
src=$(cd "$1" && pwd)
out=$(realpath -m "$2")
: "${NDK:?}" "${JOBS:=4}"
# Dolphin needs NDK r29 (r27c/r28's clang rejects its C++23 unique_ptr members of forward-declared
# types), the others are built with r27c: r29 is fetched next to it once, checksum pinned.
r29=${NDK_R29:-$(dirname "$NDK")/android-ndk-r29}
if ! grep -qs "Pkg.Revision = 29.0.14206865" "$r29/source.properties"; then
	z=$(dirname "$r29")/ndk-r29.zip
	curl -fL -o "$z" https://dl.google.com/android/repository/android-ndk-r29-linux.zip
	echo "4abbbcdc842f3d4879206e9695d52709603e52dd68d3c1fff04b3b5e7a308ecf  $z" | sha256sum -c - >/dev/null || { echo "dolphin: NDK r29 checksum mismatch" >&2; exit 1; }
	unzip -q -o "$z" -d "$(dirname "$r29")" && rm -f "$z"
fi
NDK=$r29
b=$src/.build-android
here=$(cd "$(dirname "$0")" && pwd)
# Sys (game fixes, fonts, shaders) ships read-only in /system/etc/gameconsole/dolphin-emu/Sys;
# the core takes it when the BIOS folder on the card has none. --forward: a retry skips it.
patch --batch --forward --no-backup-if-mismatch -d "$src" -p1 -i "$here/dolphin-system-sys.patch" >/dev/null || true
grep -q /system/etc/gameconsole/dolphin-emu/Sys "$src/Source/Core/DolphinLibretro/Boot.cpp"
flags='-march=armv8-a -mtune=cortex-a35 -mno-outline-atomics -O3'
cmake -S "$src" -B "$b" -G Ninja -DCMAKE_BUILD_TYPE=Release \
	-DCMAKE_TOOLCHAIN_FILE="$NDK/build/cmake/android.toolchain.cmake" \
	-DANDROID_PLATFORM=android-26 -DANDROID_ABI=arm64-v8a -DANDROID_STL=c++_static \
	-DCMAKE_C_FLAGS="$flags" -DCMAKE_CXX_FLAGS="$flags" \
	-DLIBRETRO=ON -DENABLE_LTO=OFF -DENABLE_TESTS=OFF -DENABLE_QT=OFF -DUSE_DISCORD_PRESENCE=OFF \
	-DENABLE_VULKAN=ON -DENABLE_ANALYTICS=OFF -DUSE_UPNP=OFF -DENABLE_AUTOUPDATE=OFF
cmake --build "$b" -j "$JOBS"
so=$(find "$b" -name 'dolphin_libretro*.so' | head -n1)
[ -n "$so" ]
"$NDK/toolchains/llvm/prebuilt/linux-x86_64/bin/llvm-strip" -o "$out" "$so"

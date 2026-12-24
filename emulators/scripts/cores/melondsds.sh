#!/bin/bash
# Called by build-cores.sh in script mode. Inputs are never patched in place.
set -euo pipefail
upstream=$(realpath "$1")
out=$(realpath -m "$2")
here=$(cd "$(dirname "$0")" && pwd)
root=$(dirname "$out")/../build/melondsds
mkdir -p "$root"
root=$(realpath "$root")
cache=${MELONDSDS_ARCHIVES:-"$root/archives"}
mkdir -p "$cache"
work=$(mktemp -d "$root/build.XXXXXXXX")
src=$work/src
deps=$work/deps
mkdir -p "$src" "$deps"
jobs=${JOBS:-6}
if ((jobs > 12)); then jobs=12; fi
tar --exclude=.git -cf - -C "$upstream" . | tar -xf - -C "$src"
args=()
while read -r name repo ref commit sha; do
    file="$cache/$name-$commit.tar.gz"
    if [[ ! -f $file ]]; then
        curl -fsSL --retry 3 "https://codeload.github.com/$repo/tar.gz/$ref" -o "$work/$name.download"
        printf '%s  %s\n' "$sha" "$work/$name.download" | sha256sum -c -
        mv "$work/$name.download" "$file"
    fi
    printf '%s  %s\n' "$sha" "$file" | sha256sum -c -
    echo "Using $repo at $commit"
    mkdir "$deps/$name-src"
    tar -xzf "$file" --strip-components=1 -C "$deps/$name-src"
    key=${name^^}
    args+=("-DFETCHCONTENT_SOURCE_DIR_${key}=$deps/$name-src" "-DFETCHCONTENT_SOURCE_DIR_${key//-/_}=$deps/$name-src")
done < "$here/melondsds-dependencies.txt"

sed -i 's/^find_package(Git REQUIRED)$/set(GIT_REVISION 55037e4d)/; /^include(GitInfo)$/d' "$src/CMakeLists.txt"
cp "$deps/melonds-src/src/net/Net_PCap.cpp" "$src/src/libretro/Net_PCap.cpp"
patch --batch --fuzz=0 "$src/src/libretro/Net_PCap.cpp" < "$here/melondsds-api21.patch"
sed -i 's|${melonDS_SOURCE_DIR}/src/net/Net_PCap.cpp|Net_PCap.cpp|' "$src/src/libretro/CMakeLists.txt"

patch --batch --fuzz=0 -p1 -d "$deps/melonds-src" < "$here/melondsds-tile-rows.patch"
xz -dc "$here/melondsds.profdata.xz" > "$work/melondsds.profdata"
# Normalize source paths for all languages. Strip at link time so ThinLTO
# private symbols and debug records cannot affect the linker's SHA-1 build ID.
flags="-ffile-prefix-map=$work=/melondsds -march=armv8-a -mtune=cortex-a35 -mno-outline-atomics -fprofile-use=$work/melondsds.profdata -mllvm -static-func-full-module-prefix=false"
nice cmake -S "$src" -B "$work/b" -G Ninja -DCMAKE_BUILD_TYPE=Release \
    -DCMAKE_TOOLCHAIN_FILE="$NDK/build/cmake/android.toolchain.cmake" \
    -DANDROID_PLATFORM=android-21 -DANDROID_STL=c++_static -DANDROID_ABI=arm64-v8a \
    -DCMAKE_C_FLAGS="$flags" -DCMAKE_CXX_FLAGS="$flags" -DCMAKE_ASM_FLAGS="-ffile-prefix-map=$work=/melondsds" \
    -DCMAKE_MODULE_LINKER_FLAGS="-Wl,--thinlto-jobs=$jobs,--strip-all" \
    -DFETCHCONTENT_FULLY_DISCONNECTED=ON "${args[@]}" \
    -DCMAKE_MODULE_PATH="$deps/melonds-src/cmake;$deps/embed-binaries-src/cmake" \
    -DENABLE_NETWORKING=ON -DENABLE_OPENGL=OFF -DENABLE_JIT=ON -DENABLE_THREADED_RENDERER=ON
nice cmake --build "$work/b" --target melondsds_libretro -j "$jobs"
cp "$work/b/src/libretro/melondsds_libretro_android.so" "$out"

#!/bin/bash
# Art patch

cd ../../../../art || exit 1
patch -p1 < ../device/gameconsole/common/patches/art/9843b4182a27c82ab6a0513c39f893bb18eafcb9.patch

# Bionic patch

cd ../bionic || exit 1
patch -p1 < ../device/gameconsole/common/patches/bionic/61f715c4fc084e4eef977a29f5cf0ab8256e92b4.patch
patch -p1 < ../device/gameconsole/common/patches/bionic/826f7707689b66d0b46ab4ba97315b5dc61a0042.patch


# Soong patch

cd ../build/soong || exit 1
echo "Patching build/soong"
patch -p1 < ../../device/gameconsole/common/patches/build/soong/Soong.patch

# External patches
cd ../../external/compiler-rt || exit 1
echo "Patching external/compiler-rt"
patch -p1 < ../../device/gameconsole/common/patches/external/compiler-rt/compiler-rt.patch
cd ../libdrm || exit 1
echo "Patching external/libdrm"
patch -p1 < ../../device/gameconsole/common/patches/external/libdrm/libdrm.patch
cd ../mksh || exit 1
echo "Patching external/mksh"
patch -p1 < ../../device/gameconsole/common/patches/external/mksh/subshell-exit.patch
cd ../toybox || exit 1
echo "Patching external/toybox"
for p in ../../device/gameconsole/common/patches/external/toybox/*.patch; do patch -p1 < "$p"; done
cd ../one-true-awk || exit 1
echo "Patching external/one-true-awk"
for p in ../../device/gameconsole/common/patches/external/one-true-awk/*.patch; do patch -p1 < "$p"; done

# Frameworks patches
cd ../../frameworks/av || exit 1
echo "Patching frameworks/av"
patch -p1 < ../../device/gameconsole/common/patches/frameworks/av/frameworks_av.patch
cd ../base || exit 1
echo "Patching frameworks/base"
patch -p1 < ../../device/gameconsole/common/patches/frameworks/base/frameworks_base.patch
patch -p1 < ../../device/gameconsole/common/patches/frameworks/base/4caddd350b87596c59fa68abe48732449b76c724.patch
patch -p1 < ../../device/gameconsole/common/patches/frameworks/base/d3319b8762e6499cb70bf7b134cb812615e9b722.patch
patch -p1 < ../../device/gameconsole/common/patches/frameworks/base/0001-am-wm-Make-ANR-timeouts-scalable.patch
cd ../native || exit 1
echo "Patching frameworks/native"
patch -p1 < ../../device/gameconsole/common/patches/frameworks/native/frameworks_native.patch
cd ../opt/net/wifi/ || exit 1
echo "Patching frameworks/opt/net/wifi/"
patch -p1 < ../../../../device/gameconsole/common/patches/frameworks/opt/net/wifi/frameworks_opt.patch

# Hardware patches
cd ../../../../hardware/interfaces || exit 1
echo "Patching hardware/interfaces"
patch -p1 < ../../device/gameconsole/common/patches/hardware/interfaces/hardware_interfaces.patch
cd ../libhardware || exit 1
echo "Patching hardware/libhardware"
patch -p1 < ../../device/gameconsole/common/patches/hardware/libhardware/libhardware.patch

# System patches
cd ../../system/core || exit 1
echo "Patching system/core"
patch -p1 < ../../device/gameconsole/common/patches/system/core/system_core.patch
patch -p1 < ../../device/gameconsole/common/patches/system/core/healthd/0001-remove-battery-log.patch
patch -p1 < ../../device/gameconsole/common/patches/system/core/rootdir/4c6eb4bfbc08ee2467ab7a90c10ead2ac9185bc2.patch
cd ../hardware/interfaces || exit 1
echo "Patching system/hardware/interfaces"
patch -p1 < ../../../device/gameconsole/common/patches/system/hardware/interfaces/hardware_interfaces.patch
cd ../../memory/libion || exit 1
echo "Patching system/memory/libion"
patch -p1 < ../../../device/gameconsole/common/patches/system/memory/libion/libion.patch
cd ../../netd || exit 1
echo "Patching system/netd"
patch -p1 < ../../device/gameconsole/common/patches/system/netd/smaller-stats-maps.patch
cd ../memory/libion || exit 1

cd ../../../build/make || exit 1
echo "Patching build/make"
patch -p1 < ../../device/gameconsole/common/patches/build/make/build_make.patch

cd ../../packages/apps/Settings || exit 1
echo "Patching packages/apps/Settings"
patch -p1 < ../../../device/gameconsole/common/patches/packages/apps/Settings/0001-fixed-Settings-Can-t-scroll-to-the-bottom.patch
cd ../../providers/MediaProvider || exit 1
echo "Patching packages/providers/MediaProvider"
for p in ../../../device/gameconsole/common/patches/packages/providers/MediaProvider/*.patch; do patch -p1 < "$p"; done

cd ../../../lineage-sdk/ || exit 1
echo "Patching lineage-sdk"
patch -p1 < ../device/gameconsole/common/patches/lineage-sdk/b5dd9af871220714332a79a310a53e30b423e549.patch

cd ../device/gameconsole/common/patches || exit 1

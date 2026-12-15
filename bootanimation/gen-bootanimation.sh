#!/bin/bash -e
#
# Copyright (C) 2016 The CyanogenMod Project
#               2017-2024 The LineageOS Project
#
# Licensed under the Apache License, Version 2.0 (the "License");
# you may not use this file except in compliance with the License.
# You may obtain a copy of the License at
#
#      http://www.apache.org/licenses/LICENSE-2.0
#
# Unless required by applicable law or agreed to in writing, software
# distributed under the License is distributed on an "AS IS" BASIS,
# WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
# See the License for the specific language governing permissions and
# limitations under the License.
#

# Based on vendor/lineage/bootanimation/gen-bootanimation.sh (lineage-23.2).
# The logo is scaled the same way, but every frame is padded to a full-screen
# canvas and overlay.png is composited at the bottom center. bootanimation
# clears everything outside the frame area, so the overlay has to be part of
# each frame to stay visible.

PARAM_OUT=$1
PARAM_GENDIR=$2
PARAM_BOOTANIMATION_TAR=$3
PARAM_DESC_TXT=$4
PARAM_OVERLAY_PNG=$5
PARAM_MOGRIFY=$6
PARAM_SOONG_ZIP=$7
PARAM_TARGET_SCREEN_HEIGHT=$8
PARAM_TARGET_SCREEN_WIDTH=$9
PARAM_BOOT_SOUND=${10}

INTERMEDIATES=$PARAM_GENDIR/intermediates

rm -rf "$INTERMEDIATES"
mkdir -p "$INTERMEDIATES"

tar xfp "$PARAM_BOOTANIMATION_TAR" -C "$INTERMEDIATES"

# desc.txt: after the intro the dots (part1) circle until Android is up, however long
# the start takes (the first start's card setup can take minutes). part1 is a "c" part
# too, so the circle that is under way finishes and the dots are where part2 starts.
# Then the logo forms (part2, played to the end). The fade is left out.
rm -rf $INTERMEDIATES/part3

# All supported consoles run in landscape (panels mounted in portrait are
# rotated by SurfaceFlinger), so the canvas is always long side x short side.
if [ "$PARAM_TARGET_SCREEN_HEIGHT" -lt "$PARAM_TARGET_SCREEN_WIDTH" ]; then
    SHORTSIDE=$PARAM_TARGET_SCREEN_HEIGHT
    LONGSIDE=$PARAM_TARGET_SCREEN_WIDTH
else
    SHORTSIDE=$PARAM_TARGET_SCREEN_WIDTH
    LONGSIDE=$PARAM_TARGET_SCREEN_HEIGHT
fi

IMAGEWIDTH=$SHORTSIDE
IMAGEHEIGHT=$((IMAGEWIDTH / 3))

# The version line is no longer part of the frames: the player draws it at the bottom
# edge of the real screen (drawVersionLine in BootLogScreen.cpp), so it also sits on the
# edge of panels larger than these frames. overlay.png is kept for other users of it.
OVERLAY=$PARAM_GENDIR/overlay.png
cp "$PARAM_OVERLAY_PNG" "$OVERLAY"
"$PARAM_MOGRIFY" -resize "$((SHORTSIDE * 100 / 1920))%" "$OVERLAY"
MARGIN=$((SHORTSIDE / 80))

# Frames are only the logo band (IMAGEWIDTH x IMAGEHEIGHT), placed by trim.txt in the middle
# of the screen; the player clears the rest to black itself, as the padding did. Before
# 2026-12-03 every frame was padded to the whole screen: about 98 % black pixels decoded and
# uploaded per frame, so the end part ran late on every start (180 of 210 frames late, 5.5 s
# instead of 3.5 s on the R36 Ultra). Same picture, a quarter of the work.
# The full-screen frame is made and its 256 colours chosen exactly as before, then only the
# band is cut out, so every pixel stays the same.
"$PARAM_MOGRIFY" -resize "$IMAGEWIDTH"x"$IMAGEHEIGHT" \
    -background black -gravity center -extent "$LONGSIDE"x"$SHORTSIDE" \
    -colors 256 "$INTERMEDIATES"/*/*.png
TRIM="${IMAGEWIDTH}x${IMAGEHEIGHT}+$(( (LONGSIDE - IMAGEWIDTH) / 2 ))+$(( (SHORTSIDE - IMAGEHEIGHT) / 2 ))"
"$PARAM_MOGRIFY" -crop "$TRIM" +repage "$INTERMEDIATES"/*/*.png
for part in "$INTERMEDIATES"/part*/; do
    : >"$part/trim.txt"
    for frame in "$part"*.png; do
        [ -f "$frame" ] && echo "$TRIM" >>"$part/trim.txt"
    done
done

echo "$LONGSIDE $SHORTSIDE 60" > "$INTERMEDIATES/desc.txt"
cat "$PARAM_DESC_TXT" >> "$INTERMEDIATES/desc.txt"
cp "$PARAM_BOOT_SOUND" "$INTERMEDIATES/part0/audio.wav"

rm -f "$PARAM_OUT"
"$PARAM_SOONG_ZIP" -L 0 -o "$PARAM_OUT" -C "$INTERMEDIATES" -D "$INTERMEDIATES"

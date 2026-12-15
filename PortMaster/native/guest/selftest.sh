#!/bin/bash
# Environment check. Only the explicit audio test opens the PCM device.
# every line starting with FAIL needs fixing before a real port can run.
ok() { echo "ok   $*"; }
bad() { echo "FAIL $*"; }
for n in /dev/dri/card0 /dev/uinput /dev/snd/controlC0 /dev/tty0 /dev/null; do
  [ -e "$n" ] && ok "node $n" || bad "node $n missing"
done
if [[ $PMN_MODE_GPU != panvk ]]; then
    [ -c /dev/mali0 ] && ok "node /dev/mali0" || bad "node /dev/mali0 missing"
fi
ls /dev/input/event* >/dev/null 2>&1 && ok "input nodes: $(ls /dev/input | tr '\n' ' ')" || bad "no input nodes"
ls -l /dev/input/by-path/ 2>/dev/null | grep -q joypad && ok "pad link: $(ls /dev/input/by-path)" || bad "no joypad by-path link"
[ -w /roms/ports ] && ok "/roms/ports writable" || bad "/roms/ports not writable"
t=/roms/ports/.pmn-exec-test; printf '#!/bin/sh\nexit 0\n' > "$t" && chmod +x "$t" && "$t" && ok "/roms is exec" || bad "/roms is noexec"; rm -f "$t"
for l in libSDL2-2.0.so.0 libEGL.so libGLESv2.so libasound.so.2; do
  p=$(ldconfig -p 2>/dev/null | awk -v l="$l" '$1==l {print $NF; exit}')
  [ -n "$p" ] && ok "lib $l -> $(readlink -f "$p")" || bad "lib $l not in the loader cache"
done
for t in gptokeyb python3 unzip; do command -v "$t" >/dev/null 2>&1 && ok "tool $t" || echo "note tool $t not on PATH (PortMaster brings its own gptokeyb)"; done
ok "control folder $PMN_CONTROLFOLDER"
( source "$PMN_CONTROLFOLDER/control.txt" >/dev/null 2>&1; get_controls >/dev/null 2>&1
  echo "info CFW_NAME=$CFW_NAME DEVICE_NAME=$DEVICE_NAME DEVICE=$DEVICE param_device=$param_device ANALOGSTICKS=$ANALOGSTICKS display=${DISPLAY_WIDTH}x${DISPLAY_HEIGHT}" )
touch "$HOME/.pmn-write-test" 2>/dev/null && ok "home $HOME writable" || bad "home $HOME read-only"; rm -f "$HOME/.pmn-write-test"
sudo true && ok "sudo works" || bad "sudo"
systemctl restart oga_events && ok "systemctl shim" || bad "systemctl shim"
echo "info kernel $(uname -r), mem free $(awk '/MemAvailable/ {print int($2/1024)}' /proc/meminfo) MB"

python3 /run/pmn/input-selftest.py || { bad "guest input hotplug"; exit 1; }

if [[ $PMN_MODE_SELFTEST == audio ]]; then
    command -v aplay >/dev/null || { bad "aplay missing"; exit 1; }
    rc=0
    aplay -q -D default -t raw -f S16_LE -c 2 -r 44100 -d 4 /dev/zero &
    first=$!
    aplay -q -D default -t raw -f S16_LE -c 2 -r 44100 -d 4 /dev/zero &
    second=$!
    for ((attempt=0; attempt<12; attempt++)); do
        if kill -0 "$first" "$second" 2>/dev/null &&
           grep -q '^state: RUNNING' /proc/asound/card0/pcm0p/sub0/status; then
            ok "two default ALSA clients share the running codec"
            break
        fi
        sleep 0.2
    done
    if (( attempt == 12 )); then bad "ALSA clients did not both run"; rc=1; fi
    wait "$first" || rc=1
    wait "$second" || rc=1
    exit "$rc"
fi

if [[ $PMN_MODE_SELFTEST == vulkan ]]; then
    info=$(command -v vulkaninfo) || info=/run/pmn-vulkan/vulkaninfo
    [ -x "$info" ] || { bad "vulkaninfo missing"; exit 1; }
    "$info" --summary || { bad "PanVK enumeration"; exit 1; }
    /run/pmn-vulkan/vk-display-info || { bad "PanVK display"; exit 1; }
fi

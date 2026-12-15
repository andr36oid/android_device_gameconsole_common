#!/bin/bash
# Runs inside the chroot as the session's first process. Makes the userland look
# like the firmware PortMaster ports were written for, then runs one port.
# Input: PMN_PORT (port base name, PM, or SELFTEST). Output goes to port.log.

timing() {
  [[ ${PMN_TIMING:-} == 1 ]] || return 0
  local up rest
  read -r up rest < /proc/uptime
  printf '%s timing %s\n' "$up" "$1"
}

timing guest-init.begin
export PATH=/run/pmn/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
export USER=root LOGNAME=root SHELL=/bin/bash LANG=C.UTF-8
if [ -d /home/ark ]; then export HOME=/home/ark; else export HOME=/root; fi
export XDG_RUNTIME_DIR=/run/user/0
export XDG_DATA_HOME="$HOME/.local/share" XDG_CONFIG_HOME="$HOME/.config"
mkdir -p "$XDG_RUNTIME_DIR/pulse" "$XDG_DATA_HOME" "$XDG_CONFIG_HOME" /run/lock /tmp/alsa /var/lib/alsa 2>/dev/null
chmod 0700 "$XDG_RUNTIME_DIR"

# --- display: SDL2 on KMS/DRM with the Linux Mali library -----------------
export SDL_VIDEODRIVER=kmsdrm
export SDL_VIDEO_EGL_DRIVER=libEGL.so
export SDL_KMSDRM_REQUIRE_DRM_MASTER=1
# Images built for a 4.19 firmware keep the working Mali build in /usr/local.
for d in /usr/local/lib/aarch64-linux-gnu /usr/lib/aarch64-linux-gnu; do
  [ -d "$d" ] && LD_LIBRARY_PATH="${LD_LIBRARY_PATH:+$LD_LIBRARY_PATH:}$d"
done
export LD_LIBRARY_PATH
if [[ $PMN_MODE_GPU == panvk ]]; then
  export LD_LIBRARY_PATH="/run/pmn-vulkan:$LD_LIBRARY_PATH"
  export VK_DRIVER_FILES=/run/pmn-vulkan/panfrost.json
  export VK_ICD_FILENAMES=$VK_DRIVER_FILES
  export PAN_I_WANT_A_BROKEN_VULKAN_DRIVER=1
fi

# --- sound: ALSA straight to the codec, mixed with dmix --------------------
export SDL_AUDIODRIVER=alsa
rate=${PMN_RATE:-44100}; case "$rate" in 44100|48000) ;; *) rate=44100 ;; esac
asound="pcm.!default { type plug slave.pcm \"dmixer\" }
pcm.dmixer { type dmix ipc_key 1024 ipc_perm 0666
  slave { pcm \"hw:0,0\" period_time 0 period_size 1024 buffer_size 4096 rate $rate }
  bindings { 0 0 1 1 } }
ctl.!default { type hw card 0 }"
# /etc is writable with the overlay root; the home copy covers a read-only root.
printf '%s\n' "$asound" > /etc/asound.conf 2>/dev/null
printf '%s\n' "$asound" > "$HOME/.asoundrc" 2>/dev/null

# --- network names (Android owns the link, the port only uses it) ---------
[ -s /run/pmn/resolv.conf ] && cp /run/pmn/resolv.conf /etc/resolv.conf 2>/dev/null
[ -s /etc/hosts ] || cp /run/pmn/hosts /etc/hosts 2>/dev/null

# --- shims --------------------------------------------------------------
# Real sudo wins when the userland has one that works for root.
if command -v sudo >/dev/null 2>&1 && sudo -n true >/dev/null 2>&1; then :; else
  ln -sf /run/pmn/shims/sudo /run/pmn/bin/sudo
fi
ln -sf /run/pmn/shims/systemctl /run/pmn/bin/systemctl
chmod 666 /dev/uinput /dev/tty0 /dev/tty1 2>/dev/null

# --- PortMaster location ---------------------------------------------------
# Ports look for the control folder in this order; make the first one true.
pm=
for d in /opt/system/Tools/PortMaster /opt/tools/PortMaster /roms/ports/PortMaster /roms/tools/PortMaster; do
  [ -f "$d/control.txt" ] && { pm=$d; break; }
done
if [ -z "$pm" ]; then
  # No PortMaster on the card: a small stand-in so simple ports still start.
  pm=/run/pmn/PortMaster
  mkdir -p "$pm"
  cp /run/pmn/control-fallback.txt "$pm/control.txt"
  for t in gptokeyb gptokeyb2; do p=$(command -v "$t" 2>/dev/null) && ln -sf "$p" "$pm/$t"; done
  for f in /opt/inttools/gamecontrollerdb.txt /usr/share/SDL-GameControllerDB/gamecontrollerdb.txt; do
    [ -f "$f" ] && { cp "$f" "$pm/gamecontrollerdb.txt"; break; }
  done
  echo "pmn: PortMaster is not installed on the games card; using the stand-in control.txt"
fi
if [ ! -d /opt/system/Tools/PortMaster ] && [ "$pm" != /opt/system/Tools/PortMaster ]; then
  mkdir -p /opt/system/Tools 2>/dev/null && ln -sfn "$pm" /opt/system/Tools/PortMaster 2>/dev/null
fi
export SDL_GAMECONTROLLERCONFIG_FILE="$pm/gamecontrollerdb.txt"
export PMN_CONTROLFOLDER="$pm"

# Device facts some ports and device_info.txt read from the home folder.
mkdir -p "$HOME/.config"
[ -f "$HOME/.config/.OS" ] || echo ArkOS > "$HOME/.config/.OS"
[ -f "$HOME/.config/.DEVICE" ] || echo R36S > "$HOME/.config/.DEVICE"

cd /roms/ports 2>/dev/null || cd /

case "$PMN_PORT" in
  SELFTEST)
    exec /bin/bash /run/pmn/selftest.sh ;;
  PM)
    for f in "$pm/PortMaster.sh" /roms/ports/PortMaster.sh /roms/tools/PortMaster.sh /opt/system/Tools/PortMaster.sh; do
      [ -f "$f" ] && exec /bin/bash "$f"
    done
    echo "pmn: PortMaster.sh not found"; exit 66 ;;
  *)
    script="/roms/ports/$PMN_PORT.sh"
    [ -f "$script" ] || script="/roms/ports/$PMN_PORT.SH"
    [ -f "$script" ] || { echo "pmn: no such port: $PMN_PORT"; exit 66; }
    echo "pmn: starting $script (control folder $pm)"
    timing guest-init.port-exec
    /bin/bash "$script"
    rc=$?
    timing guest-init.port-return
    echo "pmn: port exited rc=$rc"
    # Ports leave helpers behind (gptokeyb, box64 children). The broker ends them.
    exit "$rc" ;;
esac

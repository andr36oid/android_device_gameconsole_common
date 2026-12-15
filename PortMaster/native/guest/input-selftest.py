#!/usr/bin/env python3
"""Check that the guest sees input nodes created and removed after launch."""
import contextlib
import fcntl
import os
from pathlib import Path
import struct
import time

# Linux input/uinput UAPI for the arm64 guest.
EV_SYN, EV_KEY, EV_REL, EV_ABS = 0, 1, 2, 3
SET_EVBIT, SET_KEYBIT, SET_RELBIT, SET_ABSBIT = range(0x40045564, 0x40045568)
ABS_SETUP, DEV_SETUP = 0x401C5504, 0x405C5503
DEV_CREATE, DEV_DESTROY = 0x5501, 0x5502
GET_NAME = 0x80604506

KEY_F24, BTN_LEFT, BTN_SOUTH = 194, 272, 304
REL_X, REL_Y, ABS_X, ABS_Y = 0, 1, 0, 1
DEVICES = {
    "keyboard": {EV_KEY: (KEY_F24,)},
    "mouse": {EV_KEY: (BTN_LEFT,), EV_REL: (REL_X, REL_Y)},
    "pad": {EV_KEY: (BTN_SOUTH,), EV_ABS: (ABS_X, ABS_Y)},
}
SET_CODES = {EV_KEY: SET_KEYBIT, EV_REL: SET_RELBIT, EV_ABS: SET_ABSBIT}


@contextlib.contextmanager
def virtual_device(kind):
    name = f"PMN test {kind}"
    fd = os.open("/dev/uinput", os.O_WRONLY | os.O_CLOEXEC)
    try:
        for event_type, codes in DEVICES[kind].items():
            fcntl.ioctl(fd, SET_EVBIT, event_type)
            for code in codes:
                fcntl.ioctl(fd, SET_CODES[event_type], code)
                if event_type == EV_ABS:
                    axis = struct.pack("=H2x6i", code, 0, -32767, 32767, 0, 0, 0)
                    fcntl.ioctl(fd, ABS_SETUP, axis)
        setup = struct.pack("=4H80sI", 3, 0x1209, 0xA360, 1, name.encode(), 0)
        fcntl.ioctl(fd, DEV_SETUP, setup)
        fcntl.ioctl(fd, DEV_CREATE)
        yield name, fd
    finally:
        os.close(fd)  # Closing uinput destroys the devices, including on failure.


def emit(fd, event_type, code, value):
    event = struct.pack("@llHHi", 0, 0, event_type, code, value)
    syn = struct.pack("@llHHi", 0, 0, EV_SYN, 0, 0)
    os.write(fd, event + syn)


def device_node(name):
    for entry in Path("/sys/class/input").glob("event*"):
        try:
            if (entry / "device/name").read_text().strip() != name:
                continue
            node = Path("/dev/input") / entry.name
            with node.open("rb", buffering=0) as device:
                opened_name = bytearray(96)
                fcntl.ioctl(device, GET_NAME, opened_name, True)
            if opened_name.split(b"\0", 1)[0].decode() == name:
                return node
        except FileNotFoundError:
            pass
    return None


def wait_until(check):
    deadline = time.monotonic() + 3
    while time.monotonic() < deadline:
        result = check()
        if result:
            return result
        time.sleep(0.025)
    raise RuntimeError("guest input nodes did not follow uinput")


def main():
    before = set(Path("/dev/input").glob("event*"))
    with contextlib.ExitStack() as devices:
        names = [devices.enter_context(virtual_device(kind))[0] for kind in DEVICES]
        nodes = [wait_until(lambda: device_node(name)) for name in names]
        if before.intersection(nodes):
            raise RuntimeError("uinput reused an existing guest node")
        print("ok   dynamic input: " + ", ".join(f"{name}={node.name}"
                                                 for name, node in zip(names, nodes)))
    wait_until(lambda: all(not node.exists() for node in nodes))
    print("ok   removed virtual keyboard, mouse and second pad")


if __name__ == "__main__":
    main()

#pragma once

#include <cstdint>
#include <string>
#include <utility>
#include <vector>

#include "Controller.h"
#include "EvdevPad.h"

namespace joymouse {

// phys prefix of every device joyMouse creates, so it never picks them up as a pad.
constexpr const char kOwnPhysPrefix[] = "joymouse/";

// A device created through /dev/uinput. It exists between open() and close().
class UinputDevice : public OutputPort {
public:
    ~UinputDevice() override;

    bool open() override;
    void close() override;
    bool isOpen() const override { return fd_ >= 0; }
    bool send(const std::vector<InputEvent>& events) override;

protected:
    struct Setup {
        std::string name;
        std::string phys;
        input_id id{};
        std::vector<uint16_t> keys;
        std::vector<uint16_t> rels;
        std::vector<std::pair<uint16_t, input_absinfo>> abs;
        std::vector<uint16_t> msc;
        std::vector<uint16_t> props;
    };

    virtual Setup setup() const = 0;

private:
    int fd_ = -1;
    std::string name_;
    bool writeFailed_ = false;
};

// The mouse Android sees while mouse mode is on.
class VirtualMouse : public UinputDevice {
protected:
    Setup setup() const override;
};

// A copy of the physical pad (same name and IDs, so Android applies the same
// key layout) that carries every input mouse mode leaves alone.
class VirtualPad : public UinputDevice {
public:
    VirtualPad(PadInfo info, PadExtras extras, const char* what = "passthrough")
        : info_(std::move(info)), extras_(std::move(extras)), what_(what) {}

protected:
    Setup setup() const override;

private:
    PadInfo info_;
    PadExtras extras_;
    const char* what_;
};

// A controller on a computer, played on the console through Remote Control as
// player 2 and up. It has the USB IDs of a wired Xbox 360 pad, so Android uses its
// Xbox 360 key layout (the right stick on RX and RY, the analog triggers on Z and
// RZ, the D-pad as a hat) and the emulators their Xbox 360 profiles; its name
// says what it is.
class RemotePad : public UinputDevice {
public:
    explicit RemotePad(int player) : player_(player) {}

protected:
    Setup setup() const override;

private:
    int player_;
};

// The touchscreen of touch mode. Its name matches
// /system/usr/idc/andr36oid_Touch_Controls.idc, which makes Android treat it
// as a touchscreen on the built-in display. The raw range is the display in
// its natural orientation, one unit per pixel.
class VirtualTouchscreen : public UinputDevice {
public:
    static constexpr const char kName[] = "andr36oid Touch Controls";

    VirtualTouchscreen(int width, int height) : width_(width), height_(height) {}

protected:
    Setup setup() const override;

private:
    int width_;
    int height_;
};

}  // namespace joymouse

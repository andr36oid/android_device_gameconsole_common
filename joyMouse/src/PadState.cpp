#include "PadState.h"

#include <algorithm>
#include <cstdlib>
#include <iterator>

namespace joymouse {

bool PadState::rest() const {
    return buttons == 0 && hat == 0 && triggers[0] == 0 && triggers[1] == 0 && axes[0] == 0 &&
           axes[1] == 0 && axes[2] == 0 && axes[3] == 0;
}

PadState merge(const PadState& a, const PadState& b) {
    PadState both;
    both.buttons = a.buttons | b.buttons;
    both.hat = a.hat | b.hat;
    for (int i = 0; i < 2; ++i) both.triggers[i] = std::max(a.triggers[i], b.triggers[i]);
    for (int stick = 0; stick < 4; stick += 2) {
        const auto pushed = [stick](const PadState& s) {
            return std::max(std::abs(static_cast<int>(s.axes[stick])),
                            std::abs(static_cast<int>(s.axes[stick + 1])));
        };
        const PadState& further = pushed(b) > pushed(a) ? b : a;
        both.axes[stick] = further.axes[stick];
        both.axes[stick + 1] = further.axes[stick + 1];
    }
    return both;
}

OwnPadReader::OwnPadReader(const PadInfo& pad, std::string_view remap)
    : map_(pad.keys), abs_(pad.abs) {
    for (const RemapEntry& e : parseButtonRemap(remap)) {
        const size_t code = map_.normalized() ? a36_pad_to_native(e.code) : e.code;
        if (code < KEY_CNT) remap_[code] = e.button;
    }
}

std::optional<Button> OwnPadReader::button(int code) const {
    if (code < 0 || code >= KEY_CNT) return std::nullopt;
    const auto& target = remap_[static_cast<size_t>(code)];
    return target ? *target : map_.button(code);
}

bool OwnPadReader::apply(const InputEvent& ev) {
    if (ev.type == EV_KEY) {
        const int code = ev.code;
        if (code >= KEY_CNT) return false;
        const bool down = ev.value != 0;
        const auto pressed = button(code);
        if (pressed == Button::Mode) fn_ = down;
        if (!down && left_.test(static_cast<size_t>(code))) {
            left_.reset(static_cast<size_t>(code));
            return false;
        }
        if (!pressed || *pressed == Button::Mode || (down && fn_)) {
            left_.set(static_cast<size_t>(code), down);
            return false;
        }
        // The kernel's repeats say nothing new
        if (ev.value > 1) return true;
        for (size_t bit = 0; bit < std::size(kPadStateButtons); ++bit) {
            if (kPadStateButtons[bit] != *pressed) continue;
            const auto mask = static_cast<uint16_t>(1u << bit);
            state_.buttons = static_cast<uint16_t>(down ? state_.buttons | mask : state_.buttons & ~mask);
        }
        for (size_t bit = 0; bit < std::size(kPadStateHat); ++bit) {
            if (kPadStateHat[bit] != *pressed) continue;
            const auto mask = static_cast<uint8_t>(1u << bit);
            state_.hat = static_cast<uint8_t>(down ? state_.hat | mask : state_.hat & ~mask);
        }
        if (*pressed == Button::L2) state_.triggers[0] = down ? 255 : 0;
        if (*pressed == Button::R2) state_.triggers[1] = down ? 255 : 0;
        return true;
    }
    if (ev.type == EV_ABS) {
        if (ev.code >= ABS_CNT || !abs_[ev.code]) return false;
        const input_absinfo& a = *abs_[ev.code];
        if (ev.code == ABS_HAT0X || ev.code == ABS_HAT0Y) {
            const uint8_t less = ev.code == ABS_HAT0X ? PadState::kLeft : PadState::kUp;
            const uint8_t more = ev.code == ABS_HAT0X ? PadState::kRight : PadState::kDown;
            state_.hat = static_cast<uint8_t>((state_.hat & ~(less | more)) |
                                              (ev.value < 0 ? less : ev.value > 0 ? more : 0));
            return true;
        }
        for (size_t i = 0; i < std::size(kPadStateAxes); ++i) {
            if (kPadStateAxes[i] != ev.code || a.maximum <= a.minimum) continue;
            const int64_t middle = (static_cast<int64_t>(a.minimum) + a.maximum) / 2;
            const int64_t off = ev.value - middle;
            const int64_t value = std::abs(off) <= a.flat ? 0 : off * 32767 / (a.maximum - middle);
            state_.axes[i] = static_cast<int16_t>(std::clamp<int64_t>(value, -32768, 32767));
            return true;
        }
        return false;
    }
    return true;
}

void OwnPadReader::clear() {
    state_ = PadState{};
    left_.reset();
    fn_ = false;
}

}  // namespace joymouse

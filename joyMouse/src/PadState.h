#pragma once

#include <array>
#include <cstdint>
#include <string_view>

#include "Buttons.h"
#include "Controller.h"

namespace joymouse {

// What a controller does, in the order of Chrome's standard one: how Remote Control sends
// the controllers on the computer, and how the console's own pad is read while it plays as
// player 2 and up.
struct PadState {
    static constexpr uint8_t kUp = 1, kDown = 2, kLeft = 4, kRight = 8;

    // A B X Y, the shoulders, Select, Start, the guide button, the sticks
    uint16_t buttons = 0;
    uint8_t hat = 0;
    // 0 to 255
    uint8_t triggers[2] = {};
    // -32768 to 32767: left x, left y, right x, right y
    int16_t axes[4] = {};

    bool rest() const;
};

// Two controllers playing as one: what either of them holds, and of each stick the one that
// is pushed further.
PadState merge(const PadState& a, const PadState& b);

// The logical buttons behind PadState's bits, by where they are: an Xbox controller has A at
// the bottom, the consoles have it on the right.
constexpr Button kPadStateButtons[] = {Button::B,  Button::A,  Button::Y,      Button::X,
                                       Button::L1, Button::R1, Button::Select, Button::Start,
                                       Button::Mode, Button::L3, Button::R3};
constexpr Button kPadStateHat[] = {Button::Up, Button::Down, Button::Left, Button::Right};
constexpr uint16_t kPadStateAxes[] = {ABS_X, ABS_Y, ABS_RX, ABS_RY};

// Reads the console's own pad as a PadState.
class OwnPadReader {
public:
    OwnPadReader() = default;
    // `remap` is the framework's button remap, which Android would have applied.
    OwnPadReader(const PadInfo& pad, std::string_view remap);

    // False when the event is none of a controller's: the volume keys, FN, and whatever is
    // pressed while FN is held. Those stay with the console.
    bool apply(const InputEvent& ev);
    const PadState& state() const { return state_; }
    // Everything let go, also of what was left to the console.
    void clear();

private:
    std::optional<Button> button(int code) const;

    ButtonMap map_;
    std::array<std::optional<std::optional<Button>>, KEY_CNT> remap_{};
    std::array<std::optional<input_absinfo>, ABS_CNT> abs_{};
    KeyBits left_;
    bool fn_ = false;
    PadState state_;
};

}  // namespace joymouse

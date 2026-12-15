#pragma once

#include <sys/types.h>

#include <array>
#include <cstddef>
#include <cstdint>
#include <memory>
#include <string>

#include "EvdevPad.h"
#include "Buttons.h"
#include "PadState.h"
#include "Time.h"
#include "Uinput.h"

namespace joymouse {

// Controllers on a computer, played on the console through Remote Control: the
// browser reads them, Remote Control sends what each does over a local socket,
// one packet per change, and each becomes a RemotePad (players 2 to 4) while it
// is in use. Only Remote Control, and root for tests, may connect; one at a time.
// Its pads go when it says so or when its connection closes.
//
// The console's own pad may be made player 2, 3 or 4 meanwhile, so that somebody on the
// computer can be player 1: it is grabbed then and what it does goes to that player's pad.
// Player 1 is a stand-in from then on, a copy of the console's pad, which also carries what
// the console keeps for itself (the volume keys, FN and everything pressed with FN). With
// the connection gone the console's pad is player 1 again.
class RemotePads {
public:
    // The abstract socket Remote Control connects to.
    static constexpr const char kSocketName[] = "andr36oid.joymouse.remote";
    static constexpr const char kPackage[] = "org.andr36oid.remotecontrol";
    static constexpr int kSlots = 3;
    // The slot after them is player 1: the console's own pad, pressed from afar.
    static constexpr int kOwnSlot = 3;
    // One packet, little endian: version, slot, op, hat bits, button bits (16),
    // left and right trigger (0..255), then four axes (-32768..32767): left x,
    // left y, right x, right y.
    static constexpr size_t kPacketSize = 16;
    static constexpr uint8_t kVersion = 1;
    static constexpr uint8_t kOpState = 1;
    static constexpr uint8_t kOpGone = 2;
    // The slot the console's own pad plays in
    static constexpr uint8_t kOpOwnSlot = 3;
    // Sent to Remote Control once connected: the version, then what this joyMouse can do
    static constexpr uint8_t kCanMoveOwn = 1;

    using State = PadState;

    RemotePads() = default;
    ~RemotePads();
    RemotePads(const RemotePads&) = delete;
    RemotePads& operator=(const RemotePads&) = delete;

    bool listen();
    int listenFd() const { return listen_; }
    int clientFd() const { return client_; }
    void accept();
    void read();
    // The console's own pad and the way to grab it, null when it goes.
    void setOwnPad(const EvdevPad* pad, PadPort* port, const std::string& remap);
    void setButtonRemap(const std::string& remap);
    // An event of the console's own pad. `busy`: mouse mode or touch controls take it.
    void onOwnInput(const InputEvent& ev, bool busy);

private:
    void applyOwn(const State& state);
    void releaseOwn();
    void pauseOwn(bool pause);

    void writeOwn(const std::vector<InputEvent>& events);

    void moveOwn(int slot);
    void tryMove();
    void moveBack();
    bool ownAtRest() const;
    void passOn();
    void releasePassed();

    void dropClient();
    bool wanted(int slot) const;
    void push(int slot);
    void wakeBelow(int slot);
    void prune();

    int listen_ = -1;
    int client_ = -1;
    int own_ = -1;
    bool ownPaused_ = false;
    std::string ownEnable_;
    std::array<int, kButtonCount> ownCodes_{};
    std::array<input_absinfo, 4> ownAxes_{};
    State ownLast_{};
    // The console's own pad as another player: where it plays, and where it is to play once
    // nothing on it is held
    int ownSlot_ = kOwnSlot;
    int wantedSlot_ = kOwnSlot;
    int waited_ = 0;
    const EvdevPad* ownPad_ = nullptr;
    PadPort* ownPort_ = nullptr;
    OwnPadReader reader_;
    KeyBits ownDown_;
    std::unique_ptr<VirtualPad> standIn_;
    KeyBits passed_;
    std::vector<InputEvent> passFrame_;
    // Per slot: the pad, whether Remote Control plays it, what it says, what was sent
    std::array<std::unique_ptr<RemotePad>, kSlots> pads_;
    std::array<bool, kSlots> used_{};
    std::array<State, kSlots> remote_{};
    std::array<State, kSlots> last_{};
    std::array<Nanos, kSlots> spoke_{};
};

}  // namespace joymouse

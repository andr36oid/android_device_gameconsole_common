#include "RemotePads.h"

#include <sys/ioctl.h>
#include <stdlib.h>
#include <limits.h>
#include <fcntl.h>
#include <linux/input.h>
#include <sys/socket.h>
#include <sys/un.h>
#include <unistd.h>

#include <cerrno>
#include <cstddef>
#include <cstdlib>
#include <cstring>
#include <fstream>
#include <iterator>
#include <sstream>
#include <string>
#include <vector>

#include "Log.h"

namespace joymouse {

namespace {

// Button bits as Remote Control sends them, in the order of Chrome's standard
// controller: A B X Y, the shoulders, Select, Start, the guide button, the sticks.
constexpr uint16_t kButtonCodes[] = {BTN_A,      BTN_B,     BTN_X,    BTN_Y,
                                     BTN_TL,     BTN_TR,    BTN_SELECT, BTN_START,
                                     BTN_MODE,   BTN_THUMBL, BTN_THUMBR};
constexpr const uint16_t (&kAxisCodes)[4] = kPadStateAxes;

// The console's pad moves to another player once nothing on it is held, or after this many
// of its events: one with a stick that never rests is not waited for
constexpr int kMoveWait = 200;
// A pad that said something this short ago is known to the game already
constexpr Nanos kSpokeLately = msToNanos(2000);
// Moved this little off the middle: nothing for a game, but the game then knows the pad
constexpr int kTwitch = 640;

int hatX(uint8_t hat) {
    return ((hat & PadState::kRight) ? 1 : 0) - ((hat & PadState::kLeft) ? 1 : 0);
}
int hatY(uint8_t hat) {
    return ((hat & PadState::kDown) ? 1 : 0) - ((hat & PadState::kUp) ? 1 : 0);
}

int16_t le16(const uint8_t* p) { return static_cast<int16_t>(p[0] | (p[1] << 8)); }

// Remote Control's uid, from the package list; -1 when it is not installed.
uid_t remoteControlUid() {
    std::ifstream in("/data/system/packages.list");
    std::string line;
    while (std::getline(in, line)) {
        std::istringstream fields(line);
        std::string name;
        long uid = -1;
        if (fields >> name >> uid && name == RemotePads::kPackage && uid > 0) {
            return static_cast<uid_t>(uid);
        }
    }
    return static_cast<uid_t>(-1);
}

}  // namespace

RemotePads::~RemotePads() {
    setOwnPad(nullptr, nullptr, {});
    dropClient();
    if (listen_ >= 0) ::close(listen_);
}

bool RemotePads::listen() {
    if (listen_ >= 0) return true;
    const int fd = socket(AF_UNIX, SOCK_SEQPACKET | SOCK_NONBLOCK | SOCK_CLOEXEC, 0);
    if (fd < 0) {
        LOGE("remote pads: no socket: %s", strerror(errno));
        return false;
    }
    sockaddr_un addr{};
    addr.sun_family = AF_UNIX;
    const size_t length = strlen(kSocketName);
    memcpy(addr.sun_path + 1, kSocketName, length);
    const socklen_t size = static_cast<socklen_t>(offsetof(sockaddr_un, sun_path) + 1 + length);
    if (bind(fd, reinterpret_cast<const sockaddr*>(&addr), size) < 0 || ::listen(fd, 2) < 0) {
        LOGE("remote pads: cannot listen on @%s: %s", kSocketName, strerror(errno));
        ::close(fd);
        return false;
    }
    listen_ = fd;
    return true;
}

void RemotePads::accept() {
    const int fd = accept4(listen_, nullptr, nullptr, SOCK_NONBLOCK | SOCK_CLOEXEC);
    if (fd < 0) return;
    ucred peer{};
    socklen_t size = sizeof(peer);
    if (getsockopt(fd, SOL_SOCKET, SO_PEERCRED, &peer, &size) < 0 ||
        (peer.uid != 0 && peer.uid != remoteControlUid())) {
        LOGW("remote pads: refused uid %d", static_cast<int>(peer.uid));
        ::close(fd);
        return;
    }
    // A new connection is Remote Control started again: the old one's pads go.
    dropClient();
    client_ = fd;
    LOGI("remote pads: Remote Control connected");
    const uint8_t hello[] = {kVersion, kCanMoveOwn};
    send(client_, hello, sizeof(hello), MSG_DONTWAIT | MSG_NOSIGNAL);
}

void RemotePads::read() {
    uint8_t packet[64];
    while (client_ >= 0) {
        const ssize_t n = recv(client_, packet, sizeof(packet), 0);
        if (n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK)) return;
        if (n < 0 && errno == EINTR) continue;
        if (n <= 0) {
            dropClient();
            return;
        }
        if (static_cast<size_t>(n) != kPacketSize || packet[0] != kVersion || packet[1] > kOwnSlot) {
            continue;
        }
        const int slot = packet[1];
        if (packet[2] == kOpGone) {
            if (slot == kOwnSlot) {
                releaseOwn();
            } else {
                used_[static_cast<size_t>(slot)] = false;
                remote_[static_cast<size_t>(slot)] = State{};
                push(slot);
                prune();
            }
        } else if (packet[2] == kOpOwnSlot) {
            moveOwn(slot);
        } else if (packet[2] == kOpState) {
            State state;
            state.hat = packet[3];
            state.buttons = static_cast<uint16_t>(packet[4] | (packet[5] << 8));
            state.triggers[0] = packet[6];
            state.triggers[1] = packet[7];
            for (int i = 0; i < 4; ++i) state.axes[i] = le16(packet + 8 + 2 * i);
            if (slot == kOwnSlot) {
                applyOwn(state);
            } else {
                used_[static_cast<size_t>(slot)] = true;
                remote_[static_cast<size_t>(slot)] = state;
                push(slot);
            }
        }
    }
}

void RemotePads::setButtonRemap(const std::string& remap) {
    // Nothing may stay held that the new map no longer lets go of
    if (ownPad_) reader_ = OwnPadReader(ownPad_->info(), remap);
    if (ownSlot_ != kOwnSlot) push(ownSlot_);
}

void RemotePads::setOwnPad(const EvdevPad* pad, PadPort* port, const std::string& remap) {
    // Where it is to play stays: it does again once it is back
    const int slot = wantedSlot_;
    moveBack();
    if (own_ >= 0) {
        releaseOwn();
        ::close(own_);
        own_ = -1;
    }
    ownEnable_.clear();
    ownLast_ = State{};
    ownPad_ = pad;
    ownPort_ = port;
    ownDown_.reset();
    wantedSlot_ = slot;
    if (!pad) return;
    reader_ = OwnPadReader(pad->info(), remap);
    own_ = ::open(pad->path().c_str(), O_WRONLY | O_NONBLOCK | O_CLOEXEC);
    if (own_ < 0) {
        LOGW("remote pads: cannot write to %s: %s", pad->path().c_str(), strerror(errno));
        return;
    }
    const ButtonMap map(pad->info().keys);
    ownCodes_.fill(-1);
    for (int code = KEY_CNT - 1; code >= 0; --code) {
        if (!pad->info().keys.test(static_cast<size_t>(code))) continue;
        if (const auto button = map.button(code)) ownCodes_[index(*button)] = code;
    }
    for (size_t i = 0; i < ownAxes_.size(); ++i) {
        const int code = kAxisCodes[i];
        ownAxes_[i] = input_absinfo{};
        if (pad->info().hasAbs(code)) ioctl(own_, EVIOCGABS(static_cast<unsigned int>(code)), &ownAxes_[i]);
    }
    // /sys/class/input/eventN/device is the input device, two up from it the driver's, where
    // the joypad drivers have their switch
    char path[PATH_MAX];
    const std::string node = pad->path().substr(pad->path().find_last_of('/') + 1);
    if (realpath(("/sys/class/input/" + node + "/device/../../enable").c_str(), path)) {
        ownEnable_ = path;
        // Left off by a joyMouse that died meanwhile
        ownPaused_ = true;
        pauseOwn(false);
    }
    if (slot != kOwnSlot) moveOwn(slot);
}

// The driver reports where its sticks are at every poll, which would pull a stick held from
// afar back to the middle at once: the pad's own reports pause for as long as one is held.
void RemotePads::pauseOwn(bool pause) {
    if (pause == ownPaused_ || ownEnable_.empty()) return;
    const int fd = ::open(ownEnable_.c_str(), O_WRONLY | O_CLOEXEC);
    if (fd < 0) return;
    if (::write(fd, pause ? "0" : "1", 1) == 1) ownPaused_ = pause;
    ::close(fd);
    // A poll under way ends
    if (pause) usleep(3000);
}

void RemotePads::applyOwn(const State& state) {
    if (own_ < 0) return;
    constexpr uint8_t kPulled = 80;
    std::vector<InputEvent> events;
    const auto add = [&events](uint16_t type, int code, int value) {
        events.push_back({type, static_cast<uint16_t>(code), value});
    };
    const auto key = [&](Button button, bool now, bool before) {
        const int code = ownCodes_[index(button)];
        if (code >= 0 && now != before) add(EV_KEY, code, now ? 1 : 0);
    };
    for (size_t bit = 0; bit < std::size(kPadStateButtons); ++bit) {
        key(kPadStateButtons[bit], state.buttons & (1u << bit), ownLast_.buttons & (1u << bit));
    }
    for (size_t bit = 0; bit < std::size(kPadStateHat); ++bit) {
        key(kPadStateHat[bit], state.hat & (1u << bit), ownLast_.hat & (1u << bit));
    }
    key(Button::L2, state.triggers[0] > kPulled, ownLast_.triggers[0] > kPulled);
    key(Button::R2, state.triggers[1] > kPulled, ownLast_.triggers[1] > kPulled);
    bool held = false, was = false;
    for (int i = 0; i < 4; ++i) {
        held |= state.axes[i] != 0;
        was |= ownLast_.axes[i] != 0;
    }
    // The stand-in has no reports of its own to pause
    if (held && ownSlot_ == kOwnSlot) pauseOwn(true);
    if (held || was) {
        // All of them every time: the same value again costs nothing
        for (size_t i = 0; i < ownAxes_.size(); ++i) {
            const input_absinfo& a = ownAxes_[i];
            if (a.maximum <= a.minimum) continue;
            const int64_t middle = (static_cast<int64_t>(a.minimum) + a.maximum) / 2;
            add(EV_ABS, kAxisCodes[i], static_cast<int>(middle + state.axes[i] * (a.maximum - middle) / 32768));
        }
    }
    if (!events.empty()) {
        add(EV_SYN, SYN_REPORT, 0);
        writeOwn(events);
    }
    if (!held) pauseOwn(false);
    ownLast_ = state;
}

// Player 1: the console's own pad, or its stand-in while that pad is another player.
void RemotePads::writeOwn(const std::vector<InputEvent>& events) {
    if (ownSlot_ != kOwnSlot) {
        if (standIn_) standIn_->send(events);
        return;
    }
    std::vector<input_event> raw(events.size());
    for (size_t i = 0; i < events.size(); ++i) {
        raw[i].type = events[i].type;
        raw[i].code = events[i].code;
        raw[i].value = events[i].value;
    }
    const size_t size = raw.size() * sizeof(input_event);
    if (::write(own_, raw.data(), size) != static_cast<ssize_t>(size)) {
        LOGW("remote pads: player 1: %s", strerror(errno));
    }
}

void RemotePads::releaseOwn() {
    applyOwn(State{});
}

// The console's own pad plays in `slot` from here on.
void RemotePads::moveOwn(int slot) {
    wantedSlot_ = slot;
    if (slot == kOwnSlot) {
        moveBack();
        prune();
        return;
    }
    if (!ownPad_ || !ownPort_ || own_ < 0) return;
    if (ownSlot_ != kOwnSlot) {
        // From one player to another: what it holds goes along
        const int before = ownSlot_;
        ownSlot_ = slot;
        push(before);
        push(slot);
        prune();
        return;
    }
    if (!standIn_) {
        // Now already, so that Android has opened it when it is first needed
        standIn_ = std::make_unique<VirtualPad>(ownPad_->info(), ownPad_->extras(), "stand-in");
        if (!standIn_->open()) {
            standIn_.reset();
            wantedSlot_ = kOwnSlot;
            return;
        }
    }
    ownPort_->setAbsReporting(true);
    waited_ = 0;
    tryMove();
}

// Taking the pad away while something on it is held would leave that held in Android.
void RemotePads::tryMove() {
    if (ownSlot_ != kOwnSlot || wantedSlot_ == kOwnSlot || !standIn_) return;
    // What player 1 holds from afar is pressed again on the stand-in
    if (!ownLast_.rest()) releaseOwn();
    if (!ownAtRest() && ++waited_ < kMoveWait) return;
    if (!ownPort_->setGrabbed(true)) return;
    reader_.clear();
    ownSlot_ = wantedSlot_;
    push(ownSlot_);
    LOGI("remote pads: the console's own pad is player %d", ownSlot_ + 2);
}

// The console's own pad is player 1 again.
void RemotePads::moveBack() {
    wantedSlot_ = kOwnSlot;
    if (ownSlot_ != kOwnSlot) {
        const bool held = !ownLast_.rest() || passed_.any();
        releaseOwn();
        releasePassed();
        // What is unread when a device goes is lost: Android gets to see it let go
        if (held) usleep(20000);
        const int slot = ownSlot_;
        ownSlot_ = kOwnSlot;
        reader_.clear();
        push(slot);
        ownPort_->setGrabbed(false);
        LOGI("remote pads: the console's own pad is player 1");
    }
    if (standIn_) ownPort_->setAbsReporting(false);
    standIn_.reset();
}

bool RemotePads::ownAtRest() const {
    if (ownDown_.any()) return false;
    for (uint16_t code : kAxisCodes) {
        input_absinfo a{};
        if (!ownPad_->info().hasAbs(code) || ioctl(own_, EVIOCGABS(static_cast<unsigned int>(code)), &a) < 0 ||
            a.maximum <= a.minimum) {
            continue;
        }
        const int64_t middle = (static_cast<int64_t>(a.minimum) + a.maximum) / 2;
        if (std::abs(a.value - middle) * 10 > a.maximum - middle) return false;
    }
    return true;
}

void RemotePads::onOwnInput(const InputEvent& ev, bool busy) {
    if (ev.type == EV_KEY && ev.code < KEY_CNT) ownDown_.set(ev.code, ev.value != 0);
    if (ownSlot_ == kOwnSlot) {
        if (wantedSlot_ != kOwnSlot && !busy) tryMove();
        return;
    }
    if (busy) {
        releasePassed();
        reader_.clear();
        push(ownSlot_);
        return;
    }
    if (ev.type == EV_SYN) {
        if (ev.code != SYN_REPORT) return;
        passOn();
        push(ownSlot_);
    } else if (!reader_.apply(ev)) {
        if (ev.type == EV_KEY && ev.code < KEY_CNT) passed_.set(ev.code, ev.value != 0);
        passFrame_.push_back(ev);
    }
}

void RemotePads::passOn() {
    if (passFrame_.empty()) return;
    passFrame_.push_back({EV_SYN, SYN_REPORT, 0});
    if (standIn_) standIn_->send(passFrame_);
    passFrame_.clear();
}

void RemotePads::releasePassed() {
    if (!passed_.any()) return;
    for (size_t code = 0; code < KEY_CNT; ++code) {
        if (passed_.test(code)) passFrame_.push_back({EV_KEY, static_cast<uint16_t>(code), 0});
    }
    passOn();
    passed_.reset();
}

void RemotePads::dropClient() {
    moveBack();
    releaseOwn();
    used_.fill(false);
    remote_.fill(State{});
    prune();
    if (client_ >= 0) {
        ::close(client_);
        client_ = -1;
        LOGI("remote pads: Remote Control gone");
    }
}

bool RemotePads::wanted(int slot) const {
    return used_[static_cast<size_t>(slot)] || ownSlot_ == slot;
}

// What the slot's player does now, to its pad. The pads before it are there too, even with
// nobody on them: games count pads, the third is player 3 only after a second.
void RemotePads::push(int slot) {
    State state = remote_[static_cast<size_t>(slot)];
    if (ownSlot_ == slot) state = merge(state, reader_.state());
    for (int s = 0; s <= slot && wanted(slot); ++s) {
        auto& pad = pads_[static_cast<size_t>(s)];
        if (pad) continue;
        pad = std::make_unique<RemotePad>(s + 2);
        if (!pad->open()) {
            pad.reset();
            return;
        }
        last_[static_cast<size_t>(s)] = State{};
        spoke_[static_cast<size_t>(s)] = 0;
        LOGI("remote pads: player %d", s + 2);
    }
    auto& pad = pads_[static_cast<size_t>(slot)];
    State& last = last_[static_cast<size_t>(slot)];
    if (!pad) return;
    std::vector<InputEvent> events;
    for (size_t bit = 0; bit < std::size(kButtonCodes); ++bit) {
        const bool now = state.buttons & (1u << bit);
        if (now != static_cast<bool>(last.buttons & (1u << bit))) {
            events.push_back({EV_KEY, kButtonCodes[bit], now ? 1 : 0});
        }
    }
    if (hatX(state.hat) != hatX(last.hat)) events.push_back({EV_ABS, ABS_HAT0X, hatX(state.hat)});
    if (hatY(state.hat) != hatY(last.hat)) events.push_back({EV_ABS, ABS_HAT0Y, hatY(state.hat)});
    if (state.triggers[0] != last.triggers[0]) events.push_back({EV_ABS, ABS_Z, state.triggers[0]});
    if (state.triggers[1] != last.triggers[1]) events.push_back({EV_ABS, ABS_RZ, state.triggers[1]});
    for (int i = 0; i < 4; ++i) {
        if (state.axes[i] != last.axes[i]) events.push_back({EV_ABS, kAxisCodes[i], state.axes[i]});
    }
    if (events.empty()) return;
    if (last.rest()) wakeBelow(slot);
    events.push_back({EV_SYN, SYN_REPORT, 0});
    pad->send(events);
    last = state;
    spoke_[static_cast<size_t>(slot)] = monotonicNow();
}

// Many emulators number the pads in the order they first hear from them: the ones before
// this one say something first.
void RemotePads::wakeBelow(int slot) {
    const Nanos now = monotonicNow();
    for (int s = 0; s < slot; ++s) {
        auto& pad = pads_[static_cast<size_t>(s)];
        Nanos& spoke = spoke_[static_cast<size_t>(s)];
        if (!pad || !last_[static_cast<size_t>(s)].rest() || (spoke && now - spoke < kSpokeLately)) continue;
        pad->send({{EV_ABS, ABS_X, kTwitch}, {EV_SYN, SYN_REPORT, 0},
                   {EV_ABS, ABS_X, 0}, {EV_SYN, SYN_REPORT, 0}});
        spoke = now;
    }
}

// The pads nobody plays go, from the last one on; one before another in use stays.
void RemotePads::prune() {
    for (int slot = kSlots - 1; slot >= 0 && !wanted(slot); --slot) {
        auto& pad = pads_[static_cast<size_t>(slot)];
        if (!pad) continue;
        pad->close();
        pad.reset();
        LOGI("remote pads: player %d gone", slot + 2);
    }
}

}  // namespace joymouse

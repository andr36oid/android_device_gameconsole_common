#include "Power.h"

#include <android-base/file.h>
#include <android-base/logging.h>
#include <android-base/parseint.h>
#include <android-base/properties.h>
#include <android-base/strings.h>

namespace aidl {
namespace android {
namespace hardware {
namespace power {
namespace impl {
namespace andr36oid {

namespace {

const char kMinFreq[] = "/sys/devices/system/cpu/cpufreq/policy0/scaling_min_freq";
// The top clock allowed right now: CpuOverclock's limit or overclock, thermal throttling
const char kMaxFreq[] = "/sys/devices/system/cpu/cpufreq/policy0/scaling_max_freq";
// Kernel Tweaks > Boost length, persist.andr36oid.boost_ms (unset: 1 s)
constexpr int kInteractionMs = 1000;
// An app start that never reports its end still lets go after this
constexpr auto kLaunchLimit = std::chrono::milliseconds(5000);

std::string readFreq(const char* path) {
    std::string value;
    if (!::android::base::ReadFileToString(path, &value)) return "";
    return ::android::base::Trim(value);
}

// Game mode Steady/Max (CpuOverclock's Game Turbo) holds this lowest clock while a game runs
const char kFloorProp[] = "sys.andr36oid.cpu_floor";
// The minimum saved when the running boost began, for Game mode starting inside it (empty when none runs)
const char kBoostMinProp[] = "sys.andr36oid.boost_min";

// The lowest clock to put back when a boost ends: the one saved at its start, or Game mode's floor
// when that is higher. Game mode pins the stock top, the same value the launch boost writes, so
// without this the end of the launch boost took the floor away for a few seconds (owner ruling
// 2026-12-19: stock is a floor while a game runs).
std::string restoreMin(const std::string& saved) {
    const long floor = ::android::base::GetIntProperty<long>(kFloorProp, 0, 0, 10000000);
    long khz;
    if (floor > 0 && ::android::base::ParseInt(saved, &khz) && floor > khz) {
        return std::to_string(floor);
    }
    return saved;
}

}  // namespace

Power::Power() : mThread(&Power::run, this) {
    mThread.detach();
}

void Power::boostUntil(Clock::time_point end) {
    std::lock_guard<std::mutex> lock(mLock);
    if (mSavedMin.empty()) {
        const std::string current = readFreq(kMinFreq);
        const std::string top = readFreq(kMaxFreq);
        long khz, topKhz;
        // Already at the top (a profile, or performance mode): nothing to do
        if (!::android::base::ParseInt(current, &khz) ||
            !::android::base::ParseInt(top, &topKhz) || khz >= topKhz) {
            return;
        }
        if (!::android::base::WriteStringToFile(top, kMinFreq)) return;
        mSavedMin = current;
        mBoosted = top;
        // Game mode starting inside this boost records the real minimum from here, not the boosted one
        ::android::base::SetProperty(kBoostMinProp, current);
    }
    if (end > mEnd) mEnd = end;
    mWake.notify_one();
}

void Power::run() {
    std::unique_lock<std::mutex> lock(mLock);
    for (;;) {
        if (mSavedMin.empty()) {
            mWake.wait(lock);
            continue;
        }
        if (Clock::now() < mEnd) {
            mWake.wait_until(lock, mEnd);
            continue;
        }
        // Put the old lowest clock back, unless someone else set one meanwhile. Throttling
        // that lowered the top clock pulls the lowest one down with it: still ours.
        const std::string current = readFreq(kMinFreq);
        if (current == mBoosted || current == readFreq(kMaxFreq)) {
            ::android::base::WriteStringToFile(restoreMin(mSavedMin), kMinFreq);
        }
        mSavedMin.clear();
        ::android::base::SetProperty(kBoostMinProp, "");
    }
}

std::chrono::milliseconds Power::interaction() {
    const int ms = ::android::base::GetIntProperty("persist.andr36oid.boost_ms", 0, 0, 5000);
    return std::chrono::milliseconds(ms > 0 ? ms : kInteractionMs);
}

ndk::ScopedAStatus Power::setMode(Mode type, bool enabled) {
    // Kernel Tweaks > Clock boost on app start
    if (type == Mode::LAUNCH &&
        ::android::base::GetBoolProperty("persist.andr36oid.launch_boost_off", false)) {
        return ndk::ScopedAStatus::ok();
    }
    if (type == Mode::LAUNCH && enabled) {
        boostUntil(Clock::now() + kLaunchLimit);
    } else if (type == Mode::LAUNCH) {
        // The app is up: the boost runs out a second later, like after a button press
        std::lock_guard<std::mutex> lock(mLock);
        const auto end = Clock::now() + interaction();
        if (end < mEnd) mEnd = end;
        mWake.notify_one();
    }
    return ndk::ScopedAStatus::ok();
}

ndk::ScopedAStatus Power::isModeSupported(Mode type, bool* _aidl_return) {
    *_aidl_return = type == Mode::LAUNCH;
    return ndk::ScopedAStatus::ok();
}

ndk::ScopedAStatus Power::setBoost(Boost type, int32_t durationMs) {
    // Kernel Tweaks > Clock boost on button press
    if (type == Boost::INTERACTION &&
        !::android::base::GetBoolProperty("persist.andr36oid.boost_off", false)) {
        boostUntil(Clock::now() + (durationMs > 0 ? std::chrono::milliseconds(durationMs)
                                                  : interaction()));
    }
    return ndk::ScopedAStatus::ok();
}

ndk::ScopedAStatus Power::isBoostSupported(Boost type, bool* _aidl_return) {
    *_aidl_return = type == Boost::INTERACTION;
    return ndk::ScopedAStatus::ok();
}

}  // namespace andr36oid
}  // namespace impl
}  // namespace power
}  // namespace hardware
}  // namespace android
}  // namespace aidl

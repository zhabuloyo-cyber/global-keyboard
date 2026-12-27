#pragma once
#include <cstdint>
// Model values only. A presentation layer is never a restore target.
template <typename T> struct CCAStateLease {
    T nativeValue{}, writtenValue{};
    uint64_t generation = 0;
    bool owned = false;
    bool acquire(T current, T requested, uint64_t token) {
        if (owned || current == requested) return false;
        nativeValue = current; writtenValue = requested;
        generation = token; owned = true;
        return true;
    }
    // Always relinquish this generation; preserve an intervening native write.
    bool release(T current, uint64_t token, T &restore) {
        if (!owned || generation != token) return false;
        owned = false;
        if (!(current == writtenValue)) return false;
        restore = nativeValue;
        return true;
    }
};

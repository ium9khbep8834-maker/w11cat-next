// Shared image input limits (used by w11cat.cpp and unit tests).
#pragma once
#include <cstdint>
#include <cstddef>

namespace w11img {

constexpr uint64_t kMaxFileBytes = 8ULL * 1024ULL * 1024ULL;      // 8 MiB on disk
constexpr uint32_t kMaxDimension = 4096;                          // per side
constexpr uint64_t kMaxPixels = 4ULL * 1024ULL * 1024ULL;         // 4M pixels (max ~16 MiB decoded)
constexpr size_t kMaxCacheEntries = 32;                           // decoded icon cache cap

inline bool FileSizeAllowed(uint64_t bytes) {
    return bytes > 0 && bytes <= kMaxFileBytes;
}

inline bool DimensionsAllowed(uint64_t width, uint64_t height) {
    if (width == 0 || height == 0) return false;
    if (width > kMaxDimension || height > kMaxDimension) return false;
    if (width > kMaxPixels / height) return false; // overflow-safe pixel count check
    return true;
}

} // namespace w11img

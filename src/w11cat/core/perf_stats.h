// Pure statistics helpers for the opt-in performance diagnostics module.
// No Windows/WinRT dependencies so percentile logic can be unit tested offline.
#pragma once
#include <algorithm>
#include <cmath>
#include <cstdint>
#include <vector>

namespace w11perf {

inline uint64_t PercentileUs(std::vector<uint32_t> const& samples, double percentile) {
    if (samples.empty()) return 0;
    std::vector<uint32_t> sorted = samples;
    std::sort(sorted.begin(), sorted.end());
    double p = percentile;
    if (p < 0.0) p = 0.0;
    if (p > 1.0) p = 1.0;
    // Nearest-rank: the smallest sample with at least p*n samples <= it.
    size_t rank = (size_t)std::ceil(p * (double)sorted.size());
    if (rank == 0) rank = 1;
    if (rank > sorted.size()) rank = sorted.size();
    return (uint64_t)sorted[rank - 1];
}

} // namespace w11perf

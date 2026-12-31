#include "model/card_layout.h"
#include <set>

namespace w11card {
namespace {
std::vector<AppId> DedupDesired(std::vector<AppId> const& desired) {
    std::vector<AppId> out;
    std::set<AppId> seen;
    for (AppId id : desired) {
        if (id == 0 || !seen.insert(id).second) continue;
        out.push_back(id);
    }
    return out;
}
} // namespace

std::vector<SeqItem> MergeDesiredItems(std::vector<SeqItem> const& current,
                                       std::vector<AppId> const& desiredTiles) {
    std::vector<AppId> desired = DedupDesired(desiredTiles);
    std::set<AppId> desiredSet(desired.begin(), desired.end());

    // Preserve nested items at the gap (number of kept desired tiles before them
    // in the current sequence) where they originally appeared.
    std::vector<std::vector<SeqItem>> nestedAtGap(desired.size() + 1);
    std::set<AppId> seenKept;
    size_t keptBefore = 0;
    for (auto const& it : current) {
        if (it.kind == SeqItem::Kind::Nested) {
            size_t gap = keptBefore > desired.size() ? desired.size() : keptBefore;
            nestedAtGap[gap].push_back(it);
        } else if (it.appId != 0 && desiredSet.count(it.appId) && seenKept.insert(it.appId).second) {
            keptBefore++;
        }
    }

    std::vector<SeqItem> out;
    for (size_t i = 0; i <= desired.size(); i++) {
        for (auto const& n : nestedAtGap[i]) out.push_back(n);
        if (i < desired.size()) {
            SeqItem t;
            t.kind = SeqItem::Kind::Tile;
            t.appId = desired[i];
            out.push_back(t);
        }
    }
    return out;
}

CardLayout PlanCardLayout(std::vector<SeqItem> const& current,
                          std::vector<AppId> const& desiredTiles,
                          bool hasOverflowStack) {
    CardLayout plan;
    std::vector<SeqItem> eff = MergeDesiredItems(current, desiredTiles);
    size_t n = eff.size();
    if (n == 0) return plan;
    if (n <= kMaxTopSlots) {
        plan.topSlots.assign(eff.begin(), eff.end());
        return plan;
    }
    if (!hasOverflowStack) {
        plan.topSlots.assign(eff.begin(), eff.begin() + kMaxTopSlots);
        return plan;
    }
    plan.overflow = true;
    plan.topSlots.assign(eff.begin(), eff.begin() + kDirectSlotsWithOverflow);
    size_t ovCount = n - kDirectSlotsWithOverflow;
    if (ovCount > kMaxOverflowItems) ovCount = kMaxOverflowItems;
    plan.overflowItems.assign(eff.begin() + kDirectSlotsWithOverflow,
                              eff.begin() + kDirectSlotsWithOverflow + ovCount);
    return plan;
}

} // namespace w11card

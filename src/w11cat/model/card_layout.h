// Pure card/group item ordering and card slot planning (WinRT-free).
//
// Native Start Menu category groups contain two kinds of items:
//  - regular application tiles (tracked by AppRegistry via AppId), and
//  - nested entries (suites / folders) that are opaque to the app registry.
// Card previews also use a native overflow stack object as the 4th slot when
// more than 4 effective items exist. This module computes the effective order
// and slot layout without touching WinRT, so it can be unit tested offline.
#pragma once
#include "model/app_registry.h"
#include <cstdint>
#include <vector>

namespace w11card {

// One item in a category group or card preview list.
struct SeqItem {
    enum class Kind { Tile, Nested };
    Kind kind = Kind::Tile;
    AppId appId = 0;        // Tile only: registered app identity
    uint32_t opaqueId = 0;  // Nested only: caller-owned handle for the object

    bool operator==(SeqItem const& o) const {
        return kind == o.kind && appId == o.appId && opaqueId == o.opaqueId;
    }
    bool operator!=(SeqItem const& o) const { return !(*this == o); }
};

// Merges the desired tile order with nested items from the current sequence.
// - Clicking/nested items are preserved in their relative gaps between kept tiles.
// - Current tiles not present in desiredTiles are dropped (moved out of the group).
// - Desired tiles missing from current are inserted in desired order.
// - Duplicate desired AppIds are ignored (first occurrence wins).
std::vector<SeqItem> MergeDesiredItems(std::vector<SeqItem> const& current,
                                       std::vector<AppId> const& desiredTiles);

struct CardLayout {
    // Visible card slots except the overflow stack object itself:
    //  - <=4 effective items: up to 4 slots, overflow=false
    //  - >4 effective items with a reusable stack: first 3 items, overflow=true
    //    (caller appends the native stack object as the 4th top-level slot)
    //  - >4 effective items without a stack: first 4 items, overflow=false
    std::vector<SeqItem> topSlots;
    bool overflow = false;
    // Effective items placed inside the native stack (at most 4, from index 3).
    std::vector<SeqItem> overflowItems;
};

constexpr size_t kMaxTopSlots = 4;
constexpr size_t kDirectSlotsWithOverflow = 3;
constexpr size_t kMaxOverflowItems = 4;

// Computes compact card slot layout from current preview items and desired tiles.
// Never invents items: every output item comes from desiredTiles or a current
// nested entry. An invalid/unmappable regular tile is dropped rather than kept
// as a blank slot.
CardLayout PlanCardLayout(std::vector<SeqItem> const& current,
                          std::vector<AppId> const& desiredTiles,
                          bool hasOverflowStack);

} // namespace w11card

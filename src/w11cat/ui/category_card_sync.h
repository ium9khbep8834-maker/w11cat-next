// UI/Integration layer: native category card ItemsSource synchronization.
// WinRT access lives here; pure slot/merge rules live in model/card_layout.
#pragma once
#include <functional>
#include <map>
#include <string>
#include <vector>
#include <winrt/Windows.Foundation.h>
#include <winrt/Windows.Foundation.Collections.h>
#include <winrt/Windows.UI.Xaml.Controls.h>
#include "model/app_registry.h"

namespace w11ui {

// Snapshot of the data needed to sync one card, collected by the caller under
// its configuration/registry lock.
struct CardSyncSnapshot {
    bool dirty = false;
    std::vector<AppId> desiredIds;                              // in display order
    std::map<AppId, winrt::Windows::Foundation::IInspectable> desiredVms;
    std::map<void*, AppId> abiToId;                             // current VM ABI -> AppId
};

using CardSnapshotProvider = std::function<CardSyncSnapshot(std::wstring const& key)>;

// Syncs a dirty card's preview ItemsSource with the desired app ids while
// preserving opaque nested items (suites/folders) and the native overflow stack.
// Must be called on the UI thread. `snapshot` must be safe to call there.
void SyncCardItems(winrt::Windows::UI::Xaml::Controls::ItemsControl const& ic,
                   std::wstring const& key,
                   CardSnapshotProvider const& snapshot);

// Clears cached native overflow stack objects (called on runtime reset).
void ResetCardSyncState();

// Drops the cached native overflow stack object for a deleted category key.
void ForgetCardSyncKey(std::wstring const& key);

} // namespace w11ui

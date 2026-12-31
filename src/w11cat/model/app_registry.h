// Application registry: reconciles successive full snapshots of the native
// Start Menu app list into stable internal AppIds, separate from UI display
// names. Pure data model (no WinRT) so it can be unit tested offline.
//
// Identity limitations (documented, not guessed):
//  - StartMenu.dll does not expose a verified public AUMID/PFN reader for the
//    tile view-models we hook. We therefore build internal identity from:
//      1) opaque VM object address (vmKey) when available -> follows renames,
//      2) display name + native category -> follows moves between native groups
//         and VM object rebuilds,
//      3) display name alone -> follows native category moves,
//      4) otherwise a new AppId is allocated.
//  - Duplicate display names are never collapsed: each occurrence gets its own
//    AppId. User-facing config (custom category membership / appDest) is still
//    keyed by display name and therefore applies to every live app with that
//    name; this is the documented compatibility limit of the v2 config format.
#pragma once
#include <cstdint>
#include <map>
#include <string>
#include <utility>
#include <vector>

using AppId = uint64_t;

struct AppObservation {
    std::wstring name;
    int nativeCat = -1;
    uintptr_t vmKey = 0;
};

struct AppSnapshot {
    std::vector<AppObservation> apps;
};

struct AppEntry {
    AppId id = 0;
    std::wstring name;
    int nativeCat = -1;
    uintptr_t vmKey = 0;
    bool present = false;          // observed in the most recent snapshot
    int absentGenerations = 0;     // consecutive full snapshots without this app
};

struct RegistryUpdate {
    std::vector<AppId> liveOrder;                  // present AppIds in stable order
    std::vector<AppId> observationIds;            // parallels AppSnapshot::apps (matched/created AppId)
    std::vector<std::wstring> removedNames;        // entries pruned this update
    std::vector<std::pair<std::wstring, std::wstring>> renamed; // (old, new)
    bool anyChange = false;
};

class AppRegistry {
public:
    static constexpr int kPruneAfterGenerations = 3;

    void Clear();
    RegistryUpdate Update(AppSnapshot const& snapshot);

    AppEntry const* FindById(AppId id) const;
    AppEntry const* FindByNameFirst(std::wstring const& name) const;
    std::vector<AppEntry const*> FindAllByName(std::wstring const& name) const;
    std::vector<AppEntry const*> PresentEntries() const;
    std::vector<AppId> PresentOrder() const;
    std::map<AppId, AppEntry> const& All() const { return entries_; }
    size_t PresentCount() const;

private:
    std::map<AppId, AppEntry> entries_;
    std::vector<AppId> order_;
    AppId nextId_ = 1;
};

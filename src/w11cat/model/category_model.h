// Pure category / sync model:
//   CollectSnapshot (WinRT, in ui/category_sync) -> BuildDesiredState (pure, here)
//   -> ApplyDesiredState (WinRT, in ui/category_sync).
// Everything in this header is WinRT-free and covered by offline unit tests.
#pragma once
#include "model/app_registry.h"
#include "storage/config_store.h"
#include <set>
#include <string>
#include <utility>
#include <vector>

// Snapshot of one native category group as observed from the live WinRT collection.
struct NativeGroupSnapshot {
    int catId = -1;
    std::wstring name;
    std::vector<AppId> appIds;
};

// Desired content of one group (native or custom) derived purely from config + registry.
struct GroupPlan {
    std::wstring key;            // "cat:N" or "custom:<id>"
    std::wstring name;           // current display name (custom name / rename / native fallback)
    bool isCustom = false;
    bool existsInNative = false; // native group present in the current snapshot
    int nativeCat = -1;
    std::vector<AppId> appIds;   // desired apps in display order
};

struct DesiredState {
    std::vector<GroupPlan> nativeGroups;   // one per NativeGroupSnapshot, same order
    std::vector<GroupPlan> customGroups;   // one per cfg.customs, same order
    std::set<std::wstring> dirtyKeys;      // groups whose card preview must be synced (config changed them)
    bool nativeChanges = false;            // at least one native group currently differs from desired
};

// Destination key for an app, honoring: appDest override -> custom membership -> native category.
// "none" means hidden from all categories. Returns "" when no destination can be determined.
std::wstring EffectiveDestKey(Config const& cfg, AppEntry const& appEntry);

// Same, resolved by display name (used by UI helpers that only know the name).
std::wstring EffectiveDestByName(Config const& cfg, AppRegistry const& reg, std::wstring const& appName);

std::wstring DisplayNameForGroup(Config const& cfg, std::wstring const& key, std::wstring const& nativeNameFallback);

// Pure desired-state computation. Deterministic and side-effect free.
DesiredState BuildDesiredState(Config const& cfg, AppRegistry const& reg,
                               std::vector<NativeGroupSnapshot> const& nativeGroups);

// Whether applying `desired` to a current app id list would be a no-op.
bool AppListsEqual(std::vector<AppId> const& current, std::vector<AppId> const& desired);

// ---- pure config mutations (caller holds g_cfgMu / saves) ----
void ConfigAddAppToCategory(Config& cfg, AppRegistry const& reg, std::wstring const& app, std::wstring const& targetKey);
void ConfigRemoveAppFromCategory(Config& cfg, std::wstring const& app, std::wstring const& key);
void ConfigCreateCustom(Config& cfg, std::wstring const& id, std::wstring const& name, std::wstring const& parent = L"");
void ConfigDeleteCustom(Config& cfg, std::wstring const& key);
void ConfigMigrateAppRename(Config& cfg, std::wstring const& oldName, std::wstring const& newName);
// Removes app references that no longer exist in the live registry.
// Returns the number of removed references.
size_t PruneConfigReferences(Config& cfg, std::set<std::wstring> const& liveNames);

#include "model/category_model.h"
#include <algorithm>

namespace {
std::wstring NormalizeDest(Config const& cfg, std::wstring const& raw) {
    if (raw.empty()) return L"";
    if (raw == L"none") return raw;
    if (IsCustomKey(raw)) {
        if (FindCustomIn(cfg, raw)) return raw;
        return L"";
    }
    if (raw.rfind(L"cat:", 0) == 0) {
        int id = CatIdFromKey(raw);
        return id >= 0 ? KeyForCat(id) : L"";
    }
    return L"";
}

// Name-only compatibility lookup: only consider apps that are present in the
// current registry snapshot (never stale absent records). Matches stage-2 rule.
AppEntry const* FindPresentByNameFirst(AppRegistry const& reg, std::wstring const& name) {
    for (AppId id : reg.PresentOrder()) {
        auto const* e = reg.FindById(id);
        if (e && e->present && e->name == name) return e;
    }
    return nullptr;
}
} // namespace

std::wstring EffectiveDestKey(Config const& cfg, AppEntry const& e) {
    auto it = cfg.appDest.find(e.name);
    if (it != cfg.appDest.end() && !it->second.empty()) {
        std::wstring d = NormalizeDest(cfg, it->second);
        if (!d.empty()) return d;
    }
    for (auto const& c : cfg.customs) {
        if (std::find(c.apps.begin(), c.apps.end(), e.name) != c.apps.end()) return CustomKey(c.id);
    }
    if (e.nativeCat >= 0) return KeyForCat(e.nativeCat);
    return L"";
}

std::wstring EffectiveDestByName(Config const& cfg, AppRegistry const& reg, std::wstring const& appName) {
    if (auto* e = FindPresentByNameFirst(reg, appName)) return EffectiveDestKey(cfg, *e);
    auto it = cfg.appDest.find(appName);
    if (it != cfg.appDest.end() && !it->second.empty()) {
        std::wstring d = NormalizeDest(cfg, it->second);
        if (!d.empty()) return d;
    }
    for (auto const& c : cfg.customs) {
        if (std::find(c.apps.begin(), c.apps.end(), appName) != c.apps.end()) return CustomKey(c.id);
    }
    return L"";
}

std::wstring DisplayNameForGroup(Config const& cfg, std::wstring const& key, std::wstring const& nativeNameFallback) {
    if (auto const* c = FindCustomIn(cfg, key)) return c->name;
    auto it = cfg.renames.find(key);
    if (it != cfg.renames.end() && !it->second.empty()) return it->second;
    return nativeNameFallback;
}

DesiredState BuildDesiredState(Config const& cfg, AppRegistry const& reg,
                               std::vector<NativeGroupSnapshot> const& nativeGroups) {
    DesiredState out;
    std::vector<AppId> order = reg.PresentOrder();

    // Per-app resolved destination (once per app).
    std::map<AppId, std::wstring> dest;
    for (AppId id : order) {
        auto const* e = reg.FindById(id);
        if (e) dest[id] = EffectiveDestKey(cfg, *e);
    }

    // Dirty groups: only groups whose membership config actually changes need card preview sync.
    for (AppId id : order) {
        auto const* e = reg.FindById(id);
        if (!e) continue;
        std::wstring d = dest[id];
        std::wstring nat = e->nativeCat >= 0 ? KeyForCat(e->nativeCat) : L"";
        if (d.empty() || d == nat) continue;
        if (d != L"none") out.dirtyKeys.insert(d);
        if (!nat.empty()) out.dirtyKeys.insert(nat);
    }
    for (auto const& c : cfg.customs) out.dirtyKeys.insert(CustomKey(c.id));

    // Native groups: preserve snapshot order; app order = appOrder override + registry order.
    for (auto const& ng : nativeGroups) {
        GroupPlan p;
        p.key = KeyForCat(ng.catId);
        p.nativeCat = ng.catId;
        p.existsInNative = true;
        p.isCustom = false;
        p.name = DisplayNameForGroup(cfg, p.key, ng.name);
        auto addUnique = [&](AppId id) {
            if (std::find(p.appIds.begin(), p.appIds.end(), id) == p.appIds.end()) p.appIds.push_back(id);
        };
        auto oit = cfg.appOrder.find(p.key);
        if (oit != cfg.appOrder.end()) {
            for (auto const& nm : oit->second) {
                for (AppId id : order) {
                    auto const* e = reg.FindById(id);
                    if (e && e->name == nm && dest[id] == p.key) addUnique(id);
                }
            }
        }
        for (AppId id : order) {
            if (dest[id] == p.key) addUnique(id);
        }
        if (!AppListsEqual(ng.appIds, p.appIds)) out.nativeChanges = true;
        out.nativeGroups.push_back(std::move(p));
    }

    // Custom groups: config order; membership order honors appOrder then cfg.customs[].apps order.
    for (auto const& c : cfg.customs) {
        GroupPlan p;
        p.key = CustomKey(c.id);
        p.name = c.name;
        p.isCustom = true;
        auto addUnique = [&](AppId id) {
            if (std::find(p.appIds.begin(), p.appIds.end(), id) == p.appIds.end()) p.appIds.push_back(id);
        };
        auto oit = cfg.appOrder.find(p.key);
        if (oit != cfg.appOrder.end()) {
            for (auto const& nm : oit->second) {
                for (AppId id : order) {
                    auto const* e = reg.FindById(id);
                    if (e && e->name == nm && dest[id] == p.key) addUnique(id);
                }
            }
        }
        for (auto const& nm : c.apps) {
            for (AppId id : order) {
                auto const* e = reg.FindById(id);
                if (e && e->name == nm && dest[id] == p.key) addUnique(id);
            }
        }
        for (AppId id : order) {
            if (dest[id] == p.key) addUnique(id);
        }
        out.customGroups.push_back(std::move(p));
    }
    return out;
}

bool AppListsEqual(std::vector<AppId> const& current, std::vector<AppId> const& desired) {
    if (current.size() != desired.size()) return false;
    for (size_t i = 0; i < current.size(); i++) if (current[i] != desired[i]) return false;
    return true;
}

void ConfigAddAppToCategory(Config& cfg, AppRegistry const& reg, std::wstring const& app, std::wstring const& targetKey) {
    for (auto& c : cfg.customs) c.apps.erase(std::remove(c.apps.begin(), c.apps.end(), app), c.apps.end());
    if (IsCustomKey(targetKey)) {
        if (auto* c = FindCustomIn(cfg, targetKey)) {
            if (std::find(c->apps.begin(), c->apps.end(), app) == c->apps.end()) c->apps.push_back(app);
        }
        cfg.appDest[app] = targetKey;
    } else {
        auto const* e = FindPresentByNameFirst(reg, app);
        if (e && e->nativeCat >= 0 && KeyForCat(e->nativeCat) == targetKey) cfg.appDest.erase(app);
        else cfg.appDest[app] = targetKey;
    }
}

void ConfigRemoveAppFromCategory(Config& cfg, std::wstring const& app, std::wstring const& key) {
    if (IsCustomKey(key)) {
        if (auto* c = FindCustomIn(cfg, key)) c->apps.erase(std::remove(c->apps.begin(), c->apps.end(), app), c->apps.end());
        auto it = cfg.appDest.find(app);
        if (it != cfg.appDest.end() && it->second == key) cfg.appDest.erase(it);
    } else {
        cfg.appDest[app] = L"none";
    }
}

void ConfigCreateCustom(Config& cfg, std::wstring const& id, std::wstring const& name, std::wstring const& parent) {
    CustomCategory c;
    c.id = id;
    c.name = name;
    c.parent = parent;
    cfg.customs.push_back(c);
}

void ConfigDeleteCustom(Config& cfg, std::wstring const& key) {
    if (!IsCustomKey(key)) return;
    std::wstring id = key.substr(7);
    cfg.customs.erase(std::remove_if(cfg.customs.begin(), cfg.customs.end(),
                                     [&](CustomCategory const& c) { return c.id == id; }),
                      cfg.customs.end());
    for (auto it = cfg.appDest.begin(); it != cfg.appDest.end();) {
        if (it->second == key) it = cfg.appDest.erase(it);
        else ++it;
    }
    cfg.icons.erase(key);
}

void ConfigMigrateAppRename(Config& cfg, std::wstring const& oldName, std::wstring const& newName) {
    if (oldName.empty() || newName.empty() || oldName == newName) return;
    auto it = cfg.appDest.find(oldName);
    if (it != cfg.appDest.end()) {
        std::wstring v = it->second;
        cfg.appDest.erase(it);
        if (cfg.appDest.find(newName) == cfg.appDest.end()) cfg.appDest[newName] = v;
    }
    for (auto& c : cfg.customs) {
        bool had = false;
        for (auto& a : c.apps) { if (a == oldName) { a = newName; had = true; } }
        if (had) {
            std::vector<std::wstring> uniq;
            for (auto& a : c.apps) if (std::find(uniq.begin(), uniq.end(), a) == uniq.end()) uniq.push_back(a);
            c.apps.swap(uniq);
        }
    }
}

size_t PruneConfigReferences(Config& cfg, std::set<std::wstring> const& liveNames) {
    size_t removed = 0;
    for (auto& c : cfg.customs) {
        size_t before = c.apps.size();
        c.apps.erase(std::remove_if(c.apps.begin(), c.apps.end(),
                                    [&](std::wstring const& n) { return liveNames.count(n) == 0; }),
                     c.apps.end());
        removed += before - c.apps.size();
    }
    for (auto it = cfg.appDest.begin(); it != cfg.appDest.end();) {
        if (liveNames.count(it->first) == 0) { it = cfg.appDest.erase(it); removed++; }
        else ++it;
    }
    return removed;
}

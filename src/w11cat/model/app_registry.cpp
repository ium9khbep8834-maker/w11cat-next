#include "model/app_registry.h"
#include <algorithm>
#include <set>

void AppRegistry::Clear() {
    entries_.clear();
    order_.clear();
    nextId_ = 1;
}

RegistryUpdate AppRegistry::Update(AppSnapshot const& snapshot) {
    RegistryUpdate out;
    out.observationIds.reserve(snapshot.apps.size());
    size_t beforeCount = 0;
    for (auto& kv : entries_) {
        if (kv.second.present) beforeCount++;
        kv.second.present = false;
    }
    std::set<AppId> matched;

    for (auto const& obs : snapshot.apps) {
        AppEntry* e = nullptr;
        // 1) VM object identity: follows rename of the same tile view-model.
        if (obs.vmKey) {
            for (auto& kv : entries_) {
                if (matched.count(kv.first) == 0 && kv.second.vmKey == obs.vmKey) { e = &kv.second; break; }
            }
        }
        // 2) Same display name + same native category (handles VM rebuild).
        if (!e && !obs.name.empty()) {
            for (auto& kv : entries_) {
                if (matched.count(kv.first) == 0 && kv.second.name == obs.name && kv.second.nativeCat == obs.nativeCat) { e = &kv.second; break; }
            }
        }
        // 3) Same display name, different native category (app moved between native groups).
        if (!e && !obs.name.empty()) {
            for (auto& kv : entries_) {
                if (matched.count(kv.first) == 0 && kv.second.name == obs.name) { e = &kv.second; break; }
            }
        }
        if (!e) {
            AppEntry ne;
            ne.id = nextId_++;
            ne.name = obs.name;
            ne.nativeCat = obs.nativeCat;
            ne.vmKey = obs.vmKey;
            ne.present = true;
            ne.absentGenerations = 0;
            entries_[ne.id] = ne;
            order_.push_back(ne.id);
            matched.insert(ne.id);
            out.observationIds.push_back(ne.id);
            out.anyChange = true;
            continue;
        }
        if (!obs.name.empty() && e->name != obs.name) {
            out.renamed.emplace_back(e->name, obs.name);
            e->name = obs.name;
            out.anyChange = true;
        }
        if (e->nativeCat != obs.nativeCat) {
            e->nativeCat = obs.nativeCat;
            out.anyChange = true;
        }
        if (obs.vmKey) e->vmKey = obs.vmKey;
        e->present = true;
        e->absentGenerations = 0;
        matched.insert(e->id);
        out.observationIds.push_back(e->id);
    }

    std::vector<AppId> toErase;
    for (auto& kv : entries_) {
        if (matched.count(kv.first)) continue;
        if (kv.second.absentGenerations < 100000) kv.second.absentGenerations++;
        if (kv.second.absentGenerations >= kPruneAfterGenerations) toErase.push_back(kv.first);
    }
    for (AppId id : toErase) {
        auto it = entries_.find(id);
        if (it == entries_.end()) continue;
        out.removedNames.push_back(it->second.name);
        entries_.erase(it);
        order_.erase(std::remove(order_.begin(), order_.end(), id), order_.end());
        out.anyChange = true;
    }

    out.liveOrder.reserve(order_.size());
    for (AppId id : order_) {
        auto it = entries_.find(id);
        if (it != entries_.end() && it->second.present) out.liveOrder.push_back(id);
    }
    if (out.liveOrder.size() != beforeCount) out.anyChange = true;
    return out;
}

AppEntry const* AppRegistry::FindById(AppId id) const {
    auto it = entries_.find(id);
    return it == entries_.end() ? nullptr : &it->second;
}

AppEntry const* AppRegistry::FindByNameFirst(std::wstring const& name) const {
    for (AppId id : order_) {
        auto it = entries_.find(id);
        if (it != entries_.end() && it->second.name == name) return &it->second;
    }
    return nullptr;
}

std::vector<AppEntry const*> AppRegistry::FindAllByName(std::wstring const& name) const {
    std::vector<AppEntry const*> out;
    for (AppId id : order_) {
        auto it = entries_.find(id);
        if (it != entries_.end() && it->second.name == name) out.push_back(&it->second);
    }
    return out;
}

std::vector<AppEntry const*> AppRegistry::PresentEntries() const {
    std::vector<AppEntry const*> out;
    for (AppId id : order_) {
        auto it = entries_.find(id);
        if (it != entries_.end() && it->second.present) out.push_back(&it->second);
    }
    return out;
}

std::vector<AppId> AppRegistry::PresentOrder() const {
    std::vector<AppId> out;
    for (AppId id : order_) {
        auto it = entries_.find(id);
        if (it != entries_.end() && it->second.present) out.push_back(id);
    }
    return out;
}

size_t AppRegistry::PresentCount() const {
    size_t n = 0;
    for (auto const& kv : entries_) if (kv.second.present) n++;
    return n;
}

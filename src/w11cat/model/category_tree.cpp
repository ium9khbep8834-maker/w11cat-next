#include "model/category_tree.h"
#include "model/app_registry.h"
#include "model/category_model.h"
#include <algorithm>
#include <set>

namespace {
std::wstring CustomKeyOfId(std::wstring const& id) { return L"custom:" + id; }

bool KeyIsCustomNode(Config const& cfg, std::wstring const& key) {
    return IsCustomCategoryKey(key) && FindCustomNode(cfg, key) != nullptr;
}

void RemoveAppFromAllCustoms(Config& cfg, std::wstring const& app) {
    for (auto& c : cfg.customs) {
        c.apps.erase(std::remove(c.apps.begin(), c.apps.end(), app), c.apps.end());
    }
}

void RemoveAppFromOrders(Config& cfg, std::wstring const& app) {
    for (auto& kv : cfg.appOrder) {
        kv.second.erase(std::remove(kv.second.begin(), kv.second.end(), app), kv.second.end());
    }
}

bool EnsureAppInList(Config& cfg, std::wstring const& key, std::wstring const& app, bool front) {
    auto& v = cfg.appOrder[key];
    if (std::find(v.begin(), v.end(), app) != v.end()) return false;
    if (front) v.insert(v.begin(), app);
    else v.push_back(app);
    return true;
}

std::wstring NameOfNode(Config const& cfg, std::wstring const& key,
                        std::map<int, std::wstring> const& nativeNames) {
    if (IsCustomCategoryKey(key)) {
        if (auto const* n = FindCustomNode(cfg, key)) return n->name;
        return key;
    }
    if (key.rfind(L"cat:", 0) == 0) {
        auto rn = cfg.renames.find(key);
        if (rn != cfg.renames.end() && !rn->second.empty()) return rn->second;
        int cat = CatIdFromKey(key);
        auto nn = nativeNames.find(cat);
        if (nn != nativeNames.end() && !nn->second.empty()) return nn->second;
    }
    return key;
}
} // namespace

bool IsRootCategoryKey(std::wstring const& key) { return key.empty(); }
bool IsCustomCategoryKey(std::wstring const& key) { return key.rfind(L"custom:", 0) == 0; }
std::wstring CustomIdFromCategoryKey(std::wstring const& key) {
    return IsCustomCategoryKey(key) ? key.substr(7) : std::wstring();
}
CustomCategory const* FindCustomNode(Config const& cfg, std::wstring const& key) {
    if (!IsCustomCategoryKey(key)) return nullptr;
    std::wstring id = key.substr(7);
    if (id.empty()) return nullptr;
    for (auto const& c : cfg.customs) if (c.id == id) return &c;
    return nullptr;
}
CustomCategory* FindCustomNode(Config& cfg, std::wstring const& key) {
    if (!IsCustomCategoryKey(key)) return nullptr;
    std::wstring id = key.substr(7);
    if (id.empty()) return nullptr;
    for (auto& c : cfg.customs) if (c.id == id) return &c;
    return nullptr;
}

bool IsValidGroupTarget(Config const& cfg, std::wstring const& key) {
    if (key.rfind(L"cat:", 0) == 0) return CatIdFromKey(key) >= 0;
    if (IsCustomCategoryKey(key)) return FindCustomNode(cfg, key) != nullptr;
    return false;
}

bool IsValidCategoryParent(Config const& cfg, std::wstring const& parentKey, std::wstring const& excludeKey) {
    if (parentKey.empty()) return true;
    if (parentKey.rfind(L"cat:", 0) == 0) return CatIdFromKey(parentKey) >= 0;
    if (!IsCustomCategoryKey(parentKey)) return false;
    if (FindCustomNode(cfg, parentKey) == nullptr) return false;
    if (!excludeKey.empty() && parentKey == excludeKey) return false;
    if (!excludeKey.empty() && IsCategoryDescendant(cfg, parentKey, excludeKey)) return false;
    return true;
}

std::wstring ParentOfCategory(Config const& cfg, std::wstring const& key) {
    if (IsCustomCategoryKey(key)) {
        if (auto const* n = FindCustomNode(cfg, key)) return n->parent;
        return L"";
    }
    return L""; // native categories and root have no parent (root level)
}

std::vector<std::wstring> CategoryPathKeys(Config const& cfg, std::wstring const& key) {
    std::vector<std::wstring> out;
    if (key.empty()) return out;
    if (!IsCustomCategoryKey(key) && key.rfind(L"cat:", 0) != 0) return out;
    std::wstring cur = key;
    std::set<std::wstring> seen;
    for (size_t i = 0; i <= kMaxCategoryDepth + 2; i++) {
        if (cur.empty() || !seen.insert(cur).second) break;
        out.push_back(cur);
        if (cur.rfind(L"cat:", 0) == 0) break;
        auto const* n = FindCustomNode(cfg, cur);
        if (!n) break;
        cur = n->parent;
    }
    std::reverse(out.begin(), out.end());
    return out;
}

std::wstring CategoryDisplayName(Config const& cfg, std::wstring const& key,
                                 std::map<int, std::wstring> const& nativeNames) {
    return NameOfNode(cfg, key, nativeNames);
}

std::vector<std::wstring> CategoryPathLabels(Config const& cfg, std::wstring const& key,
                                             std::map<int, std::wstring> const& nativeNames) {
    std::vector<std::wstring> out;
    for (auto const& k : CategoryPathKeys(cfg, key)) out.push_back(NameOfNode(cfg, k, nativeNames));
    return out;
}

std::vector<std::wstring> ChildCategoryKeys(Config const& cfg, std::wstring const& parentKey,
                                            std::vector<std::wstring> const& nativeRootKeys) {
    std::vector<std::wstring> out;
    if (parentKey.empty()) {
        for (auto const& k : nativeRootKeys) {
            if (k.rfind(L"cat:", 0) == 0 && CatIdFromKey(k) >= 0) out.push_back(k);
        }
    }
    for (auto const& c : cfg.customs) {
        if (c.parent == parentKey) out.push_back(CustomKeyOfId(c.id));
    }
    return out;
}

bool IsCategoryDescendant(Config const& cfg, std::wstring const& candidate, std::wstring const& ancestor) {
    if (candidate.empty() || ancestor.empty() || candidate == ancestor) return false;
    std::wstring cur = ParentOfCategory(cfg, candidate);
    std::set<std::wstring> seen;
    for (size_t i = 0; i < kMaxCategoryDepth + 4 && !cur.empty(); i++) {
        if (cur == ancestor) return true;
        if (!seen.insert(cur).second) return false;
        cur = ParentOfCategory(cfg, cur);
    }
    return false;
}

size_t CategoryDepth(Config const& cfg, std::wstring const& key) {
    if (key.empty()) return 0;
    std::wstring cur = key;
    std::set<std::wstring> seen;
    size_t depth = 0;
    for (size_t i = 0; i <= kMaxCategoryDepth + 2 && !cur.empty(); i++) {
        if (!seen.insert(cur).second) return depth; // cycle: bounded result
        depth++;
        if (cur.rfind(L"cat:", 0) == 0) break;
        auto const* n = FindCustomNode(cfg, cur);
        if (!n) break;
        cur = n->parent;
    }
    return depth;
}

std::vector<CategoryTreeIssue> ValidateCategoryTree(Config const& cfg) {
    std::vector<CategoryTreeIssue> issues;
    std::set<std::wstring> ids;
    if (cfg.customs.size() > kMaxCustomCategoryNodes) {
        issues.push_back({L"", L"custom node count exceeds limit"});
    }
    for (auto const& c : cfg.customs) {
        if (!IsValidCustomId(c.id)) issues.push_back({CustomKeyOfId(c.id), L"invalid category id"});
        else if (!ids.insert(c.id).second) issues.push_back({CustomKeyOfId(c.id), L"duplicate category id"});
        if (c.name.empty() || c.name.size() > 256) issues.push_back({CustomKeyOfId(c.id), L"invalid category name"});
        if (!c.parent.empty()) {
            if (c.parent == CustomKeyOfId(c.id)) issues.push_back({CustomKeyOfId(c.id), L"category is its own parent"});
            else if (c.parent.rfind(L"cat:", 0) == 0) {
                if (CatIdFromKey(c.parent) < 0) issues.push_back({CustomKeyOfId(c.id), L"invalid native parent key"});
            } else if (IsCustomCategoryKey(c.parent)) {
                if (FindCustomNode(cfg, c.parent) == nullptr) issues.push_back({CustomKeyOfId(c.id), L"parent category does not exist"});
            } else {
                issues.push_back({CustomKeyOfId(c.id), L"invalid parent key"});
            }
        }
        if (CategoryDepth(cfg, CustomKeyOfId(c.id)) > kMaxCategoryDepth) {
            issues.push_back({CustomKeyOfId(c.id), L"category tree exceeds max depth"});
        }
    }
    // cycle detection (iterative parent walk per node with bound)
    for (auto const& c : cfg.customs) {
        std::wstring cur = CustomKeyOfId(c.id);
        std::set<std::wstring> seen;
        for (size_t step = 0; step <= kMaxCategoryDepth + 2 && !cur.empty(); step++) {
            if (!seen.insert(cur).second) {
                issues.push_back({CustomKeyOfId(c.id), L"category cycle detected"});
                break;
            }
            auto const* n = FindCustomNode(cfg, cur);
            if (!n) break;
            cur = n->parent;
        }
    }
    return issues;
}

std::vector<std::wstring> NormalizeCategoryTree(Config& cfg) {
    std::vector<std::wstring> warnings;
    // 1) Drop invalid/duplicate nodes (keep first occurrence).
    {
        std::set<std::wstring> ids;
        std::vector<CustomCategory> kept;
        kept.reserve(cfg.customs.size());
        for (auto& c : cfg.customs) {
            if (!IsValidCustomId(c.id)) {
                warnings.push_back(L"dropped custom node with invalid id");
                continue;
            }
            if (!ids.insert(c.id).second) {
                warnings.push_back(L"dropped duplicate custom node id=" + c.id);
                continue;
            }
            if (c.name.empty() || c.name.size() > 256) {
                warnings.push_back(L"dropped custom node with invalid name id=" + c.id);
                continue;
            }
            kept.push_back(std::move(c));
        }
        cfg.customs.swap(kept);
    }
    // 2) Parent existence/type repairs.
    for (auto& c : cfg.customs) {
        std::wstring key = CustomKeyOfId(c.id);
        if (c.parent.empty()) continue;
        bool ok = false;
        if (c.parent.rfind(L"cat:", 0) == 0) ok = CatIdFromKey(c.parent) >= 0;
        else if (IsCustomCategoryKey(c.parent)) ok = (c.parent != key) && FindCustomNode(cfg, c.parent) != nullptr;
        if (!ok) {
            warnings.push_back(L"moved node to root due to invalid parent: " + key + L" parent=" + c.parent);
            c.parent.clear();
        }
    }
    // 3) Break cycles until none remain (iterative, bounded).
    for (size_t pass = 0; pass < cfg.customs.size() + 1; pass++) {
        bool changed = false;
        for (auto& c : cfg.customs) {
            std::wstring start = CustomKeyOfId(c.id);
            std::wstring cur = start;
            std::set<std::wstring> seen;
            for (size_t step = 0; step <= kMaxCategoryDepth + 2 && !cur.empty(); step++) {
                auto const* n = FindCustomNode(cfg, cur);
                if (!n) break;
                cur = n->parent;
                if (cur.empty()) break;
                if (!seen.insert(cur).second) {
                    // cycle detected along chain; detach the start node to root
                    if (auto* sn = FindCustomNode(cfg, start)) {
                        warnings.push_back(L"broke category cycle at " + start);
                        sn->parent.clear();
                        changed = true;
                    }
                    break;
                }
            }
            if (changed) break;
        }
        if (!changed) break;
    }
    // 4) Depth limit: detach deepest nodes exceeding limit to root.
    for (size_t pass = 0; pass < cfg.customs.size() + 1; pass++) {
        bool changed = false;
        for (auto& c : cfg.customs) {
            std::wstring key = CustomKeyOfId(c.id);
            if (CategoryDepth(cfg, key) > kMaxCategoryDepth) {
                c.parent.clear();
                warnings.push_back(L"moved node to root due to max depth: " + key);
                changed = true;
                break;
            }
        }
        if (!changed) break;
    }
    // 5) Clean appOrder keys/entries and icons for missing custom nodes.
    for (auto it = cfg.appOrder.begin(); it != cfg.appOrder.end();) {
        bool keepKey = (it->first.rfind(L"cat:", 0) == 0 && CatIdFromKey(it->first) >= 0) ||
                       FindCustomNode(cfg, it->first) != nullptr;
        if (!keepKey) { it = cfg.appOrder.erase(it); continue; }
        std::vector<std::wstring> clean;
        std::set<std::wstring> seen;
        for (auto const& nm : it->second) {
            if (nm.empty() || nm.size() > 256) continue;
            if (!seen.insert(nm).second) continue;
            clean.push_back(nm);
        }
        it->second.swap(clean);
        if (it->second.empty()) it = cfg.appOrder.erase(it);
        else ++it;
    }
    for (auto it = cfg.icons.begin(); it != cfg.icons.end();) {
        bool isCat = (it->first.rfind(L"cat:", 0) == 0 && CatIdFromKey(it->first) >= 0);
        if (!isCat && FindCustomNode(cfg, it->first) == nullptr) { it = cfg.icons.erase(it); continue; }
        ++it;
    }
    for (auto& c : cfg.customs) {
        std::vector<std::wstring> clean;
        std::set<std::wstring> seen;
        for (auto const& a : c.apps) {
            if (a.empty() || a.size() > 256) continue;
            if (!seen.insert(a).second) continue;
            clean.push_back(a);
        }
        c.apps.swap(clean);
    }
    for (auto it = cfg.appDest.begin(); it != cfg.appDest.end();) {
        if (IsCustomCategoryKey(it->second) && FindCustomNode(cfg, it->second) == nullptr) {
            warnings.push_back(L"cleared appDest to missing custom node: " + it->first + L" -> " + it->second);
            it = cfg.appDest.erase(it);
        } else {
            ++it;
        }
    }
    return warnings;
}

CategoryTreeResult CreateCustomCategoryNode(Config& cfg, std::wstring const& id,
                                            std::wstring const& name, std::wstring const& parent) {
    CategoryTreeResult r;
    if (!IsValidCustomId(id)) { r.error = L"invalid category id"; return r; }
    if (FindCustomNode(cfg, CustomKeyOfId(id)) != nullptr) { r.error = L"duplicate category id"; return r; }
    if (name.empty() || name.size() > 256) { r.error = L"invalid category name"; return r; }
    if (cfg.customs.size() >= kMaxCustomCategoryNodes) { r.error = L"category node limit reached"; return r; }
    if (!IsValidCategoryParent(cfg, parent)) { r.error = L"invalid parent category"; return r; }
    size_t newDepth = 1;
    if (!parent.empty()) newDepth = CategoryDepth(cfg, parent) + 1;
    if (newDepth > kMaxCategoryDepth) { r.error = L"maximum category depth exceeded"; return r; }
    CustomCategory c;
    c.id = id;
    c.name = name;
    c.parent = parent;
    cfg.customs.push_back(std::move(c));
    r.ok = true;
    return r;
}

CategoryTreeResult RenameCustomCategoryNode(Config& cfg, std::wstring const& key, std::wstring const& newName) {
    CategoryTreeResult r;
    auto* n = FindCustomNode(cfg, key);
    if (!n) { r.error = L"custom category not found"; return r; }
    if (newName.empty() || newName.size() > 256) { r.error = L"invalid category name"; return r; }
    n->name = newName;
    r.ok = true;
    return r;
}

CategoryTreeResult MoveCustomCategoryNode(Config& cfg, std::wstring const& key, std::wstring const& newParent) {
    CategoryTreeResult r;
    auto* node = FindCustomNode(cfg, key);
    if (!node) { r.error = L"custom category not found"; return r; }
    if (!IsValidCategoryParent(cfg, newParent, key)) { r.error = L"invalid target parent (cycle or missing)"; return r; }
    if (node->parent == newParent) { r.ok = true; return r; }
    // Compute subtree height iteratively to enforce depth cap before mutating.
    size_t newParentDepth = newParent.empty() ? 0 : CategoryDepth(cfg, newParent);
    size_t maxRelDepth = 1;
    std::vector<std::pair<std::wstring, size_t>> stack;
    stack.push_back({key, 1});
    std::set<std::wstring> seen;
    while (!stack.empty()) {
        auto [k, d] = stack.back();
        stack.pop_back();
        if (!seen.insert(k).second) { r.error = L"cycle in source subtree"; return r; }
        if (d > maxRelDepth) maxRelDepth = d;
        for (auto const& c : cfg.customs) {
            if (c.parent == k) stack.push_back({CustomKeyOfId(c.id), d + 1});
        }
    }
    if (newParentDepth + maxRelDepth > kMaxCategoryDepth) { r.error = L"maximum category depth exceeded"; return r; }
    // Choose insertion position after the last existing sibling of newParent.
    size_t insertAfter = cfg.customs.size(); // 0-based index of last sibling, or size = end
    bool foundSibling = false;
    for (size_t i = 0; i < cfg.customs.size(); i++) {
        if (&cfg.customs[i] == node) continue;
        if (cfg.customs[i].parent == newParent) { insertAfter = i; foundSibling = true; }
    }
    CustomCategory moved = *node;
    moved.parent = newParent;
    cfg.customs.erase(cfg.customs.begin() + (node - cfg.customs.data()));
    size_t pos = cfg.customs.size();
    if (foundSibling) {
        // Recompute last sibling index after erase.
        for (size_t i = 0; i < cfg.customs.size(); i++) {
            if (cfg.customs[i].parent == newParent) pos = i + 1;
        }
    }
    cfg.customs.insert(cfg.customs.begin() + (std::ptrdiff_t)pos, std::move(moved));
    r.ok = true;
    return r;
}

CategoryTreeResult ReorderCustomCategoryNode(Config& cfg, std::wstring const& key, int delta) {
    CategoryTreeResult r;
    auto* node = FindCustomNode(cfg, key);
    if (!node) { r.error = L"custom category not found"; return r; }
    std::vector<size_t> sibIdx;
    std::wstring parent = node->parent;
    for (size_t i = 0; i < cfg.customs.size(); i++) {
        if (cfg.customs[i].parent == parent) sibIdx.push_back(i);
    }
    size_t pos = sibIdx.size();
    for (size_t i = 0; i < sibIdx.size(); i++) if (sibIdx[i] == (size_t)(node - cfg.customs.data())) { pos = i; break; }
    if (pos == sibIdx.size()) { r.error = L"internal sibling lookup failed"; return r; }
    long long target = (long long)pos + (long long)delta;
    if (target < 0 || target >= (long long)sibIdx.size()) { r.ok = true; return r; } // boundary no-op
    std::swap(cfg.customs[sibIdx[pos]], cfg.customs[sibIdx[(size_t)target]]);
    r.ok = true;
    return r;
}

CategoryTreeResult DeleteCustomCategoryNode(Config& cfg, std::wstring const& key, bool recursive) {
    CategoryTreeResult r;
    auto* node = FindCustomNode(cfg, key);
    if (!node) { r.error = L"custom category not found"; return r; }
    std::wstring parent = node->parent;
    if (!parent.empty()) {
        bool parentOk = (parent.rfind(L"cat:", 0) == 0 && CatIdFromKey(parent) >= 0) ||
                        (FindCustomNode(cfg, parent) && parent != key);
        if (!parentOk) { r.error = L"parent category missing; refusing destructive delete"; return r; }
    }
    // Collect subtree (iterative BFS).
    std::vector<std::wstring> subtreeKeys{key};
    std::set<std::wstring> subtreeSet{key};
    for (size_t i = 0; i < subtreeKeys.size(); i++) {
        std::wstring cur = subtreeKeys[i];
        for (auto const& c : cfg.customs) {
            std::wstring ck = CustomKeyOfId(c.id);
            if (c.parent == cur && subtreeSet.insert(ck).second) subtreeKeys.push_back(ck);
        }
    }
    if (recursive) {
        std::set<std::wstring> appsToRestore;
        for (auto const& k : subtreeKeys) {
            if (auto const* n = FindCustomNode(cfg, k)) {
                for (auto const& a : n->apps) appsToRestore.insert(a);
            }
            for (auto const& kv : cfg.appDest) if (kv.second == k) appsToRestore.insert(kv.first);
        }
        for (auto const& a : appsToRestore) {
            RemoveAppFromAllCustoms(cfg, a);
            cfg.appDest.erase(a);
            RemoveAppFromOrders(cfg, a);
        }
        for (auto const& k : subtreeKeys) {
            cfg.icons.erase(k);
            cfg.appOrder.erase(k);
        }
        cfg.customs.erase(std::remove_if(cfg.customs.begin(), cfg.customs.end(),
                                         [&](CustomCategory const& c) { return subtreeSet.count(CustomKeyOfId(c.id)) > 0; }),
                          cfg.customs.end());
        r.detail = L"recursive deleted nodes=" + std::to_wstring(subtreeKeys.size()) + L" appsRestored=" + std::to_wstring(appsToRestore.size());
        r.ok = true;
        return r;
    }
    // Promote policy: children move to parent; direct apps move to parent (or native when parent is root).
    std::set<std::wstring> directApps;
    node = FindCustomNode(cfg, key);
    if (node) for (auto const& a : node->apps) directApps.insert(a);
    for (auto const& kv : cfg.appDest) if (kv.second == key) directApps.insert(kv.first);
    CustomCategory* parentNode = parent.empty() ? nullptr : FindCustomNode(cfg, parent);
    for (auto const& a : directApps) {
        RemoveAppFromAllCustoms(cfg, a);
        cfg.appDest.erase(a);
        if (parentNode) {
            if (std::find(parentNode->apps.begin(), parentNode->apps.end(), a) == parentNode->apps.end()) {
                parentNode->apps.push_back(a);
            }
            cfg.appDest[a] = parent;
        } else if (!parent.empty()) {
            // Parent is a native category: keep explicit destination on that native group.
            cfg.appDest[a] = parent;
        } // parent empty (root): erasing appDest restores system native category
        RemoveAppFromOrders(cfg, a);
    }
    // Children reparented, moved to the deleted node's position to keep visual order.
    std::vector<CustomCategory> children;
    for (auto& c : cfg.customs) {
        if (c.parent == key && CustomKeyOfId(c.id) != key) {
            c.parent = parent;
            children.push_back(c);
        }
    }
    std::set<std::wstring> childIdSet;
    for (auto& c : children) childIdSet.insert(c.id);
    std::vector<CustomCategory> rebuilt;
    rebuilt.reserve(cfg.customs.size());
    for (auto& c : cfg.customs) {
        std::wstring ck = CustomKeyOfId(c.id);
        if (ck == key) {
            for (auto const& ch : children) rebuilt.push_back(ch);
            continue;
        }
        if (c.parent == parent && childIdSet.count(c.id)) continue;
        rebuilt.push_back(std::move(c));
    }
    cfg.customs.swap(rebuilt);
    cfg.icons.erase(key);
    cfg.appOrder.erase(key);
    r.detail = L"promoted children=" + std::to_wstring(children.size()) + L" appsMoved=" + std::to_wstring(directApps.size());
    r.ok = true;
    return r;
}

CategoryTreeResult RestoreAppToSystemCategory(Config& cfg, std::wstring const& app) {
    CategoryTreeResult r;
    if (app.empty() || app.size() > 256) { r.error = L"invalid app name"; return r; }
    RemoveAppFromAllCustoms(cfg, app);
    cfg.appDest.erase(app);
    RemoveAppFromOrders(cfg, app);
    r.ok = true;
    return r;
}

CategoryTreeResult MoveAppToCategoryNode(Config& cfg, AppRegistry const& reg, std::wstring const& app,
                                         std::wstring const& targetKey) {
    CategoryTreeResult r;
    if (app.empty() || app.size() > 256) { r.error = L"invalid app name"; return r; }
    if (targetKey.empty()) return RestoreAppToSystemCategory(cfg, app);
    if (targetKey == L"none") {
        RemoveAppFromAllCustoms(cfg, app);
        cfg.appDest[app] = L"none";
        RemoveAppFromOrders(cfg, app);
        r.ok = true;
        return r;
    }
    if (!IsValidGroupTarget(cfg, targetKey)) { r.error = L"invalid target category"; return r; }
    ConfigAddAppToCategory(cfg, reg, app, targetKey);
    // Canonicalize order hint: ensure target order has the app exactly once.
    auto& order = cfg.appOrder[targetKey];
    order.erase(std::remove(order.begin(), order.end(), app), order.end());
    order.push_back(app);
    RemoveAppFromOrders(cfg, app);
    // Restore target order entry after global cleanup above (RemoveAppFromOrders wiped our insert).
    auto& order2 = cfg.appOrder[targetKey];
    if (std::find(order2.begin(), order2.end(), app) == order2.end()) order2.push_back(app);
    r.ok = true;
    return r;
}

CategoryTreeResult MoveAppInGroup(Config& cfg, std::wstring const& groupKey, std::wstring const& app,
                                  int delta, std::vector<std::wstring> const& fullMembers) {
    CategoryTreeResult r;
    bool isCustom = IsCustomCategoryKey(groupKey);
    if (isCustom && !FindCustomNode(cfg, groupKey)) { r.error = L"target category not found"; return r; }
    if (!isCustom && (groupKey.rfind(L"cat:", 0) != 0 || CatIdFromKey(groupKey) < 0)) { r.error = L"invalid category key"; return r; }
    std::vector<std::wstring> ordered;
    auto oit = cfg.appOrder.find(groupKey);
    if (oit != cfg.appOrder.end()) {
        std::set<std::wstring> memberSet(fullMembers.begin(), fullMembers.end());
        for (auto const& nm : oit->second) {
            if (memberSet.count(nm) && std::find(ordered.begin(), ordered.end(), nm) == ordered.end()) ordered.push_back(nm);
        }
    }
    if (isCustom) {
        if (auto const* n = FindCustomNode(cfg, groupKey)) {
            std::set<std::wstring> memberSet(fullMembers.begin(), fullMembers.end());
            for (auto const& nm : n->apps) {
                if (memberSet.count(nm) && std::find(ordered.begin(), ordered.end(), nm) == ordered.end()) ordered.push_back(nm);
            }
        }
    }
    for (auto const& nm : fullMembers) {
        if (std::find(ordered.begin(), ordered.end(), nm) == ordered.end()) ordered.push_back(nm);
    }
    auto it = std::find(ordered.begin(), ordered.end(), app);
    if (it == ordered.end()) { r.error = L"app is not a member of this category"; return r; }
    long long idx = it - ordered.begin();
    long long target = idx + (long long)delta;
    if (target < 0 || target >= (long long)ordered.size()) { r.ok = true; return r; } // boundary no-op
    std::swap(ordered[(size_t)idx], ordered[(size_t)target]);
    cfg.appOrder[groupKey] = ordered;
    if (isCustom) {
        if (auto* n = FindCustomNode(cfg, groupKey)) {
            std::set<std::wstring> memberSet(fullMembers.begin(), fullMembers.end());
            std::vector<std::wstring> keep;
            for (auto const& nm : ordered) if (memberSet.count(nm)) keep.push_back(nm);
            n->apps = keep;
        }
    }
    r.ok = true;
    return r;
}

std::vector<CategoryTarget> ListCategoryTargets(Config const& cfg,
                                                std::vector<std::wstring> const& nativeRootKeys,
                                                std::map<int, std::wstring> const& nativeNames,
                                                bool includeRoot) {
    std::vector<CategoryTarget> out;
    if (includeRoot) {
        CategoryTarget t;
        t.key = L"";
        t.label = L"全部（根目录）";
        t.depth = 0;
        out.push_back(t);
    }
    struct Frame { std::wstring key; int depth; };
    std::vector<Frame> stack;
    auto pushChildrenReversed = [&](std::wstring const& parentKey, int childDepth, std::vector<std::wstring>& keys) {
        for (auto it = keys.rbegin(); it != keys.rend(); ++it) stack.push_back({*it, childDepth});
    };
    std::vector<std::wstring> roots;
    for (auto const& k : nativeRootKeys) {
        if (k.rfind(L"cat:", 0) == 0 && CatIdFromKey(k) >= 0) roots.push_back(k);
    }
    for (auto const& c : cfg.customs) if (c.parent.empty()) roots.push_back(CustomKeyOfId(c.id));
    pushChildrenReversed(L"", 1, roots);
    while (!stack.empty()) {
        Frame f = stack.back();
        stack.pop_back();
        CategoryTarget t;
        t.key = f.key;
        t.isNative = f.key.rfind(L"cat:", 0) == 0;
        t.depth = f.depth;
        std::vector<std::wstring> labels = CategoryPathLabels(cfg, f.key, nativeNames);
        std::wstring label;
        for (size_t i = 0; i < labels.size(); i++) {
            if (i) label += L" › ";
            label += labels[i];
        }
        t.label = label;
        out.push_back(t);
        std::vector<std::wstring> kids;
        for (auto const& c : cfg.customs) if (c.parent == f.key) kids.push_back(CustomKeyOfId(c.id));
        pushChildrenReversed(f.key, f.depth + 1, kids);
    }
    return out;
}

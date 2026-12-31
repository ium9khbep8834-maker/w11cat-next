#include "storage/config_store.h"
#include "core/log.h"
#include "model/category_tree.h"
#include "model/json.h"
#include "platform/file_utils.h"
#include <algorithm>
#include <cmath>
#include <cstdlib>
#include <set>

std::recursive_mutex g_cfgMu;
Config g_cfg;
std::wstring g_cfgPath;
bool g_configReadOnly = false;

std::wstring KeyForCat(int catId) { return L"cat:" + std::to_wstring(catId); }
std::wstring CustomKey(std::wstring const& id) { return L"custom:" + id; }
bool IsCustomKey(std::wstring const& key) { return key.rfind(L"custom:", 0) == 0; }

int CatIdFromKey(std::wstring const& key) {
    if (key.size() <= 4 || key.compare(0, 4, L"cat:") != 0) return -1;
    std::wstring digits = key.substr(4);
    if (digits.size() > 10) return -1;
    if (digits[0] == L'0' && digits.size() > 1) return -1; // reject non-canonical "cat:01"
    long long v = 0;
    for (wchar_t c : digits) {
        if (c < L'0' || c > L'9') return -1;
        v = v * 10 + (long long)(c - L'0');
        if (v > 2147483647LL) return -1;
    }
    return (int)v;
}

bool IsValidCustomId(std::wstring const& id) {
    if (id.empty() || id.size() > 64) return false;
    for (wchar_t c : id) {
        bool ok = (c >= L'a' && c <= L'z') || (c >= L'A' && c <= L'Z') || (c >= L'0' && c <= L'9') || c == L'_' || c == L'-';
        if (!ok) return false;
    }
    return true;
}

bool IsValidGroupKey(std::wstring const& key) {
    if (key.rfind(L"cat:", 0) == 0) return CatIdFromKey(key) >= 0;
    if (IsCustomKey(key)) return IsValidCustomId(key.substr(7));
    return false;
}

CustomCategory const* FindCustomIn(Config const& cfg, std::wstring const& key) {
    if (!IsCustomKey(key)) return nullptr;
    std::wstring id = key.substr(7);
    for (auto const& c : cfg.customs) if (c.id == id) return &c;
    return nullptr;
}
CustomCategory* FindCustomIn(Config& cfg, std::wstring const& key) {
    if (!IsCustomKey(key)) return nullptr;
    std::wstring id = key.substr(7);
    for (auto& c : cfg.customs) if (c.id == id) return &c;
    return nullptr;
}
CustomCategory* FindCustomByKey(std::wstring const& key) {
    return FindCustomIn(g_cfg, key);
}

namespace {
void BackupFileBestEffort(std::wstring const& path, std::wstring const& suffix, char const* reason) {
    if (path.empty()) return;
    std::wstring bak = path + suffix;
    if (!CopyFileW(path.c_str(), bak.c_str(), FALSE)) {
        Log(L"[cfg] config backup failed (%S) dst=%ls err=%lu", reason, bak.c_str(), GetLastError());
    } else {
        Log(L"[cfg] config backed up (%S) -> %ls", reason, bak.c_str());
    }
}

bool ReadIntField(JVal const& root, char const* key, int& out) {
    auto const* v = root.get(key);
    if (!v || v->t != JVal::T::Num) return false;
    if (!std::isfinite(v->n) || v->n != std::floor(v->n) || v->n < -2147483648.0 || v->n > 2147483647.0) return false;
    out = (int)v->n;
    return true;
}

// Parses the schema shared by legacy v1 and current v2 into cfg. Strict validation
// drops only individually invalid entries (never silently loses valid user data).
void ParseConfigFields(JVal const& root, Config& cfg) {
    constexpr size_t kMaxCustoms = kMaxCustomCategoryNodes;
    constexpr size_t kMaxAppsPerCustom = 500;
    constexpr size_t kMaxRenames = 256;
    constexpr size_t kMaxIcons = 256;
    constexpr size_t kMaxAppDest = 4096;
    constexpr size_t kMaxAppOrderKeys = 512;
    constexpr size_t kMaxKeyLen = 128;
    constexpr size_t kMaxNameLen = 256;
    std::set<std::wstring> seenIds;
    if (auto const* cs = root.get("customs"); cs && cs->t == JVal::T::Arr) {
        for (auto const& e : cs->a) {
            if (cfg.customs.size() >= kMaxCustoms) break;
            if (e.t != JVal::T::Obj) continue;
            CustomCategory c;
            c.id = U82W(e.str("id"));
            c.name = U82W(e.str("name"));
            c.parent = U82W(e.str("parent"));
            if (!c.parent.empty()) {
                if (c.parent.size() > kMaxKeyLen || !IsValidGroupKey(c.parent)) {
                    Log(L"[cfg] invalid custom parent ignored for id=%ls", c.id.c_str());
                    c.parent.clear();
                }
            }
            if (!IsValidCustomId(c.id) || c.name.empty() || c.name.size() > kMaxNameLen) continue;
            if (seenIds.count(c.id)) continue;
            if (auto const* apps = e.get("apps"); apps && apps->t == JVal::T::Arr) {
                for (auto const& a : apps->a) {
                    if (c.apps.size() >= kMaxAppsPerCustom) break;
                    if (a.t != JVal::T::Str || a.s.empty() || a.s.size() > kMaxNameLen * 3) continue;
                    std::wstring an = U82W(a.s);
                    if (!an.empty() && an.size() <= kMaxNameLen &&
                        std::find(c.apps.begin(), c.apps.end(), an) == c.apps.end()) {
                        c.apps.push_back(std::move(an));
                    }
                }
            }
            seenIds.insert(c.id);
            cfg.customs.push_back(std::move(c));
        }
    }
    if (auto const* ao = root.get("appOrder"); ao && ao->t == JVal::T::Obj) {
        for (auto const& kv : ao->o) {
            if (cfg.appOrder.size() >= kMaxAppOrderKeys) break;
            if (kv.second.t != JVal::T::Arr) continue;
            std::wstring k = U82W(kv.first);
            if (!IsValidGroupKey(k) || k.size() > kMaxKeyLen) continue;
            std::vector<std::wstring> order;
            for (auto const& a : kv.second.a) {
                if (order.size() >= kMaxAppsPerCustom) break;
                if (a.t != JVal::T::Str || a.s.empty() || a.s.size() > kMaxNameLen * 3) continue;
                std::wstring an = U82W(a.s);
                if (an.empty() || an.size() > kMaxNameLen) continue;
                if (std::find(order.begin(), order.end(), an) == order.end()) order.push_back(std::move(an));
            }
            if (!order.empty()) cfg.appOrder[k] = std::move(order);
        }
    }
    if (auto const* rn = root.get("renames"); rn && rn->t == JVal::T::Obj) {
        for (auto const& kv : rn->o) {
            if (cfg.renames.size() >= kMaxRenames) break;
            if (kv.second.t != JVal::T::Str || kv.second.s.empty() || kv.second.s.size() > kMaxNameLen * 3) continue;
            std::wstring k = U82W(kv.first), v = U82W(kv.second.s);
            if (!IsValidGroupKey(k) || k.size() > kMaxKeyLen || v.empty() || v.size() > kMaxNameLen) continue;
            cfg.renames[k] = v;
        }
    }
    if (auto const* ic = root.get("icons"); ic && ic->t == JVal::T::Obj) {
        for (auto const& kv : ic->o) {
            if (cfg.icons.size() >= kMaxIcons) break;
            if (kv.second.t != JVal::T::Obj) continue;
            std::wstring k = U82W(kv.first);
            if (!IsValidGroupKey(k) || k.size() > kMaxKeyLen) continue;
            std::wstring p = U82W(kv.second.str("path"));
            std::wstring g = U82W(kv.second.str("glyph"));
            if (!p.empty()) {
                std::wstring safe = SafeLocalPath(p, 1024);
                if (safe.empty()) {
                    Log(L"[cfg] ignored unsafe icon path for key=%ls", k.c_str());
                    p.clear();
                } else {
                    p = safe;
                }
            }
            if (g.size() > 16) g.clear();
            if (!p.empty() || !g.empty()) cfg.icons[k] = {p, g};
        }
    }
    if (auto const* ad = root.get("appDest"); ad && ad->t == JVal::T::Obj) {
        for (auto const& kv : ad->o) {
            if (cfg.appDest.size() >= kMaxAppDest) break;
            if (kv.second.t != JVal::T::Str || kv.second.s.empty() || kv.second.s.size() > kMaxNameLen * 3) continue;
            std::wstring k = U82W(kv.first), v = U82W(kv.second.s);
            if (k.empty() || k.size() > kMaxNameLen) continue;
            if (v != L"none" && !IsValidGroupKey(v)) continue;
            cfg.appDest[k] = v;
        }
    }
    // Unknown top-level fields are never silently dropped: report them so operators
    // know they remain only in the pre-migration backup.
    std::set<std::string> known = {"version", "customs", "appOrder", "renames", "icons", "appDest"};
    for (auto const& kv : root.o) {
        if (!known.count(kv.first)) {
            Log(L"[cfg] unknown top-level field '%S' ignored by schema v%d (preserved in backup when migrating)",
                kv.first.c_str(), kCurrentConfigVersion);
        }
    }
}
} // namespace

ConfigLoadStatus LoadConfigLocked() {
    g_cfg = Config{};
    g_configReadOnly = false;
    std::string raw;
    if (g_cfgPath.empty() || !ReadFileUtf8(g_cfgPath, raw, 1024 * 1024)) {
        // Missing file is normal first-run; an existing but unreadable/oversize file
        // is treated as corrupt and backed up without blocking startup.
        DWORD attr = g_cfgPath.empty() ? INVALID_FILE_ATTRIBUTES : GetFileAttributesW(g_cfgPath.c_str());
        if (attr != INVALID_FILE_ATTRIBUTES) {
            Log(L"[cfg] config unreadable or too large; backing up and using defaults");
            BackupFileBestEffort(g_cfgPath, L".corrupt.bak", "unreadable");
            return ConfigLoadStatus::RecoveredCorrupt;
        }
        return ConfigLoadStatus::Missing;
    }
    JVal root;
    if (!JParseDocument(raw, root) || root.t != JVal::T::Obj) {
        Log(L"[cfg] config.json invalid or too complex; backed up, using defaults");
        BackupFileBestEffort(g_cfgPath, L".corrupt.bak", "invalid-json");
        return ConfigLoadStatus::RecoveredCorrupt;
    }
    int version = 0;
    bool hasVersion = (root.get("version") != nullptr);
    if (hasVersion) {
        if (!ReadIntField(root, "version", version) || version < 0) {
            Log(L"[cfg] config.json has invalid version field; backed up, using defaults");
            BackupFileBestEffort(g_cfgPath, L".corrupt.bak", "invalid-version");
            return ConfigLoadStatus::RecoveredCorrupt;
        }
        if (version > kCurrentConfigVersion) {
            // Unknown newer schema: never overwrite or discard it. Keep the original
            // file intact and run read-only with defaults until manually handled.
            g_configReadOnly = true;
            BackupFileBestEffort(g_cfgPath, L".v" + std::to_wstring(version) + L".bak", "unsupported-version");
            Log(L"[cfg] config version %d is newer than supported %d; running read-only with defaults (original file preserved)",
                version, kCurrentConfigVersion);
            return ConfigLoadStatus::UnsupportedVersion;
        }
    } else {
        version = 1; // legacy config without version field
    }
    if (version < kCurrentConfigVersion) {
        // One-time pre-migration backup: old file stays recoverable and unknown
        // fields are never lost even if the new schema does not understand them.
        std::wstring bak = g_cfgPath + L".v" + std::to_wstring(version) + L".bak";
        if (GetFileAttributesW(bak.c_str()) == INVALID_FILE_ATTRIBUTES) {
            if (CopyFileW(g_cfgPath.c_str(), bak.c_str(), TRUE)) {
                Log(L"[cfg] pre-migration backup created (%ls)", bak.c_str());
            } else {
                Log(L"[cfg] pre-migration backup FAILED (%ls) err=%lu", bak.c_str(), GetLastError());
            }
        }
    }
    ParseConfigFields(root, g_cfg);
    {
        std::vector<std::wstring> warnings = NormalizeCategoryTree(g_cfg);
        for (auto const& w : warnings) Log(L"[cfg] tree normalize: %ls", w.c_str());
    }
    if (version < kCurrentConfigVersion) {
        Log(L"[cfg] migrated config from version %d to %d in memory (written on next save)", version, kCurrentConfigVersion);
        return ConfigLoadStatus::Migrated;
    }
    return ConfigLoadStatus::Loaded;
}

std::string SerializeConfigLocked() {
    std::string j = "{\n  \"version\": " + std::to_string(kCurrentConfigVersion) + ",\n  \"customs\": [";
    for (size_t i = 0; i < g_cfg.customs.size(); i++) {
        auto const& c = g_cfg.customs[i];
        if (i) j += ",";
        j += "\n    {\"id\": \"" + JEsc(W2U8(c.id)) + "\", \"name\": \"" + JEsc(W2U8(c.name)) +
             "\", \"parent\": \"" + JEsc(W2U8(c.parent)) + "\", \"apps\": [";
        for (size_t k = 0; k < c.apps.size(); k++) {
            if (k) j += ", ";
            j += "\"" + JEsc(W2U8(c.apps[k])) + "\"";
        }
        j += "]}";
    }
    j += g_cfg.customs.empty() ? "],\n" : "\n  ],\n";
    j += "  \"appOrder\": {";
    {
        bool first = true;
        for (auto const& kv : g_cfg.appOrder) {
            if (kv.second.empty()) continue;
            if (!first) j += ",";
            first = false;
            j += "\n    \"" + JEsc(W2U8(kv.first)) + "\": [";
            for (size_t k = 0; k < kv.second.size(); k++) {
                if (k) j += ", ";
                j += "\"" + JEsc(W2U8(kv.second[k])) + "\"";
            }
            j += "]";
        }
        j += first ? "},\n" : "\n  },\n";
    }
    j += "  \"renames\": {";
    {
        bool first = true;
        for (auto const& kv : g_cfg.renames) {
            if (!first) j += ",";
            first = false;
            j += "\n    \"" + JEsc(W2U8(kv.first)) + "\": \"" + JEsc(W2U8(kv.second)) + "\"";
        }
        j += first ? "},\n" : "\n  },\n";
    }
    j += "  \"icons\": {";
    {
        bool first = true;
        for (auto const& kv : g_cfg.icons) {
            if (!first) j += ",";
            first = false;
            j += "\n    \"" + JEsc(W2U8(kv.first)) + "\": {\"path\": \"" + JEsc(W2U8(kv.second.first)) + "\", \"glyph\": \"" + JEsc(W2U8(kv.second.second)) + "\"}";
        }
        j += first ? "},\n" : "\n  },\n";
    }
    j += "  \"appDest\": {";
    {
        bool first = true;
        for (auto const& kv : g_cfg.appDest) {
            if (!first) j += ",";
            first = false;
            j += "\n    \"" + JEsc(W2U8(kv.first)) + "\": \"" + JEsc(W2U8(kv.second)) + "\"";
        }
        j += first ? "}\n" : "\n  }\n";
    }
    j += "}\n";
    return j;
}

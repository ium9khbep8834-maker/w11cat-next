#pragma once
#include <string>
#include <vector>
#include <map>
#include <mutex>

struct CustomCategory {
    std::wstring id;
    std::wstring name;
    std::wstring parent; // "" = root; "cat:<N>" native category; "custom:<id>" custom category
    std::vector<std::wstring> apps;
};
struct Config {
    // In-memory config always reflects the current schema (kCurrentConfigVersion).
    // Older on-disk versions (v1 / v2 / legacy without version) are migrated on load;
    // newer unknown versions put the store into read-only recovery mode.
    std::vector<CustomCategory> customs;
    std::map<std::wstring, std::vector<std::wstring>> appOrder;          // groupKey -> explicit app display order
    std::map<std::wstring, std::wstring> renames;                        // catKey -> display name
    std::map<std::wstring, std::pair<std::wstring, std::wstring>> icons; // catKey -> {path, glyph}
    std::map<std::wstring, std::wstring> appDest;                        // appName -> catKey | "none"
};

enum class ConfigLoadStatus {
    Missing,             // no config file: defaults
    Loaded,              // current-version config loaded
    Migrated,            // older version loaded and migrated in memory (saved as current on next write)
    RecoveredCorrupt,    // invalid/unparseable file backed up; defaults loaded
    UnsupportedVersion,  // file from a newer version preserved untouched; read-only defaults
};

constexpr int kCurrentConfigVersion = 3;

extern std::recursive_mutex g_cfgMu;
extern Config g_cfg;
extern std::wstring g_cfgPath;
extern bool g_configReadOnly; // true when an unsupported-version file must not be overwritten

std::wstring KeyForCat(int catId);
std::wstring CustomKey(std::wstring const& id);
bool IsCustomKey(std::wstring const& key);
// Strict parse of "cat:<non-negative decimal, no sign/space/leading zero/overflow>";
// returns -1 for any malformed key.
int CatIdFromKey(std::wstring const& key);
bool IsValidCustomId(std::wstring const& id);
bool IsValidGroupKey(std::wstring const& key);
CustomCategory const* FindCustomIn(Config const& cfg, std::wstring const& key);
CustomCategory* FindCustomIn(Config& cfg, std::wstring const& key);
CustomCategory* FindCustomByKey(std::wstring const& key);

ConfigLoadStatus LoadConfigLocked();
std::string SerializeConfigLocked();

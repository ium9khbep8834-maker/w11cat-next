// Pure tree model for nested categories. WinRT-free and covered by offline tests.
// Single source of truth: CustomCategory::parent + vector order in Config::customs.
// Children lists are always derived (never stored twice).
#pragma once
#include "storage/config_store.h"
#include <map>
#include <string>
#include <utility>
#include <vector>

struct AppRegistry;

constexpr size_t kMaxCategoryDepth = 256;
constexpr size_t kMaxCustomCategoryNodes = 512;

struct CategoryTreeIssue {
    std::wstring key;
    std::wstring message;
};

struct CategoryTreeResult {
    bool ok = false;
    std::wstring error;
    std::wstring detail;
};

struct CategoryTarget {
    std::wstring key;
    std::wstring label;
    int depth = 0;
    bool isNative = false;
};

bool IsRootCategoryKey(std::wstring const& key);
bool IsCustomCategoryKey(std::wstring const& key);
std::wstring CustomIdFromCategoryKey(std::wstring const& key);
CustomCategory const* FindCustomNode(Config const& cfg, std::wstring const& key);
CustomCategory* FindCustomNode(Config& cfg, std::wstring const& key);

std::vector<CategoryTreeIssue> ValidateCategoryTree(Config const& cfg);
// Idempotent repair of invalid/cyclic/too-deep/orphaned parent links; preserves
// valid nodes/data and returns human-readable warnings for every repair.
std::vector<std::wstring> NormalizeCategoryTree(Config& cfg);

std::wstring ParentOfCategory(Config const& cfg, std::wstring const& key);
std::vector<std::wstring> CategoryPathKeys(Config const& cfg, std::wstring const& key);
std::wstring CategoryDisplayName(Config const& cfg, std::wstring const& key,
                                 std::map<int, std::wstring> const& nativeNames);
std::vector<std::wstring> CategoryPathLabels(Config const& cfg, std::wstring const& key,
                                             std::map<int, std::wstring> const& nativeNames);
std::vector<std::wstring> ChildCategoryKeys(Config const& cfg, std::wstring const& parentKey,
                                            std::vector<std::wstring> const& nativeRootKeys);
bool IsCategoryDescendant(Config const& cfg, std::wstring const& candidate, std::wstring const& ancestor);
size_t CategoryDepth(Config const& cfg, std::wstring const& key);
bool IsValidCategoryParent(Config const& cfg, std::wstring const& parentKey,
                           std::wstring const& excludeKey = L"");
bool IsValidGroupTarget(Config const& cfg, std::wstring const& key);
std::vector<CategoryTarget> ListCategoryTargets(Config const& cfg,
                                                std::vector<std::wstring> const& nativeRootKeys,
                                                std::map<int, std::wstring> const& nativeNames,
                                                bool includeRoot);

CategoryTreeResult CreateCustomCategoryNode(Config& cfg, std::wstring const& id,
                                            std::wstring const& name, std::wstring const& parent);
CategoryTreeResult RenameCustomCategoryNode(Config& cfg, std::wstring const& key, std::wstring const& newName);
CategoryTreeResult MoveCustomCategoryNode(Config& cfg, std::wstring const& key, std::wstring const& newParent);
CategoryTreeResult ReorderCustomCategoryNode(Config& cfg, std::wstring const& key, int delta);
CategoryTreeResult DeleteCustomCategoryNode(Config& cfg, std::wstring const& key, bool recursive);

CategoryTreeResult RestoreAppToSystemCategory(Config& cfg, std::wstring const& app);
CategoryTreeResult MoveAppToCategoryNode(Config& cfg, AppRegistry const& reg, std::wstring const& app,
                                         std::wstring const& targetKey);
CategoryTreeResult MoveAppInGroup(Config& cfg, std::wstring const& groupKey, std::wstring const& app,
                                  int delta, std::vector<std::wstring> const& fullMembers);

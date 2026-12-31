#pragma once
#include <string>
#include <vector>
#include <utility>
#include <cstddef>

struct JVal {
    enum class T { Null, Bool, Num, Str, Arr, Obj };
    T t = T::Null;
    bool b = false;
    double n = 0;
    std::string s;
    std::vector<JVal> a;
    std::vector<std::pair<std::string, JVal>> o;
    JVal const* get(char const* k) const {
        if (t != T::Obj) return nullptr;
        for (auto const& kv : o) if (kv.first == k) return &kv.second;
        return nullptr;
    }
    std::string str(char const* k) const {
        auto v = get(k);
        return (v && v->t == T::Str) ? v->s : std::string();
    }
};

// Strict bounded JSON parser: depth <= 32, string <= 4096 bytes, key <= 512 bytes,
// container <= 2048 items, total nodes <= 32768, no trailing non-whitespace.
bool JParseDocument(std::string const& text, JVal& out);
std::string JEsc(std::string const& in);

#pragma once
#include <windows.h>
#include <string>
#include <cstddef>

std::string W2U8(std::wstring const& w);
std::wstring U82W(std::string const& s);
void TrimW(std::wstring& s);
bool FileExistsW(std::wstring const& path);
// Strict UTF-8 validation: rejects overlong forms, surrogates, > U+10FFFF,
// truncated sequences and stray continuation bytes.
bool IsValidUtf8(std::string const& s);

// Validates and canonicalizes a local absolute path from untrusted/config input.
// Returns empty string for relative/UNC/device/traversal/reserved/long paths.
std::wstring SafeLocalPath(std::wstring const& in, size_t maxLen = 1024);
std::wstring BaseNameOf(std::wstring const& path);

bool WriteFileUtf8(std::wstring const& path, std::string const& data);
bool ReadFileUtf8(std::wstring const& path, std::string& out, size_t maxBytes = 8 * 1024 * 1024);

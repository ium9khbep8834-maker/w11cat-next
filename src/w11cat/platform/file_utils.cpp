#include "platform/file_utils.h"
#include <algorithm>
#include <cwctype>
#include <cstdio>

std::string W2U8(std::wstring const& w) {
    if (w.empty()) return {};
    int n = WideCharToMultiByte(CP_UTF8, 0, w.c_str(), (int)w.size(), nullptr, 0, nullptr, nullptr);
    if (n <= 0) return {};
    std::string s((size_t)n, '\0');
    WideCharToMultiByte(CP_UTF8, 0, w.c_str(), (int)w.size(), s.data(), n, nullptr, nullptr);
    return s;
}

std::wstring U82W(std::string const& s) {
    if (s.empty()) return {};
    int n = MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, s.c_str(), (int)s.size(), nullptr, 0);
    if (n <= 0) return {};
    std::wstring w((size_t)n, L'\0');
    MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, s.c_str(), (int)s.size(), w.data(), n);
    return w;
}

void TrimW(std::wstring& s) {
    size_t a = 0, b = s.size();
    while (a < b && (s[a] == L' ' || s[a] == L'\t' || s[a] == L'\r' || s[a] == L'\n' || s[a] == 0x3000)) a++;
    while (b > a && (s[b - 1] == L' ' || s[b - 1] == L'\t' || s[b - 1] == L'\r' || s[b - 1] == L'\n' || s[b - 1] == 0x3000)) b--;
    s = s.substr(a, b - a);
}

bool FileExistsW(std::wstring const& path) {
    DWORD a = GetFileAttributesW(path.c_str());
    return a != INVALID_FILE_ATTRIBUTES && !(a & FILE_ATTRIBUTE_DIRECTORY);
}

bool IsValidUtf8(std::string const& s) {
    size_t i = 0, n = s.size();
    while (i < n) {
        unsigned char c = (unsigned char)s[i];
        if (c < 0x80) { i++; continue; }
        size_t need = 0;
        uint32_t cp = 0, minCp = 0;
        if ((c & 0xE0) == 0xC0) { need = 1; cp = c & 0x1F; minCp = 0x80; }
        else if ((c & 0xF0) == 0xE0) { need = 2; cp = c & 0x0F; minCp = 0x800; }
        else if ((c & 0xF8) == 0xF0) { need = 3; cp = c & 0x07; minCp = 0x10000; }
        else return false;
        if (i + need >= n) return false;
        for (size_t k = 1; k <= need; k++) {
            unsigned char cc = (unsigned char)s[i + k];
            if ((cc & 0xC0) != 0x80) return false;
            cp = (cp << 6) | (cc & 0x3F);
        }
        if (cp < minCp || cp > 0x10FFFF || (cp >= 0xD800 && cp <= 0xDFFF)) return false;
        i += need + 1;
    }
    return true;
}

std::wstring SafeLocalPath(std::wstring const& in, size_t maxLen) {
    if (in.empty() || in.size() > maxLen) return L"";
    for (wchar_t c : in) if (c < 0x20) return L"";
    if (in.size() < 3 || !((in[0] >= L'A' && in[0] <= L'Z') || (in[0] >= L'a' && in[0] <= L'z')) || in[1] != L':' || (in[2] != L'\\' && in[2] != L'/')) return L"";
    {
        size_t start = 0;
        for (size_t i = 0; i <= in.size(); i++) {
            if (i == in.size() || in[i] == L'\\' || in[i] == L'/') {
                std::wstring seg = in.substr(start, i - start);
                if (start > 0 && seg.find(L':') != std::wstring::npos) return L"";
                if (seg == L".." || seg == L".") return L"";
                if (!seg.empty()) {
                    std::wstring base = seg;
                    while (!base.empty() && (base.back() == L'.' || base.back() == L' ')) base.pop_back();
                    for (wchar_t& ch : base) ch = (wchar_t)towupper(ch);
                    static const wchar_t* reserved[] = {L"CON", L"PRN", L"AUX", L"NUL", L"COM1", L"COM2", L"COM3", L"COM4", L"COM5", L"COM6", L"COM7", L"COM8", L"COM9", L"LPT1", L"LPT2", L"LPT3", L"LPT4", L"LPT5", L"LPT6", L"LPT7", L"LPT8", L"LPT9"};
                    for (auto* r : reserved) if (base == r) return L"";
                }
                start = i + 1;
            }
        }
    }
    DWORD need = GetFullPathNameW(in.c_str(), 0, nullptr, nullptr);
    if (need == 0 || need > maxLen + 2) return L"";
    std::wstring out(need, L'\0');
    DWORD n = GetFullPathNameW(in.c_str(), need, out.data(), nullptr);
    if (n == 0 || n >= need) return L"";
    out.resize(n);
    if (out.size() > maxLen) return L"";
    if (out.size() < 3 || out[1] != L':' || out[2] != L'\\') return L"";
    if (out.compare(0, 2, L"\\\\") == 0) return L"";
    return out;
}

std::wstring BaseNameOf(std::wstring const& path) {
    size_t pos = path.find_last_of(L"\\/");
    return pos == std::wstring::npos ? path : path.substr(pos + 1);
}

bool WriteFileUtf8(std::wstring const& path, std::string const& data) {
    if (data.size() > 8 * 1024 * 1024) return false;
    // Refuse to replace a reparse point / directory: MoveFileEx would otherwise
    // operate on an unexpected target type.
    DWORD existing = GetFileAttributesW(path.c_str());
    if (existing != INVALID_FILE_ATTRIBUTES) {
        if (existing & (FILE_ATTRIBUTE_DIRECTORY | FILE_ATTRIBUTE_REPARSE_POINT)) return false;
    }
    wchar_t suffix[64];
    swprintf(suffix, 64, L".tmp.%lu.%llu", GetCurrentProcessId(), (unsigned long long)GetTickCount64());
    std::wstring tmp = path + suffix;
    HANDLE h = CreateFileW(tmp.c_str(), GENERIC_WRITE, 0, nullptr, CREATE_NEW, FILE_ATTRIBUTE_NORMAL, nullptr);
    if (h == INVALID_HANDLE_VALUE) return false;
    size_t writtenTotal = 0;
    BOOL ok = TRUE;
    while (writtenTotal < data.size()) {
        DWORD chunk = (DWORD)std::min<size_t>(data.size() - writtenTotal, 1u << 20);
        DWORD wr = 0;
        if (!WriteFile(h, data.data() + writtenTotal, chunk, &wr, nullptr) || wr == 0) { ok = FALSE; break; }
        writtenTotal += wr;
    }
    if (ok) ok = FlushFileBuffers(h);
    BOOL closed = CloseHandle(h);
    if (!ok || !closed) { DeleteFileW(tmp.c_str()); return false; }
    if (!MoveFileExW(tmp.c_str(), path.c_str(), MOVEFILE_REPLACE_EXISTING | MOVEFILE_WRITE_THROUGH)) {
        DeleteFileW(tmp.c_str());
        return false;
    }
    return true;
}

bool ReadFileUtf8(std::wstring const& path, std::string& out, size_t maxBytes) {
    out.clear();
    HANDLE h = CreateFileW(path.c_str(), GENERIC_READ, FILE_SHARE_READ, nullptr, OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL, nullptr);
    if (h == INVALID_HANDLE_VALUE) return false;
    bool ok = false;
    BY_HANDLE_FILE_INFORMATION fi{};
    if (GetFileInformationByHandle(h, &fi)) {
        if (!(fi.dwFileAttributes & (FILE_ATTRIBUTE_DIRECTORY | FILE_ATTRIBUTE_REPARSE_POINT))) {
            ULONGLONG sz = ((ULONGLONG)fi.nFileSizeHigh << 32) | fi.nFileSizeLow;
            if (sz <= maxBytes && sz <= 8ULL * 1024ULL * 1024ULL) {
                out.resize((size_t)sz);
                size_t got = 0;
                ok = true;
                // Handle partial reads from filesystems/antivirus filters.
                while (got < out.size()) {
                    DWORD chunk = (DWORD)std::min<size_t>(out.size() - got, 1u << 20);
                    DWORD rd = 0;
                    if (!ReadFile(h, out.data() + got, chunk, &rd, nullptr)) { ok = false; break; }
                    if (rd == 0) { ok = false; break; } // unexpected EOF (file shrank)
                    got += rd;
                }
                if (ok && got != out.size()) ok = false;
            }
        }
    }
    CloseHandle(h);
    if (!ok) out.clear();
    return ok;
}

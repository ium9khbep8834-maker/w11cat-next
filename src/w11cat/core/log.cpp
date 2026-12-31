#include "core/log.h"
#include <cstdio>
#include <cstdarg>
#include <cwchar>
#include <share.h>

namespace {
SRWLOCK g_logLock = SRWLOCK_INIT;
FILE* g_log = nullptr;
std::wstring g_logPath;

void LogWriteUtf8(const wchar_t* text, size_t len) {
    if (!g_log || !text || len == 0) return;
    int need = WideCharToMultiByte(CP_UTF8, 0, text, (int)len, nullptr, 0, nullptr, nullptr);
    if (need <= 0) return;
    std::string buf(need, '\0');
    WideCharToMultiByte(CP_UTF8, 0, text, (int)len, buf.data(), need, nullptr, nullptr);
    fwrite(buf.data(), 1, buf.size(), g_log);
}
} // namespace

void Log(const wchar_t* fmt, ...) {
    AcquireSRWLockExclusive(&g_logLock);
    if (!g_log) { ReleaseSRWLockExclusive(&g_logLock); return; }
    SYSTEMTIME st;
    GetLocalTime(&st);
    wchar_t prefix[64];
    swprintf(prefix, 64, L"[%02d:%02d:%02d.%03d] ", st.wHour, st.wMinute, st.wSecond, st.wMilliseconds);
    LogWriteUtf8(prefix, wcslen(prefix));
    wchar_t msg[4096];
    va_list ap;
    va_start(ap, fmt);
    int n = vswprintf(msg, 4096, fmt, ap);
    va_end(ap);
    if (n > 0) LogWriteUtf8(msg, (size_t)n < 4096 ? (size_t)n : 4095);
    fputc('\n', g_log);
    fflush(g_log);
    ReleaseSRWLockExclusive(&g_logLock);
}

bool OpenLogFile(std::wstring const& logDir, std::wstring const& logName) {
    AcquireSRWLockExclusive(&g_logLock);
    if (g_log) { fclose(g_log); g_log = nullptr; }
    std::wstring path = logDir + L"\\" + logName;
    if (path.size() <= 900) {
        WIN32_FILE_ATTRIBUTE_DATA fad{};
        ULONGLONG lsz = 0;
        if (GetFileAttributesExW(path.c_str(), GetFileExInfoStandard, &fad)) {
            lsz = ((ULONGLONG)fad.nFileSizeHigh << 32) | fad.nFileSizeLow;
        }
        if (lsz > 4ULL * 1024ULL * 1024ULL) {
            std::wstring old = path + L".old";
            DeleteFileW(old.c_str());
            MoveFileExW(path.c_str(), old.c_str(), MOVEFILE_REPLACE_EXISTING);
        }
        g_logPath = path;
        g_log = _wfsopen(g_logPath.c_str(), L"a", _SH_DENYNO);
    }
    bool ok = (g_log != nullptr);
    ReleaseSRWLockExclusive(&g_logLock);
    return ok;
}

void CloseLogFile() {
    AcquireSRWLockExclusive(&g_logLock);
    if (g_log) { fclose(g_log); g_log = nullptr; }
    ReleaseSRWLockExclusive(&g_logLock);
}

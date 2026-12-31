// w11cat-watch.exe — windowless resident injector.
// Polls StartMenuExperienceHost.exe and injects w11cat.dll from its own install
// directory after verifying path + SHA-256, using minimal process rights and
// safe remote-thread / remote-memory lifecycle handling.
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <tlhelp32.h>
#include <shellapi.h>
#include <cstdio>
#include <cwchar>
#include <cwctype>
#include <cstdarg>
#include <cstdint>
#include <string>
#include <vector>
#include <map>

#include "sha256.h"
#include "inject_policy.h"
#include "expected_dll_hash.h"

static CRITICAL_SECTION g_logLock;
static std::wstring g_logPath;
static bool g_logReady = false;

static void LogLine(const wchar_t* fmt, ...) {
    if (!g_logReady) return;
    SYSTEMTIME st;
    GetLocalTime(&st);
    wchar_t msg[2048];
    va_list ap;
    va_start(ap, fmt);
    int n = vswprintf(msg, 2048, fmt, ap);
    va_end(ap);
    if (n < 0) return;
    wchar_t line[2200];
    int m = swprintf(line, 2200, L"[%02d:%02d:%02d.%03d] %s\r\n", st.wHour, st.wMinute, st.wSecond, st.wMilliseconds, msg);
    if (m <= 0) return;
    int need = WideCharToMultiByte(CP_UTF8, 0, line, m, nullptr, 0, nullptr, nullptr);
    if (need <= 0) return;
    std::string u8((size_t)need, '\0');
    WideCharToMultiByte(CP_UTF8, 0, line, m, u8.data(), need, nullptr, nullptr);
    EnterCriticalSection(&g_logLock);
    FILE* f = nullptr;
    if (_wfopen_s(&f, g_logPath.c_str(), L"ab") == 0 && f) {
        fwrite(u8.data(), 1, u8.size(), f);
        fclose(f);
    }
    LeaveCriticalSection(&g_logLock);
}

static void RotateLogIfNeeded() {
    WIN32_FILE_ATTRIBUTE_DATA fad{};
    if (!GetFileAttributesExW(g_logPath.c_str(), GetFileExInfoStandard, &fad)) return;
    ULONGLONG sz = ((ULONGLONG)fad.nFileSizeHigh << 32) | fad.nFileSizeLow;
    if (sz < 1024ULL * 1024ULL) return;
    std::wstring old = g_logPath + L".old";
    DeleteFileW(old.c_str());
    MoveFileExW(g_logPath.c_str(), old.c_str(), MOVEFILE_REPLACE_EXISTING);
}

static void InitLog() {
    InitializeCriticalSection(&g_logLock);
    wchar_t base[MAX_PATH]{};
    DWORD n = GetEnvironmentVariableW(L"LOCALAPPDATA", base, MAX_PATH);
    std::wstring dir;
    if (n > 0 && n < MAX_PATH) {
        dir = base;
        dir += L"\\w11cat\\logs";
        std::wstring step = base;
        step += L"\\w11cat";
        CreateDirectoryW(step.c_str(), nullptr);
        CreateDirectoryW(dir.c_str(), nullptr);
        g_logPath = dir + L"\\watch.log";
        g_logReady = true;
        RotateLogIfNeeded();
    }
}

static bool FileExistsW(const std::wstring& p) {
    DWORD a = GetFileAttributesW(p.c_str());
    return a != INVALID_FILE_ATTRIBUTES && !(a & FILE_ATTRIBUTE_DIRECTORY);
}

static std::wstring GetModulePath(HMODULE mod) {
    std::wstring buf(512, L'\0');
    for (;;) {
        DWORD n = GetModuleFileNameW(mod, buf.data(), (DWORD)buf.size());
        if (n == 0) return L"";
        if (n < buf.size() - 1) { buf.resize(n); return buf; }
        if (buf.size() >= 32768) { buf.resize(n); return buf; }
        buf.resize(buf.size() * 2);
    }
}

static std::wstring FullPathOf(const std::wstring& p) {
    if (p.empty()) return L"";
    DWORD need = GetFullPathNameW(p.c_str(), 0, nullptr, nullptr);
    if (need == 0) return L"";
    std::wstring out(need, L'\0');
    DWORD n = GetFullPathNameW(p.c_str(), need, out.data(), nullptr);
    if (n == 0 || n >= need) return L"";
    out.resize(n);
    // Prefer long path form for consistent comparisons (best effort).
    DWORD longNeed = GetLongPathNameW(out.c_str(), nullptr, 0);
    if (longNeed > 0) {
        std::wstring l(need + longNeed + 2, L'\0');
        DWORD ln = GetLongPathNameW(out.c_str(), l.data(), (DWORD)l.size());
        if (ln > 0 && ln < l.size()) { l.resize(ln); out = l; }
    }
    return out;
}

static bool IsHex64(const std::string& s) {
    if (s.size() != 64) return false;
    for (char c : s) {
        bool ok = (c >= '0' && c <= '9') || (c >= 'a' && c <= 'f') || (c >= 'A' && c <= 'F');
        if (!ok) return false;
    }
    return true;
}

static std::string W2U8(std::wstring const& w) {
    if (w.empty()) return {};
    int n = WideCharToMultiByte(CP_UTF8, 0, w.c_str(), (int)w.size(), nullptr, 0, nullptr, nullptr);
    if (n <= 0) return {};
    std::string s((size_t)n, '\0');
    WideCharToMultiByte(CP_UTF8, 0, w.c_str(), (int)w.size(), s.data(), n, nullptr, nullptr);
    return s;
}

static std::string UtcIsoNow() {
    SYSTEMTIME st{};
    GetSystemTime(&st);
    char buf[40]{};
    snprintf(buf, sizeof(buf), "%04u-%02u-%02uT%02u:%02u:%02uZ",
             (unsigned)st.wYear, (unsigned)st.wMonth, (unsigned)st.wDay,
             (unsigned)st.wHour, (unsigned)st.wMinute, (unsigned)st.wSecond);
    return std::string(buf);
}

// Per-installation mutex: derived from the normalized executable directory so two
// different w11cat installations (or user sessions) do not block each other, while
// one installation still runs at most one resident watcher per session.
static std::wstring MutexNameForDir(std::wstring const& dir) {
    std::wstring lower;
    lower.reserve(dir.size());
    for (wchar_t c : dir) lower.push_back((wchar_t)towlower(c));
    ULONGLONG h = 1469598103934665603ULL;
    for (wchar_t c : lower) {
        h ^= (ULONGLONG)(unsigned short)c;
        h *= 1099511628211ULL;
    }
    wchar_t buf[64]{};
    swprintf(buf, 64, L"Local\\w11cat_watch_%016llX", (unsigned long long)h);
    return std::wstring(buf);
}

static std::wstring g_statePath;
static std::string g_startedUtc;
static std::string g_dllShaForState;

// Diagnostic status file (exe directory, same ACL as the installed binaries).
// Written by the resident watcher itself; the installer/uninstaller combines it
// with process name + creation time to confirm a process belongs to this install.
// NOTE: this file is DIAGNOSTIC ONLY. It is never used as a substitute for DLL
// integrity verification (which relies on the embedded expected hash + file hash).
// Write order: temp file -> checked write/flush/close -> atomic replace. On any
// failure the previous state file is left untouched (never deleted first) and the
// failure is logged.
static bool WriteStateFile(std::wstring const& dll, DWORD injectedPid) {
    if (g_statePath.empty()) return false;
    std::string text = "version=1\n";
    text += "pid=" + std::to_string((unsigned long)GetCurrentProcessId()) + "\n";
    text += "exe=" + W2U8(FullPathOf(GetModulePath(nullptr))) + "\n";
    text += "dll=" + W2U8(FullPathOf(dll)) + "\n";
    text += "dll_sha256=" + g_dllShaForState + "\n";
    text += "started_utc=" + g_startedUtc + "\n";
    text += "updated_utc=" + UtcIsoNow() + "\n";
    text += "injected_pid=" + std::to_string((unsigned long)injectedPid) + "\n";
    std::wstring tmp = g_statePath + L".tmp";
    FILE* f = nullptr;
    errno_t openErr = _wfopen_s(&f, tmp.c_str(), L"wb");
    if (openErr != 0 || !f) {
        if (f) fclose(f);
        LogLine(L"state write FAILED: open temp failed err=%d (previous state kept)", (int)openErr);
        return false;
    }
    size_t wrote = fwrite(text.data(), 1, text.size(), f);
    bool flushOk = (fflush(f) == 0);
    bool closeOk = (fclose(f) == 0);
    if (wrote != text.size() || !flushOk || !closeOk) {
        DeleteFileW(tmp.c_str());
        LogLine(L"state write FAILED: write/flush/close error wrote=%llu/%llu flush=%d close=%d (previous state kept)",
                (unsigned long long)wrote, (unsigned long long)text.size(), flushOk ? 1 : 0, closeOk ? 1 : 0);
        return false;
    }
    if (!MoveFileExW(tmp.c_str(), g_statePath.c_str(), MOVEFILE_REPLACE_EXISTING | MOVEFILE_WRITE_THROUGH)) {
        DWORD e = GetLastError();
        DeleteFileW(tmp.c_str());
        LogLine(L"state write FAILED: atomic replace err=%lu (previous state kept)", e);
        return false;
    }
    return true;
}
static std::string LowerAscii(std::string s) {
    for (char& c : s) if (c >= 'A' && c <= 'F') c = (char)(c - 'A' + 'a');
    return s;
}

static std::string EmbeddedExpectedHash() {
    std::wstring w = W11CAT_EXPECTED_DLL_SHA256;
    std::string s;
    s.reserve(w.size());
    for (wchar_t c : w) s.push_back((char)c);
    return LowerAscii(s);
}

// Process creation time as identity: same pid reused => different start time.
static ULONGLONG ProcStartKey(DWORD pid) {
    HANDLE h = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, FALSE, pid);
    if (!h) return 0;
    FILETIME c{}, e{}, k{}, u{};
    ULONGLONG key = 0;
    if (GetProcessTimes(h, &c, &e, &k, &u)) key = ((ULONGLONG)c.dwHighDateTime << 32) | c.dwLowDateTime;
    CloseHandle(h);
    return key;
}

// Toolhelp module snapshot with retry for ERROR_BAD_LENGTH.
static bool HasModuleByName(DWORD pid, const wchar_t* moduleName) {
    HANDLE snap = INVALID_HANDLE_VALUE;
    for (int attempt = 0; attempt < 5; attempt++) {
        snap = CreateToolhelp32Snapshot(TH32CS_SNAPMODULE | TH32CS_SNAPMODULE32, pid);
        if (snap != INVALID_HANDLE_VALUE) break;
        if (GetLastError() != ERROR_BAD_LENGTH) return false;
        Sleep(10);
    }
    if (snap == INVALID_HANDLE_VALUE) return false;
    MODULEENTRY32W me{};
    me.dwSize = sizeof(me);
    bool found = false;
    if (Module32FirstW(snap, &me)) {
        do {
            if (_wcsicmp(me.szModule, moduleName) == 0) { found = true; break; }
        } while (Module32NextW(snap, &me));
    }
    CloseHandle(snap);
    return found;
}

static bool HasModulePath(DWORD pid, const std::wstring& expectedPath) {
    HANDLE snap = INVALID_HANDLE_VALUE;
    for (int attempt = 0; attempt < 5; attempt++) {
        snap = CreateToolhelp32Snapshot(TH32CS_SNAPMODULE | TH32CS_SNAPMODULE32, pid);
        if (snap != INVALID_HANDLE_VALUE) break;
        if (GetLastError() != ERROR_BAD_LENGTH) return false;
        Sleep(10);
    }
    if (snap == INVALID_HANDLE_VALUE) return false;
    MODULEENTRY32W me{};
    me.dwSize = sizeof(me);
    bool found = false;
    if (Module32FirstW(snap, &me)) {
        do {
            std::wstring p = FullPathOf(me.szExePath);
            if (!p.empty() && _wcsicmp(p.c_str(), expectedPath.c_str()) == 0) { found = true; break; }
        } while (Module32NextW(snap, &me));
    }
    CloseHandle(snap);
    return found;
}

struct VerifiedDll {
    HANDLE hFile = INVALID_HANDLE_VALUE;
    std::wstring path;
    std::string sha256;
    LONGLONG size = 0;
};

static void CloseVerifiedDll(VerifiedDll& d) {
    if (d.hFile != INVALID_HANDLE_VALUE) { CloseHandle(d.hFile); d.hFile = INVALID_HANDLE_VALUE; }
}

// Opens the DLL without allowing writers/deleters (denies TOCTOU replacement),
// rejects reparse points, hashes the opened handle and compares with the
// SHA-256 embedded at build time. The handle stays open until injection and
// target-module verification finish.
static bool OpenAndVerifyDll(const std::wstring& path, const std::string& expectedHash, VerifiedDll& out, std::wstring& err) {
    if (!IsHex64(expectedHash)) {
        err = L"watcher 未内置有效的期望 SHA-256（构建脚本未生成 expected_dll_hash.h）";
        return false;
    }
    HANDLE h = CreateFileW(path.c_str(), GENERIC_READ, FILE_SHARE_READ, nullptr, OPEN_EXISTING,
                           FILE_ATTRIBUTE_NORMAL | FILE_FLAG_SEQUENTIAL_SCAN, nullptr);
    if (h == INVALID_HANDLE_VALUE) {
        err = L"无法打开 DLL err=" + std::to_wstring(GetLastError());
        return false;
    }
    BY_HANDLE_FILE_INFORMATION fi{};
    if (!GetFileInformationByHandle(h, &fi)) {
        DWORD e = GetLastError();
        CloseHandle(h);
        err = L"GetFileInformationByHandle err=" + std::to_wstring(e);
        return false;
    }
    if (fi.dwFileAttributes & FILE_ATTRIBUTE_REPARSE_POINT) {
        CloseHandle(h);
        err = L"拒绝注入：DLL 是重解析点/符号链接";
        return false;
    }
    ULONGLONG size = ((ULONGLONG)fi.nFileSizeHigh << 32) | fi.nFileSizeLow;
    if (size == 0 || size > 32ULL * 1024ULL * 1024ULL) {
        CloseHandle(h);
        err = L"拒绝注入：DLL 文件大小异常";
        return false;
    }
    w11sha::Sha256 sha;
    std::vector<BYTE> buf(64 * 1024);
    ULONGLONG total = 0;
    for (;;) {
        DWORD rd = 0;
        if (!ReadFile(h, buf.data(), (DWORD)buf.size(), &rd, nullptr)) {
            DWORD e = GetLastError();
            CloseHandle(h);
            err = L"读取 DLL 失败 err=" + std::to_wstring(e);
            return false;
        }
        if (rd == 0) break;
        total += rd;
        if (total > size) break;
        sha.Update(buf.data(), rd);
    }
    if (total != size) {
        CloseHandle(h);
        err = L"读取 DLL 字节数不一致";
        return false;
    }
    std::string actual = sha.FinalHex();
    if (actual != expectedHash) {
        CloseHandle(h);
        err = L"DLL SHA-256 校验失败：期望 " + std::wstring(expectedHash.begin(), expectedHash.end()) +
              L" 实际 " + std::wstring(actual.begin(), actual.end());
        return false;
    }
    out.hFile = h;
    out.path = path;
    out.sha256 = actual;
    out.size = (LONGLONG)size;
    return true;
}

struct PendingCleanup {
    HANDLE hp = nullptr;
    HANDLE th = nullptr;
    void* mem = nullptr;
    DWORD pid = 0;
    ULONGLONG startKey = 0; // process creation time, protects against pid reuse
};

static std::vector<PendingCleanup> g_pendingCleanup;

// True only when the original target process (same pid AND same creation time)
// is still running. A failed query is treated as "still alive" (conservative:
// never free remote memory when we cannot prove the process is gone).
static bool IsSameProcessAlive(DWORD pid, ULONGLONG startKey) {
    if (pid == 0) return false;
    HANDLE h = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, FALSE, pid);
    if (!h) {
        DWORD e = GetLastError();
        if (e == ERROR_INVALID_PARAMETER) return false; // process exited
        return true; // access denied / transient failure: assume alive
    }
    bool alive = true;
    DWORD code = 0;
    if (GetExitCodeProcess(h, &code) && code != STILL_ACTIVE) alive = false;
    if (alive) {
        FILETIME c{}, e{}, k{}, u{};
        if (GetProcessTimes(h, &c, &e, &k, &u)) {
            ULONGLONG key = ((ULONGLONG)c.dwHighDateTime << 32) | c.dwLowDateTime;
            if (startKey != 0 && key != startKey) alive = false; // pid reused by another process
        }
    }
    CloseHandle(h);
    return alive;
}

// Deferred remote-memory cleanup:
//  - WAIT_OBJECT_0 and process alive: thread provably ended -> free remote memory, close handles.
//  - target process gone: remote memory is gone with the process -> close handles, drop record.
//  - WAIT_TIMEOUT / WAIT_FAILED / unexpected with process alive: retain handles and record for retry.
static void CleanupDeferred(bool verbose) {
    for (size_t i = 0; i < g_pendingCleanup.size();) {
        PendingCleanup& p = g_pendingCleanup[i];
        DWORD w = WaitForSingleObject(p.th, 0);
        bool alive = IsSameProcessAlive(p.pid, p.startKey);
        auto action = w11policy::DecidePendingCleanup(w, !alive);
        if (action == w11policy::PendingCleanupAction::WaitFinished) {
            DWORD code = 0;
            BOOL got = GetExitCodeThread(p.th, &code);
            BOOL freed = VirtualFreeEx(p.hp, p.mem, 0, MEM_RELEASE);
            if (verbose) LogLine(L"deferred cleanup pid=%lu thread finished code=%lu got=%d freed=%d", p.pid, code, (int)got, (int)freed);
            CloseHandle(p.th);
            CloseHandle(p.hp);
            g_pendingCleanup.erase(g_pendingCleanup.begin() + (ptrdiff_t)i);
        } else if (action == w11policy::PendingCleanupAction::DropProcessGone) {
            if (verbose) LogLine(L"deferred cleanup pid=%lu target process exited; remote memory released with process", p.pid);
            CloseHandle(p.th);
            CloseHandle(p.hp);
            g_pendingCleanup.erase(g_pendingCleanup.begin() + (ptrdiff_t)i);
        } else {
            if (verbose && w == WAIT_FAILED) {
                LogLine(L"deferred cleanup pid=%lu wait FAILED err=%lu; record retained (alive=1, remote memory not touched)", p.pid, GetLastError());
            }
            ++i;
        }
    }
}

// Minimal rights needed:
//  PROCESS_CREATE_THREAD (CreateRemoteThread)
//  PROCESS_VM_OPERATION  (VirtualAllocEx / VirtualFreeEx)
//  PROCESS_VM_WRITE      (WriteProcessMemory)
// No PROCESS_ALL_ACCESS, no VM_READ, no TERMINATE/CREATE_PROCESS.
static const DWORD kInjectAccess = PROCESS_CREATE_THREAD | PROCESS_VM_OPERATION | PROCESS_VM_WRITE;

static bool Inject(DWORD pid, VerifiedDll& dll, std::wstring& res) {
    HANDLE hp = OpenProcess(kInjectAccess, FALSE, pid);
    if (!hp) {
        DWORD e = GetLastError();
        res = L"OpenProcess err=" + std::to_wstring(e);
        if (e == ERROR_ACCESS_DENIED) res += L" (权限不足/受保护进程)";
        else if (e == ERROR_INVALID_PARAMETER) res += L" (进程已退出)";
        return false;
    }
    HMODULE k32 = GetModuleHandleW(L"kernel32.dll");
    auto loadLib = (LPTHREAD_START_ROUTINE)GetProcAddress(k32, "LoadLibraryW");
    if (!loadLib) { CloseHandle(hp); res = L"GetProcAddress LoadLibraryW failed"; return false; }

    if (dll.path.size() > 32767) { CloseHandle(hp); res = L"DLL path too long"; return false; }
    size_t bytes = (dll.path.size() + 1) * sizeof(wchar_t);
    void* mem = VirtualAllocEx(hp, nullptr, bytes, MEM_COMMIT | MEM_RESERVE, PAGE_READWRITE);
    if (!mem) {
        DWORD e = GetLastError();
        CloseHandle(hp);
        res = L"VirtualAllocEx err=" + std::to_wstring(e);
        return false;
    }
    SIZE_T written = 0;
    if (!WriteProcessMemory(hp, mem, dll.path.c_str(), bytes, &written) || written != bytes) {
        DWORD e = GetLastError();
        if (!VirtualFreeEx(hp, mem, 0, MEM_RELEASE)) { /* best effort on failure path */ }
        CloseHandle(hp);
        res = L"WriteProcessMemory err=" + std::to_wstring(e) + L" written=" + std::to_wstring(written);
        return false;
    }
    DWORD tid = 0;
    HANDLE th = CreateRemoteThread(hp, nullptr, 0, loadLib, mem, 0, &tid);
    if (!th) {
        DWORD e = GetLastError();
        VirtualFreeEx(hp, mem, 0, MEM_RELEASE);
        CloseHandle(hp);
        res = L"CreateRemoteThread err=" + std::to_wstring(e);
        return false;
    }

    ULONGLONG startKey = ProcStartKey(pid);
    DWORD wr = WaitForSingleObject(th, 15000);
    if (!w11policy::ShouldFreeRemoteMemoryAfterWait(wr)) {
        // WAIT_TIMEOUT, WAIT_FAILED and unexpected results: cannot prove the remote
        // thread ended. Never free remote memory here, and never drop the cleanup
        // record: hand handles + memory to the deferred cleanup list for retry.
        DWORD we = (wr == WAIT_FAILED) ? GetLastError() : 0;
        g_pendingCleanup.push_back(PendingCleanup{hp, th, mem, pid, startKey});
        if (w11policy::IsWaitTimeout(wr)) {
            res = L"WaitTimeout（线程仍在运行，远程参数内存保留待线程结束后清理）";
        } else {
            res = L"WaitForSingleObject " + (w11policy::IsWaitFailed(wr) ? (L"WAIT_FAILED err=" + std::to_wstring(we)) : (L"unexpected=" + std::to_wstring(wr))) +
                  L"（无法确认线程结束，保留 PendingCleanup 记录，不释放远程内存）";
        }
        return false;
    }

    DWORD code = 0;
    BOOL gotCode = GetExitCodeThread(th, &code);
    bool loaded = gotCode && code != 0 && HasModulePath(pid, dll.path);
    BOOL freed = VirtualFreeEx(hp, mem, 0, MEM_RELEASE);
    CloseHandle(th);
    CloseHandle(hp);
    if (!gotCode) { res = L"GetExitCodeThread failed"; return false; }
    if (code == 0) { res = L"LoadLibraryW returned 0（宿主内加载失败）"; return false; }
    if (!loaded) {
        wchar_t buf[96];
        swprintf(buf, 96, L"LoadLibraryW=0x%lX 但目标进程未找到已加载模块（free=%d）", code, (int)freed);
        res = buf;
        return false;
    }
    if (!freed) {
        wchar_t buf[96];
        swprintf(buf, 96, L"0x%lX（警告：VirtualFreeEx 失败 err=%lu）", code, GetLastError());
        res = buf;
        return true;
    }
    wchar_t buf[64];
    swprintf(buf, 64, L"0x%lX", code);
    res = buf;
    return true;
}

int WINAPI wWinMain(HINSTANCE, HINSTANCE, PWSTR, int) {
    InitLog();

    std::wstring exePath = GetModulePath(nullptr);
    std::wstring exeFull = FullPathOf(exePath);
    std::wstring exeDir;
    if (!exeFull.empty()) {
        size_t pos = exeFull.find_last_of(L"\\/");
        if (pos != std::wstring::npos) exeDir = exeFull.substr(0, pos);
    }
    std::wstring expectedDll = exeDir.empty() ? L"" : exeDir + L"\\w11cat.dll";
    g_statePath = exeDir.empty() ? L"" : exeDir + L"\\watch.state";

    std::wstring dllArg;
    int interval = 800;
    bool verifyOnly = false;
    bool devUnsafe = false;
    int argc = 0;
    LPWSTR* argv = CommandLineToArgvW(GetCommandLineW(), &argc);
    if (argv) {
        for (int i = 1; i < argc; i++) {
            if (_wcsicmp(argv[i], L"--dll") == 0 && i + 1 < argc) dllArg = argv[++i];
            else if (_wcsicmp(argv[i], L"--interval") == 0 && i + 1 < argc) interval = _wtoi(argv[++i]);
            else if (_wcsicmp(argv[i], L"--verify-only") == 0) verifyOnly = true;
            else if (_wcsicmp(argv[i], L"--dev-unsafe") == 0) devUnsafe = true;
        }
        LocalFree(argv);
    }

    std::wstring dll = expectedDll;
    if (!dllArg.empty()) {
        std::wstring full = FullPathOf(dllArg);
        if (full.empty()) {
            LogLine(L"verify FAILED: invalid --dll path");
            return 2;
        }
        bool sameAsExpected = !expectedDll.empty() && _wcsicmp(full.c_str(), expectedDll.c_str()) == 0;
        if (!sameAsExpected) {
            // Expected install-directory rule; only an explicit development build
            // (W11CAT_DEV_BUILD) may opt into unsafe custom paths.
#ifdef W11CAT_DEV_BUILD
            if (!devUnsafe) {
                LogLine(L"verify FAILED: --dll is outside watcher directory (pass --dev-unsafe for dev build): %s", full.c_str());
                return 2;
            }
            LogLine(L"[DEV MODE] unsafe custom DLL path accepted: %s", full.c_str());
#else
            (void)devUnsafe;
            LogLine(L"verify FAILED: --dll must be %s（拒绝加载错误路径的同名 DLL）", expectedDll.c_str());
            return 2;
#endif
        }
        dll = full;
    }
    if (dll.empty() || !FileExistsW(dll)) {
        LogLine(L"watcher start pid=%lu 但 DLL 不存在: %s", GetCurrentProcessId(), dll.c_str());
        return 1;
    }
    if (interval < 100) interval = 100;

    std::string expectedHash = EmbeddedExpectedHash();
    bool hashSkipped = false;
#ifdef W11CAT_DEV_BUILD
    if (devUnsafe) hashSkipped = true;
#endif

    if (verifyOnly) {
        VerifiedDll vd;
        std::wstring err;
        bool ok = false;
        if (hashSkipped) {
            err = L"dev-unsafe build skips hash verification";
        } else {
            ok = OpenAndVerifyDll(dll, expectedHash, vd, err);
            if (ok) {
                std::wstring hw(vd.sha256.begin(), vd.sha256.end());
                LogLine(L"verify OK path=%s size=%lld sha256=%s", dll.c_str(), vd.size, hw.c_str());
                CloseVerifiedDll(vd);
            } else {
                LogLine(L"verify FAILED path=%s reason=%s", dll.c_str(), err.c_str());
            }
        }
        return ok ? 0 : 2;
    }

    std::wstring mutexName = MutexNameForDir(exeDir);
    SetLastError(0);
    HANDLE mtx = CreateMutexW(nullptr, TRUE, mutexName.c_str());
    DWORD mtxLastError = GetLastError();
    switch (w11policy::DecideWatcherStartup((void*)mtx, (unsigned long)mtxLastError)) {
        case w11policy::WatcherStartup::ExitMutexError:
            // Mutex creation failed: log and exit non-zero. Never run without the
            // single-instance guarantee (a second copy of this install would race).
            LogLine(L"watcher start FAILED: CreateMutexW err=%lu name=%s; exit pid=%lu", mtxLastError, mutexName.c_str(), GetCurrentProcessId());
            return 1;
        case w11policy::WatcherStartup::ExitAlreadyRunning:
            LogLine(L"watcher already running for this install dir (%s); exit pid=%lu", mutexName.c_str(), GetCurrentProcessId());
            if (mtx) CloseHandle(mtx);
            return 0;
        case w11policy::WatcherStartup::Run:
        default:
            break; // handled below; mutex stays open for the process lifetime
    }
    g_startedUtc = UtcIsoNow();
    g_dllShaForState = hashSkipped ? std::string("dev-unsafe") : expectedHash;
    if (!WriteStateFile(dll, 0)) {
        LogLine(L"watcher continues without fresh state file (diagnostic only; DLL hash verification unaffected)");
    }

    LogLine(L"watcher start pid=%lu dll=%s interval=%d state=%s", GetCurrentProcessId(), dll.c_str(), interval, g_statePath.c_str());

    std::map<DWORD, ULONGLONG> retryAfter;
    std::map<DWORD, ULONGLONG> lastInject;
    std::map<DWORD, int> failCount;
    std::map<DWORD, ULONGLONG> injectedAt;
    ULONGLONG lastDllErrorLog = 0;

    for (;;) {
        CleanupDeferred(true);
        HANDLE snap = CreateToolhelp32Snapshot(TH32CS_SNAPPROCESS, 0);
        if (snap != INVALID_HANDLE_VALUE) {
            PROCESSENTRY32W pe{};
            pe.dwSize = sizeof(pe);
            if (Process32FirstW(snap, &pe)) {
                do {
                    if (_wcsicmp(pe.szExeFile, L"StartMenuExperienceHost.exe") != 0) continue;
                    DWORD pid = pe.th32ProcessID;
                    if (pid == 0 || pid == GetCurrentProcessId()) continue;
                    ULONGLONG startKey = ProcStartKey(pid);
                    if (startKey) {
                        auto ii = injectedAt.find(pid);
                        if (ii != injectedAt.end() && ii->second == startKey) continue;
                    }
                    if (HasModuleByName(pid, L"w11cat.dll")) {
                        if (startKey) injectedAt[pid] = startKey;
                        continue;
                    }
                    ULONGLONG now = GetTickCount64();
                    auto it = retryAfter.find(pid);
                    if (it != retryAfter.end() && now < it->second) continue;
                    auto li = lastInject.find(pid);
                    if (li != lastInject.end() && now - li->second < 5000) continue;
                    lastInject[pid] = now;

                    VerifiedDll vd;
                    std::wstring verr;
                    bool verified = hashSkipped || OpenAndVerifyDll(dll, expectedHash, vd, verr);
                    if (!verified) {
                        if (now - lastDllErrorLog > 30000) {
                            lastDllErrorLog = now;
                            LogLine(L"integrity REFUSED pid=%lu %s（禁止注入）", pid, verr.c_str());
                        }
                        retryAfter[pid] = now + 30000;
                        continue;
                    }
                    std::wstring res;
                    bool ok = false;
                    if (hashSkipped) {
                        res = L"dev-unsafe hash skipped";
                    } else {
                        ok = Inject(pid, vd, res);
                    }
                    CloseVerifiedDll(vd);
                    if (ok) {
                        failCount.erase(pid);
                        retryAfter.erase(pid);
                        if (startKey) injectedAt[pid] = startKey;
                        LogLine(L"injected pid=%lu module=0x%s", pid, res.c_str() + 2);
                        WriteStateFile(dll, pid);
                    } else {
                        int fc = ++failCount[pid];
                        retryAfter[pid] = now + 30000;
                        if (fc <= 3 || (fc % 100) == 0) LogLine(L"inject FAILED pid=%lu %s (try %d)", pid, res.c_str(), fc);
                    }
                } while (Process32NextW(snap, &pe));
            }
            CloseHandle(snap);
        }
        Sleep((DWORD)interval);
    }
    CloseHandle(mtx);
    return 0;
}

#include "core/perf.h"
#include "core/perf_stats.h"
#include "core/log.h"
#include "platform/file_utils.h"

#include <windows.h>
#include <psapi.h>
#include <tlhelp32.h>
#include <algorithm>
#include <atomic>
#include <cstdio>
#include <map>
#include <mutex>
#include <string>
#include <vector>

namespace w11perf {
namespace {

constexpr size_t kMaxSamplesPerPath = 200000;

struct Stat {
    uint64_t count = 0;
    uint64_t fail = 0;
    uint64_t totalUs = 0;
    uint64_t maxUs = 0;
    std::vector<uint32_t> samples;
};

std::atomic<bool> g_enabled{false};
std::mutex g_mu;
std::wstring g_dataDir;
std::map<std::string, Stat> g_stats;
std::map<std::string, uint64_t> g_counters;
std::map<std::string, double> g_gauges;
uint64_t g_sinceMs = 0;
std::atomic<uint64_t> g_dumpSeq{0};

bool FilePresent(std::wstring const& path) {
    DWORD a = GetFileAttributesW(path.c_str());
    return a != INVALID_FILE_ATTRIBUTES && !(a & FILE_ATTRIBUTE_DIRECTORY);
}

double Fraction(uint64_t a, uint64_t b) {
    return b == 0 ? 0.0 : (double)a / (double)b;
}

struct ResourceSnapshot {
    uint64_t privateBytes = 0;
    uint64_t workingSet = 0;
    uint32_t handleCount = 0;
    uint32_t threadCount = 0;
    uint32_t gdiObjects = 0;
    uint32_t userObjects = 0;
    bool memoryOk = false;
};

ResourceSnapshot ReadResources() {
    ResourceSnapshot r;
    using GetProcMemFn = BOOL(WINAPI*)(HANDLE, PROCESS_MEMORY_COUNTERS_EX*, DWORD);
    HMODULE k32 = GetModuleHandleW(L"kernel32.dll");
    auto fn = k32 ? (GetProcMemFn)GetProcAddress(k32, "K32GetProcessMemoryInfo") : nullptr;
    if (fn) {
        PROCESS_MEMORY_COUNTERS_EX pmc{};
        pmc.cb = sizeof(pmc);
        if (fn(GetCurrentProcess(), &pmc, sizeof(pmc))) {
            r.privateBytes = (uint64_t)pmc.PrivateUsage;
            r.workingSet = (uint64_t)pmc.WorkingSetSize;
            r.memoryOk = true;
        }
    }
    DWORD handles = 0;
    if (GetProcessHandleCount(GetCurrentProcess(), &handles)) r.handleCount = (uint32_t)handles;
    HANDLE snap = CreateToolhelp32Snapshot(TH32CS_SNAPTHREAD, 0);
    if (snap != INVALID_HANDLE_VALUE) {
        DWORD pid = GetCurrentProcessId();
        THREADENTRY32 te{};
        te.dwSize = sizeof(te);
        if (Thread32First(snap, &te)) {
            do {
                if (te.th32OwnerProcessID == pid) r.threadCount++;
            } while (Thread32Next(snap, &te));
        }
        CloseHandle(snap);
    }
    r.gdiObjects = (uint32_t)GetGuiResources(GetCurrentProcess(), GR_GDIOBJECTS);
    r.userObjects = (uint32_t)GetGuiResources(GetCurrentProcess(), GR_USEROBJECTS);
    return r;
}

void UtcStamp(wchar_t* buf, size_t n) {
    SYSTEMTIME st{};
    GetSystemTime(&st);
    swprintf(buf, n, L"%04u-%02u-%02uT%02u:%02u:%02uZ",
             (unsigned)st.wYear, (unsigned)st.wMonth, (unsigned)st.wDay,
             (unsigned)st.wHour, (unsigned)st.wMinute, (unsigned)st.wSecond);
}

void AppendStatJson(std::string& out, std::string const& key, Stat const& s) {
    auto p50 = PercentileUs(s.samples, 0.50);
    auto p95 = PercentileUs(s.samples, 0.95);
    auto p99 = PercentileUs(s.samples, 0.99);
    char buf[512];
    snprintf(buf, sizeof(buf),
             "  \"%s\": {\"count\": %llu, \"fail\": %llu, \"total_us\": %llu, \"avg_us\": %.2f, "
             "\"p50_us\": %llu, \"p95_us\": %llu, \"p99_us\": %llu, \"max_us\": %llu, \"samples\": %llu}",
             key.c_str(), (unsigned long long)s.count, (unsigned long long)s.fail,
             (unsigned long long)s.totalUs, Fraction(s.totalUs, s.count),
             (unsigned long long)p50, (unsigned long long)p95, (unsigned long long)p99,
             (unsigned long long)s.maxUs, (unsigned long long)s.samples.size());
    out += buf;
}

} // namespace

uint64_t NowUs() {
    static LONGLONG freq = [] {
        LARGE_INTEGER f{};
        QueryPerformanceFrequency(&f);
        return f.QuadPart > 0 ? f.QuadPart : 1;
    }();
    LARGE_INTEGER c{};
    QueryPerformanceCounter(&c);
    return (uint64_t)((double)c.QuadPart * 1000000.0 / (double)freq);
}

bool Enabled() {
    return g_enabled.load(std::memory_order_acquire);
}

void Init(std::wstring const& dataDir) {
    g_dataDir = dataDir;
    bool en = FilePresent(dataDir + L"\\perf.enable");
    ResetStats();
    g_enabled.store(en, std::memory_order_release);
    if (en) Log(L"[perf] diagnostics enabled dir=%ls (dump via perf.dump, reset via perf.reset)", dataDir.c_str());
}

void ResetStats() {
    std::lock_guard<std::mutex> lk(g_mu);
    g_stats.clear();
    g_counters.clear();
    g_sinceMs = GetTickCount64();
}

void Record(char const* path, uint64_t us, bool ok) {
    if (!g_enabled.load(std::memory_order_relaxed)) return;
    std::lock_guard<std::mutex> lk(g_mu);
    Stat& s = g_stats[path];
    s.count++;
    if (!ok) s.fail++;
    s.totalUs += us;
    if (us > s.maxUs) s.maxUs = us;
    if (s.samples.size() < kMaxSamplesPerPath) {
        s.samples.push_back((uint32_t)(us > 0xFFFFFFFFull ? 0xFFFFFFFFull : us));
    }
}

void Add(char const* path, uint64_t n) {
    if (!g_enabled.load(std::memory_order_relaxed)) return;
    std::lock_guard<std::mutex> lk(g_mu);
    g_counters[path] += n;
}

void Gauge(char const* path, double value) {
    if (!g_enabled.load(std::memory_order_relaxed)) return;
    std::lock_guard<std::mutex> lk(g_mu);
    g_gauges[path] = value;
}

namespace {
void DumpNow() {
    if (!g_enabled.load(std::memory_order_acquire)) return;
    std::map<std::string, Stat> stats;
    std::map<std::string, uint64_t> counters;
    std::map<std::string, double> gauges;
    uint64_t sinceMs = 0;
    {
        std::lock_guard<std::mutex> lk(g_mu);
        stats = g_stats;
        counters = g_counters;
        gauges = g_gauges;
        sinceMs = g_sinceMs;
    }
    ResourceSnapshot res = ReadResources();
    uint64_t nowMs = GetTickCount64();
    wchar_t stamp[64];
    UtcStamp(stamp, 64);
    std::string json;
    json.reserve(8192);
    char buf[512];
    snprintf(buf, sizeof(buf),
             "{\n \"pid\": %lu,\n \"generated_utc\": \"%ls\",\n \"seq\": %llu,\n \"since_ms\": %llu, \"uptime_ms\": %llu,\n",
             (unsigned long)GetCurrentProcessId(), stamp, (unsigned long long)g_dumpSeq.fetch_add(1) + 1,
             (unsigned long long)sinceMs, (unsigned long long)(nowMs - sinceMs));
    json += buf;
    snprintf(buf, sizeof(buf),
             " \"resources\": {\"private_bytes\": %llu, \"working_set\": %llu, \"handle_count\": %u, "
             "\"thread_count\": %u, \"gdi_objects\": %u, \"user_objects\": %u, \"memory_ok\": %s},\n",
             (unsigned long long)res.privateBytes, (unsigned long long)res.workingSet,
             res.handleCount, res.threadCount, res.gdiObjects, res.userObjects,
             res.memoryOk ? "true" : "false");
    json += buf;
    json += " \"stats\": {\n";
    bool first = true;
    for (auto const& kv : stats) {
        if (!first) json += ",\n";
        first = false;
        AppendStatJson(json, kv.first, kv.second);
    }
    json += "\n },\n \"counters\": {";
    first = true;
    for (auto const& kv : counters) {
        if (!first) json += ", ";
        first = false;
        snprintf(buf, sizeof(buf), "\"%s\": %llu", kv.first.c_str(), (unsigned long long)kv.second);
        json += buf;
    }
    json += "},\n \"gauges\": {";
    first = true;
    for (auto const& kv : gauges) {
        if (!first) json += ", ";
        first = false;
        snprintf(buf, sizeof(buf), "\"%s\": %.0f", kv.first.c_str(), kv.second);
        json += buf;
    }
    json += "}\n}\n";
    std::wstring outPath = g_dataDir + L"\\perf-latest.json";
    if (!WriteFileUtf8(outPath, json)) {
        Log(L"[perf] dump write failed path=%ls", outPath.c_str());
    }
}

} // namespace

void Shutdown() {
    if (!Enabled()) return;
    // Dump once at shutdown so an uninstall/host stop does not lose the last window.
    DumpNow();
    g_enabled.store(false, std::memory_order_release);
}

void Tick() {
    if (!Enabled()) return;
    std::wstring resetPath = g_dataDir + L"\\perf.reset";
    if (FilePresent(resetPath)) {
        DeleteFileW(resetPath.c_str());
        ResetStats();
    }
    std::wstring dumpPath = g_dataDir + L"\\perf.dump";
    if (FilePresent(dumpPath)) {
        DeleteFileW(dumpPath.c_str());
        DumpNow();
    }
}

} // namespace w11perf

// DLL lifecycle integration test:
//  - LoadLibrary starts the worker; StartMenu.dll is not loaded in this test process,
//    so the worker sits in its bounded "waiting for StartMenu.dll" loop until stopped.
//  - W11Cat_Uninstall (x2, idempotent) must finish with state Stopped (4).
//  - W11Cat_Initialize after a completed uninstall must succeed.
//  - Repeated cycles verify no stale handle/state leaks.
//  - Also covers the "stop requested while Initializing" path and abnormal early
//    worker exit is covered by unit tests of lifecycle_core + this stop path.
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <cstdio>

using UninstallFn = void (*)();
using InitializeFn = BOOL (WINAPI*)();
using QueryStateFn = int (*)();

static const wchar_t* StateName(int s) {
    switch (s) {
        case 0: return L"Unloaded";
        case 1: return L"Initializing";
        case 2: return L"Running";
        case 3: return L"Stopping";
        case 4: return L"Stopped";
        case 5: return L"Failed";
        default: return L"Unknown";
    }
}

int wmain(int argc, wchar_t** argv) {
    if (argc < 2) { wprintf(L"usage: lifecycle_test <path-to-w11cat.dll>\n"); return 2; }
    const wchar_t* dllPath = argv[1];
    for (int cycle = 0; cycle < 3; cycle++) {
        HMODULE h = LoadLibraryW(dllPath);
        if (!h) { wprintf(L"FAIL: LoadLibraryW cycle=%d err=%lu\n", cycle, GetLastError()); return 1; }
        auto uninstall = (UninstallFn)GetProcAddress(h, "W11Cat_Uninstall");
        auto initialize = (InitializeFn)GetProcAddress(h, "W11Cat_Initialize");
        auto query = (QueryStateFn)GetProcAddress(h, "W11Cat_GetLifecycleState");
        if (!uninstall || !initialize || !query) {
            wprintf(L"FAIL: missing exports uninstall=%p initialize=%p query=%p\n", (void*)uninstall, (void*)initialize, (void*)query);
            FreeLibrary(h);
            return 1;
        }
        Sleep(120); // let DllMain worker start and enter the bounded wait loop
        int s0 = query();
        if (s0 != 1 && s0 != 0) { wprintf(L"FAIL: unexpected pre-uninstall state=%d (%ls)\n", s0, StateName(s0)); FreeLibrary(h); return 1; }
        uninstall();
        int s1 = query();
        if (s1 != 4) { wprintf(L"FAIL: state after uninstall=%d (%ls), expected Stopped\n", s1, StateName(s1)); FreeLibrary(h); return 1; }
        uninstall(); // repeated uninstall must be safe and idempotent
        if (query() != 4) { wprintf(L"FAIL: repeated uninstall changed state=%d\n", query()); FreeLibrary(h); return 1; }
        if (!initialize()) { wprintf(L"FAIL: W11Cat_Initialize after uninstall failed cycle=%d state=%d\n", cycle, query()); FreeLibrary(h); return 1; }
        Sleep(120);
        uninstall();
        if (query() != 4) { wprintf(L"FAIL: state after second uninstall=%d\n", query()); FreeLibrary(h); return 1; }
        if (!FreeLibrary(h)) { wprintf(L"FAIL: FreeLibrary cycle=%d err=%lu\n", cycle, GetLastError()); return 1; }
        Sleep(80);
    }
    // Immediate uninstall right after LoadLibrary (during Initializing).
    HMODULE h2 = LoadLibraryW(dllPath);
    if (!h2) { wprintf(L"FAIL: LoadLibraryW immediate err=%lu\n", GetLastError()); return 1; }
    auto un2 = (UninstallFn)GetProcAddress(h2, "W11Cat_Uninstall");
    auto q2 = (QueryStateFn)GetProcAddress(h2, "W11Cat_GetLifecycleState");
    un2();
    if (q2() != 4) { wprintf(L"FAIL: immediate uninstall state=%d\n", q2()); return 1; }
    un2();
    if (!FreeLibrary(h2)) { wprintf(L"FAIL: immediate FreeLibrary err=%lu\n", GetLastError()); return 1; }
    wprintf(L"LIFECYCLE_TEST PASS cycles=3 immediate=1\n");
    return 0;
}

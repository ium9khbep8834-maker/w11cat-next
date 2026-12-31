// w11cat.dll — Windows 11 原生开始菜单 Category 视图自定义管理扩展
// 通过 Hook StartMenu.dll 原生 ViewModel/事件处理，在完全保留原生分类卡片
// (StartMenu.CategoryControl + AllAppsGroupViewModel) 的前提下提供：
//   右键编辑菜单 / 重命名 / 自定义图标 / 添加移除应用 / 新建删除自定义分类 / 移动应用 / 持久化
// 目标版本：StartMenu.dll 2610.22004.400.0 (Windows 11 26H2 build 26300)
// DEFINED_GUIDS: 让 DEFINE_GUID 在本编译单元内生成 GUID 定义（DECLSPEC_SELECTANY），
// 从而不依赖 uuid.lib / libuuid.a，便于 zig(mingw) 与 MSVC 两条工具链共用同一份源码。
#define INITGUID
#include <windows.h>
#include <winstring.h>
#include <tlhelp32.h>
#if defined(__MINGW32__)
// zig/mingw-w64 头未提供 shobjidl_core.h 的 IInitializeWithWindow，按 ABI 声明（同一 IID）
#include <unknwn.h>
struct __declspec(uuid("3E68D4BD-7135-4D10-8018-9FB6D9F33FA1")) IInitializeWithWindow : IUnknown {
    virtual HRESULT STDMETHODCALLTYPE Initialize(HWND hwnd) = 0;
};
__CRT_UUID_DECL(IInitializeWithWindow, 0x3E68D4BD, 0x7135, 0x4D10, 0x80, 0x18, 0x9F, 0xB6, 0xD9, 0xF3, 0x3F, 0xA1)
#else
#include <shobjidl_core.h>
#endif
#include <wincodec.h>
#include <wrl/client.h>
#include <share.h>
#include <stdio.h>
#include <stdarg.h>
#include <stdlib.h>
#include <algorithm>
#include <atomic>
#include <cwctype>
#include <functional>
#include <map>
#include <memory>
#include <mutex>
#include <set>
#include <string>
#include <vector>

#undef GetCurrentTime
#include <winrt/base.h>
#include <winrt/Windows.Foundation.h>
#include <winrt/Windows.Foundation.Collections.h>
#include <winrt/Windows.UI.h>
#include <winrt/Windows.UI.Core.h>
#include <winrt/Windows.UI.Xaml.h>
#include <winrt/Windows.UI.Xaml.Controls.h>
#include <winrt/Windows.UI.Xaml.Controls.Primitives.h>
#include <winrt/Windows.UI.Xaml.Input.h>
#include <winrt/Windows.UI.Xaml.Media.h>
#include <winrt/Windows.UI.Xaml.Media.Imaging.h>
#include <winrt/Windows.UI.Xaml.Shapes.h>
#include <winrt/Windows.Graphics.Imaging.h>
#include <winrt/Windows.Storage.h>
#include <winrt/Windows.Storage.Pickers.h>
#include <winrt/Windows.Storage.Streams.h>
#include <winrt/Windows.Security.Cryptography.h>

#include "MinHook.h"
#include "image_limits.h"
#include "rva_table.h"

using namespace winrt;
namespace wf = winrt::Windows::Foundation;
namespace wfc = winrt::Windows::Foundation::Collections;
namespace wux = winrt::Windows::UI::Xaml;
namespace wuxc = winrt::Windows::UI::Xaml::Controls;
namespace wuxp = winrt::Windows::UI::Xaml::Controls::Primitives;
namespace wuxi = winrt::Windows::UI::Xaml::Input;
namespace wuxm = winrt::Windows::UI::Xaml::Media;
namespace wuxmi = winrt::Windows::UI::Xaml::Media::Imaging;
namespace wuxs = winrt::Windows::UI::Xaml::Shapes;
namespace wui = winrt::Windows::UI;
namespace wuc = winrt::Windows::UI::Core;
namespace wgi = winrt::Windows::Graphics::Imaging;
namespace wsp = winrt::Windows::Storage::Pickers;
namespace wst = winrt::Windows::Storage;

#include "core/log.h"
#include "core/perf.h"
#include "version_gen.h"
#include "platform/file_utils.h"
#include "platform/winrt_class.h"
#include "model/json.h"
#include "model/app_registry.h"
#include "model/category_model.h"
#include "model/category_tree.h"
#include "model/card_layout.h"
#include "model/startmenu_classes.h"
#include "storage/config_store.h"
#include "ui/image_loader.h"
#include "ui/category_card_sync.h"
#include "runtime/lifecycle_core.h"

// Rate-limited log for recoverable unknown exceptions (never fail silently,
// but avoid flooding the log from per-frame visual-tree parsing).
static void LogUnknownException(int line) {
    w11perf::Add("exceptions.unknown", 1);
    static std::atomic<uint64_t> lastLogMs{0};
    static std::atomic<uint32_t> suppressed{0};
    uint64_t now = GetTickCount64();
    uint64_t prev = lastLogMs.load(std::memory_order_relaxed);
    if (now - prev > 5000 && lastLogMs.compare_exchange_strong(prev, now)) {
        Log(L"[warn] recoverable unknown exception caught at line %d (suppressed=%u)", line, (unsigned)suppressed.exchange(0));
    } else {
        suppressed.fetch_add(1, std::memory_order_relaxed);
    }
}

static std::atomic<bool> g_dirty{false};
static bool SaveConfigLocked() {
    if (g_configReadOnly) {
        // A newer, unsupported config file exists on disk. Never overwrite it:
        // in-memory edits stay for this session only, the file is preserved as-is.
        Log(L"[cfg] config is read-only (newer schema on disk); changes kept in memory, file NOT overwritten");
        g_dirty.store(true);
        return false;
    }
    std::string data = SerializeConfigLocked();
    bool ok = WriteFileUtf8(g_cfgPath, data);
    if (!ok) Log(L"[cfg] save FAILED path=%ls", g_cfgPath.c_str());
    g_dirty.store(true); // 配置变更：下一 tick 立即重放 ApplyPass + VisualPass
    return ok;
}

// ============================================================ 运行时地址（集中定义在 rva_table.h）
using namespace w11rva;
static BYTE* g_base = nullptr;
static DWORD g_startMenuSize = 0;
static bool g_supportedVersion = false;
static bool MemReadable(void const* p, size_t n);

static std::wstring GetModuleVersionString(HMODULE hMod) {
    wchar_t path[1024];
    if (!hMod || !GetModuleFileNameW(hMod, path, 1024)) return L"";
    HMODULE ver = LoadLibraryW(L"version.dll");
    if (!ver) return L"";
    using FnSize = DWORD(WINAPI*)(LPCWSTR, LPDWORD);
    using FnInfo = BOOL(WINAPI*)(LPCWSTR, DWORD, DWORD, LPVOID);
    using FnQuery = BOOL(WINAPI*)(LPCVOID, LPCWSTR, LPVOID*, PUINT);
    auto fSize = (FnSize)GetProcAddress(ver, "GetFileVersionInfoSizeW");
    auto fInfo = (FnInfo)GetProcAddress(ver, "GetFileVersionInfoW");
    auto fQuery = (FnQuery)GetProcAddress(ver, "VerQueryValueW");
    std::wstring result;
    if (fSize && fInfo && fQuery) {
        DWORD dummy = 0;
        DWORD sz = fSize(path, &dummy);
        if (sz > 0 && sz < 1024 * 1024) {
            std::vector<BYTE> buf(sz);
            if (fInfo(path, 0, sz, buf.data())) {
                VS_FIXEDFILEINFO* fi = nullptr;
                UINT len = 0;
                if (fQuery(buf.data(), L"\\", (LPVOID*)&fi, &len) && fi && len >= sizeof(VS_FIXEDFILEINFO)) {
                    wchar_t v[64];
                    swprintf(v, 64, L"%u.%u.%u.%u",
                        (unsigned)HIWORD(fi->dwFileVersionMS), (unsigned)LOWORD(fi->dwFileVersionMS),
                        (unsigned)HIWORD(fi->dwFileVersionLS), (unsigned)LOWORD(fi->dwFileVersionLS));
                    result = v;
                }
            }
        }
    }
    FreeLibrary(ver);
    return result;
}

static DWORD QueryStartMenuModuleSizeOnce() {
    DWORD size = 0;
    HANDLE snap = CreateToolhelp32Snapshot(TH32CS_SNAPMODULE | TH32CS_SNAPMODULE32, GetCurrentProcessId());
    if (snap != INVALID_HANDLE_VALUE) {
        MODULEENTRY32W me{};
        me.dwSize = sizeof(me);
        if (Module32FirstW(snap, &me)) {
            do {
                if (_wcsicmp(me.szModule, L"StartMenu.dll") == 0) {
                    size = me.modBaseSize;
                    break;
                }
            } while (Module32NextW(snap, &me));
        }
        CloseHandle(snap);
    }
    if (size == 0 && g_base) {
        // During early injection the Toolhelp module snapshot can briefly report
        // SizeOfImage=0; fall back to the loader's module information.
        struct W11ModuleInfo { LPVOID base; DWORD size; LPVOID entry; };
        using GetModInfoFn = BOOL(WINAPI*)(HANDLE, HMODULE, W11ModuleInfo*, DWORD);
        HMODULE k32 = GetModuleHandleW(L"kernel32.dll");
        auto fn = k32 ? (GetModInfoFn)GetProcAddress(k32, "K32GetModuleInformation") : nullptr;
        if (fn) {
            W11ModuleInfo mi{};
            if (fn(GetCurrentProcess(), (HMODULE)g_base, &mi, sizeof(mi))) size = mi.size;
        }
    }
    return size;
}

static void ProbeStartMenuModuleInfo() {
    g_supportedVersion = false;
    g_startMenuSize = 0;
    if (!g_base) return;
    for (int attempt = 0; attempt < 20 && g_startMenuSize == 0; attempt++) {
        g_startMenuSize = QueryStartMenuModuleSizeOnce();
        if (g_startMenuSize > 0) break;
        Sleep(25);
    }
    std::wstring ver = GetModuleVersionString((HMODULE)g_base);
    g_supportedVersion = (ver.size() > 0 && ver == w11rva::kSupportedStartMenuVersion && g_startMenuSize > 0);
    Log(L"[init] StartMenu.dll version=%ls expected=%ls base=%p size=0x%X supported=%d",
        ver.empty() ? L"unknown" : ver.c_str(), w11rva::kSupportedStartMenuVersion, g_base, (unsigned)g_startMenuSize, g_supportedVersion ? 1 : 0);
}

static void* ReadGlobalPtr(DWORD rva) {
    if (!g_base || !g_supportedVersion) return nullptr;
    if (g_startMenuSize && rva + sizeof(void*) > g_startMenuSize) return nullptr;
    void* addr = g_base + rva;
    if (!MemReadable(addr, sizeof(void*))) return nullptr;
    return *(void**)addr;
}

using GetDisplayNameFn = int32_t(__stdcall*)(void* self, void** out);
using GetObjFn = int32_t(__stdcall*)(void* self, void** out);
using GetCatIdFn = int32_t(__stdcall*)(void* self, int32_t* out);
using CreateInstFn = int32_t(__stdcall*)(void* self, HSTRING name, void* resolver, void** out);
using CtxFn = void(__cdecl*)(void* self, void* senderPtr, void* argsPtr);

static GetDisplayNameFn g_getDisplayNameOrig = nullptr;
static GetDisplayNameFn g_getZoomedNameOrig = nullptr;
static GetCatIdFn g_getCategoryId = nullptr;
static GetObjFn g_getApps = nullptr;
static GetObjFn g_getCatGroups = nullptr;      // 指向原始实现（MinHook trampoline）
static GetObjFn g_getCatGroupsOrig = nullptr;  // Hook 后保存的原函数入口
static std::atomic<uint64_t> g_lastApplyMs{0};
static GetDisplayNameFn g_tileGetName = nullptr;
static GetDisplayNameFn g_suiteGetName = nullptr;
static CreateInstFn g_createInst = nullptr;
static void* g_createSelf = nullptr; // IAllAppsGroupViewModelFactory* (factory+8)
static void* g_groupFactoryObj = nullptr; // owned ref

static CtxFn g_ccCtxOrig = nullptr;
static CtxFn g_frameCtxOrig = nullptr;
static CtxFn g_allAppsCtxOrig = nullptr;
static CtxFn g_univTileCtxOrig = nullptr;
static CtxFn g_seeAllTappedOrig = nullptr;
static CtxFn g_applyTplOrig = nullptr;
// CategoryControl::OnCategoryOpened(void* self)（RVA 0x11DC6C）：原生展开分类（触发 CategoryOpened 事件）
using OnCategoryOpenedFn = void(__cdecl*)(void* self);
static OnCategoryOpenedFn g_onCategoryOpened = nullptr;

static bool SigCheck(DWORD rva, BYTE const* sig, size_t len) {
    if (!g_base || !sig || len == 0) return false;
    if (g_startMenuSize && (rva > g_startMenuSize || len > g_startMenuSize - rva)) return false;
    if (!MemReadable(g_base + rva, len)) return false;
    return memcmp(g_base + rva, sig, len) == 0;
}

// ============================================================ 共享状态
static std::atomic<HWND> g_coreHwnd{nullptr};
// 开始菜单是否处于展开状态（由 CoreWindow.VisibilityChanged 事件维护，比看前台窗口可靠）
static bool g_menuVisible = true;
static UINT g_runMsg = 0;
static std::function<void()> g_uiTask;
static std::mutex g_taskMu;
static std::mutex g_uiSeq;   // 串行化 UI 任务投递（worker 与卸载流程不能互相覆盖 g_uiTask）

// UI 线程数据（由 g_cfgMu 保护）
static std::map<void*, std::wstring> g_customPtrToKey;     // group abi -> custom key
static std::map<std::wstring, wf::IInspectable> g_customGroups; // custom key -> group object (root or hidden nested)
static void* g_lastCatGroupsVec = nullptr; // host rebuild detection for hidden/root custom groups
static std::map<std::wstring, void*> g_ccImplByKey; // key -> CategoryControl 实现对象 this（OnCategoryOpened 用）
static std::map<void*, void*> g_implByInner; // CategoryControl 内部 XAML 对象 -> 实现对象 this（由卡片元素反查）
// 配置真正改变了应用归属的分组（cat:N / custom:id）：只有这些卡片的槽位需要修正
static std::set<std::wstring> g_dirtyKeys;
static std::map<int, std::wstring> g_nativeNames;          // catId -> native display name
// AppRegistry 是应用名称/原生分类/身份/存在状态/顺序的唯一数据源；
// g_appVms 仅保存当前快照中 AppId -> WinRT VM 强引用，两者都由 g_cfgMu 保护。
static AppRegistry g_appRegistry;
static std::map<AppId, wf::IInspectable> g_appVms;
static wuxc::MenuFlyout g_activeMenu{nullptr};
static wf::IAsyncOperation<wuxc::ContentDialogResult> g_pendingDialogOp{nullptr};
static wuxc::ContentDialog g_currentDialog{nullptr};
static bool g_dialogHiding = false;
static std::atomic<bool> g_pickerBusy{false};    // 文件选择器打开中，失焦不算菜单收起
static wf::IAsyncOperation<wst::StorageFile> g_pendingPickOp{nullptr};
static std::wstring g_lastSummary;

// ============================================================ DLL 生命周期状态机
// 状态定义与纯决策函数见 runtime/lifecycle_core.h：
//   Unloaded -> Initializing -> Running -> Stopping -> Stopped
//                                     \-> Failed（可重试卸载；保留 worker 句柄与 Hook 状态）
// 规则：WorkerThread 未退出 / Hook 回调未结束前绝不 MH_Uninitialize、绝不丢弃线程句柄；
//       非 Unloaded/Stopped 状态拒绝重新初始化。
using DllState = w11life::State;
static std::atomic<int> g_state{ (int)DllState::Unloaded };
static std::atomic<int> g_hookActive{ 0 };
static HANDLE g_stopEvent = nullptr;
static HANDLE g_workerThread = nullptr;   // 受 g_lifeMu 保护；线程仍存活时绝不 CloseHandle
static DWORD g_workerThreadId = 0;
static std::mutex g_lifeMu;
static bool g_mhInitialized = false;
static bool g_windowEventsInstalled = false;
// Window/CoreWindow event tokens so a re-initialization in the same host does
// not leave old handlers attached (and therefore cannot register duplicates).
static wux::Window g_evWindow{nullptr};
static wuc::CoreWindow g_evCoreWindow{nullptr};
static winrt::event_token g_evWinActivated{};
static winrt::event_token g_evCoreVisibility{};
static winrt::event_token g_evCoreActivated{};
static bool g_evHasWinActivated = false;
static bool g_evHasCoreVisibility = false;
static bool g_evHasCoreActivated = false;

// 每个 Hook 入口都必须在最前面创建 HookCallScope：
//  - 先递增 g_hookActive，再检查状态，保证卸载等待期间不会有未计数的回调在跑；
//  - 状态不是 Running 时直接转发原始实现（trampoline 在 MH_Uninitialize 之前不会被释放）；
//  - 析构时递减 g_hookActive（覆盖原始调用返回后）。
struct HookCallScope {
    bool running = false;
    HookCallScope() {
        g_hookActive.fetch_add(1, std::memory_order_acq_rel);
        running = (g_state.load(std::memory_order_acquire) == (int)DllState::Running);
    }
    ~HookCallScope() { g_hookActive.fetch_sub(1, std::memory_order_acq_rel); }
    HookCallScope(HookCallScope const&) = delete;
    HookCallScope& operator=(HookCallScope const&) = delete;
};

// ============================================================ WinRT 辅助
template <typename T>
static T Borrow(void* abi) {
    T obj{nullptr};
    if (abi) {
        wf::IInspectable insp{nullptr};
        winrt::copy_from_abi(insp, abi);
        try { obj = insp.try_as<T>(); } catch (...) { LogUnknownException(__LINE__); }
    }
    return obj;
}
using w11platform::ClassOfAbi;
using w11platform::ClassOfObj;
using w11sm::IsTileClass;
static std::wstring TakeHStringRaw(void* raw) {
    HSTRING h = (HSTRING)raw;
    if (!h) return L"";
    UINT32 len = 0;
    const wchar_t* p = WindowsGetStringRawBuffer(h, &len);
    std::wstring s(p ? p : L"", len);
    WindowsDeleteString(h);
    return s;
}
static std::wstring GetGroupNativeName(void* groupAbi) {
    if (!g_getDisplayNameOrig || !groupAbi) return L"";
    void* raw = nullptr;
    if (g_getDisplayNameOrig(groupAbi, &raw) == 0 && raw) return TakeHStringRaw(raw);
    return L"";
}
static void* FindInterfacePtrForThunk(void* obj, void* thunkAddr) {
    if (!obj || !thunkAddr || !g_base) return nullptr;
    // cppwinrt 多接口实现对象：扫描对象头部的各接口子对象 vfptr，
    // 找到 vtable 中包含目标 produce thunk 的那个接口指针。
    for (int off = 0; off <= 0x100; off += 8) {
        void** vt = nullptr;
        __try { vt = *(void***)((BYTE*)obj + off); } __except (EXCEPTION_EXECUTE_HANDLER) { break; }
        if (!vt) continue;
        if ((BYTE*)vt < g_base || (BYTE*)vt >= g_base + 0x800000) continue;
        for (int i = 0; i < 20; i++) {
            if (vt[i] == thunkAddr) return (BYTE*)obj + off;
        }
    }
    return nullptr;
}
static std::wstring GetAppNameByClass(void* vmAbi, std::wstring const& cls) {
    if (!vmAbi) return L"";
    void* raw = nullptr;
    int32_t hr = -1;
    if (cls == L"StartMenu.AllAppsSuiteTileViewModel" && g_suiteGetName) {
        void* self = FindInterfacePtrForThunk(vmAbi, (void*)g_suiteGetName);
        if (self) hr = g_suiteGetName(self, &raw);
    } else if (g_tileGetName) {
        void* self = FindInterfacePtrForThunk(vmAbi, (void*)g_tileGetName);
        if (self) hr = g_tileGetName(self, &raw);
    }
    if (hr == 0 && raw) return TakeHStringRaw(raw);
    return L"";
}
static std::wstring GetAppName(wf::IInspectable const& vm) {
    if (!vm) return L"";
    return GetAppNameByClass(winrt::get_abi(vm), ClassOfObj(vm));
}
// ============================================================ Hook: get_DisplayName
static std::wstring GroupKeyOf(void* self) {
    if (!g_getCategoryId || !self) return L"";
    int32_t cat = -1;
    if (g_getCategoryId(self, &cat) == 0 && cat >= 0) return KeyForCat(cat);
    return L"";
}
static int32_t __stdcall GetDisplayName_Hook(void* self, void** out) {
    HookCallScope scope;
    if (!scope.running || !g_getDisplayNameOrig) {
        return g_getDisplayNameOrig ? g_getDisplayNameOrig(self, out) : (int32_t)0x80004005;
    }
    int32_t hr = g_getDisplayNameOrig(self, out);
    w11perf::Add("hook.displayName.calls", 1);
    w11perf::Scope hookScope("hook.displayName.extra");
    try {
        if (hr == 0 && out && *out) {
            std::wstring ov;
            bool has = false;
            {
                std::lock_guard<std::recursive_mutex> lk(g_cfgMu);
                auto it = g_customPtrToKey.find(self);
                if (it != g_customPtrToKey.end()) {
                    auto* c = FindCustomByKey(it->second);
                    if (c && !c->name.empty()) { ov = c->name; has = true; }
                } else {
                    auto rn = g_cfg.renames.find(GroupKeyOf(self));
                    if (rn != g_cfg.renames.end() && !rn->second.empty()) { ov = rn->second; has = true; }
                }
            }
            if (has) {
                HSTRING nh = nullptr;
                if (SUCCEEDED(WindowsCreateString(ov.c_str(), (UINT32)ov.size(), &nh))) {
                    WindowsDeleteString((HSTRING)*out);
                    *out = nh;
                }
            }
        }
    } catch (hresult_error const& e) {
        hookScope.fail();
        Log(L"[hook] get_DisplayName override failed 0x%08X", (unsigned)e.code().value);
    } catch (...) {
        hookScope.fail();
        Log(L"[hook] get_DisplayName override failed (unknown exception)");
    }
    return hr;
}
static int32_t __stdcall GetZoomedName_Hook(void* self, void** out) {
    HookCallScope scope;
    if (!scope.running || !g_getZoomedNameOrig) {
        return g_getZoomedNameOrig ? g_getZoomedNameOrig(self, out) : (int32_t)0x80004005;
    }
    int32_t hr = g_getZoomedNameOrig(self, out);
    w11perf::Add("hook.zoomedName.calls", 1);
    w11perf::Scope hookScope("hook.zoomedName.extra");
    try {
        if (hr == 0 && out && *out) {
            std::wstring ov;
            bool has = false;
            {
                std::lock_guard<std::recursive_mutex> lk(g_cfgMu);
                auto it = g_customPtrToKey.find(self);
                if (it != g_customPtrToKey.end()) {
                    auto* c = FindCustomByKey(it->second);
                    if (c && !c->name.empty()) { ov = c->name; has = true; }
                } else {
                    auto rn = g_cfg.renames.find(GroupKeyOf(self));
                    if (rn != g_cfg.renames.end() && !rn->second.empty()) { ov = rn->second; has = true; }
                }
            }
            if (has) {
                HSTRING nh = nullptr;
                if (SUCCEEDED(WindowsCreateString(ov.c_str(), (UINT32)ov.size(), &nh))) {
                    WindowsDeleteString((HSTRING)*out);
                    *out = nh;
                }
            }
        }
    } catch (hresult_error const& e) {
        hookScope.fail();
        Log(L"[hook] get_ZoomedOutDisplayName override failed 0x%08X", (unsigned)e.code().value);
    } catch (...) {
        hookScope.fail();
        Log(L"[hook] get_ZoomedOutDisplayName override failed (unknown exception)");
    }
    return hr;
}

// ============================================================ 数据引擎
// AppRegistry is the single source of truth for app identity, display name,
// native category, present state and order. g_appVms only maps current AppIds
// to WinRT VM strong references. All access requires g_cfgMu.

static AppEntry const* FindPresentAppByIdLocked(AppId id) {
    AppEntry const* e = g_appRegistry.FindById(id);
    return (e && e->present) ? e : nullptr;
}
static wf::IInspectable VmForAppIdLocked(AppId id) {
    auto it = g_appVms.find(id);
    return it == g_appVms.end() ? wf::IInspectable{nullptr} : it->second;
}
static void* VmAbiForAppIdLocked(AppId id) {
    auto it = g_appVms.find(id);
    if (it == g_appVms.end() || !it->second) return nullptr;
    return winrt::get_abi(it->second);
}
static AppId FindAppIdByVmAbiLocked(void* abi) {
    if (!abi) return 0;
    for (auto const& kv : g_appVms) {
        if (kv.second && winrt::get_abi(kv.second) == abi) return kv.first;
    }
    return 0;
}
// Apps that only appear in our custom groups (removed from their native group by
// SetGroupApps) still need a stable nativeCat fallback for "move back to native".
static int PreserveNativeCatLocked(uintptr_t vmKey, std::wstring const& name) {
    if (vmKey) {
        for (auto const& kv : g_appRegistry.All()) {
            if (kv.second.vmKey == vmKey) return kv.second.nativeCat;
        }
    }
    bool haveName = false;
    int nameCat = -1;
    for (auto const& kv : g_appRegistry.All()) {
        if (kv.second.name == name) {
            if (!haveName) { nameCat = kv.second.nativeCat; haveName = true; }
        }
    }
    return haveName ? nameCat : -1;
}
// Destination / group plan computation lives in the shared CategoryModel
// (model/category_model.cpp). Production only supplies Config + AppRegistry and
// consumes the pure result; no second membership state is kept here.
static std::vector<AppId> DesiredAppIdsForLocked(std::wstring const& key) {
    w11perf::Scope desiredScope("desired.card");
    w11perf::Add("desired.build.calls", 1);
    std::vector<NativeGroupSnapshot> natives;
    if (!IsCustomKey(key)) {
        int catId = CatIdFromKey(key);
        if (catId < 0) return {};
        natives.push_back(NativeGroupSnapshot{catId, std::wstring(), {}});
    }
    DesiredState ds = BuildDesiredState(g_cfg, g_appRegistry, natives);
    if (IsCustomKey(key)) {
        for (auto const& g : ds.customGroups) if (g.key == key) return g.appIds;
        return {};
    }
    for (auto const& g : ds.nativeGroups) if (g.key == key) return g.appIds;
    return {};
}
// Dialog display compatibility: unique display names in registry order.
static std::vector<std::wstring> PresentUniqueNamesLocked() {
    std::vector<std::wstring> names;
    std::set<std::wstring> seen;
    for (AppId id : g_appRegistry.PresentOrder()) {
        AppEntry const* e = FindPresentAppByIdLocked(id);
        if (!e) continue;
        if (seen.insert(e->name).second) names.push_back(e->name);
    }
    return names;
}
static void ReadGroupApps(void* groupAbi, std::vector<std::pair<AppId, void*>>& out) {
    w11perf::Scope readScope("group.read");
    out.clear();
    if (!g_getApps || !groupAbi) { readScope.fail(); return; }
    void* appsRaw = nullptr;
    if (g_getApps(groupAbi, &appsRaw) != 0 || !appsRaw) { readScope.fail(); return; }
    wf::IInspectable appsInsp{nullptr};
    winrt::attach_abi(appsInsp, appsRaw);
    auto vec = appsInsp.try_as<wfc::IVector<wf::IInspectable>>();
    if (!vec) { readScope.fail(); return; }
    uint32_t n = vec.Size();
    for (uint32_t i = 0; i < n; i++) {
        wf::IInspectable el = vec.GetAt(i);
        std::wstring cls = ClassOfObj(el);
        if (!IsTileClass(cls)) continue;
        std::wstring nm = GetAppNameByClass(winrt::get_abi(el), cls);
        if (nm.empty()) continue;
        void* abi = winrt::get_abi(el);
        out.emplace_back(FindAppIdByVmAbiLocked(abi), abi);
    }
}
static void SetGroupApps(void* groupAbi, std::vector<AppId> const& desired, bool keepFolders) {
    (void)keepFolders;
    w11perf::Scope setScope("group.set");
    uint64_t writeOps = 0;
    if (!g_getApps || !groupAbi) { setScope.fail(); return; }
    void* appsRaw = nullptr;
    if (g_getApps(groupAbi, &appsRaw) != 0 || !appsRaw) { setScope.fail(); return; }
    wf::IInspectable appsInsp{nullptr};
    winrt::attach_abi(appsInsp, appsRaw);
    auto vec = appsInsp.try_as<wfc::IVector<wf::IInspectable>>();
    if (!vec) { setScope.fail(); return; }

    // 当前分组项：普通应用磁贴映射为 AppId；套件/文件夹等非磁贴对象作为不透明嵌套项保留，
    // 并按原位置（与保留磁贴之间的间隔）合并，不再一律挪到最前。
    std::vector<w11card::SeqItem> curSeq;
    std::vector<wf::IInspectable> opaqueObjs;
    uint32_t nestedCount = 0;
    uint32_t n = vec.Size();
    for (uint32_t i = 0; i < n; i++) {
        wf::IInspectable el = vec.GetAt(i);
        if (!el) continue;
        std::wstring cls = ClassOfObj(el);
        if (IsTileClass(cls)) {
            AppId id = FindAppIdByVmAbiLocked(winrt::get_abi(el));
            if (id != 0) {
                w11card::SeqItem s;
                s.kind = w11card::SeqItem::Kind::Tile;
                s.appId = id;
                curSeq.push_back(s);
                continue;
            }
            // 未登记的磁贴对象：无法映射为 AppId，但也不应静默丢弃
        }
        w11card::SeqItem s;
        s.kind = w11card::SeqItem::Kind::Nested;
        s.opaqueId = (uint32_t)opaqueObjs.size();
        opaqueObjs.push_back(el);
        curSeq.push_back(s);
        nestedCount++;
    }
    std::vector<w11card::SeqItem> merged = w11card::MergeDesiredItems(curSeq, desired);
    std::vector<void*> wantAbis;
    std::vector<wf::IInspectable> wantObjs;
    uint32_t wantTiles = 0;
    uint32_t wantNested = 0;
    for (auto const& it : merged) {
        wf::IInspectable obj{nullptr};
        if (it.kind == w11card::SeqItem::Kind::Tile) {
            obj = VmForAppIdLocked(it.appId);
            if (obj) wantTiles++;
        } else if (it.opaqueId < opaqueObjs.size()) {
            obj = opaqueObjs[it.opaqueId];
            if (obj) wantNested++;
        }
        if (!obj) continue;
        void* a = winrt::get_abi(obj);
        bool dup = false;
        for (auto w : wantAbis) { if (w == a) { dup = true; break; } }
        if (dup) continue;
        wantAbis.push_back(a);
        wantObjs.push_back(obj);
    }
    // 增量同步：先删掉目标里没有的项（从尾往前），再逐位置补齐/替换。
    // 不能整体清空重建 —— 集合一旦瞬时为空，原生展开的分类视图会立刻收起，
    // 表现就是「在展开的分类里移动一个应用就被踢回卡片视图」。
    for (uint32_t i = vec.Size(); i > 0; i--) {
        void* a = winrt::get_abi(vec.GetAt(i - 1));
        bool keep = false;
        for (auto w : wantAbis) { if (w == a) { keep = true; break; } }
        if (!keep) { vec.RemoveAt(i - 1); writeOps++; }
    }
    for (uint32_t i = 0; i < (uint32_t)wantObjs.size(); i++) {
        if (i < vec.Size()) {
            if (winrt::get_abi(vec.GetAt(i)) == wantAbis[i]) continue;
            for (uint32_t j = vec.Size(); j > i; j--) {
                if (winrt::get_abi(vec.GetAt(j - 1)) == wantAbis[i]) { vec.RemoveAt(j - 1); writeOps++; break; }
            }
            vec.InsertAt(i, wantObjs[i]);
            writeOps++;
        } else {
            vec.Append(wantObjs[i]);
            writeOps++;
        }
    }
    while (vec.Size() > (uint32_t)wantObjs.size()) { vec.RemoveAt(vec.Size() - 1); writeOps++; }
    w11perf::Add("group.set.writeOps", writeOps);
    w11perf::Add("group.set.items", wantObjs.size());
    Log(L"[apply] group %p synced -> %d items (%u apps, %u nested) (diff)", groupAbi, (int)wantObjs.size(),
        wantTiles, wantNested);
}

static wf::IInspectable CreateGroup(std::wstring const& name, std::vector<AppId> const& appIds) {
    if (!g_createInst || !g_createSelf || !g_getApps) return nullptr;
    void* resolver = ReadGlobalPtr(RVA_GLOBAL_RESOLVER);
    if (!resolver) return nullptr;
    HSTRING hname = nullptr;
    if (FAILED(WindowsCreateString(name.c_str(), (UINT32)name.size(), &hname))) return nullptr;
    void* out = nullptr;
    int32_t hr = g_createInst(g_createSelf, hname, resolver, &out);
    WindowsDeleteString(hname);
    if (hr != 0 || !out) {
        Log(L"[apply] CreateInstance('%ls') hr=0x%08X out=%p", name.c_str(), (unsigned)hr, out);
        return nullptr;
    }
    wf::IInspectable group{nullptr};
    winrt::attach_abi(group, out);
    void* appsRaw = nullptr;
    if (g_getApps(out, &appsRaw) == 0 && appsRaw) {
        wf::IInspectable appsInsp{nullptr};
        winrt::attach_abi(appsInsp, appsRaw);
        auto appsVec = appsInsp.try_as<wfc::IVector<wf::IInspectable>>();
        if (appsVec) {
            for (AppId id : appIds) {
                wf::IInspectable vm = VmForAppIdLocked(id);
                if (vm) appsVec.Append(vm);
            }
        }
    }
    return group;
}
static bool VectorContainsAbi(wfc::IVector<wf::IInspectable> const& vec, void* abi) {
    uint32_t n = vec.Size();
    for (uint32_t i = 0; i < n; i++) {
        try { if (winrt::get_abi(vec.GetAt(i)) == abi) return true; } catch (...) { LogUnknownException(__LINE__); }
    }
    return false;
}
static void RemoveFromVector(wfc::IVector<wf::IInspectable> const& vec, void* abi) {
    for (uint32_t i = vec.Size(); i > 0; i--) {
        try { if (winrt::get_abi(vec.GetAt(i - 1)) == abi) vec.RemoveAt(i - 1); } catch (...) { LogUnknownException(__LINE__); }
    }
}

static void ApplyPass() {
    std::lock_guard<std::recursive_mutex> lk(g_cfgMu);
    w11perf::Scope applyScope("apply.total");
    if (!g_base || !g_getCatGroups || !g_getCategoryId || !g_getApps) {
        applyScope.fail();
        w11perf::Add("apply.incomplete", 1);
        Log(L"[apply] incomplete snapshot: required resolver missing");
        return;
    }
    void* allApps = ReadGlobalPtr(RVA_GLOBAL_ALLAPPS);
    if (!allApps) {
        applyScope.fail();
        w11perf::Add("apply.incomplete", 1);
        Log(L"[apply] incomplete snapshot: AllApps global pointer unavailable");
        return;
    }
    g_lastApplyMs.store(GetTickCount64());
    void* vecRaw = nullptr;
    if (g_getCatGroups(allApps, &vecRaw) != 0 || !vecRaw) {
        applyScope.fail();
        w11perf::Add("apply.incomplete", 1);
        Log(L"[apply] incomplete snapshot: CategorizedGroups read failed");
        return;
    }
    {
        static void* lastVec = nullptr;
        if (vecRaw != lastVec) { Log(L"[vec] CategorizedGroups %p -> %p", lastVec, vecRaw); lastVec = vecRaw; }
    }
    if (vecRaw != g_lastCatGroupsVec) {
        // Native host rebuilt CategorizedGroups: all custom group VMs must be recreated
        // so hidden nested groups never hold stale tile VMs.
        if (g_lastCatGroupsVec) {
            Log(L"[apply] CategorizedGroups vector changed; recreating custom groups (incl. hidden)");
            g_customPtrToKey.clear();
            g_customGroups.clear();
            g_ccImplByKey.clear();
            g_implByInner.clear();
        }
        g_lastCatGroupsVec = vecRaw;
    }
    wf::IInspectable vecInsp{nullptr};
    winrt::attach_abi(vecInsp, vecRaw);
    auto vec = vecInsp.try_as<wfc::IVector<wf::IInspectable>>();
    if (!vec) {
        applyScope.fail();
        w11perf::Add("apply.incomplete", 1);
        Log(L"[apply] incomplete snapshot: CategorizedGroups is not IVector<IInspectable>");
        return;
    }

    struct NativeSnap {
        void* abi = nullptr;
        int catId = -1;
        std::wstring name;
        std::vector<std::wstring> appNames; // logging signature
        std::vector<size_t> obsIndices;     // indices into snapshot.apps / obsVms
        std::vector<AppId> appIds;          // converted after registry update
    };
    AppSnapshot snapshot;
    std::vector<wf::IInspectable> obsVms;
    std::map<void*, size_t> obsByAbi;
    std::vector<NativeSnap> snaps;
    bool complete = true;
    std::wstring incompleteReason;

    {
    w11perf::Scope enumScope("apply.enum");
    try {
        // ---- 1. Native categories and their tiles ----
        uint32_t n = vec.Size();
        for (uint32_t i = 0; i < n && complete; i++) {
            wf::IInspectable el = vec.GetAt(i);
            if (!el) { complete = false; incompleteReason = L"null group element"; break; }
            void* abi = winrt::get_abi(el);
            if (!abi) { complete = false; incompleteReason = L"null group ABI"; break; }
            if (g_customPtrToKey.count(abi)) continue; // our own custom group, not native
            int32_t cat = -1;
            if (g_getCategoryId(abi, &cat) != 0 || cat < 0) {
                complete = false;
                incompleteReason = L"get_CategoryId failed for group abi";
                break;
            }
            NativeSnap s;
            s.abi = abi;
            s.catId = cat;
            s.name = GetGroupNativeName(abi);
            void* appsRaw = nullptr;
            if (g_getApps(abi, &appsRaw) != 0 || !appsRaw) {
                complete = false;
                incompleteReason = L"get_Apps failed for native category " + std::to_wstring(cat);
                break;
            }
            wf::IInspectable appsInsp{nullptr};
            winrt::attach_abi(appsInsp, appsRaw);
            auto appsVec = appsInsp.try_as<wfc::IVector<wf::IInspectable>>();
            if (!appsVec) {
                complete = false;
                incompleteReason = L"Apps is not IVector<IInspectable> for native category " + std::to_wstring(cat);
                break;
            }
            uint32_t m = appsVec.Size();
            uint32_t nestedCount = 0;
            for (uint32_t j = 0; j < m; j++) {
                wf::IInspectable app = appsVec.GetAt(j);
                if (!app) {
                    complete = false;
                    incompleteReason = L"null app element in native category " + std::to_wstring(cat);
                    break;
                }
                std::wstring cls = ClassOfObj(app);
                if (!IsTileClass(cls)) { nestedCount++; w11perf::Add("apply.nested_items", 1); continue; }
                void* vmAbi = winrt::get_abi(app);
                if (!vmAbi) {
                    complete = false;
                    incompleteReason = L"tile VM ABI missing in native category " + std::to_wstring(cat);
                    break;
                }
                std::wstring an = GetAppNameByClass(vmAbi, cls);
                if (an.empty()) {
                    complete = false;
                    incompleteReason = L"tile display name unreadable in native category " + std::to_wstring(cat) + L" class=" + cls;
                    break;
                }
                if (obsByAbi.count(vmAbi)) continue; // same VM already observed
                size_t idx = snapshot.apps.size();
                snapshot.apps.push_back(AppObservation{an, cat, (uintptr_t)vmAbi});
                obsVms.push_back(app);
                obsByAbi[vmAbi] = idx;
                s.appNames.push_back(an);
                s.obsIndices.push_back(idx);
            }
            if (!complete) break;
            {
                std::wstring sig = std::to_wstring(m) + L"/" + std::to_wstring(s.appNames.size()) + L"/" + std::to_wstring(nestedCount);
                static std::map<int, std::wstring> lastNativeCounts;
                if (lastNativeCounts[cat] != sig) {
                    lastNativeCounts[cat] = sig;
                    Log(L"[apply] native cat=%d '%ls' items=%u apps=%u nested=%u", cat, s.name.c_str(), m,
                        (unsigned)s.appNames.size(), nestedCount);
                }
            }
            snaps.push_back(std::move(s));
        }

        // ---- 2. Apps in our custom groups (moved out of native groups) ----
        // They are still live apps; observing their VMs keeps them present in the
        // registry and preserves their nativeCat fallback after several scans.
        for (auto const& kv : g_customGroups) {
            if (!complete) break;
            wf::IInspectable grp = kv.second;
            if (!grp) { complete = false; incompleteReason = L"custom group object missing"; break; }
            void* gAbi = winrt::get_abi(grp);
            void* appsRaw = nullptr;
            if (g_getApps(gAbi, &appsRaw) != 0 || !appsRaw) {
                complete = false;
                incompleteReason = L"get_Apps failed for custom group";
                break;
            }
            wf::IInspectable appsInsp{nullptr};
            winrt::attach_abi(appsInsp, appsRaw);
            auto appsVec = appsInsp.try_as<wfc::IVector<wf::IInspectable>>();
            if (!appsVec) {
                complete = false;
                incompleteReason = L"Apps is not IVector<IInspectable> for custom group";
                break;
            }
            uint32_t m = appsVec.Size();
            for (uint32_t j = 0; j < m; j++) {
                wf::IInspectable app = appsVec.GetAt(j);
                if (!app) { complete = false; incompleteReason = L"null app element in custom group"; break; }
                std::wstring cls = ClassOfObj(app);
                if (!IsTileClass(cls)) continue;
                void* vmAbi = winrt::get_abi(app);
                if (!vmAbi) { complete = false; incompleteReason = L"tile VM ABI missing in custom group"; break; }
                std::wstring an = GetAppNameByClass(vmAbi, cls);
                if (an.empty()) {
                    complete = false;
                    incompleteReason = L"tile display name unreadable in custom group class=" + cls;
                    break;
                }
                if (obsByAbi.count(vmAbi)) continue; // already observed in native category
                int preservedCat = PreserveNativeCatLocked((uintptr_t)vmAbi, an);
                snapshot.apps.push_back(AppObservation{an, preservedCat, (uintptr_t)vmAbi});
                obsVms.push_back(app);
                obsByAbi[vmAbi] = snapshot.apps.size() - 1;
            }
        }
    } catch (hresult_error const& e) {
        wchar_t buf[160];
        swprintf(buf, 160, L"hresult 0x%08X during app enumeration", (unsigned)e.code().value);
        complete = false;
        incompleteReason = buf;
    } catch (...) {
        complete = false;
        incompleteReason = L"unknown exception during app enumeration";
    }
    } // apply.enum

    if (!complete) {
        applyScope.fail();
        w11perf::Add("apply.incomplete", 1);
        Log(L"[apply] incomplete snapshot (%ls); registry/VM map unchanged, no absence counted", incompleteReason.c_str());
        return;
    }
    if (snaps.empty()) {
        applyScope.fail();
        w11perf::Add("apply.incomplete", 1);
        Log(L"[apply] incomplete snapshot: no confirmable native categories; registry/VM map unchanged");
        return;
    }
    if (snapshot.apps.empty()) {
        applyScope.fail();
        w11perf::Add("apply.incomplete", 1);
        Log(L"[apply] incomplete snapshot: zero observed apps in %d native categories; registry/VM map unchanged", (int)snaps.size());
        return;
    }

    // ---- 3. Update a trial registry copy; commit only after VM mapping validates ----
    // A rejected snapshot must not leave the registry updated without matching VMs,
    // because every category plan is derived from registry state.
    AppRegistry trial = g_appRegistry;
    std::set<AppId> knownBefore;
    size_t totalBefore = trial.All().size();
    for (auto const& kv : trial.All()) knownBefore.insert(kv.first);
    RegistryUpdate ru;
    {
        w11perf::Scope regScope("apply.registryUpdate");
        ru = trial.Update(snapshot);
    }
    if (ru.observationIds.size() != snapshot.apps.size() || ru.observationIds.size() != obsVms.size()) {
        applyScope.fail();
        w11perf::Add("apply.registryRejected", 1);
        Log(L"[apply] ERROR registry observationIds mismatch obs=%d apps=%d vms=%d; registry unchanged",
            (int)ru.observationIds.size(), (int)snapshot.apps.size(), (int)obsVms.size());
        return;
    }
    std::map<AppId, wf::IInspectable> newVms;
    bool mapOk = true;
    std::wstring mapErr;
    {
        w11perf::Scope mapScope("apply.mapValidate");
        for (size_t i = 0; i < ru.observationIds.size(); i++) {
            AppId id = ru.observationIds[i];
            if (id == 0) { mapOk = false; mapErr = L"observation AppId is 0"; break; }
            AppEntry const* te = trial.FindById(id);
            if (!te || !te->present) { mapOk = false; mapErr = L"observation AppId has no present entry"; break; }
            if (newVms.find(id) != newVms.end()) { mapOk = false; mapErr = L"duplicate AppId for two observations"; break; }
            if (!obsVms[i]) { mapOk = false; mapErr = L"observation VM is null"; break; }
            if ((uintptr_t)winrt::get_abi(obsVms[i]) != snapshot.apps[i].vmKey) {
                mapOk = false;
                mapErr = L"observation VM ABI does not match vmKey";
                break;
            }
            newVms.emplace(id, obsVms[i]);
        }
        if (!mapOk) mapScope.fail();
    }
    if (!mapOk) {
        applyScope.fail();
        w11perf::Add("apply.registryRejected", 1);
        Log(L"[apply] ERROR registry AppId->VM mapping invalid (%ls); registry/VM map unchanged", mapErr.c_str());
        return;
    }

    // Diagnostic events only: renames/prunes are logged, never applied to config.
    // Config migration/pruning is not part of the stage-3 production call chain.
    if (ru.anyChange) {
        size_t addedCount = 0;
        for (AppId id : ru.observationIds) if (!knownBefore.count(id)) addedCount++;
        Log(L"[registry] snapshot apps=%d live=%d added=%d pruned=%d renamed=%d totalBefore=%d totalNow=%d",
            (int)snapshot.apps.size(), (int)ru.liveOrder.size(), (int)addedCount, (int)ru.removedNames.size(),
            (int)ru.renamed.size(), (int)totalBefore, (int)trial.All().size());
        for (auto const& rn : ru.renamed) {
            Log(L"[registry] rename event (diagnostic only): '%ls' -> '%ls'", rn.first.c_str(), rn.second.c_str());
        }
        for (auto const& rm : ru.removedNames) {
            Log(L"[registry] pruned event (diagnostic only): '%ls'", rm.c_str());
        }
    }

    // Commit registry + VM map together; then convert observation indices to AppIds.
    g_appRegistry = trial;
    g_appVms.swap(newVms);
    for (auto& s : snaps) {
        s.appIds.clear();
        for (size_t idx : s.obsIndices) s.appIds.push_back(ru.observationIds[idx]);
    }
    for (auto const& s : snaps) if (!s.name.empty()) g_nativeNames[s.catId] = s.name;

    {
        static std::wstring lastSig;
        std::wstring sig;
        for (auto& s : snaps) {
            sig += L" |" + std::to_wstring(s.catId) + L":" + s.name + L"=";
            for (size_t k = 0; k < s.appNames.size() && k < 6; k++) sig += s.appNames[k] + L",";
            sig += L"(n=" + std::to_wstring(s.appNames.size()) + L")";
        }
        if (sig != lastSig) {
            lastSig = sig;
            Log(L"[scan]%ls", sig.c_str());
        }
    }

    // ---- 4. CategoryModel: single pure desired-state computation ----
    std::vector<NativeGroupSnapshot> nativeSnaps;
    nativeSnaps.reserve(snaps.size());
    for (auto const& s : snaps) nativeSnaps.push_back(NativeGroupSnapshot{s.catId, s.name, s.appIds});
    DesiredState desiredState;
    {
        w11perf::Scope desiredScope("desired.apply");
        w11perf::Add("desired.build.calls", 1);
        desiredState = BuildDesiredState(g_cfg, g_appRegistry, nativeSnaps);
    }
    {
        static std::wstring lastPlanSig;
        std::wstring psig = L"n=" + std::to_wstring(desiredState.nativeGroups.size()) + L" c=" +
                            std::to_wstring(desiredState.customGroups.size()) + L" dirty=" +
                            std::to_wstring(desiredState.dirtyKeys.size()) + L" nativeChanges=" +
                            (desiredState.nativeChanges ? L"1" : L"0");
        if (psig != lastPlanSig) { lastPlanSig = psig; Log(L"[plan] %ls", psig.c_str()); }
    }
    // Groups whose card ItemsSource must be owned by this DLL.
    g_dirtyKeys = desiredState.dirtyKeys;

    // 1) Fix native group app lists (plan order parallels nativeSnaps order).
    {
        w11perf::Scope nativeScope("apply.syncNative");
        for (size_t si = 0; si < snaps.size(); si++) {
            auto& s = snaps[si];
            GroupPlan const* plan = nullptr;
            std::wstring wantKey = KeyForCat(s.catId);
            for (auto const& g : desiredState.nativeGroups) { if (g.key == wantKey) { plan = &g; break; } }
            if (!plan) { Log(L"[apply] plan missing for native cat=%d; group left untouched", s.catId); continue; }
            if (!AppListsEqual(s.appIds, plan->appIds)) {
                w11perf::Add("native.changed", 1);
                Log(L"[apply] native cat=%d '%ls' apps %d -> %d", s.catId, s.name.c_str(), (int)s.appIds.size(), (int)plan->appIds.size());
                SetGroupApps(s.abi, plan->appIds, true);
            } else {
                w11perf::Add("native.unchanged", 1);
            }
        }
    }

    // 2) Remove deleted custom groups (nested nodes are kept hidden for app VM observation).
    for (auto it = g_customGroups.begin(); it != g_customGroups.end();) {
        if (FindCustomNode(g_cfg, it->first) == nullptr) {
            void* abi = winrt::get_abi(it->second);
            RemoveFromVector(vec, abi);
            g_customPtrToKey.erase(abi);
            g_ccImplByKey.erase(it->first);
            w11ui::ForgetCardSyncKey(it->first);
            w11perf::Add("custom.deleted", 1);
            Log(L"[apply] removed custom group %ls", it->first.c_str());
            it = g_customGroups.erase(it);
        } else {
            ++it;
        }
    }

    // 3) Ensure a native group exists for every custom node (root nodes visible in
    //    CategorizedGroups, nested nodes kept as hidden app-VM containers) and match plan.
    {
    w11perf::Scope customScope("apply.syncCustom");
    for (size_t ci = 0; ci < g_cfg.customs.size(); ci++) {
        std::wstring key = CustomKey(g_cfg.customs[ci].id);
        bool isRoot = g_cfg.customs[ci].parent.empty();
        GroupPlan const* plan = nullptr;
        if (ci < desiredState.customGroups.size() && desiredState.customGroups[ci].key == key) plan = &desiredState.customGroups[ci];
        else { for (auto const& g : desiredState.customGroups) { if (g.key == key) { plan = &g; break; } } }
        if (!plan) { Log(L"[apply] plan missing for custom '%ls'; group left untouched", key.c_str()); continue; }
        std::wstring const& groupName = plan->name;
        std::vector<AppId> const& desired = plan->appIds;
        auto it = g_customGroups.find(key);
        bool needCreate = false;
        if (it != g_customGroups.end()) {
            void* abi = winrt::get_abi(it->second);
            bool inVec = VectorContainsAbi(vec, abi);
            if (inVec && !isRoot) {
                // Became a nested category: keep the VM for app observation, remove its root card.
                RemoveFromVector(vec, abi);
                g_ccImplByKey.erase(key);
                w11ui::ForgetCardSyncKey(key);
                Log(L"[apply] hid nested custom group '%ls' key=%ls", groupName.c_str(), key.c_str());
            } else if (inVec && isRoot) {
                // already visible
            } else if (!inVec && isRoot) {
                // Root group missing from vector (host rebuild or promotion from nested): recreate it.
                Log(L"[apply] root custom group '%ls' not visible, recreating", groupName.c_str());
                g_customPtrToKey.erase(abi);
                g_ccImplByKey.erase(key);
                w11ui::ForgetCardSyncKey(key);
                g_customGroups.erase(it);
                it = g_customGroups.end();
                needCreate = true;
            }
        }
        if (needCreate || it == g_customGroups.end()) {
            wf::IInspectable grp = CreateGroup(groupName, desired);
            if (!grp) { customScope.fail(); continue; }
            void* abi = winrt::get_abi(grp);
            if (isRoot) vec.Append(grp);
            g_customGroups[key] = grp;
            g_customPtrToKey[abi] = key;
            w11perf::Add("custom.created", 1);
            Log(L"[apply] created %ls custom group '%ls' key=%ls apps=%d abi=%p", isRoot ? L"visible" : L"hidden",
                groupName.c_str(), key.c_str(), (int)desired.size(), abi);
        } else {
            void* abi = winrt::get_abi(it->second);
            std::vector<std::pair<AppId, void*>> cur;
            ReadGroupApps(abi, cur);
            bool same = cur.size() == desired.size();
            if (same) {
                for (size_t k = 0; k < cur.size(); k++) {
                    if (cur[k].first != desired[k]) { same = false; break; }
                    void* want = VmAbiForAppIdLocked(desired[k]);
                    if (cur[k].second != want) { same = false; break; }
                }
            }
            if (!same) {
                w11perf::Add("custom.updated", 1);
                Log(L"[apply] refresh custom group '%ls' -> %d apps", groupName.c_str(), (int)desired.size());
                SetGroupApps(abi, desired, false);
            } else {
                w11perf::Add("custom.unchanged", 1);
            }
        }
    }
    } // apply.syncCustom
    w11perf::Gauge("registry.present", (double)g_appRegistry.PresentCount());
    w11perf::Gauge("registry.total", (double)g_appRegistry.All().size());
    w11perf::Gauge("appVms.size", (double)g_appVms.size());
    w11perf::Gauge("groups.custom", (double)g_customGroups.size());
    w11perf::Gauge("dirty.keys", (double)g_dirtyKeys.size());
    w11perf::Gauge("apply.last.categories", (double)snaps.size());
    w11perf::Gauge("apply.last.apps", (double)snapshot.apps.size());
    w11perf::Gauge("apply.last.desiredGroups", (double)(desiredState.nativeGroups.size() + desiredState.customGroups.size()));
}

// ============================================================ 视觉层（卡片标签 / 自定义图标徽标）
static std::wstring CurrentDisplayNameFor(std::wstring const& key) {
    std::lock_guard<std::recursive_mutex> lk(g_cfgMu);
    std::wstring fallback = key;
    int cat = CatIdFromKey(key);
    auto itn = g_nativeNames.find(cat);
    if (itn != g_nativeNames.end()) fallback = itn->second;
    return DisplayNameForGroup(g_cfg, key, fallback);
}
static bool UpdateBadge(wux::FrameworkElement badge, std::wstring const& iconPath, std::wstring const& iconGlyph) {
    std::wstring sig;
    if (!iconPath.empty()) sig = L"p|" + iconPath + L"|" + ImageFileSignature(iconPath);
    else if (!iconGlyph.empty()) sig = L"g|" + iconGlyph;
    std::wstring cur;
    try {
        auto t = badge.Tag();
        if (t) { cur = winrt::unbox_value<hstring>(t).c_str(); }
    } catch (...) { LogUnknownException(__LINE__); }
    if (cur == sig) return badge.Visibility() == wux::Visibility::Visible;
    wux::UIElement child{nullptr};
    if (!iconPath.empty()) {
        auto src = GetImageSource(iconPath);
        if (src) {
            wuxc::Image img;
            img.Source(src);
            img.Width(16);
            img.Height(16);
            img.Stretch(wuxm::Stretch::Uniform);
            img.HorizontalAlignment(wux::HorizontalAlignment::Center);
            img.VerticalAlignment(wux::VerticalAlignment::Center);
            child = img;
        }
    }
    if (!child && !iconGlyph.empty()) {
        wuxc::FontIcon fi;
        fi.FontFamily(wuxm::FontFamily(L"Segoe Fluent Icons"));
        fi.Glyph(iconGlyph);
        fi.FontSize(12);
        fi.Foreground(wuxm::SolidColorBrush(wui::ColorHelper::FromArgb(255, 255, 255, 255)));
        fi.HorizontalAlignment(wux::HorizontalAlignment::Center);
        fi.VerticalAlignment(wux::VerticalAlignment::Center);
        child = fi;
    }
    if (auto border = badge.try_as<wuxc::Border>()) {
        try { border.Child(child); } catch (...) { LogUnknownException(__LINE__); }
    }
    try { badge.Tag(box_value(hstring(sig))); } catch (...) { LogUnknownException(__LINE__); }
    return child != nullptr;
}

// 卡片 ItemsSource 是 StartMenu 自己算出来的「预览槽位」：
//   最多 4 个槽位；应用多于槽位时，末位是一个嵌套的 IObservableVector<IAllAppsItemViewModel>，
//   原生模板把它渲染成「多余应用堆叠」小方块；带套件（文件夹）的分类还会混入 SuiteTile。
// 旧实现无条件重建为「前 4 个磁贴」，把堆叠与套件一起抹掉；而原生约 90s 会就地重建分组，
// 重建瞬间会露出原生内容 → 磁贴闪动。
// 现在的策略：
//   1) 配置没有改动该分组的归属时，完全不碰 ItemsSource，原生视觉原样保留；
//   2) 改动过的分组才逐个补齐槽位，并且始终复用原生「堆叠」集合对象（自建集合模板不认）；
//   3) Hook 原生 UpdateCategoryGroupsAsync 的协程 Resume，在重建返回后的同一 UI 工作项里
//      立刻补回改动，渲染前已恢复，因此不再出现可见闪动。
static std::vector<AppId> DesiredAppIdsFor(std::wstring const& key) {
    return DesiredAppIdsForLocked(key);
}

// Collects the card-sync data snapshot under g_cfgMu; layout/WinRT work is done by
// ui/category_card_sync.cpp.
static w11ui::CardSyncSnapshot CollectCardSyncSnapshot(std::wstring const& key) {
    w11ui::CardSyncSnapshot snap;
    w11perf::Scope snapScope("card.snapshot");
    std::lock_guard<std::recursive_mutex> lk(g_cfgMu);
    if (g_dirtyKeys.count(key) == 0) {
        w11perf::Add("card.snapshot.notDirty", 1);
        return snap;
    }
    snap.dirty = true;
    w11perf::Add("card.snapshot.dirty", 1);
    std::vector<AppId> wantIds = DesiredAppIdsFor(key);
    w11perf::Add("card.snapshot.desiredItems", wantIds.size());
    for (AppId id : wantIds) {
        wf::IInspectable vm = VmForAppIdLocked(id);
        if (vm) {
            snap.desiredVms[id] = vm;
            snap.desiredIds.push_back(id);
        }
    }
    w11perf::Add("card.snapshot.appVms", g_appVms.size());
    for (auto const& kv : g_appVms) {
        if (kv.second) snap.abiToId[winrt::get_abi(kv.second)] = kv.first;
    }
    return snap;
}

// Weak reference used by the card tree cache. Never keeps XAML elements alive;
// if an element is gone (or does not support IWeakReferenceSource) the cache
// is treated as a miss and the regular visual-tree lookup runs.
struct WeakUiRef {
    winrt::com_ptr<winrt::impl::IWeakReference> ref;
    bool Set(wf::IInspectable const& obj) {
        ref = nullptr;
        if (!obj) return false;
        try {
            winrt::com_ptr<winrt::impl::IWeakReferenceSource> src;
            if (FAILED(winrt::get_unknown(obj)->QueryInterface(
                    winrt::guid_of<winrt::impl::IWeakReferenceSource>(), src.put_void()))) {
                return false;
            }
            return SUCCEEDED(src->GetWeakReference(ref.put()));
        } catch (...) {
            ref = nullptr;
            return false;
        }
    }
    template <typename T>
    T Get() const {
        if (!ref) return nullptr;
        void* p = nullptr;
        if (FAILED(ref->Resolve(winrt::guid_of<T>(), &p)) || !p) return nullptr;
        T out{nullptr};
        winrt::attach_abi(out, p);
        return out;
    }
};

struct CardTreeCacheEntry {
    WeakUiRef card;
    WeakUiRef label;
    WeakUiRef badge;
    WeakUiRef rootGrid;
};

// UI-thread cache of card label/badge/root-grid elements, keyed by category key.
// Entries hold only weak references; validity is checked every tick against the
// current CategoryControl identity, element attachment and text/visibility.
static std::map<std::wstring, CardTreeCacheEntry> g_cardTreeCache;

static bool IsAttachedTo(wux::DependencyObject node, wux::DependencyObject ancestor) {
    if (!node || !ancestor) return false;
    void* target = winrt::get_abi(ancestor);
    wux::DependencyObject cur = node;
    for (int d = 0; d < 32 && cur; d++) {
        if (winrt::get_abi(cur) == target) return true;
        try { cur = wuxm::VisualTreeHelper::GetParent(cur); } catch (...) { return false; }
    }
    return false;
}

static void UpdateCard(wux::DependencyObject cardDo) {
    w11perf::Scope cardScope("updateCard");
    auto fe = cardDo.try_as<wux::FrameworkElement>();
    if (!fe) { w11perf::Add("updateCard.skip.noFe", 1); return; }
    auto dc = fe.DataContext();
    if (!dc || ClassOfObj(dc) != L"StartMenu.AllAppsGroupViewModel") { w11perf::Add("updateCard.skip.nonGroup", 1); return; }
    void* abi = winrt::get_abi(dc);
    std::wstring key;
    bool isCustom = false;
    std::wstring wantName;
    std::wstring iconPath, iconGlyph;
    {
        std::lock_guard<std::recursive_mutex> lk(g_cfgMu);
        auto it = g_customPtrToKey.find(abi);
        if (it != g_customPtrToKey.end()) {
            key = it->second;
            isCustom = true;
        } else {
            int32_t cat = -1;
            if (!g_getCategoryId || g_getCategoryId(abi, &cat) != 0 || cat < 0) { w11perf::Add("updateCard.skip.noCategory", 1); return; }
            key = KeyForCat(cat);
        }
        if (isCustom) {
            if (!FindCustomByKey(key)) { w11perf::Add("updateCard.skip.missingCustom", 1); return; }
            wantName = DisplayNameForGroup(g_cfg, key, L"");
        } else {
            std::wstring fallback;
            int cat = CatIdFromKey(key);
            auto itn = g_nativeNames.find(cat);
            if (itn != g_nativeNames.end()) fallback = itn->second;
            else fallback = GetGroupNativeName(abi);
            wantName = DisplayNameForGroup(g_cfg, key, fallback);
        }
        auto iti = g_cfg.icons.find(key);
        if (iti != g_cfg.icons.end()) { iconPath = iti->second.first; iconGlyph = iti->second.second; }
    }
    if (auto ic = cardDo.try_as<wuxc::ItemsControl>()) {
        try { w11ui::SyncCardItems(ic, key, CollectCardSyncSnapshot); } catch (hresult_error const& e) { Log(L"[card] sync tiles failed 0x%08X", (unsigned)e.code().value); } catch (...) { LogUnknownException(__LINE__); }
    }
    bool wantBadge = !iconPath.empty() || !iconGlyph.empty();
    wuxc::TextBlock label{nullptr};
    wux::FrameworkElement badge{nullptr};
    wuxc::Grid rootGrid{nullptr};
    bool treeResolved = false;
    auto cacheIt = g_cardTreeCache.find(key);
    if (cacheIt != g_cardTreeCache.end()) {
        auto cachedCard = cacheIt->second.card.Get<wux::DependencyObject>();
        if (cachedCard && winrt::get_abi(cachedCard) == winrt::get_abi(cardDo)) {
            auto cachedLabel = cacheIt->second.label.Get<wuxc::TextBlock>();
            auto cachedRoot = cacheIt->second.rootGrid.Get<wuxc::Grid>();
            auto cachedBadge = cacheIt->second.badge.Get<wux::FrameworkElement>();
            bool labelOk = cachedLabel && IsAttachedTo(cachedLabel, cardDo);
            bool rootOk = cachedRoot && IsAttachedTo(cachedRoot, cardDo);
            bool badgeOk = cachedBadge && IsAttachedTo(cachedBadge, cardDo);
            if (labelOk && rootOk) {
                label = cachedLabel;
                rootGrid = cachedRoot;
                if (badgeOk) badge = cachedBadge;
                else cacheIt->second.badge.ref = nullptr;
                treeResolved = true;
                w11perf::Add("updateCard.treeCacheHit", 1);
            } else {
                w11perf::Add("updateCard.treeCacheInvalid", 1);
                g_cardTreeCache.erase(cacheIt);
            }
        } else {
            w11perf::Add("updateCard.treeCacheInvalid", 1);
            g_cardTreeCache.erase(cacheIt);
        }
    }
    if (!treeResolved) {
        // 直接子节点 RootGrid
        int n = 0;
        try { n = wuxm::VisualTreeHelper::GetChildrenCount(cardDo); } catch (...) { LogUnknownException(__LINE__); }
        for (int i = 0; i < n; i++) {
            wux::DependencyObject ch{nullptr};
            try { ch = wuxm::VisualTreeHelper::GetChild(cardDo, i); } catch (...) { LogUnknownException(__LINE__); }
            if (!ch) continue;
            auto g = ch.try_as<wuxc::Grid>();
            if (!g) continue;
            auto gfe = ch.try_as<wux::FrameworkElement>();
            if (gfe && gfe.Name() == L"RootGrid") { rootGrid = g; break; }
        }
        if (!rootGrid) { w11perf::Add("updateCard.skip.noRootGrid", 1); Log(L"[card] key=%ls rootGrid missing", key.c_str()); return; }
        // 查找标签 TextBlock 与已有徽标
        {
            w11perf::Scope treeScope("updateCard.tree");
            w11perf::Add("updateCard.treeCacheMiss", 1);
            std::vector<wux::DependencyObject> stack;
            int rc = 0;
            try { rc = wuxm::VisualTreeHelper::GetChildrenCount(rootGrid); } catch (...) { LogUnknownException(__LINE__); }
            for (int i = 0; i < rc; i++) {
                try { auto ch = wuxm::VisualTreeHelper::GetChild(rootGrid, i); if (ch) stack.push_back(ch); } catch (...) { LogUnknownException(__LINE__); }
            }
            int visited = 0;
            while (!stack.empty() && visited < 300) {
                auto node = stack.back();
                stack.pop_back();
                visited++;
                if (auto tb = node.try_as<wuxc::TextBlock>()) {
                    auto tbfe = node.try_as<wux::FrameworkElement>();
                    if (tbfe && tbfe.Name() == L"SeeAllButtonLabelTextblock") label = tb;
                } else if (auto nodeFe = node.try_as<wux::FrameworkElement>()) {
                    if (nodeFe.Name() == L"W11CatIconBadge") badge = nodeFe;
                }
                int cn = 0;
                try { cn = wuxm::VisualTreeHelper::GetChildrenCount(node); } catch (...) { LogUnknownException(__LINE__); }
                for (int i = cn - 1; i >= 0; i--) {
                    try { auto ch = wuxm::VisualTreeHelper::GetChild(node, i); if (ch) stack.push_back(ch); } catch (...) { LogUnknownException(__LINE__); }
                }
            }
            w11perf::Add("updateCard.treeVisited", visited);
        }
        if (label) {
            CardTreeCacheEntry entry;
            bool ok = entry.card.Set(cardDo) && entry.rootGrid.Set(rootGrid) && entry.label.Set(label);
            if (ok) {
                if (badge) entry.badge.Set(badge);
                g_cardTreeCache[key] = std::move(entry);
            } else {
                w11perf::Add("updateCard.treeCacheUnsupported", 1);
                g_cardTreeCache.erase(key);
            }
        } else {
            g_cardTreeCache.erase(key);
        }
    }
    if (label && !wantName.empty()) {
        try { if (label.Text() != wantName) label.Text(wantName); } catch (...) { LogUnknownException(__LINE__); }
    }
    if (!wantBadge) {
        if (badge) {
            try { if (badge.Visibility() != wux::Visibility::Collapsed) badge.Visibility(wux::Visibility::Collapsed); } catch (...) { LogUnknownException(__LINE__); }
        }
        return;
    }
    if (!badge) {
        wuxc::Border b;
        b.Name(L"W11CatIconBadge");
        b.Width(22);
        b.Height(22);
        b.CornerRadius(wux::CornerRadius{11, 11, 11, 11});
        b.HorizontalAlignment(wux::HorizontalAlignment::Right);
        b.VerticalAlignment(wux::VerticalAlignment::Bottom);
        b.Margin(wux::Thickness{0, 0, 8, 5});
        b.IsHitTestVisible(false);
        b.Background(wuxm::SolidColorBrush(wui::ColorHelper::FromArgb(0xCC, 0x33, 0x33, 0x33)));
        try { wuxc::Grid::SetRow(b, 0); wuxc::Grid::SetRowSpan(b, 1); } catch (...) { LogUnknownException(__LINE__); }
        try { wuxc::Canvas::SetZIndex(b, 100); } catch (...) { LogUnknownException(__LINE__); }
        try { rootGrid.Children().Append(b); Log(L"[card] badge appended key=%ls", key.c_str()); } catch (hresult_error const& e) { Log(L"[card] badge append failed 0x%08X", (unsigned)e.code().value); } catch (...) { Log(L"[card] badge append failed (unknown)"); }
        badge = b;
        auto itC = g_cardTreeCache.find(key);
        if (itC != g_cardTreeCache.end()) {
            auto cachedCard = itC->second.card.Get<wux::DependencyObject>();
            if (cachedCard && winrt::get_abi(cachedCard) == winrt::get_abi(cardDo)) itC->second.badge.Set(b);
        }
    }
    bool ok = UpdateBadge(badge, iconPath, iconGlyph);
    wux::Visibility wantVis = ok ? wux::Visibility::Visible : wux::Visibility::Collapsed;
    try { if (badge.Visibility() != wantVis) badge.Visibility(wantVis); } catch (...) { LogUnknownException(__LINE__); }
}

static void VisualPass() {
    auto w = wux::Window::Current();
    if (!w) return;
    auto content = w.Content();
    if (!content) return;
    w11perf::Scope visualScope("visual.total");
    std::vector<wux::DependencyObject> stack;
    stack.push_back(content);
    int visited = 0;
    while (!stack.empty() && visited < 3000) {
        auto node = stack.back();
        stack.pop_back();
        visited++;
        std::wstring cls = ClassOfObj(node);
        if (cls == L"StartMenu.CategoryControl") {
            w11perf::Add("visual.cards", 1);
            try { UpdateCard(node); } catch (hresult_error const& e) { Log(L"[vis] UpdateCard hresult 0x%08X", (unsigned)e.code().value); } catch (...) { LogUnknownException(__LINE__); }
            continue; // 不深入卡片内部
        }
        int n = 0;
        try { n = wuxm::VisualTreeHelper::GetChildrenCount(node); } catch (...) { LogUnknownException(__LINE__); }
        for (int i = n - 1; i >= 0; i--) {
            try { auto ch = wuxm::VisualTreeHelper::GetChild(node, i); if (ch) stack.push_back(ch); } catch (...) { LogUnknownException(__LINE__); }
        }
    }
    w11perf::Add("visual.visited", visited);
}

// ============================================================ 配置变更操作（UI 线程）
static std::wstring NewCustomId() {
    static int counter = 0;
    SYSTEMTIME st;
    GetLocalTime(&st);
    wchar_t buf[64];
    swprintf(buf, 64, L"c%04d%02d%02d%02d%02d%02d%02d%02d", st.wYear, st.wMonth, st.wDay, st.wHour, st.wMinute, st.wSecond, st.wMilliseconds, counter++);
    return buf;
}
static void CommitChange() {
    {
        std::lock_guard<std::recursive_mutex> lk(g_cfgMu);
        SaveConfigLocked();
    }
    ApplyPass();
    VisualPass();
}
static void AddAppToCategory(std::wstring const& app, std::wstring const& targetKey) {
    std::lock_guard<std::recursive_mutex> lk(g_cfgMu);
    ConfigAddAppToCategory(g_cfg, g_appRegistry, app, targetKey);
    Log(L"[cfg] AddApp '%ls' -> %ls", app.c_str(), targetKey.c_str());
    SaveConfigLocked();
}
static void RemoveAppFromCategory(std::wstring const& app, std::wstring const& key) {
    std::lock_guard<std::recursive_mutex> lk(g_cfgMu);
    ConfigRemoveAppFromCategory(g_cfg, app, key);
    Log(L"[cfg] RemoveApp '%ls' from %ls", app.c_str(), key.c_str());
    SaveConfigLocked();
}
static void ApplyRename(std::wstring const& key, std::wstring const& newName) {
    std::lock_guard<std::recursive_mutex> lk(g_cfgMu);
    if (IsCustomCategoryKey(key)) {
        CategoryTreeResult r = RenameCustomCategoryNode(g_cfg, key, newName);
        if (!r.ok) { Log(L"[cfg] Rename %ls rejected: %ls", key.c_str(), r.error.c_str()); return; }
    } else {
        g_cfg.renames[key] = newName;
    }
    Log(L"[cfg] Rename %ls -> '%ls'", key.c_str(), newName.c_str());
    SaveConfigLocked();
}
static void ApplyIcon(std::wstring const& key, std::wstring const& path, std::wstring const& glyph) {
    std::lock_guard<std::recursive_mutex> lk(g_cfgMu);
    std::wstring safePath;
    if (!path.empty()) {
        safePath = SafeLocalPath(path, 1024);
        if (safePath.empty()) Log(L"[cfg] rejected unsafe icon path for key=%ls", key.c_str());
    }
    std::wstring g = glyph.size() <= 16 ? glyph : std::wstring();
    if (safePath.empty() && g.empty()) g_cfg.icons.erase(key);
    else g_cfg.icons[key] = {safePath, g};
    Log(L"[cfg] Icon %ls hasPath=%d hasGlyph=%d", key.c_str(), safePath.empty() ? 0 : 1, g.empty() ? 0 : 1);
    SaveConfigLocked();
}
static std::wstring UniqueSiblingNameLocked(std::wstring const& parent, std::wstring const& base) {
    std::wstring candidate = base;
    for (int suffix = 2;; suffix++) {
        bool dup = false;
        for (auto const& c : g_cfg.customs) {
            if (c.parent == parent && c.name == candidate) { dup = true; break; }
        }
        if (!dup) return candidate;
        candidate = base + L" " + std::to_wstring(suffix);
    }
}
static std::wstring NewUniqueCustomIdLocked() {
    for (int i = 0; i < 100; i++) {
        std::wstring id = NewCustomId();
        if (FindCustomNode(g_cfg, CustomKey(id)) == nullptr) return id;
    }
    return L"";
}
static bool ApplyTreeMutationLocked(std::function<CategoryTreeResult(Config&)> const& fn, CategoryTreeResult& out) {
    Config backup = g_cfg;
    out = fn(g_cfg);
    if (!out.ok) return false;
    if (!SaveConfigLocked()) {
        g_cfg = backup;
        out.ok = false;
        out.error = L"配置保存失败（只读或磁盘错误）";
        return false;
    }
    return true;
}
static std::wstring CreateCustomCategory(std::wstring const& name, std::wstring const& parent) {
    std::lock_guard<std::recursive_mutex> lk(g_cfgMu);
    std::wstring id = NewUniqueCustomIdLocked();
    if (id.empty()) { Log(L"[cfg] CreateCustom failed: no free id"); return L""; }
    CategoryTreeResult r;
    bool ok = ApplyTreeMutationLocked([&](Config& cfg) {
        return CreateCustomCategoryNode(cfg, id, name, parent);
    }, r);
    if (!ok) { Log(L"[cfg] CreateCustom '%ls' under '%ls' failed: %ls", name.c_str(), parent.c_str(), r.error.c_str()); return L""; }
    Log(L"[cfg] CreateCustom '%ls' id=%ls parent=%ls", name.c_str(), id.c_str(), parent.c_str());
    return CustomKey(id);
}
static bool DeleteCustomCategory(std::wstring const& key, bool recursive) {
    std::lock_guard<std::recursive_mutex> lk(g_cfgMu);
    CategoryTreeResult r;
    bool ok = ApplyTreeMutationLocked([&](Config& cfg) {
        return DeleteCustomCategoryNode(cfg, key, recursive);
    }, r);
    if (!ok) { Log(L"[cfg] DeleteCustom %ls failed: %ls", key.c_str(), r.error.c_str()); return false; }
    Log(L"[cfg] DeleteCustom %ls recursive=%d %ls", key.c_str(), recursive ? 1 : 0, r.detail.c_str());
    return true;
}
static std::vector<CategoryTarget> ListCategoryTargetsLocked(bool includeRoot) {
    std::vector<std::wstring> nativeKeys;
    for (auto const& kv : g_nativeNames) nativeKeys.push_back(KeyForCat(kv.first));
    return ListCategoryTargets(g_cfg, nativeKeys, g_nativeNames, includeRoot);
}
static std::vector<std::pair<std::wstring, std::wstring>> ListCategories() {
    std::lock_guard<std::recursive_mutex> lk(g_cfgMu);
    std::vector<std::pair<std::wstring, std::wstring>> out;
    for (auto const& t : ListCategoryTargetsLocked(false)) out.emplace_back(t.key, t.label);
    return out;
}
static std::vector<std::wstring> CurrentOrderedMemberNamesLocked(std::wstring const& key) {
    std::vector<std::wstring> names;
    std::set<std::wstring> seen;
    auto addName = [&](std::wstring const& nm) {
        if (nm.empty() || !seen.insert(nm).second) return;
        if (EffectiveDestByName(g_cfg, g_appRegistry, nm) != key) return;
        names.push_back(nm);
    };
    auto oit = g_cfg.appOrder.find(key);
    if (oit != g_cfg.appOrder.end()) for (auto const& nm : oit->second) addName(nm);
    if (auto const* node = FindCustomNode(g_cfg, key)) {
        for (auto const& nm : node->apps) addName(nm);
    }
    for (auto const& nm : PresentUniqueNamesLocked()) addName(nm);
    return names;
}

// ============================================================ 对话框（原生 ContentDialog）
static bool ConstrainSmokeLayer();
static bool g_smokeApplied = false;
static void PostUi(std::function<void()> fn);
static void HideCurrentDialog(const wchar_t* why);
// 当前前台窗口是否仍属于开始菜单（本进程，或 Win 键打开时接管前台的搜索宿主 SearchHost.exe）
static bool IsStartMenuForeground() {
    HWND fg = GetForegroundWindow();
    if (!fg) return true; // 过渡瞬间取不到前台：先不误判
    DWORD pid = 0;
    GetWindowThreadProcessId(fg, &pid);
    if (pid == GetCurrentProcessId()) return true;
    bool isSearch = false;
    HANDLE h = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, FALSE, pid);
    if (h) {
        wchar_t buf[MAX_PATH]{};
        DWORD sz = MAX_PATH;
        if (QueryFullProcessImageNameW(h, 0, buf, &sz)) {
            std::wstring p = buf;
            size_t pos = p.find_last_of(L"\\/");
            if (pos != std::wstring::npos) p = p.substr(pos + 1);
            if (_wcsicmp(p.c_str(), L"SearchHost.exe") == 0) isSearch = true;
        }
        CloseHandle(h);
    }
    return isSearch;
}
// 对话框打开期间每 30ms 在 UI 线程上检查一次前台窗口（DispatcherTimer，避免跨线程调用 WinRT）。
// 用户点桌面/别的窗口 → 前台立刻不再是开始菜单（比开始菜单隐藏事件早 ~140ms）→ 立即 Hide 对话框，
// 这样对话框的关闭淡出与开始菜单的下沉动画并行，不再"等菜单消失完才消失"。
static wux::DispatcherTimer g_dlgFgTimer{nullptr};
static void EnsureDialogFgTimer() {
    if (g_dlgFgTimer) return;
    auto timer = wux::DispatcherTimer();
    timer.Interval(std::chrono::milliseconds(30));
    timer.Tick([](wf::IInspectable const&, wf::IInspectable const&) {
        if (g_state.load(std::memory_order_acquire) != (int)DllState::Running) {
            try { if (g_dlgFgTimer) g_dlgFgTimer.Stop(); } catch (hresult_error const& e) { Log(L"[dlg] timer stop hresult 0x%08X", (unsigned)e.code().value); } catch (...) { Log(L"[dlg] timer stop failed (unknown exception)"); }
            g_dlgFgTimer = nullptr;
            return;
        }
        if (!g_pendingDialogOp || !g_currentDialog || g_dialogHiding) return;
        if (g_pickerBusy.load()) return;
        if (!IsStartMenuForeground()) HideCurrentDialog(L"foreground left start menu");
    });
    g_dlgFgTimer = timer;
}
static void HideCurrentDialog(const wchar_t* why) {
    if (!g_pendingDialogOp || !g_currentDialog) {
        Log(L"[dlg] hide skipped (%ls) pending=%d dialog=%d", why, g_pendingDialogOp ? 1 : 0, g_currentDialog ? 1 : 0);
        return;
    }
    if (g_dialogHiding) return; // 已在隐藏中（多个事件会先后到达）
    g_dialogHiding = true;
    Log(L"[dlg] hiding dialog (%ls)", why);
    try { g_currentDialog.Hide(); } catch (hresult_error const& e) { Log(L"[dlg] Hide failed 0x%08X", (unsigned)e.code().value); } catch (...) { LogUnknownException(__LINE__); }
}
static void ShowDialog(wuxc::ContentDialog dlg, std::function<void(wuxc::ContentDialogResult)> onDone) {
    if (g_pendingDialogOp) { Log(L"[dlg] another dialog is open, skip"); return; }
    try {
        auto op = dlg.ShowAsync();
        g_pendingDialogOp = op;
        g_currentDialog = dlg;
        g_dialogHiding = false;
        g_smokeApplied = false;
        try { EnsureDialogFgTimer(); if (g_dlgFgTimer) g_dlgFgTimer.Start(); } catch (...) { LogUnknownException(__LINE__); }
        // 灰罩弹层若已随 ShowAsync 创建，立刻收缩到开始菜单面板（避免露一下整窗方形的灰罩）；
        // 若还没创建，由 Loaded 回调和 Tick 里继续重试。
        try { if (ConstrainSmokeLayer()) g_smokeApplied = true; } catch (...) { LogUnknownException(__LINE__); }
        try {
            dlg.Loaded([](wf::IInspectable const&, wux::RoutedEventArgs const&) {
                try { if (!g_smokeApplied && ConstrainSmokeLayer()) g_smokeApplied = true; } catch (...) { LogUnknownException(__LINE__); }
            });
        } catch (...) { LogUnknownException(__LINE__); }
        op.Completed([dlg, onDone](wf::IAsyncOperation<wuxc::ContentDialogResult> const& o, wf::AsyncStatus const&) {
            wuxc::ContentDialogResult r = wuxc::ContentDialogResult::None;
            try { r = o.GetResults(); } catch (...) { LogUnknownException(__LINE__); }
            g_pendingDialogOp = nullptr;
            if (g_currentDialog == dlg) g_currentDialog = nullptr;
            g_dialogHiding = false;
            g_smokeApplied = false;
            try { if (g_dlgFgTimer) g_dlgFgTimer.Stop(); } catch (...) { LogUnknownException(__LINE__); }
            Log(L"[dlg] closed result=%d", (int)r);
            try { onDone(r); } catch (hresult_error const& e) { Log(L"[dlg] onDone hresult 0x%08X", (unsigned)e.code().value); } catch (...) { LogUnknownException(__LINE__); }
        });
    } catch (hresult_error const& e) {
        Log(L"[dlg] ShowAsync failed 0x%08X %ls", (unsigned)e.code().value, e.message().c_str());
    }
}
// 窗口级事件（只装一次）：观察 XAML 窗口激活 / CoreWindow 可见性变化，
// 用于在开始菜单收起（下沉动画）时把原生 ContentDialog 一起 Hide 掉
static void InstallWindowEventsOnce() {
    if (g_windowEventsInstalled) return;
    if (g_state.load(std::memory_order_acquire) != (int)DllState::Running) return;
    try {
        auto w = wux::Window::Current();
        if (!w) return;
        try {
            auto tok = w.Activated([](wf::IInspectable const&, wuc::WindowActivatedEventArgs const& a) {
                Log(L"[win] XamlWindow.Activated state=%d", (int)a.WindowActivationState());
                // 窗口失活：如果前台已经不是开始菜单（点了桌面/其它窗口）→ 立刻 Hide 对话框。
                // 若是切到 SearchHost（开始菜单仍开着）不算收起，不能误关。
                if (a.WindowActivationState() == wuc::CoreWindowActivationState::Deactivated && !g_pickerBusy.load() && !IsStartMenuForeground()) {
                    HideCurrentDialog(L"window deactivated");
                }
            });
            g_evWindow = w;
            g_evWinActivated = tok;
            g_evHasWinActivated = true;
        } catch (...) { LogUnknownException(__LINE__); }
        try {
            auto cw = w.CoreWindow();
            if (cw) {
                auto vtok = cw.VisibilityChanged([](wuc::CoreWindow const&, wuc::VisibilityChangedEventArgs const& a) {
                    g_menuVisible = a.Visible();
                    Log(L"[win] CoreWindow.VisibilityChanged visible=%d", a.Visible() ? 1 : 0);
                    if (!a.Visible()) HideCurrentDialog(L"corewindow hidden");
                });
                g_evCoreWindow = cw;
                g_evCoreVisibility = vtok;
                g_evHasCoreVisibility = true;
                auto atok = cw.Activated([](wuc::CoreWindow const&, wuc::WindowActivatedEventArgs const& a) {
                    Log(L"[win] CoreWindow.Activated state=%d", (int)a.WindowActivationState());
                    if (a.WindowActivationState() == wuc::CoreWindowActivationState::Deactivated && !g_pickerBusy.load() && !IsStartMenuForeground()) {
                        HideCurrentDialog(L"corewindow deactivated");
                    }
                });
                g_evCoreActivated = atok;
                g_evHasCoreActivated = true;
            }
        } catch (...) { LogUnknownException(__LINE__); }
        {
            HWND fg0 = GetForegroundWindow();
            DWORD p0 = 0;
            if (fg0) GetWindowThreadProcessId(fg0, &p0);
            g_menuVisible = (p0 == GetCurrentProcessId());
        }
        g_windowEventsInstalled = true;
        Log(L"[win] window events installed");
    } catch (hresult_error const& e) {
        Log(L"[win] install events hresult 0x%08X", (unsigned)e.code().value);
    } catch (...) { LogUnknownException(__LINE__); }
}

static void RevokeWindowEventsOnThread() {
    if (!g_windowEventsInstalled && !g_evWindow && !g_evCoreWindow) return;
    if (g_evWindow && g_evHasWinActivated) {
        try { g_evWindow.Activated(g_evWinActivated); } catch (hresult_error const& e) { Log(L"[win] revoke XamlWindow.Activated hresult 0x%08X", (unsigned)e.code().value); } catch (...) { LogUnknownException(__LINE__); }
    }
    if (g_evCoreWindow) {
        if (g_evHasCoreVisibility) {
            try { g_evCoreWindow.VisibilityChanged(g_evCoreVisibility); } catch (hresult_error const& e) { Log(L"[win] revoke CoreWindow.VisibilityChanged hresult 0x%08X", (unsigned)e.code().value); } catch (...) { LogUnknownException(__LINE__); }
        }
        if (g_evHasCoreActivated) {
            try { g_evCoreWindow.Activated(g_evCoreActivated); } catch (hresult_error const& e) { Log(L"[win] revoke CoreWindow.Activated hresult 0x%08X", (unsigned)e.code().value); } catch (...) { LogUnknownException(__LINE__); }
        }
    }
    g_evWindow = nullptr;
    g_evCoreWindow = nullptr;
    g_evWinActivated = {};
    g_evCoreVisibility = {};
    g_evCoreActivated = {};
    g_evHasWinActivated = false;
    g_evHasCoreVisibility = false;
    g_evHasCoreActivated = false;
    g_windowEventsInstalled = false;
    Log(L"[win] window events revoked");
}
static wuxc::StackPanel MakePanel() {
    wuxc::StackPanel p;
    p.Spacing(8);
    return p;
}
static wuxc::TextBlock MakeHint(std::wstring const& text) {
    wuxc::TextBlock tb;
    tb.Text(text);
    tb.TextWrapping(wux::TextWrapping::Wrap);
    tb.Opacity(0.8);
    return tb;
}
static void PickImageFile(std::function<void(std::wstring const&)> onPicked) {
    try {
        wsp::FileOpenPicker picker;
        picker.SuggestedStartLocation(wsp::PickerLocationId::PicturesLibrary);
        picker.FileTypeFilter().Append(L".png");
        picker.FileTypeFilter().Append(L".jpg");
        picker.FileTypeFilter().Append(L".jpeg");
        picker.FileTypeFilter().Append(L".ico");
        picker.FileTypeFilter().Append(L".bmp");
        HWND hwnd = g_coreHwnd.load();
        if (hwnd) {
            auto init = picker.as<IInitializeWithWindow>();
            init->Initialize(hwnd);
        }
        auto op = picker.PickSingleFileAsync();
        if (!op) return;
        g_pendingPickOp = op;
        g_pickerBusy = true;
        op.Completed([onPicked](wf::IAsyncOperation<wst::StorageFile> const& o, wf::AsyncStatus const&) {
            std::wstring path;
            try { auto f = o.GetResults(); if (f) path = f.Path().c_str(); } catch (...) { LogUnknownException(__LINE__); }
            g_pendingPickOp = nullptr;
            g_pickerBusy = false;
            if (!path.empty()) { try { onPicked(path); } catch (...) { LogUnknownException(__LINE__); } }
        });
    } catch (hresult_error const& e) {
        Log(L"[picker] failed 0x%08X %ls", (unsigned)e.code().value, e.message().c_str());
    }
}

static void ShowRenameDialog(std::wstring key) {
    std::wstring cur = CurrentDisplayNameFor(key);
    wuxc::TextBox tb;
    tb.Text(cur);
    auto panel = MakePanel();
    panel.Children().Append(MakeHint(L"输入新的分类名称："));
    panel.Children().Append(tb);
    wuxc::ContentDialog dlg;
    dlg.Title(box_value(hstring(L"重命名分类")));
    dlg.Content(panel);
    dlg.PrimaryButtonText(L"保存");
    dlg.CloseButtonText(L"取消");
    dlg.DefaultButton(wuxc::ContentDialogButton::Primary);
    ShowDialog(dlg, [tb, key](wuxc::ContentDialogResult r) {
        if (r != wuxc::ContentDialogResult::Primary) return;
        std::wstring nn = tb.Text().c_str();
        TrimW(nn);
        if (nn.empty()) return;
        {
            std::lock_guard<std::recursive_mutex> lk(g_cfgMu);
            ApplyRename(key, nn);
        }
        CommitChange();
    });
}

static void ShowIconDialog(std::wstring key) {
    std::wstring curPath, curGlyph;
    {
        std::lock_guard<std::recursive_mutex> lk(g_cfgMu);
        auto it = g_cfg.icons.find(key);
        if (it != g_cfg.icons.end()) { curPath = it->second.first; curGlyph = it->second.second; }
    }
    static wchar_t const* kGlyphLabels[] = {L"无", L"★ 星标", L"⚑ 旗标", L"♥ 收藏", L"⚙ 齿轮", L"☰ 列表", L"⚡ 闪电"};
    static wchar_t const* kGlyphCodes[] = {L"", L"\uE734", L"\uE7C1", L"\uEB51", L"\uE713", L"\uE8FD", L"\uE945"};
    constexpr int kGlyphCount = 7;

    auto panel = MakePanel();
    panel.Children().Append(MakeHint(L"图标图片路径（PNG / JPG / ICO / BMP），留空表示不使用图片："));
    wuxc::TextBox tbPath;
    tbPath.Text(curPath);
    panel.Children().Append(tbPath);
    wuxc::Button btnBrowse;
    btnBrowse.Content(box_value(hstring(L"浏览选择图片…")));
    panel.Children().Append(btnBrowse);
    panel.Children().Append(MakeHint(L"或选择内置符号："));
    wuxc::ComboBox cb;
    int sel = 0;
    for (int i = 0; i < kGlyphCount; i++) {
        cb.Items().Append(box_value(hstring(kGlyphLabels[i])));
        if (!curGlyph.empty() && curGlyph == kGlyphCodes[i]) sel = i;
    }
    cb.SelectedIndex(sel);
    panel.Children().Append(cb);
    wuxc::ContentDialog dlg;
    dlg.Title(box_value(hstring(L"自定义分类图标")));
    dlg.Content(panel);
    dlg.PrimaryButtonText(L"保存");
    dlg.CloseButtonText(L"取消");
    dlg.DefaultButton(wuxc::ContentDialogButton::Primary);

    // 浏览按钮：选择文件后更新 tbPath（共享同一 TextBox 对象）
    btnBrowse.Click([tbPath](wf::IInspectable const&, wux::RoutedEventArgs const&) {
        PickImageFile([tbPath](std::wstring const& path) {
            try { tbPath.Text(path); } catch (...) { LogUnknownException(__LINE__); }
        });
    });

    ShowDialog(dlg, [tbPath, cb, key](wuxc::ContentDialogResult r) {
        if (r != wuxc::ContentDialogResult::Primary) return;
        std::wstring path = tbPath.Text().c_str();
        TrimW(path);
        int idx = cb.SelectedIndex();
        std::wstring glyph;
        if (idx >= 0 && idx < kGlyphCount) glyph = kGlyphCodes[idx];
        {
            std::lock_guard<std::recursive_mutex> lk(g_cfgMu);
            ApplyIcon(key, path, glyph);
        }
        CommitChange();
    });
}

static void ShowAddAppsDialog(std::wstring key) {
    std::vector<std::wstring> candidates;
    {
        std::lock_guard<std::recursive_mutex> lk(g_cfgMu);
        for (auto const& n : PresentUniqueNamesLocked()) {
            if (EffectiveDestByName(g_cfg, g_appRegistry, n) != key) candidates.push_back(n);
        }
    }
    std::sort(candidates.begin(), candidates.end());
    if (candidates.empty()) {
        wuxc::ContentDialog info;
        info.Title(box_value(hstring(L"添加应用")));
        info.Content(MakeHint(L"没有可添加的应用（所有应用都已在此分类中）。"));
        info.CloseButtonText(L"关闭");
        ShowDialog(info, [](wuxc::ContentDialogResult) {});
        return;
    }
    auto panel = MakePanel();
    panel.Children().Append(MakeHint(L"勾选要添加到该分类的应用："));
    std::vector<std::pair<std::wstring, wuxc::CheckBox>> items;
    auto sp = MakePanel();
    sp.Spacing(2);
    for (auto const& n : candidates) {
        wuxc::CheckBox cb;
        cb.Content(box_value(hstring(n)));
        cb.IsChecked(false);
        sp.Children().Append(cb);
        items.emplace_back(n, cb);
    }
    wuxc::ScrollViewer sv;
    sv.MaxHeight(340);
    sv.VerticalScrollBarVisibility(wuxc::ScrollBarVisibility::Auto);
    sv.Content(sp);
    panel.Children().Append(sv);
    wuxc::ContentDialog dlg;
    dlg.Title(box_value(hstring(L"添加应用")));
    dlg.Content(panel);
    dlg.PrimaryButtonText(L"添加");
    dlg.CloseButtonText(L"取消");
    dlg.DefaultButton(wuxc::ContentDialogButton::Primary);
    ShowDialog(dlg, [items, key](wuxc::ContentDialogResult r) {
        if (r != wuxc::ContentDialogResult::Primary) return;
        {
            std::lock_guard<std::recursive_mutex> lk(g_cfgMu);
            for (auto const& it : items) {
                bool checked = false;
                try { auto v = it.second.IsChecked(); checked = v && v.Value(); } catch (...) { LogUnknownException(__LINE__); }
                if (checked) AddAppToCategory(it.first, key);
            }
        }
        CommitChange();
    });
}

static void ShowRemoveAppsDialog(std::wstring key) {
    std::vector<std::wstring> members;
    {
        std::lock_guard<std::recursive_mutex> lk(g_cfgMu);
        for (auto const& n : PresentUniqueNamesLocked()) if (EffectiveDestByName(g_cfg, g_appRegistry, n) == key) members.push_back(n);
    }
    std::sort(members.begin(), members.end());
    if (members.empty()) {
        wuxc::ContentDialog info;
        info.Title(box_value(hstring(L"移除应用")));
        info.Content(MakeHint(L"该分类中当前没有应用。"));
        info.CloseButtonText(L"关闭");
        ShowDialog(info, [](wuxc::ContentDialogResult) {});
        return;
    }
    auto panel = MakePanel();
    panel.Children().Append(MakeHint(L"勾选要从该分类移除的应用："));
    std::vector<std::pair<std::wstring, wuxc::CheckBox>> items;
    auto sp = MakePanel();
    sp.Spacing(2);
    for (auto const& n : members) {
        wuxc::CheckBox cb;
        cb.Content(box_value(hstring(n)));
        cb.IsChecked(false);
        sp.Children().Append(cb);
        items.emplace_back(n, cb);
    }
    wuxc::ScrollViewer sv;
    sv.MaxHeight(340);
    sv.VerticalScrollBarVisibility(wuxc::ScrollBarVisibility::Auto);
    sv.Content(sp);
    panel.Children().Append(sv);
    wuxc::ContentDialog dlg;
    dlg.Title(box_value(hstring(L"移除应用")));
    dlg.Content(panel);
    dlg.PrimaryButtonText(L"移除");
    dlg.CloseButtonText(L"取消");
    dlg.DefaultButton(wuxc::ContentDialogButton::Primary);
    ShowDialog(dlg, [items, key](wuxc::ContentDialogResult r) {
        if (r != wuxc::ContentDialogResult::Primary) return;
        {
            std::lock_guard<std::recursive_mutex> lk(g_cfgMu);
            for (auto const& it : items) {
                bool checked = false;
                try { auto v = it.second.IsChecked(); checked = v && v.Value(); } catch (...) { LogUnknownException(__LINE__); }
                if (checked) RemoveAppFromCategory(it.first, key);
            }
        }
        CommitChange();
    });
}

static void ShowNewCategoryDialog() {
    auto panel = MakePanel();
    panel.Children().Append(MakeHint(L"输入新的根级分类名称（分类内创建子分类请使用卡片右键的「管理此分类…」）："));
    wuxc::TextBox tb;
    // 灰色占位文字：不真正预填文字，用户直接输入即可覆盖；不输入直接点「创建」则沿用该名字
    tb.PlaceholderText(L"我的分类");
    panel.Children().Append(tb);
    wuxc::ContentDialog dlg;
    dlg.Title(box_value(hstring(L"新建根级自定义分类")));
    dlg.Content(panel);
    dlg.PrimaryButtonText(L"创建");
    dlg.CloseButtonText(L"取消");
    dlg.DefaultButton(wuxc::ContentDialogButton::Primary);
    ShowDialog(dlg, [tb](wuxc::ContentDialogResult r) {
        if (r != wuxc::ContentDialogResult::Primary) return;
        std::wstring nn = tb.Text().c_str();
        TrimW(nn);
        if (nn.empty()) nn = L"我的分类";
        {
            std::lock_guard<std::recursive_mutex> lk(g_cfgMu);
            nn = UniqueSiblingNameLocked(L"", nn);
        }
        if (CreateCustomCategory(nn, L"").empty()) return;
        CommitChange();
    });
}

static void ShowDeleteDialog(std::wstring key) {
    if (!IsCustomCategoryKey(key)) return;
    std::wstring name = CurrentDisplayNameFor(key);
    size_t childCount = 0;
    size_t appCount = 0;
    {
        std::lock_guard<std::recursive_mutex> lk(g_cfgMu);
        for (auto const& c : g_cfg.customs) if (c.parent == key) childCount++;
        appCount = CurrentOrderedMemberNamesLocked(key).size();
    }
    auto panel = MakePanel();
    panel.Children().Append(MakeHint(L"删除自定义分类「" + name + L"」（子分类 " + std::to_wstring(childCount) +
        L" 个，直接应用 " + std::to_wstring(appCount) + L" 个）。\n默认：子分类提升到上一级，直接应用移动到上一级（父级是根目录时恢复到系统原分类）。"));
    wuxc::CheckBox chk;
    chk.Content(box_value(hstring(L"递归删除整个子树（所有子分类一并删除；其中的应用恢复到系统原分类）")));
    chk.IsChecked(false);
    panel.Children().Append(chk);
    wuxc::ContentDialog dlg;
    dlg.Title(box_value(hstring(L"删除分类")));
    dlg.Content(panel);
    dlg.PrimaryButtonText(L"删除");
    dlg.CloseButtonText(L"取消");
    dlg.DefaultButton(wuxc::ContentDialogButton::Close);
    ShowDialog(dlg, [key, chk](wuxc::ContentDialogResult r) {
        if (r != wuxc::ContentDialogResult::Primary) return;
        bool recursive = false;
        try { auto v = chk.IsChecked(); recursive = v && v.Value(); } catch (...) { LogUnknownException(__LINE__); }
        if (!DeleteCustomCategory(key, recursive)) return;
        CommitChange();
    });
}

// ============================================================ 分类管理面板（嵌套树导航 / 子分类 / 应用管理）
struct CategoryBrowserState {
    wuxc::StackPanel panel{nullptr};
    std::wstring current;
    std::wstring flash;
    bool confirmDelete = false;
    bool pendingRecursive = false;
};
struct BrowserChildInfo {
    std::wstring key;
    std::wstring name;
    size_t children = 0;
    size_t apps = 0;
    bool isNative = false;
};
struct BrowserSnapshot {
    std::wstring current;
    std::wstring name;
    std::wstring parentKey;
    bool isCustom = false;
    bool isNative = false;
    std::vector<std::wstring> pathLabels;
    std::vector<BrowserChildInfo> children;
    std::vector<std::wstring> apps;
    std::vector<std::wstring> candidates;
    std::vector<std::pair<std::wstring, std::wstring>> moveTargets;
    std::vector<std::pair<std::wstring, std::wstring>> parentTargets;
    std::wstring iconPath;
    std::wstring iconGlyph;
};
static void RenderCategoryBrowser(std::shared_ptr<CategoryBrowserState> st);

static BrowserSnapshot BuildCategoryBrowserSnapshot(std::wstring const& requested) {
    BrowserSnapshot s;
    std::lock_guard<std::recursive_mutex> lk(g_cfgMu);
    std::wstring key = requested;
    if (!key.empty() && !IsValidGroupTarget(g_cfg, key)) key.clear();
    s.current = key;
    s.name = key.empty() ? L"全部" : CategoryDisplayName(g_cfg, key, g_nativeNames);
    s.isCustom = IsCustomCategoryKey(key) && FindCustomNode(g_cfg, key) != nullptr;
    s.isNative = (!key.empty() && key.rfind(L"cat:", 0) == 0);
    if (s.isCustom) s.parentKey = FindCustomNode(g_cfg, key)->parent;
    if (!key.empty()) s.pathLabels = CategoryPathLabels(g_cfg, key, g_nativeNames);
    auto icit = g_cfg.icons.find(key);
    if (icit != g_cfg.icons.end()) { s.iconPath = icit->second.first; s.iconGlyph = icit->second.second; }
    std::vector<std::wstring> nativeKeys;
    for (auto const& kv : g_nativeNames) nativeKeys.push_back(KeyForCat(kv.first));
    auto present = PresentUniqueNamesLocked();
    std::map<std::wstring, size_t> appCountByKey;
    for (auto const& nm : present) {
        std::wstring d = EffectiveDestByName(g_cfg, g_appRegistry, nm);
        if (!d.empty()) appCountByKey[d]++;
    }
    std::vector<std::wstring> childKeys = ChildCategoryKeys(g_cfg, key, nativeKeys);
    for (auto const& ck : childKeys) {
        BrowserChildInfo ci;
        ci.key = ck;
        ci.name = CategoryDisplayName(g_cfg, ck, g_nativeNames);
        ci.isNative = (ck.rfind(L"cat:", 0) == 0);
        for (auto const& c : g_cfg.customs) if (c.parent == ck) ci.children++;
        auto ac = appCountByKey.find(ck);
        if (ac != appCountByKey.end()) ci.apps = ac->second;
        s.children.push_back(std::move(ci));
    }
    if (!key.empty()) {
        s.apps = CurrentOrderedMemberNamesLocked(key);
        for (auto const& nm : present) {
            if (std::find(s.apps.begin(), s.apps.end(), nm) == s.apps.end()) s.candidates.push_back(nm);
        }
        s.moveTargets.emplace_back(L"", L"恢复到系统原分类（根）");
        for (auto const& t : ListCategoryTargetsLocked(false)) {
            if (t.key == key) continue;
            s.moveTargets.emplace_back(t.key, t.label);
        }
    }
    if (s.isCustom) {
        s.parentTargets.emplace_back(L"", L"全部（根目录）");
        for (auto const& t : ListCategoryTargetsLocked(false)) {
            if (!IsValidCategoryParent(g_cfg, t.key, key)) continue;
            s.parentTargets.emplace_back(t.key, t.label);
        }
    }
    return s;
}

static void RenderCategoryBrowser(std::shared_ptr<CategoryBrowserState> st) {
    if (!st || !st->panel) return;
    BrowserSnapshot s = BuildCategoryBrowserSnapshot(st->current);
    st->current = s.current;
    auto panel = st->panel;
    panel.Children().Clear();
    auto addText = [&](std::wstring const& text, double opacity = 1.0) {
        wuxc::TextBlock tb;
        tb.Text(text);
        tb.TextWrapping(wux::TextWrapping::Wrap);
        tb.Opacity(opacity);
        panel.Children().Append(tb);
    };
    auto addTitle = [&](std::wstring const& text) {
        wuxc::TextBlock tb;
        tb.Text(text);
        tb.FontSize(16);
        panel.Children().Append(tb);
    };
    auto makeButton = [&](std::wstring const& text, std::function<void()> fn) {
        wuxc::Button b;
        b.Content(box_value(hstring(text)));
        b.MinWidth(80);
        auto fnCopy = std::make_shared<std::function<void()>>(std::move(fn));
        b.Click([fnCopy](wf::IInspectable const&, wux::RoutedEventArgs const&) {
            try { (*fnCopy)(); } catch (hresult_error const& e) { Log(L"[browser] click hresult 0x%08X", (unsigned)e.code().value); } catch (...) { LogUnknownException(__LINE__); }
        });
        return b;
    };
    auto makeRow = [&]() {
        wuxc::StackPanel row;
        row.Orientation(wuxc::Orientation::Horizontal);
        row.Spacing(6);
        return row;
    };
    auto setFlash = [&](std::wstring const& msg) { st->flash = msg; };

    // Header / path / back
    {
        std::wstring path = L"全部";
        for (auto const& lbl : s.pathLabels) { path += L" › "; path += lbl; }
        addText(L"当前位置：" + path);
        auto row = makeRow();
        if (!s.current.empty()) {
            auto parent = s.parentKey;
            row.Children().Append(makeButton(L"← 返回上一级", [st, parent]() {
                st->flash.clear(); st->confirmDelete = false; st->current = parent; RenderCategoryBrowser(st);
            }));
            row.Children().Append(makeButton(L"回到根目录", [st]() {
                st->flash.clear(); st->confirmDelete = false; st->current.clear(); RenderCategoryBrowser(st);
            }));
        }
        if (row.Children().Size() > 0) panel.Children().Append(row);
    }
    if (!st->flash.empty()) addText(L"提示：" + st->flash, 0.95);
    if (!s.current.empty() && s.pathLabels.size() > 0) {
        addTitle((s.isNative ? L"分类：" : L"自定义分类：") + s.name);
    } else if (s.current.empty()) {
        addTitle(L"全部分类");
        addText(L"点击分类进入；在分类内可以新建子分类、管理应用、移动分类和删除分类。", 0.8);
    }

    if (s.current.empty()) {
        // Root view: list native + root custom categories, create root category.
        addTitle(L"分类列表");
        if (s.children.empty()) addText(L"暂无分类。", 0.8);
        for (auto const& c : s.children) {
            wuxc::StackPanel row = makeRow();
            auto childKey = c.key;
            std::wstring label = L"▸ " + c.name + L"（子分类 " + std::to_wstring(c.children) + L" · 应用 " + std::to_wstring(c.apps) + L"）";
            auto b = makeButton(label, [st, childKey]() {
                st->flash.clear(); st->confirmDelete = false; st->current = childKey; RenderCategoryBrowser(st);
            });
            b.MinWidth(360);
            row.Children().Append(b);
            panel.Children().Append(row);
        }
        addTitle(L"新建根级分类");
        auto row = makeRow();
        wuxc::TextBox tb;
        tb.PlaceholderText(L"新分类名称（可留空，默认「我的分类」）");
        tb.Width(320);
        row.Children().Append(tb);
        row.Children().Append(makeButton(L"创建根分类", [st, tb]() {
            std::wstring nn = tb.Text().c_str();
            TrimW(nn);
            if (nn.empty()) nn = L"我的分类";
            {
                std::lock_guard<std::recursive_mutex> lk(g_cfgMu);
                nn = UniqueSiblingNameLocked(L"", nn);
            }
            std::wstring key = CreateCustomCategory(nn, L"");
            if (key.empty()) {
                st->flash = L"创建失败（请检查配置是否可写/名称是否合法）";
                RenderCategoryBrowser(st);
                return;
            }
            CommitChange();
            st->flash = L"已创建根级分类「" + nn + L"」";
            RenderCategoryBrowser(st);
        }));
        panel.Children().Append(row);
        return;
    }

    // ---- current category actions ----
    {
        addTitle(L"分类设置");
        // rename
        {
            auto row = makeRow();
            wuxc::TextBox tb;
            tb.Text(s.name);
            tb.Width(240);
            row.Children().Append(tb);
            auto curKey = s.current;
            row.Children().Append(makeButton(L"保存名称", [st, tb, curKey]() {
                std::wstring nn = tb.Text().c_str();
                TrimW(nn);
                if (nn.empty()) { st->flash = L"名称不能为空"; RenderCategoryBrowser(st); return; }
                { std::lock_guard<std::recursive_mutex> lk(g_cfgMu); ApplyRename(curKey, nn); }
                CommitChange();
                st->flash = L"名称已保存";
                RenderCategoryBrowser(st);
            }));
            panel.Children().Append(row);
        }
        // icon (path + optional glyph code)
        {
            auto row = makeRow();
            wuxc::TextBox tbPath;
            tbPath.Text(s.iconPath);
            tbPath.PlaceholderText(L"图标图片路径（PNG/JPG/ICO/BMP，可留空）");
            tbPath.Width(270);
            row.Children().Append(tbPath);
            wuxc::TextBox tbGlyph;
            tbGlyph.Text(s.iconGlyph);
            tbGlyph.PlaceholderText(L"内置符号（可留空）");
            tbGlyph.Width(110);
            row.Children().Append(tbGlyph);
            auto curKey = s.current;
            row.Children().Append(makeButton(L"保存图标", [st, tbPath, tbGlyph, curKey]() {
                std::wstring pth = tbPath.Text().c_str();
                std::wstring gly = tbGlyph.Text().c_str();
                TrimW(pth); TrimW(gly);
                { std::lock_guard<std::recursive_mutex> lk(g_cfgMu); ApplyIcon(curKey, pth, gly); }
                CommitChange();
                st->flash = (pth.empty() && gly.empty()) ? L"已清除自定义图标" : L"图标已保存";
                RenderCategoryBrowser(st);
            }));
            panel.Children().Append(row);
        }
        if (s.isCustom) {
            // move category to another parent
            {
                auto row = makeRow();
                wuxc::ComboBox cb;
                for (auto const& t : s.parentTargets) cb.Items().Append(box_value(hstring(t.second)));
                if (!s.parentTargets.empty()) cb.SelectedIndex(0);
                cb.Width(300);
                row.Children().Append(cb);
                auto curKey = s.current;
                row.Children().Append(makeButton(L"移动分类到此", [st, cb, curKey, s]() {
                    int idx = cb.SelectedIndex();
                    if (idx < 0 || idx >= (int)s.parentTargets.size()) { st->flash = L"请选择目标位置"; RenderCategoryBrowser(st); return; }
                    std::wstring target = s.parentTargets[(size_t)idx].first;
                    CategoryTreeResult r;
                    bool ok = false;
                    {
                        std::lock_guard<std::recursive_mutex> lk(g_cfgMu);
                        ok = ApplyTreeMutationLocked([&](Config& cfg) { return MoveCustomCategoryNode(cfg, curKey, target); }, r);
                    }
                    if (!ok) { st->flash = L"移动失败：" + r.error; RenderCategoryBrowser(st); return; }
                    CommitChange();
                    st->flash = L"分类已移动（子分类与应用保留）";
                    RenderCategoryBrowser(st);
                }));
                panel.Children().Append(row);
            }
            // sibling order + delete
            {
                auto row = makeRow();
                auto curKey = s.current;
                row.Children().Append(makeButton(L"同级上移", [st, curKey]() {
                    CategoryTreeResult r; bool ok = false;
                    { std::lock_guard<std::recursive_mutex> lk(g_cfgMu); ok = ApplyTreeMutationLocked([&](Config& cfg) { return ReorderCustomCategoryNode(cfg, curKey, -1); }, r); }
                    if (!ok) { st->flash = L"上移失败：" + r.error; RenderCategoryBrowser(st); return; }
                    CommitChange(); st->flash = L"顺序已调整"; RenderCategoryBrowser(st);
                }));
                row.Children().Append(makeButton(L"同级下移", [st, curKey]() {
                    CategoryTreeResult r; bool ok = false;
                    { std::lock_guard<std::recursive_mutex> lk(g_cfgMu); ok = ApplyTreeMutationLocked([&](Config& cfg) { return ReorderCustomCategoryNode(cfg, curKey, 1); }, r); }
                    if (!ok) { st->flash = L"下移失败：" + r.error; RenderCategoryBrowser(st); return; }
                    CommitChange(); st->flash = L"顺序已调整"; RenderCategoryBrowser(st);
                }));
                panel.Children().Append(row);
            }
            if (!st->confirmDelete) {
                auto row = makeRow();
                wuxc::CheckBox chk;
                chk.Content(box_value(hstring(L"递归删除整个子树（应用恢复到系统分类）")));
                chk.IsChecked(false);
                row.Children().Append(chk);
                auto curKey = s.current;
                row.Children().Append(makeButton(L"删除当前分类…", [st, chk, curKey]() {
                    bool rec = false;
                    try { auto v = chk.IsChecked(); rec = v && v.Value(); } catch (...) { LogUnknownException(__LINE__); }
                    st->pendingRecursive = rec;
                    st->confirmDelete = true;
                    RenderCategoryBrowser(st);
                }));
                panel.Children().Append(row);
                addText(s.isCustom ? L"删除说明：默认把子分类提升到上一级、直接应用移动到上一级；勾选递归则删除整个子树。" : L"", 0.7);
            } else {
                auto row = makeRow();
                std::wstring warn = st->pendingRecursive
                    ? L"确认递归删除分类「" + s.name + L"」及其全部子分类？其中的应用将恢复到系统原分类。"
                    : L"确认删除分类「" + s.name + L"」？子分类将提升到上一级，直接应用移动到上一级。";
                wuxc::TextBlock wtb; wtb.Text(warn); wtb.TextWrapping(wux::TextWrapping::Wrap); wtb.Opacity(0.95);
                panel.Children().Append(wtb);
                auto curKey = s.current;
                auto parentKey = s.parentKey;
                bool rec = st->pendingRecursive;
                row.Children().Append(makeButton(L"确认删除", [st, curKey, parentKey, rec]() {
                    bool ok = DeleteCustomCategory(curKey, rec);
                    if (!ok) { st->flash = L"删除失败（分类可能已不存在或配置不可写）"; st->confirmDelete = false; RenderCategoryBrowser(st); return; }
                    CommitChange();
                    st->confirmDelete = false;
                    st->current = parentKey;
                    st->flash = L"分类已删除";
                    RenderCategoryBrowser(st);
                }));
                row.Children().Append(makeButton(L"取消", [st]() {
                    st->confirmDelete = false; st->pendingRecursive = false; RenderCategoryBrowser(st);
                }));
                panel.Children().Append(row);
            }
        }
    }

    // ---- children ----
    {
        addTitle(L"子分类（" + std::to_wstring(s.children.size()) + L"）");
        if (s.children.empty()) addText(L"当前没有子分类。", 0.8);
        for (auto const& c : s.children) {
            auto row = makeRow();
            auto childKey = c.key;
            std::wstring label = L"▸ " + c.name + L"（子分类 " + std::to_wstring(c.children) + L" · 应用 " + std::to_wstring(c.apps) + L"）";
            auto b = makeButton(label, [st, childKey]() {
                st->flash.clear(); st->confirmDelete = false; st->current = childKey; RenderCategoryBrowser(st);
            });
            b.MinWidth(360);
            row.Children().Append(b);
            panel.Children().Append(row);
        }
        auto row = makeRow();
        wuxc::TextBox tb;
        tb.PlaceholderText(L"新子分类名称（默认「我的分类」）");
        tb.Width(300);
        row.Children().Append(tb);
        auto curKey = s.current;
        row.Children().Append(makeButton(L"新建子分类", [st, tb, curKey]() {
            std::wstring nn = tb.Text().c_str();
            TrimW(nn);
            if (nn.empty()) nn = L"我的分类";
            {
                std::lock_guard<std::recursive_mutex> lk(g_cfgMu);
                nn = UniqueSiblingNameLocked(curKey, nn);
            }
            std::wstring key = CreateCustomCategory(nn, curKey);
            if (key.empty()) { st->flash = L"创建子分类失败（父分类无效或配置不可写）"; RenderCategoryBrowser(st); return; }
            CommitChange();
            st->flash = L"已在当前分类内创建子分类「" + nn + L"」";
            RenderCategoryBrowser(st);
        }));
        panel.Children().Append(row);
    }

    // ---- apps in current category ----
    {
        addTitle(L"本分类应用（" + std::to_wstring(s.apps.size()) + L"）");
        if (s.apps.empty()) addText(L"当前分类没有直接应用。可在下方添加或移动应用。", 0.8);
        for (auto const& app : s.apps) {
            auto row = makeRow();
            wuxc::TextBlock nt;
            nt.Text(app);
            nt.MinWidth(190);
            nt.TextWrapping(wux::TextWrapping::NoWrap);
            row.Children().Append(nt);
            auto curKey = s.current;
            auto appsSnapshot = s.apps;
            row.Children().Append(makeButton(L"↑", [st, curKey, app, appsSnapshot]() {
                CategoryTreeResult r; bool ok = false;
                { std::lock_guard<std::recursive_mutex> lk(g_cfgMu); ok = ApplyTreeMutationLocked([&](Config& cfg) { return MoveAppInGroup(cfg, curKey, app, -1, appsSnapshot); }, r); }
                if (!ok) { st->flash = L"调整顺序失败：" + r.error; RenderCategoryBrowser(st); return; }
                CommitChange(); RenderCategoryBrowser(st);
            }));
            row.Children().Append(makeButton(L"↓", [st, curKey, app, appsSnapshot]() {
                CategoryTreeResult r; bool ok = false;
                { std::lock_guard<std::recursive_mutex> lk(g_cfgMu); ok = ApplyTreeMutationLocked([&](Config& cfg) { return MoveAppInGroup(cfg, curKey, app, 1, appsSnapshot); }, r); }
                if (!ok) { st->flash = L"调整顺序失败：" + r.error; RenderCategoryBrowser(st); return; }
                CommitChange(); RenderCategoryBrowser(st);
            }));
            row.Children().Append(makeButton(L"移出", [st, curKey, app]() {
                RemoveAppFromCategory(app, curKey);
                CommitChange();
                st->flash = L"已将「" + app + L"」移出当前分类";
                RenderCategoryBrowser(st);
            }));
            panel.Children().Append(row);
        }
        // add candidate
        if (!s.candidates.empty()) {
            auto row = makeRow();
            addText(L"添加应用：", 0.85);
            wuxc::ComboBox cb;
            for (auto const& nm : s.candidates) cb.Items().Append(box_value(hstring(nm)));
            cb.SelectedIndex(0);
            cb.Width(240);
            row.Children().Append(cb);
            auto curKey = s.current;
            auto cand = s.candidates;
            row.Children().Append(makeButton(L"添加到此分类", [st, cb, curKey, cand]() {
                int idx = cb.SelectedIndex();
                if (idx < 0 || idx >= (int)cand.size()) { st->flash = L"请选择要添加的应用"; RenderCategoryBrowser(st); return; }
                std::wstring app = cand[(size_t)idx];
                CategoryTreeResult r; bool ok = false;
                { std::lock_guard<std::recursive_mutex> lk(g_cfgMu); ok = ApplyTreeMutationLocked([&](Config& cfg) { return MoveAppToCategoryNode(cfg, g_appRegistry, app, curKey); }, r); }
                if (!ok) { st->flash = L"添加失败：" + r.error; RenderCategoryBrowser(st); return; }
                CommitChange();
                st->flash = L"已将「" + app + L"」添加到此分类";
                RenderCategoryBrowser(st);
            }));
            panel.Children().Append(row);
        } else {
            addText(L"没有可添加的应用（所有应用都已在当前分类中）。", 0.7);
        }
        // move app to another category / root
        if (!s.apps.empty() && !s.moveTargets.empty()) {
            auto row = makeRow();
            addText(L"移动应用：", 0.85);
            wuxc::ComboBox cbApp;
            for (auto const& nm : s.apps) cbApp.Items().Append(box_value(hstring(nm)));
            cbApp.SelectedIndex(0);
            cbApp.Width(180);
            row.Children().Append(cbApp);
            wuxc::ComboBox cbTo;
            for (auto const& t : s.moveTargets) cbTo.Items().Append(box_value(hstring(t.second)));
            cbTo.SelectedIndex(0);
            cbTo.Width(260);
            row.Children().Append(cbTo);
            auto curKey = s.current;
            auto appsList = s.apps;
            auto targetsList = s.moveTargets;
            row.Children().Append(makeButton(L"移动", [st, cbApp, cbTo, curKey, appsList, targetsList]() {
                int ai = cbApp.SelectedIndex();
                int ti = cbTo.SelectedIndex();
                if (ai < 0 || ai >= (int)appsList.size() || ti < 0 || ti >= (int)targetsList.size()) { st->flash = L"请选择应用和目标分类"; RenderCategoryBrowser(st); return; }
                std::wstring app = appsList[(size_t)ai];
                std::wstring target = targetsList[(size_t)ti].first;
                std::wstring targetLabel = targetsList[(size_t)ti].second;
                CategoryTreeResult r; bool ok = false;
                { std::lock_guard<std::recursive_mutex> lk(g_cfgMu); ok = ApplyTreeMutationLocked([&](Config& cfg) { return MoveAppToCategoryNode(cfg, g_appRegistry, app, target); }, r); }
                if (!ok) { st->flash = L"移动失败：" + r.error; RenderCategoryBrowser(st); return; }
                CommitChange();
                st->flash = (target.empty() ? (L"已将「" + app + L"」恢复到系统原分类") : (L"已将「" + app + L"」移动到「" + targetLabel + L"」"));
                RenderCategoryBrowser(st);
            }));
            panel.Children().Append(row);
        }
    }
}

static void ShowCategoryBrowser(std::wstring key) {
    auto st = std::make_shared<CategoryBrowserState>();
    st->current = key;
    st->panel = MakePanel();
    st->panel.Spacing(6);
    wuxc::ScrollViewer sv;
    sv.MaxHeight(560);
    sv.VerticalScrollBarVisibility(wuxc::ScrollBarVisibility::Auto);
    sv.Content(st->panel);
    RenderCategoryBrowser(st);
    wuxc::ContentDialog dlg;
    dlg.Title(box_value(hstring(L"w11cat 分类管理")));
    dlg.Content(sv);
    dlg.CloseButtonText(L"关闭");
    ShowDialog(dlg, [st](wuxc::ContentDialogResult) {
        try { st->panel = nullptr; } catch (...) {}
    });
}

// ============================================================ 右键菜单
static wuxc::MenuFlyoutItem MakeMenuItem(std::wstring const& text, std::wstring const& glyph, std::function<void()> fn, bool enabled = true) {
    wuxc::MenuFlyoutItem item;
    item.Text(text);
    item.IsEnabled(enabled);
    if (!glyph.empty()) {
        wuxc::FontIcon fi;
        fi.FontFamily(wuxm::FontFamily(L"Segoe Fluent Icons"));
        fi.Glyph(glyph);
        item.Icon(fi);
    }
    if (fn) {
        auto fnCopy = std::make_shared<std::function<void()>>(std::move(fn));
        item.Click([fnCopy, text](wf::IInspectable const&, wux::RoutedEventArgs const&) {
            Log(L"[menu] item clicked: %ls", text.c_str());
            try { (*fnCopy)(); } catch (hresult_error const& e) { Log(L"[menu] click hresult 0x%08X", (unsigned)e.code().value); } catch (...) { LogUnknownException(__LINE__); }
        });
    }
    return item;
}
// 追加「将 app 移动到其它分类」的扁平菜单项（系统 XAML 的 MenuFlyout 不支持二级菜单再嵌套二级菜单，故平铺）
static void AppendMoveTargetItems(wfc::IVector<wuxc::MenuFlyoutItemBase> const& items, std::wstring const& key, std::wstring const& appName) {
    if (appName.empty()) return;
    {
        auto appCopy = appName;
        items.Append(MakeMenuItem(L"恢复到系统原分类（根）", L"", [appCopy]() {
            {
                std::lock_guard<std::recursive_mutex> lk(g_cfgMu);
                RestoreAppToSystemCategory(g_cfg, appCopy);
            }
            CommitChange();
        }));
        items.Append(wuxc::MenuFlyoutSeparator());
    }
    for (auto const& t : ListCategories()) {
        if (t.first == key) continue;
        auto appCopy = appName;
        auto targetKey = t.first;
        items.Append(MakeMenuItem(t.second, L"", [appCopy, targetKey]() {
            {
                std::lock_guard<std::recursive_mutex> lk(g_cfgMu);
                AddAppToCategory(appCopy, targetKey);
            }
            CommitChange();
        }));
    }
}

// 分类卡片底部标签（SeeAllButton）的点击已被改为「重命名分类」，这里提供替代的展开入口：
// 直接调用原生 CategoryControl::OnCategoryOpened(impl)，与原生 Tapped/Click 处理器做的事完全一致。
// 注意：必须传 CategoryControl 的 C++ 实现对象指针（impl），不能传 XAML 接口指针（会崩溃）；
// impl 由 OnApplyTemplate 钩子记录（key -> impl）。
static std::wstring KeyFromGroupVmAbi(void* gabi) {
    if (!gabi) return L"";
    {
        std::lock_guard<std::recursive_mutex> lk(g_cfgMu);
        auto it = g_customPtrToKey.find(gabi);
        if (it != g_customPtrToKey.end()) return it->second;
    }
    int32_t cat = -1;
    if (g_getCategoryId && g_getCategoryId(gabi, &cat) == 0 && cat >= 0) return KeyForCat(cat);
    return L"";
}
// impl 映射可能在开始菜单重开（卡片重建）后过期：调用原生 OnCategoryOpened 前先校验。
// 先做内存可读 + [impl+8] 内部对象 vtable 属于已加载 XAML 模块 的粗校验，
// 避免对已释放对象做 QI/AddRef 崩掉宿主；再读 DataContext 确认仍是该分类。
static bool MemReadable(void const* p, size_t n) {
    if (!p) return false;
    MEMORY_BASIC_INFORMATION mbi{};
    if (VirtualQuery(p, &mbi, sizeof(mbi)) != sizeof(mbi)) return false;
    if (mbi.State != MEM_COMMIT) return false;
    if (mbi.Protect & (PAGE_NOACCESS | PAGE_GUARD)) return false;
    auto base = (const BYTE*)mbi.BaseAddress;
    return (const BYTE*)p + n <= base + mbi.RegionSize;
}
static std::wstring KeyFromCategoryImpl(void* impl) {
    if (!impl || !MemReadable((const BYTE*)impl + 8, sizeof(void*))) return L"";
    void* inner = *(void**)((const BYTE*)impl + 8);
    if (!inner || !MemReadable(inner, sizeof(void*))) return L"";
    void* vt = *(void**)inner;
    HMODULE mod = nullptr;
    if (!vt || !GetModuleHandleExW(GET_MODULE_HANDLE_EX_FLAG_FROM_ADDRESS | GET_MODULE_HANDLE_EX_FLAG_UNCHANGED_REFCOUNT, (LPCWSTR)vt, &mod) || !mod) return L"";
    wchar_t path[MAX_PATH] = {};
    if (!GetModuleFileNameW(mod, path, MAX_PATH)) return L"";
    std::wstring modPath = path;
    if (modPath.find(L"Xaml") == std::wstring::npos && modPath.find(L"StartMenu") == std::wstring::npos) return L"";
    try {
        auto fe = Borrow<wux::FrameworkElement>(inner);
        if (!fe) return L"";
        auto dc = fe.DataContext();
        if (!dc || ClassOfObj(dc) != L"StartMenu.AllAppsGroupViewModel") return L"";
        return KeyFromGroupVmAbi(winrt::get_abi(dc));
    } catch (...) { return L""; }
}
// 记录 key -> CategoryControl 实现对象 this，同时登记 inner（[impl+8] 内部 XAML 对象）以便反查
static void RecordCcImpl(std::wstring const& key, void* self, void* cardFeAbi, wchar_t const* src) {
    if (!self) return;
    std::lock_guard<std::recursive_mutex> lk(g_cfgMu);
    auto it = g_ccImplByKey.find(key);
    bool isNew = (it == g_ccImplByKey.end() || it->second != self);
    if (isNew) g_ccImplByKey[key] = self;
    void* inner = MemReadable((const BYTE*)self + 8, sizeof(void*)) ? *(void**)((const BYTE*)self + 8) : nullptr;
    if (inner) {
        g_implByInner[inner] = self;
        try {   // 同时登记内部对象的 FrameworkElement 接口指针（视觉树里 get_abi(FrameworkElement) 就是它），供 Frame 路径反查
            auto fe = Borrow<wux::FrameworkElement>(inner);
            if (fe) {
                void* feAbi = winrt::get_abi(fe);
                if (feAbi) g_implByInner[feAbi] = self;
            }
        } catch (...) { LogUnknownException(__LINE__); }
    }
    if (isNew) Log(L"[card] impl recorded key=%ls impl=%p inner=%p cardFE=%p src=%ls", key.c_str(), self, inner, cardFeAbi, src);
}
// 「打开分类」菜单项是否可用：已记录该分类卡片的 CategoryControl 实现对象且校验通过
static bool CanExpandCategory(std::wstring const& key) {
    if (!g_onCategoryOpened) return false;
    void* impl = nullptr;
    {
        std::lock_guard<std::recursive_mutex> lk(g_cfgMu);
        auto it = g_ccImplByKey.find(key);
        if (it != g_ccImplByKey.end()) impl = it->second;
    }
    if (!impl) return false;
    if (KeyFromCategoryImpl(impl) == key) return true;
    std::lock_guard<std::recursive_mutex> lk(g_cfgMu);
    auto it = g_ccImplByKey.find(key);
    if (it != g_ccImplByKey.end() && it->second == impl) g_ccImplByKey.erase(it);
    return false;
}
static void ExpandCategoryByKey(std::wstring const& key) {
    if (!g_onCategoryOpened) { Log(L"[expand] OnCategoryOpened unavailable, key=%ls", key.c_str()); return; }
    void* impl = nullptr;
    {
        std::lock_guard<std::recursive_mutex> lk(g_cfgMu);
        auto it = g_ccImplByKey.find(key);
        if (it != g_ccImplByKey.end()) impl = it->second;
    }
    if (!impl) { Log(L"[expand] no CategoryControl impl for key=%ls", key.c_str()); return; }
    std::wstring check = KeyFromCategoryImpl(impl);
    if (check != key) {
        Log(L"[expand] impl stale (key=%ls, impl now='%ls'), dropped", key.c_str(), check.c_str());
        std::lock_guard<std::recursive_mutex> lk(g_cfgMu);
        auto it = g_ccImplByKey.find(key);
        if (it != g_ccImplByKey.end() && it->second == impl) g_ccImplByKey.erase(it);
        return;
    }
    Log(L"[expand] OnCategoryOpened key=%ls impl=%p", key.c_str(), impl);
    try { g_onCategoryOpened(impl); } catch (hresult_error const& e) { Log(L"[expand] hresult 0x%08X", (unsigned)e.code().value); } catch (...) { LogUnknownException(__LINE__); }
}

// 向菜单集合追加「分类管理」相关项（本 DLL 自己的菜单与原生菜单追加的二级菜单共用）
// includeMoveSub: 是否把「将「app」移动到 ▸」作为嵌套子菜单放在这里（我们的菜单用）；
// 原生菜单里该子菜单是顶层单独一项（平铺分类），这里传 false。
static void AppendCategoryActions(wfc::IVector<wuxc::MenuFlyoutItemBase> const& items, std::wstring const& key, std::wstring const& appName, bool withHeader, bool includeMoveSub) {
    std::wstring curName = CurrentDisplayNameFor(key);
    bool isCustom = IsCustomKey(key);
    if (withHeader) {
        items.Append(MakeMenuItem(L"分类：" + curName, L"", nullptr, false));
        items.Append(wuxc::MenuFlyoutSeparator());
        if (CanExpandCategory(key)) {
            auto ek = key;
            items.Append(MakeMenuItem(L"打开分类", L"\uE8A7", [ek]() { ExpandCategoryByKey(ek); }));
        }
    }
    {
        auto k = key;
        items.Append(MakeMenuItem(L"管理此分类（子分类 / 应用）…", L"\uE8A7", [k]() { ShowCategoryBrowser(k); }));
    }
    if (!appName.empty()) {
        if (includeMoveSub) {
            wuxc::MenuFlyoutSubItem sub;
            sub.Text(L"将「" + appName + L"」移动到");
            AppendMoveTargetItems(sub.Items(), key, appName);
            items.Append(sub);
        }
        {
            auto appCopy = appName;
            auto keyCopy = key;
            items.Append(MakeMenuItem(L"将「" + appName + L"」从此分类移除", L"\uE738", [appCopy, keyCopy]() {
                {
                    std::lock_guard<std::recursive_mutex> lk(g_cfgMu);
                    RemoveAppFromCategory(appCopy, keyCopy);
                }
                CommitChange();
            }));
        }
        items.Append(wuxc::MenuFlyoutSeparator());
    }
    {
        auto k = key;
        items.Append(MakeMenuItem(L"重命名分类…", L"\uE8AC", [k]() { ShowRenameDialog(k); }));
    }
    {
        auto k = key;
        items.Append(MakeMenuItem(L"自定义图标…", L"\uE91B", [k]() { ShowIconDialog(k); }));
    }
    {
        auto k = key;
        items.Append(MakeMenuItem(L"添加应用…", L"\uE710", [k]() { ShowAddAppsDialog(k); }));
    }
    {
        auto k = key;
        items.Append(MakeMenuItem(L"移除应用…", L"\uE738", [k]() { ShowRemoveAppsDialog(k); }));
    }
    if (isCustom) {
        auto k = key;
        items.Append(MakeMenuItem(L"删除分类…", L"\uE74D", [k]() { ShowDeleteDialog(k); }));
    }
    items.Append(wuxc::MenuFlyoutSeparator());
    items.Append(MakeMenuItem(L"在根目录新建分类…", L"\uE710", []() { ShowNewCategoryDialog(); }));
}

// 用现代 ShowAt(target, FlyoutShowOptions) 弹出菜单（与原生 StartMenu 的调用方式一致）。
// 旧的 ShowAt(element, point) 在本宿主中存在兼容问题：菜单能显示但拿不到交互焦点，
// 菜单项点击无反应（实测 PointerEntered/PointerReleased 能收到、PointerPressed/Click 收不到）。
static void ShowMenuAt(wuxc::MenuFlyout const& menu, wux::FrameworkElement const& anchor, wf::Point const& pt) {
    try {
        wuxp::FlyoutShowOptions opts;
        try {
            auto ref = wf::PropertyValue::CreatePoint(pt).try_as<wf::IReference<wf::Point>>();
            if (ref) opts.Position(ref);
        } catch (...) { LogUnknownException(__LINE__); }
        opts.Placement(wuxp::FlyoutPlacementMode::BottomEdgeAlignedLeft);
        opts.ShowMode(wuxp::FlyoutShowMode::Standard);
        menu.ShowAt(anchor, opts);
        return;
    } catch (hresult_error const& e) {
        Log(L"[menu] ShowAt(options) failed 0x%08X %ls", (unsigned)e.code().value, e.message().c_str());
    } catch (...) { LogUnknownException(__LINE__); }
    try {
        menu.ShowAt(anchor, pt);
    } catch (hresult_error const& e) {
        Log(L"[menu] ShowAt(pt) failed 0x%08X %ls", (unsigned)e.code().value, e.message().c_str());
    }
}

static void ShowCardMenu(wux::FrameworkElement anchor, wf::Point const& pt, std::wstring const& key, std::wstring const& appName) {
    wuxc::MenuFlyout menu;
    try { AppendCategoryActions(menu.Items(), key, appName, true, true); } catch (hresult_error const& e) { Log(L"[menu] build failed 0x%08X", (unsigned)e.code().value); } catch (...) { LogUnknownException(__LINE__); }
    g_activeMenu = menu;
    ShowMenuAt(menu, anchor, pt);
}

// 把 UI 操作推迟到当前输入事件处理结束之后执行。
// 原生菜单是异步构建后再 ShowAt；若在 ContextRequested 处理器里同步 ShowAt，
// 菜单弹出手感正常却拿不到交互焦点，因此统一走 Dispatcher 排队。
static void PostUi(std::function<void()> fn) {
    if ((DllState)g_state.load(std::memory_order_acquire) != DllState::Running) {
        Log(L"[post] DLL is not running; UI task rejected");
        return;
    }
    try {
        auto disp = wux::Window::Current().Dispatcher();
        if (disp) {
            disp.RunAsync(wuc::CoreDispatcherPriority::Normal, wuc::DispatchedHandler([fn]() {
                try { fn(); } catch (hresult_error const& e) { Log(L"[post] hresult 0x%08X", (unsigned)e.code().value); } catch (...) { Log(L"[post] task failed (unknown exception)"); }
            }));
            return;
        }
    } catch (hresult_error const& e) {
        Log(L"[post] dispatcher failed 0x%08X", (unsigned)e.code().value);
    } catch (...) {
        Log(L"[post] dispatcher failed (unknown exception)");
    }
    // Never execute UI work directly on an unknown thread (avoids cross-thread XAML crashes).
    Log(L"[post] UI dispatcher unavailable; task dropped");
}

// 「全部 / 类别」网格空白处（含卡片间隙与标题栏）右键：弹出「新建分类…」
static void ShowBlankAreaMenu(wux::FrameworkElement anchor, wf::Point const& pt) {
    wuxc::MenuFlyout menu;
    menu.Items().Append(MakeMenuItem(L"新建根级分类…", L"\uE710", []() { ShowNewCategoryDialog(); }));
    menu.Items().Append(MakeMenuItem(L"分类管理（子分类 / 应用）…", L"\uE8A7", []() { ShowCategoryBrowser(L""); }));
    g_activeMenu = menu;
    ShowMenuAt(menu, anchor, pt);
}

struct HitInfo {
    wux::FrameworkElement card{nullptr};
    void* groupAbi = nullptr;
    std::wstring key;
    std::wstring appName;
};
static bool ResolveHit(wux::DependencyObject start, HitInfo& hi) {
    wux::DependencyObject cur = start;
    std::wstring chain;
    for (int depth = 0; depth < 80 && cur; depth++) {
        std::wstring cls = ClassOfObj(cur);
        if (depth < 16) { if (!chain.empty()) chain += L" > "; chain += cls; }
        if (auto fe = cur.try_as<wux::FrameworkElement>()) {
            auto dc = fe.DataContext();
            if (dc) {
                std::wstring dcls = ClassOfObj(dc);
                if (IsTileClass(dcls)) {
                    if (hi.appName.empty()) hi.appName = GetAppNameByClass(winrt::get_abi(dc), dcls);
                } else if (dcls == L"StartMenu.AllAppsGroupViewModel") {
                    if (!hi.groupAbi) {
                        hi.groupAbi = winrt::get_abi(dc);
                        hi.card = fe;
                    }
                }
            }
        }
        if (cls == L"StartMenu.CategoryControl") {
            if (auto fe = cur.try_as<wux::FrameworkElement>()) {
                auto dc = fe.DataContext();
                if (dc && ClassOfObj(dc) == L"StartMenu.AllAppsGroupViewModel") {
                    hi.groupAbi = winrt::get_abi(dc);
                    hi.card = fe;
                }
            }
            break;
        }
        if (hi.groupAbi && cls == L"Windows.UI.Xaml.Controls.GridViewItem") break;
        try { cur = wuxm::VisualTreeHelper::GetParent(cur); } catch (...) { cur = nullptr; }
    }
    if (!hi.groupAbi) { Log(L"[hit] miss chain=%ls", chain.c_str()); return false; }
    {
        std::lock_guard<std::recursive_mutex> lk(g_cfgMu);
        auto it = g_customPtrToKey.find(hi.groupAbi);
        if (it != g_customPtrToKey.end()) hi.key = it->second;
    }
    if (hi.key.empty()) {
        int32_t cat = -1;
        if (g_getCategoryId && g_getCategoryId(hi.groupAbi, &cat) == 0 && cat >= 0) hi.key = KeyForCat(cat);
    }
    return !hi.key.empty();
}

// ---------- 原生磁贴菜单增强 ----------
// 磁贴右键的原生菜单（固定到“开始”屏幕 / 以管理员身份运行 / 打开文件位置 / 固定到任务栏 / 卸载 / 最近…）
// 由 CategoryControl / AllAppsControl 的 OnContextRequested → StartMenu 内部 CreateMenuFlyout 构建。
// 这里不再拦截磁贴右键：让原生照常弹出，并在 CreateMenuFlyout 返回时给该 MenuFlyout 追加
// 一个「w11cat 分类管理」二级菜单 —— 原生项（如以管理员身份运行）与扩展项同时可用。
struct NativeMenuCtx {
    std::wstring appName;
    std::wstring key;
    uint64_t untilMs = 0;
    bool active = false;
};
static std::mutex g_nativeMenuMu;
static NativeMenuCtx g_nativeMenuCtx;

static void ArmNativeMenuCtx(std::wstring const& key, std::wstring const& appName) {
    if (key.empty() || appName.empty()) return;
    std::lock_guard<std::mutex> lk(g_nativeMenuMu);
    g_nativeMenuCtx.appName = appName;
    g_nativeMenuCtx.key = key;
    g_nativeMenuCtx.untilMs = GetTickCount64() + 2500;
    g_nativeMenuCtx.active = true;
}

// 从被点击的视觉节点向上找磁贴 ViewModel（DataContext 或容器 Content），返回应用显示名
static std::wstring ResolveTileAppName(wux::DependencyObject start) {
    wux::DependencyObject cur = start;
    for (int depth = 0; depth < 80 && cur; depth++) {
        if (auto fe = cur.try_as<wux::FrameworkElement>()) {
            auto dc = fe.DataContext();
            if (dc) {
                std::wstring dcls = ClassOfObj(dc);
                if (IsTileClass(dcls)) {
                    std::wstring nm = GetAppNameByClass(winrt::get_abi(dc), dcls);
                    if (!nm.empty()) return nm;
                }
            }
        }
        if (auto cc = cur.try_as<wuxc::ContentControl>()) {
            auto c = cc.Content();
            if (c) {
                std::wstring ccls = ClassOfObj(c);
                if (IsTileClass(ccls)) {
                    std::wstring nm = GetAppNameByClass(winrt::get_abi(c), ccls);
                    if (!nm.empty()) return nm;
                }
            }
        }
        try { cur = wuxm::VisualTreeHelper::GetParent(cur); } catch (...) { cur = nullptr; }
    }
    return L"";
}

static bool ClassEndsWith(std::wstring const& cls, wchar_t const* suffix) {
    size_t n = wcslen(suffix);
    return cls.size() >= n && cls.compare(cls.size() - n, n, suffix) == 0;
}
// 是否位于「全部」区域（「全部」标题下的应用/类别网格）。
// 「已固定」「最近使用」也有 GridView+SemanticZoom 祖先，靠元素类名/ItemsSource 都区分不开
// （原生把集合包了一层）。这里做两步判定：
// 是否位于「全部」区域（「全部」标题下的应用/类别网格空白处）。
// 实测（26H2）：整个开始菜单内容区共享同一个 GridView（尺寸覆盖整个内容区），
// 「已固定」「最近使用」的标题/空白也挂在这个 GridView 内部的项容器（GridViewItem/ContentControl）里，
// 所以只看「祖先里有 GridView」或「网格边界矩形」都区分不开。可靠特征：
//   1) 祖先 GridView 的 Items[0] 与原生 CategorizedGroups[0] 是同一个 group VM（确认是类别卡片网格）；
//   2) 从源元素到该 GridView 的链路上没有经过 ContentControl（项容器）——
//      「已固定」「最近使用」的点击都落在项容器内，而「全部」卡片间隙/空白直接命中 GridView 模板面板。
static bool IsInAllAppsArea(wux::DependencyObject start, std::wstring* chain = nullptr) {
    void* firstGroupAbi = nullptr;
    {
        void* allApps = ReadGlobalPtr(RVA_GLOBAL_ALLAPPS);
        if (allApps && g_getCatGroups) {
            void* v = nullptr;
            if (g_getCatGroups(allApps, &v) == 0 && v) {
                wf::IInspectable insp{nullptr};
                winrt::attach_abi(insp, v);
                auto vec = insp.try_as<wfc::IVector<wf::IInspectable>>();
                if (vec && vec.Size() > 0) firstGroupAbi = winrt::get_abi(vec.GetAt(0));
            }
        }
    }
    wux::DependencyObject cur = start;
    bool inItemContainer = false;
    for (int d = 0; d < 80 && cur; d++) {
        std::wstring cls = ClassOfObj(cur);
        if (chain) {
            if (!chain->empty()) *chain += L" < ";
            *chain += cls;
        }
        if (cls == L"Windows.UI.Xaml.Controls.ContentControl") inItemContainer = true;
        if (ClassEndsWith(cls, L".GridView")) {
            void* item0 = nullptr;
            uint32_t count = 0;
            std::wstring item0Cls;
            try {
                if (auto ic = cur.try_as<wuxc::ItemsControl>()) {
                    auto items = ic.Items();
                    if (items) {
                        count = items.Size();
                        if (count > 0) {
                            auto first = items.GetAt(0);
                            item0 = winrt::get_abi(first);
                            item0Cls = ClassOfObj(first);
                        }
                    }
                }
            } catch (...) { LogUnknownException(__LINE__); }
            bool identity = (item0 && firstGroupAbi && item0 == firstGroupAbi);
            bool ok = identity && !inItemContainer;
            Log(L"[ctx] gridview count=%u item0cls=%ls identity=%d inItemContainer=%d -> allapps=%d", count, item0Cls.c_str(), identity ? 1 : 0, inItemContainer ? 1 : 0, ok ? 1 : 0);
            if (ok) return true;
        }
        if (cls == L"StartMenu.StartHome") break;
        try { cur = wuxm::VisualTreeHelper::GetParent(cur); } catch (...) { break; }
    }
    return false;
}

// CreateMenuFlyout：StartMenu 内部构建原生右键菜单的帮手（RVA 0x213560）。
// 调用约定：rcx = MenuFlyout 返回槽（sret），其后为原生参数；返回值为该槽地址。
using CreateMenuFlyoutFn = void* (__stdcall*)(void*, void*, void*, void*, void*, void*, void*, void*);
static CreateMenuFlyoutFn g_createMenuFlyoutOrig = nullptr;

static void* __stdcall CreateMenuFlyout_Hook(void* out, void* a2, void* a3, void* a4, void* a5, void* a6, void* a7, void* a8) {
    HookCallScope scope;
    if (!g_createMenuFlyoutOrig) return nullptr;
    if (!scope.running) return g_createMenuFlyoutOrig(out, a2, a3, a4, a5, a6, a7, a8);
    w11perf::Add("hook.menuFlyout.calls", 1);
    void* ret = g_createMenuFlyoutOrig(out, a2, a3, a4, a5, a6, a7, a8);
    w11perf::Scope hookScope("hook.menuFlyout.extra");
    NativeMenuCtx ctx;
    {
        std::lock_guard<std::mutex> lk(g_nativeMenuMu);
        if (g_nativeMenuCtx.active && GetTickCount64() <= g_nativeMenuCtx.untilMs) {
            ctx = g_nativeMenuCtx;
            g_nativeMenuCtx.active = false;
        }
    }
    if (!ctx.appName.empty() && out) {
        try {
            void* abi = *(void**)out;
            if (abi) {
                wf::IInspectable insp{nullptr};
                winrt::copy_from_abi(insp, abi);
                auto mf = insp.try_as<wuxc::MenuFlyout>();
                if (mf) {
                    mf.Items().Append(wuxc::MenuFlyoutSeparator());
                    // 顶层子菜单 1：将「app」移动到（分类平铺，系统 XAML 不支持二级嵌套子菜单）
                    {
                        wuxc::MenuFlyoutSubItem moveSub;
                        moveSub.Text(L"将「" + ctx.appName + L"」移动到");
                        AppendMoveTargetItems(moveSub.Items(), ctx.key, ctx.appName);
                        if (moveSub.Items().Size() > 0) mf.Items().Append(moveSub);
                    }
                    // 顶层子菜单 2：w11cat 分类管理
                    {
                        wuxc::MenuFlyoutSubItem root;
                        root.Text(L"w11cat 分类管理");
                        AppendCategoryActions(root.Items(), ctx.key, ctx.appName, false, false);
                        mf.Items().Append(root);
                    }
                    Log(L"[menu] native menu += w11cat submenus app='%ls' key=%ls items=%u", ctx.appName.c_str(), ctx.key.c_str(), mf.Items().Size());
                }
            }
        } catch (hresult_error const& e) {
            hookScope.fail();
            Log(L"[menu] augment failed 0x%08X %ls", (unsigned)e.code().value, e.message().c_str());
        } catch (...) {
            hookScope.fail();
            Log(L"[menu] augment failed (unknown exception)");
        }
    }
    return ret;
}

// 通用：处理「磁贴网格」类控件的右键请求 —— 只登记上下文，让原生照常弹菜单，
// 之后 CreateMenuFlyout 钩子会追加二级菜单。
static void HandleGridCtx(wchar_t const* tag, void* argsPtr) {
    w11perf::Scope ctxScope("hook.gridCtx");
    try {
        void* a0 = argsPtr ? *(void**)argsPtr : nullptr;
        wuxi::ContextRequestedEventArgs args{nullptr};
        if (a0) {
            wf::IInspectable ai{nullptr};
            winrt::copy_from_abi(ai, a0);
            try { args = ai.try_as<wuxi::ContextRequestedEventArgs>(); } catch (...) { LogUnknownException(__LINE__); }
        }
        if (args) {
            auto src = args.OriginalSource();
            auto srcDo = src ? src.try_as<wux::DependencyObject>() : nullptr;
            std::wstring app = srcDo ? ResolveTileAppName(srcDo) : L"";
            Log(L"[ctx] %ls src=%p class=%ls app='%ls'", tag, winrt::get_abi(src), ClassOfObj(src).c_str(), app.c_str());
            if (!app.empty()) {
                std::wstring key;
                {
                    std::lock_guard<std::recursive_mutex> lk(g_cfgMu);
                    key = EffectiveDestByName(g_cfg, g_appRegistry, app);
                }
                if (!key.empty()) ArmNativeMenuCtx(key, app);
            }
        }
    } catch (hresult_error const& e) {
        ctxScope.fail();
        Log(L"[ctx] %ls hook hresult 0x%08X", tag, (unsigned)e.code().value);
    } catch (...) {
        ctxScope.fail();
        LogUnknownException(__LINE__);
    }
}

// AllAppsControl::OnContextRequested（RVA 0xE4BF0）：展开分类后的磁贴网格右键。
static void __cdecl AllAppsCtx_Hook(void* self, void* senderPtr, void* argsPtr) {
    HookCallScope scope;
    if (!scope.running || !g_allAppsCtxOrig) {
        if (g_allAppsCtxOrig) g_allAppsCtxOrig(self, senderPtr, argsPtr);
        return;
    }
    w11perf::Add("hook.allAppsCtx.calls", 1);
    HandleGridCtx(L"allapps", argsPtr);
    g_allAppsCtxOrig(self, senderPtr, argsPtr);
}

// UniversalTileContainer::OnContextRequested（RVA 0x1F0310）：分类展开面板中的磁贴右键。
static void __cdecl UnivTileCtx_Hook(void* self, void* senderPtr, void* argsPtr) {
    HookCallScope scope;
    if (!scope.running || !g_univTileCtxOrig) {
        if (g_univTileCtxOrig) g_univTileCtxOrig(self, senderPtr, argsPtr);
        return;
    }
    w11perf::Add("hook.univTileCtx.calls", 1);
    HandleGridCtx(L"univtile", argsPtr);
    g_univTileCtxOrig(self, senderPtr, argsPtr);
}

// 从元素（Button 'SeeAllButton' 或其子元素）向上找到 AllAppsGroupViewModel 数据上下文并解析分类 key
static std::wstring ResolveGroupKeyFromElement(void* abiPtr) {
    if (!abiPtr) return L"";
    wux::DependencyObject cur{nullptr};
    try { cur = Borrow<wux::DependencyObject>(abiPtr); } catch (...) { return L""; }
    for (int d = 0; d < 16 && cur; d++) {
        if (auto fe = cur.try_as<wux::FrameworkElement>()) {
            auto dc = fe.DataContext();
            if (dc && ClassOfObj(dc) == L"StartMenu.AllAppsGroupViewModel") {
                std::wstring k = KeyFromGroupVmAbi(winrt::get_abi(dc));
                if (!k.empty()) return k;
            }
        }
        try { cur = wuxm::VisualTreeHelper::GetParent(cur); } catch (...) { cur = nullptr; }
    }
    return L"";
}

// CategoryControl::SeeAllButtonTapped（RVA 0x1213B0）：指针点击/触摸分类卡片底部标签。
// 原生实现：先调用 OnCategoryOpened(this) 展开分类，再把 TappedRoutedEventArgs.Handled 置 true。
// 现在改为：点击标签文字直接打开该分类的「重命名分类」对话框，不再展开分类（不调用原函数）。
// 展开分类仍可用：卡片右键菜单「打开分类」、卡片右下角「更多」堆叠方块（原生）、键盘激活标签（SeeAllButtonClicked 原生保留）。
static void __cdecl SeeAllTapped_Hook(void* self, void* senderPtr, void* argsPtr) {
    HookCallScope scope;
    if (!scope.running) {
        if (g_seeAllTappedOrig) g_seeAllTappedOrig(self, senderPtr, argsPtr);
        return;
    }
    w11perf::Add("hook.seeAllTapped.calls", 1);
    {
    w11perf::Scope extraScope("hook.seeAllTapped.extra");
    try {
        void* s0 = senderPtr ? *(void**)senderPtr : nullptr;
        std::wstring key = ResolveGroupKeyFromElement(s0);
        if (!key.empty()) {
            RecordCcImpl(key, self, nullptr, L"tap");   // 记录 key -> CategoryControl 实现对象 this
            // 标记事件已处理：阻止同一 Tapped 继续冒泡触发展开/其他处理器
            try {
                void* a0 = argsPtr ? *(void**)argsPtr : nullptr;
                auto args = Borrow<wuxi::TappedRoutedEventArgs>(a0);
                if (args) args.Handled(true);
            } catch (hresult_error const& e) { Log(L"[label] handled hr 0x%08X", (unsigned)e.code().value); } catch (...) { LogUnknownException(__LINE__); }
            Log(L"[label] tap on category label -> rename dialog key=%ls", key.c_str());
            PostUi([key]() { ShowRenameDialog(key); });
            return;
        }
        Log(L"[label] tap on category label: key unresolved, fallback to native");
    } catch (hresult_error const& e) {
        extraScope.fail();
        Log(L"[label] hook hresult 0x%08X", (unsigned)e.code().value);
    } catch (...) {
        extraScope.fail();
        LogUnknownException(__LINE__);
    }
    }
    if (g_seeAllTappedOrig) g_seeAllTappedOrig(self, senderPtr, argsPtr);
}

// CategoryControl::OnApplyTemplate（RVA 0x11D01C）：卡片模板应用时记录 key -> 实现对象 this。
// CategoryControl 是 C++/WinRT 可组合类型，实现对象 [this+8] 是其内部 XAML FrameworkElement 对象
// （原生 OnCategoryOpened 也是读 [this+8] 取 DataContext），借它拿到 AllAppsGroupViewModel 并解析 key。
static void __cdecl ApplyTpl_Hook(void* self, void* a2, void* a3) {
    HookCallScope scope;
    if (g_applyTplOrig) g_applyTplOrig(self, a2, a3);
    if (!scope.running) return;
    w11perf::Add("hook.applyTpl.calls", 1);
    w11perf::Scope extraScope("hook.applyTpl.extra");
    try {
        std::wstring k = KeyFromCategoryImpl(self);
        if (!k.empty()) {
            std::lock_guard<std::recursive_mutex> lk(g_cfgMu);
            auto it = g_ccImplByKey.find(k);
            if (it == g_ccImplByKey.end() || it->second != self) {
                g_ccImplByKey[k] = self;
                Log(L"[card] impl mapped key=%ls impl=%p (apply)", k.c_str(), self);
            }
            // Template reapplied: drop cached label/badge elements for this card.
            g_cardTreeCache.erase(k);
        }
    } catch (...) { extraScope.fail(); LogUnknownException(__LINE__); }
}

static void __cdecl CategoryCtx_Hook(void* self, void* senderPtr, void* argsPtr) {
    HookCallScope scope;
    if (!scope.running) {
        if (g_ccCtxOrig) g_ccCtxOrig(self, senderPtr, argsPtr);
        return;
    }
    w11perf::Add("hook.categoryCtx.calls", 1);
    bool handled = false;
    {
    w11perf::Scope extraScope("hook.categoryCtx.extra");
    try {
        void* s0 = senderPtr ? *(void**)senderPtr : nullptr;
        void* a0 = argsPtr ? *(void**)argsPtr : nullptr;
        wux::UIElement sender{nullptr};
        if (s0) {
            wf::IInspectable insp{nullptr};
            winrt::copy_from_abi(insp, s0);
            try { sender = insp.try_as<wux::UIElement>(); } catch (...) { LogUnknownException(__LINE__); }
        }
        wuxi::ContextRequestedEventArgs args{nullptr};
        if (a0) {
            wf::IInspectable ai{nullptr};
            winrt::copy_from_abi(ai, a0);
            try { args = ai.try_as<wuxi::ContextRequestedEventArgs>(); } catch (...) { LogUnknownException(__LINE__); }
        }
        Log(L"[ctx] cc sender=%p class=%ls args=%p", winrt::get_abi(sender), ClassOfObj(sender).c_str(), winrt::get_abi(args));
        if (sender && args) {
            HitInfo hi;
            bool hit = ResolveHit(sender, hi);
            Log(L"[ctx] cc hit=%d key='%ls' app='%ls' card=%p", hit ? 1 : 0, hi.key.c_str(), hi.appName.c_str(), winrt::get_abi(hi.card));
            if (hit && self) {   // 记录 key -> CategoryControl 实现对象 this（「打开分类」菜单项用）
                RecordCcImpl(hi.key, self, winrt::get_abi(hi.card), L"ctx");
            }
            if (hit) {
                if (!hi.appName.empty()) {
                    // 磁贴：交给原生菜单（以管理员身份运行 / 打开文件位置 / 卸载…），并登记以便追加二级菜单
                    ArmNativeMenuCtx(hi.key, hi.appName);
                } else {
                    args.Handled(true);
                    wf::Point pt{0, 0};
                    try { args.TryGetPosition(sender, pt); } catch (...) { LogUnknownException(__LINE__); }
                    if (auto fe = sender.try_as<wux::FrameworkElement>()) {
                        handled = true;
                        auto key = hi.key;
                        PostUi([fe, pt, key]() { ShowCardMenu(fe, pt, key, L""); });
                    }
                }
            }
        }
    } catch (hresult_error const& e) {
        extraScope.fail();
        Log(L"[ctx] category hook hresult 0x%08X", (unsigned)e.code().value);
    } catch (...) {
        extraScope.fail();
        LogUnknownException(__LINE__);
    }
    }
    if (!handled && g_ccCtxOrig) g_ccCtxOrig(self, senderPtr, argsPtr);
}

static void __cdecl FrameCtx_Hook(void* self, void* senderPtr, void* argsPtr) {
    HookCallScope scope;
    if (!scope.running) {
        if (g_frameCtxOrig) g_frameCtxOrig(self, senderPtr, argsPtr);
        return;
    }
    w11perf::Add("hook.frameCtx.calls", 1);
    bool handled = false;
    {
    w11perf::Scope extraScope("hook.frameCtx.extra");
    Log(L"[ctx] frame hook self=%p senderPtr=%p argsPtr=%p", self, senderPtr, argsPtr);
    try {
        void* argsAbi = argsPtr ? *(void**)argsPtr : nullptr;
        if (argsAbi) {
            wuxi::ContextRequestedEventArgs args{nullptr};
            {
                wf::IInspectable ai{nullptr};
                winrt::copy_from_abi(ai, argsAbi);
                try { args = ai.try_as<wuxi::ContextRequestedEventArgs>(); } catch (...) { LogUnknownException(__LINE__); }
            }
            auto src = args ? args.OriginalSource() : nullptr;
            auto srcDo = src ? src.try_as<wux::DependencyObject>() : nullptr;
            Log(L"[ctx] frame src=%p class=%ls do=%p", winrt::get_abi(src), ClassOfObj(src).c_str(), winrt::get_abi(srcDo));
            if (srcDo) {
                HitInfo hi;
                bool hit = ResolveHit(srcDo, hi);
                Log(L"[ctx] frame hit=%d key='%ls' app='%ls' card=%p", hit ? 1 : 0, hi.key.c_str(), hi.appName.c_str(), winrt::get_abi(hi.card));
                if (hit && hi.card) {
                    if (!hi.appName.empty()) {
                        // 磁贴：交给原生菜单，登记上下文以便追加二级菜单
                        ArmNativeMenuCtx(hi.key, hi.appName);
                    } else {
                        // 若此前记录过「内部 XAML 对象 -> CategoryControl 实现对象」，顺手补一次 key -> impl 映射
                        {
                            void* feAbi = winrt::get_abi(hi.card);
                            void* impl = nullptr;
                            {
                                std::lock_guard<std::recursive_mutex> lk(g_cfgMu);
                                auto it = g_implByInner.find(feAbi);
                                if (it != g_implByInner.end()) impl = it->second;
                            }
                            if (impl && KeyFromCategoryImpl(impl) == hi.key) RecordCcImpl(hi.key, impl, feAbi, L"frame");
                        }
                        args.Handled(true);
                        wf::Point pt{0, 0};
                        try { args.TryGetPosition(hi.card, pt); } catch (...) { LogUnknownException(__LINE__); }
                        handled = true;
                        auto fe = hi.card;
                        auto key = hi.key;
                        PostUi([fe, pt, key]() { ShowCardMenu(fe, pt, key, L""); });
                    }
                } else if (!hit && hi.appName.empty()) {
                    // 只有「全部」区域的空白/卡片间隙才弹「新建分类…」；其他区域交回原生
                    std::wstring chain;
                    if (IsInAllAppsArea(srcDo, &chain)) {
                        if (auto fe = src.try_as<wux::FrameworkElement>()) {
                            wf::Point pt{0, 0};
                            try { args.TryGetPosition(fe, pt); } catch (...) { LogUnknownException(__LINE__); }
                            args.Handled(true);
                            handled = true;
                            Log(L"[ctx] blank-area new-category menu queued chain=%ls", chain.c_str());
                            PostUi([fe, pt]() { ShowBlankAreaMenu(fe, pt); });
                        }
                    } else {
                        Log(L"[ctx] blank-area ignored (not AllApps) chain=%ls", chain.c_str());
                    }
                }
            }
        }
    } catch (hresult_error const& e) {
        extraScope.fail();
        Log(L"[ctx] frame hook hresult 0x%08X", (unsigned)e.code().value);
    } catch (...) {
        extraScope.fail();
        LogUnknownException(__LINE__);
    }
    }
    if (!handled && g_frameCtxOrig) g_frameCtxOrig(self, senderPtr, argsPtr);
}

// ============================================================ UI 线程调度
static LRESULT CALLBACK CallWndProc(int code, WPARAM wp, LPARAM lp) {
    if (code == HC_ACTION) {
        const CWPSTRUCT* cwp = (const CWPSTRUCT*)lp;
        if (cwp->message == g_runMsg) {
            std::function<void()> task;
            {
                std::lock_guard<std::mutex> lk(g_taskMu);
                task = g_uiTask;
            }
            if (task) {
                try { task(); } catch (hresult_error const& e) { Log(L"[ui] task hresult 0x%08X", (unsigned)e.code().value); } catch (...) { LogUnknownException(__LINE__); }
            }
        }
    }
    return CallNextHookEx(nullptr, code, wp, lp);
}
static bool RunOnUiThread(HWND core, std::function<void()> task, DWORD timeoutMs) {
    std::lock_guard<std::mutex> seq(g_uiSeq);
    w11perf::Scope sendScope("ui.send");
    if (!core || !IsWindow(core)) { sendScope.fail(); return false; }
    DWORD tid = GetWindowThreadProcessId(core, nullptr);
    if (!tid) { sendScope.fail(); return false; }
    {
        std::lock_guard<std::mutex> lk(g_taskMu);
        g_uiTask = std::move(task);
    }
    bool ok = false;
    HHOOK hook = SetWindowsHookExW(WH_CALLWNDPROC, CallWndProc, nullptr, tid);
    if (hook) {
        DWORD_PTR result = 0;
        LRESULT r = SendMessageTimeoutW(core, g_runMsg, 0, 0, SMTO_ABORTIFHUNG | SMTO_NORMAL, timeoutMs, &result);
        UnhookWindowsHookEx(hook);
        ok = r != 0;
    }
    {
        std::lock_guard<std::mutex> lk(g_taskMu);
        g_uiTask = nullptr;
    }
    if (!ok) sendScope.fail();
    return ok;
}
static bool IsStartCoreWindow(HWND hwnd) {
    DWORD pid = 0;
    GetWindowThreadProcessId(hwnd, &pid);
    if (pid != GetCurrentProcessId()) return false;
    wchar_t cls[128]{};
    if (!GetClassNameW(hwnd, cls, 128)) return false;
    return wcscmp(cls, L"Windows.UI.Core.CoreWindow") == 0;
}
static HWND FindCoreWindow() {
    struct Ctx { HWND found; } ctx{nullptr};
    EnumWindows([](HWND h, LPARAM lp) -> BOOL {
        if (IsStartCoreWindow(h)) { ((Ctx*)lp)->found = h; return FALSE; }
        return TRUE;
    }, (LPARAM)&ctx);
    return ctx.found;
}

static void LogStateSummary() {
    std::wstring s;
    {
        std::lock_guard<std::recursive_mutex> lk(g_cfgMu);
        wchar_t buf[256];
        swprintf(buf, 256, L"native=%d apps=%d customs=%d ", (int)g_nativeNames.size(), (int)g_appRegistry.PresentCount(), (int)g_cfg.customs.size());
        s = buf;
        for (auto const& kv : g_nativeNames) {
            swprintf(buf, 256, L"[cat:%d='%ls'] ", kv.first, kv.second.c_str());
            s += buf;
        }
        for (auto const& kv : g_customGroups) {
            void* gabi = *(void**)(&kv.second);
            swprintf(buf, 256, L"{%ls abi=%p} ", kv.first.c_str(), gabi);
            s += buf;
        }
    }
    if (s != g_lastSummary) {
        g_lastSummary = s;
        Log(L"[state] %ls", s.c_str());
    }
}
// 对话框打开时的灰色遮罩（Popup 里的 Rectangle SmokeLayerBackground）原生铺满整个窗口(1680x1002)，
// 比开始菜单亚克力面板（Border AcrylicBorder，834x866 圆角 8）大一圈，四角露出灰色方角，很难看。
// 这里把遮罩改成与开始菜单面板完全贴合（位置/尺寸/圆角一致）。
static bool ConstrainSmokeLayer() {
    auto w = wux::Window::Current();
    if (!w) return false;
    auto content = w.Content();
    if (!content) return false;
    // 1) 找亚克力面板（Border name='AcrylicBorder'）：屏幕坐标 + 尺寸 + 圆角
    double px = 0, py = 0, pw = 0, ph = 0, radius = 8;
    bool found = false;
    {
        std::vector<wux::DependencyObject> st;
        st.push_back(content);
        int guard = 0;
        while (!st.empty() && guard++ < 4000 && !found) {
            auto node = st.back(); st.pop_back();
            try {
                if (auto fe = node.try_as<wux::FrameworkElement>()) {
                    if (std::wstring(fe.Name().c_str()) == L"AcrylicBorder") {
                        pw = fe.ActualWidth();
                        ph = fe.ActualHeight();
                        wf::Point p = fe.TransformToVisual(nullptr).TransformPoint(wf::Point{0, 0});
                        px = p.X;
                        py = p.Y;
                        try { if (auto b = node.try_as<wuxc::Border>()) radius = b.CornerRadius().TopLeft; } catch (...) { LogUnknownException(__LINE__); }
                        found = (pw > 100 && ph > 100);
                    }
                }
            } catch (...) { LogUnknownException(__LINE__); }
            if (found) break;
            int n = 0; try { n = wuxm::VisualTreeHelper::GetChildrenCount(node); } catch (...) { LogUnknownException(__LINE__); }
            for (int i = n - 1; i >= 0; i--) { try { auto ch = wuxm::VisualTreeHelper::GetChild(node, i); if (ch) st.push_back(ch); } catch (...) { LogUnknownException(__LINE__); } }
        }
    }
    if (!found) return false;
    // 2) 把遮罩约束到面板范围
    bool applied = false;
    auto popups = wuxm::VisualTreeHelper::GetOpenPopups(w);
    for (auto const& p : popups) {
        try {
            auto ch = p.Child();
            if (!ch) continue;
            auto rect = ch.try_as<wuxs::Rectangle>();
            if (!rect) continue;
            if (std::wstring(rect.Name().c_str()) != L"SmokeLayerBackground") continue;
            rect.HorizontalAlignment(wux::HorizontalAlignment::Left);
            rect.VerticalAlignment(wux::VerticalAlignment::Top);
            rect.Width(pw);
            rect.Height(ph);
            rect.Margin(wux::Thickness{px, py, 0, 0});
            rect.RadiusX(radius);
            rect.RadiusY(radius);
            applied = true;
        } catch (...) { LogUnknownException(__LINE__); }
    }
    if (applied) Log(L"[dlg] smoke constrained to panel pos=(%.0f,%.0f) size=(%.0f,%.0f) r=%.1f", px, py, pw, ph, radius);
    return applied;
}

static void Tick(int tick) {
    if (g_state.load(std::memory_order_acquire) != (int)DllState::Running) return;
    if (!g_supportedVersion) return;
    w11perf::Scope tickScope("tick.total");
    w11perf::Tick();
    InstallWindowEventsOnce();
    // 对话框打开：ShowAsync 返回时灰罩弹层可能还没创建好，此后每个 tick 重试一次，成功即停
    if (g_pendingDialogOp && !g_smokeApplied) {
        try { if (ConstrainSmokeLayer()) g_smokeApplied = true; } catch (...) { LogUnknownException(__LINE__); }
    }
    // 脏标记驱动：配置变更时立即重放；其余靠读取钩子 + 低频兜底
    bool dirty = g_dirty.load();
    uint64_t now = GetTickCount64();
    if (dirty || (now - g_lastApplyMs.load() > 900)) {
        try { ApplyPass(); if (dirty) g_dirty.store(false); } catch (hresult_error const& e) { Log(L"[tick] ApplyPass hresult 0x%08X", (unsigned)e.code().value); } catch (...) { LogUnknownException(__LINE__); }
    }
    // 视觉层：开始菜单可见时每个 tick 都跑（原生约 90s 会就地重建分组，越早纠正闪动窗口越短）；
    // 菜单收起时视觉树无人看，降频到每 2 秒兜底一次，避免后台空转占 CPU。
    // 注意 IsWindowVisible 对 UWP CoreWindow 一直是 true（关闭后窗口仍"可见"），
    // 只能用「前台窗口是否属于本进程」判断开始菜单当前是否真的展开着。
    HWND fg = GetForegroundWindow();
    DWORD fgPid = 0;
    if (fg) GetWindowThreadProcessId(fg, &fgPid);
    bool visible = (fgPid == GetCurrentProcessId()) || g_menuVisible;
    // 开始菜单收起（CoreWindow 不可见）时，原生 ContentDialog 的弹层不会跟着下沉，
    // 还会在重开开始菜单时再次出现 —— 这里主动 Hide 掉。
    // 文件选择器打开时会短暂失去前台，那时（g_pendingPickOp 非空）不要误关。
    if (g_pendingDialogOp && g_currentDialog && !g_menuVisible && !g_pendingPickOp) {
        HideCurrentDialog(L"menu hidden (corewindow invisible)");
    }
    if (visible || (tick % 8) == 0) {
        try { VisualPass(); } catch (hresult_error const& e) { Log(L"[tick] VisualPass hresult 0x%08X", (unsigned)e.code().value); } catch (...) { LogUnknownException(__LINE__); }
    }
    if (w11perf::Enabled()) {
        w11perf::Gauge("runtime.state", (double)g_state.load(std::memory_order_acquire));
        w11perf::Gauge("runtime.hookActive", (double)g_hookActive.load(std::memory_order_acquire));
        w11perf::Gauge("runtime.worker", g_workerThread ? 1.0 : 0.0);
        w11perf::Gauge("runtime.menuVisible", visible ? 1.0 : 0.0);
    }
    if ((tick % 40) == 0) {
        static int lastVisible = -1;
        if ((int)visible != lastVisible) {
            lastVisible = (int)visible;
            Log(L"[tick] menu visible=%d (visual pass %ls)", visible ? 1 : 0, visible ? L"every tick" : L"every 2s");
        }
        LogStateSummary();
    }
}

// ============================================================ 安装 Hook
static void ResolveFunctions() {
    if (!g_supportedVersion) {
        Log(L"[hook] StartMenu.dll version is not the supported 2610.22004.400.0; skipping internal function resolution");
        return;
    }
    if (SigCheck(RVA_GET_CATEGORYID, SIG_GET_CATEGORYID, 8)) g_getCategoryId = (GetCatIdFn)(g_base + RVA_GET_CATEGORYID);
    else Log(L"[hook] signature mismatch: get_CategoryId");
    if (SigCheck(RVA_GET_APPS, SIG_GET_APPS, 8)) g_getApps = (GetObjFn)(g_base + RVA_GET_APPS);
    else Log(L"[hook] signature mismatch: get_Apps");
    if (SigCheck(RVA_CATEGORIZED_GROUPS, SIG_CATEGORIZED_GROUPS, 8)) g_getCatGroups = (GetObjFn)(g_base + RVA_CATEGORIZED_GROUPS);
    else Log(L"[hook] signature mismatch: CategorizedGroups");
    if (SigCheck(RVA_TILEVM_GET_NAME, SIG_TILEVM_GET_NAME, 8)) g_tileGetName = (GetDisplayNameFn)(g_base + RVA_TILEVM_GET_NAME);
    else Log(L"[hook] signature mismatch: tile get_DisplayName");
    if (SigCheck(RVA_SUITEVM_GET_NAME, SIG_SUITEVM_GET_NAME, 8)) g_suiteGetName = (GetDisplayNameFn)(g_base + RVA_SUITEVM_GET_NAME);
    else Log(L"[hook] signature mismatch: suite get_DisplayName");
    if (SigCheck(RVA_GET_DISPLAYNAME, SIG_GET_DISPLAYNAME, 8)) g_getDisplayNameOrig = (GetDisplayNameFn)(g_base + RVA_GET_DISPLAYNAME);
    else Log(L"[hook] signature mismatch: group get_DisplayName");
    if (SigCheck(RVA_GET_ZOOMED_NAME, SIG_GET_ZOOMED_NAME, 8)) g_getZoomedNameOrig = (GetDisplayNameFn)(g_base + RVA_GET_ZOOMED_NAME);
    else Log(L"[hook] signature mismatch: group get_ZoomedOutDisplayName");
    if (SigCheck(RVA_ON_CATEGORY_OPENED, SIG_ON_CATEGORY_OPENED, 8)) g_onCategoryOpened = (OnCategoryOpenedFn)(g_base + RVA_ON_CATEGORY_OPENED);
    else Log(L"[hook] signature mismatch: CategoryControl::OnCategoryOpened");
    if (SigCheck(RVA_CREATE_INSTANCE, SIG_CREATE_INSTANCE, 8)) {
        // 通过 DllGetActivationFactory 获取 IAllAppsGroupViewModelFactory（factory+8）
        HMODULE mod = GetModuleHandleW(L"StartMenu.dll");
        using DgafFn = HRESULT(__stdcall*)(HSTRING, void**);
        auto dgaf = mod ? (DgafFn)GetProcAddress(mod, "DllGetActivationFactory") : nullptr;
        if (dgaf) {
            HSTRING cls = nullptr;
            static const wchar_t kGroupClass[] = L"StartMenu.AllAppsGroupViewModel";
            if (SUCCEEDED(WindowsCreateString(kGroupClass, (UINT32)wcslen(kGroupClass), &cls))) {
                void* factory = nullptr;
                HRESULT hr = dgaf(cls, &factory);
                WindowsDeleteString(cls);
                if (hr == 0 && factory) {
                    void** vt = nullptr;
                    if (MemReadable((BYTE*)factory + 8, sizeof(void*))) {
                        vt = *(void***)((BYTE*)factory + 8);
                    }
                    bool ok = false;
                    if (vt && MemReadable(vt, sizeof(void*) * 7)) {
                        BYTE* target = (BYTE*)vt[6];
                        if (target >= g_base && target < g_base + g_startMenuSize &&
                            (DWORD)(target - g_base) == RVA_CREATE_INSTANCE) {
                            ok = true;
                        }
                    }
                    if (ok) {
                        g_groupFactoryObj = factory; // 持有引用，进程生命周期
                        g_createSelf = (BYTE*)factory + 8;
                        g_createInst = (CreateInstFn)vt[6];
                        Log(L"[hook] group factory ok self=%p", g_createSelf);
                    } else {
                        Log(L"[hook] factory vtable mismatch vt=%p", vt);
                    }
                } else {
                    Log(L"[hook] DllGetActivationFactory failed hr=0x%08X", (unsigned)hr);
                }
            }
        }
    } else {
        Log(L"[hook] signature mismatch: CreateInstance");
    }
    Log(L"[hook] resolved: getCategoryId=%p getApps=%p catGroups=%p tileName=%p suiteName=%p createInst=%p",
        g_getCategoryId, g_getApps, g_getCatGroups, g_tileGetName, g_suiteGetName, g_createInst);
}

// ============================================================ 原生重建兜底
// StartMenu 会周期性从真实分类数据重建 CategorizedGroups，把内存态的改动还原。
// UI 每次读取 CategorizedGroups 时，在交给 XAML 之前补齐改动，尽量避免中间态被渲染。
static int32_t __stdcall CatGroups_Hook(void* self, void** out) {
    HookCallScope scope;
    if (!g_getCatGroupsOrig) return (int32_t)0x80004005;
    if (!scope.running) return g_getCatGroupsOrig(self, out);
    w11perf::Add("hook.catGroups.calls", 1);
    int32_t hr = g_getCatGroupsOrig(self, out);
    w11perf::Scope extraScope("hook.catGroups.extra");
    static std::atomic<uint32_t> busy{0};
    if (hr >= 0 && out && busy.exchange(1) == 0) {
        if (GetTickCount64() - g_lastApplyMs.load() > 120) {
            try { ApplyPass(); } catch (hresult_error const& e) { extraScope.fail(); Log(L"[gg] apply hr 0x%08X", (unsigned)e.code().value); } catch (...) { extraScope.fail(); LogUnknownException(__LINE__); }
        }
        busy.store(0);
    }
    return hr;
}

static void InstallHooks() {
    if (!g_supportedVersion) {
        Log(L"[hook] unsupported/unknown StartMenu.dll version; all hooks skipped (safe degrade: UI stays native)");
        return;
    }
    int rc = (int)MH_Initialize();
    Log(L"[hook] MH_Initialize=%d", rc);
    if (rc == 0) g_mhInitialized = true;
    auto tryHook = [](DWORD rva, BYTE const* sig, LPVOID detour, LPVOID* orig, char const* name) {
        if (!SigCheck(rva, sig, 8)) { Log(L"[hook] skip %S (signature mismatch)", name); return; }
        int c = (int)MH_CreateHook(g_base + rva, detour, orig);
        if (c != 0) Log(L"[hook] MH_CreateHook %S rc=%d", name, c);
        else Log(L"[hook] hooked %S at rva 0x%X", name, (unsigned)rva);
    };
    tryHook(RVA_GET_DISPLAYNAME, SIG_GET_DISPLAYNAME, (LPVOID)&GetDisplayName_Hook, (LPVOID*)&g_getDisplayNameOrig, "get_DisplayName");
    tryHook(RVA_GET_ZOOMED_NAME, SIG_GET_ZOOMED_NAME, (LPVOID)&GetZoomedName_Hook, (LPVOID*)&g_getZoomedNameOrig, "get_ZoomedOutDisplayName");
    tryHook(RVA_CC_ON_CTX, SIG_CC_ON_CTX, (LPVOID)&CategoryCtx_Hook, (LPVOID*)&g_ccCtxOrig, "CategoryControl::OnContextRequested");
    tryHook(RVA_FRAME_ON_CTX, SIG_FRAME_ON_CTX, (LPVOID)&FrameCtx_Hook, (LPVOID*)&g_frameCtxOrig, "StartBlendedFlexFrame::OnContextRequested");
    tryHook(RVA_ALLAPPS_ON_CTX, SIG_ALLAPPS_ON_CTX, (LPVOID)&AllAppsCtx_Hook, (LPVOID*)&g_allAppsCtxOrig, "AllAppsControl::OnContextRequested");
    tryHook(RVA_UNIVTILE_ON_CTX, SIG_UNIVTILE_ON_CTX, (LPVOID)&UnivTileCtx_Hook, (LPVOID*)&g_univTileCtxOrig, "UniversalTileContainer::OnContextRequested");
    tryHook(RVA_CREATE_MENU_FLYOUT, SIG_CREATE_MENU_FLYOUT, (LPVOID)&CreateMenuFlyout_Hook, (LPVOID*)&g_createMenuFlyoutOrig, "CreateMenuFlyout");
    tryHook(RVA_SEEALL_TAPPED, SIG_SEEALL_TAPPED, (LPVOID)&SeeAllTapped_Hook, (LPVOID*)&g_seeAllTappedOrig, "CategoryControl::SeeAllButtonTapped");
    tryHook(RVA_CC_ON_APPLY_TEMPLATE, SIG_CC_ON_APPLY_TEMPLATE, (LPVOID)&ApplyTpl_Hook, (LPVOID*)&g_applyTplOrig, "CategoryControl::OnApplyTemplate");
    // 关键：让 ApplyPass 走 trampoline，并在每次读取分组时补齐改动
    if (SigCheck(RVA_CATEGORIZED_GROUPS, SIG_CATEGORIZED_GROUPS, 8)) {
        int c = (int)MH_CreateHook(g_base + RVA_CATEGORIZED_GROUPS, (LPVOID)&CatGroups_Hook, (LPVOID*)&g_getCatGroupsOrig);
        if (c == 0 && g_getCatGroupsOrig) {
            g_getCatGroups = g_getCatGroupsOrig;
            Log(L"[hook] hooked CategorizedGroups (rebuild guard) at rva 0x%X orig=%p", (unsigned)RVA_CATEGORIZED_GROUPS, g_getCatGroupsOrig);
        } else {
            Log(L"[hook] MH_CreateHook CategorizedGroups rc=%d", c);
        }
    } else {
        Log(L"[hook] skip CategorizedGroups (signature mismatch)");
    }
    int e = (int)MH_EnableHook(MH_ALL_HOOKS);
    Log(L"[hook] MH_EnableHook=%d", e);
}

// ============================================================ 入口 / 线程 / 生命周期
static void ResetRuntimeStateForInit() {
    std::lock_guard<std::recursive_mutex> lk(g_cfgMu);
    g_base = nullptr;
    g_startMenuSize = 0;
    g_supportedVersion = false;
    g_coreHwnd.store(nullptr);
    g_menuVisible = true;
    g_runMsg = 0;
    { std::lock_guard<std::mutex> t(g_taskMu); g_uiTask = nullptr; }
    g_customPtrToKey.clear();
    g_customGroups.clear();
    g_lastCatGroupsVec = nullptr;
    g_ccImplByKey.clear();
    g_implByInner.clear();
    g_dirtyKeys.clear();
    g_nativeNames.clear();
    g_appRegistry.Clear();
    g_appVms.clear();
    g_cardTreeCache.clear();
    w11ui::ResetCardSyncState();
    g_activeMenu = nullptr;
    g_pendingDialogOp = nullptr;
    g_currentDialog = nullptr;
    g_dialogHiding = false;
    g_pickerBusy.store(false);
    g_pendingPickOp = nullptr;
    ClearImageCache();
    g_lastSummary.clear();
    g_smokeApplied = false;
    g_dlgFgTimer = nullptr;
    // g_windowEventsInstalled / event tokens are managed by RevokeWindowEventsOnThread
    // on the UI thread during uninstall; resetting the flag here without revoking
    // would duplicate handlers on same-process re-initialization.
    g_hookActive.store(0);
    g_lastApplyMs.store(0);
    g_getDisplayNameOrig = nullptr;
    g_getZoomedNameOrig = nullptr;
    g_getCategoryId = nullptr;
    g_getApps = nullptr;
    g_getCatGroups = nullptr;
    g_getCatGroupsOrig = nullptr;
    g_tileGetName = nullptr;
    g_suiteGetName = nullptr;
    g_createInst = nullptr;
    g_createSelf = nullptr;
    g_ccCtxOrig = nullptr;
    g_frameCtxOrig = nullptr;
    g_allAppsCtxOrig = nullptr;
    g_univTileCtxOrig = nullptr;
    g_seeAllTappedOrig = nullptr;
    g_applyTplOrig = nullptr;
    g_onCategoryOpened = nullptr;
    g_createMenuFlyoutOrig = nullptr;
}

static void StopUiResourcesOnThread() {
    RevokeWindowEventsOnThread();
    try { if (g_dlgFgTimer) g_dlgFgTimer.Stop(); } catch (hresult_error const& e) { Log(L"[life] stop timer hresult 0x%08X", (unsigned)e.code().value); } catch (...) { Log(L"[life] stop timer failed (unknown exception)"); }
    g_dlgFgTimer = nullptr;
    if (g_currentDialog && g_pendingDialogOp) {
        try { g_currentDialog.Hide(); } catch (hresult_error const& e) { Log(L"[life] hide dialog hresult 0x%08X", (unsigned)e.code().value); } catch (...) { Log(L"[life] hide dialog failed (unknown exception)"); }
    }
    g_pendingDialogOp = nullptr;
    g_currentDialog = nullptr;
    g_dialogHiding = false;
    g_smokeApplied = false;
    g_activeMenu = nullptr;
}

static void StopUiResources() {
    HWND core = g_coreHwnd.load();
    if (core && IsWindow(core)) {
        DWORD tid = GetWindowThreadProcessId(core, nullptr);
        if (tid && tid == GetCurrentThreadId()) {
            StopUiResourcesOnThread();
            return;
        }
        if (RunOnUiThread(core, []() { StopUiResourcesOnThread(); }, 1500)) return;
        Log(L"[life] UI thread busy/unavailable; timer will self-stop on next tick");
        return;
    }
    StopUiResourcesOnThread();
}

static DWORD WINAPI WorkerMain();
static DWORD WINAPI WorkerThread(LPVOID) {
    try {
        return WorkerMain();
    } catch (winrt::hresult_error const& e) {
        Log(L"[life] worker unhandled hresult 0x%08X", (unsigned)e.code().value);
    } catch (...) {
        Log(L"[life] worker unhandled exception");
    }
    // Unexpected worker exit: mark Failed so Initialize refuses re-init until a
    // successful W11Cat_Uninstall cleans up hooks/UI resources.
    int cur = g_state.load(std::memory_order_acquire);
    if (cur == (int)DllState::Initializing || cur == (int)DllState::Running) {
        int expected = cur;
        g_state.compare_exchange_strong(expected, (int)DllState::Failed, std::memory_order_acq_rel);
    }
    return 1;
}

static DWORD WINAPI WorkerMain() {
    ResetRuntimeStateForInit();
    // 路径
    wchar_t buf[MAX_PATH];
    std::wstring local;
    if (GetEnvironmentVariableW(L"LOCALAPPDATA", buf, MAX_PATH)) local = buf;
    else local = L"C:\\ProgramData";
    std::wstring dataDir = local + L"\\Win11StartCategoryStudio";
    CreateDirectoryW(dataDir.c_str(), nullptr);
    g_cfgPath = dataDir + L"\\config.json";
    // 日志设置（由安装脚本写入 settings.json）：是否开启、目录、文件名
    bool logEnabled = true;
    std::wstring logDir = dataDir + L"\\logs";
    std::wstring logName = L"w11cat.log";
    bool settingsUnsafe = false;
    {
        std::string raw;
        if (ReadFileUtf8(dataDir + L"\\settings.json", raw, 64 * 1024)) {
            JVal root;
            bool parsed = JParseDocument(raw, root) && root.t == JVal::T::Obj;
            if (parsed) {
                JVal const* lv = root.get("log");
                if (lv && lv->t == JVal::T::Obj) {
                    JVal const* en = lv->get("enabled");
                    if (en && en->t == JVal::T::Bool) logEnabled = en->b;
                    std::string d = lv->str("dir");
                    if (!d.empty()) {
                        std::wstring nd = SafeLocalPath(U82W(d), 900);
                        if (nd.empty()) settingsUnsafe = true; else logDir = nd;
                    }
                    std::string f = lv->str("file");
                    if (!f.empty()) {
                        std::wstring nf = U82W(f);
                        bool bad = nf.empty() || nf.size() > 64 || nf == L"." || nf == L"..";
                        for (wchar_t c : nf) {
                            if (c < 0x20 || wcschr(L"\\/:*?\"<>|", c)) { bad = true; break; }
                        }
                        if (bad) settingsUnsafe = true; else logName = nf;
                    }
                }
            } else {
                settingsUnsafe = true;
            }
        }
    }
    if (logEnabled) {
        if (!CreateDirectoryW(logDir.c_str(), nullptr) && GetLastError() != ERROR_ALREADY_EXISTS) {
            logEnabled = false;
        }
    }
    if (logEnabled) {
        if ((logDir + L"\\" + logName).size() > 900 || !OpenLogFile(logDir, logName)) logEnabled = false;
    }
    Log(L"==== w11cat v%ls attach pid=%lu ====", W11CAT_PRODUCT_VERSION, GetCurrentProcessId());
    w11perf::Init(dataDir);
    if (settingsUnsafe) Log(L"[cfg] settings.json contains unsafe/invalid fields; defaults used for those fields");
    {
        std::lock_guard<std::recursive_mutex> lk(g_cfgMu);
        ConfigLoadStatus loadStatus = LoadConfigLocked();
        Log(L"[cfg] loaded status=%d readOnly=%d customs=%d renames=%d icons=%d appDest=%d",
            (int)loadStatus, (int)g_configReadOnly, (int)g_cfg.customs.size(), (int)g_cfg.renames.size(), (int)g_cfg.icons.size(), (int)g_cfg.appDest.size());
    }
    for (int i = 0; i < 150 && !g_base; i++) {
        if (g_stopEvent && WaitForSingleObject(g_stopEvent, 0) == WAIT_OBJECT_0) break;
        g_base = (BYTE*)GetModuleHandleW(L"StartMenu.dll");
        if (!g_base) {
            if (g_stopEvent) WaitForSingleObject(g_stopEvent, 100); else Sleep(100);
        }
    }
    if (!g_base) {
        Log(L"[init] StartMenu.dll not loaded or stop requested, abort");
        w11perf::Shutdown();
        int expected = (int)DllState::Initializing;
        g_state.compare_exchange_strong(expected, (int)DllState::Unloaded);
        return 0;
    }
    Log(L"[init] StartMenu.dll base=%p", g_base);
    ProbeStartMenuModuleInfo();
    g_runMsg = RegisterWindowMessageW(L"W11CatStudio.RunMsg");
    ResolveFunctions();
    InstallHooks();
    {
        int expected = (int)DllState::Initializing;
        if (!g_state.compare_exchange_strong(expected, (int)DllState::Running, std::memory_order_acq_rel)) {
            Log(L"[life] stop requested during init (state=%d); worker exit", expected);
            w11perf::Shutdown();
            return 0;
        }
    }
    Log(L"[life] running");
    HWND core = nullptr;
    int tick = 0;
    while (g_state.load(std::memory_order_acquire) == (int)DllState::Running) {
        if (g_stopEvent && WaitForSingleObject(g_stopEvent, 0) == WAIT_OBJECT_0) break;
        if (core && !IsWindow(core)) core = nullptr;
        if (!core) core = FindCoreWindow();
        if (core) {
            g_coreHwnd.store(core);
            int t = tick;
            RunOnUiThread(core, [t]() {
                if (g_state.load(std::memory_order_acquire) == (int)DllState::Running) Tick(t);
            }, 2500);
        }
        tick++;
        if (g_stopEvent) {
            if (WaitForSingleObject(g_stopEvent, 250) == WAIT_OBJECT_0) break;
        } else {
            Sleep(250);
        }
    }
    Log(L"[life] worker loop exit");
    w11perf::Shutdown();
    return 0;
}

static bool StartWorkerLocked() {
    DllState st = (DllState)g_state.load(std::memory_order_acquire);
    if (st == DllState::Running || st == DllState::Initializing) return true;
    if (!w11life::CanInitialize(st)) {
        Log(L"[life] refuse re-init while previous worker/uninstall incomplete (state=%d)", (int)st);
        return false;
    }
    if (g_workerThread) {
        // Defensive: only discard a handle that is already signaled.
        if (WaitForSingleObject(g_workerThread, 0) != WAIT_OBJECT_0) {
            Log(L"[life] previous worker still alive; refuse re-init");
            return false;
        }
        CloseHandle(g_workerThread);
        g_workerThread = nullptr;
        g_workerThreadId = 0;
    }
    if (!g_stopEvent) g_stopEvent = CreateEventW(nullptr, TRUE, FALSE, nullptr);
    if (!g_stopEvent) return false;
    ResetEvent(g_stopEvent);
    g_state.store((int)DllState::Initializing, std::memory_order_release);
    HANDLE th = CreateThread(nullptr, 0, WorkerThread, nullptr, 0, nullptr);
    if (!th) { g_state.store((int)DllState::Unloaded, std::memory_order_release); return false; }
    g_workerThread = th;
    g_workerThreadId = GetThreadId(th);
    return true;
}

extern "C" __declspec(dllexport) BOOL W11Cat_Initialize() {
    std::lock_guard<std::mutex> lk(g_lifeMu);
    bool ok = StartWorkerLocked();
    Log(L"[life] W11Cat_Initialize -> %d (state=%d)", ok ? 1 : 0, g_state.load(std::memory_order_acquire));
    return ok ? TRUE : FALSE;
}

// Read-only lifecycle state accessor (values match w11life::State). Intended for
// diagnostics/tests; does not expose any mutation capability.
extern "C" __declspec(dllexport) int W11Cat_GetLifecycleState() {
    return g_state.load(std::memory_order_acquire);
}

extern "C" __declspec(dllexport) void W11Cat_Uninstall() {
    std::lock_guard<std::mutex> lk(g_lifeMu);
    DllState st = (DllState)g_state.load(std::memory_order_acquire);
    if (st == DllState::Unloaded) {
        if (g_workerThread) {
            DWORD w = WaitForSingleObject(g_workerThread, 0);
            if (w == WAIT_OBJECT_0) {
                CloseHandle(g_workerThread);
                g_workerThread = nullptr;
                g_workerThreadId = 0;
            } else {
                Log(L"[life] uninstall (unloaded) sees live worker; refuse to drop handle");
                g_state.store((int)DllState::Failed, std::memory_order_release);
                return;
            }
        }
        CloseLogFile();
        return;
    }
    if (st == DllState::Stopped) {
        CloseLogFile(); // idempotent repeated call after a completed uninstall
        return;
    }
    if (st == DllState::Running || st == DllState::Initializing) {
        Log(L"[life] W11Cat_Uninstall begin (state=%d)", (int)st);
    } else {
        Log(L"[life] W11Cat_Uninstall retry (state=%d)", (int)st);
    }
    // 卸载顺序：
    //  1) 置 Stopping（Hook 回调转为直接转发原函数，PostUi 拒绝新任务）
    //  2) 发停止信号；禁用 Hook 入口；停止 UI 资源
    //  3) 等待 worker 退出（超时/失败 -> Failed，保留线程句柄以便重试，绝不 CloseHandle）
    //  4) 等待在途 Hook 回调全部退出
    //  5) MH_Uninitialize，关闭日志，进入 Stopped
    g_state.store((int)DllState::Stopping, std::memory_order_release);
    if (g_stopEvent) SetEvent(g_stopEvent);
    if (g_mhInitialized) MH_DisableHook(MH_ALL_HOOKS);
    StopUiResources();
    if (g_workerThread) {
        if (g_workerThreadId == GetCurrentThreadId()) {
            // Calling uninstall from inside the worker cannot join itself; keep handle.
            g_state.store((int)DllState::Failed, std::memory_order_release);
            Log(L"[life] uninstall called on worker thread; cannot join, state=Failed");
            return;
        }
        DWORD w = WaitForSingleObject(g_workerThread, 15000);
        if (w == WAIT_OBJECT_0) {
            CloseHandle(g_workerThread);
            g_workerThread = nullptr;
            g_workerThreadId = 0;
            Log(L"[life] worker stopped");
        } else {
            // Never close a handle to a thread that may still be running, and keep
            // the record so a repeated W11Cat_Uninstall can retry the join.
            g_state.store((int)DllState::Failed, std::memory_order_release);
            Log(L"[life] worker stop %ls wait=%lu; thread handle retained for retry (DLL must remain loaded)",
                w == WAIT_TIMEOUT ? L"TIMEOUT" : (w == WAIT_FAILED ? L"WAIT_FAILED" : L"UNEXPECTED"), w);
            return;
        }
    }
    for (int i = 0; i < 500 && g_hookActive.load(std::memory_order_acquire) > 0; i++) Sleep(10);
    int active = g_hookActive.load(std::memory_order_acquire);
    if (active > 0) {
        g_state.store((int)DllState::Failed, std::memory_order_release);
        Log(L"[life] hook callbacks still active=%d; refuse MH_Uninitialize, retry required", active);
        return;
    }
    if (g_mhInitialized) {
        int rc = (int)MH_Uninitialize();
        if (rc != 0) {
            g_state.store((int)DllState::Failed, std::memory_order_release);
            Log(L"[life] MH_Uninitialize=%d failed; retry required", rc);
            return;
        }
        g_mhInitialized = false;
        Log(L"[life] MH_Uninitialize=0");
    }
    Log(L"[life] uninstall done (state=Stopped)");
    CloseLogFile();
    g_state.store((int)DllState::Stopped, std::memory_order_release);
}

BOOL WINAPI DllMain(HINSTANCE hinst, DWORD reason, LPVOID reserved) {
    if (reason == DLL_PROCESS_ATTACH) {
        DisableThreadLibraryCalls(hinst);
        // DllMain 只做最小工作：创建停止事件并启动 worker 线程（路径/配置/Hook 均在 worker 内完成）。
        StartWorkerLocked();
    } else if (reason == DLL_PROCESS_DETACH) {
        // 不在这里做复杂清理（loader lock）。宿主应先调用 W11Cat_Uninstall 再卸载 DLL；
        // 这里仅发出停止信号，尽量减少 detach 后线程继续运行。
        if (reserved == nullptr && g_stopEvent) SetEvent(g_stopEvent);
    }
    return TRUE;
}

#include "ui/category_card_sync.h"
#include "core/log.h"
#include "core/perf.h"
#include "model/card_layout.h"
#include "model/startmenu_classes.h"
#include "platform/winrt_class.h"
#include <mutex>

using namespace winrt;
namespace wf = winrt::Windows::Foundation;
namespace wfc = winrt::Windows::Foundation::Collections;
namespace wuxc = winrt::Windows::UI::Xaml::Controls;
using w11platform::ClassOfObj;
using w11sm::IsTileClass;

namespace w11ui {
namespace {

std::mutex g_stackMu;
std::map<std::wstring, wf::IInspectable> g_stackCache;

bool SameVector(wfc::IVector<wf::IInspectable> const& vec,
                std::vector<wf::IInspectable> const& items) {
    uint32_t cur = vec.Size();
    if (cur != (uint32_t)items.size()) return false;
    for (uint32_t i = 0; i < cur; i++) {
        auto e = vec.GetAt(i);
        if (!e || winrt::get_abi(e) != winrt::get_abi(items[i])) return false;
    }
    return true;
}

// Incremental vector rewrite: remove obsolete items, move/insert missing ones in
// order, trim extra tail items. Never clears the collection wholesale, so a
// transient failure cannot leave an empty card / overflow stack.
void ApplyVectorItems(wfc::IVector<wf::IInspectable> const& vec,
                      std::vector<wf::IInspectable> const& items, bool& changed) {
    changed = false;
    std::vector<void*> wantAbis;
    wantAbis.reserve(items.size());
    for (auto const& o : items) wantAbis.push_back(o ? winrt::get_abi(o) : nullptr);

    for (uint32_t i = vec.Size(); i > 0; i--) {
        auto e = vec.GetAt(i - 1);
        void* a = e ? winrt::get_abi(e) : nullptr;
        bool keep = false;
        for (void* w : wantAbis) {
            if (w && w == a) { keep = true; break; }
        }
        if (!keep) { vec.RemoveAt(i - 1); changed = true; }
    }
    for (uint32_t i = 0; i < (uint32_t)items.size(); i++) {
        void* want = wantAbis[i];
        if (i < vec.Size()) {
            auto e = vec.GetAt(i);
            if (e && winrt::get_abi(e) == want) continue;
            for (uint32_t j = vec.Size(); j > i; j--) {
                auto ej = vec.GetAt(j - 1);
                if (ej && winrt::get_abi(ej) == want) { vec.RemoveAt(j - 1); break; }
            }
            vec.InsertAt(i, items[i]);
            changed = true;
        } else {
            vec.Append(items[i]);
            changed = true;
        }
    }
    while (vec.Size() > (uint32_t)items.size()) {
        vec.RemoveAt(vec.Size() - 1);
        changed = true;
    }
}

// Returns true when the vector now matches `items` (including no-op), false on
// any WinRT failure. On failure, tries to restore the previous content
// incrementally; `previousOut` (when non-null) receives the content before a
// successful rewrite so a caller can roll back a multi-collection update.
bool SyncVectorItems(wfc::IVector<wf::IInspectable> const& vec,
                     std::vector<wf::IInspectable> const& items, bool& changed,
                     std::vector<wf::IInspectable>* previousOut = nullptr) {
    changed = false;
    std::vector<wf::IInspectable> backup;
    bool haveBackup = false;
    try {
        if (SameVector(vec, items)) return true;
        uint32_t cur = vec.Size();
        backup.reserve(cur);
        for (uint32_t i = 0; i < cur; i++) backup.push_back(vec.GetAt(i));
        haveBackup = true;
        ApplyVectorItems(vec, items, changed);
        if (changed && previousOut) *previousOut = backup;
        return true;
    } catch (hresult_error const& e) {
        Log(L"[card] vector sync failed hresult 0x%08X", (unsigned)e.code().value);
        if (haveBackup) {
            try {
                bool dummy = false;
                ApplyVectorItems(vec, backup, dummy);
            } catch (...) {
                Log(L"[card] vector rollback failed (unknown exception)");
            }
        }
        changed = false;
        return false;
    } catch (...) {
        Log(L"[card] vector sync failed (unknown exception)");
        if (haveBackup) {
            try {
                bool dummy = false;
                ApplyVectorItems(vec, backup, dummy);
            } catch (...) {
                Log(L"[card] vector rollback failed (unknown exception)");
            }
        }
        changed = false;
        return false;
    }
}

} // namespace

void ResetCardSyncState() {
    std::lock_guard<std::mutex> lk(g_stackMu);
    g_stackCache.clear();
    w11perf::Gauge("cache.stack", 0.0);
}

void ForgetCardSyncKey(std::wstring const& key) {
    std::lock_guard<std::mutex> lk(g_stackMu);
    if (g_stackCache.erase(key) > 0) {
        w11perf::Gauge("cache.stack", (double)g_stackCache.size());
    }
}

void SyncCardItems(wuxc::ItemsControl const& ic, std::wstring const& key,
                   CardSnapshotProvider const& snapshot) {
    CardSyncSnapshot snap = snapshot(key);
    if (!snap.dirty) {
        w11perf::Add("card.sync.notDirty", 1);
        return;
    }
    w11perf::Scope syncScope("card.sync");

    wf::IInspectable cachedStack{nullptr};
    {
        w11perf::Scope cacheScope("card.cacheLookup");
        std::lock_guard<std::mutex> lk(g_stackMu);
        auto itCache = g_stackCache.find(key);
        if (itCache != g_stackCache.end()) cachedStack = itCache->second;
    }

    wfc::IObservableVector<wf::IInspectable> ov{nullptr};
    {
        w11perf::Scope sourceScope("card.getSource");
        auto src = ic.ItemsSource();
        ov = src.try_as<wfc::IObservableVector<wf::IInspectable>>();
    }
    if (!ov) {
        w11perf::Add("card.fail.noSource", 1);
        syncScope.fail();
        return;
    }

    std::vector<w11card::SeqItem> curSeq;
    std::vector<wf::IInspectable> opaqueObjs;
    uint32_t unknownTiles = 0;
    auto addPreviewItem = [&](wf::IInspectable const& el) {
        if (!el) return;
        std::wstring cls = ClassOfObj(el);
        if (IsTileClass(cls)) {
            auto it = snap.abiToId.find(winrt::get_abi(el));
            if (it != snap.abiToId.end()) {
                w11card::SeqItem s;
                s.kind = w11card::SeqItem::Kind::Tile;
                s.appId = it->second;
                curSeq.push_back(s);
                return;
            }
            if (cls == L"StartMenu.AllAppsTileViewModel") {
                // Unmappable regular tile: never leave it as a blank slot.
                unknownTiles++;
                return;
            }
            // SuiteTile / preview wrapper: preserve as opaque nested item.
        }
        w11card::SeqItem s;
        s.kind = w11card::SeqItem::Kind::Nested;
        s.opaqueId = (uint32_t)opaqueObjs.size();
        opaqueObjs.push_back(el);
        curSeq.push_back(s);
    };

    wf::IInspectable stackObj{nullptr};
    bool stackFound = false;
    bool stackReadFailed = false;
    {
        w11perf::Scope classifyScope("card.classify");
        uint32_t cur = ov.Size();
        w11perf::Add("card.preview.items", cur);
        for (uint32_t i = 0; i < cur; i++) {
            auto el = ov.GetAt(i);
            std::wstring cls = ClassOfObj(el);
            if (w11sm::IsOverflowStackClass(cls)) {
                if (!stackFound) {
                    stackFound = true;
                    stackObj = el;
                    w11perf::Add("card.preview.stackObjects", 1);
                    // Flatten the native overflow stack items into the effective preview order.
                    w11perf::Scope stackReadScope("card.stackRead");
                    try {
                        auto iv = el.try_as<wfc::IVector<wf::IInspectable>>();
                        if (!iv) {
                            stackReadFailed = true;
                            stackReadScope.fail();
                            w11perf::Add("card.fail.stackRead", 1);
                            Log(L"[card] stack read failed key=%ls reason=not-vector", key.c_str());
                            break;
                        }
                        uint32_t inner = iv.Size();
                        w11perf::Add("card.stackReadItems", inner);
                        for (uint32_t k = 0; k < inner; k++) addPreviewItem(iv.GetAt(k));
                    } catch (hresult_error const& e) {
                        stackReadFailed = true;
                        stackReadScope.fail();
                        w11perf::Add("card.fail.stackRead", 1);
                        Log(L"[card] stack read failed key=%ls hresult 0x%08X", key.c_str(), (unsigned)e.code().value);
                        break;
                    } catch (...) {
                        stackReadFailed = true;
                        stackReadScope.fail();
                        w11perf::Add("card.fail.stackRead", 1);
                        Log(L"[card] stack read failed key=%ls unknown exception", key.c_str());
                        break;
                    }
                    continue;
                }
                // Any additional nested vector is treated as an opaque nested item.
            }
            addPreviewItem(el);
        }
        w11perf::Add("card.preview.nested", opaqueObjs.size());
        w11perf::Add("card.preview.unknownTiles", unknownTiles);
    }
    if (stackReadFailed) {
        // Keep the previous valid ItemsSource/stack entirely: a failed read is
        // never interpreted as removed apps or used to overwrite live content.
        syncScope.fail();
        return;
    }
    if (!stackObj) stackObj = cachedStack;
    if (stackFound && stackObj) {
        std::lock_guard<std::mutex> lk(g_stackMu);
        g_stackCache[key] = stackObj;
        w11perf::Gauge("cache.stack", (double)g_stackCache.size());
    }
    wfc::IVector<wf::IInspectable> stackVec{nullptr};
    {
        w11perf::Scope stackLookupScope("card.stackLookup");
        if (stackObj) {
            try { stackVec = stackObj.try_as<wfc::IVector<wf::IInspectable>>(); } catch (...) { stackVec = nullptr; }
        }
    }
    if (stackObj && !stackVec) {
        // The native stack collection could not be obtained; do not degrade a
        // >4-item card to four tiles or drop its hidden items.
        w11perf::Add("card.fail.stackLookup", 1);
        Log(L"[card] stack lookup failed key=%ls reason=not-vector", key.c_str());
        syncScope.fail();
        return;
    }
    bool hasUsableStack = stackVec != nullptr;

    w11card::CardLayout plan;
    {
        w11perf::Scope planScope("card.plan");
        plan = w11card::PlanCardLayout(curSeq, snap.desiredIds, hasUsableStack);
    }
    std::vector<wf::IInspectable> topObjs;
    std::vector<wf::IInspectable> overflowObjs;
    {
        w11perf::Scope resolveScope("card.resolve");
        auto resolveItems = [&](std::vector<w11card::SeqItem> const& seq) {
            std::vector<wf::IInspectable> out;
            for (auto const& it : seq) {
                if (it.kind == w11card::SeqItem::Kind::Tile) {
                    auto f = snap.desiredVms.find(it.appId);
                    if (f != snap.desiredVms.end() && f->second) out.push_back(f->second);
                } else if (it.opaqueId < opaqueObjs.size() && opaqueObjs[it.opaqueId]) {
                    out.push_back(opaqueObjs[it.opaqueId]);
                }
            }
            return out;
        };
        topObjs = resolveItems(plan.topSlots);
        overflowObjs = resolveItems(plan.overflowItems);
    }

    bool changed = false;
    bool stackChanged = false;
    std::vector<wf::IInspectable> oldStack;
    if (plan.overflow && stackVec) {
        w11perf::Scope stackWriteScope("card.stackWrite");
        if (!SyncVectorItems(stackVec, overflowObjs, stackChanged, &oldStack)) {
            stackWriteScope.fail();
            syncScope.fail();
            w11perf::Add("card.fail.stackWrite", 1);
            return;
        }
        if (stackChanged) {
            w11perf::Add("card.stackChanged", 1);
            changed = true;
        }
    }
    std::vector<wf::IInspectable> target = topObjs;
    if (plan.overflow && stackObj) target.push_back(stackObj);

    bool sameTop = false;
    {
        w11perf::Scope compareScope("card.topCompare");
        sameTop = SameVector(ov, target);
    }
    if (!sameTop) {
        w11perf::Scope writeScope("card.itemsWrite");
        bool topChanged = false;
        if (!SyncVectorItems(ov, target, topChanged)) {
            writeScope.fail();
            syncScope.fail();
            w11perf::Add("card.fail.topWrite", 1);
            Log(L"[card] sync failed key=%ls (top-level update rolled back if possible)", key.c_str());
            if (stackChanged && stackVec) {
                bool dummy = false;
                if (!SyncVectorItems(stackVec, oldStack, dummy)) {
                    Log(L"[card] stack rollback failed key=%ls", key.c_str());
                }
            }
            return;
        }
        if (topChanged) {
            changed = true;
            w11perf::Add("card.topChanged", 1);
        }
    } else {
        w11perf::Add("card.unchanged", 1);
    }
    if (changed) {
        w11perf::Add("card.changed", 1);
        uint32_t nestedInTop = 0;
        for (auto const& it : plan.topSlots) if (it.kind == w11card::SeqItem::Kind::Nested) nestedInTop++;
        std::wstring suffix = unknownTiles ? (L", droppedUnknown=" + std::to_wstring(unknownTiles)) : L"";
        Log(L"[card] sync key=%ls top=%u nested=%u overflow=%d overflowItems=%u (desired=%u%ls)",
            key.c_str(), (unsigned)topObjs.size(), nestedInTop, plan.overflow ? 1 : 0,
            (unsigned)overflowObjs.size(), (unsigned)snap.desiredIds.size(), suffix.c_str());
    }
}

} // namespace w11ui

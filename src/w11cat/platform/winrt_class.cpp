#include "platform/winrt_class.h"
#include "core/perf.h"

namespace w11platform {

std::wstring ClassOfAbi(void* abi) {
    if (!abi) return L"";
    w11perf::Scope perfScope("winrt.class_abi");
    try {
        winrt::Windows::Foundation::IInspectable insp{nullptr};
        winrt::copy_from_abi(insp, abi);
        return std::wstring(winrt::get_class_name(insp).c_str());
    } catch (...) { return L""; }
}

std::wstring ClassOfObj(winrt::Windows::Foundation::IInspectable const& o) {
    try {
        if (!o) return L"";
        w11perf::Scope perfScope("winrt.class_obj");
        return std::wstring(winrt::get_class_name(o).c_str());
    } catch (...) { return L""; }
}

} // namespace w11platform

// Platform layer: WinRT object type-name helpers shared by UI/integration modules.
#pragma once
#include <string>
#include <winrt/Windows.Foundation.h>

namespace w11platform {

// Runtime class name of a WinRT object referenced by raw ABI pointer / smart pointer.
// Returns empty string for null or on failure (never throws).
std::wstring ClassOfAbi(void* abi);
std::wstring ClassOfObj(winrt::Windows::Foundation::IInspectable const& o);

} // namespace w11platform

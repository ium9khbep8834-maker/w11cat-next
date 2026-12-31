// Pure Start Menu view-model class classification (no WinRT headers, unit-testable).
#pragma once
#include <string>

namespace w11sm {

// Regular app tiles and legacy suite-tile view models that represent app-like items.
inline bool IsTileClass(std::wstring const& cls) {
    return cls == L"StartMenu.AllAppsTileViewModel" ||
           cls == L"StartMenu.AllAppsSuiteTileViewModel";
}

// Native nested overflow/folder vector object (IObservableVector<IAllAppsItemViewModel>).
inline bool IsOverflowStackClass(std::wstring const& cls) {
    return !IsTileClass(cls) && cls.find(L"IObservableVector") != std::wstring::npos;
}

} // namespace w11sm

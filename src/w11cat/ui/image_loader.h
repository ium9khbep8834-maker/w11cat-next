#pragma once
#include <string>
#include <winrt/Windows.UI.Xaml.Media.Imaging.h>

// Decodes a user-supplied icon file with resource limits and returns a cached
// SoftwareBitmapSource (nullptr on failure; reasons are logged without paths).
winrt::Windows::UI::Xaml::Media::Imaging::SoftwareBitmapSource GetImageSource(std::wstring const& path);
std::wstring ImageFileSignature(std::wstring const& path);
void ClearImageCache();

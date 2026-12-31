#include "ui/image_loader.h"
#include "core/log.h"
#include "core/perf.h"
#include "image_limits.h"
#include "platform/file_utils.h"

#include <windows.h>
#include <wincodec.h>
#include <wrl/client.h>
#undef GetCurrentTime
#include <winrt/base.h>
#include <winrt/Windows.Graphics.Imaging.h>
#include <winrt/Windows.Security.Cryptography.h>
#include <winrt/Windows.UI.Xaml.Media.Imaging.h>

#include <map>
#include <string>
#include <vector>

namespace wgi = winrt::Windows::Graphics::Imaging;
namespace wuxmi = winrt::Windows::UI::Xaml::Media::Imaging;

namespace {
std::map<std::wstring, wuxmi::SoftwareBitmapSource> g_imgCache;

bool DecodeImageToSoftwareBitmap(std::wstring const& path, wgi::SoftwareBitmap& out, std::wstring& why) {
    using Microsoft::WRL::ComPtr;
    std::wstring safe = SafeLocalPath(path, 1024);
    if (safe.empty()) { why = L"unsafe path"; return false; }
    WIN32_FILE_ATTRIBUTE_DATA fad{};
    if (!GetFileAttributesExW(safe.c_str(), GetFileExInfoStandard, &fad)) { why = L"file missing"; return false; }
    if (fad.dwFileAttributes & (FILE_ATTRIBUTE_DIRECTORY | FILE_ATTRIBUTE_REPARSE_POINT)) { why = L"not a regular file"; return false; }
    ULONGLONG fsz = ((ULONGLONG)fad.nFileSizeHigh << 32) | fad.nFileSizeLow;
    if (!w11img::FileSizeAllowed(fsz)) { why = L"file size exceeds limit or empty"; return false; }
    ComPtr<IWICImagingFactory> factory;
    HRESULT hr = CoCreateInstance(CLSID_WICImagingFactory, nullptr, CLSCTX_INPROC_SERVER, IID_PPV_ARGS(&factory));
    if (FAILED(hr)) { why = L"WIC factory failed"; return false; }
    ComPtr<IWICBitmapDecoder> decoder;
    hr = factory->CreateDecoderFromFilename(safe.c_str(), nullptr, GENERIC_READ, WICDecodeMetadataCacheOnDemand, &decoder);
    if (FAILED(hr)) { why = L"unsupported or malformed image"; return false; }
    UINT frameCount = 0;
    if (FAILED(decoder->GetFrameCount(&frameCount)) || frameCount == 0) { why = L"image has no frames"; return false; }
    ComPtr<IWICBitmapFrameDecode> frame;
    hr = decoder->GetFrame(0, &frame);
    if (FAILED(hr)) { why = L"frame decode failed"; return false; }
    UINT w = 0, h = 0;
    if (FAILED(frame->GetSize(&w, &h))) { why = L"size query failed"; return false; }
    if (!w11img::DimensionsAllowed((uint64_t)w, (uint64_t)h)) { why = L"dimensions/pixel count exceed limit"; return false; }
    ComPtr<IWICFormatConverter> conv;
    hr = factory->CreateFormatConverter(&conv);
    if (FAILED(hr)) { why = L"format converter failed"; return false; }
    hr = conv->Initialize(frame.Get(), GUID_WICPixelFormat32bppPBGRA, WICBitmapDitherTypeNone, nullptr, 0.0, WICBitmapPaletteTypeCustom);
    if (FAILED(hr)) { why = L"pixel format conversion failed"; return false; }
    ComPtr<IWICBitmapSource> src = conv;
    if (w > 64 || h > 64) {
        ComPtr<IWICBitmapScaler> scaler;
        if (SUCCEEDED(factory->CreateBitmapScaler(&scaler)) &&
            SUCCEEDED(scaler->Initialize(conv.Get(), 64, 64, WICBitmapInterpolationModeFant))) {
            src = scaler;
            w = 64;
            h = 64;
        }
    }
    uint64_t stride64 = (uint64_t)w * 4;
    uint64_t bytes64 = stride64 * h;
    if (w == 0 || h == 0 || bytes64 > 1024 * 1024) { why = L"decoded buffer size invalid"; return false; }
    std::vector<BYTE> pixels((size_t)bytes64);
    hr = src->CopyPixels(nullptr, (UINT)stride64, (UINT)bytes64, pixels.data());
    if (FAILED(hr)) { why = L"CopyPixels failed"; return false; }
    try {
        auto ibuf = winrt::Windows::Security::Cryptography::CryptographicBuffer::CreateFromByteArray(pixels);
        out = wgi::SoftwareBitmap::CreateCopyFromBuffer(ibuf, wgi::BitmapPixelFormat::Bgra8, (int32_t)w, (int32_t)h, wgi::BitmapAlphaMode::Premultiplied);
        return out != nullptr;
    } catch (winrt::hresult_error const& e) {
        why = L"SoftwareBitmap create failed";
        Log(L"[icon] SoftwareBitmap failed 0x%08X", (unsigned)e.code().value);
        return false;
    } catch (...) {
        why = L"SoftwareBitmap create failed";
        Log(L"[icon] SoftwareBitmap failed (unknown exception)");
        return false;
    }
}
} // namespace

std::wstring ImageFileSignature(std::wstring const& path) {
    WIN32_FILE_ATTRIBUTE_DATA fad{};
    if (!GetFileAttributesExW(path.c_str(), GetFileExInfoStandard, &fad)) return L"0";
    return std::to_wstring(fad.ftLastWriteTime.dwLowDateTime) + L":" + std::to_wstring(fad.nFileSizeLow);
}

wuxmi::SoftwareBitmapSource GetImageSource(std::wstring const& path) {
    w11perf::Scope perfScope("image.get");
    std::wstring safe = SafeLocalPath(path, 1024);
    if (safe.empty()) return nullptr;
    std::wstring key = safe + L"|" + ImageFileSignature(safe);
    auto it = g_imgCache.find(key);
    if (it != g_imgCache.end()) return it->second;
    if (!FileExistsW(safe)) return nullptr;
    wgi::SoftwareBitmap sb{nullptr};
    std::wstring why;
    if (!DecodeImageToSoftwareBitmap(safe, sb, why)) {
        Log(L"[icon] decode failed: %ls", why.c_str());
        return nullptr;
    }
    try {
        wuxmi::SoftwareBitmapSource src;
        src.SetBitmapAsync(sb);
        if (g_imgCache.size() >= w11img::kMaxCacheEntries) g_imgCache.clear();
        g_imgCache[key] = src;
        w11perf::Gauge("cache.image", (double)g_imgCache.size());
        return src;
    } catch (winrt::hresult_error const& e) {
        Log(L"[icon] SetBitmapAsync failed 0x%08X", (unsigned)e.code().value);
        return nullptr;
    } catch (...) {
        Log(L"[icon] SetBitmapAsync failed (unknown exception)");
        return nullptr;
    }
}

void ClearImageCache() {
    g_imgCache.clear();
    w11perf::Gauge("cache.image", 0.0);
}

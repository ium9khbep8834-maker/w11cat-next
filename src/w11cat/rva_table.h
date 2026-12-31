// Central RVA + machine-code signature table for the only supported StartMenu.dll
// build (2610.22004.400.0 / Windows 11 26H2 26300). Unknown versions or signature
// mismatches skip hooks instead of touching unknown memory.
#pragma once
#include <windows.h>

namespace w11rva {

inline constexpr wchar_t kSupportedStartMenuVersion[] = L"2610.22004.400.0";

// Function RVAs (x64) and first 8 bytes of expected machine code.
inline constexpr DWORD RVA_GET_DISPLAYNAME = 0x054460;
inline constexpr BYTE  SIG_GET_DISPLAYNAME[8] = {0x40,0x53,0x48,0x83,0xEC,0x30,0x48,0x8B};

inline constexpr DWORD RVA_GET_ZOOMED_NAME = 0x0F9570;
inline constexpr BYTE  SIG_GET_ZOOMED_NAME[8] = {0x40,0x53,0x48,0x83,0xEC,0x20,0x48,0x8B};

inline constexpr DWORD RVA_CC_ON_CTX = 0x11DDC0;
inline constexpr BYTE  SIG_CC_ON_CTX[8] = {0x40,0x55,0x53,0x56,0x57,0x41,0x54,0x41};

inline constexpr DWORD RVA_FRAME_ON_CTX = 0x18FF24;
inline constexpr BYTE  SIG_FRAME_ON_CTX[8] = {0x48,0x89,0x5C,0x24,0x20,0x55,0x56,0x57};

inline constexpr DWORD RVA_ALLAPPS_ON_CTX = 0x0E4BF0;
inline constexpr BYTE  SIG_ALLAPPS_ON_CTX[8] = {0x48,0x89,0x5C,0x24,0x20,0x55,0x56,0x57};

inline constexpr DWORD RVA_UNIVTILE_ON_CTX = 0x1F0310;
inline constexpr BYTE  SIG_UNIVTILE_ON_CTX[8] = {0x48,0x89,0x5C,0x24,0x20,0x55,0x56,0x57};

inline constexpr DWORD RVA_CREATE_MENU_FLYOUT = 0x213560;
inline constexpr BYTE  SIG_CREATE_MENU_FLYOUT[8] = {0x40,0x55,0x53,0x56,0x57,0x41,0x56,0x48};

inline constexpr DWORD RVA_SEEALL_TAPPED = 0x1213B0;
inline constexpr BYTE  SIG_SEEALL_TAPPED[8] = {0x48,0x89,0x5C,0x24,0x10,0x57,0x48,0x83};

inline constexpr DWORD RVA_ON_CATEGORY_OPENED = 0x11DC6C;
inline constexpr BYTE  SIG_ON_CATEGORY_OPENED[8] = {0x40,0x53,0x48,0x83,0xEC,0x40,0x48,0x8B};

inline constexpr DWORD RVA_CC_ON_APPLY_TEMPLATE = 0x11D01C;
inline constexpr BYTE  SIG_CC_ON_APPLY_TEMPLATE[8] = {0x48,0x89,0x5C,0x24,0x10,0x48,0x89,0x74};

inline constexpr DWORD RVA_GET_CATEGORYID = 0x0F8EC0;
inline constexpr BYTE  SIG_GET_CATEGORYID[8] = {0x48,0x83,0xEC,0x28,0x48,0x8D,0x41,0x50};

inline constexpr DWORD RVA_GET_APPS = 0x0F8E00;
inline constexpr BYTE  SIG_GET_APPS[8] = {0x48,0x89,0x5C,0x24,0x10,0x57,0x48,0x83};

inline constexpr DWORD RVA_CATEGORIZED_GROUPS = 0x2D4150;
inline constexpr BYTE  SIG_CATEGORIZED_GROUPS[8] = {0x40,0x53,0x48,0x83,0xEC,0x20,0x48,0x8B};

inline constexpr DWORD RVA_TILEVM_GET_NAME = 0x10D0C0;
inline constexpr BYTE  SIG_TILEVM_GET_NAME[8] = {0x40,0x53,0x48,0x83,0xEC,0x20,0x48,0x8B};

inline constexpr DWORD RVA_SUITEVM_GET_NAME = 0x0FCE30;
inline constexpr BYTE  SIG_SUITEVM_GET_NAME[8] = {0x40,0x53,0x48,0x83,0xEC,0x20,0x48,0x8B};

inline constexpr DWORD RVA_CREATE_INSTANCE = 0x0F0770;
inline constexpr BYTE  SIG_CREATE_INSTANCE[8] = {0x4C,0x8B,0xDC,0x53,0x48,0x83,0xEC,0x40};

// Global data addresses (validated against module bounds + readable pages before deref).
inline constexpr DWORD RVA_GLOBAL_RESOLVER = 0x472658;
inline constexpr DWORD RVA_GLOBAL_ALLAPPS = 0x472628;

} // namespace w11rva

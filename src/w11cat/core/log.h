#pragma once
#include <windows.h>
#include <string>
#include <cstddef>

void Log(const wchar_t* fmt, ...);
// Opens/rotates the UTF-8 logger under logDir\logName. Returns false if it cannot open.
bool OpenLogFile(std::wstring const& logDir, std::wstring const& logName);
void CloseLogFile();

// Standalone Win32 host contract. Use a private, never activated desktop; do
// not create visible windows on the interactive user desktop or launch Motif.
#include <windows.h>

#include <cstdio>
#include <string>

#include "../../../windows/runner/desktop_lyric_window.h"

int main() {
  const std::wstring name =
      L"MotifLyricsTest" + std::to_wstring(GetCurrentProcessId());
  HDESK original = GetThreadDesktop(GetCurrentThreadId());
  HDESK desktop =
      CreateDesktopW(name.c_str(), nullptr, nullptr, 0, GENERIC_ALL, nullptr);
  if (!desktop || !SetThreadDesktop(desktop)) return 1;
  HWND main = CreateWindowExW(0, L"STATIC", L"test owner", WS_OVERLAPPEDWINDOW,
                              0, 0, 200, 120, nullptr, nullptr,
                              GetModuleHandleW(nullptr), nullptr);
  if (!main) return 2;
  const std::vector<uint8_t> pixels(32 * 16 * 4, 255);
  int result = [&]() {
    DesktopLyricWindow lyrics(main, []() {});
    if (lyrics.Present(1, 4096, 16, pixels, {}, 80, false)) return 3;
    if (!lyrics.Present(2, 32, 16, pixels, {0, 0, 8, 16}, 80, false)) return 4;
    const HWND hwnd = FindWindowW(L"MotifDesktopLyricOverlay", nullptr);
    if (!hwnd || GetWindow(hwnd, GW_OWNER) || !IsWindowVisible(hwnd)) return 5;
    const LONG_PTR required =
        WS_EX_TOPMOST | WS_EX_NOACTIVATE | WS_EX_TOOLWINDOW | WS_EX_LAYERED;
    if ((GetWindowLongPtrW(hwnd, GWL_EXSTYLE) & required) != required) return 6;
    if (SendMessageW(hwnd, WM_MOUSEACTIVATE, 0, 0) != MA_NOACTIVATE) return 7;
    ShowWindow(main, SW_MINIMIZE);
    if (!IsIconic(main) || !IsWindowVisible(hwnd) ||
        !lyrics.Highlight(2, {0, 0, 16, 16}))
      return 8;
    if (!lyrics.Present(3, 16, 32, pixels, {0, 0, 16, 4}, 100, true)) return 9;
    RECT r{};
    GetWindowRect(hwnd, &r);
    if (r.right - r.left != 16 || r.bottom - r.top != 32 ||
        !lyrics.Highlight(2, {}))
      return 10;
    lyrics.Hide();
    if (IsWindowVisible(hwnd)) return 11;
    if (!lyrics.Present(4, 32, 16, pixels, {}, 30, false)) return 12;
    return 0;
  }();
  if (FindWindowW(L"MotifDesktopLyricOverlay", nullptr)) result = 13;
  DestroyWindow(main);
  SetThreadDesktop(original);
  CloseDesktop(desktop);
  std::printf("private desktop lyric window: %d\n", result);
  return result;
}
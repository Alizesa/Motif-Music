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
    int requests = 0;
    // SendMessage does not change physical input on this private desktop.
    POINT cursor{100, 100};
    bool held = true;
    const int primary =
        GetSystemMetrics(SM_SWAPBUTTON) ? VK_RBUTTON : VK_LBUTTON;
    DesktopLyricWindow lyrics(
        main, []() {}, [&]() { ++requests; },
        [&](POINT* p) {
          *p = cursor;
          return TRUE;
        },
        [&](int key) -> SHORT {
          if (key != primary) return 0;
          return held ? -1 : 1;
        });
    if (lyrics.Present(1, 4096, 16, pixels, {}, 80, false, false)) return 3;
    if (!lyrics.Present(2, 32, 16, pixels, {0, 0, 8, 16}, 80, false, false))
      return 4;
    const HWND hwnd = FindWindowW(L"MotifDesktopLyricOverlay", nullptr);
    if (!hwnd || GetWindow(hwnd, GW_OWNER) || !IsWindowVisible(hwnd)) return 5;
    const RECT area = lyrics.WorkArea();
    RECT initial{};
    GetWindowRect(hwnd, &initial);
    if (initial.left != area.left + (area.right - area.left - 32) / 2)
      return 20;
    const LONG_PTR required =
        WS_EX_TOPMOST | WS_EX_NOACTIVATE | WS_EX_TOOLWINDOW | WS_EX_LAYERED;
    if ((GetWindowLongPtrW(hwnd, GWL_EXSTYLE) & required) != required) return 6;
    if (SendMessageW(hwnd, WM_MOUSEACTIVATE, 0, 0) != MA_NOACTIVATE) return 7;
    ShowWindow(main, SW_MINIMIZE);
    if (!IsIconic(main) || !IsWindowVisible(hwnd) ||
        !lyrics.Highlight(2, {0, 0, 16, 16}))
      return 8;
    RECT dragged{initial.left, area.top + (area.bottom - area.top) / 2,
                 initial.right, area.top + (area.bottom - area.top) / 2 + 16};
    SendMessageW(hwnd, WM_MOVING, 0, reinterpret_cast<LPARAM>(&dragged));
    const std::vector<uint8_t> narrow(17 * 16 * 4, 255);
    if (!lyrics.Present(20, 17, 16, narrow, {}, 80, false, false)) return 21;
    RECT resized{};
    GetWindowRect(hwnd, &resized);
    if (resized.left + 17 / 2 != dragged.left + 32 / 2 ||
        resized.top != dragged.top)
      return 22;
    if (!lyrics.Present(2, 32, 16, pixels, {}, 80, false, false)) return 23;
    SendMessageW(hwnd, WM_LBUTTONDOWN, MK_LBUTTON, 0);
    SendMessageW(hwnd, WM_LBUTTONUP, 0, 0);
    SendMessageW(hwnd, WM_TIMER, 1, 0);
    if (requests != 0) return 14;
    // The overlay misses WM_LBUTTONUP. Only the recent-press bit remains.
    SendMessageW(hwnd, WM_LBUTTONDOWN, MK_LBUTTON, 0);
    held = false;
    SendMessageW(hwnd, WM_TIMER, 1, 0);
    if (requests != 0 || GetCapture() == hwnd) return 18;
    // It can also miss WM_MOUSEMOVE while the primary button is still down.
    held = true;
    SendMessageW(hwnd, WM_LBUTTONDOWN, MK_LBUTTON, 0);
    cursor.y -= GetSystemMetrics(SM_CYDRAG);
    SendMessageW(hwnd, WM_TIMER, 1, 0);
    if (requests != 0 || GetCapture() == hwnd) return 19;
    // A long press with slight movement still fires exactly once.
    SendMessageW(hwnd, WM_LBUTTONDOWN, MK_LBUTTON, 0);
    cursor.x += GetSystemMetrics(SM_CXDRAG) - 1;
    SendMessageW(hwnd, WM_TIMER, 1, 0);
    SendMessageW(hwnd, WM_TIMER, 1, 0);
    if (requests != 1) return 15;
    if (!lyrics.Present(3, 16, 32, pixels, {0, 0, 16, 4}, 100, true, true))
      return 9;
    if (!(GetWindowLongPtrW(hwnd, GWL_EXSTYLE) & WS_EX_TRANSPARENT) ||
        SendMessageW(hwnd, WM_NCHITTEST, 0, 0) != HTTRANSPARENT)
      return 16;
    RECT r{};
    GetWindowRect(hwnd, &r);
    if (r.right - r.left != 16 || r.bottom - r.top != 32 ||
        !lyrics.Highlight(2, {}))
      return 10;
    if (!lyrics.Present(30, 16, 32, pixels, {}, 100, true, false)) return 24;
    RECT vertical_drag{initial.left, dragged.top, initial.left + 16,
                       dragged.top + 32};
    SendMessageW(hwnd, WM_MOVING, 0, reinterpret_cast<LPARAM>(&vertical_drag));
    if (!lyrics.Present(31, 32, 16, pixels, {}, 100, true, true)) return 25;
    GetWindowRect(hwnd, &resized);
    if (resized.left != vertical_drag.left || resized.top != vertical_drag.top)
      return 26;
    lyrics.Hide();
    if (IsWindowVisible(hwnd)) return 11;
    if (!lyrics.Present(4, 32, 16, pixels, {}, 30, false, false)) return 12;
    if ((GetWindowLongPtrW(hwnd, GWL_EXSTYLE) & WS_EX_TRANSPARENT) ||
        SendMessageW(hwnd, WM_NCHITTEST, 0, 0) != HTCLIENT)
      return 17;
    return 0;
  }();
  if (FindWindowW(L"MotifDesktopLyricOverlay", nullptr)) result = 13;
  DestroyWindow(main);
  SetThreadDesktop(original);
  CloseDesktop(desktop);
  std::printf("private desktop lyric window: %d\n", result);
  return result;
}

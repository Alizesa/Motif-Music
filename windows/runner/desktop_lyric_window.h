#ifndef RUNNER_DESKTOP_LYRIC_WINDOW_H_
#define RUNNER_DESKTOP_LYRIC_WINDOW_H_

#include <windows.h>

#include <cstdint>
#include <functional>
#include <vector>

// An unowned tool window: minimizing the Flutter HWND must not minimize lyrics.
class DesktopLyricWindow {
 public:
  DesktopLyricWindow(HWND main, std::function<void()> display_changed,
                     std::function<void()> lock_requested,
                     std::function<BOOL(POINT*)> cursor_pos = GetCursorPos,
                     std::function<SHORT(int)> key_state = GetAsyncKeyState);
  ~DesktopLyricWindow();
  RECT WorkArea() const;
  double Scale() const;
  bool Present(int id, int w, int h, const std::vector<uint8_t>& rgba,
               const std::vector<int32_t>& clips, int opacity, bool vertical,
               bool locked);
  bool Highlight(int id, const std::vector<int32_t>& clips);
  void Hide();

 private:
  static LRESULT CALLBACK Procedure(HWND, UINT, WPARAM, LPARAM);
  bool EnsureWindow();
  void CancelPress();
  void ReleaseSurface();
  bool Paint(const std::vector<int32_t>& clips, POINT origin);
  HWND main_, window_ = nullptr;
  HDC dc_ = nullptr;
  HBITMAP bitmap_ = nullptr;
  HGDIOBJ previous_ = nullptr;
  uint32_t* pixels_ = nullptr;
  std::vector<uint32_t> normal_;
  int w_ = 0, h_ = 0, frame_ = -1;
  BYTE alpha_ = 255;
  bool vertical_ = false, moved_ = false;
  bool locked_ = false, pressing_ = false;
  // A dragged horizontal mask keeps its center; a vertical mask keeps its left.
  // Both orientations keep their top edge when the next mask changes size.
  POINT saved_anchor_{}, down_{};
  std::function<void()> display_changed_, lock_requested_;
  std::function<BOOL(POINT*)> cursor_pos_;
  std::function<SHORT(int)> key_state_;
};
#endif

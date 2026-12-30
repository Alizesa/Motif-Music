#include "desktop_lyric_window.h"

#include <algorithm>
#include <cstdlib>
#include <utility>

namespace {
constexpr wchar_t kClass[] = L"MotifDesktopLyricOverlay";
constexpr UINT_PTR kPressTimer = 1;
constexpr UINT kLongPressMs = 500;
bool ReachedDragThreshold(POINT down, POINT cursor) {
  return std::abs(cursor.x - down.x) >= GetSystemMetrics(SM_CXDRAG) ||
         std::abs(cursor.y - down.y) >= GetSystemMetrics(SM_CYDRAG);
}
RECT MonitorArea(HMONITOR monitor) {
  MONITORINFO info{};
  info.cbSize = sizeof(info);
  if (GetMonitorInfoW(monitor, &info)) return info.rcWork;
  RECT fallback{};
  SystemParametersInfoW(SPI_GETWORKAREA, 0, &fallback, 0);
  return fallback;
}
LONG Limit(LONG value, LONG low, LONG high) {
  return std::clamp(value, low, std::max(low, high));
}
}  // namespace

DesktopLyricWindow::DesktopLyricWindow(HWND main, std::function<void()> changed,
                                       std::function<void()> lock_requested,
                                       std::function<BOOL(POINT*)> cursor_pos,
                                       std::function<SHORT(int)> key_state)
    : main_(main),
      display_changed_(std::move(changed)),
      lock_requested_(std::move(lock_requested)),
      cursor_pos_(std::move(cursor_pos)),
      key_state_(std::move(key_state)) {}
DesktopLyricWindow::~DesktopLyricWindow() {
  Hide();
  if (window_) DestroyWindow(window_);
}
RECT DesktopLyricWindow::WorkArea() const {
  return MonitorArea(
      MonitorFromWindow(window_ ? window_ : main_, MONITOR_DEFAULTTONEAREST));
}
double DesktopLyricWindow::Scale() const {
  UINT dpi = GetDpiForWindow(window_ ? window_ : main_);
  return dpi ? dpi / 96.0 : 1.0;
}
bool DesktopLyricWindow::EnsureWindow() {
  if (window_) return true;
  WNDCLASSW wc{};
  wc.hInstance = GetModuleHandleW(nullptr);
  wc.lpfnWndProc = Procedure;
  wc.lpszClassName = kClass;
  wc.hCursor = LoadCursorW(nullptr, IDC_SIZEALL);
  if (!RegisterClassW(&wc) && GetLastError() != ERROR_CLASS_ALREADY_EXISTS)
    return false;
  const RECT area = WorkArea();
  window_ = CreateWindowExW(
      WS_EX_LAYERED | WS_EX_NOACTIVATE | WS_EX_TOOLWINDOW | WS_EX_TOPMOST,
      kClass, L"Motif Desktop Lyrics", WS_POPUP, area.left, area.top, 1, 1,
      nullptr, nullptr, wc.hInstance, this);
  return window_ != nullptr;
}
void DesktopLyricWindow::ReleaseSurface() {
  if (dc_ && previous_) SelectObject(dc_, previous_);
  if (bitmap_) DeleteObject(bitmap_);
  if (dc_) DeleteDC(dc_);
  dc_ = nullptr;
  previous_ = nullptr;
  bitmap_ = nullptr;
  pixels_ = nullptr;
  std::vector<uint32_t>().swap(normal_);
  w_ = h_ = 0;
  frame_ = -1;
}
void DesktopLyricWindow::CancelPress() {
  if (!pressing_) return;
  pressing_ = false;
  KillTimer(window_, kPressTimer);
  if (GetCapture() == window_) ReleaseCapture();
}
void DesktopLyricWindow::Hide() {
  CancelPress();
  if (window_) ShowWindow(window_, SW_HIDE);
  ReleaseSurface();
}
bool DesktopLyricWindow::Present(int id, int w, int h,
                                 const std::vector<uint8_t>& rgba,
                                 const std::vector<int32_t>& clips, int opacity,
                                 bool vertical, bool locked) {
  if (w < 1 || h < 1 || w > 2048 || h > 2048 || w * h > 1024 * 1024 ||
      rgba.size() != static_cast<size_t>(w * h) * 4 || !EnsureWindow())
    return false;
  if (locked_ != locked) {
    CancelPress();
    // On layered windows WS_EX_TRANSPARENT passes clicks to other processes too.
    const LONG_PTR style = GetWindowLongPtrW(window_, GWL_EXSTYLE);
    const LONG_PTR next = locked ? style | WS_EX_TRANSPARENT
                                 : style & ~WS_EX_TRANSPARENT;
    if (!SetWindowLongPtrW(window_, GWL_EXSTYLE, next)) return false;
    locked_ = locked;
  }
  if (w_ != w || h_ != h) {
    ReleaseSurface();
    BITMAPINFO info{};
    info.bmiHeader.biSize = sizeof(BITMAPINFOHEADER);
    info.bmiHeader.biWidth = w;
    info.bmiHeader.biHeight = -h;
    info.bmiHeader.biPlanes = 1;
    info.bmiHeader.biBitCount = 32;
    info.bmiHeader.biCompression = BI_RGB;
    dc_ = CreateCompatibleDC(nullptr);
    void* bits = nullptr;
    bitmap_ = CreateDIBSection(dc_, &info, DIB_RGB_COLORS, &bits, nullptr, 0);
    if (!dc_ || !bitmap_ || !bits) {
      ReleaseSurface();
      return false;
    }
    previous_ = SelectObject(dc_, bitmap_);
    if (!previous_ || previous_ == HGDI_ERROR) {
      ReleaseSurface();
      return false;
    }
    pixels_ = static_cast<uint32_t*>(bits);
    w_ = w;
    h_ = h;
    normal_.resize(static_cast<size_t>(w * h));
  }
  for (size_t i = 0; i < normal_.size(); ++i) {
    const uint8_t* p = rgba.data() + 4 * i;
    normal_[i] = (static_cast<uint32_t>(p[3]) << 24) |
                 (static_cast<uint32_t>(p[0]) << 16) |
                 (static_cast<uint32_t>(p[1]) << 8) | p[2];
  }
  frame_ = id;
  alpha_ = static_cast<BYTE>(std::clamp(opacity, 20, 100) * 255 / 100);
  if (vertical_ != vertical) moved_ = false;
  vertical_ = vertical;
  const RECT a = WorkArea();
  const LONG margin = static_cast<LONG>(24 * Scale());
  POINT where{moved_     ? saved_anchor_.x - (vertical ? 0 : w / 2)
              : vertical ? a.right - w - margin
                         : a.left + (a.right - a.left - w) / 2,
              moved_     ? saved_anchor_.y
              : vertical ? a.top + (a.bottom - a.top - h) / 2
                         : a.bottom - h - 2 * margin};
  where.x = Limit(where.x, a.left, a.right - w);
  where.y = Limit(where.y, a.top, a.bottom - h);
  if (!Paint(clips, where)) {
    Hide();
    return false;
  }
  if (!IsWindowVisible(window_)) ShowWindow(window_, SW_SHOWNOACTIVATE);
  return true;
}
bool DesktopLyricWindow::Highlight(int id, const std::vector<int32_t>& clips) {
  if (id != frame_ || !pixels_) return true;
  RECT r{};
  GetWindowRect(window_, &r);
  return Paint(clips, {r.left, r.top});
}
bool DesktopLyricWindow::Paint(const std::vector<int32_t>& clips,
                               POINT origin) {
  if (clips.size() % 4 || clips.size() > 16384) return false;
  std::copy(normal_.begin(), normal_.end(), pixels_);
  for (size_t i = 0; i < clips.size(); i += 4) {
    const int left = std::clamp<int>(clips[i], 0, w_),
              right = std::clamp<int>(clips[i + 2], 0, w_);
    const int top = std::clamp<int>(clips[i + 1], 0, h_),
              bottom = std::clamp<int>(clips[i + 3], 0, h_);
    for (int y = top; y < bottom; ++y)
      for (int x = left; x < right; ++x) {
        const size_t at = static_cast<size_t>(y * w_ + x);
        const uint32_t n = normal_[at];  // retain alpha and the black shadow
        pixels_[at] =
            (n & 0xff000000u) | ((((n >> 16) & 255) * 7 / 255) << 16) |
            ((((n >> 8) & 255) * 197 / 255) << 8) | ((n & 255) * 86 / 255);
      }
  }
  SIZE size{w_, h_};
  POINT zero{};
  BLENDFUNCTION blend{AC_SRC_OVER, 0, alpha_, AC_SRC_ALPHA};
  return UpdateLayeredWindow(window_, nullptr, &origin, &size, dc_, &zero, 0,
                             &blend, ULW_ALPHA) != FALSE;
}
LRESULT CALLBACK DesktopLyricWindow::Procedure(HWND hwnd, UINT message,
                                               WPARAM wparam, LPARAM lparam) {
  if (message == WM_NCCREATE) {
    auto create = reinterpret_cast<CREATESTRUCTW*>(lparam);
    SetWindowLongPtrW(hwnd, GWLP_USERDATA,
                      reinterpret_cast<LONG_PTR>(create->lpCreateParams));
  }
  auto* self = reinterpret_cast<DesktopLyricWindow*>(
      GetWindowLongPtrW(hwnd, GWLP_USERDATA));
  if (self) {
    if (message == WM_NCDESTROY) {
      self->CancelPress();
      self->locked_ = false;
      self->window_ = nullptr;
      self->ReleaseSurface();
      SetWindowLongPtrW(hwnd, GWLP_USERDATA, 0);
    }
    if (message == WM_MOUSEACTIVATE) return MA_NOACTIVATE;
    if (message == WM_NCHITTEST)
      return self->locked_ ? HTTRANSPARENT : HTCLIENT;
    if (message == WM_LBUTTONDOWN && !self->locked_) {
      if (!self->cursor_pos_(&self->down_)) {
        self->CancelPress();
        return 0;
      }
      SetCapture(hwnd);
      self->pressing_ = true;
      SetTimer(hwnd, kPressTimer, kLongPressMs, nullptr);
      return 0;
    }
    if (message == WM_LBUTTONUP || message == WM_CAPTURECHANGED ||
        message == WM_CANCELMODE)
      self->CancelPress();
    if (message == WM_MOUSEMOVE && self->pressing_) {
      POINT p{};
      if (!(wparam & MK_LBUTTON) || !self->cursor_pos_(&p)) {
        self->CancelPress();
      } else if (ReachedDragThreshold(self->down_, p)) {
        // Hand a real drag back to the native move loop and its work-area clamp.
        self->CancelPress();
        return DefWindowProcW(hwnd, WM_NCLBUTTONDOWN, HTCAPTION,
                              GetMessagePos());
      }
      return 0;
    }
    if (message == WM_TIMER && wparam == kPressTimer && self->pressing_) {
      // A background overlay can miss both movement and release outside it.
      const int primary =
          GetSystemMetrics(SM_SWAPBUTTON) ? VK_RBUTTON : VK_LBUTTON;
      POINT p{};
      const bool held = (self->key_state_(primary) & 0x8000) != 0 &&
                        self->cursor_pos_(&p) &&
                        !ReachedDragThreshold(self->down_, p);
      self->CancelPress();
      if (held && self->lock_requested_) self->lock_requested_();
      return 0;
    }
    if (message == WM_MOVING) {
      auto* r = reinterpret_cast<RECT*>(lparam);
      const RECT a = MonitorArea(MonitorFromRect(r, MONITOR_DEFAULTTONEAREST));
      const LONG x = Limit(r->left, a.left, a.right - (r->right - r->left));
      const LONG y = Limit(r->top, a.top, a.bottom - (r->bottom - r->top));
      OffsetRect(r, x - r->left, y - r->top);
      self->saved_anchor_ = {
          r->left + (self->vertical_ ? 0 : (r->right - r->left) / 2), r->top};
      self->moved_ = true;
      return TRUE;
    }
    if ((message == WM_DPICHANGED || message == WM_DISPLAYCHANGE ||
         message == WM_EXITSIZEMOVE) &&
        self->display_changed_)
      self->display_changed_();
  }
  return DefWindowProcW(hwnd, message, wparam, lparam);
}

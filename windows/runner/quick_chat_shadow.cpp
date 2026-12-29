#include "quick_chat_shadow.h"

#include <algorithm>
#include <cmath>
#include <cstdint>

namespace {
constexpr wchar_t kClass[] = L"LingPartner.QuickChatShadow";
constexpr int kMargin = 36;

LRESULT CALLBACK ShadowProc(HWND window, UINT msg, WPARAM w, LPARAM l) {
  if (msg == WM_NCHITTEST) return HTTRANSPARENT;
  if (msg == WM_MOUSEACTIVATE) return MA_NOACTIVATE;
  return DefWindowProcW(window, msg, w, l);
}

HWND CreateShadow() {
  WNDCLASSW wc{};
  wc.hInstance = GetModuleHandleW(nullptr);
  wc.lpfnWndProc = ShadowProc;
  wc.lpszClassName = kClass;
  if (!RegisterClassW(&wc) && GetLastError() != ERROR_CLASS_ALREADY_EXISTS)
    return nullptr;
  return CreateWindowExW(
      WS_EX_LAYERED | WS_EX_TRANSPARENT | WS_EX_NOACTIVATE | WS_EX_TOOLWINDOW,
      kClass, L"", WS_POPUP, 0, 0, 0, 0, nullptr, nullptr, wc.hInstance,
      nullptr);
}

// Sample a tight contact shadow and a wider, lower ambient shadow. Distances
// are in logical pixels. Only the narrow corner strips need per-pixel work.
void Paint(uint32_t* pixels, SIZE size, int pad, double scale, int radius) {
  const int width = size.cx, height = size.cy;
  const int arc = static_cast<int>(std::ceil(radius * scale));
  const int strip = pad + arc;
  for (int y = 0; y < height; ++y) {
    auto* row = pixels + static_cast<size_t>(y) * width;
    const double top = (y + 0.5 - pad) / scale;
    const double bottom = (height - y - 0.5 - pad) / scale;
    // Along the straight sides every row has the same coverage.
    if (top > radius + 9 && bottom > radius) {
      std::copy_n(row - width, width, row);
      continue;
    }
    for (int x = 0; x <= strip; ++x) {
      const double dx = (std::max)(0.0, radius - (x + 0.5 - pad) / scale);
      const auto distance = [&](double offset) {
        const double dy =
            (std::max)({0.0, radius - top + offset, radius - bottom - offset});
        return std::sqrt(dx * dx + dy * dy) - radius;
      };
      const double contact = 0.085 * std::erfc((distance(1.5) + 0.5) / 3.6);
      const double ambient = 0.105 * std::erfc((distance(7) + 1) / 16.0);
      const auto alpha = static_cast<uint32_t>(
          std::lround(255.0 * (contact + ambient - contact * ambient)));
      row[x] = row[width - 1 - x] = alpha << 24;
    }
    std::fill(row + strip, row + width - strip, row[strip]);
  }
}

bool Draw(HWND window, POINT origin, SIZE size, int pad, UINT dpi, int radius) {
  BITMAPINFO info{};
  info.bmiHeader.biSize = sizeof(BITMAPINFOHEADER);
  info.bmiHeader.biWidth = size.cx;
  info.bmiHeader.biHeight = -size.cy;
  info.bmiHeader.biPlanes = 1;
  info.bmiHeader.biBitCount = 32;
  info.bmiHeader.biCompression = BI_RGB;
  HDC dc = CreateCompatibleDC(nullptr);
  if (!dc) return false;
  void* pixels = nullptr;
  HBITMAP bitmap =
      CreateDIBSection(dc, &info, DIB_RGB_COLORS, &pixels, nullptr, 0);
  bool updated = false;
  if (bitmap) {
    const auto old = SelectObject(dc, bitmap);
    if (old && old != HGDI_ERROR) {
      Paint(static_cast<uint32_t*>(pixels), size, pad, dpi / 96.0, radius);
      BLENDFUNCTION blend{AC_SRC_OVER, 0, 255, AC_SRC_ALPHA};
      POINT source{};
      updated = UpdateLayeredWindow(window, nullptr, &origin, &size, dc,
                                    &source, 0, &blend, ULW_ALPHA) != FALSE;
      SelectObject(dc, old);
    }
    DeleteObject(bitmap);
  }
  DeleteDC(dc);
  return updated;
}
}  // namespace

QuickChatShadow::~QuickChatShadow() { Destroy(); }

void QuickChatShadow::Sync(HWND chat, int corner_radius) {
  RECT r{};
  if (!IsWindowVisible(chat) || IsIconic(chat) || !GetWindowRect(chat, &r))
    return Hide();
  const UINT dpi = GetDpiForWindow(chat);
  if (!dpi || r.right - r.left <= 2 * MulDiv(corner_radius, dpi, 96) + 2 ||
      r.bottom - r.top <= 2 * MulDiv(corner_radius, dpi, 96) + 2)
    return Hide();
  if (!window_) window_ = CreateShadow();
  if (!window_) return;
  const int pad = MulDiv(kMargin, dpi, 96);
  POINT origin{r.left - pad, r.top - pad};
  SIZE size{r.right - r.left + 2 * pad, r.bottom - r.top + 2 * pad};
  if (dpi_ != dpi || size_.cx != size.cx || size_.cy != size.cy) {
    if (!Draw(window_, origin, size, pad, dpi, corner_radius)) return Hide();
    size_ = size;
    dpi_ = dpi;
  }
  // Move the cached bitmap with the chat without ever activating the shadow.
  constexpr UINT flags = SWP_NOACTIVATE | SWP_NOSIZE | SWP_NOOWNERZORDER;
  const bool pinned =
      (GetWindowLongPtrW(chat, GWL_EXSTYLE) & WS_EX_TOPMOST) != 0;
  const bool was_pinned =
      (GetWindowLongPtrW(window_, GWL_EXSTYLE) & WS_EX_TOPMOST) != 0;
  if (pinned != was_pinned) {
    SetWindowPos(window_, pinned ? HWND_TOPMOST : HWND_NOTOPMOST, 0, 0, 0, 0,
                 flags | SWP_NOMOVE);
  }
  if (!SetWindowPos(window_, chat, origin.x, origin.y, 0, 0,
                    flags | SWP_SHOWWINDOW))
    Hide();
}

void QuickChatShadow::Hide() {
  if (window_ && IsWindowVisible(window_)) ShowWindow(window_, SW_HIDE);
}

void QuickChatShadow::Destroy() {
  if (window_) DestroyWindow(window_);
  window_ = nullptr;
  dpi_ = 0;
}

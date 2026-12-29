#include "quick_chat_window.h"

#include <commctrl.h>
#include <shellapi.h>
#include <windowsx.h>

#include <algorithm>
#include <cstring>
#include <utility>

#include "utils.h"

namespace {
// Flutter 3.47.7 flutter_windows_internal.h. This non-owning controller
// is distinct from FlutterDesktopViewControllerCreate, which owns the engine.
// Resolve the export at runtime so an incompatible embedder fails closed.
struct ViewProperties {
  int width;
  int height;
};
using CreateView = FlutterDesktopViewControllerRef (*)(FlutterDesktopEngineRef,
                                                       const ViewProperties*);
constexpr wchar_t kClass[] = L"LingPartner.QuickChat";
constexpr wchar_t kTitle[] = L"灵伙伴 · 快聊";
constexpr int kCornerRadius = 18;

struct Placement {
  RECT bounds;
  UINT dpi;
  BOOL pinned;
};
int Px(int logical, HWND window) {
  return MulDiv(logical, static_cast<int>(GetDpiForWindow(window)), 96);
}
}  // namespace

void QuickChatWindow::RoundWindow() {
  if (!window_) return;
  RECT rect{};
  if (!GetWindowRect(window_, &rect)) return;
  const int width = rect.right - rect.left;
  const int height = rect.bottom - rect.top;
  if (width <= 0 || height <= 0) return;
  const int diameter = MulDiv(2 * kCornerRadius, GetDpiForWindow(window_), 96);
  if (rounded_size_.cx == width && rounded_size_.cy == height &&
      rounded_diameter_ == diameter)
    return;
  // Clip the top-level window, including its Flutter child and hit region.
  HRGN region =
      CreateRoundRectRgn(0, 0, width + 1, height + 1, diameter, diameter);
  if (!region) return;
  // SetWindowRgn can synchronously send window position messages.
  rounded_size_ = {width, height};
  rounded_diameter_ = diameter;
  if (!SetWindowRgn(window_, region, TRUE)) {
    rounded_size_ = {};
    DeleteObject(region);
  }
}

QuickChatWindow::~QuickChatWindow() { Shutdown(); }

bool QuickChatWindow::Open(int64_t engine_id, const std::string& edition,
                           std::function<void()> hidden, FileDrop drop) {
  if (!controller_) {
    if (!engine_id) return false;
    auto proc = GetProcAddress(GetModuleHandleW(L"flutter_windows.dll"),
                               "FlutterDesktopEngineCreateViewController");
    if (!proc) return false;
    CreateView create = nullptr;
    static_assert(sizeof(create) == sizeof(proc));
    std::memcpy(&create, &proc, sizeof(create));
    settings_ = L"Software\\LingPartner\\" +
                std::wstring(edition.begin(), edition.end()) + L"\\QuickChat";
    WNDCLASSW wc{};
    wc.hInstance = GetModuleHandleW(nullptr);
    wc.hCursor = LoadCursor(nullptr, IDC_ARROW);
    wc.lpszClassName = kClass;
    wc.lpfnWndProc = WindowProc;
    if (!RegisterClassW(&wc) && GetLastError() != ERROR_CLASS_ALREADY_EXISTS)
      return false;
    window_ =
        CreateWindowExW(WS_EX_TOOLWINDOW, kClass, kTitle,
                        WS_POPUP | WS_THICKFRAME | WS_CLIPCHILDREN | WS_SYSMENU,
                        0, 0, 460, 600, nullptr, nullptr, wc.hInstance, this);
    if (!window_) return false;
    Position();
    RoundWindow();
    RECT bounds{};
    GetClientRect(window_, &bounds);
    const ViewProperties size{static_cast<int>(bounds.right),
                              static_cast<int>(bounds.bottom)};
    // This is the local PlatformDispatcher.engineId, never an external
    // launch argument. FlutterWindowsEngine::GetEngineForId uses this ABI.
    controller_ =
        create(reinterpret_cast<FlutterDesktopEngineRef>(engine_id), &size);
    if (!controller_) {
      Shutdown();
      return false;
    }
    child_ = FlutterDesktopViewGetHWND(
        FlutterDesktopViewControllerGetView(controller_));
    SetParent(child_, window_);
    if (GetParent(child_) != window_ ||
        !SetWindowSubclass(child_, ChildProc, 1,
                           reinterpret_cast<DWORD_PTR>(this))) {
      Shutdown();
      return false;
    }
    MoveWindow(child_, 0, 0, bounds.right, bounds.bottom, TRUE);
    hidden_ = std::move(hidden);
    drop_ = std::move(drop);
    DragAcceptFiles(child_, TRUE);
  }
  if (!foreground()) previous_ = GetForegroundWindow();
  if (!IsWindowVisible(window_) &&
      settings_.find(L"\\preview\\") == std::wstring::npos)
    Position();
  ShowWindow(window_, SW_SHOW);
  SetForegroundWindow(window_);
  SetFocus(child_);
  FlutterDesktopViewControllerForceRedraw(controller_);
  return true;
}

void QuickChatWindow::Save() {
  if (!window_ || !IsWindowVisible(window_) ||
      settings_.find(L"\\preview\\") != std::wstring::npos)
    return;
  Placement pos{};
  if (!GetWindowRect(window_, &pos.bounds)) return;
  pos.dpi = GetDpiForWindow(window_);
  pos.pinned = pinned_;
  RegSetKeyValueW(HKEY_CURRENT_USER, settings_.c_str(), L"Placement",
                  REG_BINARY, &pos, sizeof(pos));
}

void QuickChatWindow::Position() {
  POINT mouse{};
  GetCursorPos(&mouse);
  Placement pos{};
  DWORD bytes = sizeof(pos);
  const bool saved =
      RegGetValueW(HKEY_CURRENT_USER, settings_.c_str(), L"Placement",
                   RRF_RT_REG_BINARY, nullptr, &pos, &bytes) == ERROR_SUCCESS &&
      bytes == sizeof(pos) && pos.dpi >= 72 && pos.dpi <= 960 &&
      pos.bounds.right > pos.bounds.left &&
      pos.bounds.bottom > pos.bounds.top &&
      MonitorFromRect(&pos.bounds, MONITOR_DEFAULTTONULL);
  const auto monitor =
      saved ? MonitorFromRect(&pos.bounds, MONITOR_DEFAULTTONEAREST)
            : MonitorFromPoint(mouse, MONITOR_DEFAULTTONEAREST);
  MONITORINFO info{};
  info.cbSize = sizeof(info);
  if (!GetMonitorInfoW(monitor, &info)) return;
  const RECT work = info.rcWork;
  if (!IsWindowVisible(window_)) {
    SetWindowPos(window_, nullptr, work.left, work.top, 0, 0,
                 SWP_NOSIZE | SWP_NOZORDER | SWP_NOACTIVATE);
  }
  const int dpi = static_cast<int>(GetDpiForWindow(window_));
  const int w = (std::min)(
      static_cast<int>(work.right - work.left),
      (std::max)(Px(360, window_),
                 saved
                     ? MulDiv(pos.bounds.right - pos.bounds.left, dpi, pos.dpi)
                     : Px(460, window_)));
  const int h = (std::min)(
      static_cast<int>(work.bottom - work.top),
      (std::max)(Px(400, window_),
                 saved
                     ? MulDiv(pos.bounds.bottom - pos.bounds.top, dpi, pos.dpi)
                     : Px(600, window_)));
  const LONG x =
      std::clamp(saved ? pos.bounds.left : work.right - w - Px(28, window_),
                 work.left, work.right - w);
  const LONG y = std::clamp(
      saved ? pos.bounds.top : work.top + (work.bottom - work.top - h) / 2,
      work.top, work.bottom - h);
  pinned_ = pos.pinned != FALSE;
  SetWindowPos(window_, pinned_ ? HWND_TOPMOST : HWND_NOTOPMOST, x, y, w, h,
               SWP_NOACTIVATE);
}

bool QuickChatWindow::TogglePin() {
  if (window_ &&
      SetWindowPos(window_, pinned_ ? HWND_NOTOPMOST : HWND_TOPMOST, 0, 0, 0, 0,
                   SWP_NOMOVE | SWP_NOSIZE | SWP_NOACTIVATE)) {
    pinned_ = !pinned_;
    Save();
  }
  return pinned_;
}

void QuickChatWindow::Hide(bool restore_focus) {
  if (!window_ || !IsWindowVisible(window_)) return;
  Save();
  const bool restore = restore_focus && foreground();
  ShowWindow(window_, SW_HIDE);
  if (restore && previous_ && IsWindowVisible(previous_))
    SetForegroundWindow(previous_);
  previous_ = nullptr;
  if (hidden_) hidden_();
}

void QuickChatWindow::Shutdown() {
  if (!window_) return;
  Save();
  hidden_ = nullptr;
  drop_ = nullptr;
  if (child_) DragAcceptFiles(child_, FALSE);
  if (child_) RemoveWindowSubclass(child_, ChildProc, 1);
  child_ = nullptr;
  // Removing the Flutter child can synchronously notify its parent.
  // Never dispatch those messages to a controller being torn down.
  if (auto controller = std::exchange(controller_, nullptr)) {
    FlutterDesktopViewControllerDestroy(controller);
  }
  DestroyWindow(window_);
  shadow_.Destroy();
  window_ = nullptr;
  rounded_size_ = {};
}

LRESULT QuickChatWindow::HitTest(LPARAM point) const {
  RECT r{};
  GetWindowRect(window_, &r);
  const int x = GET_X_LPARAM(point), y = GET_Y_LPARAM(point);
  const int edge = Px(7, window_);
  const int corner = Px(kCornerRadius, window_);
  const bool left = x < r.left + edge, right = x >= r.right - edge;
  // Leave a diagonal resize target along the visible curved edge.
  if (left || right || y < r.top + edge || y >= r.bottom - edge) {
    if (x < r.left + corner && y < r.top + corner) return HTTOPLEFT;
    if (x >= r.right - corner && y < r.top + corner) return HTTOPRIGHT;
    if (x < r.left + corner && y >= r.bottom - corner) return HTBOTTOMLEFT;
    if (x >= r.right - corner && y >= r.bottom - corner) return HTBOTTOMRIGHT;
  }
  if (y < r.top + edge) return HTTOP;
  if (y >= r.bottom - edge) return HTBOTTOM;
  if (left) return HTLEFT;
  if (right) return HTRIGHT;
  // Blank strip above the controls and the gaps on either side of the seat.
  // Keep the entire avatar clickable, including its upper half.
  const int margin = Px(16, window_);
  if (y < r.top + margin) return HTCAPTION;
  const int controls = margin + Px(86, window_);
  const int seat = Px(48, window_);
  const int center = r.left + (r.right - r.left) / 2;
  if (y < r.top + margin + Px(44, window_) && x > r.left + controls &&
      x < r.right - controls && (x < center - seat || x > center + seat))
    return HTCAPTION;
  return HTCLIENT;
}

LRESULT CALLBACK QuickChatWindow::ChildProc(HWND hwnd, UINT msg, WPARAM w,
                                            LPARAM l, UINT_PTR, DWORD_PTR ref) {
  auto self = reinterpret_cast<QuickChatWindow*>(ref);
  if (msg == WM_DROPFILES) {
    const auto drop = reinterpret_cast<HDROP>(w);
    const UINT count = DragQueryFileW(drop, 0xffffffff, nullptr, 0);
    std::vector<std::string> files;
    for (UINT i = 0; i < count; ++i) {
      const UINT n = DragQueryFileW(drop, i, nullptr, 0);
      if (n == 0 || n > 32767) continue;
      std::wstring path(n + 1, L'\0');
      if (DragQueryFileW(drop, i, path.data(), n + 1) == n)
        files.push_back(Utf8FromUtf16(path.c_str()));
    }
    DragFinish(drop);
    if (self->drop_ && !files.empty() && IsWindowVisible(hwnd))
      self->drop_(files);
    return 0;
  }
  if (msg == WM_NCHITTEST && self->HitTest(l) != HTCLIENT) return HTTRANSPARENT;
  return DefSubclassProc(hwnd, msg, w, l);
}

LRESULT CALLBACK QuickChatWindow::WindowProc(HWND hwnd, UINT msg, WPARAM w,
                                             LPARAM l) {
  if (msg == WM_NCCREATE) {
    auto create = reinterpret_cast<CREATESTRUCTW*>(l);
    SetWindowLongPtrW(hwnd, GWLP_USERDATA,
                      reinterpret_cast<LONG_PTR>(create->lpCreateParams));
  }
  auto self = reinterpret_cast<QuickChatWindow*>(
      GetWindowLongPtrW(hwnd, GWLP_USERDATA));
  if (!self) return DefWindowProcW(hwnd, msg, w, l);
  switch (msg) {
    case WM_NCCALCSIZE:
      return 0;
    case WM_NCHITTEST:
      if (self->window_) return self->HitTest(l);
      break;
    case WM_GETMINMAXINFO: {
      auto info = reinterpret_cast<MINMAXINFO*>(l);
      info->ptMinTrackSize = {Px(360, hwnd), Px(400, hwnd)};
      return 0;
    }
    case WM_WINDOWPOSCHANGED:
      // Match visibility, z order and movement, including pin/unpin.
      if (self->window_) self->shadow_.Sync(hwnd, kCornerRadius);
      break;
    case WM_SIZE:
      if (w != SIZE_MINIMIZED) self->RoundWindow();
      if (self->child_)
        MoveWindow(self->child_, 0, 0, LOWORD(l), HIWORD(l), TRUE);
      return 0;
    case WM_SETFOCUS:
      if (self->child_) SetFocus(self->child_);
      return 0;
    case WM_CLOSE:
      self->Hide();
      return 0;
    case WM_DPICHANGED: {
      auto r = reinterpret_cast<RECT*>(l);
      SetWindowPos(hwnd, nullptr, r->left, r->top, r->right - r->left,
                   r->bottom - r->top, SWP_NOZORDER | SWP_NOACTIVATE);
      self->RoundWindow();
      self->shadow_.Sync(hwnd, kCornerRadius);
      return 0;
    }
    case WM_DISPLAYCHANGE:
      self->Position();
      return 0;
    case WM_EXITSIZEMOVE:
      self->Save();
      break;
  }
  LRESULT handled = 0;
  if (self->controller_ && FlutterDesktopViewControllerHandleTopLevelWindowProc(
                               self->controller_, hwnd, msg, w, l, &handled))
    return handled;
  return DefWindowProcW(hwnd, msg, w, l);
}

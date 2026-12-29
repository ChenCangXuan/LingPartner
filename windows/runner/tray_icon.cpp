#include "tray_icon.h"

#include <shellapi.h>

#include "resource.h"

namespace {
constexpr UINT kTrayIconId = 1;
constexpr ULONGLONG kAlertIntervalMs = 5 * 60 * 1000;
}

TrayIcon::TrayIcon(HWND window) : window_(window) {}

TrayIcon::~TrayIcon() {
  Remove();
  if (icon_ != nullptr) {
    DestroyIcon(icon_);
    icon_ = nullptr;
  }
}

bool TrayIcon::Add(const std::wstring& tooltip) {
  if (window_ == nullptr) return false;
  tooltip_ = tooltip;
  if (icon_ == nullptr) {
    icon_ = static_cast<HICON>(LoadImageW(
        GetModuleHandleW(nullptr), MAKEINTRESOURCEW(IDI_APP_ICON), IMAGE_ICON,
        GetSystemMetrics(SM_CXSMICON), GetSystemMetrics(SM_CYSMICON),
        LR_DEFAULTCOLOR));
    if (icon_ == nullptr) {
      icon_ = LoadIconW(GetModuleHandleW(nullptr), MAKEINTRESOURCEW(IDI_APP_ICON));
    }
  }
  NOTIFYICONDATAW data{};
  data.cbSize = sizeof(data);
  data.hWnd = window_;
  data.uID = kTrayIconId;
  data.uFlags = NIF_MESSAGE | NIF_ICON | NIF_TIP;
  data.uCallbackMessage = kCallbackMessage;
  data.hIcon = icon_;
  wcsncpy_s(data.szTip, tooltip_.c_str(), _TRUNCATE);
  added_ = Shell_NotifyIconW(NIM_ADD, &data) != FALSE;
  return added_;
}

void TrayIcon::Remove() {
  if (!added_ || window_ == nullptr) return;
  NOTIFYICONDATAW data{};
  data.cbSize = sizeof(data);
  data.hWnd = window_;
  data.uID = kTrayIconId;
  Shell_NotifyIconW(NIM_DELETE, &data);
  added_ = false;
  alert_pending_ = false;
}

void TrayIcon::SetPaused(bool paused) {
  paused_ = paused;
  if (paused) DismissAlert();
}

void TrayIcon::SetHiddenToTray(bool hidden) {
  hidden_to_tray_ = hidden;
  if (!hidden) DismissAlert();
}

bool TrayIcon::ShowAlert(const std::string& message) {
  // Before the first frame the window is also invisible, but not in the tray.
  if (!added_ || !hidden_to_tray_ || paused_ || !IsWindow(window_) ||
      IsWindowVisible(window_) || message.empty() || message.size() > 192 ||
      message.find_first_of("\r\n\0", 0, 3) != std::string::npos) {
    return false;
  }
  const ULONGLONG now = GetTickCount64();
  if (now < next_alert_at_) return false;

  NOTIFYICONDATAW data{};
  data.cbSize = sizeof(data);
  data.hWnd = window_;
  data.uID = kTrayIconId;
  // Drop reminders that cannot be shown immediately instead of queueing them.
  data.uFlags = NIF_INFO | NIF_REALTIME;
  data.dwInfoFlags = NIIF_INFO | NIIF_NOSOUND | NIIF_RESPECT_QUIET_TIME;
  wcsncpy_s(data.szInfoTitle, tooltip_.c_str(), _TRUNCATE);
  const int length = MultiByteToWideChar(
      CP_UTF8, MB_ERR_INVALID_CHARS, message.c_str(), -1, data.szInfo,
      static_cast<int>(_countof(data.szInfo)));
  if (length <= 1 || length > 65) return false;
  if (!Shell_NotifyIconW(NIM_MODIFY, &data)) return false;

  next_alert_at_ = now + kAlertIntervalMs;
  alert_pending_ = true;
  return true;
}

bool TrayIcon::CanOpenAlert() const {
  return alert_pending_ && hidden_to_tray_ && !paused_ &&
         !IsWindowVisible(window_);
}

void TrayIcon::DismissAlert() {
  if (!alert_pending_) return;
  alert_pending_ = false;
  // An empty szInfo asks the shell to withdraw the current balloon.
  NOTIFYICONDATAW data{};
  data.cbSize = sizeof(data);
  data.hWnd = window_;
  data.uID = kTrayIconId;
  data.uFlags = NIF_INFO;
  Shell_NotifyIconW(NIM_MODIFY, &data);
}

void TrayIcon::SetStartup(bool enabled) {
  startup_ = enabled;
}

UINT TrayIcon::ShowContextMenu() {
  if (window_ == nullptr) return 0;
  HMENU menu = CreatePopupMenu();
  if (menu == nullptr) return 0;
  AppendMenuW(menu, MF_STRING, kOpen, L"打开 LingPartner");
  AppendMenuW(menu, MF_STRING, kUnfinished, L"未办事项");
  AppendMenuW(menu, MF_SEPARATOR, 0, nullptr);
  AppendMenuW(menu, MF_STRING | (paused_ ? MF_CHECKED : MF_UNCHECKED), kPause,
              L"暂停新工作");
  AppendMenuW(menu, MF_STRING | (startup_ ? MF_CHECKED : MF_UNCHECKED),
              kStartup, L"开机自动运行后台");
  AppendMenuW(menu, MF_SEPARATOR, 0, nullptr);
  AppendMenuW(menu, MF_STRING, kExit, L"退出");
  POINT cursor{};
  GetCursorPos(&cursor);
  SetForegroundWindow(window_);
  const UINT command = TrackPopupMenu(
      menu, TPM_RETURNCMD | TPM_NONOTIFY | TPM_RIGHTBUTTON, cursor.x,
      cursor.y, 0, window_, nullptr);
  PostMessageW(window_, WM_NULL, 0, 0);
  DestroyMenu(menu);
  return command;
}

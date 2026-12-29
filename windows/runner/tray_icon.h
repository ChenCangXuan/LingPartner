#ifndef RUNNER_TRAY_ICON_H_
#define RUNNER_TRAY_ICON_H_

#include <windows.h>

#include <string>

// Owns the notification-area icon and its context menu for one top-level
// window. The window receives TrayIcon::kCallbackMessage for mouse input.
class TrayIcon {
 public:
  enum MenuCommand : UINT {
    kOpen = 40001,
    kUnfinished = 40002,
    kPause = 40003,
    kStartup = 40004,
    kExit = 40005,
  };
  static constexpr UINT kCallbackMessage = WM_APP + 101;

  explicit TrayIcon(HWND window);
  ~TrayIcon();
  TrayIcon(const TrayIcon&) = delete;
  TrayIcon& operator=(const TrayIcon&) = delete;

  bool Add(const std::wstring& tooltip);
  void Remove();
  void SetPaused(bool paused);
  void SetHiddenToTray(bool hidden);
  bool ShowAlert(const std::string& message);
  bool CanOpenAlert() const;
  void SetStartup(bool enabled);
  UINT ShowContextMenu();

 private:
  void DismissAlert();

  HWND window_;
  bool hidden_to_tray_ = false;
  bool alert_pending_ = false;
  ULONGLONG next_alert_at_ = 0;
  HICON icon_ = nullptr;
  bool added_ = false;
  bool paused_ = false;
  bool startup_ = false;
  std::wstring tooltip_;
};

#endif  // RUNNER_TRAY_ICON_H_

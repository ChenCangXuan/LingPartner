#ifndef RUNNER_FLUTTER_WINDOW_H_
#define RUNNER_FLUTTER_WINDOW_H_

#include <flutter/dart_project.h>
#include <flutter/encodable_value.h>
#include <flutter/flutter_view_controller.h>
#include <flutter/method_channel.h>
#include <flutter/standard_method_codec.h>

#include <memory>
#include <string>

#include "win32_window.h"
#include "tray_icon.h"
#include "quick_chat_window.h"

// A window that does nothing but host a Flutter view.
class FlutterWindow : public Win32Window {
 public:
  // Creates a new FlutterWindow hosting a Flutter view running |project|.
  explicit FlutterWindow(const flutter::DartProject& project,
                         bool startup_hidden = false);
  virtual ~FlutterWindow();

  // Only a ready window of this installed executable can handle a warm start.
  static bool RestoreRunningInstance(const std::wstring& image, bool silent);

 protected:
  // Win32Window:
  bool OnCreate() override;
  void OnDestroy() override;
  LRESULT MessageHandler(HWND window, UINT const message, WPARAM const wparam,
                         LPARAM const lparam) noexcept override;

 private:
  // The project to run.
  flutter::DartProject project_;

  // The Flutter instance hosted by this window.
  std::unique_ptr<flutter::FlutterViewController> flutter_controller_;

  // Flutter-facing runtime app icon channel.
  std::unique_ptr<flutter::MethodChannel<flutter::EncodableValue>>
      app_icon_channel_;

  // Desktop shell channel: tray, close-to-tray, startup and single instance.
  std::unique_ptr<flutter::MethodChannel<flutter::EncodableValue>>
      shell_channel_;
  std::unique_ptr<TrayIcon> tray_;
  HANDLE instance_mutex_ = nullptr;
  std::string channel_ = "community";
  bool startup_hidden_ = false;
  bool close_to_tray_ = true;
  bool paused_ = false;
  bool startup_enabled_ = false;
  bool quitting_ = false;
  bool background_launched_ = false;
  bool maximized_ = false;
  bool maximize_hovered_ = false;
  bool maximize_captured_ = false;
  int quick_hotkey_id_ = 0;
  int quick_chord_ = 0;
  QuickChatWindow quick_chat_;

  void SetMaximizeHover(bool hovered);

  // Icons loaded by this window. Class-registered icons stay owned by Windows.
  void* app_icon_big_ = nullptr;
  void* app_icon_small_ = nullptr;

  bool ApplyAppIcon(const std::string& variant);

  void HandleShellCall(
      const flutter::MethodCall<flutter::EncodableValue>& call,
      std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result);
  void HandleTrayCommand(UINT command);
  void HandleTrayCallback(WPARAM event);
  void RequestQuit();
  void RestoreToFront(bool from_alert = false);
  void NotifyShell(const std::string& method);
  void NotifyShellBool(const std::string& method, bool value);
};

#endif  // RUNNER_FLUTTER_WINDOW_H_

#include <windows.h>

#include "flutter_window.h"

#include <sddl.h>
#include <shellapi.h>
#include <windowsx.h>

#include <optional>
#include <string>
#include <variant>

#include "resource.h"

namespace {

constexpr const wchar_t kWindowClassName[] = L"FLUTTER_RUNNER_WIN32_WINDOW";
constexpr ULONG_PTR kCopyDataMagic = 0x4C504E47;  // "LPNG"
constexpr wchar_t kRunKey[] =
    L"Software\\Microsoft\\Windows\\CurrentVersion\\Run";

int ResourceIdForVariant(const std::string& variant) {
  if (variant == "mono") return IDI_APP_ICON;
  if (variant == "paper") return IDI_APP_ICON_PAPER;
  if (variant == "clay") return IDI_APP_ICON_CLAY;
  if (variant == "ink") return IDI_APP_ICON_INK;
  if (variant == "night") return IDI_APP_ICON_NIGHT;
  return 0;
}

std::wstring CurrentUserSid() {
  HANDLE token = nullptr;
  if (!OpenProcessToken(GetCurrentProcess(), TOKEN_QUERY, &token)) return {};
  DWORD size = 0;
  GetTokenInformation(token, TokenUser, nullptr, 0, &size);
  if (size == 0) {
    CloseHandle(token);
    return {};
  }
  std::string buffer(size, '\0');
  if (!GetTokenInformation(token, TokenUser, buffer.data(), size, &size)) {
    CloseHandle(token);
    return {};
  }
  CloseHandle(token);
  const auto* user = reinterpret_cast<const TOKEN_USER*>(buffer.data());
  LPWSTR text = nullptr;
  if (!ConvertSidToStringSidW(user->User.Sid, &text) || text == nullptr) {
    return {};
  }
  std::wstring sid(text);
  LocalFree(text);
  return sid;
}

std::wstring ChannelValueName(const std::string& channel) {
  return channel == "personal" ? L"LingPartner" : L"LingPartnerCommunity";
}

std::wstring ExecutablePath() {
  std::wstring path(32768, L'\0');
  const DWORD length =
      GetModuleFileNameW(nullptr, path.data(), static_cast<DWORD>(path.size()));
  if (length == 0 || length >= path.size()) return {};
  path.resize(length);
  return path;
}

bool ReadStartupRegistry(const std::string& channel) {
  const std::wstring value = ChannelValueName(channel);
  HKEY key = nullptr;
  if (RegOpenKeyExW(HKEY_CURRENT_USER, kRunKey, 0, KEY_QUERY_VALUE, &key) !=
      ERROR_SUCCESS) {
    return false;
  }
  DWORD type = 0;
  DWORD size = 0;
  const LONG status = RegQueryValueExW(key, value.c_str(), nullptr, &type,
                                       nullptr, &size);
  RegCloseKey(key);
  return status == ERROR_SUCCESS &&
         (type == REG_SZ || type == REG_EXPAND_SZ) && size > 2;
}

void WriteStartupRegistry(const std::string& channel, bool enabled) {
  const std::wstring value = ChannelValueName(channel);
  if (enabled) {
    const std::wstring image = ExecutablePath();
    if (image.empty()) return;
    const std::wstring command = L"\"" + image + L"\" --tray-startup";
    HKEY key = nullptr;
    if (RegCreateKeyExW(HKEY_CURRENT_USER, kRunKey, 0, nullptr, 0,
                        KEY_SET_VALUE, nullptr, &key, nullptr) !=
        ERROR_SUCCESS) {
      return;
    }
    RegSetValueExW(key, value.c_str(), 0, REG_SZ,
                   reinterpret_cast<const BYTE*>(command.c_str()),
                   static_cast<DWORD>((command.size() + 1) * sizeof(wchar_t)));
    RegCloseKey(key);
    return;
  }
  HKEY key = nullptr;
  if (RegOpenKeyExW(HKEY_CURRENT_USER, kRunKey, 0, KEY_SET_VALUE, &key) !=
      ERROR_SUCCESS) {
    return;
  }
  RegDeleteValueW(key, value.c_str());
  RegCloseKey(key);
}

void LaunchBackgroundChild() {
  const std::wstring image = ExecutablePath();
  if (image.empty()) return;
  std::wstring command = L"\"" + image + L"\" --ling-background";
  STARTUPINFOW startup{};
  startup.cb = sizeof(startup);
  PROCESS_INFORMATION process{};
  if (!CreateProcessW(image.c_str(), command.data(), nullptr, nullptr, FALSE,
                      CREATE_NO_WINDOW, nullptr, nullptr, &startup, &process)) {
    return;
  }
  CloseHandle(process.hThread);
  CloseHandle(process.hProcess);
}

std::wstring InstanceName(const std::string& channel) {
  const auto sid = CurrentUserSid();
  if (sid.empty()) return {};
  return L"Local\\LingPartner.Gui." +
         std::wstring(channel.begin(), channel.end()) + L"." + sid;
}

struct WakeTarget {
  const std::string channel;
  const std::wstring marker;
  const std::wstring image;
  const bool silent;
  bool found = false;
};

BOOL CALLBACK WakeExistingWindow(HWND window, LPARAM context) {
  auto& target = *reinterpret_cast<WakeTarget*>(context);
  if (!GetPropW(window, target.marker.c_str())) return TRUE;
  DWORD pid = 0;
  GetWindowThreadProcessId(window, &pid);
  if (!pid || pid == GetCurrentProcessId()) return TRUE;
  wchar_t name[128];
  if (GetClassNameW(window, name, 128) <= 0 ||
      wcscmp(name, kWindowClassName) != 0) return TRUE;
  if (!target.image.empty()) {
    HANDLE process = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, FALSE, pid);
    if (!process) return TRUE;
    std::wstring path(32768, L'\0');
    DWORD length = static_cast<DWORD>(path.size());
    const bool same = QueryFullProcessImageNameW(process, 0, path.data(), &length)
                      && _wcsicmp(target.image.c_str(), path.c_str()) == 0;
    CloseHandle(process);
    if (!same) return TRUE;
    if (target.silent) {
      target.found = true;
      return FALSE;
    }
    // A user launch may transfer foreground permission to our original GUI.
    AllowSetForegroundWindow(pid);
  }
  COPYDATASTRUCT data{};
  data.dwData = kCopyDataMagic;
  data.cbData = static_cast<DWORD>(target.channel.size());
  data.lpData = const_cast<char*>(target.channel.data());
  DWORD_PTR reply = 0;
  if (SendMessageTimeoutW(window, WM_COPYDATA, 0,
                          reinterpret_cast<LPARAM>(&data),
                          SMTO_ABORTIFHUNG | SMTO_BLOCK, 1500, &reply) &&
      reply != 0) {
    target.found = true;
    return FALSE;
  }
  return TRUE;
}

bool NotifyExistingInstance(const std::string& channel,
                            const std::wstring& image, bool silent) {
  WakeTarget target{channel, InstanceName(channel), image, silent};
  if (target.marker.empty()) return false;
  EnumWindows(WakeExistingWindow, reinterpret_cast<LPARAM>(&target));
  return target.found;
}

}  // namespace

bool FlutterWindow::RestoreRunningInstance(const std::wstring& image,
                                           bool silent) {
  // The installed path is unique to this edition. Other copies still go
  // through the per-user, per-channel mutex once Dart selects the edition.
  return NotifyExistingInstance("personal", image, silent) ||
         NotifyExistingInstance("community", image, silent);
}

FlutterWindow::FlutterWindow(const flutter::DartProject& project,
                             bool startup_hidden)
    : project_(project), startup_hidden_(startup_hidden) {}

FlutterWindow::~FlutterWindow() {}

bool FlutterWindow::OnCreate() {
  if (!Win32Window::OnCreate()) {
    return false;
  }

  RECT frame = GetClientArea();

  // The size here must match the window dimensions to avoid unnecessary surface
  // creation / destruction in the startup path.
  flutter_controller_ = std::make_unique<flutter::FlutterViewController>(
      frame.right - frame.left, frame.bottom - frame.top, project_);
  // Ensure that basic setup of the controller was successful.
  if (!flutter_controller_->engine() || !flutter_controller_->view()) {
    return false;
  }
  if (!SetChildContent(flutter_controller_->view()->GetNativeWindow())) {
    return false;
  }

  app_icon_channel_ =
      std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
          flutter_controller_->engine()->messenger(), "dshpartner/app_icon",
          &flutter::StandardMethodCodec::GetInstance());
  app_icon_channel_->SetMethodCallHandler(
      [this](const flutter::MethodCall<flutter::EncodableValue>& call,
             std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>>
                 result) {
        if (call.method_name() != "setAppIcon") {
          result->NotImplemented();
          return;
        }
        std::string variant;
        const auto* arguments =
            std::get_if<flutter::EncodableMap>(call.arguments());
        if (arguments != nullptr) {
          const auto found =
              arguments->find(flutter::EncodableValue("variant"));
          if (found != arguments->end()) {
            const auto* value = std::get_if<std::string>(&found->second);
            if (value != nullptr) variant = *value;
          }
        }
        if (variant.empty()) {
          result->Error("invalid_arguments", "缺少应用图标名称");
          return;
        }
        if (!ApplyAppIcon(variant)) {
          result->Error("apply_failed", "应用图标暂时无法切换");
          return;
        }
        result->Success();
      });

  tray_ = std::make_unique<TrayIcon>(GetHandle());
  tray_->Add(L"LingPartner");
  tray_->SetHiddenToTray(startup_hidden_);

  shell_channel_ =
      std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
          flutter_controller_->engine()->messenger(), "dshpartner/desktop_shell",
          &flutter::StandardMethodCodec::GetInstance());
  shell_channel_->SetMethodCallHandler(
      [this](const flutter::MethodCall<flutter::EncodableValue>& call,
             std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>>
                 result) { HandleShellCall(call, std::move(result)); });

  if (!startup_hidden_) {
    flutter_controller_->engine()->SetNextFrameCallback([&]() {
      this->Show();
    });
  }

  // Flutter can complete the first frame before the "show window" callback is
  // registered. The following call ensures a frame is pending to ensure the
  // window is shown. It is a no-op if the first frame hasn't completed yet.
  flutter_controller_->ForceRedraw();

  return true;
}

bool FlutterWindow::ApplyAppIcon(const std::string& variant) {
  const int resource_id = ResourceIdForVariant(variant);
  HWND window = GetHandle();
  if (resource_id == 0 || window == nullptr) return false;

  HINSTANCE instance = GetModuleHandleW(nullptr);
  HICON large_icon = static_cast<HICON>(LoadImageW(
      instance, MAKEINTRESOURCEW(resource_id), IMAGE_ICON,
      GetSystemMetrics(SM_CXICON), GetSystemMetrics(SM_CYICON),
      LR_DEFAULTCOLOR));
  HICON small_icon = static_cast<HICON>(LoadImageW(
      instance, MAKEINTRESOURCEW(resource_id), IMAGE_ICON,
      GetSystemMetrics(SM_CXSMICON), GetSystemMetrics(SM_CYSMICON),
      LR_DEFAULTCOLOR));
  if (large_icon == nullptr || small_icon == nullptr) {
    if (large_icon != nullptr) DestroyIcon(large_icon);
    if (small_icon != nullptr) DestroyIcon(small_icon);
    return false;
  }

  SendMessageW(window, WM_SETICON, ICON_BIG,
               reinterpret_cast<LPARAM>(large_icon));
  SendMessageW(window, WM_SETICON, ICON_SMALL,
               reinterpret_cast<LPARAM>(small_icon));
  if (app_icon_big_ != nullptr) DestroyIcon(static_cast<HICON>(app_icon_big_));
  if (app_icon_small_ != nullptr) {
    DestroyIcon(static_cast<HICON>(app_icon_small_));
  }
  app_icon_big_ = large_icon;
  app_icon_small_ = small_icon;
  return true;
}

void FlutterWindow::NotifyShell(const std::string& method) {
  if (!shell_channel_) return;
  shell_channel_->InvokeMethod(
      method, std::make_unique<flutter::EncodableValue>());
}

void FlutterWindow::NotifyShellBool(const std::string& method, bool value) {
  if (!shell_channel_) return;
  shell_channel_->InvokeMethod(method,
                               std::make_unique<flutter::EncodableValue>(value));
}

void FlutterWindow::RestoreToFront(bool from_alert) {
  HWND window = GetHandle();
  if (window == nullptr) return;
  if (tray_) tray_->SetHiddenToTray(false);
  // Tray startup never showed a first frame. Use the same maximized
  // presentation as a cold launch, also when a second launch wakes us.
  Show();
  SetForegroundWindow(window);
  BringWindowToTop(window);
  NotifyShellBool("onRestored", from_alert);
}

void FlutterWindow::RequestQuit() {
  if (quitting_) return;
  if (shell_channel_) {
    // Flutter owns the quit decision while a draft confirmation is open.
    // Only exitApp commits the quit. A cancelled quit leaves the tray usable.
    if (!IsWindowVisible(GetHandle()) || IsIconic(GetHandle())) {
      RestoreToFront();
    }
    NotifyShell("onQuitRequested");
  } else if (tray_) {
    tray_->Remove();
    PostQuitMessage(0);
  }
}

void FlutterWindow::HandleTrayCommand(UINT command) {
  switch (command) {
    case TrayIcon::kOpen:
      RestoreToFront();
      break;
    case TrayIcon::kUnfinished:
      RestoreToFront();
      NotifyShell("onOpenWork");
      break;
    case TrayIcon::kPause:
      paused_ = !paused_;
      if (tray_) tray_->SetPaused(paused_);
      NotifyShellBool("onPauseChanged", paused_);
      break;
    case TrayIcon::kStartup:
      WriteStartupRegistry(channel_, !startup_enabled_);
      startup_enabled_ = ReadStartupRegistry(channel_);
      if (tray_) tray_->SetStartup(startup_enabled_);
      NotifyShellBool("onStartupChanged", startup_enabled_);
      break;
    case TrayIcon::kExit:
      RequestQuit();
      break;
    default:
      break;
  }
}

void FlutterWindow::HandleTrayCallback(WPARAM event) {
  if (event == WM_LBUTTONDBLCLK) {
    RestoreToFront();
  } else if (event == NIN_BALLOONUSERCLICK) {
    if (tray_ && !quitting_ && tray_->CanOpenAlert()) {
      RestoreToFront(true);
    }
  } else if (event == WM_RBUTTONUP || event == WM_CONTEXTMENU) {
    if (!tray_) return;
    const UINT command = tray_->ShowContextMenu();
    if (command != 0) HandleTrayCommand(command);
  }
}

void FlutterWindow::HandleShellCall(
    const flutter::MethodCall<flutter::EncodableValue>& call,
    std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result) {
  const std::string method = call.method_name();
  if (method == "setQuickChatHotkey") {
    const auto* chord = std::get_if<int32_t>(call.arguments());
    if (!chord || *chord < 0 || *chord > 0x7ff) {
      result->Error("invalid_arguments", "快捷键无效");
      return;
    }
    if (*chord != quick_chord_) {
      // 先试注册，再撤销旧组合。冲突时旧键仍然有效。
      const int next = quick_hotkey_id_ == 41 ? 42 : 41;
      const UINT key = static_cast<UINT>(*chord) & 0xff;
      const UINT mods = static_cast<UINT>(*chord) >> 8;
      const bool allowed = key == VK_SPACE || key == VK_RETURN ||
          (key >= VK_LEFT && key <= VK_DOWN) ||
          (key >= '0' && key <= '9') || (key >= 'A' && key <= 'Z') ||
          (key >= VK_F1 && key <= VK_F11);
      if (*chord && (!allowed || !(mods & (MOD_CONTROL | MOD_ALT)) ||
          (key == VK_F4 && mods == MOD_ALT) ||
          !RegisterHotKey(GetHandle(), next, mods | MOD_NOREPEAT, key))) {
        result->Success(flutter::EncodableValue(false));
        return;
      }
      if (quick_hotkey_id_) UnregisterHotKey(GetHandle(), quick_hotkey_id_);
      quick_hotkey_id_ = *chord ? next : 0;
      quick_chord_ = *chord;
    }
    result->Success(flutter::EncodableValue(true));
    return;
  }
  if (method == "showQuickChat") {
    const auto* engine = std::get_if<int64_t>(call.arguments());
    if (!engine || !quick_chat_.Open(*engine, channel_, [this]() {
          NotifyShell("onQuickChatHidden");
        }, [this](const std::vector<std::string>& paths) {
          if (!shell_channel_) return;
          flutter::EncodableList files;
          for (const auto& path : paths) files.emplace_back(path);
          shell_channel_->InvokeMethod(
              "onQuickChatFiles", std::make_unique<flutter::EncodableValue>(files));
        })) {
      result->Error("no_view", "无法创建快聊窗口");
      return;
    }
    flutter::EncodableMap state;
    state[flutter::EncodableValue("view")] = flutter::EncodableValue(quick_chat_.view_id());
    state[flutter::EncodableValue("pinned")] = flutter::EncodableValue(quick_chat_.pinned());
    result->Success(flutter::EncodableValue(state));
    return;
  }
  if (method == "pinQuickChat") {
    result->Success(flutter::EncodableValue(quick_chat_.TogglePin()));
    return;
  }
  if (method == "finishQuickChat" || method == "expandQuickChat") {
    const bool expand = method == "expandQuickChat";
    quick_chat_.Hide(!expand);
    if (expand) RestoreToFront();
    result->Success();
    return;
  }
  const auto* arguments = std::get_if<flutter::EncodableMap>(call.arguments());
  auto bool_arg = [&arguments](const char* key, bool* out) {
    if (arguments == nullptr) return false;
    const auto found = arguments->find(flutter::EncodableValue(key));
    if (found == arguments->end()) return false;
    const auto* value = std::get_if<bool>(&found->second);
    if (value == nullptr) return false;
    *out = *value;
    return true;
  };
  if (method == "claimSingleInstance") {
    std::string channel;
    if (arguments != nullptr) {
      const auto found = arguments->find(flutter::EncodableValue("channel"));
      if (found != arguments->end()) {
        const auto* value = std::get_if<std::string>(&found->second);
        if (value != nullptr) channel = *value;
      }
    }
    if (channel != "personal" && channel != "community" && channel != "preview") {
      result->Error("invalid_arguments", "缺少渠道标识");
      return;
    }
    if (channel == "preview") {
      channel_ = channel;
      // The local preview is foreground-only and has no startup or tray entry.
      close_to_tray_ = false;
      if (tray_) tray_->Remove();
      tray_.reset();
      SetWindowTextW(GetHandle(), L"LingPartner Preview");
      result->Success(flutter::EncodableValue(true));
      return;
    }
    if (instance_mutex_ != nullptr) {
      result->Success(flutter::EncodableValue(true));
      return;
    }
    const auto name = InstanceName(channel);
    HANDLE mutex = name.empty() ? nullptr : CreateMutexW(nullptr, TRUE, name.c_str());
    if (mutex == nullptr) {
      result->Error("instance_failed", "无法确认已有实例");
      return;
    }
    if (GetLastError() == ERROR_ALREADY_EXISTS) {
      CloseHandle(mutex);
      if (!startup_hidden_) NotifyExistingInstance(channel, {}, false);
      if (tray_) tray_->Remove();
      result->Success(flutter::EncodableValue(false));
      return;
    }
    if (!SetPropW(GetHandle(), name.c_str(), mutex)) {
      CloseHandle(mutex);
      result->Error("instance_failed", "无法标记主窗口");
      return;
    }
    instance_mutex_ = mutex;
    channel_ = channel;
    startup_enabled_ = ReadStartupRegistry(channel_);
    if (tray_) tray_->SetStartup(startup_enabled_);
    if (startup_hidden_ && !background_launched_) {
      LaunchBackgroundChild();
      background_launched_ = true;
    }
    result->Success(flutter::EncodableValue(true));
    return;
  }
  if (method == "placeToolbar") {
    const auto* bounds = std::get_if<flutter::EncodableList>(call.arguments());
    if (bounds && bounds->size() == 2) {
      const auto* left = std::get_if<int32_t>(&bounds->at(0));
      const auto* directory = std::get_if<int32_t>(&bounds->at(1));
      if (left && directory && *left >= 0 && *directory >= 0) {
        SetToolbar(*left, *directory);
        result->Success();
        return;
      }
    }
    result->Error("invalid_arguments", "Invalid toolbar position");
    return;
  }
  if (method == "configureFrame") {
    const auto* extent = std::get_if<int32_t>(call.arguments());
    if (!extent || *extent <= 0 || *extent > 128) {
      result->Error("invalid_arguments", "窗口操作区尺寸无效");
      return;
    }
    SetCaptionExtent(*extent);
    result->Success();
    return;
  }
  if (method == "minimizeWindow" || method == "toggleMaximizeWindow" ||
      method == "closeWindow") {
    const HWND window = GetHandle();
    WPARAM command = SC_CLOSE;
    if (method == "minimizeWindow") {
      command = SC_MINIMIZE;
    } else if (method == "toggleMaximizeWindow") {
      command = IsZoomed(window) ? SC_RESTORE : SC_MAXIMIZE;
    }
    // SC_CLOSE follows WM_CLOSE, including hide-to-tray and draft checks.
    PostMessageW(window, WM_SYSCOMMAND, command, 0);
    result->Success();
    return;
  }
  if (method == "showTrayAlert") {
    const auto* message = std::get_if<std::string>(call.arguments());
    const bool accepted = message && tray_ && instance_mutex_ && !quitting_ &&
                          tray_->ShowAlert(*message);
    if (accepted) {
      // Only the public message crosses this channel. Flutter retains the
      // local destination until this balloon is clicked or withdrawn.
      shell_channel_->InvokeMethod(
          "onTrayAlertAccepted",
          std::make_unique<flutter::EncodableValue>(*message));
    }
    result->Success(flutter::EncodableValue(accepted));
    return;
  }
  if (method == "getState") {
    flutter::EncodableMap state;
    state[flutter::EncodableValue("maximized")] =
        flutter::EncodableValue(maximized_);
    state[flutter::EncodableValue("closeToTray")] =
        flutter::EncodableValue(close_to_tray_);
    state[flutter::EncodableValue("paused")] =
        flutter::EncodableValue(paused_);
    state[flutter::EncodableValue("startupEnabled")] =
        flutter::EncodableValue(startup_enabled_);
    state[flutter::EncodableValue("startupHidden")] =
        flutter::EncodableValue(startup_hidden_);
    state[flutter::EncodableValue("channel")] =
        flutter::EncodableValue(channel_);
    result->Success(flutter::EncodableValue(state));
    return;
  }
  if (method == "setCloseToTray") {
    bool enabled = true;
    if (!bool_arg("enabled", &enabled)) {
      result->Error("invalid_arguments", "缺少开关状态");
      return;
    }
    close_to_tray_ = channel_ != "preview" && enabled;
    result->Success();
    return;
  }
  if (method == "setPaused") {
    bool paused = false;
    if (!bool_arg("paused", &paused)) {
      result->Error("invalid_arguments", "缺少暂停状态");
      return;
    }
    paused_ = paused;
    if (tray_) tray_->SetPaused(paused_);
    result->Success();
    return;
  }
  if (method == "setStartup" && channel_ == "preview") {
    result->Success(flutter::EncodableValue(false));
    return;
  }
  if (method == "setStartup") {
    bool enabled = false;
    if (!bool_arg("enabled", &enabled)) {
      result->Error("invalid_arguments", "缺少开机启动开关");
      return;
    }
    WriteStartupRegistry(channel_, enabled);
    startup_enabled_ = ReadStartupRegistry(channel_);
    if (tray_) tray_->SetStartup(startup_enabled_);
    result->Success(flutter::EncodableValue(startup_enabled_));
    return;
  }
  if (method == "exitApp") {
    if (tray_) tray_->Remove();
    quitting_ = true;
    PostQuitMessage(0);
    result->Success();
    return;
  }
  result->NotImplemented();
}

void FlutterWindow::OnDestroy() {
  quick_chat_.Shutdown();
  if (quick_hotkey_id_) {
    UnregisterHotKey(GetHandle(), quick_hotkey_id_);
    quick_hotkey_id_ = quick_chord_ = 0;
  }
  if (shell_channel_) {
    shell_channel_->SetMethodCallHandler(nullptr);
    shell_channel_.reset();
  }
  if (tray_) {
    tray_->Remove();
    tray_.reset();
  }
  if (instance_mutex_ != nullptr) {
    if (GetHandle()) RemovePropW(GetHandle(), InstanceName(channel_).c_str());
    CloseHandle(instance_mutex_);
    instance_mutex_ = nullptr;
  }
  if (app_icon_channel_) {
    app_icon_channel_->SetMethodCallHandler(nullptr);
    app_icon_channel_.reset();
  }
  if (app_icon_big_ != nullptr) {
    DestroyIcon(static_cast<HICON>(app_icon_big_));
    app_icon_big_ = nullptr;
  }
  if (app_icon_small_ != nullptr) {
    DestroyIcon(static_cast<HICON>(app_icon_small_));
    app_icon_small_ = nullptr;
  }
  if (flutter_controller_) {
    flutter_controller_ = nullptr;
  }

  Win32Window::OnDestroy();
}

void FlutterWindow::SetMaximizeHover(bool hovered) {
  if (hovered == maximize_hovered_) return;
  maximize_hovered_ = hovered;
  NotifyShellBool("onMaximizeHover", hovered);
}

LRESULT
FlutterWindow::MessageHandler(HWND hwnd, UINT const message,
                              WPARAM const wparam,
                              LPARAM const lparam) noexcept {
  switch (message) {
    case WM_HOTKEY:
      if (quick_hotkey_id_ && wparam == static_cast<WPARAM>(quick_hotkey_id_) &&
          HIWORD(lparam) == (quick_chord_ & 0xff) &&
          (LOWORD(lparam) & 0x0f) == (quick_chord_ >> 8)) {
        if (quick_chat_.foreground()) {
          quick_chat_.Hide();
        } else {
          NotifyShell("onQuickChat");
        }
        return 0;
      }
      break;
    case WM_SIZE:
      if ((wparam == SIZE_RESTORED || wparam == SIZE_MAXIMIZED) &&
          maximized_ != (wparam == SIZE_MAXIMIZED)) {
        maximized_ = wparam == SIZE_MAXIMIZED;
        NotifyShellBool("onMaximized", maximized_);
      }
      break;
    case WM_NCMOUSEMOVE:
      // Keep the non-client move visible to Windows for Snap Layouts.
      if (wparam == HTMAXBUTTON && !maximize_hovered_) {
        TRACKMOUSEEVENT track{sizeof(track), TME_NONCLIENT | TME_LEAVE, hwnd, 0};
        TrackMouseEvent(&track);
      }
      SetMaximizeHover(wparam == HTMAXBUTTON);
      break;
    case WM_NCMOUSELEAVE:
      if (!maximize_captured_) SetMaximizeHover(false);
      break;
    case WM_NCLBUTTONDOWN:
    case WM_NCLBUTTONDBLCLK:
      if (wparam == HTMAXBUTTON) {
        // Windows owns this hit, not the Flutter button. Commit on release
        // over the same target, so a drag away or lost capture cancels it.
        SetCapture(hwnd);
        maximize_captured_ = GetCapture() == hwnd;
        if (maximize_captured_) {
          SetMaximizeHover(true);
          NotifyShellBool("onMaximizePress", true);
        }
        return 0;
      }
      break;
    case WM_MOUSEMOVE:
    case WM_LBUTTONUP:
      if (maximize_captured_) {
        POINT point{GET_X_LPARAM(lparam), GET_Y_LPARAM(lparam)};
        ClientToScreen(hwnd, &point);
        const bool inside =
            FrameHitTest(hwnd, MAKELPARAM(point.x, point.y)) == HTMAXBUTTON;
        SetMaximizeHover(inside);
        if (message == WM_LBUTTONUP) {
          ReleaseCapture();
          if (inside) {
            PostMessageW(hwnd, WM_SYSCOMMAND,
                         IsZoomed(hwnd) ? SC_RESTORE : SC_MAXIMIZE, 0);
          }
        }
        return 0;
      }
      break;
    case WM_CAPTURECHANGED:
      if (maximize_captured_) {
        maximize_captured_ = false;
        NotifyShellBool("onMaximizePress", false);
        SetMaximizeHover(false);
      }
      break;
    case WM_QUERYENDSESSION:
      if (lparam & ENDSESSION_CLOSEAPP) return TRUE;
      break;
    case WM_ENDSESSION:
      // A confirmed application update must follow the same draft and
      // background shutdown checks as Exit, even for a hidden tray window.
      if (lparam & ENDSESSION_CLOSEAPP) {
        if (wparam) RequestQuit();
        return 0;
      }
      break;
    case WM_CLOSE:
      if (close_to_tray_ && !quitting_) {
        ShowWindow(hwnd, SW_HIDE);
        if (tray_) tray_->SetHiddenToTray(true);
      } else {
        RequestQuit();
      }
      return 0;
    case TrayIcon::kCallbackMessage:
      HandleTrayCallback(static_cast<WPARAM>(LOWORD(lparam)));
      return 0;
    case WM_COPYDATA: {
      const auto* data = reinterpret_cast<const COPYDATASTRUCT*>(lparam);
      if (data != nullptr && data->dwData == kCopyDataMagic &&
          data->cbData <= 16 && data->lpData != nullptr) {
        const std::string channel(static_cast<const char*>(data->lpData),
                                  data->cbData);
        if (instance_mutex_ && !quitting_ && channel == channel_) {
          RestoreToFront();
          return TRUE;
        }
      }
      return FALSE;
    }
    default:
      break;
  }

  // Give Flutter, including plugins, an opportunity to handle window messages.
  if (flutter_controller_) {
    std::optional<LRESULT> result =
        flutter_controller_->HandleTopLevelWindowProc(hwnd, message, wparam,
                                                      lparam);
    if (result) {
      return *result;
    }
  }

  switch (message) {
    case WM_FONTCHANGE:
      if (flutter_controller_) flutter_controller_->engine()->ReloadSystemFonts();
      break;
  }

  return Win32Window::MessageHandler(hwnd, message, wparam, lparam);
}

#include <flutter/dart_project.h>
#include <flutter/flutter_engine.h>
#include <flutter_webrtc/flutter_web_r_t_c_plugin.h>
#include <windows.h>
#include <tlhelp32.h>

#include <chrono>
#include <memory>
#include <string>
#include <utility>
#include <vector>

#include "flutter_window.h"
#include "utils.h"

namespace {
std::wstring ImagePath(HANDLE process) {
  std::wstring path(32768, L'\0');
  DWORD size = static_cast<DWORD>(path.size());
  if (!QueryFullProcessImageNameW(process, 0, path.data(), &size)) return {};
  path.resize(size);
  return path;
}

DWORD ApplicationParent(const std::wstring& image) {
  HANDLE snapshot = CreateToolhelp32Snapshot(TH32CS_SNAPPROCESS, 0);
  if (snapshot == INVALID_HANDLE_VALUE) return 0;
  PROCESSENTRY32W entry{};
  entry.dwSize = sizeof(entry);
  DWORD parent = 0;
  if (Process32FirstW(snapshot, &entry)) {
    do {
      if (entry.th32ProcessID == GetCurrentProcessId()) {
        parent = entry.th32ParentProcessID;
        break;
      }
    } while (Process32NextW(snapshot, &entry));
  }
  CloseHandle(snapshot);
  if (parent == 0) return 0;
  HANDLE process = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, FALSE, parent);
  if (!process) return 0;
  const auto path = ImagePath(process);
  CloseHandle(process);
  return path == image ? parent : 0;
}

#ifdef _DEBUG
std::wstring SmokeEvent(DWORD id) {
  return L"Local\\LingPartner.DebugSmoke." + std::to_wstring(id);
}

DWORD WINAPI WatchSmokeParent(void* parent) {
  // Never leave the debug client behind if the controller disappears or
  // the engine stops processing messages. This handle belongs to this child.
  WaitForSingleObject(parent, 30000);
  CloseHandle(parent);
  ExitProcess(EXIT_FAILURE);
}

bool AuthorizeSmokeClient(DWORD parent, const std::string& nonce) {
  if (parent == 0 || nonce.size() != 32 ||
      nonce.find_first_not_of("0123456789abcdef") != std::string::npos) {
    return false;
  }
  HANDLE proof = OpenEventW(SYNCHRONIZE, FALSE, SmokeEvent(parent).c_str());
  if (!proof) return false;
  const bool active = WaitForSingleObject(proof, 0) == WAIT_OBJECT_0;
  CloseHandle(proof);
  if (!active) return false;
  HANDLE process = OpenProcess(SYNCHRONIZE, FALSE, parent);
  if (!process) return false;
  HANDLE watchdog =
      CreateThread(nullptr, 0, WatchSmokeParent, process, 0, nullptr);
  if (!watchdog) {
    CloseHandle(process);
    return false;
  }
  CloseHandle(watchdog);
  return true;
}
#endif

int RunApplication() {
  const auto image = ImagePath(GetCurrentProcess());
  if (image.empty()) return EXIT_FAILURE;
  const auto folder = image.substr(0, image.find_last_of(L"\\/"));
  flutter::DartProject project(folder + L"\\data");
  auto args = GetCommandLineArguments();
  bool headless = false;
  bool startup_hidden = false;
  if (!args.empty()) {
    if (args.size() == 1 && args.front() == "--tray-startup") {
      startup_hidden = true;
      args.clear();
    } else if (args.size() == 1 && args.front() == "--ling-background" &&
        ApplicationParent(image) != 0) {
      headless = true;
    }
#ifdef _DEBUG
    if (args.size() == 1 && args.front() == "--ling-smoke") {
      // Kept for exactly the lifetime of the debug controller process.
      const auto name = SmokeEvent(GetCurrentProcessId());
      HANDLE proof = CreateEventW(nullptr, TRUE, TRUE, name.c_str());
      if (!proof || GetLastError() == ERROR_ALREADY_EXISTS) return EXIT_FAILURE;
      headless = true;
    } else if (args.size() == 2 && args.front() == "--ling-smoke-window") {
      const DWORD parent = ApplicationParent(image);
      if (!AuthorizeSmokeClient(parent, args[1])) return EXIT_FAILURE;
      args.emplace_back(std::to_string(parent));
      headless = true;
    }
#endif
    // Unknown command lines must not fall through to showing a window.
    if (!headless && !startup_hidden) return EXIT_FAILURE;
  }
  if (!headless && FlutterWindow::RestoreRunningInstance(image, startup_hidden)) {
    return EXIT_SUCCESS;
  }
  MSG msg{};
  if (headless) {
    PeekMessageW(&msg, nullptr, 0, 0, PM_NOREMOVE);
    args.emplace_back(std::to_string(GetCurrentThreadId()));
  }
  const bool enable_data_channel = headless && !args.empty() &&
      (args.front() == "--ling-background" || args.front() == "--ling-smoke");
  project.set_dart_entrypoint_arguments(std::move(args));
  std::unique_ptr<flutter::FlutterEngine> engine;
  std::unique_ptr<FlutterWindow> window;
  if (headless) {
    engine = std::make_unique<flutter::FlutterEngine>(project);
    if (!engine->Run()) return EXIT_FAILURE;
    // Window and service are separate engines. Only the data-channel plugin
    // is needed in this engine. UI plugins require a window.
    if (enable_data_channel) {
      FlutterWebRTCPluginRegisterWithRegistrar(
          engine->GetRegistrarForPlugin("FlutterWebRTCPlugin"));
    }
  } else {
    window = std::make_unique<FlutterWindow>(project, startup_hidden);
    if (!window->Create(L"LingPartner", Win32Window::Point(10, 10),
                        Win32Window::Size(1120, 760))) {
      return EXIT_FAILURE;
    }
    window->SetQuitOnClose(true);
  }
  if (engine) {
    for (;;) {
      const auto delay = engine->ProcessMessages();
      const auto ms = std::chrono::duration_cast<std::chrono::milliseconds>(
          delay).count();
      const DWORD timeout = ms > 1000 ? 1000 : static_cast<DWORD>(ms);
      if (MsgWaitForMultipleObjectsEx(0, nullptr, timeout, QS_ALLINPUT,
                                     MWMO_INPUTAVAILABLE) == WAIT_FAILED) {
        return EXIT_FAILURE;
      }
      while (PeekMessageW(&msg, nullptr, 0, 0, PM_REMOVE)) {
        if (msg.message == WM_QUIT) return static_cast<int>(msg.wParam);
        TranslateMessage(&msg);
        DispatchMessageW(&msg);
      }
    }
  }
  BOOL result = 0;
  while ((result = GetMessageW(&msg, nullptr, 0, 0)) > 0) {
    TranslateMessage(&msg);
    DispatchMessageW(&msg);
  }
  // Dispose the engine and its callbacks while the derived window is intact.
  // Waiting for the base destructor skips FlutterWindow::OnDestroy.
  window->Destroy();
  return result < 0 ? EXIT_FAILURE : static_cast<int>(msg.wParam);
}
}  // namespace

int APIENTRY wWinMain(HINSTANCE, HINSTANCE, wchar_t*, int) {
  if (FAILED(CoInitializeEx(nullptr, COINIT_APARTMENTTHREADED))) {
    return EXIT_FAILURE;
  }
  const int result = RunApplication();
  CoUninitialize();
  return result;
}

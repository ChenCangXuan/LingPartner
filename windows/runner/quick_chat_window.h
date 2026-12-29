#pragma once
#include <flutter_windows.h>
#include <windows.h>

#include <functional>
#include <string>
#include <vector>

#include "quick_chat_shadow.h"

// One persistent top-level window. The main Flutter controller owns the engine.
class QuickChatWindow {
 public:
  using FileDrop = std::function<void(const std::vector<std::string>&)>;
  ~QuickChatWindow();
  bool Open(int64_t engine_id, const std::string& edition,
            std::function<void()> hidden, FileDrop drop);
  void Hide(bool restore_focus = true);
  void Shutdown();
  bool TogglePin();
  bool pinned() const { return pinned_; }
  bool foreground() const {
    return window_ && GetForegroundWindow() == window_;
  }
  int64_t view_id() const {
    return FlutterDesktopViewControllerGetViewId(controller_);
  }

 private:
  static LRESULT CALLBACK WindowProc(HWND, UINT, WPARAM, LPARAM);
  static LRESULT CALLBACK ChildProc(HWND, UINT, WPARAM, LPARAM, UINT_PTR,
                                    DWORD_PTR);
  LRESULT HitTest(LPARAM) const;
  void RoundWindow();
  void Save();
  void Position();
  std::wstring settings_;
  std::function<void()> hidden_;
  FileDrop drop_;
  HWND window_ = nullptr;
  HWND child_ = nullptr;
  HWND previous_ = nullptr;
  FlutterDesktopViewControllerRef controller_ = nullptr;
  QuickChatShadow shadow_;
  SIZE rounded_size_{};
  int rounded_diameter_ = 0;
  bool pinned_ = false;
};

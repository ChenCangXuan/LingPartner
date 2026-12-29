#pragma once

#include <windows.h>

// Separate from the rounded Flutter window, whose region clips all child paint.
class QuickChatShadow {
 public:
  QuickChatShadow() = default;
  QuickChatShadow(const QuickChatShadow&) = delete;
  QuickChatShadow& operator=(const QuickChatShadow&) = delete;
  ~QuickChatShadow();

  void Sync(HWND chat, int corner_radius);
  void Hide();
  void Destroy();

 private:
  HWND window_ = nullptr;
  SIZE size_{};
  UINT dpi_ = 0;
};

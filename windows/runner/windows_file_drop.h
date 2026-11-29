#ifndef RUNNER_WINDOWS_FILE_DROP_H_
#define RUNNER_WINDOWS_FILE_DROP_H_

#include <windows.h>

namespace flutter {
class BinaryMessenger;
}

// Registers a copy-only Explorer drop target on the Flutter view window.
// Construct and destroy on the view's platform thread.
class WindowsFileDrop {
 public:
  WindowsFileDrop(HWND window, flutter::BinaryMessenger* messenger) noexcept;
  ~WindowsFileDrop();

  WindowsFileDrop(const WindowsFileDrop&) = delete;
  WindowsFileDrop& operator=(const WindowsFileDrop&) = delete;

 private:
  class DropTarget;

  HWND window_;
  DropTarget* target_ = nullptr;
};

#endif  // RUNNER_WINDOWS_FILE_DROP_H_

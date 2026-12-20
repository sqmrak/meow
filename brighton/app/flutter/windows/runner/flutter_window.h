#ifndef RUNNER_FLUTTER_WINDOW_H_
#define RUNNER_FLUTTER_WINDOW_H_

#include <flutter/dart_project.h>
#include <flutter/encodable_value.h>
#include <flutter/flutter_view_controller.h>
#include <flutter/method_channel.h>

#include <memory>

#include "win32_window.h"

// A window that does nothing but host a Flutter view.
class FlutterWindow : public Win32Window {
 public:
  // Creates a new FlutterWindow hosting a Flutter view running |project|.
  explicit FlutterWindow(const flutter::DartProject& project);
  virtual ~FlutterWindow();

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

  // Files dropped on the window go to Dart on "dev.brighton.app/drop" (the .ipa install)
  std::unique_ptr<flutter::MethodChannel<flutter::EncodableValue>> drop_channel_;

  // "dev.brighton.app/window": compact (the window shrinks to the phone, aspect = width / height) and restore
  std::unique_ptr<flutter::MethodChannel<flutter::EncodableValue>> window_channel_;
  WINDOWPLACEMENT placement_before_compact_{};
  LONG_PTR saved_style_ = 0;
  bool compact_ = false;
  void Compact(double aspect);
  void RestoreFromCompact();
  WNDPROC view_procedure_ = nullptr;
  void HandleDrop(HDROP drop);
  static LRESULT CALLBACK ViewProcedure(HWND window, UINT message, WPARAM wparam, LPARAM lparam);
};

#endif  // RUNNER_FLUTTER_WINDOW_H_

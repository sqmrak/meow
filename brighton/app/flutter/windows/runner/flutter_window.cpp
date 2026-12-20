#include "flutter_window.h"

#include <optional>
#include <shellapi.h>
#include <string>
#include <variant>

#include <flutter/standard_method_codec.h>

#include "flutter/generated_plugin_registrant.h"

FlutterWindow::FlutterWindow(const flutter::DartProject& project)
    : project_(project) {}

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
  RegisterPlugins(flutter_controller_->engine());
  SetChildContent(flutter_controller_->view()->GetNativeWindow());

  // the Flutter view covers the client area, so dropped files reach its window: it takes them in a subclass
  drop_channel_ = std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
      flutter_controller_->engine()->messenger(), "dev.brighton.app/drop",
      &flutter::StandardMethodCodec::GetInstance());
  window_channel_ = std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
      flutter_controller_->engine()->messenger(), "dev.brighton.app/window",
      &flutter::StandardMethodCodec::GetInstance());
  window_channel_->SetMethodCallHandler([this](const auto& call, auto result) {
    if (call.method_name() == "compact") {
      double aspect = 0.6;
      if (const auto* value = std::get_if<double>(call.arguments())) aspect = *value;
      Compact(aspect);
      result->Success();
    } else if (call.method_name() == "restore") {
      RestoreFromCompact();
      result->Success();
    } else if (call.method_name() == "move") {
      ReleaseCapture();
      SendMessageW(GetHandle(), WM_NCLBUTTONDOWN, HTCAPTION, 0);
      result->Success();
    } else {
      result->NotImplemented();
    }
  });

  HWND view = flutter_controller_->view()->GetNativeWindow();
  SetPropW(view, L"BrightonWindow", this);
  view_procedure_ = reinterpret_cast<WNDPROC>(
      SetWindowLongPtrW(view, GWLP_WNDPROC, reinterpret_cast<LONG_PTR>(&FlutterWindow::ViewProcedure)));
  DragAcceptFiles(view, TRUE);
  DragAcceptFiles(GetHandle(), TRUE);

  flutter_controller_->engine()->SetNextFrameCallback([&]() {
    this->Show();
  });

  // Flutter can complete the first frame before the "show window" callback is
  // registered. The following call ensures a frame is pending to ensure the
  // window is shown. It is a no-op if the first frame hasn't completed yet.
  flutter_controller_->ForceRedraw();

  return true;
}

LRESULT CALLBACK FlutterWindow::ViewProcedure(HWND window, UINT message, WPARAM wparam, LPARAM lparam) {
  auto self = static_cast<FlutterWindow*>(GetPropW(window, L"BrightonWindow"));
  if (!self) return DefWindowProcW(window, message, wparam, lparam);
  if (message == WM_DROPFILES) {
    self->HandleDrop(reinterpret_cast<HDROP>(wparam));
    return 0;
  }
  return CallWindowProcW(self->view_procedure_, window, message, wparam, lparam);
}

void FlutterWindow::HandleDrop(HDROP drop) {
  flutter::EncodableList paths;
  UINT count = DragQueryFileW(drop, 0xFFFFFFFF, nullptr, 0);
  for (UINT index = 0; index < count; index++) {
    UINT length = DragQueryFileW(drop, index, nullptr, 0);
    std::wstring path(length + 1, L'\0');
    DragQueryFileW(drop, index, path.data(), length + 1);
    path.resize(length);
    int bytes = WideCharToMultiByte(CP_UTF8, 0, path.c_str(), -1, nullptr, 0, nullptr, nullptr);
    if (bytes <= 1) continue;
    std::string utf8(static_cast<size_t>(bytes), '\0');
    WideCharToMultiByte(CP_UTF8, 0, path.c_str(), -1, utf8.data(), bytes, nullptr, nullptr);
    utf8.resize(static_cast<size_t>(bytes - 1));
    paths.push_back(flutter::EncodableValue(utf8));
  }
  DragFinish(drop);
  if (drop_channel_ && !paths.empty()) {
    drop_channel_->InvokeMethod("drop", std::make_unique<flutter::EncodableValue>(paths));
  }
}

void FlutterWindow::Compact(double aspect) {
  HWND window = GetHandle();
  if (!window || aspect <= 0.1 || aspect > 10) return;
  if (!compact_) {
    placement_before_compact_.length = sizeof(placement_before_compact_);
    GetWindowPlacement(window, &placement_before_compact_);
    if (IsZoomed(window)) ShowWindow(window, SW_RESTORE);
    saved_style_ = GetWindowLongPtrW(window, GWL_STYLE);
    SetWindowLongPtrW(window, GWL_STYLE, (saved_style_ & ~WS_OVERLAPPEDWINDOW) | WS_POPUP);
    compact_ = true;
  }
  MONITORINFO monitor{sizeof(monitor)};
  GetMonitorInfoW(MonitorFromWindow(window, MONITOR_DEFAULTTONEAREST), &monitor);
  RECT work = monitor.rcWork;
  LONG height = static_cast<LONG>((work.bottom - work.top) * 0.85);
  LONG limit = static_cast<LONG>((work.right - work.left) * 0.85);
  if (height * aspect > limit) height = static_cast<LONG>(limit / aspect);
  LONG width = static_cast<LONG>(height * aspect);
  LONG left = work.left + (work.right - work.left - width) / 2;
  LONG top = work.top + (work.bottom - work.top - height) / 2;
  SetWindowPos(window, nullptr, left, top, width, height,
               SWP_NOZORDER | SWP_NOACTIVATE | SWP_FRAMECHANGED);
}

void FlutterWindow::RestoreFromCompact() {
  if (!compact_) return;
  compact_ = false;
  SetWindowLongPtrW(GetHandle(), GWL_STYLE, saved_style_);
  SetWindowPos(GetHandle(), nullptr, 0, 0, 0, 0,
               SWP_NOMOVE | SWP_NOSIZE | SWP_NOZORDER | SWP_FRAMECHANGED);
  SetWindowPlacement(GetHandle(), &placement_before_compact_);
}

void FlutterWindow::OnDestroy() {
  if (flutter_controller_) {
    HWND view = flutter_controller_->view()->GetNativeWindow();
    if (view_procedure_) SetWindowLongPtrW(view, GWLP_WNDPROC, reinterpret_cast<LONG_PTR>(view_procedure_));
    RemovePropW(view, L"BrightonWindow");
    drop_channel_ = nullptr;
    window_channel_ = nullptr;
    flutter_controller_ = nullptr;
  }

  Win32Window::OnDestroy();
}

LRESULT
FlutterWindow::MessageHandler(HWND hwnd, UINT const message,
                              WPARAM const wparam,
                              LPARAM const lparam) noexcept {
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
    case WM_DROPFILES:
      HandleDrop(reinterpret_cast<HDROP>(wparam));
      return 0;
    case WM_FONTCHANGE:
      flutter_controller_->engine()->ReloadSystemFonts();
      break;
  }

  return Win32Window::MessageHandler(hwnd, message, wparam, lparam);
}

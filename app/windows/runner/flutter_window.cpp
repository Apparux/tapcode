#include "flutter_window.h"

#include <flutter/standard_method_codec.h>
#include <shlobj.h>

#include <cstdint>
#include <optional>
#include <string>
#include <utility>
#include <variant>
#include <vector>

#include "clipboard_files.h"
#include "drop_target.h"
#include "flutter/generated_plugin_registrant.h"
#include "updater/update_core.h"

namespace {

std::wstring Utf8ToWide(const std::string& utf8) {
  if (utf8.empty()) {
    return {};
  }
  const int size = ::MultiByteToWideChar(
      CP_UTF8, 0, utf8.data(), static_cast<int>(utf8.size()), nullptr, 0);
  if (size <= 0) {
    return {};
  }
  std::wstring wide(static_cast<size_t>(size), L'\0');
  ::MultiByteToWideChar(CP_UTF8, 0, utf8.data(), static_cast<int>(utf8.size()),
                        wide.data(), size);
  return wide;
}

bool RevealInExplorer(const std::wstring& path) {
  if (path.empty()) {
    return false;
  }
  PIDLIST_ABSOLUTE pidl = nullptr;
  if (FAILED(::SHParseDisplayName(path.c_str(), nullptr, &pidl, 0, nullptr)) ||
      pidl == nullptr) {
    return false;
  }
  // cidl 為 0 時 pidl 直接指向目標項目，由檔案總管開啟上層資料夾並選取該檔。
  const HRESULT hr = ::SHOpenFolderAndSelectItems(pidl, 0, nullptr, 0);
  ::ILFree(pidl);
  return SUCCEEDED(hr);
}

// 交給 Dart 的檔案清單（lib/platform/paste_files.dart 的 PasteFiles.decode）：太大、讀不到的沒有 data。
flutter::EncodableValue ItemsValue(std::vector<tap_paste::PastedItem> items) {
  flutter::EncodableList list;
  list.reserve(items.size());
  for (auto& item : items) {
    flutter::EncodableMap map;
    map[flutter::EncodableValue("name")] =
        flutter::EncodableValue(std::move(item.name));
    map[flutter::EncodableValue("type")] =
        flutter::EncodableValue(std::move(item.type));
    if (item.has_data) {
      map[flutter::EncodableValue("data")] =
          flutter::EncodableValue(std::move(item.data));
    }
    if (item.directory) {
      map[flutter::EncodableValue("directory")] = flutter::EncodableValue(true);
    }
    if (!item.error.empty()) {
      map[flutter::EncodableValue("error")] =
          flutter::EncodableValue(std::move(item.error));
    }
    list.push_back(flutter::EncodableValue(std::move(map)));
  }
  return flutter::EncodableValue(std::move(list));
}

bool NumberAt(const flutter::EncodableMap& map, const char* key, double* out) {
  const auto it = map.find(flutter::EncodableValue(key));
  if (it == map.end()) {
    return false;
  }
  if (const auto* value = std::get_if<double>(&it->second)) {
    *out = *value;
    return true;
  }
  if (const auto* value = std::get_if<int32_t>(&it->second)) {
    *out = static_cast<double>(*value);
    return true;
  }
  if (const auto* value = std::get_if<int64_t>(&it->second)) {
    *out = static_cast<double>(*value);
    return true;
  }
  return false;
}

// Dart 交來的範圍（lib/logic/drop_zone.dart 的 DropZones.toMap）；null 或缺欄位時是沒有會話畫面在收。
std::optional<tap_paste::DropZones> ZonesFrom(
    const flutter::EncodableValue* arguments) {
  if (arguments == nullptr) {
    return std::nullopt;
  }
  const auto* map = std::get_if<flutter::EncodableMap>(arguments);
  if (map == nullptr) {
    return std::nullopt;
  }
  tap_paste::DropZones zones;
  if (!NumberAt(*map, "x", &zones.x) || !NumberAt(*map, "y", &zones.y) ||
      !NumberAt(*map, "width", &zones.width) ||
      !NumberAt(*map, "height", &zones.height) ||
      !NumberAt(*map, "cancelX", &zones.cancel_x) ||
      !NumberAt(*map, "cancelY", &zones.cancel_y) ||
      !NumberAt(*map, "cancelWidth", &zones.cancel_width) ||
      !NumberAt(*map, "cancelHeight", &zones.cancel_height)) {
    return std::nullopt;
  }
  return zones;
}

}  // namespace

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

  window_chrome_channel_ =
      std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
          flutter_controller_->engine()->messenger(),
          "tap-code/window-chrome",
          &flutter::StandardMethodCodec::GetInstance());
  window_chrome_channel_->SetMethodCallHandler(
      [this](const flutter::MethodCall<flutter::EncodableValue>& call,
             std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>>
                 result) {
        HandleWindowChromeCall(call, std::move(result));
      });

  file_reveal_channel_ =
      std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
          flutter_controller_->engine()->messenger(), "tap-code/file-reveal",
          &flutter::StandardMethodCodec::GetInstance());
  file_reveal_channel_->SetMethodCallHandler(
      [this](const flutter::MethodCall<flutter::EncodableValue>& call,
             std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>>
                 result) {
        HandleFileRevealCall(call, std::move(result));
      });

  self_update_channel_ = std::make_unique<SelfUpdateChannel>(
      flutter_controller_->engine()->messenger(), GetHandle());

  paste_channel_ =
      std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
          flutter_controller_->engine()->messenger(), "tap-code/paste",
          &flutter::StandardMethodCodec::GetInstance());
  paste_channel_->SetMethodCallHandler(
      [this](const flutter::MethodCall<flutter::EncodableValue>& call,
             std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>>
                 result) { HandlePasteCall(call, std::move(result)); });

  drop_channel_ =
      std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
          flutter_controller_->engine()->messenger(), "tap-code/drop",
          &flutter::StandardMethodCodec::GetInstance());
  drop_channel_->SetMethodCallHandler(
      [this](const flutter::MethodCall<flutter::EncodableValue>& call,
             std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>>
                 result) { HandleDropCall(call, std::move(result)); });

  SetChildContent(flutter_controller_->view()->GetNativeWindow());
  RegisterDropTarget();

  flutter_controller_->engine()->SetNextFrameCallback([&]() {
    this->Show();
    // 自更新後由更新助手啟動時，助手照這個確認檔判斷新版已正常畫出第一幀。
    tap_update::RecordLaunchedBuild();
  });

  // Flutter can complete the first frame before the "show window" callback is
  // registered. The following call ensures a frame is pending to ensure the
  // window is shown. It is a no-op if the first frame hasn't completed yet.
  flutter_controller_->ForceRedraw();

  return true;
}

void FlutterWindow::OnDestroy() {
  // Flutter 畫面的視窗還在時撤銷（之後再撤銷 OLE 找不到視窗，拖放目標的參照就留著）。
  RevokeDropTarget();
  drop_channel_ = nullptr;
  paste_channel_ = nullptr;
  self_update_channel_ = nullptr;
  file_reveal_channel_ = nullptr;
  window_chrome_channel_ = nullptr;
  if (flutter_controller_) {
    flutter_controller_ = nullptr;
  }

  Win32Window::OnDestroy();
}

void FlutterWindow::HandleWindowChromeCall(
    const flutter::MethodCall<flutter::EncodableValue>& call,
    std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result) {
  if (call.method_name() != "appearance") {
    result->NotImplemented();
    return;
  }

  bool dark = true;
  bool has_color = false;
  uint32_t argb = 0;
  if (call.arguments() != nullptr) {
    if (const auto* args =
            std::get_if<flutter::EncodableMap>(call.arguments())) {
      const auto dark_it = args->find(flutter::EncodableValue("dark"));
      if (dark_it != args->end()) {
        if (const auto* value = std::get_if<bool>(&dark_it->second)) {
          dark = *value;
        }
      }
      const auto color_it = args->find(flutter::EncodableValue("color"));
      if (color_it != args->end()) {
        if (const auto* v32 = std::get_if<int32_t>(&color_it->second)) {
          argb = static_cast<uint32_t>(*v32);
          has_color = true;
        } else if (const auto* v64 = std::get_if<int64_t>(&color_it->second)) {
          argb = static_cast<uint32_t>(*v64);
          has_color = true;
        }
      }
    }
  }

  ApplyAppearance(dark, has_color, argb);
  result->Success();
}

void FlutterWindow::HandleFileRevealCall(
    const flutter::MethodCall<flutter::EncodableValue>& call,
    std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result) {
  if (call.method_name() != "reveal") {
    result->NotImplemented();
    return;
  }
  const auto* path =
      call.arguments() != nullptr
          ? std::get_if<std::string>(call.arguments())
          : nullptr;
  if (path == nullptr || path->empty()) {
    result->Success(flutter::EncodableValue(false));
    return;
  }
  result->Success(flutter::EncodableValue(RevealInExplorer(Utf8ToWide(*path))));
}

void FlutterWindow::HandlePasteCall(
    const flutter::MethodCall<flutter::EncodableValue>& call,
    std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result) {
  const std::string& method = call.method_name();
  if (method == "read") {
    tap_paste::ClipboardContent content = tap_paste::ReadClipboard(GetHandle());
    flutter::EncodableList types;
    types.reserve(content.types.size());
    for (auto& type : content.types) {
      types.push_back(flutter::EncodableValue(std::move(type)));
    }
    flutter::EncodableMap map;
    map[flutter::EncodableValue("text")] =
        flutter::EncodableValue(std::move(content.text));
    map[flutter::EncodableValue("types")] =
        flutter::EncodableValue(std::move(types));
    map[flutter::EncodableValue("files")] =
        ItemsValue(std::move(content.files));
    result->Success(flutter::EncodableValue(std::move(map)));
    return;
  }
  if (method == "accept") {
    // Windows 沒有系統選單的「粘贴」要攔（只有 Ctrl+V，Dart 會問 read）：不必記住哪個輸入卡在收。
    result->Success();
    return;
  }
  result->NotImplemented();
}

void FlutterWindow::HandleDropCall(
    const flutter::MethodCall<flutter::EncodableValue>& call,
    std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result) {
  if (call.method_name() != "zones") {
    result->NotImplemented();
    return;
  }
  if (drop_target_ != nullptr) {
    drop_target_->SetZones(ZonesFrom(call.arguments()));
  }
  result->Success();
}

void FlutterWindow::RegisterDropTarget() {
  view_window_ = flutter_controller_->view()->GetNativeWindow();
  if (view_window_ == nullptr) {
    return;
  }
  auto* target = new tap_paste::DropTarget(
      view_window_,
      [this](double x, double y) {
        if (!drop_channel_) {
          return;
        }
        flutter::EncodableMap point;
        point[flutter::EncodableValue("x")] = flutter::EncodableValue(x);
        point[flutter::EncodableValue("y")] = flutter::EncodableValue(y);
        drop_channel_->InvokeMethod(
            "over", std::make_unique<flutter::EncodableValue>(std::move(point)));
      },
      [this]() {
        if (drop_channel_) {
          drop_channel_->InvokeMethod("leave", nullptr);
        }
      },
      [this](double x, double y, std::vector<tap_paste::PastedItem> files) {
        if (!drop_channel_) {
          return;
        }
        flutter::EncodableMap dropped;
        dropped[flutter::EncodableValue("x")] = flutter::EncodableValue(x);
        dropped[flutter::EncodableValue("y")] = flutter::EncodableValue(y);
        dropped[flutter::EncodableValue("text")] =
            flutter::EncodableValue(std::string());
        dropped[flutter::EncodableValue("files")] = ItemsValue(std::move(files));
        drop_channel_->InvokeMethod(
            "drop",
            std::make_unique<flutter::EncodableValue>(std::move(dropped)));
      });
  // 需要 OLE（main.cpp 的 OleInitialize）；登記不了時照舊執行，只是不能拖檔案進來。
  if (FAILED(::RegisterDragDrop(view_window_, target))) {
    target->Detach();
    target->Release();
    return;
  }
  drop_target_ = target;
}

void FlutterWindow::RevokeDropTarget() {
  if (drop_target_ == nullptr) {
    return;
  }
  ::RevokeDragDrop(view_window_);
  drop_target_->Detach();
  drop_target_->Release();
  drop_target_ = nullptr;
  view_window_ = nullptr;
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
    case WM_FONTCHANGE:
      flutter_controller_->engine()->ReloadSystemFonts();
      break;
  }

  return Win32Window::MessageHandler(hwnd, message, wparam, lparam);
}

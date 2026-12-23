#ifndef RUNNER_FLUTTER_WINDOW_H_
#define RUNNER_FLUTTER_WINDOW_H_

#include <flutter/dart_project.h>
#include <flutter/encodable_value.h>
#include <flutter/flutter_view_controller.h>
#include <flutter/method_channel.h>

#include <memory>

#include "self_update_channel.h"
#include "win32_window.h"

namespace tap_paste {
class DropTarget;
}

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
  void HandleWindowChromeCall(
      const flutter::MethodCall<flutter::EncodableValue>& call,
      std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result);
  void HandleFileRevealCall(
      const flutter::MethodCall<flutter::EncodableValue>& call,
      std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result);
  void HandlePasteCall(
      const flutter::MethodCall<flutter::EncodableValue>& call,
      std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result);
  void HandleDropCall(
      const flutter::MethodCall<flutter::EncodableValue>& call,
      std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result);
  void RegisterDropTarget();
  void RevokeDropTarget();

  // The project to run.
  flutter::DartProject project_;

  // The Flutter instance hosted by this window.
  std::unique_ptr<flutter::FlutterViewController> flutter_controller_;

  // 與 Dart 端同步系統標題列深淺色與底色的通道（僅實作 appearance，其餘回未實作）。
  std::unique_ptr<flutter::MethodChannel<flutter::EncodableValue>>
      window_chrome_channel_;

  // 以 Shell API（SHOpenFolderAndSelectItems）在檔案總管中選取檔案，避免逗號與空白被命令列誤切。
  std::unique_ptr<flutter::MethodChannel<flutter::EncodableValue>>
      file_reveal_channel_;

  // 「设置 → 客户端」自更新的原生端（tap-code/self-update-windows）。
  std::unique_ptr<SelfUpdateChannel> self_update_channel_;

  // 在輸入卡按 Ctrl+V 時讀剪貼簿裡的檔案與圖片（tap-code/paste 的 read，clipboard_files.cpp）。
  std::unique_ptr<flutter::MethodChannel<flutter::EncodableValue>>
      paste_channel_;

  // 把檔案拖進會話畫面（tap-code/drop，drop_target.cpp）。
  std::unique_ptr<flutter::MethodChannel<flutter::EncodableValue>>
      drop_channel_;

  // Flutter 畫面的視窗與登記在它上面的拖放目標（OLE 拿著一份參照，關視窗前要撤銷）。
  HWND view_window_ = nullptr;
  tap_paste::DropTarget* drop_target_ = nullptr;
};

#endif  // RUNNER_FLUTTER_WINDOW_H_

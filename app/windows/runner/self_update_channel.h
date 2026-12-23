#ifndef RUNNER_SELF_UPDATE_CHANNEL_H_
#define RUNNER_SELF_UPDATE_CHANNEL_H_

#include <flutter/binary_messenger.h>
#include <flutter/encodable_value.h>
#include <flutter/method_channel.h>
#include <windows.h>

#include <memory>

// 「设置 → 客户端」自更新的原生端（通道 tap-code/self-update-windows）。下載、sha256 與簽章核對在 Dart 端
// （lib/platform/self_update_windows_native.dart）；這裡只做 Dart 做不到或必須在原生端再確認的部分：
// 安裝位置預檢、讀取安裝檔的建置號、重新核對安裝檔並啟動更新助手，以及以互動模式開啟安裝檔。
class SelfUpdateChannel {
 public:
  SelfUpdateChannel(flutter::BinaryMessenger* messenger, HWND window);

 private:
  void Handle(const flutter::MethodCall<flutter::EncodableValue>& call,
              std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result);

  std::unique_ptr<flutter::MethodChannel<flutter::EncodableValue>> channel_;
  HWND window_;
};

#endif  // RUNNER_SELF_UPDATE_CHANNEL_H_

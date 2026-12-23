#ifndef RUNNER_CLIPBOARD_FILES_H_
#define RUNNER_CLIPBOARD_FILES_H_

// 在輸入卡貼上、拖進會話畫面的檔案與圖片（Dart 那邊見 lib/platform/paste_files.dart、drop_files.dart）：讀剪貼簿與
// OLE 拖放的資料物件，整理成交給 Dart 的項目。這裡只用 Win32，不碰 Flutter 的型別，由 flutter_window.cpp 轉成通道的格式。

#include <windows.h>
#include <objidl.h>

#include <cstddef>
#include <cstdint>
#include <string>
#include <vector>

namespace tap_paste {

// 後端上傳的上限（server/src/uploads.rs 的 LIMIT）：超過的不讀內容，Dart 照後端的回應寫「文件太大」。
constexpr std::size_t kUploadLimit = 25 * 1024 * 1024;

// 交給 Dart 的一個項目：`{name, type, data?, directory?, error?}`。
struct PastedItem {
  std::string name;  // UTF-8
  std::string type;  // MIME；資料夾是空字串
  std::vector<uint8_t> data;
  bool has_data = false;  // 太大、讀不到時沒有內容
  bool directory = false;
  std::string error;  // UTF-8；空字串是沒有錯誤
};

// 剪貼簿這一刻的內容：`{text, types, files}`。
struct ClipboardContent {
  std::string text;
  std::vector<std::string> types;
  std::vector<PastedItem> files;
};

// 讀剪貼簿的文字、類型清單與要上傳的檔案：檔案總管拷貝的檔案（CF_HDROP）一律讀；只有圖片時照
// lib/logic/composer.dart 的 pastedFiles 規則判斷，會貼文字（Word、Excel 附帶的預覽圖）時不讀圖片、不轉碼。
ClipboardContent ReadClipboard(HWND owner);

// 拖放的資料物件裡有沒有收得下的東西（檔案、虛擬檔案、圖片）。
bool CanReadDataObject(IDataObject* data);

// 拖放的資料物件裡的檔案：檔案總管的 CF_HDROP、瀏覽器與 Outlook 這類只給內容的虛擬檔案（FileGroupDescriptorW 加
// FileContents）、只有圖片資料的（PNG、CF_DIB）。
std::vector<PastedItem> ReadDataObject(IDataObject* data);

}  // namespace tap_paste

#endif  // RUNNER_CLIPBOARD_FILES_H_

// 測試用的假客户端：帶版本資源（FILEVERSION 第四段為 FAKE_BUILD），照參數或環境變數決定行為。
//   --mode parent:<毫秒>   當作發起更新的主程式：活這麼久後自己結束
//   無參數時讀 TAP_TEST_APP_MODE_<建置號>：
//     ok（預設）   寫出確認檔後再活 TAP_TEST_APP_LIFE_MS（預設 3000）毫秒
//     crash        立刻以 3 結束，不寫確認檔
//     noconfirm    不寫確認檔，活 TAP_TEST_APP_LIFE_MS 毫秒
// 每次啟動都在 TAP_TEST_LAUNCH_LOG 追加一行「<建置號> <模式>」；執行期間與真的客户端一樣持有
// Local\TapCode.Client.SingleInstance（安裝檔的 AppMutex 照它判斷客户端是否仍在執行）。
#include <windows.h>

#include <string>

#ifndef FAKE_BUILD
#error FAKE_BUILD is required
#endif

namespace {

std::wstring Env(const wchar_t* name) {
  wchar_t buf[4096];
  const DWORD len = ::GetEnvironmentVariableW(name, buf, 4096);
  return len > 0 && len < 4096 ? std::wstring(buf, len) : std::wstring();
}

void Append(const std::wstring& path, const std::string& line) {
  if (path.empty()) return;
  HANDLE file = ::CreateFileW(path.c_str(), FILE_APPEND_DATA, FILE_SHARE_READ | FILE_SHARE_WRITE,
                              nullptr, OPEN_ALWAYS, FILE_ATTRIBUTE_NORMAL, nullptr);
  if (file == INVALID_HANDLE_VALUE) return;
  DWORD written = 0;
  ::WriteFile(file, line.data(), static_cast<DWORD>(line.size()), &written, nullptr);
  ::CloseHandle(file);
}

void WriteConfirm() {
  const std::wstring root = Env(L"TAP_TEST_UPDATES_ROOT");
  if (root.empty()) return;
  const std::wstring path = root + L"\\launched-build";
  HANDLE file = ::CreateFileW(path.c_str(), GENERIC_WRITE, FILE_SHARE_READ, nullptr, CREATE_ALWAYS,
                              FILE_ATTRIBUTE_NORMAL, nullptr);
  if (file == INVALID_HANDLE_VALUE) return;
  const std::string text = std::to_string(FAKE_BUILD) + "\n";
  DWORD written = 0;
  ::WriteFile(file, text.data(), static_cast<DWORD>(text.size()), &written, nullptr);
  ::CloseHandle(file);
}

DWORD LifeMs() {
  const std::wstring text = Env(L"TAP_TEST_APP_LIFE_MS");
  return text.empty() ? 3000 : static_cast<DWORD>(std::stoul(text));
}

}  // namespace

int APIENTRY wWinMain(_In_ HINSTANCE, _In_opt_ HINSTANCE, _In_ wchar_t*, _In_ int) {
  HANDLE mutex = ::CreateMutexW(nullptr, FALSE, L"Local\\TapCode.Client.SingleInstance");
  int argc = 0;
  wchar_t** argv = ::CommandLineToArgvW(::GetCommandLineW(), &argc);
  std::wstring mode;
  if (argc >= 3 && std::wstring(argv[1]) == L"--mode") mode = argv[2];
  if (mode.empty()) mode = Env((L"TAP_TEST_APP_MODE_" + std::to_wstring(FAKE_BUILD)).c_str());
  if (mode.empty()) mode = L"ok";
  std::string mode_utf8;
  mode_utf8.reserve(mode.size());
  for (wchar_t ch : mode) mode_utf8.push_back(static_cast<char>(ch & 0x7f));
  Append(Env(L"TAP_TEST_LAUNCH_LOG"), std::to_string(FAKE_BUILD) + " " + mode_utf8 + "\n");

  if (mode.rfind(L"parent:", 0) == 0) {
    ::Sleep(static_cast<DWORD>(std::stoul(mode.substr(7))));
    return 0;
  }
  if (mode == L"crash") return 3;
  if (mode == L"ok") WriteConfirm();
  ::Sleep(LifeMs());
  if (mutex != nullptr) ::CloseHandle(mutex);
  return 0;
}

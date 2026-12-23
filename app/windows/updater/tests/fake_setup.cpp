// 測試用的假安裝檔（帶版本資源，FILEVERSION 第四段為 FAKE_BUILD），模擬 Inno Setup 的靜默安裝：
// 把 TAP_TEST_SETUP_PAYLOAD 的內容複製到 /DIR= 指定的資料夾，並在 HKCU\<TAP_TEST_UNINSTALL_KEY> 寫入登記。
//   TAP_TEST_SETUP_MODE=ok（預設）｜fail（只複製一部分後以 5 結束）
// 安裝前資料夾已存在時在 TAP_TEST_SETUP_LOG 記一行 dir-existed（更新助手應先把舊目錄改名，這行不該出現）。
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

void Log(const std::string& line) {
  const std::wstring path = Env(L"TAP_TEST_SETUP_LOG");
  if (path.empty()) return;
  HANDLE file = ::CreateFileW(path.c_str(), FILE_APPEND_DATA, FILE_SHARE_READ | FILE_SHARE_WRITE,
                              nullptr, OPEN_ALWAYS, FILE_ATTRIBUTE_NORMAL, nullptr);
  if (file == INVALID_HANDLE_VALUE) return;
  DWORD written = 0;
  const std::string text = line + "\n";
  ::WriteFile(file, text.data(), static_cast<DWORD>(text.size()), &written, nullptr);
  ::CloseHandle(file);
}

bool CopyTree(const std::wstring& from, const std::wstring& to, int* budget) {
  ::CreateDirectoryW(to.c_str(), nullptr);
  WIN32_FIND_DATAW data;
  HANDLE find = ::FindFirstFileW((from + L"\\*").c_str(), &data);
  if (find == INVALID_HANDLE_VALUE) return true;
  do {
    const std::wstring name = data.cFileName;
    if (name == L"." || name == L"..") continue;
    if (budget != nullptr && --*budget < 0) {
      ::FindClose(find);
      return false;
    }
    if (data.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY) {
      if (!CopyTree(from + L"\\" + name, to + L"\\" + name, budget)) {
        ::FindClose(find);
        return false;
      }
    } else if (!::CopyFileW((from + L"\\" + name).c_str(), (to + L"\\" + name).c_str(), FALSE)) {
      ::FindClose(find);
      return false;
    }
  } while (::FindNextFileW(find, &data));
  ::FindClose(find);
  return true;
}

void SetString(HKEY key, const wchar_t* name, const std::wstring& value) {
  ::RegSetValueExW(key, name, 0, REG_SZ, reinterpret_cast<const BYTE*>(value.c_str()),
                   static_cast<DWORD>((value.size() + 1) * sizeof(wchar_t)));
}

}  // namespace

int APIENTRY wWinMain(_In_ HINSTANCE, _In_opt_ HINSTANCE, _In_ wchar_t*, _In_ int) {
  int argc = 0;
  wchar_t** argv = ::CommandLineToArgvW(::GetCommandLineW(), &argc);
  std::wstring dir;
  for (int i = 1; i < argc; ++i) {
    const std::wstring arg = argv[i];
    if (arg.rfind(L"/DIR=", 0) == 0) dir = arg.substr(5);
  }
  if (dir.empty()) return 2;
  if (::GetFileAttributesW(dir.c_str()) != INVALID_FILE_ATTRIBUTES) Log("dir-existed");
  const std::wstring mode = Env(L"TAP_TEST_SETUP_MODE");
  int budget = 2;
  const bool ok = CopyTree(Env(L"TAP_TEST_SETUP_PAYLOAD"), dir, mode == L"fail" ? &budget : nullptr);
  if (mode == L"fail" || !ok) {
    Log("failed");
    return 5;
  }
  // 卸載程式的佔位檔，讓預檢認得這是安裝檔管理的目錄。
  const std::wstring unins = dir + L"\\unins000.exe";
  ::CloseHandle(::CreateFileW(unins.c_str(), GENERIC_WRITE, 0, nullptr, CREATE_ALWAYS,
                              FILE_ATTRIBUTE_NORMAL, nullptr));
  HKEY key = nullptr;
  if (::RegCreateKeyExW(HKEY_CURRENT_USER, Env(L"TAP_TEST_UNINSTALL_KEY").c_str(), 0, nullptr, 0,
                        KEY_WRITE, nullptr, &key, nullptr) == ERROR_SUCCESS) {
    SetString(key, L"Inno Setup: App Path", dir);
    SetString(key, L"DisplayVersion", std::to_wstring(FAKE_BUILD));
    ::RegCloseKey(key);
  }
  Log("installed " + std::to_string(FAKE_BUILD));
  return 0;
}

// tap-code-updater.exe：主程式退出後，以靜默模式執行已校驗的安裝檔完成更新。
// 由主程式複製到更新快取目錄後啟動（不從安裝目錄執行，安裝目錄才能整個改名）；
// 只等主程式自己的程序結束，不結束任何程序。流程見 update_core.cpp 的 RunUpdatePlan。
#include <windows.h>
#include <shellapi.h>

#include <string>

#include "update_core.h"

namespace {

void LogLine(const std::wstring& path, const std::wstring& message) {
  if (path.empty()) return;
  const std::string utf8 = tap_update::WideToUtf8(L"[updater] " + message + L"\r\n");
  HANDLE file = ::CreateFileW(path.c_str(), FILE_APPEND_DATA, FILE_SHARE_READ | FILE_SHARE_WRITE,
                              nullptr, OPEN_ALWAYS, FILE_ATTRIBUTE_NORMAL, nullptr);
  if (file == INVALID_HANDLE_VALUE) return;
  DWORD written = 0;
  ::WriteFile(file, utf8.data(), static_cast<DWORD>(utf8.size()), &written, nullptr);
  ::CloseHandle(file);
}

}  // namespace

int APIENTRY wWinMain(_In_ HINSTANCE, _In_opt_ HINSTANCE, _In_ wchar_t*, _In_ int) {
  // 只從系統資料夾載入動態連結的 DLL，不從快取目錄或目前目錄載入。
  ::SetDefaultDllDirectories(LOAD_LIBRARY_SEARCH_SYSTEM32);
  ::SetErrorMode(SEM_FAILCRITICALERRORS | SEM_NOOPENFILEERRORBOX);

  int argc = 0;
  wchar_t** argv = ::CommandLineToArgvW(::GetCommandLineW(), &argc);
  if (argv == nullptr) return 2;

  tap_update::UpdatePlan plan;
  std::wstring error;
  const bool parsed = tap_update::ParsePlanArguments(argc, argv, &plan, &error);
  ::LocalFree(argv);
  if (!parsed) {
    LogLine(plan.log_file.empty() ? tap_update::UpdaterLogFile() : plan.log_file,
            L"ABORT invalid arguments: " + error);
    if (plan.parent != nullptr) ::CloseHandle(plan.parent);
    return 2;
  }

  // 安裝檔必須在本次的快取目錄裡，快取目錄必須在更新根目錄底下：參數錯誤時不碰其他位置。
  if (!tap_update::IsUnder(plan.cache_dir, plan.updates_root) ||
      !tap_update::IsUnder(plan.setup_path, plan.cache_dir) ||
      tap_update::IsUnder(plan.cache_dir, plan.install_dir) ||
      tap_update::IsUnder(plan.install_dir, plan.updates_root)) {
    LogLine(plan.log_file, L"ABORT paths outside the update cache");
    ::CloseHandle(plan.parent);
    return 2;
  }

  // 同一時間只跑一個更新助手。
  HANDLE mutex = ::CreateMutexW(nullptr, FALSE, L"Local\\TapCode.Client.Updater");
  if (mutex == nullptr || ::GetLastError() == ERROR_ALREADY_EXISTS) {
    LogLine(plan.log_file, L"ABORT another updater is running");
    if (mutex != nullptr) ::CloseHandle(mutex);
    ::CloseHandle(plan.parent);
    return 3;
  }

  const int code = tap_update::RunUpdatePlan(plan);
  ::CloseHandle(mutex);
  return code;
}

// Windows 用戶端 App 內自更新的原生共用邏輯：主程式（runner）與更新助手（tap-code-updater.exe）都編入這一份。
// 只用 Win32 與系統內建的 CNG（BCrypt），不依賴 Flutter，可單獨編譯測試（app/windows/updater/tests/）。
// 安裝檔（Inno Setup）負責寫入新版，助手只在主程式退出後
// 先把舊目錄改名備份、再以靜默模式執行安裝檔、確認新版能啟動，失敗時把備份換回原位。
#ifndef TAP_CODE_UPDATE_CORE_H_
#define TAP_CODE_UPDATE_CORE_H_

#include <windows.h>

#include <cstdint>
#include <string>
#include <vector>

namespace tap_update {

// 安裝檔（app/windows/installer/tap-code.iss 的 AppId）登記在「應用程式與功能」的機碼，位於 HKEY_CURRENT_USER。
constexpr const wchar_t kUninstallKey[] =
    L"Software\\Microsoft\\Windows\\CurrentVersion\\Uninstall\\"
    L"{7C3E2A51-5B8D-4E0F-9A61-2F4D8B6C1E93}_is1";

// 更新助手的檔名：隨主程式放在安裝目錄，執行前先複製到更新快取目錄。
constexpr const wchar_t kHelperName[] = L"tap-code-updater.exe";

// 本次更新的狀態與快取都放在 %LOCALAPPDATA%\Tap-Code 底下（與 path_provider 的 Tap-Code\Tap-Code 分開）。
constexpr const wchar_t kAppDataDirName[] = L"Tap-Code";

std::wstring Utf8ToWide(const std::string& utf8);
std::string WideToUtf8(const std::wstring& wide);

// 路徑工具：統一成完整路徑、去掉結尾的反斜線（磁碟根目錄保留「C:\」）。
std::wstring FullPath(const std::wstring& path);
std::wstring ParentDirectory(const std::wstring& path);
std::wstring FileNameOf(const std::wstring& path);
std::wstring JoinPath(const std::wstring& dir, const std::wstring& name);
bool SamePath(const std::wstring& a, const std::wstring& b);
// child 是否在 dir 底下（不含 dir 本身），比對不分大小寫。
bool IsUnder(const std::wstring& child, const std::wstring& dir);

bool PathExists(const std::wstring& path);
bool IsDirectory(const std::wstring& path);
bool IsReparsePoint(const std::wstring& path);
// 目錄樹裡有沒有重新解析點（符號連結、目錄連接、雲端佔位檔等），不跟隨連結。
bool TreeHasReparsePoint(const std::wstring& root);
// 目錄樹的總大小（位元組），不跟隨連結。
uint64_t TreeSize(const std::wstring& root);

// 刪除整個目錄樹：遇到重新解析點只刪除連結本身，絕不進入連結指向的位置。
bool RemoveTree(const std::wstring& root);
// 同一磁碟區內改名（不允許跨磁碟區複製）；檔案暫時被佔用（防毒掃描等）時重試到 timeout_ms。
bool MoveWithRetry(const std::wstring& from, const std::wstring& to, DWORD timeout_ms,
                   DWORD* last_error);

std::wstring ExecutablePath();
std::wstring KnownFolder(const GUID& id);
std::wstring LocalAppDataRoot();  // %LOCALAPPDATA%\Tap-Code
std::wstring UpdatesRoot();       // %LOCALAPPDATA%\Tap-Code\updates
std::wstring LastErrorFile();     // %LOCALAPPDATA%\Tap-Code\last-update-error.json
std::wstring UpdaterLogFile();    // %LOCALAPPDATA%\Tap-Code\logs\updater.log

// 執行檔版本資源 FILEVERSION 第四段（發佈時為內部建置號），讀不到時為 0。
uint32_t FileBuildNumber(const std::wstring& path);

// 以 CNG（BCrypt）計算 SHA-256，回傳小寫十六進位；讀檔失敗時為空字串。
std::wstring Sha256OfHandle(HANDLE file);
std::wstring Sha256OfFile(const std::wstring& path);

uint64_t FreeBytes(const std::wstring& path);

struct InspectOptions {
  // 測試可改用另一個機碼，避免動到真的「應用程式與功能」登記。
  std::wstring uninstall_key = kUninstallKey;
  // 新版安裝檔的大小（用於估計所需磁碟空間），0 表示尚不知道。
  uint64_t setup_size = 0;
};

// 下載前與重新啟動前的環境預檢；reason 為空時可以自動更新，否則是原因碼（與 Dart 端
// SelfUpdateErrorCode 的名稱相同）：portableInstall、readOnlyLocation、unsupportedLocation、
// unexpectedFiles、notWritable、helperMissing、otherInstanceSameUser、otherInstanceOtherUser、insufficientSpace。
struct InstallInspection {
  std::wstring exe_path;
  std::wstring exe_name;
  std::wstring install_dir;
  uint32_t own_build = 0;
  bool installer_managed = false;
  std::wstring reason;
  std::wstring detail;  // 只寫進日誌，不顯示在介面
  uint64_t install_free_bytes = 0;
  uint64_t cache_free_bytes = 0;
  uint64_t required_install_bytes = 0;
  uint64_t required_cache_bytes = 0;
};

InstallInspection InspectInstall(const std::wstring& exe_path, const InspectOptions& options);

// 安裝目錄的第一層是否只有發佈包與安裝檔自己的檔案（data\、*.exe、*.dll、unins???.exe／.dat／.msg）。
// 有其他檔案時不自動更新，避免把使用者放進來的檔案隨舊版備份一起刪除。
bool HasOnlyKnownTopLevelEntries(const std::wstring& install_dir, std::wstring* unexpected);

// 安裝檔登記的安裝位置是否就是這個目錄（「應用程式與功能」的機碼與 unins???.exe 都在）。
bool IsInstallerManaged(const std::wstring& install_dir, const std::wstring& uninstall_key);

// 執行檔路徑相同的其他程序（不含 exclude_pid）：same_user 是同一個使用者，other_user 是其他使用者或無法判斷。
void CountOtherInstances(const std::wstring& exe_path, DWORD exclude_pid, int* same_user,
                         int* other_user);

// 更新助手的參數（主程式以命令列傳入，助手解析）。
struct UpdatePlan {
  HANDLE parent = nullptr;  // 主程式的程序代碼（繼承而來，只有 SYNCHRONIZE 權限）
  std::wstring install_dir;
  std::wstring exe_name;
  std::wstring setup_path;
  std::wstring setup_sha256;
  uint32_t old_build = 0;
  uint32_t new_build = 0;
  std::wstring updates_root;
  std::wstring cache_dir;
  std::wstring last_error_file;
  std::wstring log_file;
  std::wstring uninstall_key = kUninstallKey;
  DWORD parent_wait_ms = 30000;
  DWORD installer_wait_ms = 10 * 60 * 1000;
  // 新版在這段時間內沒寫出確認檔、仍在執行時，改為等它結束再判斷（不結束它）。
  DWORD confirm_wait_ms = 120000;
  DWORD alive_check_ms = 1500;
};

std::vector<std::wstring> PlanToArguments(const UpdatePlan& plan);
bool ParsePlanArguments(int argc, wchar_t** argv, UpdatePlan* plan, std::wstring* error);

// 依 Windows C 執行階段的規則替參數加引號，組成命令列。
std::wstring QuoteArgument(const std::wstring& arg);
std::wstring BuildCommandLine(const std::wstring& exe, const std::vector<std::wstring>& args);

// 以可繼承、只有 SYNCHRONIZE 權限的 parent 代碼啟動更新助手；工作目錄設為 working_dir（不在安裝目錄裡，
// 避免佔住要改名的目錄）。parent 為 nullptr 時代表目前程序。
bool LaunchHelper(const std::wstring& helper_path, const std::vector<std::wstring>& args,
                  const std::wstring& working_dir, HANDLE parent, DWORD* pid, std::wstring* error);

// 助手的主流程，回傳結束碼（0 為新版已啟動並確認）。
int RunUpdatePlan(const UpdatePlan& plan);

// 新版在第一幀畫好後呼叫：更新快取目錄存在時寫入自己的建置號，供助手確認新版已正常啟動。
void RecordLaunchedBuild();

// 上次自動更新失敗的紀錄（JSON，欄位同 macOS 的 last-update-error.json）。
bool WriteLastError(const std::wstring& path, const std::wstring& code, const std::wstring& message,
                    uint32_t old_build, uint32_t new_build, const std::wstring& installer_path);

std::wstring JsonEscape(const std::wstring& text);

}  // namespace tap_update

#endif  // TAP_CODE_UPDATE_CORE_H_

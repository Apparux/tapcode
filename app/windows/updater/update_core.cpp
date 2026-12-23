#include "update_core.h"

#include <bcrypt.h>
#include <knownfolders.h>
#include <shlobj.h>
#include <tlhelp32.h>
#include <winver.h>

#include <cwctype>
#include <memory>
#include <utility>

namespace tap_update {

namespace {

constexpr DWORD kMoveTimeoutMs = 10000;

std::wstring ToLower(std::wstring text) {
  for (auto& ch : text) {
    ch = static_cast<wchar_t>(std::towlower(ch));
  }
  return text;
}

bool EndsWithInsensitive(const std::wstring& text, const std::wstring& suffix) {
  if (suffix.size() > text.size()) return false;
  return ToLower(text.substr(text.size() - suffix.size())) == ToLower(suffix);
}

std::wstring Hex(const unsigned char* bytes, size_t count) {
  static const wchar_t kDigits[] = L"0123456789abcdef";
  std::wstring out;
  out.reserve(count * 2);
  for (size_t i = 0; i < count; ++i) {
    out.push_back(kDigits[bytes[i] >> 4]);
    out.push_back(kDigits[bytes[i] & 0x0f]);
  }
  return out;
}

std::wstring RandomHex(size_t bytes) {
  std::vector<unsigned char> buf(bytes);
  if (!BCRYPT_SUCCESS(::BCryptGenRandom(nullptr, buf.data(), static_cast<ULONG>(buf.size()),
                                        BCRYPT_USE_SYSTEM_PREFERRED_RNG))) {
    const ULONGLONG tick = ::GetTickCount64() ^ ::GetCurrentProcessId();
    for (size_t i = 0; i < bytes; ++i) {
      buf[i] = static_cast<unsigned char>((tick >> ((i % 8) * 8)) & 0xff);
    }
  }
  return Hex(buf.data(), buf.size());
}

std::wstring NowIso8601() {
  SYSTEMTIME st;
  ::GetSystemTime(&st);
  wchar_t buf[40];
  ::swprintf_s(buf, L"%04u-%02u-%02uT%02u:%02u:%02u.%03uZ", st.wYear, st.wMonth, st.wDay,
               st.wHour, st.wMinute, st.wSecond, st.wMilliseconds);
  return buf;
}

bool EnsureDirectory(const std::wstring& path) {
  if (path.empty()) return false;
  if (IsDirectory(path)) return true;
  const std::wstring parent = ParentDirectory(path);
  if (!parent.empty() && !SamePath(parent, path) && !EnsureDirectory(parent)) return false;
  return ::CreateDirectoryW(path.c_str(), nullptr) != FALSE ||
         ::GetLastError() == ERROR_ALREADY_EXISTS;
}

// 原子寫入整個檔案：先寫同目錄的暫存檔，再取代原檔。
bool WriteFileAtomic(const std::wstring& path, const std::string& content) {
  const std::wstring dir = ParentDirectory(path);
  if (!EnsureDirectory(dir)) return false;
  const std::wstring temp = path + L"." + RandomHex(4) + L".tmp";
  HANDLE file = ::CreateFileW(temp.c_str(), GENERIC_WRITE, 0, nullptr, CREATE_NEW,
                              FILE_ATTRIBUTE_NORMAL, nullptr);
  if (file == INVALID_HANDLE_VALUE) return false;
  DWORD written = 0;
  const BOOL ok = ::WriteFile(file, content.data(), static_cast<DWORD>(content.size()), &written,
                              nullptr);
  ::FlushFileBuffers(file);
  ::CloseHandle(file);
  if (!ok || written != content.size()) {
    ::DeleteFileW(temp.c_str());
    return false;
  }
  if (!::MoveFileExW(temp.c_str(), path.c_str(), MOVEFILE_REPLACE_EXISTING)) {
    ::DeleteFileW(temp.c_str());
    return false;
  }
  return true;
}

bool ReadSmallFile(const std::wstring& path, std::string* out) {
  HANDLE file = ::CreateFileW(path.c_str(), GENERIC_READ,
                              FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE, nullptr,
                              OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL, nullptr);
  if (file == INVALID_HANDLE_VALUE) return false;
  char buf[256];
  DWORD read = 0;
  const BOOL ok = ::ReadFile(file, buf, sizeof(buf), &read, nullptr);
  ::CloseHandle(file);
  if (!ok) return false;
  out->assign(buf, read);
  return true;
}

class Logger {
 public:
  explicit Logger(std::wstring path) : path_(std::move(path)) {
    if (!path_.empty()) EnsureDirectory(ParentDirectory(path_));
  }

  void Log(const std::wstring& message) const {
    if (path_.empty()) return;
    std::wstring line = L"[" + NowIso8601() + L"] [updater pid=" +
                        std::to_wstring(::GetCurrentProcessId()) + L"] " + message + L"\r\n";
    const std::string utf8 = WideToUtf8(line);
    HANDLE file = ::CreateFileW(path_.c_str(), FILE_APPEND_DATA, FILE_SHARE_READ | FILE_SHARE_WRITE,
                                nullptr, OPEN_ALWAYS, FILE_ATTRIBUTE_NORMAL, nullptr);
    if (file == INVALID_HANDLE_VALUE) return;
    DWORD written = 0;
    ::WriteFile(file, utf8.data(), static_cast<DWORD>(utf8.size()), &written, nullptr);
    ::CloseHandle(file);
  }

 private:
  std::wstring path_;
};

std::wstring ErrorText(DWORD code) { return L"error " + std::to_wstring(code); }

// HKEY_CURRENT_USER 底下一個機碼的所有值；安裝失敗時把「應用程式與功能」的登記換回舊版的內容。
struct RegistryValue {
  std::wstring name;
  DWORD type = 0;
  std::vector<BYTE> data;
};

struct RegistrySnapshot {
  bool existed = false;
  std::vector<RegistryValue> values;
};

RegistrySnapshot SnapshotKey(const std::wstring& subkey) {
  RegistrySnapshot snap;
  HKEY key = nullptr;
  if (::RegOpenKeyExW(HKEY_CURRENT_USER, subkey.c_str(), 0, KEY_READ, &key) != ERROR_SUCCESS) {
    return snap;
  }
  snap.existed = true;
  for (DWORD index = 0;; ++index) {
    wchar_t name[16384];
    DWORD name_len = static_cast<DWORD>(sizeof(name) / sizeof(name[0]));
    DWORD type = 0;
    DWORD data_len = 0;
    LONG rc = ::RegEnumValueW(key, index, name, &name_len, nullptr, &type, nullptr, &data_len);
    if (rc == ERROR_NO_MORE_ITEMS) break;
    if (rc != ERROR_SUCCESS) continue;
    RegistryValue value;
    value.name.assign(name, name_len);
    value.type = type;
    value.data.resize(data_len);
    name_len = static_cast<DWORD>(sizeof(name) / sizeof(name[0]));
    rc = ::RegEnumValueW(key, index, name, &name_len, nullptr, &type,
                         value.data.empty() ? nullptr : value.data.data(), &data_len);
    if (rc != ERROR_SUCCESS) continue;
    value.data.resize(data_len);
    snap.values.push_back(std::move(value));
  }
  ::RegCloseKey(key);
  return snap;
}

bool RestoreKey(const std::wstring& subkey, const RegistrySnapshot& snap) {
  if (!snap.existed) {
    const LONG rc = ::RegDeleteTreeW(HKEY_CURRENT_USER, subkey.c_str());
    return rc == ERROR_SUCCESS || rc == ERROR_FILE_NOT_FOUND;
  }
  HKEY key = nullptr;
  if (::RegCreateKeyExW(HKEY_CURRENT_USER, subkey.c_str(), 0, nullptr, 0, KEY_READ | KEY_WRITE,
                        nullptr, &key, nullptr) != ERROR_SUCCESS) {
    return false;
  }
  // 先清掉新版寫入的值，再寫回舊值。
  std::vector<std::wstring> names;
  for (DWORD index = 0;; ++index) {
    wchar_t name[16384];
    DWORD name_len = static_cast<DWORD>(sizeof(name) / sizeof(name[0]));
    const LONG rc =
        ::RegEnumValueW(key, index, name, &name_len, nullptr, nullptr, nullptr, nullptr);
    if (rc == ERROR_NO_MORE_ITEMS) break;
    if (rc == ERROR_SUCCESS) names.emplace_back(name, name_len);
  }
  for (const auto& name : names) {
    ::RegDeleteValueW(key, name.c_str());
  }
  bool ok = true;
  for (const auto& value : snap.values) {
    if (::RegSetValueExW(key, value.name.c_str(), 0, value.type,
                         value.data.empty() ? nullptr : value.data.data(),
                         static_cast<DWORD>(value.data.size())) != ERROR_SUCCESS) {
      ok = false;
    }
  }
  ::RegCloseKey(key);
  return ok;
}

std::wstring ReadRegistryString(const std::wstring& subkey, const wchar_t* value_name) {
  wchar_t buf[2048];
  DWORD size = sizeof(buf);
  if (::RegGetValueW(HKEY_CURRENT_USER, subkey.c_str(), value_name, RRF_RT_REG_SZ, nullptr, buf,
                     &size) != ERROR_SUCCESS) {
    return {};
  }
  return buf;
}

bool IsUninstallerName(const std::wstring& name, const wchar_t* ext) {
  // unins000.exe、unins001.dat 這類 Inno Setup 自己的卸載檔。
  const std::wstring lower = ToLower(name);
  if (lower.size() != 12 || lower.compare(0, 5, L"unins") != 0) return false;
  for (size_t i = 5; i < 8; ++i) {
    if (lower[i] < L'0' || lower[i] > L'9') return false;
  }
  return lower.substr(8) == ext;
}

HANDLE LaunchProcess(const std::wstring& exe, const std::vector<std::wstring>& args,
                     const std::wstring& cwd, DWORD* error) {
  std::wstring cmd = BuildCommandLine(exe, args);
  STARTUPINFOW si{};
  si.cb = sizeof(si);
  PROCESS_INFORMATION pi{};
  if (!::CreateProcessW(exe.c_str(), cmd.data(), nullptr, nullptr, FALSE, CREATE_UNICODE_ENVIRONMENT,
                        nullptr, cwd.empty() ? nullptr : cwd.c_str(), &si, &pi)) {
    if (error != nullptr) *error = ::GetLastError();
    return nullptr;
  }
  ::CloseHandle(pi.hThread);
  return pi.hProcess;
}

}  // namespace

std::wstring Utf8ToWide(const std::string& utf8) {
  if (utf8.empty()) return {};
  const int size = ::MultiByteToWideChar(CP_UTF8, 0, utf8.data(), static_cast<int>(utf8.size()),
                                         nullptr, 0);
  if (size <= 0) return {};
  std::wstring wide(static_cast<size_t>(size), L'\0');
  ::MultiByteToWideChar(CP_UTF8, 0, utf8.data(), static_cast<int>(utf8.size()), wide.data(), size);
  return wide;
}

std::string WideToUtf8(const std::wstring& wide) {
  if (wide.empty()) return {};
  const int size = ::WideCharToMultiByte(CP_UTF8, 0, wide.data(), static_cast<int>(wide.size()),
                                         nullptr, 0, nullptr, nullptr);
  if (size <= 0) return {};
  std::string utf8(static_cast<size_t>(size), '\0');
  ::WideCharToMultiByte(CP_UTF8, 0, wide.data(), static_cast<int>(wide.size()), utf8.data(), size,
                        nullptr, nullptr);
  return utf8;
}

std::wstring FullPath(const std::wstring& path) {
  if (path.empty()) return {};
  const DWORD needed = ::GetFullPathNameW(path.c_str(), 0, nullptr, nullptr);
  if (needed == 0) return path;
  std::wstring out(needed, L'\0');
  const DWORD len = ::GetFullPathNameW(path.c_str(), needed, out.data(), nullptr);
  out.resize(len);
  for (auto& ch : out) {
    if (ch == L'/') ch = L'\\';
  }
  // 磁碟根目錄（C:\）保留結尾的反斜線，其餘去掉。
  while (out.size() > 3 && out.back() == L'\\') out.pop_back();
  return out;
}

std::wstring ParentDirectory(const std::wstring& path) {
  const std::wstring full = FullPath(path);
  const size_t pos = full.find_last_of(L'\\');
  if (pos == std::wstring::npos) return {};
  if (pos == 2 && full.size() > 1 && full[1] == L':') return full.substr(0, 3);
  return full.substr(0, pos);
}

std::wstring FileNameOf(const std::wstring& path) {
  const std::wstring full = FullPath(path);
  const size_t pos = full.find_last_of(L'\\');
  return pos == std::wstring::npos ? full : full.substr(pos + 1);
}

std::wstring JoinPath(const std::wstring& dir, const std::wstring& name) {
  if (dir.empty()) return name;
  if (dir.back() == L'\\' || dir.back() == L'/') return dir + name;
  return dir + L"\\" + name;
}

bool SamePath(const std::wstring& a, const std::wstring& b) {
  return ToLower(FullPath(a)) == ToLower(FullPath(b));
}

bool IsUnder(const std::wstring& child, const std::wstring& dir) {
  std::wstring c = ToLower(FullPath(child));
  std::wstring d = ToLower(FullPath(dir));
  if (d.empty() || c.size() <= d.size()) return false;
  if (d.back() != L'\\') d.push_back(L'\\');
  return c.compare(0, d.size(), d) == 0;
}

bool PathExists(const std::wstring& path) {
  return ::GetFileAttributesW(path.c_str()) != INVALID_FILE_ATTRIBUTES;
}

bool IsDirectory(const std::wstring& path) {
  const DWORD attrs = ::GetFileAttributesW(path.c_str());
  return attrs != INVALID_FILE_ATTRIBUTES && (attrs & FILE_ATTRIBUTE_DIRECTORY) != 0;
}

bool IsReparsePoint(const std::wstring& path) {
  const DWORD attrs = ::GetFileAttributesW(path.c_str());
  return attrs != INVALID_FILE_ATTRIBUTES && (attrs & FILE_ATTRIBUTE_REPARSE_POINT) != 0;
}

bool TreeHasReparsePoint(const std::wstring& root) {
  if (IsReparsePoint(root)) return true;
  WIN32_FIND_DATAW data;
  HANDLE find = ::FindFirstFileExW(JoinPath(root, L"*").c_str(), FindExInfoBasic, &data,
                                   FindExSearchNameMatch, nullptr, 0);
  if (find == INVALID_HANDLE_VALUE) return false;
  bool found = false;
  do {
    const std::wstring name = data.cFileName;
    if (name == L"." || name == L"..") continue;
    if ((data.dwFileAttributes & FILE_ATTRIBUTE_REPARSE_POINT) != 0) {
      found = true;
      break;
    }
    if ((data.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY) != 0 &&
        TreeHasReparsePoint(JoinPath(root, name))) {
      found = true;
      break;
    }
  } while (::FindNextFileW(find, &data));
  ::FindClose(find);
  return found;
}

uint64_t TreeSize(const std::wstring& root) {
  uint64_t total = 0;
  WIN32_FIND_DATAW data;
  HANDLE find = ::FindFirstFileExW(JoinPath(root, L"*").c_str(), FindExInfoBasic, &data,
                                   FindExSearchNameMatch, nullptr, 0);
  if (find == INVALID_HANDLE_VALUE) return 0;
  do {
    const std::wstring name = data.cFileName;
    if (name == L"." || name == L"..") continue;
    if ((data.dwFileAttributes & FILE_ATTRIBUTE_REPARSE_POINT) != 0) continue;
    if ((data.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY) != 0) {
      total += TreeSize(JoinPath(root, name));
    } else {
      total += (static_cast<uint64_t>(data.nFileSizeHigh) << 32) | data.nFileSizeLow;
    }
  } while (::FindNextFileW(find, &data));
  ::FindClose(find);
  return total;
}

bool RemoveTree(const std::wstring& root) {
  const DWORD attrs = ::GetFileAttributesW(root.c_str());
  if (attrs == INVALID_FILE_ATTRIBUTES) return true;
  if ((attrs & FILE_ATTRIBUTE_READONLY) != 0) {
    ::SetFileAttributesW(root.c_str(), attrs & ~FILE_ATTRIBUTE_READONLY);
  }
  if ((attrs & FILE_ATTRIBUTE_REPARSE_POINT) != 0) {
    // 連結本身：目錄連結用 RemoveDirectoryW、檔案連結用 DeleteFileW，都不會碰到指向的內容。
    return (attrs & FILE_ATTRIBUTE_DIRECTORY) != 0 ? ::RemoveDirectoryW(root.c_str()) != FALSE
                                                   : ::DeleteFileW(root.c_str()) != FALSE;
  }
  if ((attrs & FILE_ATTRIBUTE_DIRECTORY) == 0) {
    for (int attempt = 0; attempt < 20; ++attempt) {
      if (::DeleteFileW(root.c_str())) return true;
      const DWORD err = ::GetLastError();
      if (err != ERROR_SHARING_VIOLATION && err != ERROR_ACCESS_DENIED) return false;
      ::Sleep(100);
    }
    return false;
  }
  bool ok = true;
  WIN32_FIND_DATAW data;
  HANDLE find = ::FindFirstFileExW(JoinPath(root, L"*").c_str(), FindExInfoBasic, &data,
                                   FindExSearchNameMatch, nullptr, 0);
  if (find != INVALID_HANDLE_VALUE) {
    do {
      const std::wstring name = data.cFileName;
      if (name == L"." || name == L"..") continue;
      if (!RemoveTree(JoinPath(root, name))) ok = false;
    } while (::FindNextFileW(find, &data));
    ::FindClose(find);
  }
  for (int attempt = 0; attempt < 20; ++attempt) {
    if (::RemoveDirectoryW(root.c_str())) return ok;
    const DWORD err = ::GetLastError();
    if (err != ERROR_SHARING_VIOLATION && err != ERROR_ACCESS_DENIED &&
        err != ERROR_DIR_NOT_EMPTY) {
      return false;
    }
    ::Sleep(100);
  }
  return false;
}

bool MoveWithRetry(const std::wstring& from, const std::wstring& to, DWORD timeout_ms,
                   DWORD* last_error) {
  const ULONGLONG deadline = ::GetTickCount64() + timeout_ms;
  for (;;) {
    // 不帶 MOVEFILE_COPY_ALLOWED：跨磁碟區時直接失敗，不會變成慢速、可能中斷的複製。
    if (::MoveFileExW(from.c_str(), to.c_str(), 0)) {
      if (last_error != nullptr) *last_error = 0;
      return true;
    }
    const DWORD err = ::GetLastError();
    if (last_error != nullptr) *last_error = err;
    const bool transient = err == ERROR_ACCESS_DENIED || err == ERROR_SHARING_VIOLATION ||
                           err == ERROR_LOCK_VIOLATION;
    if (!transient || ::GetTickCount64() >= deadline) return false;
    ::Sleep(250);
  }
}

std::wstring ExecutablePath() {
  std::wstring buf(MAX_PATH, L'\0');
  for (;;) {
    const DWORD len = ::GetModuleFileNameW(nullptr, buf.data(), static_cast<DWORD>(buf.size()));
    if (len == 0) return {};
    if (len < buf.size()) {
      buf.resize(len);
      return FullPath(buf);
    }
    buf.resize(buf.size() * 2);
  }
}

std::wstring KnownFolder(const GUID& id) {
  PWSTR raw = nullptr;
  std::wstring out;
  if (SUCCEEDED(::SHGetKnownFolderPath(id, KF_FLAG_DONT_VERIFY, nullptr, &raw)) && raw != nullptr) {
    out = FullPath(raw);
  }
  if (raw != nullptr) ::CoTaskMemFree(raw);
  return out;
}

std::wstring LocalAppDataRoot() { return JoinPath(KnownFolder(FOLDERID_LocalAppData), kAppDataDirName); }
std::wstring UpdatesRoot() { return JoinPath(LocalAppDataRoot(), L"updates"); }
std::wstring LastErrorFile() { return JoinPath(LocalAppDataRoot(), L"last-update-error.json"); }
std::wstring UpdaterLogFile() {
  return JoinPath(JoinPath(LocalAppDataRoot(), L"logs"), L"updater.log");
}

uint32_t FileBuildNumber(const std::wstring& path) {
  DWORD ignored = 0;
  const DWORD size = ::GetFileVersionInfoSizeExW(FILE_VER_GET_NEUTRAL, path.c_str(), &ignored);
  if (size == 0) return 0;
  std::vector<BYTE> data(size);
  if (!::GetFileVersionInfoExW(FILE_VER_GET_NEUTRAL, path.c_str(), 0, size, data.data())) return 0;
  VS_FIXEDFILEINFO* info = nullptr;
  UINT len = 0;
  if (!::VerQueryValueW(data.data(), L"\\", reinterpret_cast<void**>(&info), &len) ||
      info == nullptr || len < sizeof(VS_FIXEDFILEINFO) || info->dwSignature != 0xFEEF04BD) {
    return 0;
  }
  return LOWORD(info->dwFileVersionLS);
}

std::wstring Sha256OfHandle(HANDLE file) {
  BCRYPT_ALG_HANDLE alg = nullptr;
  BCRYPT_HASH_HANDLE hash = nullptr;
  std::wstring result;
  if (!BCRYPT_SUCCESS(::BCryptOpenAlgorithmProvider(&alg, BCRYPT_SHA256_ALGORITHM, nullptr, 0))) {
    return result;
  }
  if (BCRYPT_SUCCESS(::BCryptCreateHash(alg, &hash, nullptr, 0, nullptr, 0, 0))) {
    LARGE_INTEGER zero{};
    bool ok = ::SetFilePointerEx(file, zero, nullptr, FILE_BEGIN) != FALSE;
    std::vector<unsigned char> buf(1 << 20);
    while (ok) {
      DWORD read = 0;
      if (!::ReadFile(file, buf.data(), static_cast<DWORD>(buf.size()), &read, nullptr)) {
        ok = false;
        break;
      }
      if (read == 0) break;
      if (!BCRYPT_SUCCESS(::BCryptHashData(hash, buf.data(), read, 0))) ok = false;
    }
    unsigned char digest[32];
    if (ok && BCRYPT_SUCCESS(::BCryptFinishHash(hash, digest, sizeof(digest), 0))) {
      result = Hex(digest, sizeof(digest));
    }
    ::BCryptDestroyHash(hash);
  }
  ::BCryptCloseAlgorithmProvider(alg, 0);
  return result;
}

std::wstring Sha256OfFile(const std::wstring& path) {
  HANDLE file = ::CreateFileW(path.c_str(), GENERIC_READ, FILE_SHARE_READ, nullptr, OPEN_EXISTING,
                              FILE_FLAG_SEQUENTIAL_SCAN, nullptr);
  if (file == INVALID_HANDLE_VALUE) return {};
  std::wstring out = Sha256OfHandle(file);
  ::CloseHandle(file);
  return out;
}

uint64_t FreeBytes(const std::wstring& path) {
  // 路徑可能還不存在（更新快取目錄）：往上找到第一個存在的資料夾。
  std::wstring probe = FullPath(path);
  while (!probe.empty() && !IsDirectory(probe)) {
    const std::wstring parent = ParentDirectory(probe);
    if (parent.empty() || SamePath(parent, probe)) break;
    probe = parent;
  }
  ULARGE_INTEGER avail{};
  if (!::GetDiskFreeSpaceExW(probe.c_str(), &avail, nullptr, nullptr)) return 0;
  return avail.QuadPart;
}

bool HasOnlyKnownTopLevelEntries(const std::wstring& install_dir, std::wstring* unexpected) {
  WIN32_FIND_DATAW data;
  HANDLE find = ::FindFirstFileExW(JoinPath(install_dir, L"*").c_str(), FindExInfoBasic, &data,
                                   FindExSearchNameMatch, nullptr, 0);
  if (find == INVALID_HANDLE_VALUE) return false;
  bool ok = true;
  do {
    const std::wstring name = data.cFileName;
    if (name == L"." || name == L"..") continue;
    const bool dir = (data.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY) != 0;
    bool known;
    if (dir) {
      known = ToLower(name) == L"data";
    } else {
      known = EndsWithInsensitive(name, L".exe") || EndsWithInsensitive(name, L".dll") ||
              IsUninstallerName(name, L".dat") || IsUninstallerName(name, L".msg");
    }
    if (!known) {
      ok = false;
      if (unexpected != nullptr) *unexpected = name;
      break;
    }
  } while (::FindNextFileW(find, &data));
  ::FindClose(find);
  return ok;
}

bool IsInstallerManaged(const std::wstring& install_dir, const std::wstring& uninstall_key) {
  const std::wstring app_path = ReadRegistryString(uninstall_key, L"Inno Setup: App Path");
  if (app_path.empty() || !SamePath(app_path, install_dir)) return false;
  WIN32_FIND_DATAW data;
  HANDLE find = ::FindFirstFileExW(JoinPath(install_dir, L"unins*.exe").c_str(), FindExInfoBasic,
                                   &data, FindExSearchNameMatch, nullptr, 0);
  if (find == INVALID_HANDLE_VALUE) return false;
  bool found = false;
  do {
    if (IsUninstallerName(data.cFileName, L".exe")) found = true;
  } while (!found && ::FindNextFileW(find, &data));
  ::FindClose(find);
  return found;
}

void CountOtherInstances(const std::wstring& exe_path, DWORD exclude_pid, int* same_user,
                         int* other_user) {
  *same_user = 0;
  *other_user = 0;
  // 目前使用者的 SID，用來區分同一使用者與其他使用者。
  std::vector<BYTE> own_user;
  HANDLE own_token = nullptr;
  if (::OpenProcessToken(::GetCurrentProcess(), TOKEN_QUERY, &own_token)) {
    DWORD len = 0;
    ::GetTokenInformation(own_token, TokenUser, nullptr, 0, &len);
    own_user.resize(len);
    if (len == 0 ||
        !::GetTokenInformation(own_token, TokenUser, own_user.data(), len, &len)) {
      own_user.clear();
    }
    ::CloseHandle(own_token);
  }
  HANDLE snap = ::CreateToolhelp32Snapshot(TH32CS_SNAPPROCESS, 0);
  if (snap == INVALID_HANDLE_VALUE) return;
  PROCESSENTRY32W entry{};
  entry.dwSize = sizeof(entry);
  const std::wstring target_name = ToLower(FileNameOf(exe_path));
  if (::Process32FirstW(snap, &entry)) {
    do {
      if (entry.th32ProcessID == exclude_pid || entry.th32ProcessID == 0) continue;
      if (ToLower(entry.szExeFile) != target_name) continue;
      HANDLE proc = ::OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, FALSE, entry.th32ProcessID);
      if (proc == nullptr) {
        // 同名但看不到路徑（其他使用者的程序）：無法判斷是不是同一份，保守地算成其他使用者。
        ++*other_user;
        continue;
      }
      wchar_t image[MAX_PATH * 4];
      DWORD image_len = static_cast<DWORD>(sizeof(image) / sizeof(image[0]));
      const bool same_image = ::QueryFullProcessImageNameW(proc, 0, image, &image_len) &&
                              SamePath(std::wstring(image, image_len), exe_path);
      if (same_image) {
        bool same = false;
        HANDLE token = nullptr;
        if (!own_user.empty() && ::OpenProcessToken(proc, TOKEN_QUERY, &token)) {
          DWORD len = 0;
          ::GetTokenInformation(token, TokenUser, nullptr, 0, &len);
          std::vector<BYTE> user(len);
          if (len > 0 && ::GetTokenInformation(token, TokenUser, user.data(), len, &len)) {
            same = ::EqualSid(reinterpret_cast<TOKEN_USER*>(user.data())->User.Sid,
                              reinterpret_cast<TOKEN_USER*>(own_user.data())->User.Sid) != FALSE;
          }
          ::CloseHandle(token);
        }
        if (same) {
          ++*same_user;
        } else {
          ++*other_user;
        }
      }
      ::CloseHandle(proc);
    } while (::Process32NextW(snap, &entry));
  }
  ::CloseHandle(snap);
}

InstallInspection InspectInstall(const std::wstring& exe_path, const InspectOptions& options) {
  InstallInspection out;
  out.exe_path = FullPath(exe_path);
  out.exe_name = FileNameOf(out.exe_path);
  out.install_dir = ParentDirectory(out.exe_path);
  out.own_build = FileBuildNumber(out.exe_path);
  const std::wstring dir = out.install_dir;
  const std::wstring parent = ParentDirectory(dir);
  auto fail = [&out](const wchar_t* reason, const std::wstring& detail) {
    out.reason = reason;
    out.detail = detail;
    return out;
  };

  // 1. 從壓縮包直接執行（檔案總管會解到暫存資料夾）或位於網路位置：無法就地更新。
  const std::wstring temp = [] {
    wchar_t buf[MAX_PATH + 1];
    const DWORD len = ::GetTempPathW(MAX_PATH + 1, buf);
    return len == 0 ? std::wstring() : FullPath(std::wstring(buf, len));
  }();
  if (!temp.empty() && (SamePath(dir, temp) || IsUnder(dir, temp))) {
    return fail(L"readOnlyLocation", L"install dir is under the temp folder");
  }
  if (dir.size() >= 2 && dir[0] == L'\\' && dir[1] == L'\\') {
    return fail(L"unsupportedLocation", L"install dir is a UNC path");
  }
  if (dir.size() >= 2 && dir[1] == L':') {
    const std::wstring root = dir.substr(0, 2) + L"\\";
    if (::GetDriveTypeW(root.c_str()) == DRIVE_REMOTE) {
      return fail(L"unsupportedLocation", L"install dir is on a network drive");
    }
  }

  // 2. 便攜版（壓縮包解壓執行）：照實提示改用安裝檔，不自行替換。
  out.installer_managed = IsInstallerManaged(dir, options.uninstall_key);
  if (!out.installer_managed) {
    return fail(L"portableInstall", L"install dir is not registered by the installer");
  }

  // 3. 安裝在磁碟根目錄或系統、個人資料夾本身：改名整個目錄會牽動其他檔案。
  if (parent.empty() || SamePath(parent, dir)) {
    return fail(L"unsupportedLocation", L"install dir is a drive root");
  }
  static const GUID* const kForbidden[] = {
      &FOLDERID_Profile,      &FOLDERID_Desktop,          &FOLDERID_Downloads,
      &FOLDERID_Documents,    &FOLDERID_LocalAppData,     &FOLDERID_RoamingAppData,
      &FOLDERID_ProgramFiles, &FOLDERID_ProgramFilesX86,  &FOLDERID_ProgramData,
      &FOLDERID_Windows,      &FOLDERID_UserProgramFiles, &FOLDERID_Public,
  };
  for (const GUID* id : kForbidden) {
    const std::wstring known = KnownFolder(*id);
    if (!known.empty() && SamePath(known, dir)) {
      return fail(L"unsupportedLocation", L"install dir is a known folder: " + known);
    }
  }
  const std::wstring windows = KnownFolder(FOLDERID_Windows);
  if (!windows.empty() && IsUnder(dir, windows)) {
    return fail(L"unsupportedLocation", L"install dir is under the Windows folder");
  }

  // 4. 目錄或其中有連結、雲端佔位檔：不改名、不刪除連結指向的內容。
  if (TreeHasReparsePoint(dir)) {
    return fail(L"unsupportedLocation", L"install dir contains reparse points");
  }
  std::wstring unexpected;
  if (!HasOnlyKnownTopLevelEntries(dir, &unexpected)) {
    return fail(L"unexpectedFiles", L"unexpected entry: " + unexpected);
  }

  // 5. 上一層要能建立、刪除資料夾（改名需要），例如 Program Files 底下就不行。
  const std::wstring probe = JoinPath(parent, L".tap-code-probe-" + RandomHex(6));
  if (!::CreateDirectoryW(probe.c_str(), nullptr)) {
    return fail(L"notWritable", L"cannot create a folder next to the install dir: " +
                                    ErrorText(::GetLastError()));
  }
  ::RemoveDirectoryW(probe.c_str());

  if (!PathExists(JoinPath(dir, kHelperName))) {
    return fail(L"helperMissing", L"tap-code-updater.exe is missing");
  }

  int same_user = 0;
  int other_user = 0;
  CountOtherInstances(out.exe_path, ::GetCurrentProcessId(), &same_user, &other_user);
  if (other_user > 0) return fail(L"otherInstanceOtherUser", L"another user runs this copy");
  if (same_user > 0) return fail(L"otherInstanceSameUser", L"another instance is running");

  // 6. 空間：安裝檔寫一份全新的目錄（舊目錄只改名，不佔額外空間）；快取放安裝檔。
  const uint64_t mb = 1024ull * 1024ull;
  const uint64_t current = TreeSize(dir);
  out.required_install_bytes = current + 200 * mb;
  out.required_cache_bytes = options.setup_size * 2 + 100 * mb;
  if (out.required_cache_bytes < 300 * mb) out.required_cache_bytes = 300 * mb;
  out.install_free_bytes = FreeBytes(dir);
  out.cache_free_bytes = FreeBytes(UpdatesRoot());
  const bool same_volume = ::towupper(dir[0]) == ::towupper(UpdatesRoot()[0]);
  const uint64_t need_install =
      same_volume ? out.required_install_bytes + out.required_cache_bytes : out.required_install_bytes;
  if (out.install_free_bytes < need_install) {
    out.required_install_bytes = need_install;
    return fail(L"insufficientSpace", L"not enough space on the install volume");
  }
  if (out.cache_free_bytes < out.required_cache_bytes) {
    return fail(L"insufficientSpace", L"not enough space on the cache volume");
  }
  return out;
}

std::wstring QuoteArgument(const std::wstring& arg) {
  if (!arg.empty() && arg.find_first_of(L" \t\n\v\"") == std::wstring::npos) return arg;
  std::wstring out = L"\"";
  size_t backslashes = 0;
  for (wchar_t ch : arg) {
    if (ch == L'\\') {
      ++backslashes;
    } else if (ch == L'"') {
      out.append(backslashes * 2 + 1, L'\\');
      out.push_back(L'"');
      backslashes = 0;
    } else {
      out.append(backslashes, L'\\');
      out.push_back(ch);
      backslashes = 0;
    }
  }
  out.append(backslashes * 2, L'\\');
  out.push_back(L'"');
  return out;
}

std::wstring BuildCommandLine(const std::wstring& exe, const std::vector<std::wstring>& args) {
  std::wstring cmd = QuoteArgument(exe);
  for (const auto& arg : args) {
    cmd.push_back(L' ');
    cmd += QuoteArgument(arg);
  }
  return cmd;
}

std::vector<std::wstring> PlanToArguments(const UpdatePlan& plan) {
  return {
      L"--parent-handle",
      std::to_wstring(reinterpret_cast<uintptr_t>(plan.parent)),
      L"--install",
      plan.install_dir,
      L"--exe",
      plan.exe_name,
      L"--setup",
      plan.setup_path,
      L"--setup-sha256",
      plan.setup_sha256,
      L"--old-build",
      std::to_wstring(plan.old_build),
      L"--new-build",
      std::to_wstring(plan.new_build),
      L"--updates-root",
      plan.updates_root,
      L"--cache",
      plan.cache_dir,
      L"--last-error",
      plan.last_error_file,
      L"--log",
      plan.log_file,
      L"--uninstall-key",
      plan.uninstall_key,
      L"--parent-wait-ms",
      std::to_wstring(plan.parent_wait_ms),
      L"--confirm-wait-ms",
      std::to_wstring(plan.confirm_wait_ms),
  };
}

bool ParsePlanArguments(int argc, wchar_t** argv, UpdatePlan* plan, std::wstring* error) {
  auto number = [](const std::wstring& text, uint64_t* out) {
    if (text.empty() || text.size() > 20) return false;
    uint64_t value = 0;
    for (wchar_t ch : text) {
      if (ch < L'0' || ch > L'9') return false;
      value = value * 10 + static_cast<uint64_t>(ch - L'0');
    }
    *out = value;
    return true;
  };
  bool has_parent = false;
  for (int i = 1; i < argc; i += 2) {
    const std::wstring key = argv[i];
    if (i + 1 >= argc) {
      *error = L"missing value for " + key;
      return false;
    }
    const std::wstring value = argv[i + 1];
    uint64_t n = 0;
    if (key == L"--parent-handle") {
      if (!number(value, &n)) {
        *error = L"invalid parent handle";
        return false;
      }
      plan->parent = reinterpret_cast<HANDLE>(static_cast<uintptr_t>(n));
      has_parent = true;
    } else if (key == L"--install") {
      plan->install_dir = FullPath(value);
    } else if (key == L"--exe") {
      plan->exe_name = value;
    } else if (key == L"--setup") {
      plan->setup_path = FullPath(value);
    } else if (key == L"--setup-sha256") {
      plan->setup_sha256 = ToLower(value);
    } else if (key == L"--old-build" || key == L"--new-build" || key == L"--parent-wait-ms" ||
               key == L"--confirm-wait-ms") {
      if (!number(value, &n) || n > 0xffffffffull) {
        *error = L"invalid number for " + key;
        return false;
      }
      if (key == L"--old-build") plan->old_build = static_cast<uint32_t>(n);
      if (key == L"--new-build") plan->new_build = static_cast<uint32_t>(n);
      if (key == L"--parent-wait-ms") plan->parent_wait_ms = static_cast<DWORD>(n);
      if (key == L"--confirm-wait-ms") plan->confirm_wait_ms = static_cast<DWORD>(n);
    } else if (key == L"--updates-root") {
      plan->updates_root = FullPath(value);
    } else if (key == L"--cache") {
      plan->cache_dir = FullPath(value);
    } else if (key == L"--last-error") {
      plan->last_error_file = FullPath(value);
    } else if (key == L"--log") {
      plan->log_file = FullPath(value);
    } else if (key == L"--uninstall-key") {
      plan->uninstall_key = value;
    } else {
      *error = L"unknown option " + key;
      return false;
    }
  }
  // 執行檔名只能是單一檔名，雜湊必須是 64 位十六進位。
  const bool exe_ok = !plan->exe_name.empty() &&
                      plan->exe_name.find_first_of(L"\\/:") == std::wstring::npos &&
                      EndsWithInsensitive(plan->exe_name, L".exe");
  bool sha_ok = plan->setup_sha256.size() == 64;
  for (wchar_t ch : plan->setup_sha256) {
    if (!((ch >= L'0' && ch <= L'9') || (ch >= L'a' && ch <= L'f'))) sha_ok = false;
  }
  if (!has_parent || plan->install_dir.empty() || !exe_ok || plan->setup_path.empty() || !sha_ok ||
      plan->new_build == 0 || plan->new_build <= plan->old_build || plan->updates_root.empty() ||
      plan->cache_dir.empty() || plan->last_error_file.empty() || plan->uninstall_key.empty()) {
    *error = L"incomplete or invalid plan";
    return false;
  }
  return true;
}

bool LaunchHelper(const std::wstring& helper_path, const std::vector<std::wstring>& args_in,
                  const std::wstring& working_dir, HANDLE parent, DWORD* pid, std::wstring* error) {
  // 主程式的程序代碼只給 SYNCHRONIZE：助手只能等它結束，不能結束它或讀寫它的記憶體。
  HANDLE inheritable = nullptr;
  HANDLE source = parent != nullptr ? parent : ::GetCurrentProcess();
  if (!::DuplicateHandle(::GetCurrentProcess(), source, ::GetCurrentProcess(), &inheritable,
                         SYNCHRONIZE, TRUE, 0)) {
    *error = L"DuplicateHandle " + ErrorText(::GetLastError());
    return false;
  }
  std::vector<std::wstring> args = {L"--parent-handle",
                                    std::to_wstring(reinterpret_cast<uintptr_t>(inheritable))};
  // 呼叫端給的參數裡若已有 --parent-handle，換成這一個。
  for (size_t i = 0; i < args_in.size(); ++i) {
    if (args_in[i] == L"--parent-handle" && i + 1 < args_in.size()) {
      ++i;
      continue;
    }
    args.push_back(args_in[i]);
  }
  std::wstring cmd = BuildCommandLine(helper_path, args);
  // CreateProcessW 可能暫時改寫命令列緩衝區：重試時用另一份。
  std::wstring retry = cmd;

  SIZE_T attr_size = 0;
  ::InitializeProcThreadAttributeList(nullptr, 1, 0, &attr_size);
  std::vector<BYTE> attr_buf(attr_size);
  auto* attrs = reinterpret_cast<LPPROC_THREAD_ATTRIBUTE_LIST>(attr_buf.data());
  bool ok = ::InitializeProcThreadAttributeList(attrs, 1, 0, &attr_size) != FALSE;
  // 只讓這一個代碼被繼承，主程式其他可繼承的代碼不會流到助手。
  ok = ok && ::UpdateProcThreadAttribute(attrs, 0, PROC_THREAD_ATTRIBUTE_HANDLE_LIST, &inheritable,
                                         sizeof(inheritable), nullptr, nullptr) != FALSE;
  if (!ok) {
    *error = L"proc thread attributes " + ErrorText(::GetLastError());
    ::CloseHandle(inheritable);
    return false;
  }
  STARTUPINFOEXW si{};
  si.StartupInfo.cb = sizeof(si);
  si.lpAttributeList = attrs;
  PROCESS_INFORMATION pi{};
  const DWORD base_flags = EXTENDED_STARTUPINFO_PRESENT | CREATE_UNICODE_ENVIRONMENT |
                           CREATE_NEW_PROCESS_GROUP | CREATE_NO_WINDOW;
  // 主程式若在會隨關閉結束子程序的工作物件裡（例如從某些終端機啟動），先嘗試脫離，不允許時照常啟動。
  BOOL created = ::CreateProcessW(helper_path.c_str(), cmd.data(), nullptr, nullptr, TRUE,
                                  base_flags | CREATE_BREAKAWAY_FROM_JOB, nullptr,
                                  working_dir.c_str(), &si.StartupInfo, &pi);
  if (!created && ::GetLastError() == ERROR_ACCESS_DENIED) {
    created = ::CreateProcessW(helper_path.c_str(), retry.data(), nullptr, nullptr, TRUE, base_flags,
                               nullptr, working_dir.c_str(), &si.StartupInfo, &pi);
  }
  const DWORD create_error = created ? 0 : ::GetLastError();
  ::DeleteProcThreadAttributeList(attrs);
  ::CloseHandle(inheritable);
  if (!created) {
    *error = L"CreateProcess " + ErrorText(create_error);
    return false;
  }
  if (pid != nullptr) *pid = pi.dwProcessId;
  ::CloseHandle(pi.hThread);
  ::CloseHandle(pi.hProcess);
  return true;
}

std::wstring JsonEscape(const std::wstring& text) {
  std::wstring out;
  for (wchar_t ch : text) {
    switch (ch) {
      case L'"':
        out += L"\\\"";
        break;
      case L'\\':
        out += L"\\\\";
        break;
      case L'\n':
        out += L"\\n";
        break;
      case L'\r':
        out += L"\\r";
        break;
      case L'\t':
        out += L"\\t";
        break;
      default:
        if (ch < 0x20) {
          wchar_t buf[8];
          ::swprintf_s(buf, L"\\u%04x", static_cast<unsigned>(ch));
          out += buf;
        } else {
          out.push_back(ch);
        }
    }
  }
  return out;
}

bool WriteLastError(const std::wstring& path, const std::wstring& code, const std::wstring& message,
                    uint32_t old_build, uint32_t new_build, const std::wstring& installer_path) {
  const bool has_installer = !installer_path.empty() && PathExists(installer_path);
  std::wstring json = L"{\n";
  json += L"  \"code\": \"" + JsonEscape(code) + L"\",\n";
  json += L"  \"message\": \"" + JsonEscape(message) + L"\",\n";
  json += L"  \"oldBuild\": " + std::to_wstring(old_build) + L",\n";
  json += L"  \"newBuild\": " + std::to_wstring(new_build) + L",\n";
  json += L"  \"timestamp\": \"" + NowIso8601() + L"\",\n";
  json += std::wstring(L"  \"canOpenInstaller\": ") + (has_installer ? L"true" : L"false") + L",\n";
  json += L"  \"installerPath\": " +
          (has_installer ? L"\"" + JsonEscape(installer_path) + L"\"" : std::wstring(L"null")) + L"\n";
  json += L"}\n";
  return WriteFileAtomic(path, WideToUtf8(json));
}

void RecordLaunchedBuild() {
  const std::wstring root = UpdatesRoot();
  if (!IsDirectory(root)) return;
  const uint32_t build = FileBuildNumber(ExecutablePath());
  if (build == 0) return;
  WriteFileAtomic(JoinPath(root, L"launched-build"), std::to_string(build) + "\n");
}

int RunUpdatePlan(const UpdatePlan& plan) {
  Logger log(plan.log_file);
  const std::wstring exe = JoinPath(plan.install_dir, plan.exe_name);
  const std::wstring launched_file = JoinPath(plan.updates_root, L"launched-build");
  log.Log(L"START oldBuild=" + std::to_wstring(plan.old_build) + L" newBuild=" +
          std::to_wstring(plan.new_build) + L" install=" + plan.install_dir + L" setup=" +
          plan.setup_path);

  auto relaunch_old = [&]() {
    DWORD err = 0;
    HANDLE proc = LaunchProcess(exe, {}, plan.install_dir, &err);
    if (proc != nullptr) {
      ::CloseHandle(proc);
      log.Log(L"relaunched " + exe);
    } else {
      log.Log(L"ERROR relaunch failed " + ErrorText(err));
    }
  };
  auto record = [&](const wchar_t* code, const std::wstring& message, bool keep_installer) {
    WriteLastError(plan.last_error_file, code, message, plan.old_build, plan.new_build,
                   keep_installer ? plan.setup_path : std::wstring());
    log.Log(std::wstring(L"recorded last error code=") + code);
  };

  // 1. 只等主程式自己結束（不結束任何程序）；逾時就取消本次更新，主程式仍在執行，不重開。
  const DWORD wait = ::WaitForSingleObject(plan.parent, plan.parent_wait_ms);
  ::CloseHandle(plan.parent);
  if (wait != WAIT_OBJECT_0) {
    log.Log(L"ABORT parent did not exit wait=" + std::to_wstring(wait));
    record(L"replaceRolledBack", L"原客户端未能在限定时间内退出，已取消本次自动更新。", true);
    return 1;
  }
  log.Log(L"parent exited");

  // 2. 替換前檢查：安裝目錄是真正的資料夾、沒有連結；安裝檔仍是校驗過的那一份，而且比舊版新。
  //    安裝檔以不允許寫入與刪除的方式開著，直到安裝結束，校驗後不會被換掉。
  HANDLE setup = ::CreateFileW(plan.setup_path.c_str(), GENERIC_READ, FILE_SHARE_READ, nullptr,
                               OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL, nullptr);
  if (setup == INVALID_HANDLE_VALUE) {
    log.Log(L"ABORT cannot open setup " + ErrorText(::GetLastError()));
    record(L"replaceRolledBack", L"未找到已校验的安装包，已保留原版本。", false);
    relaunch_old();
    return 1;
  }
  struct SetupGuard {
    HANDLE handle;
    ~SetupGuard() {
      if (handle != nullptr) ::CloseHandle(handle);
    }
    void Close() {
      if (handle != nullptr) ::CloseHandle(handle);
      handle = nullptr;
    }
  } setup_guard{setup};
  const std::wstring actual_sha = Sha256OfHandle(setup);
  if (actual_sha != plan.setup_sha256) {
    log.Log(L"ABORT setup sha256 mismatch actual=" + actual_sha);
    setup_guard.Close();
    ::DeleteFileW(plan.setup_path.c_str());
    record(L"checksumMismatch", L"安装包在替换前校验未通过，已删除该文件并保留原版本。", false);
    relaunch_old();
    return 1;
  }
  const uint32_t setup_build = FileBuildNumber(plan.setup_path);
  if (setup_build != plan.new_build || setup_build <= plan.old_build) {
    log.Log(L"ABORT setup build " + std::to_wstring(setup_build) + L" not newer");
    record(L"bundleInvalid", L"安装包版本与预期不符，已保留原版本。", false);
    relaunch_old();
    return 1;
  }
  if (!IsDirectory(plan.install_dir) || IsReparsePoint(plan.install_dir) ||
      TreeHasReparsePoint(plan.install_dir)) {
    log.Log(L"ABORT install dir missing or contains reparse points");
    record(L"replaceRolledBack", L"替换前检查未通过，已保留原版本。", true);
    relaunch_old();
    return 1;
  }

  // 3. 舊目錄改名為同一層的備份（同一磁碟區，只改名）；之後安裝檔寫入的是全新的目錄，不會碰到執行中的檔案。
  const std::wstring parent_dir = ParentDirectory(plan.install_dir);
  const std::wstring base = FileNameOf(plan.install_dir);
  const std::wstring tag = std::to_wstring(plan.new_build) + L"-" + RandomHex(4);
  const std::wstring backup = JoinPath(parent_dir, L"." + base + L".update-backup-" + tag);
  const std::wstring failed = JoinPath(parent_dir, L"." + base + L".update-failed-" + tag);
  const RegistrySnapshot registry = SnapshotKey(plan.uninstall_key);
  DWORD move_error = 0;
  if (!MoveWithRetry(plan.install_dir, backup, kMoveTimeoutMs, &move_error)) {
    log.Log(L"ABORT cannot move install dir to backup " + ErrorText(move_error));
    record(L"replaceRolledBack", L"客户端文件夹正在被其他程序使用，无法替换，已保留原版本。", true);
    relaunch_old();
    return 1;
  }
  log.Log(L"moved install dir to " + backup);

  // 失敗時把備份換回原位、還原「應用程式與功能」的登記，再重開舊版。
  auto roll_back = [&](const wchar_t* code, const std::wstring& message) {
    bool restored = false;
    DWORD err = 0;
    bool cleared = !PathExists(plan.install_dir);
    if (!cleared) {
      cleared = MoveWithRetry(plan.install_dir, failed, kMoveTimeoutMs, &err);
      if (!cleared) log.Log(L"ERROR cannot move failed install aside " + ErrorText(err));
    }
    if (cleared) {
      restored = MoveWithRetry(backup, plan.install_dir, kMoveTimeoutMs, &err);
      if (!restored) log.Log(L"ERROR cannot restore backup " + ErrorText(err));
    }
    if (!restored) {
      record(L"replaceRolledBack",
             L"新版本未能完成安装，原版本保存在「" + backup + L"」，请手动恢复或重新安装。", true);
      return 1;
    }
    if (!RestoreKey(plan.uninstall_key, registry)) log.Log(L"WARNING registry restore failed");
    if (PathExists(failed) && !RemoveTree(failed)) log.Log(L"WARNING cannot remove " + failed);
    log.Log(L"ROLLBACK restored old build");
    record(code, message, true);
    relaunch_old();
    return 1;
  };

  // 4. 靜默執行安裝檔：不顯示介面、不重新開機、不結束其他程序（CloseApplications=no）；安裝檔本身不啟動 App。
  const std::vector<std::wstring> setup_args = {
      L"/VERYSILENT", L"/SUPPRESSMSGBOXES", L"/NORESTART", L"/NOCANCEL", L"/SP-",
      L"/DIR=" + plan.install_dir, L"/LOG=" + JoinPath(plan.cache_dir, L"setup.log"),
  };
  DWORD launch_error = 0;
  HANDLE installer = LaunchProcess(plan.setup_path, setup_args, plan.cache_dir, &launch_error);
  if (installer == nullptr) {
    log.Log(L"ERROR cannot start setup " + ErrorText(launch_error));
    return roll_back(L"replaceRolledBack", L"无法启动安装包，已恢复原版本。");
  }
  const DWORD installer_wait = ::WaitForSingleObject(installer, plan.installer_wait_ms);
  DWORD installer_code = 1;
  ::GetExitCodeProcess(installer, &installer_code);
  ::CloseHandle(installer);
  setup_guard.Close();
  if (installer_wait != WAIT_OBJECT_0 || installer_code != 0) {
    log.Log(L"ERROR setup failed wait=" + std::to_wstring(installer_wait) + L" code=" +
            std::to_wstring(installer_code));
    return roll_back(L"replaceRolledBack", L"安装新版本失败（代码 " +
                                               std::to_wstring(installer_code) +
                                               L"），已恢复原版本。");
  }
  const uint32_t installed_build = FileBuildNumber(exe);
  if (installed_build != plan.new_build) {
    log.Log(L"ERROR installed build " + std::to_wstring(installed_build));
    return roll_back(L"replaceRolledBack", L"新版本安装后的文件与预期不符，已恢复原版本。");
  }
  log.Log(L"setup finished");

  // 5. 啟動新版，等它畫好第一幀時寫出的確認檔，再確認沒有立刻結束。
  ::DeleteFileW(launched_file.c_str());
  ::AllowSetForegroundWindow(ASFW_ANY);
  HANDLE app = LaunchProcess(exe, {}, plan.install_dir, &launch_error);
  if (app == nullptr) {
    log.Log(L"ERROR cannot start new build " + ErrorText(launch_error));
    return roll_back(L"replaceRolledBack", L"新版客户端未能正常启动，已自动恢复原版本。");
  }
  const std::string expected = std::to_string(plan.new_build);
  const ULONGLONG confirm_deadline = ::GetTickCount64() + plan.confirm_wait_ms;
  bool confirmed = false;
  bool exited = false;
  bool warned = false;
  for (;;) {
    std::string content;
    if (ReadSmallFile(launched_file, &content)) {
      while (!content.empty() && (content.back() == '\n' || content.back() == '\r' ||
                                  content.back() == ' ')) {
        content.pop_back();
      }
      if (content == expected) {
        confirmed = ::WaitForSingleObject(app, plan.alive_check_ms) == WAIT_TIMEOUT;
        exited = !confirmed;
        break;
      }
    }
    if (::WaitForSingleObject(app, 200) == WAIT_OBJECT_0) {
      exited = true;
      break;
    }
    if (!warned && ::GetTickCount64() >= confirm_deadline) {
      // 新版仍在執行但沒有確認：不結束它（也無法在它執行時換回），改為等它結束再判斷。
      warned = true;
      log.Log(L"WARNING new build still running without confirmation; waiting for it to exit");
    }
  }
  ::CloseHandle(app);
  if (!confirmed) {
    log.Log(exited ? L"new build exited before confirming" : L"new build not confirmed");
    return roll_back(L"replaceRolledBack", L"新版客户端未能正常启动，已自动恢复原版本。");
  }

  // 6. 成功：刪除舊版備份與本次的安裝檔（助手自己的副本由下次更新時清理）。
  if (!RemoveTree(backup)) log.Log(L"WARNING cannot remove backup " + backup);
  for (const wchar_t* suffix : {L"", L".sha256", L".sig", L".part"}) {
    ::DeleteFileW((plan.setup_path + suffix).c_str());
  }
  ::DeleteFileW(plan.last_error_file.c_str());
  log.Log(L"DONE status=ok newBuild=" + std::to_wstring(plan.new_build));
  return 0;
}

}  // namespace tap_update

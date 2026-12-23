// 更新助手的原生測試（在 Windows 上以 run-tests.sh 建置、執行）。
//   updater_tests.exe <夾具資料夾> <工作資料夾>
//       單元測試，以及用假客户端、假安裝檔在合成的新舊版本目錄上跑替換、失敗換回與各種中止情況。
//   updater_tests.exe real-update <已安裝的 tap_code.exe> <新版 setup.exe> <新版建置號> [--expect-rollback]
//       以真的 Inno Setup 安裝檔走一次完整的 App 內更新：預檢、複製助手、啟動助手、等主程式退出、
//       靜默安裝、確認新版啟動；加 --expect-rollback 時新版一啟動就結束，確認換回舊版與舊的登記。
// 夾具資料夾內有 fake_app_10.exe、fake_app_11.exe、fake_setup_11.exe、tap-code-updater.exe。
// 測試只動工作資料夾與 HKCU\Software\TapCodeUpdaterTests（real-update 例外，見該段註解），結束時清除。
#include <windows.h>
#include <shellapi.h>
#include <shlobj.h>

#include <cstdio>
#include <cstdlib>
#include <string>
#include <vector>

#include "../update_core.h"

using namespace tap_update;

namespace {

int g_failures = 0;
int g_checks = 0;

void Check(bool ok, const std::string& what) {
  ++g_checks;
  if (!ok) {
    ++g_failures;
    std::printf("  FAIL %s\n", what.c_str());
  }
}

std::string Narrow(const std::wstring& text) { return WideToUtf8(text); }

const wchar_t kTestKey[] = L"Software\\TapCodeUpdaterTests\\Uninstall";

bool WriteText(const std::wstring& path, const std::string& text) {
  HANDLE file = ::CreateFileW(path.c_str(), GENERIC_WRITE, 0, nullptr, CREATE_ALWAYS,
                              FILE_ATTRIBUTE_NORMAL, nullptr);
  if (file == INVALID_HANDLE_VALUE) return false;
  DWORD written = 0;
  ::WriteFile(file, text.data(), static_cast<DWORD>(text.size()), &written, nullptr);
  ::CloseHandle(file);
  return written == text.size();
}

std::string ReadText(const std::wstring& path) {
  HANDLE file = ::CreateFileW(path.c_str(), GENERIC_READ,
                              FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE, nullptr,
                              OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL, nullptr);
  if (file == INVALID_HANDLE_VALUE) return {};
  std::string out;
  char buf[4096];
  DWORD read = 0;
  while (::ReadFile(file, buf, sizeof(buf), &read, nullptr) && read > 0) out.append(buf, read);
  ::CloseHandle(file);
  return out;
}

std::wstring RegString(const std::wstring& key, const wchar_t* name) {
  wchar_t buf[2048];
  DWORD size = sizeof(buf);
  if (::RegGetValueW(HKEY_CURRENT_USER, key.c_str(), name, RRF_RT_REG_SZ, nullptr, buf, &size) !=
      ERROR_SUCCESS) {
    return {};
  }
  return buf;
}

void SetRegString(const std::wstring& key, const wchar_t* name, const std::wstring& value) {
  HKEY handle = nullptr;
  ::RegCreateKeyExW(HKEY_CURRENT_USER, key.c_str(), 0, nullptr, 0, KEY_WRITE, nullptr, &handle,
                    nullptr);
  ::RegSetValueExW(handle, name, 0, REG_SZ, reinterpret_cast<const BYTE*>(value.c_str()),
                   static_cast<DWORD>((value.size() + 1) * sizeof(wchar_t)));
  ::RegCloseKey(handle);
}

HANDLE Spawn(const std::wstring& exe, const std::vector<std::wstring>& args) {
  std::wstring cmd = BuildCommandLine(exe, args);
  STARTUPINFOW si{};
  si.cb = sizeof(si);
  PROCESS_INFORMATION pi{};
  if (!::CreateProcessW(exe.c_str(), cmd.data(), nullptr, nullptr, FALSE, 0, nullptr,
                        ParentDirectory(exe).c_str(), &si, &pi)) {
    return nullptr;
  }
  ::CloseHandle(pi.hThread);
  return pi.hProcess;
}

HANDLE SyncHandle(HANDLE process) {
  HANDLE out = nullptr;
  ::DuplicateHandle(::GetCurrentProcess(), process, ::GetCurrentProcess(), &out, SYNCHRONIZE,
                    FALSE, 0);
  return out;
}

// 等由某個執行檔啟動的程序都結束（重開的舊版、新版的假客户端只活幾秒）。
void WaitNoInstances(const std::wstring& exe, DWORD timeout_ms) {
  const ULONGLONG deadline = ::GetTickCount64() + timeout_ms;
  for (;;) {
    int same = 0;
    int other = 0;
    CountOtherInstances(exe, ::GetCurrentProcessId(), &same, &other);
    if (same + other == 0 || ::GetTickCount64() > deadline) return;
    ::Sleep(200);
  }
}

int CountEntriesWithPrefix(const std::wstring& dir, const std::wstring& prefix) {
  int count = 0;
  WIN32_FIND_DATAW data;
  HANDLE find = ::FindFirstFileW(JoinPath(dir, prefix + L"*").c_str(), &data);
  if (find == INVALID_HANDLE_VALUE) return 0;
  do {
    ++count;
  } while (::FindNextFileW(find, &data));
  ::FindClose(find);
  return count;
}

bool CopyInto(const std::wstring& from, const std::wstring& to) {
  return ::CopyFileW(from.c_str(), to.c_str(), FALSE) != FALSE;
}

// ---- 單元測試 ----

void TestQuoting() {
  std::printf("quoting\n");
  const std::vector<std::wstring> samples = {
      L"plain", L"with space", L"quote\"inside", L"trailing\\", L"trail space\\",
      L"C:\\Program Files\\Tap-Code\\", L"中文 路径", L"", L"a\\\\\"b",
  };
  const std::wstring cmd = BuildCommandLine(L"C:\\x y\\a.exe", samples);
  int argc = 0;
  wchar_t** argv = ::CommandLineToArgvW(cmd.c_str(), &argc);
  Check(argc == static_cast<int>(samples.size()) + 1, "argument count survives quoting");
  for (size_t i = 0; i < samples.size() && static_cast<int>(i + 1) < argc; ++i) {
    Check(samples[i] == argv[i + 1], "argument round trip: " + Narrow(samples[i]));
  }
  ::LocalFree(argv);
}

UpdatePlan SamplePlan() {
  UpdatePlan plan;
  plan.parent = reinterpret_cast<HANDLE>(static_cast<uintptr_t>(0x1a4));
  plan.install_dir = L"C:\\Users\\a b\\AppData\\Local\\Programs\\Tap-Code";
  plan.exe_name = L"tap_code.exe";
  plan.setup_path = L"C:\\Users\\a b\\AppData\\Local\\Tap-Code\\updates\\11-x\\Tap-Code setup.exe";
  plan.setup_sha256 = std::wstring(64, L'a');
  plan.old_build = 10;
  plan.new_build = 11;
  plan.updates_root = L"C:\\Users\\a b\\AppData\\Local\\Tap-Code\\updates";
  plan.cache_dir = L"C:\\Users\\a b\\AppData\\Local\\Tap-Code\\updates\\11-x";
  plan.last_error_file = L"C:\\Users\\a b\\AppData\\Local\\Tap-Code\\last-update-error.json";
  plan.log_file = L"C:\\Users\\a b\\AppData\\Local\\Tap-Code\\logs\\updater.log";
  plan.uninstall_key = kTestKey;
  plan.parent_wait_ms = 1234;
  plan.confirm_wait_ms = 5678;
  return plan;
}

bool ParseVector(const std::vector<std::wstring>& args, UpdatePlan* plan, std::wstring* error) {
  std::vector<wchar_t*> argv;
  std::wstring self = L"helper.exe";
  argv.push_back(self.data());
  std::vector<std::wstring> copy = args;
  for (auto& arg : copy) argv.push_back(arg.data());
  return ParsePlanArguments(static_cast<int>(argv.size()), argv.data(), plan, error);
}

void TestPlanArguments() {
  std::printf("plan arguments\n");
  const UpdatePlan plan = SamplePlan();
  UpdatePlan parsed;
  std::wstring error;
  Check(ParseVector(PlanToArguments(plan), &parsed, &error), "plan round trip parses");
  Check(parsed.parent == plan.parent && parsed.install_dir == plan.install_dir &&
            parsed.exe_name == plan.exe_name && parsed.setup_path == plan.setup_path &&
            parsed.setup_sha256 == plan.setup_sha256 && parsed.old_build == 10 &&
            parsed.new_build == 11 && parsed.updates_root == plan.updates_root &&
            parsed.cache_dir == plan.cache_dir && parsed.uninstall_key == plan.uninstall_key &&
            parsed.parent_wait_ms == 1234 && parsed.confirm_wait_ms == 5678,
        "plan round trip keeps every field");

  auto mutate = [&](const wchar_t* key, const std::wstring& value) {
    std::vector<std::wstring> args = PlanToArguments(plan);
    for (size_t i = 0; i + 1 < args.size(); i += 2) {
      if (args[i] == key) args[i + 1] = value;
    }
    UpdatePlan out;
    std::wstring err;
    return ParseVector(args, &out, &err);
  };
  Check(!mutate(L"--setup-sha256", L"xyz"), "rejects a malformed sha256");
  Check(!mutate(L"--new-build", L"10"), "rejects a build that is not newer");
  Check(!mutate(L"--new-build", L"-1"), "rejects a negative build");
  Check(!mutate(L"--exe", L"..\\evil.exe"), "rejects an exe name with a path");
  Check(!mutate(L"--exe", L"tap_code.bat"), "rejects a non-exe name");
  std::vector<std::wstring> extra = PlanToArguments(plan);
  extra.push_back(L"--kill");
  extra.push_back(L"1");
  UpdatePlan out;
  Check(!ParseVector(extra, &out, &error), "rejects unknown options");
  std::vector<std::wstring> odd = PlanToArguments(plan);
  odd.pop_back();
  Check(!ParseVector(odd, &out, &error), "rejects a missing value");
}

void TestJsonAndHash(const std::wstring& work) {
  std::printf("json and sha256\n");
  Check(JsonEscape(L"a\"b\\c\nd\x01") == L"a\\\"b\\\\c\\nd\\u0001", "json escape");
  const std::wstring file = JoinPath(work, L"abc.txt");
  WriteText(file, "abc");
  Check(Sha256OfFile(file) ==
            L"ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad",
        "sha256 of abc");
  Check(Sha256OfFile(JoinPath(work, L"missing")).empty(), "sha256 of a missing file is empty");
  const std::wstring err = JoinPath(work, L"err.json");
  Check(WriteLastError(err, L"replaceRolledBack", L"已恢复\"原版本\"", 10, 11, file),
        "write last error");
  const std::string json = ReadText(err);
  Check(json.find("\"code\": \"replaceRolledBack\"") != std::string::npos &&
            json.find("\"oldBuild\": 10") != std::string::npos &&
            json.find("\"newBuild\": 11") != std::string::npos &&
            json.find("\"canOpenInstaller\": true") != std::string::npos &&
            json.find(u8"已恢复\\\"原版本\\\"") != std::string::npos,
        "last error json fields");
  WriteLastError(err, L"bundleInvalid", L"x", 10, 11, JoinPath(work, L"gone.exe"));
  Check(ReadText(err).find("\"installerPath\": null") != std::string::npos,
        "missing installer is written as null");
}

void TestVersionInfo(const std::wstring& fixtures) {
  std::printf("version info\n");
  Check(FileBuildNumber(JoinPath(fixtures, L"fake_app_10.exe")) == 10, "build of fake app 10");
  Check(FileBuildNumber(JoinPath(fixtures, L"fake_setup_11.exe")) == 11, "build of fake setup 11");
  Check(FileBuildNumber(JoinPath(fixtures, L"missing.exe")) == 0, "build of a missing file");
}

void TestTreeHelpers(const std::wstring& work) {
  std::printf("tree helpers\n");
  const std::wstring outside = JoinPath(work, L"outside");
  const std::wstring tree = JoinPath(work, L"tree");
  ::CreateDirectoryW(outside.c_str(), nullptr);
  ::CreateDirectoryW(tree.c_str(), nullptr);
  ::CreateDirectoryW(JoinPath(tree, L"data").c_str(), nullptr);
  WriteText(JoinPath(outside, L"keep.txt"), "keep");
  WriteText(JoinPath(tree, L"tap_code.exe"), "x");
  WriteText(JoinPath(tree, L"flutter_windows.dll"), "x");
  WriteText(JoinPath(tree, L"unins000.dat"), "x");
  WriteText(JoinPath(JoinPath(tree, L"data"), L"app.so"), "x");
  std::wstring unexpected;
  Check(HasOnlyKnownTopLevelEntries(tree, &unexpected), "release layout is recognised");
  WriteText(JoinPath(tree, L"notes.txt"), "user file");
  Check(!HasOnlyKnownTopLevelEntries(tree, &unexpected) && unexpected == L"notes.txt",
        "a user file blocks the update");
  ::DeleteFileW(JoinPath(tree, L"notes.txt").c_str());

  // 目錄連接：RemoveTree 只刪連結本身，不進入它指向的位置。
  const std::wstring link = JoinPath(JoinPath(tree, L"data"), L"junction");
  const std::wstring cmd = L"cmd.exe /c mklink /J " + QuoteArgument(link) + L" " +
                           QuoteArgument(outside) + L" >nul";
  _wsystem(cmd.c_str());
  Check(IsReparsePoint(link), "junction created");
  Check(TreeHasReparsePoint(tree), "reparse point is detected");
  Check(RemoveTree(tree), "tree removed");
  Check(!PathExists(tree), "tree is gone");
  Check(ReadText(JoinPath(outside, L"keep.txt")) == "keep", "junction target survives");

  // 同一磁碟區改名；有檔案開著（不允許刪除共享）時重試到逾時後失敗。
  const std::wstring a = JoinPath(work, L"move-a");
  const std::wstring b = JoinPath(work, L"move-b");
  ::CreateDirectoryW(a.c_str(), nullptr);
  WriteText(JoinPath(a, L"f.txt"), "f");
  HANDLE held = ::CreateFileW(JoinPath(a, L"f.txt").c_str(), GENERIC_READ, FILE_SHARE_READ, nullptr,
                              OPEN_EXISTING, 0, nullptr);
  DWORD err = 0;
  const ULONGLONG start = ::GetTickCount64();
  Check(!MoveWithRetry(a, b, 1000, &err), "rename fails while a file inside is open");
  Check(::GetTickCount64() - start >= 900, "rename retried until the timeout");
  ::CloseHandle(held);
  Check(MoveWithRetry(a, b, 1000, &err) && PathExists(JoinPath(b, L"f.txt")), "rename succeeds");
  RemoveTree(b);
  RemoveTree(outside);
}

// ---- 合成的新舊版本目錄 ----

struct Layout {
  std::wstring root;
  std::wstring programs;
  std::wstring install;
  std::wstring exe;
  std::wstring payload;
  std::wstring updates;
  std::wstring cache;
  std::wstring setup;
  std::wstring last_error;
  std::wstring log;
  std::wstring launch_log;
  std::wstring setup_log;
};

Layout MakeLayout(const std::wstring& fixtures, const std::wstring& work, const wchar_t* name) {
  Layout l;
  l.root = JoinPath(work, name);
  RemoveTree(l.root);
  l.programs = JoinPath(l.root, L"Programs");
  l.install = JoinPath(l.programs, L"Tap-Code");
  l.exe = JoinPath(l.install, L"tap_code.exe");
  l.payload = JoinPath(l.root, L"payload");
  l.updates = JoinPath(l.root, L"updates");
  l.cache = JoinPath(l.updates, L"11-test");
  l.setup = JoinPath(l.cache, L"Tap-Code-1.0.0-windows-x64-setup.exe");
  l.last_error = JoinPath(l.root, L"last-update-error.json");
  l.log = JoinPath(l.root, L"updater.log");
  l.launch_log = JoinPath(l.root, L"launch.log");
  l.setup_log = JoinPath(l.root, L"setup.log");
  for (const auto& dir : {l.root, l.programs, l.install, JoinPath(l.install, L"data"), l.payload,
                          JoinPath(l.payload, L"data"), l.updates, l.cache}) {
    ::CreateDirectoryW(dir.c_str(), nullptr);
  }
  CopyInto(JoinPath(fixtures, L"fake_app_10.exe"), l.exe);
  CopyInto(JoinPath(fixtures, L"tap-code-updater.exe"), JoinPath(l.install, kHelperName));
  WriteText(JoinPath(JoinPath(l.install, L"data"), L"app.txt"), "old");
  WriteText(JoinPath(l.install, L"unins000.exe"), "");
  CopyInto(JoinPath(fixtures, L"fake_app_11.exe"), JoinPath(l.payload, L"tap_code.exe"));
  CopyInto(JoinPath(fixtures, L"tap-code-updater.exe"), JoinPath(l.payload, kHelperName));
  WriteText(JoinPath(JoinPath(l.payload, L"data"), L"app.txt"), "new");
  CopyInto(JoinPath(fixtures, L"fake_setup_11.exe"), l.setup);
  ::RegDeleteTreeW(HKEY_CURRENT_USER, L"Software\\TapCodeUpdaterTests");
  SetRegString(kTestKey, L"Inno Setup: App Path", l.install);
  SetRegString(kTestKey, L"DisplayVersion", L"10");
  SetRegString(kTestKey, L"OnlyInOld", L"yes");

  ::SetEnvironmentVariableW(L"TAP_TEST_UPDATES_ROOT", l.updates.c_str());
  ::SetEnvironmentVariableW(L"TAP_TEST_LAUNCH_LOG", l.launch_log.c_str());
  ::SetEnvironmentVariableW(L"TAP_TEST_SETUP_LOG", l.setup_log.c_str());
  ::SetEnvironmentVariableW(L"TAP_TEST_SETUP_PAYLOAD", l.payload.c_str());
  ::SetEnvironmentVariableW(L"TAP_TEST_UNINSTALL_KEY", kTestKey);
  ::SetEnvironmentVariableW(L"TAP_TEST_SETUP_MODE", L"ok");
  ::SetEnvironmentVariableW(L"TAP_TEST_APP_MODE_10", L"ok");
  ::SetEnvironmentVariableW(L"TAP_TEST_APP_MODE_11", L"ok");
  ::SetEnvironmentVariableW(L"TAP_TEST_APP_LIFE_MS", L"2500");
  return l;
}

UpdatePlan PlanFor(const Layout& l, HANDLE parent) {
  UpdatePlan plan;
  plan.parent = SyncHandle(parent);
  plan.install_dir = l.install;
  plan.exe_name = L"tap_code.exe";
  plan.setup_path = l.setup;
  plan.setup_sha256 = Sha256OfFile(l.setup);
  plan.old_build = 10;
  plan.new_build = 11;
  plan.updates_root = l.updates;
  plan.cache_dir = l.cache;
  plan.last_error_file = l.last_error;
  plan.log_file = l.log;
  plan.uninstall_key = kTestKey;
  plan.parent_wait_ms = 10000;
  plan.confirm_wait_ms = 20000;
  return plan;
}

void Cleanup(const Layout& l) {
  WaitNoInstances(l.exe, 15000);
  WaitNoInstances(JoinPath(l.payload, L"tap_code.exe"), 5000);
  RemoveTree(l.root);
  ::RegDeleteTreeW(HKEY_CURRENT_USER, L"Software\\TapCodeUpdaterTests");
}

bool IsOld(const Layout& l) {
  return FileBuildNumber(l.exe) == 10 &&
         ReadText(JoinPath(JoinPath(l.install, L"data"), L"app.txt")) == "old" &&
         RegString(kTestKey, L"DisplayVersion") == L"10" &&
         RegString(kTestKey, L"OnlyInOld") == L"yes";
}

bool NoLeftovers(const Layout& l) {
  return CountEntriesWithPrefix(l.programs, L".Tap-Code.update-") == 0;
}

std::string LastErrorCode(const Layout& l) {
  const std::string json = ReadText(l.last_error);
  const size_t pos = json.find("\"code\": \"");
  if (pos == std::string::npos) return {};
  const size_t end = json.find('"', pos + 9);
  return json.substr(pos + 9, end - pos - 9);
}

// 讀啟動紀錄裡「<建置號> <模式>」的建置號列表，略過 parent。
std::string Launches(const Layout& l) {
  std::string out;
  const std::string log = ReadText(l.launch_log);
  size_t start = 0;
  while (start < log.size()) {
    size_t end = log.find('\n', start);
    if (end == std::string::npos) end = log.size();
    const std::string line = log.substr(start, end - start);
    if (line.find(" parent:") == std::string::npos && !line.empty()) {
      if (!out.empty()) out += ",";
      out += line.substr(0, line.find(' '));
    }
    start = end + 1;
  }
  return out;
}

void TestInspect(const std::wstring& fixtures, const std::wstring& work) {
  std::printf("inspect install\n");
  Layout l = MakeLayout(fixtures, work, L"inspect");
  InspectOptions options;
  options.uninstall_key = kTestKey;
  InstallInspection insp = InspectInstall(l.exe, options);
  Check(insp.reason.empty(), "installer-managed layout passes: " + Narrow(insp.reason + L" " + insp.detail));
  Check(insp.own_build == 10 && insp.installer_managed && SamePath(insp.install_dir, l.install),
        "inspection fields");

  ::RegDeleteTreeW(HKEY_CURRENT_USER, L"Software\\TapCodeUpdaterTests");
  Check(InspectInstall(l.exe, options).reason == L"portableInstall",
        "unregistered folder is a portable install");
  SetRegString(kTestKey, L"Inno Setup: App Path", JoinPath(l.root, L"Elsewhere"));
  Check(InspectInstall(l.exe, options).reason == L"portableInstall",
        "folder registered elsewhere is a portable install");
  SetRegString(kTestKey, L"Inno Setup: App Path", l.install);
  ::DeleteFileW(JoinPath(l.install, L"unins000.exe").c_str());
  Check(InspectInstall(l.exe, options).reason == L"portableInstall",
        "folder without the uninstaller is a portable install");
  WriteText(JoinPath(l.install, L"unins000.exe"), "");

  WriteText(JoinPath(l.install, L"notes.txt"), "user");
  Check(InspectInstall(l.exe, options).reason == L"unexpectedFiles", "user file blocks the update");
  ::DeleteFileW(JoinPath(l.install, L"notes.txt").c_str());

  ::DeleteFileW(JoinPath(l.install, kHelperName).c_str());
  Check(InspectInstall(l.exe, options).reason == L"helperMissing", "missing helper");
  CopyInto(JoinPath(fixtures, L"tap-code-updater.exe"), JoinPath(l.install, kHelperName));

  HANDLE other = Spawn(l.exe, {L"--mode", L"parent:4000"});
  ::Sleep(300);
  Check(InspectInstall(l.exe, options).reason == L"otherInstanceSameUser",
        "another running instance blocks the update");
  ::WaitForSingleObject(other, 10000);
  ::CloseHandle(other);

  options.setup_size = 1ull << 60;
  Check(InspectInstall(l.exe, options).reason == L"insufficientSpace", "insufficient space");
  options.setup_size = 0;

  // 位於暫存資料夾（從壓縮包直接執行）時不能就地更新。
  wchar_t temp[MAX_PATH + 1];
  ::GetTempPathW(MAX_PATH + 1, temp);
  const std::wstring temp_dir = JoinPath(FullPath(temp), L"tap-updater-tests-temp");
  RemoveTree(temp_dir);
  ::CreateDirectoryW(temp_dir.c_str(), nullptr);
  CopyInto(l.exe, JoinPath(temp_dir, L"tap_code.exe"));
  Check(InspectInstall(JoinPath(temp_dir, L"tap_code.exe"), options).reason == L"readOnlyLocation",
        "running from the temp folder");
  RemoveTree(temp_dir);
  Cleanup(l);
}

void TestUpdateSucceeds(const std::wstring& fixtures, const std::wstring& work) {
  std::printf("update succeeds\n");
  Layout l = MakeLayout(fixtures, work, L"success");
  HANDLE parent = Spawn(l.exe, {L"--mode", L"parent:800"});
  const ULONGLONG start = ::GetTickCount64();
  const int rc = RunUpdatePlan(PlanFor(l, parent));
  Check(rc == 0, "helper reports success");
  Check(::WaitForSingleObject(parent, 0) == WAIT_OBJECT_0, "parent exited on its own");
  Check(::GetTickCount64() - start >= 700, "helper waited for the parent");
  ::CloseHandle(parent);
  Check(FileBuildNumber(l.exe) == 11, "new build installed");
  Check(ReadText(JoinPath(JoinPath(l.install, L"data"), L"app.txt")) == "new", "new data installed");
  Check(RegString(kTestKey, L"DisplayVersion") == L"11", "registration updated");
  Check(ReadText(l.setup_log).find("dir-existed") == std::string::npos,
        "installer never wrote into the old folder");
  Check(NoLeftovers(l), "backup removed");
  Check(!PathExists(l.setup), "installer removed after success");
  Check(!PathExists(l.last_error), "no last error");
  Check(Launches(l) == "11", "only the new build was launched: " + Launches(l));
  Cleanup(l);
}

void TestSetupFails(const std::wstring& fixtures, const std::wstring& work) {
  std::printf("installer fails\n");
  Layout l = MakeLayout(fixtures, work, L"setup-fails");
  ::SetEnvironmentVariableW(L"TAP_TEST_SETUP_MODE", L"fail");
  HANDLE parent = Spawn(l.exe, {L"--mode", L"parent:300"});
  const int rc = RunUpdatePlan(PlanFor(l, parent));
  ::CloseHandle(parent);
  Check(rc == 1, "helper reports failure");
  Check(IsOld(l), "old version and registration restored");
  Check(NoLeftovers(l), "partial install removed");
  Check(LastErrorCode(l) == "replaceRolledBack", "last error recorded: " + LastErrorCode(l));
  Check(ReadText(l.last_error).find("\"canOpenInstaller\": true") != std::string::npos,
        "installer kept for manual install");
  WaitNoInstances(l.exe, 5000);
  Check(Launches(l) == "10", "old build relaunched: " + Launches(l));
  Cleanup(l);
}

void TestNewBuildCrashes(const std::wstring& fixtures, const std::wstring& work) {
  std::printf("new build crashes\n");
  Layout l = MakeLayout(fixtures, work, L"crash");
  ::SetEnvironmentVariableW(L"TAP_TEST_APP_MODE_11", L"crash");
  HANDLE parent = Spawn(l.exe, {L"--mode", L"parent:300"});
  const int rc = RunUpdatePlan(PlanFor(l, parent));
  ::CloseHandle(parent);
  Check(rc == 1, "helper reports failure");
  Check(IsOld(l), "old version restored");
  Check(NoLeftovers(l), "failed install removed");
  WaitNoInstances(l.exe, 5000);
  Check(Launches(l) == "11,10", "new build tried, old build relaunched: " + Launches(l));
  Cleanup(l);
}

void TestNewBuildNeverConfirms(const std::wstring& fixtures, const std::wstring& work) {
  std::printf("new build never confirms\n");
  Layout l = MakeLayout(fixtures, work, L"noconfirm");
  ::SetEnvironmentVariableW(L"TAP_TEST_APP_MODE_11", L"noconfirm");
  HANDLE parent = Spawn(l.exe, {L"--mode", L"parent:300"});
  UpdatePlan plan = PlanFor(l, parent);
  plan.confirm_wait_ms = 800;
  const ULONGLONG start = ::GetTickCount64();
  const int rc = RunUpdatePlan(plan);
  ::CloseHandle(parent);
  Check(rc == 1, "helper reports failure");
  // 新版活 2.5 秒：助手不結束它，等它自己結束才換回。
  Check(::GetTickCount64() - start >= 2400, "helper waited for the unconfirmed build to exit");
  Check(IsOld(l), "old version restored");
  WaitNoInstances(l.exe, 5000);
  Check(Launches(l) == "11,10", "old build relaunched: " + Launches(l));
  Cleanup(l);
}

void TestChecksumMismatch(const std::wstring& fixtures, const std::wstring& work) {
  std::printf("installer changed after verification\n");
  Layout l = MakeLayout(fixtures, work, L"checksum");
  HANDLE parent = Spawn(l.exe, {L"--mode", L"parent:300"});
  UpdatePlan plan = PlanFor(l, parent);
  HANDLE file = ::CreateFileW(l.setup.c_str(), FILE_APPEND_DATA, 0, nullptr, OPEN_EXISTING, 0, nullptr);
  DWORD written = 0;
  ::WriteFile(file, "x", 1, &written, nullptr);
  ::CloseHandle(file);
  const int rc = RunUpdatePlan(plan);
  ::CloseHandle(parent);
  Check(rc == 1, "helper refuses");
  Check(IsOld(l), "old version untouched");
  Check(!PathExists(l.setup), "tampered installer deleted");
  Check(LastErrorCode(l) == "checksumMismatch", "checksum error recorded: " + LastErrorCode(l));
  Check(ReadText(l.setup_log).empty(), "installer never ran");
  Cleanup(l);
}

void TestWrongBuild(const std::wstring& fixtures, const std::wstring& work) {
  std::printf("installer build differs from the plan\n");
  Layout l = MakeLayout(fixtures, work, L"wrong-build");
  HANDLE parent = Spawn(l.exe, {L"--mode", L"parent:300"});
  UpdatePlan plan = PlanFor(l, parent);
  plan.new_build = 12;
  const int rc = RunUpdatePlan(plan);
  ::CloseHandle(parent);
  Check(rc == 1 && LastErrorCode(l) == "bundleInvalid", "build mismatch refused");
  Check(IsOld(l) && ReadText(l.setup_log).empty(), "old version untouched, installer never ran");
  Cleanup(l);
}

void TestParentNeverExits(const std::wstring& fixtures, const std::wstring& work) {
  std::printf("parent never exits\n");
  Layout l = MakeLayout(fixtures, work, L"parent-stays");
  HANDLE parent = Spawn(l.exe, {L"--mode", L"parent:6000"});
  UpdatePlan plan = PlanFor(l, parent);
  plan.parent_wait_ms = 800;
  const int rc = RunUpdatePlan(plan);
  Check(rc == 1, "helper gives up");
  Check(::WaitForSingleObject(parent, 0) == WAIT_TIMEOUT, "helper did not end the parent");
  Check(IsOld(l) && ReadText(l.setup_log).empty(), "nothing replaced");
  Check(Launches(l).empty(), "nothing relaunched while the parent still runs");
  ::WaitForSingleObject(parent, 10000);
  ::CloseHandle(parent);
  Cleanup(l);
}

void TestFolderBusy(const std::wstring& fixtures, const std::wstring& work) {
  std::printf("install folder busy\n");
  Layout l = MakeLayout(fixtures, work, L"busy");
  // 另一個從安裝目錄執行的程序：目錄改不了名，助手不結束它，也不會覆蓋執行中的檔案。
  HANDLE other = Spawn(l.exe, {L"--mode", L"parent:20000"});
  HANDLE parent = Spawn(l.exe, {L"--mode", L"parent:300"});
  const int rc = RunUpdatePlan(PlanFor(l, parent));
  ::CloseHandle(parent);
  Check(rc == 1, "helper gives up");
  Check(::WaitForSingleObject(other, 0) == WAIT_TIMEOUT, "other process still running");
  Check(IsOld(l) && ReadText(l.setup_log).empty(), "nothing replaced, installer never ran");
  Check(LastErrorCode(l) == "replaceRolledBack", "error recorded: " + LastErrorCode(l));
  ::TerminateProcess(other, 0);  // 測試自己開的程序
  ::CloseHandle(other);
  Cleanup(l);
}

void TestHelperProcess(const std::wstring& fixtures, const std::wstring& work) {
  std::printf("helper process end to end\n");
  Layout l = MakeLayout(fixtures, work, L"helper");
  // 照 runner 的做法：助手複製到快取目錄、從那裡執行。
  const std::wstring helper = JoinPath(l.cache, kHelperName);
  CopyInto(JoinPath(l.install, kHelperName), helper);
  HANDLE parent = Spawn(l.exe, {L"--mode", L"parent:1000"});
  UpdatePlan plan = PlanFor(l, parent);
  ::CloseHandle(plan.parent);
  plan.parent = nullptr;
  std::wstring error;
  DWORD pid = 0;
  Check(LaunchHelper(helper, PlanToArguments(plan), l.cache, parent, &pid, &error),
        "helper launched: " + Narrow(error));
  HANDLE proc = ::OpenProcess(SYNCHRONIZE | PROCESS_QUERY_LIMITED_INFORMATION, FALSE, pid);
  Check(proc != nullptr, "helper process opened");
  DWORD code = 99;
  if (proc != nullptr) {
    ::WaitForSingleObject(proc, 60000);
    ::GetExitCodeProcess(proc, &code);
    ::CloseHandle(proc);
  }
  ::CloseHandle(parent);
  Check(code == 0, "helper exit code " + std::to_string(code));
  Check(FileBuildNumber(l.exe) == 11 && NoLeftovers(l), "new build installed by the helper");
  Cleanup(l);
}

int RealUpdate(const std::wstring& installed_exe, const std::wstring& setup_source,
               uint32_t new_build, bool expect_rollback) {
  // 真的安裝檔：只在乾淨的驗收環境（虛擬機）執行，會動到目前使用者的 Tap-Code 安裝與
  // %LOCALAPPDATA%\Tap-Code\updates；啟動新版的確認檔照正式路徑寫。
  std::printf(expect_rollback ? "real installer update, new build crashes\n"
                              : "real installer update\n");
  InspectOptions options;
  const InstallInspection insp = InspectInstall(installed_exe, options);
  Check(insp.reason.empty(), "installed copy passes preflight: " + Narrow(insp.reason + L" " + insp.detail));
  const uint32_t old_build = insp.own_build;
  const std::wstring cache = JoinPath(UpdatesRoot(), std::to_wstring(new_build) + L"-real");
  RemoveTree(cache);
  ::SHCreateDirectoryExW(nullptr, cache.c_str(), nullptr);
  const std::wstring setup = JoinPath(cache, FileNameOf(setup_source));
  CopyInto(setup_source, setup);
  const std::wstring helper = JoinPath(cache, kHelperName);
  CopyInto(JoinPath(insp.install_dir, kHelperName), helper);
  ::SetEnvironmentVariableW(L"TAP_TEST_UPDATES_ROOT", UpdatesRoot().c_str());
  ::SetEnvironmentVariableW(L"TAP_TEST_APP_LIFE_MS", L"3000");
  const std::wstring mode_var = L"TAP_TEST_APP_MODE_" + std::to_wstring(new_build);
  ::SetEnvironmentVariableW(mode_var.c_str(), expect_rollback ? L"crash" : L"ok");
  const std::wstring arp_key = kUninstallKey;
  const std::wstring old_version = RegString(arp_key, L"DisplayVersion");

  HANDLE parent = Spawn(installed_exe, {L"--mode", L"parent:1500"});
  UpdatePlan plan;
  plan.install_dir = insp.install_dir;
  plan.exe_name = insp.exe_name;
  plan.setup_path = setup;
  plan.setup_sha256 = Sha256OfFile(setup);
  plan.old_build = old_build;
  plan.new_build = new_build;
  plan.updates_root = UpdatesRoot();
  plan.cache_dir = cache;
  plan.last_error_file = LastErrorFile();
  plan.log_file = UpdaterLogFile();
  std::wstring error;
  DWORD pid = 0;
  Check(LaunchHelper(helper, PlanToArguments(plan), cache, parent, &pid, &error),
        "helper launched: " + Narrow(error));
  HANDLE proc = ::OpenProcess(SYNCHRONIZE | PROCESS_QUERY_LIMITED_INFORMATION, FALSE, pid);
  DWORD code = 99;
  if (proc != nullptr) {
    ::WaitForSingleObject(proc, 300000);
    ::GetExitCodeProcess(proc, &code);
    ::CloseHandle(proc);
  }
  ::CloseHandle(parent);
  Check(CountEntriesWithPrefix(ParentDirectory(insp.install_dir), L".Tap-Code.update-") == 0,
        "no backup left next to the install folder");
  Check(SamePath(RegString(arp_key, L"Inno Setup: App Path"), insp.install_dir),
        "registration still points at the install folder");
  if (expect_rollback) {
    Check(code == 1, "helper exit code " + std::to_string(code));
    Check(FileBuildNumber(installed_exe) == old_build, "old build restored");
    Check(RegString(arp_key, L"DisplayVersion") == old_version,
          "registration restored to the old version: " + Narrow(RegString(arp_key, L"DisplayVersion")));
    const std::string json = ReadText(LastErrorFile());
    Check(json.find("\"code\": \"replaceRolledBack\"") != std::string::npos, "last error recorded");
    Check(PathExists(setup), "installer kept for manual install");
  } else {
    Check(code == 0, "helper exit code " + std::to_string(code));
    Check(FileBuildNumber(installed_exe) == new_build, "installed exe is the new build");
    Check(RegString(arp_key, L"DisplayVersion") != old_version, "registration shows the new version");
    Check(!PathExists(setup), "installer removed after success");
    Check(!PathExists(LastErrorFile()), "no last error");
  }
  WaitNoInstances(installed_exe, 15000);
  std::printf("%d checks, %d failures\n", g_checks, g_failures);
  return g_failures == 0 ? 0 : 1;
}

}  // namespace

int wmain(int argc, wchar_t** argv) {
  ::SetConsoleOutputCP(CP_UTF8);
  if ((argc == 5 || argc == 6) && std::wstring(argv[1]) == L"real-update") {
    return RealUpdate(FullPath(argv[2]), FullPath(argv[3]),
                      static_cast<uint32_t>(std::stoul(argv[4])),
                      argc == 6 && std::wstring(argv[5]) == L"--expect-rollback");
  }
  if (argc != 3) {
    std::printf("usage: updater_tests <fixtures> <work> | real-update <exe> <setup> <build> [--expect-rollback]\n");
    return 2;
  }
  const std::wstring fixtures = FullPath(argv[1]);
  const std::wstring work = FullPath(argv[2]);
  RemoveTree(work);
  ::SHCreateDirectoryExW(nullptr, work.c_str(), nullptr);

  TestQuoting();
  TestPlanArguments();
  TestJsonAndHash(work);
  TestVersionInfo(fixtures);
  TestTreeHelpers(work);
  TestInspect(fixtures, work);
  TestUpdateSucceeds(fixtures, work);
  TestSetupFails(fixtures, work);
  TestNewBuildCrashes(fixtures, work);
  TestNewBuildNeverConfirms(fixtures, work);
  TestChecksumMismatch(fixtures, work);
  TestWrongBuild(fixtures, work);
  TestParentNeverExits(fixtures, work);
  TestFolderBusy(fixtures, work);
  TestHelperProcess(fixtures, work);

  RemoveTree(work);
  ::RegDeleteTreeW(HKEY_CURRENT_USER, L"Software\\TapCodeUpdaterTests");
  std::printf("%d checks, %d failures\n", g_checks, g_failures);
  return g_failures == 0 ? 0 : 1;
}

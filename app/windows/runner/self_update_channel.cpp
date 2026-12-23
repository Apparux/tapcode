#include "self_update_channel.h"

#include <flutter/standard_method_codec.h>
#include <shellapi.h>

#include <cstdint>
#include <string>
#include <variant>

#include "updater/update_core.h"

namespace {

using flutter::EncodableMap;
using flutter::EncodableValue;

const EncodableValue* Arg(const EncodableMap* args, const char* key) {
  if (args == nullptr) return nullptr;
  const auto it = args->find(EncodableValue(key));
  return it == args->end() ? nullptr : &it->second;
}

std::wstring StringArg(const EncodableMap* args, const char* key) {
  const auto* value = Arg(args, key);
  const auto* text = value != nullptr ? std::get_if<std::string>(value) : nullptr;
  return text != nullptr ? tap_update::Utf8ToWide(*text) : std::wstring();
}

int64_t IntArg(const EncodableMap* args, const char* key) {
  const auto* value = Arg(args, key);
  if (value == nullptr) return 0;
  if (const auto* v32 = std::get_if<int32_t>(value)) return *v32;
  if (const auto* v64 = std::get_if<int64_t>(value)) return *v64;
  return 0;
}

EncodableValue Utf8(const std::wstring& text) {
  return EncodableValue(tap_update::WideToUtf8(text));
}

EncodableMap Failure(const wchar_t* code, const std::wstring& detail) {
  return EncodableMap{{EncodableValue("ok"), EncodableValue(false)},
                      {EncodableValue("code"), Utf8(code)},
                      {EncodableValue("detail"), Utf8(detail)}};
}

std::wstring Lower(std::wstring text) {
  for (auto& ch : text) {
    if (ch >= L'A' && ch <= L'Z') ch = static_cast<wchar_t>(ch - L'A' + L'a');
  }
  return text;
}

// 安裝檔必須在更新快取目錄裡、不是連結、內容仍是 Dart 端校驗過的那一份，而且比目前版本新。
EncodableMap CheckSetup(const std::wstring& setup_path, const std::wstring& setup_sha256,
                        int64_t new_build, uint32_t own_build) {
  const std::wstring updates_root = tap_update::UpdatesRoot();
  if (setup_path.empty() || !tap_update::IsUnder(setup_path, updates_root) ||
      tap_update::IsReparsePoint(setup_path) ||
      tap_update::IsReparsePoint(tap_update::ParentDirectory(setup_path))) {
    return Failure(L"bundleInvalid", L"installer is outside the update cache");
  }
  if (tap_update::Sha256OfFile(setup_path) != Lower(setup_sha256)) {
    return Failure(L"checksumMismatch", L"installer sha256 changed after verification");
  }
  const uint32_t build = tap_update::FileBuildNumber(setup_path);
  if (new_build <= 0 || build != static_cast<uint32_t>(new_build) || build <= own_build) {
    return Failure(L"bundleInvalid", L"installer build " + std::to_wstring(build) +
                                         L" is not the expected newer build");
  }
  return EncodableMap{{EncodableValue("ok"), EncodableValue(true)}};
}

bool IsOk(const EncodableMap& map) {
  const auto it = map.find(EncodableValue("ok"));
  const auto* ok = it == map.end() ? nullptr : std::get_if<bool>(&it->second);
  return ok != nullptr && *ok;
}

}  // namespace

SelfUpdateChannel::SelfUpdateChannel(flutter::BinaryMessenger* messenger, HWND window)
    : window_(window) {
  channel_ = std::make_unique<flutter::MethodChannel<EncodableValue>>(
      messenger, "tap-code/self-update-windows", &flutter::StandardMethodCodec::GetInstance());
  channel_->SetMethodCallHandler(
      [this](const flutter::MethodCall<EncodableValue>& call,
             std::unique_ptr<flutter::MethodResult<EncodableValue>> result) {
        Handle(call, std::move(result));
      });
}

void SelfUpdateChannel::Handle(const flutter::MethodCall<EncodableValue>& call,
                               std::unique_ptr<flutter::MethodResult<EncodableValue>> result) {
  const auto* args =
      call.arguments() != nullptr ? std::get_if<EncodableMap>(call.arguments()) : nullptr;
  const std::string& method = call.method_name();

  if (method == "inspect") {
    tap_update::InspectOptions options;
    const int64_t size = IntArg(args, "setupSize");
    options.setup_size = size > 0 ? static_cast<uint64_t>(size) : 0;
    const auto insp = tap_update::InspectInstall(tap_update::ExecutablePath(), options);
    EncodableMap map{
        {EncodableValue("ownBuild"), EncodableValue(static_cast<int64_t>(insp.own_build))},
        {EncodableValue("exePath"), Utf8(insp.exe_path)},
        {EncodableValue("installDir"), Utf8(insp.install_dir)},
        {EncodableValue("installerManaged"), EncodableValue(insp.installer_managed)},
        {EncodableValue("updatesRoot"), Utf8(tap_update::UpdatesRoot())},
        {EncodableValue("lastErrorFile"), Utf8(tap_update::LastErrorFile())},
        {EncodableValue("logFile"), Utf8(tap_update::UpdaterLogFile())},
        {EncodableValue("reason"),
         insp.reason.empty() ? EncodableValue() : Utf8(insp.reason)},
        {EncodableValue("detail"), Utf8(insp.detail)},
        {EncodableValue("installFreeBytes"),
         EncodableValue(static_cast<int64_t>(insp.install_free_bytes))},
        {EncodableValue("cacheFreeBytes"),
         EncodableValue(static_cast<int64_t>(insp.cache_free_bytes))},
        {EncodableValue("requiredInstallBytes"),
         EncodableValue(static_cast<int64_t>(insp.required_install_bytes))},
        {EncodableValue("requiredCacheBytes"),
         EncodableValue(static_cast<int64_t>(insp.required_cache_bytes))},
    };
    result->Success(EncodableValue(map));
    return;
  }

  if (method == "fileBuild") {
    const std::wstring path = StringArg(args, "path");
    result->Success(EncodableValue(
        static_cast<int64_t>(path.empty() ? 0 : tap_update::FileBuildNumber(path))));
    return;
  }

  if (method == "startUpdater") {
    const std::wstring setup_path = tap_update::FullPath(StringArg(args, "setupPath"));
    const std::wstring setup_sha256 = Lower(StringArg(args, "setupSha256"));
    const int64_t new_build = IntArg(args, "newBuild");
    tap_update::InspectOptions options;
    const auto insp = tap_update::InspectInstall(tap_update::ExecutablePath(), options);
    if (!insp.reason.empty()) {
      result->Success(EncodableValue(Failure(insp.reason.c_str(), insp.detail)));
      return;
    }
    EncodableMap checked = CheckSetup(setup_path, setup_sha256, new_build, insp.own_build);
    if (!IsOk(checked)) {
      result->Success(EncodableValue(checked));
      return;
    }
    // 助手從本次的快取目錄執行：安裝目錄裡沒有執行中的檔案，才能整個改名。
    const std::wstring cache_dir = tap_update::ParentDirectory(setup_path);
    const std::wstring helper = tap_update::JoinPath(cache_dir, tap_update::kHelperName);
    if (!::CopyFileW(tap_update::JoinPath(insp.install_dir, tap_update::kHelperName).c_str(),
                     helper.c_str(), FALSE)) {
      result->Success(EncodableValue(Failure(
          L"helperMissing", L"copy helper failed: " + std::to_wstring(::GetLastError()))));
      return;
    }
    tap_update::UpdatePlan plan;
    plan.install_dir = insp.install_dir;
    plan.exe_name = insp.exe_name;
    plan.setup_path = setup_path;
    plan.setup_sha256 = setup_sha256;
    plan.old_build = insp.own_build;
    plan.new_build = static_cast<uint32_t>(new_build);
    plan.updates_root = tap_update::UpdatesRoot();
    plan.cache_dir = cache_dir;
    plan.last_error_file = tap_update::LastErrorFile();
    plan.log_file = tap_update::UpdaterLogFile();
    std::wstring error;
    DWORD pid = 0;
    if (!tap_update::LaunchHelper(helper, tap_update::PlanToArguments(plan), cache_dir, nullptr,
                                  &pid, &error)) {
      result->Success(EncodableValue(Failure(L"replaceRolledBack", error)));
      return;
    }
    result->Success(EncodableValue(EncodableMap{
        {EncodableValue("ok"), EncodableValue(true)},
        {EncodableValue("pid"), EncodableValue(static_cast<int64_t>(pid))}}));
    // 讓助手之後啟動的新版可以切到前景；回覆送出後關閉視窗，主程式結束後助手才開始替換。
    ::AllowSetForegroundWindow(pid);
    ::PostMessageW(window_, WM_CLOSE, 0, 0);
    return;
  }

  if (method == "openInstaller") {
    const std::wstring setup_path = tap_update::FullPath(StringArg(args, "setupPath"));
    const std::wstring setup_sha256 = Lower(StringArg(args, "setupSha256"));
    const int64_t new_build = IntArg(args, "newBuild");
    const uint32_t own_build = tap_update::FileBuildNumber(tap_update::ExecutablePath());
    EncodableMap checked = CheckSetup(setup_path, setup_sha256, new_build, own_build);
    if (!IsOk(checked)) {
      result->Success(EncodableValue(checked));
      return;
    }
    // 以一般的互動模式執行安裝檔；客户端仍在執行時，安裝檔會提示先退出客户端。
    SHELLEXECUTEINFOW info{};
    info.cbSize = sizeof(info);
    info.fMask = SEE_MASK_NOASYNC;
    info.lpVerb = L"open";
    info.lpFile = setup_path.c_str();
    const std::wstring dir = tap_update::ParentDirectory(setup_path);
    info.lpDirectory = dir.c_str();
    info.nShow = SW_SHOWNORMAL;
    if (!::ShellExecuteExW(&info)) {
      result->Success(EncodableValue(
          Failure(L"bundleInvalid", L"open installer failed: " + std::to_wstring(::GetLastError()))));
      return;
    }
    result->Success(EncodableValue(EncodableMap{{EncodableValue("ok"), EncodableValue(true)}}));
    return;
  }

  result->NotImplemented();
}

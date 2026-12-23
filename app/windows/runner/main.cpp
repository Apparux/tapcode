#include <flutter/dart_project.h>
#include <flutter/flutter_view_controller.h>
#include <windows.h>

#include "flutter_window.h"
#include "utils.h"

namespace {

constexpr const wchar_t kSingleInstanceMutexName[] =
    L"Local\\TapCode.Client.SingleInstance";
constexpr const wchar_t kWindowTitle[] = L"Tap Code";
constexpr unsigned int kDefaultWindowWidth = 1280;
constexpr unsigned int kDefaultWindowHeight = 860;

struct HandleGuard {
  HANDLE handle = nullptr;
  ~HandleGuard() {
    if (handle != nullptr) {
      ::CloseHandle(handle);
    }
  }
};

}  // namespace

int APIENTRY wWinMain(_In_ HINSTANCE instance, _In_opt_ HINSTANCE prev,
                      _In_ wchar_t *command_line, _In_ int show_command) {
  // 單一執行個體：已有視窗時切至前景並退出（後續 tapcode:// 沿用同一機制轉交網址）。
  // 不對隱藏中的既有視窗強制 SW_SHOW，避免首幀尚未繪製完前提早露出空白視窗。
  HandleGuard instance_mutex{
      ::CreateMutexW(nullptr, FALSE, kSingleInstanceMutexName)};
  if (instance_mutex.handle != nullptr &&
      ::GetLastError() == ERROR_ALREADY_EXISTS) {
    HWND existing = ::FindWindowW(Win32Window::kWindowClassName, nullptr);
    if (existing != nullptr) {
      if (::IsIconic(existing)) {
        ::ShowWindow(existing, SW_RESTORE);
      }
      HWND target = ::GetLastActivePopup(existing);
      ::SetForegroundWindow(target != nullptr ? target : existing);
    }
    return EXIT_SUCCESS;
  }

  // Attach to console when present (e.g., 'flutter run') or create a
  // new console when running with a debugger.
  if (!::AttachConsole(ATTACH_PARENT_PROCESS) && ::IsDebuggerPresent()) {
    CreateAndAttachConsole();
  }

  // Initialize COM, so that it is available for use in the library and/or
  // plugins. 用 OleInitialize（同樣是單執行緒公寓）：把檔案拖進會話畫面要 OLE 的拖放（flutter_window.cpp 的
  // RegisterDragDrop）。
  ::OleInitialize(nullptr);

  flutter::DartProject project(L"data");

  std::vector<std::string> command_line_arguments =
      GetCommandLineArguments();

  project.set_dart_entrypoint_arguments(std::move(command_line_arguments));

  FlutterWindow window(project);
  Win32Window::Point origin(10, 10);
  Win32Window::Size size(kDefaultWindowWidth, kDefaultWindowHeight);
  if (!window.Create(kWindowTitle, origin, size)) {
    ::OleUninitialize();
    return EXIT_FAILURE;
  }
  window.SetQuitOnClose(true);

  ::MSG msg;
  while (::GetMessage(&msg, nullptr, 0, 0)) {
    ::TranslateMessage(&msg);
    ::DispatchMessage(&msg);
  }

  ::OleUninitialize();
  return EXIT_SUCCESS;
}

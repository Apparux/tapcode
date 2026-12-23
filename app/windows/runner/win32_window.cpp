#include "win32_window.h"

#include <dwmapi.h>
#include <flutter_windows.h>

#include "resource.h"

namespace {

/// Window attribute that enables dark mode window decorations.
///
/// Redefined in case the developer's machine has a Windows SDK older than
/// version 10.0.22000.0.
/// See: https://docs.microsoft.com/windows/win32/api/dwmapi/ne-dwmapi-dwmwindowattribute
#ifndef DWMWA_USE_IMMERSIVE_DARK_MODE
#define DWMWA_USE_IMMERSIVE_DARK_MODE 20
#endif

#ifndef DWMWA_CAPTION_COLOR
#define DWMWA_CAPTION_COLOR 35
#endif

constexpr DWORD kDwmwaUseImmersiveDarkModeBefore20H1 = 19;

// 最小內容區尺寸（邏輯像素，對齊 macOS MainFlutterWindow.swift 的 720×520）。
constexpr int kMinWindowWidth = 720;
constexpr int kMinWindowHeight = 520;

// 保存上次視窗位置與大小的目前使用者登錄檔路徑。
constexpr const wchar_t kWindowStateRegKey[] =
    L"Software\\Tap-Code\\Client";
constexpr const wchar_t kWindowPlacementRegValue[] = L"WindowPlacement";

/// Registry key for app theme preference.
///
/// A value of 0 indicates apps should use dark mode. A non-zero or missing
/// value indicates apps should use light mode.
constexpr const wchar_t kGetPreferredBrightnessRegKey[] =
  L"Software\\Microsoft\\Windows\\CurrentVersion\\Themes\\Personalize";
constexpr const wchar_t kGetPreferredBrightnessRegValue[] = L"AppsUseLightTheme";

// The number of Win32Window objects that currently exist.
static int g_active_window_count = 0;

using EnableNonClientDpiScaling = BOOL __stdcall(HWND hwnd);
using AdjustWindowRectExForDpiFn = BOOL __stdcall(LPRECT rect,
                                                  DWORD style,
                                                  BOOL has_menu,
                                                  DWORD ex_style,
                                                  UINT dpi);

// Scale helper to convert logical scaler values to physical using passed in
// scale factor
int Scale(int source, double scale_factor) {
  return static_cast<int>(source * scale_factor);
}

// 依目前螢幕 DPI 將邏輯內容區尺寸換算成含標題列與邊框的外框實體像素，
// 與 macOS MainFlutterWindow.swift 的 setContentSize / contentMinSize 一致。
void AdjustClientSizeForDpi(int logical_w, int logical_h, DWORD style,
                            DWORD ex_style, UINT dpi, int* out_w, int* out_h) {
  const double scale_factor = dpi / 96.0;
  RECT rect{0, 0, Scale(logical_w, scale_factor),
            Scale(logical_h, scale_factor)};
  HMODULE user32 = ::GetModuleHandleW(L"User32.dll");
  auto adjust_for_dpi =
      user32 != nullptr
          ? reinterpret_cast<AdjustWindowRectExForDpiFn*>(
                ::GetProcAddress(user32, "AdjustWindowRectExForDpi"))
          : nullptr;
  if (adjust_for_dpi != nullptr) {
    adjust_for_dpi(&rect, style, FALSE, ex_style, dpi);
  } else {
    ::AdjustWindowRectEx(&rect, style, FALSE, ex_style);
  }
  *out_w = rect.right - rect.left;
  *out_h = rect.bottom - rect.top;
}

// Dynamically loads the |EnableNonClientDpiScaling| from the User32 module.
// This API is only needed for PerMonitor V1 awareness mode.
void EnableFullDpiSupportIfAvailable(HWND hwnd) {
  HMODULE user32_module = LoadLibraryA("User32.dll");
  if (!user32_module) {
    return;
  }
  auto enable_non_client_dpi_scaling =
      reinterpret_cast<EnableNonClientDpiScaling*>(
          GetProcAddress(user32_module, "EnableNonClientDpiScaling"));
  if (enable_non_client_dpi_scaling != nullptr) {
    enable_non_client_dpi_scaling(hwnd);
  }
  FreeLibrary(user32_module);
}

}  // namespace

// Manages the Win32Window's window class registration.
class WindowClassRegistrar {
 public:
  ~WindowClassRegistrar() = default;

  // Returns the singleton registrar instance.
  static WindowClassRegistrar* GetInstance() {
    if (!instance_) {
      instance_ = new WindowClassRegistrar();
    }
    return instance_;
  }

  // Returns the name of the window class, registering the class if it hasn't
  // previously been registered.
  const wchar_t* GetWindowClass();

  // Unregisters the window class. Should only be called if there are no
  // instances of the window.
  void UnregisterWindowClass();

 private:
  WindowClassRegistrar() = default;

  static WindowClassRegistrar* instance_;

  bool class_registered_ = false;
};

WindowClassRegistrar* WindowClassRegistrar::instance_ = nullptr;

const wchar_t* WindowClassRegistrar::GetWindowClass() {
  if (!class_registered_) {
    WNDCLASS window_class{};
    window_class.hCursor = LoadCursor(nullptr, IDC_ARROW);
    window_class.lpszClassName = Win32Window::kWindowClassName;
    window_class.style = CS_HREDRAW | CS_VREDRAW;
    window_class.cbClsExtra = 0;
    window_class.cbWndExtra = 0;
    window_class.hInstance = GetModuleHandle(nullptr);
    window_class.hIcon =
        LoadIcon(window_class.hInstance, MAKEINTRESOURCE(IDI_APP_ICON));
    window_class.hbrBackground = 0;
    window_class.lpszMenuName = nullptr;
    window_class.lpfnWndProc = Win32Window::WndProc;
    RegisterClass(&window_class);
    class_registered_ = true;
  }
  return Win32Window::kWindowClassName;
}

void WindowClassRegistrar::UnregisterWindowClass() {
  UnregisterClass(Win32Window::kWindowClassName, nullptr);
  class_registered_ = false;
}

Win32Window::Win32Window() {
  ++g_active_window_count;
}

Win32Window::~Win32Window() {
  --g_active_window_count;
  Destroy();
}

bool Win32Window::Create(const std::wstring& title,
                         const Point& origin,
                         const Size& size) {
  Destroy();

  const wchar_t* window_class =
      WindowClassRegistrar::GetInstance()->GetWindowClass();

  WINDOWPLACEMENT saved_placement{};
  const bool has_saved = LoadPlacement(&saved_placement);
  initial_show_cmd_ =
      (has_saved && saved_placement.showCmd == SW_SHOWMAXIMIZED)
          ? SW_SHOWMAXIMIZED
          : SW_SHOWNORMAL;

  HMONITOR monitor =
      ::MonitorFromPoint(POINT{0, 0}, MONITOR_DEFAULTTOPRIMARY);
  UINT dpi = FlutterDesktopGetDpiForMonitor(monitor);
  double scale_factor = dpi / 96.0;

  constexpr DWORD kWindowStyle = WS_OVERLAPPEDWINDOW;
  int window_w = 0;
  int window_h = 0;
  AdjustClientSizeForDpi(static_cast<int>(size.width),
                         static_cast<int>(size.height), kWindowStyle, 0, dpi,
                         &window_w, &window_h);
  int window_x = 0;
  int window_y = 0;

  // 首次開啟置中於主螢幕工作區，並避免超過較小螢幕的可用範圍。
  MONITORINFO mi{};
  mi.cbSize = sizeof(MONITORINFO);
  if (::GetMonitorInfoW(monitor, &mi)) {
    const int work_w = mi.rcWork.right - mi.rcWork.left;
    const int work_h = mi.rcWork.bottom - mi.rcWork.top;
    if (window_w > work_w) window_w = work_w;
    if (window_h > work_h) window_h = work_h;
    window_x = mi.rcWork.left + (work_w - window_w) / 2;
    window_y = mi.rcWork.top + (work_h - window_h) / 2;
  } else {
    window_x = Scale(static_cast<int>(origin.x), scale_factor);
    window_y = Scale(static_cast<int>(origin.y), scale_factor);
  }

  HWND window = CreateWindow(
      window_class, title.c_str(), kWindowStyle,
      window_x, window_y, window_w, window_h,
      nullptr, nullptr, GetModuleHandle(nullptr), this);

  if (!window) {
    return false;
  }

  if (has_saved) {
    WINDOWPLACEMENT hidden_placement = saved_placement;
    hidden_placement.showCmd = SW_HIDE;
    ::SetWindowPlacement(window, &hidden_placement);
    // 視窗先依主螢幕 DPI 建立，移至縮放比例不同的副螢幕時，第一次 SetWindowPlacement
    // 會觸發 WM_DPICHANGED 並以建議矩形把原本已是實體像素的大小再縮放一次；
    // 若移過去後螢幕 DPI 改變，再套用一次記下的位置與大小以保持原尺寸。
    HMONITOR restored_monitor =
        ::MonitorFromWindow(window, MONITOR_DEFAULTTONEAREST);
    UINT restored_dpi = FlutterDesktopGetDpiForMonitor(restored_monitor);
    if (restored_dpi != dpi) {
      ::SetWindowPlacement(window, &hidden_placement);
    }
  }

  UpdateTheme(window);

  return OnCreate();
}

bool Win32Window::Show() {
  return ShowWindow(window_handle_, initial_show_cmd_) != FALSE;
}

// static
LRESULT CALLBACK Win32Window::WndProc(HWND const window,
                                      UINT const message,
                                      WPARAM const wparam,
                                      LPARAM const lparam) noexcept {
  if (message == WM_NCCREATE) {
    auto window_struct = reinterpret_cast<CREATESTRUCT*>(lparam);
    SetWindowLongPtr(window, GWLP_USERDATA,
                     reinterpret_cast<LONG_PTR>(window_struct->lpCreateParams));

    auto that = static_cast<Win32Window*>(window_struct->lpCreateParams);
    EnableFullDpiSupportIfAvailable(window);
    that->window_handle_ = window;
  } else if (Win32Window* that = GetThisFromHandle(window)) {
    return that->MessageHandler(window, message, wparam, lparam);
  }

  return DefWindowProc(window, message, wparam, lparam);
}

LRESULT
Win32Window::MessageHandler(HWND hwnd,
                            UINT const message,
                            WPARAM const wparam,
                            LPARAM const lparam) noexcept {
  switch (message) {
    case WM_CLOSE:
      SavePlacement();
      return DefWindowProc(window_handle_, message, wparam, lparam);

    case WM_QUERYENDSESSION:
      // 系統登出或關機前先記下視窗位置，避免程序被直接終止時漏存。
      SavePlacement();
      return DefWindowProc(window_handle_, message, wparam, lparam);

    case WM_ENDSESSION:
      if (wparam != FALSE) {
        SavePlacement();
      }
      return DefWindowProc(window_handle_, message, wparam, lparam);

    case WM_GETMINMAXINFO: {
      auto* info = reinterpret_cast<MINMAXINFO*>(lparam);
      HMONITOR monitor =
          ::MonitorFromWindow(hwnd, MONITOR_DEFAULTTONEAREST);
      UINT dpi = FlutterDesktopGetDpiForMonitor(monitor);
      const DWORD style =
          static_cast<DWORD>(::GetWindowLongPtrW(hwnd, GWL_STYLE));
      const DWORD ex_style =
          static_cast<DWORD>(::GetWindowLongPtrW(hwnd, GWL_EXSTYLE));
      int min_w = 0;
      int min_h = 0;
      AdjustClientSizeForDpi(kMinWindowWidth, kMinWindowHeight,
                             style != 0 ? style : WS_OVERLAPPEDWINDOW, ex_style,
                             dpi, &min_w, &min_h);
      info->ptMinTrackSize.x = min_w;
      info->ptMinTrackSize.y = min_h;
      return 0;
    }

    case WM_DESTROY:
      window_handle_ = nullptr;
      Destroy();
      if (quit_on_close_) {
        PostQuitMessage(0);
      }
      return 0;

    case WM_DPICHANGED: {
      auto newRectSize = reinterpret_cast<RECT*>(lparam);
      LONG newWidth = newRectSize->right - newRectSize->left;
      LONG newHeight = newRectSize->bottom - newRectSize->top;

      SetWindowPos(hwnd, nullptr, newRectSize->left, newRectSize->top, newWidth,
                   newHeight, SWP_NOZORDER | SWP_NOACTIVATE);

      return 0;
    }
    case WM_SIZE: {
      RECT rect = GetClientArea();
      if (child_content_ != nullptr) {
        // Size and position the child window.
        MoveWindow(child_content_, rect.left, rect.top, rect.right - rect.left,
                   rect.bottom - rect.top, TRUE);
      }
      return 0;
    }

    case WM_ACTIVATE:
      if (child_content_ != nullptr) {
        SetFocus(child_content_);
      }
      return 0;

    case WM_DWMCOLORIZATIONCOLORCHANGED:
      if (!has_explicit_appearance_) {
        UpdateTheme(hwnd);
      }
      return 0;
  }

  return DefWindowProc(window_handle_, message, wparam, lparam);
}

void Win32Window::Destroy() {
  OnDestroy();

  if (window_handle_) {
    DestroyWindow(window_handle_);
    window_handle_ = nullptr;
  }
  if (g_active_window_count == 0) {
    WindowClassRegistrar::GetInstance()->UnregisterWindowClass();
  }
}

Win32Window* Win32Window::GetThisFromHandle(HWND const window) noexcept {
  return reinterpret_cast<Win32Window*>(
      GetWindowLongPtr(window, GWLP_USERDATA));
}

void Win32Window::SetChildContent(HWND content) {
  child_content_ = content;
  SetParent(content, window_handle_);
  RECT frame = GetClientArea();

  MoveWindow(content, frame.left, frame.top, frame.right - frame.left,
             frame.bottom - frame.top, true);

  SetFocus(child_content_);
}

RECT Win32Window::GetClientArea() {
  RECT frame;
  GetClientRect(window_handle_, &frame);
  return frame;
}

HWND Win32Window::GetHandle() {
  return window_handle_;
}

void Win32Window::SetQuitOnClose(bool quit_on_close) {
  quit_on_close_ = quit_on_close;
}

bool Win32Window::OnCreate() {
  // No-op; provided for subclasses.
  return true;
}

void Win32Window::OnDestroy() {
  // No-op; provided for subclasses.
}

void Win32Window::ApplyAppearance(bool dark, bool has_color, uint32_t argb) {
  has_explicit_appearance_ = true;
  if (window_handle_ == nullptr) {
    return;
  }
  BOOL enable_dark_mode = dark ? TRUE : FALSE;
  if (FAILED(::DwmSetWindowAttribute(
          window_handle_, DWMWA_USE_IMMERSIVE_DARK_MODE, &enable_dark_mode,
          sizeof(enable_dark_mode)))) {
    ::DwmSetWindowAttribute(window_handle_,
                            kDwmwaUseImmersiveDarkModeBefore20H1,
                            &enable_dark_mode, sizeof(enable_dark_mode));
  }
  if (has_color) {
    const BYTE r = static_cast<BYTE>((argb >> 16) & 0xFF);
    const BYTE g = static_cast<BYTE>((argb >> 8) & 0xFF);
    const BYTE b = static_cast<BYTE>(argb & 0xFF);
    const COLORREF caption_color = RGB(r, g, b);
    ::DwmSetWindowAttribute(window_handle_, DWMWA_CAPTION_COLOR,
                            &caption_color, sizeof(caption_color));
  }
}

bool Win32Window::LoadPlacement(WINDOWPLACEMENT* out) const {
  WINDOWPLACEMENT placement{};
  DWORD size = sizeof(WINDOWPLACEMENT);
  LSTATUS result = ::RegGetValueW(
      HKEY_CURRENT_USER, kWindowStateRegKey, kWindowPlacementRegValue,
      RRF_RT_REG_BINARY, nullptr, &placement, &size);
  if (result != ERROR_SUCCESS || size != sizeof(WINDOWPLACEMENT) ||
      placement.length != sizeof(WINDOWPLACEMENT)) {
    return false;
  }
  const LONG width =
      placement.rcNormalPosition.right - placement.rcNormalPosition.left;
  const LONG height =
      placement.rcNormalPosition.bottom - placement.rcNormalPosition.top;
  if (width <= 0 || height <= 0) {
    return false;
  }
  // 外接螢幕移除後若上次座標不在任何可用螢幕上，退回預設置中。
  if (::MonitorFromRect(&placement.rcNormalPosition, MONITOR_DEFAULTTONULL) ==
      nullptr) {
    return false;
  }
  if (placement.showCmd == SW_SHOWMINIMIZED ||
      placement.showCmd == SW_MINIMIZE || placement.showCmd == SW_HIDE) {
    placement.showCmd = SW_SHOWNORMAL;
  }
  *out = placement;
  return true;
}

void Win32Window::SavePlacement() const {
  if (window_handle_ == nullptr) {
    return;
  }
  WINDOWPLACEMENT placement{};
  placement.length = sizeof(WINDOWPLACEMENT);
  if (!::GetWindowPlacement(window_handle_, &placement)) {
    return;
  }
  // 最小化狀態下關閉時，下次啟動還原為一般或最大化，避免一開就縮進工作列。
  if (placement.showCmd == SW_SHOWMINIMIZED ||
      placement.showCmd == SW_MINIMIZE) {
    placement.showCmd = (placement.flags & WPF_RESTORETOMAXIMIZED) != 0
                            ? SW_SHOWMAXIMIZED
                            : SW_SHOWNORMAL;
  }
  HKEY key = nullptr;
  if (::RegCreateKeyExW(HKEY_CURRENT_USER, kWindowStateRegKey, 0, nullptr, 0,
                        KEY_WRITE, nullptr, &key, nullptr) == ERROR_SUCCESS) {
    ::RegSetValueExW(key, kWindowPlacementRegValue, 0, REG_BINARY,
                     reinterpret_cast<const BYTE*>(&placement),
                     sizeof(WINDOWPLACEMENT));
    ::RegCloseKey(key);
  }
}

void Win32Window::UpdateTheme(HWND const window) {
  DWORD light_mode;
  DWORD light_mode_size = sizeof(light_mode);
  LSTATUS result = RegGetValue(HKEY_CURRENT_USER, kGetPreferredBrightnessRegKey,
                               kGetPreferredBrightnessRegValue,
                               RRF_RT_REG_DWORD, nullptr, &light_mode,
                               &light_mode_size);

  if (result == ERROR_SUCCESS) {
    BOOL enable_dark_mode = light_mode == 0;
    if (FAILED(DwmSetWindowAttribute(window, DWMWA_USE_IMMERSIVE_DARK_MODE,
                                     &enable_dark_mode,
                                     sizeof(enable_dark_mode)))) {
      DwmSetWindowAttribute(window, kDwmwaUseImmersiveDarkModeBefore20H1,
                            &enable_dark_mode, sizeof(enable_dark_mode));
    }
  }
}

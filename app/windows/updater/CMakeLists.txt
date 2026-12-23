cmake_minimum_required(VERSION 3.14)
project(tap_code_updater LANGUAGES CXX)

# 更新助手：主程式退出後以靜默模式執行已校驗的安裝檔（見 update_core.h）。
# 靜態連結 C 執行階段（/MT）：從更新快取目錄執行時，旁邊沒有 vcruntime140.dll 這類 DLL。
add_executable(tap_code_updater WIN32
  "updater_main.cpp"
  "update_core.cpp"
  "updater.rc"
  "updater.exe.manifest"
)
set_target_properties(tap_code_updater PROPERTIES
  OUTPUT_NAME "tap-code-updater"
  MSVC_RUNTIME_LIBRARY "MultiThreaded$<$<CONFIG:Debug>:Debug>"
)
apply_standard_settings(tap_code_updater)
target_compile_options(tap_code_updater PRIVATE /utf-8)
target_compile_definitions(tap_code_updater PRIVATE "NOMINMAX")
target_compile_definitions(tap_code_updater PRIVATE "FLUTTER_VERSION=\"${FLUTTER_VERSION}\"")
target_compile_definitions(tap_code_updater PRIVATE "FLUTTER_VERSION_MAJOR=${FLUTTER_VERSION_MAJOR}")
target_compile_definitions(tap_code_updater PRIVATE "FLUTTER_VERSION_MINOR=${FLUTTER_VERSION_MINOR}")
target_compile_definitions(tap_code_updater PRIVATE "FLUTTER_VERSION_PATCH=${FLUTTER_VERSION_PATCH}")
target_compile_definitions(tap_code_updater PRIVATE "FLUTTER_VERSION_BUILD=${FLUTTER_VERSION_BUILD}")
target_link_libraries(tap_code_updater PRIVATE
  "advapi32.lib" "bcrypt.lib" "ole32.lib" "shell32.lib" "version.lib")
# 權限宣告只來自 updater.exe.manifest，不讓連結器再產生一份。
target_link_options(tap_code_updater PRIVATE "/MANIFESTUAC:NO")

# 从源码构建 Tap-Code

本文说明如何从公开源码仓库构建 Tap-Code 执行内核（`server/`）、共用标注脚本（`bridge/`）、默认插件（`plugins/`）以及各平台 Flutter 客户端（`app/`）。所有步骤均在普通本机环境可执行，不依赖私有构建服务或外部签名密钥。

## 环境要求

| 组件 | 所需工具与版本 |
| --- | --- |
| 共用标注脚本与默认插件 | Node.js 22 或更新版本、npm |
| 执行内核（Rust 后端） | Rust stable（最低版本见 `server/Cargo.toml` 的 `rust-version`，当前为 1.88+）、对应平台的 C/C++ 编译工具链 |
| Flutter 客户端（全平台） | Flutter 与随附 Dart，精确版本见 `app/sdk-version.env`（构建脚本通过 `app/check-sdk.sh` 核对版本） |
| 网页版优化与辅助脚本 | Python 3（完整网页版构建需要 Python 3 压缩模块） |
| macOS 与 iOS 客户端 | 运行 macOS 的 Apple Silicon 电脑与 Xcode |
| Android 客户端 | JDK 17、Android SDK（包含 `platform-tools`、对应 API 级别平台、`build-tools`、`ndk` 与 `cmake`） |
| Windows 客户端与执行内核 | Windows 10/11（x64）、Visual Studio C++ 桌面开发工具链；生成 Windows 安装程序另需 Inno Setup |

## 1. 构建共用标注脚本与默认插件

在仓库根目录安装 Node 依赖并构建插件与预览标注脚本：

```bash
npm ci
npm run build
```

该命令依次执行：

- `npm run build:plugins`（运行 `node scripts/build-plugins.mjs` 构建默认插件产物）；
- `npm run build:bridge`（编译并打包 `bridge/dist/` 标注脚本）。

运行 TypeScript 单元测试与扩展校验：

```bash
npm test
node scripts/ext-check.mjs
```

## 2. 构建执行内核（Rust）

在仓库根目录执行：

```bash
# 开发构建
cargo build --manifest-path server/Cargo.toml

# 发布构建
cargo build --release --manifest-path server/Cargo.toml
```

运行后端测试：

```bash
cargo test --manifest-path server/Cargo.toml
```

如需在非目标平台做基础编译检查（仅检查平台层编译，不代替实机运行）：

```bash
# 检查 macOS 目标编译（需先执行 rustup target add aarch64-apple-darwin）
bash scripts/check-macos.sh

# 检查 Windows 目标编译（需先安装对应 Rust target）
bash scripts/check-windows.sh
```

## 3. 构建 Flutter 网页版

确保 `flutter` 版本与 `app/sdk-version.env` 一致（可通过环境变量 `FLUTTER_BIN` 指定对应 SDK 路径）：

```bash
cd app
flutter pub get
flutter analyze
cd ..

# 完整构建（含字型抽离、内容哈希与 Brotli/Gzip 预压缩，产出 app/build/web）
bash app/build-web.sh
```

本地开发调试或快速预览可使用 `--fast` 模式，跳过预压缩与字型优化以缩短构建时间：

```bash
bash app/build-web.sh --fast
```

> 说明：`--fast` 模式的产物带有 `app/build/web/.preview-only` 标记，仅用于本地开发与预览，部署脚本与打包流程会拒绝使用该产物。

## 4. 本地运行与调试

完成上述步骤后，可直接在本地创建临时访问凭据并启动执行内核：

```bash
cargo run --manifest-path server/Cargo.toml -- token create --label '本地开发'
cargo run --manifest-path server/Cargo.toml -- serve \
  --app-dir app/build/web \
  --bridge-dir bridge/dist
```

启动后在浏览器访问 `http://127.0.0.1:3001`，输入刚创建的访问凭据即可登录。

如需使用 Flutter 热重载调试界面，可保持执行内核运行，另开终端启动调试客户端，并在登录页填写执行内核地址：

```bash
cd app
# 网页调试
flutter run -d chrome --web-hostname 127.0.0.1 --web-port 5173

# macOS 桌面调试
flutter run -d macos
```

## 5. 构建各平台原生客户端

各原生构建脚本均先通过 `app/check-sdk.sh` 核对 Flutter 版本，并支持通过环境变量 `TAP_CODE_CLIENT_VERSION`、`TAP_CODE_REPO` 自定义对外显示版本与更新仓库地址。

### macOS（Apple Silicon，DMG）

在装有 Xcode 的 Apple Silicon Mac 上执行。建议先运行一次完整版 `bash app/build-web.sh` 以生成内嵌网页资源（或通过 `TAP_CODE_WEB_BUNDLE_DIR` 指定已构建好的网页资源目录）：

```bash
bash app/build-web.sh
bash app/build-macos.sh ./Tap-Code-macos-unsigned.dmg
```

脚本会构建 `Tap Code.app`（仅 `arm64`、临时签名、不使用 App 沙盒以便管理本机服务）、编译随附的更新助手，并经 `hdiutil` 打包为 UDZO 压缩 DMG。

### iOS（未签名 IPA）

在装有 Xcode 的 Mac 上执行：

```bash
bash app/build-ipa.sh ./Tap-Code-ios-unsigned.ipa
```

产出的 IPA 未经过证书签名，需使用自有 Apple 开发者证书或签名工具（如 SideStore／AltStore／Xcode）重新签名后方可安装至真机。也可直接在 Xcode 中打开 `app/ios/Runner.xcworkspace` 配置自己的签名团队并运行。

### Android（arm64-v8a，APK）

配置 `JAVA_HOME`（JDK 17）与 `ANDROID_HOME`（Android SDK）后执行：

```bash
JAVA_HOME=/path/to/jdk-17 ANDROID_HOME=/path/to/android-sdk \
  bash app/build-apk.sh ./Tap-Code-android-arm64.apk
```

- 未提供正式签名密钥环境变量时，脚本会使用本机 debug 密钥签名；使用不同密钥签名的 APK 无法覆盖安装官方发布版。
- 如需使用自有发布密钥签名，请设置 `TAP_ANDROID_KEYSTORE`、`TAP_ANDROID_KEYSTORE_PASSWORD`、`TAP_ANDROID_KEY_ALIAS`，并将自签名证书的 SHA-256 指纹路径传入 `TAP_ANDROID_CERT_FILE`。

### Windows（x64 桌面版）

在装有 Visual Studio C++ 工具链与对应版本 Flutter 的 Windows 主机上执行：

```powershell
cd app
flutter pub get
flutter build windows --release
```

构建产物位于 `app\build\windows\x64\runner\Release\`。如需同时打包为单用户安装的 `.exe` 安装程序，可参考 `app/windows/installer/inno.sh` 与 `app/windows/installer/tap-code.iss`，下载并调用 Inno Setup 编译安装程序。

## 6. 常用测试命令

```bash
# TypeScript（标注脚本、插件与主题校验）
npm test
node scripts/ext-check.mjs

# Rust 后端测试
cargo test --manifest-path server/Cargo.toml

# Flutter 静态分析与单元测试
cd app
flutter analyze
flutter test
```

> 说明：根目录 `package.json` 中的 `test:deploy`、`test:release` 与 `test:public-source` 为维护者在内部仓库使用的发布与运维校验脚本，公开源码仓库不包含对应的内部测试脚本，贡献者无需运行这些命令。

## 7. 从源码安装 Linux 服务

在 Linux 上完成本机构建后，如需按标准服务布局安装为当前用户或系统服务，可直接运行仓库内的部署脚本：

```bash
bash scripts/tap-code.sh install
```

部署布局、权限边界、反向代理与日常维护命令见 [部署说明](deployment.md)。

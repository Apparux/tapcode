// 本機維運：macOS 走平台通道（macos/Runner/LocalService.swift），Windows 由 Dart 直接呼叫部署腳本
// （local_service_windows.dart）；不使用目前工作區的伺服器連線。兩邊回傳同一套狀態欄位。
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';

import '../logic/local_service_windows.dart';
import 'local_service_windows_none.dart' if (dart.library.io) 'local_service_windows.dart' as windows;

enum LocalServiceAction { status, install, update, start, restart, stop, uninstall, login, migrate, configureListen }

class LocalServiceStatus {
  const LocalServiceStatus({
    required this.installed,
    required this.running,
    required this.version,
    required this.address,
    required this.canInstall,
    this.lanAddresses = const [],
    this.lanInterfaces = const {},
    this.addressAvailable,
    this.credential,
    this.serviceMode = 'none',
    this.canMigrate = false,
    this.managedUninstall,
    this.note,
  });

  final bool installed;
  final bool running;
  final String version;
  final String address;
  final bool canInstall;

  /// 本機已啟用網卡上的私有 IPv4 位址清單（供「允许局域网浏览器访问」挑選監聽網卡與生成手機訪問網址）。
  final List<String> lanAddresses;

  /// 本機私有 IPv4 位址對應的網路介面名稱（例如 `{'192.168.1.20': 'en0'}`）。
  final Map<String, String> lanInterfaces;

  /// 原生助手以 `bind` 實測設定的監聽位址目前能否在本機綁定（`false` 為 `EADDRNOTAVAIL` 網卡失效；未提供時為 null）。
  final bool? addressAvailable;
  final String? credential;
  final String serviceMode;
  final bool canMigrate;

  /// 部署工具是否使用新卸載引擎（會移除部署設定並支援非互動確認參數）；未安裝或無法判斷時為 null。
  final bool? managedUninstall;

  /// 更新、遷移時部署腳本遷移到系統服務、移除旧版托管应用的結果（含「登录时打开」要自己到系統設定移除的提醒；寫法見
  /// lib/logic/local_service.dart 的 retireNoteText）。沒有遷移時沒有。
  final String? note;

  factory LocalServiceStatus.fromMap(Map<String, Object?> result) => LocalServiceStatus(
    installed: result['installed'] == true,
    running: result['running'] == true,
    version: result['version'] as String? ?? '',
    address: result['address'] as String? ?? '',
    canInstall: result['canInstall'] == true,
    lanAddresses: switch (result['lanAddresses']) {
      final List<Object?> list => [
        for (final item in list)
          if (item is String && item.trim().isNotEmpty) item.trim(),
      ],
      _ => const [],
    },
    lanInterfaces: switch (result['lanInterfaces']) {
      final Map<Object?, Object?> map => {
        for (final entry in map.entries)
          if (entry.key is String &&
              (entry.key as String).trim().isNotEmpty &&
              entry.value is String &&
              (entry.value as String).trim().isNotEmpty)
            (entry.key as String).trim(): (entry.value as String).trim(),
      },
      _ => const {},
    },
    addressAvailable: result['addressAvailable'] is bool ? result['addressAvailable']! as bool : null,
    serviceMode: result['serviceMode'] as String? ?? 'none',
    canMigrate: result['canMigrate'] == true,
    managedUninstall: result['managedUninstall'] is bool ? result['managedUninstall']! as bool : null,
    credential: result['credential'] as String?,
    note: result['note'] as String?,
  );
}

/// 哪些平台的用戶端能管理本機執行內核：Mac 與 Windows 桌面版（網頁、iOS、Android 不能）。
bool localServiceSupported({required bool web, required TargetPlatform platform}) =>
    !web && (platform == TargetPlatform.macOS || platform == TargetPlatform.windows);

/// 「设置 → 执行内核」管理目標清單裡本機那一項的說明（「此 Mac」「此电脑」）。
String localServiceHostLabel(TargetPlatform platform) => platform == TargetPlatform.windows ? '此电脑' : '此 Mac';

/// 登錄頁「本机执行内核」一項的說明。
String localServiceLoginMeta(TargetPlatform platform) =>
    platform == TargetPlatform.windows ? '在本机安装或管理执行内核' : '在此 Mac 安装或管理执行内核';

/// 安裝完成後是否直接連線：Windows 由用戶端自己建登入憑據，裝好就連；Mac 照舊由使用者點「连接本机执行内核」。
bool localServiceConnectsAfterInstall(TargetPlatform platform) => platform == TargetPlatform.windows;

/// 測試替換 Windows 的後端；null 時照目前平台建立。
@visibleForTesting
WindowsLocalBackend? debugWindowsLocalBackend;

class LocalService {
  const LocalService();

  static const _channel = MethodChannel('tap-code/local-service');
  static bool get supported => localServiceSupported(web: kIsWeb, platform: defaultTargetPlatform);
  static bool get _windows => !kIsWeb && defaultTargetPlatform == TargetPlatform.windows;

  /// 介面用的平台說法（測試以 debugDefaultTargetPlatformOverride 切換）。
  static bool get windowsHost => _windows;
  static String get hostLabel => localServiceHostLabel(defaultTargetPlatform);
  static String get loginMeta => localServiceLoginMeta(defaultTargetPlatform);
  static bool get connectsAfterInstall => !kIsWeb && localServiceConnectsAfterInstall(defaultTargetPlatform);

  /// 發佈建置時帶入的公開發版倉庫（app/build-*.sh 的 `--dart-define=TAP_CODE_REPO=…`）；沒有時由 install.ps1 用預設值。
  static const _releaseRepo = String.fromEnvironment('TAP_CODE_REPO');

  static WindowsLocalBackend? _windowsBackend;

  static WindowsLocalBackend get _windowsLocal =>
      debugWindowsLocalBackend ??
      (_windowsBackend ??= windows.createWindowsLocalBackend(
        releaseRepo: _releaseRepo,
        loginRecord: () async => '${(await getApplicationSupportDirectory()).path}\\local-service-login.json',
        name: _testInstance ?? windowsLocalInstance,
        testListen: _testListen,
      ));

  /// debug 建置可以改用測試實例（同 Mac 的 TAP_CODE_TEST_LOCAL_INSTANCE、TAP_CODE_TEST_LOCAL_PORT），不碰正式的 tap-code。
  static String? get _testInstance {
    if (!kDebugMode) return null;
    final name = windows.windowsTestEnvironment('TAP_CODE_TEST_LOCAL_INSTANCE');
    return name != null && windowsTestInstancePattern.hasMatch(name) ? name : null;
  }

  static String? get _testListen {
    if (_testInstance == null) return null;
    final port = int.tryParse(windows.windowsTestEnvironment('TAP_CODE_TEST_LOCAL_PORT') ?? '');
    return port != null && port >= 1024 && port <= 65535 ? '127.0.0.1:$port' : null;
  }

  static Future<void> prepareStorage() async {
    // 只有 Mac 要從舊的沙盒容器搬資料；Windows 沒有這一步。
    if (!kIsWeb && defaultTargetPlatform == TargetPlatform.macOS) {
      await _channel.invokeMethod<Object?>('prepareStorage');
    }
  }

  Future<LocalServiceStatus> run(
    LocalServiceAction action, {
    bool preview = false,
    String? channel,
    String? address,
    String? devRepo,
    String? devToken,
  }) async {
    final targetChannel = channel ?? (preview ? 'preview' : 'stable');
    final isPreview = targetChannel == 'preview';
    if (_windows || debugWindowsLocalBackend != null) {
      try {
        return LocalServiceStatus.fromMap(
          await _windowsLocal.run(
            action.name,
            preview: isPreview,
            channel: targetChannel,
            address: address,
            devRepo: devRepo,
            devToken: devToken,
          ),
        );
      } on WindowsLocalServiceFailure catch (error) {
        // 跟 Mac 的平台通道錯誤一樣交給面板（lib/pages/local_service.dart 照 PlatformException 顯示原因）。
        throw PlatformException(code: error.code, message: error.message);
      }
    }
    final arguments = switch (action) {
      LocalServiceAction.install => <String, Object?>{
        'preview': isPreview,
        if (targetChannel == 'dev') ...{
          'channel': 'dev',
          'devRepo': ?devRepo,
          if (devToken != null && devToken.isNotEmpty) 'devToken': devToken,
        },
      },
      LocalServiceAction.configureListen => <String, Object?>{'address': address ?? ''},
      _ => null,
    };
    final result = await _channel.invokeMapMethod<String, Object?>(action.name, arguments);
    if (result == null) throw const FormatException('未收到本机执行内核状态');
    return LocalServiceStatus.fromMap(result);
  }
}

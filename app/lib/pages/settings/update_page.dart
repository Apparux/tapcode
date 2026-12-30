// 「客户端」寫本次建置的版本與取得方式，不操作伺服器的更新；原生版另照目前伺服器的更新摘要（只讀）提示客户端的新版本。
// 「执行内核」使用所選主機的更新與重啟機制；部署包附帶的網頁客戶端與舊版託管應用各自列出版本。
import 'dart:async';

import 'package:cupertino_ui/cupertino_ui.dart' show CupertinoTextField;
import 'package:flutter/foundation.dart' show TargetPlatform, defaultTargetPlatform, visibleForTesting;
import 'package:flutter/gestures.dart' show TapGestureRecognizer;
import 'package:flutter/services.dart' show Clipboard, ClipboardData, TextCapitalization;
import 'package:material_ui/material_ui.dart' show SelectableText;
import 'package:flutter/widgets.dart';

import '../../api/address.dart' show isSameWebOrigin, webCoreOriginApi;
import '../../api/api.dart';
import '../../api/events.dart' show Link;
import '../../logic/backend_info.dart';
import '../../logic/compat.dart';
import '../../logic/github_client_releases.dart' show clientReleasePageUrl;
import '../../logic/release_notes_links.dart';
import '../../logic/settings_nav.dart' show agentLabel;
import '../../logic/servers.dart' show systemText;
import '../../logic/update.dart';
import '../../logic/web_update.dart';
import '../../platform/platform.dart' show isWebApp, pageUri;
import '../../platform/local_service.dart';
import '../../platform/open_url.dart';
import '../../platform/self_update.dart';
import '../../state/client_update.dart';
import '../../state/direct_client_updater.dart';
import '../../state/notice_feeds.dart'
    show UpdateFeed, nativeClientPlatform, ownClientBuild, ownClientVersion, ownClientVersionText, updateFeedOf;
import '../../state/prefs.dart';
import '../../state/self_update.dart';
import '../../state/servers.dart';
import '../../state/service_manager.dart';
import '../../state/web_update_feed.dart';
import '../../state/workspace.dart' show ServerSpace;
import '../../theme/theme.dart';
import '../../ui/context_menu.dart';
import '../../ui/controls.dart';
import '../../ui/cursor_blink.dart';
import '../../ui/form.dart' show UnderlineTabs, cssPx;
import '../../ui/icon.dart';
import '../../ui/key_focus.dart';
import '../../ui/metric_cards.dart' show MetricPill, MetricTone;
import '../../ui/sheet.dart';
import '../../ui/ui_scale.dart' show UiScale;
import '../local_service.dart';
import 'ios_update_card.dart';
import 'parts.dart';
import 'settings.dart';
import 'update_all_banner.dart';

/// 「确定重启」「确定换回」幾秒沒按就收回（要留時間讀完下面那句）。
const _confirmMs = 10000;

/// 測試覆寫 `ClientAboutPage` 與 `clientKind` 是否為網頁版；正式環境預設為 null（依 [isWebApp] 判斷）。
@visibleForTesting
bool? get debugClientAboutIsWeb => debugSelfUpdateIsWeb;
@visibleForTesting
set debugClientAboutIsWeb(bool? value) => debugSelfUpdateIsWeb = value;

/// 這個客戶端是哪一種：設定「客户端」那一頁的「类型」與第一層的摘要（網頁端寫「网页客户端」）。
String clientKind({bool? webAppOverride}) => (webAppOverride ?? debugSelfUpdateIsWeb ?? isWebApp)
    ? '网页客户端'
    : switch (defaultTargetPlatform) {
        TargetPlatform.macOS => 'macOS 客户端',
        TargetPlatform.iOS => 'iOS 客户端',
        TargetPlatform.android => 'Android 客户端',
        TargetPlatform.windows => 'Windows 客户端',
        _ => 'Tap Code',
      };

const _defaultReleaseRepo = publicReleaseRepo;
const _definedReleaseRepo = String.fromEnvironment('TAP_CODE_REPO');
String get _releasesPageUrl =>
    'https://github.com/${_definedReleaseRepo.isEmpty ? _defaultReleaseRepo : _definedReleaseRepo}/releases';

/// 在未登入（LoginPage）、伺服器離線或版本不相容阻斷頁獨立開啟「客户端更新」面板（電腦為對話框，手機為右側推入頁）。
Future<void> showStandaloneClientUpdateSheet(
  BuildContext context, {
  Prefs? prefs,
  Servers? servers,
  SelfUpdateController? selfUpdateController,
  bool? hasRunningSessionsOverride,
}) => showSheet<void>(
  context,
  title: '客户端更新',
  width: 560,
  builder: (_) => SettingsScroll(
    child: ClientAboutPage(
      prefs: prefs,
      servers: servers,
      selfUpdateController: selfUpdateController,
      hasRunningSessionsOverride: hasRunningSessionsOverride,
      standalone: true,
    ),
  ),
);

/// 頂部「客户端更新」（原生四平台直連 GitHub）或「网页客户端更新」（Linux 獨立網頁端更新／桌面隨附網頁端說明）。
class ClientAboutPage extends StatelessWidget {
  const ClientAboutPage({
    super.key,
    this.webAppOverride,
    this.webUpdateFeed,
    this.webUpdateUnsupported,
    this.prefs,
    this.servers,
    this.selfUpdateController,
    this.hasRunningSessionsOverride,
    this.standalone = false,
    this.onOpenCoreUpdate,
  });

  /// 供測試覆寫是否為網頁版；正式環境預設為 null（依 [isWebApp] 判斷）。
  final bool? webAppOverride;

  /// 網頁版：提供這個頁面的執行內核的網頁端更新狀態（`UpdatePage` 照已驗證的同源端點取得的共用那一份）；
  /// 沒有時只顯示目前版本與說明。
  final WebUpdateFeed? webUpdateFeed;

  /// 網頁版：這個連線不能更新網頁端時的說明（例如經附近連接）；有說明時不讀狀態、直接顯示。
  final String? webUpdateUnsupported;

  /// 獨立開啟時（例如未登入的 `LoginPage`）傳入的本機偏好與伺服器儲存。
  final Prefs? prefs;
  final Servers? servers;

  /// 供測試注入自更新狀態控制器；正式環境預設為 null（使用 [SelfUpdateController.instance]）。
  final SelfUpdateController? selfUpdateController;

  /// 供測試覆寫目前是否有進行中的 CLI 會話；正式環境預設從 [SettingsScope] 推算。
  final bool? hasRunningSessionsOverride;

  /// 是否為獨立彈出的「客户端更新」面板（獨立面板不顯示「前往更新执行内核」跳轉）。
  final bool standalone;

  /// 在「版本与更新」頁內把管理目標換成那一台（伺服器 ID）並切到「执行内核」的回呼。
  final void Function(String serverId)? onOpenCoreUpdate;

  @override
  Widget build(BuildContext context) {
    final web = webAppOverride ?? debugSelfUpdateIsWeb ?? isWebApp;
    if (web) {
      return _WebClientUpdateSection(feed: webUpdateFeed, unsupported: webUpdateUnsupported, prefs: prefs);
    }
    return _NativeClientUpdateSection(
      prefs: prefs,
      servers: servers,
      selfUpdateController: selfUpdateController,
      hasRunningSessionsOverride: hasRunningSessionsOverride,
      standalone: standalone,
      onOpenCoreUpdate: onOpenCoreUpdate,
    );
  }
}

class _NativeClientUpdateSection extends StatefulWidget {
  const _NativeClientUpdateSection({
    this.prefs,
    this.servers,
    this.selfUpdateController,
    this.hasRunningSessionsOverride,
    this.standalone = false,
    this.onOpenCoreUpdate,
  });

  final Prefs? prefs;
  final Servers? servers;
  final SelfUpdateController? selfUpdateController;
  final bool? hasRunningSessionsOverride;
  final bool standalone;
  final void Function(String serverId)? onOpenCoreUpdate;

  @override
  State<_NativeClientUpdateSection> createState() => _NativeClientUpdateSectionState();
}

class _NativeClientUpdateSectionState extends State<_NativeClientUpdateSection> {
  final _fallbackPrefs = Prefs.memory();
  final _devRepo = TextEditingController();
  final _devToken = TextEditingController();

  var _confirmSwitch = false;
  var _checkingChannel = false;
  var _savingDev = false;
  var _editingDev = false;
  var _showDevToken = false;
  var _resolvingDownload = false;
  String? _optimisticChannel;
  String? _channelError;
  String? _devError;
  int? _lastSyncedBuild;
  int? _lastSyncedSize;
  String? _lastSyncedSha256;
  String? _lastSyncedSig;
  bool? _lastSyncedSwitch;

  Prefs _effectivePrefs(SettingsController? settings) =>
      widget.prefs ?? settings?.prefs ?? DirectClientUpdater.instance.prefs ?? _fallbackPrefs;

  Servers? _effectiveServers(SettingsController? settings) => widget.servers ?? settings?.servers;

  bool get _hasNativeSelfUpdate =>
      !(debugSelfUpdateIsWeb ?? isWebApp) &&
      (defaultTargetPlatform == TargetPlatform.macOS ||
          defaultTargetPlatform == TargetPlatform.windows ||
          defaultTargetPlatform == TargetPlatform.android);

  SelfUpdateController? get _selfUpdate =>
      _hasNativeSelfUpdate ? (widget.selfUpdateController ?? SelfUpdateController.instance) : null;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      _selfUpdate?.ensureSynced();
      _attachAndCheckIfStale();
    });
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final settings = SettingsScope.maybeOf(context);
    final prefs = _effectivePrefs(settings);
    final servers = _effectiveServers(settings);
    DirectClientUpdater.instance.attach(prefs: prefs, servers: servers);
    if (_devRepo.text.trim().isEmpty) {
      _devRepo.text = _suggestedDevRepo(prefs);
    }
  }

  /// 開發環境表單預先填的倉庫：先用存過的，沒有時用開發版建置內建的倉庫。
  String _suggestedDevRepo(Prefs prefs) =>
      prefs.clientDevRepo.isNotEmpty ? prefs.clientDevRepo : DirectClientUpdater.instance.devRepo;

  /// 展開開發環境表單（「维护配置」與缺設定時的提示按鈕共用）。
  void _openDevForm(Prefs prefs) => setState(() {
    if (_devRepo.text.trim().isEmpty) {
      _devRepo.text = _suggestedDevRepo(prefs);
    }
    _devError = null;
    _editingDev = true;
  });

  @override
  void dispose() {
    _devRepo.dispose();
    _devToken.dispose();
    super.dispose();
  }

  void _attachAndCheckIfStale() {
    final settings = SettingsScope.maybeOf(context);
    final prefs = _effectivePrefs(settings);
    final servers = _effectiveServers(settings);
    DirectClientUpdater.instance.attach(prefs: prefs, servers: servers);
    unawaited(DirectClientUpdater.instance.checkIfStale());
  }

  List<ServerCompatSummary> _knownServers(SettingsController? settings) => settings?.knownCompatServers ?? const [];

  bool _isLocalIncompatible(SettingsController? settings) {
    final info = settings?.localInfo;
    if (info == null) return false;
    return assessServerCompat(
      compat: info.compat,
      protocolVersion: info.protocolVersion,
      coreVersion: info.version,
      isWeb: false,
    ).isBlocked;
  }

  bool _hasRunningSessions(SettingsController? settings) {
    if (widget.hasRunningSessionsOverride case final override?) return override;
    if (settings == null) return false;
    return settings.workspace.spaces.any((space) => space.sessions.any((session) => session.running));
  }

  ClientRelease? _resolveActionableRelease(ClientOffer? offer) {
    if (offer == null) return null;
    if (offer.blockedByCurrentCore && offer.fallback != null) return offer.fallback;
    // 即使目標版本要求較新執行內核且無舊版回退，僅顯示相容提醒，絕不鎖死頻道切換與下載。
    return offer.release;
  }

  void _maybeSyncSelfUpdate(ClientRelease? actionable, {required bool allowChannelSwitch}) {
    final controller = _selfUpdate;
    if (controller == null) return;
    if (_lastSyncedBuild == actionable?.build &&
        _lastSyncedSize == actionable?.size &&
        _lastSyncedSha256 == actionable?.sha256Url &&
        _lastSyncedSig == actionable?.sigUrl &&
        _lastSyncedSwitch == allowChannelSwitch) {
      return;
    }
    _lastSyncedBuild = actionable?.build;
    _lastSyncedSize = actionable?.size;
    _lastSyncedSha256 = actionable?.sha256Url;
    _lastSyncedSig = actionable?.sigUrl;
    _lastSyncedSwitch = allowChannelSwitch;
    scheduleMicrotask(() {
      if (!mounted) return;
      unawaited(controller.sync(actionable, allowChannelSwitch: allowChannelSwitch));
    });
  }

  Future<void> _checkChannel(String channel) async {
    if (_checkingChannel) return;
    setState(() {
      _checkingChannel = true;
      _channelError = null;
    });
    try {
      await DirectClientUpdater.instance.checkChannel(channel, force: true);
    } catch (error) {
      if (mounted) {
        setState(() => _channelError = error is ApiError ? error.message : '检查客户端更新失败');
      }
    } finally {
      if (mounted) {
        setState(() {
          _checkingChannel = false;
          _optimisticChannel = null;
        });
      }
    }
  }

  void _selectChannel(Prefs prefs, String channel) {
    setState(() {
      _optimisticChannel = channel;
      _confirmSwitch = false;
      _channelError = null;
    });
    prefs.clientUpdateChannel = channel;
    unawaited(_checkChannel(channel));
  }

  void _toggleDevEnvironment(Prefs prefs, bool next) {
    final savedRepo = prefs.clientDevRepo;
    if (next) {
      if (_devRepo.text.trim().isEmpty && savedRepo.isNotEmpty) {
        _devRepo.text = savedRepo;
      }
      if (savedRepo.isNotEmpty) {
        setState(() {
          _editingDev = false;
          _devError = null;
        });
        unawaited(_saveDevConfig(prefs, enabled: true, repo: savedRepo, switchToDev: true));
      } else {
        setState(() {
          _editingDev = true;
          _devError = null;
        });
      }
      return;
    }
    setState(() {
      _editingDev = false;
      _devError = null;
    });
    if (prefs.clientDevEnabled) {
      unawaited(_saveDevConfig(prefs, enabled: false, repo: savedRepo, switchToDev: false));
    }
  }

  Future<void> _saveDevConfig(
    Prefs prefs, {
    required bool enabled,
    required String repo,
    String? newToken,
    bool clearToken = false,
    required bool switchToDev,
  }) async {
    if (_savingDev) return;
    if (enabled && repo.trim().isEmpty) {
      setState(() => _devError = '请填写开发环境的私有仓库地址（格式：owner/repo）');
      return;
    }
    setState(() {
      _savingDev = true;
      _devError = null;
    });
    try {
      await DirectClientUpdater.instance.saveDevConfig(
        enabled: enabled,
        repo: repo,
        newToken: newToken,
        clearToken: clearToken,
        switchToDevOnSave: switchToDev,
      );
      if (!mounted) return;
      _devToken.clear();
      if (prefs.clientDevRepo.isNotEmpty) {
        _devRepo.text = prefs.clientDevRepo;
      }
      setState(() {
        _showDevToken = false;
        if (!clearToken) _editingDev = false;
        _optimisticChannel = null;
      });
    } on FormatException catch (e) {
      if (mounted) setState(() => _devError = e.message);
    } on ApiError catch (e) {
      if (mounted) setState(() => _devError = e.message);
    } catch (_) {
      if (mounted) setState(() => _devError = '保存客户端开发环境配置失败');
    } finally {
      if (mounted) setState(() => _savingDev = false);
    }
  }

  /// 訪問權杖存在哪裡：照實寫。鑰匙圈用不了（macOS 臨時簽名的安裝包）時存在 App 資料夾裡、未加密的檔案。
  String _devTokenHint(DirectClientUpdater updater) {
    if (updater.devTokenInFile) {
      return '当前安装包无法使用系统钥匙串，令牌以未加密形式保存在本机应用数据目录的文件中，仅当前系统用户可读取；'
          '不回显，且不会用于正式版或预览版。';
    }
    final apple = defaultTargetPlatform == TargetPlatform.macOS || defaultTargetPlatform == TargetPlatform.iOS;
    return '令牌加密保存在本机的${apple ? '系统钥匙串' : '系统安全存储'}中，不回显，且不会用于正式版或预览版。';
  }

  /// 最新版與目前執行內核不相容時的說明：照不相容的方向寫該怎麼做，並寫出是哪一台。
  String _blockedMessage(ClientOffer offer) {
    final target = versionWithChannel(offer.release.version, channel: offer.release.channel);
    final server = offer.blockingServer;
    final serverText = server == null || server.name.isEmpty ? '当前所连服务器' : '「${server.name}」';
    if (offer.blockKind == ClientBlockKind.clientTooOld) {
      final minClient = server?.compat.minClientVersion;
      final need = minClient == null || minClient.isEmpty ? '要求更新的客户端' : '要求客户端 $minClient 及以上';
      return '$serverText的执行内核$need，该频道最新的客户端 $target 仍不兼容。'
          '请切换至其他客户端更新频道获取更新的客户端，或等待发布兼容的版本。';
    }
    final minCore = offer.release.minCoreVersion;
    final need = minCore == null || minCore.isEmpty ? '需要更新的执行内核' : '需要执行内核 $minCore 及以上';
    return '客户端 $target $need，$serverText的执行内核尚不兼容，建议先更新该执行内核。';
  }

  @override
  Widget build(BuildContext context) {
    final settings = SettingsScope.maybeOf(context);
    final prefs = _effectivePrefs(settings);
    final updater = DirectClientUpdater.instance;
    final selfUpdate = _selfUpdate;
    final listenables = <Listenable>[updater, prefs, ?selfUpdate];

    return ListenableBuilder(
      listenable: Listenable.merge(listenables),
      builder: (context, _) {
        final c = TapTheme.colorsOf(context);
        final k = cssPx(context);
        final now = DateTime.now().millisecondsSinceEpoch;
        final version = ownClientVersion;
        final build = ownClientBuild;
        final ownChannel = ownClientChannel(version: version);
        final client = clientKind(webAppOverride: false);
        final platformKey = nativeClientPlatform();

        // Linux 桌面測試宿主無獨立原生安裝包，僅呈現目前客戶端版本與診斷資訊。
        if (platformKey == null) {
          return SettingsSections(
            children: [
              SettingsSection(
                title: '当前客户端',
                note: '请从发布页面获取适用于此设备的客户端。',
                children: [
                  FactRow(label: '类型', value: client),
                  FactRow(
                    label: '版本',
                    value: clientChannelVersion(version, channel: ownChannel),
                  ),
                  SettingsEntry(
                    title: '前往发布页面',
                    icon: TapIcon.externalLink,
                    onTap: () => openUrl(
                      context,
                      clientReleasePageUrl(
                        ownVersion: version,
                        ownChannel: ownChannel,
                        devRepo: updater.devRepo,
                        fallbackListRepo: _definedReleaseRepo,
                      ),
                    ),
                  ),
                ],
              ),
              _ClientDiagnostics(
                title: '客户端诊断信息',
                platform: defaultTargetPlatform.name,
                version: version,
                build: build,
                channel: ownChannel,
              ),
            ],
          );
        }

        final showDevOption =
            prefs.isClientDevUnlocked || ownChannel == 'dev' || normalizeChannel(prefs.clientUpdateChannel) == 'dev';
        var selectedChannel =
            _optimisticChannel ?? normalizeChannel(prefs.clientUpdateChannel) ?? ownChannel ?? 'stable';
        if (selectedChannel == 'dev' && !showDevOption) {
          selectedChannel = 'preview';
        }

        final snap = updater.snapshotFor(selectedChannel);
        final knownServers = _knownServers(settings);
        final offer = updater.offerFor(
          targetChannel: selectedChannel,
          knownServers: knownServers,
          isServerIncompatible: _isLocalIncompatible(settings),
        );
        final candidateInSelected = updater.candidateFor(targetChannel: selectedChannel, knownServers: knownServers);
        final release = _resolveActionableRelease(offer);
        final blockedLatest = offer != null && offer.blockedByCurrentCore ? offer.release : null;
        final isChannelSwitch = offer?.isChannelSwitch ?? false;

        _maybeSyncSelfUpdate(release, allowChannelSwitch: isChannelSwitch);

        final selfUpdateSupported = selfUpdate != null && selfUpdate.isReady;
        final hasSignedRelease = canClientSelfUpdate(release);
        final phase = selfUpdate?.state.phase ?? SelfUpdatePhase.unsupported;
        final hasActiveOrDoneState =
            selfUpdateSupported && phase != SelfUpdatePhase.idle && phase != SelfUpdatePhase.unsupported;
        final hasLastError = selfUpdateSupported && selfUpdate.lastError != null;
        final showSelfUpdateCard = selfUpdateSupported && (hasSignedRelease || hasActiveOrDoneState || hasLastError);

        final impact = release == null
            ? const ClientUpdateImpact()
            : assessClientUpdateImpact(target: release, servers: knownServers);

        final releasePageUrl = clientReleasePageUrl(
          release: release,
          candidate: candidateInSelected,
          snapTopVersion: snap?.topVersion,
          snapRepo: snap?.repo,
          snapHasError: (snap?.error ?? '').isNotEmpty,
          ownVersion: version,
          ownChannel: ownChannel,
          devRepo: updater.devRepo,
          fallbackListRepo: _definedReleaseRepo,
        );
        final isChecking = _checkingChannel || (snap?.checking ?? false);
        final devConfiguredCollapsed = prefs.isClientDevUnlocked && !_editingDev;
        final devFormExpanded = _editingDev || (prefs.clientDevEnabled && prefs.clientDevRepo.isEmpty);
        // 開發版缺倉庫或缺權杖而查不了：明確提示要設定什麼，不只寫「尚未检查」。
        final devSetup = selectedChannel == 'dev' ? updater.devSetupNeed : null;
        final coreJump = widget.standalone ? null : widget.onOpenCoreUpdate;

        final isIosNative = defaultTargetPlatform == TargetPlatform.iOS;
        final installNote = (showSelfUpdateCard || isIosNative || blockedLatest != null)
            ? null
            : switch ((defaultTargetPlatform, release)) {
                (TargetPlatform.macOS, null) => '新版本发布在 GitHub Releases（.dmg 安装包），支持在应用内直接检查并自动替换更新，无需连接执行内核。',
                (TargetPlatform.macOS, final r?) =>
                  '新版本为 ${r.name.isNotEmpty ? r.name : 'DMG 安装包'}。下载并打开 DMG 后，将 Tap Code 拖入「应用程序」替换旧版；从浏览器下载的新版本首次打开时，需在「系统设置 → 隐私与安全性」中点击「仍要打开」。',
                (TargetPlatform.iOS, null) => '新版本发布在 GitHub Releases（.ipa 安装包），需自行签名后安装。点击「检查客户端更新」即可直接查询最新版本。',
                (TargetPlatform.iOS, final r?) =>
                  '新版本为未签名的安装包 ${r.name.isNotEmpty ? r.name : '.ipa 安装包'}。下载后需自行签名安装，安装后替换当前客户端。',
                (TargetPlatform.android, null) => '新版本发布在 GitHub Releases（.apk 安装包），支持在应用内直接检查、下载校验并调起系统安装更新。',
                (TargetPlatform.android, final r?) =>
                  '新版本为 ${r.name.isNotEmpty ? r.name : 'APK 安装包'}。下载后打开安装包覆盖安装，已添加的服务器与设置将保留；首次安装时，需按系统提示允许浏览器安装未知应用。',
                (TargetPlatform.windows, null) => '新版本发布在 GitHub Releases（Windows 安装包），支持在应用内直接检查并自动替换更新，无需连接执行内核。',
                (TargetPlatform.windows, final r?) when isWindowsPortableZip(r) =>
                  '新版本已发布。请在发布页面下载 Windows 安装包（setup.exe）并运行，覆盖安装后已添加的服务器与设置将保留；首次运行时若系统提示未知发布者，请确认后继续运行。',
                (TargetPlatform.windows, final r?) =>
                  '新版本为 ${r.name.isNotEmpty ? r.name : 'Windows 安装包'}。下载后运行安装包覆盖安装，已添加的服务器与设置将保留；首次运行时若系统提示未知发布者，请确认后继续运行。',
                _ => '请从发布页面获取适用于此设备的客户端。',
              };

        final lang = prefs.changelogLang;
        final notesText = snap?.releaseNotesForLang(lang);
        final noteSections = parseReleaseSections(notesText, fallbackVersion: snap?.topVersion, lang: lang);

        return SettingsSections(
          children: [
            SettingsSection(
              title: '客户端更新',
              note: '客户端直接从 GitHub 获取版本信息与安装包，与执行内核的更新频道及开发源彼此独立。',
              children: [
                FactRow(label: '类型', value: client),
                FactRow(
                  label: '版本',
                  value: clientChannelVersion(version, channel: ownChannel),
                ),
                if (version.isNotEmpty) FactRow(label: '适用内核', value: '$effectiveMinCoreVersion 及以上'),
                SettingRow(
                  title: '更新频道',
                  trailing: Row(
                    mainAxisSize: MainAxisSize.min,
                    spacing: 8 * k,
                    children: [
                      if (isChecking) Spinner(size: 13 * k, color: c.mutedFg),
                      SettingsSeg<String>(
                        label: '客户端更新频道',
                        value: selectedChannel,
                        options: showDevOption
                            ? const [('stable', '正式版'), ('preview', '预览版'), ('dev', '开发版')]
                            : const [('stable', '正式版'), ('preview', '预览版')],
                        onChanged: isChecking || _savingDev ? null : (ch) => _selectChannel(prefs, ch),
                      ),
                    ],
                  ),
                ),
                SettingSwitch(
                  key: const ValueKey('client-dev-switch'),
                  title: '启用开发环境',
                  note: prefs.isClientDevUnlocked
                      ? '已启用本机客户端私有仓库开发源（与执行内核开发环境互不影响）'
                      : _editingDev
                      ? '填写私有仓库并保存后自动解锁客户端开发版'
                      : updater.usesBuiltInDevRepo
                      ? '开发版构建默认从 ${updater.devRepo} 获取客户端开发版；开启后可更换仓库或填写访问令牌'
                      : prefs.clientDevRepo.isNotEmpty
                      ? '当前已关闭（已保留仓库 ${prefs.clientDevRepo}）'
                      : '配置私有 GitHub 仓库与访问令牌，独立获取客户端开发版构建',
                  value: _editingDev || prefs.clientDevEnabled,
                  onChanged: _savingDev || isChecking ? null : (next) => _toggleDevEnvironment(prefs, next),
                ),
                if (devConfiguredCollapsed)
                  Padding(
                    padding: EdgeInsets.symmetric(horizontal: setX * k, vertical: 11 * k),
                    child: Container(
                      padding: EdgeInsets.symmetric(horizontal: 10 * k, vertical: 8 * k),
                      decoration: BoxDecoration(
                        color: c.surface,
                        border: Border.all(color: c.border, width: k),
                        borderRadius: BorderRadius.circular(TapSizes.radiusSm * k),
                      ),
                      child: Wrap(
                        alignment: WrapAlignment.spaceBetween,
                        crossAxisAlignment: WrapCrossAlignment.center,
                        spacing: 8 * k,
                        runSpacing: 6 * k,
                        children: [
                          Wrap(
                            crossAxisAlignment: WrapCrossAlignment.center,
                            spacing: 8 * k,
                            runSpacing: 4 * k,
                            children: [
                              Text(prefs.clientDevRepo, style: TapText.mono(11.6071, height: 17.5, color: c.fg)),
                              if (updater.hasDevToken)
                                const MetricPill(
                                  text: '令牌已保存',
                                  tone: MetricTone.success,
                                  icon: TapIcon.circleCheck,
                                  compact: true,
                                ),
                            ],
                          ),
                          TapButton(
                            label: '维护配置',
                            small: true,
                            onPressed: _savingDev || isChecking ? null : () => _openDevForm(prefs),
                          ),
                        ],
                      ),
                    ),
                  )
                else if (devFormExpanded)
                  _DevChannelForm(
                    repoController: _devRepo,
                    tokenController: _devToken,
                    hasToken: updater.hasDevToken,
                    showToken: _showDevToken,
                    busy: _savingDev,
                    disabled: _savingDev || isChecking,
                    canCancel: _editingDev,
                    error: _devError,
                    tokenHint: _devTokenHint(updater),
                    onToggleShowToken: () => setState(() => _showDevToken = !_showDevToken),
                    onSave: () => unawaited(
                      _saveDevConfig(
                        prefs,
                        enabled: true,
                        repo: _devRepo.text,
                        newToken: _devToken.text.trim().isNotEmpty ? _devToken.text : null,
                        switchToDev: true,
                      ),
                    ),
                    onClearToken: () => unawaited(
                      _saveDevConfig(
                        prefs,
                        enabled: true,
                        repo: _devRepo.text.trim().isNotEmpty ? _devRepo.text : prefs.clientDevRepo,
                        clearToken: true,
                        switchToDev: false,
                      ),
                    ),
                    onCancel: () => setState(() {
                      _editingDev = false;
                      _devError = null;
                    }),
                  ),
                Padding(
                  padding: EdgeInsets.symmetric(horizontal: setX * k, vertical: 12 * k),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    spacing: 8 * k,
                    children: [
                      Wrap(
                        crossAxisAlignment: WrapCrossAlignment.center,
                        spacing: 8 * k,
                        runSpacing: 8 * k,
                        children: [
                          TapButton(
                            label: '检查客户端更新',
                            icon: TapIcon.refreshCw,
                            iconSize: 14,
                            small: true,
                            spin: isChecking,
                            onPressed: isChecking ? null : () => unawaited(_checkChannel(selectedChannel)),
                          ),
                          if (isChecking)
                            Text('正在检查…', style: TapText.sans(11.6071, height: 17.4107, color: c.mutedFg))
                          else if (offer == null && candidateInSelected != null)
                            Text(
                              '当前已是该频道最新版本（${versionWithChannel(candidateInSelected.version, channel: selectedChannel)}）',
                              style: TapText.sans(11.6071, height: 17.4107, color: c.mutedFg),
                            )
                          else if (snap?.checkedAt != null &&
                              candidateInSelected == null &&
                              (snap?.error ?? '').isEmpty)
                            Text(
                              '${channelName(selectedChannel)}尚无适用于此平台的客户端安装包',
                              style: TapText.sans(11.6071, height: 17.4107, color: c.mutedFg),
                            )
                          else if (snap?.checkedAt != null)
                            Text(
                              checkedText(snap!.checkedAt!, now),
                              style: TapText.sans(11.6071, height: 17.4107, color: c.mutedFg),
                            )
                          else
                            Text('尚未检查', style: TapText.sans(11.6071, height: 17.4107, color: c.mutedFg)),
                        ],
                      ),
                      if (devSetup != null && !devFormExpanded)
                        _CompatAlertBanner(
                          tone: MetricTone.warning,
                          message: devSetup == DevSetupNeed.repo
                              ? '开发版需要指定私有仓库才能检查更新。请启用开发环境并填写仓库地址，或切换至正式版、预览版。'
                              : '读取开发版仓库 ${updater.devRepo} 需要 GitHub 访问令牌。请填写访问令牌后重新检查，或切换至正式版、预览版。',
                          actionLabel: devSetup == DevSetupNeed.repo ? '配置开发环境' : '填写访问令牌',
                          onAction: _savingDev || isChecking ? null : () => _openDevForm(prefs),
                        ),
                      if (_channelError case final err? when err.isNotEmpty)
                        _Problem(err, inCard: true)
                      else if (snap?.error case final err? when err.isNotEmpty && devSetup == null)
                        _Problem(err, inCard: true),
                      if (installNote != null)
                        Text(installNote, style: TapText.sans(11.6071, height: 17.5, color: c.mutedFg)),
                    ],
                  ),
                ),
                if (!showSelfUpdateCard)
                  SettingsEntry(
                    title: '前往发布页面',
                    icon: TapIcon.externalLink,
                    onTap: () => openUrl(context, releasePageUrl),
                  ),
              ],
            ),

            if (blockedLatest != null)
              SettingsSection(
                title: isChannelSwitch ? '客户端频道切换提醒' : '客户端兼容提醒',
                card: false,
                children: [
                  _UpdateCard(
                    topMargin: 0,
                    children: [
                      _CompatAlertBanner(
                        tone: MetricTone.warning,
                        message: _blockedMessage(offer!),
                        // 用戶端太舊時更新執行內核沒有用（執行內核反而太新），不給這個按鈕。
                        actionLabel: coreJump == null || offer.blockKind == ClientBlockKind.clientTooOld
                            ? null
                            : '前往更新执行内核',
                        onAction: switch ((coreJump, offer.blockingServer)) {
                          (final jump?, final server?) => () => jump(server.id),
                          _ => null,
                        },
                      ),
                      if (offer.fallback != null && release != null)
                        _CardNote(
                          '下方已优先选择当前执行内核可兼容的版本：${versionWithChannel(release.version, channel: release.channel)}。',
                        ),
                    ],
                  ),
                ],
              ),

            if (impact.hasWarning && !showSelfUpdateCard && blockedLatest == null)
              SettingsSection(
                title: '多服务器兼容提醒',
                card: false,
                children: [
                  _UpdateCard(
                    topMargin: 0,
                    children: [_MultiServerCompatWarning(target: release!, impact: impact, onOpenCoreUpdate: coreJump)],
                  ),
                ],
              ),

            if (showSelfUpdateCard)
              _ClientSelfUpdateSection(
                controller: selfUpdate,
                release: release,
                isChannelSwitch: isChannelSwitch,
                ownChannel: ownChannel,
                ownVersion: version,
                impact: impact,
                releasePageUrl: releasePageUrl,
                onOpenCoreUpdate: coreJump,
                hasRunningSessions: _hasRunningSessions(settings),
                resolveDownload: (target) => updater.resolveDownload(target, channel: selectedChannel),
              )
            else if (isIosNative)
              IosUpdateCard(
                selectedChannel: selectedChannel,
                ownChannel: ownChannel,
                ownVersion: version,
                prefs: prefs,
                servers: _effectiveServers(settings),
                release: release,
                candidate: candidateInSelected,
                checked: snap?.checkedAt != null,
                checkError: snap?.error,
                isChannelSwitch: isChannelSwitch,
                resolveDownload: (target) => updater.resolveDownload(target, channel: selectedChannel),
                ensureCandidate: () async {
                  final nextSnap = await updater.checkChannel(selectedChannel, force: true);
                  final found = updater.candidateFor(targetChannel: selectedChannel, knownServers: knownServers);
                  return (candidate: found, error: nextSnap.error);
                },
              )
            else if (release != null)
              SettingsSection(
                title: isChannelSwitch ? '客户端频道切换' : '新版本下载',
                children: [
                  FactRow(
                    label: isChannelSwitch
                        ? '切换客户端至 ${versionWithChannel(release.version, channel: release.channel)}'
                        : clientNewerText(release),
                    child: isChannelSwitch && !_confirmSwitch
                        ? TapButton(label: '切换频道', small: true, onPressed: () => setState(() => _confirmSwitch = true))
                        : Wrap(
                            spacing: 6,
                            children: [
                              if (isChannelSwitch)
                                TapButton(
                                  label: '取消',
                                  small: true,
                                  onPressed: _resolvingDownload ? null : () => setState(() => _confirmSwitch = false),
                                ),
                              TapButton(
                                label: isChannelSwitch ? '确认下载' : '下载',
                                small: true,
                                primary: true,
                                spin: _resolvingDownload,
                                onPressed: _resolvingDownload
                                    ? null
                                    : () async {
                                        if (defaultTargetPlatform == TargetPlatform.windows &&
                                            isWindowsPortableZip(release)) {
                                          openUrl(
                                            context,
                                            (release.page?.isNotEmpty ?? false) ? release.page! : releasePageUrl,
                                          );
                                          return;
                                        }
                                        setState(() {
                                          _resolvingDownload = true;
                                          _channelError = null;
                                        });
                                        try {
                                          final resolved = await updater.resolveDownload(
                                            release,
                                            channel: selectedChannel,
                                          );
                                          if (context.mounted) {
                                            openUrl(context, resolved.url);
                                          }
                                        } on ApiError catch (e) {
                                          if (mounted) setState(() => _channelError = e.message);
                                        } catch (_) {
                                          if (mounted) setState(() => _channelError = '无法获取客户端安装包下载地址');
                                        } finally {
                                          if (mounted) setState(() => _resolvingDownload = false);
                                        }
                                      },
                              ),
                            ],
                          ),
                  ),
                ],
              ),

            _ReleaseNotesSection(
              title: '客户端更新日志',
              collapsible: true,
              checkButtonLabel: '检查客户端更新',
              releasePageUrl: releasePageUrl,
              sections: noteSections,
              installedVersion: version.isEmpty ? null : version,
              latestVersion: snap?.topVersion ?? release?.version,
              hasNewer: offer != null && !offer.isChannelSwitch,
              channel: selectedChannel,
              lang: lang,
              onLangChanged: (next) => prefs.changelogLang = next,
            ),

            _ClientDiagnostics(
              title: '客户端诊断信息',
              platform: platformKey,
              version: version,
              build: build,
              channel: ownChannel,
            ),
          ],
        );
      },
    );
  }
}

/// 網頁端頂部卡片：
/// - macOS／Windows 桌面隨附租約模式（`webMode == 'hosted'`）：展示同步說明卡片；
/// - Linux 獨立網頁端模式（`webMode == 'standalone'` 或 `capabilities.standaloneWebUpdate`）：經 [WebUpdateFeed] 獨立更新並免重啟刷新；
/// - 舊版靜態網頁端：展示目前版本、待刷新提示與診斷資訊。
class _WebClientUpdateSection extends StatefulWidget {
  const _WebClientUpdateSection({this.feed, this.unsupported, this.prefs});

  final WebUpdateFeed? feed;
  final String? unsupported;
  final Prefs? prefs;

  @override
  State<_WebClientUpdateSection> createState() => _WebClientUpdateSectionState();
}

class _WebClientUpdateSectionState extends State<_WebClientUpdateSection> {
  final _fallbackPrefs = Prefs.memory();
  final _devRepo = TextEditingController();
  final _devToken = TextEditingController();

  WebUpdateFeed? _feed;
  var _editingDev = false;
  var _confirmRollback = false;
  var _showDevToken = false;
  var _devRepoSynced = false;
  String? _optimisticChannel;
  String? _devError;
  String? _actionError;
  String? _rollbackError;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _syncFeed();
  }

  @override
  void didUpdateWidget(_WebClientUpdateSection oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.feed, widget.feed) || oldWidget.unsupported != widget.unsupported) _syncFeed();
  }

  /// 這個頁面能更新網頁端時才用那一份共用狀態；換成另一份時讀一次（一分鐘內讀過的沿用，重建畫面不再讀）。
  /// 網頁端更新管的是提供這個頁面的那一台，查看經轉接的其他伺服器時照樣顯示（與側欄、頂欄的提示一致）。
  void _syncFeed() {
    final settings = SettingsScope.maybeOf(context);
    final info = settings?.localInfo;
    final given = widget.feed;
    final usable =
        given != null &&
        widget.unsupported == null &&
        (info == null ? settings == null : info.supportsStandaloneWebUpdate);
    final next = usable ? given : null;
    if (identical(_feed, next)) return;
    _feed = next;
    _confirmRollback = false;
    if (next == null) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && identical(_feed, next)) next.refreshIfOlderThan(const Duration(minutes: 1));
    });
  }

  @override
  void dispose() {
    _devRepo.dispose();
    _devToken.dispose();
    super.dispose();
  }

  void _selectChannel(WebUpdateFeed feed, String channel, WebUpdateStatus status) {
    if (channel == status.channel && _optimisticChannel == null) return;
    setState(() {
      _optimisticChannel = channel;
      _actionError = null;
    });
    unawaited(
      feed
          .setChannel(channel)
          .catchError((Object e) {
            if (mounted) setState(() => _actionError = e is ApiError ? e.message : '切换网页客户端频道失败');
            return null;
          })
          .whenComplete(() {
            if (mounted) setState(() => _optimisticChannel = null);
          }),
    );
  }

  void _toggleDevEnvironment(WebUpdateFeed feed, bool next, WebUpdateStatus status) {
    final savedRepo = status.dev?.repo.trim() ?? '';
    if (next) {
      if (_devRepo.text.trim().isEmpty && savedRepo.isNotEmpty) {
        _devRepo.text = savedRepo;
        _devRepoSynced = true;
      }
      if (savedRepo.isNotEmpty) {
        setState(() {
          _editingDev = false;
          _devError = null;
        });
        unawaited(_enableSavedDevAndSelect(feed, savedRepo));
      } else {
        setState(() {
          _editingDev = true;
          _devError = null;
        });
      }
      return;
    }
    setState(() {
      _editingDev = false;
      _devError = null;
    });
    if (status.dev?.enabled == true) {
      unawaited(
        feed.saveDevConfig(enabled: false, repo: savedRepo).catchError((Object e) {
          if (mounted) setState(() => _devError = e is ApiError ? e.message : '关闭开发环境失败');
          return null;
        }),
      );
    }
  }

  Future<void> _enableSavedDevAndSelect(WebUpdateFeed feed, String repo) async {
    try {
      final updated = await feed.saveDevConfig(enabled: true, repo: repo);
      if (mounted && updated != null && updated.channel != 'dev' && (updated.dev?.isUnlocked ?? false)) {
        await feed.setChannel('dev');
      }
    } on ApiError catch (e) {
      if (mounted) setState(() => _devError = e.message);
    } catch (_) {
      if (mounted) setState(() => _devError = '启用网页客户端开发环境失败');
    }
  }

  Future<void> _saveDevConfig(WebUpdateFeed feed, {bool clearToken = false}) async {
    final repo = _devRepo.text.trim();
    if (!clearToken && repo.isEmpty) {
      setState(() => _devError = '请填写开发环境的私有仓库地址（格式：owner/repo）');
      return;
    }
    final wasEnabled = feed.status?.dev?.enabled ?? false;
    setState(() => _devError = null);
    try {
      final effectiveRepo = repo.isNotEmpty ? repo : (feed.status?.dev?.repo ?? '');
      final token = _devToken.text.trim();
      final updated = await feed.saveDevConfig(
        enabled: true,
        repo: effectiveRepo,
        token: !clearToken && token.isNotEmpty ? token : null,
        clearToken: clearToken,
      );
      if (!mounted) return;
      _devToken.clear();
      setState(() {
        _showDevToken = false;
        if (!clearToken) _editingDev = false;
      });
      if (!clearToken &&
          !wasEnabled &&
          updated != null &&
          updated.channel != 'dev' &&
          (updated.dev?.isUnlocked ?? false)) {
        await feed.setChannel('dev');
      }
    } on ApiError catch (e) {
      if (mounted) setState(() => _devError = e.message);
    } catch (_) {
      if (mounted) setState(() => _devError = '保存网页客户端开发环境配置失败');
    }
  }

  /// 「回到上一版网页客户端」：先按一次出現「确定换回」，再按才送出；不相容時寫原因、不能按。
  Widget _rollbackSection(WebUpdateFeed feed, WebUpdateRollback target, {required bool busy}) {
    final k = cssPx(context);
    final label = versionWithKind(target.version, channel: target.channel);
    return SettingsSection(
      title: '回到上一版网页客户端',
      card: false,
      note: '新版网页客户端有问题时，可换回上一次使用的版本（$label）。换回后仅刷新当前页面，不会重启执行内核；之后可通过检查更新再换回新版。',
      children: [
        if (!target.compatible)
          _Padded(
            child: _CardNote(
              target.blockedReason?.isNotEmpty == true ? target.blockedReason! : '网页客户端 $label 与当前执行内核不兼容，无法换回。',
            ),
          ),
        _Padded(
          child: Wrap(
            spacing: 8 * k,
            runSpacing: 8 * k,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              if (_confirmRollback)
                TapButton(
                  label: '取消',
                  small: true,
                  onPressed: feed.rollingBack ? null : () => setState(() => _confirmRollback = false),
                ),
              TapButton(
                key: const ValueKey('web-rollback'),
                label: _confirmRollback ? '确定换回' : '回到 $label',
                icon: TapIcon.rotateCcw,
                iconSize: 15,
                spin: feed.rollingBack,
                onPressed: busy || !target.compatible
                    ? null
                    : () {
                        if (!_confirmRollback) {
                          setState(() {
                            _confirmRollback = true;
                            _rollbackError = null;
                          });
                          return;
                        }
                        unawaited(
                          feed
                              .rollback()
                              .then((_) {
                                if (mounted) setState(() => _confirmRollback = false);
                              })
                              .catchError((Object e) {
                                if (mounted) {
                                  setState(() {
                                    _confirmRollback = false;
                                    _rollbackError = e is ApiError ? e.message : '回到上一版网页客户端失败';
                                  });
                                }
                              }),
                        );
                      },
              ),
            ],
          ),
        ),
        if (_rollbackError case final err?) _Problem(err),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final settings = SettingsScope.maybeOf(context);
    final prefs = widget.prefs ?? settings?.prefs ?? _fallbackPrefs;
    final info = settings?.localInfo;
    final feed = _feed;
    final pageUpdate = ClientUpdate.instance;
    final listenables = <Listenable>[pageUpdate, prefs, ?feed];

    return ListenableBuilder(
      listenable: Listenable.merge(listenables),
      builder: (context, _) {
        final c = TapTheme.colorsOf(context);
        final k = cssPx(context);
        final now = DateTime.now().millisecondsSinceEpoch;
        final version = ownClientVersion;
        final build = ownClientBuild;
        final ownChannel = ownClientChannel(version: version);
        final isHosted = (info?.isHostedWeb ?? false) || feed?.status?.mode == 'hosted';

        if (isHosted) {
          return SettingsSections(
            children: [
              SettingsSection(
                title: '网页客户端',
                note: '当前网页端由所连接电脑上正在运行的 Tap Code 桌面客户端随附提供，随桌面客户端同步更新；关闭桌面客户端后网页访问将停止。',
                children: [
                  const FactRow(label: '类型', value: '网页客户端（桌面随附）'),
                  FactRow(
                    label: '版本',
                    value: clientChannelVersion(version, channel: ownChannel),
                  ),
                  if (pageUpdate.ready)
                    FactRow(
                      label: '新版网页客户端已就绪',
                      child: TapButton(label: '重新加载页面', small: true, primary: true, onPressed: pageUpdate.reload),
                    ),
                ],
              ),
              _ClientDiagnostics(
                title: '客户端诊断信息',
                platform: 'web-hosted',
                version: version,
                build: build,
                channel: ownChannel,
              ),
            ],
          );
        }

        // 這個連線不能更新網頁端（經附近連接、唯讀或經中轉的憑據）：直接說明，不顯示讀取失敗與「重新读取」。
        final unsupported =
            widget.unsupported ?? (feed?.unsupported == true ? '当前连接不支持更新网页客户端。请使用可管理的访问凭据，通过直接连接打开此页面。' : null);
        if (feed == null || unsupported != null) {
          return SettingsSections(
            children: [
              SettingsSection(
                title: '网页客户端',
                note: unsupported ?? '当前网页客户端由所连接的执行内核提供静态资源；部署新版后重新加载页面即可生效。',
                children: [
                  const FactRow(label: '类型', value: '网页客户端'),
                  FactRow(
                    label: '版本',
                    value: clientChannelVersion(version, channel: ownChannel),
                  ),
                  if (pageUpdate.ready)
                    FactRow(
                      label: '新版网页客户端',
                      child: TapButton(label: '重新加载页面', small: true, primary: true, onPressed: pageUpdate.reload),
                    ),
                ],
              ),
              _ClientDiagnostics(
                title: '客户端诊断信息',
                platform: 'web',
                version: version,
                build: build,
                channel: ownChannel,
              ),
            ],
          );
        }

        final data = feed.status;
        if (data != null && !_devRepoSynced && data.dev != null && data.dev!.repo.isNotEmpty) {
          _devRepo.text = data.dev!.repo;
          _devRepoSynced = true;
        }

        if (data == null) {
          return SettingsSections(
            children: [
              SettingsSection(
                title: '网页客户端更新',
                children: [
                  if (feed.error != null)
                    Padding(
                      padding: EdgeInsets.symmetric(horizontal: setX * k, vertical: 12 * k),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        spacing: 10 * k,
                        children: [
                          _Problem('读取网页客户端更新状态失败：${feed.error}', inCard: true),
                          Align(
                            alignment: Alignment.centerLeft,
                            child: TapButton(label: '重新读取', small: true, onPressed: () => unawaited(feed.load())),
                          ),
                        ],
                      ),
                    )
                  else
                    Padding(
                      padding: EdgeInsets.symmetric(horizontal: setX * k, vertical: 12 * k),
                      child: Row(
                        spacing: 8 * k,
                        children: [
                          Spinner(size: 15, color: c.mutedFg),
                          Text('正在读取网页客户端版本…', style: TapText.sans(12.0714, height: 18.1071, color: c.mutedFg)),
                        ],
                      ),
                    ),
                ],
              ),
            ],
          );
        }

        final installedVer = (data.installed.version?.isNotEmpty ?? false) ? data.installed.version! : version;
        final installedCh = data.installed.channel ?? ownChannel;
        final devUnlocked = (data.dev?.isUnlocked ?? false) || data.channel == 'dev';
        final selectedChannel =
            _optimisticChannel ?? (!devUnlocked && data.channel == 'dev' ? 'preview' : data.channel);
        final latest = data.latestForChannel(selectedChannel) ?? data.latest;
        final download = data.download;
        final isReady = data.isDownloadReadyForLatest;
        final devConfiguredCollapsed =
            data.dev != null && data.dev!.enabled && data.dev!.repo.trim().isNotEmpty && !_editingDev;
        final devFormExpanded =
            data.dev != null && (_editingDev || (data.dev!.enabled && data.dev!.repo.trim().isEmpty));
        final busy =
            feed.checking || feed.savingChannel || feed.savingDev || feed.applying || feed.fetching || feed.rollingBack;
        final rollback = data.available && download.state != 'running' ? data.rollback : null;

        final lang = prefs.changelogLang;
        final notesText = latest?.releaseNotesForLang(lang);
        final noteSections = parseReleaseSections(notesText, fallbackVersion: latest?.version, lang: lang);

        return SettingsSections(
          children: [
            SettingsSection(
              title: '网页客户端更新',
              note: data.available
                  ? '独立管理当前站点网页客户端的更新频道、开发源与版本切换；应用更新后仅刷新浏览器页面，不会重启执行内核。'
                  : (data.reason ?? '当前部署不支持在此单独更新网页客户端。'),
              children: [
                const FactRow(label: '类型', value: '网页客户端'),
                FactRow(
                  label: '版本',
                  value: installedVer.isNotEmpty
                      ? clientChannelVersion(installedVer, channel: installedCh)
                      : clientChannelVersion(version, channel: ownChannel),
                ),
                if (data.available) ...[
                  SettingRow(
                    title: '更新频道',
                    trailing: Row(
                      mainAxisSize: MainAxisSize.min,
                      spacing: 8 * k,
                      children: [
                        if (feed.savingChannel) Spinner(size: 13 * k, color: c.mutedFg),
                        SettingsSeg<String>(
                          label: '网页客户端更新频道',
                          value: selectedChannel,
                          options: devUnlocked
                              ? const [('stable', '正式版'), ('preview', '预览版'), ('dev', '开发版')]
                              : const [('stable', '正式版'), ('preview', '预览版')],
                          onChanged: busy || download.state == 'running'
                              ? null
                              : (ch) => _selectChannel(feed, ch, data),
                        ),
                      ],
                    ),
                  ),
                  if (data.dev != null) ...[
                    SettingSwitch(
                      key: const ValueKey('web-dev-switch'),
                      title: '启用开发环境',
                      note: data.dev!.isUnlocked
                          ? '已开启网页客户端私有仓库开发源（独立于执行内核开发环境）'
                          : _editingDev
                          ? '填写私有仓库并保存后自动解锁网页客户端开发版'
                          : data.dev!.repo.isNotEmpty
                          ? '当前已关闭（已保留仓库 ${data.dev!.repo}）'
                          : '配置私有 GitHub 仓库与访问令牌，独立获取网页客户端开发版构建',
                      value: _editingDev || data.dev!.enabled,
                      onChanged: busy || download.state == 'running'
                          ? null
                          : (next) => _toggleDevEnvironment(feed, next, data),
                    ),
                    if (devConfiguredCollapsed)
                      Padding(
                        padding: EdgeInsets.symmetric(horizontal: setX * k, vertical: 11 * k),
                        child: Container(
                          padding: EdgeInsets.symmetric(horizontal: 10 * k, vertical: 8 * k),
                          decoration: BoxDecoration(
                            color: c.surface,
                            border: Border.all(color: c.border, width: k),
                            borderRadius: BorderRadius.circular(TapSizes.radiusSm * k),
                          ),
                          child: Wrap(
                            alignment: WrapAlignment.spaceBetween,
                            crossAxisAlignment: WrapCrossAlignment.center,
                            spacing: 8 * k,
                            runSpacing: 6 * k,
                            children: [
                              Wrap(
                                crossAxisAlignment: WrapCrossAlignment.center,
                                spacing: 8 * k,
                                runSpacing: 4 * k,
                                children: [
                                  Text(data.dev!.repo, style: TapText.mono(11.6071, height: 17.5, color: c.fg)),
                                  if (data.dev!.hasToken)
                                    const MetricPill(
                                      text: '令牌已保存',
                                      tone: MetricTone.success,
                                      icon: TapIcon.circleCheck,
                                      compact: true,
                                    ),
                                ],
                              ),
                              TapButton(
                                label: '维护配置',
                                small: true,
                                onPressed: busy
                                    ? null
                                    : () => setState(() {
                                        if (_devRepo.text.trim().isEmpty) {
                                          _devRepo.text = data.dev!.repo;
                                        }
                                        _devError = null;
                                        _editingDev = true;
                                      }),
                              ),
                            ],
                          ),
                        ),
                      )
                    else if (devFormExpanded)
                      _DevChannelForm(
                        repoController: _devRepo,
                        tokenController: _devToken,
                        hasToken: data.dev!.hasToken,
                        showToken: _showDevToken,
                        busy: feed.savingDev,
                        disabled: busy,
                        canCancel: _editingDev,
                        error: _devError,
                        tokenHint: '令牌仅保存在当前站点的网页客户端更新配置中，不回显，且不会用于正式版或预览版。',
                        onToggleShowToken: () => setState(() => _showDevToken = !_showDevToken),
                        onSave: () => unawaited(_saveDevConfig(feed)),
                        onClearToken: () => unawaited(_saveDevConfig(feed, clearToken: true)),
                        onCancel: () => setState(() {
                          _editingDev = false;
                          _devError = null;
                        }),
                      ),
                  ],
                  Padding(
                    padding: EdgeInsets.symmetric(horizontal: setX * k, vertical: 12 * k),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      spacing: 10 * k,
                      children: [
                        Wrap(
                          crossAxisAlignment: WrapCrossAlignment.center,
                          spacing: 10 * k,
                          runSpacing: 8 * k,
                          children: [
                            TapButton(
                              key: const ValueKey('web-update-check'),
                              label: '检查更新',
                              icon: TapIcon.refreshCw,
                              iconSize: 14,
                              small: true,
                              spin: feed.checking,
                              onPressed: busy || download.state == 'running'
                                  ? null
                                  : () {
                                      setState(() => _actionError = null);
                                      unawaited(
                                        feed.check().catchError((Object e) {
                                          if (mounted) {
                                            setState(() => _actionError = e is ApiError ? e.message : '检查网页客户端更新失败');
                                          }
                                          return null;
                                        }),
                                      );
                                    },
                            ),
                            Text(
                              feed.checking
                                  ? '正在检查…'
                                  : data.checkedAt != null
                                  ? checkedText(data.checkedAt!, now)
                                  : '尚未检查',
                              style: TapText.sans(11.6071, height: 17.4107, color: c.mutedFg),
                            ),
                          ],
                        ),
                        if ((_actionError ?? data.checkError ?? feed.error) case final err? when err.isNotEmpty)
                          _Problem(err, inCard: true),
                        // 與後端同一個判斷：newer 為真才可以下載（換頻道而內容不同時後端也寫 newer）。
                        if (latest != null && (latest.newer || download.state == 'running' || isReady))
                          _UpdateCard(
                            topMargin: 2,
                            children: [
                              _LineUpdateItem(
                                title: latest.isChannelSwitch
                                    ? '切换网页客户端至 ${versionWithKind(latest.version, channel: selectedChannel)}'
                                    : '网页客户端 ${versionWithKind(latest.version, channel: selectedChannel)}',
                                meta: [
                                  versionTime(latest.publishedAt, now),
                                  if (latest.size > 0) formatSize(latest.size),
                                ].where((part) => part.isNotEmpty).join(' · '),
                                note: '应用后仅刷新当前页面，不会重启执行内核。',
                              ),
                              if (latest.blocked)
                                _CardNote(
                                  latest.blockedReason?.isNotEmpty == true
                                      ? latest.blockedReason!
                                      : (latest.minCoreVersion ?? latest.minCore)?.isNotEmpty == true
                                      ? '网页客户端 ${latest.version} 需要执行内核 ${latest.minCoreVersion ?? latest.minCore} 或更新版本，请先在下方更新执行内核。'
                                      : '网页客户端 ${latest.version} 需要更新版本的执行内核，请先在下方更新执行内核。',
                                )
                              else if (download.state == 'running')
                                _Progress(received: download.received, total: download.total)
                              else if (isReady)
                                Wrap(
                                  crossAxisAlignment: WrapCrossAlignment.center,
                                  spacing: 10 * k,
                                  runSpacing: 8 * k,
                                  children: [
                                    Row(
                                      mainAxisSize: MainAxisSize.min,
                                      spacing: 6 * k,
                                      children: [
                                        TapIconView(TapIcon.circleCheck, size: 15, color: c.success),
                                        Text(
                                          '已下载网页客户端 ${versionWithKind(download.version.isNotEmpty ? download.version : latest.version, channel: selectedChannel)}',
                                          style: TapText.sans(12.0714, height: 18.1071, color: c.fg2),
                                        ),
                                      ],
                                    ),
                                    TapButton(
                                      label: '应用并刷新页面',
                                      icon: TapIcon.refreshCw,
                                      iconSize: 14,
                                      primary: true,
                                      spin: feed.applying,
                                      onPressed: feed.applying
                                          ? null
                                          : () => unawaited(
                                              feed.apply().catchError((Object e) {
                                                if (mounted) {
                                                  setState(
                                                    () => _actionError = e is ApiError ? e.message : '应用网页客户端更新失败',
                                                  );
                                                }
                                              }),
                                            ),
                                    ),
                                  ],
                                )
                              else ...[
                                if (download.state == 'failed' && download.error.isNotEmpty)
                                  _Problem('上次下载未完成：${download.error}', inCard: true),
                                Align(
                                  alignment: Alignment.centerLeft,
                                  child: TapButton(
                                    label: latest.isChannelSwitch ? '下载并切换' : '下载更新',
                                    icon: TapIcon.cloudDownload,
                                    iconSize: 15,
                                    primary: true,
                                    spin: feed.fetching,
                                    onPressed: busy || !latest.canDownload
                                        ? null
                                        : () => unawaited(
                                            feed.startFetch().catchError((Object e) {
                                              if (mounted) {
                                                setState(
                                                  () => _actionError = e is ApiError ? e.message : '下载网页客户端更新包失败',
                                                );
                                              }
                                              return null;
                                            }),
                                          ),
                                  ),
                                ),
                              ],
                            ],
                          )
                        else if (data.checkedAt != null && (data.checkError ?? '').isEmpty && !feed.checking)
                          Row(
                            spacing: 6 * k,
                            children: [
                              TapIconView(TapIcon.circleCheck, size: 15, color: c.success),
                              Expanded(
                                child: Text(
                                  latest != null && latest.version.isNotEmpty
                                      ? '当前网页客户端已是最新版本（${versionWithKind(latest.version, channel: selectedChannel)}）'
                                      : '${channelName(selectedChannel)}尚无网页客户端发布版本',
                                  style: TapText.sans(12.0714, height: 18.1071, color: c.fg2),
                                ),
                              ),
                            ],
                          ),
                      ],
                    ),
                  ),
                ],
                if (pageUpdate.ready && !isReady)
                  FactRow(
                    label: '新版网页客户端已就绪',
                    child: TapButton(label: '重新加载页面', small: true, primary: true, onPressed: pageUpdate.reload),
                  ),
              ],
            ),
            if (rollback != null) _rollbackSection(feed, rollback, busy: busy),
            _ReleaseNotesSection(
              title: '网页客户端更新日志',
              collapsible: true,
              checkButtonLabel: '检查更新',
              releasePageUrl: (latest?.page?.isNotEmpty ?? false) ? latest!.page! : _releasesPageUrl,
              sections: noteSections,
              installedVersion: installedVer.isEmpty ? null : installedVer,
              latestVersion: latest?.version,
              hasNewer: latest != null && latest.newer && !latest.channelSwitch,
              channel: selectedChannel,
              lang: lang,
              onLangChanged: (next) => prefs.changelogLang = next,
            ),
            _ClientDiagnostics(
              title: '客户端诊断信息',
              platform: 'web-standalone',
              version: installedVer,
              build: data.installed.build ?? build,
              channel: installedCh,
            ),
          ],
        );
      },
    );
  }
}

/// 應用內自更新卡片（macOS 與 Windows）。
class _ClientSelfUpdateSection extends StatefulWidget {
  const _ClientSelfUpdateSection({
    required this.controller,
    required this.release,
    required this.hasRunningSessions,
    this.isChannelSwitch = false,
    this.ownChannel,
    this.ownVersion = '',
    this.impact = const ClientUpdateImpact(),
    this.releasePageUrl,
    this.onOpenCoreUpdate,
    this.resolveDownload,
  });

  final SelfUpdateController controller;
  final ClientRelease? release;
  final bool hasRunningSessions;
  final bool isChannelSwitch;
  final String? ownChannel;
  final String ownVersion;
  final ClientUpdateImpact impact;
  final String? releasePageUrl;
  final void Function(String serverId)? onOpenCoreUpdate;
  final ClientDownloadResolver? resolveDownload;

  @override
  State<_ClientSelfUpdateSection> createState() => _ClientSelfUpdateSectionState();
}

class _ClientSelfUpdateSectionState extends State<_ClientSelfUpdateSection> {
  var _confirmSwitch = false;

  SelfUpdateController get controller => widget.controller;
  ClientRelease? get release => widget.release;
  bool get hasRunningSessions => widget.hasRunningSessions;
  bool get isChannelSwitch => widget.isChannelSwitch;
  ClientDownloadResolver? get resolveDownload => widget.resolveDownload;

  @override
  void didUpdateWidget(covariant _ClientSelfUpdateSection oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.release?.build != widget.release?.build || oldWidget.isChannelSwitch != widget.isChannelSwitch) {
      _confirmSwitch = false;
    }
  }

  String _versionLabel(SelfUpdateState state) {
    final stateVersion = state.version?.trim();
    if (stateVersion != null && stateVersion.isNotEmpty) {
      return versionWithChannel(stateVersion, channel: release?.channel);
    }
    if (release != null) {
      final ver = versionWithChannel(release!.version, channel: release!.channel);
      if (ver.isNotEmpty) return ver;
      return clientReleaseLabel(release!);
    }
    if (state.build != null && state.build! > 0) return 'v${state.build}';
    return '新版本';
  }

  String _newerTitle(SelfUpdateState state) {
    if (isChannelSwitch && release != null) {
      return '切换客户端至 ${_versionLabel(state)}';
    }
    if (release != null) return clientNewerText(release!);
    return '客户端有新版本 ${_versionLabel(state)}';
  }

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final isAndroid = defaultTargetPlatform == TargetPlatform.android;
    final state = controller.state;
    final lastError = controller.lastError;
    final hasSignedRelease = canClientSelfUpdate(release);
    final pageUrl =
        widget.releasePageUrl ??
        clientReleasePageUrl(
          release: release,
          ownVersion: widget.ownVersion,
          ownChannel: widget.ownChannel,
          fallbackListRepo: _definedReleaseRepo,
        );
    final titleStyle = TapText.sans(13.4, height: 20.0, weight: FontWeight.w600, color: c.fg);
    final muted = TapText.sans(11.6071, height: 17.4107, color: c.mutedFg);
    final noteStyle = TapText.sans(11.6071, height: 17.4107, color: c.fg2);

    Widget releasePageButton() => TapButton(
      label: '前往发布页面',
      icon: TapIcon.externalLink,
      iconSize: 14,
      onPressed: () => openUrl(context, pageUrl),
    );

    final List<Widget> cardChildren;
    if (lastError != null && !state.phase.isActive && state.phase != SelfUpdatePhase.readyToRestart) {
      // 上次退出替換失敗並已換回舊版。
      cardChildren = [
        if (hasSignedRelease) Text(_newerTitle(state), style: titleStyle),
        _Problem(selfUpdateLastErrorText(lastError), inCard: true),
        Wrap(
          crossAxisAlignment: WrapCrossAlignment.center,
          spacing: 8 * k,
          runSpacing: 8 * k,
          children: [
            if (hasSignedRelease)
              TapButton(
                label: '重试',
                icon: TapIcon.rotateCw,
                iconSize: 15,
                primary: true,
                onPressed: () => unawaited(
                  controller.startUpdate(
                    release!,
                    allowChannelSwitch: isChannelSwitch,
                    resolveDownload: resolveDownload,
                  ),
                ),
              ),
            TapButton(label: '关闭提示', onPressed: () => unawaited(controller.dismissLastError())),
            releasePageButton(),
          ],
        ),
      ];
    } else if (state.phase == SelfUpdatePhase.checking) {
      cardChildren = [
        Row(
          spacing: 8 * k,
          children: [
            Spinner(size: 15, color: c.mutedFg),
            Expanded(child: Text('正在检查更新环境…', style: titleStyle)),
          ],
        ),
        Text(isAndroid ? '正在检查设备存储空间与安装包信息。' : '正在检查安装位置与磁盘空间。', style: noteStyle),
      ];
    } else if (state.phase == SelfUpdatePhase.downloading) {
      final total = state.totalBytes > 0 ? state.totalBytes : (release?.size ?? 0);
      cardChildren = [
        Text(_newerTitle(state), style: titleStyle),
        _Progress(received: state.receivedBytes, total: total),
        Wrap(
          crossAxisAlignment: WrapCrossAlignment.center,
          spacing: 8 * k,
          runSpacing: 8 * k,
          children: [TapButton(label: '取消', small: true, onPressed: () => unawaited(controller.cancel()))],
        ),
        Text(
          isAndroid
              ? '将在应用内下载并校验安装包，完成后调起系统安装确认。'
              : controller.downloadOnlyMode
              ? '正在应用内下载并校验安装包，校验通过后可打开安装包手动替换。'
              : '将在应用内下载并校验安装包，完成后退出并自动替换当前客户端。',
          style: muted,
        ),
      ];
    } else if (state.phase == SelfUpdatePhase.verifying) {
      cardChildren = [
        Row(
          spacing: 8 * k,
          children: [
            Spinner(size: 15, color: c.mutedFg),
            Expanded(child: Text('正在校验安装包…', style: titleStyle)),
          ],
        ),
        Text(isAndroid ? '正在核对文件大小、校验码、应用标识与签名证书。' : '正在核对文件校验码与数字签名。', style: noteStyle),
      ];
    } else if (state.phase == SelfUpdatePhase.staging) {
      final stagingTitle = isAndroid && (state.message?.trim().isNotEmpty ?? false)
          ? state.message!.trim()
          : (isAndroid ? '正在调起系统安装确认…' : '正在准备更新…');
      cardChildren = [
        Row(
          spacing: 8 * k,
          children: [
            Spinner(size: 15, color: c.mutedFg),
            Expanded(child: Text(stagingTitle, style: titleStyle)),
          ],
        ),
        Text(isAndroid ? '确认安装后系统将覆盖更新应用，已保存的服务器与设置将保留。' : '正在准备新版本文件，请稍候。', style: noteStyle),
        if (isAndroid)
          Wrap(
            crossAxisAlignment: WrapCrossAlignment.center,
            spacing: 8 * k,
            runSpacing: 8 * k,
            children: [
              TapButton(label: '取消', small: true, onPressed: () => unawaited(controller.cancel())),
              releasePageButton(),
            ],
          ),
      ];
    } else if (state.phase == SelfUpdatePhase.permissionRequired) {
      final size = release?.size ?? state.totalBytes;
      cardChildren = [
        Wrap(
          crossAxisAlignment: WrapCrossAlignment.end,
          spacing: 10 * k,
          runSpacing: 2 * k,
          children: [
            Text(_newerTitle(state), style: titleStyle),
            if (size > 0) Text(formatSize(size), style: muted),
          ],
        ),
        Text('安装包已下载并校验通过。首次在应用内更新需在系统设置中允许「Tap Code」安装未知应用，开启后返回即可继续安装，无需重新下载。', style: noteStyle),
        if (controller.actionError case final err? when err.isNotEmpty) _Problem(err, inCard: true),
        Wrap(
          crossAxisAlignment: WrapCrossAlignment.center,
          spacing: 8 * k,
          runSpacing: 8 * k,
          children: [
            TapButton(
              label: '前往系统设置',
              icon: TapIcon.externalLink,
              iconSize: 14,
              primary: true,
              onPressed: () => unawaited(controller.openInstallSettings()),
            ),
            TapButton(label: '继续安装', onPressed: () => unawaited(controller.openInstallSettings())),
            TapButton(label: '取消', onPressed: () => unawaited(controller.cancel())),
            releasePageButton(),
          ],
        ),
      ];
    } else if (state.phase == SelfUpdatePhase.readyToRestart) {
      cardChildren = [
        Row(
          spacing: 6 * k,
          children: [
            TapIconView(TapIcon.circleCheck, size: 15, color: c.success),
            Expanded(child: Text('${_versionLabel(state)} 已就绪', style: titleStyle)),
          ],
        ),
        if (controller.actionError case final err? when err.isNotEmpty) _Problem(err, inCard: true),
        Wrap(
          crossAxisAlignment: WrapCrossAlignment.center,
          spacing: 8 * k,
          runSpacing: 8 * k,
          children: [
            TapButton(
              label: '重新启动以完成更新',
              icon: TapIcon.rotateCw,
              iconSize: 15,
              primary: true,
              onPressed: () => unawaited(controller.applyAndRestart()),
            ),
            TapButton(label: '稍后', onPressed: () => unawaited(controller.deferRestart())),
          ],
        ),
        Text(
          hasRunningSessions ? '重启客户端不会中断正在运行的 CLI 会话，会话由后台保管程序托管，重新打开后自动恢复显示。' : '客户端将退出并重新打开，已保存的服务器与设置将保留。',
          style: noteStyle,
        ),
      ];
    } else if (state.phase == SelfUpdatePhase.restarting) {
      cardChildren = [
        Row(
          spacing: 8 * k,
          children: [
            Spinner(size: 15, color: c.mutedFg),
            Expanded(child: Text('正在重启以完成更新…', style: titleStyle)),
          ],
        ),
        Wrap(
          crossAxisAlignment: WrapCrossAlignment.center,
          spacing: 8 * k,
          runSpacing: 8 * k,
          children: [
            TapButton(label: '重新启动以完成更新', icon: TapIcon.rotateCw, iconSize: 15, primary: true, onPressed: null),
          ],
        ),
      ];
    } else if (state.phase == SelfUpdatePhase.failed) {
      final canRetry = selfUpdateCanRetry(state) && hasSignedRelease;
      final canOpen = selfUpdateCanOpenInstaller(state);
      cardChildren = [
        Text(_newerTitle(state), style: titleStyle),
        _Problem(selfUpdateFailureText(state), inCard: true),
        Wrap(
          crossAxisAlignment: WrapCrossAlignment.center,
          spacing: 8 * k,
          runSpacing: 8 * k,
          children: [
            if (canRetry)
              TapButton(
                label: '重试',
                icon: TapIcon.rotateCw,
                iconSize: 15,
                primary: true,
                onPressed: () => unawaited(
                  controller.startUpdate(
                    release!,
                    downloadOnly: controller.downloadOnlyMode,
                    allowChannelSwitch: isChannelSwitch,
                    resolveDownload: resolveDownload,
                  ),
                ),
              ),
            if (canOpen) TapButton(label: '打开安装包', onPressed: () => unawaited(controller.openInstaller())),
            releasePageButton(),
          ],
        ),
      ];
    } else if (controller.isManualRequired) {
      final canOpen = selfUpdateCanOpenInstaller(state);
      final disallowInAppDownload = controller.manualReasonCode == SelfUpdateErrorCode.downgradeNotSupported;
      final size = release?.size ?? state.totalBytes;
      cardChildren = [
        Wrap(
          crossAxisAlignment: WrapCrossAlignment.end,
          spacing: 10 * k,
          runSpacing: 2 * k,
          children: [
            Text(_newerTitle(state), style: titleStyle),
            if (size > 0) Text(formatSize(size), style: muted),
          ],
        ),
        Text(
          selfUpdateManualReason(
            controller.manualReasonCode,
            fallbackMessage: controller.manualMessage,
            requiredBytes: controller.manualRequiredBytes,
          ),
          style: noteStyle,
        ),
        if (controller.actionError case final err? when err.isNotEmpty) _Problem(err, inCard: true),
        Wrap(
          crossAxisAlignment: WrapCrossAlignment.center,
          spacing: 8 * k,
          runSpacing: 8 * k,
          children: [
            if (canOpen && !disallowInAppDownload)
              TapButton(
                label: '打开安装包',
                icon: TapIcon.externalLink,
                iconSize: 14,
                primary: true,
                onPressed: () => unawaited(controller.openInstaller()),
              )
            else if (hasSignedRelease && !disallowInAppDownload)
              TapButton(
                label: '下载安装包',
                icon: TapIcon.cloudDownload,
                iconSize: 15,
                primary: true,
                onPressed: () => unawaited(
                  controller.startUpdate(
                    release!,
                    downloadOnly: true,
                    allowChannelSwitch: isChannelSwitch,
                    resolveDownload: resolveDownload,
                  ),
                ),
              ),
            releasePageButton(),
          ],
        ),
      ];
    } else {
      // 有新版或跨頻道切換目標且環境預檢可自動更新（或尚未完成預檢時先展示操作按鈕）。
      final size = release?.size ?? 0;
      final targetChName = channelLabel(release?.channel);
      cardChildren = [
        Wrap(
          crossAxisAlignment: WrapCrossAlignment.end,
          spacing: 10 * k,
          runSpacing: 2 * k,
          children: [
            Text(_newerTitle(state), style: titleStyle),
            if (size > 0) Text(formatSize(size), style: muted),
          ],
        ),
        if (widget.impact.hasWarning && release != null)
          _MultiServerCompatWarning(target: release!, impact: widget.impact, onOpenCoreUpdate: widget.onOpenCoreUpdate),
        Wrap(
          crossAxisAlignment: WrapCrossAlignment.center,
          spacing: 8 * k,
          runSpacing: 8 * k,
          children: [
            if (hasSignedRelease && isChannelSwitch && !_confirmSwitch)
              TapButton(
                label: targetChName.isEmpty ? '切换频道' : '切换至$targetChName',
                icon: TapIcon.cloudDownload,
                iconSize: 15,
                primary: true,
                onPressed: () => setState(() => _confirmSwitch = true),
              )
            else if (hasSignedRelease) ...[
              if (isChannelSwitch)
                TapButton(label: '取消', small: true, onPressed: () => setState(() => _confirmSwitch = false)),
              TapButton(
                label: isChannelSwitch ? '确认切换频道' : '更新',
                icon: TapIcon.cloudDownload,
                iconSize: 15,
                primary: true,
                onPressed: () {
                  setState(() => _confirmSwitch = false);
                  unawaited(
                    controller.startUpdate(
                      release!,
                      allowChannelSwitch: isChannelSwitch,
                      resolveDownload: resolveDownload,
                    ),
                  );
                },
              ),
            ],
            releasePageButton(),
          ],
        ),
        Text(
          isChannelSwitch
              ? isAndroid
                    ? '当前客户端为 ${clientChannelVersion(widget.ownVersion, channel: widget.ownChannel)}，目标频道为${targetChName.isEmpty ? '其他频道' : targetChName}。切换将完整核对安装包校验码与签名证书，完成后调起系统安装确认。'
                    : '当前客户端为 ${clientChannelVersion(widget.ownVersion, channel: widget.ownChannel)}，目标频道为${targetChName.isEmpty ? '其他频道' : targetChName}。切换将完整核对校验码与数字签名，完成后退出并替换当前客户端。'
              : isAndroid
              ? '将在应用内下载并校验安装包，完成后调起系统安装确认；覆盖安装后已保存的服务器与设置将保留。'
              : '将在应用内下载并校验安装包，完成后退出并自动替换当前客户端。',
          style: noteStyle,
        ),
      ];
    }

    return SettingsSection(
      title: isChannelSwitch ? '客户端频道切换' : '客户端更新',
      card: false,
      children: [_UpdateCard(topMargin: 0, children: cardChildren)],
    );
  }
}

/// 預設收合的「诊断信息」區塊：排查問題時才展開查看內部建置號與原始版本值，不在一般畫面顯示。
class _ClientDiagnostics extends StatefulWidget {
  const _ClientDiagnostics({
    this.title = '客户端诊断信息',
    required this.platform,
    required this.version,
    required this.build,
    this.channel,
  });

  final String title;
  final String platform;
  final String version;
  final String build;
  final String? channel;

  @override
  State<_ClientDiagnostics> createState() => _ClientDiagnosticsState();
}

class _ClientDiagnosticsState extends State<_ClientDiagnostics> {
  var _open = false;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final chLabel = channelLabel(widget.channel);
    return SettingsSection(
      children: [
        SettingsEntry(
          title: widget.title,
          icon: _open ? TapIcon.chevronUp : TapIcon.chevronDown,
          onTap: () => setState(() => _open = !_open),
        ),
        if (_open) ...[
          FactRow(label: '平台标识', value: widget.platform),
          FactRow(label: '版本值', value: widget.version.isEmpty ? '开发构建' : widget.version),
          FactRow(label: '所属频道', value: chLabel.isEmpty ? '未指定' : chLabel, missing: chLabel.isEmpty),
          FactRow(label: '内部构建号', value: widget.build.isEmpty ? '未记录' : widget.build, missing: widget.build.isEmpty),
          FactRow(label: '接口兼容等级', value: '客户端 L$effectiveClientApiLevel · 要求执行内核 ≥ L$effectiveMinCoreLevel'),
          Padding(
            padding: EdgeInsets.fromLTRB(setX * k, 6 * k, setX * k, 10 * k),
            child: Text('内部构建号与接口兼容等级仅用于版本比对与问题排查。', style: TapText.sans(11.1429, height: 16.7143, color: c.mutedFg)),
          ),
        ],
      ],
    );
  }
}

/// 單條版本相容警告／提示框（用於用戶端更新前阻斷、多伺服器影響提醒與執行內核防自鎖警告）。
class _CompatAlertBanner extends StatelessWidget {
  const _CompatAlertBanner({
    required this.tone,
    required this.message,
    this.actionLabel,
    this.onAction,
    this.actions = const [],
  });

  final MetricTone tone;
  final String message;
  final String? actionLabel;
  final VoidCallback? onAction;

  /// 多個按鈕（例如每台不相容的伺服器各一個），排在 [actionLabel] 之後。
  final List<({String label, VoidCallback onTap})> actions;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final color = tone == MetricTone.destructive ? c.destructive : c.warning;
    return Semantics(
      liveRegion: tone == MetricTone.destructive,
      child: Container(
        padding: EdgeInsets.symmetric(horizontal: 10 * k, vertical: 8 * k),
        decoration: BoxDecoration(
          color: c.muted,
          border: Border.all(color: color.withValues(alpha: 0.45), width: 1),
          borderRadius: BorderRadius.circular(TapSizes.radiusSm * k),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          spacing: 8 * k,
          children: [
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              spacing: 7 * k,
              children: [
                Padding(
                  padding: EdgeInsets.only(top: 2 * k),
                  child: TapIconView(
                    tone == MetricTone.destructive ? TapIcon.circleAlert : TapIcon.info,
                    size: 14 * k,
                    color: color,
                  ),
                ),
                Expanded(
                  child: Text(
                    message,
                    style: TapText.sans(
                      11.6071,
                      height: 17.5,
                      color: tone == MetricTone.destructive ? c.destructive : c.fg,
                    ),
                  ),
                ),
              ],
            ),
            if ((actionLabel != null && onAction != null) || actions.isNotEmpty)
              Wrap(
                spacing: 8 * k,
                runSpacing: 8 * k,
                children: [
                  if (actionLabel != null && onAction != null)
                    TapButton(label: actionLabel!, small: true, onPressed: onAction),
                  for (final action in actions) TapButton(label: action.label, small: true, onPressed: action.onTap),
                ],
              ),
          ],
        ),
      ),
    );
  }
}

/// 多台伺服器在用戶端更新／切換頻道後的相容影響提示。
class _MultiServerCompatWarning extends StatelessWidget {
  const _MultiServerCompatWarning({required this.target, required this.impact, this.onOpenCoreUpdate});

  final ClientRelease target;
  final ClientUpdateImpact impact;

  /// 把「执行内核更新」的管理目標換成那一台並捲過去；獨立面板沒有這一段時是 null。
  final void Function(String serverId)? onOpenCoreUpdate;

  @override
  Widget build(BuildContext context) {
    final targetLabel = versionWithChannel(target.version, channel: target.channel);
    final list = impact.incompatibleServers
        .map((s) {
          final ver = versionWithChannel(s.version, channel: s.compat.channel);
          return ver.isEmpty ? s.name : '${s.name}（$ver）';
        })
        .join('、');
    final minHint = target.minCoreVersion != null && target.minCoreVersion!.isNotEmpty
        ? '（需要执行内核 ${target.minCoreVersion} 及以上）'
        : '';
    // 只有執行內核太舊的那幾台更新執行內核才有用；每台一個按鈕，按下去換成那一台。
    final open = onOpenCoreUpdate;
    final updatable = [
      for (final server in impact.incompatibleServers)
        if (clientBlockOf(target, server.compat) == ClientBlockKind.coreTooOld) server,
    ];
    return _CompatAlertBanner(
      tone: MetricTone.warning,
      message: '更新或切换至客户端 $targetLabel 后，以下已连接的服务器可能不再兼容$minHint：$list。建议先更新这些执行内核。',
      actions: [
        if (open != null)
          for (final server in updatable)
            (
              label: impact.incompatibleServers.length == 1 ? '前往更新执行内核' : '前往更新「${server.name}」',
              onTap: () => open(server.id),
            ),
      ],
    );
  }
}

class UpdatePage extends StatefulWidget {
  const UpdatePage({
    super.key,
    this.directApi = _directApi,
    this.webAppOverride,
    this.pageUriOverride,
    this.webOriginApi,
  });

  final Api Function(Server server) directApi;

  /// 供測試覆寫是否為網頁版；正式環境預設為 null（依 [isWebApp] 判斷）。
  final bool? webAppOverride;

  /// 供測試覆寫啟動頁面網址；正式環境預設為 null（依 [pageUri] 取得）。
  final Uri? pageUriOverride;

  /// 供測試覆寫網頁同源管理 API 建構函式；正式環境一律使用頁面同源位址與部署子路徑。
  final Api Function(String origin, String base, Server root)? webOriginApi;

  static Api _directApi(Server server) => Api(server.connectAddress, server.token, '/api/v1', server.transport);

  @override
  State<UpdatePage> createState() => _ServiceTargetState();
}

/// 「版本与更新」的兩個標籤頁：這個客戶端（網頁版是網頁端），與所連接伺服器的執行內核。
enum UpdateTab { client, core }

/// 設定項所在的標籤頁：搜尋結果與各處的「前往更新…」帶著設定項打開這一頁時，照它切過去。
UpdateTab? updateTabOf(String? itemId) => switch (itemId) {
  'client-about' => UpdateTab.client,
  'update-now' ||
  'release-notes' ||
  'update-channel' ||
  'dev-env' ||
  'version' ||
  'rollback' ||
  'service-lifecycle' => UpdateTab.core,
  _ => null,
};

/// 設定開著時看的是哪一個標籤頁：換查看的伺服器會重建這一頁，照它接著看同一頁。
final _shownTab = Expando<UpdateTab>('updateTab');

/// 標籤頁開頭的一行：這一頁影響誰（執行內核寫是哪一台）。
class _ScopeLine extends StatelessWidget {
  const _ScopeLine(this.text);

  final String text;

  @override
  Widget build(BuildContext context) =>
      Text(text, style: TapText.sans(11.6071, height: 17.5, color: TapTheme.colorsOf(context).mutedFg));
}

/// 「前往更新执行内核」要換查看的伺服器時記下要前往哪一台（伺服器 ID），由重建後的「版本与更新」頁接手。
final _pendingCoreJump = Expando<String>('pendingCoreJump');

class _ServiceTargetState extends State<UpdatePage> {
  String? _picked;
  String? _pickedName;
  bool _localService = false;
  final _tabsKey = GlobalKey();
  UpdateTab? _tab;
  var _highlightSeq = 0;
  var _confirmTriggerSeq = 0;

  void _select(UpdateTab tab) {
    _shownTab[SettingsScope.read(context)] = tab;
    if (_tab != tab) setState(() => _tab = tab);
  }

  /// 頁面裡的「前往更新…」：換到那一個標籤頁，並回到頁面開頭（按鈕多半在頁面下方）。
  void _goTo(UpdateTab tab) {
    _select(tab);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final ctx = _tabsKey.currentContext;
      if (!mounted || ctx == null || !ctx.mounted) return;
      unawaited(Scrollable.ensureVisible(ctx, duration: TapMotion.normal, curve: tapEase));
    });
  }

  /// 沒有指定時先看哪一頁：只有執行內核有更新時看執行內核，其他時候看客戶端。
  UpdateTab _initialTab(SettingsController controller) =>
      !_clientHasUpdate(controller, controller.clientRelease) && _coreHasUpdate(controller)
      ? UpdateTab.core
      : UpdateTab.client;

  bool _clientHasUpdate(SettingsController controller, ClientRelease? release) =>
      release != null ||
      (isWebApp && (ClientUpdate.instance.ready || (controller.pageWebUpdate?.hasUpdateNotice ?? false)));

  /// 根伺服器的執行內核有更新（與會話欄底部那一行同一份摘要）；看其他伺服器時不知道，不提示。
  bool _coreHasUpdate(SettingsController controller) =>
      !controller.viewingRelay && _rootFeed(controller).notice(DateTime.now().millisecondsSinceEpoch) is! NoticeNone;

  UpdateFeed _rootFeed(SettingsController controller) =>
      updateFeedOf(controller.localApi, backendId: controller.local.server.id);

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final controller = SettingsScope.of(context);
    _tab ??= _shownTab[controller] ?? _initialTab(controller);
    // 搜尋結果或別頁帶著設定項過來：切到那一項所在的標籤頁，定位與高亮由那一項自己做（[SettingAnchor]）。
    if (_highlightSeq != controller.highlightSeq) {
      _highlightSeq = controller.highlightSeq;
      if (controller.highlightId == 'update-all-confirm') {
        _confirmTriggerSeq++;
      } else if (updateTabOf(controller.highlightId) case final tab?) {
        _tab = tab;
        _shownTab[controller] = tab;
      }
    }
    // 「前往更新执行内核」換了查看的伺服器時，設定頁以新的 key 重建這一頁：由新的這一頁接手換管理目標。
    final pending = _pendingCoreJump[controller];
    if (pending == null) return;
    _pendingCoreJump[controller] = null;
    _openCoreUpdateFor(pending);
  }

  /// 相容提醒的「前往更新执行内核」：先把管理目標換成不相容的那一台（[serverId]）再切到執行內核。根伺服器與這台裝置
  /// 記住的直連伺服器在「管理目标」裡選（經中轉查看時先回到根伺服器），經根伺服器中轉的那台改成查看那台。
  void _openCoreUpdateFor(String serverId) {
    final controller = SettingsScope.read(context);
    final root = controller.local.server;
    final direct = [root, ...controller.servers.list].where((server) => server.id == serverId).firstOrNull;
    final relay = direct == null && controller.connected.any((remote) => remote.id == serverId);
    final nextViewed = direct != null ? null : (relay ? serverId : controller.viewed);
    if (nextViewed != controller.viewed) {
      // 換查看的伺服器會讓設定頁重建這一頁，這一頁之後的 setState 不會生效。
      _pendingCoreJump[controller] = serverId;
      controller.pick(nextViewed);
      return;
    }
    if (direct != null) {
      setState(() {
        _localService = false;
        _picked = direct.id;
        _pickedName = direct.name.isEmpty ? direct.displayAddress : direct.name;
      });
    }
    _goTo(UpdateTab.core);
  }

  @override
  Widget build(BuildContext context) {
    final controller = SettingsScope.of(context);
    final web = widget.webAppOverride ?? debugSelfUpdateIsWeb ?? isWebApp;
    final clientVerText = ownClientVersionText(controller.localInfo, web: web);
    final scopedInfo = controller.scopedInfo;
    final coreVerRaw = scopedInfo?.version;
    final coreVerText = coreVerRaw != null && coreVerRaw.trim().isNotEmpty
        ? versionWithChannel(coreVerRaw, channel: scopedInfo?.compat.channel)
        : (controller.scopedError != null || controller.relayUnavailable != null
              ? '暂未连接'
              : (scopedInfo == null ? '正在读取…' : '开发模式'));
    final serverName = controller.serverScopeName;

    // 網頁版只管理提供這個網頁的同源執行內核（含部署子路徑，排除 /servers/{id}/api/…）；
    // 若無法確認來源、目前工作區連線並非同源或缺少受驗證 backendId，一律不顯示管理選項，絕不退回中轉。
    // 網頁端更新與執行內核管理兩頁用同一個同源 Api，且同一個工作區裡同一組（同源位址、API 前綴、身分、憑據）
    // 只有一份網頁端更新狀態：重建畫面不再建新的 Api，網頁端區塊不重讀、下載進度的輪詢只有一條，與側欄、頂欄的提示同一份。
    String? webProblem;
    WebUpdateFeed? webFeed;
    var webKey = '';
    var expectedBackendId = '';
    var webNearby = false;
    if (web) {
      final root = controller.local.server;
      final sameOrigin = webCoreOriginApi(widget.pageUriOverride ?? pageUri);
      if (sameOrigin == null) {
        webProblem = '无法确认当前页面的执行内核来源，已隐藏管理选项。';
      } else if (!isSameWebOrigin(root.connectAddress, sameOrigin.origin)) {
        webProblem = '网页客户端仅支持管理提供当前页面的执行内核，无法将其他会话服务器作为管理目标。';
      } else {
        expectedBackendId = root.id.isNotEmpty ? root.id : (controller.localInfo?.backendId ?? '');
        if (expectedBackendId.isEmpty) {
          webProblem = '尚未确认当前执行内核的身份标识，暂不显示管理选项。';
        } else {
          webNearby = root.activeRoute is NearbyServerRoute;
          // O-2：鍵值含 origin、base、backendId、路由與憑據版本，同一台換憑據或位址時重建新 Api。
          webKey = 'web:${sameOrigin.origin}:${sameOrigin.base}:$expectedBackendId:$webNearby:${root.token.hashCode}';
          webFeed = sharedWebUpdateFeed(
            controller.localApi,
            origin: sameOrigin.origin,
            base: sameOrigin.base,
            backendId: expectedBackendId,
            token: root.token,
            createApi: () => widget.webOriginApi != null
                ? widget.webOriginApi!(sameOrigin.origin, sameOrigin.base, root)
                : Api(sameOrigin.origin, root.token, sameOrigin.base, root.transport),
          );
        }
      }
    }

    Widget coreSection;
    // 執行內核那一頁管理的是哪一台；標籤上的版本與更新提示只對應目前查看的伺服器，管理目標換成別台時不寫。
    var coreTarget = serverName.isEmpty ? '当前工作区' : serverName;
    var otherTarget = false;

    if (controller.viewingRelay) {
      final unavailable = controller.relayUnavailable;
      final allowRelayAdmin = scopedInfo?.can('relayAdmin') == true;
      if (unavailable != null) {
        coreSection = SettingsEmpty(unavailable, inCard: false);
      } else if (scopedInfo == null && controller.scopedError != null) {
        coreSection = SettingsEmpty('读取失败：${controller.scopedError}', inCard: false);
      } else if (scopedInfo == null) {
        coreSection = const SettingsLoading();
      } else {
        coreSection = _ServiceDetails(
          key: ValueKey('relay:${controller.viewed}:$allowRelayAdmin'),
          allowRelayAdmin: allowRelayAdmin,
          onOpenClientUpdate: () => _goTo(UpdateTab.client),
        );
      }
    } else if (web) {
      if (webFeed == null) {
        coreSection = SettingsEmpty(webProblem ?? '无法确认当前页面的执行内核来源，已隐藏管理选项。', inCard: false);
      } else {
        coreSection = _ServiceDetails(
          key: ValueKey(webKey),
          apiOverride: webFeed.api,
          verifiedBackendId: expectedBackendId,
          allowLifecycle: true,
          restrictedLan: webNearby,
          requireVerifiedBackendId: true,
          useWorkspaceSpace: true,
          isWebClient: true,
          onOpenClientUpdate: () => _goTo(UpdateTab.client),
        );
      }
    } else {
      final root = controller.local.server;
      final targets = [root, ...controller.servers.list.where((server) => server.id != root.id)];
      final selected = _picked ?? root.id;
      final target = targets.where((server) => server.id == selected).firstOrNull;
      String label(Server server) => server.name.isEmpty ? server.displayAddress : server.name;
      final localHost = LocalService.supported;
      final showLocal = localHost && _localService;
      final name = showLocal
          ? '本机执行内核'
          : target == null
          ? _pickedName ?? '已移除的服务器'
          : label(target);
      final other = target != null && target.id != root.id ? target : null;
      final isNearby = target?.activeRoute is NearbyServerRoute;
      if (showLocal || other != null || target == null) {
        coreTarget = name;
        otherTarget = true;
      }
      coreSection = SettingsSections(
        children: [
          if (localHost || targets.length > 1 || target == null)
            SettingsSection(
              title: '管理目标',
              note: '更换管理目标不会切换当前会话。',
              children: [
                Builder(
                  builder: (anchor) => SettingsEntry(
                    icon: TapIcon.server,
                    title: name,
                    label: '选择管理目标：$name',
                    meta: showLocal
                        ? [LocalService.hostLabel, '离线可用']
                        : [
                            if (target != null && target.displayAddress.isNotEmpty) target.displayAddress,
                            if (selected == root.id) '当前工作区',
                            if (isNearby) '附近连接（仅查看）',
                          ],
                    onTap: () {
                      final rect = overlayRect(anchor);
                      showContextMenu(
                        anchor,
                        x: rect.left,
                        y: rect.bottom + 4,
                        items: [
                          if (localHost)
                            MenuEntry(
                              id: 'local-service',
                              label: '本机执行内核',
                              icon: showLocal ? TapIcon.check : TapIcon.server,
                              run: () => setState(() => _localService = true),
                            ),
                          for (final server in targets)
                            MenuEntry(
                              id: server.id,
                              label: label(server),
                              icon: !showLocal && selected == server.id ? TapIcon.check : TapIcon.server,
                              run: () => setState(() {
                                _localService = false;
                                _picked = server.id;
                                _pickedName = label(server);
                              }),
                            ),
                        ],
                      );
                    },
                  ),
                ),
              ],
            ),
          if (showLocal)
            LocalServicePanel(embedded: true, servers: controller.servers)
          else if (target == null)
            const SettingsEmpty('这台服务器的直连配置已移除。请选择其他管理目标。', inCard: false)
          else
            _ServiceDetails(
              // O-2：同一台修改網址、路由或憑據時重建頁面與新的 Api。
              key: ValueKey(
                'native:${target.id}:${target.connectAddress}:${target.activeRouteKey ?? ''}:$isNearby:${target.token.hashCode}',
              ),
              target: other,
              directApi: widget.directApi,
              allowLifecycle: false,
              restrictedLan: isNearby,
              selected: () => !_localService && (_picked ?? root.id) == selected,
              onOpenClientUpdate: () => _goTo(UpdateTab.client),
            ),
        ],
      );
    }

    final tab = _tab ?? UpdateTab.client;
    final touch = UiScale.touchOf(context);
    return SettingsSections(
      gap: 14,
      children: [
        Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            UpdateAllHeaderSection(
              feed: _rootFeed(controller),
              web: web,
              serverName: serverName,
              isOtherTarget: otherTarget || controller.viewingRelay,
              confirmTriggerSeq: _confirmTriggerSeq,
              onOpenClientTab: () => _goTo(UpdateTab.client),
              onOpenCoreTab: () => _goTo(UpdateTab.core),
            ),
            WatchClientRelease(
              builder: (context, release) => ListenableBuilder(
                listenable: _rootFeed(controller),
                builder: (context, _) {
                  final c = TapTheme.colorsOf(context);
                  final k = cssPx(context);
                  final newer = {
                    if (_clientHasUpdate(controller, release)) UpdateTab.client,
                    if (!otherTarget && _coreHasUpdate(controller)) UpdateTab.core,
                  };
                  final versions = {
                    UpdateTab.client: bareVersion(clientVerText),
                    if (!otherTarget) UpdateTab.core: bareVersion(coreVerText),
                  };
                  String label(UpdateTab id) => switch (id) {
                    UpdateTab.client => web ? '网页客户端' : '客户端',
                    UpdateTab.core => '执行内核',
                  };
                  return UnderlineTabs<UpdateTab>(
                    key: _tabsKey,
                    label: '版本与更新的分页',
                    tabs: [for (final id in UpdateTab.values) (id, label(id))],
                    value: tab,
                    onSelect: _select,
                    minHeight: touch ? 40 : null,
                    tabKey: (id) => ValueKey('update-tab:${id.name}'),
                    spoken: (id) => [label(id), ?versions[id], if (newer.contains(id)) '有新版本'].join('，'),
                    trailing: (id) => Row(
                      mainAxisSize: MainAxisSize.min,
                      spacing: 5 * k,
                      children: [
                        if (versions[id] case final version?)
                          Text(
                            version,
                            style: TapText.sans(
                              11.1429,
                              height: 16.7,
                              color: c.mutedFg,
                            ).copyWith(fontFeatures: const [FontFeature.tabularFigures()]),
                          ),
                        if (newer.contains(id))
                          Container(
                            key: ValueKey('update-tab-dot:${id.name}'),
                            width: 6 * k,
                            height: 6 * k,
                            decoration: BoxDecoration(color: c.brandFill, shape: BoxShape.circle),
                          ),
                      ],
                    ),
                  );
                },
              ),
            ),
          ],
        ),
        // 兩頁都保持掛載：換標籤頁時，下載進度、填到一半的開發環境與等待中的確認都留著。
        Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            for (final (id, child) in [
              (
                UpdateTab.client,
                SettingAnchor(
                  ids: const {'client-about'},
                  child: ClientAboutPage(
                    webAppOverride: web,
                    // 經附近連接時後端連讀取都拒絕：直接說明，不讀狀態（與執行內核那一頁一致）。
                    webUpdateFeed: webNearby ? null : webFeed,
                    webUpdateUnsupported: webNearby ? '当前通过附近连接访问，不支持更新网页客户端。请使用直接连接或 tailnet 访问。' : null,
                    onOpenCoreUpdate: _openCoreUpdateFor,
                  ),
                ),
              ),
              (
                UpdateTab.core,
                SettingsSections(gap: 14, children: [_ScopeLine('$coreTarget · 影响此服务器的所有设备与会话'), coreSection]),
              ),
            ])
              Offstage(
                key: ValueKey('update-pane:${id.name}'),
                offstage: id != tab,
                child: TickerMode(
                  enabled: id == tab,
                  child: ExcludeFocus(excluding: id != tab, child: child),
                ),
              ),
          ],
        ),
      ],
    );
  }
}

class _ServiceDetails extends StatefulWidget {
  const _ServiceDetails({
    super.key,
    this.target,
    this.selected,
    this.directApi = UpdatePage._directApi,
    this.apiOverride,
    this.verifiedBackendId,
    this.allowLifecycle = false,
    this.allowRelayAdmin = false,
    this.restrictedLan = false,
    this.requireVerifiedBackendId = false,
    this.useWorkspaceSpace = false,
    this.isWebClient = false,
    this.onOpenClientUpdate,
  });

  final Server? target;
  final bool Function()? selected;
  final Api Function(Server server) directApi;
  final Api? apiOverride;
  final String? verifiedBackendId;
  final bool allowLifecycle;
  final bool allowRelayAdmin;
  final bool restrictedLan;
  final bool requireVerifiedBackendId;
  final bool useWorkspaceSpace;
  final bool isWebClient;
  final VoidCallback? onOpenClientUpdate;

  @override
  State<_ServiceDetails> createState() => _UpdatePageState();
}

class _UpdatePageState extends State<_ServiceDetails> {
  late final SettingsController _controller = SettingsScope.read(context);
  late final Api _api =
      widget.apiOverride ?? (widget.target == null ? _controller.scopedApi : widget.directApi(widget.target!));
  late final bool _direct = !_controller.viewingRelay;
  late final bool _canManage = _direct || widget.allowRelayAdmin;
  late final String? _expectedBackendId = _direct
      ? (widget.verifiedBackendId ?? (widget.target ?? _controller.local.server).id)
      : null;
  late final RemoteServiceManager _manager = RemoteServiceManager(
    _api,
    direct: _direct,
    allowRelayAdmin: widget.allowRelayAdmin,
    backendId: _expectedBackendId,
    allowLifecycle: widget.allowLifecycle,
    restrictedLan: widget.restrictedLan,
    requireVerifiedBackendId: widget.requireVerifiedBackendId,
    isCurrent: () => _current && _controller.viewingRelay != _direct,
  );
  ServerSpace? get _space => (widget.useWorkspaceSpace || widget.target == null) && _direct ? _controller.local : null;

  /// 同源管理 API 與工作區使用相同路徑前綴時，共用工作區 WebSocket 更新推送（M-1）；
  /// 子路徑不同時不依賴工作區 WS，交由頁面自行輪詢同源端點。
  bool get _sharesSpaceFeed {
    final space = _space;
    if (space == null || widget.restrictedLan) return false;
    return widget.apiOverride == null || widget.apiOverride!.base == space.api.base;
  }

  bool get _useWs => _sharesSpaceFeed && _space?.wsUpdate == true;
  UpdateFeed? _feed;
  var _syncingFeed = false;
  Link? _lastLink;
  var _loading = false;
  ServiceSnapshot? _snapshot;
  bool get _current =>
      mounted &&
      (widget.selected?.call() ?? true) &&
      (widget.target == null || _controller.servers.list.contains(widget.target));

  UpdateStatus? get _status => _snapshot?.update;
  String? _readError;
  var _failures = 0;
  Timer? _timer;

  /// 正在做的：check、download、apply、rollback、restart、channel、stop、uninstall。
  String? _busy;

  /// 換成「确定重启」「确定换回」的那一顆（0.6 秒後才按得下）。
  String? _confirm;
  var _armed = false;
  var _checkingImpact = false;
  Timer? _confirmTimer;
  Timer? _armTimer;

  /// 正在執行的會話、其中正在工作的、重啟時會結束的（確認時讀一次）。
  ({int running, int busy, int ending})? _impact;

  /// 這裡按的換版本換成哪一版、要不要重啟：後端重啟、讀不到狀態的那幾秒照它寫。
  ({String kind, String? target, bool restart})? _pressed;
  String? _error;

  /// 停止／卸載流程狀態：讀取影響、展開確認卡、實例名輸入、送出前記下的目標與復原指示。
  ServiceAction? _impactLoading;
  ServiceAction? _lifecycleAction;
  ServiceImpact? _lifecycleImpact;
  String? _lifecycleError;
  var _lifecycleConflict = false;
  ServiceLifecycleRecord? _lifecycleRecord;

  /// 網頁同源必須由 `/info` 驗證成功才為 true；單純收到更新推送不得恢復此旗標。
  var _infoVerified = false;
  final _lifecycleBoxKey = GlobalKey();
  final _uninstallName = TextEditingController();
  final _uninstallFocus = FocusNode();

  /// 開發版頻道私有倉庫與 GitHub 權杖表單狀態（權杖只在送出時傳給直連後端，送出後即清空，絕不持久化於前端）。
  var _editingDev = false;
  var _showDevToken = false;
  var _devRepoSynced = false;
  String? _optimisticChannel;
  String? _devError;
  final _devRepo = TextEditingController();
  final _devToken = TextEditingController();

  bool _isDevUnlocked(UpdateStatus data) {
    if (data.dev != null) return data.dev!.isUnlocked;
    if (data.channel == 'dev') return true;
    final serverId = _expectedBackendId ?? '';
    if (serverId.isNotEmpty) {
      final cached = _controller.prefs.serverDevUnlocked(serverId);
      if (cached != null) return cached;
    }
    return _feed?.summary?.dev?.isUnlocked ?? false;
  }

  void _trySeedFromCachedFeed() {
    if (_snapshot != null ||
        !_direct ||
        widget.target != null ||
        widget.restrictedLan ||
        widget.requireVerifiedBackendId) {
      return;
    }
    final summary = _feed?.summary;
    final info = _controller.localInfo;
    if (summary == null) return;
    final seededUpdate = UpdateStatus(
      available: summary.available,
      migrate: summary.migrate,
      channel: summary.channel.isNotEmpty ? summary.channel : (info?.compat.channel ?? 'stable'),
      dev: summary.dev,
      channels: summary.channels,
      installed: InstalledParts(
        version: _feed?.installedVersion ?? info?.version,
        channel: info?.compat.channel ?? (summary.channel.isNotEmpty ? summary.channel : null),
      ),
      latest: summary.latest,
      download: summary.download,
      job: summary.job,
    );
    _snapshot = ServiceSnapshot(
      phase: ServicePhase.running,
      actions: {
        ServiceAction.status,
        if (summary.available) ...{
          ServiceAction.check,
          ServiceAction.channel,
          ServiceAction.devEnv,
          ServiceAction.download,
          ServiceAction.apply,
        },
      },
      version: seededUpdate.installed.version ?? '',
      info: info,
      update: seededUpdate,
    );
    if (summary.dev != null && summary.dev!.repo.isNotEmpty) {
      _devRepo.text = summary.dev!.repo;
      _devRepoSynced = true;
    }
  }

  /// 本次提交中、已收到 202 或當次結果不明時鎖定同一台的其他維護操作；
  /// 離開頁面再回來且從本機讀回的「未收到 202」紀錄（restoredUnknown）顯示結果未知與關閉鍵，不長期上鎖。
  bool get _lifecycleLocked => _lifecycleRecord != null && !_lifecycleRecord!.restoredUnknown;

  /// 本機保存停止／卸載提交紀錄與側欄鎖定共用的鍵值（以同源位址前綴與 backendId 區分，不含憑據與確認碼）。
  String? get _lifecycleStorageKey {
    if (!widget.allowLifecycle) return null;
    return serviceLifecycleStorageKeyForApi(_api, backendId: _expectedBackendId, webAppOverride: false);
  }

  void _persistLifecycleRecord(ServiceLifecycleRecord? record, {bool transientLock = false}) {
    final key = _lifecycleStorageKey;
    if (key == null) return;
    _controller.prefs.setServiceLifecycleRecord(key, record?.toJson(), transientLock: transientLock);
  }

  void _scrollLifecycleIntoView() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final box = _lifecycleBoxKey.currentContext;
      if (box == null || !box.mounted) return;
      Scrollable.ensureVisible(
        box,
        duration: TapMotion.normal,
        curve: tapEase,
        alignmentPolicy: ScrollPositionAlignmentPolicy.keepVisibleAtEnd,
      );
    });
  }

  @override
  void initState() {
    super.initState();
    // 恢復離開本頁前尚未關閉的停止／卸載提交紀錄與復原指示；若已知重開則直接清除。
    if (_lifecycleStorageKey case final key?) {
      final restored = ServiceLifecycleRecord.fromJson(_controller.prefs.serviceLifecycleRecord(key));
      if (restored != null) {
        final knownBootedAt = _space?.bootedAt ?? _space?.info?.bootedAt;
        if (restored.recoveredAt(knownBootedAt)) {
          _persistLifecycleRecord(null);
        } else {
          _lifecycleRecord = restored;
        }
      }
    }
    // M-1：目前工作區根伺服器透過事件連線接收進度與重啟恢復；掛在 space.api 上共用推送 feed，
    // 確保網頁版另建同源 Api 物件時也能即時收到 WS 更新推送，不重複開定時輪詢。
    if (_space case final space?) {
      _lastLink = space.link;
      space.addListener(_onSpaceChanged);
      if (_sharesSpaceFeed) {
        _feed = updateFeedOf(space.api, backendId: space.server.id)..addListener(_onUpdatePush);
      }
    }
    _trySeedFromCachedFeed();
    // 這一頁跟著所選伺服器重建，避免切換時把原本頁面的狀態用到另一台。
    _load();
  }

  @override
  void dispose() {
    _space?.removeListener(_onSpaceChanged);
    _feed?.removeListener(_onUpdatePush);
    _timer?.cancel();
    _confirmTimer?.cancel();
    _armTimer?.cancel();
    _uninstallName.dispose();
    _uninstallFocus.dispose();
    _devRepo.dispose();
    _devToken.dispose();
    super.dispose();
  }

  void _onSpaceChanged() {
    final space = _space;
    if (space == null || !_current) return;
    if (_useWs && _timer != null) {
      _timer?.cancel();
      _timer = null;
    }
    final previous = _lastLink;
    _lastLink = space.link;
    // 重要：停止／卸載提交後，WebSocket 斷線絕不可當成操作成功；只在使用者重啟後重新上線時重讀核對。
    if (previous != Link.online &&
        space.link == Link.online &&
        (_pressed != null ||
            _readError != null ||
            _lifecycleRecord != null ||
            (_status?.job?.running ?? false) ||
            _status?.download.state == 'running')) {
      unawaited(_load());
    }
  }

  void _onUpdatePush() {
    if (_syncingFeed) return;
    final feed = _feed;
    final summary = feed?.summary;
    if (feed == null || summary == null || !_current) return;
    if (_useWs) {
      _timer?.cancel();
      _timer = null;
    }
    final snapshot = _snapshot;
    final current = snapshot?.update;
    if (snapshot == null || current == null) {
      if (!_loading) unawaited(_load());
      return;
    }
    final jobSettled =
        ((current.job?.running ?? false) && !(summary.job?.running ?? false)) ||
        (summary.job != null &&
            !summary.job!.running &&
            (current.job?.startedAt != summary.job!.startedAt || current.job?.exit != summary.job!.exit));
    final downloadSettled = current.download.state == 'running' && summary.download.state != 'running';
    final latestChanged =
        summary.latest?.version != current.latest?.version ||
        summary.latest?.newer != current.latest?.newer ||
        summary.latest?.webClient?.version != current.latest?.webClient?.version ||
        summary.latest?.webClient?.newer != current.latest?.webClient?.newer ||
        summary.latest?.webClient?.blocked != current.latest?.webClient?.blocked ||
        summary.latest?.webClient?.minCore != current.latest?.webClient?.minCore;
    final versionChanged = feed.installedVersion != null && feed.installedVersion != current.installed.version;
    final pressedSettled = _pressed != null && !(summary.job?.running ?? false) && (jobSettled || versionChanged);
    if (jobSettled || downloadSettled || latestChanged || versionChanged || pressedSettled) {
      unawaited(_load());
      return;
    }
    setState(() {
      _snapshot = _manager.mergeSummary(snapshot, summary);
      // 網頁同源尚未重新驗證 /info 前，不清除讀取失敗提示，保留「重新读取」入口。
      if (!widget.requireVerifiedBackendId || _infoVerified) {
        _readError = null;
        _failures = 0;
      }
    });
  }

  String _targetDisplayName(BackendInfo? info) {
    final target = widget.target ?? _controller.local.server;
    if (target.name.isNotEmpty && target.name != '本机') return target.name;
    if (info?.name != null && info!.name!.isNotEmpty) return info.name!;
    if (info?.host != null && info!.host!.isNotEmpty) return info.host!;
    if (target.displayAddress.isNotEmpty) return target.displayAddress;
    return '当前执行内核';
  }

  void _syncSharedDevAndFeed(UpdateStatus? update) {
    if (update == null || !_current) return;
    final serverId = _expectedBackendId ?? '';
    if (serverId.isNotEmpty) {
      if (update.dev != null) {
        _controller.prefs.setServerDevUnlocked(serverId, update.dev!.isUnlocked);
      } else if (update.channel == 'dev') {
        _controller.prefs.setServerDevUnlocked(serverId, true);
      }
    }
    if (_sharesSpaceFeed &&
        _space != null &&
        update.available &&
        (update.latest != null || update.dev != null || update.channels.isNotEmpty)) {
      _syncingFeed = true;
      try {
        updateFeedOf(_space!.api, backendId: _space!.server.id).syncFromStatus(update);
      } finally {
        _syncingFeed = false;
      }
    }
  }

  /// 讀狀態；舊後端或非目前根伺服器下載時每秒、換版本時每 2 秒再讀；支援 wsUpdate 時交由事件連線推送。
  Future<void> _load() async {
    if (_loading) return;
    _loading = true;
    _timer?.cancel();
    try {
      final status = await _manager.read();
      if (!_current) return;
      _syncSharedDevAndFeed(status.update);
      final newBootedAt = status.info?.bootedAt;
      final record = _lifecycleRecord;
      // 無論停止後啟動或卸載後以同 backendId 重裝，讀到新的啟動時間即自動清除舊提交紀錄與側欄鎖定。
      final recoveredAfterRestart = record != null && record.recoveredAt(newBootedAt);
      if (recoveredAfterRestart) {
        _persistLifecycleRecord(null);
      }
      setState(() {
        _snapshot = status;
        _readError = null;
        _infoVerified = true;
        _failures = 0;
        if (!_devRepoSynced && status.update?.dev != null) {
          _devRepo.text = status.update!.dev!.repo;
          _devRepoSynced = true;
        }
        if (recoveredAfterRestart) {
          _lifecycleRecord = null;
          _lifecycleError = null;
        }
      });
    } catch (failure) {
      if (!_current) return;
      final mismatch = isServiceIdentityMismatch(failure);
      setState(() {
        _failures++;
        _readError = failure is ApiError ? failure.message : '无法读取内核信息';
        if (widget.requireVerifiedBackendId) _infoVerified = false;
        if (widget.target != null || mismatch) {
          _snapshot = null;
          _confirm = null;
          _lifecycleImpact = null;
          _lifecycleAction = null;
        } else if (widget.requireVerifiedBackendId) {
          // 網頁同源後續驗證 /info 失敗時，收起尚未送出的確認卡並隱藏停止／卸載入口，直到重讀 /info 成功。
          _lifecycleImpact = null;
          _lifecycleAction = null;
        }
      });
      if (!_useWs && (_pressed != null || (_status?.job?.running ?? false) || _status?.download.state == 'running')) {
        _timer = Timer(const Duration(seconds: 1), _load);
      }
      return;
    } finally {
      _loading = false;
    }
    if (!_canManage || widget.restrictedLan) return;
    final status = _status!;
    if (status.job?.running ?? false) {
      if (!_useWs) _timer = Timer(const Duration(seconds: 2), _load);
    } else if (status.download.state == 'running') {
      if (!_useWs) _timer = Timer(const Duration(seconds: 1), _load);
    } else if (_pressed != null) {
      // 換好了：照新的版本寫（App 不重新載入）。
      setState(() => _pressed = null);
    }
  }

  Future<bool> _run(
    ServiceAction action, {
    String? channel,
    bool? devEnabled,
    String? devRepo,
    String? devToken,
    bool clearDevToken = false,
  }) async {
    if (!_current ||
        !_canManage ||
        widget.restrictedLan ||
        (_controller.viewingRelay && !widget.allowRelayAdmin) ||
        _status == null ||
        _lifecycleLocked) {
      return false;
    }
    setState(() {
      _busy = action.name;
      _error = null;
      _devError = null;
      _confirm = null;
    });
    try {
      final status = await _manager.perform(
        action,
        channel: channel,
        devEnabled: devEnabled,
        devRepo: devRepo,
        devToken: devToken,
        clearDevToken: clearDevToken,
      );
      if (!_current) return false;
      _syncSharedDevAndFeed(status.update);
      // 檢查、切換頻道、儲存開發設定、套用與回退後重讀一次 summary，避免「全部更新」計畫過期。
      if (_sharesSpaceFeed &&
          _space != null &&
          (action == ServiceAction.check ||
              action == ServiceAction.channel ||
              action == ServiceAction.devEnv ||
              action == ServiceAction.apply ||
              action == ServiceAction.rollback)) {
        final feed = updateFeedOf(_space!.api, backendId: _space!.server.id);
        if (_space!.info?.updateAll == true || feed.summary?.all != null) {
          unawaited(feed.refresh());
        }
      }
      setState(() {
        _snapshot = status;
        _optimisticChannel = null;
        if ((action == ServiceAction.channel || action == ServiceAction.devEnv) && status.update?.dev != null) {
          _devRepo.text = status.update!.dev!.repo;
          _devRepoSynced = true;
          _editingDev = false;
        }
      });
      final freshUpdate = status.update;
      if (!_useWs && freshUpdate != null) {
        if (freshUpdate.job?.running ?? false) {
          _timer?.cancel();
          _timer = Timer(const Duration(seconds: 2), _load);
        } else if (freshUpdate.download.state == 'running') {
          _timer?.cancel();
          _timer = Timer(const Duration(seconds: 1), _load);
        }
      }
      return true;
    } catch (failure) {
      if (!mounted) return false;
      final mismatch = isServiceIdentityMismatch(failure);
      setState(() {
        _optimisticChannel = null;
        _pressed = null;
        final message = failure is ApiError ? failure.message : '操作失败';
        if (action == ServiceAction.devEnv || (action == ServiceAction.channel && (channel == 'dev' || _editingDev))) {
          _devError = message;
        } else {
          _error = message;
        }
        if (failure is ApiError &&
            ((widget.target != null && [0, 401, 403, 409].contains(failure.status)) || mismatch)) {
          _snapshot = null;
          _readError = failure.message;
        } else if (widget.requireVerifiedBackendId &&
            failure is ApiError &&
            (failure.status == 0 || failure.status >= 500)) {
          // 網頁同源操作時遇到斷線或 5xx，撤銷 _infoVerified 以隱藏停止／卸載入口，直到重讀 /info 成功。
          _readError = failure.message;
          _infoVerified = false;
          _lifecycleImpact = null;
          _lifecycleAction = null;
        }
      });
      return false;
    } finally {
      if (mounted) setState(() => _busy = null);
    }
  }

  void _selectChannel(String channel, UpdateStatus data) {
    if (channel == data.channel && _optimisticChannel == null) return;
    setState(() {
      _optimisticChannel = channel;
      _devError = null;
    });
    unawaited(_run(ServiceAction.channel, channel: channel));
  }

  void _toggleDevEnvironment(bool next, UpdateStatus data) {
    final savedRepo = data.dev?.repo.trim() ?? '';
    if (next) {
      if (_devRepo.text.trim().isEmpty && savedRepo.isNotEmpty) {
        _devRepo.text = savedRepo;
        _devRepoSynced = true;
      }
      if (savedRepo.isNotEmpty) {
        setState(() {
          _editingDev = false;
          _devError = null;
        });
        unawaited(_enableSavedDevAndSelect());
      } else {
        setState(() {
          _editingDev = true;
          _devError = null;
        });
      }
      return;
    }
    setState(() {
      _editingDev = false;
      _devError = null;
    });
    if (data.dev?.enabled == true) {
      unawaited(_run(ServiceAction.devEnv, devEnabled: false));
    }
  }

  Future<void> _enableSavedDevAndSelect() async {
    final ok = await _run(ServiceAction.devEnv, devEnabled: true);
    if (ok && mounted && _status?.channel != 'dev' && (_status?.dev?.isUnlocked ?? false)) {
      setState(() => _optimisticChannel = 'dev');
      await _run(ServiceAction.channel, channel: 'dev');
    }
  }

  Future<void> _saveDevChannel() async {
    final repo = _devRepo.text.trim();
    if (repo.isEmpty) {
      setState(() => _devError = '请填写开发环境的私有仓库地址（格式：owner/repo）');
      return;
    }
    final wasEnabled = _status?.dev?.enabled ?? false;
    final token = _devToken.text.trim();
    final ok = await _run(
      ServiceAction.devEnv,
      devEnabled: true,
      devRepo: repo,
      devToken: token.isNotEmpty ? token : null,
    );
    if (ok && mounted) {
      _devToken.clear();
      setState(() {
        _showDevToken = false;
        _editingDev = false;
      });
      if (!wasEnabled && _status?.channel != 'dev' && (_status?.dev?.isUnlocked ?? false)) {
        setState(() => _optimisticChannel = 'dev');
        await _run(ServiceAction.channel, channel: 'dev');
      }
    }
  }

  Future<void> _clearDevToken() async {
    final ok = await _run(ServiceAction.devEnv, devEnabled: true, clearDevToken: true);
    if (ok && mounted) {
      _devToken.clear();
      setState(() => _showDevToken = false);
    }
  }

  Future<void> _prepareLifecycle(ServiceAction action) async {
    if (!_current || !_direct || widget.restrictedLan || _busy != null || _impactLoading != null || _lifecycleLocked) {
      return;
    }
    if (widget.requireVerifiedBackendId && !_infoVerified) return;
    if (_snapshot?.allows(action) != true) return;
    setState(() {
      _impactLoading = action;
      _lifecycleError = null;
      _lifecycleConflict = false;
      _confirm = null;
      _uninstallName.clear();
    });
    try {
      final impact = await _manager.fetchImpact(action);
      if (!_current) return;
      setState(() {
        _lifecycleAction = action;
        _lifecycleImpact = impact;
        _lifecycleError = null;
        _lifecycleConflict = false;
      });
      _scrollLifecycleIntoView();
    } catch (failure) {
      if (!_current) return;
      final mismatch = isServiceIdentityMismatch(failure);
      setState(() {
        _lifecycleImpact = null;
        _lifecycleAction = null;
        _lifecycleConflict = false;
        _lifecycleError = failure is ApiError ? _lifecycleErrorMessage(failure) : '无法读取操作影响';
        if (mismatch) {
          _snapshot = null;
          _readError = (failure as ApiError).message;
        }
      });
    } finally {
      if (mounted) setState(() => _impactLoading = null);
    }
  }

  void _cancelLifecycle() {
    setState(() {
      _lifecycleAction = null;
      _lifecycleImpact = null;
      _lifecycleError = null;
      _lifecycleConflict = false;
      _uninstallName.clear();
    });
  }

  /// 使用者在確認結果或重裝恢復後手動關閉紀錄卡。
  void _dismissLifecycleRecord() {
    _persistLifecycleRecord(null);
    setState(() {
      _lifecycleRecord = null;
      _lifecycleError = null;
    });
    unawaited(_load());
  }

  Future<void> _submitLifecycle() async {
    final action = _lifecycleAction;
    final impact = _lifecycleImpact;
    if (!_current ||
        !_direct ||
        widget.restrictedLan ||
        action == null ||
        impact == null ||
        _busy != null ||
        _lifecycleConflict) {
      return;
    }
    if (action == ServiceAction.uninstall &&
        (impact.instance.isEmpty || _uninstallName.text.trim() != impact.instance)) {
      return;
    }
    // 優先採用 fetchImpact／submitLifecycle 剛核對過的最新 /info，避免頁面舊快照的 bootedAt 過期導致剛送出的紀錄被誤清。
    final info =
        _manager.lastVerifiedInfo ?? _snapshot?.info ?? (widget.target == null ? _controller.scopedInfo : null);
    final requestId = newLifecycleRequestId();
    // 送出前先記下目標、實例名稱、請求識別碼與復原命令（原樣保存 startCommand），並寫入本機偏好避免切頁遺失。
    final record = ServiceLifecycleRecord(
      action: action,
      targetLabel: _targetDisplayName(info),
      backendId: impact.backendId.isNotEmpty ? impact.backendId : (_expectedBackendId ?? ''),
      instance: impact.instance,
      requestId: requestId,
      outcome: LifecycleSubmitOutcome.submitting,
      startCommand: impact.startCommand.isNotEmpty ? impact.startCommand : null,
      systemScope: (info?.user?.root ?? false) || impact.startCommand.startsWith('sudo '),
      bootedAtBefore: info?.bootedAt,
      confirmationId: impact.confirmationId,
    );
    _persistLifecycleRecord(record, transientLock: true);
    setState(() {
      _busy = action.name;
      _lifecycleError = null;
      _lifecycleConflict = false;
      _lifecycleRecord = record;
    });
    await _deliverLifecycle(record, confirmationId: impact.confirmationId, fromRetry: false);
  }

  /// 結果不明時若使用者明確要求重試，沿用原 requestId 與原 confirmationId 讓後端去重。
  Future<void> _retryLostLifecycle() async {
    final existing = _lifecycleRecord;
    final confirmationId = existing?.confirmationId;
    if (!_current ||
        !_direct ||
        widget.restrictedLan ||
        _busy != null ||
        existing == null ||
        existing.outcome != LifecycleSubmitOutcome.responseLost ||
        confirmationId == null ||
        confirmationId.isEmpty) {
      return;
    }
    final retrying = existing.withOutcome(LifecycleSubmitOutcome.submitting);
    _persistLifecycleRecord(retrying, transientLock: true);
    setState(() {
      _busy = existing.action.name;
      _lifecycleError = null;
      _lifecycleRecord = retrying;
    });
    await _deliverLifecycle(retrying, confirmationId: confirmationId, fromRetry: true);
  }

  /// 對齊後端 B（server/src/update/lifecycle.rs）錯誤碼，給出清晰且不誤導的簡體中文說明。
  String _lifecycleErrorMessage(ApiError error) {
    if (error.code == ServiceErrorCode.confirmationLimit || error.status == 429) {
      return '待确认的操作过多，请稍后重试。';
    }
    return switch (error.code) {
      ServiceErrorCode.confirmationChanged => error.message.isNotEmpty ? error.message : '确认已失效或会话状态已变化，请重新查看影响。',
      ServiceErrorCode.serviceBusy => error.message.isNotEmpty ? error.message : '其他维护操作正在执行，请稍后重试。',
      ServiceErrorCode.serviceActionUnavailable => error.message.isNotEmpty ? error.message : '此部署不支持从客户端停止或卸载。',
      ServiceErrorCode.serviceJobUnavailable =>
        error.message.isEmpty
            ? '无法安排外部工作，执行内核状态未变动，请通过 SSH 检查部署。'
            : error.message.contains('未变动')
            ? error.message
            : '${error.message} 执行内核状态未变动。',
      ServiceErrorCode.directConnectionRequired => error.message.isNotEmpty ? error.message : '服务管理仅在直接连接时可用。',
      ServiceErrorCode.invalidRequest => error.message.isNotEmpty ? error.message : '请求参数有误，请重新确认。',
      _ => error.message.isNotEmpty ? error.message : '操作提交失败。',
    };
  }

  Future<void> _deliverLifecycle(
    ServiceLifecycleRecord record, {
    required String confirmationId,
    required bool fromRetry,
  }) async {
    try {
      final receipt = await _manager.submitLifecycle(
        record.action,
        confirmationId: confirmationId,
        requestId: record.requestId,
      );
      // 後端 202 的 state 可能為 accepted、running 或 completed，皆只表示已受理，不代表可免去 SSH 確認；
      // 以 submitLifecycle 發出 POST 前剛核對過的 bootedAt 更新紀錄，防止頁面舊快照造成誤判已重開。
      final settled = record.withOutcome(
        LifecycleSubmitOutcome.accepted,
        receipt: receipt,
        bootedAtBefore: _manager.lastVerifiedInfo?.bootedAt,
        clearConfirmation: true,
      );
      _persistLifecycleRecord(settled);
      if (!mounted) return;
      setState(() {
        _lifecycleAction = null;
        _lifecycleImpact = null;
        _lifecycleConflict = false;
        _lifecycleError = null;
        _uninstallName.clear();
        _lifecycleRecord = settled;
      });
      _scrollLifecycleIntoView();
    } catch (failure) {
      // 所有本機紀錄更新與鎖定同步皆於 mounted 判斷前執行，避免切頁離開後 Prefs 殘留 submitting 狀態。
      if (isServiceIdentityMismatch(failure)) {
        // 身分不符時立即撤銷管理選項與提交紀錄。
        _persistLifecycleRecord(null);
        if (!mounted) return;
        setState(() {
          _lifecycleRecord = null;
          _lifecycleAction = null;
          _lifecycleImpact = null;
          _lifecycleConflict = false;
          _infoVerified = false;
          _snapshot = null;
          _readError = (failure as ApiError).message;
        });
      } else if (!isLifecycleSubmitDefiniteFailure(failure)) {
        // status 0、408、502、504、無 code 5xx 或 2xx 本文損壞一律判為結果不明：保留紀錄（含剛核對的 bootedAt）、不自動重送、收起確認卡。
        final lost = record.withOutcome(
          LifecycleSubmitOutcome.responseLost,
          bootedAtBefore: _manager.lastVerifiedInfo?.bootedAt,
        );
        _persistLifecycleRecord(lost, transientLock: true);
        if (!mounted) return;
        setState(() {
          _lifecycleAction = null;
          _lifecycleImpact = null;
          _lifecycleConflict = false;
          _uninstallName.clear();
          _lifecycleRecord = lost;
        });
        _scrollLifecycleIntoView();
      } else {
        // 確定未執行（預檢未送出 not_sent、Core 回傳的 4xx、或 503 service_job_unavailable）。
        final apiError = failure as ApiError;
        final message = _lifecycleErrorMessage(apiError);
        if (fromRetry) {
          if (apiError.code == ServiceErrorCode.confirmationChanged) {
            // 重送收到 409 confirmation_changed（後端定義為已取消、確定未執行），直接清除紀錄並解除鎖定。
            _persistLifecycleRecord(null);
            if (!mounted) return;
            setState(() {
              _lifecycleRecord = null;
              _lifecycleAction = null;
              _lifecycleImpact = null;
              _lifecycleConflict = false;
              _uninstallName.clear();
              _lifecycleError = '此请求已取消，未执行。';
            });
          } else if (apiError.code == ServiceErrorCode.notSent || apiError.code == ServiceErrorCode.serviceBusy) {
            // 重試當下 /info 預檢連不上或後端正忙，維持既有結果不明紀錄且保留原確認碼，不誤清前一次的狀態。
            final kept = record.withOutcome(LifecycleSubmitOutcome.responseLost);
            _persistLifecycleRecord(kept, transientLock: true);
            if (!mounted) return;
            setState(() {
              _lifecycleRecord = kept;
              _lifecycleError = message;
            });
          } else {
            // 沿用原 requestId 重試遭後端明確拒收（如外部工作失敗），保留紀錄供 SSH 核對與手動關閉，並清除記憶體確認碼避免無效重送。
            final kept = record.withOutcome(LifecycleSubmitOutcome.responseLost, clearConfirmation: true);
            _persistLifecycleRecord(kept, transientLock: true);
            if (!mounted) return;
            setState(() {
              _lifecycleRecord = kept;
              _lifecycleError = message;
            });
          }
        } else {
          // 首次送出確定未執行：不留提交紀錄、不上鎖、不顯示重試鍵。
          _persistLifecycleRecord(null);
          if (!mounted) return;
          if (apiError.code == ServiceErrorCode.serviceActionUnavailable ||
              apiError.code == ServiceErrorCode.directConnectionRequired ||
              apiError.status == 401) {
            // 不支援或需直連／重新登入：直接收起確認卡，不提示「重新检查影响」。
            setState(() {
              _lifecycleRecord = null;
              _lifecycleAction = null;
              _lifecycleImpact = null;
              _lifecycleConflict = false;
              _uninstallName.clear();
              _lifecycleError = message;
            });
          } else if (apiError.code == ServiceErrorCode.notSent ||
              apiError.code == ServiceErrorCode.serviceJobUnavailable ||
              apiError.code == ServiceErrorCode.confirmationLimit ||
              apiError.status == 429 ||
              apiError.code == ServiceErrorCode.invalidRequest) {
            // 送出前 /info 失敗未發 POST、429 額滿或 503 外部工作不可用（服務未變動）：留在確認卡顯示原因，不上鎖。
            setState(() {
              _lifecycleRecord = null;
              _lifecycleError = message;
              _lifecycleConflict = false;
            });
          } else {
            // 409 confirmation_changed / service_busy：作廢舊確認碼、清空實例名並停用確認鍵，需重新檢查影響。
            final conflict =
                apiError.status == 409 ||
                apiError.code == ServiceErrorCode.confirmationChanged ||
                apiError.code == ServiceErrorCode.serviceBusy;
            setState(() {
              _lifecycleRecord = null;
              _lifecycleError = message;
              _lifecycleConflict = conflict;
              if (conflict) _uninstallName.clear();
            });
          }
        }
      }
    } finally {
      if (mounted) setState(() => _busy = null);
    }
  }

  void _cancelConfirm() {
    _armTimer?.cancel();
    _confirmTimer?.cancel();
    setState(() {
      _confirm = null;
      _armed = false;
      _checkingImpact = false;
      _impact = null;
    });
  }

  void _ask(String kind) {
    setState(() {
      _confirm = kind;
      _armed = false;
      _checkingImpact = true;
      _impact = null;
    });
    _armTimer?.cancel();
    _armTimer = Timer(const Duration(milliseconds: 600), () {
      if (mounted) setState(() => _armed = true);
    });
    _confirmTimer?.cancel();
    _confirmTimer = Timer(const Duration(milliseconds: _confirmMs), () {
      if (mounted) {
        setState(() {
          _confirm = null;
          _checkingImpact = false;
        });
      }
    });
    _api
        .get<List<dynamic>>('/sessions')
        .then(
          (sessions) {
            if (!mounted || _confirm != kind) return;
            final running = [
              for (final item in sessions)
                if (item is Map && item['status'] == 'running') item,
            ];
            setState(() {
              _checkingImpact = false;
              _impact = (
                running: running.length,
                busy: running.where((item) => item['cli'] is Map && (item['cli'] as Map)['state'] != 'idle').length,
                ending: running.where((item) => item['restartEnds'] == true).length,
              );
            });
          },
          onError: (_) {
            if (mounted && _confirm == kind) setState(() => _checkingImpact = false);
          },
        );
  }

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final data = _status;
    final now = DateTime.now().millisecondsSinceEpoch;
    if (data == null) {
      if (widget.restrictedLan && _readError != null) {
        return const SettingsEmpty('当前通过附近连接访问，不支持管理执行内核。请使用直接连接或 tailnet 访问。', inCard: false);
      }
      return SettingsSections(
        children: [
          if (_lifecycleRecord case final record?)
            _LifecycleSubmittedCard(
              key: _lifecycleBoxKey,
              record: record,
              loading: _loading,
              busy: _busy != null,
              error: _lifecycleError,
              onRecheck: _load,
              onRetryLost: record.confirmationId != null ? _retryLostLifecycle : null,
              onDismiss: _dismissLifecycleRecord,
            ),
          if (_readError != null) ...[
            _Problem('读取内核信息失败：$_readError'),
            Align(
              alignment: Alignment.centerLeft,
              child: TapButton(label: '重新读取', onPressed: _load),
            ),
          ] else
            Row(
              spacing: 8 * k,
              children: [
                Spinner(size: 15, color: c.mutedFg),
                Text('正在读取版本…', style: TapText.sans(12.0714, height: 18.1071, color: c.mutedFg)),
              ],
            ),
        ],
      );
    }
    final installed = data.installed;
    final info = _snapshot?.info ?? (widget.target == null ? _controller.scopedInfo : null);
    final release = installed.version ?? info?.version;
    final system = systemText(info?.os, info?.arch);
    final job = data.job;
    final running = job?.running ?? false;
    final checking = _busy == 'check' || _busy == 'channel' || data.checking;
    final latest = data.latest;
    // 新後端在 installed 附 webVersion 鍵，或使用新格式對外版本號（pre-aa.bb.cc / aa.bb），或帶有 latest.webClient。
    // 舊後端沒有這些欄位時維持原畫面顯示。
    final dualLines =
        installed.hasWebVersionField ||
        isNewVersionFormat(release) ||
        latest?.webClient != null ||
        isNewVersionFormat(latest?.version);
    final serverPartVersion = partVersion(data.runningServer) ?? partVersion(installed.server);
    final dualCoreValue = release != null && release.isNotEmpty
        ? (isNewVersionFormat(release)
              ? versionWithKind(release, channel: installed.channel)
              : (installed.channel == null ? release : '$release · ${channelName(installed.channel)}'))
        : serverPartVersion;
    final coreNewer = latest != null && latest.coreNewer;
    final offered = coreNewer ? latest : null;
    final hasDualCard = dualLines && coreNewer;
    final download = data.download;
    final UpdateDownload? ready = switch (download.state) {
      'ready' when offered != null && download.version == offered.version => download,
      _ => null,
    };
    final downloadFailed = download.state == 'failed' && offered != null && download.version == offered.version;
    // 舊的組合佈局（網頁版在執行內核的發佈資料夾裡、沒有獨立的 web-client）：執行內核沒有新版、只有網頁版有新版時，
    // 會話欄照樣提示「网页客户端有新版本」，這裡要寫出那一版的下載進度、失敗與套用，點進來才不會什麼都沒有。
    final webOnly = !coreNewer && latest?.webClient != null && latest!.webClient!.newer ? latest.webClient : null;
    bool forWebOnly(UpdateDownload d) => webOnly != null && (d.version == webOnly.version || d.web == webOnly.version);
    final UpdateDownload? webReady = download.state == 'ready' && forWebOnly(download) ? download : null;
    final webDownloadFailed = download.state == 'failed' && forWebOnly(download);
    // 執行內核有新版時，卡片只寫執行內核本身（Tap Code Core）；網頁版只在執行內核沒有新版時另寫一張（上面的 webOnly）。
    final restart = (ready != null ? ready.restart : (latest?.restart ?? true)) || data.migrate;
    final previous = data.previous;
    final parsers = installed.parsers;
    final appVersion = installed.app;
    final muted = TapText.sans(11.6071, height: 17.4107, color: c.mutedFg);
    final current = SettingsSection(
      title: _canManage ? '执行内核详情' : '当前版本',
      children: [
        if (info?.host case final String host when _canManage && host.isNotEmpty) FactRow(label: '主机', value: host),
        if (_canManage && system != null) FactRow(label: '系统', value: system),
        if (info?.bootedAt case final int booted when _canManage && booted > 0)
          FactRow(label: '启动时间', value: versionTime(booted, now)),
        if (dualLines)
          FactRow(label: '执行内核', value: dualCoreValue ?? '未标版本号', missing: dualCoreValue == null)
        else ...[
          FactRow(
            label: '部署版本',
            value: release != null && release.isNotEmpty
                ? (installed.channel == null ? release : '$release · ${channelName(installed.channel)}')
                : '未标版本号${installed.commit != null && installed.commit!.isNotEmpty ? ' · 提交 ${installed.commit!.substring(0, installed.commit!.length < 7 ? installed.commit!.length : 7)}' : ''}',
          ),
          FactRow(label: '执行内核', value: serverPartVersion ?? '未标版本号', missing: serverPartVersion == null),
        ],
        if (parsers != null && parsers.isNotEmpty)
          FactRow(label: '对话解析', value: parsers.map((item) => '${agentLabel(item.id)} v${item.version}').join(' · ')),
        if (appVersion != null)
          FactRow(
            label: '旧版托管应用',
            value: partVersion(appVersion.version) ?? '未标版本号',
            missing: partVersion(appVersion.version) == null,
          ),
        if (installed.deployedAt case final at? when at > 0) FactRow(label: '部署时间', value: versionTime(at, now)),
        if (!widget.isWebClient && info != null)
          Builder(
            builder: (context) {
              final compat = assessServerCompat(
                compat: info.compat,
                protocolVersion: info.protocolVersion,
                coreVersion: info.version,
                isWeb: false,
              );
              if (!info.compat.known && compat.isCompatible) return const SizedBox.shrink();
              final ownCh = ownClientChannel(version: ownClientVersion);
              if (compat.isCompatible) {
                return FactRow(
                  label: '客户端兼容',
                  value: compat.describe(clientVersion: ownClientVersion, clientChannel: ownCh),
                );
              }
              return FactRow(
                label: '客户端兼容',
                child: MetricPill(
                  text: compat.pillLabel,
                  tone: compat.isBlocked ? MetricTone.destructive : MetricTone.warning,
                ),
              );
            },
          ),
        if (_snapshot!.allows(ServiceAction.restart)) ...[
          SettingRow(
            title: '重启执行内核',
            note: _lifecycleLocked ? '已提交停止或卸载，确认结果前暂停重启。' : null,
            trailing: _confirm == 'restart'
                ? Row(
                    mainAxisSize: MainAxisSize.min,
                    spacing: 6 * k,
                    children: [
                      TapButton(label: '取消', small: true, onPressed: _busy != null ? null : _cancelConfirm),
                      if ((_impact?.ending ?? 0) > 0)
                        ArmedDangerButton(label: '确定重启', onPressed: _armed && !_lifecycleLocked ? _restart : null)
                      else
                        TapButton(
                          label: '确定重启',
                          icon: TapIcon.rotateCw,
                          small: true,
                          onPressed: _lifecycleLocked || _busy != null || download.state == 'running' || !_armed
                              ? null
                              : _restart,
                        ),
                    ],
                  )
                : TapButton(
                    label: '重启',
                    icon: TapIcon.rotateCw,
                    onPressed: _lifecycleLocked || _busy != null || download.state == 'running'
                        ? null
                        : () => _ask('restart'),
                  ),
          ),
          if (_confirm == 'restart')
            _Padded(
              child: _Impact(impact: _impact, restart: true, app: false, loading: _checkingImpact),
            ),
        ],
      ],
    );
    if (!_canManage) {
      return SettingsSections(
        children: [
          current,
          const SettingsEmpty('中转连接仅可查看版本。请直接连接以管理执行内核。', inCard: false),
          Padding(
            padding: EdgeInsets.symmetric(horizontal: (setX + 1) * k),
            child: Text('如需通过中转远程更新或重启此内核，请先直接连接该内核，在「设置 → 访问与连接 → 局域网访问」中开启「允许通过中转远程管理此内核」。', style: muted),
          ),
        ],
      );
    }
    if (widget.restrictedLan) {
      return SettingsSections(
        children: [current, const SettingsEmpty('当前通过附近连接访问，仅可查看状态。请使用直接连接或 tailnet 访问以管理执行内核。', inCard: false)],
      );
    }
    // 優先使用後端依語言回傳的完整版本更新日誌；若連著較早版本的後端，則降級採用 releaseNotes／notes。
    final changelogLang = _controller.prefs.changelogLang;
    final rawReleaseNotes = latest?.releaseNotesForLang(changelogLang);
    final releaseSections = parseReleaseSections(
      rawReleaseNotes,
      fallbackVersion: latest?.version,
      lang: changelogLang,
    );
    final devUnlocked = _isDevUnlocked(data);
    final selectedChannel = _optimisticChannel ?? (!devUnlocked && data.channel == 'dev' ? 'preview' : data.channel);
    final runningVersionSummary = dualLines
        ? (dualCoreValue ?? '未标版本号')
        : (release != null && release.isNotEmpty
              ? (installed.channel == null ? release : '$release · ${channelName(installed.channel)}')
              : (serverPartVersion ?? '未标版本号'));
    final devConfiguredCollapsed =
        data.dev != null && data.dev!.enabled && data.dev!.repo.trim().isNotEmpty && !_editingDev;
    final devFormExpanded = data.dev != null && (_editingDev || (data.dev!.enabled && data.dev!.repo.trim().isEmpty));

    return SettingsSections(
      children: [
        // 1. 頂部第一張卡：更新頻道與開發源（整合更新頻道分段控制與可自動收合的開發模式列）
        if (data.available)
          SettingsSection(
            title: '更新频道与开发源',
            note: devUnlocked
                ? '切换频道后即时读取对应频道的版本与更新日志；点击下方「下载更新」或「下载并切换」后才会更换执行内核版本。'
                : '正式版为稳定发布版本，预览版更新更频繁。开启开发环境并配置私有仓库后可切换至开发版。',
            children: [
              SettingAnchor(
                ids: const {'update-channel'},
                radius: 0,
                child: SettingRow(
                  title: '更新频道',
                  note: _lifecycleLocked ? '已提交停止或卸载，确认结果前暂停切换频道。' : null,
                  trailing: Row(
                    mainAxisSize: MainAxisSize.min,
                    spacing: 8 * k,
                    children: [
                      if (_busy == 'channel') Spinner(size: 13 * k, color: c.mutedFg),
                      SettingsSeg<String>(
                        label: '更新频道',
                        value: selectedChannel,
                        options: devUnlocked
                            ? const [('stable', '正式版'), ('preview', '预览版'), ('dev', '开发版')]
                            : const [('stable', '正式版'), ('preview', '预览版')],
                        onChanged: !_lifecycleLocked && _snapshot!.allows(ServiceAction.channel) && _busy == null
                            ? (channel) => _selectChannel(channel, data)
                            : null,
                      ),
                    ],
                  ),
                ),
              ),
              if (data.dev != null)
                SettingAnchor(
                  ids: const {'dev-env'},
                  radius: 0,
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      SettingSwitch(
                        key: const ValueKey('core-dev-switch'),
                        title: '启用开发环境',
                        note: data.dev!.isUnlocked
                            ? '开启私有仓库开发源，用于获取执行内核的开发版构建'
                            : _editingDev
                            ? '填写私有仓库并保存后自动解锁执行内核开发版'
                            : data.dev!.repo.isNotEmpty
                            ? '当前已关闭（已保留仓库 ${data.dev!.repo}）'
                            : '配置私有 GitHub 仓库与访问令牌以获取执行内核开发版构建',
                        value: _editingDev || data.dev!.enabled,
                        onChanged: !_lifecycleLocked && _snapshot!.allows(ServiceAction.devEnv) && _busy == null
                            ? (next) => _toggleDevEnvironment(next, data)
                            : null,
                      ),
                      if (devConfiguredCollapsed)
                        Padding(
                          padding: EdgeInsets.fromLTRB(setX * k, 0, setX * k, 12 * k),
                          child: Container(
                            padding: EdgeInsets.symmetric(horizontal: 10 * k, vertical: 8 * k),
                            decoration: BoxDecoration(
                              color: c.surface,
                              border: Border.all(color: c.border, width: k),
                              borderRadius: BorderRadius.circular(TapSizes.radiusSm * k),
                            ),
                            child: Wrap(
                              alignment: WrapAlignment.spaceBetween,
                              crossAxisAlignment: WrapCrossAlignment.center,
                              spacing: 8 * k,
                              runSpacing: 6 * k,
                              children: [
                                Wrap(
                                  crossAxisAlignment: WrapCrossAlignment.center,
                                  spacing: 8 * k,
                                  runSpacing: 4 * k,
                                  children: [
                                    Text(data.dev!.repo, style: TapText.mono(11.6071, height: 17.5, color: c.fg)),
                                    if (data.dev!.hasToken)
                                      const MetricPill(
                                        text: '令牌已保存',
                                        tone: MetricTone.success,
                                        icon: TapIcon.circleCheck,
                                        compact: true,
                                      ),
                                  ],
                                ),
                                if (_snapshot!.allows(ServiceAction.devEnv))
                                  TapButton(
                                    label: '维护配置',
                                    small: true,
                                    onPressed: _lifecycleLocked || _busy != null
                                        ? null
                                        : () => setState(() {
                                            if (_devRepo.text.trim().isEmpty) {
                                              _devRepo.text = data.dev!.repo;
                                            }
                                            _devError = null;
                                            _editingDev = true;
                                          }),
                                  ),
                              ],
                            ),
                          ),
                        )
                      else if (devFormExpanded)
                        if (!_snapshot!.allows(ServiceAction.devEnv)) ...[
                          FactRow(
                            label: '私有仓库',
                            value: data.dev!.repo.isNotEmpty ? data.dev!.repo : '尚未配置',
                            missing: data.dev!.repo.isEmpty,
                          ),
                          FactRow(
                            label: 'GitHub 访问令牌',
                            value: data.dev!.hasToken ? '已保存' : '未配置',
                            missing: !data.dev!.hasToken,
                          ),
                        ] else
                          _DevChannelForm(
                            repoController: _devRepo,
                            tokenController: _devToken,
                            hasToken: data.dev!.hasToken,
                            showToken: _showDevToken,
                            busy: _busy == 'devEnv',
                            disabled: _lifecycleLocked || _busy != null,
                            canCancel: _editingDev,
                            error: _devError,
                            onToggleShowToken: () => setState(() => _showDevToken = !_showDevToken),
                            onSave: _saveDevChannel,
                            onClearToken: _clearDevToken,
                            onCancel: () => setState(() {
                              _editingDev = false;
                              _devError = null;
                            }),
                          ),
                    ],
                  ),
                ),
            ],
          ),

        // 2. 第二張卡（緊接頻道選擇器下方）：版本更新
        SettingAnchor(
          ids: const {'update-now'},
          child: SettingsSection(
            title: '版本更新',
            card: false,
            note: !data.available ? data.reason : '每小时自动检查一次，有新版本时会话栏底部会提示。下载与应用均需手动确认。',
            children: [
              _Padded(
                child: Wrap(
                  crossAxisAlignment: WrapCrossAlignment.center,
                  spacing: 10 * k,
                  runSpacing: 8 * k,
                  children: [
                    MetricPill(text: '当前运行 $runningVersionSummary', tone: MetricTone.neutral),
                    TapButton(
                      label: '检查更新',
                      icon: TapIcon.refreshCw,
                      iconSize: 15,
                      spin: checking,
                      onPressed: _lifecycleLocked || _busy != null || !_snapshot!.allows(ServiceAction.check)
                          ? null
                          : () => _run(ServiceAction.check),
                    ),
                    Text(
                      checking
                          ? '正在检查…'
                          : data.checkedAt != null
                          ? checkedText(data.checkedAt!, now)
                          : data.available
                          ? '尚未检查'
                          : '',
                      style: muted,
                    ),
                  ],
                ),
              ),
              if (_lifecycleLocked) const _Padded(child: _CardNote('已提交停止或卸载请求，确认结果前暂停其他维护操作。')),
              if (data.checkError != null && data.checkError!.isNotEmpty && !running) _Problem(data.checkError!),
              if (running)
                _Updating(
                  kind: job?.kind ?? _pressed?.kind ?? 'apply',
                  target: job?.target ?? _pressed?.target,
                  restart:
                      _pressed?.restart ??
                      (job?.kind == 'restart' || (job?.kind == 'rollback' ? (previous?.restart ?? true) : restart)),
                  waiting: _failures > 0,
                  log: job?.log,
                )
              else if (hasDualCard)
                Builder(
                  builder: (context) {
                    final lockout = assessCoreUpdateLockout(target: latest, isWeb: widget.isWebClient);
                    final ownCh = ownClientChannel(version: ownClientVersion);
                    final lockoutNote = lockout?.describe(clientVersion: ownClientVersion, clientChannel: ownCh);
                    final jumpClient = widget.onOpenClientUpdate;
                    return _UpdateCard(
                      children: [
                        _LineUpdateItem(
                          title: latest.channelSwitch
                              ? '切换到 ${versionWithKind(latest.version, channel: data.channel)}'
                              : '执行内核 ${versionWithKind(latest.version, channel: data.channel)}',
                          meta: [
                            versionTime(latest.publishedAt, now),
                            if (latest.size > 0) formatSize(latest.size),
                          ].where((part) => part.isNotEmpty).join(' · '),
                          note: data.migrate
                              ? '需先迁移到系统服务，需要重启执行内核。'
                              : latest.restart
                              ? '需要重启执行内核。'
                              : '执行内核程序没有变化，不会重启执行内核。',
                        ),
                        if (lockoutNote != null)
                          _CompatAlertBanner(
                            tone: MetricTone.destructive,
                            message: lockoutNote,
                            actionLabel: jumpClient == null ? null : '前往更新客户端',
                            onAction: jumpClient,
                          ),
                        if (releaseSections.isEmpty) _Notes(notes: latest.notes),
                        if (data.migrate) const _CardNote(migrateNote),
                        if (download.state == 'running')
                          _Progress(received: download.received, total: download.total)
                        else if (ready != null) ...[
                          Wrap(
                            crossAxisAlignment: WrapCrossAlignment.center,
                            spacing: 10 * k,
                            runSpacing: 8 * k,
                            children: [
                              Row(
                                mainAxisSize: MainAxisSize.min,
                                spacing: 6 * k,
                                children: [
                                  TapIconView(TapIcon.circleCheck, size: 15, color: c.success),
                                  Text(
                                    '已下载 ${versionWithKind(ready.version, channel: data.channel)}',
                                    style: TapText.sans(12.0714, height: 18.1071, color: c.fg2),
                                  ),
                                ],
                              ),
                              if (_confirm == 'apply')
                                TapButton(label: '取消', small: true, onPressed: _busy != null ? null : _cancelConfirm),
                              _confirm == 'apply' && ((_impact?.ending ?? 0) > 0 || lockoutNote != null)
                                  ? ArmedDangerButton(
                                      label: '确定重启',
                                      icon: TapIcon.rotateCw,
                                      onPressed: _armed && !_lifecycleLocked ? _apply(ready, restart) : null,
                                    )
                                  : TapButton(
                                      label: !restart
                                          ? '应用'
                                          : _confirm == 'apply'
                                          ? '确定重启'
                                          : '重新启动以应用',
                                      icon: TapIcon.rotateCw,
                                      iconSize: 15,
                                      primary: true,
                                      spin: _busy == 'apply',
                                      onPressed:
                                          _lifecycleLocked || _busy != null || !_snapshot!.allows(ServiceAction.apply)
                                          ? null
                                          : () {
                                              if (restart && _confirm != 'apply') return _ask('apply');
                                              if (restart && !_armed) return;
                                              _apply(ready, restart)();
                                            },
                                    ),
                            ],
                          ),
                          if (_confirm == 'apply' || !restart)
                            _Impact(
                              impact: _impact,
                              restart: restart,
                              app: latest.appChanged ?? false,
                              migrate: data.migrate,
                              loading: _confirm == 'apply' && _checkingImpact,
                              lockoutNote: lockoutNote,
                            ),
                        ] else ...[
                          if (downloadFailed) _Problem('上次下载没有完成：${download.error}', inCard: true),
                          Wrap(
                            crossAxisAlignment: WrapCrossAlignment.center,
                            spacing: 12 * k,
                            runSpacing: 8 * k,
                            children: [
                              TapButton(
                                label: latest.channelSwitch ? '下载并切换' : '下载更新',
                                icon: TapIcon.cloudDownload,
                                iconSize: 15,
                                primary: true,
                                spin: _busy == 'download',
                                onPressed:
                                    _lifecycleLocked || _busy != null || !_snapshot!.allows(ServiceAction.download)
                                    ? null
                                    : () => _run(ServiceAction.download),
                              ),
                            ],
                          ),
                        ],
                      ],
                    );
                  },
                )
              else if (webOnly != null)
                _UpdateCard(
                  children: [
                    _LineUpdateItem(
                      title: '网页客户端 ${versionWithKind(webOnly.version, channel: data.channel)}',
                      note: '执行内核没有变化，只更换网页客户端，不会重启执行内核。',
                    ),
                    if (webOnly.blocked)
                      _CardNote(
                        webOnly.minCore?.isNotEmpty == true
                            ? '网页客户端 ${webOnly.version} 需要执行内核 ${webOnly.minCore} 或更新版本，请先更新执行内核。'
                            : '网页客户端 ${webOnly.version} 需要更新版本的执行内核，请先更新执行内核。',
                      )
                    else if (download.state == 'running')
                      _Progress(received: download.received, total: download.total)
                    else if (webReady != null) ...[
                      Wrap(
                        crossAxisAlignment: WrapCrossAlignment.center,
                        spacing: 10 * k,
                        runSpacing: 8 * k,
                        children: [
                          Row(
                            mainAxisSize: MainAxisSize.min,
                            spacing: 6 * k,
                            children: [
                              TapIconView(TapIcon.circleCheck, size: 15, color: c.success),
                              Text(
                                '已下载网页客户端 ${versionWithKind(webOnly.version, channel: data.channel)}',
                                style: TapText.sans(12.0714, height: 18.1071, color: c.fg2),
                              ),
                            ],
                          ),
                          if (_confirm == 'apply')
                            TapButton(label: '取消', small: true, onPressed: _busy != null ? null : _cancelConfirm),
                          TapButton(
                            label: !webReady.restart
                                ? '应用'
                                : _confirm == 'apply'
                                ? '确定重启'
                                : '重新启动以应用',
                            icon: TapIcon.rotateCw,
                            iconSize: 15,
                            primary: true,
                            spin: _busy == 'apply',
                            onPressed: _lifecycleLocked || _busy != null || !_snapshot!.allows(ServiceAction.apply)
                                ? null
                                : () {
                                    if (webReady.restart && _confirm != 'apply') return _ask('apply');
                                    if (webReady.restart && !_armed) return;
                                    _apply(webReady, webReady.restart)();
                                  },
                          ),
                        ],
                      ),
                    ] else ...[
                      if (webDownloadFailed) _Problem('上次下载没有完成：${download.error}', inCard: true),
                      Align(
                        alignment: Alignment.centerLeft,
                        child: TapButton(
                          label: '下载更新',
                          icon: TapIcon.cloudDownload,
                          iconSize: 15,
                          primary: true,
                          spin: _busy == 'download',
                          onPressed: _lifecycleLocked || _busy != null || !_snapshot!.allows(ServiceAction.download)
                              ? null
                              : () => _run(ServiceAction.download),
                        ),
                      ),
                    ],
                  ],
                )
              else if (!dualLines && offered != null)
                _UpdateCard(
                  children: [
                    Wrap(
                      crossAxisAlignment: WrapCrossAlignment.end,
                      spacing: 10 * k,
                      runSpacing: 2 * k,
                      children: [
                        Text(
                          offered.channelSwitch
                              ? '切换到${channelName(data.channel)} ${offered.version}'
                              : '新版本 ${offered.version}',
                          style: TapText.sans(13.9286, height: 20.8929, weight: FontWeight.w600, color: c.fg),
                        ),
                        Text(
                          [
                            if (data.channel == 'dev') '开发版' else if (offered.channel == 'preview') '预览版',
                            versionTime(offered.publishedAt, now),
                            formatSize(offered.size),
                          ].where((part) => part.isNotEmpty).join(' · '),
                          style: muted,
                        ),
                      ],
                    ),
                    _Compare(groups: compareTable(installed, offered, agentLabel, data.migrate)),
                    if (releaseSections.isEmpty) _Notes(notes: offered.notes),
                    // 還由旧版托管应用代管：下載前、下載好了都寫著更新時會先遷移（按下確認只有 10 秒，讀不完這一段）。
                    if (data.migrate) const _CardNote(migrateNote),
                    if (download.state == 'running')
                      _Progress(received: download.received, total: download.total)
                    else if (ready != null) ...[
                      Wrap(
                        crossAxisAlignment: WrapCrossAlignment.center,
                        spacing: 10 * k,
                        runSpacing: 8 * k,
                        children: [
                          Row(
                            mainAxisSize: MainAxisSize.min,
                            spacing: 6 * k,
                            children: [
                              TapIconView(TapIcon.circleCheck, size: 15, color: c.success),
                              Text('已下载 ${ready.version}', style: TapText.sans(12.0714, height: 18.1071, color: c.fg2)),
                            ],
                          ),
                          if (_confirm == 'apply')
                            TapButton(label: '取消', small: true, onPressed: _busy != null ? null : _cancelConfirm),
                          _confirm == 'apply' && (_impact?.ending ?? 0) > 0
                              ? ArmedDangerButton(
                                  label: '确定重启',
                                  icon: TapIcon.rotateCw,
                                  onPressed: _armed && !_lifecycleLocked ? _apply(ready, restart) : null,
                                )
                              : TapButton(
                                  label: !restart
                                      ? '应用'
                                      : _confirm == 'apply'
                                      ? '确定重启'
                                      : '重新启动以应用',
                                  icon: TapIcon.rotateCw,
                                  iconSize: 15,
                                  primary: true,
                                  spin: _busy == 'apply',
                                  onPressed:
                                      _lifecycleLocked || _busy != null || !_snapshot!.allows(ServiceAction.apply)
                                      ? null
                                      : () {
                                          if (restart && _confirm != 'apply') return _ask('apply');
                                          if (restart && !_armed) return;
                                          _apply(ready, restart)();
                                        },
                                ),
                        ],
                      ),
                      if (_confirm == 'apply' || !restart)
                        _Impact(
                          impact: _impact,
                          restart: restart,
                          app: offered.appChanged ?? false,
                          migrate: data.migrate,
                          loading: _confirm == 'apply' && _checkingImpact,
                        ),
                    ] else ...[
                      if (downloadFailed) _Problem('上次下载没有完成：${download.error}', inCard: true),
                      Wrap(
                        crossAxisAlignment: WrapCrossAlignment.center,
                        spacing: 12 * k,
                        runSpacing: 8 * k,
                        children: [
                          TapButton(
                            label: offered.channelSwitch ? '下载并切换' : '下载更新',
                            icon: TapIcon.cloudDownload,
                            iconSize: 15,
                            primary: true,
                            spin: _busy == 'download',
                            onPressed: _lifecycleLocked || _busy != null || !_snapshot!.allows(ServiceAction.download)
                                ? null
                                : () => _run(ServiceAction.download),
                          ),
                          Text(
                            applyText(
                              restart: offered.restart,
                              serverChanged: offered.serverChanged,
                              appChanged: offered.appChanged,
                              migrate: data.migrate,
                            ),
                            style: muted,
                          ),
                        ],
                      ),
                    ],
                  ],
                )
              else if (data.available && data.checkedAt != null && (data.checkError ?? '').isEmpty)
                Padding(
                  padding: EdgeInsets.fromLTRB((setX + 1) * k, 10 * k, (setX + 1) * k, 0),
                  child: Row(
                    spacing: 6 * k,
                    children: [
                      TapIconView(TapIcon.circleCheck, size: 15, color: c.success),
                      Expanded(
                        child: Text(
                          latest != null
                              ? '已是最新版本（${channelName(data.channel)}最新是 ${versionWithKind(latest.version, channel: data.channel)}）'
                              : '${channelName(data.channel)}尚无发布版本',
                          style: TapText.sans(12.0714, height: 18.1071, color: c.fg2),
                        ),
                      ),
                    ],
                  ),
                ),
              if (_error != null) _Problem(_error!),
            ],
          ),
        ),

        // 3. 第三張卡：更新日誌
        SettingAnchor(
          ids: const {'release-notes'},
          child: ListenableBuilder(
            listenable: _controller.prefs,
            builder: (context, _) {
              final lang = _controller.prefs.changelogLang;
              final notesText = latest?.releaseNotesForLang(lang);
              final sections = parseReleaseSections(notesText, fallbackVersion: latest?.version, lang: lang);
              return _ReleaseNotesSection(
                sections: sections,
                installedVersion: installed.version,
                latestVersion: latest?.version,
                hasNewer: offered != null,
                channel: data.channel,
                lang: lang,
                onLangChanged: (next) => _controller.prefs.changelogLang = next,
              );
            },
          ),
        ),

        // 4. 下方卡片：執行內核詳情、失敗紀錄、回到上一版、停止與卸載
        SettingAnchor(ids: const {'version'}, child: current),
        // 上一次沒成功：寫原因，紀錄直接攤開。成功的不另寫。
        if (job != null && !running && job.exit != null && job.exit != 0)
          SettingsSection(
            title: switch (job.kind) {
              'restart' => '上次重启没有完成',
              'rollback' => '上次回到上一版没有完成',
              _ => '上次更新没有完成',
            },
            card: false,
            note: job.finishedAt != null ? '${versionTime(job.finishedAt, now)} 结束' : null,
            children: [if (job.log.isNotEmpty) _LogDetails(text: job.log, open: true)],
          ),
        if (previous != null && !running)
          SettingAnchor(
            ids: const {'rollback'},
            child: SettingsSection(
              title: '回到上一版',
              card: false,
              note:
                  '新版有问题时，换回上一次部署的版本（${rollbackText(restart: previous.restart, serverChanged: previous.serverChanged, appChanged: previous.appChanged)}）。之后可通过检查更新再换回新版。',
              children: [
                _Padded(
                  child: Wrap(
                    spacing: 8 * k,
                    runSpacing: 8 * k,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: [
                      if (_confirm == 'rollback')
                        TapButton(label: '取消', small: true, onPressed: _busy != null ? null : _cancelConfirm),
                      if (_confirm == 'rollback' && (previous.restart ?? true) && (_impact?.ending ?? 0) > 0)
                        ArmedDangerButton(
                          label: '确定换回',
                          icon: TapIcon.rotateCcw,
                          onPressed: _armed && !_lifecycleLocked ? _rollback(previous) : null,
                        )
                      else
                        TapButton(
                          label: _confirm == 'rollback'
                              ? '确定换回'
                              : '回到 ${previous.version != null ? versionWithKind(previous.version!) : (versionTime(previous.deployedAt, now).isNotEmpty ? versionTime(previous.deployedAt, now) : previous.release)}',
                          icon: TapIcon.rotateCcw,
                          iconSize: 15,
                          spin: _busy == 'rollback',
                          onPressed: _lifecycleLocked || _busy != null || !_snapshot!.allows(ServiceAction.rollback)
                              ? null
                              : () {
                                  if (_confirm != 'rollback') return _ask('rollback');
                                  if (!_armed) return;
                                  _rollback(previous)();
                                },
                        ),
                    ],
                  ),
                ),
                if (_lifecycleLocked) const _Padded(child: _CardNote('已提交停止或卸载，确认结果前暂停回退。')),
                if (_confirm == 'rollback')
                  _Impact(
                    impact: _impact,
                    restart: previous.restart ?? true,
                    app: previous.appChanged ?? false,
                    loading: _checkingImpact,
                  ),
              ],
            ),
          ),
        if (((!widget.requireVerifiedBackendId || _infoVerified) &&
                (_snapshot!.allows(ServiceAction.stop) || _snapshot!.allows(ServiceAction.uninstall))) ||
            _lifecycleRecord != null ||
            _lifecycleImpact != null)
          SettingAnchor(ids: const {'service-lifecycle'}, child: _buildLifecycleSection(context)),
        if (_readError != null && !running) ...[
          _Problem('无法刷新内核详情，当前显示上次读取的信息：$_readError'),
          Align(
            alignment: Alignment.centerLeft,
            child: TapButton(label: '重新读取', onPressed: _load),
          ),
        ],
      ],
    );
  }

  Widget _buildLifecycleSection(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final record = _lifecycleRecord;
    final impact = _lifecycleImpact;
    final action = _lifecycleAction;
    Widget content;
    if (record != null) {
      content = SettingsSection(
        title: '停止与卸载',
        card: false,
        children: [
          _LifecycleSubmittedCard(
            key: _lifecycleBoxKey,
            record: record,
            loading: _loading,
            busy: _busy != null,
            error: _lifecycleError,
            onRecheck: _load,
            onRetryLost: record.confirmationId != null ? _retryLostLifecycle : null,
            onDismiss: _dismissLifecycleRecord,
          ),
        ],
      );
    } else if (impact != null && action != null) {
      final info =
          _manager.lastVerifiedInfo ?? _snapshot?.info ?? (widget.target == null ? _controller.scopedInfo : null);
      content = SettingsSection(
        title: '停止与卸载',
        card: false,
        children: [
          _LifecycleConfirmCard(
            key: _lifecycleBoxKey,
            action: action,
            impact: impact,
            systemScope: (info?.user?.root ?? false) || impact.startCommand.startsWith('sudo '),
            nameController: _uninstallName,
            nameFocus: _uninstallFocus,
            busy: _busy == action.name,
            error: _lifecycleError,
            conflict: _lifecycleConflict,
            onNameChanged: () => setState(() {}),
            onCancel: _cancelLifecycle,
            onRefreshImpact: () => _prepareLifecycle(action),
            onConfirm: _submitLifecycle,
          ),
        ],
      );
    } else {
      final canStop = _snapshot!.allows(ServiceAction.stop);
      final canUninstall = _snapshot!.allows(ServiceAction.uninstall);
      content = SettingsSection(
        title: '停止与卸载',
        note: '仅适用于提供当前页面的执行内核。停止或卸载后，网页无法启动服务，需通过 SSH 处理。',
        children: [
          if (canStop)
            SettingRow(
              title: '停止执行内核',
              note: '所有设备将断开连接，受保管的会话在启动后可继续。',
              trailing: TapButton(
                label: '停止…',
                icon: TapIcon.powerOff,
                small: true,
                quietDanger: true,
                busy: _impactLoading == ServiceAction.stop,
                onPressed: _busy != null || _impactLoading != null ? null : () => _prepareLifecycle(ServiceAction.stop),
              ),
            ),
          if (canUninstall)
            SettingRow(
              title: '卸载并保留数据',
              note: '移除系统服务与部署设置，保留项目、会话记录与凭据数据。',
              trailing: TapButton(
                label: '卸载…',
                icon: TapIcon.trash2,
                small: true,
                quietDanger: true,
                busy: _impactLoading == ServiceAction.uninstall,
                onPressed: _busy != null || _impactLoading != null
                    ? null
                    : () => _prepareLifecycle(ServiceAction.uninstall),
              ),
            ),
          if (_lifecycleError != null)
            Padding(
              padding: EdgeInsets.fromLTRB(setX * k, 0, setX * k, 12 * k),
              child: _Problem(_lifecycleError!, inCard: true),
            ),
        ],
      );
    }
    // 比照 DangerAction 的隔離規則，在危險區塊上方加入明確分隔接縫。
    return Container(
      margin: EdgeInsets.only(top: 6 * k),
      padding: EdgeInsets.only(top: 18 * k),
      decoration: BoxDecoration(
        border: Border(
          top: BorderSide(color: c.border, width: k),
        ),
      ),
      child: content,
    );
  }

  VoidCallback _apply(UpdateDownload ready, bool restart) => () {
    setState(() => _pressed = (kind: 'apply', target: ready.version, restart: restart));
    _run(ServiceAction.apply);
  };

  VoidCallback _rollback(UpdatePrevious previous) => () {
    setState(() => _pressed = (kind: 'rollback', target: previous.version, restart: previous.restart ?? true));
    _run(ServiceAction.rollback);
  };

  void _restart() {
    setState(() => _pressed = (kind: 'restart', target: null, restart: true));
    _run(ServiceAction.restart);
  }
}

/// 停止／卸載就地確認卡片：
/// 比照 DangerAction 採紅色薄染框；展示影響會話數（缺欄位不當 0）、設計原文、等寬命令與實例名稱核對。
class _LifecycleConfirmCard extends StatelessWidget {
  const _LifecycleConfirmCard({
    super.key,
    required this.action,
    required this.impact,
    required this.systemScope,
    required this.nameController,
    required this.nameFocus,
    required this.busy,
    required this.error,
    required this.conflict,
    required this.onNameChanged,
    required this.onCancel,
    required this.onRefreshImpact,
    required this.onConfirm,
  });

  final ServiceAction action;
  final ServiceImpact impact;
  final bool systemScope;
  final TextEditingController nameController;
  final FocusNode nameFocus;
  final bool busy;
  final String? error;
  final bool conflict;
  final VoidCallback onNameChanged;
  final VoidCallback onCancel;
  final VoidCallback onRefreshImpact;
  final VoidCallback onConfirm;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final isUninstall = action == ServiceAction.uninstall;
    final instance = impact.instance;
    final title = isUninstall ? '卸载并保留数据' : '停止执行内核';
    final icon = isUninstall ? TapIcon.trash2 : TapIcon.powerOff;
    final prompt = isUninstall
        ? '卸载本机执行内核？此实例的运行中会话将结束。部署设置将移除，项目和执行内核数据将保留。请输入实例名称以确认。'
        : '停止执行内核？所有设备将断开连接。受保管的会话可以在启动后继续，其他运行中的会话将结束。';
    final String sessionSummary;
    final bool warnSessions;
    if (!impact.hasSessionCounts) {
      // 會話數缺失時明確告知無法確認，不可當成 0。
      sessionSummary = '无法确认会话数量。';
      warnSessions = true;
    } else if (isUninstall) {
      final running = impact.runningSessions!;
      sessionSummary = running > 0 ? '将结束全部 $running 个会话。' : '当前没有运行中的会话。';
      warnSessions = running > 0;
    } else {
      final running = impact.runningSessions!;
      final held = impact.heldSessions!;
      final unheld = impact.unheldSessions!;
      sessionSummary = running > 0 ? '可继续的会话 $held 个，将结束的会话 $unheld 个。' : '当前没有运行中的会话。';
      warnSessions = unheld > 0;
    }
    final nameMatches = !isUninstall || (instance.isNotEmpty && nameController.text.trim() == instance);

    return Container(
      margin: EdgeInsets.only(top: 10 * k),
      padding: EdgeInsets.symmetric(vertical: 12 * k, horizontal: 14 * k),
      decoration: BoxDecoration(
        color: mix(c.destructive, 0.05, c.bg),
        border: Border.all(color: mix(c.destructive, 0.35, c.border), width: k),
        borderRadius: BorderRadius.circular(TapSizes.radiusLg * k),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: 10 * k,
        children: [
          Row(
            spacing: 8 * k,
            children: [
              TapIconView(icon, size: 16, color: c.destructive),
              Expanded(
                child: Text(
                  title,
                  style: TapText.sans(13.9286, height: 20.8929, weight: FontWeight.w600, color: c.fg),
                ),
              ),
            ],
          ),
          Text(prompt, style: TapText.sans(12.0714, height: 18.5, color: c.fg2)),
          Container(
            padding: EdgeInsets.symmetric(horizontal: 10 * k, vertical: 8 * k),
            decoration: BoxDecoration(color: c.muted, borderRadius: BorderRadius.circular(TapSizes.radiusSm * k)),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              spacing: 6 * k,
              children: [
                Row(
                  spacing: 6 * k,
                  children: [
                    Text('实例名称', style: TapText.sans(11.1429, height: 16.7143, color: c.mutedFg)),
                    Expanded(
                      child: Text(
                        instance,
                        style: TapText.mono(11.6071, height: 17.4107, weight: FontWeight.w600, color: c.fg),
                      ),
                    ),
                  ],
                ),
                Text(
                  sessionSummary,
                  style: TapText.sans(11.6071, height: 17.4107, color: warnSessions ? c.destructive : c.fg2),
                ),
                if (isUninstall)
                  Text('卸载后请通过 SSH 重新运行安装脚本。', style: TapText.sans(11.1429, height: 16.7143, color: c.mutedFg))
                else ...[
                  Text('停止后请在服务器上执行以下命令重新启动：', style: TapText.sans(11.1429, height: 16.7143, color: c.mutedFg)),
                  _CommandPill(
                    command: impact.startCommand.isNotEmpty
                        ? impact.startCommand
                        : (systemScope
                              ? 'sudo systemctl start $instance.service'
                              : 'systemctl --user start $instance.service'),
                  ),
                ],
              ],
            ),
          ),
          if (isUninstall) ...[
            Text(
              '请输入实例名称「$instance」以确认',
              style: TapText.sans(11.6071, height: 17.4107, weight: FontWeight.w500, color: c.fg2),
            ),
            Semantics(
              label: '实例名称确认输入框',
              textField: true,
              child: FieldBox(
                controller: nameController,
                focus: nameFocus,
                mono: true,
                placeholder: instance,
                onChanged: (_) => onNameChanged(),
              ),
            ),
          ],
          if (error != null) _Problem(error!, inCard: true),
          Wrap(
            alignment: WrapAlignment.end,
            spacing: 8 * k,
            runSpacing: 8 * k,
            children: [
              TapButton(label: '取消', onPressed: busy ? null : onCancel),
              if (conflict) TapButton(label: '重新检查影响', onPressed: busy ? null : onRefreshImpact),
              // 收到 409 衝突後舊確認碼作廢，停用確認鍵，必須先點「重新检查影响」重取。
              ArmedDangerButton(
                label: title,
                icon: icon,
                onPressed: busy || conflict || !nameMatches ? null : onConfirm,
              ),
            ],
          ),
        ],
      ),
    );
  }
}

/// 停止／卸載提交後的狀態卡片：嚴格區分 202 accepted、回應遺失與可信完成收據，不以 WS 斷線當成功。
class _LifecycleSubmittedCard extends StatelessWidget {
  const _LifecycleSubmittedCard({
    super.key,
    required this.record,
    required this.loading,
    required this.busy,
    required this.error,
    required this.onRecheck,
    required this.onDismiss,
    this.onRetryLost,
  });

  final ServiceLifecycleRecord record;
  final bool loading;
  final bool busy;
  final String? error;
  final VoidCallback onRecheck;
  final VoidCallback onDismiss;
  final VoidCallback? onRetryLost;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final muted = TapText.sans(11.6071, height: 17.4107, color: c.mutedFg);
    final isSubmitting = record.outcome == LifecycleSubmitOutcome.submitting;
    final isLost = record.outcome == LifecycleSubmitOutcome.responseLost;
    final canRetry = isLost && onRetryLost != null;
    final queryCommands = <(String, String)>[
      // 外部工作結束後暫時任務會卸下，以收據與日誌命令為主，狀態命令僅於處理期間有效。
      if (record.receiptCommand case final cmd? when cmd.isNotEmpty) ('查看操作结果', cmd),
      if (record.journalCommand case final cmd? when cmd.isNotEmpty) ('查看执行日志', cmd),
      if (record.statusCommand case final cmd? when cmd.isNotEmpty) ('查看处理状态（仅在处理期间有效）', cmd),
    ];
    // 未收到回應的停止紀錄卡提供可執行的查看狀態命令（卸載不顯示）。
    final fallbackStopStatus = queryCommands.isEmpty ? record.fallbackStopStatusCommand : null;
    final hasAnyCommand = queryCommands.isNotEmpty || fallbackStopStatus != null;
    final statusHint = queryCommands.isNotEmpty
        ? '连接断开不代表操作已完成，请通过 SSH 执行以下命令确认结果：'
        : canRetry && fallbackStopStatus != null
        ? '请先通过 SSH 执行以下命令确认状态；确认尚未执行时可重新提交（不会重复执行）：'
        : canRetry
        ? '请先通过 SSH 登录服务器确认执行内核状态；确认尚未执行时可重新提交（不会重复执行）。'
        : isLost && fallbackStopStatus != null
        ? '请通过 SSH 执行以下命令确认执行内核状态：'
        : isLost
        ? '请通过 SSH 登录服务器确认执行内核状态。'
        : hasAnyCommand
        ? '连接断开不代表操作已完成，请通过 SSH 执行以下命令确认结果：'
        : '连接断开不代表操作已完成，请通过 SSH 登录服务器确认执行内核状态。';

    return _UpdateCard(
      children: [
        Semantics(
          liveRegion: true,
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            spacing: 8 * k,
            children: [
              Padding(
                padding: EdgeInsets.only(top: 2 * k),
                child: isSubmitting
                    ? Spinner(size: 15 * k, color: c.fg)
                    : TapIconView(
                        isLost ? TapIcon.circleAlert : TapIcon.info,
                        size: 16 * k,
                        color: isLost ? c.warning : c.brand,
                      ),
              ),
              Expanded(
                child: Text(
                  record.statusTitle,
                  style: TapText.sans(13, height: 19.5, weight: FontWeight.w600, color: c.fg),
                ),
              ),
            ],
          ),
        ),
        Text(record.recoveryInstruction, style: TapText.sans(12.0714, height: 18.5, color: c.fg2)),
        if (record.action == ServiceAction.stop) _CommandPill(command: record.effectiveStartCommand),
        Container(
          padding: EdgeInsets.symmetric(horizontal: 10 * k, vertical: 8 * k),
          decoration: BoxDecoration(color: c.muted, borderRadius: BorderRadius.circular(TapSizes.radiusSm * k)),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            spacing: 4 * k,
            children: [
              _LifecycleFact(label: '管理目标', value: record.targetLabel),
              _LifecycleFact(label: '实例名称', value: record.instanceName, mono: true),
              if (record.operationId case final opId? when opId.isNotEmpty)
                _LifecycleFact(label: '操作编号', value: opId, mono: true),
              if (record.unit case final unit? when unit.isNotEmpty)
                _LifecycleFact(label: '后台任务', value: unit, mono: true),
              if (isLost) _LifecycleFact(label: '提交标识', value: record.requestId, mono: true),
            ],
          ),
        ),
        Text(statusHint, style: muted),
        for (final (label, command) in queryCommands) ...[
          Text(
            label,
            style: TapText.sans(11.1429, height: 16.7143, weight: FontWeight.w500, color: c.mutedFg),
          ),
          _CommandPill(command: command),
        ],
        if (fallbackStopStatus != null) ...[
          Text(
            '查看当前状态',
            style: TapText.sans(11.1429, height: 16.7143, weight: FontWeight.w500, color: c.mutedFg),
          ),
          _CommandPill(command: fallbackStopStatus),
        ],
        if (error != null) _Problem(error!, inCard: true),
        if (!isSubmitting)
          Wrap(
            alignment: WrapAlignment.end,
            spacing: 8 * k,
            runSpacing: 8 * k,
            children: [
              if (canRetry)
                TapButton(label: '重新提交', small: true, busy: busy, onPressed: busy || loading ? null : onRetryLost),
              TapButton(label: '关闭记录', small: true, onPressed: busy ? null : onDismiss),
              TapButton(
                label: '重新检查状态',
                icon: TapIcon.refreshCw,
                small: true,
                busy: loading,
                onPressed: loading || busy ? null : onRecheck,
              ),
            ],
          ),
      ],
    );
  }
}

/// 等寬單行命令區塊：避免在手機上從命令中間斷行，並提供一鍵複製。
class _CommandPill extends StatefulWidget {
  const _CommandPill({required this.command});

  final String command;

  @override
  State<_CommandPill> createState() => _CommandPillState();
}

class _CommandPillState extends State<_CommandPill> {
  var _copied = false;
  Timer? _reset;

  @override
  void dispose() {
    _reset?.cancel();
    super.dispose();
  }

  Future<void> _copy() async {
    await Clipboard.setData(ClipboardData(text: widget.command));
    if (!mounted) return;
    setState(() => _copied = true);
    _reset?.cancel();
    _reset = Timer(const Duration(seconds: 2), () {
      if (mounted) setState(() => _copied = false);
    });
  }

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    return Container(
      padding: EdgeInsets.fromLTRB(10 * k, 6 * k, 6 * k, 6 * k),
      decoration: BoxDecoration(
        color: c.codeBg,
        border: Border.all(color: c.codeBorder, width: k),
        borderRadius: BorderRadius.circular(TapSizes.radiusSm * k),
      ),
      child: Row(
        spacing: 8 * k,
        children: [
          Expanded(
            child: SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              child: SelectableText(
                widget.command,
                maxLines: 1,
                style: TapText.mono(11.6071, height: 17.4107, color: c.codeFg),
              ),
            ),
          ),
          TouchHitPad(
            minWidth: 36,
            minHeight: 36,
            child: IconSquare(
              icon: _copied ? TapIcon.check : TapIcon.copy,
              label: _copied ? '已复制命令' : '复制命令',
              size: 26 * k,
              glyph: 14,
              onTap: _copy,
            ),
          ),
        ],
      ),
    );
  }
}

class _LifecycleFact extends StatelessWidget {
  const _LifecycleFact({required this.label, required this.value, this.mono = false});

  final String label;
  final String value;
  final bool mono;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      spacing: 8 * k,
      children: [
        SizedBox(
          width: 60 * k,
          child: Text(label, style: TapText.sans(11.1429, height: 16.7143, color: c.mutedFg)),
        ),
        Expanded(
          child: SelectableText(
            value,
            style: mono
                ? TapText.mono(11.1429, height: 16.7143, color: c.fg)
                : TapText.sans(11.1429, height: 16.7143, color: c.fg),
          ),
        ),
      ],
    );
  }
}

/// 左右跟卡片裡的字對齊（`padding: 0 calc(var(--set-x) + 1px)`）。
class _Padded extends StatelessWidget {
  const _Padded({required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) {
    final k = cssPx(context);
    return Padding(
      padding: EdgeInsets.symmetric(horizontal: (setX + 1) * k),
      child: child,
    );
  }
}

/// 紅字的問題（`.plugin-problem`）：前面一個圓形的驚嘆號。
class _Problem extends StatelessWidget {
  const _Problem(this.text, {this.inCard = false});

  final String text;
  final bool inCard;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    return Padding(
      padding: inCard ? EdgeInsets.zero : EdgeInsets.fromLTRB((setX + 1) * k, 10 * k, (setX + 1) * k, 0),
      child: Semantics(
        liveRegion: true,
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          spacing: 6 * k,
          children: [
            Padding(
              padding: EdgeInsets.only(top: 2 * k),
              child: TapIconView(TapIcon.circleAlert, size: 14 * k, color: c.destructive),
            ),
            Expanded(
              child: Text(text, style: TapText.sans(11.6071, height: 17.4107, color: c.destructive)),
            ),
          ],
        ),
      ),
    );
  }
}

/// 雙線新版本卡片裡的單條項目（执行内核或网页客户端）。
class _LineUpdateItem extends StatelessWidget {
  const _LineUpdateItem({required this.title, required this.note, this.meta = ''});

  final String title;
  final String note;
  final String meta;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: 2 * k,
      children: [
        Wrap(
          crossAxisAlignment: WrapCrossAlignment.end,
          spacing: 10 * k,
          runSpacing: 2 * k,
          children: [
            Text(
              title,
              style: TapText.sans(13.4, height: 20.0, weight: FontWeight.w600, color: c.fg),
            ),
            if (meta.isNotEmpty) Text(meta, style: TapText.sans(11.6071, height: 17.4107, color: c.mutedFg)),
          ],
        ),
        Text(note, style: TapText.sans(11.6071, height: 17.4107, color: c.fg2)),
      ],
    );
  }
}

/// 新版本的卡片（`.update-card`）：跟設定卡片同一種外框，裡面隔 8。
class _UpdateCard extends StatelessWidget {
  const _UpdateCard({required this.children, this.topMargin = 12});

  final List<Widget> children;
  final double topMargin;

  @override
  Widget build(BuildContext context) {
    final theme = TapTheme.of(context);
    final c = theme.colors;
    final k = cssPx(context);
    return Container(
      margin: EdgeInsets.only(top: topMargin * k),
      padding: EdgeInsets.fromLTRB(setX * k, 12 * k, setX * k, 14 * k),
      decoration: BoxDecoration(
        color: c.panelBg,
        border: Border.all(color: c.border, width: k),
        borderRadius: BorderRadius.circular(TapSizes.radiusLg * k),
      ).shadowed(theme.shadows.cardShadow, theme.shadows.cardInset, scale: k),
      child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, spacing: 8 * k, children: children),
    );
  }
}

/// 新版本跟正在用的對照（`.update-compare`）：左邊兩欄是組名（跨著它的幾列）與名稱，接著當前版本、最新版本各一欄；
/// 一樣的最新版本寫「-」（灰），不一樣的那一列兩格都是正文色、最新版本加粗。
class _Compare extends StatelessWidget {
  const _Compare({required this.groups});

  final List<CompareGroup> groups;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final style = TapText.sans(
      11.6071,
      height: 17.4107,
      color: c.mutedFg,
    ).copyWith(fontFeatures: const [FontFeature.tabularFigures()]);
    return LayoutBuilder(
      builder: (context, box) {
        if (box.maxWidth < 360 * k) {
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              for (final (index, group) in groups.indexed)
                Container(
                  padding: EdgeInsets.symmetric(vertical: 6 * k),
                  decoration: index == 0
                      ? null
                      : BoxDecoration(
                          border: Border(
                            top: BorderSide(color: c.border, width: k),
                          ),
                        ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    spacing: 4 * k,
                    children: [
                      if (group.rows.length > 1 || group.rows.first.name.isNotEmpty)
                        Text(
                          group.name,
                          style: TapText.sans(10.6786, height: 15.5, weight: FontWeight.w500, color: c.mutedFg),
                        ),
                      for (final row in group.rows)
                        Row(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          spacing: 8 * k,
                          children: [
                            Expanded(
                              child: Text(
                                row.name.isNotEmpty ? row.name : group.name,
                                style: style.copyWith(color: row.latest != null ? c.fg : c.mutedFg),
                              ),
                            ),
                            Flexible(
                              child: Wrap(
                                alignment: WrapAlignment.end,
                                crossAxisAlignment: WrapCrossAlignment.center,
                                children: [
                                  Text(
                                    row.current,
                                    style: style.copyWith(color: row.latest != null ? c.fg2 : c.mutedFg),
                                  ),
                                  if (row.latest != null) ...[
                                    Text(' → ', style: style),
                                    Text(
                                      row.latest!,
                                      style: style.copyWith(color: c.fg, fontWeight: tapWeight(FontWeight.w600)),
                                    ),
                                  ],
                                ],
                              ),
                            ),
                          ],
                        ),
                    ],
                  ),
                ),
            ],
          );
        }
        final mobile = MediaQuery.sizeOf(context).width < 768;
        final groupWidth = (mobile ? 72 : 108) * 13 / 14;
        final nameWidth = (mobile ? 86 : 92) * 13 / 14;
        Widget cell(String text, {TextStyle? as, double? width}) {
          final child = Padding(
            padding: EdgeInsets.fromLTRB(0, 4 * k, 8 * k, 4 * k),
            child: Text(text, style: as ?? style),
          );
          return width == null ? Expanded(child: child) : SizedBox(width: width, child: child);
        }

        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Container(
              padding: EdgeInsets.only(bottom: k),
              decoration: BoxDecoration(
                border: Border(
                  bottom: BorderSide(color: c.border, width: k),
                ),
              ),
              child: Row(
                children: [
                  SizedBox(width: groupWidth + nameWidth),
                  cell('当前版本', as: TapText.sans(11.1429, height: 16.7143, color: c.mutedFg)),
                  cell('最新版本', as: TapText.sans(11.1429, height: 16.7143, color: c.mutedFg)),
                ],
              ),
            ),
            for (final (index, group) in groups.indexed)
              Container(
                decoration: index == 0
                    ? null
                    : BoxDecoration(
                        border: Border(
                          top: BorderSide(color: c.border, width: k),
                        ),
                      ),
                child: IntrinsicHeight(
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      SizedBox(
                        width: groupWidth + (group.rows.first.name.isEmpty ? nameWidth : 0),
                        child: Align(
                          alignment: Alignment.centerLeft,
                          child: Padding(
                            padding: EdgeInsets.only(right: 8 * k),
                            // 中文不在字與字之間折，只在空格處（「Agent」「对话解析」各一行）；放不下的縮小。
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                for (final word in group.name.split(' '))
                                  FittedBox(
                                    fit: BoxFit.scaleDown,
                                    child: Text(word, softWrap: false, style: style),
                                  ),
                              ],
                            ),
                          ),
                        ),
                      ),
                      Expanded(
                        child: Column(
                          children: [
                            for (final row in group.rows)
                              Row(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  if (row.name.isNotEmpty) cell(row.name, width: nameWidth),
                                  cell(row.current, as: row.latest != null ? style.copyWith(color: c.fg) : null),
                                  cell(
                                    row.latest ?? '-',
                                    as: row.latest != null
                                        ? style.copyWith(color: c.fg, fontWeight: tapWeight(FontWeight.w500))
                                        : null,
                                  ),
                                ],
                              ),
                          ],
                        ),
                      ),
                    ],
                  ),
                ),
              ),
          ],
        );
      },
    );
  }
}

/// 一條更新記錄：第一行是簡體中文，接著的續行（英文）用說明灰寫在下面；舊的單語記錄只有一行。
/// 感謝語後緊接的 `@帳號` 轉為可點擊連結（連至 GitHub 主頁），其餘字樣維持純文字。
Widget _noteText(String text, TextStyle style, Color secondary) =>
    _NoteText(text: text, style: style, secondary: secondary);

@visibleForTesting
Widget buildReleaseNoteText(String text, TextStyle style, Color secondary) => _noteText(text, style, secondary);

class _NoteText extends StatefulWidget {
  const _NoteText({required this.text, required this.style, required this.secondary});

  final String text;
  final TextStyle style;
  final Color secondary;

  @override
  State<_NoteText> createState() => _NoteTextState();
}

class _NoteTextState extends State<_NoteText> {
  final _recognizers = <TapGestureRecognizer>[];
  late List<ReleaseNotePart> _firstParts;
  List<ReleaseNotePart>? _restParts;

  @override
  void initState() {
    super.initState();
    _rebuildSegments();
  }

  @override
  void didUpdateWidget(_NoteText old) {
    super.didUpdateWidget(old);
    if (old.text != widget.text) _rebuildSegments();
  }

  @override
  void dispose() {
    _disposeRecognizers();
    super.dispose();
  }

  void _disposeRecognizers() {
    for (final recognizer in _recognizers) {
      recognizer.dispose();
    }
    _recognizers.clear();
  }

  void _rebuildSegments() {
    _disposeRecognizers();
    final cut = widget.text.indexOf('\n');
    if (cut < 0) {
      _firstParts = parseReleaseNoteThanks(widget.text);
      _restParts = null;
    } else {
      _firstParts = parseReleaseNoteThanks(widget.text.substring(0, cut));
      _restParts = parseReleaseNoteThanks(widget.text.substring(cut));
    }
    void bind(List<ReleaseNotePart> parts) {
      for (final part in parts) {
        final url = part.url;
        if (url == null) continue;
        _recognizers.add(
          TapGestureRecognizer()
            ..onTap = () {
              if (mounted) openUrl(context, url);
            },
        );
      }
    }

    bind(_firstParts);
    if (_restParts != null) bind(_restParts!);
  }

  @override
  Widget build(BuildContext context) {
    final rest = _restParts;
    if (_recognizers.isEmpty) {
      if (rest == null) return Text(widget.text, style: widget.style);
      final cut = widget.text.indexOf('\n');
      return Text.rich(
        TextSpan(
          text: widget.text.substring(0, cut),
          style: widget.style,
          children: [
            TextSpan(
              text: widget.text.substring(cut),
              style: widget.style.copyWith(color: widget.secondary),
            ),
          ],
        ),
      );
    }

    final linkColor = TapTheme.colorsOf(context).link;
    var linkIndex = 0;

    List<InlineSpan> spansOf(List<ReleaseNotePart> parts, TextStyle base) => [
      for (final part in parts)
        if (part.url != null)
          TextSpan(
            text: part.text,
            style: base.copyWith(color: linkColor, decoration: TextDecoration.underline, decorationColor: linkColor),
            recognizer: _recognizers[linkIndex++],
          )
        else
          TextSpan(text: part.text, style: base),
    ];

    final children = <InlineSpan>[
      ...spansOf(_firstParts, widget.style),
      if (rest != null) ...spansOf(rest, widget.style.copyWith(color: widget.secondary)),
    ];
    return Text.rich(TextSpan(style: widget.style, children: children));
  }
}

/// 更新說明（`.update-notes`）：一行一項，太長時在框裡捲；跨多個版本時每段寫版本標題，只有一個版本時不寫標題。
class _Notes extends StatelessWidget {
  const _Notes({required this.notes});

  final String? notes;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final lines = noteLines(notes);
    final headers = lines.where((line) => !line.item).length;
    final shown = headers > 1 ? lines : lines.where((line) => line.item).toList();
    if (shown.isEmpty) return const SizedBox.shrink();
    final style = TapText.sans(12.0714, height: 18.7107, color: c.fg2);
    return Semantics(
      label: '更新说明',
      child: Container(
        constraints: const BoxConstraints(maxHeight: 220 * 13 / 14),
        margin: EdgeInsets.only(top: 2 * k),
        decoration: BoxDecoration(color: c.muted, borderRadius: BorderRadius.circular(TapSizes.radiusMd * k)),
        child: SingleChildScrollView(
          padding: EdgeInsets.fromLTRB(12 * k, 8 * k, 12 * k, 8 * k),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              for (final (index, line) in shown.indexed)
                Padding(
                  padding: EdgeInsets.only(top: index > 0 ? 4 * k : 0),
                  child: line.item
                      ? Row(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            SizedBox(
                              width: 14 * k,
                              child: Text('•', style: style),
                            ),
                            Expanded(child: _noteText(line.text, style, c.mutedFg)),
                          ],
                        )
                      : Text(
                          line.text,
                          style: style.copyWith(color: c.fg, fontWeight: tapWeight(FontWeight.w500)),
                        ),
                ),
            ],
          ),
        ),
      ),
    );
  }
}

/// 下載進度（`.update-progress`）：6 高的長條與「正在下载 6.2 / 9.0 MB」。
class _Progress extends StatelessWidget {
  const _Progress({required this.received, required this.total});

  final int received;
  final int total;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final percent = percentOf(received, total);
    return Padding(
      padding: EdgeInsets.only(top: 4 * k),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: 6 * k,
        children: [
          Semantics(
            label: '下载进度',
            value: percent == null ? null : '$percent%',
            child: ClipRRect(
              borderRadius: BorderRadius.circular(999),
              child: Container(
                height: 6 * k,
                color: c.muted,
                alignment: Alignment.centerLeft,
                child: AnimatedFractionallySizedBox(
                  duration: const Duration(milliseconds: 400),
                  curve: tapEase,
                  widthFactor: (percent ?? 0) / 100,
                  heightFactor: 1,
                  child: Container(color: c.brandFill),
                ),
              ),
            ),
          ),
          Text(
            '正在下载 ${formatSize(received)}${total > 0 ? ' / ${formatSize(total)}' : ''}',
            style: TapText.sans(
              11.6071,
              height: 17.4107,
              color: c.fg2,
            ).copyWith(fontFeatures: const [FontFeature.tabularFigures()]),
          ),
        ],
      ),
    );
  }
}

/// 重新啟動前的提醒（Impact）：正在執行的會話由保管程序拿著，照樣跑；沒有保管程序的才會結束，寫出幾個。只換前端時
/// 都不影響。要先遷移時前面先寫遷移與移除舊 App（[migrateImpact]）。
class _Impact extends StatelessWidget {
  const _Impact({
    required this.impact,
    required this.restart,
    required this.app,
    this.migrate = false,
    this.loading = false,
    this.lockoutNote,
  });

  final ({int running, int busy, int ending})? impact;
  final bool restart;
  final bool app;

  /// 更新前先遷移到系統服務（後端的 migrate；這時 restart 一定是 true、App 不跟著換）。
  final bool migrate;
  final bool loading;

  /// 重啟後若目標執行內核與目前原生用戶端不相容，額外於確認區強提示。
  final String? lockoutNote;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final impact = this.impact;
    if (restart && loading && impact == null) {
      return Semantics(
        liveRegion: true,
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.center,
          spacing: 6 * k,
          children: [
            Spinner(size: 13 * k, color: c.mutedFg),
            Expanded(
              child: Text('正在检查运行中的会话影响…', style: TapText.sans(11.6071, height: 17.4107, color: c.mutedFg)),
            ),
          ],
        ),
      );
    }
    final ending = impact?.ending ?? 0;
    final text = !restart
        ? '仅更新网页客户端，不重启执行内核，正在执行的会话不受影响。'
        : impact == null
        ? '执行内核将重启，页面连接会中断几秒；正在执行的会话不会中断。'
        : impact.running == 0
        ? '执行内核将重启；现在没有正在执行的会话。'
        : '执行内核将重启，页面连接会中断几秒；${impact.running} 个正在执行的会话${impact.busy > 0 ? '（其中 ${impact.busy} 个正在工作）' : ''}${ending == impact.running
              ? '会结束（未由保管程序托管），之后可在会话中恢复。'
              : ending > 0
              ? '不会中断，仅 $ending 个未由保管程序托管的会话会结束，之后可在会话中恢复。'
              : '不会中断，继续执行。'}';
    final color = (ending > 0 || lockoutNote != null) ? c.destructive : c.fg2;
    return Semantics(
      liveRegion: true,
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        spacing: 6 * k,
        children: [
          Padding(
            padding: EdgeInsets.only(top: 2 * k),
            child: TapIconView(restart ? TapIcon.circleAlert : TapIcon.info, size: 14, color: color),
          ),
          Expanded(
            child: Text(
              '${restart && migrate ? migrateImpact : ''}$text${restart && app && !migrate ? '旧版托管应用随之更换，已打开的窗口会重新打开。' : ''}${lockoutNote != null ? '\n$lockoutNote' : ''}',
              style: TapText.sans(11.6071, height: 17.4107, color: color),
            ),
          ),
        ],
      ),
    );
  }
}

/// 新版本卡片裡一直寫著的一段（網頁端卡片裡的 `.update-impact`，帶 CircleAlert）：還由旧版托管应用代管時的 [migrateNote]。
class _CardNote extends StatelessWidget {
  const _CardNote(this.text);

  final String text;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    return Semantics(
      container: true,
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        spacing: 6 * k,
        children: [
          Padding(
            padding: EdgeInsets.only(top: 2 * k),
            child: TapIconView(TapIcon.circleAlert, size: 14, color: c.fg2),
          ),
          Expanded(
            child: Text(text, style: TapText.sans(11.6071, height: 17.4107, color: c.fg2)),
          ),
        ],
      ),
    );
  }
}

/// 正在更新（Updating）：從按下到換好一直是這一段；要重啟服務時，讀不到後端的那幾秒寫「服务正在重启」。
class _Updating extends StatelessWidget {
  const _Updating({required this.kind, required this.target, required this.restart, required this.waiting, this.log});

  final String kind;
  final String? target;
  final bool restart;
  final bool waiting;
  final String? log;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final target = this.target;
    final title = switch (kind) {
      'restart' => '正在重启执行内核',
      'rollback' => target != null ? '正在回到 $target' : '正在回到上一版',
      _ => target != null ? '正在更新到 $target' : '正在更新',
    };
    final after = kind == 'restart' ? '执行内核就绪后会自动重新连接。' : '完成后这里会显示新的版本。';
    final note = waiting
        ? '执行内核正在重启，正在等待重新连接。$after'
        : restart
        ? '执行内核将重启，连接会暂时中断。$after受保管程序托管的会话继续执行。'
        : '正在换成新版本，不重启执行内核。$after';
    final log = this.log;
    return _UpdateCard(
      children: [
        Semantics(
          liveRegion: true,
          child: Row(
            spacing: 8 * k,
            children: [
              Spinner(size: 16, color: c.fg),
              Text(
                title,
                style: TapText.sans(13, height: 19.5, weight: FontWeight.w600, color: c.fg),
              ),
            ],
          ),
        ),
        Text(note, style: TapText.sans(11.6071, height: 17.9911, color: c.mutedFg)),
        if (log != null && log.isNotEmpty) _LogDetails(text: log),
      ],
    );
  }
}

/// 紀錄（英文的命令輸出）：收在「查看日志」裡，沒成功時直接攤開；停在最底（出錯的原因在最後）。
class _LogDetails extends StatefulWidget {
  const _LogDetails({required this.text, this.open = false});

  final String text;
  final bool open;

  @override
  State<_LogDetails> createState() => _LogDetailsState();
}

class _LogDetailsState extends State<_LogDetails> {
  late var _open = widget.open;
  final _scroll = ScrollController();

  @override
  void dispose() {
    _scroll.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    if (_open) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (_scroll.hasClients) _scroll.jumpTo(_scroll.position.maxScrollExtent);
      });
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        TouchHitPad(
          minWidth: 36,
          minHeight: 36,
          child: FocusTap(
            onTap: () => setState(() => _open = !_open),
            unit: k,
            child: Semantics(
              button: true,
              expanded: _open,
              child: GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTap: () => setState(() => _open = !_open),
                child: Padding(
                  padding: EdgeInsets.symmetric(horizontal: (setX + 1) * k, vertical: 6 * k),
                  child: Text('查看日志', style: TapText.sans(11.6071, height: 17.4107, color: c.brand)),
                ),
              ),
            ),
          ),
        ),
        if (_open)
          Container(
            constraints: const BoxConstraints(maxHeight: 220 * 13 / 14),
            width: double.infinity,
            margin: EdgeInsets.only(top: 10 * k),
            decoration: BoxDecoration(
              color: c.codeBg,
              border: Border.all(color: c.codeBorder, width: k),
              borderRadius: BorderRadius.circular(TapSizes.radiusMd * k),
            ),
            child: SingleChildScrollView(
              controller: _scroll,
              padding: EdgeInsets.symmetric(vertical: 10 * k, horizontal: setX * k),
              child: SelectableText(widget.text, style: TapText.mono(10.6786, height: 16.5518, color: c.codeFg)),
            ),
          ),
      ],
    );
  }
}

/// 獨立的「更新日志（Release Notes）」區塊：不論目前是否有待安裝更新，皆可按版本分段瀏覽最新與歷史變更說明。
class _ReleaseNotesSection extends StatefulWidget {
  const _ReleaseNotesSection({
    this.title = '更新日志',
    this.collapsible = false,
    this.checkButtonLabel = '检查更新',
    this.releasePageUrl,
    required this.sections,
    required this.installedVersion,
    required this.latestVersion,
    required this.hasNewer,
    required this.channel,
    this.lang = 'zh',
    this.onLangChanged,
  });

  final String title;
  final bool collapsible;
  final String checkButtonLabel;
  final String? releasePageUrl;
  final List<ReleaseNoteSection> sections;
  final String? installedVersion;
  final String? latestVersion;
  final bool hasNewer;
  final String channel;
  final String lang;
  final ValueChanged<String>? onLangChanged;

  @override
  State<_ReleaseNotesSection> createState() => _ReleaseNotesSectionState();
}

class _ReleaseNotesSectionState extends State<_ReleaseNotesSection> {
  static const _initialLimit = 1;
  var _expanded = false;
  var _open = false;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final total = widget.sections.length;
    final visible = _expanded || total <= _initialLimit
        ? widget.sections
        : widget.sections.take(_initialLimit).toList();
    final hiddenCount = total - visible.length;
    final pageUrl = widget.releasePageUrl ?? _releasesPageUrl;
    final note = total > 0
        ? '${channelName(widget.channel)}最近 $total 个版本的发布说明'
        : '点击「${widget.checkButtonLabel}」后即可获取该频道的更新日志。';

    final bodyChildren = <Widget>[
      if (widget.onLangChanged != null)
        SettingRow(
          title: '显示语言',
          trailing: SettingsSeg<String>(
            label: '${widget.title}语言',
            value: widget.lang,
            options: const [('zh', '中文'), ('en', 'English')],
            onChanged: widget.onLangChanged,
          ),
        ),
      if (visible.isEmpty)
        Padding(
          padding: EdgeInsets.symmetric(horizontal: setX * k, vertical: 14 * k),
          child: Text(
            '暂无可显示的更新日志，请点击上方「${widget.checkButtonLabel}」获取最新版本说明。',
            style: TapText.sans(12.0714, height: 18.5, color: c.mutedFg),
          ),
        )
      else ...[
        for (final (index, section) in visible.indexed)
          _ReleaseNoteEntry(
            section: section,
            channel: widget.channel,
            isCurrent: widget.installedVersion != null && section.version == widget.installedVersion,
            isLatestNewer: widget.hasNewer && index == 0 && section.version == widget.latestVersion,
          ),
        if (total > _initialLimit)
          SettingsEntry(
            title: _expanded ? '收起较早版本' : '展开其余 $hiddenCount 个历史版本',
            icon: _expanded ? TapIcon.chevronUp : TapIcon.chevronDown,
            onTap: () => setState(() => _expanded = !_expanded),
          ),
      ],
      SettingsEntry(title: '在 GitHub 查看全部发布说明', icon: TapIcon.externalLink, onTap: () => openUrl(context, pageUrl)),
    ];

    if (widget.collapsible) {
      return SettingsSection(
        children: [
          SettingsEntry(
            title: widget.title,
            meta: [if (total > 0) '${channelName(widget.channel)} · $total 个版本'],
            icon: _open ? TapIcon.chevronUp : TapIcon.chevronDown,
            onTap: () => setState(() => _open = !_open),
          ),
          if (_open) ...bodyChildren,
        ],
      );
    }

    return SettingsSection(title: widget.title, note: note, children: bodyChildren);
  }
}

class _ReleaseNoteEntry extends StatelessWidget {
  const _ReleaseNoteEntry({
    required this.section,
    required this.channel,
    required this.isCurrent,
    required this.isLatestNewer,
  });

  final ReleaseNoteSection section;
  final String channel;
  final bool isCurrent;
  final bool isLatestNewer;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final itemStyle = TapText.sans(11.8, height: 18.2, color: c.fg2);
    return Padding(
      padding: EdgeInsets.fromLTRB(setX * k, 12 * k, setX * k, 12 * k),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            spacing: 6 * k,
            children: [
              Expanded(
                child: Row(
                  spacing: 6 * k,
                  children: [
                    Flexible(
                      child: Text(
                        section.version.isNotEmpty
                            ? versionWithKind(section.version, channel: channel)
                            : section.heading,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TapText.mono(12.2, height: 18.0, weight: FontWeight.w600, color: c.fg),
                      ),
                    ),
                    if (isCurrent)
                      _VersionBadge(label: '当前版本', color: c.brand, bg: c.brandSoft)
                    else if (isLatestNewer)
                      _VersionBadge(label: '新版本', color: c.success, bg: mix(c.success, 0.14, c.bg)),
                  ],
                ),
              ),
              if (section.date case final date? when date.isNotEmpty)
                Text(date, style: TapText.sans(11.1429, height: 16.5, color: c.mutedFg)),
            ],
          ),
          SizedBox(height: 6 * k),
          for (final (idx, item) in section.items.indexed)
            Padding(
              padding: EdgeInsets.only(top: idx > 0 ? 3.5 * k : 0),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  SizedBox(
                    width: 13 * k,
                    child: Text('•', style: itemStyle.copyWith(color: c.mutedFg)),
                  ),
                  Expanded(child: _noteText(item, itemStyle, c.mutedFg)),
                ],
              ),
            ),
        ],
      ),
    );
  }
}

class _VersionBadge extends StatelessWidget {
  const _VersionBadge({required this.label, required this.color, required this.bg});

  final String label;
  final Color color;
  final Color bg;

  @override
  Widget build(BuildContext context) {
    final k = cssPx(context);
    return Container(
      padding: EdgeInsets.symmetric(horizontal: 6 * k, vertical: 1.5 * k),
      decoration: BoxDecoration(color: bg, borderRadius: BorderRadius.circular(TapSizes.radiusPill)),
      child: Text(
        label,
        style: TapText.sans(10.2, height: 14.0, weight: FontWeight.w500, color: color),
      ),
    );
  }
}

/// 開發版頻道的私有倉庫與 GitHub 存取權杖設定表單（內嵌於「更新频道」區塊）。
class _DevChannelForm extends StatelessWidget {
  const _DevChannelForm({
    required this.repoController,
    required this.tokenController,
    required this.hasToken,
    required this.showToken,
    required this.busy,
    required this.disabled,
    required this.canCancel,
    required this.error,
    this.tokenHint = '令牌仅保存在当前执行内核本机，不回显，且不会用于正式版或预览版。',
    required this.onToggleShowToken,
    required this.onSave,
    required this.onClearToken,
    required this.onCancel,
  });

  final TextEditingController repoController;
  final TextEditingController tokenController;
  final bool hasToken;
  final bool showToken;
  final bool busy;
  final bool disabled;
  final bool canCancel;
  final String? error;
  final String tokenHint;
  final VoidCallback onToggleShowToken;
  final VoidCallback onSave;
  final VoidCallback onClearToken;
  final VoidCallback onCancel;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final labelStyle = TapText.sans(12.0714, height: 18.0, weight: FontWeight.w500, color: c.fg);
    final hintStyle = TapText.sans(11.1429, height: 16.7143, color: c.mutedFg);
    return Padding(
      padding: EdgeInsets.fromLTRB(setX * k, 12 * k, setX * k, 14 * k),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: 12 * k,
        children: [
          Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            spacing: 6 * k,
            children: [
              Text('私有仓库', style: labelStyle),
              _DevInputBox(
                controller: repoController,
                label: '私有仓库地址',
                placeholder: 'owner/repo 或 https://github.com/owner/repo',
              ),
              Text('仅开发版使用此仓库；支持填写 owner/repo 或完整 GitHub 仓库地址。', style: hintStyle),
            ],
          ),
          Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            spacing: 6 * k,
            children: [
              Row(
                spacing: 8 * k,
                children: [
                  Text('GitHub 访问令牌', style: labelStyle),
                  if (hasToken)
                    const MetricPill(text: '已保存', tone: MetricTone.success, icon: TapIcon.circleCheck, compact: true),
                ],
              ),
              _DevInputBox(
                controller: tokenController,
                label: 'GitHub 访问令牌',
                placeholder: hasToken ? '留空保持已保存的令牌不变' : '请输入具备 Releases 读取权限的令牌',
                obscure: !showToken,
                trailing: TouchHitPad(
                  minWidth: 38,
                  minHeight: 38,
                  child: FocusTap(
                    onTap: onToggleShowToken,
                    radius: TapSizes.radiusSm * k,
                    unit: k,
                    child: Semantics(
                      container: true,
                      button: true,
                      label: showToken ? '隐藏访问令牌' : '显示访问令牌',
                      excludeSemantics: true,
                      onTap: onToggleShowToken,
                      child: GestureDetector(
                        behavior: HitTestBehavior.opaque,
                        onTap: onToggleShowToken,
                        child: Padding(
                          padding: EdgeInsets.all(4 * k),
                          child: TapIconView(showToken ? TapIcon.eyeOff : TapIcon.eye, size: 14 * k, color: c.mutedFg),
                        ),
                      ),
                    ),
                  ),
                ),
              ),
              Text(tokenHint, style: hintStyle),
            ],
          ),
          if (error != null && error!.isNotEmpty) _Problem(error!, inCard: true),
          Wrap(
            crossAxisAlignment: WrapCrossAlignment.center,
            spacing: 8 * k,
            runSpacing: 8 * k,
            children: [
              TapButton(
                label: '保存配置',
                icon: TapIcon.check,
                iconSize: 14,
                primary: true,
                spin: busy,
                onPressed: disabled ? null : onSave,
              ),
              if (hasToken) TapButton(label: '清除令牌', small: true, onPressed: disabled ? null : onClearToken),
              if (canCancel) TapButton(label: '取消', small: true, onPressed: disabled ? null : onCancel),
            ],
          ),
        ],
      ),
    );
  }
}

class _DevInputBox extends StatefulWidget {
  const _DevInputBox({
    required this.controller,
    required this.label,
    required this.placeholder,
    this.obscure = false,
    this.trailing,
  });

  final TextEditingController controller;
  final String label;
  final String placeholder;
  final bool obscure;
  final Widget? trailing;

  @override
  State<_DevInputBox> createState() => _DevInputBoxState();
}

class _DevInputBoxState extends State<_DevInputBox> {
  final _focus = FocusNode();

  @override
  void initState() {
    super.initState();
    _focus.addListener(() {
      if (mounted) setState(() {});
    });
  }

  @override
  void dispose() {
    _focus.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final focused = _focus.hasFocus;
    return Semantics(
      label: widget.label,
      textField: true,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: _focus.requestFocus,
        child: AnimatedContainer(
          duration: TapMotion.fast,
          constraints: BoxConstraints(minHeight: 36 * k),
          padding: EdgeInsets.symmetric(horizontal: 10 * k, vertical: 6 * k),
          decoration: BoxDecoration(
            color: c.bg,
            borderRadius: BorderRadius.circular(TapSizes.radiusSm * k),
            border: Border.all(color: focused ? c.brand.withValues(alpha: 0.45) : c.border, width: k),
            boxShadow: [if (focused) BoxShadow(color: c.brand.withValues(alpha: 0.12), spreadRadius: 3 * k)],
          ),
          child: Row(
            spacing: 6 * k,
            children: [
              Expanded(
                child: CupertinoTextField(
                  cursorOpacityAnimates: cursorOpacityAnimatesOf(context),
                  controller: widget.controller,
                  focusNode: _focus,
                  obscureText: widget.obscure,
                  decoration: null,
                  padding: EdgeInsets.zero,
                  style: TapText.mono(12.5357, height: 18.5, color: c.fg),
                  placeholder: widget.placeholder,
                  placeholderStyle: TapText.sans(12.0714, height: 18.5, color: c.mutedFg),
                  cursorColor: c.brand,
                  autocorrect: false,
                  enableSuggestions: false,
                  textCapitalization: TextCapitalization.none,
                ),
              ),
              ?widget.trailing,
            ],
          ),
        ),
      ),
    );
  }
}

// iOS 用戶端的取得與更新方式：
// - iOS 開發版（App 自身發佈頻道為 `dev`）：頂部提供「应用内签名更新」，直連使用者自建 HTTPS 簽名服務檢查更新、輪詢簽名進度並拉起安裝；
// - 正式版與預覽版：透過簽名工具（SideStore / AltStore）訂閱來源，或直接下載未簽名 .ipa 自行簽名。
import 'dart:async';

import 'package:cupertino_ui/cupertino_ui.dart' show CupertinoTextField;
import 'package:flutter/foundation.dart' show defaultTargetPlatform;
import 'package:flutter/services.dart' show Clipboard, ClipboardData, TextCapitalization;
import 'package:flutter/widgets.dart';

import '../../api/api.dart' show ApiError;
import '../../logic/compat.dart' show normalizeChannel, versionWithChannel;
import '../../logic/ios_signer_update.dart';
import '../../logic/ios_update_source.dart';
import '../../logic/update.dart' show ClientDownloadUrls, ClientRelease, clientNewerText;
import '../../platform/open_url.dart' show openUrl, tryOpenUrl;
import '../../platform/platform.dart' show isWebApp;
import '../../state/direct_client_updater.dart' show DirectClientUpdater;
import '../../state/notice_feeds.dart' show ownClientVersion;
import '../../state/prefs.dart';
import '../../state/self_update.dart' show debugSelfUpdateIsWeb;
import '../../state/servers.dart';
import '../../theme/theme.dart';
import '../../ui/controls.dart';
import '../../ui/cursor_blink.dart';
import '../../ui/form.dart' show cssPx;
import '../../ui/icon.dart';
import '../../ui/key_focus.dart';
import '../../ui/metric_cards.dart' show MetricPill, MetricTone;
import '../../ui/sheet.dart' show showSheet;
import 'parts.dart';
import 'release_notes.dart' show EmbeddedReleaseNotes;
import 'settings.dart' show SettingsScope;

/// iOS 用戶端更新方式卡片：開發版頂部顯示「应用内签名更新」，下方並列「添加到 SideStore / AltStore」與「下载安装包」。
class IosUpdateCard extends StatefulWidget {
  const IosUpdateCard({
    super.key,
    required this.selectedChannel,
    this.ownChannel,
    this.ownVersion,
    this.prefs,
    this.servers,
    required this.release,
    required this.candidate,
    required this.checked,
    required this.checkError,
    required this.isChannelSwitch,
    required this.resolveDownload,
    required this.ensureCandidate,
  });

  /// 目前在設定頁選中的用戶端更新頻道（`stable`、`preview`、`dev`）。
  final String selectedChannel;

  /// App 自身編入的發佈頻道（可選覆寫；未提供時依 [ownVersion] 或 [ownClientVersion] 推算）。
  final String? ownChannel;

  /// App 自身編入的版本字串（未提供時取 [ownClientVersion]）。
  final String? ownVersion;

  /// 本機偏好（保存簽名服務 HTTPS 位址與所選專案，不含權杖）。
  final Prefs? prefs;

  /// 本機系統憑據庫（加密保存簽名服務訪問權杖）。
  final Servers? servers;

  /// 有新版本或跨頻道切換時的目標版本；已是最新或尚未檢查時為 null。
  final ClientRelease? release;

  /// 目前頻道最新的 iOS 候選版本（即使已是最新，也供重新簽名或重裝時直接下載 .ipa）。
  final ClientRelease? candidate;

  /// 目前頻道是否已完成過至少一次檢查。
  final bool checked;

  /// 最近一次檢查的錯誤訊息（有值時允許點擊重新檢查並下載）。
  final String? checkError;

  /// 是否為跨頻道切換。
  final bool isChannelSwitch;

  /// 取得實際下載網址（處理私有倉資產解析）。
  final Future<ClientDownloadUrls> Function(ClientRelease target) resolveDownload;

  /// 尚未檢查過時，主動檢查目前頻道並回傳可用的最新 iOS 候選版本。
  final Future<({ClientRelease? candidate, String? error})> Function() ensureCandidate;

  @override
  State<IosUpdateCard> createState() => _IosUpdateCardState();
}

class _IosUpdateCardState extends State<IosUpdateCard> {
  final _fallbackPrefs = Prefs.memory();
  final _fallbackServers = Servers(MemoryStore());

  IosSigningSourceStatus _sourceStatus = IosSigningSourceStatus.checking;
  var _probeSeq = 0;
  IosSigningTool? _openingTool;
  IosSigningTool? _failedTool;
  var _copied = false;
  var _confirmSwitch = false;
  var _resolvingDownload = false;
  String? _downloadStage;
  String? _downloadError;
  Timer? _copiedTimer;

  String get _channel => normalizeChannel(widget.selectedChannel) ?? 'stable';
  String? get _sourceUrl => iosSigningSourceUrlForChannel(_channel);

  @override
  void initState() {
    super.initState();
    if (_sourceUrl != null) {
      unawaited(_probeSource());
    }
  }

  @override
  void didUpdateWidget(IosUpdateCard oldWidget) {
    super.didUpdateWidget(oldWidget);
    final oldChannel = normalizeChannel(oldWidget.selectedChannel) ?? 'stable';
    if (oldChannel != _channel) {
      // 正式版與預覽版使用各自獨立的來源檔：切換頻道時一律作廢舊探測並重新探測，避免沿用另一頻道的狀態。
      ++_probeSeq;
      _copiedTimer?.cancel();
      _copied = false;
      _failedTool = null;
      _confirmSwitch = false;
      _downloadError = null;
      if (_sourceUrl != null) {
        unawaited(_probeSource());
      }
    }
    if (oldWidget.release?.url != widget.release?.url ||
        oldWidget.release?.build != widget.release?.build ||
        oldWidget.candidate?.url != widget.candidate?.url) {
      _confirmSwitch = false;
      _downloadError = null;
    }
  }

  @override
  void dispose() {
    _copiedTimer?.cancel();
    _fallbackServers.dispose();
    _fallbackPrefs.dispose();
    super.dispose();
  }

  Future<void> _probeSource() async {
    final channel = _channel;
    final seq = ++_probeSeq;
    if (mounted) {
      setState(() {
        _sourceStatus = IosSigningSourceStatus.checking;
        _failedTool = null;
      });
    }
    final result = await probeIosSigningSource(channel: channel);
    if (!mounted || seq != _probeSeq) return;
    setState(() {
      _sourceStatus = switch (result) {
        IosSigningSourceProbeResult.available => IosSigningSourceStatus.available,
        IosSigningSourceProbeResult.notFound => IosSigningSourceStatus.notFound,
        IosSigningSourceProbeResult.unreachable => IosSigningSourceStatus.unreachable,
      };
    });
  }

  Future<void> _addToSigningTool(IosSigningTool tool) async {
    final sourceUrl = _sourceUrl;
    if (_openingTool != null || sourceUrl == null) return;
    setState(() {
      _openingTool = tool;
      _failedTool = null;
    });
    final opened = await openIosSigningSource(tool, sourceUrl);
    if (!mounted) return;
    setState(() {
      _openingTool = null;
      _failedTool = opened ? null : tool;
    });
  }

  Future<void> _copySourceUrl() async {
    final sourceUrl = _sourceUrl;
    if (sourceUrl == null) return;
    await Clipboard.setData(ClipboardData(text: sourceUrl));
    if (!mounted) return;
    _copiedTimer?.cancel();
    setState(() => _copied = true);
    _copiedTimer = Timer(const Duration(seconds: 3), () {
      if (mounted) setState(() => _copied = false);
    });
  }

  /// 直接開啟 `.ipa` 下載網址；若尚未檢查過則先查詢目前頻道最新版本再開啟。
  Future<void> _downloadIpa({ClientRelease? target}) async {
    if (_resolvingDownload) return;
    setState(() {
      _resolvingDownload = true;
      _downloadError = null;
      _downloadStage = target == null ? '正在检查最新版本…' : '正在获取下载地址…';
    });
    try {
      var effective = target;
      if (effective == null) {
        final result = await widget.ensureCandidate();
        if (!mounted) return;
        effective = result.candidate;
        if (effective == null) {
          setState(() {
            _downloadError = (result.error?.isNotEmpty ?? false) ? result.error : '当前频道尚无适用于 iOS 的 .ipa 安装包';
          });
          return;
        }
        setState(() => _downloadStage = '正在获取下载地址…');
      }
      final resolved = await widget.resolveDownload(effective);
      if (mounted) {
        await openUrl(context, resolved.url);
      }
    } on ApiError catch (e) {
      if (mounted) setState(() => _downloadError = e.message);
    } catch (_) {
      if (mounted) setState(() => _downloadError = '无法获取客户端安装包下载地址');
    } finally {
      if (mounted) {
        setState(() {
          _resolvingDownload = false;
          _downloadStage = null;
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final mode = resolveIosSigningSourceMode(channel: _channel, status: _sourceStatus);
    final sourceUsable = mode == IosSigningSourceMode.available;
    final settings = SettingsScope.maybeOf(context);
    final effectiveOwnVersion = widget.ownVersion ?? ownClientVersion;
    final showInAppSigner = isIosDevInAppUpdateSupported(
      isWeb: debugSelfUpdateIsWeb ?? isWebApp,
      platform: defaultTargetPlatform,
      ownVersion: effectiveOwnVersion,
      ownChannelOverride: widget.ownChannel,
    );
    final effectivePrefs = widget.prefs ?? settings?.prefs ?? DirectClientUpdater.instance.prefs ?? _fallbackPrefs;
    final effectiveServers = widget.servers ?? settings?.servers ?? _fallbackServers;

    return SettingsSection(
      title: widget.isChannelSwitch ? '客户端频道切换' : 'iOS 更新方式',
      children: [
        // 與下一列之間的分隔線由設定卡片繪製，這裡不再另畫一條。
        if (showInAppSigner)
          _IosDevInAppSignerPane(prefs: effectivePrefs, servers: effectiveServers, ownVersion: effectiveOwnVersion),
        LayoutBuilder(
          builder: (context, constraints) {
            final sideBySide = constraints.maxWidth >= 520 * k;
            final sourcePane = _buildSigningSourceOption(context, mode: mode);
            final ipaPane = _buildIpaOption(context, promotePrimary: !sourceUsable && !showInAppSigner);
            if (!sideBySide) {
              return Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  sourcePane,
                  Container(height: k, color: c.border),
                  ipaPane,
                ],
              );
            }
            return IntrinsicHeight(
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Expanded(child: sourcePane),
                  Container(width: k, color: c.border),
                  Expanded(child: ipaPane),
                ],
              ),
            );
          },
        ),
      ],
    );
  }

  Widget _buildSigningSourceOption(BuildContext context, {required IosSigningSourceMode mode}) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final isStable = _channel == 'stable';
    final channelText = isStable ? '正式版' : '预览版';
    final sourceUrl = _sourceUrl;

    final (pillText, pillTone) = switch (mode) {
      IosSigningSourceMode.available => ('推荐', MetricTone.brand),
      IosSigningSourceMode.checking => ('检查中', MetricTone.neutral),
      IosSigningSourceMode.notFound => ('尚未发布', MetricTone.neutral),
      IosSigningSourceMode.unreachable => ('暂不可用', MetricTone.neutral),
      IosSigningSourceMode.devExcluded => ('不含开发版', MetricTone.neutral),
    };

    final description = switch (mode) {
      IosSigningSourceMode.available =>
        '通过 SideStore 或 AltStore 订阅$channelText更新来源，后续可在工具内直接更新$channelText。'
            '若此前以其他方式或不同 Apple ID 安装，会成为独立应用，已保存的服务器需重新添加。',
      IosSigningSourceMode.checking => '正在检查$channelText签名工具来源是否可用…',
      IosSigningSourceMode.notFound =>
        isStable
            ? '尚未发布正式版来源，暂不可添加到 SideStore 或 AltStore。可切换至预览版，或先使用「下载安装包」获取更新。'
            : '尚未发布预览版来源，暂不可添加到 SideStore 或 AltStore。请先使用「下载安装包」获取更新。',
      IosSigningSourceMode.unreachable => '暂时无法读取来源，请检查网络连接后重试。',
      IosSigningSourceMode.devExcluded => '签名工具来源仅提供公开仓库的正式版与预览版，不包含开发版。如需更新开发版，请使用「下载安装包」。',
    };

    return Padding(
      key: const ValueKey('ios-update-source-option'),
      padding: EdgeInsets.symmetric(horizontal: setX * k, vertical: 14 * k),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        spacing: 8 * k,
        children: [
          Wrap(
            crossAxisAlignment: WrapCrossAlignment.center,
            spacing: 6 * k,
            runSpacing: 4 * k,
            children: [
              TapIconView(
                TapIcon.smartphone,
                size: 14 * k,
                color: mode == IosSigningSourceMode.available ? c.brand : c.mutedFg,
              ),
              Text(
                '通过签名工具更新',
                style: TapText.sans(13, height: 18, weight: FontWeight.w500, color: c.fg),
              ),
              MetricPill(text: pillText, tone: pillTone, compact: true),
            ],
          ),
          Text(description, style: TapText.sans(11.6071, height: 17.5, color: c.mutedFg)),
          if (mode == IosSigningSourceMode.checking)
            Row(
              mainAxisSize: MainAxisSize.min,
              spacing: 6 * k,
              children: [
                Spinner(size: 13 * k, color: c.mutedFg),
                Text('正在验证来源地址…', style: TapText.sans(11.6071, height: 17.5, color: c.mutedFg)),
              ],
            )
          else if (mode == IosSigningSourceMode.available && sourceUrl != null) ...[
            Wrap(
              spacing: 8 * k,
              runSpacing: 8 * k,
              children: [
                TapButton(
                  key: const ValueKey('ios-add-sidestore-btn'),
                  label: '添加到 SideStore',
                  icon: TapIcon.plus,
                  iconSize: 14,
                  small: true,
                  primary: true,
                  spin: _openingTool == IosSigningTool.sideStore,
                  onPressed: _openingTool != null ? null : () => unawaited(_addToSigningTool(IosSigningTool.sideStore)),
                ),
                TapButton(
                  key: const ValueKey('ios-add-altstore-btn'),
                  label: '添加到 AltStore',
                  icon: TapIcon.plus,
                  iconSize: 14,
                  small: true,
                  spin: _openingTool == IosSigningTool.altStore,
                  onPressed: _openingTool != null ? null : () => unawaited(_addToSigningTool(IosSigningTool.altStore)),
                ),
                TapButton(
                  key: const ValueKey('ios-copy-source-btn'),
                  label: _copied ? '已复制来源地址' : '复制来源地址',
                  icon: _copied ? TapIcon.check : TapIcon.copy,
                  iconSize: 13,
                  small: true,
                  onPressed: () => unawaited(_copySourceUrl()),
                ),
              ],
            ),
            if (_failedTool case final failed?)
              Semantics(
                liveRegion: true,
                child: Container(
                  key: const ValueKey('ios-open-failed-box'),
                  width: double.infinity,
                  padding: EdgeInsets.symmetric(horizontal: 10 * k, vertical: 8 * k),
                  decoration: BoxDecoration(
                    color: c.warningSoft,
                    border: Border.all(color: c.warning.withValues(alpha: 0.35), width: k),
                    borderRadius: BorderRadius.circular(TapSizes.radiusSm * k),
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    spacing: 6 * k,
                    children: [
                      Text(
                        '未能打开 ${failed.displayName}，请确认已安装，或复制来源地址后手动添加。',
                        style: TapText.sans(11.6071, height: 17.0, color: c.fg),
                      ),
                      Text(sourceUrl, style: TapText.mono(10.8, height: 15.5, color: c.fg2)),
                    ],
                  ),
                ),
              ),
          ] else if (mode == IosSigningSourceMode.notFound || mode == IosSigningSourceMode.unreachable)
            Wrap(
              spacing: 8 * k,
              runSpacing: 8 * k,
              children: [
                TapButton(
                  key: const ValueKey('ios-retry-source-btn'),
                  label: '重新检查来源',
                  icon: TapIcon.refreshCw,
                  iconSize: 13,
                  small: true,
                  onPressed: () => unawaited(_probeSource()),
                ),
              ],
            ),
        ],
      ),
    );
  }

  Widget _buildIpaOption(BuildContext context, {required bool promotePrimary}) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final release = widget.release;
    final candidate = widget.candidate;
    final hasError = widget.checkError != null && widget.checkError!.isNotEmpty;
    // 尚未檢查或上次檢查失敗時，點擊可先檢查並直接下載 .ipa；已確認該頻道無 iOS 資產時不顯示下載鍵。
    final canCheckAndDownload = release == null && candidate == null && (!widget.checked || hasError);

    final versionTitle = release == null
        ? null
        : widget.isChannelSwitch
        ? '切换客户端至 ${versionWithChannel(release.version, channel: release.channel)}'
        : clientNewerText(release);

    final String description;
    if (release != null) {
      description = '新版本为未签名的安装包 ${release.name.isNotEmpty ? release.name : '.ipa 安装包'}。下载后自行签名安装，安装后替换当前客户端。';
    } else if (candidate != null) {
      final name = candidate.name.isNotEmpty ? candidate.name : '.ipa 安装包';
      final verText = versionWithChannel(candidate.version, channel: widget.selectedChannel);
      final verPart = verText.isNotEmpty ? '（$verText）' : '';
      description = '当前已是该频道最新版本$verPart。如需重新签名或重装，可直接下载未签名的 $name。';
    } else if (canCheckAndDownload) {
      description = '可直接下载未签名的 .ipa 安装包自行签名安装。点击下方按钮将先检查当前频道最新版本，再打开安装包下载链接。';
    } else {
      description = '当前频道尚无适用于 iOS 的 .ipa 安装包。可切换其他更新频道或点击上方「检查客户端更新」重新查询。';
    }

    return Padding(
      key: const ValueKey('ios-update-ipa-option'),
      padding: EdgeInsets.symmetric(horizontal: setX * k, vertical: 14 * k),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        spacing: 8 * k,
        children: [
          Wrap(
            crossAxisAlignment: WrapCrossAlignment.center,
            spacing: 6 * k,
            runSpacing: 4 * k,
            children: [
              TapIconView(TapIcon.download, size: 14 * k, color: promotePrimary ? c.brand : c.mutedFg),
              Text(
                '下载安装包自行签名',
                style: TapText.sans(13, height: 18, weight: FontWeight.w500, color: c.fg),
              ),
            ],
          ),
          if (versionTitle != null)
            Text(
              versionTitle,
              style: TapText.sans(12.2, height: 18, weight: FontWeight.w500, color: c.fg),
            ),
          Text(description, style: TapText.sans(11.6071, height: 17.5, color: c.mutedFg)),
          if (_downloadError case final err? when err.isNotEmpty)
            Text(err, style: TapText.sans(11.6071, height: 17.0, color: c.destructive)),
          if (release != null)
            if (widget.isChannelSwitch && !_confirmSwitch)
              TapButton(
                label: '切换频道',
                small: true,
                primary: promotePrimary,
                onPressed: () => setState(() => _confirmSwitch = true),
              )
            else
              Wrap(
                crossAxisAlignment: WrapCrossAlignment.center,
                spacing: 8 * k,
                runSpacing: 8 * k,
                children: [
                  if (widget.isChannelSwitch)
                    TapButton(
                      label: '取消',
                      small: true,
                      onPressed: _resolvingDownload ? null : () => setState(() => _confirmSwitch = false),
                    ),
                  TapButton(
                    key: const ValueKey('ios-download-ipa-btn'),
                    label: widget.isChannelSwitch ? '确认下载' : '下载安装包',
                    icon: TapIcon.download,
                    iconSize: 13,
                    small: true,
                    primary: promotePrimary,
                    spin: _resolvingDownload,
                    onPressed: _resolvingDownload ? null : () => unawaited(_downloadIpa(target: release)),
                  ),
                  if (_resolvingDownload && _downloadStage != null)
                    Text(_downloadStage!, style: TapText.sans(11.6071, height: 17.0, color: c.mutedFg)),
                ],
              )
          else if (candidate != null)
            Wrap(
              crossAxisAlignment: WrapCrossAlignment.center,
              spacing: 8 * k,
              runSpacing: 8 * k,
              children: [
                TapButton(
                  key: const ValueKey('ios-redownload-ipa-btn'),
                  label: '重新下载安装包',
                  icon: TapIcon.download,
                  iconSize: 13,
                  small: true,
                  spin: _resolvingDownload,
                  onPressed: _resolvingDownload ? null : () => unawaited(_downloadIpa(target: candidate)),
                ),
                if (_resolvingDownload && _downloadStage != null)
                  Text(_downloadStage!, style: TapText.sans(11.6071, height: 17.0, color: c.mutedFg)),
              ],
            )
          else if (canCheckAndDownload)
            Wrap(
              crossAxisAlignment: WrapCrossAlignment.center,
              spacing: 8 * k,
              runSpacing: 8 * k,
              children: [
                TapButton(
                  key: const ValueKey('ios-check-download-ipa-btn'),
                  label: _resolvingDownload ? '正在获取安装包…' : '检查并下载安装包',
                  icon: TapIcon.download,
                  iconSize: 13,
                  small: true,
                  spin: _resolvingDownload,
                  onPressed: _resolvingDownload ? null : () => unawaited(_downloadIpa()),
                ),
                if (_resolvingDownload && _downloadStage != null)
                  Text(_downloadStage!, style: TapText.sans(11.6071, height: 17.0, color: c.mutedFg)),
              ],
            ),
        ],
      ),
    );
  }
}

/// iOS 開發版專用的「应用内签名更新」區塊。
class _IosDevInAppSignerPane extends StatefulWidget {
  const _IosDevInAppSignerPane({required this.prefs, required this.servers, required this.ownVersion});

  final Prefs prefs;
  final Servers servers;
  final String ownVersion;

  @override
  State<_IosDevInAppSignerPane> createState() => _IosDevInAppSignerPaneState();
}

class _IosDevInAppSignerPaneState extends State<_IosDevInAppSignerPane> with WidgetsBindingObserver {
  var _tokenChecked = false;
  var _hasToken = false;
  var _checking = false;
  var _syncing = false;
  var _starting = false;
  var _installing = false;
  var _appForeground = true;
  var _tickerActive = true;
  var _reqSeq = 0;
  IosSignerInstallResult? _result;
  bool? _supportsInstallSync;
  String? _lastSyncedAt;
  String? _syncFailureMessage;
  String? _error;
  Timer? _pollTimer;

  bool get _isConfigured =>
      _tokenChecked && _hasToken && widget.prefs.iosSignerUrl.isNotEmpty && widget.prefs.iosSignerProjectId.isNotEmpty;

  bool get _shouldPoll =>
      mounted &&
      _appForeground &&
      _tickerActive &&
      _isConfigured &&
      !_checking &&
      !_syncing &&
      !_starting &&
      !_installing &&
      _result?.state == IosSignerInstallState.preparing;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    widget.prefs.addListener(_onPrefsChanged);
    unawaited(_initTokenAndCheck());
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final nextTicker = TickerMode.valuesOf(context).enabled;
    if (nextTicker != _tickerActive) {
      final resumed = !_tickerActive && nextTicker;
      _tickerActive = nextTicker;
      if (!nextTicker) {
        _cancelPoll();
      } else if (resumed && _isConfigured && _result?.state == IosSignerInstallState.preparing) {
        unawaited(_pollStatus());
      } else {
        _syncPollTimer();
      }
    }
  }

  @override
  void didUpdateWidget(_IosDevInAppSignerPane oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.prefs, widget.prefs)) {
      oldWidget.prefs.removeListener(_onPrefsChanged);
      widget.prefs.addListener(_onPrefsChanged);
    }
    if (!identical(oldWidget.servers, widget.servers) || !identical(oldWidget.prefs, widget.prefs)) {
      _cancelPoll();
      ++_reqSeq;
      _result = null;
      _supportsInstallSync = null;
      _lastSyncedAt = null;
      _syncFailureMessage = null;
      _error = null;
      unawaited(_initTokenAndCheck());
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    final active = state == AppLifecycleState.resumed;
    if (active == _appForeground) return;
    _appForeground = active;
    if (!active) {
      _cancelPoll();
    } else if (_isConfigured && (_result?.state == IosSignerInstallState.preparing || _result == null)) {
      unawaited(_pollStatus());
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    widget.prefs.removeListener(_onPrefsChanged);
    _cancelPoll();
    super.dispose();
  }

  void _onPrefsChanged() {
    if (mounted) setState(() {});
  }

  void _cancelPoll() {
    _pollTimer?.cancel();
    _pollTimer = null;
  }

  void _syncPollTimer() {
    if (!_shouldPoll) {
      _cancelPoll();
      return;
    }
    if (_pollTimer != null && _pollTimer!.isActive) return;
    _pollTimer = Timer(iosSignerPollInterval, () {
      _pollTimer = null;
      if (mounted && _appForeground && _tickerActive && _isConfigured) {
        unawaited(_pollStatus());
      }
    });
  }

  Future<void> _initTokenAndCheck() async {
    final seq = ++_reqSeq;
    String? token;
    try {
      token = await widget.servers.loadIosSignerToken();
    } catch (_) {
      token = null;
    }
    if (!mounted || seq != _reqSeq) return;
    final hasToken = token != null && token.trim().isNotEmpty;
    setState(() {
      _tokenChecked = true;
      _hasToken = hasToken;
    });
    if (hasToken && widget.prefs.iosSignerUrl.isNotEmpty && widget.prefs.iosSignerProjectId.isNotEmpty) {
      await _queryInstall(start: false, verifyCapabilities: true, initialCheck: true);
    }
  }

  Future<void> _pollStatus() async {
    if (!_isConfigured || _checking || _syncing || _starting || _installing) return;
    await _queryInstall(start: false, verifyCapabilities: false, initialCheck: false);
  }

  Future<void> _queryInstall({
    required bool start,
    required bool verifyCapabilities,
    required bool initialCheck,
    bool manualSync = false,
  }) async {
    final seq = ++_reqSeq;
    _cancelPoll();
    if (mounted) {
      setState(() {
        if (start) {
          _starting = true;
        } else if (manualSync) {
          _syncing = true;
          _syncFailureMessage = null;
        } else if (initialCheck || _result == null || _error != null) {
          _checking = true;
        }
        _error = null;
      });
    }
    try {
      final token = await widget.servers.loadIosSignerToken();
      if (!mounted || seq != _reqSeq) return;
      if (token == null || token.trim().isEmpty) {
        setState(() {
          _hasToken = false;
          _checking = false;
          _syncing = false;
          _starting = false;
          _result = null;
          _error = '访问令牌不存在，请重新设置签名服务';
        });
        return;
      }
      final res = await IosSignerClient.checkOrInstall(
        baseUrl: widget.prefs.iosSignerUrl,
        token: token,
        projectId: widget.prefs.iosSignerProjectId,
        ownVersion: widget.ownVersion,
        start: start,
        sync: manualSync,
        verifyCapabilities: verifyCapabilities,
      );
      if (!mounted || seq != _reqSeq) return;
      setState(() {
        _result = res;
        if (res.supportsInstallSync != null) {
          _supportsInstallSync = res.supportsInstallSync;
        }
        if (res.sync case final syncInfo?) {
          switch (syncInfo.status) {
            case IosSignerSyncStatus.synced:
            case IosSignerSyncStatus.recent:
              _lastSyncedAt = syncInfo.at ?? DateTime.now().toUtc().toIso8601String();
              _syncFailureMessage = null;
            case IosSignerSyncStatus.skipped:
              _syncFailureMessage = null;
            case IosSignerSyncStatus.failed:
              _syncFailureMessage = iosSignerSyncFailureText(syncInfo.code);
          }
        }
        _error = null;
      });
    } on IosSignerException catch (e) {
      if (!mounted || seq != _reqSeq) return;
      setState(() {
        if (e.supportsInstallSync != null) {
          _supportsInstallSync = e.supportsInstallSync;
        }
        if (e.sync case final syncInfo? when syncInfo.status == IosSignerSyncStatus.failed) {
          _syncFailureMessage = iosSignerSyncFailureText(syncInfo.code);
        }
        _error = e.message;
      });
    } catch (_) {
      if (!mounted || seq != _reqSeq) return;
      setState(() => _error = '请求签名服务失败，请稍后重试');
    } finally {
      if (mounted && seq == _reqSeq) {
        setState(() {
          _checking = false;
          _syncing = false;
          _starting = false;
        });
        _syncPollTimer();
      }
    }
  }

  /// 每次按「安装」都先重新呼叫 `/install` 取得新的短效安裝連結（15 分鐘失效），並核對 `itms-services://` 與同主機 HTTPS。
  Future<void> _installNow() async {
    if (_installing || _checking || _syncing || _starting) return;
    final seq = ++_reqSeq;
    _cancelPoll();
    setState(() {
      _installing = true;
      _error = null;
    });
    try {
      final baseUrl = widget.prefs.iosSignerUrl;
      final baseUri = normalizeIosSignerBaseUrl(baseUrl);
      final token = await widget.servers.loadIosSignerToken();
      if (!mounted || seq != _reqSeq) return;
      if (token == null || token.trim().isEmpty) {
        setState(() {
          _hasToken = false;
          _result = null;
          _error = '访问令牌不存在，请重新设置签名服务';
        });
        return;
      }
      final fresh = await IosSignerClient.checkOrInstall(
        baseUrl: baseUrl,
        token: token,
        projectId: widget.prefs.iosSignerProjectId,
        ownVersion: widget.ownVersion,
        start: true,
        verifyCapabilities: false,
      );
      if (!mounted || seq != _reqSeq) return;
      setState(() => _result = fresh);
      if (fresh.state != IosSignerInstallState.ready) {
        return;
      }
      final rawUrl = fresh.installUrl;
      if (rawUrl == null || rawUrl.trim().isEmpty) {
        setState(() => _error = '签名服务未返回安装链接，请稍后重试');
        return;
      }
      final validated = validateIosInstallUrl(rawUrl, serviceBaseUri: baseUri);
      final launched = await tryOpenUrl(validated.toString());
      if (!mounted || seq != _reqSeq) return;
      if (!launched) {
        setState(() => _error = '无法唤起系统安装，请在 iOS 设备上重试');
      }
    } on IosSignerException catch (e) {
      if (!mounted || seq != _reqSeq) return;
      setState(() => _error = e.message);
    } catch (_) {
      if (!mounted || seq != _reqSeq) return;
      setState(() => _error = '获取安装链接失败，请稍后重试');
    } finally {
      if (mounted && seq == _reqSeq) {
        setState(() => _installing = false);
        _syncPollTimer();
      }
    }
  }

  Future<void> _openSetupSheet() async {
    final saved = await showSheet<bool>(
      context,
      title: '设置签名服务',
      builder: (_) => _IosSignerSetupSheet(prefs: widget.prefs, servers: widget.servers, hasSavedToken: _hasToken),
    );
    if (!mounted || saved != true) return;
    setState(() {
      _supportsInstallSync = null;
      _lastSyncedAt = null;
      _syncFailureMessage = null;
    });
    await _initTokenAndCheck();
  }

  Future<void> _clearSetup() async {
    _cancelPoll();
    ++_reqSeq;
    await widget.servers.saveIosSignerToken(null);
    widget.prefs.clearIosSignerConfig();
    if (!mounted) return;
    setState(() {
      _hasToken = false;
      _checking = false;
      _syncing = false;
      _starting = false;
      _installing = false;
      _result = null;
      _supportsInstallSync = null;
      _lastSyncedAt = null;
      _syncFailureMessage = null;
      _error = null;
    });
  }

  String _hostLabel(String rawUrl) {
    final uri = Uri.tryParse(rawUrl);
    if (uri == null || uri.host.isEmpty) return rawUrl;
    return uri.hasPort && uri.port != 443 ? '${uri.host}:${uri.port}' : uri.host;
  }

  String? _formatPublishedAt(String? raw) {
    if (raw == null || raw.trim().isEmpty) return null;
    final dt = DateTime.tryParse(raw.trim())?.toLocal();
    if (dt == null) return raw.trim();
    String two(int n) => n.toString().padLeft(2, '0');
    return '${dt.year}-${two(dt.month)}-${two(dt.day)} ${two(dt.hour)}:${two(dt.minute)}';
  }

  String? _formatSize(int bytes) {
    if (bytes <= 0) return null;
    if (bytes >= 1024 * 1024) {
      return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
    }
    if (bytes >= 1024) {
      return '${(bytes / 1024).round()} KB';
    }
    return '$bytes B';
  }

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);

    if (!_tokenChecked) {
      return Padding(
        key: const ValueKey('ios-signer-pane'),
        padding: EdgeInsets.symmetric(horizontal: setX * k, vertical: 14 * k),
        child: Row(
          spacing: 8 * k,
          children: [
            Spinner(size: 13 * k, color: c.mutedFg),
            Text('正在读取签名服务配置…', style: TapText.sans(11.6071, height: 17.5, color: c.mutedFg)),
          ],
        ),
      );
    }

    if (!_isConfigured) {
      return Padding(
        key: const ValueKey('ios-signer-pane'),
        padding: EdgeInsets.symmetric(horizontal: setX * k, vertical: 14 * k),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          spacing: 8 * k,
          children: [
            Wrap(
              crossAxisAlignment: WrapCrossAlignment.center,
              spacing: 6 * k,
              runSpacing: 4 * k,
              children: [
                TapIconView(TapIcon.smartphone, size: 14 * k, color: c.brand),
                Text(
                  '应用内签名更新',
                  style: TapText.sans(13, height: 18, weight: FontWeight.w500, color: c.fg),
                ),
                const MetricPill(text: '推荐', tone: MetricTone.brand, compact: true),
              ],
            ),
            Text(
              '连接自建 HTTPS 签名服务后，可在应用内直接检查开发版更新、请求签名并覆盖安装，无需手动下载与重签。',
              style: TapText.sans(11.6071, height: 17.5, color: c.mutedFg),
            ),
            if (_error case final err? when err.isNotEmpty) _SignerNoticeBox(message: err, destructive: true),
            Wrap(
              spacing: 8 * k,
              runSpacing: 8 * k,
              children: [
                TapButton(
                  key: const ValueKey('ios-signer-setup-btn'),
                  label: '设置签名服务',
                  icon: TapIcon.plus,
                  iconSize: 14,
                  small: true,
                  primary: true,
                  onPressed: () => unawaited(_openSetupSheet()),
                ),
                if (widget.prefs.iosSignerUrl.isNotEmpty || _hasToken)
                  TapButton(
                    key: const ValueKey('ios-signer-clear-btn'),
                    label: '清除设置',
                    small: true,
                    onPressed: () => unawaited(_clearSetup()),
                  ),
              ],
            ),
          ],
        ),
      );
    }

    final host = _hostLabel(widget.prefs.iosSignerUrl);
    final projectTitle = widget.prefs.iosSignerProjectName.isNotEmpty
        ? widget.prefs.iosSignerProjectName
        : widget.prefs.iosSignerProjectId;
    final res = _result;
    final target = res?.target;
    final publishedText = _formatPublishedAt(target?.publishedAt);
    final sizeText = target == null ? null : _formatSize(target.size);
    final syncTimeText = formatIosSignerSyncTime(_lastSyncedAt);
    final metaParts = <String>[if (publishedText != null) '发布于 $publishedText', ?sizeText, ?syncTimeText];
    final legacySyncUnsupported = _supportsInstallSync == false;
    final actionBusy = _syncing || _starting || _installing;

    return Padding(
      key: const ValueKey('ios-signer-pane'),
      padding: EdgeInsets.symmetric(horizontal: setX * k, vertical: 14 * k),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        spacing: 10 * k,
        children: [
          Wrap(
            alignment: WrapAlignment.spaceBetween,
            crossAxisAlignment: WrapCrossAlignment.center,
            spacing: 8 * k,
            runSpacing: 6 * k,
            children: [
              Wrap(
                crossAxisAlignment: WrapCrossAlignment.center,
                spacing: 6 * k,
                runSpacing: 4 * k,
                children: [
                  TapIconView(TapIcon.smartphone, size: 14 * k, color: c.brand),
                  Text(
                    '应用内签名更新',
                    style: TapText.sans(13, height: 18, weight: FontWeight.w500, color: c.fg),
                  ),
                  const MetricPill(text: '令牌已保存', tone: MetricTone.success, icon: TapIcon.circleCheck, compact: true),
                ],
              ),
              Text('$host · $projectTitle', style: TapText.mono(11.1429, height: 16.5, color: c.mutedFg)),
            ],
          ),
          if (legacySyncUnsupported)
            Text(
              key: const ValueKey('ios-signer-legacy-sync-note'),
              iosSignerLegacySyncDelayMessage,
              style: TapText.sans(11.1429, height: 16.0, color: c.mutedFg),
            ),
          if (_syncFailureMessage case final syncErr? when syncErr.isNotEmpty)
            _SignerNoticeBox(key: const ValueKey('ios-signer-sync-failed-box'), message: syncErr, destructive: true),
          if (_checking && !_syncing)
            Row(
              spacing: 8 * k,
              children: [
                Spinner(size: 13 * k, color: c.mutedFg),
                Text('正在检查开发版更新…', style: TapText.sans(11.6071, height: 17.5, color: c.mutedFg)),
              ],
            )
          else if (_error case final err? when err.isNotEmpty) ...[
            _SignerNoticeBox(key: const ValueKey('ios-signer-error-box'), message: err, destructive: true),
            Wrap(
              spacing: 8 * k,
              runSpacing: 8 * k,
              children: [
                TapButton(
                  key: const ValueKey('ios-signer-retry-btn'),
                  label: _syncing ? '正在同步…' : '重新检查',
                  icon: TapIcon.refreshCw,
                  iconSize: 13,
                  small: true,
                  primary: true,
                  spin: _syncing,
                  onPressed: _syncing
                      ? null
                      : () => unawaited(
                          _queryInstall(start: false, verifyCapabilities: true, initialCheck: true, manualSync: true),
                        ),
                ),
                TapButton(
                  key: const ValueKey('ios-signer-edit-btn'),
                  label: '更改设置',
                  small: true,
                  onPressed: _syncing ? null : () => unawaited(_openSetupSheet()),
                ),
                TapButton(
                  key: const ValueKey('ios-signer-clear-btn'),
                  label: '清除设置',
                  small: true,
                  onPressed: _syncing ? null : () => unawaited(_clearSetup()),
                ),
              ],
            ),
          ] else if (res != null) ...[
            if (res.state == IosSignerInstallState.upToDate) ...[
              Text(
                [
                  target != null && target.version.isNotEmpty ? '当前已是最新开发版（${target.version}）' : '当前已是最新开发版',
                  ?syncTimeText,
                ].join(' · '),
                style: TapText.sans(11.6071, height: 17.5, color: c.mutedFg),
              ),
              Wrap(
                spacing: 8 * k,
                runSpacing: 8 * k,
                children: [
                  TapButton(
                    key: const ValueKey('ios-signer-check-btn'),
                    label: _syncing ? '正在同步…' : '检查更新',
                    icon: TapIcon.refreshCw,
                    iconSize: 13,
                    small: true,
                    spin: _syncing,
                    onPressed: actionBusy
                        ? null
                        : () => unawaited(
                            _queryInstall(start: false, verifyCapabilities: true, initialCheck: true, manualSync: true),
                          ),
                  ),
                  TapButton(
                    key: const ValueKey('ios-signer-edit-btn'),
                    label: '更改设置',
                    small: true,
                    onPressed: actionBusy ? null : () => unawaited(_openSetupSheet()),
                  ),
                  TapButton(
                    key: const ValueKey('ios-signer-clear-btn'),
                    label: '清除设置',
                    small: true,
                    onPressed: actionBusy ? null : () => unawaited(_clearSetup()),
                  ),
                ],
              ),
            ] else ...[
              if (target != null)
                Container(
                  width: double.infinity,
                  padding: EdgeInsets.symmetric(horizontal: 10 * k, vertical: 9 * k),
                  decoration: BoxDecoration(
                    color: c.bg,
                    border: Border.all(color: c.border, width: k),
                    borderRadius: BorderRadius.circular(TapSizes.radiusSm * k),
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    spacing: 5 * k,
                    children: [
                      Wrap(
                        crossAxisAlignment: WrapCrossAlignment.center,
                        spacing: 6 * k,
                        runSpacing: 4 * k,
                        children: [
                          Text(
                            '目标版本 ${target.version}',
                            style: TapText.sans(12.3, height: 18, weight: FontWeight.w600, color: c.fg),
                          ),
                          if (res.state == IosSignerInstallState.ready)
                            const MetricPill(text: '已签名就绪', tone: MetricTone.success, compact: true)
                          else if (res.state == IosSignerInstallState.preparing)
                            const MetricPill(text: '签名中', tone: MetricTone.brand, compact: true),
                        ],
                      ),
                      if (metaParts.isNotEmpty)
                        Text(
                          key: const ValueKey('ios-signer-version-meta'),
                          metaParts.join(' · '),
                          style: TapText.sans(11.1429, height: 16.5, color: c.mutedFg),
                        ),
                      if (target.notes case final notes? when notes.isNotEmpty)
                        EmbeddedReleaseNotes(
                          key: const ValueKey('ios-signer-release-notes'),
                          notes: notes,
                          fallbackVersion: target.version,
                          channel: 'dev',
                          lang: widget.prefs.changelogLang,
                          onLangChanged: (next) => widget.prefs.changelogLang = next,
                        ),
                    ],
                  ),
                ),
              if (res.state == IosSignerInstallState.available)
                Wrap(
                  spacing: 8 * k,
                  runSpacing: 8 * k,
                  children: [
                    TapButton(
                      key: const ValueKey('ios-signer-update-btn'),
                      label: '更新',
                      icon: TapIcon.download,
                      iconSize: 13,
                      small: true,
                      primary: true,
                      spin: _starting,
                      onPressed: actionBusy
                          ? null
                          : () => unawaited(_queryInstall(start: true, verifyCapabilities: false, initialCheck: false)),
                    ),
                    TapButton(
                      key: const ValueKey('ios-signer-check-btn'),
                      label: _syncing ? '正在同步…' : '重新检查',
                      icon: TapIcon.refreshCw,
                      iconSize: 13,
                      small: true,
                      spin: _syncing,
                      onPressed: actionBusy
                          ? null
                          : () => unawaited(
                              _queryInstall(
                                start: false,
                                verifyCapabilities: true,
                                initialCheck: true,
                                manualSync: true,
                              ),
                            ),
                    ),
                    TapButton(
                      key: const ValueKey('ios-signer-edit-btn'),
                      label: '更改设置',
                      small: true,
                      onPressed: actionBusy ? null : () => unawaited(_openSetupSheet()),
                    ),
                    TapButton(
                      key: const ValueKey('ios-signer-clear-btn'),
                      label: '清除设置',
                      small: true,
                      onPressed: actionBusy ? null : () => unawaited(_clearSetup()),
                    ),
                  ],
                )
              else if (res.state == IosSignerInstallState.preparing) ...[
                Row(
                  key: const ValueKey('ios-signer-preparing-row'),
                  spacing: 8 * k,
                  children: [
                    Spinner(size: 13 * k, color: c.brand),
                    Expanded(
                      child: Text(
                        formatIosSignerPhase(res.phase, estimatedSeconds: res.estimatedSeconds),
                        style: TapText.sans(11.6071, height: 17.5, color: c.fg),
                      ),
                    ),
                  ],
                ),
                Wrap(
                  spacing: 8 * k,
                  runSpacing: 8 * k,
                  children: [
                    TapButton(
                      key: const ValueKey('ios-signer-edit-btn'),
                      label: '更改设置',
                      small: true,
                      onPressed: () => unawaited(_openSetupSheet()),
                    ),
                    TapButton(
                      key: const ValueKey('ios-signer-clear-btn'),
                      label: '清除设置',
                      small: true,
                      onPressed: () => unawaited(_clearSetup()),
                    ),
                  ],
                ),
              ] else if (res.state == IosSignerInstallState.ready) ...[
                _SignerNoticeBox(
                  key: const ValueKey('ios-signer-close-app-note'),
                  message: '点击「安装」后将跳转至系统安装确认，开始安装时系统会自动关闭当前应用以完成覆盖更新。',
                  destructive: false,
                ),
                Wrap(
                  spacing: 8 * k,
                  runSpacing: 8 * k,
                  children: [
                    TapButton(
                      key: const ValueKey('ios-signer-install-btn'),
                      label: '安装',
                      icon: TapIcon.download,
                      iconSize: 13,
                      small: true,
                      primary: true,
                      spin: _installing,
                      onPressed: actionBusy ? null : () => unawaited(_installNow()),
                    ),
                    TapButton(
                      key: const ValueKey('ios-signer-check-btn'),
                      label: _syncing ? '正在同步…' : '重新检查',
                      icon: TapIcon.refreshCw,
                      iconSize: 13,
                      small: true,
                      spin: _syncing,
                      onPressed: actionBusy
                          ? null
                          : () => unawaited(
                              _queryInstall(
                                start: false,
                                verifyCapabilities: true,
                                initialCheck: true,
                                manualSync: true,
                              ),
                            ),
                    ),
                    TapButton(
                      key: const ValueKey('ios-signer-edit-btn'),
                      label: '更改设置',
                      small: true,
                      onPressed: actionBusy ? null : () => unawaited(_openSetupSheet()),
                    ),
                    TapButton(
                      key: const ValueKey('ios-signer-clear-btn'),
                      label: '清除设置',
                      small: true,
                      onPressed: actionBusy ? null : () => unawaited(_clearSetup()),
                    ),
                  ],
                ),
              ] else if (res.state == IosSignerInstallState.failed) ...[
                _SignerNoticeBox(
                  key: const ValueKey('ios-signer-failed-box'),
                  message: res.message ?? '签名失败，请稍后重试',
                  destructive: true,
                ),
                Wrap(
                  spacing: 8 * k,
                  runSpacing: 8 * k,
                  children: [
                    TapButton(
                      key: const ValueKey('ios-signer-retry-sign-btn'),
                      label: '重试签名',
                      icon: TapIcon.refreshCw,
                      iconSize: 13,
                      small: true,
                      primary: true,
                      spin: _starting,
                      onPressed: actionBusy
                          ? null
                          : () => unawaited(_queryInstall(start: true, verifyCapabilities: false, initialCheck: false)),
                    ),
                    TapButton(
                      key: const ValueKey('ios-signer-check-btn'),
                      label: _syncing ? '正在同步…' : '重新检查',
                      icon: TapIcon.refreshCw,
                      iconSize: 13,
                      small: true,
                      spin: _syncing,
                      onPressed: actionBusy
                          ? null
                          : () => unawaited(
                              _queryInstall(
                                start: false,
                                verifyCapabilities: true,
                                initialCheck: true,
                                manualSync: true,
                              ),
                            ),
                    ),
                    TapButton(
                      key: const ValueKey('ios-signer-edit-btn'),
                      label: '更改设置',
                      small: true,
                      onPressed: actionBusy ? null : () => unawaited(_openSetupSheet()),
                    ),
                    TapButton(
                      key: const ValueKey('ios-signer-clear-btn'),
                      label: '清除设置',
                      small: true,
                      onPressed: actionBusy ? null : () => unawaited(_clearSetup()),
                    ),
                  ],
                ),
              ],
            ],
          ] else
            Wrap(
              spacing: 8 * k,
              runSpacing: 8 * k,
              children: [
                TapButton(
                  key: const ValueKey('ios-signer-check-btn'),
                  label: _syncing ? '正在同步…' : '检查更新',
                  icon: TapIcon.refreshCw,
                  iconSize: 13,
                  small: true,
                  primary: true,
                  spin: _syncing,
                  onPressed: _syncing
                      ? null
                      : () => unawaited(
                          _queryInstall(start: false, verifyCapabilities: true, initialCheck: true, manualSync: true),
                        ),
                ),
                TapButton(
                  key: const ValueKey('ios-signer-edit-btn'),
                  label: '更改设置',
                  small: true,
                  onPressed: _syncing ? null : () => unawaited(_openSetupSheet()),
                ),
                TapButton(
                  key: const ValueKey('ios-signer-clear-btn'),
                  label: '清除设置',
                  small: true,
                  onPressed: _syncing ? null : () => unawaited(_clearSetup()),
                ),
              ],
            ),
        ],
      ),
    );
  }
}

class _SignerNoticeBox extends StatelessWidget {
  const _SignerNoticeBox({super.key, required this.message, required this.destructive});

  final String message;
  final bool destructive;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    return Semantics(
      liveRegion: true,
      child: Container(
        width: double.infinity,
        padding: EdgeInsets.symmetric(horizontal: 10 * k, vertical: 8 * k),
        decoration: BoxDecoration(
          color: destructive ? c.destructive.withValues(alpha: 0.08) : c.bg,
          border: Border.all(color: destructive ? c.destructive.withValues(alpha: 0.35) : c.border, width: k),
          borderRadius: BorderRadius.circular(TapSizes.radiusSm * k),
        ),
        child: Text(message, style: TapText.sans(11.6071, height: 17.0, color: destructive ? c.destructive : c.fg2)),
      ),
    );
  }
}

/// 設定簽名服務的面板內容（手機由右側推入整頁、電腦為置中面板，不使用底部彈出）。
class _IosSignerSetupSheet extends StatefulWidget {
  const _IosSignerSetupSheet({required this.prefs, required this.servers, required this.hasSavedToken});

  final Prefs prefs;
  final Servers servers;
  final bool hasSavedToken;

  @override
  State<_IosSignerSetupSheet> createState() => _IosSignerSetupSheetState();
}

class _IosSignerSetupSheetState extends State<_IosSignerSetupSheet> {
  late final _urlController = TextEditingController(text: widget.prefs.iosSignerUrl);
  final _tokenController = TextEditingController();
  var _showToken = false;
  var _verifying = false;
  String? _error;
  String? _verifiedUrl;
  String? _verifiedNewToken;
  List<IosSignerProject>? _projects;
  String? _selectedProjectId;

  @override
  void initState() {
    super.initState();
    _urlController.addListener(_onInputChanged);
    _tokenController.addListener(_onInputChanged);
  }

  @override
  void dispose() {
    _urlController.removeListener(_onInputChanged);
    _tokenController.removeListener(_onInputChanged);
    _urlController.dispose();
    _tokenController.dispose();
    super.dispose();
  }

  void _onInputChanged() {
    if (_projects != null) {
      setState(() {
        _projects = null;
        _verifiedUrl = null;
        _verifiedNewToken = null;
      });
    }
  }

  String _formatError(IosSignerException error) => switch (error.kind) {
    IosSignerErrorKind.address => '服务地址有误：${error.message}',
    IosSignerErrorKind.token => '访问令牌有误：${error.message}',
    IosSignerErrorKind.network => '网络连接问题：${error.message}',
    IosSignerErrorKind.outdatedService => error.message,
    IosSignerErrorKind.project || IosSignerErrorKind.signing => error.message,
  };

  Future<void> _verify() async {
    if (_verifying) return;
    setState(() {
      _verifying = true;
      _error = null;
    });
    try {
      final typedToken = _tokenController.text.trim();
      final bool usingNewToken = typedToken.isNotEmpty;
      final String? effectiveToken;
      if (usingNewToken) {
        effectiveToken = typedToken;
      } else if (widget.hasSavedToken) {
        effectiveToken = await widget.servers.loadIosSignerToken();
      } else {
        effectiveToken = null;
      }
      if (!mounted) return;
      if (effectiveToken == null || effectiveToken.trim().isEmpty) {
        setState(() => _error = '访问令牌有误：请输入访问令牌');
        return;
      }
      // 已儲存的權杖只屬於原本那一台服務：換成其他主機或連接埠時要重新輸入，不把舊權杖送到新的位址。
      if (!usingNewToken && !isSameIosSignerHost(_urlController.text, widget.prefs.iosSignerUrl)) {
        setState(() => _error = '访问令牌有误：服务地址已更改，请重新输入访问令牌');
        return;
      }
      final verified = await IosSignerClient.verifySetup(rawUrl: _urlController.text, rawToken: effectiveToken);
      if (!mounted) return;
      if (verified.autoSelected case final single?) {
        await _persistAndClose(
          normalizedUrl: verified.normalizedUrl,
          newToken: usingNewToken ? typedToken : null,
          project: single,
        );
        return;
      }
      final savedId = widget.prefs.iosSignerProjectId;
      final initialId = verified.projects.any((p) => p.id == savedId) ? savedId : verified.projects.first.id;
      setState(() {
        _verifiedUrl = verified.normalizedUrl;
        _verifiedNewToken = usingNewToken ? typedToken : null;
        _projects = verified.projects;
        _selectedProjectId = initialId;
      });
    } on IosSignerException catch (e) {
      if (mounted) setState(() => _error = _formatError(e));
    } catch (_) {
      if (mounted) setState(() => _error = '验证签名服务失败，请稍后重试');
    } finally {
      if (mounted) setState(() => _verifying = false);
    }
  }

  Future<void> _confirmProject() async {
    final projects = _projects;
    final url = _verifiedUrl;
    final selectedId = _selectedProjectId;
    if (projects == null || url == null || selectedId == null) return;
    final chosen = projects.where((p) => p.id == selectedId).firstOrNull;
    if (chosen == null) return;
    await _persistAndClose(normalizedUrl: url, newToken: _verifiedNewToken, project: chosen);
  }

  Future<void> _persistAndClose({
    required String normalizedUrl,
    required String? newToken,
    required IosSignerProject project,
  }) async {
    if (newToken != null && newToken.isNotEmpty) {
      await widget.servers.saveIosSignerToken(newToken);
    }
    widget.prefs.iosSignerUrl = normalizedUrl;
    widget.prefs.iosSignerProjectId = project.id;
    widget.prefs.iosSignerProjectName = project.displayName;
    _tokenController.clear();
    _verifiedNewToken = null;
    if (mounted) {
      Navigator.of(context).pop(true);
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final labelStyle = TapText.sans(12.0714, height: 18.0, weight: FontWeight.w500, color: c.fg);
    final hintStyle = TapText.sans(11.1429, height: 16.7, color: c.mutedFg);
    final tokenNote = widget.servers.storedInFile
        ? '当前环境无法使用系统钥匙串，令牌保存在本机应用私有目录中，保存后不再显示，且仅发送至上方填写的 HTTPS 主机。'
        : '令牌加密保存在本机的系统钥匙串中，保存后不再显示，且仅发送至上方填写的 HTTPS 主机。';

    return SingleChildScrollView(
      padding: EdgeInsets.fromLTRB(18 * k, 16 * k, 18 * k, 20 * k),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: 14 * k,
        children: [
          Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            spacing: 6 * k,
            children: [
              Text('签名服务地址', style: labelStyle),
              _SignerInputBox(
                key: const ValueKey('ios-signer-url-input'),
                controller: _urlController,
                label: '签名服务地址',
                placeholder: 'https://sign.example.com',
              ),
              Text('仅支持 HTTPS 地址；保存前会先验证服务健康状态与功能版本。', style: hintStyle),
            ],
          ),
          Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            spacing: 6 * k,
            children: [
              Row(
                spacing: 8 * k,
                children: [
                  Text('访问令牌', style: labelStyle),
                  if (widget.hasSavedToken)
                    const MetricPill(text: '已保存', tone: MetricTone.success, icon: TapIcon.circleCheck, compact: true),
                ],
              ),
              _SignerInputBox(
                key: const ValueKey('ios-signer-token-input'),
                controller: _tokenController,
                label: '签名服务访问令牌',
                placeholder: widget.hasSavedToken ? '留空保持已保存的令牌不变' : '请输入客户端访问令牌',
                obscure: !_showToken,
                trailing: TouchHitPad(
                  minWidth: 38,
                  minHeight: 38,
                  child: FocusTap(
                    onTap: () => setState(() => _showToken = !_showToken),
                    radius: TapSizes.radiusSm * k,
                    unit: k,
                    child: Semantics(
                      container: true,
                      button: true,
                      label: _showToken ? '隐藏访问令牌' : '显示访问令牌',
                      excludeSemantics: true,
                      onTap: () => setState(() => _showToken = !_showToken),
                      child: GestureDetector(
                        behavior: HitTestBehavior.opaque,
                        onTap: () => setState(() => _showToken = !_showToken),
                        child: Padding(
                          padding: EdgeInsets.all(4 * k),
                          child: TapIconView(_showToken ? TapIcon.eyeOff : TapIcon.eye, size: 14 * k, color: c.mutedFg),
                        ),
                      ),
                    ),
                  ),
                ),
              ),
              Text(tokenNote, style: hintStyle),
            ],
          ),
          if (_projects case final projects?) ...[
            Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              spacing: 8 * k,
              children: [
                Text('选择签名项目', style: labelStyle),
                Text('未找到唯一的 com.tap-code.ios 项目，请选择当前应用对应的项目（将记住选择）：', style: hintStyle),
                for (final project in projects)
                  _ProjectChoiceTile(
                    key: ValueKey('ios-signer-project-${project.id}'),
                    project: project,
                    selected: project.id == _selectedProjectId,
                    onTap: () => setState(() => _selectedProjectId = project.id),
                  ),
              ],
            ),
          ],
          if (_error case final err? when err.isNotEmpty)
            _SignerNoticeBox(key: const ValueKey('ios-signer-setup-error'), message: err, destructive: true),
          Wrap(
            spacing: 8 * k,
            runSpacing: 8 * k,
            children: [
              if (_projects != null)
                TapButton(
                  key: const ValueKey('ios-signer-confirm-project-btn'),
                  label: '确认并保存',
                  icon: TapIcon.check,
                  iconSize: 14,
                  primary: true,
                  onPressed: _verifying ? null : () => unawaited(_confirmProject()),
                )
              else
                TapButton(
                  key: const ValueKey('ios-signer-save-btn'),
                  label: '验证并保存',
                  icon: TapIcon.check,
                  iconSize: 14,
                  primary: true,
                  spin: _verifying,
                  onPressed: _verifying ? null : () => unawaited(_verify()),
                ),
              TapButton(
                key: const ValueKey('ios-signer-cancel-btn'),
                label: '取消',
                onPressed: _verifying ? null : () => Navigator.of(context).pop(false),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

class _ProjectChoiceTile extends StatelessWidget {
  const _ProjectChoiceTile({super.key, required this.project, required this.selected, required this.onTap});

  final IosSignerProject project;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    return FocusTap(
      onTap: onTap,
      radius: TapSizes.radiusSm * k,
      unit: k,
      child: Semantics(
        container: true,
        button: true,
        selected: selected,
        label: '${project.displayName}，${project.bundleId.isEmpty ? project.id : project.bundleId}',
        excludeSemantics: true,
        onTap: onTap,
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: onTap,
          child: Container(
            padding: EdgeInsets.symmetric(horizontal: 10 * k, vertical: 9 * k),
            decoration: BoxDecoration(
              color: selected ? c.brand.withValues(alpha: 0.08) : c.bg,
              border: Border.all(color: selected ? c.brand : c.border, width: k),
              borderRadius: BorderRadius.circular(TapSizes.radiusSm * k),
            ),
            child: Row(
              spacing: 8 * k,
              children: [
                TapIconView(
                  selected ? TapIcon.circleCheck : TapIcon.circle,
                  size: 14 * k,
                  color: selected ? c.brand : c.mutedFg,
                ),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    spacing: 2 * k,
                    children: [
                      Text(
                        project.displayName,
                        style: TapText.sans(12.2, height: 17.5, weight: FontWeight.w500, color: c.fg),
                      ),
                      Text(
                        project.bundleId.isNotEmpty ? '${project.bundleId} · ${project.id}' : project.id,
                        style: TapText.mono(10.8, height: 15.5, color: c.mutedFg),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _SignerInputBox extends StatefulWidget {
  const _SignerInputBox({
    super.key,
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
  State<_SignerInputBox> createState() => _SignerInputBoxState();
}

class _SignerInputBoxState extends State<_SignerInputBox> {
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

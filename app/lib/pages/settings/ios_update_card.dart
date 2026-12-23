// iOS 用戶端的兩種取得與更新方式：透過簽名工具（SideStore / AltStore）訂閱來源，或直接下載未簽名 .ipa 自行簽名。
import 'dart:async';

import 'package:flutter/services.dart' show Clipboard, ClipboardData;
import 'package:flutter/widgets.dart';

import '../../api/api.dart' show ApiError;
import '../../logic/compat.dart' show normalizeChannel, versionWithChannel;
import '../../logic/ios_update_source.dart';
import '../../logic/update.dart' show ClientDownloadUrls, ClientRelease, clientNewerText;
import '../../platform/open_url.dart' show openUrl;
import '../../theme/theme.dart';
import '../../ui/controls.dart';
import '../../ui/form.dart' show cssPx;
import '../../ui/icon.dart';
import '../../ui/metric_cards.dart' show MetricPill, MetricTone;
import 'parts.dart';

/// iOS 用戶端更新方式卡片：並列說明「添加到 SideStore / AltStore」與「下载安装包」。
class IosUpdateCard extends StatefulWidget {
  const IosUpdateCard({
    super.key,
    required this.selectedChannel,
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

    return SettingsSection(
      title: widget.isChannelSwitch ? '客户端频道切换' : 'iOS 更新方式',
      children: [
        LayoutBuilder(
          builder: (context, constraints) {
            final sideBySide = constraints.maxWidth >= 520 * k;
            final sourcePane = _buildSigningSourceOption(context, mode: mode);
            final ipaPane = _buildIpaOption(context, promotePrimary: !sourceUsable);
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

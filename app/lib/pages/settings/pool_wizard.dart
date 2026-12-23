// 共享本地文件夹 3 步向導。
// 電腦端以居中 540px 面板（showSheet）開啟，手機端從右側推入整頁（showPageSheet），不使用底部彈出。
// 步驟 1：選擇目錄與排除規則；步驟 2：預覽（POST /pool/shares/preview）、疑似敏感檔提醒與強制歷史邊界確認；
// 步驟 3：選擇已連接的遠端執行內核並建立共享（POST /pool/shares）；沒有可選對象或需新增遠端內核時，由本機主動連接遠端內核
// （PoolOutboundConnect -> POST /servers），連接成功後自動刷新並勾選。
import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/widgets.dart';

import '../../api/api.dart';
import '../../logic/paths.dart' show folderPlaceholder, isAbsolutePath, isDriveRoot;
import '../../logic/pool.dart';
import '../../logic/servers.dart' show RemoteServer;
import '../../theme/theme.dart';
import '../../ui/controls.dart';
import '../../ui/form.dart' show Segmented, SegmentItem, cssPx, lineStrut;
import '../../ui/icon.dart';
import '../../ui/metric_cards.dart' show MetricTone;
import '../../ui/sheet.dart' show showSheet;
import '../../ui/ui_scale.dart';
import '../directory_picker.dart';
import 'parts.dart';
import 'pool_invite.dart';
import 'pool_parts.dart';
import 'settings.dart';

/// 打開「共享本地文件夹」三步向導；建立成功時回傳新建立的 [PoolShare]，取消回傳 null。
/// 面板裡另外包 [SettingsScope]：推入的一頁在設定的外面，步驟 3 的配對與新建訪問凭据要用到它。
Future<PoolShare?> showPoolCreateWizard(
  BuildContext context, {
  required Api api,
  required List<String> existingSharePaths,
  List<PoolPeer> initialPeers = const [],
}) {
  final mobile = UiScale.mobileOf(context);
  final controller = SettingsScope.read(context);
  return showSheet<PoolShare>(
    context,
    title: '共享本地文件夹',
    width: 540,
    height: mobile ? null : 680,
    builder: (_) => SettingsScope(
      controller: controller,
      child: _PoolWizardBody(api: api, existingSharePaths: existingSharePaths, initialPeers: initialPeers),
    ),
  );
}

enum _PreviewSort { path, size }

class _PoolWizardBody extends StatefulWidget {
  const _PoolWizardBody({required this.api, required this.existingSharePaths, required this.initialPeers});

  final Api api;
  final List<String> existingSharePaths;
  final List<PoolPeer> initialPeers;

  @override
  State<_PoolWizardBody> createState() => _PoolWizardBodyState();
}

class _PoolWizardBodyState extends State<_PoolWizardBody> {
  late final _poolApi = PoolApi(widget.api);
  var _step = 0; // 0: 選擇目錄，1: 預覽與確認，2: 選擇目標

  // Step 1
  final _path = TextEditingController();
  final _pathFocus = FocusNode();
  final _name = TextEditingController();
  final _nameFocus = FocusNode();
  final _customExcludes = TextEditingController();
  final _selectedPresets = Set<String>.of(poolExcludePresets);
  var _useGitignore = true;
  var _nameEdited = false;
  var _browsing = false;
  String? _step1Error;

  // Step 2
  var _previewing = false;
  PoolPreview? _preview;
  String? _previewError;
  var _previewGen = 0;
  final _search = TextEditingController();
  final _searchFocus = FocusNode();
  var _sort = _PreviewSort.path;
  var _historyAck = false;

  // Step 3
  var _loadingPeers = false;
  List<PoolPeer> _peers = const [];
  String? _peersError;
  final _selectedPeers = <String>{};

  /// 已有可選對象時，按了「添加其他执行内核」才展開兩個入口。
  var _inviting = false;
  final _inviteKey = GlobalKey();
  var _creating = false;
  var _createSlow = false;
  Timer? _slowTimer;
  String? _createError;

  @override
  void initState() {
    super.initState();
    _peers = widget.initialPeers;
    _path.addListener(_onPathChanged);
    _name.addListener(() => setState(() {}));
    _customExcludes.addListener(() {
      if (_step1Error != null) setState(() => _step1Error = null);
    });
    _search.addListener(() => setState(() {}));
  }

  @override
  void dispose() {
    _slowTimer?.cancel();
    _path.removeListener(_onPathChanged);
    _path.dispose();
    _pathFocus.dispose();
    _name.dispose();
    _nameFocus.dispose();
    _customExcludes.dispose();
    _search.dispose();
    _searchFocus.dispose();
    super.dispose();
  }

  void _onPathChanged() {
    if (!_nameEdited) {
      final fallback = defaultShareNameForPath(_path.text);
      if (_name.text != fallback) _name.text = fallback;
    }
    if (_step1Error != null) {
      _step1Error = null;
    }
    setState(() {});
  }

  ({List<String> rules, String? error}) get _excludes =>
      combinePoolExcludes(presets: _selectedPresets, customText: _customExcludes.text);

  String? _validateStep1() {
    final path = _path.text.trim();
    if (path.isEmpty) return '请选择要共享的文件夹';
    if (!isAbsolutePath(path)) return '请提供文件夹的绝对路径';
    if (path == '/') return '不能共享系统根目录';
    // 與後端一致：Windows 的磁碟根目錄（`D:\`）不能整個共享。
    if (isDriveRoot(path)) return '不能共享磁盘根目录';
    final nameErr = validatePoolShareName(_name.text);
    if (nameErr != null) return nameErr;
    final ex = _excludes;
    if (ex.error != null) return ex.error;
    return null;
  }

  void _goStep2() {
    final err = _validateStep1();
    if (err != null) {
      setState(() => _step1Error = err);
      return;
    }
    setState(() {
      _step = 1;
      _step1Error = null;
      _historyAck = false;
      _preview = null;
      _previewError = null;
    });
    unawaited(_runPreview());
  }

  Future<void> _runPreview() async {
    final gen = ++_previewGen;
    final ex = _excludes;
    if (ex.error != null) {
      setState(() {
        _previewing = false;
        _previewError = ex.error;
      });
      return;
    }
    setState(() {
      _previewing = true;
      _previewError = null;
    });
    try {
      final result = await _poolApi.previewShare(
        path: _path.text.trim(),
        excludes: ex.rules,
        useGitignore: _useGitignore,
      );
      if (!mounted || gen != _previewGen) return;
      setState(() {
        _previewing = false;
        _preview = result;
      });
    } catch (error) {
      if (!mounted || gen != _previewGen) return;
      setState(() {
        _previewing = false;
        _previewError = error.toString();
      });
    }
  }

  void _excludeSensitiveAndRescan() {
    final sensitive = _preview?.sensitive ?? const [];
    if (sensitive.isEmpty || _previewing) return;
    final existingLines = _customExcludes.text
        .split('\n')
        .map((line) => line.trim())
        .where((line) => line.isNotEmpty)
        .toList();
    final seen = {..._selectedPresets, ...existingLines};
    for (final path in sensitive) {
      if (seen.add(path)) {
        existingLines.add(path);
      }
    }
    _customExcludes.text = existingLines.join('\n');
    setState(() => _historyAck = false);
    unawaited(_runPreview());
  }

  void _goStep3() {
    setState(() {
      _step = 2;
      _createError = null;
    });
    unawaited(_loadPeers());
  }

  /// 等對方登記時重讀：不轉圈，讀不到時保留原本的清單。
  Future<void> _reloadPeers() async {
    final peers = await _poolApi.listPeers();
    if (!mounted) return;
    setState(() {
      // 清單從空變成有時留著添加的那一段，寫出已登記的是哪一台。
      if (_peers.isEmpty && peers.isNotEmpty) _inviting = true;
      _peers = peers;
    });
  }

  Future<void> _onOutboundConnected(RemoteServer connected) async {
    List<PoolPeer> peers;
    try {
      peers = await _poolApi.listPeers();
    } catch (_) {
      peers = _peers;
    }
    if (!mounted) return;
    final matched = peers.where((p) {
      if (p.serverId != null && p.serverId == connected.id) return true;
      if (connected.backendId != null && connected.backendId!.isNotEmpty && p.backendId == connected.backendId) {
        return true;
      }
      return false;
    }).firstOrNull;
    final grantId = (matched != null && matched.backendId.isNotEmpty)
        ? matched.backendId
        : (connected.backendId != null && connected.backendId!.isNotEmpty ? connected.backendId! : connected.id);
    setState(() {
      if (_peers.isEmpty && peers.isNotEmpty) _inviting = true;
      _peers = peers;
      if (grantId.isNotEmpty) {
        _selectedPeers.add(grantId);
      }
    });
  }

  Future<void> _loadPeers() async {
    setState(() {
      _loadingPeers = true;
      _peersError = null;
    });
    try {
      final peers = await _poolApi.listPeers();
      if (!mounted) return;
      setState(() {
        _loadingPeers = false;
        _peers = peers;
      });
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _loadingPeers = false;
        _peersError = error.toString();
      });
    }
  }

  Future<void> _submit() async {
    if (_creating) return;
    final ex = _excludes;
    if (ex.error != null) {
      setState(() => _createError = ex.error);
      return;
    }
    setState(() {
      _creating = true;
      _createSlow = false;
      _createError = null;
    });
    _slowTimer?.cancel();
    _slowTimer = Timer(const Duration(seconds: 3), () {
      if (mounted && _creating) setState(() => _createSlow = true);
    });
    try {
      final created = await _poolApi.createShare(
        path: _path.text.trim(),
        name: _name.text.trim(),
        excludes: ex.rules,
        peers: _selectedPeers.toList(),
        useGitignore: _useGitignore,
      );
      _slowTimer?.cancel();
      if (!mounted) return;
      Navigator.of(context).pop(created);
    } catch (error) {
      _slowTimer?.cancel();
      if (!mounted) return;
      setState(() {
        _creating = false;
        _createSlow = false;
        _createError = error.toString();
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final mobile = UiScale.mobileOf(context);
    final bottomInset = mobile
        ? math.max(MediaQuery.paddingOf(context).bottom, MediaQuery.viewInsetsOf(context).bottom)
        : 0.0;
    return PopScope(
      canPop: !_creating,
      child: Column(
        children: [
          Container(
            padding: EdgeInsets.symmetric(horizontal: 18 * k, vertical: 10 * k),
            decoration: BoxDecoration(
              color: c.panelBg,
              border: Border(
                bottom: BorderSide(color: c.border, width: k),
              ),
            ),
            child: _StepIndicator(step: _step),
          ),
          Expanded(
            child: SingleChildScrollView(
              padding: EdgeInsets.all(18 * k),
              child: switch (_step) {
                0 => _buildStep1(context),
                1 => _buildStep2(context),
                _ => _buildStep3(context),
              },
            ),
          ),
          Container(
            padding: EdgeInsets.fromLTRB(18 * k, 12 * k, 18 * k, 12 * k + bottomInset),
            decoration: BoxDecoration(
              color: c.panelBg,
              border: Border(
                top: BorderSide(color: c.border, width: k),
              ),
            ),
            child: _buildFooter(context),
          ),
        ],
      ),
    );
  }

  Widget _buildStep1(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final ex = _excludes;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: 16 * k,
      children: [
        Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          spacing: 6 * k,
          children: [
            Text('本机文件夹路径', style: settingsTitleStyle(c)),
            Row(
              spacing: 8 * k,
              children: [
                Expanded(
                  child: Semantics(
                    label: '本机文件夹路径',
                    child: FieldBox(
                      controller: _path,
                      focus: _pathFocus,
                      mono: true,
                      placeholder: folderPlaceholder(SettingsScope.read(context).scopedInfo?.os),
                    ),
                  ),
                ),
                TapButton(label: _browsing ? '收起浏览' : '浏览…', onPressed: () => setState(() => _browsing = !_browsing)),
              ],
            ),
            if (_browsing)
              Padding(
                padding: EdgeInsets.only(top: 6 * k),
                child: Container(
                  padding: EdgeInsets.all(12 * k),
                  decoration: BoxDecoration(
                    color: c.panelBg,
                    border: Border.all(color: c.border, width: k),
                    borderRadius: BorderRadius.circular(TapSizes.radiusMd * k),
                  ),
                  child: DirectoryPicker(
                    api: widget.api,
                    controller: _path,
                    exclude: widget.existingSharePaths,
                    label: '选择本机文件夹',
                    onChange: (picked) {
                      if (_path.text != picked) _path.text = picked;
                    },
                  ),
                ),
              ),
          ],
        ),
        Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          spacing: 6 * k,
          children: [
            Text('共享显示名称', style: settingsTitleStyle(c)),
            Semantics(
              label: '共享显示名称',
              child: FieldBox(
                controller: _name,
                focus: _nameFocus,
                maxLength: poolShareNameMax,
                placeholder: '默认使用文件夹名称',
                onChanged: (_) => _nameEdited = true,
              ),
            ),
            Text('仅影响界面显示，不改动磁盘目录名（最多 $poolShareNameMax 个字符）。', style: settingsNoteStyle(c)),
          ],
        ),
        PoolExcludeEditor(
          useGitignore: _useGitignore,
          onToggleGitignore: (v) => setState(() => _useGitignore = v),
          selectedPresets: _selectedPresets,
          onTogglePreset: (preset) => setState(() {
            if (_selectedPresets.contains(preset)) {
              _selectedPresets.remove(preset);
            } else {
              _selectedPresets.add(preset);
            }
          }),
          customController: _customExcludes,
          error: ex.error,
        ),
        if (_step1Error != null && _step1Error != ex.error) FormError(_step1Error!),
      ],
    );
  }

  Widget _buildStep2(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    if (_previewing) {
      return Padding(
        padding: EdgeInsets.symmetric(vertical: 48 * k),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          spacing: 12 * k,
          children: [
            Spinner(size: 20 * k, color: c.brand),
            Text('正在扫描文件夹并核算排除规则…', style: TapText.sans(12.5357, height: 18.8036, color: c.mutedFg)),
          ],
        ),
      );
    }
    if (_previewError != null) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: 12 * k,
        children: [
          PoolNoticeBanner(
            tone: MetricTone.destructive,
            icon: TapIcon.circleAlert,
            title: '无法预览该文件夹',
            body: _previewError!,
            trailing: TapButton(label: '重试', small: true, onPressed: _runPreview),
          ),
        ],
      );
    }
    final preview = _preview;
    if (preview == null) return const SizedBox.shrink();

    final query = _search.text.trim().toLowerCase();
    final filtered = [
      for (final entry in preview.entries)
        if (query.isEmpty || entry.path.toLowerCase().contains(query)) entry,
    ];
    if (_sort == _PreviewSort.size) {
      filtered.sort((a, b) {
        final cmp = b.bytes.compareTo(a.bytes);
        return cmp != 0 ? cmp : a.path.compareTo(b.path);
      });
    } else {
      filtered.sort((a, b) => a.path.compareTo(b.path));
    }

    final showGitignore = _useGitignore || preview.gitignoreExcluded > 0;
    final giSamples = preview.gitignoreExcludedSamples.take(5).toList();
    final summaryParts = <String>[
      '将共享 ${preview.files} 个文件（${formatPoolBytes(preview.bytes)}）',
      if (showGitignore) ...[
        '自定义规则排除 ${preview.excluded} 项',
        '按 .gitignore 排除 ${preview.gitignoreExcluded} 项',
      ] else
        '已排除 ${preview.excluded} 项',
      if (preview.tooLarge > 0) '超过大小上限 ${preview.tooLarge} 项',
      if (preview.unsupported > 0) '无法共享 ${preview.unsupported} 项',
    ];

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: 14 * k,
      children: [
        Container(
          padding: EdgeInsets.symmetric(horizontal: 14 * k, vertical: 10 * k),
          decoration: BoxDecoration(
            color: c.panelBg,
            border: Border.all(color: c.border, width: k),
            borderRadius: BorderRadius.circular(TapSizes.radiusMd * k),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            spacing: 6 * k,
            children: [
              Text(
                summaryParts.join(' · '),
                style: TapText.sans(12.5357, height: 18.8036, weight: FontWeight.w500, color: c.fg),
              ),
              if (showGitignore && preview.gitignoreExcluded > 0 && giSamples.isNotEmpty)
                Text.rich(
                  TextSpan(
                    children: [
                      TextSpan(
                        text: '按 .gitignore 排除的路径：',
                        style: TapText.sans(11.1429, height: 17.0, color: c.mutedFg),
                      ),
                      TextSpan(
                        text: giSamples.join(' · '),
                        style: TapText.mono(11.1429, height: 17.0, color: c.fg2),
                      ),
                      if (preview.gitignoreExcluded > giSamples.length)
                        TextSpan(
                          text: ' 等 ${preview.gitignoreExcluded} 项',
                          style: TapText.sans(11.1429, height: 17.0, color: c.mutedFg),
                        ),
                    ],
                  ),
                  strutStyle: lineStrut(11.1429, 17.0 / 11.1429),
                ),
            ],
          ),
        ),
        if (preview.sensitive.isNotEmpty)
          PoolNoticeBanner(
            tone: MetricTone.warning,
            icon: TapIcon.triangleAlert,
            title: '检测到 ${preview.sensitive.length} 个疑似包含凭据或密钥的文件将纳入共享',
            body:
                preview.sensitive.take(5).join(' · ') +
                (preview.sensitive.length > 5 ? ' 等 ${preview.sensitive.length} 项' : ''),
            trailing: TapButton(label: '加入排除并重新扫描', small: true, onPressed: _excludeSensitiveAndRescan),
          ),
        if (preview.files == 0)
          const SettingsEmptyState(
            '按当前排除规则，未找到可纳入共享的文件',
            hint: '请返回上一步调整目录或排除规则。',
            icon: TapIcon.folderSearch,
            inCard: false,
          )
        else ...[
          Row(
            spacing: 8 * k,
            children: [
              Expanded(
                child: Semantics(
                  label: '搜索预览路径',
                  child: FieldBox(controller: _search, focus: _searchFocus, placeholder: '搜索路径…', height: 34 * k),
                ),
              ),
              SizedBox(
                width: 156 * k,
                child: Segmented<_PreviewSort>(
                  label: '预览排序',
                  value: _sort,
                  onSelect: (v) => setState(() => _sort = v),
                  items: const [
                    SegmentItem(value: _PreviewSort.path, title: '按路径'),
                    SegmentItem(value: _PreviewSort.size, title: '按体积'),
                  ],
                ),
              ),
            ],
          ),
          Container(
            constraints: BoxConstraints(maxHeight: 200 * k),
            decoration: BoxDecoration(
              color: c.panelBg,
              border: Border.all(color: c.border, width: k),
              borderRadius: BorderRadius.circular(TapSizes.radiusMd * k),
            ),
            child: filtered.isEmpty
                ? const SettingsEmptyState('未找到匹配的路径', icon: TapIcon.search)
                : SingleChildScrollView(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        for (final (index, entry) in filtered.indexed) ...[
                          if (index > 0) Container(height: k, color: c.border),
                          Padding(
                            padding: EdgeInsets.symmetric(horizontal: 12 * k, vertical: 8 * k),
                            child: Row(
                              spacing: 8 * k,
                              children: [
                                TapIconView(
                                  entry.isDir ? TapIcon.folder : TapIcon.file,
                                  size: 14 * k,
                                  color: c.mutedFg,
                                ),
                                Expanded(
                                  child: Text(
                                    entry.isDir ? '${entry.path}/' : entry.path,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: TapText.mono(11.6071, height: 17.0, color: c.fg),
                                  ),
                                ),
                                if (entry.executable)
                                  Container(
                                    padding: EdgeInsets.symmetric(horizontal: 5 * k, vertical: 1 * k),
                                    decoration: BoxDecoration(
                                      color: c.muted,
                                      borderRadius: BorderRadius.circular(TapSizes.radiusXs * k),
                                    ),
                                    child: Text('可执行', style: TapText.sans(10.2143, height: 14.0, color: c.mutedFg)),
                                  ),
                                Text(
                                  entry.isDir && entry.files != null
                                      ? '${entry.files} 项 · ${formatPoolBytes(entry.bytes)}'
                                      : formatPoolBytes(entry.bytes),
                                  style: TapText.mono(11.1429, height: 16.0, color: c.mutedFg),
                                ),
                              ],
                            ),
                          ),
                        ],
                      ],
                    ),
                  ),
          ),
          Text('预览列表展示前两层（最多 200 项）。', style: settingsNoteStyle(c)),
        ],
        Container(
          padding: EdgeInsets.all(14 * k),
          decoration: BoxDecoration(
            color: c.muted,
            border: Border.all(color: c.border, width: k),
            borderRadius: BorderRadius.circular(TapSizes.radiusLg * k),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            spacing: 8 * k,
            children: [
              Row(
                spacing: 6 * k,
                children: [
                  TapIconView(TapIcon.info, size: 15 * k, color: c.fg2),
                  Text(
                    '共享前请了解历史记录边界',
                    style: TapText.sans(12.5357, height: 18.8036, weight: FontWeight.w600, color: c.fg),
                  ),
                ],
              ),
              Text(
                '• 共享后，对方可以读取共享以来的全部历史版本（不会读取本机原有 .git 仓库的提交历史）。\n'
                '• 之后再加的排除规则（含 .gitignore 更改）只会对新的快照生效，不会删除已经共享过的历史。\n'
                '• 如不慎共享敏感信息，请先暂停共享、更换对应密钥，再执行「重建共享历史」。',
                style: TapText.sans(11.6071, height: 18.0, color: c.fg2),
              ),
              CheckRow(
                value: _historyAck,
                onChanged: (v) => setState(() => _historyAck = v),
                title: '我已了解对方可读取共享后的可达历史，且新增排除规则无法撤回历史内容',
              ),
            ],
          ),
        ),
      ],
    );
  }

  Widget _buildPeerCheckRow(PoolPeer peer, double k) {
    final disabled =
        peer.backendId.isEmpty || (peer.serverId != null && !peer.reverseCapable && !peer.deviceValid);
    return Padding(
      padding: EdgeInsets.symmetric(horizontal: 14 * k, vertical: 10 * k),
      child: Opacity(
        opacity: disabled ? 0.5 : 1,
        child: CheckRow(
          value: peer.backendId.isNotEmpty && _selectedPeers.contains(peer.backendId),
          onChanged: (checked) {
            if (disabled) return;
            setState(() {
              if (checked) {
                _selectedPeers.add(peer.backendId);
              } else {
                _selectedPeers.remove(peer.backendId);
              }
            });
          },
          title: peer.name,
          note: [
            if (peer.version.isNotEmpty) peer.version,
            if (peer.backendId.isEmpty)
              '远程内核当前离线，恢复连接后可授权'
            else if (peer.reverseCapable)
              peer.connected ? '本机主动连接 · 反向同步通道' : '反向同步通道 · 连接已断开'
            else if (peer.serverId != null)
              '需升级远程内核以支持反向同步通道'
            else
              peer.deviceValid ? '旧版被动连入 · 最近连接：${formatPoolTime(peer.seenAt)}' : '旧版被动连入 · 凭据已失效',
          ].join(' · '),
        ),
      ),
    );
  }

  Widget _buildStep3(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final preview = _preview;
    final ex = _excludes;
    final outboundPeers = [
      for (final p in _peers)
        if (p.serverId != null || (p.backendId.isNotEmpty && _selectedPeers.contains(p.backendId))) p,
    ];
    final legacyInboundPeers = [
      for (final p in _peers)
        if (p.serverId == null && !_selectedPeers.contains(p.backendId)) p,
    ];
    final existingBackendIds = {
      for (final p in outboundPeers)
        if (p.backendId.isNotEmpty) p.backendId,
    };
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: 16 * k,
      children: [
        Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          spacing: 8 * k,
          children: [
            Text('选择授权的执行内核', style: settingsTitleStyle(c)),
            if (_loadingPeers)
              Padding(
                padding: EdgeInsets.symmetric(vertical: 16 * k),
                child: Row(
                  spacing: 8 * k,
                  children: [
                    Spinner(size: 14 * k, color: c.mutedFg),
                    Text('正在读取远程执行内核…', style: settingsNoteStyle(c)),
                  ],
                ),
              )
            else if (_peersError != null)
              PoolNoticeBanner(
                tone: MetricTone.destructive,
                icon: TapIcon.circleAlert,
                body: '无法读取远程执行内核：$_peersError',
                trailing: TapButton(label: '重试', small: true, onPressed: _loadPeers),
              )
            else if (outboundPeers.isNotEmpty)
              SettingsCard(
                children: [
                  for (final peer in outboundPeers) _buildPeerCheckRow(peer, k),
                  if (!_inviting)
                    SettingsEntry(
                      icon: TapIcon.plus,
                      title: '连接新的远程执行内核',
                      add: true,
                      onTap: () => setState(() => _inviting = true),
                    ),
                ],
              ),
            if (!_loadingPeers && _peersError == null && (outboundPeers.isEmpty || _inviting))
              PoolOutboundConnect(
                key: _inviteKey,
                title: outboundPeers.isEmpty ? '尚未连接远程执行内核' : '连接新的远程执行内核',
                note: outboundPeers.isEmpty ? '也可以先开启共享，之后在详情页或项目菜单中添加授权对象。' : null,
                onConnected: _onOutboundConnected,
                nextStep: '已自动勾选为授权对象。',
                existingBackendIds: existingBackendIds,
                showLegacyFold: true,
                legacyExtra: legacyInboundPeers.isEmpty
                    ? null
                    : SettingsCard(
                        children: [
                          for (final peer in legacyInboundPeers) _buildPeerCheckRow(peer, k),
                        ],
                      ),
                legacyPeers: _peers,
                onLegacyRefresh: _reloadPeers,
                legacyNextStep: '请在上方勾选。',
              ),
          ],
        ),
        SettingsSection(
          title: '开启前摘要',
          children: [
            FactRow(label: '显示名称', value: _name.text.trim()),
            FactRow(label: '本机路径', value: _path.text.trim(), mono: true),
            if (preview != null)
              FactRow(label: '共享规模', value: '${preview.files} 个文件（${formatPoolBytes(preview.bytes)}）'),
            FactRow(
              label: '排除规则',
              value: [if (_useGitignore) '按 .gitignore 排除', '${ex.rules.length} 条自定义／预设规则', '默认安全规则'].join(' + '),
            ),
            FactRow(
              label: '授权对象',
              value: _selectedPeers.isEmpty
                  ? '暂未选择（可在创建后添加）'
                  : _selectedPeers
                        .map((id) => _peers.where((p) => p.backendId == id).firstOrNull?.name ?? id)
                        .join('、'),
            ),
          ],
        ),
        if (_creating && _createSlow)
          Text('正在写入影子仓库，请稍候…', style: TapText.sans(12.0714, height: 18.0, color: c.mutedFg)),
        if (_createError != null) FormError(_createError!),
      ],
    );
  }

  Widget _buildFooter(BuildContext context) {
    final k = cssPx(context);
    if (_step == 0) {
      return Row(
        mainAxisAlignment: MainAxisAlignment.end,
        spacing: 8 * k,
        children: [
          TapButton(label: '取消', onPressed: () => Navigator.of(context).pop()),
          TapButton(label: '下一步：预览共享内容', primary: true, onPressed: _path.text.trim().isEmpty ? null : _goStep2),
        ],
      );
    }
    if (_step == 1) {
      final canNext = !_previewing && _previewError == null && (_preview?.files ?? 0) > 0 && _historyAck;
      return Row(
        mainAxisAlignment: MainAxisAlignment.spaceBetween,
        spacing: 8 * k,
        children: [
          TapButton(
            label: '上一步',
            onPressed: () {
              _previewGen++;
              setState(() {
                _previewing = false;
                _step = 0;
              });
            },
          ),
          TapButton(label: '下一步：选择执行内核', primary: true, onPressed: canNext ? _goStep3 : null),
        ],
      );
    }
    return Row(
      mainAxisAlignment: MainAxisAlignment.spaceBetween,
      spacing: 8 * k,
      children: [
        TapButton(label: '上一步', onPressed: _creating ? null : () => setState(() => _step = 1)),
        TapButton(label: _creating ? '正在生成初始快照…' : '开启共享', primary: true, onPressed: _creating ? null : _submit),
      ],
    );
  }
}

class _StepIndicator extends StatelessWidget {
  const _StepIndicator({required this.step});

  final int step;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    const labels = ['1 选择目录', '2 预览与确认', '3 选择目标'];
    return Wrap(
      spacing: 10 * k,
      runSpacing: 4 * k,
      crossAxisAlignment: WrapCrossAlignment.center,
      children: [
        for (final (i, text) in labels.indexed) ...[
          if (i > 0) TapIconView(TapIcon.chevronRight, size: 12 * k, color: c.mutedFg),
          Text(
            text,
            style: TapText.sans(
              12.0714,
              height: 18.0,
              weight: i == step ? FontWeight.w600 : FontWeight.w400,
              color: i == step ? c.brand : (i < step ? c.fg : c.mutedFg),
            ),
          ),
        ],
      ],
    );
  }
}

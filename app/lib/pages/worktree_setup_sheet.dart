// Worktree 環境準備面板（專案根目錄 tap-code.json 的 `worktree`）：
// - 共享目錄（軟鏈接 `link`）：一鍵勾選偵測到的重依賴目錄（如 node_modules、.venv、target）或新增自訂相對路徑；
// - 複製環境文件（`copy`）：一鍵勾選未納入版本控制的 `.env*` 或新增自訂相對路徑；
// - 初始化命令（`setup`）：最多 10 條單行命令，支援本機信任授權與在既有會話的 Worktree 內立即補跑。
import 'dart:async';

import 'package:cupertino_ui/cupertino_ui.dart' show CupertinoTextField;
import 'package:flutter/services.dart' show TextInputAction;
import 'package:flutter/widgets.dart';

import '../api/api.dart';
import '../logic/worktree_setup.dart';
import '../platform/text_input.dart';
import '../theme/theme.dart';
import '../ui/agent_pages.dart';
import '../ui/controls.dart';
import '../ui/cursor_blink.dart';
import '../ui/form.dart' show cssPx;
import '../ui/icon.dart';
import '../ui/key_focus.dart';
import '../ui/sheet.dart';
import '../ui/tap_select.dart' show TapFieldFrame;
import '../ui/toast.dart' show showToast;
import '../ui/ui_scale.dart';
import 'session/inspector_parts.dart' show InspIconButton;

/// 打開指定專案的「Worktree 环境准备」設定面板；保存或信任變更後傳回最新狀態。
Future<WorktreeSetupState?> showWorktreeSetupSheet(
  BuildContext context, {
  required Api api,
  required String projectId,
  String? sessionId,
  VoidCallback? onChanged,
}) => showSheet<WorktreeSetupState>(
  context,
  title: 'Worktree 环境准备',
  wide: true,
  builder: (context) => WorktreeSetupSheet(api: api, projectId: projectId, sessionId: sessionId, onChanged: onChanged),
);

class WorktreeSetupSheet extends StatefulWidget {
  const WorktreeSetupSheet({super.key, required this.api, required this.projectId, this.sessionId, this.onChanged});

  final Api api;
  final String projectId;

  /// 從既有 Worktree 會話打開時帶入：點擊「允许并在此 Worktree 执行」可立即在該會話 Worktree 補跑初始化。
  final String? sessionId;
  final VoidCallback? onChanged;

  @override
  State<WorktreeSetupSheet> createState() => _WorktreeSetupSheetState();
}

class _WorktreeSetupSheetState extends State<WorktreeSetupSheet> {
  final _linkInput = TextEditingController();
  final _linkFocus = FocusNode(debugLabel: 'wt-link-input');
  final _copyInput = TextEditingController();
  final _copyFocus = FocusNode(debugLabel: 'wt-copy-input');
  final _cmdInput = TextEditingController();
  final _cmdFocus = FocusNode(debugLabel: 'wt-cmd-input');

  WorktreeSetupState? _loaded;
  List<String> _link = const [];
  List<String> _copy = const [];
  List<String> _setup = const [];
  var _loading = true;
  String? _loadError;
  String? _problem;
  var _saving = false;
  var _trusting = false;

  String get _setupPath => '/projects/${Uri.encodeComponent(widget.projectId)}/worktree/setup';
  String get _trustPath => '/projects/${Uri.encodeComponent(widget.projectId)}/worktree/setup-trust';

  @override
  void initState() {
    super.initState();
    for (final node in [_linkFocus, _copyFocus, _cmdFocus]) {
      node.addListener(_onFocusChanged);
    }
    unawaited(_load());
  }

  @override
  void dispose() {
    for (final node in [_linkFocus, _copyFocus, _cmdFocus]) {
      node
        ..removeListener(_onFocusChanged)
        ..dispose();
    }
    _linkInput.dispose();
    _copyInput.dispose();
    _cmdInput.dispose();
    super.dispose();
  }

  void _onFocusChanged() {
    if (mounted) setState(() {});
  }

  Future<void> _load() async {
    setState(() {
      _loading = true;
      _loadError = null;
    });
    try {
      final json = await widget.api.get<Map<String, dynamic>>(_setupPath);
      if (!mounted) return;
      final state = WorktreeSetupState.fromJson(json);
      setState(() {
        _loaded = state;
        _link = [...state.config.link];
        _copy = [...state.config.copy];
        _setup = [...state.config.setup];
        _loading = false;
        _problem = null;
      });
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _loadError = error is ApiError ? error.message : '$error';
      });
    }
  }

  void _toggleLink(String item) {
    final normalized = normalizeWorktreeSetupPath(item);
    setState(() {
      _problem = null;
      if (_link.contains(normalized)) {
        _link = [
          for (final entry in _link)
            if (entry != normalized) entry,
        ];
      } else {
        final overlap = validateWorktreeSetupOverlap([..._link, normalized], _copy);
        if (overlap != null) {
          _problem = overlap;
          return;
        }
        if (_link.length >= worktreeSetupMaxPaths) {
          _problem = '共享目录最多填写 $worktreeSetupMaxPaths 个路径';
          return;
        }
        _link = [..._link, normalized];
      }
    });
  }

  void _toggleCopy(String item) {
    final normalized = normalizeWorktreeSetupPath(item);
    setState(() {
      _problem = null;
      if (_copy.contains(normalized)) {
        _copy = [
          for (final entry in _copy)
            if (entry != normalized) entry,
        ];
      } else {
        final overlap = validateWorktreeSetupOverlap(_link, [..._copy, normalized]);
        if (overlap != null) {
          _problem = overlap;
          return;
        }
        if (_copy.length >= worktreeSetupMaxPaths) {
          _problem = '复制环境文件最多填写 $worktreeSetupMaxPaths 个路径';
          return;
        }
        _copy = [..._copy, normalized];
      }
    });
  }

  bool _addCustomLink() {
    final raw = _linkInput.text;
    if (raw.trim().isEmpty) return true;
    final err = validateWorktreeSetupPath(raw);
    if (err != null) {
      setState(() => _problem = err);
      return false;
    }
    final normalized = normalizeWorktreeSetupPath(raw);
    if (_link.contains(normalized)) {
      _linkInput.clear();
      setState(() => _problem = null);
      return true;
    }
    final overlap = validateWorktreeSetupOverlap([..._link, normalized], _copy);
    if (overlap != null) {
      setState(() => _problem = overlap);
      return false;
    }
    if (_link.length >= worktreeSetupMaxPaths) {
      setState(() => _problem = '共享目录最多填写 $worktreeSetupMaxPaths 个路径');
      return false;
    }
    setState(() {
      _link = [..._link, normalized];
      _linkInput.clear();
      _problem = null;
    });
    return true;
  }

  bool _addCustomCopy() {
    final raw = _copyInput.text;
    if (raw.trim().isEmpty) return true;
    final err = validateWorktreeSetupPath(raw);
    if (err != null) {
      setState(() => _problem = err);
      return false;
    }
    final normalized = normalizeWorktreeSetupPath(raw);
    if (_copy.contains(normalized)) {
      _copyInput.clear();
      setState(() => _problem = null);
      return true;
    }
    final overlap = validateWorktreeSetupOverlap(_link, [..._copy, normalized]);
    if (overlap != null) {
      setState(() => _problem = overlap);
      return false;
    }
    if (_copy.length >= worktreeSetupMaxPaths) {
      setState(() => _problem = '复制环境文件最多填写 $worktreeSetupMaxPaths 个路径');
      return false;
    }
    setState(() {
      _copy = [..._copy, normalized];
      _copyInput.clear();
      _problem = null;
    });
    return true;
  }

  bool _addCommand() {
    final raw = _cmdInput.text;
    if (raw.trim().isEmpty) return true;
    final err = validateWorktreeSetupCommand(raw);
    if (err != null) {
      setState(() => _problem = err);
      return false;
    }
    if (_setup.length >= worktreeSetupMaxCommands) {
      setState(() => _problem = '初始化命令最多填写 $worktreeSetupMaxCommands 条');
      return false;
    }
    setState(() {
      _setup = [..._setup, raw.trim()];
      _cmdInput.clear();
      _problem = null;
    });
    return true;
  }

  void _moveCommand(int index, int delta) {
    final target = index + delta;
    if (index < 0 || index >= _setup.length || target < 0 || target >= _setup.length) return;
    final next = [..._setup];
    final item = next[index];
    next[index] = next[target];
    next[target] = item;
    setState(() {
      _setup = next;
      _problem = null;
    });
  }

  void _removeCommandAt(int index) {
    if (index < 0 || index >= _setup.length) return;
    setState(() {
      _setup = [
        for (final (i, cmd) in _setup.indexed)
          if (i != index) cmd,
      ];
      _problem = null;
    });
  }

  Future<void> _trustCurrent() async {
    final loaded = _loaded;
    if (loaded == null || _trusting || _saving) return;
    setState(() {
      _trusting = true;
      _problem = null;
    });
    try {
      final json = await widget.api.post<Map<String, dynamic>>(_trustPath, {
        'commandsHash': loaded.commandsHash,
        if (widget.sessionId case final sid? when sid.isNotEmpty) 'sessionId': sid,
      }, worktreeCreateTimeout);
      final reply = WorktreeTrustReply.fromJson(json);
      widget.onChanged?.call();
      if (!mounted) return;
      final updated = WorktreeSetupState(
        config: loaded.config,
        candidates: loaded.candidates,
        trusted: reply.trusted,
        commandsHash: loaded.commandsHash,
      );
      setState(() => _loaded = updated);
      if (reply.setupState == 'failed') {
        setState(() => _problem = '初始化命令执行失败：${reply.setupError ?? '执行失败'}');
      } else {
        showToast(context, widget.sessionId != null ? '已允许并在此 Worktree 执行初始化命令' : '已信任此初始化命令', success: true);
        if (widget.sessionId != null) {
          Navigator.of(context).pop(updated);
        }
      }
    } on ApiError catch (error) {
      if (!mounted) return;
      if (error.status == 409) {
        await _load();
      }
      if (mounted) setState(() => _problem = error.message);
    } catch (error) {
      if (mounted) setState(() => _problem = '$error');
    } finally {
      if (mounted) setState(() => _trusting = false);
    }
  }

  Future<void> _save() async {
    if (_saving || _trusting) return;
    // 若使用者在新增輸入框填了內容尚未點「添加」，保存時一併校驗並納入。
    if (!_addCustomLink() || !_addCustomCopy() || !_addCommand()) return;
    final config = WorktreeSetupConfig(link: _link, copy: _copy, setup: _setup);
    final wrong = validateWorktreeSetupConfig(config);
    if (wrong != null) {
      setState(() => _problem = wrong);
      return;
    }
    setState(() {
      _saving = true;
      _problem = null;
    });
    try {
      final loaded = _loaded;
      final trustSetup = shouldTrustWorktreeSetupOnSave(
        loadedTrusted: loaded?.trusted ?? false,
        loadedSetup: loaded?.config.setup ?? const <String>[],
        savedSetup: config.setup,
      );
      final json = await widget.api.put<Map<String, dynamic>>(_setupPath, config.toJson(trustSetup: trustSetup));
      final next = WorktreeSetupState.fromJson(json);
      widget.onChanged?.call();
      if (!mounted) return;
      if (!trustSetup && config.setup.isNotEmpty) {
        showToast(context, worktreeSavedUntrustedNotice);
      } else {
        showToast(context, '已保存 Worktree 环境准备', success: true);
      }
      Navigator.of(context).pop(next);
    } catch (error) {
      if (mounted) {
        setState(() => _problem = error is ApiError ? error.message : '$error');
      }
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    if (_loading) {
      return DocScroll(
        top: 14,
        children: [
          Row(
            spacing: 8 * k,
            children: [
              Spinner(size: 16 * k, color: c.mutedFg),
              Text('正在读取 Worktree 环境配置…', style: TapText.sans(12.0714, height: 18.1071, color: c.mutedFg)),
            ],
          ),
        ],
      );
    }
    if (_loadError != null) {
      return DocScroll(
        top: 14,
        children: [
          Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            spacing: 12 * k,
            children: [
              FormError(_loadError!),
              Align(
                alignment: Alignment.centerLeft,
                child: TapButton(label: '重试', icon: TapIcon.refreshCw, small: true, onPressed: _load),
              ),
            ],
          ),
        ],
      );
    }
    final loaded = _loaded!;
    final allLinkChoices = <String>[
      ...loaded.candidates.link,
      for (final item in _link)
        if (!loaded.candidates.link.contains(item)) item,
    ];
    final allCopyChoices = <String>[
      ...loaded.candidates.copy,
      for (final item in _copy)
        if (!loaded.candidates.copy.contains(item)) item,
    ];
    final showUntrusted = !loaded.trusted && loaded.config.setup.isNotEmpty;
    return DocScroll(
      top: 14,
      children: [
        Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          spacing: 16 * k,
          children: [
            if (showUntrusted)
              _UntrustedNotice(
                commands: loaded.config.setup,
                forSession: widget.sessionId != null,
                busy: _trusting,
                onTrust: () => unawaited(_trustCurrent()),
              ),
            _PathSection(
              title: '共享目录（软链接）',
              note: '新建 Worktree 时直接软链主目录中的重依赖目录，免重复安装。',
              emptyHint: '主目录暂未检测到未跟踪的常见依赖目录，可手动填写相对路径。',
              choices: allLinkChoices,
              selected: _link,
              chipPrefix: '共享目录',
              controller: _linkInput,
              focusNode: _linkFocus,
              inputLabel: '自定义共享目录路径',
              placeholder: '添加相对目录，例如 node_modules',
              addButtonLabel: '添加共享目录',
              onToggle: _toggleLink,
              onAdd: _addCustomLink,
            ),
            _PathSection(
              title: '复制环境文件',
              note: '新建 Worktree 时复制主目录未纳入版本控制的环境文件（.env* 自动设为仅当前用户可读）。',
              emptyHint: '主目录暂未检测到未跟踪的 .env* 文件，可手动填写相对路径。',
              choices: allCopyChoices,
              selected: _copy,
              chipPrefix: '复制文件',
              controller: _copyInput,
              focusNode: _copyFocus,
              inputLabel: '自定义复制文件路径',
              placeholder: '添加相对文件，例如 .env.local',
              addButtonLabel: '添加复制文件',
              onToggle: _toggleCopy,
              onAdd: _addCustomCopy,
            ),
            _CommandsSection(
              commands: _setup,
              controller: _cmdInput,
              focusNode: _cmdFocus,
              onAdd: _addCommand,
              onMove: _moveCommand,
              onRemove: _removeCommandAt,
            ),
            if (_problem != null) FormError(_problem!),
            const DocNote('更改保存至项目根目录的 tap-code.json，可纳入版本控制，供该项目的所有会话使用。'),
            Row(
              mainAxisAlignment: MainAxisAlignment.end,
              spacing: 8 * k,
              children: [
                TapButton(label: '取消', onPressed: _saving || _trusting ? null : () => Navigator.of(context).pop()),
                TapButton(
                  label: _saving ? '正在保存…' : '保存',
                  primary: true,
                  busy: _saving,
                  onPressed: _saving || _trusting ? null : () => unawaited(_save()),
                ),
              ],
            ),
          ],
        ),
      ],
    );
  }
}

class _UntrustedNotice extends StatelessWidget {
  const _UntrustedNotice({required this.commands, required this.forSession, required this.busy, required this.onTrust});

  final List<String> commands;
  final bool forSession;
  final bool busy;
  final VoidCallback onTrust;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final label = forSession ? '允许并在此 Worktree 执行' : '信任此初始化命令';
    return Container(
      padding: EdgeInsets.all(12 * k),
      decoration: BoxDecoration(
        color: c.brandSoft,
        border: Border.all(color: mix(c.brand, 0.38, c.border), width: k),
        borderRadius: BorderRadius.circular(TapSizes.radiusMd * k),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: 8 * k,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            spacing: 8 * k,
            children: [
              Padding(
                padding: EdgeInsets.only(top: 2 * k),
                child: TapIconView(TapIcon.shieldQuestion, size: 15 * k, color: c.brand),
              ),
              Expanded(
                child: Text(
                  '此项目的 tap-code.json 包含尚未在本机确认的初始化命令，确认无误后方可执行：',
                  style: TapText.sans(11.6071, height: 17.8, weight: FontWeight.w500, color: c.fg),
                ),
              ),
            ],
          ),
          Container(
            padding: EdgeInsets.symmetric(horizontal: 10 * k, vertical: 8 * k),
            decoration: BoxDecoration(
              color: c.bg,
              border: Border.all(color: c.border, width: k),
              borderRadius: BorderRadius.circular(TapSizes.radiusSm * k),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              spacing: 4 * k,
              children: [
                for (final cmd in commands) Text('\$ $cmd', style: TapText.mono(11.1429, height: 16.7143, color: c.fg)),
              ],
            ),
          ),
          Align(
            alignment: Alignment.centerRight,
            child: TapButton(
              label: busy ? '正在执行…' : label,
              icon: TapIcon.shieldCheck,
              iconSize: 14 * k,
              small: true,
              primary: true,
              busy: busy,
              onPressed: busy ? null : onTrust,
            ),
          ),
        ],
      ),
    );
  }
}

class _PathSection extends StatelessWidget {
  const _PathSection({
    required this.title,
    required this.note,
    required this.emptyHint,
    required this.choices,
    required this.selected,
    required this.chipPrefix,
    required this.controller,
    required this.focusNode,
    required this.inputLabel,
    required this.placeholder,
    required this.addButtonLabel,
    required this.onToggle,
    required this.onAdd,
  });

  final String title;
  final String note;
  final String emptyHint;
  final List<String> choices;
  final List<String> selected;
  final String chipPrefix;
  final TextEditingController controller;
  final FocusNode focusNode;
  final String inputLabel;
  final String placeholder;
  final String addButtonLabel;
  final ValueChanged<String> onToggle;
  final VoidCallback onAdd;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final touch = UiScale.touchOf(context);
    return SettingsSection(
      title: title,
      note: note,
      children: [
        Padding(
          padding: EdgeInsets.all(setX * k),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            spacing: 10 * k,
            children: [
              if (choices.isEmpty)
                Text(emptyHint, style: TapText.sans(11.1429, height: 16.7143, color: c.mutedFg))
              else
                Wrap(
                  spacing: 6 * k,
                  runSpacing: 6 * k,
                  children: [
                    for (final item in choices)
                      _TogglePathChip(
                        path: item,
                        semanticsLabel: '$chipPrefix $item',
                        selected: selected.contains(item),
                        onTap: () => onToggle(item),
                      ),
                  ],
                ),
              Row(
                spacing: 8 * k,
                children: [
                  Expanded(
                    child: Semantics(
                      label: inputLabel,
                      textField: true,
                      child: GestureDetector(
                        behavior: HitTestBehavior.opaque,
                        onTap: focusNode.requestFocus,
                        child: TapFieldFrame(
                          focused: focusNode.hasFocus,
                          height: touch ? 38 : 32 * k,
                          padding: EdgeInsets.symmetric(horizontal: 10 * k),
                          child: CupertinoTextField(
                            cursorOpacityAnimates: cursorOpacityAnimatesOf(context),
                            controller: controller,
                            focusNode: focusNode,
                            decoration: null,
                            padding: EdgeInsets.zero,
                            style: TapText.mono(11.6071, height: 17.4107, color: c.fg),
                            placeholder: placeholder,
                            placeholderStyle: TapText.sans(11.6071, height: 17.4107, color: c.mutedFg),
                            cursorColor: c.brand,
                            autocorrect: false,
                            enableSuggestions: platformEnableSuggestions(),
                            textInputAction: TextInputAction.done,
                            onSubmitted: (_) => onAdd(),
                          ),
                        ),
                      ),
                    ),
                  ),
                  Semantics(
                    container: true,
                    button: true,
                    label: addButtonLabel,
                    onTap: onAdd,
                    excludeSemantics: true,
                    child: TapButton(label: '添加', icon: TapIcon.plus, iconSize: 13 * k, small: true, onPressed: onAdd),
                  ),
                ],
              ),
            ],
          ),
        ),
      ],
    );
  }
}

class _TogglePathChip extends StatefulWidget {
  const _TogglePathChip({
    required this.path,
    required this.semanticsLabel,
    required this.selected,
    required this.onTap,
  });

  final String path;
  final String semanticsLabel;
  final bool selected;
  final VoidCallback onTap;

  @override
  State<_TogglePathChip> createState() => _TogglePathChipState();
}

class _TogglePathChipState extends State<_TogglePathChip> {
  var _hover = false;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final touch = UiScale.touchOf(context);
    final chosen = widget.selected;
    return FocusTap(
      onTap: widget.onTap,
      radius: TapSizes.radiusPill,
      unit: k,
      child: Semantics(
        container: true,
        button: true,
        selected: chosen,
        checked: chosen,
        label: widget.semanticsLabel,
        onTap: widget.onTap,
        excludeSemantics: true,
        child: MouseRegion(
          cursor: SystemMouseCursors.click,
          onEnter: (_) => setState(() => _hover = true),
          onExit: (_) => setState(() => _hover = false),
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: widget.onTap,
            child: Container(
              constraints: BoxConstraints(minHeight: touch ? 34 : 28 * k),
              padding: EdgeInsets.symmetric(horizontal: 10 * k, vertical: 4 * k),
              decoration: BoxDecoration(
                color: chosen ? c.brandSoft : (_hover && !touch ? c.muted : c.surface),
                border: Border.all(color: chosen ? mix(c.brand, 0.55, c.border) : c.border, width: k),
                borderRadius: BorderRadius.circular(TapSizes.radiusPill),
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                spacing: 5 * k,
                children: [
                  TapIconView(
                    chosen ? TapIcon.check : TapIcon.plus,
                    size: 13 * k,
                    stroke: chosen ? 2.2 : 1.9,
                    color: chosen ? c.brand : c.mutedFg,
                  ),
                  Text(
                    widget.path,
                    style: TapText.mono(
                      11.6071,
                      height: 17.4107,
                      weight: chosen ? FontWeight.w600 : FontWeight.w400,
                      color: chosen ? c.brand : c.fg,
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _CommandsSection extends StatelessWidget {
  const _CommandsSection({
    required this.commands,
    required this.controller,
    required this.focusNode,
    required this.onAdd,
    required this.onMove,
    required this.onRemove,
  });

  final List<String> commands;
  final TextEditingController controller;
  final FocusNode focusNode;
  final VoidCallback onAdd;
  final void Function(int index, int delta) onMove;
  final ValueChanged<int> onRemove;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final touch = UiScale.touchOf(context);
    final full = commands.length >= worktreeSetupMaxCommands;
    return SettingsSection(
      title: '初始化命令',
      note: '在新建 Worktree 目录内依次执行；来自仓库但尚未在本机确认的命令不会自动运行（最多 $worktreeSetupMaxCommands 条）。',
      children: [
        Padding(
          padding: EdgeInsets.all(setX * k),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            spacing: 8 * k,
            children: [
              if (commands.isEmpty)
                Text('尚未添加初始化命令。', style: TapText.sans(11.1429, height: 16.7143, color: c.mutedFg))
              else
                for (final (index, cmd) in commands.indexed)
                  Container(
                    padding: EdgeInsets.fromLTRB(10 * k, 6 * k, 6 * k, 6 * k),
                    decoration: BoxDecoration(
                      color: c.bg,
                      border: Border.all(color: c.border, width: k),
                      borderRadius: BorderRadius.circular(TapSizes.radiusSm * k),
                    ),
                    child: Row(
                      spacing: 6 * k,
                      children: [
                        Text('${index + 1}.', style: TapText.mono(10.6786, height: 16.0179, color: c.mutedFg)),
                        Expanded(
                          child: Text(cmd, style: TapText.mono(11.6071, height: 17.4107, color: c.fg)),
                        ),
                        if (commands.length > 1) ...[
                          InspIconButton(
                            icon: TapIcon.arrowUp,
                            label: '上移命令 $cmd',
                            small: true,
                            size: 13,
                            onTap: index == 0 ? null : () => onMove(index, -1),
                          ),
                          InspIconButton(
                            icon: TapIcon.arrowDown,
                            label: '下移命令 $cmd',
                            small: true,
                            size: 13,
                            onTap: index == commands.length - 1 ? null : () => onMove(index, 1),
                          ),
                        ],
                        InspIconButton(
                          icon: TapIcon.x,
                          label: '移除命令 $cmd',
                          small: true,
                          size: 14,
                          onTap: () => onRemove(index),
                        ),
                      ],
                    ),
                  ),
              if (!full)
                Row(
                  spacing: 8 * k,
                  children: [
                    Expanded(
                      child: Semantics(
                        label: '新增初始化命令',
                        textField: true,
                        child: GestureDetector(
                          behavior: HitTestBehavior.opaque,
                          onTap: focusNode.requestFocus,
                          child: TapFieldFrame(
                            focused: focusNode.hasFocus,
                            height: touch ? 38 : 32 * k,
                            padding: EdgeInsets.symmetric(horizontal: 10 * k),
                            child: CupertinoTextField(
                              cursorOpacityAnimates: cursorOpacityAnimatesOf(context),
                              controller: controller,
                              focusNode: focusNode,
                              decoration: null,
                              padding: EdgeInsets.zero,
                              style: TapText.mono(11.6071, height: 17.4107, color: c.fg),
                              placeholder: '单行命令，例如 npm run prepare',
                              placeholderStyle: TapText.sans(11.6071, height: 17.4107, color: c.mutedFg),
                              cursorColor: c.brand,
                              autocorrect: false,
                              enableSuggestions: platformEnableSuggestions(),
                              textInputAction: TextInputAction.done,
                              onSubmitted: (_) => onAdd(),
                            ),
                          ),
                        ),
                      ),
                    ),
                    Semantics(
                      container: true,
                      button: true,
                      label: '添加初始化命令',
                      onTap: onAdd,
                      excludeSemantics: true,
                      child: TapButton(
                        label: '添加命令',
                        icon: TapIcon.plus,
                        iconSize: 13 * k,
                        small: true,
                        onPressed: onAdd,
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
}

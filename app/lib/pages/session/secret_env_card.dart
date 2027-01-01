// 私密寫入 `.env` 卡片（第一步：由使用者從輸入卡「+」選單主動打開）。
// 設計規範：
// - 包裹 [ThemeProtected]，電腦與手機統一採用冷灰藍色調（不與審批卡琥珀色混色）。
// - 僅顯示一次邊界說明：「内容不进入对话与 AI。写入后，项目内的程序与 AI 仍可读取该文件。」
// - 密鑰欄位使用 [SecretController] 與 [SecretEye]（不用 `obscureText: true`，避免觸發瀏覽器與系統密碼自動保存），
//   並關閉自動校正、輸入建議、自動填充與輸入法個人化學習。
// - 私密值僅留在本元件記憶體，絕不寫入 DraftStore、偏好或本地儲存；保存、取消、切換會話或卸載時立即清空；
//   App 暫退背景（例如切換至密碼管理器複製金鑰）時保留記憶體中的輸入並自動重新遮蔽。
import 'dart:async';

import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/gestures.dart' show MultitouchDragStrategy, PointerDeviceKind;
import 'package:flutter/services.dart';

import '../../api/api.dart';
import '../../logic/control_reclaim.dart' show isHttpInputControlDenied;
import '../../logic/secret_env.dart';
import '../../theme/theme.dart';
import '../../ui/controls.dart';
import '../../ui/cursor_blink.dart';
import '../../ui/drop_menu.dart';
import '../../ui/form.dart' show cssPx;
import '../../ui/icon.dart';
import '../../ui/key_focus.dart';
import '../../ui/secret_eye.dart';
import '../../ui/theme_part.dart';
import '../../ui/ui_scale.dart';

class SecretEnvCard extends StatefulWidget {
  const SecretEnvCard({
    super.key,
    required this.api,
    required this.sessionId,
    required this.online,
    required this.page,
    this.ownerKey,
    this.isWebOverride,
    this.webUriOverride,
    required this.onSaved,
    required this.onCancel,
    required this.onControlDenied,
  });

  final Api api;
  final String sessionId;
  final bool online;
  final String page;
  final String? ownerKey;
  final bool? isWebOverride;
  final Uri? webUriOverride;
  final ValueChanged<SecretEnvSaved> onSaved;
  final VoidCallback onCancel;
  final ValueChanged<ApiError> onControlDenied;

  @override
  State<SecretEnvCard> createState() => _SecretEnvCardState();
}

class _SecretEnvCardState extends State<SecretEnvCard> with WidgetsBindingObserver {
  final _nameController = TextEditingController();
  final _nameFocus = FocusNode(debugLabel: 'secret-env-name');
  final _valueController = _SecretValueController()..masked = true;
  final _valueFocus = FocusNode(debugLabel: 'secret-env-value');

  var _shown = false;
  var _loading = true;
  SecretEnvInspection? _inspection;
  String? _loadError;
  var _selectedFile = '.env';
  var _addToGitignore = false;
  var _saving = false;
  String? _submitError;
  var _loadGen = 0;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _nameFocus.addListener(_onFocusChanged);
    _valueFocus.addListener(_onFocusChanged);
    unawaited(_loadInspection());
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || UiScale.touchOf(context)) return;
      final transport = _transportCheck;
      if (transport.allowed) {
        _nameFocus.requestFocus();
      }
    });
  }

  void _onFocusChanged() {
    if (mounted) setState(() {});
  }

  @override
  void didUpdateWidget(SecretEnvCard oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.sessionId != widget.sessionId || oldWidget.api.address != widget.api.address) {
      _wipeSecretMemory();
      _selectedFile = '.env';
      _addToGitignore = false;
      _submitError = null;
      unawaited(_loadInspection());
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // 切換到密碼管理器或系統背景時：保留記憶體中的輸入值不寫磁碟，但立即重新遮蔽避免多工縮圖外洩明文。
    if (state == AppLifecycleState.inactive || state == AppLifecycleState.hidden || state == AppLifecycleState.paused) {
      if (_shown) {
        _shown = false;
        _valueController.masked = true;
        if (mounted) setState(() {});
      }
    }
  }

  void _wipeSecretMemory() {
    _shown = false;
    _valueController
      ..masked = true
      ..clear();
    _nameController.clear();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _nameFocus.removeListener(_onFocusChanged);
    _valueFocus.removeListener(_onFocusChanged);
    _wipeSecretMemory();
    _nameController.dispose();
    _nameFocus.dispose();
    _valueController.dispose();
    _valueFocus.dispose();
    super.dispose();
  }

  ({bool allowed, String? reason}) get _transportCheck => checkSecretEnvTransport(
    address: widget.api.address,
    apiBase: widget.api.base,
    isWebOverride: widget.isWebOverride,
    webUriOverride: widget.webUriOverride,
  );

  Future<void> _loadInspection({bool silent = false}) async {
    final gen = ++_loadGen;
    if (!silent && mounted) {
      setState(() {
        _loading = true;
        _loadError = null;
      });
    }
    try {
      final json = await widget.api.get<Map<String, dynamic>>(
        '/sessions/${Uri.encodeComponent(widget.sessionId)}/secret-env',
      );
      if (!mounted || gen != _loadGen) return;
      final inspection = SecretEnvInspection.fromJson(json);
      var nextSelected = _selectedFile;
      if (inspection.fileNamed(nextSelected) == null) {
        final dotEnv = inspection.fileNamed('.env');
        if (dotEnv != null) {
          nextSelected = '.env';
        } else {
          final firstAvailable = inspection.files.where((f) => f.available).firstOrNull;
          nextSelected = firstAvailable?.name ?? (inspection.files.isNotEmpty ? inspection.files.first.name : '.env');
        }
      }
      setState(() {
        _inspection = inspection;
        _selectedFile = nextSelected;
        _loading = false;
        _loadError = null;
      });
    } on ApiError catch (error) {
      if (!mounted || gen != _loadGen) return;
      setState(() {
        _loading = false;
        _loadError = error.message;
      });
    } catch (_) {
      if (!mounted || gen != _loadGen) return;
      setState(() {
        _loading = false;
        _loadError = '读取环境文件状态失败';
      });
    }
  }

  void _handleCancel() {
    _wipeSecretMemory();
    widget.onCancel();
  }

  Future<void> _handleSave() async {
    if (_saving) return;
    final transport = _transportCheck;
    if (!transport.allowed || !widget.online || _loading || _loadError != null) return;
    final inspection = _inspection;
    if (inspection == null || !inspection.available) return;
    final fileOption = inspection.fileNamed(_selectedFile);
    if (fileOption != null && !fileOption.available) return;

    final keyName = normalizeSecretKeyInput(_nameController.text.trim());
    final keyError = validateSecretKeyName(keyName, duplicateKeys: fileOption?.duplicateKeys ?? const []);
    final valueError = validateSecretValueInput(_valueController.text);
    final needsGitignore = inspection.isGit && fileOption != null && !fileOption.ignored;
    if (keyError != null || valueError != null || (needsGitignore && !_addToGitignore)) {
      setState(() => _submitError = keyError ?? valueError);
      return;
    }

    final rawSecret = _valueController.text;
    final expectAction = (fileOption != null && fileOption.keys.contains(keyName)) ? 'replace' : 'add';
    setState(() {
      _saving = true;
      _submitError = null;
    });
    try {
      final response = await widget.api.post<Map<String, dynamic>>(
        '/sessions/${Uri.encodeComponent(widget.sessionId)}/secret-env',
        {
          'file': _selectedFile,
          'name': keyName,
          'value': rawSecret,
          'expect': expectAction,
          'addToGitignore': needsGitignore && _addToGitignore,
          'page': widget.page,
          if (widget.ownerKey != null) 'ownerKey': widget.ownerKey,
        },
      );
      if (!mounted) return;
      final saved = SecretEnvSaved.fromJson(response);
      _wipeSecretMemory();
      widget.onSaved(saved);
    } on ApiError catch (error) {
      if (!mounted) return;
      if (isHttpInputControlDenied(error.status, error.code, error.message)) {
        widget.onControlDenied(error);
      } else if (error.status == 409 ||
          error.code == 'key_state_changed' ||
          error.code == 'gitignore_required' ||
          error.code == 'git_tracked' ||
          error.code == 'git_tracked_rejected' ||
          error.code == 'duplicate_key') {
        unawaited(_loadInspection(silent: true));
      }
      setState(() {
        _saving = false;
        _submitError = error.message;
      });
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _saving = false;
        _submitError = '保存失败，请稍后重试';
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    return ThemeProtected(
      child: Builder(
        builder: (context) {
          final theme = TapTheme.of(context);
          final c = theme.colors;
          final touch = UiScale.touchOf(context);
          final k = cssPx(context);

          // 電腦與手機統一採用冷灰藍色調，與琥珀色審批卡區隔。
          final cardBg = mix(c.termBlue, theme.dark ? 0.06 : 0.03, c.panelBg);
          final cardBorder = mix(c.termBlue, theme.dark ? 0.34 : 0.28, c.border);
          final headerBg = mix(c.termBlue, theme.dark ? 0.12 : 0.07, c.panelBg);
          final headerDivider = mix(c.termBlue, theme.dark ? 0.22 : 0.18, c.border);
          final steelAccent = mix(c.termBlue, theme.dark ? 0.78 : 0.72, c.fg2);

          final transport = _transportCheck;
          final inspection = _inspection;
          final files = inspection?.files ?? const <SecretEnvFileOption>[];
          final selectedOption =
              inspection?.fileNamed(_selectedFile) ??
              SecretEnvFileOption(
                name: _selectedFile,
                exists: false,
                keys: const [],
                duplicateKeys: const [],
                ignored: true,
                available: inspection?.available ?? false,
                reason: inspection?.reason,
              );

          final trimmedName = normalizeSecretKeyInput(_nameController.text.trim());
          final liveKeyError = trimmedName.isEmpty
              ? null
              : validateSecretKeyName(trimmedName, duplicateKeys: selectedOption.duplicateKeys);
          final rawValue = _valueController.text;
          final liveValueError = rawValue.isEmpty ? null : validateSecretValueInput(rawValue);

          final isReplacing =
              trimmedName.isNotEmpty &&
              liveKeyError == null &&
              selectedOption.available &&
              selectedOption.keys.contains(trimmedName);
          final isAdding =
              trimmedName.isNotEmpty &&
              liveKeyError == null &&
              selectedOption.available &&
              !selectedOption.keys.contains(trimmedName);

          final needsGitignore =
              inspection != null &&
              inspection.available &&
              inspection.isGit &&
              selectedOption.available &&
              !selectedOption.ignored;
          final showOthersReadableNotice = !_loading && selectedOption.othersReadable;

          final String? blockingBanner;
          if (!transport.allowed) {
            blockingBanner = transport.reason;
          } else if (!widget.online) {
            blockingBanner = '当前未连接，连接恢复后才可保存。';
          } else if (_loadError != null) {
            blockingBanner = _loadError;
          } else if (inspection != null && !inspection.available) {
            blockingBanner = inspection.reason ?? '当前项目暂不支持写入 .env 文件。';
          } else if (!_loading && !selectedOption.available) {
            blockingBanner = selectedOption.reason ?? '所选环境文件暂不可写入。';
          } else {
            blockingBanner = null;
          }

          final inlineError = _submitError ?? liveKeyError ?? liveValueError;

          final canSave =
              !_saving &&
              !_loading &&
              blockingBanner == null &&
              trimmedName.isNotEmpty &&
              liveKeyError == null &&
              rawValue.trim().isNotEmpty &&
              liveValueError == null &&
              (!needsGitignore || _addToGitignore);

          final radius = TapSizes.radiusLg * k;
          final innerR = (TapSizes.radiusLg - 1) * k;

          return CallbackShortcuts(
            bindings: {const SingleActivator(LogicalKeyboardKey.escape): _handleCancel},
            child: Semantics(
              container: true,
              explicitChildNodes: true,
              label: '私密写入 .env 卡片',
              child: Container(
                margin: EdgeInsets.only(bottom: (touch ? 6 : 8) * k),
                decoration: BoxDecoration(
                  color: cardBg,
                  borderRadius: BorderRadius.circular(radius),
                  border: Border.all(color: cardBorder, width: k),
                ),
                child: ClipRRect(
                  borderRadius: BorderRadius.circular(innerR > 0 ? innerR : radius),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      // 頂部標題與單次邊界說明列
                      Container(
                        padding: EdgeInsets.fromLTRB(12 * k, 9 * k, 12 * k, 8 * k),
                        decoration: BoxDecoration(
                          color: headerBg,
                          border: Border(
                            bottom: BorderSide(color: headerDivider, width: k),
                          ),
                        ),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          spacing: 3 * k,
                          children: [
                            Row(
                              spacing: 7 * k,
                              children: [
                                TapIconView(TapIcon.keyRound, size: 15 * k, color: steelAccent),
                                Expanded(
                                  child: Text(
                                    '私密写入 .env',
                                    style: TapText.sans(12.5357, height: 18.0, weight: FontWeight.w600, color: c.fg),
                                  ),
                                ),
                                if (_loading)
                                  Spinner(size: 13 * k, color: c.mutedFg)
                                else if (isReplacing)
                                  _StatusBadge(
                                    label: '覆写已有键',
                                    fg: c.warning,
                                    bg: mix(c.warning, theme.dark ? 0.18 : 0.12, c.panelBg),
                                    border: mix(c.warning, 0.30, c.border),
                                  )
                                else if (isAdding)
                                  _StatusBadge(
                                    label: '新增键',
                                    fg: steelAccent,
                                    bg: mix(c.termBlue, theme.dark ? 0.18 : 0.10, c.panelBg),
                                    border: mix(c.termBlue, 0.28, c.border),
                                  ),
                              ],
                            ),
                            Text(secretEnvBoundaryNotice, style: TapText.sans(11.1429, height: 16.5, color: c.mutedFg)),
                          ],
                        ),
                      ),
                      // 表單主體
                      Padding(
                        padding: EdgeInsets.fromLTRB(12 * k, 10 * k, 12 * k, 10 * k),
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          spacing: 8 * k,
                          children: [
                            if (blockingBanner != null)
                              _BlockingBanner(
                                message: blockingBanner,
                                onRetry: _loadError != null ? () => unawaited(_loadInspection()) : null,
                              ),
                            // 檔案選擇與變數名稱（寬畫面並排，手機或窄畫面緊湊直排，確保軟鍵盤彈起時全卡可見）
                            LayoutBuilder(
                              builder: (context, box) {
                                final sideBySide = box.maxWidth >= 420 * k;
                                final filePicker = _buildFileSelector(
                                  context,
                                  files: files,
                                  selected: selectedOption,
                                  enabled: !_saving && !_loading && transport.allowed,
                                );
                                final nameField = _buildNameField(context, enabled: !_saving && transport.allowed);
                                if (sideBySide) {
                                  return Column(
                                    mainAxisSize: MainAxisSize.min,
                                    crossAxisAlignment: CrossAxisAlignment.stretch,
                                    spacing: 5 * k,
                                    children: [
                                      Row(
                                        crossAxisAlignment: CrossAxisAlignment.start,
                                        spacing: 10 * k,
                                        children: [
                                          SizedBox(width: 156 * k, child: filePicker),
                                          Expanded(child: nameField),
                                        ],
                                      ),
                                      if (showOthersReadableNotice) _buildOthersReadableNotice(context),
                                    ],
                                  );
                                }
                                return Column(
                                  mainAxisSize: MainAxisSize.min,
                                  crossAxisAlignment: CrossAxisAlignment.stretch,
                                  spacing: 8 * k,
                                  children: [
                                    Column(
                                      mainAxisSize: MainAxisSize.min,
                                      crossAxisAlignment: CrossAxisAlignment.stretch,
                                      spacing: 5 * k,
                                      children: [
                                        filePicker,
                                        if (showOthersReadableNotice) _buildOthersReadableNotice(context),
                                      ],
                                    ),
                                    nameField,
                                  ],
                                );
                              },
                            ),
                            if (needsGitignore)
                              _GitignorePromptBox(
                                fileName: selectedOption.name,
                                checked: _addToGitignore,
                                enabled: !_saving,
                                onChanged: (next) => setState(() {
                                  _addToGitignore = next;
                                  _submitError = null;
                                }),
                              ),
                            _buildValueField(context, enabled: !_saving && transport.allowed, canSave: canSave),
                            if (inlineError != null) FormError(inlineError),
                            Row(
                              mainAxisAlignment: MainAxisAlignment.end,
                              spacing: 8 * k,
                              children: [
                                TapButton(label: '取消', small: true, onPressed: _saving ? null : _handleCancel),
                                TapButton(
                                  label: '保存',
                                  primary: true,
                                  small: true,
                                  busy: _saving,
                                  onPressed: canSave ? () => unawaited(_handleSave()) : null,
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
            ),
          );
        },
      ),
    );
  }

  Widget _buildFileSelector(
    BuildContext context, {
    required List<SecretEnvFileOption> files,
    required SecretEnvFileOption selected,
    required bool enabled,
  }) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final boxHeight = 36 * k;
    final hasChoices = files.length > 1;

    Widget selectorBox({bool open = false, VoidCallback? onTap}) {
      final interactive = enabled && hasChoices && onTap != null;
      return FocusTap(
        onTap: interactive ? onTap : null,
        radius: TapSizes.radiusSm * k,
        unit: k,
        child: Semantics(
          button: hasChoices,
          enabled: interactive || !hasChoices,
          label: '写入文件 ${selected.name}',
          excludeSemantics: true,
          onTap: interactive ? onTap : null,
          child: MouseRegion(
            cursor: interactive ? SystemMouseCursors.click : SystemMouseCursors.basic,
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: interactive ? onTap : null,
              child: Container(
                height: boxHeight,
                padding: EdgeInsets.symmetric(horizontal: 10 * k),
                decoration: BoxDecoration(
                  color: c.bg,
                  borderRadius: BorderRadius.circular(TapSizes.radiusSm * k),
                  border: Border.all(color: open ? c.brand.withValues(alpha: 0.45) : c.border, width: k),
                ),
                child: Row(
                  spacing: 6 * k,
                  children: [
                    TapIconView(TapIcon.fileCode, size: 14 * k, color: c.mutedFg),
                    Expanded(
                      child: Text(
                        selected.name,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TapText.mono(12.5, height: 18.0, color: c.fg),
                      ),
                    ),
                    if (hasChoices) TapIconView(TapIcon.chevronDown, size: 14 * k, color: c.mutedFg),
                  ],
                ),
              ),
            ),
          ),
        ),
      );
    }

    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: 4 * k,
      children: [
        ExcludeSemantics(
          child: Text(
            '文件',
            style: TapText.sans(11.1429, height: 16.0, weight: FontWeight.w500, color: c.fg2),
          ),
        ),
        if (!hasChoices)
          selectorBox()
        else
          DropMenu(
            up: true,
            anchor: (open, toggle) => selectorBox(open: open, onTap: toggle),
            builder: (context, levels) => Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                for (final item in files)
                  DropItem(
                    icon: item.name == selected.name ? TapIcon.check : TapIcon.fileCode,
                    label: item.name,
                    hint: !item.available
                        ? (item.reason ?? '不可用')
                        : (!item.exists ? '新建' : (item.keys.isEmpty ? '空文件' : '已有 ${item.keys.length} 项')),
                    onTap: () => levels.choose(() {
                      if (_selectedFile == item.name) return;
                      setState(() {
                        _selectedFile = item.name;
                        _addToGitignore = false;
                        _submitError = null;
                      });
                    }),
                  ),
              ],
            ),
          ),
      ],
    );
  }

  Widget _buildNameField(BuildContext context, {required bool enabled}) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final focused = _nameFocus.hasFocus;
    const size = 12.5;
    const line = 18.5;
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: 4 * k,
      children: [
        ExcludeSemantics(
          child: Text(
            '名称',
            style: TapText.sans(11.1429, height: 16.0, weight: FontWeight.w500, color: c.fg2),
          ),
        ),
        GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: enabled ? _nameFocus.requestFocus : null,
          child: AnimatedContainer(
            duration: TapMotion.fast,
            height: 36 * k,
            padding: EdgeInsets.symmetric(horizontal: 10 * k),
            alignment: Alignment.centerLeft,
            decoration: BoxDecoration(
              color: enabled ? c.bg : c.muted,
              borderRadius: BorderRadius.circular(TapSizes.radiusSm * k),
              border: Border.all(color: focused ? c.brand.withValues(alpha: 0.45) : c.border, width: k),
              boxShadow: [if (focused) BoxShadow(color: c.brand.withValues(alpha: 0.12), spreadRadius: 2.5 * k)],
            ),
            child: Semantics(
              label: '变量名称',
              textField: true,
              child: CupertinoTextField(
                cursorOpacityAnimates: cursorOpacityAnimatesOf(context),
                controller: _nameController,
                focusNode: _nameFocus,
                enabled: enabled,
                decoration: null,
                padding: EdgeInsets.zero,
                style: TapText.mono(size, height: line, color: c.fg),
                placeholder: 'OPENAI_API_KEY',
                placeholderStyle: TapText.mono(size, height: line, color: c.mutedFg),
                cursorColor: c.brand,
                keyboardType: TextInputType.text,
                textInputAction: TextInputAction.next,
                textCapitalization: TextCapitalization.characters,
                maxLines: 1,
                autocorrect: false,
                enableSuggestions: false,
                enableIMEPersonalizedLearning: false,
                smartDashesType: SmartDashesType.disabled,
                smartQuotesType: SmartQuotesType.disabled,
                autofillHints: null,
                inputFormatters: [LengthLimitingTextInputFormatter(128), const SecretKeyUpperCaseFormatter()],
                onChanged: (_) => setState(() => _submitError = null),
                onSubmitted: (_) => _valueFocus.requestFocus(),
              ),
            ),
          ),
        ),
      ],
    );
  }

  Widget _buildOthersReadableNotice(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    return Text(secretEnvOthersReadableNotice, style: TapText.sans(11.1429, height: 16.0, color: c.warning));
  }

  KeyEventResult _handleValueEnterKey(FocusNode node, KeyEvent event, {required bool canSave}) {
    final key = event.logicalKey;
    if (key != LogicalKeyboardKey.enter && key != LogicalKeyboardKey.numpadEnter) {
      return KeyEventResult.ignored;
    }
    if (_valueController.value.composing.isValid) {
      return KeyEventResult.ignored;
    }
    if (event is KeyDownEvent && canSave) {
      unawaited(_handleSave());
    }
    return KeyEventResult.handled;
  }

  Widget _buildValueContextMenu(BuildContext context, EditableTextState state) {
    if (_shown) {
      return CupertinoAdaptiveTextSelectionToolbar.editableText(editableTextState: state);
    }
    final items = [
      for (final item in state.contextMenuButtonItems)
        if (item.type != ContextMenuButtonType.copy &&
            item.type != ContextMenuButtonType.cut &&
            item.type != ContextMenuButtonType.share)
          item,
    ];
    return CupertinoAdaptiveTextSelectionToolbar.buttonItems(anchors: state.contextMenuAnchors, buttonItems: items);
  }

  Widget _buildValueField(BuildContext context, {required bool enabled, required bool canSave}) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final focused = _valueFocus.hasFocus;
    final isWeb = widget.isWebOverride ?? kIsWeb;
    const size = 12.5;
    const line = 18.5;

    final fieldCore = Focus(
      canRequestFocus: false,
      skipTraversal: true,
      onKeyEvent: (node, event) => _handleValueEnterKey(node, event, canSave: canSave),
      child: Actions(
        actions: {
          // 遮蔽時攔截複製與剪下（CopySelectionTextIntent 同時涵蓋 Copy 與 Cut），貼上維持原狀。
          if (!_shown) CopySelectionTextIntent: CallbackAction<CopySelectionTextIntent>(onInvoke: (_) => null),
        },
        child: ScrollConfiguration(
          behavior: const _NoScrollbarBehavior(),
          child: CupertinoTextField(
            cursorOpacityAnimates: cursorOpacityAnimatesOf(context),
            controller: _valueController,
            focusNode: _valueFocus,
            enabled: enabled,
            obscureText: false,
            decoration: null,
            padding: EdgeInsets.symmetric(vertical: 6.5 * k),
            style: TapText.mono(size, height: line, color: c.fg),
            placeholder: '粘贴或输入密钥内容',
            placeholderStyle: TapText.sans(size, height: line, color: c.mutedFg, letterSpacing: noSpacing),
            cursorColor: c.brand,
            // 使用 multiline + minLines: 1 + maxLines: 2：一行時高度維持 36*k，長金鑰自動長高至兩行，
            // 超過兩行在框內捲動且由 _NoScrollbarBehavior 隱藏捲軸；同時保留貼入換行以觸發拒絕提示，Enter 攔截為保存。
            keyboardType: TextInputType.multiline,
            textInputAction: TextInputAction.done,
            minLines: 1,
            maxLines: 2,
            autocorrect: false,
            enableSuggestions: false,
            enableIMEPersonalizedLearning: false,
            smartDashesType: SmartDashesType.disabled,
            smartQuotesType: SmartQuotesType.disabled,
            autofillHints: null,
            contextMenuBuilder: _buildValueContextMenu,
            onChanged: (_) => setState(() => _submitError = null),
            onSubmitted: (_) {
              if (canSave) unawaited(_handleSave());
            },
          ),
        ),
      ),
    );

    final Widget accessibleField;
    if (!_shown && !isWeb) {
      // 原生 App 遮蔽狀態下排除內層 EditableText 的明文語意節點，讀屏僅見圓點與 obscured 標記，絕不念出原文；
      // 網頁版保留 DOM textarea 語意宿主以免卸載輸入框或觸發瀏覽器儲存密碼。
      final hasText = _valueController.text.isNotEmpty;
      accessibleField = Semantics(
        container: true,
        textField: true,
        obscured: true,
        enabled: enabled,
        focused: focused,
        label: '密钥内容',
        value: hasText ? ('•' * _valueController.text.length.clamp(1, 16)) : '',
        hint: hasText ? null : '粘贴或输入密钥内容',
        excludeSemantics: true,
        onTap: enabled ? _valueFocus.requestFocus : null,
        child: fieldCore,
      );
    } else {
      accessibleField = Semantics(label: '密钥内容', textField: true, child: fieldCore);
    }

    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: 4 * k,
      children: [
        ExcludeSemantics(
          child: Text(
            '内容',
            style: TapText.sans(11.1429, height: 16.0, weight: FontWeight.w500, color: c.fg2),
          ),
        ),
        GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: enabled ? _valueFocus.requestFocus : null,
          child: AnimatedContainer(
            key: const ValueKey('secret-env-value-box'),
            duration: TapMotion.fast,
            constraints: BoxConstraints(minHeight: 36 * k),
            padding: EdgeInsets.fromLTRB(10 * k, 0, 4 * k, 0),
            decoration: BoxDecoration(
              color: enabled ? c.bg : c.muted,
              borderRadius: BorderRadius.circular(TapSizes.radiusSm * k),
              border: Border.all(color: focused ? c.brand.withValues(alpha: 0.45) : c.border, width: k),
              boxShadow: [if (focused) BoxShadow(color: c.brand.withValues(alpha: 0.12), spreadRadius: 2.5 * k)],
            ),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.center,
              spacing: 6 * k,
              children: [
                Expanded(child: accessibleField),
                SecretEye(
                  shown: _shown,
                  onToggle: () => setState(() {
                    _shown = !_shown;
                    _valueController.masked = !_shown;
                  }),
                ),
              ],
            ),
          ),
        ),
      ],
    );
  }
}

/// 私密值輸入框不顯示捲軸：即使內層 `EditableText` 呼叫 `copyWith(scrollbars: true)` 亦維持無捲軸。
class _NoScrollbarBehavior extends ScrollBehavior {
  const _NoScrollbarBehavior();

  @override
  Widget buildScrollbar(BuildContext context, Widget child, ScrollableDetails details) => child;

  @override
  ScrollBehavior copyWith({
    bool? scrollbars,
    bool? overscroll,
    Set<PointerDeviceKind>? dragDevices,
    MultitouchDragStrategy? multitouchDragStrategy,
    Set<LogicalKeyboardKey>? pointerAxisModifiers,
    ScrollPhysics? physics,
    TargetPlatform? platform,
    ScrollViewKeyboardDismissBehavior? keyboardDismissBehavior,
  }) => super.copyWith(
    scrollbars: false,
    overscroll: false,
    dragDevices: dragDevices,
    multitouchDragStrategy: multitouchDragStrategy,
    pointerAxisModifiers: pointerAxisModifiers,
    physics: physics,
    platform: platform,
    keyboardDismissBehavior: keyboardDismissBehavior,
  );
}

/// 私密值輸入框控制器：遮蔽時畫成圓點；明文顯示時把貼入的換行畫成等長記號 `↵`，維持單行外觀並保留底層換行供校驗。
class _SecretValueController extends SecretController {
  @override
  TextSpan buildTextSpan({required BuildContext context, TextStyle? style, required bool withComposing}) {
    if (masked) {
      return TextSpan(style: style, text: '•' * text.length);
    }
    if (!text.contains('\n') && !text.contains('\r')) {
      return super.buildTextSpan(context: context, style: style, withComposing: withComposing);
    }
    return TextSpan(style: style, text: text.replaceAll('\r', '↵').replaceAll('\n', '↵'));
  }
}

class _StatusBadge extends StatelessWidget {
  const _StatusBadge({required this.label, required this.fg, required this.bg, required this.border});

  final String label;
  final Color fg;
  final Color bg;
  final Color border;

  @override
  Widget build(BuildContext context) {
    final k = cssPx(context);
    return Container(
      padding: EdgeInsets.symmetric(horizontal: 7 * k, vertical: 2 * k),
      decoration: BoxDecoration(
        color: bg,
        borderRadius: BorderRadius.circular(TapSizes.radiusPill),
        border: Border.all(color: border, width: k),
      ),
      child: Text(
        label,
        style: TapText.sans(10.6786, height: 15.0, weight: FontWeight.w600, color: fg),
      ),
    );
  }
}

class _BlockingBanner extends StatelessWidget {
  const _BlockingBanner({required this.message, this.onRetry});

  final String message;
  final VoidCallback? onRetry;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    return Semantics(
      liveRegion: true,
      child: Container(
        padding: EdgeInsets.symmetric(horizontal: 10 * k, vertical: 7 * k),
        decoration: BoxDecoration(
          color: c.destructive.withValues(alpha: 0.08),
          borderRadius: BorderRadius.circular(TapSizes.radiusSm * k),
          border: Border.all(color: c.destructive.withValues(alpha: 0.24), width: k),
        ),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.center,
          spacing: 8 * k,
          children: [
            TapIconView(TapIcon.triangleAlert, size: 14 * k, color: c.destructive),
            Expanded(
              child: Text(message, style: TapText.sans(11.6071, height: 17.5, color: c.destructive)),
            ),
            if (onRetry != null)
              TapTextButton(label: '重试', size: 11.6071, height: 26 * k, padding: 6 * k, onPressed: onRetry),
          ],
        ),
      ),
    );
  }
}

class _GitignorePromptBox extends StatelessWidget {
  const _GitignorePromptBox({
    required this.fileName,
    required this.checked,
    required this.enabled,
    required this.onChanged,
  });

  final String fileName;
  final bool checked;
  final bool enabled;
  final ValueChanged<bool> onChanged;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    return Container(
      padding: EdgeInsets.symmetric(horizontal: 10 * k, vertical: 8 * k),
      decoration: BoxDecoration(
        color: c.warningSoft,
        borderRadius: BorderRadius.circular(TapSizes.radiusSm * k),
        border: Border.all(color: mix(c.warning, 0.35, c.border), width: k),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: 5 * k,
        children: [
          Row(
            spacing: 6 * k,
            children: [
              TapIconView(TapIcon.triangleAlert, size: 13.5 * k, color: c.warning),
              Expanded(
                child: Text(
                  '$fileName 尚未被 Git 忽略，勾选后才可保存。',
                  style: TapText.sans(11.3, height: 16.5, weight: FontWeight.w500, color: c.fg),
                ),
              ),
            ],
          ),
          Opacity(
            opacity: enabled ? 1 : 0.5,
            child: IgnorePointer(
              ignoring: !enabled,
              child: CheckRow(value: checked, onChanged: onChanged, title: '同时将 $fileName 加入 .gitignore'),
            ),
          ),
        ],
      ),
    );
  }
}

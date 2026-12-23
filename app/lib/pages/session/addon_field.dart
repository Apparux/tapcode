// 送給 CLI 的小欄位（提問的「其他」回答、權限卡的「拒绝并说明」）：跟輸入卡一樣接上輸入卡的插件（語言轉換的「转为繁体」、
// 同步預覽、送出前自動轉換，見 lib/plugins/composer_addons.dart），寫在這裡的字跟輸入卡的一樣處理。對應 web/src/AddonField.tsx
// 與 styles.css 的 .addon-field、.addon-field-row：插件的工具鍵在輸入框右邊（間隔 6），預覽在下面，提示浮在上方（右緣往內 8、
// 底邊在上緣往上 8）。沒有插件時只有輸入框。送出前呼叫 [AddonFieldState.prepare] 拿到插件處理過的文字；傳回 null 表示不送
// （例如轉換器載入失敗），欄位裡的字照樣留著。
import 'dart:math' as math;

import 'package:flutter/widgets.dart';

import '../../api/api.dart';
import '../../plugins/composer_addons.dart';
import '../../ui/float_portal.dart';
import '../../ui/ui_scale.dart';
import 'approval.dart' show NoteField;

/// 建這個欄位上的插件（會話畫面給：照會話的 CLI、ID 與那台的接口）。
typedef FieldAddons = List<ComposerAddon> Function(TextEditingController controller, FocusNode focus);

/// 依伺服器接口與目標 CLI 建立小欄位的插件工廠（供團隊規則、新建團隊、添加成員、交接說明、反思追問等共用）。
FieldAddons fieldAddonsFor({
  required Api? api,
  required String agent,
  String? sessionId,
  List<ComposerPlugin>? plugins,
  ValueChanged<String>? onMissing,
}) =>
    (controller, focus) => [
      for (final plugin in plugins ?? composerPlugins)
        plugin(
          ComposerContext(
            agent: agent,
            controller: controller,
            focusNode: focus,
            sessionId: sessionId,
            api: api,
            onMissing: onMissing,
            field: true,
          ),
        ),
    ];

/// 送出或保存前執行欄位插件（例如語言轉換自動轉換）：
/// 若 [fieldKey] 對應的 [AddonField] 已掛載，直接复用其狀態（含預覽中挑選的寫法）；
/// 若尚未掛載（例如收起中的角色說明或預覽態的交接說明），則以 [addons] 暫時建一份並於完成後立即釋放。
Future<String?> prepareWithFieldAddons({
  required GlobalKey<AddonFieldState>? fieldKey,
  required FieldAddons? addons,
  required TextEditingController controller,
  required String text,
}) async {
  final state = fieldKey?.currentState;
  if (state != null) {
    return state.hasAddons ? state.prepare(text) : text;
  }
  if (addons == null || text.isEmpty) return text;
  final focus = FocusNode();
  final list = addons(controller, focus);
  try {
    return list.isEmpty ? text : await prepareSendWith(list, text);
  } finally {
    for (final addon in list) {
      addon.dispose();
    }
    focus.dispose();
  }
}

class AddonField extends StatefulWidget {
  const AddonField({
    super.key,
    required this.controller,
    required this.label,
    required this.placeholder,
    this.addons,
    this.addonKey,
    this.focusNode,
    this.minHeight = 60,
    this.autofocus = false,
    this.maxLength = 2000,
    this.onChanged,
    this.onSubmitted,
  });

  final TextEditingController controller;
  final String label;
  final String placeholder;

  /// 插件；沒給時只有輸入框。
  final FieldAddons? addons;

  /// 插件重建鍵（例如切換成員 CLI 時改為新的 `agent`，讓插件依新 CLI 重建自動轉換設定）。
  final Object? addonKey;

  /// 外部提供的焦點節點；未給時由本元件自行管理。
  final FocusNode? focusNode;
  final double minHeight;
  final bool autofocus;
  final int maxLength;
  final ValueChanged<String>? onChanged;
  final ValueChanged<String>? onSubmitted;

  @override
  State<AddonField> createState() => AddonFieldState();
}

class AddonFieldState extends State<AddonField> {
  FocusNode? _ownFocus;
  FocusNode get _focus => widget.focusNode ?? (_ownFocus ??= FocusNode());
  List<ComposerAddon> _addons = const [];
  final _notes = FloatPortalController();
  final _link = LayerLink();

  /// 送出前：依序交給各插件處理（語言轉換會回傳轉好的文字而不改寫欄位內容）；有一個不讓送就是 null。
  Future<String?> prepare(String text) => prepareSendWith(_addons, text);

  /// 有插件（沒有時不必等，直接送）。
  bool get hasAddons => _addons.isNotEmpty;

  void _mountAddons() {
    _addons = widget.addons?.call(widget.controller, _focus) ?? const [];
    for (final addon in _addons) {
      addon.addListener(_addonChanged);
    }
  }

  void _disposeAddons() {
    for (final addon in _addons) {
      addon
        ..removeListener(_addonChanged)
        ..dispose();
    }
    _addons = const [];
  }

  @override
  void initState() {
    super.initState();
    _mountAddons();
    if (_addons.isNotEmpty) WidgetsBinding.instance.addPostFrameCallback((_) => _syncNotes());
  }

  @override
  void didUpdateWidget(covariant AddonField oldWidget) {
    super.didUpdateWidget(oldWidget);
    final changed =
        oldWidget.controller != widget.controller ||
        oldWidget.focusNode != widget.focusNode ||
        oldWidget.addonKey != widget.addonKey ||
        (oldWidget.addons == null) != (widget.addons == null);
    if (changed) {
      _disposeAddons();
      _mountAddons();
      WidgetsBinding.instance.addPostFrameCallback((_) => _syncNotes());
    }
  }

  @override
  void dispose() {
    _disposeAddons();
    _ownFocus?.dispose();
    super.dispose();
  }

  void _addonChanged() {
    if (!mounted) return;
    setState(() {});
    WidgetsBinding.instance.addPostFrameCallback((_) => _syncNotes());
  }

  void _syncNotes() {
    if (!mounted) return;
    final show = _addons.any((addon) => addon.note(context) != null);
    if (show && !_notes.isShowing) {
      _notes.show();
    } else if (!show && _notes.isShowing) {
      _notes.hide();
    }
  }

  @override
  Widget build(BuildContext context) {
    final px = UiScale.touchOf(context) ? 1.0 : desktopPx;
    final field = NoteField(
      controller: widget.controller,
      focusNode: _focus,
      label: widget.label,
      placeholder: widget.placeholder,
      minHeight: widget.minHeight,
      autofocus: widget.autofocus,
      maxLength: widget.maxLength,
      onChanged: widget.onChanged,
      onSubmitted: widget.onSubmitted,
    );
    if (_addons.isEmpty) return field;
    final actions = [for (final addon in _addons) ?addon.action(context)];
    return LayoutBuilder(
      builder: (context, box) => FloatPortal(
        controller: _notes,
        overlayChildBuilder: (context) => _noteLayer(context, box.maxWidth, px),
        child: CompositedTransformTarget(
          link: _link,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  Expanded(child: field),
                  for (final action in actions) ...[SizedBox(width: 6 * px), action],
                ],
              ),
              for (final addon in _addons) ?addon.preview(context),
            ],
          ),
        ),
      ),
    );
  }

  /// 插件的提示（`.zhtw-note-anchor`）：右緣往內 8、底邊在欄位上緣往上 8，最寬到欄位寬減 16。
  Widget _noteLayer(BuildContext context, double width, double px) {
    final notes = [for (final addon in _addons) ?addon.note(context)];
    if (notes.isEmpty) return const SizedBox.shrink();
    return CompositedTransformFollower(
      link: _link,
      targetAnchor: Alignment.topRight,
      followerAnchor: Alignment.bottomRight,
      offset: Offset(-8 * px, -8 * px),
      child: Align(
        alignment: Alignment.bottomRight,
        child: TextFieldTapRegion(
          child: ConstrainedBox(
            constraints: BoxConstraints(maxWidth: math.max(0.0, width - 16 * px)),
            child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.end, children: notes),
          ),
        ),
      ),
    );
  }
}

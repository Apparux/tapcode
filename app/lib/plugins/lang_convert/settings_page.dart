// 語言轉換插件的設定頁（plugins/default/lang-convert/src/ZhTwSettings.tsx 與 main.ts 的 registerPage；樣式照 zhtw.css）：
// 轉換方向（來源與目標）、Claude Code、Codex 各自「发送前自动转换」的預設值、寫法、同步預覽與個人詞庫（寫法與個人詞庫只在
// 簡體轉臺灣用語）。設定 → 插件 → 语言转换，畫在插件頁底下。
// - 改了就存（[LangConvertScope]）：選的、切的、加減一個詞馬上存，存好可撤銷、失敗可重試，狀態寫在頁頭；保存時讀
//   伺服器上現在的那一份、換掉改過的幾項再整份送上去（plugin-data/lang-convert/settings.json），其他裝置與這台的輸入卡
//   照事件連線重讀。
// - 數字照網頁端手機版量的（app/tool/spec/measure.mjs 的 settings 情境，`SECTION=插件 CLICK=语言转换`）。
// App 的輸入卡只會簡體轉臺灣用語（其他方向的 OpenCC 引擎還沒有 Dart 版）：方向選了別的照樣存，輸入卡上不出現轉換。
import 'dart:async';
import 'dart:math' as math;

import 'package:cupertino_ui/cupertino_ui.dart';

import '../../logic/agent_kinds.dart' show agentNameOf;
import '../../logic/settings_nav.dart';
import '../../pages/session/inspector_parts.dart' show InspIconButton;
import '../../pages/settings/parts.dart';
import '../../pages/settings/settings.dart';
import '../../state/auto_save.dart';
import '../../state/plugins.dart';
import '../../theme/theme.dart';
import '../../ui/agent_pages.dart' show SaveStatus;
import '../../ui/context_menu.dart';
import '../../ui/controls.dart';
import '../../ui/cursor_blink.dart';
import '../../ui/form.dart' show cssPx;
import '../../ui/icon.dart';
import '../../ui/key_focus.dart';
import '../../platform/text_input.dart';
import 'settings.dart';

/// 設定搜尋用的名稱、關鍵字與設定項（main.ts 的 registerPage）。
const langConvertPageMeta = PluginPageMeta(
  title: '语言转换',
  keywords: 'zhtw traditional chinese fanti 繁體 繁体 简体 语言 转换',
  items: [
    SettingItem('zhtw-pair', '转换语言', '源语言 目标语言 简体 繁体 台湾 香港 日文 language'),
    SettingItem('zhtw-auto', '发送前自动转换', 'claude codex auto 自动 繁体'),
    SettingItem('zhtw-style', '繁体写法', 'style 日常 正式 台 臺'),
    SettingItem('zhtw-preview', '同步预览', 'preview 预览 繁体'),
    SettingItem('zhtw-dict', '个人词库', 'dictionary personal 词库 词'),
  ],
);

const _plugin = 'lang-convert';

/// 設定開著時語言轉換的那一份（伺服器上的設定與保存狀態；跟著設定一起收掉）。
LangConvertScope langConvertScopeOf(SettingsController controller) =>
    controller.extras.putIfAbsent('plugin:$_plugin', () => LangConvertScope(controller: controller))
        as LangConvertScope;

/// 伺服器上的設定：改了就存，存好可撤銷、失敗可重試（[saver]）。
class LangConvertScope extends ChangeNotifier {
  LangConvertScope({required this.controller});

  final SettingsController controller;

  PluginStore get _store => pluginStoreOf(controller.localApi);

  /// 伺服器上保存的；還沒讀到是 null。
  ZhSettingValues? saved;

  /// 讀不到的原因。
  String? error;

  /// 頁面上最新改的那一份（正在送上去或送不上去時頁面照它顯示）。
  ZhSettingValues? _shown;

  /// 改了就存：正在存時記下最新的一份，存完再存；撤銷時換回存之前的那一份。
  late final saver = ValueSaver<ZhSettingValues>(const ZhSettingValues(), _write, onRestore: _restore);

  var _loading = false;
  var _disposed = false;

  /// 讀伺服器上的設定（第一次要時）；若插件清單尚未載入，先等清單載入以正確判斷舊版後端的同步預覽預設值。
  void load() {
    if (saved != null || _loading) return;
    _loading = true;
    _load();
  }

  Future<void> _load() async {
    final store = _store;
    if (store.list == null) {
      await store.refresh();
    }
    try {
      final settings = await store.settings(_plugin);
      _loading = false;
      if (_disposed) return;
      saved = ZhSettingValues.fromServer(settings);
      saver.saved = saved!;
      error = null;
      _changed();
    } catch (failure) {
      _loading = false;
      if (_disposed) return;
      error = '$failure';
      _changed();
    }
  }

  /// 頁面上顯示的值。
  ZhSettingValues get value => _shown ?? saved ?? const ZhSettingValues();

  /// 摘要（main.ts 的 summary）；還沒讀到時是 null（先去讀）。
  List<String>? get summary {
    final current = saved;
    if (current == null) {
      load();
      return null;
    }
    return zhSettingsSummary(current, agentNameOf);
  }

  static List<ZhSetting> _changes(ZhSettingValues next, ZhSettingValues base) => [
    for (final setting in ZhSetting.values)
      if (!sameZhValue(next.of(setting), base.of(setting))) setting,
  ];

  /// 改一項，馬上存（跟現在的一樣就不存）。
  void stage(ZhSettingValues next) {
    if (_changes(next, value).isEmpty) return;
    _shown = next;
    _changed();
    unawaited(saver.save(next));
  }

  /// 讀伺服器上現在的那一份（含設定頁沒有的點選紀錄），只換掉跟上一次存進去的不一樣的幾項。
  Future<void> _write(ZhSettingValues next) async {
    final changed = _changes(next, saver.saved);
    if (changed.isEmpty) return;
    final store = _store;
    final server = await store.settings(_plugin);
    await store.saveSettings(_plugin, mergeZhSettings(server, next, changed));
    if (_disposed) return;
    saved = next;
    // 這台的輸入卡馬上照新的設定（其他裝置等事件連線）。
    store.remoteChanged();
    _changed();
  }

  void _restore(ZhSettingValues before) {
    _shown = before;
    _changed();
  }

  void _changed() {
    if (_disposed) return;
    notifyListeners();
    controller.note(() {});
  }

  @override
  void dispose() {
    _disposed = true;
    saver.dispose();
    super.dispose();
  }
}

/// 設定頁本身（ZhTwSettings.tsx）。
class LangConvertSettings extends StatefulWidget {
  const LangConvertSettings({super.key});

  @override
  State<LangConvertSettings> createState() => _LangConvertSettingsState();
}

class _LangConvertSettingsState extends State<LangConvertSettings> {
  late final LangConvertScope _scope = langConvertScopeOf(SettingsScope.read(context))..load();
  final _source = TextEditingController();
  final _target = TextEditingController();

  @override
  void initState() {
    super.initState();
    _scope.addListener(_rebuild);
    _source.addListener(_rebuild);
    _target.addListener(_rebuild);
  }

  void _rebuild() {
    if (mounted) setState(() {});
  }

  @override
  void dispose() {
    _scope.removeListener(_rebuild);
    _source.dispose();
    _target.dispose();
    super.dispose();
  }

  bool get _ready => _source.text.trim().isNotEmpty && _target.text.trim().isNotEmpty;

  void _add(ZhSettingValues value) {
    if (!_ready) return;
    final source = _source.text.trim();
    final target = _target.text.trim();
    // 跟 Map 的 set 一樣：已經有的詞換掉寫法、位置不變，新的接在後面。
    final words = [...value.personal];
    final at = words.indexWhere((word) => word.$1 == source);
    if (at >= 0) {
      words[at] = (source, target);
    } else {
      words.add((source, target));
    }
    _scope.stage(value.copyWith(personal: words));
    _source.clear();
    _target.clear();
  }

  @override
  Widget build(BuildContext context) {
    final scope = _scope;
    if (scope.saved == null) {
      if (scope.error == null) return const SettingsLoading();
      return SettingsSections(children: [SettingsEmpty('读取失败：${scope.error}')]);
    }
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final value = scope.value;
    final pair = value.pair;
    final taiwan = isTaiwanPair(pair);
    final goal = zhVariant(pair.to);
    final hint = zhStyles.firstWhere((style) => style.$1 == value.style).$3;
    void stage(ZhSettingValues next) => _scope.stage(next);

    final sections = SettingsSections(
      children: [
        SettingsSection(
          title: '转换语言',
          note: taiwan ? '简体转台湾用语时还能选写法、在预览里点选换写法，并维护个人词库' : '写法选择与个人词库只用于“简体中文 → 繁体中文（台湾用语）”',
          children: [
            _VariantRow(
              label: '源语言',
              value: pair.from,
              other: pair.to,
              onChanged: (from) => stage(value.copyWith(pair: (from: from, to: pair.to))),
            ),
            _VariantRow(
              label: '目标语言',
              value: pair.to,
              other: pair.from,
              onChanged: (to) => stage(value.copyWith(pair: (from: pair.from, to: to))),
            ),
            _SwapRow(onTap: () => stage(value.copyWith(pair: (from: pair.to, to: pair.from)))),
          ],
        ),
        SettingsSection(
          title: '发送前自动转为${goal.short}',
          note: '每个新会话的初始值；在输入卡的转换选项里可以只改当前会话。终端（shell）会话从不自动转换',
          children: [
            SettingSwitch(
              title: agentNameOf('claude'),
              value: value.convertOnSend.claude,
              onChanged: (on) => stage(value.copyWith(convertOnSend: (claude: on, codex: value.convertOnSend.codex))),
            ),
            SettingSwitch(
              title: agentNameOf('codex'),
              value: value.convertOnSend.codex,
              onChanged: (on) => stage(value.copyWith(convertOnSend: (claude: value.convertOnSend.claude, codex: on))),
            ),
          ],
        ),
        SettingsSection(
          title: taiwan ? '写法与预览' : '预览',
          children: [
            if (taiwan)
              SettingRow(
                title: '繁体写法',
                note: '例：$hint',
                trailing: SettingsSeg<String>(
                  label: '繁体写法',
                  value: value.style,
                  options: [for (final (id, label, _) in zhStyles) (id, label)],
                  onChanged: (style) => stage(value.copyWith(style: style)),
                ),
              ),
            SettingSwitch(
              title: '同步预览',
              note: '在输入框下方一直显示转成${goal.short}的样子${taiwan ? '；点有下划线的词可以换写法' : ''}',
              value: value.preview,
              onChanged: (on) => stage(value.copyWith(preview: on)),
            ),
          ],
        ),
        if (taiwan)
          SettingsSection(
            title: '个人词库',
            note: '转为繁体时，这些词一律照你的写法，优先于内置的规则；保存在服务器上，手机和电脑共用',
            children: [
              // 新增的表單（`.zhtw-dict-form`）：原文、箭頭、寫成、「加入」。
              Padding(
                padding: EdgeInsets.symmetric(vertical: 10 * k, horizontal: setX * k),
                child: Row(
                  spacing: 6 * k,
                  children: [
                    Expanded(
                      child: _DictInput(label: '原文（简体）', controller: _source, onSubmitted: () => _add(value)),
                    ),
                    TapIconView(TapIcon.arrowRight, size: 14 * k, color: c.mutedFg),
                    Expanded(
                      child: _DictInput(label: '写成', controller: _target, onSubmitted: () => _add(value)),
                    ),
                    TapButton(label: '加入', small: true, onPressed: _ready ? () => _add(value) : null),
                  ],
                ),
              ),
              if (value.personal.isEmpty)
                const SettingsEmptyState(
                  '尚未添加词语',
                  hint: '在输入框下方的繁体预览中点击一个词并选择“以后都这样转”，或在上方直接添加。',
                  icon: TapIcon.aLargeSmall,
                )
              else
                _DictList(
                  words: value.personal,
                  onDelete: (source) => stage(
                    value.copyWith(
                      personal: [
                        for (final word in value.personal)
                          if (word.$1 != source) word,
                      ],
                    ),
                  ),
                ),
            ],
          ),
      ],
    );
    // 頁頭的保存狀態（電腦吸在路徑那一列右邊，手機吸在標題列下面；沒有頁頭時畫在最上面）。
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        SaveStatus(doc: scope.saver, gap: 12 * k),
        sections,
      ],
    );
  }
}

/// 一種寫法的下拉選單（`.zhtw-variant`，網頁端是 `<select>`）：寫著現在選的，點了在底下列出每一種；另一邊選了的那種
/// 不列出（網頁端是灰的、選不了）。寬度照最長的那一項，最多是列寬的 62%；33 高、左右 10（右邊另留箭頭）、圓角 8。
class _VariantRow extends StatelessWidget {
  const _VariantRow({required this.label, required this.value, required this.other, required this.onChanged});

  final String label;
  final String value;
  final String other;
  final ValueChanged<String> onChanged;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final style = TapText.sans(12.0714, height: 19, color: c.fg);
    var widest = 0.0;
    for (final variant in zhVariants) {
      final painter = TextPainter(
        text: TextSpan(text: variant.label, style: style),
        textDirection: TextDirection.ltr,
        maxLines: 1,
      )..layout();
      widest = math.max(widest, painter.width);
      painter.dispose();
    }
    return LayoutBuilder(
      builder: (context, constraints) {
        final inner = constraints.maxWidth - 2 * setX * k;
        final width = math.min(inner * 0.62, widest + (10 + 28 + 2) * k);
        return SettingRow(
          title: label,
          trailing: Builder(
            builder: (context) {
              void open() {
                final rect = overlayRect(context);
                showContextMenu(
                  context,
                  x: rect.left,
                  y: rect.bottom + 4,
                  flipY: rect.top - 4,
                  dropdown: true,
                  items: [
                    for (final variant in zhVariants)
                      if (variant.id != other)
                        MenuEntry(
                          id: variant.id,
                          label: variant.label,
                          icon: variant.id == value ? TapIcon.circleDot : TapIcon.circle,
                          run: () {
                            if (variant.id != value) onChanged(variant.id);
                          },
                        ),
                  ],
                );
              }

              return FocusTap(
                onTap: open,
                radius: TapSizes.radiusSm * k,
                unit: k,
                child: Semantics(
                  container: true,
                  button: true,
                  label: label,
                  value: zhVariant(value).label,
                  onTap: open,
                  excludeSemantics: true,
                  child: GestureDetector(
                    behavior: HitTestBehavior.opaque,
                    onTap: open,
                    child: Container(
                      width: width,
                      height: 33 * k,
                      padding: EdgeInsets.only(left: 10 * k, right: 8 * k),
                      decoration: BoxDecoration(
                        color: c.bg,
                        border: Border.all(color: c.border, width: k),
                        borderRadius: BorderRadius.circular(TapSizes.radiusSm * k),
                      ),
                      child: Row(
                        spacing: 4 * k,
                        children: [
                          Expanded(
                            child: Text(
                              zhVariant(value).label,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: style,
                            ),
                          ),
                          TapIconView(TapIcon.chevronDown, size: 16 * k, color: c.fg),
                        ],
                      ),
                    ),
                  ),
                ),
              );
            },
          ),
        );
      },
    );
  }
}

/// 「对调源语言与目标语言」（`.zhtw-swap`）：整列是按鈕，強調色的字，右邊一個左右箭頭。
class _SwapRow extends StatelessWidget {
  const _SwapRow({required this.onTap});

  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    return Semantics(
      container: true,
      button: true,
      label: '对调源语言与目标语言',
      excludeSemantics: true,
      onTap: onTap,
      child: DocPressable(
        onTap: onTap,
        child: Container(
          constraints: const BoxConstraints(minHeight: 48 * 13 / 14),
          padding: EdgeInsets.symmetric(vertical: 8 * k, horizontal: setX * k),
          child: Row(
            spacing: 16 * k,
            children: [
              Expanded(
                child: Text('对调源语言与目标语言', style: TapText.sans(13, height: 19.5, color: c.brand)),
              ),
              TapIconView(TapIcon.arrowLeftRight, size: 16 * k, color: c.brand),
            ],
          ),
        ),
      ),
    );
  }
}

/// 個人詞庫的輸入框（`.zhtw-dict-form input`）：34 高、左右 10、圓角 8，聚焦時邊框變主色、外面一圈淡的光暈。
class _DictInput extends StatefulWidget {
  const _DictInput({required this.label, required this.controller, required this.onSubmitted});

  final String label;
  final TextEditingController controller;
  final VoidCallback onSubmitted;

  @override
  State<_DictInput> createState() => _DictInputState();
}

class _DictInputState extends State<_DictInput> {
  final _focus = FocusNode();

  @override
  void initState() {
    super.initState();
    _focus.addListener(() => setState(() {}));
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
          height: 34 * k,
          padding: EdgeInsets.symmetric(horizontal: 10 * k),
          alignment: Alignment.centerLeft,
          decoration: BoxDecoration(
            color: c.bg,
            borderRadius: BorderRadius.circular(TapSizes.radiusSm * k),
            border: Border.all(color: focused ? c.brand.withValues(alpha: 0.45) : c.border, width: k),
            boxShadow: [if (focused) BoxShadow(color: c.brand.withValues(alpha: 0.12), spreadRadius: 3 * k)],
          ),
          child: CupertinoTextField(
            cursorOpacityAnimates: cursorOpacityAnimatesOf(context),
            controller: widget.controller,
            focusNode: _focus,
            decoration: null,
            padding: EdgeInsets.zero,
            style: TapText.sans(13, height: 19.5, color: c.fg),
            placeholder: widget.label,
            placeholderStyle: TapText.sans(13, height: 19.5, color: c.mutedFg),
            cursorColor: c.brand,
            autocorrect: false,
            enableSuggestions: platformEnableSuggestions(),
            textInputAction: TextInputAction.done,
            onSubmitted: (_) => widget.onSubmitted(),
          ),
        ),
      ),
    );
  }
}

/// 個人詞庫的清單（`.zhtw-dict`）：一個詞一列（灰的原文 → 寫法），右邊刪除；最多 15rem 高，再多就在裡面捲動。
class _DictList extends StatelessWidget {
  const _DictList({required this.words, required this.onDelete});

  final List<(String, String)> words;
  final ValueChanged<String> onDelete;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final style = TapText.sans(12.5357, height: 18.8, color: c.fg);
    final rows = [
      for (final (index, (source, text)) in words.indexed)
        Container(
          constraints: BoxConstraints(minHeight: 44 * k),
          padding: EdgeInsets.fromLTRB(setX * k, 2 * k, 6 * k, 2 * k),
          decoration: index == 0
              ? null
              : BoxDecoration(
                  border: Border(
                    top: BorderSide(color: c.border, width: k),
                  ),
                ),
          child: Row(
            spacing: 10 * k,
            children: [
              Expanded(
                child: Text.rich(
                  TextSpan(
                    children: [
                      TextSpan(
                        text: source,
                        style: style.copyWith(color: c.mutedFg),
                      ),
                      WidgetSpan(
                        alignment: PlaceholderAlignment.middle,
                        child: Padding(
                          padding: EdgeInsets.symmetric(horizontal: 8 * k),
                          child: TapIconView(TapIcon.arrowRight, size: 13 * k, color: c.mutedFg),
                        ),
                      ),
                      TextSpan(text: text),
                    ],
                  ),
                  style: style,
                ),
              ),
              // 宿主的 `.icon-button.is-small`、14 的垃圾桶；按著時 --muted 的底、--fg 的圖示（`.icon-button:active`），
              // 以前按著不變色。
              InspIconButton(
                icon: TapIcon.trash2,
                label: '删除“$source”',
                small: true,
                size: 14,
                width: 32,
                height: 32,
                onTap: () => onDelete(source),
              ),
            ],
          ),
        ),
    ];
    return ConstrainedBox(
      constraints: BoxConstraints(maxHeight: 15 * 13 * k),
      child: SingleChildScrollView(
        child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: rows),
      ),
    );
  }
}

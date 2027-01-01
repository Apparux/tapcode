// 等你卡片上的選項（退路）：CLI 在終端等你、執行內核沒有結構化成審批卡時，照外掛從同一份畫面讀出的選項（後端經該會話的
// 串流送來的 `screen` 訊息的 `choices`）列出問句、內容與選項按鈕。對話頁不顯示終端畫面。
//
// 按下選項時只送選項的索引（與要先輸入的文字），按鍵由執行內核照當下畫面重算後送出：指紋或代數不同、移動游標途中畫面變了
// 都不送，回「画面已变化，请重新选择」。送出之後到畫面變了（或 1.5 秒）之前選項先停用，不會把連按的第二下送進下一個
// 畫面。讀不出選項時寫「未能识别选项」，給「在终端中处理」（切到終端畫面）。這台沒有輸入權時選項先停用，給「切换到这台」。
import 'dart:async';

import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter/services.dart';

import '../../api/models.dart';
import '../../theme/color_mix.dart' show MixSpace;
import '../../theme/theme.dart';
import '../../ui/controls.dart';
import '../../ui/cursor_blink.dart';
import '../../ui/key_focus.dart';
import '../../ui/no_select_tap.dart';
import '../../ui/ui_scale.dart' show UiScale, desktopPx;
import 'approval.dart' show ApprovalActions, ApprovalDetail, ApprovalRule;

/// 按下卡片上的第 [choice] 個選項（[text] 是那個選項要先輸入的文字），帶著卡片上那一份畫面（指紋與代數）；成功是 null，
/// 失敗是原因（簡體中文）。
typedef ScreenChoiceSend = Future<String?> Function(ScreenWait screen, int choice, {String? text});

/// 文字欄最多幾個字：照 Unicode 字元算，跟後端 `approvals::SCREEN_TEXT_LIMIT` 一致。
const screenTextLimit = 2000;

/// 照 Unicode 字元（不是字形、不是 UTF-16 單位）限制長度：超過就保留原本的內容。
final _runeLimit = TextInputFormatter.withFunction(
  (oldValue, newValue) => newValue.text.runes.length > screenTextLimit ? oldValue : newValue,
);

/// 送出之後、新的畫面還沒到時，選項最多停用多久（後端同樣在終端還沒輸出前 1.5 秒內不收同一份畫面的第二次）。
const screenInputSettle = Duration(milliseconds: 1500);

/// 讀不出選項時卡片上的說明。
const screenUnreadable = '未能识别选项，请在终端中处理。';

const _text = 12.0714;
const _line = 1.55;

class ScreenChoicesPanel extends StatefulWidget {
  const ScreenChoicesPanel({
    super.key,
    required this.screen,
    required this.onChoose,
    required this.onTerminal,
    this.inputHere = true,
    this.onTakeInput,
  });

  final ScreenWait screen;
  final ScreenChoiceSend onChoose;

  /// 「在终端中处理」：切到終端畫面（只在讀不出選項時出現）。
  final VoidCallback onTerminal;

  /// 這台持有輸入權：沒有時選項與文字欄停用，[onTakeInput] 有給時後面接「切换到这台」。
  final bool inputHere;
  final VoidCallback? onTakeInput;

  @override
  State<ScreenChoicesPanel> createState() => _ScreenChoicesPanelState();
}

class _ScreenChoicesPanelState extends State<ScreenChoicesPanel> {
  /// 正在送的選項。
  int? _sending;

  /// 按了會一直允許的選項，等你在卡片上再確認一次（選項的索引）；畫面換了就收起。
  int? _confirming;

  /// 已經送出、還在等新畫面的那一份的指紋：畫面還是這一份時先不收下一個選項，換代不算（送出本身就會換代）。
  String? _spent;
  Timer? _settle;
  String? _error;
  final _input = TextEditingController();

  String _key(ScreenWait screen) => '${screen.fingerprint}#${screen.generation}';

  @override
  void didUpdateWidget(ScreenChoicesPanel oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (_key(oldWidget.screen) != _key(widget.screen)) {
      // 畫面換了：上一份的失敗原因收起；換成別的畫面時文字欄清空（說明輸入列已經不在）。
      if (oldWidget.screen.fingerprint != widget.screen.fingerprint) {
        _error = null;
        _confirming = null;
      }
      // 只換代、畫面沒變：終端還沒照上一次重畫，照舊停用到畫面變了或放行期過（後端在這段時間也不收第二次）。
      if (_spent != widget.screen.fingerprint) {
        _settle?.cancel();
        _spent = null;
      }
    }
  }

  @override
  void dispose() {
    _settle?.cancel();
    _input.dispose();
    super.dispose();
  }

  bool get _locked => !widget.inputHere || _sending != null || _spent == widget.screen.fingerprint;

  Future<void> _choose(int index, {String? text}) async {
    if (_locked) return;
    final screen = widget.screen;
    final sent = screen.fingerprint;
    setState(() {
      _sending = index;
      _error = null;
      _confirming = null;
    });
    final error = await widget.onChoose(screen, index, text: text);
    if (!mounted) return;
    setState(() {
      _sending = null;
      _error = error;
      if (error == null) {
        if (text != null) _input.clear();
        // 畫面還是送出的那一份（終端還沒照這一次重畫）：先停用，等畫面變了或放行期過。
        if (widget.screen.fingerprint == sent) {
          _spent = sent;
          _settle?.cancel();
          _settle = Timer(screenInputSettle, () {
            if (mounted && _spent == sent) setState(() => _spent = null);
          });
        }
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final px = UiScale.touchOf(context) ? 1.0 : desktopPx;
    final choices = widget.screen.choices;
    if (choices == null || choices.options.isEmpty) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: 8 * px,
        children: [
          const ApprovalRule(key: ValueKey('screen-unreadable'), text: screenUnreadable),
          ApprovalActions(buttons: const [], terminal: '在终端中处理', onTerminal: widget.onTerminal),
        ],
      );
    }
    final rows = [
      for (final (index, option) in choices.options.indexed)
        if (option.action == null) (index: index, option: option),
    ];
    final actions = [
      for (final (index, option) in choices.options.indexed)
        if (option.action != null) (index: index, option: option),
    ];
    final expand = actions.any((entry) => entry.option.action == 'expand');
    // 說明欄已有文字（在終端中打過）：送出的會與它拼在一起，改到終端處理。
    final typedElsewhere = (choices.typed ?? '').isNotEmpty;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: 8 * px,
      children: [
        if (choices.title.isNotEmpty)
          Text(
            choices.title,
            key: const ValueKey('screen-choice-title'),
            style: TapText.sans(_text, height: _text * _line, weight: FontWeight.w600, color: c.fg),
          ),
        if (choices.lines.isNotEmpty)
          // 不限高度：內容全部攤開，整張卡片隨對話頁捲動（對話頁從底部對齊，問句正上方的真實請求一打開就看得到）。
          ApprovalDetail(
            key: const ValueKey('screen-choice-detail'),
            kind: 'text',
            text: choices.lines.join('\n'),
            unbounded: true,
          ),
        // 執行內核沒有結構化成審批卡的命令面板（防偽退回、未錄製）：無法核對命令的完整內容。
        if (choices.warning == 'command')
          ApprovalRule(
            key: const ValueKey('screen-choice-warning'),
            text: expand ? '执行内核无法核对该请求的完整内容，请先点击「查看完整命令」核对。' : '执行内核无法核对该请求的完整内容，请核对上方的全部内容后再选择。',
            warning: true,
          ),
        if (typedElsewhere) ...[
          const ApprovalRule(key: ValueKey('screen-choice-typed'), text: '终端的说明栏中已有文字，请在终端中处理。'),
          ApprovalActions(buttons: const [], terminal: '在终端中处理', onTerminal: widget.onTerminal),
        ] else
          for (final (:index, :option) in rows)
            if (option.text)
              _WriteIn(
                key: ValueKey('screen-choice-write:$index'),
                label: option.label,
                controller: _input,
                enabled: widget.inputHere && _sending == null,
                busy: _sending == index,
                locked: _locked,
                onSend: (text) => _choose(index, text: text),
              )
            else
              _ChoiceRow(
                key: ValueKey('screen-choice:$index'),
                label: option.label,
                busy: _sending == index,
                enabled: !_locked,
                pressed: _confirming == index,
                onTap: option.persist
                    ? () => setState(() => _confirming = _confirming == index ? null : index)
                    : () => _choose(index),
              ),
        if (_confirming case final index? when index < choices.options.length)
          _PersistConfirm(
            key: ValueKey('screen-choice-confirm:$index'),
            label: choices.options[index].label,
            expand: expand,
            busy: _sending == index,
            enabled: !_locked,
            onConfirm: () => _choose(index),
            onCancel: () => setState(() => _confirming = null),
          ),
        if (actions.isNotEmpty)
          Wrap(
            spacing: 8 * px,
            runSpacing: 6 * px,
            children: [
              for (final (:index, :option) in actions)
                TapButton(
                  key: ValueKey('screen-choice:$index'),
                  label: option.label,
                  small: true,
                  outline: true,
                  leading: _line,
                  busy: _sending == index,
                  onPressed: _locked ? null : () => _choose(index),
                ),
            ],
          ),
        if (!widget.inputHere)
          Row(
            spacing: 8 * px,
            children: [
              const Expanded(child: ApprovalRule(text: '输入权在其他设备上，切换到本设备后才能选择。')),
              if (widget.onTakeInput != null)
                TapButton(label: '切换到这台', small: true, leading: _line, onPressed: widget.onTakeInput),
            ],
          ),
        if (_error case final error?) ApprovalRule(text: error, failed: true),
      ],
    );
  }
}

/// 一個選項（整列可按，文字照原文換行）：手機與電腦都至少一個觸控高度，按下時右側轉圈。
class _ChoiceRow extends StatelessWidget {
  const _ChoiceRow({
    super.key,
    required this.label,
    required this.busy,
    required this.enabled,
    required this.onTap,
    this.pressed = false,
  });

  final String label;
  final bool busy;
  final bool enabled;
  final VoidCallback onTap;

  /// 確認框展開著（按了會一直允許的選項）：換成品牌色薄染底與框。
  final bool pressed;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final touch = UiScale.touchOf(context);
    final px = touch ? 1.0 : desktopPx;
    final tap = enabled ? onTap : null;
    return FocusTap(
      onTap: onTap,
      enabled: enabled,
      radius: TapSizes.radiusMd * px,
      unit: px,
      child: Semantics(
        button: true,
        enabled: enabled,
        label: label,
        excludeSemantics: true,
        child: NoSelectTap(
          behavior: HitTestBehavior.opaque,
          onTap: tap,
          child: AnimatedOpacity(
            duration: TapMotion.fast,
            opacity: enabled || busy ? 1 : 0.55,
            child: Container(
              constraints: BoxConstraints(minHeight: (touch ? 40 : 34) * px),
              padding: EdgeInsets.symmetric(horizontal: 12 * px, vertical: 8 * px),
              decoration: BoxDecoration(
                color: pressed ? c.brandSoft : c.bg,
                borderRadius: BorderRadius.circular(TapSizes.radiusMd * px),
                border: Border.all(color: pressed ? c.brand.withValues(alpha: 0.7) : c.border, width: px),
              ),
              child: Row(
                spacing: 8 * px,
                children: [
                  Expanded(
                    child: Text(
                      label,
                      style: TapText.sans(_text, height: _text * _line, weight: FontWeight.w500, color: c.fg),
                    ),
                  ),
                  if (busy) Spinner(size: 14 * px, color: c.mutedFg),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// 會一直允許同類操作的選項按下後的確認框（琥珀薄染，與審批卡「写入设置文件」的確認同一種樣子）。
class _PersistConfirm extends StatelessWidget {
  const _PersistConfirm({
    super.key,
    required this.label,
    required this.expand,
    required this.busy,
    required this.enabled,
    required this.onConfirm,
    required this.onCancel,
  });

  final String label;

  /// 卡片上有「查看完整命令」：說明裡請你先核對完整命令。
  final bool expand;
  final bool busy;
  final bool enabled;
  final VoidCallback onConfirm;
  final VoidCallback onCancel;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final px = UiScale.touchOf(context) ? 1.0 : desktopPx;
    return Container(
      padding: EdgeInsets.fromLTRB(10 * px, 8 * px, 10 * px, 8 * px),
      decoration: BoxDecoration(
        color: mix(c.warning, 0.08, c.surface, space: MixSpace.oklab),
        borderRadius: BorderRadius.circular(TapSizes.radiusMd * px),
        border: Border.all(
          color: mix(c.warning, 0.3, c.border, space: MixSpace.oklab),
          width: px,
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: 8 * px,
        children: [
          Text(
            expand
                ? '选择「$label」后，之后遇到同类操作将不再询问。终端画面上的命令可能显示不完整，请先点击「查看完整命令」核对。请确认是否选择。'
                : '选择「$label」后，之后遇到同类操作将不再询问。请确认是否选择。',
            style: TapText.sans(11.6071, height: 11.6071 * _line, color: c.fg),
          ),
          Wrap(
            spacing: 8 * px,
            runSpacing: 6 * px,
            children: [
              TapButton(
                key: const ValueKey('screen-choice-confirm'),
                label: '确认选择',
                small: true,
                primary: true,
                leading: _line,
                busy: busy,
                onPressed: enabled ? onConfirm : null,
              ),
              TapButton(label: '取消', small: true, leading: _line, onPressed: busy ? null : onCancel),
            ],
          ),
        ],
      ),
    );
  }
}

/// 要先輸入文字的選項（「拒绝并说明」的說明輸入列）：選項文字、文字欄與「发送」。
class _WriteIn extends StatefulWidget {
  const _WriteIn({
    super.key,
    required this.label,
    required this.controller,
    required this.enabled,
    required this.busy,
    required this.locked,
    required this.onSend,
  });

  final String label;
  final TextEditingController controller;
  final bool enabled;
  final bool busy;
  final bool locked;
  final ValueChanged<String> onSend;

  @override
  State<_WriteIn> createState() => _WriteInState();
}

class _WriteInState extends State<_WriteIn> {
  void _send() {
    final text = widget.controller.text.trim();
    if (text.isEmpty || widget.locked) return;
    widget.onSend(text);
  }

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final px = UiScale.touchOf(context) ? 1.0 : desktopPx;
    final empty = widget.controller.text.trim().isEmpty;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: 6 * px,
      children: [
        Text(
          widget.label,
          style: TapText.sans(11.6071, height: 11.6071 * _line, color: c.fg2),
        ),
        Row(
          spacing: 6 * px,
          children: [
            Expanded(
              child: CupertinoTextField(
                cursorOpacityAnimates: cursorOpacityAnimatesOf(context),
                key: const ValueKey('screen-choice-input'),
                controller: widget.controller,
                placeholder: '输入说明',
                style: TapText.sans(_text, color: c.fg),
                placeholderStyle: TapText.sans(_text, color: c.mutedFg),
                padding: EdgeInsets.symmetric(horizontal: 9 * px, vertical: 8 * px),
                decoration: BoxDecoration(
                  color: c.surface,
                  borderRadius: BorderRadius.circular(TapSizes.radiusMd * px),
                  border: Border.all(color: c.border, width: px),
                ),
                cursorColor: c.brand,
                // 後端只收一行、最多 2000 個 Unicode 字元、不含控制字元的文字（`approvals::ScreenInput`）。
                inputFormatters: [_runeLimit, FilteringTextInputFormatter.deny(RegExp(r'[\n\r]'))],
                enabled: widget.enabled,
                onChanged: (_) => setState(() {}),
                onSubmitted: (_) => _send(),
              ),
            ),
            TapButton(
              key: const ValueKey('screen-choice-send'),
              label: '发送',
              small: true,
              primary: true,
              leading: _line,
              busy: widget.busy,
              onPressed: widget.locked || empty ? null : _send,
            ),
          ],
        ),
      ],
    );
  }
}

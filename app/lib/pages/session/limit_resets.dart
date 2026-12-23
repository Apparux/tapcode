// 額度小框的第二層「重置次数」（CLI 的適配器說有才有入口，見 cli/types.dart 的 limitResets）：進來就問 CLI 一次，
// 一次一列（名稱、何時獲得、何時到期），每一列可以選用；用之前在那一列下面確認（用掉的次數無法恢復）。
// 後端見 server/src/resets.rs，由 CLI 用它自己的登入去問。對應 web/src/LimitResets.tsx 與 statusPopover.css 的
// .resets-panel、.resets-line、.resets-list、.resets-row、.resets-confirm、.resets-again。標題（「Codex 重置次数」）
// 寫在小框上面那一列（overview_panel.dart 的 LevelHead）。內距、間隔、框線、圓角、圖示是寫死的 CSS 像素（電腦上乘
// desktopPx），字級跟著介面大小。
import 'dart:math' as math;

import 'package:flutter/widgets.dart';

import '../../api/api.dart';
import '../../logic/limit_resets.dart';
import '../../theme/theme.dart';
import '../../theme/theme_paint.dart';
import '../../ui/controls.dart' show Spinner, TapTextButton;
import '../../ui/form.dart' show cssPx;
import '../../ui/option_menu.dart' show DangerButton;
import '../../ui/status_popover.dart' show popBodyPadding;
import '../../ui/theme_part.dart';
import '../../ui/ui_scale.dart';
import '../../ui/key_focus.dart';
import 'composer.dart' show agentName;

/// 問 CLI 要等比較久：後端開 CLI 的程序去問，一次最多 20 秒（server/src/models.rs 的 ASK_TIMEOUT），用掉一次之後
/// 再問一次還剩幾次。網頁端的請求不設時限，這裡給到兩次問完還有餘裕。
const _askTime = Duration(seconds: 45);

/// 只給次數沒給明細時那一列（由 CLI 挑下一次）的 ID（網頁端的 NEXT）。
const _next = '';

class ResetsPanel extends StatefulWidget {
  const ResetsPanel({super.key, required this.agent, required this.api, this.now});

  final String agent;

  /// 會話所屬的那台（CLI 登入的帳號是那台的）。
  final Api api;

  /// 現在的時刻（到期日寫「今天」還是幾月幾號）；測試固定，平常照這台裝置的時鐘。
  final DateTime Function()? now;

  @override
  State<ResetsPanel> createState() => _ResetsPanelState();
}

class _ResetsPanelState extends State<ResetsPanel> {
  Resets? _resets;
  var _loading = true;
  var _error = '';
  var _note = '';

  /// 展開確認的那一列、正在使用的那一列（重置的 ID；由 CLI 挑下一次的是 [_next]）。
  String? _confirm;
  String? _using;

  String get _path => '/agents/${Uri.encodeComponent(widget.agent)}/resets';

  @override
  void initState() {
    super.initState();
    _ask();
  }

  void _load() {
    setState(() {
      _loading = true;
      _error = '';
    });
    _ask();
  }

  Future<void> _ask() async {
    try {
      final json = await widget.api.get<Map<String, dynamic>>(_path, wait: _askTime);
      if (mounted) setState(() => _resets = Resets.fromJson(json));
    } catch (problem) {
      if (mounted) setState(() => _error = '$problem');
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  Future<void> _use(String credit) async {
    setState(() {
      _using = credit;
      _confirm = null;
      _note = '';
      _error = '';
    });
    try {
      final used = await widget.api.post<Map<String, dynamic>>(
        '$_path/use',
        credit == _next ? const <String, Object>{} : {'creditId': credit},
        _askTime,
      );
      if (!mounted) return;
      final resets = used['resets'] is Map ? Resets.fromJson((used['resets'] as Map).cast<String, dynamic>()) : null;
      final outcome = ResetOutcome.named(used['outcome']);
      setState(() {
        if (resets != null) _resets = resets;
        // 認不得的結果（更新的後端）不寫說明，跟網頁端一樣。
        _note = outcome == null ? '' : outcomeText(outcome, resets?.available, agentName(widget.agent));
      });
    } catch (problem) {
      if (mounted) setState(() => _error = '使用失败：$problem');
    } finally {
      if (mounted) setState(() => _using = null);
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final touch = UiScale.touchOf(context);
    final k = cssPx(context);
    final resets = _resets;
    final credits = resets?.credits ?? const <ResetCredit>[];
    // 只給次數、沒給明細（或沒列完）的那幾次：一列，由 CLI 挑下一次。
    final unlisted = math.max(0, (resets?.available ?? 0) - credits.length);
    final now = widget.now?.call();
    final name = agentName(widget.agent);
    final rows = [
      for (final (index, credit) in credits.indexed)
        () {
          final text = creditText(credit, index, now);
          return (id: credit.id, title: text.title, when: text.when);
        }(),
      if (unlisted > 0)
        (id: _next, title: credits.isNotEmpty ? '其余 $unlisted 次' : '$unlisted 次', when: '未提供明细，由 $name 选择'),
    ];
    return Padding(
      padding: popBodyPadding(context),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: 6 * k,
        children: [
          if (_note.isNotEmpty) _Line(_note, color: c.mutedFg, live: true),
          if (_error.isNotEmpty) _Line(_error, color: c.destructive, live: true),
          if (_loading && resets == null)
            _Line('正在查询…', color: c.mutedFg, live: true, spinner: true)
          else if (resets != null) ...[
            _Line(resetsSummary(resets), color: c.fg),
            if (rows.isNotEmpty)
              // `.resets-list`：一圈接縫色的框，一次一列，列與列之間一條線。
              Container(
                decoration: BoxDecoration(
                  border: Border.all(color: c.border, width: k),
                  borderRadius: BorderRadius.circular(TapSizes.radiusSm * k),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    for (final (index, row) in rows.indexed)
                      Container(
                        decoration: index == 0
                            ? null
                            : BoxDecoration(
                                border: Border(
                                  top: BorderSide(color: c.border, width: k),
                                ),
                              ),
                        child: _Row(
                          title: row.title,
                          when: row.when,
                          agent: name,
                          using: _using == row.id,
                          // 查詢中、正在用另一次時都按不下。
                          enabled: _using == null && !_loading,
                          confirming: _confirm == row.id,
                          touch: touch,
                          onUse: () => setState(() => _confirm = _confirm == row.id ? null : row.id),
                          onCancel: () => setState(() => _confirm = null),
                          onConfirm: () => _use(row.id),
                          armKey: row.id,
                        ),
                      ),
                  ],
                ),
              ),
          ],
          Align(
            alignment: Alignment.centerLeft,
            child: TapTextButton(
              label: _loading && resets != null ? '正在查询…' : '重新查询',
              size: 11.1429,
              lineHeight: 1.5,
              // 觸控時 36（網頁端寫得更具體，蓋過全域的 --hit）；滑鼠操作是 --hit 的 32。
              height: touch ? 36 : 32 * desktopPx,
              onPressed: _loading || _using != null ? null : _load,
            ),
          ),
        ],
      ),
    );
  }
}

/// 一行說明（`.resets-line`）：還有幾次、用掉之後的結果（淡字）、失敗的原因（紅字）、查詢中（轉圈）。
class _Line extends StatelessWidget {
  const _Line(this.text, {required this.color, this.live = false, this.spinner = false});

  final String text;
  final Color color;

  /// 網頁端的 role="status"／"alert"：讀螢幕的會念出來。
  final bool live;
  final bool spinner;

  @override
  Widget build(BuildContext context) {
    final label = Text(text, style: TapText.sans(11.1429, height: 16.7143, color: color));
    final k = cssPx(context);
    return Semantics(
      liveRegion: live,
      child: spinner
          ? Row(
              spacing: 6 * k,
              children: [
                Spinner(size: 13 * k, color: color, stroke: 1.75),
                Flexible(child: label),
              ],
            )
          : label,
    );
  }
}

/// 一次重置（`.resets-row`）：名稱與日期、右邊「使用」；按了在下面展開確認（`.resets-confirm`）。
class _Row extends StatelessWidget {
  const _Row({
    required this.title,
    required this.when,
    required this.agent,
    required this.using,
    required this.enabled,
    required this.confirming,
    required this.touch,
    required this.onUse,
    required this.onCancel,
    required this.onConfirm,
    required this.armKey,
  });

  final String title;
  final String when;

  /// CLI 的名稱（確認的說明寫「Codex 的额度将重新计算…」）。
  final String agent;
  final bool using;
  final bool enabled;
  final bool confirming;
  final bool touch;
  final VoidCallback onUse;
  final VoidCallback onCancel;
  final VoidCallback onConfirm;
  final Object armKey;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    // 觸控時 36（網頁端寫得更具體，蓋過全域小號按鈕的 34）；滑鼠操作是 28。
    final height = touch ? 36.0 : 28 * desktopPx;
    final k = cssPx(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: EdgeInsets.fromLTRB(10 * k, 7 * k, 8 * k, 7 * k),
          child: Row(
            spacing: 8 * k,
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Text(
                      title,
                      maxLines: 1,
                      softWrap: false,
                      overflow: TextOverflow.ellipsis,
                      style: TapText.sans(11.1429, height: 16.7143, weight: FontWeight.w500, color: c.fg),
                    ),
                    Text(
                      when,
                      style: TapText.sans(
                        10.2143,
                        height: 15.3214,
                        color: c.mutedFg,
                      ).copyWith(fontFeatures: const [FontFeature.tabularFigures()]),
                    ),
                  ],
                ),
              ),
              _SmallButton(
                label: using ? '正在使用…' : '使用',
                spinner: using,
                gap: 4,
                height: height,
                onPressed: enabled ? onUse : null,
              ),
            ],
          ),
        ),
        if (confirming)
          Padding(
            padding: EdgeInsets.fromLTRB(8 * k, 0, 8 * k, 8 * k),
            // 網頁端的 role="alertdialog"、aria-label="使用…"：名稱不跟裡面的說明、按鈕併在一起。
            child: Semantics(
              container: true,
              explicitChildNodes: true,
              label: '使用$title',
              child: Container(
                padding: EdgeInsets.symmetric(horizontal: 9 * k, vertical: 7 * k),
                decoration: BoxDecoration(color: c.muted, borderRadius: BorderRadius.circular(TapSizes.radiusSm * k)),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Text('$agent 的额度将重新计算，用掉的次数无法恢复。', style: TapText.sans(10.6786, height: 16.0179, color: c.mutedFg)),
                    SizedBox(height: 6 * k),
                    Row(
                      mainAxisAlignment: MainAxisAlignment.end,
                      spacing: 6 * k,
                      children: [
                        _SmallButton(label: '取消', height: height, onPressed: onCancel),
                        // 剛出現的 0.6 秒按不下（ArmedButton）：連點兩下不會直接用掉。
                        DangerButton(label: '使用这次', armKey: armKey, height: height, onPressed: onConfirm),
                      ],
                    ),
                  ],
                ),
              ),
            ),
          ),
      ],
    );
  }
}

/// 小號按鈕（`.button.is-small`）：白底、一圈接縫色的線、圓角 7、500 的字，按著時換成按下的底色；按不下時淡成
/// 0.45（`.button:disabled`）。正在使用的那一顆前面一個轉圈。
class _SmallButton extends StatefulWidget {
  const _SmallButton({
    required this.label,
    required this.height,
    required this.onPressed,
    this.gap = 7,
    this.spinner = false,
  });

  final String label;
  final double height;
  final VoidCallback? onPressed;

  /// 轉圈與字的間距（`.resets-row .button` 是 4；CSS 像素，電腦上乘 desktopPx）。
  final double gap;
  final bool spinner;

  @override
  State<_SmallButton> createState() => _SmallButtonState();
}

class _SmallButtonState extends State<_SmallButton> {
  var _down = false;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final enabled = widget.onPressed != null;
    final k = cssPx(context);
    return FocusTap(
      onTap: widget.onPressed,
      radius: TapSizes.radiusSm * 7 / 8 * k,
      unit: k,
      child: Semantics(
        button: true,
        enabled: enabled,
        label: widget.label,
        excludeSemantics: true,
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTapDown: enabled ? (_) => setState(() => _down = true) : null,
          onTapCancel: () => setState(() => _down = false),
          onTapUp: (_) => setState(() => _down = false),
          onTap: widget.onPressed,
          child: Opacity(
            opacity: enabled ? 1 : 0.45,
            // 主題的掛勾樣式（`.button.is-small`）。
            child: ThemePart(
              part: 'button',
              variants: const {'small'},
              disabled: !enabled,
              active: _down && enabled,
              builder: (context, part) {
                // 按著時的底是 --button-hover-bg（主題包可以是漸層或圖檔，見 ui/theme_surface.dart）；陰影照 --button-shadow。
                final surface = PartSurface(
                  part,
                  paint: _down && enabled ? ThemePaints.of(context).buttonHover : null,
                  color: _down && enabled ? c.buttonHoverBg : c.bg,
                  border: Border.all(color: c.border, width: k),
                  radius: BorderRadius.circular(TapSizes.radiusSm * 7 / 8 * k),
                  shadows: scaledShadows(TapTheme.of(context).shadows.buttonShadow, k).orNull,
                  inset: scaledShadows(TapTheme.of(context).shadows.buttonInset, k),
                  current: c.fg,
                  scale: k,
                );
                final ink = part.textColor(inherited: c.fg) ?? c.fg;
                return Container(
                  height: widget.height,
                  padding: EdgeInsets.symmetric(horizontal: 10 * k),
                  decoration: surface.decoration(context),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    spacing: widget.gap * k,
                    children: [
                      if (widget.spinner) Spinner(size: 13 * k, color: ink, stroke: 1.75),
                      Text(
                        PartText.text(part, TapType.buttonCase.apply(widget.label)),
                        style: PartText.style(
                          part,
                          TapText.sans(
                            11.6071,
                            height: 17.4107,
                            weight: TapType.button,
                            letterSpacing: noSpacing,
                            color: c.fg,
                          ),
                        ),
                      ),
                    ],
                  ),
                );
              },
            ),
          ),
        ),
      ),
    );
  }
}
